//! Seeded fault simulation of the store of `zeptos serve` (`bindings/zig/cli/files.zig`), which holds the
//! rows of every session that a user's devices share, one seed per run.
//!
//! The store runs on the drive model of `disk.zig`. Each run appends rows of random text to three
//! scopes and reads them back. Some rows are leases, and some appends carry a fence. It injects
//! these faults:
//! - **Death at an operation.** The process dies at the Nth write, truncation, sync, or create of
//!   an append, or of the first read after a restart, a write cut short at any byte. The power
//!   goes with it or stays on.
//! - **Failed sync** and **full disk.** The append fails, and the process dies in it, starts again
//!   later, or goes on.
//! - **Power loss** and **restart** between appends.
//! - **Eviction.** Enough other scopes are read that the store forgets the places of the rows.
//! - **Flipped bit** in a file at rest, some of whose files lost their seal first, or while the
//!   server runs.
//! - **Old file.** A run may start from a file without checksums.
//!
//! After each fault every scope is read and checked:
//! - **Durable.** Every acknowledged row comes back, in order, byte for byte. A row that a read
//!   returned counts as acknowledged, since a device acts on it.
//! - **Whole.** The rows of an append that was not acknowledged come back whole or not at all.
//!   When the process lives through the failure, they do not come back.
//! - **Readable.** No cut append makes its scope unreadable, whichever of its pages were lost.
//! - **Ordered.** An append at any other position than the scope's end is refused, and so is a
//!   fenced one whose fence is not the last lease.
//!
//! - **Damage is refused.** A flipped bit in a row fails each call to its scope, names the file and
//!   the line in one report, and leaves the bytes as they are. In the last append of a file that lost
//!   its seal it reads as a cut append. In the seal it changes nothing. In a running server it fails
//!   the reads of that row alone.
//!
//! A flipped bit in a file from before the checksums is left out, since nothing there shows it. The
//! files live under `/tmp/zeptos-sim-files-*`.
//!
//! Usage: files_sim [first_seed] [count] [--trace | --survey], as `bindings/zig/sim/tree.zig`.
const std = @import("std");
const zeptos = @import("zeptos");
const Disk = @import("disk.zig").Disk;
const Files = @import("files").Files;

const Io = std.Io;
const Store = zeptos.Store;
const assert = std.debug.assert;

/// Actions in one run.
const max_actions = 80;
/// More scopes than the store keeps the places of.
const evicting = 1025;
const scopes = [_][]const u8{ "events/a", "inbox/A", "log" };
/// The files of `scopes`, with `%XX` for `/` and capitals.
const names = [_][]const u8{ "events%2Fa.jsonl", "inbox%2F%41.jsonl", "log.jsonl" };

/// A fault that stops an append or a read, and what follows it.
const Fault = enum { killed, power, sync, full };

