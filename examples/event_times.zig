//! Reads how long a turn took from the time on its stored events. The Zig form of
//! `bindings/ts/examples/event-times.ts`.
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    var saved: zeptos.store.Memory = .init(init.gpa);
    defer saved.deinit();
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .store = saved.store(),
    });
    defer client.deinit();
    const session = try client.session(.{ .id = "main" });
    defer session.deinit();
    const request = try session.send(.{ .prompt = "ping" });
    _ = try session.wait(request.id);

    // The store keeps the time of each event, so a later process reads the same ones.
    const page = try saved.store().history(init.arena.allocator(), .{ .session_id = "main" });
    const first = page.events[0].at orelse return error.EventWithoutTime;
    const last = page.events[page.events.len - 1].at orelse return error.EventWithoutTime;

    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    try out.print("answered in under {d} s\n", .{@divFloor(last - first, 1000) + 1});
    try out.flush();
}
