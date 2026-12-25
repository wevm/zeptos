//! zeptos-store-session: one request of a session kept in a database, which a test kills and
//! resumes from either binding (`bindings/ts/src/Store.test.ts`). It opens session SESSION on
//! FILE with `store.Sqlite`, or with `store.Postgres` when FILE is a `postgres` URL, and the
//! workspace plugin at the working directory. It sends PROMPT as REQUEST, which returns the request
//! the store already holds, and runs until the session is idle, with `--max-depth` until no agent
//! runs either. It prints each of the session's tool results as `tool <status>: <result>` and each
//! request that ends as `<status> <message>`.
//!
//! zeptos-store-session [--max-depth N] FILE SESSION REQUEST PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_BASE_URL` and runs the model `custom-claude`.
const std = @import("std");
const zeptos = @import("zeptos");
const sqlite3 = @import("zeptos-sqlite3");

pub fn main(init: std.process.Init) !void {
    const all = try init.minimal.args.toSlice(init.arena.allocator());
    const depth: u8 = if (all.len > 2 and std.mem.eql(
        u8,
        all[1],
        "--max-depth",
    )) try std.fmt.parseInt(u8, all[2], 10) else 0;
    const args = if (depth > 0) all[2..] else all;
    if (args.len != 5) {
        std.debug.print(
            "usage: zeptos-store-session [--max-depth N] FILE SESSION REQUEST PROMPT\n",
            .{},
        );
        std.process.exit(2);
    }
    if (std.mem.startsWith(u8, args[1], "postgres")) {
        var postgres: zeptos.store.Postgres = try .init(init.gpa, init.io, .{
            .url = args[1],
            .fail = failed,
        });
        defer postgres.deinit();
        return run(init, .{ .args = args, .depth = depth, .store = postgres.store() });
    }
    var database: sqlite3.Database = try .open(args[1]);
    defer database.close();
    var sqlite: zeptos.store.Sqlite = try .init(database.sql());
    return run(init, .{ .args = args, .depth = depth, .store = sqlite.store() });
}

fn failed(message: []const u8) void {
    std.debug.print("postgres: {s}\n", .{message});
}

const Options = struct { args: []const [:0]const u8, depth: u8, store: zeptos.Store };

fn run(init: std.process.Init, options: Options) !void {
    const args = options.args;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{
            zeptos.providers.anthropic(
                .{ .base_url = init.environ_map.get("ZEPTOS_ANTHROPIC_BASE_URL").? },
            ),
        },
        .plugins = &.{zeptos.plugins.workspace(.{ .root = "." })},
        .environ_map = init.environ_map,
        .store = options.store,
    });
    defer client.deinit();
    const session = try client.session(
        .{ .id = args[2], .model = "custom-claude", .max_depth = options.depth, .orchestration = .direct },
    );
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    _ = try session.send(.{ .prompt = args[4], .request_id = args[3] });
    while (try session.next()) |event| switch (event.payload) {
        .tool_result => |result| {
            try out.print("tool {t}: {s}\n", .{ result.status, result.result });
            try out.flush();
        },
        .run_completed, .run_failed, .result => {
            const request = session.get(event.request_id).?;
            try out.print("{t} {s}\n", .{ request.status, switch (request.result.?) {
                .ok => |o| o.message,
                .err => |e| e,
            } });
            try out.flush();
        },
        else => {},
    };
}