const World = struct {
    gpa: std.mem.Allocator,
    disk: *Disk,
    rng: std.Random.DefaultPrng,
    /// Rows the store acknowledged or returned, for each scope.
    durable: [scopes.len]std.ArrayList([]u8) = @splat(.empty),
    files: ?Files = null,
    /// The bytes of each scope's file that have no checksum.
    old: [scopes.len]u64 = @splat(0),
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
        if (w.files) |*f| f.deinit();
        w.files = null;
    }

    fn deinit(w: *World) void {
        w.close();
        for (&w.durable) |*rows| {
            for (rows.items) |row| w.gpa.free(row);
            rows.deinit(w.gpa);
        }
    }

    fn powerLoss(w: *World) !void {
        const r = w.rng.random();
        w.disk.lose_one = r.boolean();
        return w.disk.powerLoss(r);
    }

    fn acknowledge(w: *World, scope: u32, rows: []const []const u8) !void {
        for (rows) |row| try w.durable[scope].append(w.gpa, try w.gpa.dupe(u8, row));
    }

    /// Starts the server again on what the drive or the page cache holds. A fault may stop the
    /// first read of a scope, and the server then starts once more.
    fn restart(w: *World, unsure: ?Append) !void {
        const r = w.rng.random();
        w.close();
        w.disk.restart();
        try w.open();
        const faulted = r.uintLessThan(u8, 3) == 0;
        if (faulted) {
            const fault = r.enumValue(Fault);
            w.inject(fault);
            const scope = if (unsure) |a| a.scope else r.uintLessThan(u32, scopes.len);
            if (try w.check(scope, unsure)) {
                w.disk.restart();
            } else {
                w.note("  {t} stops a read of {s}", .{ fault, scopes[scope] });
                totals.stopped_reads += 1;
                w.close();
                if (fault == .power) try w.powerLoss();
                w.disk.restart();
                try w.open();
            }
        }
        try w.checkAll(unsure);
        // The first read of each file leaves its seal, unless a fault stopped that.
        if (faulted or w.failure != null) return;
        for (names, 0..) |name, scope| if (w.disk.dir.access(w.disk.real, name, .{}))
            try w.requireSeal(@intCast(scope))
        else |_| {};
    }

    fn open(w: *World) !void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = try w.disk.dir.realPath(w.disk.real, &buf);
        w.files = Files.open(w.gpa, w.disk.io(), buf[0..len]) catch |err|
            return w.fail("the store does not open: {t}", .{err});
        w.files.?.report = report;
        if (w.rng.random().uintLessThan(u8, 8) > 0) return;
        if (Files.open(w.gpa, w.disk.io(), buf[0..len])) |second| {
            var files = second;
            files.deinit();
            w.fail("two servers opened one store", .{});
        } else |err| if (err != error.InUse) w.fail("a second server failed with {t}", .{err});
    }

    fn checkAll(w: *World, unsure: ?Append) !void {
        for (0..scopes.len) |i| {
            if (w.failure != null) return;
            if (!try w.check(@intCast(i), unsure))
                w.fail("{s} is not readable", .{scopes[i]});
        }
    }

    /// Requires a scope to hold its durable rows, or also those of `unsure`, which then count as
    /// durable. False when the read fails.
    fn check(w: *World, scope: u32, unsure: ?Append) !bool {
        var arena: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena.deinit();
        const store = w.files.?.store();
        const got = store.read(
            store.ctx,
            scopes[scope],
            0,
            std.math.maxInt(u32),
            arena.allocator(),
        ) catch return false;
        const durable = w.durable[scope].items;
        w.note("  {s} holds {d} rows, {d} durable", .{ scopes[scope], got.len, durable.len });
        if (same(got, durable)) return true;
        if (unsure) |a| if (a.scope == scope and got.len == durable.len + a.rows.len and
            same(got[0..durable.len], durable) and same(got[durable.len..], a.rows))
        {
            totals.kept += 1;
            try w.acknowledge(scope, a.rows);
            return true;
        };
        w.fail("{s} returned {d} rows, {d} were durable, and they differ", .{
            scopes[scope],
            got.len,
            durable.len,
        });
        return true;
    }

    /// Reads part of a scope, as a device that follows it does.
    fn checkRange(w: *World, scope: u32) !void {
        const r = w.rng.random();
        var arena: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena.deinit();
        const durable = w.durable[scope].items;
        const from = r.uintAtMost(u32, @intCast(durable.len + 1));
        const limit = r.uintLessThan(u32, 5);
        const store = w.files.?.store();
        const got = store.read(store.ctx, scopes[scope], from, limit, arena.allocator()) catch |err|
            return w.fail("a read of {s} failed with {t}", .{ scopes[scope], err });
        const start = @min(from, durable.len);
        if (!same(got, durable[start..@min(durable.len, start + limit)])) w.fail(
            "{s} returned other rows than {d} from {d}",
            .{ scopes[scope], limit, from },
        );
    }

    /// Arms `fault` for the next append or read, at a random operation of it.
    fn inject(w: *World, fault: Fault) void {
        const r = w.rng.random();
        switch (fault) {
            .killed, .power => w.disk.die_in = 1 + r.uintLessThan(u32, 6),
            .sync => {
                w.disk.fail_sync_in = 1 + r.uintLessThan(u32, 3);
                w.disk.sync_kills = r.boolean();
            },
            .full => w.disk.room = r.uintLessThan(u64, 300),
        }
    }

    /// One call of `append` or `append_fenced`, and what it must answer without a fault.
    const Append = struct {
        scope: u32,
        expected: u32,
        rows: []const []const u8,
        fence: ?Store.Fence,
        conflicts: bool,
    };

    fn draw(w: *World, arena: std.mem.Allocator) !Append {
        const r = w.rng.random();
        const scope = r.uintLessThan(u32, scopes.len);
        const rows = try arena.alloc([]const u8, 1 + r.uintLessThan(u32, 12));
        for (rows) |*row| row.* = try text(r, arena);
        const held: u32 = @intCast(w.durable[scope].items.len);
        const expected = if (r.uintLessThan(u8, 8) == 0) r.uintAtMost(u32, held + 2) else held;
        const fence: ?Store.Fence = if (r.uintLessThan(u8, 4) == 0) .{
            .scope = scopes[r.uintLessThan(u32, scopes.len)],
            .owner = owners[r.uintLessThan(u32, owners.len)],
        } else null;
        return .{
            .scope = scope,
            .expected = expected,
            .rows = rows,
            .fence = fence,
            .conflicts = expected != held or if (fence) |f| !w.holds(f) else false,
        };
    }

    /// Whether the last lease row of the fence's scope is the fence's, unless it was released.
    fn holds(w: *World, fence: Store.Fence) bool {
        const scope = for (scopes, 0..) |known, i| {
            if (std.mem.eql(u8, known, fence.scope)) break i;
        } else unreachable;
        const rows = w.durable[scope].items;
        var i = rows.len;
        while (i > 0) {
            i -= 1;
            if (!std.mem.startsWith(u8, rows[i], "{\"lease\":")) continue;
            return rows[i]["{\"lease\":\"".len] == fence.owner[0] and
                std.mem.indexOf(u8, rows[i], ":0}") == null;
        }
        return false;
    }

    fn call(w: *World, a: Append) Store.Error!void {
        const store = w.files.?.store();
        const scope = scopes[a.scope];
        const fence = a.fence orelse return store.append(store.ctx, scope, a.expected, a.rows);
        return store.append_fenced.?(store.ctx, scope, a.expected, a.rows, fence);
    }

    fn step(w: *World) !void {
        const r = w.rng.random();
        assert(w.files != null);
        assert(w.failure == null);
        var arena: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena.deinit();
        switch (r.uintLessThan(u8, 18)) {
            0...6 => {
                const a = try w.draw(arena.allocator());
                w.note("append {d} rows to {s}", .{ a.rows.len, scopes[a.scope] });
                if (w.call(a)) {
                    if (a.conflicts) return w.fail("an append that conflicts landed", .{});
                    try w.acknowledge(a.scope, a.rows);
                } else |err| if (!a.conflicts or err != error.Conflict)
                    return w.fail("an append failed with {t}", .{err});
                if (!a.conflicts) try w.requireSeal(a.scope);
                try w.checkRange(r.uintLessThan(u32, scopes.len));
            },
            7...12 => try w.faulty(try w.draw(arena.allocator())),
            13 => {
                w.note("power loss", .{});
                w.close();
                try w.powerLoss();
                try w.restart(null);
            },
            14 => {
                w.note("restart", .{});
                try w.restart(null);
            },
            15, 16 => try w.flip(),
            else => if (r.uintLessThan(u8, 8) == 0) try w.evict(),
        }
    }

    /// One append with a fault armed.
    fn faulty(w: *World, a: Append) !void {
        const r = w.rng.random();
        const fault = r.enumValue(Fault);
        w.inject(fault);
        const acked = if (w.call(a)) true else |err| acked: {
            if (err == error.Conflict and !a.conflicts)
                return w.fail("an append in order conflicts", .{});
            break :acked false;
        };
        w.note("{t} in an append of {d} rows to {s}, acknowledged: {}", .{
            fault,
            a.rows.len,
            scopes[a.scope],
            acked,
        });
        if (acked and a.conflicts) return w.fail("an append that conflicts landed", .{});
        if (acked) try w.acknowledge(a.scope, a.rows) else totals.stopped_appends += 1;
        const died = w.disk.dead;
        const goes_on = !died and (fault == .sync or fault == .full) and r.boolean();
        w.disk.restart();
        if (goes_on) return w.checkAll(null);
        w.close();
        if (fault == .power) try w.powerLoss();
        return w.restart(if (acked or a.conflicts) null else a);
    }

    /// Requires the seal at the end of a scope's file, after an append that no fault met.
    fn requireSeal(w: *World, scope: u32) !void {
        const bytes = try w.disk.dir.readFileAlloc(w.disk.real, names[scope], w.gpa, .limited(64 << 20));
        defer w.gpa.free(bytes);
        if (!isSealed(bytes)) w.fail("no seal ends {s}", .{names[scope]});
    }

    /// Flips a bit of a scope's file, requires what the module comment says, and flips it back.
    fn flip(w: *World) !void {
        const r = w.rng.random();
        const scope = r.uintLessThan(u32, scopes.len);
        const running = r.uintLessThan(u8, 4) == 0;
        const bytes = w.disk.dir.readFileAlloc(w.disk.real, names[scope], w.gpa, .limited(64 << 20)) catch
            return;
        defer w.gpa.free(bytes);
        if (w.old[scope] > 0) return;
        // A full disk can refuse the seal.
        const has_seal = isSealed(bytes);
        const end = bytes.len - @as(u64, if (has_seal) 10 else 0);
        if (end == 0 or bytes[end - 1] != '\n') return;
        // The lines, read by hand: where each starts, and where the last append does.
        var starts: std.ArrayList(u64) = .empty;
        defer starts.deinit(w.gpa);
        var last: u64 = 0;
        var from: u64 = 0;
        for (bytes[0..end], 0..) |c, i| if (c == '\n') {
            if (bytes[i - @as(u64, if (bytes[i - 1] == ',') 10 else 9)] == ' ') last = starts.items.len;
            try starts.append(w.gpa, from);
            from = i + 1;
        };
        assert(from == end);
        assert(starts.items.len == w.durable[scope].items.len);
        const sealed = has_seal and (running or r.uintLessThan(u8, 4) > 0);
        const kept = bytes[0..if (sealed) bytes.len else end];
        var at = r.uintLessThan(u64, kept.len);
        var bit = @as(u8, 1) << r.int(u3);
        // A star after a quote becomes a newline, which leaves a line that ends as an old one does.
        if (r.uintLessThan(u8, 4) == 0) if (std.mem.indexOfPos(u8, kept, at, "\"*")) |quote| {
            at = quote + 1;
            bit = '*' ^ '\n';
        };
        // The newline between the last two appends, which joins their lines.
        if (last > 0 and r.uintLessThan(u8, 8) == 0) at = starts.items[last] - 1;
        w.note("flip a bit of {s} at byte {d} of {d}, sealed: {}, running: {}", .{
            names[scope],
            at,
            end,
            sealed,
            running,
        });
        totals.flips += 1;
        if (!running) w.close();
        kept[at] ^= bit;
        try w.disk.dir.writeFile(w.disk.real, .{ .sub_path = names[scope], .data = kept });
        try w.disk.settle(names[scope]);
        var row = starts.items.len;
        while (row > 0 and starts.items[row - 1] > at) row -= 1;
        if (running) {
            if (at < end) try w.checkRotten(scope, @intCast(row - 1), bytes[at] ^ bit == '\n');
        } else {
            w.disk.restart();
            try w.open();
            if (at >= end) {
                try w.checkAll(null);
            } else if (!sealed and row - 1 >= last) {
                totals.dropped += 1;
                for (w.durable[scope].items[last..]) |lost| w.gpa.free(lost);
                w.durable[scope].shrinkRetainingCapacity(last);
                return w.checkAll(null);
            } else try w.checkDamaged(scope, starts.items[row - 1]);
        }
        if (w.failure != null) return;
        w.close();
        // What the file holds now, whose seal the open may have written again.
        if (at < end) {
            kept[at] ^= bit;
            try w.disk.dir.writeFile(w.disk.real, .{ .sub_path = names[scope], .data = kept });
            try w.disk.settle(names[scope]);
        }
        return w.restart(null);
    }

    /// Requires a running server to fail the reads of `row`, whose line is damaged, and to serve the
    /// others. A damaged newline is no part of the row.
    fn checkRotten(w: *World, scope: u32, row: u32, newline: bool) !void {
        var arena: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena.deinit();
        const store = w.files.?.store();
        // A read of the scope before the bit flipped found its rows.
        for (w.durable[scope].items, 0..) |durable, i| {
            const got = store.read(store.ctx, scopes[scope], @intCast(i), 1, arena.allocator()) catch |err| {
                if (err != error.Unavailable) return w.fail("a damaged row failed with {t}", .{err});
                if (i != row or newline) return w.fail("a whole row is not readable", .{});
                continue;
            };
            if (i == row and !newline) return w.fail("a damaged row was returned", .{});
            if (!same(got, &.{durable})) return w.fail("a running server returned another row", .{});
        }
    }

    /// Requires each call to a damaged scope to fail and to leave the file, with one report that
    /// names the line at `at`.
    fn checkDamaged(w: *World, scope: u32, at: u64) !void {
        var arena: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena.deinit();
        const dir = w.disk.dir;
        const before = try dir.readFileAlloc(w.disk.real, names[scope], w.gpa, .limited(64 << 20));
        defer w.gpa.free(before);
        const store = w.files.?.store();
        reported = null;
        reports = 0;
        const held: u32 = @intCast(w.durable[scope].items.len);
        if (store.read(store.ctx, scopes[scope], 0, 1, arena.allocator())) |_|
            return w.fail("a damaged scope was read", .{})
        else |err| if (err != error.Unavailable) return w.fail("damage failed with {t}", .{err});
        if (store.append(store.ctx, scopes[scope], held, &.{"x"}))
            return w.fail("a damaged scope took a row", .{})
        else |err| if (err != error.Unavailable) return w.fail("damage failed with {t}", .{err});
        if (reports != 1 or reported != at)
            return w.fail("{d} reports name byte {?d}, not {d}", .{ reports, reported, at });
        const after = try dir.readFileAlloc(w.disk.real, names[scope], w.gpa, .limited(64 << 20));
        defer w.gpa.free(after);
        if (!std.mem.eql(u8, before, after)) w.fail("a damaged file changed", .{});
        totals.refused += 1;
    }

    /// Writes files without checksums, as an old server left them, some with a cut append.
    fn writeOld(w: *World) !void {
        const r = w.rng.random();
        for (names, 0..) |name, scope| {
            if (r.boolean()) continue;
            var arena: std.heap.ArenaAllocator = .init(w.gpa);
            defer arena.deinit();
            var out: Io.Writer.Allocating = .init(arena.allocator());
            for (0..1 + r.uintLessThan(u32, 3)) |_| {
                const rows = try arena.allocator().alloc([]const u8, 1 + r.uintLessThan(u32, 4));
                for (rows, 1..) |*row, count| {
                    row.* = try text(r, arena.allocator());
                    try std.json.Stringify.value(row.*, .{}, &out.writer);
                    try out.writer.writeAll(if (count < rows.len) ",\n" else "\n");
                }
                try w.acknowledge(@intCast(scope), rows);
            }
            w.old[scope] = out.written().len;
            // An append that a power loss cut: its end is gone, or a page inside it reads as zeros.
            if (r.boolean()) {
                const from = out.written().len;
                for (0..2) |_| {
                    try std.json.Stringify.value(try text(r, arena.allocator()), .{}, &out.writer);
                    try out.writer.writeAll(",\n");
                }
                try out.writer.writeAll("\"end\"\n");
                const cut = out.written()[from..];
                const at = r.uintLessThan(u64, cut.len);
                switch (r.uintLessThan(u8, 3)) {
                    0 => out.shrinkRetainingCapacity(@intCast(from + at)),
                    1 => @memset(cut[@intCast(at)..@intCast(@min(cut.len, at + 8))], 0),
                    // The comma of the first line, which ends no append even as a zero.
                    else => cut[std.mem.indexOfScalar(u8, cut, '\n').? - 1] = 0,
                }
            }
            try w.disk.dir.writeFile(w.disk.real, .{ .sub_path = name, .data = out.written() });
            try w.disk.settle(name);
            w.note("{s} is an old file of {d} rows", .{ name, w.durable[scope].items.len });
        }
    }

    fn evict(w: *World) !void {
        w.note("evict", .{});
        totals.evictions += 1;
        const store = w.files.?.store();
        var arena: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena.deinit();
        var buf: [16]u8 = undefined;
        for (0..evicting) |i| {
            const scope = std.fmt.bufPrint(&buf, "cold-{d}", .{i}) catch unreachable;
            const rows = store.read(store.ctx, scope, 0, 1, arena.allocator()) catch |err|
                return w.fail("a read of an empty scope failed with {t}", .{err});
            if (rows.len != 0) return w.fail("an empty scope has rows", .{});
        }
        return w.checkAll(null);
    }
};

