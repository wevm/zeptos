//! Deterministic simulation of many sessions retrying one 429 (`src/core/retry` through
//! `src/engine`), one seed per run.
//!
//! Each seed opens `sessions` engines, each with a retry seed drawn from the sim's generator,
//! which stands in for the host's entropy (`ZEPTOS_RETRY_SEED` in `zeptos`, `retrySeed` in the
//! TypeScript client). Every engine sends one request, and the host answers its fetch with a
//! 429. The sim reads the wait each engine asks for, once per case:
//! - **Hinted.** The 429 of `tests/fixtures/zeptos/retry-429.json`, whose `retry-after-ms` is 1200,
//!   so the jittered Retry-After sets the wait.
//! - **Short.** A `retry-after-ms` of 1, as the bench's storm row sends, so the patient share
//!   of 600 s / 2^9 = 1171 ms sets the wait.
//!
//! Checks:
//! - **R3.** Every wait is at least its case's floor and at most that floor jittered by 25 percent.
//! - **Spread.** The waits of one case take at least `min_distinct` values and span at least a
//!   tenth of the floor, so the sessions of a 429 storm do not retry in the same millisecond
//!   (F11).
//! - **Lanes (R11).** Each seed takes two of the 162 errors that three providers can answer with:
//!   a status, an `x-should-retry` and a body that names a used-up quota or none. The engine asks
//!   for a wait or ends the run, as the table `ends` says, which was written from the providers'
//!   documented rules and not from the core. 81 seeds cover every error.
//! - **Offline (R13).** One call finds no network at most of its requests and gets a 500 at the
//!   others. Its waits for a network last at most 40 s each, and the call ends once they took an
//!   hour in all, or at the eleventh 500 before that.
//!
//! Usage: retry_sim [first_seed] [count], as `bindings/zig/sim/engine.zig`.
const std = @import("std");
const engine_mod = @import("engine");

const Engine = engine_mod.Engine;
const OpHeader = engine_mod.OpHeader;

/// Sessions behind one provider in one world.
const sessions = 32;
/// 32 draws over 26 steps take about 19 values. Below 8 is a seed the waits ignore.
const min_distinct = 8;
/// Operations one engine may ask for before its wait, a fetch and two reads.
const max_ops = 8;
/// What a call may wait for a network in all, and at once: 32 s and its jitter.
const offline_ms = 3_600_000;
const offline_wait_ms = 40_000;
/// Requests of one offline call: 119 waits, 11 attempts, and room to report more.
const max_requests = 200;

/// One 429 and the smallest wait it allows. The jitter adds 0 to 25 percent, in 26 steps.
const Case = struct {
    head: []const u8,
    floor_ms: u64,
};

const cases = [_]Case{
    // The Retry-After of `tests/fixtures/zeptos/retry-429.json`.
    .{ .head = "content-type: application/json\nretry-after-ms: 1200\n", .floor_ms = 1200 },
    // The patient share at the first attempt of 10: 600,000 ms / 2^9, cut to whole ms.
    .{ .head = "content-type: application/json\nretry-after-ms: 1\n", .floor_ms = 1171 },
};
const body = "{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"Number" ++
    " of request tokens has exceeded your per-minute rate limit.\"}}";

const Lane = enum { claude, codex, generic };
const statuses = [_]u16{ 404, 408, 409, 429, 500, 501, 503, 505, 529 };
const verdicts = [_][]const u8{ "", "x-should-retry: true\n", "x-should-retry: false\n" };
const errors_count = 3 * statuses.len * verdicts.len * 2;

/// One error that a provider answers a model call with.
const Fault = struct { lane: Lane, status: u16, verdict: u8, quota: bool };

fn faultAt(index: u64) Fault {
    const i = index % errors_count;
    const rest = i / 6;
    return .{
        .lane = @fromBackingInt(@as(u2, @intCast(rest / statuses.len))),
        .status = statuses[rest % statuses.len],
        .verdict = @intCast(i / 2 % verdicts.len),
        .quota = i % 2 == 1,
    };
}

/// Whether the call ends at once. Messages and Responses obey the server's verdict. A status is
/// transient by the table of the lane's client otherwise.
fn ends(f: Fault) bool {
    if (f.lane != .generic and f.verdict != 0) return f.verdict == 2;
    if (f.status == 404) return true;
    return switch (f.lane) {
        .claude => false,
        .codex => f.quota,
        .generic => switch (f.status) {
            408, 409, 501, 505 => true,
            429 => f.quota,
            else => false,
        },
    };
}

