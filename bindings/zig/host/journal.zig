//! The native host's journal store: one file per session, `<home>/sessions/<id>.journal`, that
//! holds the records the engine sends in `store` operations, in the order it sends them, and
//! hands them back for a `resume`.
//!
//! The file starts with an 8-byte header, `zeptosJ` and the format version, 1. A sequence of
//! frames follows, one per append: a 12-byte head, then the payload, every entry of the append
//! as a little-endian u32 length and its bytes. The head holds the payload's length, the CRC-32
//! (ISO-HDLC) of the payload, and the CRC-32 of those 8 bytes, each a little-endian u32. A file
//! without the header is version 0, which framed each entry alone: `open` reads it and rewrites
//! it as version 1.
//!
//! A 12-byte seal ends the file once its last frame is on the drive: 4 bytes of 0xff, the seal's own
//! offset, and the CRC-32 of those 8 bytes. It has the form of a frame's head with a length no file
//! holds, so a host from before the seal drops it as a cut append. The next append overwrites it.
//!
//! Torn and corrupt: only the last append can be cut, since every append syncs before the next
//! one starts. A crash may leave any part of it on disk, cut short, extended with zeros, or with
//! its pages in any order (ext4 and XFS write a file's pages unordered before a sync). So a bad
//! frame with no valid frame after it is the cut append, which was never answered: `open` drops
//! it and the next append overwrites it. A bad frame followed by a valid one, or by a seal, is
//! corruption of an answered append, and `open` refuses the file with `Corrupt`. With `salvage` it keeps the
//! frames before the bad one instead, and copies the whole file to `<name>.corrupt` first, or to
//! `<name>.corrupt.N` when an earlier salvage left a copy there.
//!
//! `append` writes the seal after its sync and syncs it no more, so a step still costs one sync. A
//! power loss may take the seal, and a flipped bit in the last answered append then reads as a cut
//! append. A checkpoint's file holds its seal before the rename that names it, so no crash cuts
//! either. `open` refuses a bad checkpoint that starts the file even after a cut append took its seal.
//!
//! Durability: `append` writes every entry it is given with one positional write and then
//! syncs the file once, and the drive loop answers the `store` operations only after the sync.
//! On Darwin the sync adds `F_FULLFSYNC` after `fsync`, since `fsync` there leaves the drive's
//! cache unflushed (fsync(2) on macOS). A new file and a rename sync the directory, so the name
//! survives a power loss too. The drive loop passes every `store` operation queued at once, so a step's result and
//! the next step's intent share one sync, as `specs/006-journal` Decisions allow (results ride with
//! the next write). A step acts only after its intent is synced, so each step costs one sync.
//!
//! Checkpoints: with `checkpoints` set, an append that holds an engine checkpoint record starts
//! the file again from the last one. It writes `<name>.tmp` with the header and the entries from
//! that checkpoint on, syncs it, renames it over the journal, and syncs the directory. The
//! checkpoint holds the session as every earlier record left it (`specs/006-journal` J1), so a
//! resume reads only the checkpoint and what follows it. The tree's log holds no engine records and
//! leaves `checkpoints` unset.
//!
//! Design choices:
//! - Frames are binary with a CRC. The engine's records are bytes, and a CRC tells a torn frame
//!   from a flipped bit.
//! - One frame per append, so an append that a crash cut returns none of its entries.
//! - The file has no owner lock.
//! - `open` refuses a file larger than `max_bytes` with `TooLarge`.
//! - A failed write or sync stops the engine with its turn open, and `zeptos exec` exits with the
//!   failure, so `--resume` ends the turn once. A cancelation during either returns `Canceled`.
//!
//! An agent tree's child also keeps its records in memory (`kept`), so the host can close its
//! idle engine and resume it from them, and an ephemeral child keeps them only there (`memory`).
//! A host that keeps sessions in a store of its own, as the Zig SDK does, gives a `Store`, and
//! the journal appends to a scope there instead of a file (`external`).
const std = @import("std");
const builtin = @import("builtin");

/// The first bytes of a version 1 file: the name and the version.
const magic = "zeptosJ\x01";

/// The bytes of a seal.
const seal_len = 12;

/// The most copies of a damaged file that salvages keep beside it.
const max_copies = 1000;

