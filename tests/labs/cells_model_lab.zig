//! Differential test of `src/core/cells.zig` against the executable model in
//! `specs/007-cells/lean/Cells.lean`, whose laws hold for every number of cells and calls.
//!
//! Usage: cells_model_lab LEAN Cells.lean
//!
//! The cases are every sequence of 4 events from a small set under limits 1 and 2, and 3,000 seeded
//! runs of 80 events. A run draws its limit from 1 to `max_cells` and names live cells most of the
//! time. An event that `step` asserts cannot happen is left out: an answer to a cell that waits for
//! none, and a thaw of a live cell.
const std = @import("std");
const cells = @import("cells");
const lean = @import("lean");

const Lines = struct { cases: *std.Io.Writer, expected: *std.Io.Writer };

/// An event of the exhaustive cases, whose call is the next one.
const Small = union(enum) { exec, next, thaw: u32, wait: struct { u32, bool }, event: cells.Event };

const all = [_]Small{
    .exec,
    .next,
    .{ .thaw = 9 },
    .{ .wait = .{ 1, false } },
    .{ .wait = .{ 1, true } },
    .{ .wait = .{ 2, false } },
    .{ .event = .{ .report = .{ .slot = 0, .ended = false, .calls = 2 } } },
    .{ .event = .{ .report = .{ .slot = 0, .ended = false, .output = true } } },
    .{ .event = .{ .report = .{ .slot = 0, .ended = true } } },
    .{ .event = .{ .settled = 0 } },
    .{ .event = .{ .fired = .{ .slot = 0 } } },
    .{ .event = .{ .fired = .{ .slot = 0, .quiet = true } } },
    .{ .event = .end },
};

fn writeEvent(w: *std.Io.Writer, event: cells.Event) !void {
    switch (event) {
        .exec => |call| try w.print(" x{d}", .{call}),
        .next => |call| try w.print(" n{d}", .{call}),
        .thaw => |id| try w.print(" t{d}", .{id}),
        .report => |r| try w.print(" r{d},{d},{d},{d}", .{
            r.slot,
            @intFromBool(r.ended),
            r.calls,
            @intFromBool(r.output),
        }),
        .settled => |slot| try w.print(" s{d}", .{slot}),
        .fired => |f| try w.print(" f{d},{d}", .{ f.slot, @intFromBool(f.quiet) }),
        .wait => |x| try w.print(" w{d},{d},{d}", .{ x.call, x.id, @intFromBool(x.terminate) }),
        .end => try w.writeAll(" e"),
    }
}

fn valid(state: *const cells.State, event: cells.Event) bool {
    return switch (event) {
        .thaw => |id| for (state.slots) |slot| {
            if (slot.id == id) break false;
        } else true,
        .report => |r| state.slots[r.slot].busy,
        .settled => |slot| state.slots[slot].nested > 0,
        .fired => |f| state.slots[f.slot].timer,
        else => true,
    };
}

fn writeCall(w: *std.Io.Writer, call: u16) !void {
    if (call == cells.no_call) try w.writeByte('-') else try w.print("{d}", .{call});
}

/// Steps the core and writes the event and the answer in the model's form.
fn step(lines: Lines, state: *cells.State, event: cells.Event) !?cells.Plan {
    if (!valid(state, event)) return null;
    const plan = cells.step(state, event);
    try writeEvent(lines.cases, event);
    const w = lines.expected;
    try w.print("{d}|", .{plan.slot});
    for ([_]bool{ plan.start, plan.resolve, plan.stop, plan.abandon, plan.free }) |b|
        try w.print("{d}", .{@intFromBool(b)});
    try w.print("|{t}|{t}|", .{ plan.timer, plan.result });
    try writeCall(w, plan.call);
    try w.writeByte('|');
    var rest = plan.dropped;
    while (rest != 0) : (rest &= rest - 1)
        try w.print("{s}{d}", .{ if (rest == plan.dropped) "" else ",", @ctz(rest) });
    try w.print("|{d}|", .{state.next_id});
    for (state.slots[0..state.limit], 0..) |slot, i| {
        if (i > 0) try w.writeByte('/');
        try w.print("{d},{d},", .{ slot.id, @intFromBool(slot.ended) });
        try writeCall(w, slot.observer);
        try w.print(",{d},{d},{d},{d},{d}", .{
            @intFromBool(slot.busy),
            @intFromBool(slot.timer),
            @intFromBool(slot.holding),
            slot.nested,
            slot.settled,
        });
    }
    try w.writeByte(' ');
    return plan;
}