/// The reports of damage since `checkDamaged` last reset them.
var reports: u32 = 0;
var reported: ?u64 = null;

fn report(_: []const u8, at: u64) void {
    reports += 1;
    reported = at;
}

/// The seal of a file whose last append ends at `at`, with a CRC-32 from the standard library.
fn sealFor(at: u64) [10]u8 {
    var bytes: [9]u8 = undefined;
    bytes[0] = '=';
    std.mem.writeInt(u64, bytes[1..], at, .little);
    var out: [10]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "={x:0>8}=", .{std.hash.Crc32.hash(&bytes)}) catch unreachable;
    return out;
}

fn isSealed(bytes: []const u8) bool {
    return bytes.len >= 10 and
        std.mem.eql(u8, bytes[bytes.len - 10 ..], &sealFor(bytes.len - 10));
}

const owners = [_][]const u8{ "x", "y" };

/// The text of one row: a lease, a released lease, or characters that JSON escapes and does not.
fn text(r: std.Random, arena: std.mem.Allocator) ![]const u8 {
    if (r.uintLessThan(u8, 4) == 0) return arena.print(
        "{{\"lease\":\"{s}\",\"until\":{s}}}",
        .{ owners[r.uintLessThan(u32, owners.len)], if (r.uintLessThan(u8, 4) == 0) "0" else "7" },
    );
    const parts = [_][]const u8{
        "a",           "\n",         "\"",  "\\", ",", ",\n", "\x00",
        "é",
        "{\"lease\":", "0123456789", "\"*",
    };
    const count = switch (r.uintLessThan(u8, 64)) {
        // A few of these make a file longer than the buffer the store scans with.
        0 => 8_000,
        1...16 => 0,
        else => r.uintLessThan(u32, 40),
    };
    var out: std.ArrayList(u8) = .empty;
    for (0..count) |_| try out.appendSlice(arena, parts[r.uintLessThan(u32, parts.len)]);
    // Its own lease rows are the only ones that start as a lease does.
    if (std.mem.startsWith(u8, out.items, "{")) out.items[0] = '[';
    return out.items;
}

