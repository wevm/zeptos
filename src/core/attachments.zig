//! Files a prompt carries beside its text: images and PDFs, as base64, written into a user message
//! in each provider's content shape. Pure: it validates bytes and writes into a caller buffer.
//!
//! Shapes, per provider:
//! - Anthropic Messages: an `image` block or a `document` block with a `base64` source, as the
//!   Messages API documents them and as Claude Code 2.1.337 sends a pasted image.
//! - OpenAI Responses: an `input_image` item with a data URL and `detail: "high"`, Codex CLI's
//!   `DEFAULT_IMAGE_DETAIL` (`codex-rs/protocol/src/models.rs:1049`, `codex-rs/user-input/src/
//!   resolved_user_input.rs` `into_message`, openai/codex rust-v0.174.0 `2d42293d`), and an
//!   `input_file` item with `filename` and a data URL for a PDF.
//! - Chat Completions: an `image_url` part and a `file` part, each with a data URL.
//!
//! Attachments go before the prompt's text in every shape. Anthropic's vision guide recommends
//! images before text. Codex CLI keeps the order the user typed, which a host that sends one
//! prompt and its files cannot express, so the engine picks the same order for all three.
const std = @import("std");
const builtin = @import("builtin");
const json = @import("json.zig");
const sums = @import("digest.zig");

/// The media types a prompt may carry: the four image types every provider accepts, and PDF.
pub const Kind = enum {
    png,
    jpeg,
    gif,
    webp,
    pdf,

    pub fn mediaType(kind: Kind) []const u8 {
        return switch (kind) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .gif => "image/gif",
            .webp => "image/webp",
            .pdf => "application/pdf",
        };
    }

    pub fn image(kind: Kind) bool {
        return kind != .pdf;
    }
};

pub fn kindOf(media_type: []const u8) ?Kind {
    for (std.enums.values(Kind)) |kind| {
        if (std.mem.eql(u8, media_type, kind.mediaType())) return kind;
    }
    return null;
}

/// One file of a prompt. `data` is standard base64 with padding. `name` is the file's name, which
/// only a PDF sends, and may be empty. `sha256` is the digest of the decoded bytes, which
/// `input.accepted` reports so a host can find the file it stored without keeping its own index.
pub const Attachment = struct {
    kind: Kind,
    data: []const u8,
    name: []const u8 = "",
    sha256: [32]u8 = @splat(0),
};

/// The SHA-256 of the bytes `data` encodes, decoded a block at a time. `data` must be valid base64.
pub fn digest(data: []const u8) [32]u8 {
    std.debug.assert(validBase64(data));
    if (comptime builtin.cpu.arch.isWasm()) return digestSmall(data);
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var bytes: [3 * 1024]u8 = undefined;
    var at: usize = 0;
    while (at < data.len) {
        const chunk = data[at..@min(data.len, at + 4 * 1024)];
        const n = decodedLen(chunk);
        std.base64.standard.Decoder.decode(bytes[0..n], chunk) catch unreachable;
        hash.update(bytes[0..n]);
        at += chunk.len;
    }
    return hash.finalResult();
}

/// `digest` without the standard library's hash and decoder, whose unrolled rounds and tables add
/// 17 KB to `zeptos-remote.wasm`.
fn digestSmall(data: []const u8) [32]u8 {
    var hash: sums.Sha256 = .{};
    var bits: u32 = 0;
    for (data, 1..) |c, count| {
        const value: u32 = switch (c) {
            'A'...'Z' => c - 'A',
            'a'...'z' => c - 'a' + 26,
            '0'...'9' => c - '0' + 52,
            '+' => 62,
            '/' => 63,
            else => 0,
        };
        bits = bits << 6 | value;
        if (count % 4 != 0) continue;
        const three = [_]u8{ @truncate(bits >> 16), @truncate(bits >> 8), @truncate(bits) };
        hash.update(three[0..decodedLen(data[count - 4 .. count])]);
    }
    return hash.finalResult();
}

