//! A reply's tool calls run beside each other with `parallel_tools`: two `sleep 0.5` Bash calls
//! of one reply finish in about half a second where one after the other takes a second. Prints
//! each result in the order the reply called them, since they end in either order, then the
//! answer, and whether the batch took under 900 ms.
//!
//! parallel PROMPT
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
        .plugins = &.{zeptos.plugins.workspace(.{ .root = "." })},
        .parallel_tools = true,
        .environ_map = env,
    });
    defer client.deinit();
    // `parallel_tools` runs a reply's direct calls together, so the session opts out of Code Mode.
    const session = try client.session(.{ .orchestration = .direct });
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    const started: std.Io.Timestamp = .now(init.io, .awake);
    const request = try session.send(
        .{ .prompt = if (args.len > 1) args[1] else "Run both checks" },
    );
    const arena = init.arena.allocator();
    var calls: std.ArrayList([]const u8) = .empty;
    var results: std.StringHashMapUnmanaged([]const u8) = .empty;
    var answer: []const u8 = "";
    while (try session.next()) |event| switch (event.payload) {
        .tool_call => |call| try calls.append(arena, try arena.dupe(u8, call.call_id)),
        .tool_result => |result| try results.put(
            arena,
            try arena.dupe(u8, result.call_id),
            try arena.dupe(u8, std.mem.trimEnd(u8, result.result, "\n")),
        ),
        .assistant_message => |message| answer = try arena.dupe(u8, message.text),
        else => {},
    };
    for (calls.items) |id| try out.print("{s}\n", .{results.get(id) orelse ""});
    try out.print("{s}\n", .{answer});
    const ms = started.untilNow(init.io, .awake).toMilliseconds();
    try out.print("together: {}\n", .{ms < 900});
    try out.flush();
    if (session.get(request.id).?.status != .completed) std.process.exit(1);
}
