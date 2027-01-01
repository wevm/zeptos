//! Deterministic simulation of a session that several devices share through one remote store
//! (`src/core/follow` on `bindings/zig/sdk/inbox.zig` and `bindings/zig/sdk/store.zig`, `specs/009-follow`), one
//! seed per run.
//!
//! Each device keeps its pending list and its copy of the log in a disk of its own, which
//! survives a crash. Its process types the user's inputs, reads the inbox and the log, and
//! carries out the core's plans. Some devices may also be the brain. A device without one relies
//! on the server's fallback brain, which starts only when a message lands or a device asks for
//! it. A brain takes the lease with `Owner.acquire`, claims with `Owner.poll`, publishes
//! `accepted` to the log before the journal holds the request, as the engine does, admits the
//! request, answers, and runs its turn. Every journal and log append names the lease as its
//! fence. A device's brain runs on a task of its own and takes the device's inputs from the shipped
//! `Mailbox`, as `bindings/zig/sdk/shared.zig` runs it.
//!
//! The device is the shipped `Follower` of `bindings/zig/sdk/follow.zig`, over the shipped core, inbox
//! rows, leases, and `Store.Memory` with its fence. The brain's loop is this file's. A turn is a
//! wait and two rows, not an engine with a model. Some devices run two processes on one disk, and
//! in some seeds the server queues commands (`Store.send`) instead of the device's appends.
//!
//! Faults, in a seeded first part of each run:
//! - A crash or a close of any process at any store call, and a restart later. Each restart is a
//!   new process that starts from the disk.
//! - Appends that never land, that land and lose their reply, or that land up to two lease terms
//!   after the writer gave up on them, also after it crashed.
//! - Partitions up to four terms long, a latency on every call, and pushed log rows that arrive
//!   twice, out of order, or never.
//! - Stalls past the lease between any two steps of a brain, and before a device's fenced
//!   appends, as a laptop that sleeps.
//! - Wall clocks skewed by an eighth of the term, and in some seeds stepped ahead by up to two
//!   terms or back by up to an hour, past what the lease allows for.
//! - A process whose clock steps past the term of its device's lease takes it while the device's
//!   other process still syncs, up to ten times in some seeds. The older process may then stay busy
//!   for seconds with an input queued for its brain.
//! - Refusals by the brain and by the server, and wakes that the server loses.
//! - Streams of rows that end at any point, and outages of the log alone.
//!
//! In every eighth seed a device's message lands a term or more after the device sent it, often
//! once its own brain admitted the input.
//!
//! In every fourth seed the user takes inputs back at random moments, from any process of the
//! device. In every other fourth seed the inputs carry files of up to five rows.
//!
//! The faults then stop, clocks are corrected, and every device opens. Everything must drain
//! within 240 s of virtual time.
//!
//! Checks, each read from the rows of the stores with `std.json`:
//! - **F1, F9.** After the faults, every input a device kept is dropped or refused, every copy
//!   equals the log, and every admitted turn has its end and its result.
//! - **F2, F3.** The journal admits each request once and ends it once, and one device's
//!   requests in the order it kept them.
//! - **F4, F5.** When a device drops an input, its copy names it and the journal holds it.
//! - **F6.** Every copy is a prefix of the log.
//! - **F7.** No request a device reported as refused is in the journal.
//! - **F8.** No prefix of a pending list holds more inputs than its limit.
//! - **F10.** When a message lands or a device admits its own input, the server holds every row of
//!   each file that it names.
//! - **Fence.** Every journal and log row lands while its writer's lease row is the last, and so
//!   does every row that a device's store takes, but for an input that joins or is taken back.
//!
//! A range of 400 seeds or more also fails when no seed reached one of the paths in `totals`.
//!
//! Usage: follow_sim [first_seed] [count] [--trace | --survey], as `bindings/zig/sim/tree.zig`.
const std = @import("std");
const files = @import("remote").files;
const inbox = @import("inbox");
const sdk = @import("zeptos");
const sim_io = @import("io.zig");
const Sim = sim_io.Sim;

const assert = std.debug.assert;
const Io = std.Io;
const Store = sdk.Store;
const Memory = sdk.store.Memory;
const Owner = sdk.inbox.Owner;

const session = "s1";
const inbox_scope = "inbox/" ++ session;
const journal_scope = "journal/" ++ session;
const log_scope = "log/" ++ session;
const pending_scope = "pending/" ++ session;

const max_devices = 3;
const drain_ms = 240_000;
/// Rows a reader takes at a time, small enough that a long log takes several reads.
const page = 16;

/// A row of the journal. `by` is the lease of the brain that wrote it.
const Record = struct { kind: enum { admit, end }, request: []const u8, by: []const u8 };
/// A row of the session's log, which each device copies.
const Event = struct { event: enum { accepted, result }, request_id: []const u8, by: []const u8 };
const Named = struct { request_id: []const u8 };
const Message = struct { msg: Named };
/// A row of a device's pending list (`src/remote/device.blood`).
const Input = struct {
    add: ?Named = null,
    drop: ?u64 = null,
    refuse: ?u64 = null,
    code: []const u8 = "",
    empty: bool = false,

    fn withdrawn(input: Input) bool {
        return input.refuse != null and std.mem.eql(u8, input.code, "withdrawn");
    }
};

const Append = struct {
    scope: []const u8,
    expected: u32,
    rows: []const []const u8,
    fence: ?Store.Fence = null,
    /// The server queues the row where the inbox ends, unless a message of its request stands
    /// past this many rows.
    after: ?u32 = null,
};

/// An append whose writer gave up on it, which lands at `at_ms` if the log still allows it.
const Late = struct { at_ms: i64, append: Append };

/// Rows the server pushed to a device.
const Push = struct { source: sdk.follow.Source, from: u32, rows: []const []const u8 };

/// What a user does with one device, and the disk that survives its processes.
const Device = struct {
    number: u32,
    /// Whether it has providers, so it may be the brain.
    brain: bool,
    disk: Memory,
    /// How many inputs the user sends in all, how many were typed, and when the next one comes.
    inputs: u32,
    typed: u32 = 0,
    type_at: i64 = 0,
    /// The process that types the next input within a second, or 0 for any.
    typist: u32 = 0,
    skew_ms: i64,
    /// How far ahead a process's clock stepped to take the device's lease from the other one.
    ahead_ms: u32 = 0,
    /// The last input whose message the network held back.
    delayed: u64 = 0,
    overtake_at: i64 = 0,
    /// The process that wrote the last row of the device's lease.
    leased_by: u32 = 0,
    open_at: [2]i64 = @splat(0),
    /// The app and its extension, or two tabs: processes that share the disk.
    processes: [2]?*Process = @splat(null),
    /// How many of them run, and the last one that held the device's lease.
    tabs: u32,
    synced_by: u32 = 0,

    fn rows(d: *Device, scope: []const u8) []const []u8 {
        return if (d.disk.scopes.get(scope)) |list| list.items else &.{};
    }
};

