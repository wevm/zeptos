//! The store of `zeptos serve`: one append-only file per scope in a directory, `<home>/store`, each
//! row one JSON string on its own line. A comma ends each line of an append but its last, so an
//! append that a crash cut counts for none of its rows, and `append` returns after the `fsync`. An
//! exclusive lock on `lock` keeps a second server off the directory.
//!
//! The first use of a scope recovers its file, since a device acts on every row it reads. It drops
//! a last append that a crash cut, writes the last whole one again, and syncs the file and its
//! name. A power loss can keep an append's end and lose a page before it, which then reads as
//! zeros. JSON escapes a zero, so an append that holds one is cut too. The write comes first
//! because Linux counts the pages of a failed `fsync` as clean, and a later one skips them.
//!
//! Bounds: an open scope holds 8 bytes per row, the place of each line, and at most
//! `max_scopes` are open besides those in use. The rest are read again when they are next used.
//!
//! Each scope has a lock of its own, so appends to different scopes write and sync side by side,
//! and the file system commits syncs that overlap together. A fenced append also holds the fence's
//! scope, shared, so no lease lands between its check and its rows.
const std = @import("std");
const zeptos = @import("zeptos");

const Allocator = std.mem.Allocator;
const Store = zeptos.Store;
const assert = std.debug.assert;

/// The scopes whose rows' places are in memory.
const max_scopes = 1024;
/// The longest file name that the systems in use take, less room for the suffix.
const max_name = 240;

