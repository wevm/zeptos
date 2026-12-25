//! A headless coding agent on the current directory, on the Zig SDK: one client with the
//! workspace plugin, one session, one prompt. The answer streams to stdout, and each tool call
//! writes `· <Tool>` to stderr, as `zeptos exec` does. `zig build eval` grades it beside `zeptos`.
//!
//! basic [-m MODEL] PROMPT
//!
//! It reads `ANTHROPIC_API_KEY` and `ANTHROPIC_BASE_URL`, or their `ZEPTOS_` forms, as `zeptos` does.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const model: ?[]const u8, const prompt = switch (args.len) {
        2 => .{ null, args[1] },
        4 => if (std.mem.eql(u8, args[1], "-m")) .{ args[2], args[3] } else usage(),
        else => usage(),
    };

    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY") orelse env.get("ANTHROPIC_API_KEY"),
            .base_url = env.get(
                "ZEPTOS_ANTHROPIC_BASE_URL",
            ) orelse env.get("ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = "." })},
        .environ_map = env,
    });
    defer client.deinit();
    // The eval grades it beside `zeptos exec --orchestration direct`, on fixtures whose model calls
    // each tool itself.
    const session = try client.session(.{ .model = model, .orchestration = .direct });
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    const request = try session.send(.{ .prompt = prompt });
    var wrote = false;
    while (try session.next()) |event| switch (event.payload) {
        .assistant_delta => |delta| {
            try out.writeAll(delta.text);
            try out.flush();
            wrote = true;
        },
        // `stdout` stays the answer, so tool calls go to stderr.
        .tool_call => |call| std.debug.print("· {s}\n", .{call.tool}),
        else => {},
    };
    if (wrote) try out.writeByte('\n');
    try out.flush();

    const finished = session.get(request.id).?;
    if (finished.status != .completed) {
        std.debug.print("basic: {s}\n", .{finished.result.?.err});
        std.process.exit(1);
    }
}

fn usage() noreturn {
    std.debug.print("usage: basic [-m MODEL] PROMPT\n", .{});
    std.process.exit(2);
}
