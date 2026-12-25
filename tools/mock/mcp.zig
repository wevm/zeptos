//! zeptos-mock's MCP server: replays exchanges recorded from the reference server
//! (`tests/fixtures/mcp`, written by `tools/mcp_record.zig`) and checks each client message against
//! the MCP specification it claims.
//!
//! A request finds its answer by era, method, and, for `tools/call`, the tool name and arguments,
//! in any order and as often as the client asks, since a client lists tools and calls them when
//! the model does. The answer is the recorded response with the request's id, after the
//! notifications the server sent before it. A request that matches none is answered with a
//! JSON-RPC error that names why, as replay mode answers a mismatch.
//!
//! A hand-written fixture can also make a server misbehave. An exchange's `raw` is sent byte for
//! byte in place of messages, with the request's id for each `{id}` and the id before it for each
//! `{previous}`, while `response` still tells whether an opening succeeded. Its `delay_ms` holds
//! the answer back, and `exit` ends a stdio server after it. With `repeat` and `every_ms`, the bytes
//! go out that often, that long apart. `{cancelled}` stands for the ids of the requests that the client
//! gave up so far, in order, and each of them must be one that the server read. Over Streamable HTTP
//! only a 2025-era client may send that notice, since a later one closes the response instead. With
//! `forget`, a 2025 server over HTTP forgets the session of the first requests that match, that often,
//! and answers 404 to each request that names it from then on.
//!
//! The eras follow the 2026-07-28 specification's version negotiation. A modern client sends
//! `server/discover` first and `_meta` with the protocol version, client info, and capabilities
//! on every request. A 2025-era client sends `initialize`, then `notifications/initialized`,
//! before any other request. Over stdio the era belongs to the process: it is chosen by the first
//! discovery that succeeds or the first `initialize`. Over Streamable HTTP a modern request
//! carries `MCP-Protocol-Version: 2026-07-28`, `Mcp-Method`, `Mcp-Name` for a call, and one
//! `Mcp-Param-<Name>` for each argument whose schema property names `x-mcp-header`. A legacy
//! request names the session `initialize` returned in `Mcp-Session-Id`, and the negotiated version.
//!
//! The module is pure: no `std.Io`, no clock, and every allocation goes through the caller's arena.

const std = @import("std");
const http = std.http;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The protocol version of the modern era.
pub const modern_version = "2026-07-28";
/// The most legacy sessions an HTTP server mints. Another `initialize` is refused.
pub const max_sessions = 64;
/// The most request ids the server remembers of a client, for `notifications/cancelled`.
const max_ids = 4096;
/// The most given up requests the server remembers of a client.
const max_cancelled = 64;
/// The most exchanges of a fixture that forgets sessions.
const max_forgetting = 64;
/// The most pairs of JSON values `same` compares, which bounds both depth and size.
const max_compare_nodes = 4096;

/// The protocol era a message belongs to.
pub const Era = enum { modern, legacy };

/// One recorded exchange.
pub const Recorded = struct {
    era: Era,
    method: []const u8,
    /// `tools/call`: the tool's name and arguments. Null for other methods.
    name: ?[]const u8,
    arguments: ?Value,
    /// The JSON-RPC response, or null for a notification.
    response: ?Value,
    /// Notifications the server sent before the response, in order.
    notifications: []const Value,
    /// HTTP: the recorded status and content type.
    status: ?u16,
    content_type: ?[]const u8,
    /// The answer's bytes, with its placeholders, in place of `response` and `notifications`.
    raw: ?[]const u8,
    delay_ms: u32,
    /// How often `raw` is sent, and how long after the last time.
    repeat: u32,
    every_ms: u32,
    /// Stdio: the server ends after the answer.
    exit: bool,
    /// HTTP: how many of the first requests end their session instead of an answer.
    forget: u32,
};

/// A loaded fixture.
pub const Fixture = struct {
    /// Recorded over Streamable HTTP. Otherwise over stdio.
    http: bool,
    exchanges: []const Recorded,
    /// HTTP: the `Authorization` value every request must carry, from `--authorization`.
    authorization: ?[]const u8 = null,
};

pub const LoadError = error{ OutOfMemory, InvalidFixture };

