//! A session's inbox: `client.inbox().send` queues a prompt for the process that holds the
//! session's
//! lease in a shared store, as `zeptos send` does. Here no process holds it, so the answer is
//! `unowned`, and this process opens the session with `inbox`, holds the lease, and runs the
//! prompt itself. While it holds the lease, `client.inbox().send` from another process sharing the
//! store
//! is answered `queued` and runs here.
//!
//! inbox PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`. `store.Memory` keeps the store in
//! this process. Processes share a store that a host implements on its database.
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
        .store = memory.store(),
    });
    defer client.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    const prompt = if (args.len > 1) args[1] else "ping";
    const answer = try client.inbox().send(
        .{ .session_id = "main", .prompt = prompt, .request_id = "r1" },
    );
    var word: [32]u8 = undefined;
    try out.print("{s}\n", .{answer.text(&word)});
    switch (answer) {
        // No process runs the session, so this one does.
        .unowned, .withdrawn, .lost => {
            const session = try client.session(.{ .id = "main", .inbox = true });
            defer session.deinit();
            _ = try session.send(.{ .prompt = prompt, .request_id = "r1" });
            const finished = try session.wait("r1");
            try out.print("{s}\n", .{finished.result.?.ok.message});
        },
        else => {},
    }
    try out.flush();
}