/// The largest file `open` reads. Checkpoints keep a session's file near twice its history, and
/// a request is at most 32 MiB (`Limits.request_bytes`), so a healthy session stays below it.
pub const max_bytes: u64 = 256 << 20;

/// The type byte of the engine's checkpoint record, whose first 12 bytes are 0
/// (`checkpoint_record` in `src/engine`).
const checkpoint_type: u8 = 6;

/// Whether `entry` is an engine checkpoint record, which holds every earlier record's effect.
pub fn isCheckpoint(entry: []const u8) bool {
    return entry.len >= 16 and entry[12] == checkpoint_type and
        std.mem.allEqual(u8, entry[0..12], 0);
}

/// Whether the bad frame at the start of a file, `bytes` from its head on, begins with a checkpoint
/// record. One flipped bit among the record's 12 zeros still reads as one. The type must match, since
/// the types beside it start files whose first append a crash can cut.
fn wasCheckpoint(bytes: []const u8) bool {
    // The frame's head and the entry's length come before the record.
    const at = 12 + 4;
    if (bytes.len < at + 16) return false;
    var flipped: u32 = 0;
    for (bytes[at..][0..12]) |b| flipped += @popCount(b);
    return flipped <= 1 and bytes[at + 12] == checkpoint_type;
}

/// The entries from the last checkpoint on, which a resume reads. The engine skips the earlier
/// ones too, so this only saves their encoding.
pub fn fromCheckpoint(entries: []const []const u8) []const []const u8 {
    var i = entries.len;
    while (i > 0) : (i -= 1) if (isCheckpoint(entries[i - 1])) return entries[i - 1 ..];
    return entries;
}

/// Writes the engine's `resume` command for `entries`, a journal's records in order, each as
/// base64, from the last checkpoint on.
pub fn writeResume(w: *std.Io.Writer, entries: []const []const u8) std.Io.Writer.Error!void {
    try w.writeAll("{\"type\":\"resume\",\"entries\":[");
    for (fromCheckpoint(entries), 0..) |entry, i| {
        try w.writeAll(if (i == 0) "\"" else ",\"");
        try std.base64.standard.Encoder.encodeWriter(w, entry);
        try w.writeByte('"');
    }
    try w.writeAll("]}");
}

/// A host's store of scopes, each a list of entries, which a journal appends to in place of a
/// file. Its functions may run on several threads at once.
pub const Store = struct {
    ctx: ?*anyopaque,
    /// Appends `entries` to `scope` when it holds `expected` entries. False when it did not,
    /// which fails the append. Once it returns true the entries are durable.
    append: *const fn (
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        entries: []const []const u8,
    ) bool,
    /// Appends the entries of `scope` to `entries`, each owned by `gpa`. False when the store
    /// cannot be read.
    load: *const fn (
        ctx: ?*anyopaque,
        scope: []const u8,
        gpa: std.mem.Allocator,
        entries: *std.ArrayList([]u8),
    ) bool,
};

/// How `open` treats the file.
pub const Mode = enum {
    /// Creates the file when it is missing.
    create,
    /// Fails with `FileNotFound` when the file is missing.
    open,
    /// As `open`, and keeps the frames before the first bad one where `open` returns `Corrupt`.
    salvage,
};