/// Parses a fixture. The result points into `arena`.
pub fn load(arena: Allocator, bytes: []const u8) LoadError!Fixture {
    const root = std.json.parseFromSliceLeaky(Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidFixture,
    };
    if (root != .object) return error.InvalidFixture;
    const transport = try string(root, "transport");
    const list = root.object.get("exchanges") orelse return error.InvalidFixture;
    if (list != .array) return error.InvalidFixture;
    const out = try arena.alloc(Recorded, list.array.items.len);
    for (out, list.array.items) |*recorded, item| recorded.* = try loadOne(item);
    std.debug.assert(out.len == list.array.items.len);
    return .{ .http = std.mem.eql(u8, transport, "http"), .exchanges = out };
}

fn loadOne(item: Value) LoadError!Recorded {
    if (item != .object) return error.InvalidFixture;
    const era_name = try string(item, "era");
    const era = std.meta.stringToEnum(Era, era_name) orelse return error.InvalidFixture;
    const request = item.object.get("request") orelse return error.InvalidFixture;
    const method = try string(request, "method");
    const params = if (request == .object) request.object.get("params") else null;
    const call = std.mem.eql(u8, method, "tools/call");
    const name = if (call) try string(params orelse return error.InvalidFixture, "name") else null;
    const notifications = if (item.object.get("notifications")) |n| switch (n) {
        .array => |a| a.items,
        else => return error.InvalidFixture,
    } else &.{};
    const status: ?u16 = if (item.object.get("status")) |s| switch (s) {
        .integer => |i| std.math.cast(u16, i) orelse return error.InvalidFixture,
        else => return error.InvalidFixture,
    } else null;
    const content_type = if (item.object.get("content_type")) |t| switch (t) {
        .string => |text| text,
        else => return error.InvalidFixture,
    } else null;
    const raw = if (item.object.get("raw")) |r| switch (r) {
        .string => |text| text,
        else => return error.InvalidFixture,
    } else null;
    const exit = item.object.get("exit");
    std.debug.assert(method.len > 0);
    return .{
        .era = era,
        .method = method,
        .name = name,
        .arguments = if (call) params.?.object.get("arguments") else null,
        .response = item.object.get("response"),
        .notifications = notifications,
        .status = status,
        .content_type = content_type,
        .raw = raw,
        .delay_ms = try number(item, "delay_ms", 0),
        .repeat = try number(item, "repeat", 1),
        .every_ms = try number(item, "every_ms", 0),
        .exit = exit != null and exit.? == .bool and exit.?.bool,
        .forget = try number(item, "forget", 0),
    };
}

fn number(item: Value, key: []const u8, default: u32) LoadError!u32 {
    const field = item.object.get(key) orelse return default;
    if (field != .integer) return error.InvalidFixture;
    return std.math.cast(u32, field.integer) orelse error.InvalidFixture;
}

fn string(value: Value, key: []const u8) LoadError![]const u8 {
    if (value != .object) return error.InvalidFixture;
    const field = value.object.get(key) orelse return error.InvalidFixture;
    if (field != .string) return error.InvalidFixture;
    if (field.string.len == 0) return error.InvalidFixture;
    return field.string;
}

/// A legacy HTTP session that `initialize` minted.
const Session = struct {
    initialized: bool = false,
    /// The server forgot it, and answers 404 to each request that names it.
    forgotten: bool = false,
    heard: Heard = .{},
    /// The protocol version the server answered `initialize` with.
    version: []const u8,
};

/// What the server remembers between messages. Strings point into the fixture's arena.
pub const State = struct {
    /// Stdio: the process's era once chosen, and whether `notifications/initialized` arrived.
    era: ?Era = null,
    initialized: bool = false,
    /// Stdio: the protocol version a legacy `initialize` negotiated.
    version: []const u8 = "",
    /// HTTP: the legacy sessions, where session `zeptos-mock-session-N` is `sessions[N - 1]`.
    sessions: [max_sessions]Session = undefined,
    session_count: u32 = 0,
    /// HTTP: how many sessions each exchange ended, by its index.
    forgot: [max_forgetting]u32 = @splat(0),
    /// What the server heard outside a session: over stdio, all of it.
    heard: Heard = .{},

    /// What the server heard in `session`. Each client numbers its own requests.
    fn heardIn(self: *State, session: ?u32) *Heard {
        const index = session orelse return &self.heard;
        std.debug.assert(index < self.session_count);
        return &self.sessions[index].heard;
    }
};

