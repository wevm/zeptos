//! A program with routes of its own serves its users' sessions beside them. The program names the
//! client and the model of each session, and hears what the session does. A device in the same
//! process sends a prompt. The Zig form of `bindings/ts/examples/mount.ts`.
//!
//! mount
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");

const App = struct {
    io: std.Io,
    server: zeptos.Server = undefined,
    /// Each project has its own key, plugins, and listeners.
    project: *const zeptos.Client,
    turns: std.atomic.Value(u32) = .init(0),

    /// Check the app's own login here. The server writes the author to each prompt.
    fn authorize(
        _: ?*anyopaque,
        _: []const std.http.Header,
        _: zeptos.server.Touched,
        _: std.mem.Allocator,
    ) zeptos.server.Grant {
        return .{ .allowed = .{ .author = "ana", .caller = "phone" } };
    }

    fn open(
        ctx: ?*anyopaque,
        _: zeptos.server.Run,
        _: std.mem.Allocator,
    ) ?zeptos.server.Host.Opened {
        const app: *App = @ptrCast(@alignCast(ctx.?));
        return .{ .client = app.project, .options = .{ .model = "claude-opus-5-5" } };
    }

    fn event(
        ctx: ?*anyopaque,
        _: zeptos.server.Run,
        _: *zeptos.Session,
        e: zeptos.Event,
    ) void {
        const app: *App = @ptrCast(@alignCast(ctx.?));
        if (e.payload == .run_started) _ = app.turns.fetchAdd(1, .acq_rel);
    }

    /// Accepts connections until the task is canceled.
    fn serve(app: *App, listener: *std.Io.net.Server) void {
        var connections: std.Io.Group = .init;
        defer connections.cancel(app.io);
        while (true) {
            const stream = listener.accept(app.io) catch return;
            connections.concurrent(app.io, answer, .{ app, stream }) catch stream.close(app.io);
        }
    }

    /// Answers the program's own route, and leaves every other one to the server.
    fn answer(app: *App, stream: std.Io.net.Stream) std.Io.Cancelable!void {
        defer stream.close(app.io);
        var in: [16 << 10]u8 = undefined;
        var out: [4096]u8 = undefined;
        var reader = stream.reader(app.io, &in);
        var writer = stream.writer(app.io, &out);
        var http: std.http.Server = .init(&reader.interface, &writer.interface);
        while (true) {
            var request = http.receiveHead() catch return;
            if (std.mem.eql(u8, request.head.target, "/turns")) {
                var text: [32]u8 = undefined;
                const turns = app.turns.load(.acquire);
                const body = std.fmt.bufPrint(&text, "{{\"turns\":{d}}}", .{turns}) catch unreachable;
                request.respond(body, .{}) catch return;
            } else if (!(app.server.handle(stream, &request) catch return)) return;
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    const gpa = init.gpa;
    const io = init.io;
    var project: zeptos.Client = try .init(gpa, io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
    });
    defer project.deinit();
    var app: App = .{ .io = io, .project = &project };
    var saved: zeptos.store.Memory = .init(gpa);
    defer saved.deinit();
    var client: zeptos.Client = try .init(gpa, io, .{ .providers = &.{}, .store = saved.store() });
    defer client.deinit();
    app.server = try .init(&client, .{
        .authorize = .{ .call = App.authorize },
        .host = .{ .ctx = &app, .open = App.open, .event = App.event },
        .path = "/sync",
    });
    defer app.server.deinit();
    defer app.server.stop();
    try app.server.start();

    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var serving = try io.concurrent(App.serve, .{ &app, &listener });
    defer serving.cancel(io);
    const port = listener.socket.address.getPort();
    const arena = init.arena.allocator();

    var remote: zeptos.Remote = .init(gpa, io, .{
        .url = try arena.print("http://127.0.0.1:{d}/sync", .{port}),
    });
    defer remote.deinit();
    var copy: zeptos.store.Memory = .init(gpa);
    defer copy.deinit();
    var phone: zeptos.Client = try .init(gpa, io, .{
        .providers = &.{},
        .remote = remote.store(),
        .store = copy.store(),
    });
    defer phone.deinit();
    const session = try phone.share(.{ .id = "main" });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "ping" });

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    const out = &stdout.interface;
    while (true) {
        const event = try session.listen();
        switch (event.payload) {
            .input_accepted => |input| try out.print("{s}: {s}\n", .{
                input.meta.?.object.get("by").?.string, input.input,
            }),
            .assistant_message => |message| try out.print("{s}\n", .{message.text}),
            .run_completed => break,
            else => {},
        }
    }
    var http: std.http.Client = .{ .allocator = gpa, .io = io };
    defer http.deinit();
    _ = try http.fetch(.{
        .location = .{ .url = try arena.print("http://127.0.0.1:{d}/turns", .{port}) },
        .response_writer = out,
    });
    try out.writeAll("\n");
    try out.flush();
}
