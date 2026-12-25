//! An agent for one application: the host's system prompt and the host's tools, and none of the
//! harness's. Without a workspace the codex harness offers no `exec_command` or `apply_patch` and
//! describes no machine, and the codeMode plugin still gives the model `exec`, whose cells call
//! only `tools.set_tempo`. A voice in front of the session speaks to the player with the host's
//! instructions. Prints each `set_tempo` call the host runs, each tool call's status, the answer,
//! and the voice's instructions.
//!
//! custom_agent PROMPT
//!
//! It reads `ZEPTOS_OPENAI_API_KEY` and `ZEPTOS_OPENAI_BASE_URL`.
//! `bindings/ts/examples/custom-agent.ts` does the same in TypeScript.
const std = @import("std");
const zeptos = @import("zeptos");

/// Runs each call of `set_tempo`, which a cell makes, and prints its tempo. A real host would
/// change the song.
fn run(
    ctx: ?*anyopaque,
    call: zeptos.plugin.ToolCall,
) anyerror!zeptos.plugin.Result { // tidy: vtable
    const out: *std.Io.Writer = @ptrCast(@alignCast(ctx.?));
    const input = try std.json.parseFromSliceLeaky(
        struct { bpm: u32 },
        call.arena,
        call.input,
        .{ .ignore_unknown_fields = true },
    );
    try out.print("set_tempo {d}\n", .{input.bpm});
    return .{ .text = "The tempo is now 124 BPM." };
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
            zeptos.plugins.codeMode(),
            zeptos.plugins.tool(.{
                .name = "set_tempo",
                .description = "Sets the song's tempo.",
                .input_schema = "{\"type\":\"object\",\"properties\":" ++
                    "{\"bpm\":{\"type\":\"number\"}},\"required\":[\"bpm\"]}",
                .run = .{ .ctx = out, .call = run },
            }),
        },
        // No workspace, so the model sees only the host's tools.
        .defaults = &.{},
        .environ_map = env,
    });
    defer client.deinit();
    // The host's system prompt replaces Codex CLI's coding prompt.
    const session = try client.session(.{
        .harness = .codex,
        .model = "custom-gpt",
        .system = "You compose music for a game. Call the host's tools to change the song.",
    });
    defer session.deinit();

    const request = try session.send(
        .{ .prompt = if (args.len > 1) args[1] else "Make it faster." },
    );
    while (try session.next()) |event| if (event.payload == .tool_result)
        try out.print(
            "{s} {t}\n",
            .{ event.payload.tool_result.tool, event.payload.tool_result.status },
        );
    try out.print("{s}\n", .{session.get(request.id).?.result.?.ok.message});

    // A voice that talks to the player, in place of zeptos's coding-agent instructions.
    // `live.connect` would open it with the client's openai provider.
    const live = try session.voice(.{
        .instructions = "You talk to a player about their song. Delegate every change to the song.",
    });
    defer live.deinit();
    const config = try std.json.parseFromSliceLeaky(
        struct { instructions: []const u8 },
        init.arena.allocator(),
        live.config,
        .{ .ignore_unknown_fields = true },
    );
    try out.print("voice: {s}\n", .{config.instructions});
    try out.flush();
}
