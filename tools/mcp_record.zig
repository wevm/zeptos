//! Records the MCP fixtures `zeptos-mock mcp` replays: what the reference servers answer to the
//! requests a client sends, over stdio and Streamable HTTP, in both protocol eras.
//!
//! Each server is an npm package pinned in `oracle.lock` (rows `mcp-everything` and
//! `mcp-everything-legacy`). `npm install` puts it and its dependencies in the cache, and the
//! tarball's integrity in `package-lock.json` must equal the pin. The modern server answers MCP
//! 2026-07-28 and the 2025-era `initialize`, and the legacy one only the latter.
//!
//! The requests come from `tests/fixtures/mcp/script.json`: discovery or the `initialize`
//! handshake, each list method in the script, and each call. A modern era sends `server/discover`
//! first and each request carries `_meta`, as the 2026-07-28 specification requires. The legacy
//! era sends `initialize`, `notifications/initialized`, and requests without `_meta`, and over HTTP
//! names the session the server returned. Each era starts a fresh server, since on stdio the era
//! belongs to the process. Writes one fixture per server and transport into `tests/fixtures/mcp`.
//!
//! This is a recording tool run by hand with `zig build record-mcp`, as `capture` is. It needs
//! Node 24 and npm on PATH.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const modern_version = "2026-07-28";
const legacy_version = "2025-11-25";

const Ctx = struct {
    arena: Allocator,
    io: Io,
    root: []const u8,
    cache: []const u8,
    script: Value,
    path: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: mcp_record REPO_ROOT CACHE_DIR\n", .{});
        std.process.exit(2);
    }
    const cwd = Io.Dir.cwd();
    const script_path = try std.fs.path.join(arena, &.{
        args[1],
        "tests",
        "fixtures",
        "mcp",
        "script.json",
    });
    const script_text = try cwd.readFileAlloc(io, script_path, arena, .limited(1 << 20));
    const script = try std.json.parseFromSliceLeaky(Value, arena, script_text, .{});
    const lock = try cwd.readFileAlloc(io, try std.fs.path.join(arena, &.{
        args[1],
        "oracle.lock",
    }), arena, .limited(1 << 16));
    const ctx: Ctx = .{
        .arena = arena,
        .io = io,
        .root = args[1],
        .cache = args[2],
        .script = script,
        .path = init.environ_map.get("PATH") orelse "/usr/bin:/bin",
    };

    const servers = [_]struct { row: []const u8, name: []const u8, eras: []const Era }{
        .{ .row = "mcp-everything", .name = "everything", .eras = &.{ .modern, .legacy } },
        .{ .row = "mcp-everything-legacy", .name = "legacy", .eras = &.{ .modern, .legacy } },
    };
    for (servers) |server| {
        const entry = try install(ctx, try pin(lock, server.row));
        try recordStdio(ctx, server.name, entry, server.eras);
        try recordHttp(ctx, server.name, entry, server.eras);
    }
}

const Era = enum { modern, legacy };

const Pin = struct { package: []const u8, version: []const u8, integrity: []const u8 };

/// The `oracle.lock` row `name`: name, package, version, and npm integrity.
fn pin(lock: []const u8, name: []const u8) !Pin {
    var lines = std.mem.splitScalar(u8, lock, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const first = fields.next() orelse continue;
        if (!std.mem.eql(u8, first, name)) continue;
        return .{
            .package = fields.next() orelse return error.BadLock,
            .version = fields.next() orelse return error.BadLock,
            .integrity = fields.next() orelse return error.BadLock,
        };
    }
    std.debug.print("oracle.lock has no row {s}\n", .{name});
    return error.BadLock;
}

