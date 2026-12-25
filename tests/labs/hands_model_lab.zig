//! Differential test of `src/core/hands.zig` against the executable model in
//! `specs/011-hands/lean/Hands.lean`, whose laws hold for any number of calls and faults.
//!
//! Usage: hands_model_lab LEAN Hands.lean
//!
//! The cases are 1,500 seeded runs of 80 events over 1 to 4 calls. One in six events drops the
//! connection, connects, or restarts the hand, and one in six answers a call in a phase that does
//! not wait for it. The rest carry a call forward, so runs reach every phase after many faults.
const std = @import("std");
const hands = @import("hands");
const lean = @import("lean");

const max_calls = 4;

const Run = struct {
    random: std.Random,
    state: *hands.State,
    cases: *std.Io.Writer,
    expected: *std.Io.Writer,
    seen: *std.EnumSet(hands.Phase),

    fn step(self: Run) !void {
        const x = self.random.uintLessThan(u32, @intCast(self.state.calls.len));
        const plan: hands.Plan = switch (self.random.uintLessThan(u32, 12)) {
            0, 1 => switch (self.random.uintLessThan(u32, 3)) {
                0 => try self.event(.dropped),
                1 => try self.event(.{ .connected = self.state.runtime + 1 }),
                else => try self.event(.{ .connected = self.state.runtime }),
            },
            2, 3 => try self.event(self.stray(x)),
            else => try self.forward(x),
        };
        try self.answered(plan);
    }

    /// The move that the call's phase waits for.
    fn forward(self: Run, x: u32) !hands.Plan {
        if (!self.state.up) return self.event(.{ .connected = self.state.runtime });
        const c = self.state.calls[x];
        return switch (c.phase) {
            .new => self.event(.{ .admit = x }),
            .recording => self.event(.{ .recorded = x }),
            .replied => self.event(.{ .stored = x }),
            .sent => if (c.conn != self.state.conn)
                self.act(x)
            else
                self.event(.{ .reply = .{
                    .id = hands.id(x),
                    .reply = if (self.random.boolean()) .value else .not_received,
                } }),
            else => self.act(x),
        };
    }

    /// An event in any phase, and a reply under any id from 0 to one past the last.
    fn stray(self: Run, x: u32) hands.Event {
        return switch (self.random.uintLessThan(u32, 5)) {
            0 => .{ .admit = x },
            1 => .{ .recorded = x },
            2 => .{ .stored = x },
            3 => .{ .deadline = x },
            else => .{ .reply = .{
                .id = self.random.uintAtMost(u64, self.state.calls.len + 1),
                .reply = if (self.random.boolean()) .value else .not_received,
            } },
        };
    }

    fn act(self: Run, x: u32) !hands.Plan {
        try self.cases.print(" act,{d}", .{x});
        return hands.act(self.state, x);
    }

    fn event(self: Run, e: hands.Event) !hands.Plan {
        const w = self.cases;
        switch (e) {
            .dropped => try w.writeAll(" dropped"),
            .connected => |runtime| try w.print(" connected,{d}", .{runtime}),
            .reply => |r| try w.print(" {s},{d}", .{
                switch (r.reply) {
                    .value => "value",
                    .not_received => "lost",
                },
                r.id,
            }),
            .admit, .recorded, .stored, .deadline => |x| try w.print(" {t},{d}", .{ e, x }),
        }
        return hands.step(self.state, e);
    }

    fn answered(self: Run, plan: hands.Plan) !void {
        const w = self.expected;
        switch (plan) {
            .none => try w.writeAll("none"),
            .record => |r| try w.print("record {d} {d}", .{ r.call, r.runtime }),
            .store => |r| try w.print("store {d} {t}", .{ r.call, r.reply }),
            .commit => |c| try w.print("commit {d} {t}", .{ c.call, c.outcome }),
            .send, .resume_call, .ack => |x| try w.print("{t} {d}", .{ plan, x }),
        }
        for (self.state.calls) |c| {
            self.seen.insert(c.phase);
            try w.print(" {t},{d},{d},{s}", .{
                c.phase, c.conn, c.runtime, if (c.reply) |r| @tagName(r) else "-",
            });
        }
        try w.print(" {d} {d} {d};", .{
            self.state.conn, @intFromBool(self.state.up), self.state.runtime,
        });
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    var seen: std.EnumSet(hands.Phase) = .empty;
    var rng: std.Random.DefaultPrng = .init(20261225);
    const random = rng.random();
    for (0..1500) |_| {
        var calls: [max_calls]hands.Call = @splat(.{});
        const count = random.intRangeAtMost(u32, 1, max_calls);
        var state: hands.State = .{ .calls = calls[0..count] };
        try cases.writer.print("{d}", .{count});
        const run: Run = .{
            .random = random,
            .state = &state,
            .cases = &cases.writer,
            .expected = &expected.writer,
            .seen = &seen,
        };
        for (0..80) |_| try run.step();
        try cases.writer.writeByte('\n');
        try expected.writer.writeByte('\n');
    }
    // A lab that never reaches a phase would not notice a bug in it.
    if (!seen.eql(.full)) {
        std.debug.print("the runs missed a phase\n", .{});
        std.process.exit(1);
    }
    try model.compare(arena, init.io, .{ .cases = cases.written(), .expected = expected.written() });
}
