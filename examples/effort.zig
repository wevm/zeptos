//! Reasoning effort: a session sets the effort its model spends, as Claude Code's `--effort` and
//! Codex CLI's `model_reasoning_effort` do, in place of the harness's default for the model.
//!
//! effort PROMPT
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
    });
    defer client.deinit();

    // Opus 5.5 spends medium effort by default.
    const session = try client.session(.{ .model = "claude-opus-5-5", .effort = .high });
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    const request = try session.send(
        .{ .prompt = if (args.len > 1) args[1] else "Prove that there are infinitely many primes" },
    );
    const finished = try session.wait(request.id);
    try out.print("{s}\n", .{finished.result.?.ok.message});
    try out.flush();
}