/// Installs the pinned package into its own cache directory once, checks the integrity npm
/// recorded for it, and returns the path of its entry script.
fn install(ctx: Ctx, p: Pin) ![]const u8 {
    const dir = try std.fs.path.join(ctx.arena, &.{
        ctx.cache,
        try ctx.arena.print("mcp-{s}", .{p.version}),
    });
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(ctx.io, dir);
    const spec = try ctx.arena.print("{s}@{s}", .{ p.package, p.version });
    var child = try std.process.spawn(ctx.io, .{
        .argv = &.{ "npm", "install", "--no-audit", "--no-fund", "--prefix", dir, spec },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .inherit,
    });
    const term = try child.wait(ctx.io);
    if (term != .exited or term.exited != 0) return error.NpmInstall;

    const lock_text = try cwd.readFileAlloc(ctx.io, try std.fs.path.join(ctx.arena, &.{
        dir,
        "package-lock.json",
    }), ctx.arena, .limited(16 << 20));
    const lock = try std.json.parseFromSliceLeaky(Value, ctx.arena, lock_text, .{});
    const key = try ctx.arena.print("node_modules/{s}", .{p.package});
    const entry = lock.object.get("packages").?.object.get(key) orelse return error.NotInstalled;
    const integrity = entry.object.get("integrity").?.string;
    if (!std.mem.eql(u8, integrity, p.integrity)) {
        std.debug.print("{s}: integrity {s}, oracle.lock pins {s}\n", .{
            spec,
            integrity,
            p.integrity,
        });
        return error.Integrity;
    }
    return std.fs.path.join(ctx.arena, &.{ dir, "node_modules", p.package, "dist", "index.js" });
}

/// The `_meta` a modern request carries.
fn meta(ctx: Ctx) !Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(ctx.arena, "io.modelcontextprotocol/protocolVersion", .{
        .string = modern_version,
    });
    const client = ctx.script.object.get("client").?;
    try object.put(ctx.arena, "io.modelcontextprotocol/clientInfo", client);
    try object.put(ctx.arena, "io.modelcontextprotocol/clientCapabilities", .{ .object = .empty });
    return .{ .object = object };
}

/// The requests of one era, in order, with ids from 1. A notification has no id.
fn requests(ctx: Ctx, era: Era) ![]Value {
    var list: std.ArrayList(Value) = .empty;
    var id: i64 = 1;
    const Add = struct {
        fn f(
            c: Ctx,
            l: *std.ArrayList(Value),
            next: *i64,
            e: Era,
            method: []const u8,
            params: ?std.json.ObjectMap,
        ) !void {
            var message: std.json.ObjectMap = .empty;
            try message.put(c.arena, "jsonrpc", .{ .string = "2.0" });
            const notification = std.mem.startsWith(u8, method, "notifications/");
            if (!notification) {
                try message.put(c.arena, "id", .{ .integer = next.* });
                next.* += 1;
            }
            try message.put(c.arena, "method", .{ .string = method });
            var p = params orelse std.json.ObjectMap.empty;
            if (e == .modern) try p.put(c.arena, "_meta", try meta(c));
            if (params != null or e == .modern) try message.put(c.arena, "params", .{
                .object = p,
            });
            try l.append(c.arena, .{ .object = message });
        }
    }.f;
    switch (era) {
        .modern => try Add(ctx, &list, &id, era, "server/discover", null),
        .legacy => {
            var params: std.json.ObjectMap = .empty;
            try params.put(ctx.arena, "protocolVersion", .{ .string = legacy_version });
            try params.put(ctx.arena, "capabilities", .{ .object = .empty });
            try params.put(ctx.arena, "clientInfo", ctx.script.object.get("client").?);
            try Add(ctx, &list, &id, era, "initialize", params);
            try Add(ctx, &list, &id, era, "notifications/initialized", null);
        },
    }
    for (ctx.script.object.get("lists").?.array.items) |method| {
        try Add(ctx, &list, &id, era, method.string, null);
    }
    for (ctx.script.object.get("calls").?.array.items) |call| {
        var params: std.json.ObjectMap = .empty;
        try params.put(ctx.arena, "name", call.object.get("name").?);
        try params.put(ctx.arena, "arguments", call.object.get("arguments").?);
        try Add(ctx, &list, &id, era, "tools/call", params);
    }
    return list.items;
}

const Exchange = struct {
    era: Era,
    request: Value,
    /// The JSON-RPC response, or null for a notification.
    response: ?Value = null,
    /// Notifications the server sent before the response, in order.
    notifications: []const Value = &.{},
    /// Over HTTP: the status and the response's content type.
    status: ?u16 = null,
    content_type: ?[]const u8 = null,
};

