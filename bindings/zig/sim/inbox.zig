//! Deterministic simulation of the native host's session inbox (`bindings/zig/host/inbox.zig`,
//! `specs/008-inbox`) with several `zeptos` processes on one session, one seed per run.
//!
//! Each process runs what `zeptos send` and `zeptos exec -r` run (`awaitLease` and the release loop in
//! `bindings/zig/cli/main.zig`): it tries the lease, and as owner it runs its own request and serves
//! the inbox until it may release. Without the lease it queues its message, then polls for the
//! answer and tries the lease between polls, and serves itself after a withdrawal or a loss. A
//! sender whose claimer is gone while another owner runs queues its message again. In a quarter
//! of the seeds one process keeps the lease until every other process ended.
//! Every process runs on the real inbox code over real files, as tasks of the sim's `std.Io`
//! (`bindings/zig/sim/io.zig`), so every file call is a point where another process may run first, and
//! `flock` waits are virtual. A seeded crash kills a process at any file call, which closes its
//! files and so releases its locks, as process exit does. Each owner restores a fresh engine
//! from the shared journal. A kill can cut either side of its atomic append. In a third of
//! the seeds file calls fail too (`file_faults`): a read with `InputOutput`, a write or rename with
//! `NoSpaceLeft`. A process whose `zeptos send` path fails gives up as `zeptos` does, and an owner keeps
//! serving, as the drive loop does.
//!
//! Checks:
//! - **One owner (X1).** At most one live process holds the lease.
//! - **At most once (X2, X6).** No request is admitted by two engines.
//! - **In order (X3).** An owner admits the messages it claims in the order they were queued.
//! - **Recovery (J16).** After faults stop, a fresh owner completes each acknowledged request.
//! - **Every message ends (X5).** Every process that was not killed ends within 120 s of
//!   virtual time, with the answer `queued`, or `existing` for a message queued again, after
//!   serving its message itself, or `inbox-full`.
//!   A message is read as lost only in a run with a crash or a file fault, and answered
//!   `unreadable` only with a file fault.
//! - **Bounded (X7).** The inbox never holds more than the limit's unclaimed messages.
//! - **Free at the end.** Once every process ends, the lease is free, and every allocation
//!   was freed. A failed claim, read, or answer gives its slot back, so no fault keeps an owner
//!   from releasing (X4).
//! - **Nothing left behind.** In a run without a crash or a fault, no claim, withdrawn message,
//!   or answer file remains once every process ended.
//!
//! The files live under `/tmp/zeptos-sim-inbox-*`. Usage: inbox_sim [first_seed] [count]
//! [--trace | --survey], as `bindings/zig/sim/tree.zig`.
const std = @import("std");
const engine = @import("engine");
const host = @import("host");
const Inbox = host.inbox.Inbox;
const Queue = host.drive.Queue;
const sim_io = @import("io.zig");
const Sim = sim_io.Sim;

/// The run's directory, from `scratch`.
var root: []const u8 = undefined;

const Io = std.Io;

const max_procs = 6;
/// The inbox's limit on unclaimed messages, low enough that runs reach it.
const limit = 3;
const deadline_ms = 120_000;

const Outcome = enum { none, owned, answered, withdrew, lost, full, gave_up };

const Proc = struct {
    id: u32,
    request: []const u8,
    command: []const u8,
    engine: *engine.Engine,
    brain: Brain,
    writer: Queue.Writer = undefined,
    prior: u32 = 0,
    committed: u32 = 0,
    start_ms: u32,
    future: ?Io.Future(void) = null,
    /// What the process allocates, which a crash leaves behind and the run frees.
    heap: std.heap.ArenaAllocator,
    inbox: ?Inbox = null,
    /// The seqs under which this process queued its message, in order. Each crash or fault adds
    /// at most a few, and a run that adds more fails.
    seqs: [16]u64 = undefined,
    sent: u8 = 0,
    /// Once the owner, this process keeps the lease until every other process ended.
    stays: bool = false,
    outcome: Outcome = .none,
    answer: [32]u8 = undefined,
    answer_len: u8 = 0,
    done: bool = false,
    killed: bool = false,

    fn commit(ctx: *anyopaque, e: *engine.Engine) engine.Error!void {
        const p: *Proc = @ptrCast(@alignCast(ctx));
        const io = p.inbox.?.io;
        sleepMs(io, 1);
        try Queue.Writer.flush(&p.writer, e);
        p.committed = heldCount(e);
        sleepMs(io, 1);
    }

    /// The seq of the message this process queued last, or 0.
    fn seq(p: *const Proc) u64 {
        return if (p.sent == 0) 0 else p.seqs[p.sent - 1];
    }

    fn admitted(p: *const Proc, id: []const u8) bool {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        for (held(&arena, p.engine)[p.prior..p.committed]) |request| {
            if (std.mem.eql(u8, request.id, id)) return true;
        }
        return false;
    }
};

