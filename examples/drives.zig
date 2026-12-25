//! A drive bound: `max_drives` caps how many agents run their turns at once. The rest wait in
//! arrival order, and an agent gives its drive up when its turn ends. Prints each turn's answer.
//!
//! drives PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`. `bindings/ts/examples/drives.ts`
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
    // One agent at a time: the second agent starts once the first has finished.
    const session = try client.session(.{ .max_depth = 1, .max_drives = 1 });
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    _ = try session.send(.{ .prompt = if (args.len > 1) args[1] else "Start two helpers at once" });
    while (try session.next()) |event| if (event.payload == .run_completed)
        try out.print("{s}\n", .{session.get(event.request_id).?.result.?.ok.message});
    try out.flush();
}
