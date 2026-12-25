//! Differential test of `src/core/follow.zig` against the executable model in
//! `specs/009-follow/lean/Follow.lean`, whose laws hold for every number of inputs.
//!
//! Usage: follow_model_lab LEAN Follow.lean
//!
//! The cases are every sequence of 3 events after one submit, and 8,000 seeded runs of up to 120
//! events under limits from 1 to 64. Three in four events of a run follow from the state, so inputs
//! are sent, lost, refused, admitted, shown and dropped, and some runs fill the list.
const std = @import("std");
const follow = @import("follow");
const lean = @import("lean");

const assert = std.debug.assert;

const all = [_]follow.Event{
    .{ .submit = 2 },
    .{ .restore = .{ .id = 2, .fresh = false } },
    .{ .lease = .{ .holding = true } },
    .{ .lease = .{ .holding = false } },
    look(.{}),
    look(.{ .unclaimed = 1 }),
    look(.{ .live = true }),
    look(.{ .cut = true }),
    look(.{ .unclaimed = 1, .current = false }),
    .{ .sent = .{ .id = 1, .seq = 5 } },
    .{ .direct = 1 },
    .{ .denied = 1 },
    .{ .withdraw = 1 },
    .{ .message = .{ .seq = 5, .status = .queued, .ended = false } },
    .{ .message = .{ .seq = 5, .status = .claimed, .ended = false } },
    .{ .message = .{ .seq = 5, .status = .claimed, .ended = true } },
    .{ .message = .{ .seq = 5, .status = .admitted, .ended = false } },
    .{ .message = .{ .seq = 5, .status = .refused, .ended = false } },
    .{ .shown = 1 },
    .{ .dropped = 1 },
    .{ .rows = .{ .from = 0, .count = 2 } },
    .{ .rows = .{ .from = 1, .count = 2 } },
    .{ .copied = 1 },
};

const Look = struct {
    unclaimed: u32 = 0,
    live: bool = false,
    cut: bool = false,
    current: bool = true,
};

fn look(now: Look) follow.Event {
    return .{ .next = .{
        .unclaimed = now.unclaimed,
        .limit = 1,
        .live = now.live,
        .cut = now.cut,
        .current = now.current,
    } };
}

const Lines = struct { cases: *std.Io.Writer, expected: *std.Io.Writer };

fn bit(b: bool) u8 {
    return if (b) '1' else '0';
}

fn writeEvent(w: *std.Io.Writer, event: follow.Event) !void {
    switch (event) {
        .restore => |r| try w.print(" restore:{d}:{c}", .{ r.id, bit(r.fresh) }),
        .lease => |l| try w.print(" lease:{c}", .{bit(l.holding)}),
        .next => |n| try w.print(" next:{d}:{d}:{c}:{c}:{c}", .{
            n.unclaimed, n.limit, bit(n.live), bit(n.cut), bit(n.current),
        }),
        .sent => |s| try w.print(" sent:{d}:{d}", .{ s.id, s.seq }),
        .message => |m| try w.print(" message:{d}:{c}:{c}", .{
            m.seq, @tagName(m.status)[0], bit(m.ended),
        }),
        .rows => |r| try w.print(" rows:{d}:{d}", .{ r.from, r.count }),
        inline .submit, .direct, .denied, .withdraw, .shown, .dropped, .copied => |n, kind| {
            try w.print(" {t}:{d}", .{ kind, n });
        },
    }
}

/// Steps the core and writes the event and the answer in the model's form.
fn step(lines: Lines, state: *follow.State, event: follow.Event) !follow.Plan {
    const plan = follow.step(state, event);
    try writeEvent(lines.cases, event);
    const w = lines.expected;
    switch (plan) {
        .none, .pending_full, .wake => try w.print("{t}", .{plan}),
        .copy => |c| try w.print("copy{d}", .{c.skip}),
        inline else => |n, kind| try w.print("{t}{d}", .{ kind, n }),
    }
    try w.print(",{c},{d}", .{ bit(state.holding), state.copied });
    for (state.pending()) |e| {
        try w.print("[{d},{c}{c}{c}{c}{c},", .{
            e.id, bit(e.fresh), bit(e.admitting), bit(e.sending), bit(e.admitted), bit(e.shown),
        });
        if (e.sent) |seq| try w.print("{d}]", .{seq}) else try w.writeAll("-]");
    }
    try w.writeByte(' ');
    return plan;
}

