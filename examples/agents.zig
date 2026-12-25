//! An agent tree: with `max_depth` above 0 the model gets the agent tools and starts agents,
//! each a session of its own in the same workspace. A child's completion starts its parent's next
//! turn, and the host lists and closes children with `session.child()`. Prints each turn's answer
//! and the tree.
//!
//! agents PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`. `bindings/ts/examples/agents.ts`
//! does the same in TypeScript.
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
    const session = try client.session(.{ .max_depth = 1 });
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    _ = try session.send(.{ .prompt = if (args.len > 1) args[1] else "Have a helper say hello" });
    // `next` returns null once no agent runs, so each completion's turn comes first.
    while (try session.next()) |event| if (event.payload == .run_completed)
        try out.print("{s}\n", .{session.get(event.request_id).?.result.?.ok.message});
    for (try session.child().list(init.arena.allocator(), .{})) |child| {
        if (child.status == .completed) try session.child().retain(child.id);
        try out.print(
            "agent {d} ({t}, depth {d}): {t}\n",
            .{ child.id, child.mode, child.depth, child.status },
        );
    }
    try out.flush();
}