fn begin(lines: Lines, limit: u8) !cells.State {
    try lines.cases.print("{d}", .{limit});
    return .{ .limit = limit };
}

fn end(lines: Lines) !void {
    try lines.cases.writeByte('\n');
    try lines.expected.writeByte('\n');
}

fn exhaustive(lines: Lines) !void {
    const len = 4;
    for ([_]u8{ 1, 2 }) |limit| for (0..std.math.powi(u32, all.len, len) catch unreachable) |n| {
        var state = try begin(lines, limit);
        var rest = n;
        for (1..len + 1) |call_index| {
            const call: u16 = @intCast(call_index);
            const small = all[rest % all.len];
            rest /= all.len;
            // The first event that cannot happen ends the case, which a shorter one repeats.
            _ = try step(lines, &state, switch (small) {
                .exec => .{ .exec = call },
                .next => .{ .next = call },
                .thaw => |id| .{ .thaw = id },
                .wait => |x| .{ .wait = .{ .call = call, .id = x[0], .terminate = x[1] } },
                .event => |event| event,
            }) orelse break;
        }
        try end(lines);
    };
}

const Run = struct {
    random: std.Random,
    next_call: u16 = 1,

    fn call(r: *Run) u16 {
        defer r.next_call += 1;
        return r.next_call;
    }

    /// A live cell's id, or now and then one that lives no more or never did.
    fn known(r: *Run, state: *const cells.State) u32 {
        const slot = state.slots[r.random.uintLessThan(u8, state.limit)];
        if (slot.id != 0 and r.random.uintLessThan(u32, 8) != 0) return slot.id;
        return r.random.uintAtMost(u32, state.next_id);
    }

    fn event(r: *Run, state: *const cells.State) cells.Event {
        const slot = r.random.uintLessThan(u8, state.limit);
        return switch (r.random.uintLessThan(u32, 24)) {
            0...3 => .{ .exec = r.call() },
            4 => .{ .next = r.call() },
            5 => .{ .thaw = r.random.intRangeAtMost(u32, 1, state.next_id + 3) },
            6...11 => .{ .report = .{
                .slot = slot,
                .ended = r.random.uintLessThan(u32, 5) == 0,
                .calls = r.random.uintLessThan(u16, 4),
                .output = r.random.boolean(),
            } },
            12...16 => .{ .settled = slot },
            17...19 => .{ .fired = .{ .slot = slot, .quiet = r.random.boolean() } },
            20...22 => .{ .wait = .{
                .call = r.call(),
                .id = r.known(state),
                .terminate = r.random.uintLessThan(u32, 5) == 0,
            } },
            else => if (r.random.uintLessThan(u32, 8) == 0) .end else .{ .exec = r.call() },
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    const lines: Lines = .{ .cases = &cases.writer, .expected = &expected.writer };
    try exhaustive(lines);

    var rng: std.Random.DefaultPrng = .init(20261225);
    var results: [std.enums.values(cells.Result).len]u32 = @splat(0);
    var held: u32 = 0;
    var waited: u32 = 0;
    for (0..3000) |_| {
        var run: Run = .{ .random = rng.random() };
        var state = try begin(lines, run.random.intRangeAtMost(u8, 1, cells.max_cells));
        for (0..80) |_| {
            const plan = try step(lines, &state, run.event(&state)) orelse continue;
            results[@backingInt(plan.result)] += 1;
            held += @intFromBool(plan.timer == .quiet);
            waited += @intFromBool(plan.abandon);
        }
        try end(lines);
    }
    // The runs reach every result, a hold and a cell that ends with nested calls, or they do not
    // test them.
    for (results) |n| std.debug.assert(n > 100);
    std.debug.assert(held > 100);
    std.debug.assert(waited > 100);
    try model.compare(arena, init.io, .{ .cases = cases.written(), .expected = expected.written() });
}
