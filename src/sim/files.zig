//! Seeded fault simulation of the store of `zeptos serve` (`src/cli/files.zig`), which holds the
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
//! A flipped bit is left out: a line has no checksum, so the store finds one only where it breaks
//! the JSON. The files live under `/tmp/zeptos-sim-files-*`.
//!
//! Usage: files_sim [first_seed] [count] [--trace | --survey], as `src/sim/tree.zig`.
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
        if (r.uintLessThan(u8, 3) == 0) {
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
        return w.checkAll(unsure);
    }

    fn open(w: *World) !void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = try w.disk.dir.realPath(w.disk.real, &buf);
        w.files = Files.open(w.gpa, w.disk.io(), buf[0..len]) catch |err|
            return w.fail("the store does not open: {t}", .{err});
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
        switch (r.uintLessThan(u8, 16)) {
            0...6 => {
                const a = try w.draw(arena.allocator());
                w.note("append {d} rows to {s}", .{ a.rows.len, scopes[a.scope] });
                if (w.call(a)) {
                    if (a.conflicts) return w.fail("an append that conflicts landed", .{});
                    try w.acknowledge(a.scope, a.rows);
                } else |err| if (!a.conflicts or err != error.Conflict)
                    return w.fail("an append failed with {t}", .{err});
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

const owners = [_][]const u8{ "x", "y" };

/// The text of one row: a lease, a released lease, or characters that JSON escapes and does not.
fn text(r: std.Random, arena: std.mem.Allocator) ![]const u8 {
    if (r.uintLessThan(u8, 4) == 0) return arena.print(
        "{{\"lease\":\"{s}\",\"until\":{s}}}",
        .{ owners[r.uintLessThan(u32, owners.len)], if (r.uintLessThan(u8, 4) == 0) "0" else "7" },
    );
    const parts = [_][]const u8{
        "a",           "\n",         "\"", "\\", ",", ",\n", "\x00",
        "é",
        "{\"lease\":", "0123456789",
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
            "{d} stopped reads, {d} evictions)\n",
        .{
            seeds,
            first,
            failures,
            totals.stopped_appends,
            totals.kept,
            totals.stopped_reads,
            totals.evictions,
        },
    );
    if (failures != 0) std.process.exit(1);
}
