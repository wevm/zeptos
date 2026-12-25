//! The client side of MCP for the native host, the Zig SDK, and `zeptos-mcp.wasm`: the
//! messages a client sends, the headers of a Streamable HTTP request, and the reading of what a
//! server answers. It does no I/O. A host owns the process or the connection, writes what this
//! module renders, and hands back each message it reads.
//!
//! A session speaks one of two protocol eras, as the reference server does
//! (`tests/fixtures/mcp/README.md`). The 2026-07-28 era opens with `server/discover`, and each
//! request carries `_meta` with the protocol version, the client's info, and its capabilities.
//! The 2025 era opens with `initialize` and `notifications/initialized`, and over HTTP names the
//! session the server returned. A client tries the modern era first and falls back when the server
//! refuses discovery, which the legacy reference server does with `-32601` on stdio and HTTP 400.
//!
//! Over HTTP a modern request also sends `Mcp-Method`, `Mcp-Name` for a call, and
//! `Mcp-Param-<Name>` for each argument whose schema property names `x-mcp-header`, with a value
//! outside printable ASCII in the `=?base64?…?=` form. `zeptos-mock mcp` checks every rule here
//! (`tools/mock/README.md`).
//!
//! A tool's name for the model is `mcp__<server>__<tool>`, with each character outside
//! `[A-Za-z0-9_-]` replaced by `_`, as Claude Code 2.1.337 names it
//! (`tests/oracle/claude-code/mcp.json`). A call goes to the server under the tool's own name.
//!
//! A property names a header only on a chain of `properties` from the schema's root. An
//! annotation elsewhere, such as under `items`, is ignored, where the specification asks a client
//! to drop the tool.
const std = @import("std");
const core = @import("core");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const modern_version = "2026-07-28";
pub const legacy_version = "2025-11-25";

pub const Era = enum { modern, legacy };

/// What a request asks of the server.
pub const Params = union(enum) {
    /// `server/discover`, `notifications/initialized`, and the list methods without a cursor.
    none,
    /// `initialize` with the legacy version and no capabilities.
    initialize,
    /// A list method's next page.
    cursor: []const u8,
    /// `tools/call` with the tool's own name and its arguments as a JSON object.
    call: struct { name: []const u8, arguments: []const u8 },
    /// `notifications/cancelled` for the request with this id.
    cancelled: u32,
};

/// The client's name and version, as `clientInfo` carries them.
pub const Info = struct { name: []const u8 = "zeptos", version: []const u8 };

/// Writes one JSON-RPC message without a line break. `id` is null for a notification.
pub fn writeMessage(
    w: *Writer,
    era: Era,
    info: Info,
    id: ?u32,
    method: []const u8,
    params: Params,
) Writer.Error!void {
    std.debug.assert(method.len > 0);
    std.debug.assert((id == null) == std.mem.startsWith(u8, method, "notifications/"));
    try w.writeAll("{\"jsonrpc\":\"2.0\"");
    if (id) |n| try w.print(",\"id\":{d}", .{n});
    try w.writeAll(",\"method\":");
    try std.json.Stringify.encodeJsonString(method, .{}, w);
    const has_params = era == .modern or params != .none;
    if (!has_params) return w.writeByte('}');
    try w.writeAll(",\"params\":{");
    var first = true;
    switch (params) {
        .none => {},
        .initialize => {
            try w.print(
                "\"protocolVersion\":\"{s}\",\"capabilities\":{{}},\"clientInfo\":",
                .{legacy_version},
            );
            try writeInfo(w, info);
            first = false;
        },
        .cursor => |cursor| {
            try w.writeAll("\"cursor\":");
            try std.json.Stringify.encodeJsonString(cursor, .{}, w);
            first = false;
        },
        .call => |call| {
            try w.writeAll("\"name\":");
            try std.json.Stringify.encodeJsonString(call.name, .{}, w);
            try w.writeAll(",\"arguments\":");
            // A raw line break is white space between two tokens, and over stdio it would end the
            // message.
            if (call.arguments.len == 0) try w.writeAll("{}");
            for (call.arguments) |c| try w.writeByte(if (c == '\n' or c == '\r') ' ' else c);
            first = false;
        },
        .cancelled => |request| {
            std.debug.assert(id == null);
            try w.print("\"requestId\":{d}", .{request});
            first = false;
        },
    }
    if (era == .modern) {
        if (!first) try w.writeByte(',');
        try w.print(
            "\"_meta\":{{\"io.modelcontextprotocol/protocolVersion\":\"{s}\",\"io.modelcontextpr" ++
                "otocol/clientInfo\":",
            .{modern_version},
        );
        try writeInfo(w, info);
        try w.writeAll(",\"io.modelcontextprotocol/clientCapabilities\":{}}");
    }
    try w.writeAll("}}");
}

