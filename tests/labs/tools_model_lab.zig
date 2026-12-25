//! Differential test of `src/core/tools.zig` against the executable model in
//! `specs/002-tools/lean/Tools.lean`, whose laws hold for every number of calls.
//!
//! Usage: tools_model_lab LEAN Tools.lean
//!
//! The cases are every sequence of 4 events for a reply of one call and of 3 for two calls, for
//! every choice of gated and safe calls, and 4,000 seeded runs. A run draws 1 to 64 calls, and three in four of its events answer an open call, so
//! wide replies finish. The rest name any call or one past the end, late or twice.
const std = @import("std");
const tools = @import("tools");
const lean = @import("lean");

/// The default of `Limits.tool_calls`.
const most_calls = 64;

const Lines = struct { cases: *std.Io.Writer, expected: *std.Io.Writer };

fn bit(b: bool) u8 {
    return if (b) '1' else '0';
}

fn writeEvent(w: *std.Io.Writer, event: tools.Event) !void {
    switch (event) {
        .start => try w.writeAll(" start"),
        .cancel => try w.writeAll(" cancel"),
        .permitted => |p| try w.print(" {c}{d}", .{ @as(u8, if (p.allowed) 'a' else 'd'), p.index }),
        .ran => |r| try w.print(" {c}{d}", .{ @as(u8, if (r.ok) 'o' else 'f'), r.index }),
    }
}

/// Steps the core and writes the event and the answer in the model's form.
fn step(lines: Lines, reply: *tools.Reply, event: tools.Event) !void {
    const plan = tools.step(reply, event);
    try writeEvent(lines.cases, event);
    const w = lines.expected;
    for (reply.calls) |call| try w.print("{c}{c}", .{
        @as(u8, switch (call.phase) {
            .waiting => 'w',
            .permitting => 'p',
            .running => 'r',
            .done => 'd',
        }),
        @as(u8, switch (call.outcome) {
            .none => '-',
            .ok => 'o',
            .failed => 'f',
            .denied => 'd',
            .interrupted => 'i',
        }),
    });
    try w.print(",{d},{d},{d},{d},", .{
        reply.batch_start, reply.batch_end, plan.started_begin, plan.started_end,
    });
    if (plan.run) |i| try w.print("{d}", .{i}) else try w.writeByte('-');
    try w.print(",{c}{c}{c}{c} ", .{
        bit(reply.started), bit(reply.cancelled), bit(reply.finished), bit(plan.finished),
    });
}

/// The bits of a reply's calls: which ask for a permit and which only read.
const Kinds = struct { gated: u64, safe: u64 };

fn begin(lines: Lines, calls: []tools.Call, parallel: bool, kinds: Kinds) !tools.Reply {
    std.debug.assert(calls.len > 0);
    std.debug.assert(calls.len <= most_calls);
    try lines.cases.print("{c} ", .{bit(parallel)});
    for (calls, 0..) |*call, i| {
        call.* = .{
            .gated = kinds.gated >> @intCast(i) & 1 == 1,
            .safe = kinds.safe >> @intCast(i) & 1 == 1,
        };
        try lines.cases.writeByte(bit(call.gated) + 2 * @as(u8, @intFromBool(call.safe)));
    }
    return .init(calls, parallel);
}

fn end(lines: Lines) !void {
    try lines.cases.writeByte('\n');
    try lines.expected.writeByte('\n');
}

/// Event `k` of the ones a reply of `n` calls may meet, one index past the end included.
fn eventAt(k: u32, n: u16) tools.Event {
    if (k == 0) return .start;
    if (k == 1) return .cancel;
    const index: u16 = @intCast((k - 2) / 4);
    std.debug.assert(index <= n);
    return switch ((k - 2) % 4) {
        0 => .{ .permitted = .{ .index = index, .allowed = true } },
        1 => .{ .permitted = .{ .index = index, .allowed = false } },
        2 => .{ .ran = .{ .index = index, .ok = true } },
        else => .{ .ran = .{ .index = index, .ok = false } },
    };
}

fn eventCount(n: u16) u32 {
    return 2 + 4 * (@as(u32, n) + 1);
}

/// Every sequence of `depth` events for replies of `n` calls.
fn exhaust(lines: Lines, n: u16, depth: u32) !void {
    const kinds = eventCount(n);
    var sequences: u32 = 1;
    for (0..depth) |_| sequences *= kinds;
    const flags = @as(u32, 1) << @intCast(n);
    for ([_]bool{ false, true }) |parallel| for (0..flags * flags) |shape| {
        const chosen: Kinds = .{ .gated = shape % flags, .safe = shape / flags };
        for (0..sequences) |sequence| {
            var calls: [most_calls]tools.Call = undefined;
            var reply = try begin(lines, calls[0..n], parallel, chosen);
            var rest = sequence;
            for (0..depth) |_| {
                try step(lines, &reply, eventAt(@intCast(rest % kinds), n));
                rest /= kinds;
            }
            try end(lines);
        }
    };
}

/// An answer to an open call, drawn from a random call on.
fn likely(random: std.Random, reply: *const tools.Reply) tools.Event {
    if (!reply.started) return .start;
    const n = reply.calls.len;
    const from = random.uintLessThan(u64, n);
    for (0..n) |k| {
        const index: u16 = @intCast((from + k) % n);
        switch (reply.calls[index].phase) {
            .permitting => return .{
                .permitted = .{ .index = index, .allowed = random.uintLessThan(u32, 4) != 0 },
            },
            .running => return .{ .ran = .{ .index = index, .ok = random.boolean() } },
            .waiting, .done => {},
        }
    }
    return .cancel;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    const lines: Lines = .{ .cases = &cases.writer, .expected = &expected.writer };

    try exhaust(lines, 1, 4);
    try exhaust(lines, 2, 3);

    var rng: std.Random.DefaultPrng = .init(20261225);
    const random = rng.random();
    for (0..4000) |run| {
        // One run in twenty is as wide as a reply may be.
        const n: u16 = if (run % 20 == 0) most_calls else random.intRangeAtMost(u16, 1, 8);
        var calls: [most_calls]tools.Call = undefined;
        var reply = try begin(lines, calls[0..n], random.boolean(), .{
            .gated = random.int(u64),
            // Three calls in four only read, so batches of several calls are common.
            .safe = random.int(u64) | random.int(u64),
        });
        for (0..@as(u32, n) * 3 + 4) |_| {
            const stray = random.uintLessThan(u32, 4) == 0;
            var event = if (stray) eventAt(random.uintLessThan(u32, eventCount(n)), n) else likely(random, &reply);
            // A cancel ends the run, so only a few draws take it.
            if (event == .cancel and !reply.finished and random.uintLessThan(u32, 8) != 0)
                event = likely(random, &reply);
            try step(lines, &reply, event);
            if (reply.finished and random.boolean()) break;
        }
        try end(lines);
    }
    try model.compare(arena, init.io, .{ .cases = cases.written(), .expected = expected.written() });
}
