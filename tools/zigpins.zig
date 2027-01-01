//! Pins a release's C libraries in `build.zig.zon`, one lazy dependency for each archive, so a
//! consumer's build fetches the libraries of its target alone and checks each by Zig's content hash:
//!
//!     zig run tools/zigpins.zig -- ZIG build.zig.zon TAG DIR [URL]
//!
//! URL is the folder of the published archives, by default the release's. DIR holds a
//! `libzeptos-TAG-TARGET.tar.gz` for each target and a `zembedcore-TAG-TARGET-IMAGE.tar.gz` for each of
//! Zembed's (`tools/pack.sh`). Pins that are there already make way, and every other dependency stays.
//! It follows wevm/zembed's `tools/zigpins.zig` at 3529baf4.
const std = @import("std");
const assert = std.debug.assert;

const releases = "https://github.com/wevm/zeptos/releases/download";
const kinds = [_][]const u8{ "libzeptos", "zembedcore" };
const suffix = ".tar.gz";

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5 and args.len != 6) {
        std.debug.print("usage: zigpins ZIG ZON TAG DIR [URL]\n", .{});
        std.process.exit(2);
    }
    const zig, const zon, const tag, const dir = args[1..5].*;
    const url = if (args.len == 6) args[5] else try arena.print("{s}/{s}", .{ releases, tag });

    const names = try archives(arena, io, dir);
    if (names.len == 0) return error.NoArchives;

    // Zig compresses each library again, for seconds, so the fetches run side by side.
    const fetches = try arena.alloc(std.Io.Future(HashError![]const u8), names.len);
    for (fetches, names) |*fetch, name| fetch.* = io.async(hashOf, .{ arena, io, zig, dir, name });

    var pins: std.Io.Writer.Allocating = .init(arena);
    for (fetches, names) |*fetch, name| {
        const hash = try fetch.await(io);
        assert(hash.len != 0);
        try pins.writer.print(
            \\        .@"{s}" = .{{
            \\            .url = "{s}/{s}",
            \\            .hash = "{s}",
            \\            .lazy = true,
            \\        }},
            \\
        , .{ try dependency(arena, name, tag), url, name, hash });
    }

    const text = try std.Io.Dir.cwd().readFileAlloc(io, zon, arena, .limited(1 << 20));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = zon, .data = try replaced(arena, text, pins.written()) });
}

/// The names of the archives in `dir`, in order.
fn archives(arena: std.mem.Allocator, io: std.Io, dir: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var folder = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer folder.close(io);
    var it = folder.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, suffix)) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return names.items;
}

/// The dependency that an archive becomes, which names no version, so `build.zig` finds it in every release.
fn dependency(arena: std.mem.Allocator, name: []const u8, tag: []const u8) ![]const u8 {
    assert(std.mem.endsWith(u8, name, suffix));
    for (kinds) |kind| {
        const prefix = try arena.print("{s}-{s}-", .{ kind, tag });
        if (!std.mem.startsWith(u8, name, prefix)) continue;
        return arena.print("{s}-{s}", .{ kind, name[prefix.len .. name.len - suffix.len] });
    }
    std.debug.print("zigpins: {s} is no archive of {s}\n", .{ name, tag });
    return error.UnknownArchive;
}

/// `text` with `pins` at the end of its dependencies, in place of the pins it has.
fn replaced(arena: std.mem.Allocator, text: []const u8, pins: []const u8) ![]const u8 {
    const open = ".dependencies = .{\n";
    const close = "    },\n";
    const start = (std.mem.indexOf(u8, text, open) orelse return error.NoDependencies) + open.len;
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll(text[0..start]);
    var rest = text[start..];
    while (!std.mem.startsWith(u8, rest, close)) {
        // An entry ends on the line that closes its brace.
        const end = "        },\n";
        const len = (std.mem.indexOf(u8, rest, end) orelse return error.NoDependencies) + end.len;
        const entry = rest[0..len];
        rest = rest[len..];
        const pin = for (kinds) |kind| {
            if (std.mem.startsWith(u8, entry, try arena.print("        .@\"{s}-", .{kind}))) break true;
        } else false;
        if (!pin) try out.writer.writeAll(entry);
    }
    try out.writer.writeAll(pins);
    try out.writer.writeAll(rest);
    return out.written();
}

const HashError = std.process.RunError || error{FetchFailed};

/// Returns the hash that a consumer's build checks, which `zig fetch` computes.
fn hashOf(arena: std.mem.Allocator, io: std.Io, zig: []const u8, dir: []const u8, name: []const u8) HashError![]const u8 {
    const path = try std.fs.path.join(arena, &.{ dir, name });
    const run = try std.process.run(arena, io, .{ .argv = &.{ zig, "fetch", path } });
    if (run.term != .exited or run.term.exited != 0) {
        std.debug.print("{s}: {s}\n", .{ name, run.stderr });
        return error.FetchFailed;
    }
    return std.mem.trim(u8, run.stdout, " \n");
}