fn writeInfo(w: *Writer, info: Info) Writer.Error!void {
    std.debug.assert(info.name.len > 0);
    try w.writeAll("{\"name\":");
    try std.json.Stringify.encodeJsonString(info.name, .{}, w);
    try w.writeAll(",\"version\":");
    try std.json.Stringify.encodeJsonString(info.version, .{}, w);
    try w.writeByte('}');
}

/// An HTTP header a request sends.
pub const Header = struct { name: []const u8, value: []const u8 };

/// What the headers of one HTTP request depend on.
pub const HeaderOptions = struct {
    era: Era,
    method: []const u8,
    /// The legacy session the server named, or null.
    session: ?[]const u8 = null,
    /// A call's tool, its arguments as a JSON object, and the properties its schema marks with
    /// `x-mcp-header`, each with the header name it gives.
    call: ?Call = null,

    pub const Call = struct {
        name: []const u8,
        arguments: []const u8,
        params: []const Tool.HeaderParam,
    };
};

/// The headers of a Streamable HTTP POST besides its content type, from `arena`.
pub fn headers(arena: Allocator, options: HeaderOptions) error{OutOfMemory}![]const Header {
    var list: std.ArrayList(Header) = .empty;
    try list.append(arena, .{ .name = "accept", .value = "application/json, text/event-stream" });
    const version = if (options.era == .modern) modern_version else legacy_version;
    try list.append(arena, .{ .name = "mcp-protocol-version", .value = version });
    if (options.session) |s| try list.append(arena, .{ .name = "mcp-session-id", .value = s });
    if (options.era == .legacy) return list.items;
    try list.append(arena, .{ .name = "mcp-method", .value = options.method });
    const call = options.call orelse return list.items;
    try list.append(arena, .{ .name = "mcp-name", .value = try encodedText(arena, call.name) });
    if (call.params.len == 0) return list.items;
    const arguments = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        call.arguments,
        .{ .parse_numbers = false },
    ) catch return list.items;
    if (arguments != .object) return list.items;
    for (call.params) |param| {
        const value = valueAt(arguments, param.path) orelse continue;
        const text = try headerValue(arena, value) orelse continue;
        try list.append(
            arena,
            .{
                .name = try std.mem.concat(arena, u8, &.{ "mcp-param-", param.header }),
                .value = text,
            },
        );
    }
    std.debug.assert(list.items.len >= 4);
    return list.items;
}

/// The value `path` leads to in `arguments`, or null when a call leaves it out.
fn valueAt(arguments: std.json.Value, path: []const []const u8) ?std.json.Value {
    std.debug.assert(path.len > 0);
    var value = arguments;
    for (path) |name| {
        if (value != .object) return null;
        value = value.object.get(name) orelse return null;
    }
    return value;
}

/// A header's value for an argument: a string, a number, or a boolean as text, or null for any
/// other value.
fn headerValue(arena: Allocator, value: std.json.Value) error{OutOfMemory}!?[]const u8 {
    const text = switch (value) {
        .string => |s| s,
        // Numbers stay as the client wrote them, since every JSON value parses with
        // `parse_numbers = false`, which also keeps std's f128 parser out of the binary.
        .number_string => |s| s,
        .bool => |b| if (b) "true" else "false",
        else => return null,
    };
    return try encodedText(arena, text);
}

