//! A turn that the host ends itself. The host stops the first reply once it has read enough and
//! sends the prompt that follows. With `note` false, the model does not read that its turn was
//! interrupted. The Zig form of `bindings/ts/examples/stop.ts`.
//!
//! It reads `ANTHROPIC_API_KEY` and `ANTHROPIC_BASE_URL`, or their `ZEPTOS_` forms, as `zeptos` does.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    var memory: zeptos.store.Memory = .init(init.gpa);
    defer memory.deinit();
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY") orelse env.get("ANTHROPIC_API_KEY"),
            .base_url = env.get(
                "ZEPTOS_ANTHROPIC_BASE_URL",
            ) orelse env.get("ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .environ_map = env,
        .store = memory.store(),
    });
    defer client.deinit();
    const session = try client.session(.{});
    defer session.deinit();

    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    const first = try session.send(.{ .prompt = "Which database should I use?" });
    // The host has read enough once the reply begins.
    while (try session.next()) |event| if (event.payload == .assistant_delta) break;
    _ = try session.cancel(.{ .note = false, .request_id = first.id });
    const stopped = try session.wait(first.id);
    try out.print("first: {t}\n", .{stopped.status});

    const second = try session.send(.{ .prompt = "Use Postgres." });
    const done = try session.wait(second.id);
    try out.print("second: {s}\n", .{done.result.?.ok.message});
    try out.flush();
}
