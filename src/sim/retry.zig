//! Deterministic simulation of many sessions retrying one 429 (`src/core/retry.zig` through
//! `src/engine.zig`), one seed per run.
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
//!
//! Usage: retry_sim [first_seed] [count], as `src/sim/engine.zig`.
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

/// What one engine asked of the host, oldest first.
const Host = struct {
    ops: [max_ops]OpHeader = undefined,
    len: u32 = 0,
    wait_ms: ?u64 = null,
    failure: ?[]const u8 = null,

    fn onOp(ctx: ?*anyopaque, header: *const OpHeader, payload: []const u8) void {
        const h: *Host = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(header.id != 0);
        if (header.kind == .wait) {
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
        _ = ctx;
        std.debug.assert(event.len > 0);
    }
};

/// The wait one engine asks for after the 429, or the reason it asked for none.
fn waitOf(
    gpa: std.mem.Allocator,
    seed: u32,
    head: []const u8,
) error{ OutOfMemory, Failed }!u64 {
    var host: Host = .{};
    const e = Engine.open(gpa, .{}, .{ .ctx = &host, .op = Host.onOp, .emit = Host.onEmit }) catch
        return error.OutOfMemory;
    defer e.close();
    var buf: [256]u8 = undefined;
    const settings = std.fmt.bufPrint(
        &buf,
        "{{\"type\":\"settings\",\"workdir\":\"/w\",\"date\":\"2026-11-21\",\"session_id\":" ++
            "\"s1\",\"retry_seed\":{d}}}",
        .{seed},
    ) catch unreachable;
    e.command(settings) catch return error.Failed;
    e.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}") catch
        return error.Failed;
    _ = e.poll();
    var at: u32 = 0;
    var sent_body = false;
    while (host.wait_ms == null and host.failure == null) : (at += 1) {
        if (at >= host.len) return error.Failed;
        const op = host.ops[at];
        switch (op.kind) {
            .fetch => e.complete(op.id, 429, head) catch return error.Failed,
            .read => {
                const bytes: []const u8 = if (sent_body) "" else body;
                sent_body = true;
                e.complete(op.id, 0, bytes) catch return error.Failed;
            },
            else => {},
        }
        _ = e.poll();
    }
    std.debug.assert(host.failure == null or host.wait_ms == null);
    return host.wait_ms orelse error.Failed;
}

fn runSeed(seed: u64) ?[]const u8 {
    for (cases) |case| if (runCase(seed, case)) |failure| return failure;
    return null;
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
        wait.* = waitOf(safe.allocator(), retry_seed, case.head) catch |err| return switch (err) {
            error.OutOfMemory => "out of memory",
            error.Failed => "an engine asked for no wait after the 429",
        };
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
