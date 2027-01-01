//! The store of `zeptos serve`: one append-only file per scope in a directory, `<home>/store`, each
//! row a line of its own. An exclusive lock on `lock` keeps a second server off the directory.
//!
//! A line holds the row as a JSON string, a space, or `+` for a row after the first of its append,
//! and the CRC-32 of the line and its place in the file as 8 hexadecimal digits. A comma ends each
//! line of an append but its last, so an append that a crash cut counts for none of its rows.
//! `append` returns after the `fsync`. It then writes a seal over the end, without another `fsync`:
//! the CRC-32 of the seal's own place between two `=`. The next append overwrites it.
//!
//! The first use of a scope recovers its file, since a device acts on every row it reads. It drops
//! a last append that a crash cut, writes the last whole one again, and syncs the file and its
//! name. The write comes first because Linux counts the pages of a failed `fsync` as clean, and a
//! later one skips them.
//!
//! Damage: a crash can cut only the last append, and no seal follows it. So a bad line with a seal
//! or the first line of a later append behind it is an acknowledged row that went bad. The scope
//! then answers no call, and `report` hears where the file broke. A power loss may take the seal,
//! and damage in the last append then reads as a cut one. A read checks each row again, so damage
//! that comes after the first use fails the read.
//!
//! A file from before the checksums holds lines of a JSON string alone, which are read as they are.
//! A power loss leaves zeros in the place of a lost page, and JSON escapes a zero, so such an append
//! that holds one is cut too. A server from before the checksums does not read a file that has some.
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

/// The bytes of a line after its row: the mark and the checksum.
const sum_len = 9;
/// The bytes of a seal, no more than those of the shortest append.
const seal_len = 10;
/// The scopes whose rows' places are in memory.
const max_scopes = 1024;
/// The longest file name that the systems in use take, less room for the suffix.
const max_name = 240;