/// One process: an open device or the server's fallback brain. It is the process's handle on
/// the remote store too.
const Process = struct {
    w: *World,
    number: u32,
    device: ?*Device,
    /// What the process allocates, which a crash leaves behind and the run frees.
    heap: std.heap.ArenaAllocator,
    future: ?Io.Future(void) = null,
    mail: std.ArrayList(Push) = .empty,
    cut_until: i64 = 0,
    clock_ms: i64 = 0,
    /// The server streams every new row to it.
    streaming: bool = false,
    host: ?*Host = null,
    /// The brain it runs, on its server or beside its follower.
    brain: ?*Brain = null,
    /// The user closes the app.
    closing: bool = false,
    done: bool = false,
    killed: bool = false,

    /// Ends the process where it stands. The system would free its kernel objects with its memory, and the
    /// kernel of this program holds at most 65,535 at once, so the run closes them.
    fn kill(p: *Process) void {
        if (p.brain) |brain| brain.owner.log.deinit();
        if (p.host) |h| if (!p.done) {
            if (h.follower.owner) |*owner| owner.log.deinit();
            h.follower.device.deinit();
        };
        p.w.sim.killProcess(p.number);
        p.killed = true;
    }

    fn store(p: *Process) Store {
        return .{
            .ctx = p,
            .append = append,
            .append_fenced = fenced,
            .read = read,
            .send = if (p.w.commands) post else null,
            .upload = if (p.w.files) put else null,
            .wake = nudge,
        };
    }

    /// The device's disk took rows. A drop must hold what F4 and F5 ask.
    fn kept(p: *Process, scope: []const u8, rows: []const []const u8) void {
        const w = p.w;
        const d = p.device.?;
        const listed = std.mem.eql(u8, scope, pending_scope);
        // Any process adds an input or takes one back. Every other row needs the device's lease.
        if (std.mem.eql(u8, scope, log_scope)) p.checkLease(rows[0]);
        if (!listed) return;
        for (rows) |bytes| {
            w.note("d{d} p{d} {s}", .{ d.number, p.number, bytes });
            var buffer: [1024]u8 = undefined;
            var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
            const row = parse(Input, fixed.allocator(), bytes) orelse
                return w.fail("d{d} keeps a row that does not read: {s}", .{ d.number, bytes });
            if (row.add == null and !row.withdrawn()) p.checkLease(bytes);
            if (row.drop) |id| checkDrop(w, d, id);
            totals.refused += @intFromBool(row.refuse != null and !row.withdrawn());
            totals.withdrawn += @intFromBool(row.withdrawn());
        }
    }

    /// The process that wrote a row holds the last lease of its device's store.
    fn checkLease(p: *Process, row: []const u8) void {
        const w = p.w;
        var it = std.mem.reverseIterator(p.device.?.rows("inbox/" ++ pending_scope));
        const lease = while (it.next()) |bytes| {
            if (std.mem.startsWith(u8, bytes, "{\"lease\":")) break bytes;
        } else return w.fail("fence: {s} landed with no lease", .{row});
        if (std.mem.indexOf(u8, lease, p.host.?.follower.owner.?.log.me) == null)
            w.fail("fence: {s} landed after another process took the device's lease", .{row});
    }

    /// The server queues a command, unless it refuses the caller.
    fn post(
        ctx: ?*anyopaque,
        id: []const u8,
        command: []const u8,
        after: u32,
        arena: std.mem.Allocator,
    ) Store.Error!Store.Sent {
        const p: *Process = @ptrCast(@alignCast(ctx.?));
        const w = p.w;
        assert(std.mem.eql(u8, id, session));
        const row = try std.mem.concat(arena, u8, &.{ "{\"msg\":", command, "}" });
        w.note("p{d} sends {s} after row {d}", .{ p.number, command, after });
        w.wait(w.latency_ms);
        if (p.cut()) return error.Unavailable;
        if (!w.calm and w.chance(w.denials)) {
            totals.denied += 1;
            w.note("the server refuses {s}", .{command});
            return .{ .refused = "forbidden" };
        }
        const request = parse(Named, arena, command).?.request_id;
        if (try w.queued(arena, request, after)) |position| return .{ .queued = position };
        if (try w.unclaimed() >= w.limit) return .full;
        const at: u32 = @intCast(w.rows(inbox_scope).len);
        // No task runs between the length and the append, as in the server's transaction.
        try p.write(.{ .scope = inbox_scope, .expected = at, .rows = &.{row}, .after = after });
        return .{ .queued = at };
    }

    /// The server takes a row of a file, unless it refuses the caller.
    fn put(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        row: []const u8,
        _: std.mem.Allocator,
    ) Store.Error!Store.Sent {
        const p: *Process = @ptrCast(@alignCast(ctx.?));
        const w = p.w;
        w.wait(w.latency_ms);
        if (p.cut()) return error.Unavailable;
        if (!w.calm and w.chance(w.denials / 8)) {
            w.note("the server refuses {s} {d}", .{ scope, expected });
            return .{ .refused = "forbidden" };
        }
        try p.write(.{ .scope = scope, .expected = expected, .rows = &.{row} });
        totals.pieces += 1;
        return .{ .queued = expected };
    }

    fn nudge(ctx: ?*anyopaque, id: []const u8) void {
        const p: *Process = @ptrCast(@alignCast(ctx.?));
        assert(std.mem.eql(u8, id, session));
        if (p.cut()) return;
        totals.wakes += 1;
        p.w.note("p{d} wakes the server", .{p.number});
        p.w.wake();
    }

    /// Whether a partition keeps this process from the server.
    fn cut(p: *Process) bool {
        const w = p.w;
        if (w.calm) return false;
        if (w.nowMs() < p.cut_until) return true;
        if (w.chance(w.faults / 4)) p.cut_until = w.nowMs() + w.below(4 * w.lease_ms);
        return w.nowMs() < p.cut_until;
    }

    fn send(p: *Process, a: Append) Store.Error!void {
        const w = p.w;
        w.wait(w.latency_ms);
        if (p.cut()) return error.Unavailable;
        return p.write(a);
    }

    /// An append at the server, whose reply may get lost.
    fn write(p: *Process, a: Append) Store.Error!void {
        const w = p.w;
        // A lost answer to a journal append is the rarest path to a request that ran in doubt.
        const odds = if (std.mem.eql(u8, a.scope, journal_scope)) 4 * w.faults else w.faults;
        const queues = w.delays and a.after != null;
        if (queues and !w.calm and try p.delayed(a)) return error.Unavailable;
        if (!w.calm and w.chance(odds)) {
            switch (w.below(3)) {
                0 => w.note("p{d}'s append to {s} never lands", .{ p.number, a.scope }),
                1 => {
                    w.land(a) catch return error.Unavailable;
                    totals.unanswered += 1;
                    w.note("p{d}'s append to {s} loses its reply", .{ p.number, a.scope });
                },
                else => {
                    w.note("p{d}'s append to {s} is late", .{ p.number, a.scope });
                    try w.postpone(a);
                },
            }
            w.wait(w.latency_ms);
            return error.Unavailable;
        }
        const landed = w.land(a);
        w.wait(w.latency_ms);
        return landed;
    }

    /// Whether the network holds back a device's message. Only its first attempt lands.
    fn delayed(p: *Process, a: Append) error{OutOfMemory}!bool {
        const w = p.w;
        const d = p.device.?;
        var scratch: std.heap.ArenaAllocator = .init(w.gpa);
        defer scratch.deinit();
        const request = parse(Message, scratch.allocator(), a.rows[0]).?.msg.request_id;
        const number = ownId(d, request).?;
        if (number % 2 == 0) return false;
        if (number <= d.delayed) return true;
        d.delayed = number;
        w.note("p{d}'s message for {s} is late", .{ p.number, request });
        try w.postpone(a);
        w.late.items[w.late.items.len - 1].at_ms += w.lease_ms;
        return true;
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) Store.Error!void {
        const p: *Process = @ptrCast(@alignCast(ctx.?));
        return p.send(.{ .scope = scope, .expected = expected, .rows = rows });
    }

    fn fenced(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
        fence: Store.Fence,
    ) Store.Error!void {
        const p: *Process = @ptrCast(@alignCast(ctx.?));
        return p.send(.{ .scope = scope, .expected = expected, .rows = rows, .fence = fence });
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: std.mem.Allocator,
    ) Store.Error![]const []const u8 {
        const p: *Process = @ptrCast(@alignCast(ctx.?));
        const w = p.w;
        w.wait(w.latency_ms);
        if (p.cut()) return error.Unavailable;
        // An outage of the log alone leaves a device's copy far behind its answers.
        const is_log = std.mem.eql(u8, scope, log_scope);
        if (p.device != null and is_log and !w.calm and w.chance(w.lag)) return error.Unavailable;
        const remote = w.remote.store();
        const rows = try remote.read(remote.ctx, scope, from, limit, arena);
        w.wait(w.latency_ms);
        return rows;
    }
};

