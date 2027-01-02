//! A session that follows a repository's own rules: `.rules = true` reads its `AGENTS.md`,
//! `CLAUDE.md`, and skills, and the user's, as `zeptos exec` does. `.shared_skills = true` lists the
//! same skills for every model.
//!
//! rules PROMPT DIRECTORY
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`. `HOME` names the user's
//! files.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .plugins = &.{zeptos.plugins.workspace(.{
            .root = if (args.len > 2) args[2] else ".",
            .rules = true,
            .shared_skills = true,
        })},
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .environ_map = env,
    });
    defer client.deinit();

    const session = try client.session(.{});
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    const request = try session.send(
        .{ .prompt = if (args.len > 1) args[1] else "Run the checks" },
    );
    const finished = try session.wait(request.id);
    try out.print("{s}\n", .{finished.result.?.ok.message});
    try out.flush();
}
