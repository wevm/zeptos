//! Context compaction: a session summarizes its history once a request's estimate nears the
//! context window, before the next model call, and `compact` summarizes it on
//! demand between requests. `compact` returns `busy` while a request runs.
//!
//! compact PROMPT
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
        // Compaction is due at the window less 33,000 tokens. Null keeps the model's window.
        .compaction = .{ .window_tokens = 200_000 },
    });
    defer client.deinit();
    const session = try client.session(.{});
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    const request = try session.send(.{ .prompt = if (args.len > 1) args[1] else "Say hello" });
    try out.print("while running: {t}\n", .{try session.compact()});
    const finished = try session.wait(request.id);
    try out.print("{s}\n", .{finished.result.?.ok.message});
    try out.print("after: {t}\n", .{try session.compact()});
    try out.flush();
}