/// The bytes that valid base64 decodes to.
pub fn decodedLen(data: []const u8) usize {
    std.debug.assert(data.len % 4 == 0);
    const padding = data.len - std.mem.trimEnd(u8, data, "=").len;
    return data.len / 4 * 3 - padding;
}

/// The most files one prompt carries, Anthropic's limit of images in one request.
pub const max_count = 20;

/// Whether `data` is non-empty standard base64 with padding, whose unused last bits are zero, as
/// std's decoder requires (RFC 4648, section 3.5). Bytes from a host are checked here before they
/// go into a request unescaped.
pub fn validBase64(data: []const u8) bool {
    if (data.len == 0 or data.len % 4 != 0) return false;
    const body = std.mem.trimEnd(u8, data, "=");
    if (data.len - body.len > 2) return false;
    for (body) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '+', '/' => {},
        else => return false,
    };
    // One `=` leaves two unused bits in the last character, and two leave four.
    const last = std.mem.indexOfScalar(u8, &std.base64.standard_alphabet_chars, body[body.len - 1]).?;
    const unused = (@as(u32, 1) << @intCast(2 * (data.len - body.len))) - 1;
    return last & unused == 0;
}

/// Each attachment as an Anthropic content block, followed by a comma.
pub fn writeMessages(out: *json.Out, list: []const Attachment) json.Error!void {
    for (list) |a| {
        std.debug.assert(validBase64(a.data));
        try out.raw(if (a.kind.image())
            "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\""
        else
            "{\"type\":\"document\",\"source\":{\"type\":\"base64\",\"media_type\":\"");
        try out.raw(a.kind.mediaType());
        try out.raw("\",\"data\":\"");
        try out.raw(a.data);
        try out.raw("\"}},");
    }
}

/// Each attachment as a Responses input item, followed by a comma.
pub fn writeResponses(out: *json.Out, list: []const Attachment) json.Error!void {
    for (list) |a| {
        std.debug.assert(validBase64(a.data));
        if (a.kind.image()) {
            try out.raw("{\"type\":\"input_image\",\"image_url\":");
            try dataUrl(out, a);
            try out.raw(",\"detail\":\"high\"},");
        } else {
            try out.raw("{\"type\":\"input_file\",\"filename\":");
            try out.string(if (a.name.len > 0) a.name else "document.pdf");
            try out.raw(",\"file_data\":");
            try dataUrl(out, a);
            try out.raw("},");
        }
    }
}

/// Each attachment as a Chat Completions content part, followed by a comma.
pub fn writeChat(out: *json.Out, list: []const Attachment) json.Error!void {
    for (list) |a| {
        std.debug.assert(validBase64(a.data));
        if (a.kind.image()) {
            try out.raw("{\"type\":\"image_url\",\"image_url\":{\"url\":");
            try dataUrl(out, a);
            try out.raw("}},");
        } else {
            try out.raw("{\"type\":\"file\",\"file\":{\"filename\":");
            try out.string(if (a.name.len > 0) a.name else "document.pdf");
            try out.raw(",\"file_data\":");
            try dataUrl(out, a);
            try out.raw("}},");
        }
    }
}

/// Each attachment as an Interactions content part, followed by a comma. `DocumentContent` has no
/// file name, so a PDF's is left out.
pub fn writeInteractions(out: *json.Out, list: []const Attachment) json.Error!void {
    for (list) |a| {
        std.debug.assert(validBase64(a.data));
        try out.raw(if (a.kind.image())
            "{\"type\":\"image\",\"mime_type\":\""
        else
            "{\"type\":\"document\",\"mime_type\":\"");
        try out.raw(a.kind.mediaType());
        try out.raw("\",\"data\":\"");
        try out.raw(a.data);
        try out.raw("\"},");
    }
}

/// The most bytes any writer writes for `list`.
pub fn overhead(list: []const Attachment) usize {
    var n: usize = 0;
    for (list) |a| n += a.data.len + a.name.len * 6 + 160;
    return n;
}

fn dataUrl(out: *json.Out, a: Attachment) json.Error!void {
    try out.raw("\"data:");
    try out.raw(a.kind.mediaType());
    try out.raw(";base64,");
    try out.raw(a.data);
    try out.byte('"');
}

