//! Differential test of `src/core/queue.zig` against the executable model in
//! `specs/004-queue/lean/Queue.lean`, whose laws hold for every capacity.
//!
//! Usage: queue_model_lab LEAN Queue.lean
//!
//! The cases are every sequence of 4 events over three requests under the smallest limits, and
//! 3,000 seeded runs of 80 events. A run draws both limits from 1 to `max_limit`, and most of its
//! commands name a request that waits. An event that `step` asserts cannot happen is left out: a
//! send of a request that waits or runs, and a completed turn with an unread steer.
const std = @import("std");
const queue = @import("queue");
const lean = @import("lean");

const all = [_]queue.Event{
    .{ .send = .{ .id = 1 } },
    .{ .send = .{ .id = 2 } },
    .{ .send = .{ .id = 3, .steer = true } },
    .{ .resend = .{ .id = 1 } },
    .{ .resend = .{ .id = 2, .steer = true } },
    .{ .steer = 1 },
    .{ .move = .{ .id = 1, .before = null } },
    .{ .move = .{ .id = 2, .before = 1 } },
    .{ .cancel = 1 },
    .start,
    .next_call,
    .hold,
    .{ .end = .completed },
    .{ .end = .failed },
};

const Lines = struct { cases: *std.Io.Writer, expected: *std.Io.Writer };

fn writeEvent(w: *std.Io.Writer, event: queue.Event) !void {
    switch (event) {
        .send => |s| try w.print(" {c}{d}", .{ @as(u8, if (s.steer) 'S' else 's'), s.id }),
        .resend => |s| try w.print(" {c}{d}", .{ @as(u8, if (s.steer) 'R' else 'r'), s.id }),
        .steer => |id| try w.print(" t{d}", .{id}),
        .move => |m| if (m.before) |b| try w.print(" m{d},{d}", .{ m.id, b }) else try w.print(" m{d},-", .{m.id}),
        .cancel => |id| try w.print(" c{d}", .{id}),
        .start => try w.writeAll(" g"),
        .next_call => try w.writeAll(" n"),
        .hold => try w.writeAll(" h"),
        .end => |outcome| try w.print(" e{d}", .{@backingInt(outcome)}),
    }
}

fn writeIds(w: *std.Io.Writer, ids: []const queue.Id) !void {
    for (ids, 0..) |id, i| try w.print("{s}{d}", .{ if (i == 0) "" else ",", id });
}

fn valid(state: *const queue.State, event: queue.Event) bool {
    return switch (event) {
        .send => |s| !waits(state, s.id) and (state.turn == .idle or state.running != s.id),
        .end => |outcome| outcome != .completed or state.pending == 0,
        else => true,
    };
}

fn waits(state: *const queue.State, id: queue.Id) bool {
    return std.mem.indexOfScalar(queue.Id, state.queue[0..state.queued], id) != null;
}

/// Steps the core and writes the event and the answer in the model's form.
fn step(lines: Lines, state: *queue.State, event: queue.Event) !void {
    if (!valid(state, event)) return;
    const plan = queue.step(state, event);
    try writeEvent(lines.cases, event);
    const w = lines.expected;
    try w.print("{t}", .{plan});
    switch (plan) {
        .start => |id| try w.print(":{d}", .{id}),
        .read => |ids| {
            try w.writeByte(':');
            try writeIds(w, ids);
        },
        else => {},
    }
    const running = if (state.turn == .idle) 0 else state.running;
    try w.print("|{t}|{d}|{d}|", .{ state.turn, running, state.taken });
    try writeIds(w, state.queue[0..state.queued]);
    try w.writeByte('|');
    try writeIds(w, state.steers[0..state.pending]);
    try w.writeByte(' ');
}

fn begin(lines: Lines, limit: u8, steer_limit: u8) !queue.State {
    try lines.cases.print("{d} {d}", .{ limit, steer_limit });
    return .{ .limit = limit, .steer_limit = steer_limit };
}

fn end(lines: Lines) !void {
    try lines.cases.writeByte('\n');
    try lines.expected.writeByte('\n');
}

const Run = struct {
    random: std.Random,
    /// The next id that no request has.
    next: queue.Id = 1,

    fn known(r: *Run, state: *const queue.State) queue.Id {
        if (state.queued > 0 and r.random.uintLessThan(u32, 8) != 0)
            return state.queue[r.random.uintLessThan(u8, state.queued)];
        return r.random.uintLessThan(queue.Id, r.next + 1);
    }

    fn event(r: *Run, state: *const queue.State) queue.Event {
        return switch (r.random.uintLessThan(u32, 16)) {
            0...6 => send: {
                defer r.next += 1;
                break :send .{ .send = .{ .id = r.next, .steer = r.random.boolean() } };
            },
            7 => .{ .resend = .{ .id = r.known(state), .steer = r.random.boolean() } },
            8, 9 => .{ .steer = r.known(state) },
            10, 11 => .{ .move = .{
                .id = r.known(state),
                .before = if (r.random.uintLessThan(u32, 3) == 0) null else r.known(state),
            } },
            12 => .{ .cancel = r.known(state) },
            13 => .start,
            14 => if (r.random.boolean()) .next_call else .hold,
            else => if (r.random.boolean()) .start else .{ .end = r.random.enumValue(queue.Outcome) },
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    const lines: Lines = .{ .cases = &cases.writer, .expected = &expected.writer };

    for (all) |a| for (all) |b| for (all) |c| for (all) |d| {
        var state = try begin(lines, 2, 1);
        for ([_]queue.Event{ a, b, c, d }) |event| try step(lines, &state, event);
        try end(lines);
    };

    var rng: std.Random.DefaultPrng = .init(20261225);
    var full: u32 = 0;
    var capped: u32 = 0;
    for (0..3000) |_| {
        var run: Run = .{ .random = rng.random() };
        const small = run.random.boolean();
        const most: u8 = if (small) 4 else queue.max_limit;
        var state = try begin(lines, run.random.intRangeAtMost(u8, 1, most), run.random.intRangeAtMost(u8, 1, most));
        for (0..80) |_| try step(lines, &state, run.event(&state));
        try end(lines);
        full += @intFromBool(state.queued == state.limit);
        capped += @intFromBool(state.taken == state.steer_limit);
    }
    // The runs reach both caps, or they do not test them.
    std.debug.assert(full > 100);
    std.debug.assert(capped > 100);
    try model.compare(arena, init.io, .{ .cases = cases.written(), .expected = expected.written() });
}