pub const Journal = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Null for a journal kept only in memory or in a store.
    file: ?std.Io.File,
    /// The directory of `file`, which the caller keeps open while the journal lives.
    dir: ?std.Io.Dir = null,
    /// The file's name in `dir`, owned by `gpa`.
    name: []u8 = &.{},
    /// An append that holds an engine checkpoint drops the entries before it, from the file and
    /// from `kept`.
    checkpoints: bool = false,
    /// The store and the scope, owned by `gpa`, of a journal kept in a host's store.
    store: ?Store = null,
    scope: []u8 = &.{},
    /// The entries the store's scope holds.
    count: u32 = 0,
    /// Where `append` also copies each entry, owned by `gpa`, when set.
    kept: ?*std.ArrayList([]u8) = null,
    /// The end of the last complete frame, where the next frame goes.
    end: u64,

    pub const OpenError = error{
        OutOfMemory,
        /// The file holds a frame the store never writes, followed by a valid one, or starts with
        /// a checkpoint's bad frame.
        Corrupt,
        /// The file cannot be opened, read, or created.
        Unavailable,
        /// The file is larger than `max_bytes`.
        TooLarge,
        /// The file's header names a format version this store does not read.
        Unsupported,
        Canceled,
    };

    /// Opens the journal `name` in `dir` and appends the entries it holds to `entries`, each
    /// owned by `gpa`. `dir` must stay open while the journal lives.
    pub fn open(
        gpa: std.mem.Allocator,
        io: std.Io,
        dir: std.Io.Dir,
        name: []const u8,
        mode: Mode,
        entries: *std.ArrayList([]u8),
    ) (OpenError || error{FileNotFound})!Journal {
        const file = if (mode == .create)
            dir.createFile(
                io,
                name,
                .{ .read = true, .truncate = false },
            ) catch return error.Unavailable
        else
            dir.openFile(io, name, .{ .mode = .read_write }) catch |err| return switch (err) {
                error.FileNotFound => error.FileNotFound,
                else => error.Unavailable,
            };
        var j: Journal = .{ .gpa = gpa, .io = io, .file = file, .dir = dir, .end = 0 };
        errdefer j.deinit();
        j.name = try gpa.dupe(u8, name);
        const size = file.length(io) catch return error.Unavailable;
        if (size > max_bytes) return error.TooLarge;
        const bytes = try gpa.alloc(u8, @intCast(size));
        defer gpa.free(bytes);
        const read = file.readPositionalAll(io, bytes, 0) catch return error.Unavailable;
        if (read != bytes.len) return error.Unavailable;
        const first = entries.items.len;
        errdefer {
            for (entries.items[first..]) |entry| gpa.free(entry);
            entries.shrinkRetainingCapacity(first);
        }
        if (bytes.len < magic.len) {
            // A new file, or one whose header a crash cut: it holds no entry.
            try j.rewrite(&.{});
            return j;
        }
        if (!std.mem.eql(u8, bytes[0..magic.len], magic)) {
            if (std.mem.eql(u8, bytes[0 .. magic.len - 1], magic[0 .. magic.len - 1]))
                return error.Unsupported;
            // Version 0 frames each entry alone. It is read once and rewritten as version 1.
            const read_to = try parse(gpa, bytes, 0, 0, mode == .salvage, entries);
            if (read_to.end < bytes.len and mode == .salvage) try j.keepCopy(bytes);
            try j.rewrite(@ptrCast(entries.items[first..]));
            return j;
        }
        const valid = try parse(gpa, bytes, magic.len, 1, mode == .salvage, entries);
        j.end = valid.end;
        const whole = valid.sealed and valid.end + seal_len == bytes.len;
        if (valid.end < bytes.len and !whole) {
            if (mode == .salvage) try j.keepCopy(bytes);
            // A torn frame was never answered. Its bytes go, so an append shorter than it leaves
            // no tail that a later open reads as a frame (`bindings/zig/sim/store.zig`).
            file.setLength(io, valid.end) catch return error.Unavailable;
        }
        // `replace` syncs a checkpoint's frame before it names the file, so that frame alone
        // needs no second write.
        const replaced = valid.last == magic.len and entries.items.len > first and
            isCheckpoint(entries.items[first]);
        try j.settle(if (replaced) &.{} else bytes[@intCast(valid.last)..@intCast(valid.end)]);
        if (!whole) j.seal();
        return j;
    }

    /// Makes what `open` read durable before it returns: writes `tail`, the last frame, again,
    /// then syncs the file and its name. A process that died between an append's write and its
    /// sync, or between a rename and the directory's, left bytes that only the page cache holds.
    /// A sync that failed marked them clean, so a later sync alone skips them. The host acts on
    /// every record it reads here, so a power loss must not take one back. The cut of a torn or
    /// damaged tail is synced with them.
    fn settle(self: *Journal, tail: []const u8) OpenError!void {
        const file = self.file.?;
        std.debug.assert(tail.len <= self.end);
        file.writePositionalAll(self.io, tail, self.end - tail.len) catch |err|
            return if (err == error.Canceled) error.Canceled else error.Unavailable;
        syncFile(self.io, file) catch |err|
            return if (err == error.Canceled) error.Canceled else error.Unavailable;
        try self.syncName();
    }

    /// Writes the seal after the last frame, which the drive holds. No sync follows. A file without
    /// one reads the same, so a failed write fails nothing.
    fn seal(self: *Journal) void {
        std.debug.assert(self.end >= magic.len);
        const bytes = sealFor(self.end);
        self.file.?.writePositionalAll(self.io, &bytes, self.end) catch |err|
            if (err == error.Canceled) self.io.recancel();
    }

    /// A journal with no file that keeps each appended entry in `kept`.
    pub fn memory(gpa: std.mem.Allocator, io: std.Io, kept: *std.ArrayList([]u8)) Journal {
        return .{ .gpa = gpa, .io = io, .file = null, .end = 0, .kept = kept };
    }

    /// The journal `scope` in `store`, whose entries it appends to `entries`, each owned by `gpa`.
    pub fn external(
        gpa: std.mem.Allocator,
        io: std.Io,
        store: Store,
        scope: []const u8,
        entries: *std.ArrayList([]u8),
    ) error{ OutOfMemory, Unavailable }!Journal {
        const first = entries.items.len;
        if (!store.load(store.ctx, scope, gpa, entries)) return error.Unavailable;
        errdefer {
            for (entries.items[first..]) |entry| gpa.free(entry);
            entries.shrinkRetainingCapacity(first);
        }
        std.debug.assert(entries.items.len >= first);
        const count = std.math.cast(u32, entries.items.len - first) orelse
            return error.Unavailable;
        return .{
            .gpa = gpa,
            .io = io,
            .file = null,
            .end = 0,
            .store = store,
            .scope = try gpa.dupe(u8, scope),
            .count = count,
        };
    }

    pub fn deinit(self: *Journal) void {
        if (self.file) |f| f.close(self.io);
        self.gpa.free(self.name);
        self.gpa.free(self.scope);
    }

    pub const AppendError = error{ OutOfMemory, WriteFailed, SyncFailed, Canceled };

    /// Appends `entries` in order with one write and one sync. Once it returns they are durable.
    pub fn append(self: *Journal, entries: []const []const u8) AppendError!void {
        std.debug.assert(entries.len > 0);
        // The entries from the last checkpoint on, which replace the journal's.
        const from: ?u64 = if (self.checkpoints) last: {
            var i = entries.len;
            while (i > 0) : (i -= 1) if (isCheckpoint(entries[i - 1])) break :last i - 1;
            break :last null;
        } else null;
        if (self.file) |file| {
            if (from) |c| {
                try self.replace(entries[c..]);
            } else {
                const written = try writeFrame(self.io, file, self.end, "", entries);
                try syncFile(self.io, file);
                self.end += written;
                self.seal();
            }
        } else if (self.store) |store| {
            // A scope holds fewer than 2^32 entries, as `external` checks when it loads one.
            const count = std.math.cast(u32, self.count + entries.len) orelse
                return error.WriteFailed;
            if (!store.append(store.ctx, self.scope, self.count, entries)) return error.WriteFailed;
            self.count = count;
        }
        // The copies follow the file, so they hold only what is durable.
        const kept = self.kept orelse return;
        const copy = entries[from orelse 0 ..];
        try kept.ensureUnusedCapacity(self.gpa, copy.len);
        const first = kept.items.len;
        errdefer {
            for (kept.items[first..]) |entry| self.gpa.free(entry);
            kept.shrinkRetainingCapacity(first);
        }
        for (copy) |entry| kept.appendAssumeCapacity(try self.gpa.dupe(u8, entry));
        if (from == null) return;
        errdefer comptime unreachable;
        for (kept.items[0..first]) |entry| self.gpa.free(entry);
        @memmove(kept.items[0..copy.len], kept.items[first..]);
        kept.shrinkRetainingCapacity(copy.len);
    }

    /// Starts the file again with the header, `entries` and a seal: writes `<name>.tmp`, syncs it,
    /// renames it over the journal, and syncs the directory, so a crash leaves the old file or
    /// the new one.
    fn replace(self: *Journal, entries: []const []const u8) AppendError!void {
        const dir = self.dir.?;
        var tmp_name: [256]u8 = undefined;
        const tmp = std.fmt.bufPrint(&tmp_name, "{s}.tmp", .{self.name}) catch
            return error.WriteFailed;
        const file = dir.createFile(self.io, tmp, .{ .read = true, .truncate = true }) catch
            return error.WriteFailed;
        errdefer file.close(self.io);
        const written = if (entries.len > 0)
            try writeFrame(self.io, file, 0, magic, entries)
        else written: {
            file.writePositionalAll(self.io, magic, 0) catch |err|
                return if (err == error.Canceled) error.Canceled else error.WriteFailed;
            break :written magic.len;
        };
        file.writePositionalAll(self.io, &sealFor(written), written) catch |err|
            return if (err == error.Canceled) error.Canceled else error.WriteFailed;
        try syncFile(self.io, file);
        dir.rename(tmp, dir, self.name, self.io) catch return error.WriteFailed;
        try syncDir(self.io, dir);
        if (self.file) |old| old.close(self.io);
        self.file = file;
        self.end = written;
    }

    /// `replace` for `open`, whose failures read as an unavailable file.
    fn rewrite(self: *Journal, entries: []const []const u8) OpenError!void {
        self.replace(entries) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            error.WriteFailed, error.SyncFailed => error.Unavailable,
        };
    }

    /// Keeps `bytes`, the file as `open` read it, before a salvage drops part of it: under
    /// `<name>.corrupt`, or `<name>.corrupt.N` when earlier copies hold other bytes. The copy and
    /// its name are synced first, so a power loss never keeps the truncation without the copy. The
    /// rename gives a name only to a whole copy.
    fn keepCopy(self: *Journal, bytes: []const u8) OpenError!void {
        std.debug.assert(self.dir != null);
        std.debug.assert(self.name.len > 0);
        const dir = self.dir.?;
        var name_buffer: [256]u8 = undefined;
        const copy = for (0..max_copies) |n| {
            const copy = (if (n == 0)
                std.fmt.bufPrint(&name_buffer, "{s}.corrupt", .{self.name})
            else
                std.fmt.bufPrint(&name_buffer, "{s}.corrupt.{d}", .{ self.name, n })) catch
                return error.Unavailable;
            // A salvage that stopped after its copy left the file as it was.
            if (try self.holds(copy, bytes) orelse break copy) return self.syncName();
        } else return error.Unavailable;
        var tmp_name: [256]u8 = undefined;
        const tmp = std.fmt.bufPrint(&tmp_name, "{s}.tmp", .{self.name}) catch
            return error.Unavailable;
        const file = dir.createFile(self.io, tmp, .{ .read = true, .truncate = true }) catch
            return error.Unavailable;
        defer file.close(self.io);
        file.writePositionalAll(self.io, bytes, 0) catch |err|
            return if (err == error.Canceled) error.Canceled else error.Unavailable;
        syncFile(self.io, file) catch |err|
            return if (err == error.Canceled) error.Canceled else error.Unavailable;
        dir.rename(tmp, dir, copy, self.io) catch return error.Unavailable;
        return self.syncName();
    }

    /// Whether the file `copy` holds `bytes`, or null when there is none.
    fn holds(self: *Journal, copy: []const u8, bytes: []const u8) OpenError!?bool {
        const file = self.dir.?.openFile(self.io, copy, .{}) catch |err|
            return if (err == error.FileNotFound) null else error.Unavailable;
        defer file.close(self.io);
        const size = file.length(self.io) catch return error.Unavailable;
        if (size != bytes.len) return false;
        const held = try self.gpa.alloc(u8, bytes.len);
        defer self.gpa.free(held);
        const read = file.readPositionalAll(self.io, held, 0) catch return error.Unavailable;
        return std.mem.eql(u8, held[0..read], bytes);
    }

    /// Syncs the directory, for a name in it.
    fn syncName(self: *Journal) OpenError!void {
        syncDir(self.io, self.dir.?) catch |err|
            return if (err == error.Canceled) error.Canceled else error.Unavailable;
    }
};

