//! Keeps sessions in a SQLite file with `store.Sqlite`, so a session opened by a later client,
//! here on a new connection after the first client closes, resumes with the history the file
//! holds. `zeptos-sqlite3` implements `store.Sql` on the system libsqlite3, and a host with its
//! own driver implements `store.Sql` instead.
//!
//! sqlite [FILE]   FILE defaults to agent.db
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");
const sqlite3 = @import("zeptos-sqlite3");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const path = if (args.len > 1) args[1] else "agent.db";
    const env = init.environ_map;
    const anthropic = zeptos.providers.anthropic(.{
        .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
        .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
    });

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    for ([_][]const u8{ "Say hello", "Say it again" }) |prompt| {
        // A new connection and client each time: the session goes on where it stopped.
        var database: sqlite3.Database = try .open(path);
        defer database.close();
        var sqlite: zeptos.store.Sqlite = try .init(database.sql());
        var client: zeptos.Client = try .init(init.gpa, init.io, .{
            .providers = &.{anthropic},
            .environ_map = env,
            .store = sqlite.store(),
        });
        defer client.deinit();
        const session = try client.session(.{ .id = "main" });
        defer session.deinit();
        const request = try session.send(.{ .prompt = prompt });
        const ended = try session.wait(request.id);
        try out.print("{s}\n", .{ended.result.?.ok.message});
    }
    try out.flush();
}
