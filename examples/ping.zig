//! One client and one session on Anthropic: one prompt, with the answer streamed to stdout. The
//! README's Zig usage, as `bindings/ts/examples/ping.ts` is its TypeScript usage.
//!
//! It reads `ANTHROPIC_API_KEY` and `ANTHROPIC_BASE_URL`.
// One session on Anthropic, and one request with its answer streamed to stdout.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ANTHROPIC_API_KEY"),
            .base_url = env.get("ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .environ_map = env,
    });
    defer client.deinit();

    const session = try client.session(.{});
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;

    _ = try session.send(.{ .prompt = "Explain what a monad is" });
    while (try session.next()) |event| switch (event.payload) {
        .assistant_delta => |delta| {
            try out.writeAll(delta.text);
            try out.flush();
        },
        else => {},
    };
}