fn begin(lines: Lines, limit: u32) !follow.State {
    try lines.cases.print("{d}", .{limit});
    return .{ .limit = limit };
}

fn end(lines: Lines) !void {
    try lines.cases.writeByte('\n');
    try lines.expected.writeByte('\n');
}

/// Whether a host can report the event. New ids are past every earlier one, and the core asserts so.
fn possible(state: *const follow.State, event: follow.Event) bool {
    const id = switch (event) {
        .submit => |id| id,
        .restore => |r| r.id,
        else => return true,
    };
    const entries = state.pending();
    return entries.len == 0 or entries[entries.len - 1].id < id;
}

/// A run of one device: the ids and positions that its next events use.
const Run = struct {
    random: std.Random,
    next_id: u64 = 1,
    next_seq: u64 = 1,

    fn event(run: *Run, state: *const follow.State) follow.Event {
        const random = run.random;
        const entries = state.pending();
        if (entries.len == 0 or random.uintLessThan(u32, 6) == 0) {
            run.next_id += 1;
            return if (random.uintLessThan(u32, 8) == 0)
                .{ .restore = .{ .id = run.next_id, .fresh = random.boolean() } }
            else
                .{ .submit = run.next_id };
        }
        // Mostly the oldest inputs, whose messages are on their way.
        const last = if (random.uintLessThan(u32, 4) == 0) entries.len - 1 else 0;
        const e = entries[random.uintAtMost(usize, last)];
        if (e.sending and random.boolean()) {
            run.next_seq += 1;
            return .{ .sent = .{ .id = e.id, .seq = run.next_seq } };
        }
        if (e.admitted and e.shown) return .{ .dropped = e.id };
        return switch (random.uintLessThan(u32, 8)) {
            0 => .{ .lease = .{ .holding = random.boolean() } },
            1 => if (e.admitting and random.boolean())
                .{ .direct = e.id }
            else if (random.boolean())
                .{ .denied = e.id }
            else
                .{ .withdraw = e.id },
            2 => .{ .shown = e.id },
            3 => .{ .rows = .{
                .from = state.copied -| random.uintAtMost(u32, 3) + random.uintAtMost(u32, 2),
                .count = random.uintAtMost(u32, 5),
            } },
            4 => .{ .copied = state.copied + random.uintAtMost(u32, 3) },
            5 => if (e.sent) |seq| .{ .message = .{
                .seq = seq,
                .status = random.enumValue(follow.Status),
                .ended = random.boolean(),
            } } else look(.{}),
            else => look(.{
                .unclaimed = random.uintAtMost(u32, 1),
                .live = random.boolean(),
                .cut = random.boolean(),
                .current = random.boolean(),
            }),
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    const lines: Lines = .{ .cases = &cases.writer, .expected = &expected.writer };

    for (all) |a| for (all) |b| for (all) |c| {
        var state = try begin(lines, 2);
        _ = try step(lines, &state, .{ .submit = 1 });
        for ([_]follow.Event{ a, b, c }) |event| {
            if (possible(&state, event)) _ = try step(lines, &state, event);
        }
        try end(lines);
    };

    var rng: std.Random.DefaultPrng = .init(20261225);
    const random = rng.random();
    for (0..8000) |_| {
        const limit = if (random.boolean()) random.intRangeAtMost(u32, 1, 4) else 64;
        var state = try begin(lines, limit);
        var run: Run = .{ .random = random };
        for (0..random.intRangeAtMost(u32, 1, 120)) |_| {
            _ = try step(lines, &state, run.event(&state));
            assert(state.count <= follow.max_pending);
        }
        // Past the limit, and past the most a device keeps.
        if (random.uintLessThan(u32, 40) == 0) for (0..66) |_| {
            run.next_id += 1;
            const event: follow.Event = if (random.boolean())
                .{ .submit = run.next_id }
            else
                .{ .restore = .{ .id = run.next_id, .fresh = true } };
            _ = try step(lines, &state, event);
        };
        try end(lines);
    }
    try model.compare(arena, init.io, .{
        .cases = cases.written(),
        .expected = expected.written(),
    });
}