const World = struct {
    gpa: std.mem.Allocator,
    sim: *Sim,
    rng: std.Random.DefaultPrng,
    /// Holds what lives as long as the run: processes and late appends.
    arena: std.heap.ArenaAllocator,
    remote: Memory,
    devices: []Device = &.{},
    processes: std.ArrayList(*Process) = .empty,
    late: std.ArrayList(Late) = .empty,
    server: ?*Process = null,
    /// When a wake starts the server's brain.
    wake_at: ?i64 = null,
    /// The wall clock without skew when the run starts.
    epoch_ms: i64,
    /// The faults stopped.
    calm: bool = false,
    /// Out of 256, how often an append goes wrong.
    faults: u32,
    /// Out of 256, how often a brain refuses a request, and how often one stalls.
    refusals: u32,
    stalls: u32,
    /// Whether wall clocks step past what the lease allows for.
    wild_clocks: bool,
    crashes_left: u32,
    /// Out of 256, how often a device's idle process takes the lease of the one that still syncs.
    overlaps: u32,
    /// Out of 256, how often a device's read of the log fails, and how often a row is pushed.
    lag: u32,
    pushes: u32,
    /// How often a device reads what no stream covers.
    poll_ms: u32,
    /// The server queues commands, and out of 256, how often it refuses one for good.
    commands: bool,
    denials: u32,
    /// Out of 256, how often a user takes back an input in one pass of a process.
    regrets: u32,
    /// Whether inputs carry files.
    files: bool = false,
    /// Whether the message of each odd input lands once, a term or more after its device sent it.
    delays: bool = false,
    lease_ms: u32,
    /// How long a device's own lease lasts, which its processes take in turn.
    device_lease_ms: u32,
    /// The inbox's limit and each pending list's.
    limit: u32,
    pending: u32,
    latency_ms: u32,
    /// The device number of the last brain, 0 for the server's.
    last_brain: ?u32 = null,
    failure: ?[]const u8 = null,
    failure_buf: [512]u8 = undefined,
    trace: bool,

    fn fail(w: *World, comptime fmt: []const u8, args: anytype) void {
        if (w.failure != null) return;
        w.failure = std.fmt.bufPrint(&w.failure_buf, fmt, args) catch "a failure too long to print";
        w.note("FAILED {s}", .{w.failure.?});
    }

    fn note(w: *World, comptime fmt: []const u8, args: anytype) void {
        if (w.trace) std.debug.print("{d:>7} ms  " ++ fmt ++ "\n", .{w.nowMs()} ++ args);
    }

    fn nowMs(w: *const World) i64 {
        return @intCast(@divTrunc(w.sim.elapsed().nanoseconds, std.time.ns_per_ms));
    }

    fn below(w: *World, limit: u32) u32 {
        return w.rng.random().uintLessThan(u32, @max(1, limit));
    }

    /// True `odds` times out of 256.
    fn chance(w: *World, odds: u32) bool {
        return w.below(256) < odds;
    }

    fn sleep(w: *World, ms: u32) void {
        w.sim.io().sleep(.fromMilliseconds(ms), .awake) catch {};
    }

    fn wait(w: *World, most_ms: u32) void {
        if (most_ms > 0) w.sleep(w.below(most_ms + 1));
    }

    /// A pause past the lease between two steps of a process, as a laptop that sleeps.
    fn stall(w: *World) void {
        if (w.calm or !w.chance(w.stalls)) return;
        const ms = w.lease_ms + w.below(2 * w.lease_ms);
        totals.stalls += 1;
        w.note("a process stalls for {d} ms", .{ms});
        w.sleep(ms);
    }

    fn rows(w: *World, scope: []const u8) []const []u8 {
        return if (w.remote.scopes.get(scope)) |list| list.items else &.{};
    }

    /// An append reaches the remote store.
    fn land(w: *World, a: Append) Store.Error!void {
        const remote = w.remote.store();
        var at = a.expected;
        if (a.after) |after| {
            var scratch: std.heap.ArenaAllocator = .init(w.gpa);
            defer scratch.deinit();
            const message = parse(Message, scratch.allocator(), a.rows[0]).?;
            const request = message.msg.request_id;
            if (try w.queued(scratch.allocator(), request, after) != null) return;
            at = @intCast(w.rows(a.scope).len);
        }
        if (a.fence) |fence|
            try remote.append_fenced.?(remote.ctx, a.scope, at, a.rows, fence)
        else
            try remote.append(remote.ctx, a.scope, at, a.rows);
        for (a.rows) |row| w.note("{s} {d}: {s}", .{ a.scope, at, row });
        if (a.fence != null) w.checkFence(a);
        if (std.mem.eql(u8, a.scope, log_scope)) try w.push(.log, at);
        if (std.mem.eql(u8, a.scope, inbox_scope)) try w.push(.inbox, at);
        // The server handles the append, so it sees a message that no brain serves.
        const message = std.mem.startsWith(u8, a.rows[0], "{\"msg\":");
        if (message) w.checkFiles(a.rows[0]["{\"msg\":".len .. a.rows[0].len - 1]);
        if (message and !w.leased()) w.wake();
    }

    /// F10: the server holds every row of each file that a command names, before a brain reads it.
    fn checkFiles(w: *World, command: []const u8) void {
        if (!w.files) return;
        var scratch: std.heap.ArenaAllocator = .init(w.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const named = files.named(arena, command) catch return w.fail("out of memory", .{});
        for (named) |file| {
            const scope = arena.print("file/{s}/{s}", .{ session, file.sha256 }) catch
                return w.fail("out of memory", .{});
            const held = w.rows(scope);
            if (held.len != file.rows()) return w.fail(
                "F10: {s} goes out with {d} of {d} rows of its file",
                .{ command, held.len, file.rows() },
            );
            for (held, 0..) |row, i| {
                const want = arena.print("{s} {d}", .{ file.sha256, i }) catch
                    return w.fail("out of memory", .{});
                if (!std.mem.eql(u8, row, want))
                    return w.fail("F10: row {d} of {s} is {s}", .{ i, scope, row });
            }
            totals.files += 1;
        }
    }

    fn postpone(w: *World, a: Append) error{OutOfMemory}!void {
        const arena = w.arena.allocator();
        const copies = try arena.alloc([]const u8, a.rows.len);
        for (a.rows, copies) |row, *copy| copy.* = try arena.dupe(u8, row);
        try w.late.append(arena, .{ .at_ms = w.nowMs() + w.below(2 * w.lease_ms), .append = .{
            .scope = try arena.dupe(u8, a.scope),
            .expected = a.expected,
            .rows = copies,
            .after = a.after,
            .fence = if (a.fence) |fence| .{
                .scope = try arena.dupe(u8, fence.scope),
                .owner = try arena.dupe(u8, fence.owner),
            } else null,
        } });
    }

    fn landLate(w: *World) void {
        var i: u32 = 0;
        while (i < w.late.items.len) {
            if (w.late.items[i].at_ms > w.nowMs()) {
                i += 1;
                continue;
            }
            const late = w.late.orderedRemove(i);
            w.land(late.append) catch continue;
            totals.late += 1;
        }
    }

    /// Sends the rows from `from` to the open devices: in order to one with a stream, and
    /// otherwise in any order, twice, or never.
    fn push(w: *World, source: sdk.follow.Source, from: u32) error{OutOfMemory}!void {
        const scope = if (source == .log) log_scope else inbox_scope;
        const all: []const []const u8 = w.rows(scope);
        // The store may move its list as it grows, but never a row.
        const sent = try w.arena.allocator().dupe([]const u8, all[from..]);
        const pushed: Push = .{ .source = source, .from = from, .rows = sent };
        for (w.devices) |*d| for (d.processes) |process| {
            const p = process orelse continue;
            if (p.streaming) {
                try p.mail.append(p.heap.allocator(), pushed);
                continue;
            }
            const times: u32 = if (!w.chance(w.pushes)) 0 else 1 + w.below(9) / 8;
            for (0..times) |_| {
                const place = w.below(@intCast(p.mail.items.len + 1));
                try p.mail.insert(p.heap.allocator(), place, pushed);
            }
        };
    }

    /// The position of the request's first message at `after` or later.
    fn queued(w: *World, arena: std.mem.Allocator, request: []const u8, after: u32) !?u32 {
        const all = w.rows(inbox_scope);
        for (all[@min(after, all.len)..], after..) |row, position| {
            const message = parse(Message, arena, row) orelse continue;
            if (std.mem.eql(u8, message.msg.request_id, request)) return @intCast(position);
        }
        return null;
    }

    /// The messages that wait unclaimed, as the server counts them.
    fn unclaimed(w: *World) error{OutOfMemory}!u32 {
        var log: inbox.Log = try .init(w.gpa, "server", 64);
        defer log.deinit();
        for (w.rows(inbox_scope)) |row| try log.ingest(row);
        return log.unclaimed();
    }

    /// Asks the server to start its brain, which it ignores while one runs.
    fn wake(w: *World) void {
        if (w.server != null or w.wake_at != null) return;
        if (!w.calm and w.chance(64)) return w.note("the server loses a wake", .{});
        w.wake_at = w.nowMs() + w.below(200);
    }

    const Lease = struct { lease: ?[]const u8 = null, until: i64 = 0 };

    /// The inbox's last lease row.
    fn lastLease(w: *World, arena: std.mem.Allocator) ?Lease {
        var it = std.mem.reverseIterator(w.rows(inbox_scope));
        while (it.next()) |row| {
            const r = parse(Lease, arena, row) orelse continue;
            if (r.lease != null) return r;
        }
        return null;
    }

    /// Whether some process holds the lease by the server's clock.
    fn leased(w: *World) bool {
        var scratch: std.heap.ArenaAllocator = .init(w.gpa);
        defer scratch.deinit();
        const last = w.lastLease(scratch.allocator()) orelse return false;
        return last.until > w.epoch_ms + w.nowMs();
    }

    /// The writer of a fenced row holds the last lease row, and has not released it.
    fn checkFence(w: *World, a: Append) void {
        var scratch: std.heap.ArenaAllocator = .init(w.gpa);
        defer scratch.deinit();
        const By = struct { by: []const u8 };
        const row = parse(By, scratch.allocator(), a.rows[0]) orelse
            return w.fail("{s} does not read", .{a.rows[0]});
        const last = w.lastLease(scratch.allocator()) orelse
            return w.fail("{s} landed with no lease", .{a.rows[0]});
        if (last.until == 0 or !std.mem.eql(u8, last.lease.?, row.by))
            w.fail("fence: {s} landed after its writer's lease", .{a.rows[0]});
    }
};

/// Reads a row's fields into `arena`. Null when one is missing.
fn parse(comptime T: type, arena: std.mem.Allocator, row: []const u8) ?T {
    const lax: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    return std.json.parseFromSliceLeaky(T, arena, row, lax) catch null;
}

/// The device's own number for request `d<device>-<id>`, or null for another device's.
fn ownId(d: *const Device, request: []const u8) ?u64 {
    const dash = std.mem.indexOfScalar(u8, request, '-') orelse return null;
    const device = std.fmt.parseInt(u32, request[1..dash], 10) catch return null;
    if (device != d.number) return null;
    return std.fmt.parseInt(u64, request[dash + 1 ..], 10) catch null;
}

/// The brain: the process that holds the lease, a device or the server.
const Brain = struct {
    p: *Process,
    owner: Owner,
    turns: std.ArrayList(Turn) = .empty,
    /// The lengths of the journal and the log this brain knows.
    journal: u32 = 0,
    log: u32 = 0,
    /// When the running turn ends.
    ends_at: ?i64 = null,

    /// A request as the journal (`admitted`, `ended`) and the log (`shown`, `told`) hold it.
    const Turn = struct {
        request: []const u8,
        admitted: bool = false,
        ended: bool = false,
        shown: bool = false,
        told: bool = false,
    };

    /// Takes the lease and reads what the last brain left, or null when it cannot.
    fn open(p: *Process) error{OutOfMemory}!?Brain {
        const w = p.w;
        const gpa = p.heap.allocator();
        const owner = Owner.acquire(
            gpa,
            w.sim.io(),
            p.store(),
            session,
            .{ .lease_ms = w.lease_ms },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LeaseHeld, error.StoreUnavailable => return null,
        };
        var b: Brain = .{ .p = p, .owner = owner };
        // The lease ends at its deadline. A release would say that no turn is open.
        b.load() catch {
            b.deinit();
            return null;
        };
        const place = if (p.device) |d| d.number else 0;
        w.note("p{d} is the brain", .{p.number});
        if (w.last_brain) |last| totals.moves += @intFromBool(last != place);
        w.last_brain = place;
        for (b.turns.items) |*turn| {
            if (turn.shown and !turn.admitted) totals.early += 1;
            // A resumed session may name an open request again.
            if (turn.admitted and !turn.ended and w.chance(64)) turn.shown = false;
        }
        return b;
    }

    fn deinit(b: *Brain) void {
        b.p.brain = null;
        b.owner.deinit(b.p.heap.allocator());
    }

    fn load(b: *Brain) !void {
        const gpa = b.p.heap.allocator();
        const store = b.p.store();
        while (true) {
            const rows = try store.read(store.ctx, journal_scope, b.journal, page, gpa);
            for (rows) |bytes| {
                const row = parse(Record, gpa, bytes) orelse return error.Unavailable;
                const turn = try b.turnOf(row.request);
                if (row.kind == .admit) turn.admitted = true else turn.ended = true;
            }
            b.journal += @intCast(rows.len);
            if (rows.len < page) break;
        }
        while (true) {
            const rows = try store.read(store.ctx, log_scope, b.log, page, gpa);
            for (rows) |bytes| {
                const row = parse(Event, gpa, bytes) orelse return error.Unavailable;
                const turn = try b.turnOf(row.request_id);
                if (row.event == .accepted) turn.shown = true else turn.told = true;
            }
            b.log += @intCast(rows.len);
            if (rows.len < page) break;
        }
    }

    fn turnOf(b: *Brain, request: []const u8) error{OutOfMemory}!*Turn {
        const gpa = b.p.heap.allocator();
        for (b.turns.items) |*turn| if (std.mem.eql(u8, turn.request, request)) return turn;
        try b.turns.append(gpa, .{ .request = try gpa.dupe(u8, request) });
        return &b.turns.items[b.turns.items.len - 1];
    }

    /// Appends one row inside the lease's term. Any failure closes the brain, as it closes a
    /// session, since the row may have landed.
    fn append(b: *Brain, scope: []const u8, length: *u32, row: anytype) !void {
        const w = b.p.w;
        const io = w.sim.io();
        const bytes = try std.json.Stringify.valueAlloc(b.p.heap.allocator(), row, .{});
        try b.owner.hold(io);
        w.stall();
        const store = b.p.store();
        try store.append_fenced.?(store.ctx, scope, length.*, &.{bytes}, .{
            .scope = b.owner.scope,
            .owner = b.owner.log.me,
        });
        length.* += 1;
        w.stall();
        try b.owner.hold(io);
    }

    fn record(b: *Brain, row: Record) !void {
        return b.append(journal_scope, &b.journal, row);
    }

    fn publish(b: *Brain, row: Event) !void {
        return b.append(log_scope, &b.log, row);
    }

    /// Admits a request that the journal does not hold. The log names it first.
    fn admit(b: *Brain, request: []const u8) !void {
        const me = b.owner.log.me;
        const turn = try b.turnOf(request);
        if (!turn.shown)
            try b.publish(.{ .event = .accepted, .request_id = turn.request, .by = me });
        turn.shown = true;
        try b.record(.{ .kind = .admit, .request = turn.request, .by = me });
        turn.admitted = true;
    }

    fn holds(b: *Brain, request: []const u8) bool {
        for (b.turns.items) |turn| if (std.mem.eql(u8, turn.request, request)) return turn.admitted;
        return false;
    }

    /// Claims and answers one message, and moves one turn on.
    fn step(b: *Brain) !void {
        const w = b.p.w;
        w.stall();
        try b.work();
        const claim = try b.owner.poll(w.sim.io(), true) orelse return;
        const command = parse(Named, b.p.heap.allocator(), claim.command) orelse
            return w.fail("claimed a command that does not read: {s}", .{claim.command});
        w.stall();
        const answer = answer: {
            if (b.owner.existing(b.holds(command.request_id))) {
                totals.existing += 1;
                break :answer "existing";
            }
            if (!w.calm and w.chance(w.refusals)) break :answer "queue-full";
            try b.admit(command.request_id);
            break :answer "queued";
        };
        w.stall();
        try b.owner.answer(claim, answer);
    }

    /// Publishes what the last brain did not, and runs the oldest open turn.
    fn work(b: *Brain) !void {
        const w = b.p.w;
        const me = b.owner.log.me;
        for (b.turns.items) |*turn| {
            if (!turn.admitted or turn.shown) continue;
            try b.publish(.{ .event = .accepted, .request_id = turn.request, .by = me });
            turn.shown = true;
        }
        for (b.turns.items) |*turn| {
            if (!turn.admitted or turn.told) continue;
            if (!turn.ended) {
                const ends_at = b.ends_at orelse w.nowMs() + w.below(w.lease_ms);
                b.ends_at = ends_at;
                if (w.nowMs() < ends_at) return;
                b.ends_at = null;
                try b.record(.{ .kind = .end, .request = turn.request, .by = me });
                turn.ended = true;
            }
            try b.publish(.{ .event = .result, .request_id = turn.request, .by = me });
            turn.told = true;
            return;
        }
    }

    /// Releases the lease once nothing waits and every turn ended (`specs/009-follow` F9). False
    /// when the brain must go on.
    fn release(b: *Brain) bool {
        for (b.turns.items) |turn| if (turn.admitted and !turn.told) return false;
        b.owner.release(b.p.w.sim.io(), .{});
        return b.owner.lost or b.owner.log.state.role != .owning;
    }
};

/// A device's brain on a task of its own, as `Shared` runs it: the follower queues inputs in its
/// mailbox, and it takes them between two messages.
const Led = struct {
    brain: Brain,
    mailbox: sdk.inbox.Mailbox,
    task: Io.Future(void),
    /// The brain stopped on its own.
    ended: bool = false,

    fn open(p: *Process) !?*Led {
        const gpa = p.heap.allocator();
        const io = p.w.sim.io();
        const led = try gpa.create(Led);
        led.* = .{
            .brain = try Brain.open(p) orelse return null,
            .mailbox = .init(gpa, io, .{ .ctx = null, .heard = unheard }),
            .task = undefined,
        };
        p.brain = &led.brain;
        led.task = try io.concurrent(run, .{led});
        return led;
    }

    /// The follower looks at the mailbox in each of its passes.
    fn unheard(_: ?*anyopaque) void {}

    fn close(led: *Led) void {
        led.mailbox.stop();
        led.task.await(led.brain.p.w.sim.io());
    }

    fn run(led: *Led) void {
        const p = led.brain.p;
        const w = p.w;
        while (!led.mailbox.stopped()) {
            led.step() catch |err| {
                w.note("d{d} stops as the brain: {t}", .{ p.device.?.number, err });
                led.ended = true;
                return;
            };
            w.sleep(1 + w.below(100));
        }
    }

    fn step(led: *Led) !void {
        const p = led.brain.p;
        const busy = !p.w.calm and p.w.nowMs() < p.host.?.busy_until;
        const owner = &led.brain.owner;
        if (!busy) while (led.mailbox.take(owner.claimed)) |command|
            led.mailbox.reply(try led.answer(command));
        try led.brain.step();
    }

    fn answer(led: *Led, command: []const u8) !sdk.inbox.Answer {
        const b = &led.brain;
        const w = b.p.w;
        const named = parse(Named, b.p.heap.allocator(), command) orelse {
            w.fail("the device admits a command that does not read: {s}", .{command});
            return .invalid_command;
        };
        w.checkFiles(command);
        if (b.holds(named.request_id)) return .existing;
        if (!w.calm and w.chance(w.refusals)) return .queue_full;
        try b.admit(named.request_id);
        totals.direct += 1;
        return .queued;
    }
};

/// The server's fallback brain, from a wake until nothing is left.
fn serve(p: *Process) void {
    const w = p.w;
    defer p.done = true;
    var brain = (Brain.open(p) catch return w.fail("out of memory", .{})) orelse return;
    p.brain = &brain;
    defer brain.deinit();
    var quiet_at = w.nowMs() + w.below(1000);
    while (true) {
        const turns = brain.turns.items.len;
        brain.step() catch |err| return w.note("p{d} stops: {t}", .{ p.number, err });
        if (brain.turns.items.len != turns) quiet_at = w.nowMs() + w.below(1000);
        if (w.nowMs() >= quiet_at and brain.release()) return w.note("p{d} releases", .{p.number});
        w.sleep(1 + w.below(80));
    }
}

/// An open device: the shipped follower on the device's disk, and the brain it may open.
const Host = struct {
    p: *Process,
    w: *World,
    d: *Device,
    gpa: std.mem.Allocator,
    follower: sdk.follow.Follower = undefined,
    brain: ?*Led = null,
    /// How much of the copy and the pending list the view saw.
    shown: u32 = 0,
    listed: ?u32 = null,
    streaming: bool = false,
    /// Until when its sync waits on the network, and its brain works through its messages.
    busy_until: i64 = 0,

    fn init(h: *Host, p: *Process) !void {
        const w = p.w;
        const d = p.device.?;
        h.* = .{ .p = p, .w = w, .d = d, .gpa = p.heap.allocator() };
        h.follower = try .init(h.gpa, w.sim.io(), .{
            .id = session,
            .local = .{
                .ctx = p,
                .append = diskAppend,
                .append_fenced = diskFenced,
                .read = diskRead,
            },
            .remote = p.store(),
            .view = .{ .ctx = h, .log = showLog, .pending = showPending },
            .brain = if (d.brain) .{
                .ctx = h,
                .open = openBrain,
                .admit = admit,
                .running = running,
                .close = closeBrain,
            } else null,
            .pending_limit = w.pending,
            .inbox_limit = w.limit,
            .lease_ms = w.device_lease_ms,
            .poll_ms = w.poll_ms,
            .wake_ms = w.lease_ms / 2,
        });
        p.host = h;
    }

    fn of(ctx: ?*anyopaque) *Host {
        return @ptrCast(@alignCast(ctx.?));
    }

    /// F6 for the view: it shows each row of the copy once, in order.
    fn showLog(ctx: ?*anyopaque, rows: []const []const u8, from: u32) void {
        const h = of(ctx);
        const copy = h.d.rows(log_scope);
        if (from != h.shown) return h.w.fail("the view skips from {d} to {d}", .{ h.shown, from });
        for (rows, copy[from..][0..rows.len]) |row, held| if (!std.mem.eql(u8, row, held))
            return h.w.fail("the view shows {s}, not {s}", .{ row, held });
        h.shown += @intCast(rows.len);
    }

    fn showPending(ctx: ?*anyopaque, row: []const u8, position: u32) void {
        const h = of(ctx);
        const next = h.listed orelse position;
        if (position != next)
            return h.w.fail("the list skips from {d} to {d}", .{ next, position });
        if (!std.mem.eql(u8, row, h.d.rows(pending_scope)[position]))
            return h.w.fail("the view lists {s}, which the disk lacks", .{row});
        h.listed = position + 1;
    }

    fn openBrain(ctx: ?*anyopaque) bool {
        const h = of(ctx);
        assert(h.brain == null);
        h.brain = Led.open(h.p) catch null;
        return h.brain != null;
    }

    fn running(ctx: ?*anyopaque) bool {
        const h = of(ctx);
        if (!h.brain.?.ended) return true;
        h.brain.?.close();
        h.brain.?.brain.deinit();
        h.brain = null;
        return false;
    }

    fn closeBrain(ctx: ?*anyopaque) void {
        const h = of(ctx);
        const led = h.brain orelse return;
        led.close();
        h.brain = null;
        if (!led.ended) _ = led.brain.release();
        led.brain.deinit();
    }

    fn admit(ctx: ?*anyopaque, command: []const u8, after: u32) sdk.follow.Admission {
        const h = of(ctx);
        const led = h.brain.?;
        const asked = led.mailbox.ask(command, after) catch return .waiting;
        return switch (asked orelse return .waiting) {
            .queued, .existing => .admitted,
            else => .{ .refused = "queue-full" },
        };
    }

    /// The user sends the next input.
    fn submit(h: *Host) !void {
        const w = h.w;
        const number = h.d.typed + 1;
        if (number > h.d.inputs or w.nowMs() < h.d.type_at) return;
        const pause: u32 = if (w.overlaps > 0 and !w.calm) 20_000 else 4000;
        const other = h.d.typist != 0 and h.d.typist != h.p.number;
        if (other and w.nowMs() < h.d.type_at + 1000) return;
        h.d.typist = 0;
        h.d.type_at = w.nowMs() + if (w.chance(128)) 0 else w.below(pause);
        // The other process of the device sends the input after this one meanwhile.
        h.d.typed = number;
        const command = .{
            .type = "send",
            .request_id = try h.gpa.print("d{d}-{d}", .{ h.d.number, number }),
            .text = "hello",
            .attachments = try h.attach(number),
        };
        const bytes = try std.json.Stringify.valueAlloc(h.gpa, command, .{});
        if (try h.follower.keep(bytes)) return;
        totals.full += 1;
        // The user types it again, unless the other process went on.
        if (h.d.typed == number) h.d.typed = number - 1;
    }

    const Attached = struct { sha256: [64]u8, bytes: u32 };

    /// Keeps up to two files on the disk for the user's next input. A row names its place, so a
    /// row that lands out of its place shows.
    fn attach(h: *Host, number: u32) ![]const Attached {
        if (!h.w.files) return &.{};
        const list = try h.gpa.alloc(Attached, h.w.below(3));
        for (list, 0..) |*file, i| {
            var name: [32]u8 = @splat(0);
            name[0..3].* = .{ @intCast(h.d.number), @intCast(number), @intCast(i) };
            const count = 1 + (number + @as(u32, @intCast(i))) % 5;
            const whole = files.piece_chars / 4 * 3;
            file.* = .{
                .sha256 = std.fmt.bytesToHex(name, .lower),
                .bytes = whole * (count - 1) + 1,
            };
            const scope = try h.gpa.print("file/{s}/{s}", .{ session, file.sha256 });
            for (h.d.rows(scope).len..count) |at| {
                const row = try h.gpa.print("{s} {d}", .{ file.sha256, at });
                const disk = h.d.disk.store();
                disk.append(disk.ctx, scope, @intCast(at), &.{row}) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // The other process of the device keeps the same file.
                    else => {},
                };
            }
        }
        return list;
    }

    /// The user takes back one of the last inputs, from whichever process shows it.
    fn takeBack(h: *Host) !void {
        const w = h.w;
        if (w.regrets == 0 or h.d.typed == 0 or !w.chance(w.regrets)) return;
        const number = h.d.typed - w.below(@min(h.d.typed, w.pending));
        const request = try h.gpa.print("d{d}-{d}", .{ h.d.number, number });
        if (!try h.follower.withdraw(request)) totals.kept += 1;
    }

    /// Joins and leaves the server's stream of rows, which a partition ends.
    fn stream(h: *Host) !void {
        const w = h.w;
        const stands = h.p.streaming;
        if (stands and !w.calm and (w.nowMs() < h.p.cut_until or w.chance(8))) {
            h.p.streaming = false;
        } else if (!stands and w.chance(w.pushes / 8)) h.p.streaming = !h.p.cut();
        if (h.p.streaming != stands) {
            totals.streams += 1;
            for ([_]sdk.follow.Source{ .log, .inbox }) |source|
                h.follower.stand(source, h.p.streaming);
        }
        while (h.p.mail.items.len > 0) {
            const mail = h.p.mail.orderedRemove(0);
            try h.follower.deliver(mail.source, .{ .from = mail.from, .rows = mail.rows });
        }
    }

    fn step(h: *Host) !void {
        while (!h.w.calm and h.w.nowMs() < h.busy_until) h.w.sleep(20);
        try h.submit();
        try h.takeBack();
        try h.stream();
        const synced = h.follower.owner != null;
        try h.follower.step();
        // An input is queued for the brain, and the other process takes the device's lease.
        const queued = if (h.brain) |led| led.mailbox.letters.items.len > 0 else false;
        if (queued and h.w.overlaps > 0 and h.w.chance(64)) {
            h.busy_until = h.w.nowMs() + 2000 + h.w.below(4000);
            h.d.overtake_at = @min(h.d.overtake_at, h.w.nowMs());
        }
        if (!synced and h.follower.owner != null) {
            if (h.d.synced_by != 0 and h.d.synced_by != h.p.number) totals.takeovers += 1;
            h.d.synced_by = h.p.number;
            for (h.d.processes) |process| {
                const other = process orelse continue;
                const host = other.host orelse continue;
                if (other == h.p or other.done or other.killed) continue;
                if (host.follower.owner == null) continue;
                totals.overlaps += 1;
                h.w.note("p{d} syncs beside p{d}", .{ h.p.number, other.number });
                // The user types in the other process, which still believes that it syncs.
                h.d.type_at = h.w.nowMs() + h.w.below(200);
                h.d.typist = other.number;
                h.d.overtake_at = h.w.nowMs() + 1000 + h.w.below(2000);
            }
        }
    }
};

