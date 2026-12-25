//! The MCP client of `client.zig` as a wasm32-freestanding module for JavaScript hosts, built by
//! `zig build mcp-wasm` into `zeptos-mcp.wasm`. The TypeScript `mcp()` plugin renders each
//! message and header here and reads each answer here, with the code `zeptos --mcp-config` runs
//! (`src/host/mcp.zig`). The host owns the processes and the connections.
//!
//! All sizes and pointers are u32 offsets into this module's memory. The Swift binding links
//! the module natively (src/swift.zig), where pointers take the native width and lengths stay
//! u32. Strings are UTF-8 byte ranges given as a pointer and a length. An era is 0 for the
//! 2026-07-28 era and 1 for the 2025 era. A result is a nonzero u32, and 0 means out of memory, a
//! wrong argument, or bytes that do not read.
//!
//! Exports:
//!
//! - `zm_allocate(len) -> ptr` and `zm_free(ptr, len)`: memory for arguments.
//! - `zm_message(era, id, method, params, a, b) -> result`: one JSON-RPC message, a notification
//!   when `id` is negative. `params` is 0 for none, 1 for `initialize`, 2 for a list's next page
//!   with cursor `a`, 3 for `tools/call` of tool `a` with arguments `b`, a JSON object, and 4 for
//!   `notifications/cancelled` of the request whose id `a` holds in decimal.
//! - `zm_headers(era, method, session, call, name, arguments, schema) -> result`: a Streamable
//!   HTTP POST's headers besides its content type, as a JSON array of `[name, value]` pairs.
//!   `session` is the legacy session, or empty for none. `call` is 1 for `tools/call`, with the
//!   tool's own name, its arguments, and its input schema, whose `x-mcp-header` properties name
//!   headers.
//! - `zm_read(bytes) -> result`: one message a server sent, as a JSON line
//!   `{"id","method","error","result"}`, where `id` and `method` may be null, `error` is null or
//!   `{"code","message"}`, and `result` tells whether one follows. The result's bytes follow the
//!   line's `\n` as the server wrote them.
//! - `zm_body(content_type, body) -> result`: the messages of an HTTP response body, as a JSON
//!   array of strings. `content_type` is empty when the response names none.
//! - `zm_instructions(result) -> result`: the instructions an opening response gives, or empty.
//! - `zm_tools(server, result) -> result`: one page of `tools/list`, as
//!   `{"next","tools":[{"name","tool","description","inputSchema"}]}`, where `name` is the model's
//!   `mcp__<server>__<tool>`, `tool` the server's name for it, and `inputSchema` the schema's
//!   bytes. A tool whose `x-mcp-header` breaks the specification's rules also holds
//!   `"invalidHeaders":true`, and the host drops it from a modern HTTP server's tools.
//! - `zm_valid_server(name) -> u32`: 1 when `name` can name a server.
//! - Result accessors: `zm_result_ptr` and `zm_result_len` (the text), and `zm_result_free`.
const std = @import("std");
const client = @import("client.zig");

const gpa = @import("wasm_heap").allocator(512 << 10);
const Writer = std.Io.Writer;

/// The client's info, as `zeptos` sends it (`src/host/mcp.zig`).
const info: client.Info = .{ .version = "0.0.0" };

const Result = struct { text: []u8 };

fn bytesOf(ptr: ?[*]const u8, len: u32) ?[]const u8 {
    if (len == 0) return "";
    return (ptr orelse return null)[0..len];
}

fn eraOf(era: u32) ?client.Era {
    return switch (era) {
        0 => .modern,
        1 => .legacy,
        else => null,
    };
}

/// A result holding a copy of what `out` wrote. `out` stays the caller's.
fn result(out: *Writer.Allocating) ?*Result {
    const text = gpa.dupe(u8, out.written()) catch return null;
    const r = gpa.create(Result) catch {
        gpa.free(text);
        return null;
    };
    r.* = .{ .text = text };
    std.debug.assert(r.text.len == out.written().len);
    return r;
}

