//! A model call that fails with a transient error, such as HTTP 500 or an overloaded stream, is
//! sent again after a wait, within the same request. Each retry prints as the
//! `model_attempt_retrying` event announces it, then the answer. Each session jitters its
//! waits with its own seed, and the sessions of a provider share one limiter, so a 429 storm does
//! not retry in step.
//!
//! retries PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY`, `ZEPTOS_ANTHROPIC_BASE_URL`, and `ZEPTOS_RETRY_SEED`.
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
        // How long a model call may wait at each step before it fails as a timeout, retried too.
        // `attempt_ms` bounds the whole attempt, however often the stream sends bytes.
        .deadlines = .{
            .connect_ms = 30_000,
            .first_byte_ms = 600_000,
            .stall_ms = 300_000,
            .attempt_ms = 1_800_000,
        },
        // The most model calls one turn sends before it fails with the `model_calls` code.
        .limits = .{ .model_calls = 500 },
        // A fixed seed repeats each retry's jitter, for a test. Without one each session draws one.
        .retry_seed = if (env.get("ZEPTOS_RETRY_SEED")) |text|
            try std.fmt.parseInt(u32, text, 10)
        else
            null,
    });
    defer client.deinit();
    const session = try client.session(.{});
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    const request = try session.send(.{ .prompt = if (args.len > 1) args[1] else "ping" });
    while (try session.next()) |event| switch (event.payload) {
        .model_attempt_retrying => |retry| try out.print(
            "{s}: attempt {d} of {d} in {d} ms\n",
            .{
                retry.error_class,
                retry.next_attempt,
                retry.max_attempts,
                retry.delay_ns / std.time.ns_per_ms,
            },
        ),
        else => {},
    };
    switch (session.get(request.id).?.result.?) {
        .ok => |ok| try out.print("{s}\n", .{ok.message}),
        .err => |message| {
            std.debug.print("retries: {s}\n", .{message});
            std.process.exit(1);
        },
    }
    try out.flush();
}