/// What one engine asked of the host, oldest first.
const Host = struct {
    ops: [max_ops]OpHeader = undefined,
    len: u32 = 0,
    wait_ms: ?u64 = null,
    wait_id: u64 = 0,
    /// The run ended.
    ended: bool = false,
    failure: ?[]const u8 = null,

    fn onOp(ctx: ?*anyopaque, header: *const OpHeader, payload: []const u8) void {
        const h: *Host = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(header.id != 0);
        if (header.kind == .wait) {
            h.wait_id = header.id;
            h.wait_ms = std.fmt.parseInt(u64, payload, 10) catch {
                h.failure = "a wait's payload is not a number of milliseconds";
                return;
            };
            return;
        }
        if (h.len == max_ops) {
            h.failure = "the engine asked for more operations than a fetch and its body";
            return;
        }
        h.ops[h.len] = header.*;
        h.len += 1;
    }

    fn onEmit(ctx: ?*anyopaque, event: []const u8) void {
        const h: *Host = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(event.len > 0);
        if (std.mem.indexOf(u8, event, "\"run.failed\"") != null) h.ended = true;
    }
};

const Answer = struct { status: u16 = 429, head: []const u8, body: []const u8 = body };

/// The wait one engine asks for after the answer to its first call, or null when the run ended.
fn waitOf(
    gpa: std.mem.Allocator,
    seed: u32,
    lane: Lane,
    answer: Answer,
) error{ OutOfMemory, Failed }!?u64 {
    var host: Host = .{};
    const e = try open(gpa, &host, seed, lane);
    defer e.close();
    try serve(e, &host, answer);
    return host.wait_ms;
}

/// An engine with one prompt under way, whose first request waits in `host`.
fn open(
    gpa: std.mem.Allocator,
    host: *Host,
    seed: u32,
    lane: Lane,
) error{ OutOfMemory, Failed }!*Engine {
    const e = Engine.open(gpa, .{}, .{ .ctx = host, .op = Host.onOp, .emit = Host.onEmit }) catch
        return error.OutOfMemory;
    errdefer e.close();
    var buf: [256]u8 = undefined;
    const settings = std.fmt.bufPrint(
        &buf,
        "{{\"type\":\"settings\",\"workdir\":\"/w\",\"date\":\"2026-11-21\",\"session_id\":" ++
            "\"s1\",\"harness\":\"{t}\",\"retry_seed\":{d}}}",
        .{ lane, seed },
    ) catch unreachable;
    e.command(settings) catch return error.Failed;
    e.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}") catch
        return error.Failed;
    _ = e.poll();
    return e;
}

/// Answers the engine's request with `answer`, until the engine waits or ends the run.
fn serve(e: *Engine, host: *Host, answer: Answer) error{Failed}!void {
    std.debug.assert(host.wait_ms == null);
    std.debug.assert(!host.ended);
    var at: u32 = 0;
    var sent_body = false;
    while (host.wait_ms == null and !host.ended and host.failure == null) : (at += 1) {
        if (at >= host.len) return error.Failed;
        const op = host.ops[at];
        switch (op.kind) {
            .fetch => e.complete(op.id, answer.status, answer.head) catch return error.Failed,
            .read => {
                const bytes: []const u8 = if (sent_body) "" else answer.body;
                sent_body = true;
                e.complete(op.id, 0, bytes) catch return error.Failed;
            },
            else => {},
        }
        _ = e.poll();
    }
    if (host.failure != null) return error.Failed;
    std.debug.assert(host.ended != (host.wait_ms != null));
}

