//! Where sessions keep their journals. After the TypeScript package's `Store`
//! (`bindings/ts/src/Store.ts`): append-only logs with optional lease fences and tree snapshots.
//! A session keeps its journal in
//! the scope `journal/<id>`, one row per record the engine stores, and a session opened again
//! with the same id on the same store resumes from it. Its events go to `log/<id>`, one wire
//! event per row, from which a session opened again takes back the requests that ended.
//! `Memory` keeps the logs in this process. `Sqlite` stores the logs and a tree index in SQL,
//! with the table and the statements of the TypeScript package's `Store.sqlite`, over the `Sql`
//! a host implements on its driver, as `Store.sqlite` runs on the `DatabaseSync` a host passes.
//! The `zeptos-sqlite3` module implements `Sql` on the system's libsqlite3. Every row is the
//! string the TypeScript package writes, a journal record in base64 and an event in JSON, so a
//! session either binding wrote resumes in the other from the same database.
//!
//! `Postgres` keeps the same tables in a Postgres database, as `Store.postgres` does.
//!
//! Differences from the TypeScript package, which the languages force: TypeScript passes a store
//! object, and Zig a context with function pointers. `Store.postgres` runs on a pool of `pg`, and
//! `Postgres` on the client in `bindings/zig/host/postgres.zig`, with one round trip for an append, where
//! `Store.postgres` takes one for each statement. TypeScript also has `Store.durableObject`.
const std = @import("std");
const host = @import("host");
const pages = @import("history.zig");

