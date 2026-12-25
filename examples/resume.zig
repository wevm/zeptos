//! A session that keeps a journal in a store resumes when it opens again with the same id, as
//! after a crash: the request that was running continues, and a tool call the crash cut off ends
//! with the interrupted result instead of running twice. Here the first session stops while
//! its Bash call runs, as a killed process would, and the second picks the request up.
//!
//! resume PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`. `store.Memory` keeps the journal
//! in this process. A host with its own database implements `zeptos.Store`.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const env = init.environ_map;
    var memory: zeptos.store.Memory = .init(init.gpa);
    defer memory.deinit();
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = "." })},
        .environ_map = env,
        .store = memory.store(),
    });
    defer client.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    {
        // The job is a direct Bash call, whose journaled intent the second session resumes.
        const session = try client.session(.{ .id = "main", .orchestration = .direct });
        defer session.deinit();
        _ = try session.send(
            .{ .prompt = if (args.len > 1) args[1] else "Run the long job", .request_id = "job" },
        );
        // The call is announced once its intent is in the journal. Stop here.
        while (try session.next()) |event| if (event.payload == .tool_call) break;
        try out.print("stopped during {s}\n", .{session.get("job").?.id});
    }

    const session = try client.session(.{ .id = "main", .orchestration = .direct });
    defer session.deinit();
    while (try session.next()) |event| switch (event.payload) {
        .tool_result => |result| try out.print(
            "{s} {t}: {s}\n",
            .{ result.tool, result.status, result.result },
        ),
        else => {},
    };
    const job = session.get("job").?;
    try out.print("job {t}: {s}\n", .{ job.status, job.result.?.ok.message });
    try out.flush();
}
