//! MCP servers for the native host: the processes and connections behind the MCP tools of a
//! session, and the calls they serve. `src/mcp/client.zig` renders and reads every message, and
//! this file moves the bytes, over a server's stdin and stdout or over Streamable HTTP.
//!
//! `connect` opens each server in the modern era and falls back to the 2025 era when the server
//! refuses `server/discover`. It then lists the server's tools, page by page. The session offers
//! each tool as a host tool named `mcp__<server>__<tool>`, with its server, so the engine frames
//! its results as the harness's oracle does. `call` answers with the envelope the engine reads,
//! `{"result":<CallToolResult>,"wall_us":N}`, the result's bytes as the server sent them. A
//! JSON-RPC error fails the call with zeptos's own text.
//!
//! A stdio server runs with the host's environment and the config's variables, and its stderr is
//! dropped, as Codex CLI drops it. A request the server sends, such as `roots/list`, gets
//! `-32601`, since zeptos offers the server no capability. A line that is no JSON-RPC message is
//! skipped, as the MCP SDKs skip it.
//!
//! Some 2025 servers end on any request before `initialize`, and others never answer one. A stdio
//! server that ends on `server/discover` is started again, and one silent for `probe_ms` keeps its
//! process. Both then open in the 2025 era (stdio transport, 2026-07-28, "Backward
//! Compatibility").
//!
//! The sessions of a client share its servers. A stdio server answers one call at a time, and an
//! HTTP server's calls run side by side. A write that fails or is cut inside a line ends that
//! server's connection. Each HTTP request takes a connection of its own: a server closes
//! an idle one without notice, and a call on it would fail with no way to know whether it ran.
//!
//! Bounds: a message holds at most `max_message_bytes`, a server lists at most `max_pages` pages
//! and `max_tools` tools, and a session opens at most `max_servers` servers. Each request has one
//! deadline from its start to its answer: `call_ms` for a tool call, and `open_ms` for a request
//! that opens a server. No line the server sends moves it. A later answer to a call past its
//! deadline is skipped by its id, so the server serves the next call.
//!
//! A 2025 server over HTTP may forget a session, and answers each request that names it with 404. The
//! first call that meets the answer opens a new session, and each such call is sent once more, since
//! the server refused it unread (2025-11-25, "Session Management").
//!
//! A server hears of a call that its caller gave up, so that it can stop the work. Over stdio and in
//! the 2025 era over HTTP the host sends `notifications/cancelled`. A server of the 2026-07-28 era
//! over HTTP takes the closed response as the cancel (Streamable HTTP, "Cancellation").
const std = @import("std");
const dialer = @import("dialer.zig");
const spawnPlain = @import("spawn.zig").plain;
const protocol = @import("mcp");
const within = @import("login.zig").within;

pub const max_message_bytes = 8 << 20;
pub const max_pages = 64;
pub const max_tools = 1024;
pub const max_servers = 32;
/// The default deadline of each request that opens a server: the 300 s of a model stream's stall
/// deadline.
pub const default_open_ms = 300_000;
/// The default deadline of a tool call. Codex CLI's `tool_timeout_sec` defaults to 60 s, and
/// Claude Code's `MCP_TOOL_TIMEOUT` is unbounded, so zeptos leaves time for a long tool.
pub const default_call_ms = 900_000;
/// The longest wait for a stdio server's answer to `server/discover`: the request timeout of the
/// MCP TypeScript SDK, which bounds its probe.
pub const probe_ms = 60_000;
/// How long a canceled call waits for a server to take the notice of it. A server that reads
/// nothing may leave no room in its pipe.
pub const notice_ms = 100;
/// The deadline of that notice over HTTP, which no call waits for.
const post_notice_ms = 2_000;
/// How long a stdio server has to exit before it is killed.
const stop_ms = 2_000;

/// How to reach one server: a command to start, or a URL to POST to.
pub const Server = struct {
    /// The name the model's tool names carry: `[A-Za-z0-9_-]`, at most 64 bytes.
    name: []const u8,
    /// The program and its arguments for a stdio server.
    command: ?[]const u8 = null,
    args: []const []const u8 = &.{},
    /// Variables the stdio server gets besides the host's.
    env: []const Var = &.{},
    /// The endpoint of a Streamable HTTP server.
    url: ?[]const u8 = null,
    /// Headers each HTTP request sends besides the protocol's, such as `authorization`.
    headers: []const protocol.Header = &.{},

    pub const Var = struct { name: []const u8, value: []const u8 };
};

pub const Error = error{
    OutOfMemory,
    InvalidServer,
    ConnectFailed,
    ServerRefused,
    InvalidMessage,
    TooManyTools,
    ToolNameCollision,
    /// A request passed its deadline.
    TimedOut,
};

