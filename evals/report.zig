//! The eval report: reads Harbor job directories, one per variant, and prints per task and per
//! variant the success rate, pass@k, pass^k, steps, agent time, and cost per success, then
//! compares the first variant with each other one with a two-sided Fisher exact test per task
//! and over all trials.
//!
//! report NAME=JOBDIR... [--k N]
//!
//! A job directory is what `harbor run --jobs-dir` writes: one directory per trial with its
//! `result.json` (Harbor 0.27.0, `harbor/models/trial/result.py`). A trial succeeds when its
//! verifier's `reward` is 1 and it raised no exception. Steps come from the trial's
//! `agent/trajectory.json` (`final_metrics.total_steps`), time from `agent_execution`, and cost
//! from `agent_result.cost_usd`.
//!
//! pass@k is the unbiased estimate of Chen et al. 2021 (https://arxiv.org/abs/2107.03374,
//! section 2.1), 1 - C(n-c, k) / C(n, k): the chance that at least one of k trials drawn from n
//! succeeds. pass^k is C(c, k) / C(n, k), the chance that all k succeed (tau-bench,
//! https://arxiv.org/abs/2406.12045, section 4). Both need k <= n, and print `-` otherwise.
const std = @import("std");

const Trial = struct {
    task: []const u8,
    success: bool,
    steps: ?u64,
    seconds: ?f64,
    cost: ?f64,
};

const Variant = struct { name: []const u8, trials: []const Trial };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    run(arena, init.io, args[1..], &stdout.interface) catch |err| switch (err) {
        error.Usage => {
            std.debug.print("usage: report NAME=JOBDIR... [--k N]\n", .{});
            std.process.exit(2);
        },
        else => return err,
    };
    try stdout.interface.flush();
}

/// Reads each `NAME=JOBDIR` and writes the report to `out` as Markdown.
fn run(arena: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !void {
    var k: u32 = 1;
    var variants: std.ArrayList(Variant) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--k")) {
            i += 1;
            if (i >= args.len) return error.Usage;
            k = std.fmt.parseUnsigned(u32, args[i], 10) catch return error.Usage;
            if (k == 0) return error.Usage;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, args[i], '=') orelse return error.Usage;
        try variants.append(
            arena,
            .{ .name = args[i][0..eq], .trials = try readJob(arena, io, args[i][eq + 1 ..]) },
        );
    }
    if (variants.items.len == 0) return error.Usage;
    try write(arena, out, variants.items, k);
}

fn readJob(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]const Trial {
    const cwd = std.Io.Dir.cwd();
    var dir = try cwd.openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var trials: std.ArrayList(Trial) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory and entry.kind != .sym_link) continue;
        const result_path = try std.fs.path.join(arena, &.{ path, entry.name, "result.json" });
        const text = cwd.readFileAlloc(
            io,
            result_path,
            arena,
            .limited(16 << 20),
        ) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const Result = struct {
            task_name: []const u8,
            verifier_result: ?struct { rewards: ?std.json.ArrayHashMap(f64) = null } = null,
            exception_info: ?std.json.Value = null,
            agent_execution: ?struct { started_at: ?[]const u8 = null, finished_at: ?[]const u8 =
                null } = null,
            agent_result: ?struct { cost_usd: ?f64 = null } = null,
        };
        const result = try std.json.parseFromSliceLeaky(
            Result,
            arena,
            text,
            .{ .ignore_unknown_fields = true },
        );
        const reward = if (result.verifier_result) |v| (if (v.rewards) |r| r.map.get(
            "reward",
        ) else null) else null;
        const seconds: ?f64 = if (result.agent_execution) |e| (if (e.started_at != null and
            e.finished_at != null) (epochSeconds(
            e.finished_at.?,
        ) orelse 0) - (epochSeconds(e.started_at.?) orelse 0) else null) else null;
        try trials.append(arena, .{
            .task = result.task_name,
            .success = result.exception_info == null and reward != null and reward.? == 1,
            .steps = try trajectorySteps(
                arena,
                io,
                try std.fs.path.join(arena, &.{ path, entry.name, "agent", "trajectory.json" }),
            ),
            .seconds = seconds,
            .cost = if (result.agent_result) |a| a.cost_usd else null,
        });
    }
    return trials.items;
}

