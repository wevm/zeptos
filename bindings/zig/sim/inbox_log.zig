//! Deterministic simulation of the store inbox (`src/inbox/log.blood` under `bindings/zig/sdk/inbox.zig`,
//! `specs/008-inbox`) with several processes on one session's log, one seed per run.
//!
//! Owners run what a Zig session opened with `inbox` runs (`serveInbox` and `append` in
//! `bindings/zig/sdk/session.zig`): `Owner.acquire`, then `poll`, and each claimed command runs as a
//! session runs a tool call. It holds the lease (`Owner.hold`), appends an intent row to the
//! session's journal at the length it knows, holds the lease again, and runs the call, holding
//! the lease every 100 ms as the drive loop does and stopping the call once the lease is gone.
//! It then appends the result, answers the message, and finally runs `release`. A refused
//! journal append or a lost lease closes the session, as it does in the SDK. Senders run
//! `inbox.send`. Every process runs the real SDK code on the sim's `std.Io` (`bindings/zig/sim/io.zig`)
//! against one store in memory whose `append` names the length it expects, as `Store.Memory` and
//! the TypeScript stores do. Each store call waits a seeded virtual time before and after it
//! acts, so another process may write first, and a seeded crash kills a process at any of those
//! waits. In half the seeds an owner may stall past its lease, as a paused process does, between
//! calls and in the two windows around a journal append, but not while a call runs: a paused
//! process's child keeps running, which no lease fences.
//!
//! Faults: the wall clocks of two processes differ by up to a quarter of the term, less the time an
//! owner needs to notice that its margin passed. An owner's wall clock may step back by up to an
//! hour once it holds the lease (`Sim.stepClock`), and in half the seeds a process now and then
//! cannot reach the store for up to two terms, as a partition does. In another half an append may land and lose its reply, or fail at its caller and land
//! later. Half of the owners then serve on, as the TypeScript and Swift sessions do, and the
//! others close their session. A quarter of the seeds go past what the lease's margin covers:
//! - **Far clocks.** Wall clocks differ by up to four terms.
//! - **Mistaken probes.** Two machines share a host name, so a process that looks for the holder's
//!   pid finds nothing and takes a live lease, as Swift processes in two containers may.
//!
//! In both, the rows must still decide everything, and only two checks give way: calls may
//! overlap for as long as the old owner takes to notice, and a sender whose clock runs ahead may
//! read `lost` while the claimer runs on.
//!
//! Checks, each read from the rows with `std.json` and the writer and time of each append, not
//! from `log.zig`'s own state:
//! - **One owner (X1).** A claim row follows a lease row of the process that wrote it, with no
//!   later lease row of another process or a release between.
//! - **First row decides (X2).** A sender's answer, `withdrawn`, or `lost` matches the first
//!   claim or withdraw row of its message.
//! - **At most once (X2, X6).** No request runs twice, and only the process whose claim came
//!   first runs it.
//! - **Quiet release (X4).** A release row leaves no message unclaimed and no claim of its writer
//!   unanswered.
//! - **Lost only by a stop (X5).** A message reads as lost only when its claimer crashed, stalled
//!   past its lease, or lost it, and a withdraw row lands only once the lease is free by its
//!   writer's clock.
//! - **No sender waits for a new owner (X5).** A sender whose claimed message has no answer when
//!   another process takes the lease returns within a poll and a few store calls.
//! - **One call at a time (X1, J4).** No two tool calls run at once in any processes, and no
//!   other process's lease row lands between a call's intent row and the call's end. Past the
//!   margin, a call ends within three quarters of a term of the lease row that took its lease.
//! - **Bounded (X7).** No prefix of the log holds more than the limit's unclaimed messages.
//! - **Every sender ends.** Every sender that was not killed returns within 300 s of virtual
//!   time, and every allocation of a process that was not killed is freed.
//!
//! The TypeScript package runs the same `log.zig` through `zeptos-inbox.wasm` behind its own
//! loop in `bindings/ts/src/internal/Inbox.ts`, which this sim does not drive. The sim drives the
//! owner's calls as the session makes them, not a whole session with its engine and model.
//!
//! Usage: inbox_log_sim [first_seed] [count] [--trace | --survey], as `bindings/zig/sim/tree.zig`.
const std = @import("std");
const sdk = @import("zeptos");
const sim_io = @import("io.zig");
const Sim = sim_io.Sim;

const Io = std.Io;
const Store = sdk.Store;

const max_procs = 7;
const deadline_ms = 300_000;
const session = "s1";

const Kind = enum { owner, sender };

const Outcome = enum {
    none,
    answered,
    unowned,
    withdrawn,
    lost,
    full,
    lease_held,
    unavailable,
    other,
};

