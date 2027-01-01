//! The client side of MCP behind the C library's `zm_*`, with the names the host uses. src/capi/mcp.c lists what
//! crosses as JSON. Every slice that a function returns belongs to the arena.
const std = @import("std");
const json = @import("core").json;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

/// The protocol a server speaks: 2026-07-28, or the 2025 era with its opening handshake.
pub const Era = enum(u32) { modern = 0, legacy = 1 };

pub const Params = union(enum) {
    none,
    initialize,
    /// The next page of a list.
    cursor: []const u8,
    /// `tools/call`, with the arguments as a JSON object, or empty for none.
    call: struct { name: []const u8, arguments: []const u8 },
    /// `notifications/cancelled` of a request.
    cancelled: u32,
};

/// One JSON-RPC message, a notification without an `id`.
pub fn message(arena: Allocator, era: Era, id: ?u32, method: []const u8, params: Params) error{OutOfMemory}![]const u8 {
    assert(method.len > 0);
    assert((id == null) == std.mem.startsWith(u8, method, "notifications/"));
    var digits: [10]u8 = undefined;
    const a: []const u8, const b: []const u8 = switch (params) {
        .none, .initialize => .{ "", "" },
        .cursor => |cursor| .{ cursor, "" },
        .call => |call| .{ call.name, call.arguments },
        .cancelled => |request| .{ std.fmt.bufPrint(&digits, "{d}", .{request}) catch unreachable, "" },
    };
    const kind: u32 = @backingInt(std.meta.activeTag(params));
    const number: i64 = if (id) |n| n else -1;
    return take(arena, zm_message(@backingInt(era), number, method.ptr, len(method), kind, a.ptr, len(a), b.ptr, len(b)) orelse
        return error.OutOfMemory);
}

pub const Header = struct { name: []const u8, value: []const u8 };

pub const HeaderOptions = struct {
    era: Era,
    method: []const u8,
    /// The session of the 2025 era, or null for none.
    session: ?[]const u8 = null,
    call: ?Call = null,

    /// What `tools/call` mirrors into headers.
    pub const Call = struct {
        name: []const u8,
        arguments: []const u8,
        /// The tool's input schema, whose `x-mcp-header` names the arguments to mirror.
        schema: []const u8,
    };
};

/// The headers of a POST besides its content type.
pub fn headers(arena: Allocator, options: HeaderOptions) error{OutOfMemory}![]const Header {
    const session = options.session orelse "";
    const call = options.call orelse HeaderOptions.Call{ .name = "", .arguments = "", .schema = "" };
    const text = try take(arena, zm_headers(
        @backingInt(options.era),
        options.method.ptr,
        len(options.method),
        session.ptr,
        len(session),
        @intFromBool(options.call != null),
        call.name.ptr,
        len(call.name),
        call.arguments.ptr,
        len(call.arguments),
        call.schema.ptr,
        len(call.schema),
    ) orelse return error.OutOfMemory);
    const pairs = try parse([]const [2][]const u8, arena, text);
    const list = try arena.alloc(Header, pairs.len);
    for (pairs, list) |pair, *header| header.* = .{ .name = pair[0], .value = pair[1] };
    return list;
}

/// A message that a server sent.
pub const Message = struct {
    id: ?i64 = null,
    method: ?[]const u8 = null,
    /// The result's bytes, as the server wrote them.
    result: ?[]const u8 = null,
    @"error": ?Failure = null,

    pub const Failure = struct { code: i64, message: []const u8 };
};

pub const ReadError = error{ OutOfMemory, InvalidMessage };

pub fn readMessage(arena: Allocator, bytes: []const u8) ReadError!Message {
    const text = try take(arena, zm_read(bytes.ptr, len(bytes)) orelse return error.InvalidMessage);
    const line = std.mem.indexOfScalar(u8, text, '\n') orelse unreachable;
    const Head = struct { id: ?i64, method: ?[]const u8, @"error": ?Message.Failure, result: bool };
    const head = try parse(Head, arena, text[0..line]);
    return .{
        .id = head.id,
        .method = head.method,
        .@"error" = head.@"error",
        .result = if (head.result) text[line + 1 ..] else null,
    };
}

