//! Frames an MCP tool's result for the model, as each harness's oracle frames it.
//!
//! The host answers a call of an MCP tool with an envelope: `{"result":<CallToolResult>,
//! "wall_us":N}`, the server's result as it arrived and the call's wall time in microseconds.
//! The engine frames it once when the answer arrives and again when a resumed turn replays the
//! journaled envelope, so both give the same bytes.
//!
//! The shapes come from `zig build capture` (`tests/oracle/claude-code/mcp.json` and
//! `tests/oracle/codex/mcp.json`, Claude Code 2.1.337 and Codex CLI 0.174.0):
//! - Claude: an error result is its text blocks joined by newlines, and structured content is its
//!   JSON, each as one string. Otherwise text and image blocks stay blocks, and a resource link or
//!   an embedded resource becomes text from `claude/mcp.json`. Annotations drop.
//! - Codex, direct: `Wall time: N seconds\nOutput:` from `codex/mcp.json`, then an `input_text`
//!   per text block, an `input_image` per image, and the JSON of any other block. Structured
//!   content makes the whole output one string.
//! - Codex, in a cell: the `CallToolResult` object with `content`, `structuredContent`, and
//!   `isError`.
//! Codex rebuilds each block with rmcp's types (modelcontextprotocol/rust-sdk `b11a40d8`,
//! `crates/rmcp/src/model/content.rs` and `resource.rs`), so a block is written in their field
//! order and unknown fields drop. Values zeptos does not type, such as annotations, are copied
//! as the server wrote them.
//!
//! Differences from the oracles: Claude Code adds `[Image: source: <path>]` after an image it
//! saves to disk, and zeptos saves nothing. A block of an unknown type, which neither capture
//! shows, becomes its JSON as text in every harness. The claude form leaves out a text block of
//! white space, which the Messages API refuses. A `structuredContent` that is null counts as
//! absent, as rmcp reads it. An image that no provider reads, by its type or its base64, becomes
//! zeptos's own text, since the provider would refuse every later request of the session.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const core = @import("core");
const claude_texts = core.harness.claude.mcp;
const codex_texts = core.harness.codex.mcp;

/// An image block's detail as Codex CLI sends it: one of its four details, or `high`.
fn imageDetail(block: Value) []const u8 {
    const meta = field(block, "_meta") orelse return "high";
    const detail = stringOf(field(meta, "codex/imageDetail")) orelse return "high";
    for ([_][]const u8{ "auto", "low", "high", "original" }) |known| {
        if (std.mem.eql(u8, detail, known)) return known;
    }
    return "high";
}

/// Whether the providers read an image block: base64 of a type that a prompt's image may have.
fn isReadable(block: Value) bool {
    const kind = core.attachments.kindOf(stringOf(field(block, "mimeType")) orelse return false);
    if (kind == null or !kind.?.image()) return false;
    return core.attachments.validBase64(stringOf(field(block, "data")) orelse return false);
}

/// The text in place of an image that the providers do not read, zeptos's own.
fn unreadable(w: *W, block: Value) W.Error!void {
    try w.writeAll("The tool returned an image that the model cannot read. Its type is \\\"");
    try escaped(w, stringOf(field(block, "mimeType")) orelse "");
    try w.writeAll("\\\".");
}

/// The result text of an MCP call whose answer is not an envelope this module reads,
/// zeptos's own.
pub const invalid_text = "The MCP server returned a result zeptos cannot read.";

/// How the result reaches the model.
pub const Form = enum { claude, codex, cell };

/// The framed result: a JSON value to send as is, and whether it reports an error.
pub const Framed = struct { json: []const u8, is_error: bool };

pub const Error = error{ OutOfMemory, InvalidResult };