/// The error as a failed call names it, in the TypeScript package's `Mcp.ConnectError.Reason`.
fn reason(err: Error) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out-of-memory",
        error.InvalidServer => "invalid-server",
        error.ConnectFailed => "connect-failed",
        error.ServerRefused => "server-refused",
        error.InvalidMessage => "invalid-message",
        error.TooManyTools => "too-many-tools",
        error.ToolNameCollision => "tool-name-collision",
        error.TimedOut => "timed-out",
    };
}

/// An MCP tool as the session offers it.
pub const Tool = struct {
    /// The model's name, `mcp__<server>__<tool>`.
    name: []const u8,
    server: []const u8,
    description: []const u8,
    input_schema: []const u8,
};

/// The answer to one call: the envelope, or a failure's text.
pub const Answer = struct { text: []const u8, failed: bool };

/// The servers of one session. Every slice lives until `deinit`.
pub const Mcp = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    connections: []Connection,
    tools: []Tool,
    http: ?*std.http.Client = null,
    /// The notices of canceled calls on their way to HTTP servers.
    notices: std.Io.Group = .init,
    open_ms: u64,
    call_ms: u64,

    pub const Options = struct {
        /// The host's environment, which a stdio server inherits.
        environ: ?*const std.process.Environ.Map = null,
        /// The deadline of each request that opens a server, in milliseconds.
        open_ms: u64 = default_open_ms,
        /// The deadline of a tool call, in milliseconds, with its wait for the calls before it.
        call_ms: u64 = default_call_ms,
    };

    /// Starts or reaches each server, opens it, and lists its tools.
    pub fn connect(
        gpa: std.mem.Allocator,
        io: std.Io,
        servers: []const Server,
        options: Options,
    ) Error!*Mcp {
        if (servers.len > max_servers) return error.InvalidServer;
        const self = try gpa.create(Mcp);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .connections = &.{},
            .tools = &.{},
            .open_ms = options.open_ms,
            .call_ms = options.call_ms,
        };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        const connections = try a.alloc(Connection, servers.len);
        self.connections = connections[0..0];
        errdefer self.close();
        for (servers, connections) |server, *c| {
            if (!protocol.validServer(server.name)) return error.InvalidServer;
            for (self.connections) |earlier| if (std.mem.eql(
                u8,
                earlier.name,
                server.name,
            )) return error.InvalidServer;
            c.* = try Connection.open(self, server, options.environ);
            self.connections = connections[0 .. self.connections.len + 1];
        }
        self.tools = try self.listTools();
        std.debug.assert(self.connections.len == servers.len);
        return self;
    }

    pub fn deinit(self: *Mcp) void {
        const gpa = self.gpa;
        self.close();
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn close(self: *Mcp) void {
        for (self.connections) |*c| c.close(self.io);
        self.notices.await(self.io) catch self.io.recancel();
        if (self.http) |h| {
            h.deinit();
            self.gpa.destroy(h);
            self.http = null;
        }
    }

    /// The servers' tools in server order, each server's in its listed order.
    fn listTools(self: *Mcp) Error![]Tool {
        const a = self.arena.allocator();
        var tools: std.ArrayList(Tool) = .empty;
        for (self.connections) |*c| for (c.tools) |tool| {
            if (tools.items.len == max_tools) return error.TooManyTools;
            var name: std.ArrayList(u8) = .empty;
            try protocol.appendToolName(a, &name, c.name, tool.name);
            for (tools.items) |earlier| if (std.mem.eql(
                u8,
                earlier.name,
                name.items,
            )) return error.ToolNameCollision;
            try tools.append(
                a,
                .{
                    .name = name.items,
                    .server = c.name,
                    .description = tool.description,
                    .input_schema = tool.input_schema,
                },
            );
        };
        std.debug.assert(tools.items.len <= max_tools);
        return tools.items;
    }

    /// The server's instructions, or empty.
    pub fn instructions(self: *const Mcp, server: []const u8) []const u8 {
        for (self.connections) |c| if (std.mem.eql(u8, c.name, server)) return c.instructions;
        return "";
    }

    /// Whether `name` is one of the session's MCP tools.
    pub fn has(self: *const Mcp, name: []const u8) bool {
        for (self.tools) |tool| if (std.mem.eql(u8, tool.name, name)) return true;
        return false;
    }

    /// Calls the tool the model names `name` with `arguments`, a JSON object, and answers with
    /// the envelope or a failure's text in `arena`.
    pub fn call(
        self: *Mcp,
        arena: std.mem.Allocator,
        name: []const u8,
        arguments: []const u8,
    ) error{OutOfMemory}!Answer {
        const begin = std.Io.Timestamp.now(self.io, .awake);
        const answer = try self.result(arena, name, arguments);
        if (answer.failed) return answer;
        const wall_ns = begin.durationTo(std.Io.Timestamp.now(self.io, .awake)).toNanoseconds();
        const wall_us: u64 = @intCast(@max(@divTrunc(wall_ns, 1000), 0));
        const text = try arena.print(
            "{{\"result\":{s},\"wall_us\":{d}}}",
            .{ answer.text, wall_us },
        );
        std.debug.assert(text.len > answer.text.len);
        return .{ .text = text, .failed = false };
    }

    /// Calls the tool as `call` does, and answers with the server's `CallToolResult` as it sent
    /// it, for a host that wraps the envelope itself, such as the Zig SDK's session.
    pub fn result(
        self: *Mcp,
        arena: std.mem.Allocator,
        name: []const u8,
        arguments: []const u8,
    ) error{OutOfMemory}!Answer {
        const found = self.find(
            name,
        ) orelse return .{
            .text = try arena.print("No MCP tool named {s} is available.", .{name}),
            .failed = true,
        };
        const params: protocol.Params = .{
            .call = .{ .name = found.tool.name, .arguments = arguments },
        };
        const message = found.connection.request(
            self,
            arena,
            "tools/call",
            params,
            found.tool.params orelse &.{},
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TimedOut => .{
                .text = try arena.print(
                    "The tool call passed its deadline of {d} s. Its outcome is unknown.",
                    .{self.call_ms / 1000},
                ),
                .failed = true,
            },
            else => .{
                .text = try arena.print(
                    "The MCP server {s} failed: {s}.",
                    .{ found.connection.name, reason(err) },
                ),
                .failed = true,
            },
        };
        if (message.@"error") |e| return .{
            .text = try arena.print("MCP error {d}: {s}", .{ e.code, e.message }),
            .failed = true,
        };
        const text = message.result orelse return .{
            .text = try arena.print("The MCP server {s} sent no result.", .{found.connection.name}),
            .failed = true,
        };
        std.debug.assert(text.len > 0);
        return .{ .text = text, .failed = false };
    }

    const Found = struct { connection: *Connection, tool: protocol.Tool };

    fn find(self: *Mcp, name: []const u8) ?Found {
        // The servers' tools are one list, which the engine's tool limits bound far below 2^32.
        std.debug.assert(self.tools.len <= std.math.maxInt(u32));
        var at: u32 = 0;
        for (self.connections) |*c| for (c.tools) |tool| {
            defer at += 1;
            if (std.mem.eql(u8, self.tools[at].name, name)) return .{
                .connection = c,
                .tool = tool,
            };
        };
        return null;
    }

    fn httpClient(self: *Mcp) error{OutOfMemory}!*std.http.Client {
        if (self.http) |h| return h;
        const h = try self.gpa.create(std.http.Client);
        h.* = .{ .allocator = self.gpa, .io = dialer.over(self.io) };
        self.http = h;
        return h;
    }
};

