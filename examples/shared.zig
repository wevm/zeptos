//! One session on two devices: a server client keeps the sessions and runs them, and each device
//! client copies them to its own store. The phone has no API key. Its prompt shows on it at once
//! and runs on the server, and the laptop shows the same turn, with the reply as the model writes
//! it. `zeptos serve` is the same server as a command. The Zig form of
//! `bindings/ts/examples/shared.ts`.
//!
//! shared PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`. `store.Memory` keeps each store in
//! this process, where a device would keep its copy on disk.
const std = @import("std");
const zeptos = @import("zeptos");

/// The app names who sends a request, and whose sessions it reaches.
fn authorize(
    _: ?*anyopaque,
    headers: []const std.http.Header,
    _: zeptos.server.Touched,
    _: std.mem.Allocator,
) zeptos.server.Grant {
    for (headers) |header| if (std.mem.eql(u8, header.name, "authorization"))
        return .{ .allowed = .{ .caller = header.value, .namespace = "ana" } };
    return .unauthorized;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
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
    var server: zeptos.Server = try .init(&cloud, .{ .authorize = .{ .call = authorize } });
    defer server.deinit();
    const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try loopback.listen(init.io, .{});
    defer listener.deinit(init.io);
    var serving = try init.io.concurrent(zeptos.Server.serve, .{ &server, &listener });
    defer serving.cancel(init.io) catch {};
    const url = try init.arena.allocator().print(
        "http://127.0.0.1:{d}",
        .{listener.socket.address.getPort()},
    );

    var phone_remote: zeptos.Remote = .init(gpa, init.io, .{
        .url = url,
        .headers = &.{.{ .name = "authorization", .value = "phone" }},
    });
    defer phone_remote.deinit();
    var phone_copy: zeptos.store.Memory = .init(gpa);
    defer phone_copy.deinit();
    var phone: zeptos.Client = try .init(gpa, init.io, .{
        .providers = &.{},
        .channel = phone_remote.channel(),
        .remote = phone_remote.store(),
        .store = phone_copy.store(),
    });
    defer phone.deinit();

    var laptop_remote: zeptos.Remote = .init(gpa, init.io, .{
        .url = url,
        .headers = &.{.{ .name = "authorization", .value = "laptop" }},
    });
    defer laptop_remote.deinit();
    var laptop_copy: zeptos.store.Memory = .init(gpa);
    defer laptop_copy.deinit();
    var laptop: zeptos.Client = try .init(gpa, init.io, .{
        .providers = &.{},
        .channel = laptop_remote.channel(),
        .remote = laptop_remote.store(),
        .store = laptop_copy.store(),
    });
    defer laptop.deinit();

    const session = try phone.share(.{ .id = "main" });
    defer session.deinit();
    const other = try laptop.share(.{ .id = "main" });
    defer other.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    // The model never reads the metadata, and each device receives it with the prompt.
    var meta: std.json.ObjectMap = .empty;
    try meta.put(init.arena.allocator(), "by", .{ .string = "ana" });
    const request = try session.send(.{
        .meta = .{ .object = meta },
        .prompt = if (args.len > 1) args[1] else "ping",
    });
    var waiting = try session.pending(init.arena.allocator());
    try out.print("phone: {t}, {d} unconfirmed\n", .{ request.status, waiting.len });

    while (true) {
        const event = try other.listen();
        switch (event.payload) {
            .input_accepted => |input| try out.print("laptop: {s}: {s}\n", .{
                input.meta.?.object.get("by").?.string, input.input,
            }),
            .assistant_message => |message| try out.print("laptop: {s}\n", .{message.text}),
            .run_completed => break,
            else => {},
        }
    }
    _ = try session.wait(request.id);
    waiting = try session.pending(init.arena.allocator());
    try out.print("phone: {d} unconfirmed\n", .{waiting.len});
    try out.flush();
}