/// Makes the directory `path` and each missing one above it. Once it returns, a power loss takes
/// none of them back. Each directory is synced into its parent before one is made in it, so a
/// directory that holds another has a name on the drive. Only the deepest one that exists may lack
/// it, after a process that died here, and it is synced first.
pub fn makePath(io: std.Io, path: []const u8) error{ Canceled, Unavailable }!void {
    std.debug.assert(path.len > 0);
    const cwd = std.Io.Dir.cwd();
    var it = std.fs.path.componentIterator(path);
    var next = it.last();
    // Up to the deepest directory that exists.
    while (next) |at| : (next = it.previous()) {
        cwd.access(io, at.path, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.FileNotFound => continue,
            else => return error.Unavailable,
        };
        try syncParent(io, at.path);
        break;
    }
    next = if (next == null) it.first() else it.next();
    while (next) |at| : (next = it.next()) {
        cwd.createDir(io, at.path, .default_dir) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            // Another process made it.
            error.PathAlreadyExists => {},
            else => return error.Unavailable,
        };
        try syncParent(io, at.path);
    }
}

/// Syncs the directory that holds the name of `path`.
fn syncParent(io: std.Io, path: []const u8) error{ Canceled, Unavailable }!void {
    const parent = std.fs.path.dirname(path) orelse if (std.fs.path.isAbsolute(path)) return else ".";
    const dir = std.Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        // A process that may not read a directory cannot sync it.
        error.AccessDenied, error.PermissionDenied => return,
        else => return error.Unavailable,
    };
    defer dir.close(io);
    syncFile(io, .{ .handle = dir.handle, .flags = .{ .nonblocking = false } }) catch |err|
        return if (err == error.Canceled) error.Canceled else error.Unavailable;
}