/// One open server.
const Connection = struct {
    name: []const u8,
    era: protocol.Era = .modern,
    instructions: []const u8 = "",
    tools: []const protocol.Tool = &.{},
    /// Guards `next_id`, and an HTTP server's `session`.
    mutex: std.Io.Mutex = .init,
    next_id: u32 = 1,
    transport: union(enum) { stdio: Stdio, http: Http },

    const Stdio = struct {
        child: std.process.Child,
        buffer: []u8,
        reader: std.Io.File.Reader,
        /// Held from a request's write to its answer, since one reader reads every answer.
        exchange: std.Io.Mutex = .init,
        /// A write ended inside a line, so the server would read the next request as its rest.
        broken: bool = false,

        /// Writes `line`. A cancel or an error before its first byte leaves the server usable.
        fn send(
            s: *Stdio,
            io: std.Io,
            stdin: std.Io.File,
            line: []const u8,
        ) std.Io.File.Writer.Error!void {
            std.debug.assert(!s.broken);
            var rest = line;
            errdefer s.broken = rest.len < line.len;
            while (rest.len > 0) rest = rest[try stdin.writeStreaming(io, "", &.{rest}, 1)..];
        }

        /// Closes the server's stdin, which asks it to exit, and signals it. A server still there
        /// after `stop_ms` is killed.
        fn stop(s: *Stdio, io: std.Io) void {
            const pid = s.child.id orelse return;
            if (s.child.stdin) |stdin| stdin.close(io);
            s.child.stdin = null;
            std.posix.kill(pid, .TERM) catch {};
            if (within(io, stop_ms, std.process.Child.wait, .{ &s.child, io })) |_| return;
            std.posix.kill(pid, .KILL) catch {};
            // The wait forgot the process, which still has to be reaped.
            var killed: std.process.Child = .{
                .id = pid,
                .thread_handle = {},
                .stdin = null,
                .stdout = null,
                .stderr = null,
                .request_resource_usage_statistics = false,
            };
            killed.kill(io);
            std.debug.assert(s.child.id == null);
        }
    };
    const Http = struct {
        url: []const u8,
        headers: []const protocol.Header,
        session: ?[]const u8 = null,
        /// Held while a call replaces a session the server forgot.
        renewal: std.Io.Mutex = .init,
    };

    fn open(mcp: *Mcp, server: Server, environ: ?*const std.process.Environ.Map) Error!Connection {
        const a = mcp.arena.allocator();
        var c: Connection = .{ .name = try a.dupe(u8, server.name), .transport = undefined };
        if (server.command) |command| {
            if (server.url != null) return error.InvalidServer;
            c.transport = .{ .stdio = try spawn(mcp, command, server, environ) };
        } else if (server.url) |url| {
            c.transport = .{
                .http = .{
                    .url = try a.dupe(u8, url),
                    .headers = try dupeHeaders(a, server.headers),
                },
            };
        } else return error.InvalidServer;
        errdefer c.close(mcp.io);
        try c.handshake(mcp, server, environ);
        c.tools = try c.list(mcp);
        std.debug.assert(c.next_id > 1);
        return c;
    }

    fn spawn(
        mcp: *Mcp,
        command: []const u8,
        server: Server,
        environ: ?*const std.process.Environ.Map,
    ) Error!Stdio {
        const a = mcp.arena.allocator();
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, command);
        try argv.appendSlice(a, server.args);
        var env: std.process.Environ.Map = .init(a);
        if (environ) |e| {
            var it = e.iterator();
            while (it.next()) |entry| try env.put(entry.key_ptr.*, entry.value_ptr.*);
        }
        for (server.env) |v| try env.put(v.name, v.value);
        const child = spawnPlain(
            mcp.io,
            .{
                .argv = argv.items,
                .environ_map = &env,
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
            },
        ) catch return error.ConnectFailed;
        const buffer = try a.alloc(u8, max_message_bytes);
        return .{
            .child = child,
            .buffer = buffer,
            .reader = child.stdout.?.readerStreaming(mcp.io, buffer),
        };
    }

    fn close(c: *Connection, io: std.Io) void {
        switch (c.transport) {
            .stdio => |*s| s.stop(io),
            .http => {},
        }
    }

    /// Opens the modern era, or the 2025 era when the server refuses discovery, ends on it, or
    /// does not answer it.
    fn handshake(
        c: *Connection,
        mcp: *Mcp,
        server: Server,
        environ: ?*const std.process.Environ.Map,
    ) Error!void {
        const a = mcp.arena.allocator();
        const discovered = c.request(
            mcp,
            a,
            "server/discover",
            .none,
            &.{},
        ) catch |err| switch (err) {
            error.ServerRefused => null,
            error.ConnectFailed => refused: {
                if (c.transport != .stdio) return err;
                c.close(mcp.io);
                // `close` left nothing to close should the second start fail.
                c.transport = .{ .stdio = try spawn(mcp, server.command.?, server, environ) };
                break :refused null;
            },
            error.TimedOut => if (c.transport == .stdio) null else return err,
            else => return err,
        };
        if (discovered) |m| if (m.result) |result| {
            c.instructions = try protocol.readInstructions(a, result);
            return;
        };
        c.era = .legacy;
        const opened = try c.request(mcp, a, "initialize", .initialize, &.{});
        const result = opened.result orelse return error.ServerRefused;
        c.instructions = try protocol.readInstructions(a, result);
        try c.notify(mcp, a, "notifications/initialized");
        std.debug.assert(c.era == .legacy);
    }

    fn list(c: *Connection, mcp: *Mcp) Error![]const protocol.Tool {
        const a = mcp.arena.allocator();
        var tools: std.ArrayList(protocol.Tool) = .empty;
        var cursor: ?[]const u8 = null;
        for (0..max_pages) |_| {
            const params: protocol.Params = if (cursor) |cur| .{ .cursor = cur } else .none;
            const message = try c.request(mcp, a, "tools/list", params, &.{});
            const page = try protocol.readTools(
                a,
                message.result orelse return error.ServerRefused,
            );
            if (tools.items.len + page.tools.len > max_tools) return error.TooManyTools;
            // A modern HTTP client must drop a tool whose header it may not send.
            const mirrors = c.transport == .http and c.era == .modern;
            for (page.tools) |tool| if (!mirrors or tool.params != null) try tools.append(a, tool);
            cursor = page.next orelse return tools.items;
        }
        return error.TooManyTools;
    }

    fn takeId(c: *Connection, io: std.Io) u32 {
        c.mutex.lockUncancelable(io);
        defer c.mutex.unlock(io);
        defer c.next_id += 1;
        std.debug.assert(c.next_id > 0);
        return c.next_id;
    }

    /// Sends a request and reads its response. A refusal of discovery is `ServerRefused`.
    fn request(
        c: *Connection,
        mcp: *Mcp,
        arena: std.mem.Allocator,
        method: []const u8,
        params: protocol.Params,
        header_params: []const protocol.Tool.HeaderParam,
    ) Error!protocol.Message {
        const id = c.takeId(mcp.io);
        var body: std.Io.Writer.Allocating = .init(arena);
        protocol.writeMessage(
            &body.writer,
            c.era,
            .{ .version = "0.0.0" },
            id,
            method,
            params,
        ) catch return error.OutOfMemory;
        const probes = c.transport == .stdio and std.mem.eql(u8, method, "server/discover");
        const deadline_ms = if (params == .call)
            mcp.call_ms
        else if (probes)
            @min(probe_ms, mcp.open_ms)
        else
            mcp.open_ms;
        // One deadline bounds the request, since a server may send useless lines without end.
        const message = try (within(
            mcp.io,
            deadline_ms,
            exchange,
            .{ c, mcp, arena, &body, method, params, header_params, id },
        ) orelse return error.TimedOut);
        if (std.mem.eql(
            u8,
            method,
            "server/discover",
        ) and message.result == null) return error.ServerRefused;
        if (message.id) |got| std.debug.assert(got == id);
        return message;
    }

    /// Sends request `id` in `body` and reads its response, for as long as the caller waits.
    fn exchange(
        c: *Connection,
        mcp: *Mcp,
        arena: std.mem.Allocator,
        body: *std.Io.Writer.Allocating,
        method: []const u8,
        params: protocol.Params,
        header_params: []const protocol.Tool.HeaderParam,
        id: u32,
    ) Error!protocol.Message {
        std.debug.assert(body.written().len > 0);
        return switch (c.transport) {
            .stdio => c.stdioExchange(mcp, arena, body, id, params == .call),
            .http => c.httpExchange(
                mcp,
                arena,
                body.written(),
                method,
                params,
                header_params,
                id,
            ),
        };
    }

    fn notify(c: *Connection, mcp: *Mcp, arena: std.mem.Allocator, method: []const u8) Error!void {
        var body: std.Io.Writer.Allocating = .init(arena);
        protocol.writeMessage(
            &body.writer,
            c.era,
            .{ .version = "0.0.0" },
            null,
            method,
            .none,
        ) catch return error.OutOfMemory;
        const sent = switch (c.transport) {
            .stdio => within(mcp.io, mcp.open_ms, writeLine, .{ c, mcp, &body }),
            .http => within(
                mcp.io,
                mcp.open_ms,
                postNotice,
                .{ c, mcp, arena, body.written(), method, c.currentSession(mcp.io) },
            ),
        };
        try (sent orelse return error.TimedOut);
    }

    /// Tells the server that the caller of request `id` gave it up. A notice that does not go out in
    /// time is dropped, since the call it names has ended.
    fn withdraw(c: *Connection, mcp: *Mcp, arena: std.mem.Allocator, id: u32) void {
        std.debug.assert(id > 0);
        var body: std.Io.Writer.Allocating = .init(arena);
        c.writeWithdrawal(&body.writer, id) catch return;
        _ = within(mcp.io, notice_ms, writeLine, .{ c, mcp, &body });
    }

    fn writeWithdrawal(c: *const Connection, w: *std.Io.Writer, id: u32) std.Io.Writer.Error!void {
        const params: protocol.Params = .{ .cancelled = id };
        try protocol.writeMessage(w, c.era, .{ .version = "0.0.0" }, null, withdrawn, params);
    }

    /// Posts the notice of a given up request, beside the calls that go on.
    fn postWithdrawal(c: *Connection, mcp: *Mcp, session: ?[]const u8, id: u32) void {
        std.debug.assert(c.era == .legacy);
        var arena: std.heap.ArenaAllocator = .init(mcp.gpa);
        defer arena.deinit();
        var body: std.Io.Writer.Allocating = .init(arena.allocator());
        c.writeWithdrawal(&body.writer, id) catch return;
        const text = body.written();
        const args = .{ c, mcp, arena.allocator(), text, withdrawn, session };
        _ = within(mcp.io, post_notice_ms, postNotice, args);
    }

    const withdrawn = "notifications/cancelled";

    fn postNotice(
        c: *Connection,
        mcp: *Mcp,
        arena: std.mem.Allocator,
        body: []const u8,
        method: []const u8,
        session: ?[]const u8,
    ) Error!void {
        const answer = try c.post(mcp, arena, .{
            .body = body,
            .method = method,
            .session = session,
        });
        std.debug.assert(answer.status > 0);
    }

    /// Ends `body` with a line break and writes it.
    fn writeLine(c: *Connection, mcp: *Mcp, body: *std.Io.Writer.Allocating) Error!void {
        const s = &c.transport.stdio;
        if (s.broken) return error.ConnectFailed;
        body.writer.writeByte('\n') catch return error.OutOfMemory;
        const line = body.written();
        std.debug.assert(std.mem.countScalar(u8, line, '\n') == 1);
        const stdin = s.child.stdin orelse return error.ConnectFailed;
        // A server that reads nothing lets its pipe fill, so a write waits as a read does.
        s.send(mcp.io, stdin, line) catch return error.ConnectFailed;
        std.debug.assert(!s.broken);
    }

    /// Writes one line and reads lines until the response with `id`. A server's own request gets
    /// `-32601`, and any other line is skipped. The server hears of a call that ends without one.
    fn stdioExchange(
        c: *Connection,
        mcp: *Mcp,
        arena: std.mem.Allocator,
        body: *std.Io.Writer.Allocating,
        id: u32,
        calls: bool,
    ) Error!protocol.Message {
        const s = &c.transport.stdio;
        s.exchange.lock(mcp.io) catch return error.TimedOut;
        defer s.exchange.unlock(mcp.io);
        try c.writeLine(mcp, body);
        errdefer if (calls) c.withdraw(mcp, arena, id);
        // A skipped line leaves nothing behind.
        var scratch: std.heap.ArenaAllocator = .init(mcp.gpa);
        defer scratch.deinit();
        while (true) {
            _ = scratch.reset(.retain_capacity);
            const taken = s.reader.interface.takeDelimiter('\n') catch |err| return switch (err) {
                error.StreamTooLong => error.InvalidMessage,
                error.ReadFailed => error.ConnectFailed,
            };
            const got = taken orelse return error.ConnectFailed;
            const line = std.mem.trimEnd(u8, got, "\r");
            const message = protocol.readMessage(scratch.allocator(), line) catch |err| switch (err) {
                error.InvalidMessage => continue,
                error.OutOfMemory => return error.OutOfMemory,
            };
            const from = message.id orelse continue;
            if (message.method != null) {
                // A cancel may stop the refusal, and the server may wait for it. The line stays unread,
                // so that the next call refuses it.
                errdefer s.reader.interface.seek = got.ptr - s.reader.interface.buffer.ptr;
                var refusal: std.Io.Writer.Allocating = .init(scratch.allocator());
                refusal.writer.print(
                    "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32601,\"message\":" ++
                        "\"Method not found\"}}}}",
                    .{from},
                ) catch return error.OutOfMemory;
                try c.writeLine(mcp, &refusal);
                continue;
            }
            if (from == id) return protocol.readMessage(arena, try arena.dupe(u8, line));
        }
    }

    fn httpExchange(
        c: *Connection,
        mcp: *Mcp,
        arena: std.mem.Allocator,
        body: []const u8,
        method: []const u8,
        params: protocol.Params,
        header_params: []const protocol.Tool.HeaderParam,
        id: u32,
    ) Error!protocol.Message {
        const call: ?protocol.HeaderOptions.Call = switch (params) {
            .call => |p| .{ .name = p.name, .arguments = p.arguments, .params = header_params },
            else => null,
        };
        const post_options: PostOptions = .{
            .body = body,
            .method = method,
            .session = c.currentSession(mcp.io),
            .call = call,
            .call_id = if (call == null) null else id,
        };
        var answer = try c.post(mcp, arena, post_options);
        if (answer.status == 404 and c.era == .legacy) if (post_options.session) |forgotten| {
            var again = post_options;
            again.session = try c.renew(mcp, arena, forgotten);
            answer = try c.post(mcp, arena, again);
        };
        // `initialize` names the session. A late answer of a forgotten one would bring its name back.
        if (post_options.session == null) if (answer.session) |named| try c.keepSession(mcp, named);
        if (try messageOf(arena, answer, id)) |message| return message;
        // A refusal without a JSON-RPC body, such as the legacy server's HTTP 400 to discovery.
        if (answer.status >= 400) return error.ServerRefused;
        return error.InvalidMessage;
    }

    /// The message in the body of `answer` that answers request `id`.
    fn messageOf(arena: std.mem.Allocator, answer: Posted, id: u32) Error!?protocol.Message {
        for (try protocol.bodyMessages(arena, answer.content_type, answer.body)) |bytes| {
            const message = protocol.readMessage(arena, bytes) catch continue;
            if (message.id != null and message.id.? == id) return message;
        }
        return null;
    }

    /// The session of the 2025 era that a request names.
    fn currentSession(c: *Connection, io: std.Io) ?[]const u8 {
        std.debug.assert(c.transport == .http);
        c.mutex.lockUncancelable(io);
        defer c.mutex.unlock(io);
        return c.transport.http.session;
    }

    fn keepSession(c: *Connection, mcp: *Mcp, named: []const u8) error{OutOfMemory}!void {
        const h = &c.transport.http;
        c.mutex.lockUncancelable(mcp.io);
        defer c.mutex.unlock(mcp.io);
        h.session = try mcp.arena.allocator().dupe(u8, named);
    }

    /// Opens a session in place of `forgotten`, and returns its name. A call that waited for another
    /// one's renewal takes that session. The old name stays until the new session is open.
    fn renew(
        c: *Connection,
        mcp: *Mcp,
        arena: std.mem.Allocator,
        forgotten: []const u8,
    ) Error![]const u8 {
        const h = &c.transport.http;
        h.renewal.lock(mcp.io) catch return error.TimedOut;
        defer h.renewal.unlock(mcp.io);
        const current = c.currentSession(mcp.io).?;
        if (!std.mem.eql(u8, current, forgotten)) return current;
        const id = c.takeId(mcp.io);
        const info: protocol.Info = .{ .version = "0.0.0" };
        var body: std.Io.Writer.Allocating = .init(arena);
        protocol.writeMessage(&body.writer, .legacy, info, id, "initialize", .initialize) catch
            return error.OutOfMemory;
        const opened = try c.post(mcp, arena, .{ .body = body.written(), .method = "initialize" });
        const answer = try messageOf(arena, opened, id) orelse return error.ServerRefused;
        if (answer.result == null) return error.ServerRefused;
        const session = opened.session orelse return error.ServerRefused;
        body.clearRetainingCapacity();
        const method = "notifications/initialized";
        protocol.writeMessage(&body.writer, .legacy, info, null, method, .none) catch
            return error.OutOfMemory;
        try c.postNotice(mcp, arena, body.written(), method, session);
        try c.keepSession(mcp, session);
        // The kept copy outlives this call, as the notice of a call given up may.
        return c.currentSession(mcp.io).?;
    }

    const PostOptions = struct {
        body: []const u8,
        method: []const u8,
        /// The session of the 2025 era, or null for none.
        session: ?[]const u8 = null,
        call: ?protocol.HeaderOptions.Call = null,
        /// The id of a call, which a 2025 server hears of when the call is given up.
        call_id: ?u32 = null,
    };

    const Posted = struct {
        status: u16,
        content_type: ?[]const u8,
        body: []const u8,
        /// The session the answer names.
        session: ?[]const u8,
    };

    /// Sends one POST and reads its response to the end. A failure after the request went out leaves
    /// a server of the 2025 era at work on a call, so it hears that the call is over.
    fn post(
        c: *Connection,
        mcp: *Mcp,
        arena: std.mem.Allocator,
        options: PostOptions,
    ) Error!Posted {
        const h = &c.transport.http;
        var extra: std.ArrayList(std.http.Header) = .empty;
        for (try protocol.headers(arena, .{
            .era = c.era,
            .method = options.method,
            .session = options.session,
            .call = options.call,
        })) |header| try extra.append(arena, .{ .name = header.name, .value = header.value });
        for (h.headers) |header| try extra.append(
            arena,
            .{ .name = header.name, .value = header.value },
        );
        const client = try mcp.httpClient();
        const uri = std.Uri.parse(h.url) catch return error.InvalidServer;
        var req = sendRequest(client, uri, extra.items, options.body) catch return error.ConnectFailed;
        defer req.deinit();
        errdefer if (options.call_id) |id| if (c.era == .legacy) {
            const args = .{ c, mcp, options.session, id };
            mcp.notices.concurrent(mcp.io, postWithdrawal, args) catch {};
        };
        var response = req.receiveHead(&.{}) catch return error.ConnectFailed;
        const status: u16 = @intCast(@backingInt(response.head.status));
        const content_type = if (response.head.content_type) |t| try arena.dupe(u8, t) else null;
        var session: ?[]const u8 = null;
        var it = response.head.iterateHeaders();
        while (it.next()) |header| if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id")) {
            session = try arena.dupe(u8, header.value);
        };
        var transfer: [4096]u8 = undefined;
        const reader = response.reader(&transfer);
        const text = reader.allocRemaining(arena, .limited(max_message_bytes)) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StreamTooLong => error.InvalidMessage,
            error.ReadFailed => error.ConnectFailed,
        };
        return .{
            .status = status,
            .content_type = content_type,
            .body = text,
            .session = session,
        };
    }
};

