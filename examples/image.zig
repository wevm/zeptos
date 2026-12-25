//! A sandbox image: `plugins.sandbox(.{ .image })` gives every Code Mode cell the globals of
//! `zeptos.images.build`, here a `room` whose `track` calls the game's `music` action. The cell
//! also writes the pattern with `tools.fs`, counts it in Python, and prints both files with the
//! shell, all in the session's sandbox. Prints each action the host runs, then the answer.
//!
//! image PROMPT
//!
//! It reads `ZEPTOS_OPENAI_API_KEY` and `ZEPTOS_OPENAI_BASE_URL`.
//! `bindings/ts/examples/image.ts` does the same in TypeScript.
const std = @import("std");
const zeptos = @import("zeptos");

/// Runs `music.track` and prints its player and name. A real game would read the track.
fn track(
    ctx: ?*anyopaque,
    call: zeptos.plugin.ToolCall,
) anyerror!zeptos.plugin.Result { // tidy: vtable
    const out: *std.Io.Writer = @ptrCast(@alignCast(ctx.?));
    const input = try std.json.parseFromSliceLeaky(
        struct { player: []const u8, name: []const u8 },
        call.arena,
        call.input,
        .{},
    );
    try out.print("track {s} {s}\n", .{ input.player, input.name });
    return .{ .text = "x...x..." };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const env = init.environ_map;
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    // Each cell starts with `room`, whose methods call the host's `music` tool. The image's
    // bytes outlive the client.
    const image = try zeptos.images.build(init.gpa, .{ .scripts = &.{
        "globalThis.room = { track: (player, name) => tools.music.track({ player, name }) }",
    } });
    defer init.gpa.free(image);
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.openai(.{
            .api_key = env.get("ZEPTOS_OPENAI_API_KEY"),
            .base_url = env.get("ZEPTOS_OPENAI_BASE_URL"),
        })},
        .plugins = &.{
            zeptos.plugins.codeMode(),
            zeptos.plugins.sandbox(.{ .image = image }),
            zeptos.plugins.tool(.{ .name = "music", .actions = &.{.{
                .name = "track",
                .description = "Returns a player's track pattern.",
                .input_schema = "{\"type\":\"object\",\"properties\":{\"name\":" ++
                    "{\"type\":\"string\"},\"player\":{\"type\":\"string\"}}," ++
                    "\"required\":[\"name\",\"player\"]}",
                .run = .{ .ctx = out, .call = track },
            }} }),
        },
        // No workspace, as TypeScript's `zeptos/lite`, so a cell reaches only the game's actions.
        .defaults = &.{},
        .environ_map = env,
    });
    defer client.deinit();
    const session = try client.session(.{
        .harness = .codex,
        .model = "custom-gpt",
        .system = "You make music with the player.",
    });
    defer session.deinit();

    const request = try session.send(
        .{ .prompt = if (args.len > 1) args[1] else "make the bass follow the kick" },
    );
    while (try session.next()) |_| {}
    try out.print("{s}\n", .{session.get(request.id).?.result.?.ok.message});
    try out.flush();
}