fn write(ctx: Ctx, transport: []const u8, server: []const u8, exchanges: []const Exchange) !void {
    const path = try std.fs.path.join(ctx.arena, &.{
        ctx.root,
        "tests",
        "fixtures",
        "mcp",
        try ctx.arena.print("{s}-{s}.json", .{ server, transport }),
    });
    var out: Io.Writer.Allocating = .init(ctx.arena);
    try std.json.Stringify.value(.{ .transport = transport, .exchanges = exchanges }, .{
        .whitespace = .indent_1,
        .emit_null_optional_fields = false,
    }, &out.writer);
    try out.writer.writeByte('\n');
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = out.written() });
    std.debug.print("wrote {s}: {d} exchanges\n", .{ path, exchanges.len });
}

/// Records each era over stdio, on a fresh server process per era.
fn recordStdio(ctx: Ctx, server: []const u8, entry: []const u8, eras: []const Era) !void {
    var exchanges: std.ArrayList(Exchange) = .empty;
    for (eras) |era| {
        var child = try std.process.spawn(ctx.io, .{
            .argv = &.{ "node", entry, "stdio" },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        defer child.kill(ctx.io);
        var in_buffer: [4096]u8 = undefined;
        var stdin = child.stdin.?.writer(ctx.io, &in_buffer);
        var out_buffer: [1 << 16]u8 = undefined;
        var stdout = child.stdout.?.reader(ctx.io, &out_buffer);
        var refused = false;
        for (try requests(ctx, era)) |request| {
            // A server that refused discovery speaks no modern request.
            if (refused) break;
            try std.json.Stringify.value(request, .{}, &stdin.interface);
            try stdin.interface.writeByte('\n');
            try stdin.interface.flush();
            const id = request.object.get("id") orelse {
                try exchanges.append(ctx.arena, .{ .era = era, .request = request });
                continue;
            };
            var notifications: std.ArrayList(Value) = .empty;
            const response = while (true) {
                const line = try stdout.interface.takeDelimiterExclusive('\n');
                stdout.interface.toss(1);
                const copy = try ctx.arena.dupe(u8, line);
                const message = try std.json.parseFromSliceLeaky(Value, ctx.arena, copy, .{});
                const got = message.object.get("id") orelse Value{ .null = {} };
                if (got == .integer and got.integer == id.integer) break message;
                try notifications.append(ctx.arena, message);
            };
            const method = request.object.get("method").?.string;
            const discover = std.mem.eql(u8, method, "server/discover");
            const failed = response.object.get("error") != null;
            if (era == .modern and discover and failed) refused = true;
            try exchanges.append(ctx.arena, .{
                .era = era,
                .request = request,
                .response = response,
                .notifications = notifications.items,
            });
        }
        child.stdin.?.close(ctx.io);
        child.stdin = null;
    }
    try write(ctx, "stdio", server, exchanges.items);
}

/// Records each era over Streamable HTTP, on a fresh server per era.
fn recordHttp(ctx: Ctx, server: []const u8, entry: []const u8, eras: []const Era) !void {
    var exchanges: std.ArrayList(Exchange) = .empty;
    var client: std.http.Client = .{ .allocator = ctx.arena, .io = ctx.io };
    defer client.deinit();
    for (eras, 0..) |era, n| {
        const port = 39_200 + n;
        var env: std.process.Environ.Map = .init(ctx.arena);
        try env.put("PATH", ctx.path);
        try env.put("PORT", try ctx.arena.print("{d}", .{port}));
        var child = try std.process.spawn(ctx.io, .{
            .argv = &.{ "node", entry, "streamableHttp" },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .pipe,
        });
        defer child.kill(ctx.io);
        // The server writes a line that names its address to stderr once it listens.
        var out_buffer: [4096]u8 = undefined;
        var stdout = child.stderr.?.reader(ctx.io, &out_buffer);
        while (true) {
            const line = try stdout.interface.takeDelimiterExclusive('\n');
            stdout.interface.toss(1);
            if (std.mem.indexOf(u8, line, "listening") != null) break;
        }
        const url = try ctx.arena.print("http://127.0.0.1:{d}/mcp", .{port});
        var session: ?[]const u8 = null;
        var refused = false;
        for (try requests(ctx, era)) |request| {
            if (refused) break;
            const body = try std.json.Stringify.valueAlloc(ctx.arena, request, .{});
            const method = request.object.get("method").?.string;
            const headers = try headersFor(ctx, era, request, session);
            var request_http = try client.request(.POST, try std.Uri.parse(url), .{
                .headers = .{
                    .content_type = .{ .override = "application/json" },
                    .accept_encoding = .{ .override = "identity" },
                },
                .extra_headers = headers,
                .keep_alive = false,
            });
            defer request_http.deinit();
            request_http.transfer_encoding = .{ .content_length = body.len };
            try request_http.sendBodyComplete(body);
            var response = try request_http.receiveHead(&.{});
            const status: u16 = @backingInt(response.head.status);
            const head_type = response.head.content_type;
            const content_type = if (head_type) |t| try ctx.arena.dupe(u8, t) else null;
            var it = response.head.iterateHeaders();
            while (it.next()) |header| if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id")) {
                session = try ctx.arena.dupe(u8, header.value);
            };
            var transfer: [4096]u8 = undefined;
            const body_reader = response.reader(&transfer);
            const text = try body_reader.allocRemaining(ctx.arena, .limited(16 << 20));
            const messages = try parseBody(ctx, content_type, text);
            var notifications: std.ArrayList(Value) = .empty;
            var reply: ?Value = null;
            for (messages) |message| {
                if (message.object.get("id") != null) {
                    reply = message;
                } else {
                    try notifications.append(ctx.arena, message);
                }
            }
            const failed = reply == null or reply.?.object.get("error") != null;
            const discover = std.mem.eql(u8, method, "server/discover");
            if (era == .modern and discover and failed) refused = true;
            try exchanges.append(ctx.arena, .{
                .era = era,
                .request = request,
                .response = reply,
                .notifications = notifications.items,
                .status = status,
                .content_type = content_type,
            });
        }
    }
    try write(ctx, "http", server, exchanges.items);
}

/// The headers of one Streamable HTTP request: Accept and the version, and for a modern request
/// `Mcp-Method`, `Mcp-Name`, and `Mcp-Param-Region`, the one argument the reference server's
/// `get-header-params` marks with `x-mcp-header`. A legacy request names its session.
fn headersFor(ctx: Ctx, era: Era, request: Value, session: ?[]const u8) ![]const std.http.Header {
    var headers: std.ArrayList(std.http.Header) = .empty;
    const method = request.object.get("method").?.string;
    const version = if (era == .modern) modern_version else legacy_version;
    const accept = "application/json, text/event-stream";
    try headers.append(ctx.arena, .{ .name = "accept", .value = accept });
    try headers.append(ctx.arena, .{ .name = "mcp-protocol-version", .value = version });
    if (session) |s| try headers.append(ctx.arena, .{ .name = "mcp-session-id", .value = s });
    if (era == .legacy) return headers.items;
    try headers.append(ctx.arena, .{ .name = "mcp-method", .value = method });
    if (!std.mem.eql(u8, method, "tools/call")) return headers.items;
    const params = request.object.get("params").?.object;
    try headers.append(ctx.arena, .{ .name = "mcp-name", .value = params.get("name").?.string });
    if (params.get("arguments").?.object.get("region")) |region| {
        try headers.append(ctx.arena, .{ .name = "mcp-param-region", .value = region.string });
    }
    std.debug.assert(headers.items.len >= 4);
    return headers.items;
}

/// The JSON-RPC messages of an HTTP response body: one JSON object, or the `data` of each SSE
/// event.
fn parseBody(ctx: Ctx, content_type: ?[]const u8, text: []const u8) ![]Value {
    var messages: std.ArrayList(Value) = .empty;
    const trimmed = std.mem.trim(u8, text, " \r\n");
    if (trimmed.len == 0) return messages.items;
    if (content_type != null and std.mem.startsWith(u8, content_type.?, "text/event-stream")) {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const data = std.mem.trimEnd(u8, line, "\r");
            if (!std.mem.startsWith(u8, data, "data:")) continue;
            const json = std.mem.trimStart(u8, data["data:".len..], " ");
            if (json.len == 0) continue;
            const message = try std.json.parseFromSliceLeaky(Value, ctx.arena, json, .{});
            try messages.append(ctx.arena, message);
        }
        return messages.items;
    }
    const message = try std.json.parseFromSliceLeaky(Value, ctx.arena, trimmed, .{});
    try messages.append(ctx.arena, message);
    return messages.items;
}