fn diskOf(ctx: ?*anyopaque) struct { *Process, Store } {
    const p: *Process = @ptrCast(@alignCast(ctx.?));
    p.w.wait(3);
    return .{ p, p.device.?.disk.store() };
}

fn diskAppend(
    ctx: ?*anyopaque,
    scope: []const u8,
    expected: u32,
    rows: []const []const u8,
) Store.Error!void {
    const p, const disk = diskOf(ctx);
    try disk.append(disk.ctx, scope, expected, rows);
    p.kept(scope, rows);
    // The clock that took the device's lease is right again before the process reads the session's
    // lease, which still stands.
    const d = p.device.?;
    const leases = std.mem.eql(u8, scope, "inbox/" ++ pending_scope);
    if (leases) d.leased_by = p.number;
    if (leases and d.ahead_ms > 0 and p.clock_ms == d.skew_ms + d.ahead_ms)
        setClock(p.w, p, d.skew_ms) catch return error.OutOfMemory;
}

fn diskFenced(
    ctx: ?*anyopaque,
    scope: []const u8,
    expected: u32,
    rows: []const []const u8,
    fence: Store.Fence,
) Store.Error!void {
    const p, const disk = diskOf(ctx);
    // The process sleeps past its lease between a decision and its append.
    p.w.stall();
    try disk.append_fenced.?(disk.ctx, scope, expected, rows, fence);
    p.kept(scope, rows);
}

