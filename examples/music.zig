//! An agent with only a game's music actions: the codeMode plugin turns on Code Mode without a
//! workspace, and each `tool` plugin offers actions that a cell calls as
//! `tools.music.track(input)` and `tools.mixer.sidechain(input)`. The model reads each action's
//! JSON Schema. Prints each action the host runs, then the answer.
//!
//! music PROMPT
//!
//! It reads `ZEPTOS_OPENAI_API_KEY` and `ZEPTOS_OPENAI_BASE_URL`.
//! `bindings/ts/examples/music.ts` does the same in TypeScript.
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

/// Runs `mixer.sidechain` and prints its source and amount. A real game would duck the bass.
fn sidechain(
    ctx: ?*anyopaque,
    call: zeptos.plugin.ToolCall,
) anyerror!zeptos.plugin.Result { // tidy: vtable
    // A room can commit the edit and its receipt under this key in one transaction.
    if (call.operation_id == null) return error.CellRequired;
    const out: *std.Io.Writer = @ptrCast(@alignCast(ctx.?));
    const input = try std.json.parseFromSliceLeaky(
        struct { source: []const u8, amount: f64 },
        call.arena,
        call.input,
        .{},
    );
    try out.print("sidechain {s} {d}\n", .{ input.source, input.amount });
    return .{ .text = "ducked" };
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
            zeptos.plugins.tool(.{ .name = "music", .actions = &.{.{
                .name = "track",
                .description = "Returns a player's track pattern.",
                .input_schema = "{\"type\":\"object\",\"properties\":{\"name\":" ++
                    "{\"type\":\"string\"},\"player\":{\"type\":\"string\"}}," ++
                    "\"required\":[\"name\",\"player\"]}",
                .run = .{ .ctx = out, .call = track },
            }} }),
            zeptos.plugins.tool(.{ .name = "mixer", .actions = &.{.{
                .name = "sidechain",
                .description = "Ducks the bass under another track.",
                .input_schema = "{\"type\":\"object\",\"properties\":{\"amount\":" ++
                    "{\"type\":\"number\"},\"source\":{\"type\":\"string\"}}," ++
                    "\"required\":[\"amount\",\"source\"]}",
                .run = .{ .ctx = out, .call = sidechain },
            }} }),
        },
        // No workspace, so a cell reaches only the game's actions.
        .defaults = &.{},
        .environ_map = env,
    });
    defer client.deinit();
    const session = try client.session(.{
        .harness = .codex,
        .model = "custom-gpt",
        .resource_id = "room/42/v1",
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
