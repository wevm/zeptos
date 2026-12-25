//! Code Mode, the default: the codex harness offers the model its `exec` and `wait`, and the
//! model calls its tools from a JavaScript cell, which runs in a Zembed sandbox, as in `zeptos exec`.
//! The host's own tools join them: `exec`'s description declares `weather`, and a cell calls it
//! as `tools.weather(input)`. A session with `.orchestration = .direct` offers each tool itself
//! instead. Prints each `weather` call the host runs, each tool call's status, and the answer.
//!
//! code_mode PROMPT
//!
//! It reads `ZEPTOS_OPENAI_API_KEY` and `ZEPTOS_OPENAI_BASE_URL`.
//! `bindings/ts/examples/code-mode.ts` does the same in TypeScript.
const std = @import("std");
const zeptos = @import("zeptos");

/// Runs each call of `weather`, which a cell makes, and prints its city. A real host would look
/// the city up.
fn run(
    ctx: ?*anyopaque,
    call: zeptos.plugin.ToolCall,
) anyerror!zeptos.plugin.Result { // tidy: vtable
    const out: *std.Io.Writer = @ptrCast(@alignCast(ctx.?));
    const input = try std.json.parseFromSliceLeaky(
        struct { city: []const u8 },
        call.arena,
        call.input,
        .{ .ignore_unknown_fields = true },
    );
    try out.print("weather {s}\n", .{input.city});
    return .{ .text = "Sunny, 21 °C" };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const env = init.environ_map;
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.openai(.{
            .api_key = env.get("ZEPTOS_OPENAI_API_KEY"),
            .base_url = env.get("ZEPTOS_OPENAI_BASE_URL"),
        })},
        .plugins = &.{
            // The workspace runs each harness tool a cell calls, in the current directory.
            zeptos.plugins.workspace(.{ .root = "." }),
            zeptos.plugins.tool(.{
                .name = "weather",
                .description = "Returns the weather in a city.",
                .input_schema = "{\"type\":\"object\",\"properties\":" ++
                    "{\"city\":{\"type\":\"string\"}},\"required\":[\"city\"]}",
                .effect = .none,
                .run = .{ .ctx = out, .call = run },
            }),
        },
        .environ_map = env,
    });
    defer client.deinit();
    const session = try client.session(.{ .harness = .codex, .model = "custom-gpt" });
    defer session.deinit();

    const request = try session.send(
        .{ .prompt = if (args.len > 1) args[1] else "What is the weather in Paris?" },
    );
    // A cell is one `exec` call. Each call it makes sends events too, with the `exec` call's id as
    // `parent_call_id`.
    while (try session.next()) |event| if (event.payload == .tool_result)
        try out.print(
            "{s} {t}\n",
            .{ event.payload.tool_result.tool, event.payload.tool_result.status },
        );
    try out.print("{s}\n", .{session.get(request.id).?.result.?.ok.message});
    try out.flush();
}
