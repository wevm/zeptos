//! Prompts sent while a request runs: one waits as `queued` and runs after it with the whole
//! conversation, and one sent with `steer` goes into the running request's next model call
//! instead. Prints each request's end.
//!
//! queue follow|steer
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const steer = args.len > 1 and std.mem.eql(u8, args[1], "steer");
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
    const session = try client.session(.{});
    defer session.deinit();

    _ = try session.send(.{ .prompt = "Run the slow check", .request_id = "first" });
    // Once the first request runs a tool, send the second beside it.
    while (try session.next()) |event| if (event.payload == .tool_call) break;
    const second = try session.send(
        .{ .prompt = "Then summarize it", .request_id = "second", .steer = steer },
    );

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    try out.print("second: {t}\n", .{second.status});
    while (try session.next()) |event| switch (event.payload) {
        .run_steered => |s| try out.print(
            "{s} steered into {s}\n",
            .{ s.message_id, event.request_id },
        ),
        .run_completed => {
            const done = session.get(event.request_id).?;
            try out.print("{s}: {s}\n", .{ event.request_id, done.result.?.ok.message });
        },
        else => {},
    };
    const last = session.get("second").?;
    try out.print("second: {t}{s}\n", .{ last.status, if (last.steered) ", steered" else "" });
    try out.flush();
}