pub const Files = struct {
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    lock: std.Io.File,
    /// Guards `scopes` and each scope's `users`.
    mutex: std.Io.Mutex = .init,
    scopes: std.StringHashMapUnmanaged(*Scope) = .empty,

    const Scope = struct {
        name: []const u8,
        /// The calls that use the scope, which `forget` leaves alone.
        users: u32 = 0,
        /// Guards every field below.
        lock: std.Io.RwLock = .init,
        /// Whether the fields hold what the file does.
        loaded: bool = false,
        /// Where each row's line starts, and the end of the last.
        starts: std.ArrayList(u64) = .empty,
        /// The last lease row, for a fence.
        lease: ?u32 = null,
    };

    pub const OpenError = error{
        /// Another process serves the directory.
        InUse,
        /// The directory cannot be made or opened.
        Unavailable,
    };

    /// Opens the store in `path`, which it creates.
    pub fn open(gpa: Allocator, io: std.Io, path: []const u8) OpenError!Files {
        assert(path.len > 0);
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(io, path) catch return error.Unavailable;
        // `fsync` refuses the descriptor of a directory that was opened only to name files.
        const dir = cwd.openDir(io, path, .{ .iterate = true }) catch return error.Unavailable;
        errdefer dir.close(io);
        const lock = dir.createFile(io, "lock", .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = .fromMode(0o600),
        }) catch |err| return if (err == error.WouldBlock) error.InUse else error.Unavailable;
        return .{ .gpa = gpa, .io = io, .dir = dir, .lock = lock };
    }

    pub fn deinit(f: *Files) void {
        f.forget();
        f.scopes.deinit(f.gpa);
        f.lock.close(f.io);
        f.dir.close(f.io);
    }

    pub fn store(f: *Files) Store {
        return .{
            .ctx = f,
            .concurrent = true,
            .append = append,
            .append_fenced = appendFenced,
            .read = read,
        };
    }

    /// Drops the scopes that no call uses. The caller holds `mutex`, or is the last.
    fn forget(f: *Files) void {
        var it = f.scopes.iterator();
        while (it.next()) |entry| {
            const scope = entry.value_ptr.*;
            if (scope.users > 0) continue;
            f.scopes.removeByPtr(entry.key_ptr);
            scope.starts.deinit(f.gpa);
            f.gpa.free(scope.name);
            f.gpa.destroy(scope);
        }
    }

    /// Takes the scope with its lock and its rows' places, until `release`.
    fn acquire(f: *Files, name: []const u8, mode: Mode) Store.Error!*Scope {
        const scope = scope: {
            f.mutex.lockUncancelable(f.io);
            defer f.mutex.unlock(f.io);
            const scope = f.scopes.get(name) orelse try f.add(name);
            scope.users += 1;
            break :scope scope;
        };
        errdefer f.leave(scope);
        while (true) {
            if (mode == .shared) {
                scope.lock.lockSharedUncancelable(f.io);
                if (scope.loaded) return scope;
                scope.lock.unlockShared(f.io);
            }
            scope.lock.lockUncancelable(f.io);
            errdefer scope.lock.unlock(f.io);
            if (!scope.loaded) try f.load(scope);
            if (mode == .exclusive) return scope;
            scope.lock.unlock(f.io);
        }
    }

    const Mode = enum { shared, exclusive };

    fn add(f: *Files, name: []const u8) error{OutOfMemory}!*Scope {
        if (f.scopes.count() >= max_scopes) f.forget();
        const scope = try f.gpa.create(Scope);
        errdefer f.gpa.destroy(scope);
        scope.* = .{ .name = try f.gpa.dupe(u8, name) };
        errdefer f.gpa.free(scope.name);
        try f.scopes.put(f.gpa, scope.name, scope);
        return scope;
    }

    fn release(f: *Files, scope: *Scope, mode: Mode) void {
        switch (mode) {
            .shared => scope.lock.unlockShared(f.io),
            .exclusive => scope.lock.unlock(f.io),
        }
        f.leave(scope);
    }

    fn leave(f: *Files, scope: *Scope) void {
        f.mutex.lockUncancelable(f.io);
        defer f.mutex.unlock(f.io);
        assert(scope.users > 0);
        scope.users -= 1;
    }

    /// The file of a scope: its name with `%XX` for all but `a` to `z`, digits, `-`, `_`, and `.`,
    /// or for a long one its SHA-256. A capital is escaped, since macOS folds the case of names.
    fn nameOf(scope: []const u8, buffer: *[max_name + 8]u8) []const u8 {
        var out: std.Io.Writer = .fixed(buffer[0..max_name]);
        const written = written: {
            for (scope) |c| {
                const plain = std.ascii.isLower(c) or std.ascii.isDigit(c) or
                    c == '-' or c == '_' or c == '.';
                (if (plain) out.writeByte(c) else out.print("%{X:0>2}", .{c})) catch
                    break :written false;
            }
            break :written true;
        };
        if (!written) {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(scope, &digest, .{});
            // No scope's own name starts with `=`.
            return std.fmt.bufPrint(buffer, "={x}.jsonl", .{&digest}) catch unreachable;
        }
        const len = out.buffered().len;
        @memcpy(buffer[len..][0..".jsonl".len], ".jsonl");
        return buffer[0 .. len + ".jsonl".len];
    }

    /// Reads the rows' places from the scope's file. The caller holds its lock.
    fn load(f: *Files, scope: *Scope) Store.Error!void {
        scope.starts.clearRetainingCapacity();
        scope.lease = null;
        try scope.starts.append(f.gpa, 0);
        var name: [max_name + 8]u8 = undefined;
        if (f.dir.openFile(f.io, nameOf(scope.name, &name), .{ .mode = .read_write })) |file| {
            defer file.close(f.io);
            const buffer = try f.gpa.alloc(u8, 64 << 10);
            defer f.gpa.free(buffer);
            const last = try f.scan(file, scope, buffer);
            f.recover(file, last, buffer) catch return error.Unavailable;
        } else |err| if (err != error.FileNotFound) return error.Unavailable;
        scope.loaded = true;
    }

    /// The bytes of a file's last whole append.
    const Last = struct { start: u64 = 0, end: u64 = 0 };

    /// Reads the places of a file's rows, and returns the last whole append. What follows it is a
    /// write that a crash cut.
    fn scan(f: *Files, file: std.Io.File, loaded: *Scope, buffer: []u8) Store.Error!Last {
        const lease = "\"{\\\"lease\\\":";
        var head: [lease.len]u8 = undefined;
        var head_len: u32 = 0;
        var at: u64 = 0;
        var last: u8 = 0;
        // Whether the append being read holds a zero, which only a lost page leaves.
        var cut = false;
        // What the last whole append left.
        var whole: struct { starts: usize = 1, lease: ?u32 = null, last: Last = .{} } = .{};
        while (true) {
            const n = file.readPositionalAll(f.io, buffer, at) catch return error.Unavailable;
            for (buffer[0..n], at..) |c, i| {
                if (c != '\n') {
                    if (head_len < head.len) {
                        head[head_len] = c;
                        head_len += 1;
                    }
                    last = c;
                    cut = cut or c == 0;
                    continue;
                }
                const row: u32 = @intCast(loaded.starts.items.len - 1);
                if (std.mem.eql(u8, head[0..head_len], lease)) loaded.lease = row;
                head_len = 0;
                try loaded.starts.append(f.gpa, i + 1);
                // A zero in the place of the comma does not end the append.
                if (last == ',' or last == 0) continue;
                if (!cut) whole = .{
                    .starts = loaded.starts.items.len,
                    .lease = loaded.lease,
                    .last = .{ .start = whole.last.end, .end = i + 1 },
                };
                cut = false;
            }
            at += n;
            if (n < buffer.len) break;
        }
        loaded.starts.shrinkRetainingCapacity(whole.starts);
        loaded.lease = whole.lease;
        assert(loaded.starts.items.len > 0);
        assert(loaded.starts.getLast() == whole.last.end);
        return whole.last;
    }

    /// Makes what `scan` found durable: drops the bytes after the last whole append, writes that
    /// append again, and syncs the file and its name.
    fn recover(f: *Files, file: std.Io.File, last: Last, buffer: []u8) !void {
        assert(last.start <= last.end);
        try file.setLength(f.io, last.end);
        var at = last.start;
        while (at < last.end) {
            const part = buffer[0..@intCast(@min(buffer.len, last.end - at))];
            if (try file.readPositionalAll(f.io, part, at) != part.len) return error.Unexpected;
            try file.writePositionalAll(f.io, part, at);
            at += part.len;
        }
        try file.sync(f.io);
        try f.syncNames();
    }

    /// Syncs the directory, where a new file's name lives.
    fn syncNames(f: *Files) !void {
        const names: std.Io.File = .{ .handle = f.dir.handle, .flags = .{ .nonblocking = false } };
        try names.sync(f.io);
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) Store.Error!void {
        const f: *Files = @ptrCast(@alignCast(ctx.?));
        const known = try f.acquire(scope, .exclusive);
        defer f.release(known, .exclusive);
        return f.insert(known, expected, rows);
    }

    /// Appends rows to a scope whose lock the caller holds.
    fn insert(
        f: *Files,
        known: *Scope,
        expected: u32,
        rows: []const []const u8,
    ) Store.Error!void {
        assert(rows.len > 0);
        assert(known.loaded);
        const last = known.starts.items.len - 1;
        if (last != expected) return error.Conflict;
        try known.starts.ensureUnusedCapacity(f.gpa, rows.len);
        const start = known.starts.items[last];
        var bytes: std.Io.Writer.Allocating = .init(f.gpa);
        defer bytes.deinit();
        {
            errdefer known.starts.shrinkRetainingCapacity(last + 1);
            for (rows, 1..) |row, count| {
                std.json.Stringify.value(row, .{}, &bytes.writer) catch return error.OutOfMemory;
                const end = if (count < rows.len) ",\n" else "\n";
                bytes.writer.writeAll(end) catch return error.OutOfMemory;
                known.starts.appendAssumeCapacity(start + bytes.written().len);
            }
        }
        f.write(known.name, .{ .at = start, .bytes = bytes.written() }) catch {
            // What the file holds now is unknown, so the next call reads it again.
            known.loaded = false;
            return error.Unavailable;
        };
        for (rows, expected..) |row, position| {
            if (std.mem.startsWith(u8, row, "{\"lease\":")) known.lease = @intCast(position);
        }
        assert(known.starts.items.len == expected + rows.len + 1);
    }

    fn write(f: *Files, scope: []const u8, line: struct { at: u64, bytes: []const u8 }) !void {
        var name: [max_name + 8]u8 = undefined;
        const file = try f.dir.createFile(f.io, nameOf(scope, &name), .{
            .truncate = false,
            .permissions = .fromMode(0o600),
        });
        defer file.close(f.io);
        // A failed append leaves no row, unless this fails too and the next call finds them.
        errdefer file.setLength(f.io, line.at) catch {};
        try file.writePositionalAll(f.io, line.bytes, line.at);
        try file.sync(f.io);
        if (line.at == 0) try f.syncNames();
    }

    fn appendFenced(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
        fence: Store.Fence,
    ) Store.Error!void {
        const f: *Files = @ptrCast(@alignCast(ctx.?));
        // One order for every pair of scopes, so two appends never wait for each other.
        const order = std.mem.order(u8, fence.scope, scope);
        const first = if (order == .lt) try f.acquire(fence.scope, .shared) else null;
        defer if (first) |held| f.release(held, .shared);
        const target = try f.acquire(scope, .exclusive);
        defer f.release(target, .exclusive);
        const last = if (order == .gt) try f.acquire(fence.scope, .shared) else null;
        defer if (last) |held| f.release(held, .shared);
        const holder = first orelse last orelse target;
        const at = holder.lease orelse return error.Conflict;
        var arena: std.heap.ArenaAllocator = .init(f.gpa);
        defer arena.deinit();
        const lease = try f.rowsOf(holder, .{ .from = at, .limit = 1 }, arena.allocator());
        if (lease.len != 1) return error.Unavailable;
        try fence.check(lease[0]);
        return f.insert(target, expected, rows);
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: Allocator,
    ) Store.Error![]const []const u8 {
        const f: *Files = @ptrCast(@alignCast(ctx.?));
        const known = try f.acquire(scope, .shared);
        defer f.release(known, .shared);
        return f.rowsOf(known, .{ .from = from, .limit = limit }, arena);
    }

    /// Reads rows of a scope whose lock the caller holds.
    fn rowsOf(
        f: *Files,
        known: *const Scope,
        range: struct { from: u32, limit: u32 },
        arena: Allocator,
    ) Store.Error![]const []const u8 {
        const from = range.from;
        const limit = range.limit;
        const starts = known.starts.items;
        const count = starts.len - 1;
        if (from >= count or limit == 0) return &.{};
        const lines = starts[from .. @min(count, @as(u64, from) + limit) + 1];
        const bytes = try arena.alloc(u8, @intCast(lines[lines.len - 1] - lines[0]));
        var name: [max_name + 8]u8 = undefined;
        const file = f.dir.openFile(f.io, nameOf(known.name, &name), .{}) catch
            return error.Unavailable;
        defer file.close(f.io);
        const n = file.readPositionalAll(f.io, bytes, lines[0]) catch return error.Unavailable;
        if (n != bytes.len) return error.Unavailable;
        const rows = try arena.alloc([]const u8, lines.len - 1);
        for (rows, lines[0 .. lines.len - 1], lines[1..]) |*row, start, end| {
            const whole = bytes[@intCast(start - lines[0])..@intCast(end - 1 - lines[0])];
            const line = std.mem.trimEnd(u8, whole, ",");
            row.* = std.json.parseFromSliceLeaky([]const u8, arena, line, .{}) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.Unavailable;
        }
        return rows;
    }
};