/// The ids of the requests one client sent, and of those it gave up, in order.
const Heard = struct {
    ids: std.StaticBitSet(max_ids) = .empty,
    cancelled: [max_cancelled]u32 = undefined,
    cancelled_count: u32 = 0,
};

/// One client message.
pub const Request = struct {
    body: []const u8,
    /// HTTP: the request's headers with lowercase names. Null over stdio.
    headers: ?[]const http.Header = null,
};

/// The server's answer to one message.
pub const Reply = struct {
    /// HTTP: the status. Stdio ignores it.
    status: u16,
    /// HTTP: the body's content type, or null for an empty body.
    content_type: ?[]const u8,
    /// The JSON-RPC messages to send, in order: notifications, then the response.
    messages: []const []const u8,
    /// Bytes to send in place of `messages`, with no framing added.
    raw: ?[]const u8 = null,
    /// How long to wait before the answer.
    delay_ms: u32 = 0,
    /// How often to send `raw`, and how long to wait between two times.
    repeat: u32 = 1,
    every_ms: u32 = 0,
    /// Stdio: end the process after the answer.
    exit: bool = false,
    /// HTTP: the session the server names in `Mcp-Session-Id`.
    session: ?[]const u8 = null,
    /// The contract rules the message broke.
    violations: []const []const u8 = &.{},
    /// Why no recorded exchange answered the message.
    mismatch: ?[]const u8 = null,
};

/// A message's parsed parts.
const Message = struct {
    value: Value,
    method: []const u8,
    /// Null for a notification.
    id: ?Value,
    params: ?Value,
    era: Era,
    /// HTTP legacy: the session the message names, as an index into `State.sessions`.
    session: ?u32,
};

/// Answers one client message and updates `state`. With `lenient`, a message that breaks a rule
/// is answered as if it broke none, and its violations are still reported.
pub fn answer(
    arena: Allocator,
    fixture: *const Fixture,
    state: *State,
    request: Request,
    lenient: bool,
) Allocator.Error!Reply {
    std.debug.assert(state.session_count <= max_sessions);
    std.debug.assert(fixture.http == (request.headers != null));
    var violations: std.ArrayList([]const u8) = .empty;
    if (fixture.http) if (try sessionOf(arena, state, request, &violations)) |index|
        if (state.sessions[index].forgotten) return forgotten_reply;
    violations.clearRetainingCapacity();
    const message = try parse(arena, fixture, state, request, &violations) orelse
        return failure(arena, 400, null, -32600, violations.items);
    try check(arena, fixture, state, request, message, &violations);
    try note(arena, fixture, state, message, &violations);
    if (violations.items.len > 0 and !lenient)
        return failure(arena, 400, message.id, -32600, violations.items);

    if (std.mem.eql(u8, message.method, cancelled_method)) return .{
        .status = 202,
        .content_type = null,
        .messages = &.{},
        .violations = violations.items,
    };
    const recorded = find(fixture, message) orelse {
        const why = try arena.print("no recorded exchange for {t} {s}{s}{s}", .{
            message.era,
            message.method,
            if (callName(message) != null) " " else "",
            callName(message) orelse "",
        });
        var reply = try failure(arena, 500, message.id, -32603, &.{why});
        reply.violations = violations.items;
        reply.mismatch = why;
        return reply;
    };
    if (recorded.forget > 0) if (message.session) |index| {
        const at = recorded - fixture.exchanges.ptr;
        if (at < max_forgetting and state.forgot[at] < recorded.forget) {
            state.forgot[at] += 1;
            state.sessions[index].forgotten = true;
            return forgotten_reply;
        }
    };
    const session = try advance(arena, fixture, state, message, recorded);
    var messages: std.ArrayList([]const u8) = .empty;
    for (recorded.notifications) |n| try messages.append(arena, try json(arena, n));
    if (recorded.response) |response| if (message.id) |id| {
        try messages.append(arena, try json(arena, try withId(arena, response, id)));
    };
    const content_type = if (messages.items.len == 0) null else recorded.content_type orelse
        "application/json";
    const heard = state.heardIn(message.session);
    const raw = if (recorded.raw) |text| try fill(arena, heard, text, message.id) else null;
    return .{
        .status = recorded.status orelse if (message.id == null) 202 else 200,
        .content_type = if (raw == null) content_type else recorded.content_type,
        .messages = messages.items,
        .raw = raw,
        .delay_ms = recorded.delay_ms,
        .repeat = recorded.repeat,
        .every_ms = recorded.every_ms,
        .exit = recorded.exit,
        .session = session,
        .violations = violations.items,
    };
}

