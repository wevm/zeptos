//! What Read returns for an image, a PDF, or a Jupyter notebook, and the bytes that tell them
//! apart. Pure: `workspace.zig` reads the files.
//!
//! The result is one JSON object, `{"content":[...]}`, of the items that Claude Code's `Read`
//! resolves to in a cell (`src/core/harness/claude/code-tools.json`): `input_text`, `input_image`
//! with a data URL, and `input_file` with one. The engine turns the items of a direct call into
//! `tool_result` blocks (`codemode.readBlocks`). A text file's result starts with a line number, so
//! no other Read result starts with `{`.
//!
//! The texts and the notebook's form are Claude Code 2.1.337's, whose Read ran on the files that
//! `tests/fixtures/zeptos/README.md` names under `read-media.json`. Differences:
//! - Claude Code scales a larger image down to 2,000 pixels a side. zeptos has no image codec, so it
//!   names a command that does.
//! - Claude Code renders the `pages` of a PDF with `pdftoppm`, and sends a whole PDF of any length.
//!   zeptos sends a whole PDF of at most 10 pages, the length that Read's description allows without
//!   `pages`, and names a command for a longer one. The provider refuses a PDF past its own limit,
//!   and the file would then stay in every later request.
//! - Claude Code reads a PDF whose name lacks `.pdf` as text. zeptos knows it by its first bytes, as
//!   both do an image.
//! - Claude Code sends a notebook's image of any size. zeptos names the size of one past 2,000 pixels
//!   a side instead, since the provider refuses it once a request holds many images.
//! - The error for a notebook that is not JSON leaves out the parser's own words.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const testing = std.testing;

/// The largest image, 2 MB in base64. The API takes 5 MB, but each request carries every image of the
/// history, and holds at most 32 MB.
pub const max_image_bytes: u32 = 1_500_000;
/// The largest PDF, 4 MB in base64.
pub const max_pdf_bytes: u32 = 3_000_000;
/// The largest side of an image. The API refuses a longer one in a request of many images.
pub const max_side: u32 = 2000;
/// The longest PDF Read sends.
pub const max_pages: u32 = 10;
/// The largest PDF whose pages cannot be counted, since its page tree is compressed. A page of
/// text takes about 3 KB, so this many bytes hold fewer than the 100 pages the API accepts.
pub const max_uncounted_bytes: u32 = 300_000;
/// The most outputs of one notebook cell, in bytes of text and base64.
const max_outputs: u32 = 10_000;

pub const Kind = enum {
    png,
    jpeg,
    gif,
    webp,

    fn mediaType(kind: Kind) []const u8 {
        return switch (kind) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .gif => "image/gif",
            .webp => "image/webp",
        };
    }
};

/// The image format that `head`, the first bytes of a file, starts with.
pub fn kindOf(head: []const u8) ?Kind {
    if (std.mem.startsWith(u8, head, "\x89PNG\r\n\x1a\n")) return .png;
    if (std.mem.startsWith(u8, head, "\xff\xd8\xff")) return .jpeg;
    if (std.mem.startsWith(u8, head, "GIF87a") or std.mem.startsWith(u8, head, "GIF89a")) return .gif;
    if (head.len < 12 or !std.mem.eql(u8, head[8..12], "WEBP")) return null;
    return if (std.mem.startsWith(u8, head, "RIFF")) .webp else null;
}

pub const Size = struct { width: u32, height: u32 };

/// The dimensions an image's header names, or null when the header is cut or damaged.
pub fn sizeOf(kind: Kind, bytes: []const u8) ?Size {
    const size: Size = switch (kind) {
        .png => if (bytes.len < 24 or !std.mem.eql(u8, bytes[12..16], "IHDR")) return null else .{
            .width = std.mem.readInt(u32, bytes[16..20], .big),
            .height = std.mem.readInt(u32, bytes[20..24], .big),
        },
        .gif => if (bytes.len < 10) return null else .{
            .width = std.mem.readInt(u16, bytes[6..8], .little),
            .height = std.mem.readInt(u16, bytes[8..10], .little),
        },
        .jpeg => jpegSize(bytes) orelse return null,
        .webp => webpSize(bytes) orelse return null,
    };
    return if (size.width == 0 or size.height == 0) null else size;
}

