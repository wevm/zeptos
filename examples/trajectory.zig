//! Writes a session as a Harbor ATIF-v1.8 trajectory, the document `zeptos exec --trajectory`
//! writes: with `plugins.trajectory`, each event `next` returns goes into the session's
//! trajectory, which prints one JSON line once the request ends. With `child_events`, an agent's
//! events go to its embedded trajectory too.
//!
//! trajectory PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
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
        .plugins = &.{zeptos.plugins.trajectory()},
        .environ_map = env,
    });
    defer client.deinit();
    // The trajectory shows each direct tool call, so Code Mode is off.
    const session = try client.session(.{ .id = "main", .orchestration = .direct });
    defer session.deinit();

    _ = try session.send(.{ .prompt = if (args.len > 1) args[1] else "Run both checks" });
    while (try session.next()) |_| {}

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try session.trajectory().?.write(&stdout.interface, session.id, "1.0.0");
    try stdout.interface.flush();
}
