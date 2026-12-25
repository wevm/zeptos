//! Differential test of `src/workspace/record.zig` against the executable model in
//! `specs/012-delegate/lean/Record.lean`, whose laws hold for any base and any tree.
//!
//! Usage: record_model_lab LEAN Record.lean
//!
//! The cases are 4,000 seeded bases with a tree each, over the 14 paths of up to three names from 1
//! and 2. A tree starts from the base's own entries and changes a few of them, so most paths stay
//! and the rest are removed, replaced or made. A path of a base may hold any mix of a deletion, a
//! mode, a move and one entry, which covers more bases than Zembed writes.
const std = @import("std");
const record = @import("record");
const lean = @import("lean");

const paths = [_][]const u8{
    "/1",     "/2",     "/1/1",   "/1/2",   "/2/1",   "/2/2",   "/1/1/1",
    "/1/1/2", "/1/2/1", "/1/2/2", "/2/1/1", "/2/1/2", "/2/2/1", "/2/2/2",
};
const values = [_][]const u8{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9" };

const Lists = struct {
    files: std.ArrayList(record.File) = .empty,
    directories: std.ArrayList([]const u8) = .empty,
    deleted: std.ArrayList([]const u8) = .empty,
    links: std.ArrayList(record.Link) = .empty,
    modes: std.ArrayList(record.Mode) = .empty,
    moved: std.ArrayList(record.Move) = .empty,

    fn changes(l: Lists) record.Changes {
        return .{
            .files = l.files.items,
            .directories = l.directories.items,
            .deleted = l.deleted.items,
            .links = l.links.items,
            .modes = l.modes.items,
            .moved = l.moved.items,
        };
    }
};

const Case = struct {
    arena: std.mem.Allocator,
    random: std.Random,
    w: *std.Io.Writer,

    fn token(c: Case, letter: u8, path: []const u8, value: struct { x: u32 = 0, y: u32 = 0 }) !void {
        try c.w.print(" {c},", .{letter});
        for (path[1..]) |byte| try c.w.writeByte(if (byte == '/') '.' else byte);
        try c.w.print(",{d},{d}", .{ value.x, value.y });
    }

    /// One entry at `path` in `lists`: a file, a link or a directory. Capital letters mark a tree.
    fn entry(c: Case, lists: *Lists, path: []const u8, left: bool) !void {
        const x = c.random.uintLessThan(u32, 10);
        const mode = 0o600 + c.random.uintLessThan(u32, 8);
        switch (c.random.uintLessThan(u32, 4)) {
            0, 1 => {
                try lists.files.append(c.arena, .{ .path = path, .data = values[x], .mode = mode });
                try c.token(if (left) 'F' else 'f', path, .{ .x = x, .y = mode });
            },
            2 => {
                try lists.links.append(c.arena, .{ .path = path, .target = values[x] });
                try c.token(if (left) 'L' else 'l', path, .{ .x = x });
            },
            else => {
                try lists.directories.append(c.arena, path);
                try c.token(if (left) 'D' else 'd', path, .{});
            },
        }
    }

    fn base(c: Case) !Lists {
        var lists: Lists = .{};
        for (paths) |path| {
            if (c.random.uintLessThan(u32, 3) == 0) try c.entry(&lists, path, false);
            if (c.random.uintLessThan(u32, 6) == 0) {
                try lists.deleted.append(c.arena, path);
                try c.token('x', path, .{});
            }
            if (c.random.uintLessThan(u32, 6) == 0) {
                const mode = c.random.uintLessThan(u32, 10);
                try lists.modes.append(c.arena, .{ .path = path, .mode = mode });
                try c.token('m', path, .{ .x = mode });
            }
            if (c.random.uintLessThan(u32, 8) == 0) {
                const from = c.random.uintLessThan(u32, 10);
                try lists.moved.append(c.arena, .{ .from = values[from], .to = path });
                try c.token('r', path, .{ .x = from });
            }
        }
        return lists;
    }

    fn tree(c: Case, from: Lists) !Lists {
        var lists: Lists = .{};
        for (paths) |path| switch (c.random.uintLessThan(u32, 6)) {
            0 => try c.entry(&lists, path, true),
            1 => {},
            else => try c.same(&lists, from, path),
        };
        return lists;
    }

    /// The entry that the scratch tree starts with at `path`, or a directory.
    fn same(c: Case, lists: *Lists, from: Lists, path: []const u8) !void {
        for (from.files.items) |file| if (std.mem.eql(u8, file.path, path)) {
            const data = std.fmt.parseInt(u32, file.data, 10) catch unreachable;
            try lists.files.append(c.arena, .{ .path = path, .data = file.data });
            return c.token('F', path, .{ .x = data });
        };
        for (from.links.items) |link| if (std.mem.eql(u8, link.path, path)) {
            const target = std.fmt.parseInt(u32, link.target, 10) catch unreachable;
            try lists.links.append(c.arena, link);
            return c.token('L', path, .{ .x = target });
        };
        if (c.random.boolean()) return;
        try lists.directories.append(c.arena, path);
        try c.token('D', path, .{});
    }
};

fn has(list: []const []const u8, path: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, path)) return true;
    return false;
}

fn write(w: *std.Io.Writer, c: record.Changes) !void {
    // The order in which the model names them.
    for (paths) |path| {
        for (path[1..]) |byte| try w.writeByte(if (byte == '/') '.' else byte);
        try w.writeByte(':');
        for (c.files) |file| if (std.mem.eql(u8, file.path, path))
            try w.print("f{s}/{d}", .{ file.data, file.mode });
        for (c.links) |link| if (std.mem.eql(u8, link.path, path))
            try w.print("l{s}", .{link.target});
        if (has(c.directories, path)) try w.writeByte('d');
        if (has(c.deleted, path)) try w.writeByte('x');
        for (c.modes) |mode| if (std.mem.eql(u8, mode.path, path)) try w.print("m{d}", .{mode.mode});
        for (c.moved) |move| if (std.mem.eql(u8, move.to, path)) try w.print("r{s}", .{move.from});
        try w.writeByte(';');
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    var rng: std.Random.DefaultPrng = .init(20261225);
    const case: Case = .{ .arena = arena, .random = rng.random(), .w = &cases.writer };
    for (0..4000) |_| {
        const base = try case.base();
        const tree = try case.tree(base);
        try cases.writer.writeByte('\n');
        try write(&expected.writer, try record.of(arena, base.changes(), tree.changes()));
        try expected.writer.writeByte('\n');
    }
    try model.compare(arena, init.io, .{ .cases = cases.written(), .expected = expected.written() });
}