/// The bytes `encode` writes for `list`.
pub fn encodedLen(list: []const Attachment) usize {
    var n: usize = 0;
    for (list) |a| n += 41 + a.name.len + a.data.len;
    return n;
}

/// `list` as one blob that a request owns and the journal stores whole: per file, its kind's byte,
/// its digest, then its name and its data, each after a little-endian u32 length.
pub fn encode(list: []const Attachment, buf: []u8) void {
    std.debug.assert(buf.len == encodedLen(list));
    std.debug.assert(list.len <= max_count);
    var at: usize = 0;
    for (list) |a| {
        buf[at] = @backingInt(a.kind);
        @memcpy(buf[at + 1 ..][0..32], &a.sha256);
        at += 33;
        inline for (.{ a.name, a.data }) |field| {
            std.mem.writeInt(u32, buf[at..][0..4], @intCast(field.len), .little);
            @memcpy(buf[at + 4 ..][0..field.len], field);
            at += 4 + field.len;
        }
    }
    std.debug.assert(at == buf.len);
}

/// The files of a blob `encode` wrote, borrowing it, into `out`. A blob from the journal is
/// outside the process, so every length, kind, and data byte is checked.
pub fn decode(blob: []const u8, out: *[max_count]Attachment) error{Corrupt}![]const Attachment {
    var n: usize = 0;
    var at: usize = 0;
    while (at < blob.len) : (n += 1) {
        if (n == max_count) return error.Corrupt;
        const kind = std.enums.fromInt(Kind, blob[at]) orelse return error.Corrupt;
        if (blob.len - at < 33) return error.Corrupt;
        const sha256 = blob[at + 1 ..][0..32].*;
        at += 33;
        var fields: [2][]const u8 = undefined;
        for (&fields) |*field| {
            if (blob.len - at < 4) return error.Corrupt;
            const len = std.mem.readInt(u32, blob[at..][0..4], .little);
            at += 4;
            if (blob.len - at < len) return error.Corrupt;
            field.* = blob[at..][0..len];
            at += len;
        }
        if (!validBase64(fields[1]) or !std.unicode.utf8ValidateSlice(fields[0])) return error.Corrupt;
        out[n] = .{ .kind = kind, .name = fields[0], .data = fields[1], .sha256 = sha256 };
    }
    std.debug.assert(at == blob.len);
    return out[0..n];
}

const testing = std.testing;

const sample = [_]Attachment{
    .{ .kind = .png, .data = "iVBORw==" },
    .{ .kind = .pdf, .data = "JVBERi0=", .name = "plan \"v2\".pdf", .sha256 = @splat(7) },
};

test "a digest decodes the data across its blocks" {
    // 6000 bytes of base64 cross the 4096-byte block, and the padding ends the last one.
    var raw: [4499]u8 = undefined;
    for (&raw, 0..) |*b, i| b.* = @truncate(i *% 31);
    var data: [std.base64.standard.Encoder.calcSize(raw.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&data, &raw);
    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&raw, &expected, .{});
    try testing.expectEqualSlices(u8, &expected, &digest(&data));
}

test "each provider's shape puts the files first, and a PDF keeps its name" {
    var buffer: [1024]u8 = undefined;
    var out: json.Out = .init(&buffer);
    try writeMessages(&out, &sample);
    try testing.expectEqualStrings(
        "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\"," ++
            "\"data\":\"iVBORw==\"}},{\"type\":\"document\",\"source\":{\"type\":\"base64\"," ++
            "\"media_type\":\"application/pdf\",\"data\":\"JVBERi0=\"}},",
        out.written(),
    );
    out = .init(&buffer);
    try writeResponses(&out, &sample);
    try testing.expectEqualStrings(
        "{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,iVBORw==\"," ++
            "\"detail\":\"high\"},{\"type\":\"input_file\",\"filename\":\"plan \\\"v2\\\".pdf\"," ++
            "\"file_data\":\"data:application/pdf;base64,JVBERi0=\"},",
        out.written(),
    );
    try testing.expect(out.written().len <= overhead(&sample));
    out = .init(&buffer);
    try writeChat(&out, sample[1..]);
    try testing.expectEqualStrings(
        "{\"type\":\"file\",\"file\":{\"filename\":\"plan \\\"v2\\\".pdf\"," ++
            "\"file_data\":\"data:application/pdf;base64,JVBERi0=\"}},",
        out.written(),
    );
}