fn trajectorySteps(arena: std.mem.Allocator, io: std.Io, path: []const u8) !?u64 {
    const text = std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(64 << 20),
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const Trajectory = struct { final_metrics: ?struct { total_steps: ?u64 = null } = null };
    const parsed = std.json.parseFromSliceLeaky(
        Trajectory,
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    ) catch return null;
    return if (parsed.final_metrics) |m| m.total_steps else null;
}

/// Seconds since 1970 of an RFC 3339 UTC time such as `2026-11-21T10:04:13.858784Z`, or null
/// when it does not read as one. Days come from Howard Hinnant's `days_from_civil`.
fn epochSeconds(text: []const u8) ?f64 {
    if (text.len < 20 or text[4] != '-' or text[7] != '-' or text[10] != 'T' or text[13] != ':' or
        text[16] != ':') return null;
    const num = struct {
        fn of(s: []const u8) ?i64 {
            return std.fmt.parseInt(i64, s, 10) catch null;
        }
    }.of;
    var y = num(text[0..4]) orelse return null;
    const m = num(text[5..7]) orelse return null;
    const d = num(text[8..10]) orelse return null;
    const hh = num(text[11..13]) orelse return null;
    const mm = num(text[14..16]) orelse return null;
    const end = std.mem.indexOfAny(u8, text[17..], "Z+") orelse return null;
    const ss = std.fmt.parseFloat(f64, text[17..][0..end]) catch return null;
    if (m <= 2) y -= 1;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return @as(f64, @floatFromInt(days * 86400 + hh * 3600 + mm * 60)) + ss;
}

/// C(n, k) as a float, exact for the trial counts a report holds.
fn choose(n: u64, k: u64) f64 {
    if (k > n) return 0;
    var result: f64 = 1;
    var j: u64 = 0;
    while (j < @min(k, n - k)) : (j += 1) result = result * @as(
        f64,
        @floatFromInt(n - j),
    ) / @as(f64, @floatFromInt(j + 1));
    return result;
}

/// pass@k and pass^k of c successes in n trials, or null when k > n.
fn passAt(n: u64, c: u64, k: u64) ?f64 {
    if (k > n) return null;
    return 1 - choose(n - c, k) / choose(n, k);
}

fn passAll(n: u64, c: u64, k: u64) ?f64 {
    if (k > n) return null;
    return choose(c, k) / choose(n, k);
}

/// The two-sided Fisher exact p-value of the 2x2 table [[a, b], [c, d]]: the sum of the
/// hypergeometric probabilities of every table with the same margins that is no more likely
/// than the one observed, as R's `fisher.test` sums them, with its relative tolerance 1e-7.
fn fisher(a: u64, b: u64, c: u64, d: u64) f64 {
    const rows = a + b;
    const col = a + c;
    const n = a + b + c + d;
    const low = col -| (n - rows);
    const high = @min(rows, col);
    const total = choose(n, col);
    const p = struct {
        fn of(x: u64, r: u64, cl: u64, all: u64, t: f64) f64 {
            return choose(r, x) * choose(all - r, cl - x) / t;
        }
    }.of;
    const observed = p(a, rows, col, n, total);
    var sum: f64 = 0;
    var x = low;
    while (x <= high) : (x += 1) {
        const q = p(x, rows, col, n, total);
        if (q <= observed * (1 + 1e-7)) sum += q;
    }
    return @min(sum, 1);
}

const Stats = struct { n: u64 = 0, c: u64 = 0, steps: u64 = 0, stepped: u64 = 0, seconds: f64 =
    0,
    timed: u64 = 0, cost: f64 = 0, priced: u64 = 0 };

fn stats(trials: []const Trial, task: ?[]const u8) Stats {
    var s: Stats = .{};
    for (trials) |t| {
        if (task) |name| if (!std.mem.eql(u8, t.task, name)) continue;
        s.n += 1;
        if (t.success) s.c += 1;
        if (t.steps) |v| {
            s.steps += v;
            s.stepped += 1;
        }
        if (t.seconds) |v| {
            s.seconds += v;
            s.timed += 1;
        }
        if (t.cost) |v| {
            s.cost += v;
            s.priced += 1;
        }
    }
    return s;
}