pub const Files = struct {
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    lock: std.Io.File,
    /// Hears once of each damaged file, with its name and the place of the first bad line.
    report: ?*const fn (file: []const u8, at: u64) void = null,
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
        /// Whether an acknowledged row went bad. The scope then answers no call until a restart.
        damaged: bool = false,
    };

    pub const OpenError = error{
        /// Another process serves the directory.
        InUse,
        /// The directory cannot be opened.
        Unavailable,
    };

    /// Opens the store in the directory `path`.
    pub fn open(gpa: Allocator, io: std.Io, path: []const u8) OpenError!Files {
        assert(path.len > 0);
        const cwd = std.Io.Dir.cwd();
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
        if (scope.damaged) return error.Unavailable;
        scope.starts.clearRetainingCapacity();
        scope.lease = null;
        try scope.starts.append(f.gpa, 0);
        var buf: [max_name + 8]u8 = undefined;
        const name = nameOf(scope.name, &buf);
        if (f.dir.openFile(f.io, name, .{ .mode = .read_write })) |file| {
            defer file.close(f.io);
            const buffer = try f.gpa.alloc(u8, 64 << 10);
            defer f.gpa.free(buffer);
            const found = try f.scan(file, scope, buffer);
            if (found.damage) |at| {
                scope.damaged = true;
                if (f.report) |report| report(name, at);
                return error.Unavailable;
            }
            f.recover(file, found, buffer) catch return error.Unavailable;
        } else |err| if (err != error.FileNotFound) return error.Unavailable;
        scope.loaded = true;
    }

    /// What `scan` finds in a file.
    const Found = struct {
        /// The bytes of the last whole append. What follows it is a seal, or a write that a crash cut.
        start: u64 = 0,
        end: u64 = 0,
        /// Whether a seal ends the file.
        sealed: bool = false,
        /// The first bad line, when an acknowledged append holds it.
        damage: ?u64 = null,
    };

    /// Reads the places of a file's rows.
    fn scan(f: *Files, file: std.Io.File, loaded: *Scope, buffer: []u8) Store.Error!Found {
        const size = file.length(f.io) catch return error.Unavailable;
        var found: Found = .{};
        if (size >= seal_len) {
            var tail: [seal_len]u8 = undefined;
            const n = file.readPositionalAll(f.io, &tail, size - seal_len) catch
                return error.Unavailable;
            found.sealed = n == seal_len and std.mem.eql(u8, &tail, &sealFor(size - seal_len));
        }
        // The bytes of the lines, without a seal.
        const stop = if (found.sealed) size - seal_len else size;
        var reader: Reader = .{ .gpa = f.gpa, .scope = loaded };
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(f.gpa);
        var at: u64 = 0;
        while (at < stop) {
            const part = buffer[0..@intCast(@min(buffer.len, stop - at))];
            const n = file.readPositionalAll(f.io, part, at) catch return error.Unavailable;
            if (n != part.len) return error.Unavailable;
            at += n;
            var rest: []const u8 = part;
            while (std.mem.indexOfScalar(u8, rest, '\n')) |end| {
                try line.appendSlice(f.gpa, rest[0..end]);
                rest = rest[end + 1 ..];
                found.damage = try reader.take(line.items);
                if (found.damage != null) return found;
                line.clearRetainingCapacity();
            }
            try line.appendSlice(f.gpa, rest);
        }
        found.start = reader.start;
        found.end = reader.end;
        // A seal lands only once the append before it is on the drive.
        if (found.sealed and found.end != stop)
            found.damage = reader.bad orelse loaded.starts.getLast();
        loaded.starts.shrinkRetainingCapacity(reader.rows + 1);
        loaded.lease = reader.lease;
        assert(loaded.starts.getLast() == found.end);
        return found;
    }

    /// Reads a file's lines in order into a scope.
    const Reader = struct {
        gpa: Allocator,
        scope: *Scope,
        /// The bytes of the last whole append, the rows up to its end, and the last lease of those.
        start: u64 = 0,
        end: u64 = 0,
        rows: u32 = 0,
        lease: ?u32 = null,
        /// Where the append being read starts, and whether it holds a bad line.
        append: u64 = 0,
        cut: bool = false,
        /// The first bad line after the last whole append.
        bad: ?u64 = null,

        /// Reads the next line, without its newline. Returns the place of the first bad line once
        /// this one shows that an acknowledged append holds it.
        fn take(r: *Reader, text: []const u8) error{OutOfMemory}!?u64 {
            const scope = r.scope;
            const start = scope.starts.getLast();
            assert(start >= r.append);
            const line: Line = .from(text, start);
            // An append starts only once the drive holds those before it.
            if (line.kind == .first and (r.bad != null or start != r.append))
                return r.bad orelse r.append;
            const good = switch (line.kind) {
                .first, .plain => true,
                .later => start != r.append,
                .bad => false,
            };
            if (!good) {
                r.bad = r.bad orelse start;
                r.cut = true;
                if (joinsAppends(text, start)) return r.bad;
            }
            const row: u32 = @intCast(scope.starts.items.len - 1);
            if (std.mem.startsWith(u8, text, "\"{\\\"lease\\\":")) scope.lease = row;
            try scope.starts.append(r.gpa, start + text.len + 1);
            if (line.more) return null;
            r.append = scope.starts.getLast();
            if (!r.cut) {
                r.rows = row + 1;
                r.lease = scope.lease;
                r.start = r.end;
                r.end = r.append;
                // An old server kept a cut append before a whole one, and only its rows are lost.
                r.bad = null;
            }
            r.cut = false;
            return null;
        }

        /// Whether the bad line `text` at `start` holds the first line of a later append, since the
        /// newline before it went bad.
        fn joinsAppends(text: []const u8, start: u64) bool {
            var from: u64 = sum_len + 1;
            while (std.mem.indexOfScalarPos(u8, text, @intCast(from), '"')) |i| : (from = i + 1) {
                assert(i > sum_len);
                const mark = text[i - sum_len - 1];
                if (mark != ' ' and mark != '+') continue;
                if (Line.from(text[i..], start + i).kind == .first) return true;
            }
            return false;
        }
    };

    /// Makes what `scan` found durable: drops the bytes after the last whole append, writes that
    /// append again, and syncs the file and its name.
    fn recover(f: *Files, file: std.Io.File, found: Found, buffer: []u8) !void {
        assert(found.start <= found.end);
        assert(found.damage == null);
        if (!found.sealed) try file.setLength(f.io, found.end);
        var at = found.start;
        while (at < found.end) {
            const part = buffer[0..@intCast(@min(buffer.len, found.end - at))];
            if (try file.readPositionalAll(f.io, part, at) != part.len) return error.Unexpected;
            try file.writePositionalAll(f.io, part, at);
            at += part.len;
        }
        try file.sync(f.io);
        try f.syncNames();
        if (!found.sealed) f.seal(file, found.end);
    }

    /// Writes the seal after the last append, which the drive holds. No sync follows. A file without
    /// one reads the same, so a failed write fails nothing.
    fn seal(f: *Files, file: std.Io.File, at: u64) void {
        file.writePositionalAll(f.io, &sealFor(at), at) catch |err|
            if (err == error.Canceled) f.io.recancel();
    }

    /// The seal of a file whose last append ends at `at`.
    fn sealFor(at: u64) [seal_len]u8 {
        var out: [seal_len]u8 = undefined;
        out[0] = '=';
        out[1..9].* = sumOf("=", false, at);
        // No newline: one that outlived the append written over it could end a line of that append.
        out[9] = '=';
        return out;
    }

    /// The checksum of `text`, which starts at `at` in a file, as hexadecimal digits.
    fn sumOf(text: []const u8, more: bool, at: u64) [8]u8 {
        var crc: std.hash.Crc32 = .init();
        crc.update(text);
        crc.update(if (more) "," else "");
        crc.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, at)));
        var out: [8]u8 = undefined;
        _ = std.fmt.bufPrint(&out, "{x:0>8}", .{crc.final()}) catch unreachable;
        return out;
    }

    /// A line of a file, without its newline.
    const Line = struct {
        kind: enum {
            /// It holds the first row of an append.
            first,
            /// It holds a later row of an append.
            later,
            /// It holds a row without a checksum.
            plain,
            /// Its checksum differs, or it is no line that the store writes.
            bad,
        },
        /// Whether its append has more lines.
        more: bool,
        /// The row's JSON string.
        json: []const u8,

        /// Whether `body` is one JSON string as the store wrote it. A flipped bit can end a line inside a
        /// row, or make the last digit of a checksum a quote.
        fn isString(body: []const u8) bool {
            if (body[0] != '"') return false;
            if (std.mem.indexOfScalar(u8, body, 0) != null) return false;
            var i: u64 = 1;
            while (i < body.len) : (i += 1) switch (body[@intCast(i)]) {
                '"' => return i + 1 == body.len,
                '\\' => i += 1,
                else => {},
            };
            return false;
        }

        /// Reads the line `text` that starts at `at` in the file.
        fn from(text: []const u8, at: u64) Line {
            const comma = std.mem.endsWith(u8, text, ",");
            const body = text[0 .. text.len - @intFromBool(comma)];
            // A zero in the place of the comma does not end the append.
            const more = comma or std.mem.endsWith(u8, text, "\x00");
            const bad: Line = .{ .kind = .bad, .more = more, .json = "" };
            if (body.len < 2) return bad;
            if (isString(body)) return .{ .kind = .plain, .more = more, .json = body };
            if (body.len < 2 + sum_len) return bad;
            const marked = body[0 .. body.len - 8];
            const json = marked[0 .. marked.len - 1];
            if (!std.mem.eql(u8, body[marked.len..], &sumOf(marked, comma, at))) return bad;
            return .{ .kind = switch (marked[json.len]) {
                ' ' => .first,
                '+' => .later,
                else => return bad,
            }, .more = more, .json = json };
        }
    };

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
                const at = bytes.written().len;
                std.json.Stringify.value(row, .{}, &bytes.writer) catch return error.OutOfMemory;
                bytes.writer.writeByte(if (count == 1) ' ' else '+') catch return error.OutOfMemory;
                const more = count < rows.len;
                const sum = sumOf(bytes.written()[at..], more, start + at);
                bytes.writer.print("{s}{s}\n", .{ &sum, if (more) "," else "" }) catch
                    return error.OutOfMemory;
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
        f.seal(file, line.at + line.bytes.len);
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
            const line: Line = .from(whole, start);
            if (line.kind == .bad) return error.Unavailable;
            row.* = std.json.parseFromSliceLeaky([]const u8, arena, line.json, .{}) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.Unavailable;
        }
        return rows;
    }
};
