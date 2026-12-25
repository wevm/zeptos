//! The metrics driver for the Zig SDK, the counterpart of `bindings/ts/scripts/metrics.ts`:
//! one process runs one scenario of `zig build metrics` the way `zeptos exec` runs it, so the runner
//! times every harness the same way from outside. The answer streams to stdout, each tool call
//! writes `· <Tool>` to stderr, and the last stderr line is `metrics {"turnUs":[...]}` with each
//! turn's wall time in microseconds. Several turns number their prompts, `PROMPT 1` and on.
//!
//! metrics-driver [--turns N] [--store FILE --session ID] PROMPT
//!
//! It reads `METRICS_BASE_URL` and `METRICS_API_KEY`. With `--store` the session keeps its journal
//! in a
//! SQLite file through `store.Sqlite` under `--session ID`, as the TypeScript driver's
//! `Store.sqlite` does, so a second process with the same flags resumes the request a killed one
//! left running before it sends its prompt.
const std = @import("std");
const zeptos = @import("zeptos");
const sqlite3 = @import("zeptos-sqlite3");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var turns: usize = 1;
    var store_path: ?[:0]const u8 = null;
    var session_id: ?[]const u8 = null;
    var i: usize = 1;
    while (i + 1 < args.len) : (i += 2) {
        if (std.mem.eql(u8, args[i], "--turns")) {
            turns = std.fmt.parseInt(usize, args[i + 1], 10) catch usage();
        } else if (std.mem.eql(u8, args[i], "--store")) {
            store_path = args[i + 1];
        } else if (std.mem.eql(u8, args[i], "--session")) {
            session_id = args[i + 1];
        } else usage();
    }
    if (i + 1 != args.len or (store_path == null) != (session_id == null)) usage();
    const prompt = args[i];

    var database: ?sqlite3.Database = if (store_path) |path| try .open(path) else null;
    defer if (database) |*d| d.close();
    var sqlite: ?zeptos.store.Sqlite = if (database) |*d| try .init(d.sql()) else null;

    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("METRICS_API_KEY") orelse "sk-metrics",
            .base_url = env.get("METRICS_BASE_URL") orelse usage(),
        })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = "." })},
        .environ_map = env,
        .store = if (sqlite) |*q| q.store() else null,
        // A reply's calls run side by side, as `zeptos exec --parallel-tools` runs them.
        .parallel_tools = true,
    });
    defer client.deinit();
    // Direct calls, as zeptos's harness runs them: Code Mode would offer `exec`, and the runner tells
    // the main agent's requests by their `Bash` tool.
    const session = try client.session(.{
        .model = "claude-haiku-5-5",
        .id = session_id,
        .orchestration = .direct,
    });
    defer session.deinit();
    // A resumed session runs the request its last process left open before it takes a prompt.
    if (sqlite != null) while (try session.next()) |_| {};

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    var turn_us: [64]u64 = undefined;
    if (turns == 0 or turns > turn_us.len) usage();
    var numbered: [4096]u8 = undefined;
    for (turn_us[0..turns], 1..) |*us, n| {
        const start = std.Io.Timestamp.now(init.io, .awake);
        // Several turns number their prompts, so the mock routes each turn's replies.
        const text = if (turns == 1) prompt else try std.fmt.bufPrint(&numbered, "{s} {d}", .{
            prompt, n,
        });
        const request = try session.send(.{ .prompt = text });
        while (try session.next()) |event| switch (event.payload) {
            .assistant_delta => |delta| {
                try out.writeAll(delta.text);
                try out.flush();
            },
            .tool_call => |call| std.debug.print("· {s}\n", .{call.tool}),
            else => {},
        };
        try out.writeByte('\n');
        try out.flush();
        const finished = session.get(request.id).?;
        if (finished.status != .completed) {
            std.debug.print("metrics-driver: {s}\n", .{finished.result.?.err});
            std.process.exit(1);
        }
        us.* = @intCast(@divTrunc(start.untilNow(init.io, .awake).toNanoseconds(), 1000));
    }

    var line: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line);
    try w.writeAll("metrics {\"turnUs\":[");
    for (turn_us[0..turns], 0..) |us, n| try w.print("{s}{d}", .{ if (n == 0) "" else ",", us });
    try w.writeAll("]}\n");
    std.debug.print("{s}", .{w.buffered()});
}

fn usage() noreturn {
    std.debug.print("usage: metrics-driver [--turns N] [--store FILE --session ID] PROMPT\n", .{});
    std.process.exit(2);
}