/// CRC-32 (ISO-HDLC, the reflected polynomial 0xEDB88320), the value of `std.hash.Crc32`, by
/// slicing 16 bytes a step through 16 tables of 256 entries (Kounavis and Berry, "Novel Table
/// Lookup-Based Algorithms for High-Performance CRC Generation", 2008). `std.hash.Crc32` takes
/// one byte a step: 390 MB/s against 1.9 GB/s on a 4-core orb, which a 29 MB checkpoint at a
/// turn's end and every 900 KB reply feel. The store sim frames with `std.hash.Crc32`, so it
/// checks this one against it.
const Crc = struct {
    state: u32 = 0xffffffff,

    const slice = 16;
    const tables: [slice][256]u32 = tables: {
        @setEvalBranchQuota(100_000);
        var t: [slice][256]u32 = undefined;
        for (0..256) |i| {
            var c: u32 = i;
            for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ 0xedb88320 else c >> 1;
            t[0][i] = c;
        }
        for (1..slice) |k| for (0..256) |i| {
            t[k][i] = (t[k - 1][i] >> 8) ^ t[0][t[k - 1][i] & 0xff];
        };
        break :tables t;
    };

    fn update(c: *Crc, bytes: []const u8) void {
        var crc = c.state;
        var i: usize = 0;
        while (i + slice <= bytes.len) : (i += slice) {
            var x: u32 = 0;
            inline for (0..slice / 4) |w| {
                var word = std.mem.readInt(u32, bytes[i + 4 * w ..][0..4], .little);
                if (w == 0) word ^= crc;
                inline for (0..4) |b| {
                    x ^= tables[slice - 1 - (4 * w + b)][(word >> (8 * b)) & 0xff];
                }
            }
            crc = x;
        }
        std.debug.assert(bytes.len - i < slice);
        for (bytes[i..]) |b| crc = tables[0][(crc ^ b) & 0xff] ^ (crc >> 8);
        c.state = crc;
    }

    fn final(c: Crc) u32 {
        return ~c.state;
    }

    fn hash(bytes: []const u8) u32 {
        var c: Crc = .{};
        c.update(bytes);
        return c.final();
    }
};