/// `text` as a header carries it: as it is, or in the base64 form when it holds a byte outside
/// printable ASCII, a space at an end, or what reads as that form.
fn encodedText(arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const plain = for (text) |c| {
        if (c < 0x20 or c > 0x7e) break false;
    } else !std.mem.startsWith(u8, text, "=?base64?") or !std.mem.endsWith(u8, text, "?=");
    if (plain and std.mem.trim(u8, text, " ").len == text.len) return text;
    const encoder = std.base64.standard.Encoder;
    const encoded = try arena.alloc(u8, encoder.calcSize(text.len));
    _ = encoder.encode(encoded, text);
    return try std.mem.concat(arena, u8, &.{ "=?base64?", encoded, "?=" });
}

/// One message a server sent: a response to request `id`, with its raw `result` or its error,
/// or a notification or request of the server's, which has a method.
pub const Message = struct {
    id: ?i64 = null,
    method: ?[]const u8 = null,
    /// The `result` member's bytes as the server wrote them.
    result: ?[]const u8 = null,
    /// The server's error, or null for a member that is `null`.
    @"error": ?Failure = null,

    pub const Failure = struct { code: i64, message: []const u8 };
};

pub const ReadError = error{ OutOfMemory, InvalidMessage };

/// Reads one JSON-RPC message, borrowing from `bytes` and `arena`.
pub fn readMessage(arena: Allocator, bytes: []const u8) ReadError!Message {
    var scanner: std.json.Scanner = .initCompleteInput(arena, bytes);
    var message: Message = .{};
    const begin = scanner.next() catch return error.InvalidMessage;
    if (begin != .object_begin) return error.InvalidMessage;
    while (true) {
        const token = scanner.nextAlloc(arena, .alloc_if_needed) catch return error.InvalidMessage;
        const key = switch (token) {
            .object_end => break,
            .string, .allocated_string => |s| s,
            else => return error.InvalidMessage,
        };
        if (std.mem.eql(u8, key, "result")) {
            _ = scanner.peekNextTokenType() catch return error.InvalidMessage;
            const start = scanner.cursor;
            scanner.skipValue() catch return error.InvalidMessage;
            message.result = bytes[start..scanner.cursor];
            continue;
        }
        const value = std.json.Value.jsonParse(
            arena,
            &scanner,
            .{ .max_value_len = bytes.len, .parse_numbers = false },
        ) catch return error.InvalidMessage;
        if (std.mem.eql(u8, key, "id")) message.id = switch (value) {
            .number_string => |n| std.fmt.parseInt(i64, n, 10) catch null,
            else => null,
        } else if (std.mem.eql(u8, key, "method")) {
            if (value == .string) message.method = value.string;
        } else if (std.mem.eql(u8, key, "error") and value != .null)
            message.@"error" = readError(value);
    }
    // A line that holds more than one value is no message, as `JSON.parse` in the SDKs reads it.
    const last = scanner.next() catch return error.InvalidMessage;
    if (last != .end_of_document) return error.InvalidMessage;
    if (message.result) |result| std.debug.assert(result.len > 0);
    return message;
}

fn readError(value: std.json.Value) Message.Failure {
    if (value != .object) return .{ .code = 0, .message = "" };
    const code = value.object.get("code") orelse return .{ .code = 0, .message = "" };
    const text = value.object.get("message");
    return .{
        .code = if (code == .number_string) std.fmt.parseInt(
            i64,
            code.number_string,
            10,
        ) catch 0 else 0,
        .message = if (text != null and text.? == .string) text.?.string else "",
    };
}

