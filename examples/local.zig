//! Runs a session on a local model through `zeptos-sim`, for free, and scripts a fault into it first: a
//! queued HTTP 429 answers the first model call, the session retries, and the model answers the
//! retry. A UI or test harness queues replies and faults the same way, at `/zeptos-sim/queue`.
//!
//! local PROMPT
//!
//! It reads `ZEPTOS_SIM_URL`, the origin of a running `zeptos-sim`, by default `http://localhost:7373`:
//!
//! zeptos-sim forward http://127.0.0.1:11434 --model qwen3:1.7b --port 7373
const std = @import("std");
const zeptos = @import("zeptos");

/// One recorded exchange in `zeptos-mock`'s fixture format: a rate limit with a 100 ms retry delay.
const rate_limit =
    \\[{"request": {"method": "POST", "path": "/v1/messages"},
    \\  "response": {"status": 429, "headers": {"content-type": "application/json", "retry-after-ms": "100"},
    \\    "body": "{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"queued by zeptos-sim\"}}"}}]
;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const origin = init.environ_map.get("ZEPTOS_SIM_URL") orelse "http://localhost:7373";

    // Queue the fault. zeptos-sim answers the next model call with it, ahead of the local model.
    var http: std.http.Client = .{ .allocator = init.gpa, .io = init.io };
    defer http.deinit();
    const queued = try http.fetch(.{
        .location = .{
            .url = try std.mem.concat(init.arena.allocator(), u8, &.{ origin, "/zeptos-sim/queue" }),
        },
        .method = .POST,
        .payload = rate_limit,
        .headers = .{ .content_type = .{ .override = "application/json" } },
    });
    if (queued.status != .ok) {
        std.debug.print(
            "local: zeptos-sim answered {d} to the queued fault\n",
            .{@backingInt(queued.status)},
        );
        std.process.exit(1);
    }

    // `zeptos-sim` forwards no credentials, so the provider sends no key.
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .api_key = null, .base_url = origin })},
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
            "{s}: attempt {d} of {d}\n",
            .{ retry.error_class, retry.next_attempt, retry.max_attempts },
        ),
        else => {},
    };
    switch (session.get(request.id).?.result.?) {
        .ok => |ok| try out.print("{s}\n", .{ok.message}),
        .err => |message| {
            std.debug.print("local: {s}\n", .{message});
            std.process.exit(1);
        },
    }
    try out.flush();
}