fn diskRead(
    ctx: ?*anyopaque,
    scope: []const u8,
    from: u32,
    limit: u32,
    arena: std.mem.Allocator,
) Store.Error![]const []const u8 {
    _, const disk = diskOf(ctx);
    // The follower allows a store that returns fewer rows only at the end of a scope.
    return disk.read(disk.ctx, scope, from, limit, arena);
}

/// One process of a device, from its start to its close.
fn openDevice(p: *Process) void {
    const w = p.w;
    defer p.done = true;
    var h: Host = undefined;
    h.init(p) catch return w.fail("out of memory", .{});
    while (!p.closing) {
        h.step() catch |err| return w.fail("d{d}: {t}", .{ p.device.?.number, err });
        w.sleep(1 + w.below(100));
    }
    h.follower.deinit();
}

/// An input of a device's pending list, by its row's position plus one.
const Kept = struct { request: []const u8, state: enum { waiting, dropped, refused } = .waiting };

/// Every input in the device's pending list, by id.
fn inputs(arena: std.mem.Allocator, d: *Device) !std.AutoArrayHashMapUnmanaged(u64, Kept) {
    var kept: std.AutoArrayHashMapUnmanaged(u64, Kept) = .empty;
    for (d.rows(pending_scope), 1..) |bytes, id| {
        const row = parse(Input, arena, bytes).?;
        if (row.add) |command| try kept.put(arena, id, .{ .request = command.request_id });
        if (row.drop) |gone| kept.getPtr(gone).?.state = .dropped;
        if (row.refuse) |gone| kept.getPtr(gone).?.state = .refused;
    }
    return kept;
}

