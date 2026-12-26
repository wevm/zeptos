//! The rules of a store served over HTTP: which route a request names, where a namespace's scopes
//! live in the server's store, and which appends one caller may make. The TypeScript `server()`
//! plugin and the Zig SDK's server ask them, so the two serve one protocol.
//!
//! A scope is `<kind>/<rest>`. In the server's store it lives at `<kind>/<namespace>/<rest>`, which
//! keeps the kind first, since the SQL stores index `log/`, `journal/`, and `tree/` scopes.
//!
//! A session's routes sit under `/v1/sessions/<id>/`, so a gateway routes each to the process that
//! holds the session without its body. The namespace's own routes serve only `app/` scopes and the
//! `sessions` index.
//!
//! Differences from a store in process: the log, the journal, and the tree of a session take only
//! appends under its lease, so no caller forks a log, and `limit` is at most `max_rows`.
const std = @import("std");
const files = @import("files.zig");

const assert = std.debug.assert;

/// The most rows one read returns.
pub const max_rows = 256;
/// The most bytes one append's body holds, the native inbox's bound (`src/host/inbox.zig`).
pub const max_append_bytes = 16 << 20;
/// The most bytes one channel message holds.
pub const max_message_bytes = 1 << 20;

pub const Action = enum(u8) {
    not_found,
    /// A route that exists, asked with a parameter it cannot read.
    invalid,
    append,
    read,
    follow,
    /// Queues a command in the session's inbox. The server writes the row.
    send,
    wake,
    publish,
    subscribe,
    /// The other routes over one WebSocket, which the host upgrades.
    socket,
};

pub const Route = struct {
    action: Action,
    /// The session of a route under `/v1/sessions/<id>`, or empty for the namespace's own routes.
    /// It sits in the path, so a gateway routes a request without its body.
    session: []const u8 = "",
    /// The scope of `read` and `follow` or the topic of a channel.
    name: []const u8 = "",
    /// Where `read` and `follow` start. For `send`, the inbox rows its sender read, so a prompt
    /// whose message stands past them is not queued again. Without `from` nothing stands there.
    from: u32 = 0,
    limit: u32 = max_rows,
};

/// The route of `method` and `path`, the path after the server's own, with `query` past its `?`.
/// Escapes in the path and the query are decoded into `arena`.
pub fn route(
    arena: std.mem.Allocator,
    request: struct { method: []const u8, path: []const u8, query: []const u8 = "" },
) error{OutOfMemory}!Route {
    const get = std.mem.eql(u8, request.method, "GET");
    if (!get and !std.mem.eql(u8, request.method, "POST")) return .{ .action = .not_found };
    const root = "/v1/";
    if (!std.mem.startsWith(u8, request.path, root)) return .{ .action = .not_found };
    var found: Route = .{ .action = .not_found };
    var rest = request.path[root.len..];
    const sessions = "sessions/";
    if (std.mem.startsWith(u8, rest, sessions)) {
        rest = rest[sessions.len..];
        const at = std.mem.indexOfScalar(u8, rest, '/') orelse return found;
        found.session = try decode(arena, rest[0..at]);
        rest = rest[at + 1 ..];
        if (found.session.len == 0) return .{ .action = .invalid };
    }
    const channel = "channel/";
    if (std.mem.startsWith(u8, rest, channel)) {
        found.name = try decode(arena, rest[channel.len..]);
        // A session's topics are served only on its own route, where `authorize` learns its id.
        const foreign = found.session.len == 0 and std.mem.startsWith(u8, found.name, sessions);
        const bad = foreign or found.name.len == 0;
        found.action = if (bad) .invalid else if (get) .subscribe else .publish;
        return found;
    }
    const action = std.meta.stringToEnum(Action, rest) orelse return found;
    switch (action) {
        .append => if (get) return found,
        .send => {
            if (get or found.session.len == 0) return found;
            found.from = std.math.maxInt(u32);
            if (!try parameters(arena, request.query, &found)) return .{ .action = .invalid };
        },
        .wake => if (get or found.session.len == 0) return found,
        .socket => if (!get) return found,
        .read, .follow => {
            if (!get) return found;
            const read = try parameters(arena, request.query, &found);
            if (!read or kindOf(found.name) == null) return .{ .action = .invalid };
        },
        else => return found,
    }
    found.action = action;
    assert(found.limit <= max_rows);
    return found;
}

/// Reads the query of `read`, `follow`, and `send`. False when a number does not read.
fn parameters(
    arena: std.mem.Allocator,
    query: []const u8,
    found: *Route,
) error{OutOfMemory}!bool {
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const at = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const value = try decode(arena, pair[at + 1 ..]);
        const key = pair[0..at];
        if (std.mem.eql(u8, key, "scope")) {
            found.name = value;
            continue;
        }
        const number = std.fmt.parseInt(u32, value, 10) catch return false;
        if (std.mem.eql(u8, key, "from")) found.from = number;
        if (std.mem.eql(u8, key, "limit")) found.limit = @min(max_rows, number);
    }
    return true;
}