const cancelled_method = "notifications/cancelled";

/// The answer to a request of a session the server forgot (2025-11-25, "Session Management"), with
/// the body of the MCP TypeScript SDK's.
const forgotten_reply: Reply = .{
    .status = 404,
    .content_type = "application/json",
    .messages = &.{"{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32001,\"message\":\"Session not found\"}," ++
        "\"id\":null}"},
};

/// Remembers the id of a request, or of the request a notice names as given up, which the server
/// must have read and not heard of before.
fn note(
    arena: Allocator,
    fixture: *const Fixture,
    state: *State,
    message: Message,
    violations: *Violations,
) Allocator.Error!void {
    const heard = state.heardIn(message.session);
    if (message.id) |id| {
        if (id == .integer and id.integer >= 0 and id.integer < max_ids)
            heard.ids.set(@intCast(id.integer));
        return;
    }
    if (!std.mem.eql(u8, message.method, cancelled_method)) return;
    if (fixture.http and message.era == .modern)
        try violations.append(arena, "a request over HTTP is cancelled by closing its response");
    const params = message.params orelse Value{ .null = {} };
    const named = if (params == .object) params.object.get("requestId") else null;
    const known = named != null and named.? == .integer and named.?.integer >= 0 and
        named.?.integer < max_ids and heard.ids.isSet(@intCast(named.?.integer));
    if (!known) return violations.append(arena, "requestId names no request the server read");
    const id: u32 = @intCast(named.?.integer);
    if (std.mem.indexOfScalar(u32, heard.cancelled[0..heard.cancelled_count], id) != null)
        return violations.append(arena, "the request was cancelled before");
    if (heard.cancelled_count == max_cancelled) return;
    heard.cancelled[heard.cancelled_count] = id;
    heard.cancelled_count += 1;
}

/// The bytes of `raw` with their placeholders filled: the ids of the request, of the one before it
/// and of the requests given up.
fn fill(
    arena: Allocator,
    heard: *const Heard,
    raw: []const u8,
    id: ?Value,
) Allocator.Error![]const u8 {
    const n: i64 = if (id != null and id.? == .integer) id.?.integer else 0;
    const own = try std.mem.replaceOwned(u8, arena, raw, "{id}", try arena.print("{d}", .{n}));
    const text = try arena.print("{d}", .{n -| 1});
    const both = try std.mem.replaceOwned(u8, arena, own, "{previous}", text);
    var ids: std.ArrayList(u8) = .empty;
    for (heard.cancelled[0..heard.cancelled_count], 0..) |given_up, i|
        try ids.print(arena, "{s}{d}", .{ if (i == 0) "" else ",", given_up });
    return std.mem.replaceOwned(u8, arena, both, "{cancelled}", ids.items);
}

/// Parses the body and works out its era, or returns null with a violation.
fn parse(
    arena: Allocator,
    fixture: *const Fixture,
    state: *const State,
    request: Request,
    violations: *std.ArrayList([]const u8),
) Allocator.Error!?Message {
    const value = std.json.parseFromSliceLeaky(Value, arena, request.body, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try violations.append(arena, "the body is not one JSON value");
        return null;
    };
    if (value != .object) {
        try violations.append(arena, "the body is not a JSON-RPC object (batches are not allowed)");
        return null;
    }
    const method = value.object.get("method") orelse {
        try violations.append(arena, "the message has no method");
        return null;
    };
    if (method != .string) {
        try violations.append(arena, "method is not a string");
        return null;
    }
    const session = if (fixture.http) try sessionOf(arena, state, request, violations) else null;
    const era = eraOf(fixture, state, request, value, session) orelse {
        try violations.append(arena, try arena.print(
            "{s} names no era: no session, no protocol version {s}, and no discovery first",
            .{ method.string, modern_version },
        ));
        return null;
    };
    if (violations.items.len != 0) std.debug.assert(method.string.len > 0);
    return .{
        .value = value,
        .method = method.string,
        .id = value.object.get("id"),
        .params = value.object.get("params"),
        .era = era,
        .session = session,
    };
}

