//! Finishes an import of a newer provider list: `pull REVISION ADDRESSES BODY`.
//!
//! REVISION, the commit the list came from, becomes the pin of `models` in `oracle.lock`. BODY gets
//! the pull request's text in Markdown: what the import changed in the providers' ids, addresses,
//! and key variables, and ADDRESSES, the report of `zig build addresses`.
//!
//! REVISION comes from a job that ran the list's own scripts, so only 40 hexadecimal digits pass.
const std = @import("std");

const definitions = "bindings/zig/core/providers.zig";
const lock = "oracle.lock";

const intro =
    \\The provider list moved, and this imports it. Users send their keys to these addresses, so read
    \\each one that changed. Close and reopen the pull request to run Verify, since a workflow opened
    \\it.
    \\
;

/// How a line of the definitions starts that decides where a key goes.
const routing = [_][]const u8{
    "pub const ", ".base_url", ".{ .protocol", ".key_env", ".id",
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.Usage;
    const revision = args[1];
    if (!isRevision(revision)) {
        std.debug.print("the revision is not 40 hexadecimal digits\n", .{});
        return error.InvalidRevision;
    }
    const report = try cwd.readFileAlloc(io, args[2], arena, .limited(1 << 20));
    const diff = try std.process.run(arena, io, .{
        .argv = &.{ "git", "diff", "-U0", "--", definitions },
        .stdout_limit = .limited(64 << 20),
    });
    if (!diff.term.success()) return error.Git;
    var body: std.Io.Writer.Allocating = .init(arena);
    try body.writer.writeAll(intro ++ "\n```diff\n");
    var lines = std.mem.splitScalar(u8, diff.stdout, '\n');
    while (lines.next()) |line| if (routes(line)) try body.writer.print("{s}\n", .{line});
    try body.writer.print("```\n\n{s}", .{report});

    const pins = try cwd.readFileAlloc(io, lock, arena, .limited(1 << 20));
    try cwd.writeFile(io, .{ .sub_path = lock, .data = try repin(arena, pins, revision) });
    try cwd.writeFile(io, .{ .sub_path = args[3], .data = body.written() });
}

fn isRevision(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isHex(c)) return false;
    return text.len == 40;
}

/// Whether a line of the diff adds or removes where a provider's requests or its key go.
fn routes(line: []const u8) bool {
    if (line.len == 0 or (line[0] != '+' and line[0] != '-')) return false;
    const text = std.mem.trimStart(u8, line[1..], " ");
    for (routing) |start| if (std.mem.startsWith(u8, text, start)) return true;
    return false;
}

/// `pins` with the revision of the `models` line replaced.
fn repin(arena: std.mem.Allocator, pins: []const u8, revision: []const u8) ![]const u8 {
    std.debug.assert(isRevision(revision));
    const line = (std.mem.find(u8, pins, "\nmodels ") orelse return error.NoPin) + 1;
    const end = std.mem.findScalarPos(u8, pins, line, '\n') orelse pins.len;
    var words = std.mem.tokenizeScalar(u8, pins[line..end], ' ');
    while (words.next()) |word| if (isRevision(word)) {
        const at = line + words.index - word.len;
        return std.mem.concat(arena, u8, &.{ pins[0..at], revision, pins[at + word.len ..] });
    };
    return error.NoPin;
}
