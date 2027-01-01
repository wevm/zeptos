//! Seeded fault simulation of the native host's journal store (`bindings/zig/host/journal.zig`), which
//! holds every session's records and an agent tree's log, one seed per run.
//!
//! The journal runs on the drive model of `disk.zig`, which injects the faults.
//!
//! Each run appends batches of records of random sizes through `Journal.append`, some holding an
//! engine checkpoint, which restarts the file, and some the bytes of a journal or of its seal. Between appends
//! it injects these faults:
//! - **Death at an operation.** The process dies at the Nth write, truncation, sync, create, or
//!   rename of an append or of an open, a write cut short at any byte. The power goes with it or
//!   stays on.
//! - **Failed sync.** One sync fails, and the host starts again.
//! - **Full disk.** A write stops short with `NoSpaceLeft`, in an append or in an open.
//! - **Power loss** and **crash** between appends.
//! - **Flipped bit.** A bit changes in the file's name or version, or in a frame's length, either
//!   CRC, an entry's length, an entry's bytes, or the seal that ends the file.
//! - **Version 0.** A run may start from a file in the format before the header.
//! - **New directories.** A run first makes the path that `zeptos` keeps its sessions in, as
//!   several starts would, each of which may die on the way.
//!
//! After each fault the journal is opened again, as a restarted host does, and checked:
//! - **Durable.** Every acknowledged record comes back, in order, byte for byte. After a
//!   checkpoint, the records from it on. A record that an `open` returned counts as acknowledged,
//!   since the host acts on it.
//! - **Torn is not corrupt.** After every fault but a flipped bit the journal opens. It holds the
//!   acknowledged records, and the unacknowledged batch whole or not at all. One tail is
//!   refused: a torn append whose head is lost and whose entries hold the bytes of a whole frame.
//!   Salvage then loses no acknowledged record.
//! - **Corrupt is refused.** A flipped bit in any append with a frame or a seal after it fails
//!   `open` with `Corrupt`, returns no records, and leaves the file as it was. `salvage` then returns the
//!   records before it and leaves the damaged file under `<name>.corrupt`, or `<name>.corrupt.N`
//!   beside earlier copies, which stay whatever comes later. A flipped bit in the
//!   last append of a file that lost its seal reads as a cut append, except in a checkpoint that
//!   starts the file: no crash cuts one. One in the seal loses nothing, and one in the version
//!   refuses with `Unsupported`. Each open and append that no fault met leaves the seal.
//! - **The path stays.** Once `makePath` returns, no power loss takes a directory back.
//!
//! A drive that acknowledges a sync and then loses it is left out: nothing in software recovers
//! it. The files live under `/tmp/zeptos-sim-store-*`.
//!
//! Usage: store_sim [first_seed] [count] [--trace | --survey], as `bindings/zig/sim/tree.zig`.
const std = @import("std");
const journal_mod = @import("journal");
const Disk = @import("disk.zig").Disk;
const Journal = journal_mod.Journal;

const Io = std.Io;
const assert = std.debug.assert;

/// Actions in one run.
const max_actions = 120;
const name = "s.journal";
/// The names of the first copies of a damaged file. A run damages its file no more often.
const copy_names = [_][]const u8{ name ++ ".corrupt", name ++ ".corrupt.1", name ++ ".corrupt.2" };

/// A fault that stops an append or an open, and what follows it.
const Fault = enum { killed, power, sync, full };