/// The session an HTTP message names, or null. An unknown session is a violation.
fn sessionOf(
    arena: Allocator,
    state: *const State,
    request: Request,
    violations: *std.ArrayList([]const u8),
) Allocator.Error!?u32 {
    const text = header(request, "mcp-session-id") orelse return null;
    const prefix = "zeptos-mock-session-";
    const n = if (std.mem.startsWith(u8, text, prefix))
        std.fmt.parseInt(u32, text[prefix.len..], 10) catch 0
    else
        0;
    if (n == 0 or n > state.session_count) {
        const why = try arena.print("Mcp-Session-Id {s} names no session", .{text});
        try violations.append(arena, why);
        return null;
    }
    std.debug.assert(n <= max_sessions);
    return n - 1;
}

fn eraOf(
    fixture: *const Fixture,
    state: *const State,
    request: Request,
    value: Value,
    session: ?u32,
) ?Era {
    const method = value.object.get("method").?.string;
    if (std.mem.eql(u8, method, "server/discover")) return .modern;
    if (std.mem.eql(u8, method, "initialize")) return .legacy;
    // A stdio message before discovery or `initialize` takes the era its `_meta` claims, so the
    // ordering rule names the mistake.
    if (!fixture.http) return state.era orelse if (hasMeta(value)) .modern else .legacy;
    if (session != null) return .legacy;
    const version = header(request, "mcp-protocol-version") orelse return null;
    return if (std.mem.eql(u8, version, modern_version)) .modern else null;
}

fn hasMeta(value: Value) bool {
    const params = value.object.get("params") orelse return false;
    return params == .object and params.object.get("_meta") != null;
}

fn header(request: Request, name: []const u8) ?[]const u8 {
    const headers = request.headers orelse return null;
    for (headers) |h| if (std.mem.eql(u8, h.name, name)) return h.value;
    return null;
}

fn callName(message: Message) ?[]const u8 {
    if (!std.mem.eql(u8, message.method, "tools/call")) return null;
    const params = message.params orelse return null;
    if (params != .object) return null;
    const name = params.object.get("name") orelse return null;
    return if (name == .string) name.string else null;
}

const Violations = std.ArrayList([]const u8);

/// Checks the message against JSON-RPC, its era's rules, and the transport's headers.
fn check(
    arena: Allocator,
    fixture: *const Fixture,
    state: *const State,
    request: Request,
    message: Message,
    violations: *Violations,
) Allocator.Error!void {
    const jsonrpc = message.value.object.get("jsonrpc");
    if (jsonrpc == null or jsonrpc.? != .string or !std.mem.eql(u8, jsonrpc.?.string, "2.0"))
        try violations.append(arena, "jsonrpc is not \"2.0\"");
    if (message.id) |id| if (id != .integer and id != .string)
        try violations.append(arena, "id is neither an integer nor a string");
    const notification = std.mem.startsWith(u8, message.method, "notifications/");
    if (notification != (message.id == null))
        try violations.append(arena, try arena.print("{s} {s} an id", .{
            message.method,
            if (notification) "carries" else "lacks",
        }));
    switch (message.era) {
        .modern => try checkMeta(arena, message, violations),
        .legacy => {},
    }
    if (fixture.http) {
        try checkHttp(arena, fixture, state, request, message, violations);
    } else {
        try checkOrder(arena, state.era, state.initialized, message, violations);
    }
    std.debug.assert(message.method.len > 0);
}

/// The `_meta` every modern request carries, under the `io.modelcontextprotocol/` keys.
fn checkMeta(arena: Allocator, message: Message, violations: *Violations) Allocator.Error!void {
    if (message.id == null) return;
    const params = message.params orelse Value{ .null = {} };
    const meta = if (params == .object) params.object.get("_meta") else null;
    if (meta == null or meta.? != .object) {
        try violations.append(arena, try arena.print("{s} has no params._meta", .{message.method}));
        return;
    }
    const fields = meta.?.object;
    const version = fields.get("io.modelcontextprotocol/protocolVersion");
    const modern = version != null and version.? == .string and
        std.mem.eql(u8, version.?.string, modern_version);
    if (!modern)
        try violations.append(arena, "_meta protocolVersion is not " ++ modern_version);
    const info = fields.get("io.modelcontextprotocol/clientInfo");
    const named = info != null and info.? == .object and info.?.object.get("name") != null and
        info.?.object.get("version") != null;
    if (!named) try violations.append(arena, "_meta clientInfo lacks a name or a version");
    const capabilities = fields.get("io.modelcontextprotocol/clientCapabilities");
    if (capabilities == null or capabilities.? != .object)
        try violations.append(arena, "_meta clientCapabilities is not an object");
}

