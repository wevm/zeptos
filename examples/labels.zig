//! Labels in an agent tree: with `agent_labels`, the model says what kind of agent it starts, and the
//! host reads the label from the tree. Prints each agent's label.
//!
//! labels PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`. `bindings/ts/examples/labels.ts`
//! is the same program in TypeScript.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = "." })},
        .environ_map = env,
    });
    defer client.deinit();
    // The model reads the labels from its `spawn_agent` tool, and what they mean from its prompts.
    const session = try client.session(.{
        .max_depth = 1,
        .agent_labels = &.{ "thread", "helper" },
    });
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    _ = try session.send(.{
        .prompt = if (args.len > 1) args[1] else "Label big tasks thread and lookups helper. " ++
            "Fix the test in the log.",
    });
    while (try session.next()) |_| {}
    for (try session.child().list(init.arena.allocator(), .{})) |child|
        try out.print("agent {d}: {s}\n", .{ child.id, child.label orelse "no label" });
    try out.flush();
}
