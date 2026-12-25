//! Differential test of `src/core/delegate.zig` against the executable model in
//! `specs/012-delegate/lean/Delegate.lean`, whose laws hold for any files and any number of crashes.
//!
//! Usage: delegate_model_lab LEAN Delegate.lean
//!
//! The cases are every sequence of up to 4 events and 2,000 seeded runs of 40. In a run three
//! events in four are the one the phase waits for, so runs cross the call's end many times.
const std = @import("std");
const delegate = @import("delegate");
const lean = @import("lean");

const names = [_][]const u8{
    "pass",
    "stored_intent",
    "replied",
    "stored_result",
    "answered",
    "committed",
    "conflict",
    "restarted_none",
    "restarted_ok",
    "restarted_conflict",
};

fn event(n: u32) delegate.Event {
    return switch (n) {
        0 => .pass,
        1 => .stored_intent,
        2 => .replied,
        3 => .stored_result,
        4 => .answered,
        5 => .{ .applied = .committed },
        6 => .{ .applied = .conflict },
        7 => .{ .restarted = .{} },
        8 => .{ .restarted = .{ .settled = .ok } },
        9 => .{ .restarted = .{ .settled = .conflict } },
        else => unreachable,
    };
}

const Out = struct {
    cases: *std.Io.Writer,
    expected: *std.Io.Writer,

    fn step(out: Out, state: *delegate.State, n: u32) !void {
        const plan = delegate.step(state, event(n));
        try out.cases.print("{s} ", .{names[n]});
        switch (plan) {
            .settle => |outcome| try out.expected.print("settle {t}", .{outcome}),
            else => try out.expected.print("{t}", .{plan}),
        }
        const s = state.*;
        try out.expected.print(" {t} {t} {t};", .{ s.phase, s.outcome, s.stored });
    }

    fn line(out: Out) !void {
        try out.cases.writeByte('\n');
        try out.expected.writeByte('\n');
    }
};

/// The events that the phase waits for, or a restart once the call ended.
fn due(random: std.Random, phase: delegate.Phase) u32 {
    return switch (phase) {
        .idle => 0,
        .based => 1,
        .sent => 2,
        .ran => 3,
        .saved => 5 + random.uintLessThan(u32, 2),
        .landed, .unknown => 7 + random.uintLessThan(u32, 3),
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    const out: Out = .{ .cases = &cases.writer, .expected = &expected.writer };
    for (0..10_000) |n| {
        var state: delegate.State = .{};
        for ([_]u32{ 1000, 100, 10, 1 }) |place|
            try out.step(&state, @intCast(n / place % names.len));
        try out.line();
    }
    var rng: std.Random.DefaultPrng = .init(20261225);
    const random = rng.random();
    for (0..2000) |_| {
        var state: delegate.State = .{};
        for (0..40) |_| {
            const stray = random.uintLessThan(u32, 4) == 0;
            const n = if (stray) random.uintLessThan(u32, names.len) else due(random, state.phase);
            try out.step(&state, n);
        }
        try out.line();
    }
    try model.compare(arena, init.io, .{ .cases = cases.written(), .expected = expected.written() });
}