/// The messages of an HTTP response body: one JSON value, or the `data` of each event of an
/// event stream. A body may end without the blank line that ends its last event. Each message
/// borrows from `body` or `arena`.
pub fn bodyMessages(
    arena: Allocator,
    content_type: ?[]const u8,
    body: []const u8,
) error{OutOfMemory}![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    const event_stream = "text/event-stream";
    const stream = if (content_type) |t| std.ascii.startsWithIgnoreCase(t, event_stream) else false;
    if (!stream) {
        const trimmed = std.mem.trim(u8, body, " \t\r\n");
        if (trimmed.len > 0) try list.append(arena, trimmed);
        return list.items;
    }
    const end = "\n\n";
    var framer: core.sse.Framer = .init(try arena.alloc(u8, body.len + end.len));
    // The buffer holds the whole body.
    framer.push(body) catch unreachable;
    framer.push(end) catch unreachable;
    // An event name past the framer's bound ends the stream there.
    while (framer.next() catch null) |event| {
        if (event.data.len > 0) try list.append(arena, event.data);
    }
    std.debug.assert(list.items.len <= body.len);
    return list.items;
}

/// What the opening response gives: the server's instructions, or empty.
pub fn readInstructions(arena: Allocator, result: []const u8) ReadError![]const u8 {
    // A dynamic parse, as every other read here does, so no static parser links for one field.
    const opened = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        result,
        .{ .parse_numbers = false },
    ) catch return error.InvalidMessage;
    if (opened != .object) return error.InvalidMessage;
    const instructions = opened.object.get("instructions") orelse return "";
    return if (instructions == .string) instructions.string else "";
}

/// A tool a server lists.
pub const Tool = struct {
    /// The tool's own name, which a call sends.
    name: []const u8,
    description: []const u8,
    /// The input schema's bytes as the server wrote them.
    input_schema: []const u8,
    /// The properties marked with `x-mcp-header`, for the headers of a call over HTTP, or null
    /// when one breaks the specification's rules. A client then drops the tool of a modern HTTP
    /// server.
    params: ?[]const HeaderParam,

    /// `path` holds the property names that lead from the schema's root to the property.
    pub const HeaderParam = struct { path: []const []const u8, header: []const u8 };
};

/// A page of `tools/list`: its tools and the cursor of the next page, or null on the last.
pub const Page = struct { tools: []const Tool, next: ?[]const u8 };

/// Reads one page of `tools/list`, borrowing from `result` and `arena`.
pub fn readTools(arena: Allocator, result: []const u8) ReadError!Page {
    var scanner: std.json.Scanner = .initCompleteInput(arena, result);
    var tools: std.ArrayList(Tool) = .empty;
    var next: ?[]const u8 = null;
    const token = scanner.next() catch return error.InvalidMessage;
    if (token != .object_begin) return error.InvalidMessage;
    while (true) {
        const key = (try nextKey(arena, &scanner)) orelse break;
        if (std.mem.eql(u8, key, "nextCursor")) {
            const value = std.json.Value.jsonParse(
                arena,
                &scanner,
                .{ .max_value_len = result.len, .parse_numbers = false },
            ) catch return error.InvalidMessage;
            if (value == .string) next = value.string;
        } else if (std.mem.eql(u8, key, "tools")) {
            const list = scanner.next() catch return error.InvalidMessage;
            if (list != .array_begin) return error.InvalidMessage;
            while ((scanner.peekNextTokenType() catch return error.InvalidMessage) != .array_end) {
                try tools.append(arena, try readTool(arena, &scanner, result));
            }
            _ = scanner.next() catch return error.InvalidMessage;
        } else scanner.skipValue() catch return error.InvalidMessage;
    }
    return .{ .tools = tools.items, .next = next };
}

fn nextKey(arena: Allocator, scanner: *std.json.Scanner) ReadError!?[]const u8 {
    const token = scanner.nextAlloc(arena, .alloc_if_needed) catch return error.InvalidMessage;
    return switch (token) {
        .object_end => null,
        .string, .allocated_string => |s| s,
        else => error.InvalidMessage,
    };
}