/// Frames `envelope` for `form`. `server` names the tool's server, which Claude's embedded
/// resource text names. The result lives in `arena`.
pub fn frame(arena: Allocator, form: Form, server: []const u8, envelope: []const u8) Error!Framed {
    std.debug.assert(server.len > 0);
    const root = std.json.parseFromSliceLeaky(
        Value,
        arena,
        envelope,
        .{ .parse_numbers = false },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResult,
    };
    if (root != .object) return error.InvalidResult;
    const result = root.object.get("result") orelse return error.InvalidResult;
    if (result != .object) return error.InvalidResult;
    const content: []const Value = if (result.object.get("content")) |c| switch (c) {
        .array => |a| a.items,
        else => return error.InvalidResult,
    } else &.{};
    const is_error = if (result.object.get("isError")) |e| e == .bool and e.bool else false;
    const wall_us: u64 = if (root.object.get("wall_us")) |v| switch (v) {
        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch return error.InvalidResult,
        else => return error.InvalidResult,
    } else 0;
    var out: W.Allocating = .init(arena);
    const ctx: Ctx = .{
        .w = &out.writer,
        .arena = arena,
        .content = content,
        .structured = structured: {
            const value = result.object.get("structuredContent") orelse break :structured null;
            break :structured if (value == .null) null else value;
        },
        .is_error = is_error,
    };
    (switch (form) {
        .claude => ctx.claude(server),
        .codex => ctx.codex(wall_us),
        .cell => ctx.cell(),
    }) catch return error.OutOfMemory;
    std.debug.assert(out.written().len > 0);
    return .{ .json = out.written(), .is_error = is_error };
}

const W = std.Io.Writer;

const Ctx = struct {
    w: *W,
    arena: Allocator,
    content: []const Value,
    structured: ?Value,
    is_error: bool,

    fn claude(ctx: Ctx, server: []const u8) W.Error!void {
        const w = ctx.w;
        if (ctx.is_error) {
            try w.writeByte('"');
            var first = true;
            for (ctx.content) |block| {
                const t = textOf(block) orelse continue;
                if (!first) try escaped(w, "\n");
                try escaped(w, t);
                first = false;
            }
            return w.writeByte('"');
        }
        if (ctx.structured) |s| {
            try w.writeByte('"');
            try escaped(w, try ctx.json(s, false));
            return w.writeByte('"');
        }
        try w.writeByte('[');
        var first = true;
        for (ctx.content) |block| {
            const kind = typeOf(block);
            if (std.mem.eql(u8, kind, "text") and isBlank(textOf(block) orelse "")) continue;
            if (!first) try w.writeByte(',');
            first = false;
            const image = std.mem.eql(u8, kind, "image");
            if (image and isReadable(block)) {
                try w.writeAll(
                    "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"",
                );
                try escaped(w, stringOf(field(block, "mimeType")) orelse "");
                try w.writeAll("\",\"data\":\"");
                try escaped(w, stringOf(field(block, "data")) orelse "");
                try w.writeAll("\"}}");
                continue;
            }
            try w.writeAll("{\"type\":\"text\",\"text\":\"");
            if (std.mem.eql(u8, kind, "text")) {
                try escaped(w, textOf(block) orelse "");
            } else if (std.mem.eql(u8, kind, "resource_link")) {
                try fill(w, claude_texts.resource_link, block, server);
            } else if (std.mem.eql(u8, kind, "resource")) {
                try fill(w, claude_texts.resource, field(block, "resource") orelse block, server);
            } else if (image) {
                try unreadable(w, block);
            } else try escaped(w, try ctx.json(block, false));
            try w.writeAll("\"}");
        }
        try w.writeByte(']');
    }

    fn codex(ctx: Ctx, wall_us: u64) W.Error!void {
        const w = ctx.w;
        if (ctx.structured) |s| {
            try w.writeByte('"');
            try header(w, wall_us);
            try escaped(w, "\n");
            try escaped(w, try ctx.json(s, false));
            return w.writeByte('"');
        }
        try w.writeAll("[{\"type\":\"input_text\",\"text\":\"");
        try header(w, wall_us);
        try w.writeAll("\"}");
        for (ctx.content) |block| {
            const image = std.mem.eql(u8, typeOf(block), "image");
            if (image and isReadable(block)) {
                try w.writeAll(",{\"type\":\"input_image\",\"image_url\":\"data:");
                try escaped(w, stringOf(field(block, "mimeType")) orelse "");
                try w.writeAll(";base64,");
                try escaped(w, stringOf(field(block, "data")) orelse "");
                // Codex takes the detail from `_meta["codex/imageDetail"]` when it names one, else
                // `high` (`from_mcp_content_block`, `codex-rs/protocol/src/models/mcp_content.rs`).
                try w.writeAll("\",\"detail\":\"");
                try w.writeAll(imageDetail(block));
                try w.writeAll("\"}");
                continue;
            }
            try w.writeAll(",{\"type\":\"input_text\",\"text\":\"");
            if (image) try unreadable(w, block) else {
                try escaped(w, textOf(block) orelse try ctx.json(block, true));
            }
            try w.writeAll("\"}");
        }
        try w.writeByte(']');
    }

    fn cell(ctx: Ctx) W.Error!void {
        const w = ctx.w;
        try w.writeAll("{\"content\":[");
        for (ctx.content, 0..) |block, i| {
            if (i > 0) try w.writeByte(',');
            try writeBlock(w, block);
        }
        try w.writeByte(']');
        if (ctx.structured) |s| {
            try w.writeAll(",\"structuredContent\":");
            try std.json.Stringify.value(s, .{}, w);
        }
        if (ctx.is_error) try w.writeAll(",\"isError\":true");
        try w.writeByte('}');
    }

    /// `value`'s JSON in `arena`, a block in rmcp's field order when `block`.
    fn json(ctx: Ctx, value: Value, block: bool) W.Error![]const u8 {
        var out: W.Allocating = .init(ctx.arena);
        if (block) try writeBlock(
            &out.writer,
            value,
        ) else try std.json.Stringify.value(value, .{}, &out.writer);
        return out.written();
    }
};