/// The requests that `e` holds, in the order they came. They stay in `arena`.
fn held(arena: *std.heap.ArenaAllocator, e: *engine.Engine) []const engine.Request {
    const all, _ = e.requests(arena.allocator()) catch @panic("out of memory");
    return all;
}

fn heldCount(e: *engine.Engine) u32 {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    return @intCast(held(&arena, e).len);
}

const World = struct {
    gpa: std.mem.Allocator,
    sim: *Sim,
    dir: Io.Dir,
    rng: std.Random.DefaultPrng,
    procs: []Proc,
    records: std.ArrayList([]u8) = .empty,
    crashes: u32 = 0,
    /// File calls fail in this run.
    faults: bool = false,
    failure: ?[]const u8 = null,
    failure_buf: [512]u8 = undefined,
    trace: bool,

    fn fail(w: *World, comptime fmt: []const u8, args: anytype) void {
        if (w.failure != null) return;
        w.failure = std.fmt.bufPrint(&w.failure_buf, fmt, args) catch "a failure too long to print";
        std.debug.assert(w.failure.?.len > 0);
    }

    fn note(w: *World, comptime fmt: []const u8, args: anytype) void {
        if (w.trace) std.debug.print(
            "{d:>7} ms  " ++ fmt ++ "\n",
            .{@divTrunc(w.sim.elapsed().nanoseconds, std.time.ns_per_ms)} ++ args,
        );
    }

    /// X1: at most one live process holds the lease.
    fn checkOwner(w: *World) void {
        var holders: u32 = 0;
        for (w.procs) |p| if (!p.killed and p.inbox != null and p.inbox.?.held) {
            holders += 1;
        };
        std.debug.assert(holders <= w.procs.len);
        if (holders > 1) w.fail("X1: {d} processes hold the lease", .{holders});
    }
};

