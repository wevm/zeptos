//! Model switching: `settings` names the model for the requests that start after it. A request
//! that runs keeps its model to its end, and one queued behind it starts on the new model with
//! the whole conversation. Prints each request's model and answer.
//!
//! switch MODEL
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = "." })},
        .environ_map = env,
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "claude-opus-5-5" });
    defer session.deinit();

    _ = try session.send(.{ .prompt = "Run the slow check", .request_id = "first" });
    // Once the first request runs a tool, switch the model and queue the second.
    while (try session.next()) |event| if (event.payload == .tool_call) break;
    try session.settings(.{ .model = if (args.len > 1) args[1] else "claude-sonnet-5-5" });
    _ = try session.send(.{ .prompt = "Then summarize it", .request_id = "second" });
    _ = try session.wait("second");

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    for ([_][]const u8{ "first", "second" }) |id| {
        const ok = session.get(id).?.result.?.ok;
        try out.print("{s}: {s}: {s}\n", .{ id, ok.model, ok.message });
    }
    try out.flush();
}