/// Writes `prefix`, then one version 1 frame holding `entries`, to `file` at `offset`, and
/// returns the bytes written. The entries go straight from the caller's memory through a small
/// buffer, so a checkpoint the size of the history is not copied again.
fn writeFrame(
    io: std.Io,
    file: std.Io.File,
    offset: u64,
    prefix: []const u8,
    entries: []const []const u8,
) error{ WriteFailed, Canceled }!u64 {
    std.debug.assert(entries.len > 0);
    var crc: Crc = .{};
    var payload: u64 = 0;
    for (entries) |entry| {
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(entry.len), .little);
        crc.update(&len);
        crc.update(entry);
        payload += 4 + entry.len;
    }
    var head: [12]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], @intCast(payload), .little);
    std.mem.writeInt(u32, head[4..8], crc.final(), .little);
    std.mem.writeInt(u32, head[8..12], Crc.hash(head[0..8]), .little);
    var buffer: [16 << 10]u8 = undefined;
    var w = file.writer(io, &buffer);
    write: {
        w.seekTo(offset) catch break :write;
        w.interface.writeAll(prefix) catch break :write;
        w.interface.writeAll(&head) catch break :write;
        for (entries) |entry| {
            var len: [4]u8 = undefined;
            std.mem.writeInt(u32, &len, @intCast(entry.len), .little);
            w.interface.writeAll(&len) catch break :write;
            w.interface.writeAll(entry) catch break :write;
        }
        w.interface.flush() catch break :write;
        const written = prefix.len + head.len + payload;
        std.debug.assert(written >= 12);
        return written;
    }
    const err = w.err orelse return error.WriteFailed;
    return if (err == error.Canceled) error.Canceled else error.WriteFailed;
}

