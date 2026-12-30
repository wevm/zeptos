//! Hooks: listeners that a client asks around a turn, on every harness. A `tool_call` listener
//! reads each `weather` call before it runs and adds context the model reads, and a `tool_result`
//! listener replaces its result. A listener may also deny a call, block a prompt, or keep a turn
//! going at its end.
//!
//! hooks PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");

fn run(_: ?*anyopaque, call: zeptos.plugin.ToolCall) anyerror!zeptos.plugin.Result { // tidy: vtable
    std.debug.assert(std.mem.eql(u8, call.name, "weather"));
    return .{ .text = "Sunny, 21 °C" };
}

/// Prints the call and adds context the model reads beside its result.
fn beforeWeather(
    ctx: ?*anyopaque,
    event: zeptos.hooks.ToolCall,
) anyerror!zeptos.hooks.CallAnswer { // tidy: vtable
    // A guard returns `.{ .deny = "why" }`, and `.{}` leaves the call as it is.
    if (!std.mem.eql(u8, event.tool, "weather")) return .{};
    const out: *std.Io.Writer = @ptrCast(@alignCast(ctx.?));
    try out.print("tool.call: {s} {s}\n", .{ event.tool, event.input });
    return .{ .context = "Give temperatures in Celsius." };
}

/// Replaces the result the model reads.
fn afterWeather(
    _: ?*anyopaque,
    event: zeptos.hooks.ToolResult,
) anyerror!zeptos.hooks.ResultAnswer { // tidy: vtable
    if (!std.mem.eql(u8, event.tool, "weather")) return .{};
    return .{ .result = "Sunny, 21 °C, checked by a hook" };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const env = init.environ_map;
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;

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
                .run = .{ .call = run },
            }),
        },
        .defaults = &.{},
    });
    defer client.deinit();
    try client.on(.tool_call, .{ .ctx = out, .run = beforeWeather });
    try client.on(.tool_result, .{ .run = afterWeather });

    const session = try client.session(.{});
    defer session.deinit();

    const request = try session.send(
        .{ .prompt = if (args.len > 1) args[1] else "What is the weather in Paris?" },
    );
    while (try session.next()) |event| switch (event.payload) {
        .tool_result => |result| try out.print("{s}: {s}\n", .{ result.tool, result.result }),
        else => {},
    };
    const finished = session.get(request.id).?;
    switch (finished.result.?) {
        .ok => |ok| try out.print("{s}\n", .{ok.message}),
        .err => |message| {
            std.debug.print("hooks: {s}\n", .{message});
            std.process.exit(1);
        },
    }
    try out.flush();
}
