//! A file sent with a prompt on one device and read on another. The phone sends the file ahead of the
//! prompt, a part at a time, so an upload that the network cuts goes on where it stopped. The laptop
//! copies the file on its first read. Without a path the phone sends a 1x1 PNG. The Zig form of
//! `bindings/ts/examples/shared-files.ts`, with the server in this process as in `shared.zig`.
//!
//! shared_files [PATH]
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");

/// A 1x1 PNG, for a run without a file.
const dot = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";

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
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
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
    const url = try arena.print(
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
        .remote = laptop_remote.store(),
        .store = laptop_copy.store(),
    });
    defer laptop.deinit();

    const session = try phone.share(.{ .id = "main" });
    defer session.deinit();
    const other = try laptop.share(.{ .id = "main" });
    defer other.deinit();

    var data: []const u8 = dot;
    if (args.len > 1) {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(22 << 20));
        const encoder = std.base64.standard.Encoder;
        data = encoder.encode(try arena.alloc(u8, encoder.calcSize(bytes.len)), bytes);
    }
    // The phone keeps the file with the prompt, also offline, and sends it ahead of the prompt.
    const request = try session.send(.{
        .attachments = &.{.{ .media_type = "image/png", .data = data }},
        .prompt = "What is in this file?",
    });

    // The prompt's event names each file by its digest.
    const sha256 = while (true) {
        const event = try other.listen();
        if (event.payload != .input_accepted) continue;
        break try arena.dupe(u8, event.payload.input_accepted.attachments[0].sha256);
    };
    const file = try other.file(arena, sha256) orelse return error.FileNotFound;

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    try out.print("{d} bytes\n", .{try std.base64.standard.Decoder.calcSizeForSlice(file)});
    const finished = try session.wait(request.id);
    try out.print("{s}\n", .{finished.result.?.ok.message});
    try out.flush();
}