/// The field order of each block type in rmcp `b11a40d8`, after `type`.
const orders = [_]struct { kind: []const u8, fields: []const []const u8 }{
    .{ .kind = "text", .fields = &.{ "text", "_meta", "annotations" } },
    .{ .kind = "image", .fields = &.{ "data", "mimeType", "_meta", "annotations" } },
    .{ .kind = "audio", .fields = &.{ "data", "mimeType", "_meta", "annotations" } },
    .{ .kind = "resource", .fields = &.{ "resource", "_meta", "annotations" } },
    .{
        .kind = "resource_link",
        .fields = &.{
            "uri",
            "name",
            "title",
            "description",
            "mimeType",
            "size",
            "icons",
            "_meta",
            "annotations",
        },
    },
};
/// The field order of an embedded resource's contents in rmcp `b11a40d8`.
const resource_fields = [_][]const u8{ "uri", "mimeType", "text", "blob", "_meta" };

/// A block as rmcp writes it: `type`, then its fields in rmcp's order, unknown fields dropped. A
/// block of an unknown type is written as it arrived.
fn writeBlock(w: *W, block: Value) W.Error!void {
    const kind = typeOf(block);
    const order = for (orders) |o| {
        if (std.mem.eql(u8, o.kind, kind)) break o.fields;
    } else return std.json.Stringify.value(block, .{}, w);
    try w.writeAll("{\"type\":");
    try std.json.Stringify.value(kind, .{}, w);
    for (order) |name| {
        const v = field(block, name) orelse continue;
        try w.writeByte(',');
        try std.json.Stringify.value(name, .{}, w);
        try w.writeByte(':');
        if (std.mem.eql(u8, name, "resource")) try writeFields(
            w,
            v,
            &resource_fields,
        ) else try std.json.Stringify.value(v, .{}, w);
    }
    try w.writeByte('}');
}

/// An object with only `fields`, in their order.
fn writeFields(w: *W, object: Value, fields: []const []const u8) W.Error!void {
    if (object != .object) return std.json.Stringify.value(object, .{}, w);
    try w.writeByte('{');
    var first = true;
    for (fields) |name| {
        const v = field(object, name) orelse continue;
        if (!first) try w.writeByte(',');
        try std.json.Stringify.value(name, .{}, w);
        try w.writeByte(':');
        try std.json.Stringify.value(v, .{}, w);
        first = false;
    }
    try w.writeByte('}');
}