/// Connects to a server and sends a POST with `body`.
fn sendRequest(
    client: *std.http.Client,
    uri: std.Uri,
    extra: []const std.http.Header,
    body: []const u8,
) !std.http.Client.Request {
    std.debug.assert(body.len > 0);
    var req = try client.request(.POST, uri, .{
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = extra,
        .keep_alive = false,
        .redirect_behavior = .unhandled,
    });
    errdefer dialer.abandon(&req);
    req.transfer_encoding = .{ .content_length = body.len };
    // `sendBodyComplete` would use `body` as its buffer and overwrite it, and a call whose session the
    // server forgot sends it once more.
    var buffer: [64]u8 = undefined;
    var writer = try req.sendBodyUnflushed(&buffer);
    try writer.writer.writeAll(body);
    try writer.end();
    try req.connection.?.flush();
    return req;
}

/// Copies a config's headers.
fn dupeHeaders(
    a: std.mem.Allocator,
    headers: []const protocol.Header,
) error{ OutOfMemory, InvalidServer }![]const protocol.Header {
    const out = try a.alloc(protocol.Header, headers.len);
    for (out, headers) |*o, h| {
        // A line break in a header would start another.
        if (!protocol.isToken(h.name)) return error.InvalidServer;
        if (std.mem.indexOfAny(u8, h.value, "\r\n\x00") != null) return error.InvalidServer;
        o.* = .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) };
    }
    return out;
}