fn sleepMs(io: Io, ms: u64) void {
    std.debug.assert(ms <= deadline_ms);
    io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

/// One `zeptos` process on the session.
fn run(w: *World, p: *Proc) void {
    const io = w.sim.io();
    std.debug.assert(p.outcome == .none);
    std.debug.assert(p.inbox == null);
    sleepMs(io, p.start_ms);
    // The process that stays comes right after a crash, so it can take the lease before a sender.
    if (p.stays) while (w.crashes == 0 and !alone(w, p)) sleepMs(io, 1);
    w.note("p{d} starts", .{p.id});
    p.inbox = Inbox.open(
        p.heap.allocator(),
        io,
        w.dir,
        "s",
    ) catch return w.fail("p{d} cannot open the inbox", .{p.id});
    const ib = &p.inbox.?;
    ib.state.limit = limit;
    const plan = ib.tryLease() catch return giveUp(w, p, "try the lease");
    w.checkOwner();
    if (plan == .own) return own(w, p, .owned);
    var queued = false;
    while (true) {
        if (!queued) queue(w, p) orelse return;
        queued = true;
        if (ib.poll() catch return giveUp(w, p, "poll")) |answer| {
            const n = @min(answer.len, p.answer.len);
            @memcpy(p.answer[0..n], answer[0..n]);
            p.answer_len = n;
            p.outcome = .answered;
            w.note("p{d} reads {s}", .{ p.id, answer });
            return finish(w, p);
        }
        // The owner can publish and release between a sender's poll and its lease attempt.
        if (w.rng.random().boolean()) sleepMs(io, 1 + w.rng.random().uintLessThan(u32, 100));
        const again = ib.tryLease() catch return giveUp(w, p, "try the lease");
        w.checkOwner();
        switch (again) {
            .withdraw => return own(w, p, .withdrew),
            .lost => return own(w, p, .lost),
            else => if (ib.stranded()) {
                w.note("p{d} finds {d} lost under another owner", .{ p.id, p.seq() });
                if (w.crashes == 0 and !w.faults) return w.fail(
                    "X5: p{d} read its message as lost in a run without a crash",
                    .{p.id},
                );
                queued = false;
            },
        }
        sleepMs(io, 10);
    }
}

/// Queues the process's message. Null once the process ended instead.
fn queue(w: *World, p: *Proc) ?void {
    const ib = &p.inbox.?;
    const plan = ib.queue(p.command) catch {
        giveUp(w, p, "queue");
        return null;
    };
    if (plan != .enqueue) {
        w.note("p{d} finds the inbox full", .{p.id});
        p.outcome = .full;
        finish(w, p);
        return null;
    }
    record(w, p);
    // A queued message's seq counts from 1.
    std.debug.assert(p.seq() > 0);
    w.note("p{d} queues {d}", .{ p.id, p.seq() });
}

/// Records the seq of the message the process queued last, unless `seqs` ends with it.
fn record(w: *World, p: *Proc) void {
    const mine = p.inbox.?.mine;
    std.debug.assert(p.sent <= p.seqs.len);
    if (mine == p.seq()) return;
    if (p.sent == p.seqs.len)
        return w.fail("X5: p{d} queued its message {d} times", .{ p.id, p.sent });
    p.seqs[p.sent] = mine;
    p.sent += 1;
    std.debug.assert(p.seq() == mine);
}

/// The process that a crash takes: the owner in a run with a process that stays, else `drawn`.
fn victim(w: *World, drawn: *Proc) *Proc {
    for (w.procs) |stayer| if (stayer.stays and !stayer.done)
        for (w.procs) |*p| if (p.inbox != null and p.inbox.?.held and !p.stays) return p;
    return drawn;
}

/// Whether every process but `p` ended.
fn alone(w: *const World, p: *const Proc) bool {
    for (w.procs) |*q| if (q != p and !q.done and !q.killed) return false;
    return true;
}

/// The owner's part: its own request, then the inbox, until the lease may go (X4).
fn own(w: *World, p: *Proc, outcome: Outcome) void {
    const io = w.sim.io();
    const ib = &p.inbox.?;
    std.debug.assert(p.outcome == .none);
    std.debug.assert(outcome != .none);
    p.outcome = outcome;
    w.note("p{d} owns ({s})", .{ p.id, @tagName(outcome) });
    restore(p.engine, w.records.items) catch |err|
        return w.fail("p{d} cannot resume: {t}", .{ p.id, err });
    p.prior = heldCount(p.engine);
    p.committed = p.prior;
    var journal = host.journal.Journal.memory(w.gpa, io, &w.records);
    p.writer = .{ .queue = &p.brain.queue, .journal = &journal };
    ib.commit = .{ .ctx = p, .flush = Proc.commit };
    const known = p.engine.knows(p.request);
    ib.ownServed(known);
    if (!known) p.engine.command(
        p.command,
    ) catch |err| return w.fail("p{d}'s own request is refused: {s}", .{ p.id, @errorName(err) });
    Proc.commit(p, p.engine) catch |err| return w.fail("commit failed: {t}", .{err});
    const rounds = w.rng.random().uintLessThan(u32, 5);
    for (0..rounds) |_| {
        serve(w, p) orelse return;
        w.checkOwner();
        sleepMs(io, 1 + w.rng.random().uintLessThan(u32, 20));
    }
    while (p.stays and !alone(w, p)) {
        serve(w, p) orelse return;
        w.checkOwner();
        sleepMs(io, 100);
    }
    // As `zeptos exec` does, a release that fails ends the process, whose exit frees the lease.
    while (!(ib.release() catch true)) {
        serve(w, p) orelse return;
        sleepMs(io, 1);
    }
    w.note("p{d} releases", .{p.id});
    finish(w, p);
}

/// Serves the inbox as the drive loop does: a file call that fails leaves the messages for the
/// next round. Null after a failure the run does not allow.
fn serve(w: *World, p: *Proc) ?void {
    _ = p.inbox.?.serve(p.engine, false) catch |err| switch (err) {
        error.Unavailable => if (!w.faults) return w.fail("p{d} cannot serve", .{p.id}),
        error.OutOfMemory => return w.fail("p{d} ran out of memory", .{p.id}),
    };
}

/// A file call of `zeptos send`'s path failed, so the process prints why and exits, as `zeptos` does.
fn giveUp(w: *World, p: *Proc, what: []const u8) void {
    if (!w.faults) return w.fail("p{d} cannot {s}", .{ p.id, what });
    w.note("p{d} cannot {s} and gives up", .{ p.id, what });
    p.outcome = .gave_up;
    finish(w, p);
}

fn finish(w: *World, p: *Proc) void {
    std.debug.assert(!p.done);
    std.debug.assert(p.outcome != .none);
    p.inbox.?.close();
    p.inbox = null;
    p.done = true;
    _ = w;
}

/// X7: unclaimed messages in the inbox.
fn unclaimed(w: *World) u32 {
    const io = w.sim.io();
    var dir = w.dir.openDir(io, "s.inbox", .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var count: u32 = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".msg")) count += 1;
    }
    return count;
}