/// `Wall time: N seconds\nOutput:`, escaped, with N in seconds to four places.
fn header(w: *W, wall_us: u64) W.Error!void {
    const template = codex_texts.output;
    const at = std.mem.indexOf(u8, template, "{seconds}").?;
    try w.writeAll(template[0..at]);
    const tenths_ms = wall_us / 100;
    try w.print("{d}.{d:0>4}", .{ tenths_ms / 10_000, tenths_ms % 10_000 });
    try w.writeAll(template[at + "{seconds}".len ..]);
}

/// Writes an escaped template from `claude/mcp.json`, each placeholder replaced by the escaped
/// string field of `source` with its name, and `{server}` by the server's name.
fn fill(w: *W, template: []const u8, source: Value, server: []const u8) W.Error!void {
    var rest = template;
    while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
        const close = std.mem.indexOfScalarPos(u8, rest, open, '}') orelse break;
        try w.writeAll(rest[0..open]);
        const name = rest[open + 1 .. close];
        const value = if (std.mem.eql(u8, name, "server")) server else stringOf(
            field(source, name),
        ) orelse "";
        try escaped(w, value);
        rest = rest[close + 1 ..];
    }
    try w.writeAll(rest);
}

fn field(value: Value, name: []const u8) ?Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn stringOf(value: ?Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn typeOf(block: Value) []const u8 {
    return stringOf(field(block, "type")) orelse "";
}

fn textOf(block: Value) ?[]const u8 {
    if (!std.mem.eql(u8, typeOf(block), "text")) return null;
    return stringOf(field(block, "text"));
}

/// Whether `text` holds only white space.
fn isBlank(text: []const u8) bool {
    return std.mem.trim(u8, text, &std.ascii.whitespace).len == 0;
}

/// `text` escaped as the inside of a JSON string, as `core.json.Out.escaped` writes it, which
/// escapes byte by byte, so a chunk may end inside a UTF-8 sequence.
fn escaped(w: *W, text: []const u8) W.Error!void {
    var buffer: [1536]u8 = undefined;
    var rest = text;
    while (rest.len > 0) {
        // Each byte escapes to at most six (`\u00XX`), so a chunk always fits the buffer.
        const take = @min(rest.len, buffer.len / 6);
        std.debug.assert(take > 0);
        var out: core.json.Out = .init(&buffer);
        out.escaped(rest[0..take]) catch unreachable;
        try w.writeAll(out.written());
        rest = rest[take..];
    }
}

const testing = std.testing;

/// Pieces of an envelope for `fuzzOne`.
const fuzz_pieces = [_][]const u8{
    "{\"wall_us\":12345,\"result\":{",
    "}}",
    "{",
    "}",
    "[",
    "]",
    ",",
    "\"content\":[",
    "\"structuredContent\":",
    "\"isError\":true",
    "null",
    "-1.50e2",
    "{\"type\":\"text\",\"text\":\"a \\\"b\\\" \\u0001 \\ud83d\\ude00\"}",
    "{\"type\":\"text\",\"text\":\" \\n\"}",
    "{\"type\":\"text\",\"text\":7}",
    "{\"type\":\"image\",\"data\":\"iVBO\",\"mimeType\":\"image/png\"}",
    "{\"type\":\"image\",\"data\":\"PHN2\",\"mimeType\":\"image/svg+xml\"}",
    "{\"type\":\"image\",\"data\":\"\\\"}\",\"mimeType\":\"image/png\"}",
    "{\"type\":\"image\"}",
    "{\"type\":\"resource_link\",\"uri\":\"u\",\"name\":\"n\",\"icons\":[1]}",
    "{\"type\":\"resource\",\"resource\":{\"uri\":\"u\",\"text\":\"t\"}}",
    "{\"type\":\"resource\"}",
    "{\"type\":\"video\",\"x\":{\"y\":[null]}}",
    "{\"type\":3}",
    "7",
    "{\"a\":{\"b\":\"\\\\\"}}",
};

test "fuzz: a framed result is JSON that its provider accepts and keeps the server's text" {
    // Fuzzed with `zig build fuzz --fuzz`. Without it, the corpus runs once: every kind of block,
    // an error, a structured result, a result without content, and one that is no object.
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        fuzzEntry(&.{ 0, 7, 12, 6, 13, 6, 15, 6, 16, 6, 17, 6, 19, 6, 20, 6, 22, 6, 24, 5, 1 }),
        fuzzEntry(&.{ 0, 7, 14, 6, 18, 6, 21, 6, 23, 5, 1 }),
        fuzzEntry(&.{ 0, 9, 6, 7, 12, 6, 12, 5, 1 }),
        fuzzEntry(&.{ 0, 8, 25, 1 }),
        fuzzEntry(&.{ 0, 8, 10, 1 }),
        fuzzEntry(&.{ 0, 1 }),
        fuzzEntry(&.{24}),
    } });
}