const Proc = struct {
    id: u32,
    kind: Kind,
    request: []const u8,
    start_ms: u32,
    /// How long an owner serves before it releases.
    serve_ms: u32,
    future: ?Io.Future(void) = null,
    /// What the process allocates, which a crash leaves behind and the run frees.
    heap: std.heap.ArenaAllocator,
    outcome: Outcome = .none,
    /// The requests this owner ran.
    ran: std.ArrayList([]const u8) = .empty,
    /// An owner that stalled past its lease, lost it, or closed on a store failure.
    stalled: bool = false,
    /// An owner that serves on after a store failure.
    stays: bool = false,
    /// An owner while it holds the lease, whose clock the world may step.
    holding: bool = false,
    done: bool = false,
    /// The virtual time at which a sender returned.
    end_ns: i96 = 0,
    killed: bool = false,
};

/// A row, the process that wrote it, its writer's wall clock in ms when it landed, the clock
/// lease deadlines use, and the sim's virtual time in ns, which orders rows of both scopes and
/// calls.
const Row = struct { bytes: []u8, writer: u32, at_ms: i64, at_ns: i96 };

/// An append that failed at its caller and lands at `due_ns` if its position is still free.
const Late = struct {
    scope: []const u8,
    expected: u32,
    bytes: []u8,
    writer: u32,
    at_ms: i64,
    due_ns: i96,
};

/// One tool call an owner ran, from its start to its end in virtual ns, and the position of its
/// intent row in the journal.
const Call = struct { process: u32, start: i96, end: i96, intent: u32 };

const World = struct {
    gpa: std.mem.Allocator,
    sim: *Sim,
    rng: std.Random.DefaultPrng,
    procs: []Proc,
    rows: std.ArrayList(Row) = .empty,
    /// The session's journal, `journal/s1`.
    journal: std.ArrayList(Row) = .empty,
    calls: std.ArrayList(Call) = .empty,
    /// Out of 256, how often a store call fails, 0 for none.
    store_faults: u8 = 0,
    /// Out of 256, how often an append's reply is lost or its row lands late, 0 for none.
    reply_faults: u8 = 0,
    late: std.ArrayList(Late) = .empty,
    /// Whether owners stall, which ends most of them early.
    stalls: bool = true,
    /// What the seed lets go past the lease's margin.
    past: enum { none, clocks, probes } = .none,
    lease_ms: u32,
    limit: u32,
    /// The most virtual milliseconds one store call waits on each side.
    latency_ms: u32,
    crashes: u32 = 0,
    failure: ?[]const u8 = null,
    failure_buf: [512]u8 = undefined,
    trace: bool,

    fn fail(w: *World, comptime fmt: []const u8, args: anytype) void {
        if (w.failure != null) return;
        w.failure = std.fmt.bufPrint(&w.failure_buf, fmt, args) catch "a failure too long to print";
    }

    fn note(w: *World, comptime fmt: []const u8, args: anytype) void {
        if (w.trace) std.debug.print("{d:>7} ms  " ++ fmt ++ "\n", .{w.nowMs()} ++ args);
    }

    fn nowMs(w: *const World) i64 {
        return @intCast(@divTrunc(w.sim.elapsed().nanoseconds, std.time.ns_per_ms));
    }

    fn wait(w: *World) void {
        if (w.latency_ms == 0) return;
        sleepMs(w.sim.io(), w.rng.random().uintAtMost(u32, w.latency_ms));
    }
};