/// Syncs `file` to the drive: `fsync` through `io`, then `F_FULLFSYNC` on Darwin, where it is
/// served. The `fsync` goes through `io` on every system, so the store sim sees each sync.
fn syncFile(io: std.Io, file: std.Io.File) error{ SyncFailed, Canceled }!void {
    file.sync(io) catch |err| return if (err == error.Canceled) error.Canceled else error.SyncFailed;
    if (comptime builtin.os.tag.isDarwin()) {
        // Some file systems refuse it, and the `fsync` above is the most they offer.
        _ = std.c.fcntl(file.handle, std.c.F.FULLFSYNC);
    }
}

/// Syncs `dir`, so a file created or renamed in it keeps its name after a power loss.
fn syncDir(io: std.Io, dir: std.Io.Dir) error{ SyncFailed, Canceled }!void {
    // `iterate` opens it for reading, since an `O_PATH` handle refuses `fsync`.
    const self = dir.openDir(io, ".", .{ .iterate = true }) catch return error.SyncFailed;
    defer self.close(io);
    try syncFile(io, .{ .handle = self.handle, .flags = .{ .nonblocking = false } });
}

/// The end of the valid frame of `version` at `at` in `bytes`, or null when none starts there.
fn frameAt(bytes: []const u8, at: u64, version: u8) ?u64 {
    if (bytes.len - at < 12) return null;
    const head = bytes[at..][0..12];
    const len = std.mem.readInt(u32, head[0..4], .little);
    if (bytes.len - at - 12 < len) return null;
    if (Crc.hash(head[0..8]) != std.mem.readInt(u32, head[8..12], .little)) return null;
    const payload = bytes[at + 12 ..][0..len];
    if (Crc.hash(payload) != std.mem.readInt(u32, head[4..8], .little)) return null;
    if (version == 1) {
        // A valid CRC over entries that do not fill the payload is no frame the store wrote.
        var p: u64 = 0;
        while (payload.len - p >= 4) {
            const size = std.mem.readInt(u32, payload[p..][0..4], .little);
            if (payload.len - p - 4 < size) return null;
            p += 4 + size;
        }
        if (p != payload.len) return null;
    }
    return at + 12 + len;
}

/// The seal of a file whose last frame ends at `at`.
fn sealFor(at: u64) [seal_len]u8 {
    var bytes: [seal_len]u8 = @splat(0xff);
    std.mem.writeInt(u32, bytes[4..8], @truncate(at), .little);
    std.mem.writeInt(u32, bytes[8..12], Crc.hash(bytes[0..8]), .little);
    return bytes;
}

/// Whether a seal lies at `at` in `bytes`. One that a tool result printed names another offset.
fn sealedAt(bytes: []const u8, at: u64) bool {
    std.debug.assert(at <= bytes.len);
    if (bytes.len - at < seal_len) return false;
    const found = bytes[@intCast(at)..][0..seal_len];
    // A search asks at every byte, so most answers compute no CRC.
    return found[0] == 0xff and std.mem.eql(u8, found, &sealFor(at));
}

/// Where the valid frames of a file end, where the last of them starts, or `end` for none, and
/// whether a seal follows them.
const Valid = struct { last: u64, end: u64, sealed: bool };