fn decode(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const buffer = try arena.dupe(u8, text);
    // A form encoder writes a space as `+`.
    std.mem.replaceScalar(u8, buffer, '+', ' ');
    return std.Uri.percentDecodeInPlace(buffer);
}

const Kind = enum { app, child, file, inbox, journal, log, model, owner, partial, sessions, tree };

/// The kind of `scope`, or null for one the server does not serve.
fn kindOf(scope: []const u8) ?Kind {
    if (std.mem.eql(u8, scope, "sessions")) return .sessions;
    const at = std.mem.indexOfScalar(u8, scope, '/') orelse return null;
    if (at + 1 == scope.len) return null;
    const kind = std.meta.stringToEnum(Kind, scope[0..at]) orelse return null;
    return if (kind == .sessions) null else kind;
}

/// Where `scope` of `namespace` lives in the server's store. The caller frees it. Two namespaces
/// never share a scope: the namespace is escaped, so it holds no `/`.
pub fn place(
    gpa: std.mem.Allocator,
    namespace: []const u8,
    scope: []const u8,
) error{OutOfMemory}![]u8 {
    assert(kindOf(scope) != null);
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const at = std.mem.indexOfScalar(u8, scope, '/') orelse scope.len;
    write(&out.writer, scope[0..at], namespace, scope[at..]) catch return error.OutOfMemory;
    assert(out.written().len > scope.len);
    return out.toOwnedSlice();
}

fn write(w: *std.Io.Writer, kind: []const u8, namespace: []const u8, rest: []const u8) !void {
    try w.writeAll(kind);
    try w.writeByte('/');
    // An empty namespace is one too, and no other name escapes to `%`.
    if (namespace.len == 0) try w.writeByte('%');
    for (namespace) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '~' => try w.writeByte(c),
        else => try w.print("%{X:0>2}", .{c}),
    };
    try w.writeAll(rest);
}

/// Whether a call on a scope may go on.
pub const Verdict = enum(u8) {
    allowed,
    forbidden,
    /// The scope is an agent's. The call may go on when the first row of `owner/<agent>` names
    /// the route's session.
    owned,
    /// The append is the first row of `owner/<agent>`, and must name that session.
    claims,
};

/// Whether a route of `session`, or of the namespace when it is empty, may read `scope`. A caller
/// admitted to one session reaches no other through its routes.
pub fn mayRead(session: []const u8, scope: []const u8) Verdict {
    const kind = kindOf(scope) orelse return .forbidden;
    switch (kind) {
        .app, .sessions => return if (session.len == 0) .allowed else .forbidden,
        else => {},
    }
    if (session.len == 0) return .forbidden;
    // A file sits under the session its prompt goes to.
    if (std.mem.eql(u8, if (kind == .file) holder(scope) else named(scope), session))
        return .allowed;
    return switch (kind) {
        .file, .inbox, .tree => .forbidden,
        else => .owned,
    };
}

/// Whether an append to `scope` may land. `fence` is the inbox scope whose lease the writer names,
/// or empty without one. A session's records take only appends under its own lease, and its inbox
/// takes the rows of a brain. Inputs come through `send`, after the rows of their files.
pub fn mayAppend(session: []const u8, scope: []const u8, fence: []const u8) Verdict {
    const kind = kindOf(scope) orelse return .forbidden;
    const inbox = "inbox/";
    switch (kind) {
        .app, .file, .sessions, .inbox => return mayRead(session, scope),
        .owner => if (std.mem.eql(u8, named(scope), session)) return .forbidden,
        else => {},
    }
    if (!std.mem.startsWith(u8, fence, inbox)) return .forbidden;
    if (session.len == 0 or !std.mem.eql(u8, fence[inbox.len..], session)) return .forbidden;
    return if (kind == .owner) .claims else mayRead(session, scope);
}

/// The session of a file's scope, `file/<session>/<sha256>`, or nothing for another shape.
fn holder(scope: []const u8) []const u8 {
    const rest = named(scope);
    const at = std.mem.lastIndexOfScalar(u8, rest, '/') orelse return "";
    return if (files.isDigest(rest[at + 1 ..])) rest[0..at] else "";
}

/// What follows the kind of `scope`.
fn named(scope: []const u8) []const u8 {
    assert(kindOf(scope) != null);
    return scope[std.mem.indexOfScalar(u8, scope, '/').? + 1 ..];
}