/// Reads a config in Claude Code's `--mcp-config` shape, `{"mcpServers": {name: server}}`,
/// where a server is `{"command", "args", "env"}` for stdio, or `{"type": "http", "url",
/// "headers"}`. The servers keep the config's order. Every slice lives in `arena`.
pub fn parseConfig(
    arena: std.mem.Allocator,
    bytes: []const u8,
) error{ OutOfMemory, InvalidServer }![]const Server {
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        bytes,
        .{ .parse_numbers = false },
    ) catch return error.InvalidServer;
    if (root != .object) return error.InvalidServer;
    const map = root.object.get("mcpServers") orelse return error.InvalidServer;
    if (map != .object) return error.InvalidServer;
    var servers: std.ArrayList(Server) = .empty;
    for (map.object.keys(), map.object.values()) |name, entry| {
        if (entry != .object) return error.InvalidServer;
        var server: Server = .{ .name = name };
        const kind = stringField(entry, "type") orelse "stdio";
        if (std.mem.eql(u8, kind, "stdio")) {
            server.command = stringField(entry, "command") orelse return error.InvalidServer;
            if (entry.object.get("args")) |args| {
                if (args != .array) return error.InvalidServer;
                const list = try arena.alloc([]const u8, args.array.items.len);
                for (list, args.array.items) |*arg, item| arg.* =
                    if (item == .string) item.string else return error.InvalidServer;
                server.args = list;
            }
            server.env = try pairs(Server.Var, arena, entry.object.get("env"));
        } else if (std.mem.eql(u8, kind, "http")) {
            server.url = stringField(entry, "url") orelse return error.InvalidServer;
            server.headers = try pairs(protocol.Header, arena, entry.object.get("headers"));
        } else return error.InvalidServer;
        try servers.append(arena, server);
    }
    std.debug.assert(servers.items.len == map.object.count());
    return servers.items;
}

fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    const field = value.object.get(name) orelse return null;
    return if (field == .string) field.string else null;
}

/// The members of a JSON object of strings as name and value pairs.
fn pairs(
    comptime T: type,
    arena: std.mem.Allocator,
    value: ?std.json.Value,
) error{ OutOfMemory, InvalidServer }![]const T {
    const object = value orelse return &.{};
    if (object != .object) return error.InvalidServer;
    const list = try arena.alloc(T, object.object.count());
    for (list, object.object.keys(), object.object.values()) |*pair, name, v| {
        if (v != .string) return error.InvalidServer;
        pair.* = .{ .name = name, .value = v.string };
    }
    return list;
}

/// Writes the members a session's `settings` command takes for these servers:
/// `,"servers":[…],"tools":[…]`, each tool with its server.
pub fn writeSettings(mcp: *const Mcp, w: *std.Io.Writer) std.Io.Writer.Error!void {
    std.debug.assert(mcp.connections.len > 0);
    var json: std.json.Stringify = .{ .writer = w };
    try w.writeAll(",\"servers\":");
    try json.beginArray();
    for (mcp.connections) |c| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(c.name);
        try json.objectField("instructions");
        try json.write(c.instructions);
        try json.endObject();
    }
    try json.endArray();
    try w.writeAll(",\"tools\":");
    json = .{ .writer = w };
    try json.beginArray();
    for (mcp.tools) |tool| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(tool.name);
        try json.objectField("description");
        try json.write(tool.description);
        try json.objectField("input_schema");
        try json.beginWriteRaw();
        try json.writer.writeAll(tool.input_schema);
        json.endWriteRaw();
        try json.objectField("server");
        try json.write(tool.server);
        try json.endObject();
    }
    try json.endArray();
}