/// F4 and F5, when a device dropped an input.
fn checkDrop(w: *World, d: *Device, id: u64) void {
    var scratch: std.heap.ArenaAllocator = .init(w.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const kept = inputs(arena, d) catch return w.fail("out of memory", .{});
    const request = (kept.get(id) orelse
        return w.fail("d{d} drops {d}, which it never kept", .{ d.number, id })).request;
    const shown = for (d.rows(log_scope)) |bytes| {
        const row = parse(Event, arena, bytes) orelse continue;
        if (std.mem.eql(u8, row.request_id, request)) break true;
    } else false;
    if (!shown) return w.fail("F4: {s} is dropped, which the copy lacks", .{request});
    const held = for (w.rows(journal_scope)) |bytes| {
        const row = parse(Record, arena, bytes) orelse continue;
        if (std.mem.eql(u8, row.request, request)) break true;
    } else false;
    if (!held) w.fail("F5: {s} is dropped, which the journal lacks", .{request});
}

/// Whether everything the users sent is settled, every copy is current, and every turn ended.
/// Otherwise what is left, for the failure.
fn left(w: *World, arena: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    if (w.late.items.len > 0) return "a late append";
    const log = w.rows(log_scope);
    for (w.devices) |*d| {
        if (d.typed < d.inputs) return try arena.print("d{d}'s next input", .{d.number});
        for ((try inputs(arena, d)).values()) |kept|
            if (kept.state == .waiting) return kept.request;
        if (d.rows(log_scope).len < log.len) return try arena.print("d{d}'s copy", .{d.number});
    }
    var open: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (w.rows(journal_scope)) |bytes| {
        const row = parse(Record, arena, bytes).?;
        if (row.kind == .admit) try open.put(arena, row.request, {});
    }
    for (log) |bytes| {
        const row = parse(Event, arena, bytes).?;
        if (row.event == .result) _ = open.swapRemove(row.request_id);
    }
    return if (open.count() > 0) try arena.print("the turn of {s}", .{open.keys()[0]}) else null;
}

/// The ledger checks once the run drained, from the rows alone.
fn check(w: *World, arena: std.mem.Allocator) error{OutOfMemory}!void {
    const Turn = struct { by: []const u8, ended: bool = false };
    var turns: std.StringArrayHashMapUnmanaged(Turn) = .empty;
    for (w.rows(journal_scope)) |bytes| {
        const row = parse(Record, arena, bytes).?;
        if (row.kind == .end) {
            const turn = turns.getPtr(row.request) orelse
                return w.fail("F9: {s} ends with no turn", .{row.request});
            if (turn.ended) return w.fail("F2: {s} ends twice", .{row.request});
            turn.ended = true;
            totals.rescued += @intFromBool(!std.mem.eql(u8, turn.by, row.by));
            continue;
        }
        if (turns.contains(row.request)) return w.fail("F2: {s} is admitted twice", .{row.request});
        try turns.put(arena, row.request, .{ .by = row.by });
        totals.admitted += 1;
    }
    for (turns.keys(), turns.values()) |request, turn|
        if (!turn.ended) return w.fail("F9: {s} never ends", .{request});
    for (w.devices) |*d| try checkDevice(w, arena, d, &turns);
}

fn checkDevice(w: *World, arena: std.mem.Allocator, d: *Device, turns: anytype) !void {
    const log = w.rows(log_scope);
    const copy = d.rows(log_scope);
    if (copy.len > log.len) return w.fail("F6: d{d}'s copy is longer than the log", .{d.number});
    for (copy, log[0..copy.len], 0..) |mine, row, i| if (!std.mem.eql(u8, mine, row))
        return w.fail("F6: row {d} of d{d}'s copy is {s}, not {s}", .{ i, d.number, mine, row });
    const kept = try inputs(arena, d);
    var waiting: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    for (d.rows(pending_scope), 1..) |bytes, id| {
        const row = parse(Input, arena, bytes).?;
        if (row.add != null) try waiting.put(arena, id, {});
        if (row.drop orelse row.refuse) |gone| if (!waiting.orderedRemove(gone))
            return w.fail("F7: d{d} ends input {d} twice", .{ d.number, gone });
        // A later process reads the list from this row.
        if (row.empty and waiting.count() > 0) return w.fail(
            "F5: d{d} hides input {d} behind {s}",
            .{ d.number, waiting.keys()[0], bytes },
        );
        if (waiting.count() > w.pending) return w.fail(
            "F8: d{d} keeps {d} inputs past its limit of {d}",
            .{ d.number, waiting.count(), w.pending },
        );
    }
    var last: usize = 0;
    for (kept.values()) |input| {
        const place = turns.getIndex(input.request);
        if (input.state == .refused and place != null)
            return w.fail("F7: {s} was refused and runs", .{input.request});
        if (input.state == .dropped and place == null)
            return w.fail("F5: {s} was dropped and is lost", .{input.request});
        // The journal holds a device's requests in the order the device kept them.
        const at = place orelse continue;
        if (at < last) return w.fail("F3: {s} is admitted too early", .{input.request});
        last = at;
    }
    try checkMessages(w, arena, d);
}

/// Counts the messages sent again, and the refused ones whose input ran later.
fn checkMessages(w: *World, arena: std.mem.Allocator, d: *Device) !void {
    // A message sent again shows as a second row for one request.
    var sent: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (w.rows(inbox_scope)) |bytes| {
        const Row = struct { msg: ?struct { request_id: []const u8 } = null };
        const message = (parse(Row, arena, bytes) orelse continue).msg orelse continue;
        if (ownId(d, message.request_id) == null) continue;
        const again = (try sent.getOrPut(arena, message.request_id)).found_existing;
        totals.resent += @intFromBool(again);
    }
    for (w.rows(inbox_scope)) |bytes| {
        const Row = struct { answer: ?u64 = null, text: []const u8 = "" };
        const answer = parse(Row, arena, bytes) orelse continue;
        const seq = answer.answer orelse continue;
        if (!std.mem.eql(u8, answer.text, "queue-full")) continue;
        const message = parse(Message, arena, w.rows(inbox_scope)[seq - 1]) orelse continue;
        if (ownId(d, message.msg.request_id) == null) continue;
        const ran = for (w.rows(journal_scope)) |record| {
            const row = parse(Record, arena, record).?;
            if (std.mem.eql(u8, row.request, message.msg.request_id)) break true;
        } else false;
        totals.old_refusals += @intFromBool(ran);
    }
}

/// Starts a process of `d`, or the server's brain when null.
fn start(w: *World, d: ?*Device, tab: u32) !*Process {
    const p = try w.gpa.create(Process);
    errdefer w.gpa.destroy(p);
    p.* = .{
        .w = w,
        .number = @intCast(w.processes.items.len + 1),
        .device = d,
        .heap = .init(w.gpa),
    };
    try w.processes.append(w.gpa, p);
    if (d) |owner| try setClock(w, p, owner.skew_ms);
    if (d) |owner| w.note("d{d} opens as p{d}", .{ owner.number, p.number });
    if (d) |owner| owner.processes[tab] = p else w.server = p;
    p.future = if (d != null)
        try w.sim.spawnProcess(p.number, openDevice, .{p})
    else
        try w.sim.spawnProcess(p.number, serve, .{p});
    return p;
}

/// Sets how far a process's wall clock is from the server's.
fn setClock(w: *World, p: *Process, skew_ms: i64) !void {
    try w.sim.stepClock(p.number, @as(i96, skew_ms - p.clock_ms) * std.time.ns_per_ms);
    p.clock_ms = skew_ms;
}

/// Ends the bookkeeping of a process that closed or crashed.
fn reap(w: *World) void {
    if (w.server) |p| if (p.done or p.killed) {
        w.server = null;
    };
    for (w.devices) |*d| for (&d.processes, &d.open_at) |*process, *open_at| {
        const p = process.* orelse continue;
        if (!p.done and !p.killed) continue;
        process.* = null;
        open_at.* = w.nowMs() + if (w.calm) 0 else w.below(6000);
    };
}

/// One seeded fault: a crash, a close, or a clock step.
fn strike(w: *World) !void {
    const target: ?*Process = if (w.below(3) == 0)
        w.server
    else
        w.devices[w.below(@intCast(w.devices.len))].processes[w.below(2)];
    const p = target orelse return;
    if (p.done) return;
    if (w.wild_clocks and p.device != null and w.chance(80)) {
        const back = -@as(i64, w.below(3_600_000));
        const step: i64 = if (w.chance(128)) w.below(2 * w.lease_ms) else back;
        w.note("p{d}'s wall clock is off by {d} ms", .{ p.number, step });
        totals.steps += 1;
        return setClock(w, p, step);
    }
    if (p.device != null and w.chance(48)) {
        w.note("p{d} closes", .{p.number});
        p.closing = true;
        return;
    }
    if (w.crashes_left == 0) return;
    w.crashes_left -= 1;
    totals.crashes += 1;
    w.note("p{d} crashes", .{p.number});
    p.kill();
}

/// The clock of a device's idle process passes the term of the one that syncs, so it takes the
/// device's lease while the other still runs.
fn overtake(w: *World, d: *Device) !void {
    if (d.ahead_ms > 10 * w.device_lease_ms or w.nowMs() < d.overtake_at) return;
    const idle = for (d.processes) |process| {
        const p = process orelse return;
        const host = p.host orelse return;
        if (p.done or p.killed) return;
        if (host.follower.owner == null) break p;
    } else return;
    // Its lease row landed, and it takes the lease next. Its clock is right again for the session's.
    if (d.leased_by == idle.number) return;
    // It has not taken the lease since the last step.
    if (idle.clock_ms == d.skew_ms + d.ahead_ms and d.ahead_ms > 0) return;
    // Each lease row's deadline follows the clock of the process that wrote it.
    d.ahead_ms += w.device_lease_ms + w.below(w.device_lease_ms / 4);
    w.note("p{d}'s wall clock passes the device's lease", .{idle.number});
    return setClock(w, idle, d.skew_ms + d.ahead_ms);
}

/// The faults stop: clocks are right again and every device opens.
fn settleDown(w: *World) !void {
    w.calm = true;
    w.note("the faults stop", .{});
    for (w.devices) |*d| {
        d.open_at = @splat(0);
        for (d.processes) |process| if (process) |p| try setClock(w, p, d.skew_ms);
    }
}

/// The world's own task: time, faults, and the server's side of a wake. Returns once all is
/// drained or something failed.
fn drive(w: *World, calm_at: i64) !void {
    var look_at: i64 = 0;
    while (w.failure == null) {
        w.sleep(1 + w.below(40));
        reap(w);
        w.landLate();
        if (w.wake_at) |at| if (w.nowMs() >= at) {
            w.wake_at = null;
            _ = try start(w, null, 0);
        };
        for (w.devices) |*d| for (0..d.tabs) |tab|
            if (d.processes[tab] == null and w.nowMs() >= d.open_at[tab]) {
                _ = try start(w, d, @intCast(tab));
            };
        if (!w.calm) {
            if (w.nowMs() >= calm_at) try settleDown(w) else if (w.chance(6)) try strike(w);
            if (w.chance(w.overlaps)) try overtake(w, &w.devices[w.below(@intCast(w.devices.len))]);
            continue;
        }
        if (w.nowMs() < look_at) continue;
        look_at = w.nowMs() + 250;
        var scratch: std.heap.ArenaAllocator = .init(w.gpa);
        defer scratch.deinit();
        const rest = try left(w, scratch.allocator()) orelse return;
        if (w.nowMs() > calm_at + drain_ms) w.fail("F1, F9: {s} is left after {d} s", .{
            rest,
            drain_ms / 1000,
        });
    }
}

fn runSeed(gpa: std.mem.Allocator, seed: u64, trace: bool) !?[]const u8 {
    var sim: Sim = undefined;
    sim.init(gpa, seed);
    defer sim.deinit();
    var w: World = .{
        .gpa = gpa,
        .sim = &sim,
        .rng = .init(seed ^ 0x9e3779b97f4a7c15),
        .arena = .init(gpa),
        .remote = .init(gpa),
        .epoch_ms = Io.Clock.real.now(sim.io()).toMilliseconds(),
        .faults = undefined,
        .refusals = undefined,
        .stalls = undefined,
        .wild_clocks = undefined,
        .crashes_left = undefined,
        .overlaps = undefined,
        .lag = undefined,
        .pushes = undefined,
        .poll_ms = undefined,
        .commands = undefined,
        .denials = undefined,
        .regrets = 0,
        .lease_ms = undefined,
        .device_lease_ms = undefined,
        .limit = undefined,
        .pending = undefined,
        .latency_ms = undefined,
        .trace = trace,
    };
    var disks: [max_devices]Device = undefined;
    script(&w, &disks);
    // The other seeds draw nothing more, so those that catch a rare planted bug still do.
    if (seed % 4 == 1) w.regrets = 1 + w.below(24);
    if (seed % 4 == 2) w.files = true;
    if (seed % 8 == 2) w.regrets = 1 + w.below(24);
    if (seed % 8 == 3) delay(&w);
    defer {
        for (w.processes.items) |p| {
            p.heap.deinit();
            gpa.destroy(p);
        }
        w.processes.deinit(gpa);
        for (w.devices) |*d| d.disk.deinit();
        w.remote.deinit();
        w.arena.deinit();
    }
    // Some runs have no faults at all.
    const calm_at: i64 = if (w.chance(16)) 0 else 5000 + w.below(35_000);
    try drive(&w, calm_at);
    for (w.processes.items) |p| if (!p.killed) {
        if (Sim.finished(p.future.?)) p.future.?.await(sim.io()) else p.kill();
    };
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    if (w.failure == null) try check(&w, scratch.allocator());
    totals.rows += w.rows(inbox_scope).len + w.rows(journal_scope).len + w.rows(log_scope).len;
    return if (w.failure) |f| try gpa.dupe(u8, f) else null;
}

/// Draws the run: its devices, what their users do, and how bad the faults are.
fn script(w: *World, disks: *[max_devices]Device) void {
    w.sim.preempt = @intCast(w.below(161));
    w.faults = if (w.chance(64)) 0 else 2 + w.below(24);
    w.refusals = if (w.chance(128)) 0 else w.below(80);
    w.stalls = if (w.chance(128)) 0 else 1 + w.below(4);
    w.wild_clocks = w.chance(80);
    w.crashes_left = w.below(10);
    w.lag = if (w.chance(128)) 0 else 200 + w.below(56);
    w.poll_ms = 50 + w.below(3000);
    w.commands = w.chance(160);
    w.denials = if (w.chance(128)) 0 else w.below(80);
    w.pushes = if (w.chance(128)) 192 else w.below(8);
    w.lease_ms = 1500 + w.below(4000);
    w.limit = 1 + w.below(3);
    w.pending = 1 + w.below(4);
    w.latency_ms = w.below(60);
    // One device whose two processes both believe they sync, while the server refuses a lot.
    const crowded = w.chance(96);
    w.overlaps = if (crowded) 64 else 0;
    if (crowded) w.refusals = 128;
    if (crowded) w.denials = 128;
    if (crowded) w.pending = 4;
    if (crowded) w.commands = true;
    if (crowded) w.crashes_left = 1;
    if (crowded) w.poll_ms = 50 + w.below(500);
    // Its brain outlives its slow calls.
    if (crowded) w.lease_ms = 9000 + w.below(3000);
    // The older process acts on its lease until it renews it, after a third of the term.
    w.device_lease_ms = if (crowded) 9000 + w.below(3000) else w.lease_ms;
    const count = if (crowded) 1 else 1 + w.below(max_devices);
    const skew = w.lease_ms / 8;
    for (disks[0..count], 1..) |*d, number| d.* = .{
        .number = @intCast(number),
        .brain = w.chance(if (crowded) 160 else 100),
        .disk = .init(w.gpa),
        .inputs = if (crowded) 8 + w.below(8) else 1 + w.below(6),
        .skew_ms = @as(i64, w.below(2 * skew + 1)) - skew,
        .open_at = .{ w.below(3000), w.below(9000) },
        .tabs = if (crowded) 2 else 1 + w.below(5) / 3,
    };
    w.devices = disks[0..count];
    w.note("{d} devices, lease {d} ms, inbox {d}, pending {d}, latency {d} ms, faults {d}", .{
        count, w.lease_ms, w.limit, w.pending, w.latency_ms, w.faults,
    });
}

/// A device sends an input, becomes the brain, and admits the input itself before its message
/// lands. Its brain stops often and its copy lags, so the input still waits in the list when the
/// message arrives, and the next input may be on its way.
fn delay(w: *World) void {
    w.delays = true;
    w.commands = true;
    w.faults = 24;
    w.lag = 120;
    w.pushes = 0;
    w.poll_ms = 1000 + w.below(2000);
    w.lease_ms = 1500 + w.below(1500);
    w.device_lease_ms = w.lease_ms;
    w.refusals = 0;
    w.denials = 0;
    w.overlaps = 0;
    w.crashes_left = 0;
    w.pending = 4;
    for (w.devices) |*d| {
        d.brain = true;
        d.inputs = 24;
        d.tabs = 1;
        d.skew_ms = @rem(d.skew_ms, w.lease_ms / 8);
    }
}

/// How often the seeds of a run reached each path, so a change that stops reaching one fails.
var totals: struct {
    /// Rows of the three remote logs.
    rows: u64 = 0,
    /// Requests admitted, and admitted by a device that was the brain itself.
    admitted: u64 = 0,
    direct: u64 = 0,
    refused: u64 = 0,
    /// Inputs a full pending list turned away.
    full: u64 = 0,
    /// Inputs that the server refused, and times another process of a device began to sync.
    denied: u64 = 0,
    /// Inputs that the user took back, and those that an attempt kept.
    withdrawn: u64 = 0,
    kept: u64 = 0,
    takeovers: u64 = 0,
    /// Messages sent again, and answered with a request the journal held.
    resent: u64 = 0,
    existing: u64 = 0,
    /// Requests that only the log named when a brain started.
    early: u64 = 0,
    /// Refusals of a message that a later one replaced.
    old_refusals: u64 = 0,
    /// The brain moved to another device or the server, and turns another brain ended.
    moves: u64 = 0,
    rescued: u64 = 0,
    wakes: u64 = 0,
    /// Streams that began or ended.
    streams: u64 = 0,
    /// Appends that landed without a reply, and long after it.
    unanswered: u64 = 0,
    late: u64 = 0,
    crashes: u64 = 0,
    stalls: u64 = 0,
    steps: u64 = 0,
    /// Rows of files that the server took, and files it held when an input that names them left.
    pieces: u64 = 0,
    files: u64 = 0,
    /// Times a process took its device's lease while the other one still believed it held it.
    overlaps: u64 = 0,
} = .{};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const seeds = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 500;
    const flag = if (args.len > 3) args[3] else "";
    const survey = std.mem.eql(u8, flag, "--survey");
    var failures: u64 = 0;
    for (first..first + seeds) |seed| {
        var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
        const failure = try runSeed(safe.allocator(), seed, std.mem.eql(u8, flag, "--trace"));
        if (failure) |f| {
            failures += 1;
            std.debug.print("follow sim: seed {d} failed: {s}\n", .{ seed, f });
            std.debug.print("  replay: zig build sim -Dsim=follow -Dseed={d}\n", .{seed});
            if (!survey) std.process.exit(1);
            safe.allocator().free(f);
        }
        if (safe.deinit() != 0) {
            failures += 1;
            std.debug.print("follow sim: seed {d} leaked memory\n", .{seed});
            if (!survey) std.process.exit(1);
        }
    }
    std.debug.print("follow sim: {d} seeds from {d}, {d} failures (", .{ seeds, first, failures });
    inline for (comptime std.meta.fieldNames(@TypeOf(totals)), 0..) |name, i| {
        const reached = @field(totals, name);
        std.debug.print("{s}{d} {s}", .{ if (i == 0) "" else ", ", reached, name });
        if (seeds >= 400 and reached == 0) failures += 1;
    }
    std.debug.print(")\n", .{});
    if (failures != 0) std.process.exit(1);
}