const World = struct {
    gpa: std.mem.Allocator,
    disk: *Disk,
    rng: std.Random.DefaultPrng,
    /// Records the store acknowledged, and those a power loss left whole on disk, in order.
    durable: std.ArrayList([]u8) = .empty,
    /// The damaged files that salvages kept, in order.
    copies: std.ArrayList([]u8) = .empty,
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

    fn powerLoss(w: *World) !void {
        const r = w.rng.random();
        try w.disk.powerLoss(r);
        try w.checkCopies();
        // The temporary file keeps any bytes, which the next checkpoint must not trip over.
        if (r.boolean()) w.disk.dir.deleteFile(w.disk.real, name ++ ".tmp") catch {};
    }

    fn setDurable(w: *World, records: []const []const u8) !void {
        for (w.durable.items) |e| w.gpa.free(e);
        w.durable.clearRetainingCapacity();
        for (records) |e| try w.durable.append(w.gpa, try w.gpa.dupe(u8, e));
    }

    /// Opens the journal as a restarted host does and requires `durable`, or what it becomes
    /// with `pending`, a batch the store never acknowledged, applied. A fault may stop that open
    /// first, and the host then starts once more.
    fn reopen(w: *World, pending: []const []const u8) !void {
        const r = w.rng.random();
        w.close();
        w.disk.restart();
        if (r.uintLessThan(u8, 4) == 0) {
            const fault = r.enumValue(Fault);
            w.inject(fault);
            var entries: std.ArrayList([]u8) = .empty;
            defer entries.deinit(w.gpa);
            if (Journal.open(w.gpa, w.disk.io(), w.disk.dir, name, .create, &entries)) |opened| {
                // The fault came too late, so what this open returned holds.
                w.journal = opened;
                w.disk.restart();
                defer for (entries.items) |e| w.gpa.free(e);
                return w.check(@ptrCast(entries.items), pending);
            } else |err| {
                w.note("  {t} stops an open: {t}", .{ fault, err });
                totals.stopped_opens += 1;
                if (entries.items.len != 0) return w.fail("a failed open returned records", .{});
                if (err == error.Corrupt and !try w.tailHoldsFrame())
                    return w.fail("a stopped open reads as corrupt", .{});
            }
            if (fault == .power) try w.powerLoss();
            w.disk.restart();
        }
        var entries: std.ArrayList([]u8) = .empty;
        defer {
            for (entries.items) |e| w.gpa.free(e);
            entries.deinit(w.gpa);
        }
        w.journal = Journal.open(w.gpa, w.disk.io(), w.disk.dir, name, .create, &entries) catch |err| {
            if (err == error.Corrupt and try w.tailHoldsFrame()) return w.salvageTail(pending);
            return w.fail(
                "the journal does not open after {d} durable records: {t}",
                .{ w.durable.items.len, err },
            );
        };
        try w.check(@ptrCast(entries.items), pending);
        return w.requireSeal();
    }

    /// Requires the seal at the end of the file, after an open or an append that no fault met.
    fn requireSeal(w: *World) !void {
        if (w.failure != null) return;
        const end = w.journal.?.end;
        const bytes = try w.disk.dir.readFileAlloc(w.disk.real, name, w.gpa, .limited(64 << 20));
        defer w.gpa.free(bytes);
        if (bytes.len != end + 12 or !std.mem.eql(u8, bytes[@intCast(end)..], &sealFor(end)))
            w.fail("no seal ends the file after its {d} bytes", .{end});
    }

    /// Whether the file's bad tail lost its head and holds the bytes of a whole frame. The store
    /// then refuses the file, since it cannot tell that frame from an acknowledged append.
    fn tailHoldsFrame(w: *World) !bool {
        const bytes = try w.disk.dir.readFileAlloc(w.disk.real, name, w.gpa, .limited(64 << 20));
        defer w.gpa.free(bytes);
        var at: u64 = 8;
        while (at + 12 <= bytes.len) {
            const head = bytes[@intCast(at)..][0..12];
            if (std.hash.Crc32.hash(head[0..8]) != std.mem.readInt(u32, head[8..12], .little))
                return std.mem.indexOf(u8, bytes[@intCast(at)..], &embeddedFrame()) != null;
            const end = at + 12 + std.mem.readInt(u32, head[0..4], .little);
            if (end > bytes.len) return false;
            const crc = std.hash.Crc32.hash(bytes[@intCast(at + 12)..@intCast(end)]);
            if (crc != std.mem.readInt(u32, head[4..8], .little)) return false;
            at = end;
        }
        return false;
    }

    /// Salvages a file whose bad tail holds a frame, which loses no acknowledged record.
    fn salvageTail(w: *World, pending: []const []const u8) !void {
        totals.refused_tails += 1;
        const bytes = try w.disk.dir.readFileAlloc(w.disk.real, name, w.gpa, .limited(64 << 20));
        defer w.gpa.free(bytes);
        var entries: std.ArrayList([]u8) = .empty;
        defer {
            for (entries.items) |e| w.gpa.free(e);
            entries.deinit(w.gpa);
        }
        w.journal = Journal.open(w.gpa, w.disk.io(), w.disk.dir, name, .salvage, &entries) catch |err|
            return w.fail("salvage of a torn tail failed with {t}", .{err});
        try w.kept(bytes);
        return w.check(@ptrCast(entries.items), pending);
    }

    /// Requires `got`, the records an open returned, and counts them as durable.
    fn check(w: *World, got: []const []const u8, pending: []const []const u8) !void {
        w.journal.?.checkpoints = true;
        w.note("  reopened with {d} records, {d} durable", .{ got.len, w.durable.items.len });
        if (same(got, w.durable.items)) return;
        if (pending.len > 0) {
            totals.kept_pending += 1;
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

    /// Arms `fault` for the next append or open, at a random operation of it.
    fn inject(w: *World, fault: Fault) void {
        const r = w.rng.random();
        switch (fault) {
            .killed, .power => w.disk.die_in = 1 + r.uintLessThan(u32, 10),
            .sync => w.disk.fail_sync_in = 1 + r.uintLessThan(u32, 3),
            .full => w.disk.room = r.uintLessThan(u64, 600),
        }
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
            } else if (entry.len >= 16 and journal_mod.isCheckpoint(entry)) {
                entry[12] = 0;
            } else if (entry.len >= 40 and r.uintLessThan(u8, 4) == 0) {
                // A tool that printed this journal returns its frames, or its seals so far.
                if (r.boolean()) entry[20..40].* = embeddedFrame() else {
                    const seal = sealFor(if (w.journal) |j| j.end else 8);
                    var at: u64 = 20;
                    while (at + 12 <= entry.len) : (at += 12) entry[@intCast(at)..][0..12].* = seal;
                }
                totals.embedded += 1;
            }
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
            0...3 => {
                try w.batch(&records);
                try w.journal.?.append(@ptrCast(records.items));
                w.note("append {d} records", .{records.items.len});
                try w.appended(@ptrCast(records.items));
                try w.requireSeal();
            },
            4...6 => {
                try w.batch(&records);
                const fault = r.enumValue(Fault);
                w.inject(fault);
                const acked = if (w.journal.?.append(@ptrCast(records.items))) true else |_| false;
                w.note("{t} during an append of {d} records, acknowledged: {}", .{
                    fault,
                    records.items.len,
                    acked,
                });
                if (!acked) totals.stopped_appends += 1;
                if (acked) try w.appended(@ptrCast(records.items));
                w.close();
                if (fault == .power) try w.powerLoss();
                try w.reopen(if (acked) &.{} else @ptrCast(records.items));
            },
            7 => {
                w.note("power loss", .{});
                w.close();
                try w.powerLoss();
                try w.reopen(&.{});
            },
            8 => {
                w.note("crash", .{});
                try w.reopen(&.{});
            },
            else => try w.flip(),
        }
    }

    /// Flips a bit in one region of the file. A flip in an append is refused and salvaged, one in
    /// the last append of a file without its seal drops it, one in the seal changes nothing, and one
    /// in the header refuses the file.
    fn flip(w: *World) !void {
        const r = w.rng.random();
        w.close();
        w.disk.restart();
        const whole = try w.disk.dir.readFileAlloc(w.disk.real, name, w.gpa, .limited(64 << 20));
        defer w.gpa.free(whole);
        var bytes = whole;
        if (bytes.len <= 8 or w.copies.items.len == copy_names.len) return w.reopen(&.{});
        // The frames, read by hand before the flip.
        var starts: std.ArrayList(u64) = .empty;
        defer starts.deinit(w.gpa);
        var end: u64 = 8;
        while (end + 12 < bytes.len) {
            try starts.append(w.gpa, end);
            end += 12 + std.mem.readInt(u32, bytes[@intCast(end)..][0..4], .little);
        }
        assert(end <= bytes.len);
        // A fault can stop the write of the seal, which leaves a part of it. A power loss or a cut
        // append takes it, and a host from before the seal wrote none.
        if (r.uintLessThan(u8, 4) == 0) bytes = bytes[0..@intCast(end)];
        const sealed = std.mem.eql(u8, bytes[@intCast(end)..], &sealFor(end));
        if (!sealed) totals.unsealed += 1;
        const region = r.enumValue(Region);
        if (starts.items.len == 0 or (region == .seal and !sealed)) return w.reopen(&.{});
        const index = r.uintLessThan(u64, starts.items.len);
        const last = index + 1 == starts.items.len;
        const frame = starts.items[@intCast(index)];
        const stop = if (last) end else starts.items[@intCast(index + 1)];
        const at = switch (region) {
            .magic => r.uintLessThan(u64, 7),
            .version => 7,
            .length => frame + r.uintLessThan(u64, 4),
            .payload_crc => frame + 4 + r.uintLessThan(u64, 4),
            .head_crc => frame + 8 + r.uintLessThan(u64, 4),
            .entry_length => frame + 12 + r.uintLessThan(u64, 4),
            .entry => frame + 12 + r.uintLessThan(u64, stop - frame - 12),
            .seal => end + r.uintLessThan(u64, 12),
        };
        totals.flips[@backingInt(region)] += 1;
        bytes[@intCast(at)] ^= @as(u8, 1) << r.int(u3);
        try w.disk.dir.writeFile(w.disk.real, .{ .sub_path = name, .data = bytes });
        try w.disk.settle(name);
        w.note("flip a bit of the {t} at byte {d} of {d}", .{ region, at, bytes.len });
        if (region == .version) return w.refuseVersion(bytes);
        if (region == .seal) return w.reopen(&.{});
        // The records before the damage.
        var before: u64 = 0;
        if (region != .magic) for (starts.items[0..@intCast(index)]) |start| {
            const to = start + 12 + std.mem.readInt(u32, bytes[@intCast(start)..][0..4], .little);
            var p = start + 12;
            while (p < to) : (before += 1)
                p += 4 + std.mem.readInt(u32, bytes[@intCast(p)..][0..4], .little);
        };
        // No crash cuts a checkpoint's frame, so a bad one that starts the file is refused, unless
        // the bit makes its record another type.
        const checkpoint = index == 0 and journal_mod.isCheckpoint(w.durable.items[0]) and
            at != frame + 12 + 4 + 12;
        if (last and region != .magic and !checkpoint and !sealed) {
            w.durable.shrinkRetainingCapacity(shrink(w, before));
            return w.reopen(&.{});
        }
        try w.refused(bytes, error.Corrupt);
        return w.salvage(bytes, before);
    }

    /// Requires `open` to refuse the file with `expected`, to return no records, and to leave the
    /// file's `bytes` as they were.
    fn refused(w: *World, bytes: []const u8, expected: Journal.OpenError) !void {
        var entries: std.ArrayList([]u8) = .empty;
        defer entries.deinit(w.gpa);
        if (Journal.open(w.gpa, w.disk.io(), w.disk.dir, name, .open, &entries)) |opened| {
            var j = opened;
            j.deinit();
            for (entries.items) |e| w.gpa.free(e);
            return w.fail("a flipped bit was not refused", .{});
        } else |err| if (err != expected) return w.fail(
            "a flipped bit failed open with {t}, not {t}",
            .{ err, expected },
        );
        if (entries.items.len != 0) return w.fail(
            "a refused open returned {d} records",
            .{entries.items.len},
        );
        const left = try w.disk.dir.readFileAlloc(w.disk.real, name, w.gpa, .limited(64 << 20));
        defer w.gpa.free(left);
        if (!std.mem.eql(u8, left, bytes)) w.fail("a refused open changed the file", .{});
    }

    /// A file of another version is refused and kept, whatever the mode. The bit flips back.
    fn refuseVersion(w: *World, bytes: []u8) !void {
        try w.refused(bytes, error.Unsupported);
        var entries: std.ArrayList([]u8) = .empty;
        defer entries.deinit(w.gpa);
        if (Journal.open(w.gpa, w.disk.io(), w.disk.dir, name, .salvage, &entries)) |opened| {
            var j = opened;
            j.deinit();
            return w.fail("a salvage opened a file of another version", .{});
        } else |err| if (err != error.Unsupported) return w.fail("salvage failed with {t}", .{err});
        bytes[7] = 1;
        try w.disk.dir.writeFile(w.disk.real, .{ .sub_path = name, .data = bytes });
        try w.disk.settle(name);
        return w.reopen(&.{});
    }

    /// Salvage keeps the `before` records in front of the damage and the damaged file's bytes
    /// under `<name>.corrupt`. A fault may stop it, and the next one finishes.
    fn salvage(w: *World, bytes: []const u8, before: u64) !void {
        const r = w.rng.random();
        if (w.failure != null) return;
        var entries: std.ArrayList([]u8) = .empty;
        defer {
            for (entries.items) |e| w.gpa.free(e);
            entries.deinit(w.gpa);
        }
        const fault: ?Fault = if (r.boolean()) r.enumValue(Fault) else null;
        if (fault) |f| w.inject(f);
        w.journal = Journal.open(w.gpa, w.disk.io(), w.disk.dir, name, .salvage, &entries) catch |err| again: {
            if (fault == null) return w.fail("salvage failed with {t}", .{err});
            w.note("  {t} stops a salvage: {t}", .{ fault.?, err });
            totals.stopped_salvages += 1;
            if (fault.? == .power) try w.powerLoss();
            w.disk.restart();
            break :again Journal.open(
                w.gpa,
                w.disk.io(),
                w.disk.dir,
                name,
                .salvage,
                &entries,
            ) catch |second| return w.fail("a second salvage failed with {t}", .{second});
        };
        w.disk.restart();
        w.journal.?.checkpoints = true;
        w.durable.shrinkRetainingCapacity(shrink(w, before));
        w.note("  salvaged {d} records", .{entries.items.len});
        if (!same(@ptrCast(entries.items), w.durable.items)) return w.fail(
            "salvage returned {d} records, {d} came before the damage",
            .{ entries.items.len, before },
        );
        try w.kept(bytes);
    }

    /// Counts `bytes`, a damaged file that a salvage cut, as kept.
    fn kept(w: *World, bytes: []const u8) !void {
        // A file damaged as an earlier one was needs no second copy.
        for (w.copies.items) |copy| if (std.mem.eql(u8, copy, bytes)) return w.checkCopies();
        if (w.copies.items.len == copy_names.len) return;
        try w.copies.append(w.gpa, try w.gpa.dupe(u8, bytes));
        return w.checkCopies();
    }

    /// Requires each copy that a salvage kept.
    fn checkCopies(w: *World) !void {
        for (w.copies.items, copy_names[0..w.copies.items.len]) |bytes, copy_name| {
            const copy = w.disk.dir.readFileAlloc(
                w.disk.real,
                copy_name,
                w.gpa,
                .limited(64 << 20),
            ) catch |err| return w.fail("the copy {s} is gone: {t}", .{ copy_name, err });
            defer w.gpa.free(copy);
            if (!std.mem.eql(u8, copy, bytes))
                return w.fail("{s} holds other bytes than the damaged file", .{copy_name});
        }
    }

    /// Makes a path through starts that may die, then requires it after a power loss.
    fn makePath(w: *World, root: []const u8) !void {
        const r = w.rng.random();
        const path = try std.fs.path.join(w.gpa, &.{ root, "home", ".zeptos", "sessions" });
        defer w.gpa.free(path);
        for (0..r.uintLessThan(u32, 4)) |_| {
            w.disk.die_in = 1 + r.uintLessThan(u32, 8);
            journal_mod.makePath(w.disk.io(), path) catch |err|
                w.note("a start stops making its path: {t}", .{err});
            if (r.boolean()) try w.disk.powerLoss(r) else w.disk.restart();
        }
        journal_mod.makePath(w.disk.io(), path) catch |err|
            return w.fail("the path cannot be made: {t}", .{err});
        try w.disk.powerLoss(r);
        Io.Dir.cwd().access(w.disk.real, path, .{}) catch |err|
            w.fail("a power loss took the path back: {t}", .{err});
    }
};

