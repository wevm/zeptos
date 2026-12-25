//! The server of a user's devices: it keeps their sessions in Postgres and runs them while no
//! device does. A device names it with a `Remote`, or with `Store.remote({ url })` in TypeScript.
//! The Zig form of `bindings/ts/examples/shared-server.ts`.
//!
//! server [PORT]   PORT defaults to 8080, and 0 picks a free one
//!
//! It reads `BRAIN_TOKEN`, `DATABASE_URL`, `ZEPTOS_ANTHROPIC_API_KEY`, and `ZEPTOS_ANTHROPIC_BASE_URL`, and
//! prints the port once it listens. Put a TLS proxy in front.
const std = @import("std");
const zeptos = @import("zeptos");

const App = struct { token: []const u8 };

/// Check the app's own login here. The namespace is whose sessions the request reaches.
fn authorize(
    ctx: ?*anyopaque,
    headers: []const std.http.Header,
    _: zeptos.server.Touched,
    arena: std.mem.Allocator,
) zeptos.server.Grant {
    const app: *const App = @ptrCast(@alignCast(ctx.?));
    const wanted = arena.print("Bearer {s}", .{app.token}) catch return .unauthorized;
    for (headers) |header| if (std.mem.eql(u8, header.name, "authorization") and
        std.mem.eql(u8, header.value, wanted))
        return .{ .allowed = .{ .caller = "ana", .namespace = "ana" } };
    return .unauthorized;
}

fn failed(message: []const u8) void {
    std.debug.print("postgres: {s}\n", .{message});
}

pub fn main(init: std.process.Init) !void {
    // Each connection has a thread, and this allocator serves many more threads than processors.
    var threaded: std.Io.Threaded = undefined;
    var heap: zeptos.Heap = .init(threaded.io());
    threaded = .init(heap.allocator(), .{ .environ = init.minimal.environ });
    defer threaded.deinit();
    const gpa = heap.allocator();
    const io = threaded.io();

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const env = init.environ_map;
    var app: App = .{ .token = env.get("BRAIN_TOKEN") orelse return error.MissingToken };
    var postgres: zeptos.store.Postgres = try .init(gpa, io, .{
        .url = env.get("DATABASE_URL") orelse return error.MissingDatabase,
        .max_connections = 20,
        .fail = failed,
    });
    defer postgres.deinit();
    var client: zeptos.Client = try .init(gpa, io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .environ_map = env,
        .store = postgres.store(),
    });
    defer client.deinit();
    var server: zeptos.Server = try .init(&client, .{
        .authorize = .{ .ctx = &app, .call = authorize },
        .max_connections = 5000,
        // After a restart, the turns that the last process left go on.
        .namespaces = &.{"ana"},
    });
    defer server.deinit();

    const port = if (args.len > 1) try std.fmt.parseInt(u16, args[1], 10) else 8080;
    const address: std.Io.net.IpAddress = .{ .ip4 = .unspecified(port) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var buffer: [64]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.print("{{\"port\":{d}}}\n", .{listener.socket.address.getPort()});
    try stdout.interface.flush();
    try server.serve(&listener);
}