pub const Store = struct {
    pub const Fence = struct {
        scope: []const u8,
        owner: []const u8,

        // Lease rows start with the random owner and deadline, before the variable queue.
        /// Whether `row`, the scope's last lease row, is this fence's.
        pub fn check(self: Fence, row: []const u8) Error!void {
            const prefix = "{\"lease\":\"";
            const middle = "\",\"until\":";
            const start = prefix.len + self.owner.len;
            if (!std.mem.startsWith(u8, row, prefix) or
                !std.mem.startsWith(u8, row[prefix.len..], self.owner) or
                !std.mem.startsWith(u8, row[start..], middle)) return error.Conflict;
            const deadline = row[start + middle.len ..];
            if (deadline.len == 0 or deadline[0] < '1' or deadline[0] > '9') return error.Conflict;
        }
    };

    ctx: ?*anyopaque,
    /// Whether threads may call the store at the same time. The store server orders the calls of
    /// one that may not, so its sessions wait for each other's writes.
    concurrent: bool = false,
    /// The longest row it takes. A session refuses a prompt whose files make a longer one, where
    /// the append would close the session.
    max_row_bytes: u32 = std.math.maxInt(u32),
    /// Latest records in node order and the original append position, or null for a legacy log.
    tree_snapshot: ?*const fn (?*anyopaque, []const u8, std.mem.Allocator) Error!?Snapshot = null,
    /// Check the latest lease and append in one transaction. Without this operation a custom
    /// store provides only per-log conflict detection, not a fence across a takeover.
    append_fenced: ?*const fn (
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
        fence: Fence,
    ) Error!void = null,
    /// Appends `rows` to `scope` when it holds `expected` rows. Returns `error.Conflict`
    /// otherwise, which means another writer appended first. Once it returns, the rows are as
    /// durable as the store makes them. A session whose journal or event log append fails
    /// closes, its `next` and `wait` return `error.Closed`, and a session opened on the same
    /// store resumes from what was appended.
    append: *const fn (
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) Error!void,
    /// Returns at most `limit` rows of `scope` from position `from`, allocated in `arena`.
    read: *const fn (
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: std.mem.Allocator,
    ) Error![]const []const u8,
    /// Queues an engine command in session `id`'s inbox, where the store's server writes the row.
    /// Without it, a device appends the row itself. `after` is how many inbox rows the caller
    /// read. A `send` whose request already has a message past them is that message, so an attempt
    /// that lands long after its retry queues nothing (`specs/009-follow` F7).
    send: ?*const fn (
        ctx: ?*anyopaque,
        id: []const u8,
        command: []const u8,
        after: u32,
        arena: std.mem.Allocator,
    ) Error!Sent = null,
    /// Appends a row of a prompt's file at `expected` (`specs/009-follow` F10), and returns its
    /// position, or the word of a server that refuses it for good. Without it, a device appends
    /// the row as any other, and tries again after each failure.
    upload: ?*const fn (
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        row: []const u8,
        arena: std.mem.Allocator,
    ) Error!Sent = null,
    /// Asks the store's server to run session `id` while no device does.
    wake: ?*const fn (ctx: ?*anyopaque, id: []const u8) void = null,
    /// Reports the rows of `scope` from position `from`, then each new one as it lands. Blocks
    /// until the connection ends or the task is canceled. A reader polls a store without it.
    follow: ?*const fn (
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        listener: Listener,
    ) Error!void = null,
    /// The store as session `id` reaches it, allocated in `arena`, for a store that names the
    /// session in each call. The scopes of the session's agents are reached only through it.
    session: ?*const fn (
        ctx: ?*anyopaque,
        id: []const u8,
        arena: std.mem.Allocator,
    ) Error!Store = null,

    /// Hears the rows of a followed scope, in order.
    pub const Listener = struct {
        ctx: ?*anyopaque,
        /// An empty batch says only that the connection stands. The rows live for the call.
        heard: *const fn (ctx: ?*anyopaque, rows: []const []const u8, from: u32) void,
    };

    /// What became of a sent command, or of a row of a file.
    pub const Sent = union(enum) {
        /// The position of its row in `inbox/<id>`.
        queued: u32,
        /// The inbox is full, so it goes again later.
        full,
        /// The server refuses it for good, with the word that names why.
        refused: []const u8,
    };

    pub const Error = error{
        OutOfMemory,
        /// The scope's length is not the one the writer expected.
        Conflict,
        /// The store cannot be reached or written.
        Unavailable,
    };

    pub const HistoryOptions = pages.Options;
    pub const Snapshot = struct { rows: []const []const u8, count: u32 };

    /// Reads up to 500 committed events into `arena` without opening a session or taking a lease.
    /// Events use agent zero because a store has no tree to supply the numeric node id.
    pub fn history(
        self: Store,
        arena: std.mem.Allocator,
        options: HistoryOptions,
    ) pages.Error!pages.History {
        return pages.page(self, arena, options, null);
    }
};

// Table.saveRow writes the numeric identity first. Leave other formats on the log reader.
fn treeNode(row: []const u8) ?u32 {
    const prefix = "{\"node\":";
    if (!std.mem.startsWith(u8, row, prefix)) return null;
    const end = std.mem.indexOfScalar(u8, row, ',') orelse return null;
    return std.fmt.parseInt(u32, row[prefix.len..end], 10) catch null;
}

