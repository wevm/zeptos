//! Differential test of `src/core/turn.zig` against the executable model in
//! `specs/001-turn/lean/Turn.lean`, whose laws hold for every cap.
//!
//! Usage: turn_model_lab LEAN Turn.lean
//!
//! The cases are every sequence of at most 3 events under the smallest limits, and 6,000 seeded runs
//! of 60 events. A run draws its limits from 1 to 500 calls and 0 to 8 continuations, and three in
//! four of its events from the ones that its phase accepts, so runs reach the caps.
const std = @import("std");
const turn = @import("turn");
const lean = @import("lean");

const all = [_]turn.Event{
    .{ .start = .{} },
    .{ .start = .{ .stop = true } },
    .{ .start = .{ .schema = true } },
    .{ .start = .{ .schema = true, .stop = true } },
    .{ .reply = 0 },
    .{ .reply = 1 },
    .{ .reply = 3 },
    .cut_off,
    .model_failed,
    .tool_done,
    .output,
    .{ .held = false },
    .{ .held = true },
    .{ .stopped = false },
    .{ .stopped = true },
    .cancel,
    .yield,
};

const Lines = struct { cases: *std.Io.Writer, expected: *std.Io.Writer };

fn bit(b: bool) u8 {
    return if (b) '1' else '0';
}

fn writeEvent(w: *std.Io.Writer, event: turn.Event) !void {
    switch (event) {
        .start => |s| try w.print(" s{c}{c}", .{ bit(s.schema), bit(s.stop) }),
        .reply => |n| try w.print(" {d}", .{n}),
        .cut_off => try w.writeAll(" cut"),
        .model_failed => try w.writeAll(" fail"),
        .tool_done => try w.writeAll(" done"),
        .output => try w.writeAll(" output"),
        .held => |b| try w.print(" held{c}", .{bit(b)}),
        .stopped => |b| try w.print(" stopped{c}", .{bit(b)}),
        .cancel => try w.writeAll(" cancel"),
        .yield => try w.writeAll(" yield"),
    }
}

/// Steps the core and writes the event and the answer in the model's form.
fn step(lines: Lines, state: *turn.State, event: turn.Event) !void {
    const plan = turn.step(state, event);
    try writeEvent(lines.cases, event);
    try lines.expected.print("{t},{d},{d},{t},{c}{c}{c}{c},{d},{c}{c}{c}{c}{c}{c},{d} ", .{
        state.phase,       state.pending,     state.sent,          state.reason,
        bit(state.schema), bit(state.output), bit(state.enforced), bit(state.stop),
        state.continues,   bit(plan.send),    bit(plan.hold),      bit(plan.finished),
        bit(plan.enforce), bit(plan.stop),    bit(plan.yielded),   plan.run_tools,
    });
}

fn begin(lines: Lines, calls: u32, continues: u8) !turn.State {
    try lines.cases.print("{d} {d}", .{ calls, continues });
    return .{ .max_calls = calls, .max_continues = continues };
}

fn end(lines: Lines) !void {
    try lines.cases.writeByte('\n');
    try lines.expected.writeByte('\n');
}

/// An event that the phase accepts.
fn likely(random: std.Random, phase: turn.Phase) turn.Event {
    return switch (phase) {
        .queued => all[random.uintLessThan(u32, 4)],
        .calling => .{ .reply = random.uintAtMost(u16, 3) },
        .holding => .{ .held = random.boolean() },
        .stopping => .{ .stopped = random.uintLessThan(u32, 4) != 0 },
        .tools => if (random.uintLessThan(u32, 8) == 0) .output else .tool_done,
        else => .tool_done,
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    const lines: Lines = .{ .cases = &cases.writer, .expected = &expected.writer };

    for (all) |a| for (all) |b| for (all) |c| {
        var state = try begin(lines, 2, 1);
        for ([_]turn.Event{ a, b, c }) |event| try step(lines, &state, event);
        try end(lines);
    };

    var rng: std.Random.DefaultPrng = .init(20261225);
    const random = rng.random();
    for (0..6000) |_| {
        const calls = if (random.boolean()) random.intRangeAtMost(u32, 1, 6) else 500;
        var state = try begin(lines, calls, random.uintAtMost(u8, 8));
        for (0..60) |_| {
            const event = if (random.uintLessThan(u32, 4) == 0)
                all[random.uintLessThan(u32, all.len)]
            else
                likely(random, state.phase);
            try step(lines, &state, event);
            // An ended run answers nothing more, and the short cases cover that.
            if (state.terminal() and random.boolean()) break;
        }
        try end(lines);
    }
    try model.compare(arena, init.io, .{ .cases = cases.written(), .expected = expected.written() });
}