fn write(arena: std.mem.Allocator, out: *std.Io.Writer, variants: []const Variant, k: u32) !void {
    var tasks: std.ArrayList([]const u8) = .empty;
    for (variants) |v| for (v.trials) |t| {
        for (tasks.items) |name| {
            if (std.mem.eql(u8, name, t.task)) break;
        } else try tasks.append(arena, t.task);
    };
    std.mem.sort([]const u8, tasks.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    try out.print(
        "| Task | Variant | Trials | Successes | Rate | pass@{d} | pass^{d} | Steps | Agent s | " ++
            "$ per success |\n",
        .{ k, k },
    );
    try out.writeAll("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |\n");
    for (tasks.items) |task| for (variants) |v| try row(
        out,
        task,
        v.name,
        stats(v.trials, task),
        k,
    );
    for (variants) |v| try row(out, "all", v.name, stats(v.trials, null), k);

    for (variants[1..]) |v| {
        try out.print(
            "\n{s} against {s}, two-sided Fisher exact test on trial outcomes:\n\n",
            .{ v.name, variants[0].name },
        );
        try out.writeAll("| Task | Change | p |\n| --- | --- | --- |\n");
        for (tasks.items) |task| try compare(
            out,
            task,
            stats(variants[0].trials, task),
            stats(v.trials, task),
        );
        try compare(out, "all", stats(variants[0].trials, null), stats(v.trials, null));
    }
}

fn row(out: *std.Io.Writer, task: []const u8, variant: []const u8, s: Stats, k: u32) !void {
    if (s.n == 0) return;
    try out.print(
        "| {s} | {s} | {d} | {d} | {d:.2} | ",
        .{ task, variant, s.n, s.c, @as(f64, @floatFromInt(s.c)) / @as(f64, @floatFromInt(s.n)) },
    );
    if (passAt(s.n, s.c, k)) |v| try out.print("{d:.2} | ", .{v}) else try out.writeAll("- | ");
    if (passAll(s.n, s.c, k)) |v| try out.print("{d:.2} | ", .{v}) else try out.writeAll("- | ");
    if (s.stepped > 0) try out.print(
        "{d:.1} | ",
        .{@as(f64, @floatFromInt(s.steps)) / @as(f64, @floatFromInt(s.stepped))},
    ) else try out.writeAll("- | ");
    if (s.timed > 0) try out.print(
        "{d:.1} | ",
        .{s.seconds / @as(f64, @floatFromInt(s.timed))},
    ) else try out.writeAll("- | ");
    if (s.priced > 0 and s.c > 0) try out.print(
        "{d:.4} |\n",
        .{s.cost / @as(f64, @floatFromInt(s.c))},
    ) else try out.writeAll("- |\n");
}

/// A task is gained when the variant succeeds more often than the base, and lost when less.
fn compare(out: *std.Io.Writer, task: []const u8, base: Stats, other: Stats) !void {
    if (base.n == 0 or other.n == 0) return;
    const rate_base = @as(f64, @floatFromInt(base.c)) / @as(f64, @floatFromInt(base.n));
    const rate_other = @as(f64, @floatFromInt(other.c)) / @as(f64, @floatFromInt(other.n));
    const change = if (rate_other > rate_base) "gained" else if (rate_other < rate_base) "lost" else "same";
    try out.print(
        "| {s} | {s} ({d}/{d} to {d}/{d}) | {d:.4} |\n",
        .{
            task,
            change,
            base.c,
            base.n,
            other.c,
            other.n,
            fisher(base.c, base.n - base.c, other.c, other.n - other.c),
        },
    );
}

test "pass@k and pass^k match the closed forms worked by hand" {
    // `n` = 5 trials, c = 2 successes. pass@1 = 2/5. pass@2 = 1 - C(3,2)/C(5,2) = 1 - 3/10.
    // pass^2 = C(2,2)/C(5,2) = 1/10. pass@3 = 1 - C(3,3)/C(5,3) = 1 - 1/10.
    try std.testing.expectApproxEqAbs(@as(f64, 0.4), passAt(5, 2, 1).?, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.7), passAt(5, 2, 2).?, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), passAll(5, 2, 2).?, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9), passAt(5, 2, 3).?, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.4), passAll(5, 2, 1).?, 1e-12);
    try std.testing.expectEqual(@as(?f64, null), passAt(2, 1, 3));
}