fn readTool(arena: Allocator, scanner: *std.json.Scanner, bytes: []const u8) ReadError!Tool {
    const token = scanner.next() catch return error.InvalidMessage;
    if (token != .object_begin) return error.InvalidMessage;
    var tool: Tool = .{
        .name = "",
        .description = "",
        .input_schema = "{\"type\":\"object\"}",
        .params = &.{},
    };
    while (try nextKey(arena, scanner)) |key| {
        if (std.mem.eql(u8, key, "inputSchema")) {
            _ = scanner.peekNextTokenType() catch return error.InvalidMessage;
            const start = scanner.cursor;
            scanner.skipValue() catch return error.InvalidMessage;
            tool.input_schema = bytes[start..scanner.cursor];
            continue;
        }
        const value = std.json.Value.jsonParse(
            arena,
            scanner,
            .{ .max_value_len = bytes.len, .parse_numbers = false },
        ) catch return error.InvalidMessage;
        if (value != .string) continue;
        if (std.mem.eql(u8, key, "name")) tool.name = value.string;
        if (std.mem.eql(u8, key, "description")) tool.description = value.string;
    }
    if (tool.name.len == 0) return error.InvalidMessage;
    if (tool.input_schema[0] != '{') return error.InvalidMessage;
    tool.params = headerParams(arena, tool.input_schema) catch |err| switch (err) {
        error.InvalidHeader => null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return tool;
}

/// The deepest property that can name a header, zeptos's own bound. A deeper annotation is ignored.
const max_header_depth = 64;

/// The properties of `schema` whose schema names `x-mcp-header`, with the header name it gives.
/// The name must be an HTTP token that no other property gives, and the property a string, an
/// integer or a boolean.
pub fn headerParams(
    arena: Allocator,
    schema: []const u8,
) error{ OutOfMemory, InvalidHeader }![]const Tool.HeaderParam {
    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        schema,
        .{ .parse_numbers = false },
    ) catch return &.{};
    const Level = struct { schema: std.json.Value, path: []const []const u8 };
    var list: std.ArrayList(Tool.HeaderParam) = .empty;
    var levels: std.ArrayList(Level) = .empty;
    try levels.append(arena, .{ .schema = parsed, .path = &.{} });
    // Each pass takes one object out of the parsed value, so the value's size bounds the loop.
    while (levels.pop()) |level| {
        if (level.schema != .object or level.path.len == max_header_depth) continue;
        const properties = level.schema.object.get("properties") orelse continue;
        if (properties != .object) continue;
        for (properties.object.keys(), properties.object.values()) |property, value| {
            if (value != .object) continue;
            const path = try std.mem.concat(arena, []const u8, &.{ level.path, &.{property} });
            std.debug.assert(path.len == level.path.len + 1);
            try levels.append(arena, .{ .schema = value, .path = path });
            const header = value.object.get("x-mcp-header") orelse continue;
            if (header != .string or !isToken(header.string)) return error.InvalidHeader;
            if (!isPrimitive(value.object.get("type"))) return error.InvalidHeader;
            for (list.items) |earlier| if (std.ascii.eqlIgnoreCase(
                earlier.header,
                header.string,
            )) return error.InvalidHeader;
            try list.append(arena, .{ .path = path, .header = header.string });
        }
    }
    return list.items;
}

/// Whether a schema's `type` is one that a header can carry.
fn isPrimitive(kind: ?std.json.Value) bool {
    const value = kind orelse return false;
    if (value != .string) return false;
    for ([_][]const u8{ "string", "integer", "boolean" }) |name| {
        if (std.mem.eql(u8, value.string, name)) return true;
    }
    return false;
}

/// Whether `text` can name an HTTP header: one or more `tchar` (RFC 9110, section 5.6.2).
pub fn isToken(text: []const u8) bool {
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c)) continue;
        if (std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    }
    return text.len > 0;
}