fn runSeed(gpa: std.mem.Allocator, real_io: Io, seed: u64, trace: bool) !?[]const u8 {
    const path = root;
    Io.Dir.cwd().deleteTree(real_io, path) catch {};
    try Io.Dir.cwd().createDirPath(real_io, path);
    var dir = try Io.Dir.cwd().openDir(real_io, path, .{});
    defer dir.close(real_io);

    var sim: Sim = undefined;
    sim.init(gpa, seed);
    defer sim.deinit();
    var rng: std.Random.DefaultPrng = .init(seed ^ 0x9e3779b97f4a7c15);
    const random = rng.random();
    sim.preempt = random.uintAtMost(u8, 160);
    sim.stall_ms = random.uintAtMost(u32, 20);
    // Faults draw from their own generator, so a seed without them runs as it did before them.
    var fault_rng: std.Random.DefaultPrng = .init(seed ^ 0x5eed_fa17);
    const faults = fault_rng.random().uintLessThan(u8, 3) == 0;
    if (faults) sim.file_faults = 1 + fault_rng.random().uintLessThan(u8, 12);

    var procs_buf: [max_procs]Proc = undefined;
    const count = 2 + random.uintLessThan(u32, max_procs - 1);
    std.debug.assert(count >= 2);
    std.debug.assert(count <= max_procs);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (procs_buf[0..count], 0..) |*p, i| {
        const request = try arena.allocator().print("r{d}", .{i + 1});
        p.* = .{
            .id = @intCast(i + 1),
            .request = request,
            .command = try arena.allocator().print(
                "{{\"type\":\"send\",\"request_id\":\"{s}\",\"text\":\"hi\"}}",
                .{request},
            ),
            .brain = .{ .queue = .{ .gpa = gpa } },
            .engine = try engine.Engine.open(gpa, .{}, p.brain.sink()),
            .start_ms = random.uintLessThan(u32, 60),
            .heap = .init(gpa),
        };
    }
    const procs = procs_buf[0..count];
    if (fault_rng.random().uintLessThan(u8, 4) == 0)
        procs[fault_rng.random().uintLessThan(u32, count)].stays = true;
    defer for (procs) |*p| {
        p.brain.queue.deinit();
        p.engine.close();
        p.heap.deinit();
    };

    var w: World = .{
        .gpa = gpa,
        .sim = &sim,
        .dir = dir,
        .rng = .init(seed +% 1),
        .procs = procs,
        .faults = faults,
        .trace = trace,
    };
    defer {
        for (w.records.items) |entry| gpa.free(entry);
        w.records.deinit(gpa);
    }
    const io = sim.io();
    for (procs) |*p| p.future = try sim.spawnProcess(p.id, run, .{ &w, p });

    // The world's own task: crashes, the X7 check, and the deadline.
    const max_crashes = random.uintAtMost(u32, 2);
    while (true) {
        sleepMs(io, 1 + random.uintLessThan(u32, 8));
        if (unclaimed(&w) > limit) w.fail(
            "X7: the inbox holds {d} unclaimed messages past its limit of {d}",
            .{ unclaimed(&w), limit },
        );
        var live: u32 = 0;
        for (procs) |p| if (!p.done and !p.killed) {
            live += 1;
        };
        if (live == 0 or w.failure != null) break;
        if (sim.elapsed().nanoseconds > deadline_ms * std.time.ns_per_ms) {
            for (procs) |p| if (!p.done and !p.killed) w.fail(
                "X5: p{d} has not ended after {d} s ({s})",
                .{ p.id, deadline_ms / 1000, @tagName(p.outcome) },
            );
            break;
        }
        if (w.crashes < max_crashes and random.uintLessThan(u32, 12) == 0) {
            const p = victim(&w, &procs[random.uintLessThan(u64, procs.len)]);
            if (!p.done and !p.killed) {
                sim.killProcess(p.id);
                p.killed = true;
                // `Inbox.queue` unlocks after it publishes the message, so a crash there leaves
                // a message that an owner can claim and `queue` here never recorded.
                if (p.inbox != null) record(&w, p);
                w.crashes += 1;
                w.note("p{d} crashes ({s})", .{ p.id, @tagName(p.outcome) });
            }
        }
    }
    for (procs) |*p| if (!p.killed) {
        if (Sim.finished(p.future.?)) p.future.?.await(io) else sim.killProcess(p.id);
    };

    if (w.failure == null) check(&w);
    if (w.failure == null and !w.faults) leftovers(&w);
    if (w.failure == null) try heal(&w, real_io);
    if (w.failure == null) {
        // The lease is free once every process ended.
        // No owner file means every process crashed before it opened the inbox.
        if (dir.openFile(real_io, "s.owner", .{})) |owner| {
            defer owner.close(real_io);
            if (!try owner.tryLock(real_io, .exclusive)) w.fail(
                "the lease is still held after every process ended",
                .{},
            );
        } else |err| if (err != error.FileNotFound) return err;
    }
    if (w.failure) |f| return try gpa.dupe(u8, f);
    return null;
}

