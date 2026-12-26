//! A device switches the model of a session that a server runs, and prompts one of its agents. The
//! device follows the agent as a session of its own, with `inbox = false`. The program that hosts
//! the sessions names the agent, here through memory, since one process holds it and the device. The
//! Zig form of `bindings/ts/examples/shared-agents.ts`.
//!
//! shared_agents
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");

/// The program around the server.
const App = struct {
    io: std.Io,
    /// The session id of the first agent, once `named` is set.
    agent: [36]u8 = undefined,
    agent_len: usize = 0,
    named: std.Io.Event = .unset,

    fn authorize(
        _: ?*anyopaque,
        _: []const std.http.Header,
        _: zeptos.server.Touched,
        _: std.mem.Allocator,
    ) zeptos.server.Grant {
        return .{ .allowed = .{ .caller = "phone" } };
    }

    fn open(
        _: ?*anyopaque,
        _: zeptos.server.Run,
        _: std.mem.Allocator,
    ) ?zeptos.server.Host.Opened {
        return .{ .options = .{
            .max_depth = 1,
            .model = "claude-opus-5-5",
            .orchestration = .direct,
        } };
    }

    /// An agent starts, ends and closes without an event of the session.
    fn rest(ctx: ?*anyopaque, _: zeptos.server.Run, session: *zeptos.Session) void {
        const app: *App = @ptrCast(@alignCast(ctx.?));
        if (app.named.isSet()) return;
        const id = session.child().sessionId(1) catch return;
        @memcpy(app.agent[0..id.len], id);
        app.agent_len = id.len;
        app.named.set(app.io);
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const env = init.environ_map;
    const gpa = init.gpa;
    var saved: zeptos.store.Memory = .init(gpa);
    defer saved.deinit();
    var cloud: zeptos.Client = try .init(gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .store = saved.store(),
    });
    defer cloud.deinit();
    var app: App = .{ .io = init.io };
    var server: zeptos.Server = try .init(&cloud, .{
        .authorize = .{ .call = App.authorize },
        .host = .{ .ctx = &app, .open = App.open, .rest = App.rest },
    });
    defer server.deinit();
    const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try loopback.listen(init.io, .{});
    defer listener.deinit(init.io);
    var serving = try init.io.concurrent(zeptos.Server.serve, .{ &server, &listener });
    defer serving.cancel(init.io) catch {};

    var remote: zeptos.Remote = .init(gpa, init.io, .{
        .url = try arena.print("http://127.0.0.1:{d}", .{listener.socket.address.getPort()}),
    });
    defer remote.deinit();
    var copy: zeptos.store.Memory = .init(gpa);
    defer copy.deinit();
    var device: zeptos.Client = try .init(gpa, init.io, .{
        .providers = &.{},
        .remote = remote.store(),
        .store = copy.store(),
    });
    defer device.deinit();

    // Switch the model from a device, then prompt an agent and follow its turn.
    const session = try device.share(.{ .id = "main" });
    defer session.deinit();
    try session.settings(.{ .model = "claude-sonnet-5-5" });

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    const first = try session.send(.{ .prompt = "Have a helper say hello" });
    const answer = (try session.wait(first.id)).result.?.ok;
    try out.print("{s}: {s}\n", .{ answer.model, answer.message });

    try app.named.wait(init.io);
    const agent = try device.share(.{ .id = app.agent[0..app.agent_len], .inbox = false });
    defer agent.deinit();
    _ = try session.child().send(.{ .id = 1, .prompt = "Now say bye.", .request_id = "bye" });
    while (true) {
        const event = try agent.listen();
        if (event.payload != .run_completed) continue;
        if (!std.mem.eql(u8, event.request_id, "bye")) continue;
        try out.print("agent 1: {s}\n", .{agent.get("bye").?.result.?.ok.message});
        break;
    }
    try out.flush();
}