/// Appends the name the model calls `tool` of `server` by: `mcp__<server>__<tool>`, each part
/// with every character outside `[A-Za-z0-9_-]` as `_`.
pub fn appendToolName(
    arena: Allocator,
    out: *std.ArrayList(u8),
    server: []const u8,
    tool: []const u8,
) error{OutOfMemory}!void {
    std.debug.assert(server.len > 0);
    const start = out.items.len;
    try out.appendSlice(arena, "mcp__");
    for (server) |c| try out.append(arena, normalized(c));
    try out.appendSlice(arena, "__");
    for (tool) |c| try out.append(arena, normalized(c));
    std.debug.assert(out.items.len == start + 7 + server.len + tool.len);
}

fn normalized(c: u8) u8 {
    return if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') c else '_';
}

/// Whether `name` can name a server: it is not empty and keeps every character of a tool name,
/// so the model's name for each of its tools starts with `mcp__<name>__`.
pub fn validServer(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| if (normalized(c) != c) return false;
    return true;
}

const testing = std.testing;

/// Pieces of what a server sends, for `fuzzOne`. A text of them reaches each reader's rules far more
/// often than random bytes do.
const fuzz_pieces = [_][]const u8{
    "{",                                    "}",                                             "[",
    "]",                                    ":",                                             ",",
    " ",                                    "\n",                                            "\r\n",
    "\r",                                   "data:",                                         "data: ",
    "event: message\n",                     ": ping\n",                                      "\n\n",
    "\"jsonrpc\":\"2.0\"",                  "\"id\":",                                       "\"result\":",
    "\"error\":",                           "\"method\":",                                   "\"m\"",
    "null",                                 "true",                                          "1",
    "-9223372036854775808",                 "9223372036854775808",                           "1.5",
    "{\"code\":-32601,\"message\":\"no\"}", "{\"code\":\"x\"}",                              "\"tools\":[",
    "{\"name\":\"t\"",                      "\"name\":",                                     "\"description\":\"d\"",
    "\"inputSchema\":",                     "\"nextCursor\":\"c\"",                          "{\"type\":\"object\"}",
    "\"properties\":{\"a\":",               "{\"type\":\"string\",\"x-mcp-header\":\"A\"}",  "{\"type\":\"number\",\"x-mcp-header\":\"B\"}",
    "\"\\u0069d\":",                        "\"\\ud83d\\ude00\"",                            "\"\\ud800\"",
    "\"\xff\"",                             "{\"id\":1,\"result\":{}}",                      "{\"instructions\":\"i\"}",
    "\"b\":",                               "{\"type\":\"boolean\",\"x-mcp-header\":\"a\"}", "{\"type\":\"boolean\",\"x-mcp-header\":\"C\"}",
};

test "fuzz: what a server sends reads as std.json reads it, and a request reads back" {
    // Fuzzed with `zig build fuzz --fuzz`. Without it, the corpus runs once: a response, two
    // messages on one line, an error that is null, a page with a marked header, an event stream,
    // and a call whose arguments hold line breaks and whose text needs the base64 form.
    try testing.fuzz({}, fuzzOne, .{
        .corpus = &.{
            fuzzEntry(&.{43}, "a"),
            fuzzEntry(&.{ 43, 43 }, "a"),
            fuzzEntry(&.{ 0, 16, 23, 5, 18, 21, 5, 17, 35, 1 }, "a"),
            fuzzEntry(&.{ 0, 29, 30, 5, 33, 0, 36, 37, 1, 1, 1, 3, 5, 34, 1 }, "a"),
            fuzzEntry(&.{ 12, 11, 43, 8, 8, 13, 10, 43 }, "a"),
            fuzzEntry(&.{ 0, 40, 4, 7, 23, 8, 1 }, " \u{e9}\r\n"),
            fuzzEntry(&.{ 0, 32, 1 }, "=?base64?eA==?="),
            // Two marked arguments, of which one is a boolean, then two whose headers differ in case only.
            fuzzEntry(&.{ 0, 29, 30, 5, 33, 0, 36, 37, 5, 45, 47, 1, 1, 1, 3, 1 }, "a"),
            fuzzEntry(&.{ 0, 29, 30, 5, 33, 0, 36, 37, 5, 45, 46, 1, 1, 1, 3, 1 }, "a"),
        },
    });
}