/// Over stdio: discovery or `initialize` comes first, the era never changes, and a legacy client
/// sends `notifications/initialized` before any other request.
fn checkOrder(
    arena: Allocator,
    era: ?Era,
    initialized: bool,
    message: Message,
    violations: *Violations,
) Allocator.Error!void {
    const opening = std.mem.eql(u8, message.method, "server/discover") or
        std.mem.eql(u8, message.method, "initialize");
    if (era) |chosen| {
        if (opening) try violations.append(arena, try arena.print(
            "{s} after the process chose the {t} era",
            .{ message.method, chosen },
        ));
        const ready = initialized or std.mem.eql(u8, message.method, "notifications/initialized") or
            std.mem.eql(u8, message.method, "ping");
        if (chosen == .legacy and !ready) try violations.append(
            arena,
            try arena.print("{s} before notifications/initialized", .{message.method}),
        );
    } else if (!opening) {
        try violations.append(arena, try arena.print(
            "{s} before server/discover or initialize",
            .{message.method},
        ));
    }
}

/// Streamable HTTP: the Accept and Content-Type a POST carries, and each era's headers.
fn checkHttp(
    arena: Allocator,
    fixture: *const Fixture,
    state: *const State,
    request: Request,
    message: Message,
    violations: *Violations,
) Allocator.Error!void {
    const accept = header(request, "accept") orelse "";
    const both = std.mem.find(u8, accept, "application/json") != null and
        std.mem.find(u8, accept, "text/event-stream") != null;
    if (!both) try violations.append(arena, "Accept lacks application/json or text/event-stream");
    const content_type = header(request, "content-type") orelse "";
    if (!std.mem.startsWith(u8, content_type, "application/json"))
        try violations.append(arena, "Content-Type is not application/json");
    if (fixture.authorization) |want|
        if (!std.mem.eql(u8, header(request, "authorization") orelse "", want))
            try violations.append(arena, "Authorization is not the configured value");
    switch (message.era) {
        .modern => try checkModernHeaders(arena, fixture, request, message, violations),
        .legacy => if (!std.mem.eql(u8, message.method, "initialize")) {
            const index = message.session orelse {
                try violations.append(arena, try arena.print(
                    "{s} names no Mcp-Session-Id",
                    .{message.method},
                ));
                return;
            };
            const session = state.sessions[index];
            const version = header(request, "mcp-protocol-version") orelse "";
            if (!std.mem.eql(u8, version, session.version)) try violations.append(
                arena,
                try arena.print("MCP-Protocol-Version {s} is not the negotiated {s}", .{
                    version,
                    session.version,
                }),
            );
            const ready = session.initialized or
                std.mem.eql(u8, message.method, "notifications/initialized");
            if (!ready) try violations.append(
                arena,
                try arena.print("{s} before notifications/initialized", .{message.method}),
            );
        },
    }
    std.debug.assert(state.session_count <= max_sessions);
}

