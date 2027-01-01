//! The filesystem that a native host passes to a tool call, as `src/workspace/fs.zig` declares it: one
//! synchronous operation on one path each. `blood/workspace/fs/fs.blood` documents them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const Kind = enum(u32) { file = 0, directory = 1, sym_link = 2, other = 3 };

pub const Stat = struct {
    kind: Kind,
    size: u64,
    /// Modification time in nanoseconds since 1970-01-01 UTC. Only compared, never shown.
    mtime_ns: i64,
};

/// The result of one primitive. A `failed` text lives at least until the tool call returns.
pub fn Outcome(comptime T: type) type {
    return union(enum) { ok: T, not_found, failed: []const u8 };
}

/// Rust's `io::Error` display text for each POSIX error code, as glibc words it. The host maps its error
/// names to these codes, and the results of the tools quote the texts.
pub const errno_texts = [_][2][]const u8{
    .{ "ENOENT", "No such file or directory (os error 2)" },
    .{ "EACCES", "Permission denied (os error 13)" },
    .{ "EPERM", "Operation not permitted (os error 1)" },
    .{ "ENOTDIR", "Not a directory (os error 20)" },
    .{ "EISDIR", "Is a directory (os error 21)" },
    .{ "ELOOP", "Too many levels of symbolic links (os error 40)" },
    .{ "ENAMETOOLONG", "File name too long (os error 36)" },
    .{ "ENOSPC", "No space left on device (os error 28)" },
    .{ "EROFS", "Read-only file system (os error 30)" },
    .{ "EEXIST", "File exists (os error 17)" },
    .{ "ETXTBSY", "Text file busy (os error 26)" },
    .{ "EDQUOT", "Disk quota exceeded (os error 122)" },
    .{ "EIO", "Input/output error (os error 5)" },
    .{ "ENOMEM", "Cannot allocate memory (os error 12)" },
    .{ "EMFILE", "Too many open files (os error 24)" },
};

/// The text for a POSIX error code, or null for a code not in `errno_texts`.
pub fn errnoText(code: []const u8) ?[]const u8 {
    for (errno_texts) |entry| if (std.mem.eql(u8, entry[0], code)) return entry[1];
    return null;
}

pub const Fs = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    /// Running out of memory is the only failure that is not an `Outcome`.
    pub const Error = Allocator.Error;

    /// Every function allocates what it returns, failure texts included, in `arena`, which
    /// lives until the tool call returns.
    pub const VTable = struct {
        /// The canonical absolute path, with every link resolved.
        realPath: *const fn (ctx: *anyopaque, arena: Allocator, path: []const u8) Error!Outcome(
            []const u8,
        ),
        stat: *const fn (
            ctx: *anyopaque,
            arena: Allocator,
            path: []const u8,
            follow_links: bool,
        ) Error!Outcome(Stat),
        /// The target of a symbolic link, as stored.
        readLink: *const fn (ctx: *anyopaque, arena: Allocator, path: []const u8) Error!Outcome(
            []const u8,
        ),
        /// Reads up to `buffer.len` bytes at `offset`. Fewer bytes are fine, and 0 means the end.
        read: *const fn (
            ctx: *anyopaque,
            arena: Allocator,
            path: []const u8,
            offset: u64,
            buffer: []u8,
        ) Error!Outcome(u32),
        list: *const fn (ctx: *anyopaque, arena: Allocator, dir: []const u8) Error!Outcome(
            []const []const u8,
        ),
        makePath: *const fn (ctx: *anyopaque, arena: Allocator, dir: []const u8) Error!Outcome(
            void,
        ),
        /// A failure text names the step that failed: "create temp file: ",
        /// "write: ", "sync: ", "permissions: ", or "rename: ", then the OS text.
        writeAtomic: *const fn (
            ctx: *anyopaque,
            arena: Allocator,
            path: []const u8,
            bytes: []const u8,
        ) Error!Outcome(void),
        remove: *const fn (ctx: *anyopaque, arena: Allocator, path: []const u8) Error!Outcome(void),
    };

    pub fn realPath(f: Fs, arena: Allocator, path: []const u8) Error!Outcome([]const u8) {
        return f.vtable.realPath(f.ctx, arena, path);
    }

    pub fn stat(f: Fs, arena: Allocator, path: []const u8, follow_links: bool) Error!Outcome(Stat) {
        return f.vtable.stat(f.ctx, arena, path, follow_links);
    }

    pub fn readLink(f: Fs, arena: Allocator, path: []const u8) Error!Outcome([]const u8) {
        return f.vtable.readLink(f.ctx, arena, path);
    }

    pub fn read(
        f: Fs,
        arena: Allocator,
        path: []const u8,
        offset: u64,
        buffer: []u8,
    ) Error!Outcome(u32) {
        const outcome = try f.vtable.read(f.ctx, arena, path, offset, buffer);
        if (outcome == .ok) assert(outcome.ok <= buffer.len);
        return outcome;
    }

    pub fn list(f: Fs, arena: Allocator, dir: []const u8) Error!Outcome([]const []const u8) {
        return f.vtable.list(f.ctx, arena, dir);
    }

    pub fn makePath(f: Fs, arena: Allocator, dir: []const u8) Error!Outcome(void) {
        return f.vtable.makePath(f.ctx, arena, dir);
    }

    pub fn writeAtomic(
        f: Fs,
        arena: Allocator,
        path: []const u8,
        bytes: []const u8,
    ) Error!Outcome(void) {
        return f.vtable.writeAtomic(f.ctx, arena, path, bytes);
    }

    pub fn remove(f: Fs, arena: Allocator, path: []const u8) Error!Outcome(void) {
        return f.vtable.remove(f.ctx, arena, path);
    }
};
