//! Relative addressing in an agent tree: with `relative_addressing`, an agent messages its parent
//! as `"parent"` and lists agents by kinship, such as its siblings at `relation` up 1 down 1.
//! Prints each turn's answer, then every node's relation to the deepest agent.
//!
//! relatives PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`. `bindings/ts/examples/relatives.ts`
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
    // Two levels, so a worker's parent is an agent that takes messages, not the root.
    const session = try client.session(.{ .max_depth = 2, .relative_addressing = true });
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    _ = try session.send(
        .{
            .prompt = if (args.len > 1) args[1] else "Have a lead start a worker that reports " ++
                "to its parent",
        },
    );
    while (try session.next()) |event| if (event.payload == .run_completed)
        try out.print("{s}\n", .{session.get(event.request_id).?.result.?.ok.message});
    var tree = try session.tree(init.gpa);
    defer tree.deinit();
    const deepest = for (tree.nodes) |n| {
        if (n.depth == 2) break n.id;
    } else 0;
    for (tree.nodes) |n| {
        const r = tree.relation(deepest, n.id).?;
        try out.print(
            "agent {d} to agent {d}: up {d} down {d}\n",
            .{ n.id, deepest, r.up, r.down },
        );
    }
    try out.flush();
}