/// The size in a JPEG's frame header, the first `SOF` segment.
fn jpegSize(bytes: []const u8) ?Size {
    var at: u32 = 2;
    // Each segment is a marker and a length of at least 2, so the loop moves on.
    while (at + 9 <= bytes.len) {
        if (bytes[at] != 0xff) return null;
        const marker = bytes[at + 1];
        if (marker == 0xff) {
            at += 1;
            continue;
        }
        const frame = marker >= 0xc0 and marker <= 0xcf;
        // The range also holds the Huffman tables, a reserved marker, and the arithmetic tables.
        if (frame and marker != 0xc4 and marker != 0xc8 and marker != 0xcc) return .{
            .height = std.mem.readInt(u16, bytes[at + 5 ..][0..2], .big),
            .width = std.mem.readInt(u16, bytes[at + 7 ..][0..2], .big),
        };
        const len = std.mem.readInt(u16, bytes[at + 2 ..][0..2], .big);
        if (len < 2) return null;
        at += 2 + @as(u32, len);
    }
    return null;
}

/// The size in a WebP's first chunk: lossy, lossless, or extended.
fn webpSize(bytes: []const u8) ?Size {
    if (bytes.len < 30) return null;
    const chunk = bytes[12..16];
    if (std.mem.eql(u8, chunk, "VP8 ")) return .{
        .width = std.mem.readInt(u16, bytes[26..28], .little) & 0x3fff,
        .height = std.mem.readInt(u16, bytes[28..30], .little) & 0x3fff,
    };
    if (std.mem.eql(u8, chunk, "VP8L")) {
        const bits = std.mem.readInt(u32, bytes[21..25], .little);
        return .{ .width = (bits & 0x3fff) + 1, .height = (bits >> 14 & 0x3fff) + 1 };
    }
    if (std.mem.eql(u8, chunk, "VP8X")) return .{
        .width = @as(u32, std.mem.readInt(u24, bytes[24..27], .little)) + 1,
        .height = @as(u32, std.mem.readInt(u24, bytes[27..30], .little)) + 1,
    };
    return null;
}

/// What a file with an image's name holds instead of one.
pub fn detected(arena: Allocator, head: []const u8) error{OutOfMemory}![]const u8 {
    assert(head.len > 0);
    if (std.mem.startsWith(u8, head, "%PDF")) return "PDF document";
    const text = std.mem.trimStart(u8, head, " \t\r\n");
    const what: ?[]const u8 = if (std.ascii.startsWithIgnoreCase(text, "<!doctype html") or
        std.ascii.startsWithIgnoreCase(text, "<html")) "HTML document" else if (std.mem.startsWith(
        u8,
        text,
        "<?xml",
    ) or std.mem.startsWith(u8, text, "<svg")) "XML/SVG document" else if (text.len > 0 and
        (text[0] == '{' or text[0] == '[')) "JSON/text" else null;
    if (what) |name| {
        const start = try arena.dupe(u8, head[0..@min(head.len, 24)]);
        for (start) |*byte| byte.* = if (std.ascii.isPrint(byte.*)) byte.* else '.';
        return arena.print("{s} (starts with \"{s}\")", .{ name, start });
    }
    var hex: std.ArrayList(u8) = .empty;
    for (head[0..@min(head.len, 8)], 0..) |byte, i|
        try hex.print(arena, "{s}{x:0>2}", .{ if (i > 0) " " else "", byte });
    return arena.print("unrecognized bytes (hex: {s})", .{hex.items});
}

/// How many pages a PDF names in objects that are not compressed, or null for none. The page tree's
/// root counts every page, and each node below it fewer, so the largest count is the PDF's. A
/// count elsewhere, as in bookmarks or a page's text, is not one of pages.
pub fn pagesOf(bytes: []const u8) ?u32 {
    var most: ?u32 = null;
    var objects = std.mem.splitSequence(u8, bytes, "endobj");
    while (objects.next()) |object| {
        const dictionary = object[0 .. std.mem.find(u8, object, "stream") orelse object.len];
        if (!treeNode(dictionary)) continue;
        const key = "/Count";
        const at = std.mem.find(u8, dictionary, key) orelse continue;
        const text = std.mem.trimStart(u8, dictionary[at + key.len ..], pdf_space);
        var end: u32 = 0;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        const count = std.fmt.parseInt(u32, text[0..end], 10) catch continue;
        most = @max(most orelse 0, count);
    }
    return most;
}

