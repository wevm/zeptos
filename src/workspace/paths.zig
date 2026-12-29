//! Absolute path arithmetic on strings, shared by the codex catalog (`codex.zig`) and the rules
//! reader (`rules.zig`). Pure: no filesystem access, and each result lives in the caller's arena.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// `a/b`, for an `a` that does not end in a slash, unless it is the root.
pub fn join(arena: Allocator, a: []const u8, b: []const u8) error{OutOfMemory}![]const u8 {
    const joined = try std.mem.concat(
        arena,
        u8,
        &.{ a, if (std.mem.endsWith(u8, a, "/")) "" else "/", b },
    );
    assert(joined.len >= a.len + b.len);
    assert(std.mem.endsWith(u8, joined, b));
    return joined;
}

/// `path` resolved against the absolute `base`, as Zig's POSIX `path.resolve` does: an
/// absolute `path` alone, else `base/path`, normalized.
pub fn resolve(arena: Allocator, base: []const u8, path: []const u8) error{OutOfMemory}![]const u8 {
    return normalize(
        arena,
        if (std.mem.startsWith(u8, path, "/")) path else try join(arena, base, path),
    );
}

/// An absolute path with `.` dropped and `..` popping a component, staying at the root.
fn normalize(arena: Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            _ = parts.pop();
            continue;
        }
        try parts.append(arena, part);
    }
    const normal = try std.mem.concat(
        arena,
        u8,
        &.{ "/", try std.mem.join(arena, "/", parts.items) },
    );
    assert(normal[0] == '/');
    if (normal.len > 1) assert(normal[normal.len - 1] != '/');
    return normal;
}

/// The folder an absolute path is in, or null for the root.
pub fn parentOf(path: []const u8) ?[]const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return null;
    if (path.len == 1) return null;
    assert(slash < path.len);
    return if (slash == 0) "/" else path[0..slash];
}

/// The last component of `path`.
pub fn basename(path: []const u8) []const u8 {
    assert(path.len == 0 or path[path.len - 1] != '/' or path.len == 1);
    const name = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0..];
    assert(std.mem.indexOfScalar(u8, name, '/') == null);
    return name;
}