test "Fisher exact p-values equal R's fisher.test" {
    // Fisher's tea tasting table [[3, 1], [1, 3]]: R gives p-value = 0.4857 (34/70).
    try std.testing.expectApproxEqAbs(@as(f64, 34.0 / 70.0), fisher(3, 1, 1, 3), 1e-12);
    // [[1, 9], [11, 3]]: R gives p-value = 0.002759 (fisher.test(matrix(c(1,11,9,3), 2))).
    try std.testing.expectApproxEqAbs(@as(f64, 0.002759), fisher(1, 9, 11, 3), 1e-6);
    // Equal outcomes are no evidence: [[3, 0], [3, 0]] has p = 1.
    try std.testing.expectApproxEqAbs(@as(f64, 1), fisher(3, 0, 3, 0), 1e-12);
}

test "the report reads Harbor trials and compares two variants" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Variant a: two trials of t, one success. Variant b: two successes, one of them with an
    // exception, which counts as a failure. Times are 10 s and 30 s, costs $0.02 and $0.04.
    const trials = [_]struct {
        job: []const u8,
        name: []const u8,
        reward: []const u8,
        exception: []const u8,
        start: []const u8,
        end: []const u8,
        cost: []const u8,
        steps: ?u64,
    }{
        .{
            .job = "a",
            .name = "t__1",
            .reward = "1.0",
            .exception = "null",
            .start = "2026-11-21T10:00:00Z",
            .end = "2026-11-21T10:00:10Z",
            .cost = "0.02",
            .steps = 4,
        },
        .{
            .job = "a",
            .name = "t__2",
            .reward = "0.0",
            .exception = "null",
            .start = "2026-11-30T23:59:50Z",
            .end = "2026-12-01T00:00:20Z",
            .cost = "0.04",
            .steps = 6,
        },
        .{
            .job = "b",
            .name = "t__1",
            .reward = "1.0",
            .exception = "null",
            .start = "2026-11-21T10:00:00Z",
            .end = "2026-11-21T10:00:10Z",
            .cost = "0.02",
            .steps = null,
        },
        .{
            .job = "b",
            .name = "t__2",
            .reward = "1.0",
            .exception = "{\"exception_type\":\"X\"}",
            .start = "2026-11-21T10:00:00Z",
            .end = "2026-11-21T10:00:10Z",
            .cost = "0.02",
            .steps = null,
        },
    };
    for (trials) |t| {
        const dir = try std.fs.path.join(arena, &.{ t.job, t.name });
        try tmp.dir.createDirPath(io, try std.fs.path.join(arena, &.{ dir, "agent" }));
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(
            arena,
            &.{ dir, "result.json" },
        ), .data = try arena.print(
            \\{{"task_name":"t","verifier_result":{{"rewards":{{"reward":{s}}}}},"exception_info":{s},"agent_execution":{{"started_at":"{s}","finished_at":"{s}"}},"agent_result":{{"cost_usd":{s}}}}}
        , .{ t.reward, t.exception, t.start, t.end, t.cost }) });
        if (t.steps) |steps| try tmp.dir.writeFile(
            io,
            .{
                .sub_path = try std.fs.path.join(arena, &.{ dir, "agent", "trajectory.json" }),
                .data = try arena.print("{{\"final_metrics\":{{\"total_steps\":{d}}}}}", .{steps}),
            },
        );
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var out: std.Io.Writer.Allocating = .init(arena);
    try run(
        arena,
        io,
        &.{ try arena.print("a={s}/a", .{root}), try arena.print("b={s}/b", .{root}), "--k", "2" },
        &out.writer,
    );
    const text = out.written();
    // Job `a`: 1 of 2, pass@2 = 1 - C(1,2)/C(2,2) = 1, pass^2 = 0, steps (4 + 6) / 2, time (10 +
    // 30) / 2,
    // $ (0.02 + 0.04) / 1 success.
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            text,
            "| t | a | 2 | 1 | 0.50 | 1.00 | 0.00 | 5.0 | 20.0 | 0.0600 |",
        ) != null,
    );
    // Job `b`: the trial with an exception fails, so 1 of 2, and no trajectories, so no steps.
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            text,
            "| t | b | 2 | 1 | 0.50 | 1.00 | 0.00 | - | 10.0 | 0.0400 |",
        ) != null,
    );
    // Equal rates: [[1, 1], [1, 1]] has p = 1.
    try std.testing.expect(std.mem.indexOf(u8, text, "| t | same (1/2 to 1/2) | 1.0000 |") != null);
}