const pdf_space = " \t\r\n";

/// Whether a PDF dictionary is a node of the page tree. Its fonts may name types of their own.
fn treeNode(dictionary: []const u8) bool {
    var names = std.mem.splitSequence(u8, dictionary, "/Type");
    _ = names.next();
    while (names.next()) |rest|
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, rest, pdf_space), "/Pages")) return true;
    return false;
}

/// Writes the content items of one result.
pub const Items = struct {
    arena: Allocator,
    out: std.ArrayList(u8) = .empty,
    count: u32 = 0,

    fn open(items: *Items) error{OutOfMemory}!void {
        try items.out.appendSlice(items.arena, if (items.count == 0) "{\"content\":[" else ",");
        items.count += 1;
    }

    pub fn text(items: *Items, value: []const u8) error{OutOfMemory}!void {
        assert(value.len > 0);
        try items.open();
        const json = try std.json.Stringify.valueAlloc(items.arena, value, .{});
        try items.out.print(items.arena, "{{\"text\":{s},\"type\":\"input_text\"}}", .{json});
    }

    /// An image from its base64.
    fn encoded(items: *Items, kind: Kind, data: []const u8) error{OutOfMemory}!void {
        assert(data.len > 0);
        try items.open();
        try items.out.print(
            items.arena,
            "{{\"detail\":\"auto\",\"image_url\":\"data:{s};base64,{s}\",\"type\":\"input_image\"}}",
            .{ kind.mediaType(), data },
        );
    }

    pub fn image(items: *Items, kind: Kind, bytes: []const u8) error{OutOfMemory}!void {
        return items.encoded(kind, try base64(items.arena, bytes));
    }

    pub fn pdf(items: *Items, bytes: []const u8) error{OutOfMemory}!void {
        try items.open();
        try items.out.print(
            items.arena,
            "{{\"file_data\":\"data:application/pdf;base64,{s}\",\"type\":\"input_file\"}}",
            .{try base64(items.arena, bytes)},
        );
    }

    /// The result, which holds at least one item.
    pub fn finish(items: *Items) error{OutOfMemory}![]const u8 {
        assert(items.count > 0);
        try items.out.appendSlice(items.arena, "]}");
        return items.out.items;
    }
};

fn base64(arena: Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    assert(bytes.len > 0);
    assert(bytes.len <= max_pdf_bytes);
    const encoder: std.base64.Base64Encoder = .init(std.base64.standard_alphabet_chars, '=');
    return encoder.encode(try arena.alloc(u8, encoder.calcSize(bytes.len)), bytes);
}

/// A notebook as Read shows it: `items` for its cells, null when it has none, or why it cannot be
/// read.
pub const Notebook = union(enum) { items: ?Items, failed: []const u8 };

pub const not_json = "Notebook file is not valid JSON (it may be truncated, corrupted, or still " ++
    "being written).";
const not_notebook = "Notebook file is not a valid Jupyter notebook (top-level \"cells\" must be " ++
    "an array of cell objects, each with a string or string-array \"source\").";

/// Reads a notebook's JSON.
pub fn notebook(arena: Allocator, bytes: []const u8) error{OutOfMemory}!Notebook {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .failed = not_json },
        };
    const cells = field(root, "cells") orelse return .{ .failed = not_notebook };
    if (cells != .array) return .{ .failed = not_notebook };
    if (cells.array.items.len == 0) return .{ .items = null };
    const info = if (field(root, "metadata")) |meta| field(meta, "language_info") else null;
    const name = if (info) |i| field(i, "name") else null;
    var writer: Writer = .{
        .arena = arena,
        .items = .{ .arena = arena },
        .language = if (name != null and name.? == .string) name.?.string else "python",
    };
    for (cells.array.items, 0..) |cell, index| {
        const known = try writer.cell(cell, @intCast(index));
        if (!known) return .{ .failed = not_notebook };
    }
    try writer.flush();
    assert(writer.items.count > 0);
    return .{ .items = writer.items };
}

