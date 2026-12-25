//! A coding agent on the current directory whose Bash commands may run in the background
//! headless: a call with `run_in_background` returns at once, and the task's
//! notice reaches the model after a later tool result or at the end of the turn, which the request
//! waits for. Each tool result prints with its status, then the answer. The workspace is the
//! client's default plugin, so the client names no plugin.
//!
//! background PROMPT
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
        // The default plugins give each session a workspace in the current directory.
        .environ_map = env,
    });
    defer client.deinit();
    // The model starts the background job with a direct Bash call, so Code Mode is off.
    const session = try client.session(.{ .orchestration = .direct });
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    const request = try session.send(
        .{ .prompt = if (args.len > 1) args[1] else "Run the slow check in the background" },
    );
    while (try session.next()) |event| switch (event.payload) {
        .tool_result => |result| try out.print("{s} {t}\n", .{ result.tool, result.status }),
        .assistant_message => |message| try out.print("{s}\n", .{message.text}),
        else => {},
    };
    try out.flush();
    if (session.get(request.id).?.status != .completed) std.process.exit(1);
}