export fn zm_allocate(len: u32) ?[*]u8 {
    const bytes = gpa.alloc(u8, len) catch return null;
    std.debug.assert(bytes.len == len);
    return bytes.ptr;
}

export fn zm_free(ptr: ?[*]u8, len: u32) void {
    gpa.free((ptr orelse return)[0..len]);
}

export fn zm_result_ptr(r: ?*const Result) ?[*]const u8 {
    return (r orelse return null).text.ptr;
}

export fn zm_result_len(r: ?*const Result) u32 {
    return @intCast((r orelse return 0).text.len);
}

export fn zm_result_free(r: ?*Result) void {
    const owned = r orelse return;
    gpa.free(owned.text);
    gpa.destroy(owned);
}

export fn zm_message(
    era: u32,
    id: i64,
    method_ptr: ?[*]const u8,
    method_len: u32,
    params: u32,
    a_ptr: ?[*]const u8,
    a_len: u32,
    b_ptr: ?[*]const u8,
    b_len: u32,
) ?*Result {
    const method = bytesOf(method_ptr, method_len) orelse return null;
    const a = bytesOf(a_ptr, a_len) orelse return null;
    const b = bytesOf(b_ptr, b_len) orelse return null;
    if (method.len == 0 or id > std.math.maxInt(u32)) return null;
    const message_id: ?u32 = if (id < 0) null else @intCast(id);
    // The writer asserts that exactly the notifications carry no id, which a host may get wrong.
    if ((message_id == null) != std.mem.startsWith(u8, method, "notifications/")) return null;
    if (params == 4 and message_id != null) return null;
    const p: client.Params = switch (params) {
        0 => .none,
        1 => .initialize,
        2 => .{ .cursor = a },
        3 => .{ .call = .{ .name = a, .arguments = b } },
        4 => .{ .cancelled = std.fmt.parseInt(u32, a, 10) catch return null },
        else => return null,
    };
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    client.writeMessage(
        &out.writer,
        eraOf(era) orelse return null,
        info,
        message_id,
        method,
        p,
    ) catch return null;
    return result(&out);
}

export fn zm_headers(
    era: u32,
    method_ptr: ?[*]const u8,
    method_len: u32,
    session_ptr: ?[*]const u8,
    session_len: u32,
    call: u32,
    name_ptr: ?[*]const u8,
    name_len: u32,
    arguments_ptr: ?[*]const u8,
    arguments_len: u32,
    schema_ptr: ?[*]const u8,
    schema_len: u32,
) ?*Result {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = bytesOf(session_ptr, session_len) orelse return null;
    const called: ?client.HeaderOptions.Call = if (call == 1) .{
        .name = bytesOf(name_ptr, name_len) orelse return null,
        .arguments = bytesOf(arguments_ptr, arguments_len) orelse return null,
        .params = client.headerParams(
            arena,
            bytesOf(schema_ptr, schema_len) orelse return null,
        ) catch |err| switch (err) {
            // Only a 2025 server's tool reaches a call with such a schema, and its era sends none.
            error.InvalidHeader => &.{},
            error.OutOfMemory => return null,
        },
    } else null;
    const list = client.headers(arena, .{
        .era = eraOf(era) orelse return null,
        .method = bytesOf(method_ptr, method_len) orelse return null,
        .session = if (session.len == 0) null else session,
        .call = called,
    }) catch return null;
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.writeByte('[') catch return null;
    for (list, 0..) |header, i| {
        w.writeAll(if (i == 0) "[" else ",[") catch return null;
        std.json.Stringify.encodeJsonString(header.name, .{}, w) catch return null;
        w.writeByte(',') catch return null;
        std.json.Stringify.encodeJsonString(header.value, .{}, w) catch return null;
        w.writeByte(']') catch return null;
    }
    w.writeByte(']') catch return null;
    return result(&out);
}

