//! Differential test of `bindings/zig/core/inbox.zig` against the executable model in
//! `specs/008-inbox/lean/Inbox.lean`, whose laws hold for every limit and every run.
//!
//! Usage: inbox_model_lab LEAN Inbox.lean
//!
//! The cases are every sequence of at most 3 events under a limit of 1, and 8,000 seeded runs of
//! up to 60 events under limits from 1 to 64. Three in four events of a run are ones that the
//! role accepts, so runs own, claim many messages and release.
const std = @import("std");
const inbox = @import("inbox");
const lean = @import("lean");

const all = [_]inbox.Event{
    .{ .lease = .{ .acquired = true, .mine = .queued } },
    .{ .lease = .{ .acquired = true, .mine = .claimed } },
    .{ .lease = .{ .acquired = false, .mine = .queued } },
    .{ .lease = .{ .acquired = false, .mine = .claimed } },
    .{ .held = .{ .unclaimed = 0 } },
    .{ .held = .{ .unclaimed = 1 } },
    .{ .poll = .{ .answered = false } },
    .{ .poll = .{ .answered = true } },
    .{ .listed = &.{} },
    .{ .listed = &.{7} },
    .{ .listed = &.{ 9, 4, 6 } },
    .{ .handle = .{ .own = true, .known = false } },
    .{ .handle = .{ .own = true, .known = true } },
    .{ .handle = .{ .own = false, .known = false } },
    .{ .handle = .{ .own = false, .known = true } },
    .answered,
    .stranded,
    .{ .quiet = .{ .unclaimed = 0 } },
    .{ .quiet = .{ .unclaimed = 1 } },
    .stopped,
};

const Lines = struct { cases: *std.Io.Writer, expected: *std.Io.Writer };

fn bit(b: bool) u8 {
    return if (b) '1' else '0';
}

fn writeEvent(w: *std.Io.Writer, event: inbox.Event) !void {
    switch (event) {
        .lease => |l| try w.print(" lease:{c}:{c}", .{
            bit(l.acquired), @as(u8, if (l.mine == .claimed) 'c' else 'q'),
        }),
        .held => |h| try w.print(" held:{d}", .{h.unclaimed}),
        .poll => |p| try w.print(" poll:{c}", .{bit(p.answered)}),
        .listed => |seqs| {
            try w.writeAll(" listed:");
            for (seqs, 0..) |seq, i| try w.print("{s}{d}", .{ if (i == 0) "" else ",", seq });
        },
        .handle => |h| try w.print(" handle:{c}:{c}", .{ bit(h.own), bit(h.known) }),
        .answered => try w.writeAll(" answered"),
        .quiet => |q| try w.print(" quiet:{d}", .{q.unclaimed}),
        .stopped => try w.writeAll(" stopped"),
        .stranded => try w.writeAll(" stranded"),
    }
}

/// Steps the core and writes the event and the answer in the model's form.
fn step(lines: Lines, state: *inbox.State, event: inbox.Event) !void {
    const plan = inbox.step(state, event);
    try writeEvent(lines.cases, event);
    const w = lines.expected;
    switch (plan) {
        .claim => |seq| try w.print("claim{d}", .{seq}),
        else => try w.print("{t}", .{plan}),
    }
    try w.print(",{t},{d},{c}{c} ", .{
        state.role, state.active, bit(state.served), bit(state.lost),
    });
}

fn begin(lines: Lines, limit: u32) !inbox.State {
    try lines.cases.print("{d}", .{limit});
    return .{ .limit = limit };
}

fn end(lines: Lines) !void {
    try lines.cases.writeByte('\n');
    try lines.expected.writeByte('\n');
}

/// An event that the role accepts, with a list of up to 8 messages in any order.
fn likely(random: std.Random, state: *const inbox.State, seqs: *[8]inbox.Seq) inbox.Event {
    switch (state.role) {
        .idle => return if (random.boolean())
            .{ .held = .{ .unclaimed = random.uintAtMost(u32, state.limit) } }
        else
            .{ .lease = .{ .acquired = random.boolean() } },
        .waiting => return switch (random.uintLessThan(u32, 5)) {
            4 => .stranded,
            0 => .{ .poll = .{ .answered = true } },
            1 => .{ .poll = .{ .answered = false } },
            else => .{ .lease = .{
                .acquired = random.boolean(),
                .mine = random.enumValue(inbox.Mine),
            } },
        },
        .owning => switch (random.uintLessThan(u32, 8)) {
            0...2 => {
                for (seqs) |*seq| seq.* = random.uintAtMost(inbox.Seq, 1_000_000);
                return .{ .listed = seqs[0..random.uintAtMost(u32, 8)] };
            },
            3 => return .{ .handle = .{ .own = false, .known = random.boolean() } },
            4 => return .{ .handle = .{ .own = true, .known = random.boolean() } },
            5, 6 => return .answered,
            else => return .{ .quiet = .{ .unclaimed = random.uintAtMost(u32, 1) } },
        },
        .done => return .stopped,
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    const lines: Lines = .{ .cases = &cases.writer, .expected = &expected.writer };

    for (all) |a| for (all) |b| for (all) |c| {
        var state = try begin(lines, 1);
        for ([_]inbox.Event{ a, b, c }) |event| try step(lines, &state, event);
        try end(lines);
    };

    var rng: std.Random.DefaultPrng = .init(20261225);
    const random = rng.random();
    for (0..8000) |_| {
        var state = try begin(lines, random.intRangeAtMost(u32, 1, 64));
        for (0..60) |_| {
            var seqs: [8]inbox.Seq = undefined;
            const event = if (random.uintLessThan(u32, 4) == 0)
                all[random.uintLessThan(u32, all.len)]
            else
                likely(random, &state, &seqs);
            try step(lines, &state, event);
            // An ended process answers nothing more, and the short cases cover that.
            if (state.role == .done) break;
        }
        try end(lines);
    }
    try model.compare(arena, init.io, .{
        .cases = cases.written(),
        .expected = expected.written(),
    });
}
