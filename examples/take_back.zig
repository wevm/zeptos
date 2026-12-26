//! A prompt taken back on a device without a network. The device never tried to send it, so it ends
//! at once and never runs. A prompt that may be on its way is canceled on the server instead. The
//! Zig form of `bindings/ts/examples/take-back.ts`.
//!
//! take_back [URL]
//!
//! URL is the server of `server.zig`. `store.Memory` keeps the device's copy in this process, where a
//! device would keep it on disk.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var remote: zeptos.Remote = .init(init.gpa, init.io, .{
        .url = if (args.len > 1) args[1] else "https://brain.example.com",
    });
    defer remote.deinit();
    var copy: zeptos.store.Memory = .init(init.gpa);
    defer copy.deinit();
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{},
        .remote = remote.store(),
        .store = copy.store(),
    });
    defer client.deinit();
    const session = try client.share(.{ .id = "main" });
    defer session.deinit();

    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    // No server answers, so the prompt waits on this device.
    const request = try session.send(.{ .prompt = "wrong" });
    var waiting = try session.pending(init.arena.allocator());
    try out.print("{t}, {d} unsent\n", .{ request.status, waiting.len });

    _ = try session.cancel(request.id);
    const ended = try session.wait(request.id);
    waiting = try session.pending(init.arena.allocator());
    try out.print("{t}, {d} unsent\n", .{ ended.status, waiting.len });
    try out.flush();
}