export fn zm_read(ptr: ?[*]const u8, len: u32) ?*Result {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const message = client.readMessage(
        arena,
        bytesOf(ptr, len) orelse return null,
    ) catch return null;
    var out: Writer.Allocating = .init(arena);
    writeRead(&out.writer, message) catch return null;
    return result(&out);
}

fn writeRead(w: *Writer, message: client.Message) Writer.Error!void {
    if (message.id) |id| try w.print(
        "{{\"id\":{d},\"method\":",
        .{id},
    ) else try w.writeAll("{\"id\":null,\"method\":");
    if (message.method) |m| try std.json.Stringify.encodeJsonString(
        m,
        .{},
        w,
    ) else try w.writeAll("null");
    if (message.@"error") |e| {
        try w.print(",\"error\":{{\"code\":{d},\"message\":", .{e.code});
        try std.json.Stringify.encodeJsonString(e.message, .{}, w);
        try w.writeByte('}');
    } else try w.writeAll(",\"error\":null");
    try w.writeAll(if (message.result != null) ",\"result\":true}\n" else ",\"result\":false}\n");
    if (message.result) |bytes| try w.writeAll(bytes);
}

export fn zm_body(type_ptr: ?[*]const u8, type_len: u32, ptr: ?[*]const u8, len: u32) ?*Result {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const content_type = bytesOf(type_ptr, type_len) orelse return null;
    const messages = client.bodyMessages(
        arena,
        if (content_type.len == 0) null else content_type,
        bytesOf(ptr, len) orelse return null,
    ) catch return null;
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.writeByte('[') catch return null;
    for (messages, 0..) |m, i| {
        if (i > 0) w.writeByte(',') catch return null;
        std.json.Stringify.encodeJsonString(m, .{}, w) catch return null;
    }
    w.writeByte(']') catch return null;
    return result(&out);
}

export fn zm_instructions(ptr: ?[*]const u8, len: u32) ?*Result {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = client.readInstructions(
        arena,
        bytesOf(ptr, len) orelse return null,
    ) catch return null;
    var out: Writer.Allocating = .init(arena);
    out.writer.writeAll(text) catch return null;
    return result(&out);
}

export fn zm_tools(
    server_ptr: ?[*]const u8,
    server_len: u32,
    ptr: ?[*]const u8,
    len: u32,
) ?*Result {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const server = bytesOf(server_ptr, server_len) orelse return null;
    if (!client.validServer(server)) return null;
    const page = client.readTools(arena, bytesOf(ptr, len) orelse return null) catch return null;
    var out: Writer.Allocating = .init(arena);
    writeTools(arena, &out.writer, server, page) catch return null;
    return result(&out);
}

fn writeTools(
    arena: std.mem.Allocator,
    w: *Writer,
    server: []const u8,
    page: client.Page,
) error{ OutOfMemory, WriteFailed }!void {
    try w.writeAll("{\"next\":");
    if (page.next) |next| try std.json.Stringify.encodeJsonString(
        next,
        .{},
        w,
    ) else try w.writeAll("null");
    try w.writeAll(",\"tools\":[");
    for (page.tools, 0..) |tool, i| {
        var name: std.ArrayList(u8) = .empty;
        try client.appendToolName(arena, &name, server, tool.name);
        try w.writeAll(if (i == 0) "{\"name\":" else ",{\"name\":");
        try std.json.Stringify.encodeJsonString(name.items, .{}, w);
        try w.writeAll(",\"tool\":");
        try std.json.Stringify.encodeJsonString(tool.name, .{}, w);
        try w.writeAll(",\"description\":");
        try std.json.Stringify.encodeJsonString(tool.description, .{}, w);
        try w.writeAll(",\"inputSchema\":");
        try w.writeAll(tool.input_schema);
        try w.writeAll(if (tool.params == null) ",\"invalidHeaders\":true}" else "}");
    }
    try w.writeAll("]}");
}

export fn zm_valid_server(ptr: ?[*]const u8, len: u32) u32 {
    return @intFromBool(client.validServer(bytesOf(ptr, len) orelse return 0));
}
