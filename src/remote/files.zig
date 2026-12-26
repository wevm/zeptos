//! The files a prompt names in a session shared through a remote store (`specs/009-follow` F10).
//!
//! A file sits in the scope `file/<session>/<sha256>`, in the device's own store and in the remote
//! one. Its rows are its bytes as standard base64, cut every `piece_chars`, so each writer of one
//! file writes the same rows and an upload goes on from the scope's length. The digest is of the
//! decoded bytes, in lowercase hex. A `send` command names a file in place of its data:
//!
//!     {"media_type":"image/png","name":"","sha256":"HEX","bytes":68}
//!
//! The process that runs the session joins the rows and checks them against the digest before the
//! engine reads the prompt.
//!
//! Bounds: at most `core.attachments.max_count` files and `max_bytes` bytes in one prompt.
const std = @import("std");
const core = @import("core");

const attachments = core.attachments;
const json = core.json;
const assert = std.debug.assert;

/// The characters of every row but a file's last, which decode without a rest. A request has 30 s,
/// so a row arrives over any connection that sends 18 kB in a second.
pub const piece_chars = 512 << 10;
/// The most decoded bytes the files of one prompt hold. In base64 they fill 29 MiB of the 32 MiB
/// that Anthropic's Messages API accepts, which is the engine's `request_bytes` too.
pub const max_bytes = 22 << 20;

comptime {
    assert(piece_chars % 4 == 0);
}

/// A file as a command names it.
pub const File = struct {
    sha256: [64]u8,
    bytes: u32,

    /// The rows it fills.
    pub fn rows(file: File) u32 {
        const chars = std.base64.standard.Encoder.calcSize(file.bytes);
        return @intCast(std.math.divCeil(usize, chars, piece_chars) catch unreachable);
    }
};

/// Reads the digest and the size of `data`. Null when it is not base64.
pub fn read(data: []const u8) ?File {
    if (data.len > std.math.maxInt(u32) or !attachments.validBase64(data)) return null;
    const bytes = std.base64.standard.Decoder.calcSizeForSlice(data) catch return null;
    const digest = attachments.digest(data);
    return .{ .sha256 = std.fmt.bytesToHex(digest, .lower), .bytes = @intCast(bytes) };
}

/// The files that `command` names without their data, in `arena`. A file that does not read is
/// left out, and the process that runs the session refuses the prompt.
pub fn named(arena: std.mem.Allocator, command: []const u8) error{OutOfMemory}![]const File {
    const Attachment = struct {
        data: ?json.String = null,
        sha256: ?json.String = null,
        bytes: json.Uint(u32) = .{ .value = 0 },
    };
    const Command = struct { attachments: ?[]const Attachment = null };
    const read_command = json.parse(Command, arena, command) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else &.{};
    var files: std.ArrayList(File) = .empty;
    for (read_command.attachments orelse &.{}) |a| {
        if (a.data != null or files.items.len == attachments.max_count) continue;
        const digest = (a.sha256 orelse continue).value;
        if (!isDigest(digest) or a.bytes.value == 0) continue;
        try files.append(arena, .{ .sha256 = digest[0..64].*, .bytes = a.bytes.value });
    }
    assert(files.items.len <= attachments.max_count);
    return files.items;
}

/// Whether `text` is a digest in lowercase hex, which needs no escape in a scope.
pub fn isDigest(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}
