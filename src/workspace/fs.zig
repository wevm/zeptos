//! The filesystem a workspace runs its tools on. The tool logic in `workspace.zig` reaches files
//! only through this interface, so the native host (`src/host/workspace.zig`, on `std.Io`) and a
//! JavaScript host (through `wasm.zig`, on `fs.*Sync`) share it unchanged.
//!
//! The primitives are the call sites of the original native port, each reduced to one
//! synchronous operation on one path:
//!
//! - `realPath`: Rust `fs::canonicalize` (`realpath(3)`).
//! - `stat`: `stat(2)`, or `lstat(2)` when `follow_links` is false.
//! - `readLink`: `readlink(2)`.
//! - `read`: `pread(2)` at an offset, so a Read streams a file in chunks without a handle.
//! - `list`: the names in a directory, without `.` and `..`, in the directory's order.
//! - `makePath`: `mkdir -p`.
//! - `writeAtomic`: write a temporary file in the same directory, sync it, give it the existing
//!   file's permissions when there is one, and rename it over the path.
//! - `remove`: `unlink(2)`, Rust `fs::remove_file`, for the codex harness's `apply_patch`.
//!
//! Errors cross as Rust `io::Error` display texts, such as "Permission denied (os error 13)",
//! because the tools' result texts embed them. A missing path is `not_found`, because the tools
//! treat it differently from every other failure.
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

/// Rust's text for `ENOENT`, which tools show for a `not_found` outcome.
pub const not_found_text = "No such file or directory (os error 2)";
/// Rust's text for `ELOOP`, which Write shows when links do not end within its bound.
pub const link_loop_text = "Too many levels of symbolic links (os error 40)";

/// Rust's `io::Error` display text for each POSIX error code a host may report, as glibc words
/// them, since the tools' result texts embed them. The one copy of these texts: the native host
/// maps its error names to these codes, and a JavaScript host sends Node's `error.code`.
pub const errno_texts = [_][2][]const u8{
    .{ "ENOENT", not_found_text },
    .{ "EACCES", "Permission denied (os error 13)" },
    .{ "EPERM", "Operation not permitted (os error 1)" },
    .{ "ENOTDIR", "Not a directory (os error 20)" },
    .{ "EISDIR", "Is a directory (os error 21)" },
    .{ "ELOOP", link_loop_text },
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

/// A host's failure text with a known POSIX code replaced by its text. The code may follow a
/// step, as in `rename: EACCES`. Other texts are returned unchanged.
pub fn describe(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const split = if (std.mem.lastIndexOf(u8, text, ": ")) |at| at + 2 else 0;
    const known = errnoText(text[split..]) orelse return text;
    return std.mem.concat(arena, u8, &.{ text[0..split], known });
}

test "describe replaces a known code, after a step or alone, and keeps anything else" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "Permission denied (os error 13)",
        try describe(a, "EACCES"),
    );
    try std.testing.expectEqualStrings(
        "rename: Is a directory (os error 21)",
        try describe(a, "rename: EISDIR"),
    );
    try std.testing.expectEqualStrings("rename: EWHAT", try describe(a, "rename: EWHAT"));
    try std.testing.expectEqualStrings("something else", try describe(a, "something else"));
}

/// The text a tool shows for an outcome that is not `ok`.
pub fn problem(outcome: anytype) []const u8 {
    return switch (outcome) {
        .ok => unreachable,
        .not_found => not_found_text,
        .failed => |text| text,
    };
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