/// A store in this process's memory, for tests and short-lived agents.
pub const Memory = struct {
    gpa: std.mem.Allocator,
    mutex: std.atomic.Mutex = .unlocked,
    scopes: std.StringHashMapUnmanaged(std.ArrayList([]u8)) = .empty,
    latest: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,

    pub fn init(gpa: std.mem.Allocator) Memory {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Memory) void {
        var trees = self.latest.valueIterator();
        while (trees.next()) |tree| tree.deinit(self.gpa);
        self.latest.deinit(self.gpa);
        var it = self.scopes.iterator();
        while (it.next()) |entry| {
            for (entry.value_ptr.items) |row| self.gpa.free(row);
            entry.value_ptr.deinit(self.gpa);
            self.gpa.free(entry.key_ptr.*);
        }
        self.scopes.deinit(self.gpa);
    }

    pub fn store(self: *Memory) Store {
        return .{
            .ctx = self,
            .concurrent = true,
            .append = append,
            .append_fenced = fenced,
            .read = read,
            .tree_snapshot = snapshot,
        };
    }

    fn snapshot(
        ctx: ?*anyopaque,
        scope: []const u8,
        arena: std.mem.Allocator,
    ) Store.Error!?Store.Snapshot {
        const self: *Memory = @ptrCast(@alignCast(ctx.?));
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();
        const tree = self.latest.get(scope) orelse return null;
        return .{
            .rows = try arena.dupe([]const u8, tree.items),
            .count = @intCast(self.scopes.get(scope).?.items.len),
        };
    }

    fn fenced(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
        fence: Store.Fence,
    ) Store.Error!void {
        const self: *Memory = @ptrCast(@alignCast(ctx.?));
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();
        const inbox = self.scopes.get(fence.scope) orelse return error.Conflict;
        var it = std.mem.reverseIterator(inbox.items);
        while (it.next()) |row| {
            if (!std.mem.startsWith(u8, row, "{\"lease\":")) continue;
            try fence.check(row);
            return self.insert(scope, expected, rows);
        }
        return error.Conflict;
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) Store.Error!void {
        const self: *Memory = @ptrCast(@alignCast(ctx.?));
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();
        return self.insert(scope, expected, rows);
    }

    fn insert(
        self: *Memory,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) Store.Error!void {
        const entry = try self.scopes.getOrPut(self.gpa, scope);
        if (!entry.found_existing) {
            entry.key_ptr.* = self.gpa.dupe(u8, scope) catch |err| {
                self.scopes.removeByPtr(entry.key_ptr);
                return err;
            };
            entry.value_ptr.* = .empty;
        }
        const log = entry.value_ptr;
        if (log.items.len != expected) return error.Conflict;
        try log.ensureUnusedCapacity(self.gpa, rows.len);
        for (rows, 0..) |row, i| {
            const copy = self.gpa.dupe(u8, row) catch |err| {
                for (log.items[expected..][0..i]) |done| self.gpa.free(done);
                log.shrinkRetainingCapacity(expected);
                return err;
            };
            log.appendAssumeCapacity(copy);
        }
        std.debug.assert(log.items.len == expected + rows.len);
        if (!std.mem.startsWith(u8, scope, "tree/")) return;
        if (expected != 0 and !self.latest.contains(scope)) return;
        const item = self.latest.getOrPut(self.gpa, entry.key_ptr.*) catch return;
        if (!item.found_existing) item.value_ptr.* = .empty;
        const tree = item.value_ptr;
        for (log.items[expected..]) |row| {
            const node = treeNode(row) orelse break;
            if (node == 0 or node > tree.items.len + 1) break;
            if (node > tree.items.len) {
                tree.append(self.gpa, row) catch break;
            } else tree.items[node - 1] = row;
        } else return;
        // A lost accelerator must never hide a committed row.
        tree.deinit(self.gpa);
        self.latest.removeByPtr(item.key_ptr);
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: std.mem.Allocator,
    ) Store.Error![]const []const u8 {
        const self: *Memory = @ptrCast(@alignCast(ctx.?));
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();
        const log = self.scopes.get(scope) orelse return &.{};
        const start = @min(from, log.items.len);
        const end = @min(log.items.len, start +| limit);
        std.debug.assert(start <= end);
        std.debug.assert(end - start <= limit);
        const rows: []const []const u8 = log.items[start..end];
        return arena.dupe([]const u8, rows);
    }
};

/// The part of a SQL database the SQL stores use, as the TypeScript package's `sqlite.Database`
/// names the part of `DatabaseSync` that `Store.sqlite` uses. A host implements it on its driver.
pub const Sql = struct {
    ctx: ?*anyopaque,
    /// Runs one statement that returns no rows.
    exec: *const fn (ctx: ?*anyopaque, sql: []const u8) Store.Error!void,
    /// Runs one statement with `params` bound in order, and returns the first column of each row
    /// as text, allocated in `arena`.
    query: *const fn (
        ctx: ?*anyopaque,
        sql: []const u8,
        params: []const Param,
        arena: std.mem.Allocator,
    ) Store.Error![]const []const u8,

    pub const Param = union(enum) { int: i64, text: []const u8 };
};