/// What every seed of a run did, printed at the end so a change that stops reaching a path shows.
var totals: struct {
    stopped_appends: u64 = 0,
    stopped_reads: u64 = 0,
    kept: u64 = 0,
    evictions: u64 = 0,
    flips: u64 = 0,
    refused: u64 = 0,
    dropped: u64 = 0,
} = .{};

fn same(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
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
    var disk: Disk = .init(gpa, .{ .real = real, .names = &names, .page = 8 });
    defer disk.deinit();
    disk.dir = dir;
    var w: World = .{ .gpa = gpa, .disk = &disk, .rng = .init(seed), .trace = trace };
    disk.rng = w.rng.random();
    defer w.deinit();
    if (seed % 4 == 0) try w.writeOld();
    try w.restart(null);
    var n: u32 = 0;
    while (w.failure == null and n < max_actions) : (n += 1) {
        // A new file's name is unsynced only once, so the first appends meet the faults.
        if (n >= 6) {
            try w.step();
            continue;
        }
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        try w.faulty(try w.draw(arena.allocator()));
    }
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
    const path = @import("io.zig").scratch(io, &path_buf, "files");
    try Io.Dir.cwd().createDirPath(io, path);
    defer Io.Dir.cwd().deleteTree(io, path) catch {};
    var root = try Io.Dir.cwd().openDir(io, path, .{});
    defer root.close(io);
    var failures: u64 = 0;
    for (first..first + seeds) |seed| {
        var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
        const trace = std.mem.eql(u8, flag, "--trace");
        const failure = try runSeed(safe.allocator(), io, root, seed, trace);
        const leaked = safe.deinit() != 0;
        if (failure orelse if (leaked) @as([]const u8, "leaked memory") else null) |f| {
            failures += 1;
            std.debug.print(
                "files sim: seed {d} failed: {s}\n  replay: zig build sim -Dsim=files -Dseed={d}\n",
                .{ seed, f, seed },
            );
            if (!survey) std.process.exit(1);
        }
    }
    std.debug.print(
        "files sim: {d} seeds from {d}, {d} failures ({d} stopped appends, {d} of them kept, " ++
            "{d} stopped reads, {d} evictions, {d} flipped bits, {d} of them refused and {d} read as a " ++
            "cut append)\n",
        .{
            seeds,
            first,
            failures,
            totals.stopped_appends,
            totals.kept,
            totals.stopped_reads,
            totals.evictions,
            totals.flips,
            totals.refused,
            totals.dropped,
        },
    );
    if (failures != 0) std.process.exit(1);
}
