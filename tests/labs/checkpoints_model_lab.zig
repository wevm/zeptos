//! Compares the journal file of `bindings/zig/host/journal.zig` with the model in
//! `specs/016-checkpoints/lean/Checkpoints.lean`. Each case is a file: the real `append` writes it,
//! and the real `open` reads it whole, without its seal, cut, zeroed, extended, with an append cut over
//! its seal or with flipped bits, with and without `salvage`. The model must write the same bytes,
//! return the same records and keep the same length.
//!
//! Usage: checkpoints_model_lab LEAN Checkpoints.lean
const std = @import("std");
const journal = @import("checkpoints");
const lean = @import("lean");

const Io = std.Io;
const Journal = journal.Journal;
const assert = std.debug.assert;

const header = "zeptosJ\x01";
const name = "lab.journal";
const max_file = 1 << 16;
/// The bytes of the seal, which ends each file that `append` or `open` leaves.
const seal_len = 12;

const Lab = struct {
    arena: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    random: std.Random,
    cases: *Io.Writer,
    expected: *Io.Writer,
    /// How often `open` refused a file, dropped a tail, and returned every byte.
    refused: u32 = 0,
    dropped: u32 = 0,
    whole: u32 = 0,

    fn below(l: *Lab, n: u32) u32 {
        return l.random.uintLessThan(u32, n);
    }

    fn record(l: *Lab, gpa: std.mem.Allocator, earlier: []const u8) ![]const u8 {
        const bytes = try gpa.alloc(u8, l.below(40));
        l.random.bytes(bytes);
        switch (l.below(6)) {
            // A checkpoint, or a record beside one.
            0, 1 => {
                const head = try gpa.alloc(u8, 16 + bytes.len);
                @memset(head[0..16], 0);
                head[12] = if (l.below(4) == 0) @intCast(4 + l.below(4)) else 6;
                if (l.below(8) == 0) head[l.below(12)] = 1;
                @memcpy(head[16..], bytes);
                assert(head.len >= 16);
                return head;
            },
            // The bytes of a journal, as a tool that printed one returns.
            2 => return std.mem.concat(gpa, u8, &.{ bytes[0 .. bytes.len / 2], earlier }),
            else => return bytes,
        }
    }

    /// Writes one file and returns its bytes after the header.
    fn write(l: *Lab, gpa: std.mem.Allocator) ![]u8 {
        l.dir.deleteFile(l.io, name) catch {};
        var none: std.ArrayList([]u8) = .empty;
        var j = try Journal.open(gpa, l.io, l.dir, name, .create, &none);
        defer j.deinit();
        assert(none.items.len == 0);
        try l.cases.writeAll("w ");
        var earlier: []const u8 = "";
        for (0..l.below(5)) |_| {
            const records = try gpa.alloc([]const u8, 1 + l.below(3));
            for (records) |*r| r.* = try l.record(gpa, earlier);
            try j.append(records);
            for (records) |r| try l.cases.print("{x},", .{r});
            try l.cases.writeByte(';');
            const now = try l.dir.readFileAlloc(l.io, name, gpa, .limited(max_file));
            earlier = if (now.len < 500) now[@intCast(8 + l.below(@intCast(now.len - 7)))..] else "";
        }
        const file = try l.dir.readFileAlloc(l.io, name, gpa, .limited(max_file));
        assert(std.mem.startsWith(u8, file, header));
        try l.cases.writeByte('\n');
        try l.expected.print("{x}\n", .{file[header.len..]});
        return file[header.len..];
    }

    /// `file` as a crash or a bad drive leaves it.
    fn damage(l: *Lab, gpa: std.mem.Allocator, file: []const u8) ![]u8 {
        const len: u32 = @intCast(file.len);
        const zeros: [48]u8 = @splat(0);
        const copy = try std.mem.concat(gpa, u8, &.{ file, zeros[0..l.below(48)] });
        const keep = copy[0..len];
        assert(len >= seal_len);
        const end = len - seal_len;
        switch (l.below(9)) {
            // A file that lost its seal, or whose host wrote none, with and without a flipped bit.
            6, 7 => |n| {
                if (n == 7 and end > 0) keep[l.below(end)] ^= @as(u8, 1) << l.random.int(u3);
                return keep[0..end];
            },
            // An append of the first records again, cut inside its head or soon after it.
            8 => {
                const cut = @min(l.below(40), end);
                const rest = copy[@min(len, end + cut)..len];
                return std.mem.concat(gpa, u8, &.{ copy[0..end], copy[0..cut], rest });
            },
            0 => return copy[0..l.below(len)],
            1 => {
                keep[l.below(len)] ^= @as(u8, 1) << l.random.int(u3);
                return keep;
            },
            // A bit of the first frame's fields or of its first record's head.
            2 => {
                keep[l.below(@min(len, 32))] ^= @as(u8, 1) << l.random.int(u3);
                return keep;
            },
            // A page that never reached the drive.
            3 => {
                const at = l.below(len);
                @memset(keep[at..@min(len, at + 32)], 0);
                return keep;
            },
            4 => {
                const at = l.below(len);
                @memset(copy[at..], 0);
                return copy;
            },
            else => return copy,
        }
    }

    fn read(l: *Lab, gpa: std.mem.Allocator, file: []const u8, salvage: bool) !void {
        const whole = try std.mem.concat(gpa, u8, &.{ header, file });
        try l.dir.writeFile(l.io, .{ .sub_path = name, .data = whole });
        try l.cases.print("{c} {x}\n", .{ @as(u8, if (salvage) 's' else 'o'), file });
        var records: std.ArrayList([]u8) = .empty;
        const mode: journal.Mode = if (salvage) .salvage else .open;
        var j = Journal.open(gpa, l.io, l.dir, name, mode, &records) catch |err| {
            assert(err == error.Corrupt);
            assert(records.items.len == 0);
            l.refused += 1;
            return l.expected.writeAll("refused\n");
        };
        defer j.deinit();
        // An open leaves a seal after the frames it kept.
        const kept = try j.file.?.length(l.io) - header.len - seal_len;
        if (kept + seal_len < file.len) l.dropped += 1 else l.whole += 1;
        try l.expected.print("{d} ", .{kept});
        for (records.items) |r| try l.expected.print("{x},", .{r});
        try l.expected.writeByte('\n');
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: Io.Writer.Allocating = .init(arena);
    var expected: Io.Writer.Allocating = .init(arena);
    // Planted bugs run side by side, so each run has a directory of its own.
    var nonce: u64 = undefined;
    io.random(std.mem.asBytes(&nonce));
    const cwd = Io.Dir.cwd();
    const path = try arena.print("/tmp/zeptos-checkpoints-lab-{x}", .{nonce});
    try cwd.createDirPath(io, path);
    defer cwd.deleteTree(io, path) catch {};
    var dir = try cwd.openDir(io, path, .{});
    defer dir.close(io);

    var rng: std.Random.DefaultPrng = .init(20261225);
    var lab: Lab = .{
        .arena = arena,
        .io = io,
        .dir = dir,
        .random = rng.random(),
        .cases = &cases.writer,
        .expected = &expected.writer,
    };
    var scratch: std.heap.ArenaAllocator = .init(init.gpa);
    defer scratch.deinit();
    for (0..400) |_| {
        _ = scratch.reset(.retain_capacity);
        const gpa = scratch.allocator();
        const file = try lab.write(gpa);
        try lab.read(gpa, file, false);
        for (0..3) |_| {
            const damaged = try lab.damage(gpa, file);
            try lab.read(gpa, damaged, false);
            try lab.read(gpa, damaged, true);
        }
    }
    // The files reach each verdict often, or they do not test it.
    for ([_]u32{ lab.refused, lab.dropped, lab.whole }) |n| if (n < 100)
        std.debug.panic("{d} refused, {d} dropped, {d} whole", .{ lab.refused, lab.dropped, lab.whole });
    try model.compare(arena, io, .{ .cases = cases.written(), .expected = expected.written() });
}