/// A store in one table of a SQLite database, `zeptos_rows`, which `init` creates, as the
/// TypeScript package's `Store.sqlite` keeps it. An append runs in one `BEGIN IMMEDIATE`
/// transaction, so writers on one file in other processes take turns, and a writer that finds
/// the scope longer than it expects gets `error.Conflict`.
pub const Sqlite = struct {
    db: Sql,

    /// How many times `init` tries the switch to WAL mode, as the TypeScript store does.
    const wal_attempts = 64;

    /// Switches the file to WAL mode and creates the table when the database has none. WAL adds
    /// `-wal` and `-shm` files beside the database and needs a local filesystem. `db` outlives
    /// the store.
    pub fn init(db: Sql) Store.Error!Sqlite {
        // In rollback-journal mode a process that commits in a loop starved another's open and
        // appends past the 5 s wait. WAL lets readers run during a commit, as the TypeScript
        // `Store.sqlite` sets it. The pragma answers with one row, the mode, which fits here.
        // Two processes that switch one new file at once deadlock on its lock, so SQLite fails
        // one at once with SQLITE_BUSY and skips the busy handler. It does the same while another
        // process writes. `BEGIN IMMEDIATE` does wait, up to the busy timeout, so each new attempt
        // first waits there for the other process to end.
        var buffer: [256]u8 = undefined;
        var attempt: u32 = 1;
        while (true) : (attempt += 1) {
            var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
            const mode = db.query(db.ctx, "PRAGMA journal_mode = WAL", &.{}, fixed.allocator()) catch |err| {
                if (err != error.Unavailable or attempt >= wal_attempts) return err;
                try db.exec(db.ctx, "BEGIN IMMEDIATE");
                try db.exec(db.ctx, "COMMIT");
                continue;
            };
            std.debug.assert(mode.len <= 1);
            break;
        }
        std.debug.assert(attempt <= wal_attempts);
        try db.exec(db.ctx, sql.schema);
        try db.exec(db.ctx, sql.tree_schema);
        return .{ .db = db };
    }

    pub fn store(self: *Sqlite) Store {
        return .{
            .ctx = self,
            .append = append,
            .append_fenced = fenced,
            .read = read,
            .tree_snapshot = snapshot,
        };
    }

    fn snapshot(
        ctx: ?*anyopaque,
        scope: []const u8,
        arena: std.mem.Allocator,
    ) Store.Error!?Store.Snapshot {
        const self: *Sqlite = @ptrCast(@alignCast(ctx.?));
        const db = self.db;
        const rows = try db.query(db.ctx, sql.snapshot, &.{.{ .text = scope }}, arena);
        if (rows.len == 0) return null;
        const count = std.fmt.parseInt(u32, rows[0], 10) catch return error.Unavailable;
        if (count < rows.len - 1) return error.Unavailable;
        return .{ .count = count, .rows = rows[1..] };
    }

    fn fenced(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
        fence: Store.Fence,
    ) Store.Error!void {
        const self: *Sqlite = @ptrCast(@alignCast(ctx.?));
        const db = self.db;
        try db.exec(db.ctx, "BEGIN IMMEDIATE");
        errdefer db.exec(db.ctx, "ROLLBACK") catch {};
        var buffer: [512]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        const lease = try db.query(db.ctx, sql.lease, &.{.{ .text = fence.scope }}, fixed.allocator());
        if (lease.len != 1) return error.Conflict;
        try fence.check(lease[0]);
        try insert(db, scope, expected, rows);
        try db.exec(db.ctx, "COMMIT");
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) Store.Error!void {
        const self: *Sqlite = @ptrCast(@alignCast(ctx.?));
        const db = self.db;
        try db.exec(db.ctx, "BEGIN IMMEDIATE");
        errdefer db.exec(db.ctx, "ROLLBACK") catch {};
        try insert(db, scope, expected, rows);
        try db.exec(db.ctx, "COMMIT");
    }

    fn insert(
        db: Sql,
        scope: []const u8,
        expected: u64,
        rows: []const []const u8,
    ) Store.Error!void {
        var buffer: [256]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        const length = try db.query(db.ctx, sql.length, &.{.{ .text = scope }}, fixed.allocator());
        if (length.len != 1) return error.Unavailable;
        const actual = std.fmt.parseInt(u64, length[0], 10) catch return error.Unavailable;
        if (actual != expected) return error.Conflict;
        var index = std.mem.startsWith(u8, scope, "tree/");
        if (index and expected != 0) {
            fixed.reset();
            const head = try db.query(db.ctx, sql.head, &.{.{ .text = scope }}, fixed.allocator());
            index = head.len == 1 and (std.fmt.parseInt(u64, head[0], 10) catch 0) == expected;
        }
        for (rows, 0..) |row, i| {
            fixed.reset();
            _ = try db.query(
                db.ctx,
                sql.insert,
                &.{ .{ .text = scope }, .{ .int = @intCast(expected + i) }, .{ .text = row } },
                fixed.allocator(),
            );
            if (index) {
                const node = treeNode(row) orelse {
                    index = false;
                    continue;
                };
                fixed.reset();
                _ = try db.query(db.ctx, sql.upsert, &.{
                    .{ .text = scope }, .{ .int = node }, .{ .int = @intCast(expected + i) },
                }, fixed.allocator());
            }
        }
        if (index) {
            fixed.reset();
            _ = try db.query(db.ctx, sql.upsert, &.{
                .{ .text = scope }, .{ .int = -1 }, .{ .int = @intCast(expected + rows.len) },
            }, fixed.allocator());
        }
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: std.mem.Allocator,
    ) Store.Error![]const []const u8 {
        const self: *Sqlite = @ptrCast(@alignCast(ctx.?));
        const n: i64 = @intCast(@min(limit, std.math.maxInt(i64)));
        std.debug.assert(scope.len > 0);
        return self.db.query(
            self.db.ctx,
            sql.read,
            &.{ .{ .text = scope }, .{ .int = @intCast(from) }, .{ .int = n } },
            arena,
        );
    }

    /// All bindings share the log and index schema. A stale index never replaces the log.
    const sql = .{
        .tree_schema = "CREATE TABLE IF NOT EXISTS zeptos_tree_index (scope TEXT NOT NULL, " ++
            "node INTEGER NOT NULL, position INTEGER NOT NULL, PRIMARY KEY(scope,node))",
        .head = "SELECT position FROM zeptos_tree_index WHERE scope=? AND node=-1",
        .upsert = "INSERT OR REPLACE INTO zeptos_tree_index(scope,node,position) VALUES(?,?,?)",
        .snapshot = "SELECT CASE WHEN i.node=-1 THEN i.position ELSE r.row END " ++
            "FROM zeptos_tree_index i LEFT JOIN zeptos_rows r ON r.scope=i.scope " ++
            "AND r.position=i.position WHERE i.scope=?1 AND (SELECT position FROM " ++
            "zeptos_tree_index WHERE scope=?1 AND node=-1)=(SELECT MAX(position)+1 " ++
            "FROM zeptos_rows WHERE scope=?1) ORDER BY i.node",
        .insert = "INSERT INTO zeptos_rows (scope, position, row) VALUES (?, ?, ?)",
        .lease = "SELECT substr(row,1,96) FROM zeptos_rows WHERE scope = ? " ++
            "AND row GLOB '{\"lease\":*' ORDER BY position DESC LIMIT 1",
        .length = "SELECT COALESCE(MAX(position) + 1, 0) FROM zeptos_rows WHERE scope = ?",
        .read = "SELECT row FROM zeptos_rows WHERE scope = ? AND position >= ? ORDER BY " ++
            "position LIMIT ?",
        .schema = "CREATE TABLE IF NOT EXISTS zeptos_rows (scope TEXT NOT NULL, position " ++
            "INTEGER NOT NULL, row TEXT NOT NULL, PRIMARY KEY (scope, position)) WITHOUT ROWID",
    };
};

