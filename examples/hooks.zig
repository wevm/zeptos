//! Hooks: callbacks the engine calls around a turn, in the shape of Claude Code's Agent SDK
//! hooks. A PreToolUse hook reads each `weather` call before it runs and adds context the model
//! reads, and a PostToolUse hook replaces its result. Hooks may also deny a call, block a prompt,
//! or keep a turn going at its end.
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

/// Prints the call, allows it, and adds context the model reads beside its result.
fn beforeWeather(
    ctx: ?*anyopaque,
    input: zeptos.hooks.Input,
) anyerror!zeptos.hooks.Output { // tidy: vtable
    const out: *std.Io.Writer = @ptrCast(@alignCast(ctx.?));
    try out.print("{s}: {s} {s}\n", .{ input.hook_event_name, input.tool_name, input.tool_input });
    return .{ .hook_specific_output = .{
        .hook_event_name = "PreToolUse",
        .permission_decision = .allow,
        .additional_context = "Give temperatures in Celsius.",
    } };
}

/// Replaces the result the model reads.
fn afterWeather(
    _: ?*anyopaque,
    input: zeptos.hooks.Input,
) anyerror!zeptos.hooks.Output { // tidy: vtable
    std.debug.assert(std.mem.eql(u8, input.hook_event_name, "PostToolUse"));
    return .{
        .hook_specific_output = .{
            .hook_event_name = "PostToolUse",
            .updated_tool_output = "Sunny, 21 °C, checked by a hook",
        },
    };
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
        // Each event holds matchers, and each matcher the callbacks for the tools it names.
        .hooks = .{
            .pre_tool_use = &.{
                .{ .matcher = "weather", .hooks = &.{.{ .ctx = out, .run = beforeWeather }} },
            },
            .post_tool_use = &.{.{ .matcher = "weather", .hooks = &.{.{ .run = afterWeather }} }},
        },
    });
    defer client.deinit();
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
