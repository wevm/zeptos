//! A plugin of the host's own: a `zeptos.Plugin` value with an `id`, a tool, and a `run`
//! whose `ctx` points at the host's state, as the `plugins` factories build one. TypeScript's
//! `plugin.ts` adds namespaces of actions to the client and the session, which Zig has no type to
//! merge into (`bindings/zig/sdk/plugin.zig`), so this plugin keeps its state behind `ctx` and the host
//! reads it there. Prints each tool result, the calls the plugin counted, and the answer.
//!
//! plugin
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");

/// The plugin's state, which each call of its tool updates.
const Notes = struct {
    calls: u32 = 0,

    /// Answers each call of `weather` and counts it. A real host would look the city up.
    fn run(ctx: ?*anyopaque, call: zeptos.plugin.ToolCall) anyerror!zeptos.plugin.Result { // tidy: vtable
        const notes: *Notes = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(std.mem.eql(u8, call.name, "weather"));
        notes.calls += 1;
        std.debug.assert(notes.calls >= 1);
        return .{ .text = "Sunny, 21 °C" };
    }
};

const weather: zeptos.plugin.Tool = .{
    .name = "weather",
    .description = "Returns the weather in a city.",
    .input_schema = "{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\"}}," ++
        "\"required\":[\"city\"]}",
    .effect = .none,
};

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    var notes: Notes = .{};
    // A plugin with an id, a tool, and the run that answers it.
    const plugin: zeptos.Plugin = .{
        .id = "notes",
        .tools = &.{weather},
        .run = .{ .ctx = &notes, .call = Notes.run },
    };
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .plugins = &.{plugin},
        .environ_map = env,
    });
    defer client.deinit();
    // The model calls the tool itself, as the fixture records, not from a Code Mode cell.
    const session = try client.session(.{ .orchestration = .direct });
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    const request = try session.send(.{ .prompt = "What is the weather in Paris?" });
    while (try session.next()) |event| switch (event.payload) {
        .tool_result => |result| try out.print("{s}: {s}\n", .{ result.tool, result.result }),
        else => {},
    };
    try out.print("notes counted {d} call\n", .{notes.calls});
    const finished = session.get(request.id).?;
    switch (finished.result.?) {
        .ok => |ok| try out.print("{s}\n", .{ok.message}),
        .err => |message| {
            std.debug.print("plugin: {s}\n", .{message});
            std.process.exit(1);
        },
    }
    try out.flush();
}
