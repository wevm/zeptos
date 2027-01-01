//! The `zeptos-sqlite3` module: `zeptos.store.Sql` on the system's libsqlite3, so
//! `zeptos.store.Sqlite` keeps sessions in a SQLite file, as `node:sqlite`'s `DatabaseSync`
//! serves the TypeScript package's `Store.sqlite`. It links libsqlite3 and libc. `zeptos` and the
//! `zeptos` module link neither, so only a program that imports this module needs them.
//!
//! The declarations below follow the SQLite C interface (https://sqlite.org/c3ref/intro.html),
//! written by hand since 0.17 removed `@cImport`. A connection waits up to 5 s for another
//! process's write lock, as the TypeScript `Store.sqlite` sets `busy_timeout`.
const std = @import("std");
const zeptos = @import("zeptos");

const Handle = opaque {};
const Statement = opaque {};

extern fn sqlite3_open_v2(
    filename: [*:0]const u8,
    db: *?*Handle,
    flags: c_int,
    vfs: ?[*:0]const u8,
) c_int;
extern fn sqlite3_close_v2(db: ?*Handle) c_int;
extern fn sqlite3_busy_timeout(db: *Handle, ms: c_int) c_int;
extern fn sqlite3_prepare_v2(
    db: *Handle,
    sql: [*]const u8,
    bytes: c_int,
    statement: *?*Statement,
    tail: ?*?[*]const u8,
) c_int;
extern fn sqlite3_bind_int64(statement: *Statement, index: c_int, value: i64) c_int;
extern fn sqlite3_bind_text(
    statement: *Statement,
    index: c_int,
    text: [*]const u8,
    bytes: c_int,
    destructor: ?*const anyopaque,
) c_int;
extern fn sqlite3_step(statement: *Statement) c_int;
extern fn sqlite3_column_text(statement: *Statement, column: c_int) ?[*]const u8;
extern fn sqlite3_column_bytes(statement: *Statement, column: c_int) c_int;
extern fn sqlite3_finalize(statement: ?*Statement) c_int;

const ok = 0;
const row = 100;
const done = 101;
const constraint = 19;
const open_readwrite = 0x2;
const open_create = 0x4;
const open_fullmutex = 0x10000;
/// `SQLITE_TRANSIENT`: SQLite copies a bound text before the call returns.
const transient: ?*const anyopaque = @ptrFromInt(std.math.maxInt(usize));

/// One connection to a SQLite file. Closing it does not delete the file.
pub const Database = struct {
    handle: *Handle,

    pub const OpenError = error{Unavailable};

    /// Opens `path`, creating it when it does not exist.
    pub fn open(path: [:0]const u8) OpenError!Database {
        var handle: ?*Handle = null;
        if (sqlite3_open_v2(
            path.ptr,
            &handle,
            open_readwrite | open_create | open_fullmutex,
            null,
        ) != ok) {
            _ = sqlite3_close_v2(handle);
            return error.Unavailable;
        }
        _ = sqlite3_busy_timeout(handle.?, 5000);
        return .{ .handle = handle.? };
    }

    pub fn close(self: Database) void {
        _ = sqlite3_close_v2(self.handle);
    }

    /// The connection as the `Sql` that `zeptos.store.Sqlite` runs on. The database outlives it.
    pub fn sql(self: *Database) zeptos.store.Sql {
        return .{ .ctx = self, .exec = exec, .query = query };
    }

    fn exec(ctx: ?*anyopaque, text: []const u8) zeptos.Store.Error!void {
        var arena_buffer: [0]u8 = .{};
        var fixed: std.heap.FixedBufferAllocator = .init(&arena_buffer);
        _ = try query(ctx, text, &.{}, fixed.allocator());
    }

    fn query(
        ctx: ?*anyopaque,
        text: []const u8,
        params: []const zeptos.store.Sql.Param,
        arena: std.mem.Allocator,
    ) zeptos.Store.Error![]const []const u8 {
        const self: *Database = @ptrCast(@alignCast(ctx.?));
        var statement: ?*Statement = null;
        if (sqlite3_prepare_v2(
            self.handle,
            text.ptr,
            @intCast(text.len),
            &statement,
            null,
        ) != ok) return error.Unavailable;
        defer _ = sqlite3_finalize(statement);
        const s = statement orelse return error.Unavailable;
        for (params, 1..) |param, i| {
            const bound = switch (param) {
                .int => |value| sqlite3_bind_int64(s, @intCast(i), value),
                .text => |value| sqlite3_bind_text(
                    s,
                    @intCast(i),
                    value.ptr,
                    @intCast(value.len),
                    transient,
                ),
            };
            if (bound != ok) return error.Unavailable;
        }
        var rows: std.ArrayList([]const u8) = .empty;
        while (true) switch (sqlite3_step(s)) {
            row => {
                // Text first, then its length, the order SQLite documents.
                const column = sqlite3_column_text(s, 0);
                // SQLite reports a length as a non-negative `c_int`.
                const bytes: u32 = @intCast(sqlite3_column_bytes(s, 0));
                try rows.append(arena, if (column) |c| try arena.dupe(u8, c[0..bytes]) else "");
            },
            done => return rows.items,
            // A unique key the length check missed is another writer's row at the same position.
            constraint => return error.Conflict,
            else => return error.Unavailable,
        };
    }
};
