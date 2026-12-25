//! What a delegated command changed: the scratch tree it left, as Zembed's `fs.changes` reports it
//! from a sandbox that started from the base and made the command's edits. Pure but for the arena.
//!
//! Zembed's merge reads a path that a record omits as the mount's own (`Sorted.state` in its
//! `src/files/overlay.zig` at 0.38.3), and the hand never sees the mount. The base names enough:
//! - Its deletions, moves and directory modes stay, unless the command took the directory away.
//! - A path of the base that the command removed or replaced joins `deleted`. Without that, a file
//!   that the mount holds under an edit of the cell would show again.
//! - A directory that the base only edits below is the mount's, so it never reads as one the command
//!   made. A newer change of its mode in the sandbox would then conflict with a command that left
//!   it alone.
//!
//! Proof: `specs/012-delegate/lean/Record.lean`, for any base and any tree. Law:
//! `specs/012-delegate/README.md` (G6).
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

/// The mode of a file that the command made.
const new_file = 0o644;

pub const File = struct { path: []const u8, data: []const u8, mode: u32 = new_file };
pub const Link = struct { path: []const u8, target: []const u8 };
pub const Mode = struct { path: []const u8, mode: u32 };
pub const Move = struct { from: []const u8, to: []const u8 };

/// Changes as they travel, with each file's bytes in base64.
pub const Changes = struct {
    files: []const File = &.{},
    directories: []const []const u8 = &.{},
    deleted: []const []const u8 = &.{},
    links: []const Link = &.{},
    modes: []const Mode = &.{},
    moved: []const Move = &.{},
    version: ?[]const u8 = null,
};

/// What stands at a path of a tree.
const Kind = enum { file, link, directory };
const Kinds = std.StringArrayHashMapUnmanaged(Kind);

/// The changes against the mount of a tree that started from `base` and now holds the files,
/// directories and links of `tree`. The arena owns the result.
pub fn of(arena: Allocator, base: Changes, tree: Changes) error{OutOfMemory}!Changes {
    assert(tree.deleted.len == 0);
    assert(tree.moved.len == 0);
    const made = try kindsOf(arena, base);
    const now = try kindsOf(arena, tree);
    const mounted = try mountedOf(arena, base, made);

    var deleted: std.ArrayList([]const u8) = .empty;
    try deleted.appendSlice(arena, base.deleted);
    for (made.keys(), made.values()) |path, kind|
        if (dropped(kind, now.get(path))) try deleted.append(arena, path);
    for (mounted.keys()) |path| if (!made.contains(path) and dropped(.directory, now.get(path)))
        try deleted.append(arena, path);
    var directories: std.ArrayList([]const u8) = .empty;
    for (tree.directories) |path|
        if (!mounted.contains(path) or made.contains(path)) try directories.append(arena, path);
    var moved: std.ArrayList(Move) = .empty;
    for (base.moved) |move| if (now.get(move.to) == .directory) try moved.append(arena, move);
    var modes: std.ArrayList(Mode) = .empty;
    for (base.modes) |mode| {
        const removed = made.contains(mode.path) and now.get(mode.path) != .directory;
        if (!removed) try modes.append(arena, mode);
    }
    assert(moved.items.len <= base.moved.len);
    assert(modes.items.len <= base.modes.len);
    return .{
        .files = try withModes(arena, base, tree),
        .directories = directories.items,
        .deleted = deleted.items,
        .links = tree.links,
        .modes = modes.items,
        .moved = moved.items,
        .version = base.version,
    };
}

/// The kind of each path that `c` itself names.
fn kindsOf(arena: Allocator, c: Changes) error{OutOfMemory}!Kinds {
    var kinds: Kinds = .empty;
    for (c.directories) |path| try kinds.put(arena, path, .directory);
    for (c.files) |file| try kinds.put(arena, file.path, .file);
    for (c.links) |link| try kinds.put(arena, link.path, .link);
    assert(kinds.count() <= c.directories.len + c.files.len + c.links.len);
    return kinds;
}

/// The directories that stand in the scratch tree for one of the mount's: a move's target, and each
/// directory above an entry of the base.
fn mountedOf(arena: Allocator, base: Changes, made: Kinds) error{OutOfMemory}!Kinds {
    var mounted: Kinds = .empty;
    for (made.keys()) |path| try above(arena, &mounted, path);
    for (base.moved) |move| {
        try above(arena, &mounted, move.to);
        try mounted.put(arena, move.to, .directory);
    }
    return mounted;
}

fn above(arena: Allocator, kinds: *Kinds, path: []const u8) error{OutOfMemory}!void {
    var end = path.len;
    while (std.mem.lastIndexOfScalar(u8, path[0..end], '/')) |at| {
        assert(at < end);
        if (at == 0) return;
        try kinds.put(arena, path[0..at], .directory);
        end = at;
    }
}

/// Whether the command removed or replaced a path that began as `kind`. A directory that is gone
/// needs no mark: the base's own ends with it, and the mount's may hold files that the command
/// never saw.
fn dropped(kind: Kind, now: ?Kind) bool {
    const stands = now orelse return kind != .directory;
    return stands != kind;
}

/// The tree's files, each with its mode in the base.
fn withModes(arena: Allocator, base: Changes, tree: Changes) error{OutOfMemory}![]const File {
    const files = try arena.dupe(File, tree.files);
    for (files) |*file| {
        file.mode = new_file;
        for (base.files) |was| if (std.mem.eql(u8, was.path, file.path)) {
            file.mode = was.mode;
        };
    }
    assert(files.len == tree.files.len);
    return files;
}
