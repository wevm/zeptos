//! Seeded fault simulation of the native host's journal store (`src/host/journal.zig`), which
//! holds every session's records and an agent tree's log, one seed per run.
//!
//! The journal runs on a `std.Io` that keeps a model of the drive beside the real files: what
//! each file held at its last sync, and which file the journal's name pointed to at the last
//! sync of its directory. The real files are the page cache. A power loss replaces each file
//! with what the drive could hold: the synced bytes, with each 32-byte page of an unsynced write
//! kept or lost on its own, and the length of either. So a cut write comes back cut short,
//! extended with zeros, or with its pages out of order, as ext4 and XFS allow.
//!
//! Each run appends batches of records of random sizes through `Journal.append`, some holding an
//! engine checkpoint, which restarts the file. Between appends it injects these faults:
//! - **Power loss during an append.** One of the append's syncs fails and commits nothing, and
//!   the power goes. The batch was never acknowledged.
//! - **Power loss.** The power goes between appends.
//! - **Crash.** The process restarts with nothing lost.
//! - **Flipped bit.** A byte of the file changes, as a bad sector returns.
//! - **Version 0.** A run may start from a file in the format before the header.
//!
//! After each fault the journal is opened again, as a restarted host does, and checked:
//! - **Durable.** Every acknowledged record comes back, in order, byte for byte. After a
//!   checkpoint, the records from it on.
//! - **Torn is not corrupt.** After a power loss the journal opens. It holds the acknowledged
//!   records, and the unacknowledged batch whole or not at all.
//! - **Corrupt is refused.** A flipped bit in any append but the last fails `open` with
//!   `Corrupt` and returns no records. `salvage` then returns the records before it. A flipped
//!   bit in the last append reads as a cut append, which the store's format cannot tell apart.
//!
//! A drive that acknowledges a sync and then loses it is left out: nothing in software recovers
//! it. The files live under `/tmp/zeptos-sim-store-*`.
//!
//! Usage: store_sim [first_seed] [count] [--trace | --survey], as `src/sim/tree.zig`.
const std = @import("std");
const journal_mod = @import("journal");
const Journal = journal_mod.Journal;

const Io = std.Io;
const assert = std.debug.assert;

/// Actions in one run.
const max_actions = 120;
/// A power loss keeps or loses each page of an unsynced write on its own.
const page = 32;
const name = "s.journal";

