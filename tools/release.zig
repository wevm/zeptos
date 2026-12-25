//! Writes the `SHA256SUMS` of a release directory to OUT: one `<hex digest>  <file name>` line per
//! file,
//! sorted by name, in the format `sha256sum -c` and `shasum -a 256 -c` read.
//!
//! release DIR OUT
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: release DIR OUT\n", .{});
        std.process.exit(2);
    }
    var dir = try std.Io.Dir.cwd().openDir(init.io, args[1], .{ .iterate = true });
    defer dir.close(init.io);
    const sums = try checksums(arena, init.io, dir);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[2], .data = sums });
}

/// The `SHA256SUMS` text for every regular file in `dir`.
fn checksums(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) ![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var out: std.Io.Writer.Allocating = .init(arena);
    for (names.items) |name| {
        const bytes = try dir.readFileAlloc(io, name, arena, .limited(256 << 20));
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        try out.writer.print("{x}  {s}\n", .{ &digest, name });
    }
    return out.written();
}

test "checksums match sha256sum's output for the same files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "zeptos-b", .data = "abc" });
    try tmp.dir.writeFile(io, .{ .sub_path = "zeptos-a", .data = "" });
    // From `printf abc | sha256sum` and `printf '' | sha256sum` (FIPS 180-2 examples).
    try std.testing.expectEqualStrings(
        \\e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  zeptos-a
        \\ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  zeptos-b
        \\
    , try checksums(arena_state.allocator(), io, tmp.dir));
}