/// A store in the tables `zeptos_rows` and `zeptos_tree_index` of a Postgres database, which
/// `init` creates, as the TypeScript package's `Store.postgres` keeps them. Any number of processes
/// and threads may use one database.
///
/// An append is one transaction in one round trip. It takes an advisory lock on its scope, so two
/// writers of one scope take turns, and a fenced one also shares the lock of the fence's scope, so
/// no other process takes the lease before the rows land. Locks end with the transaction and
/// statements have no names, so a pooler such as PgBouncer may sit in between.
pub const Postgres = struct {
    pool: host.postgres.Pool,

    pub const Options = struct {
        /// `postgres://user:password@host:port/database`. The connection uses TLS and verifies the
        /// server unless the host is this machine or the URL says `sslmode=disable`. A server with
        /// a certificate of its own authority needs `sslrootcert=FILE`.
        url: []const u8,
        /// The most connections open at once. A call past them waits for a free one.
        max_connections: u32 = 10,
        /// Hears why a call failed, in the server's words. Any thread may call it.
        fail: ?*const fn (message: []const u8) void = null,
    };

    pub const InitError = error{
        OutOfMemory,
        /// Not a Postgres URL, or an `sslmode` that would accept any server.
        InvalidUrl,
        /// The database cannot be reached, or refused the sign-in or the tables.
        Unavailable,
    };

    /// Connects, and creates the tables when the database has none. No call may run at `deinit`.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, options: Options) InitError!Postgres {
        var self: Postgres = .{ .pool = try .init(gpa, io, options.url, .{
            .max_connections = options.max_connections,
            .fail = options.fail,
        }) };
        errdefer self.pool.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        self.prepare(arena.allocator()) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unavailable,
        };
        return self;
    }

    pub fn deinit(self: *Postgres) void {
        self.pool.deinit();
    }

    pub fn store(self: *Postgres) Store {
        return .{
            .ctx = self,
            .concurrent = true,
            .append = append,
            .append_fenced = fenced,
            .read = read,
            .tree_snapshot = snapshot,
        };
    }

    /// Creates the tables under the lock that `Store.postgres` takes, since two `CREATE TABLE IF
    /// NOT EXISTS` at once can fail in Postgres. A role that may not create tables finds them.
    fn prepare(self: *Postgres, arena: std.mem.Allocator) Store.Error!void {
        const found = try self.ask(arena, &.{.{ .sql = sql.found }});
        if (found[0].len == 1 and std.mem.eql(u8, found[0][0], "t")) return;
        _ = try self.ask(arena, &.{
            .{ .sql = "BEGIN" },
            .{ .sql = sql.lock, .params = &.{.{ .text = "zeptos_rows" }} },
            .{ .sql = sql.schema },
            .{ .sql = sql.tree_schema },
            .{ .sql = "COMMIT" },
        });
    }

    /// Runs statements that may run twice.
    fn ask(
        self: *Postgres,
        arena: std.mem.Allocator,
        statements: []const host.postgres.Statement,
    ) Store.Error![]const host.postgres.Rows {
        var repeated = false;
        return self.pool.run(arena, statements, &repeated) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unavailable,
        };
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) Store.Error!void {
        const self: *Postgres = @ptrCast(@alignCast(ctx.?));
        return self.write(.{ .scope = scope, .expected = expected, .rows = rows });
    }

    fn fenced(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
        fence: Store.Fence,
    ) Store.Error!void {
        const self: *Postgres = @ptrCast(@alignCast(ctx.?));
        return self.write(.{
            .scope = scope,
            .expected = expected,
            .rows = rows,
            .fence = fence,
        });
    }

    const Append = struct {
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
        fence: ?Store.Fence = null,
    };

    fn write(self: *Postgres, a: Append) Store.Error!void {
        std.debug.assert(a.rows.len > 0);
        const Statement = host.postgres.Statement;
        const gpa = self.pool.gpa;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const indexed = try nodes(arena, a);
        // `Store.Fence.check` in SQL: the owner's row starts so, and then a deadline that is not 0.
        const held: ?[]const u8 = if (a.fence) |fence|
            try arena.print("{{\"lease\":\"{s}\",\"until\":", .{fence.owner})
        else
            null;
        const inbox: ?[]const u8 = if (a.fence) |fence| fence.scope else null;
        // A scope that fences itself takes only its own lock, which no shared one precedes.
        const shares = if (inbox) |scope| !std.mem.eql(u8, scope, a.scope) else false;
        const params = [_]host.postgres.Param{
            .{ .text = a.scope },
            .{ .int = a.expected },
            .{ .texts = a.rows },
            .{ .text = inbox },
            .{ .text = held },
            .{ .ints = if (indexed) |i| i.nodes else &.{} },
            .{ .ints = if (indexed) |i| i.positions else &.{} },
        };
        const insert: Statement = if (indexed != null)
            .{ .sql = sql.append_tree, .params = &params }
        else
            .{ .sql = sql.append, .params = params[0..5] };
        const all = [_]Statement{
            // Under another isolation level a writer that waited for the lock would not see the
            // rows it waited for.
            .{ .sql = "BEGIN ISOLATION LEVEL READ COMMITTED" },
            .{ .sql = sql.lock, .params = &.{.{ .text = a.scope }} },
            insert,
            .{ .sql = "COMMIT" },
        };
        const share: Statement = .{ .sql = sql.share, .params = &.{.{ .text = inbox }} };
        // The fence's lock comes first in every binding, so two appends never wait for each other.
        const statements = if (shares)
            try std.mem.concat(arena, Statement, &.{ all[0..1], &.{share}, all[1..] })
        else
            &all;
        var repeated = false;
        const inserted = inserted: {
            const answers = self.pool.run(arena, statements, &repeated) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Exists => break :inserted false,
                else => return error.Unavailable,
            };
            const count = answers[answers.len - 2];
            break :inserted count.len == 1 and !std.mem.eql(u8, count[0], "0");
        };
        // The attempt whose connection broke may have landed these rows.
        if (!inserted and !(repeated and try self.same(arena, a))) return error.Conflict;
    }

    fn same(self: *Postgres, arena: std.mem.Allocator, a: Append) Store.Error!bool {
        const rows = try read(self, a.scope, a.expected, @intCast(a.rows.len), arena);
        if (rows.len != a.rows.len) return false;
        for (rows, a.rows) |row, mine| if (!std.mem.eql(u8, row, mine)) return false;
        return true;
    }

    /// The last position of each node that an append to a tree saves, and the scope's length at
    /// node -1. Null for another scope, or for rows that no index follows.
    fn nodes(arena: std.mem.Allocator, a: Append) error{OutOfMemory}!?Index {
        if (!std.mem.startsWith(u8, a.scope, "tree/")) return null;
        var latest: std.AutoArrayHashMapUnmanaged(i64, i64) = .empty;
        for (a.rows, a.expected..) |row, position| {
            const node = treeNode(row) orelse return null;
            try latest.put(arena, node, @intCast(position));
        }
        try latest.put(arena, -1, @intCast(a.expected + a.rows.len));
        return .{ .nodes = latest.keys(), .positions = latest.values() };
    }

    const Index = struct { nodes: []const i64, positions: []const i64 };

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: std.mem.Allocator,
    ) Store.Error![]const []const u8 {
        const self: *Postgres = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(scope.len > 0);
        const answers = try self.ask(arena, &.{.{ .sql = sql.read, .params = &.{
            .{ .text = scope }, .{ .int = from }, .{ .int = limit },
        } }});
        return answers[0];
    }

    fn snapshot(
        ctx: ?*anyopaque,
        scope: []const u8,
        arena: std.mem.Allocator,
    ) Store.Error!?Store.Snapshot {
        const self: *Postgres = @ptrCast(@alignCast(ctx.?));
        const params = [_]host.postgres.Param{.{ .text = scope }};
        const answers = try self.ask(arena, &.{.{ .sql = sql.snapshot, .params = &params }});
        const rows = answers[0];
        if (rows.len == 0) return null;
        const count = std.fmt.parseInt(u32, rows[0], 10) catch return error.Unavailable;
        if (count < rows.len - 1) return error.Unavailable;
        return .{ .count = count, .rows = rows[1..] };
    }

    /// The tables and the locks are those of `postgresSql` in `bindings/ts/src/Store.ts`.
    const sql = .{
        .found = "SELECT to_regclass('zeptos_rows') IS NOT NULL AND " ++
            "to_regclass('zeptos_tree_index') IS NOT NULL",
        .lock = "SELECT pg_advisory_xact_lock(hashtext($1::text))",
        .share = "SELECT pg_advisory_xact_lock_shared(hashtext($1::text))",
        .append = landed ++ " SELECT count(*) FROM landed",
        .append_tree = landed ++ ", indexed AS (INSERT INTO zeptos_tree_index " ++
            "(scope, node, position) SELECT $1::text, t.node, t.position " ++
            "FROM unnest($6::bigint[], $7::bigint[]) AS t(node, position) " ++
            "WHERE EXISTS (SELECT 1 FROM landed) AND ($2::bigint = 0 OR $2::bigint = " ++
            "(SELECT position FROM zeptos_tree_index WHERE scope = $1::text AND node = -1)) " ++
            "ON CONFLICT (scope, node) DO UPDATE SET position = excluded.position) " ++
            "SELECT count(*) FROM landed",
        .read = "SELECT row FROM zeptos_rows WHERE scope = $1::text AND position >= $2::bigint " ++
            "ORDER BY position LIMIT $3::bigint",
        .schema = "CREATE TABLE IF NOT EXISTS zeptos_rows (scope TEXT NOT NULL, position BIGINT " ++
            "NOT NULL, row TEXT NOT NULL, PRIMARY KEY (scope, position))",
        .tree_schema = "CREATE TABLE IF NOT EXISTS zeptos_tree_index (scope TEXT NOT NULL, " ++
            "node INTEGER NOT NULL, position INTEGER NOT NULL, PRIMARY KEY (scope, node))",
        .snapshot = "SELECT CASE WHEN i.node = -1 THEN i.position::text ELSE r.row END " ++
            "FROM zeptos_tree_index i LEFT JOIN zeptos_rows r ON r.scope = i.scope " ++
            "AND r.position = i.position WHERE i.scope = $1::text AND (SELECT position FROM " ++
            "zeptos_tree_index WHERE scope = $1::text AND node = -1) = (SELECT MAX(position) + 1 " ++
            "FROM zeptos_rows WHERE scope = $1::text) ORDER BY i.node",
    };

    /// Inserts the rows when the scope is as long as the writer expects and the fence's last lease
    /// is its owner's.
    const landed = "WITH landed AS (INSERT INTO zeptos_rows (scope, position, row) " ++
        "SELECT $1::text, $2::bigint + t.n - 1, t.row " ++
        "FROM unnest($3::text[]) WITH ORDINALITY AS t(row, n) " ++
        "WHERE $2::bigint = (SELECT COALESCE(MAX(position) + 1, 0) FROM zeptos_rows " ++
        "WHERE scope = $1::text) AND ($4::text IS NULL OR COALESCE((SELECT " ++
        "left(row, length($5::text)) = $5::text AND " ++
        "substr(row, length($5::text) + 1, 1) ~ '^[1-9]$' FROM zeptos_rows " ++
        "WHERE scope = $4::text AND substr(row, 1, 9) = '{\"lease\":' " ++
        "ORDER BY position DESC LIMIT 1), false)) RETURNING position)";
};