/// R13: a machine without a network, whose requests sometimes reach a server that answers 500.
fn runOffline(seed: u64) ?[]const u8 {
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = safe.deinit();
    var rng: std.Random.DefaultPrng = .init(seed);
    var host: Host = .{};
    const e = open(safe.allocator(), &host, @truncate(seed), .claude) catch
        return "an engine did not open";
    defer e.close();
    var away_ms: u64 = 0;
    var refused: u32 = 0;
    for (0..max_requests) |_| {
        const offline = rng.random().uintLessThan(u32, 16) != 0;
        refused += @intFromBool(!offline);
        const answer: Answer = .{ .status = if (offline) 3 else 500, .head = "" };
        serve(e, &host, answer) catch return "an engine neither waited nor ended (R13)";
        const wait = host.wait_ms orelse {
            if (offline and away_ms != offline_ms) return "a call gave up before its hour (R13)";
            if (!offline and refused != 11) return "a call gave up before 11 attempts (R1, R13)";
            return null;
        };
        if (offline) away_ms += wait;
        if (offline and wait > offline_wait_ms) return "an offline wait passed 40 s (R13)";
        if (away_ms > offline_ms) return "a call waited for a network past its hour (R13)";
        if (refused >= 11) return "a call made a twelfth attempt (R1, R13)";
        host.wait_ms = null;
        host.len = 0;
        e.complete(host.wait_id, 0, "") catch return "an engine refused its timer";
        _ = e.poll();
    }
    return "a call without a network did not end (R13)";
}

/// R11: the engine waits exactly when the lane's table says that the error is transient.
fn runFault(seed: u64, f: Fault) ?[]const u8 {
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = safe.deinit();
    var head: [96]u8 = undefined;
    const answer: Answer = .{
        .status = f.status,
        .head = std.fmt.bufPrint(&head, "content-type: application/json\n{s}", .{
            verdicts[f.verdict],
        }) catch unreachable,
        .body = if (f.quota)
            "{\"error\":{\"type\":\"insufficient_quota\",\"code\":\"insufficient_quota\"}}"
        else
            "{\"error\":{\"type\":\"api_error\",\"message\":\"try later\"}}",
    };
    const wait = waitOf(safe.allocator(), @truncate(seed), f.lane, answer) catch
        return "an engine neither waited nor ended after an HTTP error (R11)";
    if ((wait == null) == ends(f)) return null;
    std.debug.print("the {t} harness got HTTP {d}, {s} quota {}\n", .{
        f.lane, f.status, verdicts[f.verdict], f.quota,
    });
    return if (wait == null) "a transient error ended the call (R11)" else "a final error was retried (R11)";
}

fn runSeed(seed: u64) ?[]const u8 {
    for (cases) |case| if (runCase(seed, case)) |failure| return failure;
    for (0..2) |i| if (runFault(seed, faultAt(seed * 2 + i))) |failure| return failure;
    return runOffline(seed);
}

fn runCase(seed: u64, case: Case) ?[]const u8 {
    std.debug.assert(case.floor_ms > 0);
    std.debug.assert(case.head.len > 0);
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = safe.deinit();
    var rng: std.Random.DefaultPrng = .init(seed);
    const top_ms = case.floor_ms * 125 / 100;
    var waits: [sessions]u64 = undefined;
    for (&waits) |*wait| {
        const retry_seed = rng.random().int(u32);
        const asked = waitOf(safe.allocator(), retry_seed, .claude, .{ .head = case.head }) catch
            return "an engine asked for no wait after the 429";
        wait.* = asked orelse return "an engine ended the call after the 429";
        if (wait.* < case.floor_ms) return "a wait is shorter than its floor (R3)";
        if (wait.* > top_ms) return "a wait is longer than its jittered floor (R3)";
    }
    std.mem.sort(u64, &waits, {}, std.sort.asc(u64));
    var distinct: u32 = 1;
    for (waits[1..], waits[0 .. sessions - 1]) |b, a| distinct += @intFromBool(b != a);
    if (distinct < min_distinct) return "the sessions retry in lockstep: too few distinct waits";
    if (waits[sessions - 1] - waits[0] < case.floor_ms / 10) return "the waits span too little";
    totals.distinct += distinct;
    totals.span_ms += waits[sessions - 1] - waits[0];
    return null;
}

/// What every seed of a run measured, printed at the end.
var totals: struct { distinct: u64 = 0, span_ms: u64 = 0 } = .{};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const seeds = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 100;
    std.debug.assert(seeds > 0);
    for (first..first + seeds) |seed| {
        if (runSeed(seed)) |failure| {
            std.debug.print("retry sim: seed {d} failed: {s}\n", .{ seed, failure });
            std.process.exit(1);
        }
    }
    std.debug.print(
        "retry sim: {d} seeds from {d}, 0 failures, {d} sessions each, {d} distinct waits and " ++
            "a span of {d} ms on average per case\n",
        .{
            seeds,
            first,
            sessions,
            totals.distinct / (seeds * cases.len),
            totals.span_ms / (seeds * cases.len),
        },
    );
}