/// The drive's model. Its `Io` passes every call to the real one and records syncs and renames.
const Disk = struct {
    gpa: std.mem.Allocator,
    real: Io,
    dir: Io.Dir = undefined,
    vtable: Io.VTable,
    /// What each inode held at its last sync.
    durable: std.AutoHashMapUnmanaged(u64, []u8) = .empty,
    /// What an inode that lost its name to a rename held in the page cache.
    orphans: std.AutoHashMapUnmanaged(u64, []u8) = .empty,
    /// The inode the journal's name pointed to at the last sync of its directory.
    named: ?u64 = null,
    /// When above 0, the sync that brings it to 0 fails and commits nothing.
    fail_in: u32 = 0,

    fn init(gpa: std.mem.Allocator, real: Io) Disk {
        var vtable = real.vtable.*;
        vtable.fileSync = sync;
        vtable.dirRename = rename;
        return .{ .gpa = gpa, .real = real, .vtable = vtable };
    }

    fn deinit(d: *Disk) void {
        d.clear();
        d.durable.deinit(d.gpa);
        d.orphans.deinit(d.gpa);
    }

    fn clear(d: *Disk) void {
        var it = d.durable.valueIterator();
        while (it.next()) |v| d.gpa.free(v.*);
        d.durable.clearRetainingCapacity();
        it = d.orphans.valueIterator();
        while (it.next()) |v| d.gpa.free(v.*);
        d.orphans.clearRetainingCapacity();
    }

    fn io(d: *Disk) Io {
        return .{ .userdata = d, .vtable = &d.vtable };
    }

    fn of(userdata: ?*anyopaque) *Disk {
        return @ptrCast(@alignCast(userdata));
    }

    fn readAll(d: *Disk, file: Io.File) ![]u8 {
        const size = try file.length(d.real);
        const bytes = try d.gpa.alloc(u8, @intCast(size));
        errdefer d.gpa.free(bytes);
        _ = try file.readPositionalAll(d.real, bytes, 0);
        return bytes;
    }

    fn put(d: *Disk, map: *std.AutoHashMapUnmanaged(u64, []u8), ino: u64, bytes: []u8) !void {
        const slot = try map.getOrPut(d.gpa, ino);
        if (slot.found_existing) d.gpa.free(slot.value_ptr.*);
        slot.value_ptr.* = bytes;
    }

    /// The inode the journal's name points to in the page cache, or null.
    fn current(d: *Disk) ?u64 {
        const stat = d.dir.statFile(d.real, name, .{}) catch return null;
        return stat.inode;
    }

    fn sync(userdata: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
        const d = of(userdata);
        if (d.fail_in > 0) {
            d.fail_in -= 1;
            if (d.fail_in == 0) return error.InputOutput;
        }
        const stat = file.stat(d.real) catch return error.InputOutput;
        if (stat.kind == .directory) {
            // The real sync too, which refuses a handle a directory sync cannot use.
            try d.real.vtable.fileSync(d.real.userdata, file);
            d.named = d.current();
            return;
        }
        const bytes = d.readAll(file) catch return error.InputOutput;
        d.put(&d.durable, stat.inode, bytes) catch return error.InputOutput;
        if (d.orphans.fetchRemove(stat.inode)) |kv| d.gpa.free(kv.value);
    }

    fn rename(
        userdata: ?*anyopaque,
        old_dir: Io.Dir,
        old: []const u8,
        new_dir: Io.Dir,
        new: []const u8,
    ) Io.Dir.RenameError!void {
        const d = of(userdata);
        // The file the rename unlinks keeps its cached bytes until a power loss decides.
        if (new_dir.openFile(d.real, new, .{})) |f| {
            defer f.close(d.real);
            const ino = (f.stat(d.real) catch unreachable).inode;
            const bytes = d.readAll(f) catch unreachable;
            d.put(&d.orphans, ino, bytes) catch unreachable;
        } else |_| {}
        return old_dir.rename(old, new_dir, new, d.real);
    }

    /// Records the journal file as it is now as durable, after the sim changed it by hand.
    fn settle(d: *Disk) !void {
        const f = try d.dir.openFile(d.real, name, .{});
        defer f.close(d.real);
        const ino = (try f.stat(d.real)).inode;
        try d.put(&d.durable, ino, try d.readAll(f));
        d.named = ino;
    }

    /// Replaces the journal file with what the drive holds after a power loss.
    fn powerLoss(d: *Disk, rng: std.Random) !void {
        d.fail_in = 0;
        const image: ?[]u8 = if (d.named) |ino| image: {
            const durable: []const u8 = d.durable.get(ino) orelse &.{};
            const cached = if (d.current() == ino) cached: {
                const f = try d.dir.openFile(d.real, name, .{});
                defer f.close(d.real);
                break :cached try d.readAll(f);
            } else try d.gpa.dupe(u8, d.orphans.get(ino) orelse durable);
            defer d.gpa.free(cached);
            const len = if (rng.boolean()) durable.len else cached.len;
            const out = try d.gpa.alloc(u8, len);
            var at: u64 = 0;
            while (at < len) : (at += page) {
                const written = rng.boolean();
                for (at..@min(at + page, len)) |i| {
                    const old = if (i < durable.len) durable[i] else 0;
                    out[i] = if (written and i < cached.len) cached[i] else old;
                }
            }
            break :image out;
        } else null;
        defer if (image) |b| d.gpa.free(b);
        d.dir.deleteFile(d.real, name) catch {};
        d.dir.deleteFile(d.real, name ++ ".tmp") catch {};
        d.clear();
        d.named = null;
        if (image) |b| {
            try d.dir.writeFile(d.real, .{ .sub_path = name, .data = b });
            try d.settle();
        }
    }
};

