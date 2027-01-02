//! A tool the host defines and runs, the model's only tool without a workspace, with a permit
//! that the host answers before each call: `permission_mode = .ask` asks before every call of a
//! tool whose effect is not `none`, and the permit allows only `weather`. The client gives no
//! default plugins, as TypeScript's `zeptos/lite`, so the model's only tools to run are the
//! host's.
//!
//! tools PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");

/// Runs each call of `weather`. A real host would look the city up.
fn run(
    _: ?*anyopaque,
    call: zeptos.plugin.ToolCall,
) anyerror!zeptos.plugin.Result { // tidy: vtable
    std.debug.assert(std.mem.eql(u8, call.name, "weather"));
    return .{ .text = "Sunny, 21 °C" };
}

/// Allows `weather` and denies anything else, with a reason the model reads.
fn permit(_: ?*anyopaque, call: zeptos.plugin.ToolCall) ?[]const u8 {
    return if (std.mem.eql(u8, call.name, "weather")) null else "Only the weather tool is allowed.";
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
                // `external`, the default, asks for a permit in ask mode. `none` never does.
                .effect = .external,
                .run = .{ .call = run },
                // The call runs beside the session, which still reads a cancel, until `run` ends.
                .waits = true,
                // In a session with a workspace and `max_depth`, agents call it too. `run` holds no
                // state, so any thread may run it.
                .agents = true,
            }),
        },
        // No default workspace, so the harness offers none of its own tools.
        .defaults = &.{},
        .permission_mode = .ask,
        .permit = .{ .call = permit },
    });
    defer client.deinit();
    const session = try client.session(.{});
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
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
            std.debug.print("tools: {s}\n", .{message});
            std.process.exit(1);
        },
    }
    try out.flush();
}