/// One process's handle on the shared store, which names the writer of each row.
const Handle = struct {
    w: *World,
    process: u32,
    /// Until when, in virtual ns, the process cannot reach the store, as a partition does.
    cut_until: i96 = 0,
    /// How many calls failed.
    failed: u32 = 0,

    fn store(h: *Handle) Store {
        return .{ .ctx = h, .append = append, .read = read };
    }

    fn scopeRows(w: *World, scope: []const u8) *std.ArrayList(Row) {
        if (std.mem.eql(u8, scope, "journal/" ++ session)) return &w.journal;
        std.debug.assert(std.mem.eql(u8, scope, "inbox/" ++ session));
        return &w.rows;
    }

    /// Whether this call fails, in a seed with store faults: the process is cut off from the
    /// store for up to two terms at a time, as a network partition does.
    fn down(h: *Handle) bool {
        const w = h.w;
        if (w.store_faults == 0) return false;
        const now = w.sim.elapsed().nanoseconds;
        if (now < h.cut_until) {
            h.failed += 1;
            return true;
        }
        if (w.rng.random().int(u8) >= w.store_faults) return false;
        const ms = w.rng.random().uintAtMost(u32, 2 * w.lease_ms);
        h.cut_until = now + @as(i96, ms) * std.time.ns_per_ms;
        h.failed += 1;
        w.note("p{d} cannot reach the store for {d} ms", .{ h.process, ms });
        return true;
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) Store.Error!void {
        const h: *Handle = @ptrCast(@alignCast(ctx.?));
        const w = h.w;
        const list = scopeRows(w, scope);
        w.wait();
        if (h.down()) return error.Unavailable;
        if (expected != list.items.len) {
            w.wait();
            return error.Conflict;
        }
        const fate = h.fateOf();
        if (fate == .late and rows.len == 1) {
            const copy = w.gpa.dupe(u8, rows[0]) catch return error.OutOfMemory;
            const ms = w.rng.random().uintAtMost(u32, w.lease_ms);
            w.late.append(w.gpa, .{
                .scope = if (list == &w.rows) "inbox/" ++ session else "journal/" ++ session,
                .expected = expected,
                .bytes = copy,
                .writer = h.process,
                .at_ms = Io.Clock.real.now(w.sim.io()).toMilliseconds(),
                .due_ns = w.sim.elapsed().nanoseconds + @as(i96, ms) * std.time.ns_per_ms,
            }) catch return error.OutOfMemory;
            w.note("p{d} appends late: {s}", .{ h.process, rows[0] });
            return error.Unavailable;
        }
        for (rows) |r| {
            const copy = w.gpa.dupe(u8, r) catch return error.OutOfMemory;
            list.append(
                w.gpa,
                .{
                    .bytes = copy,
                    .writer = h.process,
                    .at_ms = Io.Clock.real.now(w.sim.io()).toMilliseconds(),
                    .at_ns = w.sim.elapsed().nanoseconds,
                },
            ) catch return error.OutOfMemory;
            w.note("p{d} appends {s} {d}: {s}", .{ h.process, scope, list.items.len - 1, r });
        }
        // A crash here leaves the rows written and the writer unaware, as a lost reply does.
        w.wait();
        if (fate != .sent) return error.Unavailable;
    }

    /// What becomes of an append in a seed with store faults.
    fn fateOf(h: *Handle) enum { sent, lost, late } {
        const w = h.w;
        if (w.reply_faults == 0 or w.rng.random().int(u8) >= w.reply_faults) return .sent;
        h.failed += 1;
        return if (w.rng.random().boolean()) .lost else .late;
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: std.mem.Allocator,
    ) Store.Error![]const []const u8 {
        const h: *Handle = @ptrCast(@alignCast(ctx.?));
        const w = h.w;
        const list = scopeRows(w, scope);
        w.wait();
        if (h.down()) return error.Unavailable;
        const end = @min(list.items.len, from +| limit);
        const start = @min(from, end);
        const out = arena.alloc([]const u8, end - start) catch return error.OutOfMemory;
        for (list.items[start..end], out) |r, *o| o.* = arena.dupe(
            u8,
            r.bytes,
        ) catch return error.OutOfMemory;
        w.wait();
        return out;
    }
};

