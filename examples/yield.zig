//! A session that keeps a journal in a store yields at a safe point, as a serverless host does
//! before its time limit: the running request stops before its next model call, with every
//! record stored, and a session opened later with the same id continues it. No model call goes
//! out twice and no tool call ends interrupted. `Session.Options.deadline_ms` yields the same way
//! at a set time.
//!
//! yield PROMPT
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
        const session = try client.session(.{ .id = "main" });
        defer session.deinit();
        const prompt = if (args.len > 1) args[1] else "Run the job";
        _ = try session.send(.{ .prompt = prompt, .request_id = "job" });
        // Stop at the next safe point, as before a time limit. The session closes.
        try session.yield();
        try out.print("yielded with job {t}\n", .{session.get("job").?.status});
    }

    // The next process opens the session again, and the request goes on.
    const session = try client.session(.{ .id = "main" });
    defer session.deinit();
    const job = try session.wait("job");
    try out.print("job {t}: {s}\n", .{ job.status, job.result.?.ok.message });
    try out.flush();
}