/// Reads the frames of `version` from `start` in `bytes` into `entries` and returns the extent
/// of the valid ones. A bad frame with a valid one or a seal after it is `Corrupt`, unless
/// `salvage`.
fn parse(
    gpa: std.mem.Allocator,
    bytes: []const u8,
    start: u64,
    version: u8,
    salvage: bool,
    entries: *std.ArrayList([]u8),
) Journal.OpenError!Valid {
    std.debug.assert(version <= 1);
    std.debug.assert(start <= bytes.len);
    const first = entries.items.len;
    errdefer {
        for (entries.items[first..]) |entry| gpa.free(entry);
        entries.shrinkRetainingCapacity(first);
    }
    var at = start;
    var last = start;
    while (at < bytes.len) {
        const end = frameAt(bytes, at, version) orelse break;
        const payload = bytes[at + 12 .. end];
        if (version == 0) {
            try entries.append(gpa, try gpa.dupe(u8, payload));
        } else {
            var p: u64 = 0;
            while (p < payload.len) {
                const len = std.mem.readInt(u32, payload[p..][0..4], .little);
                try entries.append(gpa, try gpa.dupe(u8, payload[p + 4 ..][0..len]));
                p += 4 + len;
            }
        }
        last = at;
        at = end;
    }
    // What follows a seal is an append that a crash cut.
    const sealed = sealedAt(bytes, at);
    if (salvage or sealed) return .{ .last = last, .end = at, .sealed = sealed };
    // `replace` syncs a checkpoint's frame before the file has its name, so no crash cut it.
    if (version == 1 and at == start and wasCheckpoint(bytes[at..])) return error.Corrupt;
    // Only the last append can be cut, so a valid frame or a seal after a bad one means an answered
    // append went bad. A head whose CRC holds gives the frame's real length, so the search starts
    // after it: the payload may hold the bytes of a frame, as a tool result that printed a
    // journal does.
    var p = at + 1;
    if (bytes.len - at >= 12) {
        const head = bytes[at..][0..12];
        if (Crc.hash(head[0..8]) == std.mem.readInt(u32, head[8..12], .little))
            p = at + 12 + std.mem.readInt(u32, head[0..4], .little);
    }
    while (p < bytes.len) : (p += 1)
        if (frameAt(bytes, p, version) != null or sealedAt(bytes, p)) return error.Corrupt;
    return .{ .last = last, .end = at, .sealed = false };
}

const testing = std.testing;

fn freeAll(entries: *std.ArrayList([]u8)) void {
    for (entries.items) |entry| testing.allocator.free(entry);
    entries.deinit(testing.allocator);
}

test "entries come back in order after a reopen, framed one append per frame" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var entries: std.ArrayList([]u8) = .empty;
    defer freeAll(&entries);
    {
        var j = try Journal.open(
            testing.allocator,
            testing.io,
            tmp.dir,
            "s.journal",
            .create,
            &entries,
        );
        defer j.deinit();
        try testing.expectEqual(0, entries.items.len);
        try j.append(&.{ "first", "" });
        try j.append(&.{"third entry"});
    }
    // The bytes on disk, read by hand: the header, then for each append its payload length, the
    // CRC-32 of the payload, the CRC-32 of those 8 bytes, and the entries with their lengths.
    // The CRCs are Python's `zlib.crc32`.
    const raw = try tmp.dir.readFileAlloc(
        testing.io,
        "s.journal",
        testing.allocator,
        .limited(1 << 16),
    );
    defer testing.allocator.free(raw);
    try testing.expectEqualStrings("zeptosJ\x01", raw[0..8]);
    try testing.expectEqual(@as(u64, 8 + 25 + 27 + 12), raw.len);
    try testing.expectEqual(@as(u32, 13), std.mem.readInt(u32, raw[8..12], .little));
    try testing.expectEqual(@as(u32, 0x08954e4d), std.mem.readInt(u32, raw[12..16], .little));
    try testing.expectEqual(@as(u32, 0xefb01cff), std.mem.readInt(u32, raw[16..20], .little));
    try testing.expectEqual(@as(u32, 5), std.mem.readInt(u32, raw[20..24], .little));
    try testing.expectEqualStrings("first", raw[24..29]);
    try testing.expectEqual(@as(u32, 0xffffffff), std.mem.readInt(u32, raw[60..64], .little));
    try testing.expectEqual(@as(u32, 60), std.mem.readInt(u32, raw[64..68], .little));
    try testing.expectEqual(@as(u32, 0x4502b8e6), std.mem.readInt(u32, raw[68..72], .little));
    var j = try Journal.open(
        testing.allocator,
        testing.io,
        tmp.dir,
        "s.journal",
        .open,
        &entries,
    );
    defer j.deinit();
    try testing.expectEqual(@as(u64, 3), entries.items.len);
    try testing.expectEqualStrings("first", entries.items[0]);
    try testing.expectEqualStrings("", entries.items[1]);
    try testing.expectEqualStrings("third entry", entries.items[2]);
}
