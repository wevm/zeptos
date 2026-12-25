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
const std = @import("std");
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
            try w.writeAll(if (call.arguments.len == 0) "{}" else call.arguments);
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
    try list.append(arena, .{ .name = "mcp-name", .value = call.name });
    if (call.params.len == 0) return list.items;
    const arguments = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        call.arguments,
        .{ .parse_numbers = false },
    ) catch return list.items;
    if (arguments != .object) return list.items;
    for (call.params) |param| {
        const value = arguments.object.get(param.property) orelse continue;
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

/// A header's value for an argument: a string, a number, or a boolean as text, in the base64
/// form when it holds a byte outside printable ASCII, or null for any other value.
fn headerValue(arena: Allocator, value: std.json.Value) error{OutOfMemory}!?[]const u8 {
    const text = switch (value) {
        .string => |s| s,
        // Numbers stay as the client wrote them, since every JSON value parses with
        // `parse_numbers = false`, which also keeps std's f128 parser out of the binary.
        .number_string => |s| s,
        .bool => |b| if (b) "true" else "false",
        else => return null,
    };
    const plain = for (text) |c| {
        if (c < 0x20 or c > 0x7e) break false;
    } else true;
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
        } else if (std.mem.eql(u8, key, "error")) message.@"error" = readError(value);
    }
    // A message that carries both a result and an error is a response, so it has an id.
    if (message.result != null and message.@"error" != null) std.debug.assert(message.id != null);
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
/// event stream. Each borrows from `body`.
pub fn bodyMessages(
    arena: Allocator,
    content_type: ?[]const u8,
    body: []const u8,
) error{OutOfMemory}![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    const stream = if (content_type) |t| std.mem.startsWith(u8, t, "text/event-stream") else false;
    if (!stream) {
        const trimmed = std.mem.trim(u8, body, " \t\r\n");
        if (trimmed.len > 0) try list.append(arena, trimmed);
        return list.items;
    }
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        const data = std.mem.trimStart(u8, line["data:".len..], " ");
        if (data.len > 0) try list.append(arena, data);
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
    /// The properties marked with `x-mcp-header`, for the headers of a call over HTTP.
    params: []const HeaderParam,

    pub const HeaderParam = struct { property: []const u8, header: []const u8 };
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
    if (next) |cursor| std.debug.assert(cursor.len >= 0);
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
    tool.params = try headerParams(arena, tool.input_schema);
    return tool;
}

/// The properties of `schema` whose schema names `x-mcp-header`, with the header name it gives.
pub fn headerParams(
    arena: Allocator,
    schema: []const u8,
) error{OutOfMemory}![]const Tool.HeaderParam {
    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        schema,
        .{ .parse_numbers = false },
    ) catch return &.{};
    if (parsed != .object) return &.{};
    const properties = parsed.object.get("properties") orelse return &.{};
    if (properties != .object) return &.{};
    var list: std.ArrayList(Tool.HeaderParam) = .empty;
    for (properties.object.keys(), properties.object.values()) |property, value| {
        if (value != .object) continue;
        const header = value.object.get("x-mcp-header") orelse continue;
        if (header != .string or header.string.len == 0) continue;
        try list.append(arena, .{ .property = property, .header = header.string });
    }
    return list.items;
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