/// A corpus entry as `fuzzOne` reads it: the count of pieces, each piece, and a text.
fn fuzzEntry(comptime pieces: []const u8, comptime text: []const u8) []const u8 {
    const entry = comptime blk: {
        var bytes: []const u8 = &std.mem.toBytes(std.mem.nativeToLittle(u64, pieces.len));
        for (pieces) |p| bytes = bytes ++ std.mem.toBytes(std.mem.nativeToLittle(u64, p));
        bytes = bytes ++ std.mem.toBytes(std.mem.nativeToLittle(u32, text.len)) ++ text;
        break :blk bytes[0..bytes.len].*;
    };
    return &entry;
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bytes: std.ArrayList(u8) = .empty;
    const count = smith.valueRangeAtMost(u8, 0, 40);
    for (0..count) |_| {
        const piece = smith.valueRangeLessThan(u8, 0, fuzz_pieces.len);
        try bytes.appendSlice(arena, fuzz_pieces[piece]);
    }
    var text_buffer: [128]u8 = undefined;
    const text = text_buffer[0..smith.slice(&text_buffer)];

    const parsed: ?std.json.Value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes.items, .{
        .duplicate_field_behavior = .use_last,
        .max_value_len = @max(bytes.items.len, 1),
        .parse_numbers = false,
    }) catch null;
    try expectMessage(arena, bytes.items, parsed);
    try expectPage(arena, bytes.items, parsed);
    try expectBody(arena, bytes.items);
    if (parsed) |value| if (value == .object) try expectCall(arena, text, bytes.items);
    if (readInstructions(arena, bytes.items)) |instructions| {
        const member = parsed.?.object.get("instructions") orelse std.json.Value{ .string = "" };
        try testing.expectEqualStrings(if (member == .string) member.string else "", instructions);
    } else |_| {}
}

/// `value` as text, to compare values by.
fn textOf(arena: Allocator, value: std.json.Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

/// Two JSON texts hold one value.
fn expectSame(arena: Allocator, want: std.json.Value, got: []const u8) !void {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, got, .{
        .duplicate_field_behavior = .use_last,
        .parse_numbers = false,
    });
    try testing.expectEqualStrings(try textOf(arena, want), try textOf(arena, value));
}

fn expectMessage(arena: Allocator, bytes: []const u8, parsed: ?std.json.Value) !void {
    const message = readMessage(arena, bytes) catch return;
    try testing.expect(parsed != null and parsed.? == .object);
    const object = parsed.?.object;
    const id: ?i64 = if (object.get("id")) |id| switch (id) {
        .number_string => |n| std.fmt.parseInt(i64, n, 10) catch null,
        else => null,
    } else null;
    try testing.expectEqual(id, message.id);
    if (object.get("method")) |method| {
        if (method == .string) try testing.expectEqualStrings(method.string, message.method.?);
    } else try testing.expectEqual(null, message.method);
    try testing.expectEqual(object.get("result") != null, message.result != null);
    if (message.result) |result| try expectSame(arena, object.get("result").?, result);
    const failure = object.get("error") orelse std.json.Value.null;
    if (failure == .null and message.@"error" != null) {
        // An `error` that was no null came before the null.
        try testing.expect(std.mem.count(u8, bytes, "\"error\"") > 1);
    } else try testing.expectEqual(failure != .null, message.@"error" != null);
}