fn sleepMs(io: Io, ms: u64) void {
    io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

/// A pause past the lease, as a stopped process or a long GC makes, one time in `odds`.
fn maybeStall(w: *World, p: *Proc, odds: u8, where: []const u8) void {
    if (!w.stalls or w.rng.random().uintLessThan(u8, odds) != 0) return;
    p.stalled = true;
    w.note("p{d} stalls {s}", .{ p.id, where });
    sleepMs(w.sim.io(), w.lease_ms + w.rng.random().uintLessThan(u32, w.lease_ms));
}

fn run(w: *World, p: *Proc) void {
    const io = w.sim.io();
    const gpa = p.heap.allocator();
    sleepMs(io, p.start_ms);
    var handle: Handle = .{ .w = w, .process = p.id };
    var listeners: sdk.hooks.Listeners = .{ .gpa = gpa, .io = io };
    const client: sdk.Client = .{
        .gpa = gpa,
        .io = io,
        .listeners = &listeners,
        .options = .{ .providers = &.{}, .store = handle.store() },
    };
    switch (p.kind) {
        .sender => {
            const prompt = gpa.print(
                "from p{d}",
                .{p.id},
            ) catch return w.fail("out of memory", .{});
            const answer = sdk.inbox.send(
                &client,
                .{
                    .session_id = session,
                    .prompt = prompt,
                    .request_id = p.request,
                    .limit = w.limit,
                },
            ) catch |err| switch (err) {
                error.StoreUnavailable => {
                    p.outcome = .unavailable;
                    p.done = true;
                    return;
                },
                else => return w.fail("p{d}'s send failed: {t}", .{ p.id, err }),
            };
            p.outcome = switch (answer) {
                .queued, .existing => .answered,
                .unowned => .unowned,
                .withdrawn => .withdrawn,
                .lost => .lost,
                .inbox_full => .full,
                else => .other,
            };
            w.note("p{d} sends {s}: {t}", .{ p.id, p.request, answer });
        },
        .owner => serve(w, p, handle.store()),
    }
    p.end_ns = w.sim.elapsed().nanoseconds;
    p.done = true;
}

/// An owner: a session opened with `inbox` that serves until `serve_ms` passed, then closes.
fn serve(w: *World, p: *Proc, store: Store) void {
    const io = w.sim.io();
    const gpa = p.heap.allocator();
    var owner = for (0..20) |_| {
        break sdk.inbox.Owner.acquire(
            gpa,
            io,
            store,
            session,
            // No process has this pid, since Linux gives out at most 2^22.
            .{
                .lease_ms = w.lease_ms,
                .host = if (w.past == .probes) "laptop" else "",
                .pid = (1 << 30) + p.id,
            },
        ) catch |err| switch (err) {
            error.LeaseHeld, error.StoreUnavailable => {
                sleepMs(io, 50 + w.rng.random().uintLessThan(u32, w.lease_ms));
                continue;
            },
            else => return w.fail("p{d} cannot take the lease: {t}", .{ p.id, err }),
        };
    } else {
        p.outcome = .lease_held;
        return;
    };
    defer owner.deinit(gpa);
    w.note("p{d} owns", .{p.id});
    p.holding = true;
    defer p.holding = false;
    // The session reads its journal when it opens, after it took the lease.
    var past: []const u8 = "";
    var known = journalLength(store, gpa, &past) orelse {
        p.stalled = true;
        return owner.release(io, .{});
    };
    const handle: *Handle = @ptrCast(@alignCast(store.ctx.?));
    const until = w.nowMs() + p.serve_ms;
    // Whether the last call to the store failed, so a claim or an answer may be open.
    var failing = false;
    while (w.nowMs() < until) {
        maybeStall(w, p, 40, "between calls");
        // A store that is down ends `next` with an error, and the host closes the session.
        const claim = owner.poll(io, true) catch |err| switch (err) {
            error.LeaseLost, error.StoreUnavailable => {
                failing = true;
                if (err == error.StoreUnavailable and p.stays and
                    w.rng.random().uintLessThan(u8, 4) != 0)
                {
                    sleepMs(io, 100);
                    continue;
                }
                p.stalled = true;
                break;
            },
            error.OutOfMemory => return w.fail("p{d} ran out of memory", .{p.id}),
        } orelse {
            failing = false;
            sleepMs(io, 10 + w.rng.random().uintLessThan(u32, 150));
            continue;
        };
        const Command = struct { request_id: []const u8 };
        const parsed = std.json.parseFromSliceLeaky(
            Command,
            gpa,
            claim.command,
            .{ .ignore_unknown_fields = true },
        ) catch return w.fail(
            "p{d} claimed a command that does not read: {s}",
            .{ p.id, claim.command },
        );
        const request = parsed.request_id;
        // X6: the session answers a request that its journal holds and never runs it again.
        const held = std.mem.indexOf(u8, past, request) != null;
        w.note("p{d} {s} {s}", .{ p.id, if (held) "holds" else "runs", request });
        const ok = if (held) true else call(w, p, &owner, store, &known, request);
        if (!ok) {
            p.stalled = true;
            break;
        }
        owner.answer(claim, if (held) "existing" else "queued") catch |err| switch (err) {
            error.LeaseLost, error.StoreUnavailable => {
                failing = true;
                if (err == error.StoreUnavailable and p.stays) continue;
                p.stalled = true;
                break;
            },
            error.OutOfMemory => return w.fail("p{d} ran out of memory", .{p.id}),
        };
    }
    if (owner.lost) {
        p.stalled = true;
        w.note("p{d} lost the lease", .{p.id});
    }
    const failed = handle.failed;
    owner.release(io, .{});
    // A store that fails here leaves the lease to its deadline, and what is open with it.
    if (failing or handle.failed != failed) p.stalled = true;
}

/// The journal's length, which a session reads when it opens, or null when the store is down.
/// `past` takes the bytes of its rows. A request is `r` and one digit, so its id is in them only
/// when an intent names it.
fn journalLength(store: Store, gpa: std.mem.Allocator, past: *[]const u8) ?u32 {
    // A process that dies in a read runs no `defer`, so its rows sit in its own heap.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var length: u32 = 0;
    while (true) {
        const rows = store.read(
            store.ctx,
            "journal/" ++ session,
            length,
            256,
            arena.allocator(),
        ) catch return null;
        length += @intCast(rows.len);
        for (rows) |row| past.* = gpa.print("{s}\n{s}", .{ past.*, row }) catch return null;
        if (rows.len < 256) return length;
    }
}

/// How often the drive loop holds the lease while a call runs (`callDeadline` in
/// `bindings/zig/host/drive.zig`), so a call outlives the last check that passed by as much.
const tick_ms = 100;

/// One tool call as a session runs it (`append` and the drive loop in `bindings/zig/sdk/session.zig`).
/// Returns false once the session closes: its lease is gone or the journal refused a record.
fn call(
    w: *World,
    p: *Proc,
    owner: *sdk.inbox.Owner,
    store: Store,
    known: *u32,
    request: []const u8,
) bool {
    const io = w.sim.io();
    var row: [64]u8 = undefined;
    const intent = std.fmt.bufPrint(&row, "{{\"intent\":{d},\"request\":\"{s}\"}}", .{
        p.id, request,
    }) catch unreachable;
    owner.hold(io) catch return false;
    maybeStall(w, p, 20, "before the intent lands");
    store.append(store.ctx, "journal/" ++ session, known.*, &.{intent}) catch return false;
    const at = known.*;
    known.* += 1;
    maybeStall(w, p, 20, "after the intent landed");
    // X1: the call runs only when the term still holds once its intent landed.
    owner.hold(io) catch return false;
    ran(w, p, request) catch {
        w.fail("out of memory", .{});
        return false;
    };
    const start = w.sim.elapsed().nanoseconds;
    w.note("p{d} starts its call", .{p.id});
    var left = w.rng.random().uintLessThan(u32, 3 * w.lease_ms);
    const ok = while (left > 0) {
        const slice = @min(left, tick_ms);
        sleepMs(io, slice);
        left -= slice;
        // The drive loop holds the lease every 100 ms while a call runs, and a lost lease stops
        // the call with the session.
        owner.hold(io) catch |err| switch (err) {
            error.StoreUnavailable => {},
            else => break false,
        };
    } else true;
    w.calls.append(w.gpa, .{
        .process = p.id,
        .start = start,
        .end = w.sim.elapsed().nanoseconds,
        .intent = at,
    }) catch {
        w.fail("out of memory", .{});
        return false;
    };
    w.note("p{d} ends its call{s}", .{ p.id, if (ok) "" else ", stopped" });
    if (!ok) return false;
    owner.hold(io) catch return false;
    store.append(store.ctx, "journal/" ++ session, known.*, &.{"{\"result\":1}"}) catch
        return false;
    known.* += 1;
    return true;
}

/// Whether a message row's command names `request`.
fn names(msg: ?std.json.Value, request: []const u8) bool {
    const m = msg orelse return false;
    if (m != .object) return false;
    const id = m.object.get("request_id") orelse return false;
    return id == .string and std.mem.eql(u8, id.string, request);
}

/// Records that `p` runs `request`.
fn ran(w: *World, p: *Proc, request: []const u8) !void {
    const copy = try w.gpa.dupe(u8, request);
    errdefer w.gpa.free(copy);
    try p.ran.append(w.gpa, copy);
}

/// The ledger checks once every process ended, from the rows alone.
fn check(w: *World) void {
    var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Parsed = struct {
        lease: ?[]const u8 = null,
        until: ?u64 = null,
        msg: ?std.json.Value = null,
        claim: ?u64 = null,
        withdraw: ?u64 = null,
        answer: ?u64 = null,
        text: ?[]const u8 = null,
    };
    const rows = arena.alloc(Parsed, w.rows.items.len) catch return w.fail("out of memory", .{});
    for (w.rows.items, rows) |r, *p| p.* = std.json.parseFromSliceLeaky(
        Parsed,
        arena,
        r.bytes,
        .{ .ignore_unknown_fields = true },
    ) catch
        return w.fail("row {s} does not read", .{r.bytes});

    // X1, X7, and who decided each message, in one pass.
    var holder: ?u32 = null;
    var until: u64 = 0;
    var unclaimed: u32 = 0;
    const first = arena.alloc(
        ?struct { claim: bool, writer: u32, row: u32 },
        rows.len + 1,
    ) catch return w.fail("out of memory", .{});
    @memset(first, null);
    const answers = arena.alloc(
        ?[]const u8,
        rows.len + 1,
    ) catch return w.fail("out of memory", .{});
    @memset(answers, null);
    // The unclaimed messages after each row.
    const waiting = arena.alloc(u32, rows.len) catch return w.fail("out of memory", .{});
    for (rows, w.rows.items, 0..) |p, r, i| {
        if (p.lease != null) {
            // X4: a release leaves nothing behind.
            if ((p.until orelse 0) == 0) {
                if (unclaimed > 0) return w.fail(
                    "X4: p{d} released at row {d} with {d} messages unclaimed",
                    .{ r.writer, i, unclaimed },
                );
                for (first[0..i], answers[0..i], 0..) |f, text, seq| if (f != null and
                    f.?.claim and f.?.writer == r.writer and text == null) return w.fail(
                    "X4: p{d} released at row {d} with seq {d} claimed and unanswered",
                    .{ r.writer, i, seq },
                );
            }
            holder = if ((p.until orelse 0) == 0) null else r.writer;
            until = p.until orelse 0;
        } else if (p.msg != null) {
            unclaimed += 1;
            if (unclaimed > w.limit) return w.fail(
                "X7: row {d} makes {d} unclaimed messages past the limit of {d}",
                .{ i, unclaimed, w.limit },
            );
        } else if (p.claim orelse p.withdraw) |seq| {
            if (p.claim != null and holder != r.writer) return w.fail(
                "X1: p{d} claimed seq {d} at row {d} while the lease was {?d}'s",
                .{ r.writer, seq, i, holder },
            );
            // X5: a sender withdraws only once no owner holds the lease.
            if (p.withdraw != null and holder != null and r.at_ms < until) return w.fail(
                "X5: p{d} withdrew seq {d} at row {d} while p{d} held the lease for {d} ms more",
                .{ r.writer, seq, i, holder.?, until - @as(u64, @intCast(r.at_ms)) },
            );
            if (seq == 0 or seq > i or rows[seq - 1].msg == null) return w.fail(
                "row {d} names seq {d}, which is no message",
                .{ i, seq },
            );
            if (first[seq] == null) {
                first[seq] = .{ .claim = p.claim != null, .writer = r.writer, .row = @intCast(i) };
                unclaimed -= 1;
            }
        } else if (p.answer) |seq| {
            const f = first[seq] orelse return w.fail(
                "row {d} answers seq {d}, which no row claimed",
                .{ i, seq },
            );
            if (!f.claim or f.writer != r.writer) return w.fail(
                "p{d} answered seq {d}, which it did not claim first",
                .{ r.writer, seq },
            );
            answers[seq] = p.text;
        }
        waiting[i] = unclaimed;
    }

    for (w.procs) |p| {
        if (p.kind != .sender or p.killed) continue;
        // The last message row whose command names this sender's request, and how many there are.
        var seq: ?u32 = null;
        var sends: u32 = 0;
        for (rows, 1..) |row, i| if (names(row.msg, p.request)) {
            seq = @intCast(i);
            sends += 1;
        };
        const decided = if (seq) |s| first[s] else null;
        switch (p.outcome) {
            .answered => {
                const d = decided orelse return w.fail(
                    "X2: {s} was answered with no claim",
                    .{p.request},
                );
                if (!d.claim) return w.fail(
                    "X2: {s} was answered after its withdraw",
                    .{p.request},
                );
                const text = answers[seq.?] orelse return w.fail(
                    "{s} was answered with no answer row",
                    .{p.request},
                );
                // X6: only a message queued again finds its request in the journal.
                const again = sends > 1 and std.mem.eql(u8, text, "existing");
                if (!again and !std.mem.eql(u8, text, "queued")) return w.fail(
                    "{s} was answered {s}",
                    .{ p.request, text },
                );
            },
            .withdrawn => {
                const d = decided orelse return w.fail(
                    "X2: {s} read as withdrawn with no withdraw row",
                    .{p.request},
                );
                if (d.claim) return w.fail(
                    "X2: {s} read as withdrawn after p{d}'s claim",
                    .{ p.request, d.writer },
                );
                if (sends > 1) return w.fail(
                    "X5: {s} read as withdrawn after an owner claimed it",
                    .{p.request},
                );
            },
            .lost => {
                // X5: only a claimer that stopped loses a message, which its sender may have queued
                // again and withdrawn since.
                var claimer: ?u32 = null;
                const stopped = for (rows, 1..) |row, i| {
                    if (!names(row.msg, p.request)) continue;
                    const f = first[i] orelse continue;
                    if (!f.claim) continue;
                    claimer = f.writer;
                    const q = w.procs[f.writer - 1];
                    if (w.past == .clocks or q.killed or q.stalled) break true;
                } else false;
                const last = claimer orelse
                    return w.fail("X2: {s} read as lost with no claim", .{p.request});
                if (!stopped) return w.fail(
                    "X5: {s} read as lost while p{d} ran on",
                    .{ p.request, last },
                );
            },
            // A store that is down ends the send with an error, whatever it wrote.
            .unavailable => {},
            .unowned, .full => if (seq != null) return w.fail(
                "{s} read as {t} with a message row",
                .{ p.request, p.outcome },
            ),
            .none, .lease_held, .other => return w.fail(
                "{s} ended as {t}",
                .{ p.request, p.outcome },
            ),
        }
    }

    // X5: another process's lease row ends each claim before it without an answer. The sender reads
    // that row at its next poll and returns, or queues its message again once there is room.
    const poll_ns: i96 = (500 + 8 * w.latency_ms) * std.time.ns_per_ms;
    for (w.procs) |p| {
        if (p.kind != .sender or p.killed or p.outcome == .unavailable) continue;
        for (1..rows.len + 1) |seq| {
            if (!names(rows[seq - 1].msg, p.request)) continue;
            const f = first[seq] orelse continue;
            if (!f.claim or answers[seq] != null) continue;
            const taken = for (rows[f.row..], w.rows.items[f.row..], f.row..) |later, r, i| {
                if (later.lease != null and r.writer != f.writer) break i;
            } else continue;
            const again = for (rows[taken..], w.rows.items[taken..]) |later, r| {
                if (names(later.msg, p.request)) break r.at_ns;
            } else null;
            totals.again += @intFromBool(again != null);
            const at = w.rows.items[taken].at_ns;
            const ended = @min(p.end_ns, again orelse p.end_ns);
            const full = for (waiting[taken..], w.rows.items[taken..]) |n, r| {
                if (n >= w.limit and r.at_ns <= ended) break true;
            } else false;
            if (ended > at + poll_ns and !full)
                return w.fail(
                    "X5: {s} waited {d} ms after another process took its claimer's lease",
                    .{ p.request, @divTrunc(ended - at, std.time.ns_per_ms) },
                );
        }
    }

    // At most once: each request ran in one owner at most, one that claimed a message with it.
    var runs: std.StringHashMapUnmanaged(u32) = .empty;
    for (w.procs) |p| for (p.ran.items) |id| {
        const entry = runs.getOrPut(arena, id) catch return w.fail("out of memory", .{});
        if (entry.found_existing) return w.fail(
            "{s} ran in p{d} and p{d}",
            .{ id, entry.value_ptr.*, p.id },
        );
        entry.value_ptr.* = p.id;
        const decided = for (rows, 1..) |row, i| {
            if (!names(row.msg, id)) continue;
            const f = first[i] orelse continue;
            if (f.claim and f.writer == p.id) break true;
        } else false;
        if (!decided) return w.fail("X2: p{d} ran {s}, which it did not claim", .{ p.id, id });
    };

    // X1, J4: one call at a time, and no other process takes the lease while a call runs. Past the
    // margin, an owner that reaches the store learns of the takeover at its next renewal, and one
    // that does not stops at its own margin.
    const slack: i96 = 200 + 8 * w.latency_ms;
    const notice = (slack + w.lease_ms - w.lease_ms / 4) * std.time.ns_per_ms;
    for (w.calls.items, 0..) |a, i| {
        if (w.past == .none) for (w.calls.items[i + 1 ..]) |b| if (a.start < b.end and
            b.start < a.end) return w.fail(
            "X1: p{d}'s call and p{d}'s call ran at once",
            .{ a.process, b.process },
        );
        const from = w.journal.items[a.intent].at_ns;
        for (w.rows.items, rows) |r, p| if (p.lease != null and r.writer != a.process and
            r.at_ns > from and r.at_ns < a.end)
        {
            totals.overlaps += 1;
            if (w.past == .none or a.end - r.at_ns > notice) return w.fail(
                "X1: p{d} took the lease while p{d}'s call ran for {d} ms more",
                .{ r.writer, a.process, @divTrunc(a.end - r.at_ns, std.time.ns_per_ms) },
            );
            break;
        };
    }
}

/// Lands the late appends that are due, each only at the position it named.
fn landLate(w: *World) !void {
    const now = w.sim.elapsed().nanoseconds;
    var i: u32 = 0;
    while (i < w.late.items.len) {
        const l = w.late.items[i];
        if (l.due_ns > now) {
            i += 1;
            continue;
        }
        _ = w.late.orderedRemove(i);
        const list = Handle.scopeRows(w, l.scope);
        if (l.expected != list.items.len) {
            w.gpa.free(l.bytes);
            continue;
        }
        const row: Row = .{
            .bytes = l.bytes,
            .writer = l.writer,
            .at_ms = l.at_ms,
            .at_ns = now,
        };
        try list.append(w.gpa, row);
        totals.late += 1;
        w.note("p{d}'s append lands late at {s} {d}: {s}", .{
            l.writer, l.scope, l.expected, l.bytes,
        });
    }
}

fn runSeed(gpa: std.mem.Allocator, seed: u64, trace: bool) !?[]const u8 {
    var sim: Sim = undefined;
    sim.init(gpa, seed);
    defer sim.deinit();
    var rng: std.Random.DefaultPrng = .init(seed ^ 0x9e3779b97f4a7c15);
    const random = rng.random();
    sim.preempt = random.uintAtMost(u8, 160);

    var procs_buf: [max_procs]Proc = undefined;
    const count = 2 + random.uintLessThan(u32, max_procs - 1);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (procs_buf[0..count], 0..) |*p, i| {
        const kind: Kind = if (i == 0 or random.uintLessThan(u8, 3) == 0) .owner else .sender;
        p.* = .{
            .id = @intCast(i + 1),
            .kind = kind,
            .request = try arena.allocator().print("r{d}", .{i + 1}),
            // Senders keep arriving while owners stall and take over from each other.
            .start_ms = random.uintLessThan(u32, if (kind == .owner) 3000 else 25_000),
            .serve_ms = 500 + random.uintLessThan(u32, 20_000),
            .heap = .init(gpa),
        };
    }
    const procs = procs_buf[0..count];

    var w: World = .{
        .gpa = gpa,
        .sim = &sim,
        .rng = .init(seed +% 1),
        .procs = procs,
        .lease_ms = 1500 + random.uintLessThan(u32, 4000),
        .limit = 1 + random.uintLessThan(u32, 3),
        .latency_ms = random.uintAtMost(u32, 40),
        .trace = trace,
    };
    // Faults draw from their own generator.
    var faults: std.Random.DefaultPrng = .init(seed ^ 0x5eed_fa17);
    if (faults.random().uintLessThan(u8, 2) == 0)
        w.store_faults = 4 + faults.random().uintLessThan(u8, 12);
    if (faults.random().boolean()) w.reply_faults = 10 + faults.random().uintLessThan(u8, 40);
    for (procs) |*p| p.stays = faults.random().boolean();
    w.stalls = faults.random().boolean();
    w.past = switch (faults.random().uintLessThan(u8, 8)) {
        0 => .clocks,
        1 => .probes,
        else => .none,
    };
    defer {
        for (w.late.items) |l| gpa.free(l.bytes);
        w.late.deinit(gpa);
        for (w.rows.items) |r| gpa.free(r.bytes);
        w.rows.deinit(gpa);
        for (w.journal.items) |r| gpa.free(r.bytes);
        w.journal.deinit(gpa);
        w.calls.deinit(gpa);
        for (procs) |*p| {
            for (p.ran.items) |id| gpa.free(id);
            p.ran.deinit(gpa);
            p.heap.deinit();
        }
    }
    w.note(
        "seed {d}: {d} processes, lease {d} ms, limit {d}, latency {d} ms, store faults {d}, " ++
            "past the margin {t}",
        .{ seed, count, w.lease_ms, w.limit, w.latency_ms, w.store_faults, w.past },
    );
    const io = sim.io();
    // The owner's margin of a quarter of the term covers the skew of two clocks and the time from a
    // passed check to the end of the next one, which may append, read, and append again
    // (`specs/008-inbox`, Lease timing).
    const near: i96 = (w.lease_ms / 4 - tick_ms - 4 * w.latency_ms) / 2;
    const skew_ms: i96 = if (w.past == .clocks) 2 * w.lease_ms else near;
    for (procs) |p| try sim.stepClock(
        p.id,
        (faults.random().intRangeAtMost(i96, -skew_ms, skew_ms)) * std.time.ns_per_ms,
    );
    for (procs) |*p| p.future = try sim.spawnProcess(p.id, run, .{ &w, p });

    // The world's own task: crashes and the deadline.
    const max_crashes = random.uintAtMost(u32, 2);
    while (true) {
        sleepMs(io, 1 + random.uintLessThan(u32, 50));
        var live: u32 = 0;
        for (procs) |p| live += @intFromBool(!p.done and !p.killed);
        if (live == 0 or w.failure != null) break;
        try landLate(&w);
        if (w.nowMs() > deadline_ms) {
            for (procs) |p| if (!p.done and !p.killed) w.fail(
                "p{d} ({t}) has not ended after {d} s",
                .{ p.id, p.kind, deadline_ms / 1000 },
            );
            break;
        }
        // An owner's wall clock steps back, as an NTP step does, which moves none of its
        // deadlines and must not panic its arithmetic.
        if (faults.random().uintLessThan(u32, 200) == 0) {
            const p = &procs[faults.random().uintLessThan(u64, procs.len)];
            if (p.holding and !p.killed) {
                const back_ms = 1 + faults.random().uintLessThan(u32, 3_600_000);
                try sim.stepClock(p.id, -@as(i96, back_ms) * std.time.ns_per_ms);
                totals.steps += 1;
                w.note("p{d}'s wall clock steps back {d} ms", .{ p.id, back_ms });
            }
        }
        if (w.crashes < max_crashes and random.uintLessThan(u32, 30) == 0) {
            const p = &procs[random.uintLessThan(u64, procs.len)];
            if (!p.done and !p.killed) {
                sim.killProcess(p.id);
                p.killed = true;
                w.crashes += 1;
                w.note("p{d} crashes", .{p.id});
            }
        }
    }
    for (procs) |*p| if (!p.killed) {
        if (Sim.finished(p.future.?)) p.future.?.await(io) else sim.killProcess(p.id);
    };
    if (w.failure == null) check(&w);
    totals.rows += w.rows.items.len;
    totals.crashes += w.crashes;
    totals.calls += w.calls.items.len;
    for (procs) |p| {
        totals.lost += @intFromBool(p.outcome == .lost);
        totals.withdrawn += @intFromBool(p.outcome == .withdrawn);
        totals.answered += @intFromBool(p.outcome == .answered);
        totals.stalls += @intFromBool(p.stalled);
    }
    if (w.failure) |f| return try gpa.dupe(u8, f);
    return null;
}

/// What every seed of a run did, printed at the end so a change that stops reaching a path shows.
var totals: struct {
    rows: u64 = 0,
    answered: u64 = 0,
    withdrawn: u64 = 0,
    lost: u64 = 0,
    /// Messages that their senders queued again under another owner.
    again: u64 = 0,
    stalls: u64 = 0,
    crashes: u64 = 0,
    calls: u64 = 0,
    steps: u64 = 0,
    late: u64 = 0,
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
            std.debug.print(
                "inbox_log sim: seed {d} failed: {s}\n  replay: zig build sim -Dsim=inbox_log " ++
                    "-Dseed={d}\n",
                .{ seed, f, seed },
            );
            if (!survey) std.process.exit(1);
            safe.allocator().free(f);
        }
        if (safe.deinit() != 0) {
            failures += 1;
            std.debug.print("inbox_log sim: seed {d} leaked memory\n", .{seed});
            if (!survey) std.process.exit(1);
        }
    }
    std.debug.print(
        "inbox_log sim: {d} seeds from {d}, {d} failures ({d} rows, {d} answered, {d} " ++
            "withdrawn, {d} lost, {d} queued again, {d} stalled owners, {d} crashes, " ++
            "{d} calls, {d} clock steps, {d} late rows, {d} calls past a takeover)\n",
        .{
            seeds,
            first,
            failures,
            totals.rows,
            totals.answered,
            totals.withdrawn,
            totals.lost,
            totals.again,
            totals.stalls,
            totals.crashes,
            totals.calls,
            totals.steps,
            totals.late,
            totals.overlaps,
        },
    );
    if (failures != 0) std.process.exit(1);
}