const World = struct {
    gpa: std.mem.Allocator,
    disk: *Disk,
    rng: std.Random.DefaultPrng,
    /// Records the store acknowledged, and those a power loss left whole on disk, in order.
    durable: std.ArrayList([]u8) = .empty,
    journal: ?Journal = null,
    failure: ?[]const u8 = null,
    failure_buf: [512]u8 = undefined,
    trace: bool = false,

    fn fail(w: *World, comptime fmt: []const u8, args: anytype) void {
        if (w.failure != null) return;
        w.failure = std.fmt.bufPrint(&w.failure_buf, fmt, args) catch "a failure too long to print";
        assert(w.failure.?.len > 0);
    }

    fn note(w: *World, comptime fmt: []const u8, args: anytype) void {
        if (w.trace) std.debug.print(fmt ++ "\n", args);
    }

    fn close(w: *World) void {
        if (w.journal) |*j| j.deinit();
        w.journal = null;
    }

    fn setDurable(w: *World, records: []const []const u8) !void {
        for (w.durable.items) |e| w.gpa.free(e);
        w.durable.clearRetainingCapacity();
        for (records) |e| try w.durable.append(w.gpa, try w.gpa.dupe(u8, e));
    }

    /// Opens the journal as a restarted host does and requires `durable`, or what it becomes
    /// with `pending`, a batch the store never acknowledged, applied.
    fn reopen(w: *World, pending: []const []const u8) !void {
        w.close();
        var entries: std.ArrayList([]u8) = .empty;
        defer {
            for (entries.items) |e| w.gpa.free(e);
            entries.deinit(w.gpa);
        }
        w.journal = Journal.open(w.gpa, w.disk.io(), w.disk.dir, name, .create, &entries) catch |err| {
            return w.fail(
                "the journal does not open after {d} durable records: {t}",
                .{ w.durable.items.len, err },
            );
        };
        w.journal.?.checkpoints = true;
        const got: []const []const u8 = @ptrCast(entries.items);
        w.note("  reopened with {d} records, {d} durable", .{ got.len, w.durable.items.len });
        if (same(got, w.durable.items)) return;
        if (pending.len > 0) {
            const from = journal_mod.fromCheckpoint(pending);
            if (holdsCheckpoint(pending)) {
                if (same(got, from)) return w.setDurable(from);
            } else if (got.len == w.durable.items.len + pending.len and
                same(got[0..w.durable.items.len], w.durable.items) and
                same(got[w.durable.items.len..], pending)) return w.setDurable(got);
        }
        return w.fail(
            "{d} records came back, {d} were durable and {d} pending, and they differ",
            .{ got.len, w.durable.items.len, pending.len },
        );
    }

    fn batch(w: *World, out: *std.ArrayList([]u8)) !void {
        const r = w.rng.random();
        const before = out.items.len;
        const count = 1 + r.uintLessThan(u32, 3);
        // About one batch in eight holds an engine checkpoint, which restarts the file.
        const checkpoint = if (r.uintLessThan(u8, 8) == 0) r.uintLessThan(u32, count) else null;
        for (0..count) |n| {
            const i: u32 = @intCast(n);
            const len = switch (r.uintLessThan(u8, 4)) {
                0 => 0,
                1 => r.uintLessThan(u64, 16),
                else => r.uintLessThan(u64, 400),
            };
            const entry = try w.gpa.alloc(u8, if (checkpoint == i) @max(len, 16) else len);
            r.bytes(entry);
            if (checkpoint == i) {
                @memset(entry[0..12], 0);
                entry[12] = 6;
            } else if (entry.len >= 16 and journal_mod.isCheckpoint(entry)) entry[12] = 0;
            try out.append(w.gpa, entry);
        }
        // A batch holds one to three records.
        assert(out.items.len > before);
        assert(out.items.len <= before + 3);
    }

    fn appended(w: *World, records: []const []const u8) !void {
        if (holdsCheckpoint(records)) return w.setDurable(journal_mod.fromCheckpoint(records));
        for (records) |e| try w.durable.append(w.gpa, try w.gpa.dupe(u8, e));
    }

    fn step(w: *World) !void {
        const r = w.rng.random();
        // Every step starts from an open journal, which `reopen` leaves.
        assert(w.journal != null);
        assert(w.failure == null);
        var records: std.ArrayList([]u8) = .empty;
        defer {
            for (records.items) |e| w.gpa.free(e);
            records.deinit(w.gpa);
        }
        switch (r.uintLessThan(u8, 10)) {
            0...4 => {
                try w.batch(&records);
                try w.journal.?.append(@ptrCast(records.items));
                w.note("append {d} records", .{records.items.len});
                try w.appended(@ptrCast(records.items));
            },
            5, 6 => {
                // One of the append's syncs fails: the file's, the new file's, or the directory's.
                try w.batch(&records);
                w.disk.fail_in = 1 + r.uintLessThan(u32, 3);
                const acked = if (w.journal.?.append(@ptrCast(records.items))) true else |_| false;
                w.note("power loss during an append of {d} records, acknowledged: {}", .{
                    records.items.len,
                    acked,
                });
                if (acked) try w.appended(@ptrCast(records.items));
                w.close();
                try w.disk.powerLoss(r);
                try w.reopen(if (acked) &.{} else @ptrCast(records.items));
            },
            7 => {
                w.note("power loss", .{});
                w.close();
                try w.disk.powerLoss(r);
                try w.reopen(&.{});
            },
            8 => {
                w.note("crash", .{});
                try w.reopen(&.{});
            },
            else => try w.flip(),
        }
    }

    /// Flips a bit of the file. A flip in any append but the last is refused and salvaged, and
    /// one in the last drops it.
    fn flip(w: *World) !void {
        const r = w.rng.random();
        w.close();
        const bytes = try w.disk.dir.readFileAlloc(w.disk.real, name, w.gpa, .limited(64 << 20));
        defer w.gpa.free(bytes);
        if (bytes.len <= 8) return w.reopen(&.{});
        const at = 8 + r.uintLessThan(u64, bytes.len - 8);
        // The frames, read by hand before the flip: the records before the flipped one, and
        // whether it is the last.
        var frame: u64 = 8;
        var before: u64 = 0;
        while (true) {
            const end = frame + 12 + std.mem.readInt(u32, bytes[frame..][0..4], .little);
            if (at < end) break;
            var p = frame + 12;
            while (p < end) : (before += 1) p += 4 + std.mem.readInt(u32, bytes[p..][0..4], .little);
            frame = end;
        }
        const last = frame + 12 + std.mem.readInt(u32, bytes[frame..][0..4], .little) == bytes.len;
        bytes[at] ^= @as(u8, 1) << r.int(u3);
        try w.disk.dir.writeFile(w.disk.real, .{ .sub_path = name, .data = bytes });
        try w.disk.settle();
        w.note("flip a bit at byte {d} of {d}, in the last append: {}", .{ at, bytes.len, last });
        if (last) {
            w.durable.shrinkRetainingCapacity(shrink(w, before));
            return w.reopen(&.{});
        }
        var entries: std.ArrayList([]u8) = .empty;
        defer entries.deinit(w.gpa);
        if (Journal.open(w.gpa, w.disk.io(), w.disk.dir, name, .open, &entries)) |opened| {
            var j = opened;
            j.deinit();
            for (entries.items) |e| w.gpa.free(e);
            return w.fail("a flipped bit at byte {d} of {d} was not refused", .{ at, bytes.len });
        } else |err| if (err != error.Corrupt) return w.fail(
            "a flipped bit failed open with {t}, not Corrupt",
            .{err},
        );
        if (entries.items.len != 0) return w.fail(
            "a refused open returned {d} records",
            .{entries.items.len},
        );
        // Salvage keeps the records before the flipped append.
        w.journal = Journal.open(w.gpa, w.disk.io(), w.disk.dir, name, .salvage, &entries) catch |err|
            return w.fail("salvage failed with {t}", .{err});
        w.journal.?.checkpoints = true;
        defer for (entries.items) |e| w.gpa.free(e);
        w.durable.shrinkRetainingCapacity(shrink(w, before));
        w.note("  salvaged {d} records", .{entries.items.len});
        if (!same(@ptrCast(entries.items), w.durable.items)) return w.fail(
            "salvage returned {d} records, {d} came before the damage",
            .{ entries.items.len, before },
        );
    }
};