/// One output of a cell: its text, and its image as a kind and base64.
const Output = struct {
    text: []const u8 = "",
    image: ?struct { kind: Kind, data: []const u8 } = null,
};

/// Joins a notebook's texts with newlines, and ends the text item at each image.
const Writer = struct {
    arena: Allocator,
    items: Items,
    language: []const u8,
    text: std.ArrayList(u8) = .empty,

    fn flush(w: *Writer) error{OutOfMemory}!void {
        if (w.text.items.len > 0) try w.items.text(w.text.items);
        w.text.clearRetainingCapacity();
    }

    fn part(w: *Writer) error{OutOfMemory}!void {
        if (w.text.items.len > 0) try w.text.append(w.arena, '\n');
    }

    /// Writes one cell and its outputs. False for a value that is no cell.
    fn cell(w: *Writer, value: std.json.Value, index: u32) error{OutOfMemory}!bool {
        const source = try joined(w.arena, field(value, "source") orelse return false) orelse
            return false;
        const kind = stringOf(field(value, "cell_type")) orelse "code";
        const id = stringOf(field(value, "id")) orelse try w.arena.print("cell-{d}", .{index});
        const code = std.mem.eql(u8, kind, "code");
        try w.part();
        try w.text.print(w.arena, "<cell id=\"{s}\">", .{id});
        if (!code) try w.text.print(w.arena, "<cell_type>{s}</cell_type>", .{kind});
        if (code and !std.mem.eql(u8, w.language, "python"))
            try w.text.print(w.arena, "<language>{s}</language>", .{w.language});
        try w.text.print(w.arena, "{s}</cell id=\"{s}\">", .{ source, id });
        const shown = field(value, "outputs") orelse return true;
        if (code and shown == .array) try w.outputs(shown.array.items, index);
        return true;
    }

    fn outputs(w: *Writer, values: []const std.json.Value, index: u32) error{OutOfMemory}!void {
        const read = try w.arena.alloc(Output, values.len);
        var size: u64 = 0;
        for (read, values) |*output, value| {
            output.* = try outputOf(w.arena, value);
            size += output.text.len;
            if (output.image) |image| size += image.data.len;
        }
        if (size > max_outputs) {
            try w.part();
            return w.text.print(w.arena, "\nOutputs are too large to include. Use Bash with: " ++
                "cat <notebook_path> | jq '.cells[{d}].outputs'", .{index});
        }
        for (read) |output| {
            if (output.text.len > 0) {
                try w.part();
                try w.text.print(w.arena, "\n{s}", .{output.text});
            }
            const image = output.image orelse continue;
            try w.flush();
            try w.items.encoded(image.kind, image.data);
        }
    }
};

/// What one output shows. HTML and other rich forms show nothing, since their text form is beside
/// them.
fn outputOf(arena: Allocator, value: std.json.Value) error{OutOfMemory}!Output {
    const kind = stringOf(field(value, "output_type")) orelse "";
    if (std.mem.eql(u8, kind, "stream"))
        return .{ .text = try textOf(arena, field(value, "text")) };
    if (std.mem.eql(u8, kind, "error")) {
        const name = stringOf(field(value, "ename")) orelse "";
        const reason = stringOf(field(value, "evalue")) orelse "";
        var text: std.ArrayList(u8) = .empty;
        try text.print(arena, "{s}: {s}", .{ name, reason });
        const trace = field(value, "traceback") orelse return .{ .text = text.items };
        if (trace != .array) return .{ .text = text.items };
        for (trace.array.items) |line| if (line == .string)
            try text.print(arena, "\n{s}", .{line.string});
        return .{ .text = text.items };
    }
    const rich = std.mem.eql(u8, kind, "display_data") or std.mem.eql(u8, kind, "execute_result");
    if (!rich) return .{ .text = "Outputs of an unknown type are not shown." };
    const data = field(value, "data") orelse return .{};
    var output: Output = .{ .text = try textOf(arena, field(data, "text/plain")) };
    for ([_][]const u8{ "image/png", "image/jpeg" }) |name| {
        const encoded = try imageOf(arena, field(data, name)) orelse continue;
        const size = encoded.size;
        if (@max(size.width, size.height) <= max_side) {
            output.image = .{ .kind = encoded.kind, .data = encoded.data };
        } else output.text = try arena.print(
            "{s}{s}An image of {d}x{d} pixels is not shown, since a read returns at most {d} a side.",
            .{
                output.text,
                if (output.text.len > 0) "\n" else "",
                size.width,
                size.height,
                max_side,
            },
        );
        break;
    }
    return output;
}