fn expectPage(arena: Allocator, bytes: []const u8, parsed: ?std.json.Value) !void {
    const page = readTools(arena, bytes) catch return;
    if (parsed == null) return;
    // A repeated `tools` adds up where a value keeps the last, so compare a page with one.
    if (std.mem.count(u8, bytes, "\"tools\"") > 1) return;
    const listed = parsed.?.object.get("tools") orelse {
        return testing.expectEqual(0, page.tools.len);
    };
    try testing.expectEqual(listed.array.items.len, page.tools.len);
    for (listed.array.items, page.tools) |want, tool| {
        try testing.expect(tool.name.len > 0);
        // A repeated `name` keeps the last string, where a value keeps the last of any kind.
        const name_field = want.object.get("name").?;
        if (name_field == .string) try testing.expectEqualStrings(name_field.string, tool.name);
        if (want.object.get("inputSchema")) |schema| try expectSame(arena, schema, tool.input_schema);
        var name: std.ArrayList(u8) = .empty;
        try appendToolName(arena, &name, "s", tool.name);
        for (name.items) |c| try testing.expectEqual(c, normalized(c));
        const params = tool.params orelse &.{};
        for (params, 0..) |param, i| {
            try testing.expect(isToken(param.header));
            for (params[0..i]) |earlier| {
                try testing.expect(!std.ascii.eqlIgnoreCase(earlier.header, param.header));
            }
        }
    }
}

/// The messages of an event stream, against a reader that splits the body into lines first.
fn expectBody(arena: Allocator, bytes: []const u8) !void {
    var want: std.ArrayList([]const u8) = .empty;
    var data: std.ArrayList(u8) = .empty;
    const lines = try std.mem.replaceOwned(u8, arena, bytes, "\r\n", "\n");
    std.mem.replaceScalar(u8, lines, '\r', '\n');
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "data:")) {
            const value = line["data:".len..];
            const start: usize = if (std.mem.startsWith(u8, value, " ")) 1 else 0;
            try data.appendSlice(arena, value[start..]);
            try data.append(arena, '\n');
        }
        if (line.len > 0 and it.peek() != null) continue;
        if (data.items.len > 1) try want.append(arena, data.items[0 .. data.items.len - 1]);
        data = .empty;
    }
    const got = try bodyMessages(arena, "Text/Event-Stream; charset=utf-8", bytes);
    try testing.expectEqual(want.items.len, got.len);
    for (want.items, got) |w, g| try testing.expectEqualStrings(w, g);
}

/// A call of tool `name` with `arguments`: one line that reads back, and headers HTTP can carry.
fn expectCall(arena: Allocator, name: []const u8, arguments: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(name)) return;
    var out: Writer.Allocating = .init(arena);
    const params: Params = .{ .call = .{ .name = name, .arguments = arguments } };
    try writeMessage(&out.writer, .modern, .{ .version = "1" }, 7, "tools/call", params);
    try testing.expectEqual(null, std.mem.indexOfAny(u8, out.written(), "\r\n"));
    const options: std.json.ParseOptions = .{
        .duplicate_field_behavior = .use_last,
        .max_value_len = out.written().len,
        .parse_numbers = false,
    };
    const sent = try std.json.parseFromSliceLeaky(std.json.Value, arena, out.written(), options);
    const call = sent.object.get("params").?.object;
    try testing.expectEqualStrings(name, call.get("name").?.string);
    try expectSame(arena, call.get("arguments").?, arguments);

    const list = try headers(arena, .{ .era = .modern, .method = "tools/call", .call = .{
        .name = name,
        .arguments = arguments,
        .params = &.{.{ .path = &.{"id"}, .header = "Id" }},
    } });
    for (list) |header| {
        try testing.expect(isToken(header.name));
        for (header.value) |c| try testing.expect(c >= 0x20 and c <= 0x7e);
    }
    // A server reads the value in its base64 form, or as it is without white space at its ends.
    const value = list[3].value;
    const prefix = "=?base64?";
    if (!std.mem.startsWith(u8, value, prefix) or !std.mem.endsWith(u8, value, "?=")) {
        return testing.expectEqualStrings(name, std.mem.trim(u8, value, " "));
    }
    const encoded = value[prefix.len .. value.len - "?=".len];
    const decoder = std.base64.standard.Decoder;
    const decoded = try arena.alloc(u8, try decoder.calcSizeForSlice(encoded));
    try decoder.decode(decoded, encoded);
    try testing.expectEqualStrings(name, decoded);
}