/// The 2026-07-28 request headers: the version, `Mcp-Method`, `Mcp-Name` for a call, and one
/// `Mcp-Param-<Name>` for each argument whose property names `x-mcp-header`.
fn checkModernHeaders(
    arena: Allocator,
    fixture: *const Fixture,
    request: Request,
    message: Message,
    violations: *Violations,
) Allocator.Error!void {
    const version = header(request, "mcp-protocol-version") orelse "";
    if (!std.mem.eql(u8, version, modern_version))
        try violations.append(arena, "MCP-Protocol-Version is not " ++ modern_version);
    const method = try decoded(arena, header(request, "mcp-method") orelse "");
    if (!std.mem.eql(u8, method, message.method))
        try violations.append(arena, try arena.print("Mcp-Method {s} is not {s}", .{
            method,
            message.method,
        }));
    const name = callName(message) orelse return;
    const named = try decoded(arena, header(request, "mcp-name") orelse "");
    if (!std.mem.eql(u8, named, name))
        try violations.append(arena, try arena.print("Mcp-Name {s} is not {s}", .{ named, name }));
    const Level = struct { properties: std.json.ObjectMap, arguments: std.json.ObjectMap };
    var levels: std.ArrayList(Level) = .empty;
    const properties = schemaProperties(fixture, name) orelse return;
    const arguments = message.params.?.object.get("arguments") orelse return;
    if (arguments != .object) return;
    try levels.append(arena, .{ .properties = properties, .arguments = arguments.object });
    // Each pass takes one object of the fixture's schema, so the fixture bounds the loop.
    while (levels.pop()) |level| {
        var it = level.properties.iterator();
        while (it.next()) |entry| {
            const property = entry.value_ptr.*;
            if (property != .object) continue;
            const argument = level.arguments.get(entry.key_ptr.*) orelse continue;
            const inner = property.object.get("properties");
            if (inner != null and inner.? == .object and argument == .object) try levels.append(
                arena,
                .{ .properties = inner.?.object, .arguments = argument.object },
            );
            const mirror = property.object.get("x-mcp-header") orelse continue;
            if (mirror != .string) continue;
            const expected = switch (argument) {
                .string => |s| s,
                .integer, .float, .bool => try json(arena, argument),
                else => continue,
            };
            const name_text = try arena.print("mcp-param-{s}", .{mirror.string});
            const key = try std.ascii.allocLowerString(arena, name_text);
            const got = try decoded(arena, header(request, key) orelse "");
            if (!std.mem.eql(u8, got, expected)) try violations.append(
                arena,
                try arena.print("{s} is \"{s}\", not the argument \"{s}\"", .{ key, got, expected }),
            );
        }
    }
}

/// A header value, with the `=?base64?…?=` sentinel decoded.
fn decoded(arena: Allocator, value: []const u8) Allocator.Error![]const u8 {
    const prefix = "=?base64?";
    const suffix = "?=";
    if (!std.mem.startsWith(u8, value, prefix)) return value;
    if (!std.mem.endsWith(u8, value, suffix)) return value;
    if (value.len < prefix.len + suffix.len) return value;
    const text = value[prefix.len .. value.len - suffix.len];
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(text) catch return value;
    const out = try arena.alloc(u8, size);
    decoder.decode(out, text) catch return value;
    return out;
}

/// The input schema's properties of the tool `name`, from the modern `tools/list` recorded.
fn schemaProperties(fixture: *const Fixture, name: []const u8) ?std.json.ObjectMap {
    for (fixture.exchanges) |recorded| {
        if (recorded.era != .modern or !std.mem.eql(u8, recorded.method, "tools/list")) continue;
        const response = recorded.response orelse continue;
        const result = if (response == .object) response.object.get("result") else null;
        if (result == null or result.? != .object) continue;
        const tools = result.?.object.get("tools");
        if (tools == null or tools.? != .array) continue;
        for (tools.?.array.items) |tool| {
            if (tool != .object) continue;
            const tool_name = tool.object.get("name") orelse continue;
            if (tool_name != .string or !std.mem.eql(u8, tool_name.string, name)) continue;
            const schema = tool.object.get("inputSchema") orelse return null;
            const properties = if (schema == .object) schema.object.get("properties") else null;
            if (properties == null or properties.? != .object) return null;
            return properties.?.object;
        }
    }
    return null;
}

/// The recorded exchange that answers the message: same era and method, and for a call the
/// same tool name and arguments.
fn find(fixture: *const Fixture, message: Message) ?*const Recorded {
    const name = callName(message);
    const arguments = if (name != null) message.params.?.object.get("arguments") else null;
    for (fixture.exchanges) |*recorded| {
        if (recorded.era != message.era) continue;
        if (!std.mem.eql(u8, recorded.method, message.method)) continue;
        if (name) |n| {
            if (!std.mem.eql(u8, recorded.name.?, n)) continue;
            const empty: Value = .{ .object = .empty };
            if (!same(recorded.arguments orelse empty, arguments orelse empty)) continue;
        }
        std.debug.assert(recorded.era == message.era);
        return recorded;
    }
    return null;
}