const Brain = struct {
    queue: Queue,
    ends: [max_procs]u32 = @splat(0),

    fn sink(b: *Brain) engine.Sink {
        return .{ .ctx = b, .op = op, .emit = emit };
    }

    fn op(ctx: ?*anyopaque, header: *const engine.OpHeader, data: []const u8) void {
        const b: *Brain = @ptrCast(@alignCast(ctx.?));
        b.queue.push(header, data) catch @panic("out of memory in the sim");
    }

    fn emit(ctx: ?*anyopaque, bytes: []const u8) void {
        if (std.mem.indexOf(u8, bytes, "\"type\":\"run.completed\"") == null) return;
        const b: *Brain = @ptrCast(@alignCast(ctx.?));
        const prefix = "\"request_id\":\"r";
        const at = std.mem.indexOf(u8, bytes, prefix).? + prefix.len;
        b.ends[bytes[at] - '1'] += 1;
    }
};

fn restore(e: *engine.Engine, records: []const []u8) !void {
    try e.command("{\"type\":\"settings\",\"session_id\":\"s\",\"journal\":true}");
    if (records.len == 0) return;
    var cmd: Io.Writer.Allocating = .init(e.gpa);
    defer cmd.deinit();
    try host.journal.writeResume(&cmd.writer, records);
    try e.command(cmd.written());
}

