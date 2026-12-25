//! Differential test of `src/hand/memory.zig` against the executable model in
//! `specs/011-hands/lean/Memory.lean`, whose laws hold for every bound.
//!
//! Usage: memory_model_lab LEAN Memory.lean
//!
//! The cases are 1,500 seeded runs of 120 events. A run draws its bounds from 1 to 5, so replies,
//! ids and exact ranges all overflow many times. Its ids come from a few short windows, one of them
//! at the top of the 64-bit range, in three sessions, so ranges touch, join and leave gaps.
const std = @import("std");
const memory = @import("memory");
const lean = @import("lean");

const events = 120;
const Call = struct { key: memory.Key, resumable: bool };

const Run = struct {
    random: std.Random,
    memory: *memory.Memory,
    running: *std.ArrayList(Call),
    cases: *std.Io.Writer,
    expected: *std.Io.Writer,
    seen: *std.EnumSet(std.meta.Tag(memory.Answer)),

    fn id(self: Run) u64 {
        const windows = [_]u64{ 1, 4, 30, std.math.maxInt(u64) - 12 };
        return windows[self.random.uintLessThan(u32, windows.len)] + self.random.uintLessThan(u64, 12);
    }

    fn key(self: Run) memory.Key {
        const sessions = [_]u64{ 0, 1, std.math.maxInt(u64) };
        return .{ .session = sessions[self.random.uintLessThan(u32, 3)], .id = self.id() };
    }

    fn step(self: Run) !void {
        switch (self.random.uintLessThan(u32, 16)) {
            0...6 => try self.request(),
            7...12 => try self.done(),
            13 => try self.ack(),
            else => try self.resumed(),
        }
        try self.writeMemory();
    }

    fn request(self: Run) !void {
        const k = self.key();
        const resumable = self.random.uintLessThan(u32, 6) != 0;
        const runs = for (self.running.items) |c| {
            if (std.meta.eql(c.key, k)) break true;
        } else false;
        const found = self.memory.repeated(k, runs);
        try self.cases.print(" request,{d},{d},{d}", .{ k.session, k.id, @intFromBool(resumable) });
        try self.answered(found);
        if (found == .fresh) self.running.appendAssumeCapacity(.{ .key = k, .resumable = resumable });
    }

    /// One of the calls that run ends, or a call that never ran, which changes nothing. One in
    /// eight ends without a reply, as when its connection ends before the hand has written it.
    fn done(self: Run) !void {
        const size = self.random.uintAtMost(u32, 9);
        const lost = self.random.uintLessThan(u32, 8) == 0;
        const n = self.running.items.len;
        const call: ?Call = if (n == 0) null else self.running.orderedRemove(self.random.uintLessThan(usize, n));
        const k = if (call) |c| c.key else self.key();
        if (lost) {
            try self.cases.print(" lost,{d},{d}", .{ k.session, k.id });
            if (call) |c| self.memory.drop(k, c.resumable);
            return self.expected.writeAll("lost");
        }
        try self.cases.print(" done,{d},{d},{d}", .{ k.session, k.id, size });
        if (call) |c| try self.memory.keep(k, "123456789"[0..size], c.resumable);
        try self.expected.writeAll("done");
    }

    fn ack(self: Run) !void {
        var ids: [2]u64 = undefined;
        const n = self.random.uintAtMost(u32, ids.len);
        for (ids[0..n]) |*x| x.* = self.id();
        try self.cases.writeAll(" ack");
        for (ids[0..n]) |x| try self.cases.print(",{d}", .{x});
        self.memory.acked(ids[0..n]);
        try self.expected.writeAll("ack");
    }

    fn resumed(self: Run) !void {
        const x = self.id();
        const runs = for (self.running.items) |c| {
            if (c.key.id == x) break true;
        } else false;
        try self.cases.print(" resume,{d}", .{x});
        try self.answered(self.memory.resumed(x, runs));
    }

    fn answered(self: Run, answer: memory.Answer) !void {
        self.seen.insert(answer);
        try self.expected.print("{t}", .{answer});
    }

    fn writeMemory(self: Run) !void {
        const m = self.memory;
        const w = self.expected;
        var bytes: u64 = 0;
        try w.writeByte('[');
        for (m.retained.keys(), m.retained.values()) |k, text| {
            bytes += text.len;
            try w.print(" {d}/{d}={d}", .{ k.session, k.id, text.len });
        }
        std.debug.assert(bytes == m.retained_bytes);
        try w.writeByte('|');
        for (m.dropped.keys(), m.dropped.values()) |k, resumable|
            try w.print(" {d}/{d}{c}", .{ k.session, k.id, @as(u8, if (resumable) '+' else '-') });
        try w.print("| {d}|", .{m.forgotten});
        for (m.expired.items) |r| try w.print(" {d}..{d}", .{ r.first, r.last });
        try w.writeAll("];");
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    var seen: std.EnumSet(std.meta.Tag(memory.Answer)) = .empty;
    var rng: std.Random.DefaultPrng = .init(20261225);
    const random = rng.random();
    for (0..1500) |_| {
        const options: memory.Options = .{
            .max_kept = random.intRangeAtMost(u32, 1, 5),
            .max_dropped = random.intRangeAtMost(u32, 1, 5),
            .max_kept_bytes = random.uintAtMost(u32, 30),
        };
        var held: memory.Memory = try .init(init.gpa, options);
        defer held.deinit();
        var running: std.ArrayList(Call) = try .initCapacity(arena, events);
        const o = options;
        try cases.writer.print("{d} {d} {d}", .{ o.max_kept, o.max_dropped, o.max_kept_bytes });
        const run: Run = .{
            .random = random,
            .memory = &held,
            .running = &running,
            .cases = &cases.writer,
            .expected = &expected.writer,
            .seen = &seen,
        };
        for (0..events) |_| try run.step();
        try cases.writer.writeByte('\n');
        try expected.writer.writeByte('\n');
    }
    // A lab that never draws an answer would not notice one that the hand dropped.
    if (!seen.eql(.full)) {
        std.debug.print("the runs missed an answer\n", .{});
        std.process.exit(1);
    }
    try model.compare(arena, init.io, .{ .cases = cases.written(), .expected = expected.written() });
}