/// Whether two JSON values are equal, with object keys in any order and an integer equal to the
/// float of the same value. Compares at most `max_compare_nodes` pairs and reports a deeper or
/// larger pair as unequal.
fn same(a: Value, b: Value) bool {
    var stack: [max_compare_nodes][2]Value = undefined;
    var len: usize = 1;
    var visited: usize = 0;
    stack[0] = .{ a, b };
    while (len > 0) {
        len -= 1;
        visited += 1;
        if (visited > max_compare_nodes) return false;
        const x = stack[len][0];
        const y = stack[len][1];
        switch (x) {
            .null => if (y != .null) return false,
            .bool => |v| if (y != .bool or y.bool != v) return false,
            .integer => |v| if (!numberEquals(@floatFromInt(v), y)) return false,
            .float => |v| if (!numberEquals(v, y)) return false,
            .number_string, .string => |v| {
                if (y != .string or !std.mem.eql(u8, y.string, v)) return false;
            },
            .array => |v| {
                if (y != .array or y.array.items.len != v.items.len) return false;
                if (len + v.items.len > stack.len) return false;
                for (v.items, y.array.items) |p, q| {
                    stack[len] = .{ p, q };
                    len += 1;
                }
            },
            .object => |v| {
                if (y != .object or y.object.count() != v.count()) return false;
                if (len + v.count() > stack.len) return false;
                var it = v.iterator();
                while (it.next()) |entry| {
                    const other = y.object.get(entry.key_ptr.*) orelse return false;
                    stack[len] = .{ entry.value_ptr.*, other };
                    len += 1;
                }
            },
        }
    }
    std.debug.assert(visited <= max_compare_nodes);
    return true;
}

fn numberEquals(x: f64, y: Value) bool {
    return switch (y) {
        .integer => |i| x == @as(f64, @floatFromInt(i)),
        .float => |f| x == f,
        else => false,
    };
}

/// Moves the era and session state on after a message the fixture answered, and returns the
/// session a legacy HTTP `initialize` minted.
fn advance(
    arena: Allocator,
    fixture: *const Fixture,
    state: *State,
    message: Message,
    recorded: *const Recorded,
) Allocator.Error!?[]const u8 {
    const response = recorded.response orelse Value{ .null = {} };
    const succeeded = response == .object and response.object.get("result") != null;
    const initialized = std.mem.eql(u8, message.method, "notifications/initialized");
    if (std.mem.eql(u8, message.method, "initialize") and succeeded) {
        const version = negotiated(recorded.response.?);
        if (!fixture.http) {
            state.era = .legacy;
            state.version = version;
            return null;
        }
        if (state.session_count == max_sessions) return null;
        state.sessions[state.session_count] = .{ .version = version };
        state.session_count += 1;
        return try arena.print("zeptos-mock-session-{d}", .{state.session_count});
    }
    if (std.mem.eql(u8, message.method, "server/discover") and succeeded and !fixture.http)
        state.era = .modern;
    if (initialized and !fixture.http) state.initialized = true;
    if (initialized and fixture.http) if (message.session) |index| {
        state.sessions[index].initialized = true;
    };
    std.debug.assert(state.session_count <= max_sessions);
    return null;
}

fn negotiated(response: Value) []const u8 {
    const result = response.object.get("result").?;
    const version = if (result == .object) result.object.get("protocolVersion") else null;
    return if (version != null and version.? == .string) version.?.string else "";
}

/// A JSON-RPC error reply that names `reasons`.
fn failure(
    arena: Allocator,
    status: u16,
    id: ?Value,
    code: i64,
    reasons: []const []const u8,
) Allocator.Error!Reply {
    std.debug.assert(reasons.len > 0);
    std.debug.assert(code < 0);
    const text = try std.mem.join(arena, ", ", reasons);
    const body = try std.json.Stringify.valueAlloc(arena, .{
        .jsonrpc = "2.0",
        .id = id orelse Value{ .null = {} },
        .@"error" = .{ .code = code, .message = try arena.print("zeptos-mock: {s}", .{text}) },
    }, .{});
    const messages = try arena.dupe([]const u8, &.{body});
    return .{
        .status = status,
        .content_type = "application/json",
        .messages = messages,
        .violations = reasons,
    };
}

fn json(arena: Allocator, value: Value) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

/// The recorded response with the request's id. A response recorded with a null id, as a refusal
/// before the id was read, keeps it.
fn withId(arena: Allocator, response: Value, id: Value) Allocator.Error!Value {
    if (response != .object) return response;
    const recorded = response.object.get("id") orelse return response;
    if (recorded == .null) return response;
    var copy = try response.object.clone(arena);
    try copy.put(arena, "id", id);
    std.debug.assert(copy.count() == response.object.count());
    return .{ .object = copy };
}