/// The image in an output's base64, without white space, or null for data that is no image.
fn imageOf(
    arena: Allocator,
    value: ?std.json.Value,
) error{OutOfMemory}!?struct { kind: Kind, size: Size, data: []const u8 } {
    const text = try textOf(arena, value);
    var data: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    for (text) |c| if (!std.ascii.isWhitespace(c)) data.appendAssumeCapacity(c);
    const decoder: std.base64.Base64Decoder = .init(std.base64.standard_alphabet_chars, '=');
    const size = decoder.calcSizeForSlice(data.items) catch return null;
    if (size < 12) return null;
    const bytes = try arena.alloc(u8, size);
    decoder.decode(bytes, data.items) catch return null;
    const kind = kindOf(bytes) orelse return null;
    const image_size = sizeOf(kind, bytes) orelse return null;
    return .{ .kind = kind, .size = image_size, .data = data.items };
}

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(name) else null;
}

fn stringOf(value: ?std.json.Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn textOf(arena: Allocator, value: ?std.json.Value) error{OutOfMemory}![]const u8 {
    return try joined(arena, value orelse return "") orelse "";
}

/// A notebook's text: a string, or its lines as an array of strings. Null for anything else.
fn joined(arena: Allocator, value: std.json.Value) error{OutOfMemory}!?[]const u8 {
    if (value == .string) return value.string;
    if (value != .array) return null;
    var text: std.ArrayList(u8) = .empty;
    for (value.array.items) |line| {
        if (line != .string) return null;
        try text.appendSlice(arena, line.string);
    }
    return text.items;
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [4096]u8 = undefined;
    const bytes = buffer[0..smith.slice(&buffer)];
    if (bytes.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(std.unicode.utf8ValidateSlice(try detected(arena.allocator(), bytes)));
    if (kindOf(bytes)) |kind| if (sizeOf(kind, bytes)) |size| {
        try testing.expect(size.width > 0);
        try testing.expect(size.height > 0);
    };
    // No count is longer than its digits, and a PDF without one names no pages.
    if (std.mem.find(u8, bytes, "/Count") == null) try testing.expectEqual(null, pagesOf(bytes));
    const read = try notebook(arena.allocator(), bytes);
    if (read != .items) return;
    var items = read.items orelse return;
    // The result is the JSON a cell parses, whatever the notebook holds.
    const Item = struct {
        type: []const u8,
        text: []const u8 = "",
        image_url: []const u8 = "",
        detail: []const u8 = "",
    };
    const Result = struct { content: []const Item };
    const text = try items.finish();
    const result = try std.json.parseFromSliceLeaky(Result, arena.allocator(), text, .{});
    try testing.expectEqual(items.count, result.content.len);
    for (result.content) |item| try testing.expect((item.text.len > 0) != (item.image_url.len > 0));
}

fn corpusEntry(comptime input: []const u8) *const [input.len + 4]u8 {
    const bytes = comptime std.mem.toBytes(
        std.mem.nativeToLittle(u32, input.len),
    ) ++ input[0..input.len].*;
    return &bytes;
}

test "fuzz: a header names a size or none, and a notebook's result is JSON" {
    // Fuzzed with `zig build fuzz --fuzz`. Without it, the corpus runs once.
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        corpusEntry("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01"),
        corpusEntry("\xff\xd8\xff\xe0\x00\x04ab\xff\xc0\x00\x11\x08\x00\x02\x00\x03\x03"),
        corpusEntry("RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x01\x00\x00"),
        corpusEntry("%PDF-1.4\n<</Type/Pages/Count 12/Kids[]>>"),
        corpusEntry("{\"cells\":[{\"cell_type\":\"code\",\"source\":[\"1\\n\",\"2\"],\"outputs\":[" ++
            "{\"output_type\":\"stream\",\"text\":\"\\u001b[1m\"},{\"output_type\":\"display_data\"," ++
            "\"data\":{\"image/png\":\"iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB\"}}]}]}"),
    } });
}