/// A corpus entry as `fuzzOne` reads it: the count of pieces, then each piece.
fn fuzzEntry(comptime pieces: []const u8) []const u8 {
    const entry = comptime blk: {
        var bytes: []const u8 = &std.mem.toBytes(std.mem.nativeToLittle(u64, pieces.len));
        for (pieces) |p| bytes = bytes ++ std.mem.toBytes(std.mem.nativeToLittle(u64, p));
        break :blk bytes[0..bytes.len].*;
    };
    return &entry;
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var envelope: std.ArrayList(u8) = .empty;
    const count = smith.valueRangeAtMost(u8, 0, 40);
    for (0..count) |_| {
        const piece = smith.valueRangeLessThan(u8, 0, fuzz_pieces.len);
        try envelope.appendSlice(arena, fuzz_pieces[piece]);
    }
    const parsed: ?Value = std.json.parseFromSliceLeaky(
        Value,
        arena,
        envelope.items,
        .{ .parse_numbers = false },
    ) catch null;
    // What the engine frames: an object whose result is an object, with a list or no content.
    const result: ?Value = if (parsed) |value| field(value, "result") else null;
    const content: ?Value = if (result) |value| field(value, "content") else null;
    const valid = result != null and result.? == .object and (content == null or content.? == .array);
    for (std.enums.values(Form)) |form| {
        const framed = frame(arena, form, "s", envelope.items) catch |err| {
            try testing.expectEqual(error.InvalidResult, err);
            try testing.expect(!valid);
            continue;
        };
        try testing.expect(valid);
        const value = try std.json.parseFromSliceLeaky(Value, arena, framed.json, .{});
        try expectSent(form, value, if (content) |c| c.array.items else &.{});
    }
}

/// `value` is what `form`'s provider takes for a result, and holds the text of each block.
fn expectSent(form: Form, value: Value, content: []const Value) !void {
    if (form == .cell) {
        return testing.expectEqual(content.len, value.object.get("content").?.array.items.len);
    }
    if (value == .string) return;
    for (value.array.items) |block| {
        const kind = typeOf(block);
        if (std.mem.eql(u8, kind, "text")) try testing.expect(!isBlank(textOf(block).?));
        if (std.mem.eql(u8, kind, "image")) {
            const source = field(block, "source").?;
            try testing.expectEqualStrings("image/png", stringOf(field(source, "media_type")).?);
            try testing.expectEqualStrings("iVBO", stringOf(field(source, "data")).?);
        }
        if (std.mem.eql(u8, kind, "input_image")) {
            const url = stringOf(field(block, "image_url")).?;
            try testing.expectEqualStrings("data:image/png;base64,iVBO", url);
        }
    }
    var at: usize = 0;
    for (content) |block| {
        const text = textOf(block) orelse continue;
        if (form == .claude and isBlank(text)) continue;
        at = for (value.array.items[at..], at..) |sent, i| {
            const got = stringOf(field(sent, "text")) orelse continue;
            if (std.mem.eql(u8, got, text)) break i + 1;
        } else return error.TextLost;
    }
}