/// The messages of an HTTP response body: one, or those of an event stream.
pub fn bodyMessages(arena: Allocator, content_type: ?[]const u8, body: []const u8) error{OutOfMemory}![]const []const u8 {
    const kind = content_type orelse "";
    const text = try take(arena, zm_body(kind.ptr, len(kind), body.ptr, len(body)) orelse return error.OutOfMemory);
    return parse([]const []const u8, arena, text);
}

/// The instructions that an opening response gives, or empty.
pub fn readInstructions(arena: Allocator, result: []const u8) ReadError![]const u8 {
    return take(arena, zm_instructions(result.ptr, len(result)) orelse return error.InvalidMessage);
}

pub const Tool = struct {
    /// The name the model calls it by, `mcp__<server>__<tool>`.
    name: []const u8,
    /// The server's own name of it.
    tool: []const u8,
    description: []const u8,
    /// A JSON object.
    input_schema: []const u8,
    /// An `x-mcp-header` of the schema breaks the rules, so a modern HTTP client drops the tool.
    invalid_headers: bool,
};

/// One page of `tools/list`.
pub const Page = struct { tools: []const Tool, next: ?[]const u8 };

pub fn readTools(arena: Allocator, server: []const u8, result: []const u8) ReadError!Page {
    assert(validServer(server));
    const text = try take(arena, zm_tools(server.ptr, len(server), result.ptr, len(result)) orelse return error.InvalidMessage);
    const Wire = struct {
        next: ?json.String,
        tools: []const struct { name: json.String, tool: json.String, description: json.String, inputSchema: json.Raw, invalidHeaders: bool = false },
    };
    const page = json.parse(Wire, arena, text) catch return error.OutOfMemory;
    const tools = try arena.alloc(Tool, page.tools.len);
    for (page.tools, tools) |wire, *tool| tool.* = .{
        .name = wire.name.value,
        .tool = wire.tool.value,
        .description = wire.description.value,
        .input_schema = wire.inputSchema.bytes,
        .invalid_headers = wire.invalidHeaders,
    };
    return .{ .tools = tools, .next = if (page.next) |next| next.value else null };
}

/// Whether `name` can name a server: it keeps every character of a tool name, so the model's name for each of
/// its tools starts with `mcp__<name>__`.
pub fn validServer(name: []const u8) bool {
    return zm_valid_server(name.ptr, len(name)) != 0;
}

/// Whether `text` can name an HTTP header: one or more `tchar` (RFC 9110, section 5.6.2).
pub fn isToken(text: []const u8) bool {
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c)) continue;
        if (std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    }
    return text.len > 0;
}

/// Copies a result into the arena and frees it.
fn take(arena: Allocator, result: *Result) error{OutOfMemory}![]const u8 {
    defer zm_result_free(result);
    return arena.dupe(u8, zm_result_ptr(result)[0..zm_result_len(result)]);
}

/// Reads JSON that the library wrote, which fails only without memory.
fn parse(comptime T: type, arena: Allocator, text: []const u8) error{OutOfMemory}!T {
    return std.json.parseFromSliceLeaky(T, arena, text, .{}) catch |err| {
        assert(err == error.OutOfMemory);
        return error.OutOfMemory;
    };
}

fn len(bytes: []const u8) u32 {
    return @intCast(bytes.len);
}

const Result = opaque {};
extern fn zm_message(era: u32, id: i64, method: [*]const u8, method_len: u32, params: u32, a: [*]const u8, a_len: u32, b: [*]const u8, b_len: u32) ?*Result;
extern fn zm_headers(era: u32, method: [*]const u8, method_len: u32, session: [*]const u8, session_len: u32, call: u32, name: [*]const u8, name_len: u32, arguments: [*]const u8, arguments_len: u32, schema: [*]const u8, schema_len: u32) ?*Result;
extern fn zm_read(bytes: [*]const u8, len: u32) ?*Result;
extern fn zm_body(content_type: [*]const u8, type_len: u32, body: [*]const u8, len: u32) ?*Result;
extern fn zm_instructions(result: [*]const u8, len: u32) ?*Result;
extern fn zm_tools(server: [*]const u8, server_len: u32, result: [*]const u8, len: u32) ?*Result;
extern fn zm_valid_server(name: [*]const u8, len: u32) u32;
extern fn zm_result_ptr(result: *const Result) [*]const u8;
extern fn zm_result_len(result: *const Result) u32;
extern fn zm_result_free(result: *Result) void;
