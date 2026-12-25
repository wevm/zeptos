//! Differential test of `Log` in `src/inbox/log.zig` against the executable model in
//! `specs/008-inbox/lean/Inbox_log.lean`, whose laws hold for every log.
//!
//! Usage: inbox_log_model_lab LEAN Inbox_log.lean
//!
//! The cases are every log of at most 4 rows from a small set, read from its start and from a base
//! row, and 6,000 seeded logs of up to 200 rows. Half of the seeded rows are ones that the
//! protocol could write, so messages are claimed, answered and withdrawn, and the log compacts.
const std = @import("std");
const inbox_log = @import("inbox_log");
const lean = @import("lean");

const assert = std.debug.assert;

/// The time of each view. A lease of a case ends at 0, 1000 or 1001.
const now = 1000;

const Row = union(enum) {
    lease: struct { owner: u32, until: u64, open: []const u64 },
    msg,
    claim: u64,
    withdraw: u64,
    answer: u64,
    unread,
    /// The process asks whether it owns the session.
    own,
};

const all = [_]Row{
    .{ .lease = .{ .owner = 1, .until = 1001, .open = &.{ 1, 2 } } },
    .{ .lease = .{ .owner = 2, .until = 1001, .open = &.{} } },
    .{ .lease = .{ .owner = 2, .until = 1000, .open = &.{ 2, 1, 9 } } },
    .{ .lease = .{ .owner = 1, .until = 0, .open = &.{} } },
    .msg,
    .{ .claim = 1 },
    .{ .claim = 2 },
    .{ .withdraw = 2 },
    .{ .answer = 2 },
    .unread,
    .own,
};

const Case = struct {
    gpa: std.mem.Allocator,
    log: inbox_log.Log,
    cases: *std.Io.Writer,
    expected: *std.Io.Writer,

    /// Process 1 reads from `start`, and `mine` is the message that it sent.
    fn begin(c: *Case, start: u32, mine: u64) !void {
        c.log = try .init(c.gpa, "1", 64);
        c.log.begin(start);
        c.log.mine = mine;
        try c.cases.print("1 {d} {d}", .{ start, mine });
    }

    fn end(c: *Case) !void {
        c.log.deinit();
        try c.cases.writeByte('\n');
        try c.expected.writeByte('\n');
    }

    fn step(c: *Case, row: Row) !void {
        var text: std.Io.Writer.Allocating = .init(c.gpa);
        defer text.deinit();
        const w = &text.writer;
        switch (row) {
            .lease => |l| {
                try c.cases.print(" lease:{d}:{d}:", .{ l.owner, l.until });
                try writeSeqs(c.cases, l.open);
                try w.print("{{\"lease\":\"{d}\",\"until\":{d},\"open\":[", .{ l.owner, l.until });
                try writeSeqs(w, l.open);
                try w.writeAll("]}");
            },
            .msg => {
                try c.cases.writeAll(" msg");
                try w.writeAll("{\"msg\":{\"type\":\"send\"}}");
            },
            inline .claim, .withdraw, .answer => |seq, kind| {
                try c.cases.print(" {t}:{d}", .{ kind, seq });
                try w.print("{{\"{t}\":{d}}}", .{ kind, seq });
            },
            .unread => {
                try c.cases.writeAll(" unread");
                try w.writeAll("{\"later\":true}");
            },
            .own => {
                try c.cases.writeAll(" own");
                try c.expected.writeAll(if (c.log.owned()) "1 " else "0 ");
                return;
            },
        }
        try c.log.ingest(text.written());
        try c.view();
    }

    fn view(c: *Case) !void {
        const status = for (c.log.messages.items) |m| {
            if (m.seq == c.log.mine.?) break @tagName(m.status);
        } else "none";
        try c.expected.print("{d},{t},{d},{s},", .{
            c.log.length, c.log.holder(now), @intFromBool(c.log.mayLease(now, false)), status,
        });
        var first = true;
        var waiting: u32 = 0;
        for (c.log.messages.items) |m| if (m.status == .queued) {
            try c.expected.print("{s}{d}", .{ if (first) "" else ",", m.seq });
            first = false;
            waiting += 1;
        };
        assert(waiting == c.log.unclaimed());
        try c.expected.writeByte(' ');
    }
};

fn writeSeqs(w: *std.Io.Writer, seqs: []const u64) !void {
    for (seqs, 0..) |seq, i| try w.print("{s}{d}", .{ if (i == 0) "" else ",", seq });
}

/// A row that a process of the protocol could write after the rows `log` read.
fn likely(random: std.Random, log: *const inbox_log.Log, open: *std.ArrayList(u64)) Row {
    open.clearRetainingCapacity();
    var claimed: u64 = 0;
    for (log.messages.items) |m| switch (m.status) {
        .queued => if (open.items.len < open.capacity) open.appendAssumeCapacity(m.seq),
        .claimed => claimed = m.seq,
        else => {},
    };
    const roll = random.uintLessThan(u32, 16);
    if (roll == 0) return .own;
    if (roll < 3) return .{ .lease = .{
        .owner = random.intRangeAtMost(u32, 1, 2),
        .until = if (random.boolean()) 1001 else 1000,
        .open = open.items,
    } };
    if (claimed != 0 and roll < 9) return .{ .answer = claimed };
    if (open.items.len == 0 or (roll < 11 and open.items.len < 40)) return .msg;
    if (roll < 12) return .{ .withdraw = open.items[random.uintLessThan(usize, open.items.len)] };
    return .{ .claim = open.items[0] };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    var c: Case = .{
        .gpa = std.heap.smp_allocator,
        .log = undefined,
        .cases = &cases.writer,
        .expected = &expected.writer,
    };

    for ([_]u32{ 0, 2 }) |start| for (all) |a| for (all) |b| for (all) |d| for (all) |e| {
        try c.begin(start, 2);
        for ([_]Row{ a, b, d, e }) |row| try c.step(row);
        try c.end();
    };

    var rng: std.Random.DefaultPrng = .init(20261225);
    const random = rng.random();
    var open: std.ArrayList(u64) = try .initCapacity(arena, 64);
    for (0..6000) |_| {
        const start = if (random.boolean()) 0 else random.uintAtMost(u32, 9);
        try c.begin(start, start + random.intRangeAtMost(u64, 1, 6));
        for (0..random.intRangeAtMost(u32, 1, 200)) |_| {
            const row = if (random.uintLessThan(u32, 8) == 0)
                all[random.uintLessThan(u32, all.len)]
            else
                likely(random, &c.log, &open);
            try c.step(row);
        }
        try c.end();
    }
    try model.compare(arena, init.io, .{
        .cases = cases.written(),
        .expected = expected.written(),
    });
}
