//! Prints an answer and what it cost at the provider's list price.
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "claude-opus-5-5" });
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const request = try session.send(.{ .prompt = "ping" });
    const finished = try session.wait(request.id);
    switch (finished.result.?) {
        .ok => |ok| try stdout.interface.print("{s}\n${?d}\n", .{ ok.message, ok.usage.cost_usd }),
        .err => |message| {
            std.debug.print("cost: {s}\n", .{message});
            std.process.exit(1);
        },
    }
    try stdout.interface.flush();
}