/// Stop cuts and file faults. Only the journal and the senders' answers survive.
fn heal(w: *World, io: Io) !void {
    // A torn counter can strand even the first sender after all faults stop.
    var counter: [24]u8 = undefined;
    const seq = if (w.dir.readFile(io, "s.inbox/next", &counter)) |bytes|
        std.fmt.parseInt(u64, bytes, 10) catch return w.fail("X5: unreadable next", .{})
    else |err| switch (err) {
        error.FileNotFound => 1,
        else => return err,
    };
    for (w.procs) |p| if (seq <= p.seq())
        return w.fail("X5: next would reuse seq {d}", .{seq});

    var b: Brain = .{ .queue = .{ .gpa = w.gpa } };
    const e = try engine.Engine.open(w.gpa, .{}, b.sink());
    defer e.close();
    defer b.queue.deinit();
    try restore(e, w.records.items);
    var journal = host.journal.Journal.memory(w.gpa, io, &w.records);
    var writer: Queue.Writer = .{ .queue = &b.queue, .journal = &journal };
    // Each turn takes one fetch, one complete stream, a hold, and its journal writes.
    for (0..max_procs * 12) |_| {
        try Queue.Writer.flush(&writer, e);
        if (b.queue.head == b.queue.items.items.len) {
            if (e.phase == .idle) break;
            continue;
        }
        const next = b.queue.items.items[b.queue.head];
        if (next.header.kind == .store) continue;
        b.queue.head += 1;
        defer next.free(w.gpa);
        const id = next.header.id;
        switch (next.header.kind) {
            .fetch => try e.complete(id, 200, ""),
            .read => try e.complete(id, 0, reply),
            .hold => try e.complete(id, 0, ""),
            .close => {},
            else => return w.fail("unexpected operation {t}", .{next.header.kind}),
        }
    } else return w.fail("J16: recovery did not drain", .{});
    for (w.procs, b.ends[0..w.procs.len]) |p, ends| {
        const word = p.answer[0..p.answer_len];
        const ack = std.mem.eql(u8, word, "queued") or std.mem.eql(u8, word, "existing");
        if (ends > 1 or ((ack or e.knows(p.request)) and ends != 1))
            return w.fail("J16: {s} completed {d} times after recovery", .{ p.request, ends });
    }
}

/// One successful Anthropic reply, without tool calls.
const reply =
    \\event: message_start
    \\data: {"type":"message_start","message":{"id":"msg","usage":{"input_tokens":1}}}
    \\
    \\event: content_block_start
    \\data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":"ok"}}
    \\
    \\event: content_block_stop
    \\data: {"type":"content_block_stop","index":0}
    \\
    \\event: message_delta
    \\data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}
    \\
    \\event: message_stop
    \\data: {"type":"message_stop"}
    \\
    \\
;

/// Fails when a claim, a withdrawn message, or an answer file of a sender that was not killed
/// outlived every process. A killed sender's files wait for a later owner's sweep.
fn leftovers(w: *World) void {
    var dir = w.dir.openDir(w.sim.io(), "s.inbox", .{ .iterate = true }) catch return;
    defer dir.close(w.sim.io());
    var it = dir.iterate();
    while (it.next(w.sim.io()) catch null) |entry| {
        const dot = std.mem.indexOfScalar(u8, entry.name, '.') orelse continue;
        const seq = std.fmt.parseInt(u64, entry.name[0..dot], 10) catch continue;
        const kind = entry.name[dot..];
        if (!std.mem.eql(u8, kind, ".claimed") and !std.mem.eql(u8, kind, ".withdrawn") and
            !std.mem.eql(u8, kind, ".answer")) continue;
        // A sender that queued its message again matches only its last seq.
        const sender = for (w.procs) |p| {
            if (p.seq() == seq) break p;
        } else continue;
        if (sender.killed) continue;
        return w.fail("{s} is left in the inbox after every process ended", .{entry.name});
    }
}

