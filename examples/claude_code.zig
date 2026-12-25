//! A session on the Claude Code login: each turn runs in the installed, signed-in `claude`, with
//! Claude Code's own tools off and the session's tools run here. The probe sends only
//! `initialize`, so it calls no model.
//!
//! claude_code PROMPT
//!
//! Reads `ZEPTOS_CLAUDE_CODE` for the program, `claude` on `PATH` by default. With
//! `ZEPTOS_ANTHROPIC_BASE_URL`, Claude Code sends its requests there, so a test server can stand in.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const prompt = if (args.len > 1) args[1] else "ping";
    const env = init.environ_map;
    const gateway: []const [2][]const u8 = if (env.get("ZEPTOS_ANTHROPIC_BASE_URL")) |url| &.{
        .{ "ANTHROPIC_BASE_URL", url },
        .{ "ANTHROPIC_API_KEY", "test" },
    } else &.{};
    const options: zeptos.claude_code.Options = .{
        .path = env.get("ZEPTOS_CLAUDE_CODE") orelse "claude",
        .environ_map = env,
        .env = gateway,
    };

    // Whether `claude` is installed and signed in, without a model call.
    const status = try zeptos.claude_code.probe(init.arena.allocator(), init.io, options);
    if (status.state != .ready) {
        std.debug.print("claude_code: {t}{s}{s}\n", .{
            status.state,
            if (status.message != null) ": " else "",
            status.message orelse "",
        });
        std.process.exit(1);
    }

    // Each session's turns run in a `claude` process of its own.
    var claude: zeptos.ClaudeCode = .init(init.gpa, init.io, options);
    defer claude.deinit();
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.claudeCode(.{ .host = &claude })},
    });
    defer client.deinit();
    // Direct tools, as a host that serves its own tools runs them: each call reaches Claude Code as `mcp__zeptos__NAME`.
    const session = try client.session(.{ .orchestration = .direct });
    defer session.deinit();

    const request = try session.send(.{ .prompt = prompt });
    const finished = try session.wait(request.id);
    switch (finished.result.?) {
        .ok => |ok| try std.Io.File.stdout().writeStreamingAll(init.io, ok.message),
        .err => |message| {
            std.debug.print("claude_code: {s}\n", .{message});
            std.process.exit(1);
        },
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
}
