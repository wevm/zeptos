//! A subscription plan in place of an API key: the session runs on the Claude login `zeptos login
//! claude` saved in HOME, read and refreshed through the same shared refresh as `zeptos`, and the
//! engine shapes its requests as Claude Code's. `openai(.{ .plan = ... })` runs on the ChatGPT
//! login the same way. Prints the answer.
//!
//! plan HOME PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_BASE_URL`. `bindings/ts/examples/plan.ts` is the same program in
//! TypeScript, which reads the token itself.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) {
        std.debug.print("usage: plan HOME PROMPT\n", .{});
        std.process.exit(2);
    }
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .base_url = init.environ_map.get(
                "ZEPTOS_ANTHROPIC_BASE_URL",
            ) orelse "https://api.anthropic.com",
            // The directory that holds `claude.json`, such as `$HOME/.zeptos`.
            .plan = .{ .home = args[1] },
        })},
    });
    defer client.deinit();
    const session = try client.session(.{});
    defer session.deinit();

    _ = try session.send(.{ .prompt = args[2], .request_id = "r1" });
    const finished = try session.wait("r1");
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try stdout.interface.print("{s}\n", .{switch (finished.result.?) {
        .ok => |ok| ok.message,
        .err => |err| err,
    }});
    try stdout.interface.flush();
}