/// The ledger checks once the run ends.
fn check(w: *World) void {
    for (w.procs) |p| {
        // X2, X6: one engine at most admitted each request.
        var holders: u32 = 0;
        for (w.procs) |*q| if (q.admitted(p.request)) {
            holders += 1;
        };
        if (holders > 1) return w.fail(
            "X2: {s} was admitted by {d} engines",
            .{ p.request, holders },
        );
        if (p.killed) continue;
        switch (p.outcome) {
            .none => return w.fail("X5: p{d} ended without an outcome", .{p.id}),
            .answered => {
                // Only a process that queued a message reads an answer.
                std.debug.assert(p.sent > 0);
                const answer = p.answer[0..p.answer_len];
                // A message the owner could not read is answered so, and ran nowhere, unless an
                // earlier copy of it ran and its answer could not be written.
                if (w.faults and std.mem.eql(u8, answer, "unreadable")) {
                    if (holders != 0 and p.sent == 1) return w.fail("p{d}'s unreadable message ran", .{p.id});
                    continue;
                }
                // X6: an owner that crashed had admitted the message queued again.
                const again = p.sent > 1 and std.mem.eql(u8, answer, "existing");
                if (!again and !std.mem.eql(u8, answer, "queued")) return w.fail(
                    "p{d} read the answer {s}, not queued",
                    .{ p.id, answer },
                );
                if (holders != 1 or p.engine.knows(p.request)) return w.fail(
                    "X2: p{d}'s answered message is held by {d} other engines",
                    .{ p.id, holders },
                );
            },
            // A withdrawal wins before any other owner claims the message (X2). An owner that
            // crashed may have admitted a message queued again (X6).
            .owned, .withdrew => if (!p.admitted(p.request) and
                (p.sent < 2 or holders != 1)) return w.fail(
                "X2: p{d} owned but did not admit {s}",
                .{ p.id, p.request },
            ),
            .lost => {
                if (w.crashes == 0 and !w.faults) return w.fail(
                    "X5: p{d} read its message as lost in a run without a crash",
                    .{p.id},
                );
                // An owner that could not write the answer ran it, and the sender then serves
                // it again under the same id, which the journal admits once (X6).
                if (holders != 1) return w.fail(
                    "p{d}'s lost message ran {d} times",
                    .{ p.id, holders },
                );
            },
            .full => if (holders != 0 and p.sent == 0) return w.fail("p{d}'s refused message ran", .{p.id}),
            .gave_up => {},
        }
    }
    // X3: each engine admitted the messages it claimed in queue order.
    for (w.procs) |owner| {
        var last: u64 = 0;
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        for (held(&arena, owner.engine)[owner.prior..owner.committed]) |request| {
            const sender = for (w.procs) |q| {
                if (std.mem.eql(u8, q.request, request.id)) break q;
            } else continue;
            if (sender.id == owner.id or sender.sent == 0) continue;
            // The rows do not say under which of its seqs the owner claimed a message queued
            // again, so the earliest that fits counts.
            last = for (sender.seqs[0..sender.sent]) |seq| {
                if (seq > last) break seq;
            } else return w.fail(
                "X3: p{d} claimed {d} after {d}",
                .{ owner.id, sender.seq(), last },
            );
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const seeds = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 500;
    const flag = if (args.len > 3) args[3] else "";
    const survey = std.mem.eql(u8, flag, "--survey");
    var path: [96]u8 = undefined;
    root = sim_io.scratch(init.io, &path, "inbox");
    defer Io.Dir.cwd().deleteTree(init.io, root) catch {};
    var failures: u64 = 0;
    for (first..first + seeds) |seed| {
        var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
        const failure = try runSeed(
            safe.allocator(),
            init.io,
            seed,
            std.mem.eql(u8, flag, "--trace"),
        );
        if (failure) |f| {
            failures += 1;
            std.debug.print(
                "inbox sim: seed {d} failed: {s}\n  replay: zig build sim -Dsim=inbox -Dseed={d}\n",
                .{ seed, f, seed },
            );
            if (!survey) std.process.exit(1);
            safe.allocator().free(f);
        }
        if (safe.deinit() != 0) {
            failures += 1;
            std.debug.print("inbox sim: seed {d} leaked memory\n", .{seed});
            if (!survey) std.process.exit(1);
        }
    }
    std.debug.print("inbox sim: {d} seeds from {d}, {d} failures\n", .{ seeds, first, failures });
    if (failures != 0) std.process.exit(1);
}