test "a blob decodes to the files it encodes, and a damaged one is corrupt" {
    var blob: [encodedLen(&sample)]u8 = undefined;
    encode(&sample, &blob);
    var files: [max_count]Attachment = undefined;
    const back = try decode(&blob, &files);
    try testing.expectEqual(2, back.len);
    try testing.expectEqual(Kind.pdf, back[1].kind);
    try testing.expectEqualStrings(sample[1].name, back[1].name);
    try testing.expectEqualStrings(sample[1].data, back[1].data);
    try testing.expectEqualSlices(u8, &sample[1].sha256, &back[1].sha256);
    try testing.expectEqual(0, (try decode("", &files)).len);

    // A cut blob, an unknown kind, and data that is not base64.
    try testing.expectError(error.Corrupt, decode(blob[0 .. blob.len - 1], &files));
    var bad = blob;
    bad[0] = 9;
    try testing.expectError(error.Corrupt, decode(&bad, &files));
    bad = blob;
    bad[41] = '*';
    try testing.expectError(error.Corrupt, decode(&bad, &files));
}

test "base64 needs padding to a multiple of four and its own alphabet" {
    try testing.expect(validBase64("iVBORw=="));
    try testing.expect(validBase64("abcd"));
    try testing.expect(!validBase64(""));
    try testing.expect(!validBase64("abc"));
    try testing.expect(!validBase64("ab=c"));
    try testing.expect(!validBase64("a==="));
    try testing.expect(!validBase64("ab\"c"));
    try testing.expectEqual(Kind.webp, kindOf("image/webp").?);
    try testing.expectEqual(null, kindOf("image/svg+xml"));
}

test "fuzz: base64 and blobs are read as std.base64 and the encoder define them" {
    // Fuzzed with `zig build fuzz --fuzz`. Without it, the corpus runs once: two files, data whose
    // unused last bits are set, a blob cut inside a length, and one of an unknown kind.
    var blob: [encodedLen(&sample)]u8 = undefined;
    encode(&sample, &blob);
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        &(length(blob.len) ++ blob),
        &(length(4) ++ "ab==".*),
        &(length(36) ++ @as([36]u8, @splat(0))),
        &(length(1) ++ [_]u8{9}),
    } });
}

/// A length as `Smith` reads it before a slice.
fn length(comptime n: u32) [4]u8 {
    return std.mem.toBytes(std.mem.nativeToLittle(u32, n));
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input: [1024]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];

    const decoder = std.base64.standard.Decoder;
    const decoded: ?[]const u8 = decoded: {
        const size = decoder.calcSizeForSlice(bytes) catch break :decoded null;
        const out = try arena.alloc(u8, size);
        decoder.decode(out, bytes) catch break :decoded null;
        break :decoded out;
    };
    try testing.expectEqual(decoded != null and bytes.len > 0, validBase64(bytes));
    if (validBase64(bytes)) {
        var want: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(decoded.?, &want, .{});
        try testing.expectEqual(want, digest(bytes));
    }

    var files: [max_count]Attachment = undefined;
    const list = decode(bytes, &files) catch return;
    const again = try arena.alloc(u8, encodedLen(list));
    encode(list, again);
    try testing.expectEqualSlices(u8, bytes, again);
    const buffer = try arena.alloc(u8, overhead(list));
    for ([_]*const fn (*json.Out, []const Attachment) json.Error!void{
        writeMessages, writeResponses, writeChat,
    }) |write| {
        var out: json.Out = .init(buffer);
        try write(&out, list);
        const text = try std.mem.concat(arena, u8, &.{ "[", out.written(), "null]" });
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
        try testing.expectEqual(list.len + 1, value.array.items.len);
    }
}