/// Frees the durable records from `keep` on and returns `keep`.
fn shrink(w: *World, keep: u64) u64 {
    for (w.durable.items[keep..]) |e| w.gpa.free(e);
    return keep;
}

fn holdsCheckpoint(records: []const []const u8) bool {
    for (records) |e| if (journal_mod.isCheckpoint(e)) return true;
    return false;
}

fn same(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

/// Writes a version 0 file, one frame per entry with no header, as the store wrote before the
/// header, and returns its records.
fn legacy(w: *World) !void {
    const r = w.rng.random();
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(w.gpa);
    var records: std.ArrayList([]u8) = .empty;
    defer {
        for (records.items) |e| w.gpa.free(e);
        records.deinit(w.gpa);
    }
    for (0..1 + r.uintLessThan(u32, 4)) |_| try w.batch(&records);
    for (records.items) |e| if (journal_mod.isCheckpoint(e)) {
        e[12] = 0;
    };
    for (records.items) |e| {
        var head: [12]u8 = undefined;
        std.mem.writeInt(u32, head[0..4], @intCast(e.len), .little);
        std.mem.writeInt(u32, head[4..8], std.hash.Crc32.hash(e), .little);
        std.mem.writeInt(u32, head[8..12], std.hash.Crc32.hash(head[0..8]), .little);
        try bytes.appendSlice(w.gpa, &head);
        try bytes.appendSlice(w.gpa, e);
    }
    try w.disk.dir.writeFile(w.disk.real, .{ .sub_path = name, .data = bytes.items });
    try w.disk.settle();
    try w.setDurable(@ptrCast(records.items));
    w.note("version 0 file with {d} records", .{records.items.len});
}

fn runSeed(gpa: std.mem.Allocator, real: Io, root: Io.Dir, seed: u64, trace: bool) !?[]const u8 {
    var sub_buf: [32]u8 = undefined;
    const sub = try std.fmt.bufPrint(&sub_buf, "seed-{d}", .{seed});
    root.deleteTree(real, sub) catch {};
    try root.createDirPath(real, sub);
    var dir = try root.openDir(real, sub, .{});
    defer {
        dir.close(real);
        root.deleteTree(real, sub) catch {};
    }
    var disk: Disk = .init(gpa, real);
    defer disk.deinit();
    disk.dir = dir;
    var w: World = .{ .gpa = gpa, .disk = &disk, .rng = .init(seed), .trace = trace };
    defer {
        w.close();
        for (w.durable.items) |d| gpa.free(d);
        w.durable.deinit(gpa);
    }
    if (seed % 4 == 0) try legacy(&w);
    try w.reopen(&.{});
    var n: u32 = 0;
    while (w.failure == null and n < max_actions) : (n += 1) try w.step();
    assert(n <= max_actions);
    return if (w.failure) |f| try std.heap.page_allocator.dupe(u8, f) else null;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const seeds = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 500;
    const flag = if (args.len > 3) args[3] else "";
    const survey = std.mem.eql(u8, flag, "--survey");
    const io = init.io;
    var path_buf: [96]u8 = undefined;
    const path = @import("io.zig").scratch(io, &path_buf, "store");
    try Io.Dir.cwd().createDirPath(io, path);
    defer Io.Dir.cwd().deleteTree(io, path) catch {};
    var root = try Io.Dir.cwd().openDir(io, path, .{});
    defer root.close(io);
    var failures: u64 = 0;
    for (first..first + seeds) |seed| {
        var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
        const failure = try runSeed(
            safe.allocator(),
            io,
            root,
            seed,
            std.mem.eql(u8, flag, "--trace"),
        );
        const leaked = safe.deinit() != 0;
        if (failure orelse if (leaked) @as([]const u8, "leaked memory") else null) |f| {
            failures += 1;
            std.debug.print(
                "store sim: seed {d} failed: {s}\n  replay: zig build sim -Dsim=store -Dseed={d}\n",
                .{ seed, f, seed },
            );
            if (!survey) std.process.exit(1);
        }
    }
    std.debug.print("store sim: {d} seeds from {d}, {d} failures\n", .{ seeds, first, failures });
    if (failures != 0) std.process.exit(1);
}
