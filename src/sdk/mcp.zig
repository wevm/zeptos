//! MCP servers for the Zig SDK: `Mcp.connect` starts or reaches each server, opens it, and lists
//! its tools, and `plugin` offers them to a client's sessions as the TypeScript package's `mcp()`
//! plugin does. Each tool is named `mcp__<server>__<tool>` and names its server, so the harness
//! frames each call's result as Claude Code or Codex CLI frames it.
//!
//! The native host's `host.mcp` speaks the protocol, over a server's stdin and stdout or over
//! Streamable HTTP. A difference the language forces: TypeScript's plugin connects when a session
//! opens, through its asynchronous `config`, and a Zig plugin is plain data, so a program connects
//! first and passes the plugin to `Client.init`. The servers live until `deinit`, and every
//! session of the client shares them.
const std = @import("std");
const host = @import("host");
const plugin_mod = @import("plugin.zig");

/// How to reach one server: a command for stdio, or a URL for Streamable HTTP.
pub const Server = host.mcp.Server;

pub const Options = struct {
    /// The servers, each with a name unique among them, made of `[A-Za-z0-9_-]`.
    servers: []const Server,
    /// The environment a stdio server inherits besides its own `env`, or none.
    environ: ?*const std.process.Environ.Map = null,
    /// How long one call of a server's tool may take, in milliseconds, before it fails. TypeScript
    /// bounds every host tool with the client's `deadlines.toolMs`.
    tool_ms: u32 = host.mcp.default_call_ms,
};

pub const Mcp = struct {
    inner: *host.mcp.Mcp,
    tools: []plugin_mod.Tool,
    servers: []plugin_mod.McpServer,

    pub const ConnectError = host.mcp.Error;

    /// Opens every server and lists its tools. A server that cannot start, refuses both eras, or
    /// lists an unreadable tool fails the whole call.
    pub fn connect(gpa: std.mem.Allocator, io: std.Io, options: Options) ConnectError!Mcp {
        const inner = try host.mcp.Mcp.connect(
            gpa,
            io,
            options.servers,
            .{ .environ = options.environ, .call_ms = options.tool_ms },
        );
        errdefer inner.deinit();
        const a = inner.arena.allocator();
        const tools = try a.alloc(plugin_mod.Tool, inner.tools.len);
        for (tools, inner.tools) |*t, tool| t.* = .{
            .name = tool.name,
            .description = tool.description,
            .input_schema = tool.input_schema,
            .server = tool.server,
        };
        const servers = try a.alloc(plugin_mod.McpServer, inner.connections.len);
        for (servers, inner.connections) |*s, c| s.* = .{
            .name = c.name,
            .instructions = c.instructions,
        };
        std.debug.assert(tools.len == inner.tools.len);
        return .{ .inner = inner, .tools = tools, .servers = servers };
    }

    /// Stops every stdio server. The plugin must not be used after.
    pub fn deinit(self: *Mcp) void {
        self.inner.deinit();
        self.* = undefined;
    }

    /// The plugin that offers the servers' tools, whose calls go to their servers.
    pub fn plugin(self: *Mcp) plugin_mod.Plugin {
        std.debug.assert(self.servers.len == self.inner.connections.len);
        return .{
            .id = "mcp",
            .tools = self.tools,
            .servers = self.servers,
            .run = .{ .ctx = self.inner, .call = call },
        };
    }

    fn call(ctx: ?*anyopaque, c: plugin_mod.ToolCall) anyerror!plugin_mod.Result { // tidy: vtable
        const inner: *host.mcp.Mcp = @ptrCast(@alignCast(ctx.?));
        // The session wraps the result in the envelope, with the call's wall time.
        const answer = try inner.result(c.arena, c.name, c.input);
        return .{ .text = answer.text, .is_error = answer.failed };
    }
};
