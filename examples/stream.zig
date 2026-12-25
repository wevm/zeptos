//! The stream plugin: assistant text and each tool call's input come back from `next` as the
//! model writes them, live with seq 0, and the other events keep their gapless seqs. A host prints
//! the live pieces and leaves them out of any log it keeps.
//!
//! stream PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");

/// Runs each call of `weather`. A real host would look the city up.
fn run(
    _: ?*anyopaque,
    _: zeptos.plugin.ToolCall,
) anyerror!zeptos.plugin.Result { // tidy: vtable
    return .{ .text = "Sunny, 21 °C" };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .plugins = &.{
            zeptos.plugins.tool(.{
                .name = "weather",
                .description = "Returns the weather in a city.",
                .input_schema = "{\"type\":\"object\",\"properties\":" ++
                    "{\"city\":{\"type\":\"string\"}},\"required\":[\"city\"]}",
                .effect = .none,
                .run = .{ .call = run },
            }),
            zeptos.plugins.stream(.{ .tool_input = true }),
        },
    });
    defer client.deinit();
    const session = try client.session(.{});
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    _ = try session.send(
        .{ .prompt = if (args.len > 1) args[1] else "What is the weather in Paris?" },
    );
    // Live pieces print as they arrive. The rest print with their seq, as a log would keep them.
    var logged: usize = 0;
    while (try session.next()) |event| {
        switch (event.payload) {
            .tool_input_delta => |d| try out.print("input: {s}\n", .{d.text}),
            .assistant_delta => |d| try out.print("text: {s}\n", .{d.text}),
            else => logged += 1,
        }
        try out.flush();
    }
    try out.print("logged: {d}\n", .{logged});
    try out.flush();
}