/// Where a bit flips.
const Region = enum { magic, version, length, payload_crc, head_crc, entry_length, entry, seal };

/// What every seed of a run did, printed at the end so a change that stops reaching a path shows.
var totals: struct {
    stopped_appends: u64 = 0,
    stopped_opens: u64 = 0,
    stopped_salvages: u64 = 0,
    kept_pending: u64 = 0,
    embedded: u64 = 0,
    refused_tails: u64 = 0,
    /// Files without a whole seal when a bit was to flip.
    unsealed: u64 = 0,
    flips: [std.enums.values(Region).len]u64 = @splat(0),
} = .{};

/// The bytes of a whole frame, as a tool result that printed a journal holds.
fn embeddedFrame() [20]u8 {
    var out: [20]u8 = undefined;
    out[12..].* = .{ 4, 0, 0, 0, 1, 2, 3, 4 };
    writeHead(out[0..12], 8, std.hash.Crc32.hash(out[12..]));
    return out;
}

/// The seal of a file whose last frame ends at `at`: the head of a frame of 2^32 - 1 bytes.
fn sealFor(at: u64) [12]u8 {
    var out: [12]u8 = undefined;
    writeHead(&out, 0xffffffff, @intCast(at));
    return out;
}

/// Writes the head of a frame whose payload has length `len` and CRC `crc`.
fn writeHead(head: *[12]u8, len: u32, crc: u32) void {
    std.mem.writeInt(u32, head[0..4], len, .little);
    std.mem.writeInt(u32, head[4..8], crc, .little);
    std.mem.writeInt(u32, head[8..12], std.hash.Crc32.hash(head[0..8]), .little);
}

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
        writeHead(&head, @intCast(e.len), std.hash.Crc32.hash(e));
        try bytes.appendSlice(w.gpa, &head);
        try bytes.appendSlice(w.gpa, e);
    }
    try w.disk.dir.writeFile(w.disk.real, .{ .sub_path = name, .data = bytes.items });
    try w.disk.settle(name);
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
    var disk: Disk = .init(gpa, .{ .real = real, .names = &(.{name} ++ copy_names), .page = 32 });
    defer disk.deinit();
    disk.dir = dir;
    var w: World = .{ .gpa = gpa, .disk = &disk, .rng = .init(seed), .trace = trace };
    disk.rng = w.rng.random();
    defer {
        w.close();
        for (w.durable.items) |d| gpa.free(d);
        w.durable.deinit(gpa);
        for (w.copies.items) |bytes| gpa.free(bytes);
        w.copies.deinit(gpa);
    }
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try w.makePath(path_buf[0..try dir.realPath(real, &path_buf)]);
    if (w.failure) |f| return try std.heap.page_allocator.dupe(u8, f);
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
    std.debug.print(
        "store sim: {d} seeds from {d}, {d} failures ({d} stopped appends, {d} of an " ++
            "unacknowledged batch kept, {d} stopped opens, {d} stopped salvages, {d} entries that " ++
            "hold a frame or a seal, {d} torn tails refused for one, {d} files without a seal, " ++
            "flips by region {any})\n",
        .{
            seeds,
            first,
            failures,
            totals.stopped_appends,
            totals.kept_pending,
            totals.stopped_opens,
            totals.stopped_salvages,
            totals.embedded,
            totals.refused_tails,
            totals.unsealed,
            totals.flips,
        },
    );
    if (failures != 0) std.process.exit(1);
}
