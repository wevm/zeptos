//! Deterministic simulation of the shared subscription login (`bindings/zig/host/login.zig`,
//! `specs/013-login`) with several `zeptos` processes on one home, one seed per run.
//!
//! Each process opens the saved login and sends requests to a gateway that accepts an access
//! token the issuer issued and that has not expired. After a 401 it runs the real
//! `Login.recover`, which takes the lock, reads the login again, and adopts it or redeems its
//! refresh token over HTTP with `std.http.Client`, then sends the request once more. The issuer
//! is an HTTP server in the same sim. It rotates refresh tokens as Claude's and OpenAI's do: only
//! the newest refresh token redeems, and a spent one is refused with 400. It may also answer
//! late, answer 500, close the connection without an answer, or never answer, before it rotates.
//! It may also rotate and then close or never answer, so the reply is lost after the issuer
//! committed, and it may delete the temporary file the reply's save goes into, so the save fails.
//! Everything runs on the sim's `std.Io` (`bindings/zig/sim/io.zig`), so every file and socket call is a
//! point where another process may run first, and token lifetimes and the lock waits pass in
//! virtual time. A seeded crash kills a process at any of those calls, including between a redeem
//! and its save.
//!
//! In half the seeds the world also pauses a process for up to a minute, as SIGSTOP or a
//! suspended laptop does, so a holder may outlive its lock's lease of 25 s. In half the seeds one
//! process has no `flock`, as Node has none, and runs the rest of `takeLock` alone. It is the one
//! that can break the lock of a holder that sleeps. A run has one such process at most, since
//! two of them beside a third waiter can break a fresh lock (`break-two-mixed` in
//! `specs/013-login/tla/check.tsv`).
//!
//! In a tenth of the seeds a user signs out on a process without `flock` while a holder sleeps,
//! with its lock checked or with the reply about to be saved. In another tenth the user signs in
//! there instead, while a holder sleeps inside its save, and the holder wakes before the sign-in
//! has saved its login. A third of those sign-ins sleep past their own lease then, and either fail or
//! leave their login in the file.
//!
//! In a tenth of the seeds with three processes or more, the first holder sleeps between its last
//! look at the lock and the release, past its lease. It wakes while the process that broke the
//! lock is at the issuer.
//!
//! A rotation whose successor no process saved, after a crash, a lost reply, or a failed save,
//! leaves a spent refresh token in the login file. No client can recover from it
//! (`specs/013-login/README.md`, What no client can close), so it excuses the checks below.
//!
//! Checks:
//! - **No redundant rotation (G1, G2).** The issuer redeems only while the newest access token
//!   has expired, unless a crash lost the newest token.
//! - **No spent refresh (G3).** The issuer sees a spent refresh token only in a run with a
//!   crash, or when that token's successor was lost.
//! - **Signed out only with a cause (G4).** The login file is gone only in a run with a crash, or
//!   after the issuer refused a token whose successor was lost.
//! - **A sign-out lasts (G4).** The login file never comes back after a sign-out that returned.
//! - **A sign-in lasts (G4).** A sign-in saves its login beside a holder that slept inside its
//!   save, and the login file still holds it at the end.
//! - **One process at the issuer (G6).** No refresh reaches the issuer while another one of a
//!   live process is there, unless one of the two was paused since it checked its lock.
//! - **Durable (G4).** The home was synced after the last save or sign-out, so a power loss brings
//!   back no older login. The sim checks it at the end of a run without a crash. A user also signs
//!   out there when a refusal already deleted the login.
//! - **Every process settles (G5).** Every process that was not killed ends within 10 minutes of
//!   virtual time. A request fails only after a refused refresh, an issuer fault, a resend whose
//!   token expired meanwhile, or a lock wait past `lock_wait_ms` behind an issuer fault or a
//!   crash. A failed save alone fails no request, since the process resends with the tokens it
//!   got.
//! - **Whole logins.** A process that starts while another saves reads the old login or the
//!   new one, never part of one.
//! - **No leak.** Every allocation was freed.
//!
//! The home lives under `/tmp/zeptos-sim-login-*`. Usage: login_sim [first_seed] [count]
//! [--trace | --survey], as `bindings/zig/sim/tree.zig`.
const std = @import("std");
const login = @import("login");
const sim_io = @import("io.zig");
const Sim = sim_io.Sim;

const Io = std.Io;
const assert = std.debug.assert;

const max_procs = 5;
const deadline_ms = 600_000;
const issuer_process = 100;
const reader_process = 101;
/// The user who signs out or in.
const user_process = 102;
/// The access token of that user's sign-in.
const joined_access = "access-joined";
/// The run's home, from `scratch`.
var home: []const u8 = undefined;

/// What the runs covered, summed over seeds for the summary line.
var totals: struct {
    rotations: u64 = 0,
    refused: u64 = 0,
    recovered: u64 = 0,
    failed: u64 = 0,
    crashes: u64 = 0,
    lost: u64 = 0,
    pauses: u64 = 0,
    late: u64 = 0,
    left: u64 = 0,
    joined: u64 = 0,
} = .{};

const Proc = struct {
    id: u32,
    start_ms: u32,
    requests: u32,
    heap: std.heap.ArenaAllocator,
    future: ?Io.Future(void) = null,
    answered: u32 = 0,
    failure: ?(login.RecoverError || error{Unauthorized}) = null,
    done: bool = false,
    killed: bool = false,
    refreshing: bool = false,
    /// When the refresh began.
    refresh_at: i64 = 0,
    /// How often this refresh wrote its token into the lock file, and when it opened the file last.
    stamps: u32 = 0,
    checked_at: i64 = 0,
    /// Its last refresh reached the issuer after such a sleep.
    late: bool = false,
    token: login.Token = undefined,
    /// When its last pause began and ends, in virtual ms.
    paused_from: i64 = -1,
    paused_until: i64 = -1,
    /// When its refresh reached the issuer, while the issuer holds it, in virtual ms.
    posted_at: ?i64 = null,
    /// The refresh token it redeemed last, and when that refresh began.
    redeemed: []const u8 = "",
    redeemed_at: i64 = 0,
    /// The place of the login it redeemed last in `World.issued`.
    rotation: u64 = 0,
    /// The issuer refused this refresh, and when the process then opened its lock file to check
    /// it before the deletion, in virtual ms.
    refused: bool = false,
    deleting_at: ?i64 = null,
    /// When it then opened the login, by the wall clock. A sleep before it decides leaves it with
    /// the login of that moment.
    reread_ms: i64 = 0,

    /// Whether the process was paused at some moment since `from`.
    fn pausedSince(p: *const Proc, from: i64) bool {
        return p.paused_from >= 0 and p.paused_until > from;
    }

    /// Whether the process slept since it opened the lock file to check it. A sleep after
    /// that leaves it with the file that a waiter has moved aside.
    fn sleptPastCheck(p: *const Proc) bool {
        return p.pausedSince(p.checked_at);
    }
};

/// A token the issuer handed out, by its bytes.
const Issued = struct { access: []const u8, expires_ms: i64 };

const World = struct {
    gpa: std.mem.Allocator,
    sim: *Sim,
    rng: std.Random.DefaultPrng,
    procs: []Proc,
    port: u16 = 0,
    /// The issuer's tokens, newest last, in `arena`.
    issued: std.ArrayList(Issued) = .empty,
    /// The refresh token that redeems now.
    newest_refresh: []const u8,
    arena: std.mem.Allocator,
    ttl_s: u32,
    /// The most ms the issuer takes to answer.
    think_ms: u32 = 3000,
    /// Out of 256, how often the issuer answers 500, closes without an answer, or never answers,
    /// before or after it rotates.
    fault: u8,
    /// Out of 256, how often the issuer deletes the reply's temporary file before it answers.
    save_fault: u8,
    /// Refresh tokens the issuer redeemed whose successor no process saved, in `arena`.
    lost: std.ArrayList([]const u8) = .empty,
    /// The issuer refused a spent refresh token whose successor was lost, which revokes the login.
    refused_lost: bool = false,
    /// A holder that slept past its lease redeemed the token that another holder was about to
    /// redeem, which no client can prevent.
    raced: bool = false,
    crashes: u32 = 0,
    /// When a process was killed last, in virtual ms.
    crashed_at: i64 = 0,
    pauses: u32 = 0,
    max_pauses: u32 = 0,
    /// Each holder sleeps until its lock goes stale, while another process waits for it.
    edge: bool = false,
    /// Which of its two writes to the lock file the holder of an edge seed sleeps after.
    edge_stamp: u32 = 1,
    /// A user signs out while the first holder sleeps, and has signed out.
    leaves: bool = false,
    left: bool = false,
    /// A user signs in while the first holder sleeps inside its save, and has signed in. How often
    /// that sign-in wrote its token into the lock file, the last time with its own temporary file
    /// reserved.
    joins: bool = false,
    joined: bool = false,
    joiner_stamps: u32 = 0,
    /// The sign-in itself sleeps past its lease, while another process refreshes the old login.
    joiner_late: bool = false,
    joiner_sleeps: bool = false,
    /// The first holder sleeps inside its release of the lock, and wakes while the process that
    /// broke the lock is at the issuer and another one waits.
    releases: bool = false,
    /// Draws the pauses, so a seed's other choices stay.
    sleeps: std.Random.DefaultPrng,
    /// The login file as the last sync of the home left it, which a power loss brings back.
    durable: ?[]const u8 = null,
    failure: ?[]const u8 = null,
    failure_buf: [512]u8 = undefined,
    trace: bool,

    fn fail(w: *World, comptime fmt: []const u8, args: anytype) void {
        if (w.failure != null) return;
        w.failure = std.fmt.bufPrint(&w.failure_buf, fmt, args) catch "a failure too long to print";
        assert(w.failure.?.len > 0);
    }

    fn note(w: *World, comptime fmt: []const u8, args: anytype) void {
        if (w.trace) std.debug.print(
            "{d:>7} ms  " ++ fmt ++ "\n",
            .{w.nowMs() - epochMs(w)} ++ args,
        );
    }

    fn nowMs(w: *World) i64 {
        return Io.Clock.real.now(w.sim.io()).toMilliseconds();
    }

    fn epochMs(w: *World) i64 {
        const elapsed: i64 = @intCast(@divTrunc(w.sim.elapsed().nanoseconds, std.time.ns_per_ms));
        // The run's clock never runs backwards.
        assert(elapsed >= 0);
        const epoch = w.nowMs() - elapsed;
        assert(epoch <= w.nowMs());
        return epoch;
    }

    /// The gateway: whether it accepts `access` now.
    fn accepts(w: *World, access: []const u8) bool {
        // The saved login's token is the first one issued.
        assert(w.issued.items.len > 0);
        assert(access.len > 0);
        for (w.issued.items) |t| if (std.mem.eql(
            u8,
            t.access,
            access,
        )) return w.nowMs() < t.expires_ms;
        return false;
    }

    /// Whether a crash, or a refusal of a token whose successor was lost, excuses a missing login.
    fn excused(w: *World) bool {
        return w.crashes != 0 or w.refused_lost or w.raced or w.leaves or w.joins;
    }

    /// Whether the process that redeemed the newest login saved it for certain. The login's refresh
    /// token is unspent then, so the issuer refuses no owner of the lock, and no process may
    /// delete it. Only one that slept between its check of the lock and the deletion still can.
    fn savedNewest(w: *World) bool {
        if (w.crashes != 0 or w.leaves or w.joins or w.issued.items.len == 1) return false;
        for (w.procs) |*p| if (p.deleting_at) |at| if (p.pausedSince(at)) return false;
        for (w.procs) |*p| {
            if (p.redeemed.len == 0 or p.rotation != w.issued.items.len - 1) continue;
            for (w.lost.items) |t| if (std.mem.eql(u8, t, p.redeemed)) return false;
            return p.done and !p.pausedSince(p.redeemed_at);
        }
        return false;
    }

    fn isLost(w: *World, refresh: []const u8) bool {
        for (w.lost.items) |t| if (std.mem.eql(u8, t, refresh)) return true;
        // A process that slept during its refresh may have given up on it, or not saved it yet.
        for (w.procs) |*p| if (std.mem.eql(u8, p.redeemed, refresh) and
            p.pausedSince(p.redeemed_at)) return true;
        return false;
    }

    /// Pauses `p`, unless the seed has no pause left.
    fn sleep(w: *World, p: *Proc) void {
        if (w.pauses == w.max_pauses or p.done or p.killed) return;
        if (p.pausedSince(w.elapsedMs())) return;
        const ms = if (w.edge)
            // The holder wakes just as a waiter finds its lock stale.
            24_900 + w.sleeps.random().uintLessThan(u32, 900)
        else if (w.leaves or w.joins)
            // The user signs out or in as the lock goes stale, and the holder wakes later.
            27_000 + w.sleeps.random().uintLessThan(u32, 20_000)
        else if (w.releases)
            // A waiter breaks the lock within two polls of the end of its lease.
            25_500 + w.sleeps.random().uintLessThan(u32, 2500)
        else if (w.sleeps.random().boolean())
            // The sleep ends while the lock's next owner may still run.
            24_000 + w.sleeps.random().uintLessThan(u32, 8000)
        else
            1 + w.sleeps.random().uintLessThan(u32, 60_000);
        w.sim.pause(p.id, ms) catch return w.fail("out of memory", .{});
        p.paused_from = w.elapsedMs();
        p.paused_until = p.paused_from + ms;
        w.pauses += 1;
        totals.pauses += 1;
        w.note("p{d} sleeps for {d} ms", .{ p.id, ms });
    }

    fn elapsedMs(w: *World) i64 {
        return w.nowMs() - w.epochMs();
    }

    fn expired(w: *World, access: []const u8) bool {
        assert(w.issued.items.len > 0);
        assert(access.len > 0);
        for (w.issued.items) |t| if (std.mem.eql(
            u8,
            t.access,
            access,
        )) return w.nowMs() >= t.expires_ms;
        return true;
    }
};

fn sleepMs(io: Io, ms: u64) void {
    assert(ms <= 2 * deadline_ms);
    io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

/// One `zeptos` process: requests with the shared login, each retried once after a 401.
fn run(w: *World, p: *Proc) void {
    const io = w.sim.io();
    const gpa = p.heap.allocator();
    assert(p.requests > 0);
    assert(p.answered == 0);
    sleepMs(io, p.start_ms);
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var issuer = login.claude;
    issuer.token_url = gpa.print(
        "http://127.0.0.1:{d}/v1/oauth/token?p={d}",
        .{ w.port, p.id },
    ) catch return w.fail("out of memory", .{});
    var opened = (login.Login.open(
        gpa,
        io,
        .{ .home = home, .name = "claude.json", .issuer = issuer },
    ) catch |err| return w.fail(
        "p{d} cannot open the login: {s}",
        .{ p.id, @errorName(err) },
    )) orelse {
        if (!w.excused()) w.fail("G4: p{d} found no login with no crash or lost login", .{p.id});
        p.failure = error.SignedOut;
        p.done = true;
        return;
    };
    defer opened.deinit();
    for (0..p.requests) |_| {
        sleepMs(io, w.rng.random().uintLessThan(u64, @as(u64, w.ttl_s) * 1500));
        // Half the requests come from a new `zeptos` process, which reads the login without the
        // lock, as `Login.open` does.
        if (w.rng.random().boolean()) {
            const again = (login.Login.open(
                gpa,
                io,
                .{ .home = home, .name = "claude.json", .issuer = issuer },
            ) catch |err| return w.fail(
                "p{d} cannot open the login: {s}",
                .{ p.id, @errorName(err) },
            )) orelse {
                if (!w.excused()) w.fail(
                    "G4: p{d} found no login with no crash or lost login",
                    .{p.id},
                );
                p.failure = error.SignedOut;
                break;
            };
            opened.deinit();
            opened = again;
        }
        if (w.accepts(opened.access)) {
            p.answered += 1;
            continue;
        }
        w.note("p{d} gets 401", .{p.id});
        p.refreshing = true;
        p.refresh_at = w.elapsedMs();
        p.stamps = 0;
        p.late = false;
        p.refused = false;
        p.deleting_at = null;
        defer p.refreshing = false;
        opened.recover(&client) catch |err| {
            totals.failed += 1;
            w.note("p{d} fails: {s}", .{ p.id, @errorName(err) });
            switch (err) {
                error.SignedOut => signedOut(w, p, &opened),
                error.IssuerUnreachable => if (w.fault == 0 and !p.pausedSince(0)) w.fail(
                    "p{d} found the issuer unreachable with no issuer fault",
                    .{p.id},
                ),
                // Without a stalled issuer or a dead holder's lock file, every holder lets go
                // within a few seconds, well inside `lock_wait_ms`.
                // A holder that sleeps keeps the lock for as long.
                // The lock of a holder that died 30 s before this refresh began is stale already.
                error.LockTimeout => if (w.fault == 0 and w.pauses == 0 and w.think_ms <= 3000 and
                    (w.crashes == 0 or w.crashed_at + 30_000 <= p.refresh_at)) w.fail(
                    "p{d} timed out on the lock with no issuer fault or late crash",
                    .{p.id},
                ),
                error.OutOfMemory => w.fail("out of memory", .{}),
            }
            p.failure = err;
            break;
        };
        totals.recovered += 1;
        // G5: the one resend.
        if (w.accepts(opened.access)) {
            p.answered += 1;
        } else if (!w.expired(opened.access) or w.crashes == 0 and !tokenKnown(w, opened.access)) {
            return w.fail(
                "G5: p{d}'s resend was refused with a token the issuer never issued",
                .{p.id},
            );
        } else {
            p.failure = error.Unauthorized;
            break;
        }
    }
    w.note("p{d} ends ({d} answered)", .{ p.id, p.answered });
    assert(p.answered <= p.requests);
    p.done = true;
}

/// A request that found no login to go on with. A holder that slept past its lease may find that
/// the login saved meanwhile is past its own deadline. The file stays, which the end of the run
/// checks.
fn signedOut(w: *World, p: *Proc, opened: *const login.Login) void {
    if (w.excused()) return;
    if (!p.late) return w.fail("G4: p{d} was signed out with no crash or lost login", .{p.id});
    // It adopts a live one, which its owner saved within 3 s of the rotation.
    const newest = w.issued.items[w.issued.items.len - 1];
    const rotated = newest.expires_ms - @as(i64, w.ttl_s) * 1000;
    if (std.mem.eql(u8, newest.access, opened.access)) return;
    if (p.reread_ms - rotated > 3000 and w.nowMs() + 1000 < newest.expires_ms) w.fail(
        "G4: p{d} was signed out beside the live login {s}",
        .{ p.id, newest.access },
    );
}

fn tokenKnown(w: *World, access: []const u8) bool {
    assert(access.len > 0);
    for (w.issued.items) |t| if (std.mem.eql(u8, t.access, access)) return true;
    return false;
}

/// `zeptos` processes that start every few milliseconds and only read the login, without the
/// lock, as `Login.open` does. Each must read the old login or the new one whole.
fn read(w: *World) void {
    const io = w.sim.io();
    var heap: std.heap.ArenaAllocator = .init(w.arena);
    while (true) {
        sleepMs(io, 1 + w.rng.random().uintLessThan(u64, 50));
        _ = heap.reset(.retain_capacity);
        var opened = (login.Login.open(
            heap.allocator(),
            io,
            .{ .home = home, .name = "claude.json", .issuer = login.claude },
        ) catch |err| return w.fail(
            "a reader cannot open the login: {s}",
            .{@errorName(err)},
        )) orelse {
            if (!w.excused()) w.fail(
                "G4: a reader found no login with no crash or lost login",
                .{},
            );
            return;
        };
        opened.deinit();
    }
}

/// A user who signs out, once a holder sleeps, on a process that can break its lock.
fn leave(w: *World) void {
    while (w.pauses == 0) sleepMs(w.sim.io(), 100);
    signOut(w);
}

fn signOut(w: *World) void {
    const io = w.sim.io();
    var heap: std.heap.ArenaAllocator = .init(w.arena);
    var client: std.http.Client = .{ .allocator = heap.allocator(), .io = io };
    var issuer = login.claude;
    issuer.token_url = heap.allocator().print("http://127.0.0.1:{d}/v1/oauth/token", .{w.port}) catch
        return w.fail("out of memory", .{});
    const source: login.Source = .{ .home = home, .name = "claude.json", .issuer = issuer };
    _ = login.signOut(heap.allocator(), io, &client, source) catch |err|
        return w.note("the sign-out fails: {t}", .{err});
    w.left = true;
    totals.left += 1;
    w.note("the user signed out", .{});
}

/// Pastes the code of a sign-in, with the state from the URL that the sign-in printed.
const Paste = struct {
    interface: Io.Reader,
    printed: *const Io.Writer,

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const paste: *Paste = @alignCast(@fieldParentPtr("interface", r));
        const url = paste.printed.buffered();
        const at = std.mem.find(u8, url, "&state=") orelse return error.EndOfStream;
        // 32 bytes in unpadded base64url.
        const state = url[at + "&state=".len ..][0..43];
        assert(@backingInt(limit) > "code#\n".len + state.len);
        try w.print("code#{s}\n", .{state});
        return "code#\n".len + state.len;
    }
};

/// A user who signs in, once a holder sleeps, on a process that can break its lock.
fn join(w: *World) void {
    const io = w.sim.io();
    while (w.pauses == 0) sleepMs(io, 100);
    var heap: std.heap.ArenaAllocator = .init(w.arena);
    var client: std.http.Client = .{ .allocator = heap.allocator(), .io = io };
    var issuer = login.claude;
    issuer.token_url = heap.allocator().print(
        "http://127.0.0.1:{d}/v1/oauth/token?p=0",
        .{w.port},
    ) catch return w.fail("out of memory", .{});
    const source: login.Source = .{ .home = home, .name = "claude.json", .issuer = issuer };
    var printed: [2048]u8 = undefined;
    var out: Io.Writer = .fixed(&printed);
    var line: [256]u8 = undefined;
    var paste: Paste = .{
        .interface = .{ .vtable = &.{ .stream = Paste.stream }, .buffer = &line, .seek = 0, .end = 0 },
        .printed = &out,
    };
    login.signIn(heap.allocator(), io, &client, source, .{
        .manual = true,
        .browser = false,
        .out = &out,
        .input = &paste.interface,
    }) catch |err| {
        // Holders before it that wait for a slow issuer may outlast its own wait.
        if (err == error.LockTimeout or w.joiner_late)
            return w.note("the sign-in fails: {t}", .{err});
        return w.fail("G4: a sign-in beside a holder that slept fails: {t}", .{err});
    };
    w.joined = true;
    totals.joined += 1;
    w.note("the user signed in", .{});
}

/// The issuer: accepts connections and answers each in its own task.
fn issue(w: *World, server: *Io.net.Server) void {
    const io = w.sim.io();
    while (true) {
        const stream = server.accept(io) catch return;
        _ = io.concurrent(
            answer,
            .{ w, stream },
        ) catch return w.fail("the issuer cannot start a task", .{});
    }
}

fn answer(w: *World, stream: Io.net.Stream) void {
    const io = w.sim.io();
    defer stream.close(io);
    var in_buffer: [8192]u8 = undefined;
    var out_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    var writer = stream.writer(io, &out_buffer);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = server.receiveHead() catch return;
    if (std.mem.endsWith(u8, request.head.target, "/revoke")) {
        request.respond("", .{ .status = .ok, .keep_alive = false }) catch {};
        return;
    }
    const query = std.mem.findScalar(u8, request.head.target, '=') orelse
        return w.fail("the issuer read a path without a process", .{});
    const id = std.fmt.parseInt(u32, request.head.target[query + 1 ..], 10) catch
        return w.fail("the issuer read a path without a process", .{});
    if (id == 0) return grant(w, &request);
    const p = &w.procs[id - 1];
    var body_buffer: [1024]u8 = undefined;
    const body_reader = request.readerExpectContinue(&body_buffer) catch return;
    var body: [2048]u8 = undefined;
    const n = body_reader.readSliceShort(&body) catch return;
    const Body = struct { refresh_token: []const u8 };
    // The world's arena, since the issuer's tasks are killed with the run.
    const parsed = std.json.parseFromSlice(
        Body,
        w.arena,
        body[0..n],
        .{ .ignore_unknown_fields = true },
    ) catch return w.fail("the issuer read a refresh body it cannot parse", .{});
    arrive(w, p);
    defer p.posted_at = null;
    sleepMs(io, w.rng.random().uintLessThan(u64, w.think_ms));
    // In an edge seed, a refresh that came late is answered right after the lock's next owner
    // redeemed the same token, so its process reads the refusal while that owner saves the login.
    if (w.edge and p.late) for (0..1200) |_| {
        if (!std.mem.eql(u8, parsed.value.refresh_token, w.newest_refresh)) break;
        sleepMs(io, 5);
    };
    const roll = w.rng.random().int(u8);
    // Five faults share `fault`: three before the rotation, two after it.
    const share = w.fault / 5;
    if (roll < share) {
        // Holds the connection open past the run, as a stalled issuer does.
        w.note("issuer never answers", .{});
        sleepMs(io, 2 * deadline_ms);
        return;
    }
    if (roll < share * 2) {
        w.note("issuer closes without an answer", .{});
        return;
    }
    if (roll < share * 3) {
        request.respond("", .{ .status = .internal_server_error, .keep_alive = false }) catch {};
        return;
    }
    // The parsed text may lie in `body`, which ends with this task.
    const redeemed = w.arena.dupe(u8, parsed.value.refresh_token) catch
        return w.fail("out of memory", .{});
    if (!std.mem.eql(u8, redeemed, w.newest_refresh)) {
        // G3: a spent refresh token reaches the issuer only after a crash or a lost reply or
        // save lost its successor.
        totals.late += @intFromBool(p.late);
        if (w.crashes == 0 and !w.raced and !p.late and !w.isLost(redeemed)) w.fail(
            "G3: the issuer saw the spent refresh token {s} with no crash and its successor saved",
            .{redeemed},
        );
        totals.refused += 1;
        p.refused = true;
        if (w.isLost(redeemed)) w.refused_lost = true;
        w.note("issuer refuses spent {s}", .{redeemed});
        request.respond(
            "{\"error\":\"invalid_grant\"}",
            .{ .status = .bad_request, .keep_alive = false },
        ) catch {};
        return;
    }
    p.redeemed = redeemed;
    p.redeemed_at = p.refresh_at;
    // G1, G2: the newest access token is redeemed again only once it has expired.
    const newest = w.issued.items[w.issued.items.len - 1];
    if (w.nowMs() < newest.expires_ms and w.crashes == 0) w.fail(
        "G1: the issuer redeemed while {s} was live",
        .{newest.access},
    );
    const k = w.issued.items.len;
    assert(k > 0);
    p.rotation = k;
    const access = w.arena.print("access-{d}", .{k}) catch return w.fail("out of memory", .{});
    w.newest_refresh = w.arena.print("refresh-{d}", .{k}) catch return w.fail("out of memory", .{});
    w.issued.append(
        w.arena,
        .{ .access = access, .expires_ms = w.nowMs() + @as(i64, w.ttl_s) * 1000 },
    ) catch return w.fail("out of memory", .{});
    assert(w.issued.items.len == k + 1);
    totals.rotations += 1;
    w.note("issuer rotates to {s}", .{access});
    // A holder that slept is refused meanwhile, so it reads the login that this reply replaces.
    if (w.edge) for (w.procs) |*q| if (q.late and q.posted_at != null) sleepMs(io, 800);
    const replied = loseRotation(w, .{
        .by = p,
        .redeemed = redeemed,
        .access = access,
        .stall = roll >= share * 4,
        .lost = roll < w.fault,
    });
    if (!replied) return;
    var json: [256]u8 = undefined;
    const text = std.fmt.bufPrint(
        &json,
        "{{\"access_token\":\"{s}\",\"refresh_token\":\"{s}\",\"expires_in\":{d}}}",
        .{ access, w.newest_refresh, w.ttl_s },
    ) catch unreachable;
    request.respond(text, .{ .status = .ok, .keep_alive = false }) catch {};
}

/// Answers a sign-in with a login that outlives the run. It stands beside the saved login, whose
/// refresh token still redeems.
fn grant(w: *World, request: *std.http.Server.Request) void {
    w.issued.insert(w.arena, 0, .{
        .access = joined_access,
        .expires_ms = w.nowMs() + std.time.ms_per_hour,
    }) catch return w.fail("out of memory", .{});
    const text = "{\"access_token\":\"" ++ joined_access ++ "\",\"refresh_token\":" ++
        "\"refresh-joined\",\"expires_in\":3600,\"scope\":\"user:profile user:inference\"}";
    request.respond(text, .{ .status = .ok, .keep_alive = false }) catch {};
}

/// Notes when a process opens its lock file to check it, and when it writes its token there, the
/// only write of 32 bytes.
fn moved(ctx: *anyopaque, process: u32, kind: sim_io.Move, bytes: []const u8) void {
    const w: *World = @ptrCast(@alignCast(ctx));
    if (kind == .sync) {
        w.durable = readLogin(w) catch return w.fail("out of memory", .{});
        return;
    }
    const saving = kind == .write and std.mem.startsWith(u8, bytes, "{\"version\"");
    const stamping = kind == .write and bytes.len == 32;
    if (w.joins and process == user_process and (saving or stamping)) {
        w.joiner_stamps += @intFromBool(stamping);
        // The sign-in holds the lock and has reserved its file, so the holder wakes beside it,
        // while the sign-in itself may sleep for much less than its lease. One that sleeps for
        // longer does so before its last check of the lock, since no check can follow the rename.
        const now = if (w.joiner_late) saving else w.joiner_stamps == 2 or
            saving and w.sleeps.random().boolean();
        if (now) for (w.procs) |*p| if (p.pausedSince(w.elapsedMs())) {
            w.note("p{d} wakes beside the sign-in", .{p.id});
            w.sim.pause(p.id, 1) catch return w.fail("out of memory", .{});
            const ms = if (w.joiner_late) 60_000 else 1 + w.sleeps.random().uintLessThan(u32, 1000);
            w.sim.pause(process, ms) catch return w.fail("out of memory", .{});
            w.joiner_sleeps = w.joiner_late;
            p.paused_until = w.elapsedMs() + 1;
        };
        return;
    }
    if (process == 0 or process > w.procs.len) return;
    const p = &w.procs[process - 1];
    if (kind == .open) {
        // The holder opens it once more to unlock, after its second write.
        const lock = std.mem.endsWith(u8, bytes, ".node-lock");
        if (lock and p.stamps < 2) p.checked_at = w.elapsedMs();
        // The save wrote the third token, so this holder is about to let its lock go.
        if (lock and w.releases and p.stamps == 3 and process != w.sim.unlocked) w.sleep(p);
        if (lock and p.refused and p.deleting_at == null) p.deleting_at = w.elapsedMs();
        const login_file = std.mem.endsWith(u8, bytes, "claude.json");
        if (login_file and p.refused and p.deleting_at == null) p.reread_ms = w.nowMs();
        // A refused holder that lost its lock sleeps with the old login open, while the lock's
        // owner saves the next one.
        if (login_file and p.refused and p.late and p.deleting_at == null) {
            w.max_pauses = w.pauses + 1;
            w.note("p{d} reads the login again after its refusal", .{p.id});
            w.sleep(p);
        }
        return;
    }
    // The save then removes other temporary files, checks its lock with a last write, and renames.
    if (w.leaves and saving or w.joins and saving and w.sleeps.random().boolean()) return w.sleep(p);
    if (!stamping) return;
    p.token = bytes[0..32].*;
    p.stamps += 1;
    if (w.joins) return if (p.stamps == 3) w.sleep(p);
    // The two moments that matter to a lease: with the lock just taken, and with it checked.
    const odds: u32 = if (w.edge and p.stamps == w.edge_stamp and process != w.sim.unlocked) 1 else 6;
    if (w.sleeps.random().uintLessThan(u32, odds) == 0) w.sleep(p);
}

/// The bytes of the login file, in the world's arena, or null when there is none.
fn readLogin(w: *World) error{OutOfMemory}!?[]const u8 {
    const real = w.sim.backing.io();
    var dir = Io.Dir.cwd().openDir(real, home, .{}) catch return null;
    defer dir.close(real);
    const bytes = dir.readFileAlloc(real, "claude.json", w.arena, .limited(16_384)) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    assert(bytes.len > 0);
    return bytes;
}

/// How long a refresh that reached the issuer is there for certain. The client gives up on it
/// `issuer_wait_ms` after it began to connect, up to 2 s before the request arrives.
const call_ms = login.issuer_wait_ms - 2000;

/// Records that a refresh of `p` reached the issuer. G6: no other live process has one there.
fn arrive(w: *World, p: *Proc) void {
    const now = w.elapsedMs();
    p.posted_at = now;
    p.late = p.sleptPastCheck();
    // The sign-in wakes while another process, which broke its lock, waits for the issuer.
    if (w.joiner_sleeps) {
        w.joiner_sleeps = false;
        w.sim.pause(user_process, 1) catch return w.fail("out of memory", .{});
    }
    // The first write takes the lock and the second one checks it.
    if (p.stamps < 2) w.fail("G6: p{d}'s refresh reached the issuer with its lock unchecked", .{p.id});
    for (w.procs) |*q| {
        const since = q.posted_at orelse continue;
        if (q == p or q.killed or now - since >= call_ms) continue;
        if (p.late or q.late) {
            w.raced = true;
            continue;
        }
        w.fail("G6: p{d}'s refresh reached the issuer beside p{d}'s", .{ p.id, q.id });
    }
}

/// The faults after a rotation: the reply lost, closed now or held past the run, or the reply's
/// save made to fail. Records `redeemed` as lost either way. False when no reply goes out.
fn loseRotation(w: *World, options: struct {
    by: *const Proc,
    redeemed: []const u8,
    access: []const u8,
    stall: bool,
    lost: bool,
}) bool {
    std.debug.assert(options.redeemed.len > 0);
    std.debug.assert(options.access.len > 0);
    const io = w.sim.io();
    if (options.lost) {
        w.lost.append(w.arena, options.redeemed) catch w.fail("out of memory", .{});
        totals.lost += 1;
        w.note("issuer loses the reply for {s}", .{options.redeemed});
        if (options.stall) sleepMs(io, 2 * deadline_ms);
        return false;
    }
    if (w.rng.random().int(u8) >= w.save_fault) return true;
    // The temporary file the holder reserved for this reply goes, so its save fails.
    var path: [160]u8 = undefined;
    const tmp = std.fmt.bufPrint(&path, "{s}/claude.json.{s}.tmp", .{
        home,
        &options.by.token,
    }) catch {
        w.fail("the home path is too long", .{});
        return false;
    };
    Io.Dir.cwd().deleteFile(io, tmp) catch |err| {
        // A holder that slept through its call gave up on it.
        if (options.by.pausedSince(options.by.refresh_at)) return true;
        w.fail("the issuer found no reserved save for {s}: {s}", .{
            options.redeemed,
            @errorName(err),
        });
        return false;
    };
    w.lost.append(w.arena, options.redeemed) catch w.fail("out of memory", .{});
    totals.lost += 1;
    w.note("issuer fails the save of {s}", .{options.access});
    return true;
}

fn runSeed(gpa: std.mem.Allocator, real_io: Io, seed: u64, trace: bool) !?[]const u8 {
    Io.Dir.cwd().deleteTree(real_io, home) catch {};
    try Io.Dir.cwd().createDirPath(real_io, home);

    var sim: Sim = undefined;
    sim.init(gpa, seed);
    defer sim.deinit();
    var rng: std.Random.DefaultPrng = .init(seed ^ 0x9e3779b97f4a7c15);
    const random = rng.random();
    sim.preempt = random.uintAtMost(u8, 160);
    sim.stall_ms = random.uintAtMost(u32, 200);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var procs_buf: [max_procs]Proc = undefined;
    const count = 2 + random.uintLessThan(u32, max_procs - 1);
    for (procs_buf[0..count], 0..) |*p, i| p.* = .{
        .id = @intCast(i + 1),
        // A process that crashes holding Node's lock file stops refreshes until the file is 25 s
        // old, so some processes start after that to reach a login a crash left behind.
        .start_ms = if (random.uintLessThan(u8, 3) == 0) 30_000 + random.uintLessThan(
            u32,
            60_000,
        ) else random.uintLessThan(u32, 2000),
        .requests = 1 + random.uintLessThan(u32, 4),
        .heap = .init(gpa),
    };
    const procs = procs_buf[0..count];
    defer for (procs) |*p| p.heap.deinit();
    assert(procs.len >= 2);
    assert(procs.len <= max_procs);

    var w: World = .{
        .gpa = gpa,
        .sim = &sim,
        .rng = .init(seed +% 1),
        .sleeps = .init(seed ^ 0x51ee_9e25),
        .procs = procs,
        .newest_refresh = "refresh-0",
        .arena = arena,
        .ttl_s = 5 + random.uintLessThan(u32, 30),
        .fault = if (random.boolean()) 0 else random.uintAtMost(u8, 60),
        .save_fault = if (random.uintLessThan(u8, 3) == 0) random.uintAtMost(u8, 80) else 0,
        .trace = trace,
    };
    sim.moved = .{ .ctx = &w, .call = moved };
    const io = sim.io();
    // The saved login: its access token has expired, so the first request of each process
    // meets a 401.
    try w.issued.append(arena, .{ .access = "access-0", .expires_ms = w.nowMs() - 1 });
    {
        var dir = try Io.Dir.cwd().openDir(real_io, home, .{});
        defer dir.close(real_io);
        try dir.writeFile(real_io, .{ .sub_path = "claude.json", .data = try arena.print(
            "{{\"version\":1,\"access_token\":\"access-0\",\"refresh_token\":\"refresh-0\"," ++
                "\"expires_at_ms\":{d},\"account_id\":null}}",
            .{w.nowMs() - 1},
        ) });
    }

    w.durable = try readLogin(&w);

    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    sim.spawning = issuer_process;
    var server = address.listen(io, .{}) catch |err| {
        sim.spawning = 0;
        return err;
    };
    sim.spawning = 0;
    w.port = server.socket.address.getPort();
    _ = try sim.spawnProcess(issuer_process, issue, .{ &w, &server });
    for (procs) |*p| p.future = try sim.spawnProcess(p.id, run, .{ &w, p });
    _ = try sim.spawnProcess(reader_process, read, .{&w});

    if (w.sleeps.random().boolean()) w.max_pauses = 1 + w.sleeps.random().uintLessThan(u32, 3);
    if (w.sleeps.random().boolean()) {
        sim.unlocked = 1 + w.sleeps.random().uintLessThan(u32, count);
        // A slow issuer keeps a holder there for longer beside the one that can break its lock.
        if (w.sleeps.random().boolean()) w.think_ms = 12_000;
        // Slow file calls on both sides of the moment when the lock goes stale.
        w.edge = w.max_pauses > 0 and w.sleeps.random().boolean();
        if (w.edge and w.sleeps.random().boolean()) w.edge_stamp = 2;
        if (w.edge) sim.stall_ms = 400;
        if (w.edge) sim.preempt = 160;
    }
    // Its own draw, so the other seeds stay as they are.
    var leaving: std.Random.DefaultPrng = .init(seed ^ 0x51e_0a7);
    w.leaves = leaving.random().uintLessThan(u32, 10) == 0;
    w.joins = !w.leaves and leaving.random().uintLessThan(u32, 10) == 0;
    if (w.leaves or w.joins) {
        w.edge = false;
        w.joiner_late = w.joins and leaving.random().uintLessThan(u32, 3) == 0;
        w.max_pauses = 1;
        sim.unlocked = user_process;
        if (w.leaves) _ = try sim.spawnProcess(user_process, leave, .{&w});
        if (w.joins) _ = try sim.spawnProcess(user_process, join, .{&w});
    }
    w.releases = !w.leaves and !w.joins and procs.len > 2 and
        leaving.random().uintLessThan(u32, 10) == 0;
    if (w.releases) {
        w.edge = false;
        w.max_pauses = 1;
        // The holder saves a login that expires during its sleep, so each waiter redeems.
        w.fault = 0;
        w.save_fault = 0;
        w.ttl_s = 5 + leaving.random().uintLessThan(u32, 15);
        w.think_ms = 3000;
        sim.unlocked = 2;
        for (procs, 0..) |*p, i| p.start_ms = @intCast(i * 100);
    }
    const max_crashes = random.uintAtMost(u32, 2);
    while (true) {
        sleepMs(io, 1 + random.uintLessThan(u32, 500));
        var live: u32 = 0;
        for (procs) |p| if (!p.done and !p.killed) {
            live += 1;
        };
        if (live == 0 or w.failure != null) break;
        if (sim.elapsed().nanoseconds > deadline_ms * std.time.ns_per_ms) {
            for (procs) |p| if (!p.done and !p.killed) w.fail(
                "G5: p{d} has not ended after {d} s",
                .{ p.id, deadline_ms / 1000 },
            );
            break;
        }
        const drowsy = &procs[w.sleeps.random().uintLessThan(u64, procs.len)];
        const odds: u32 = if (drowsy.refreshing) 4 else 40;
        const drowse = w.sleeps.random().uintLessThan(u32, odds) == 0;
        if (drowse and !w.joins and !w.releases) w.sleep(drowsy);
        if (w.crashes < max_crashes and random.uintLessThan(u32, 20) == 0) {
            const p = &procs[random.uintLessThan(u64, procs.len)];
            if (!p.done and !p.killed) {
                sim.killProcess(p.id);
                p.killed = true;
                w.crashes += 1;
                w.crashed_at = w.elapsedMs();
                totals.crashes += 1;
                w.note("p{d} crashes", .{p.id});
            }
        }
    }
    for (procs) |*p| if (!p.killed) {
        if (Sim.finished(p.future.?)) p.future.?.await(io) else sim.killProcess(p.id);
    };
    // A user signs out of a login that a process deleted, since the issuer refused it.
    const signed_out = w.crashes == 0 and !w.leaves and !w.joins and try readLogin(&w) == null;
    if (signed_out and w.failure == null) signOut(&w);
    sim.killProcess(issuer_process);
    sim.killProcess(reader_process);
    if (w.leaves or w.joins) sim.killProcess(user_process);

    // A user who did not finish may stand between a rename and its sync, as a killed process may.
    if (w.failure == null and w.crashes == 0 and (!w.leaves or w.left) and w.joins == w.joined) {
        // A login that the issuer refused may come back, since it is refused again.
        if (try readLogin(&w)) |saved| {
            if (!std.mem.eql(u8, saved, w.durable orelse "nothing")) w.fail(
                "G4: a power loss would bring back {s} for {s}",
                .{ w.durable orelse "nothing", saved },
            );
        } else if (w.left and w.durable != null) w.fail(
            "G4: a power loss would bring the login back after a sign-out",
            .{},
        );
    }
    if (w.failure == null and w.left) {
        var dir = try Io.Dir.cwd().openDir(real_io, home, .{});
        defer dir.close(real_io);
        if (dir.access(real_io, "claude.json", .{})) |_| w.fail(
            "G4: the login is back after a sign-out",
            .{},
        ) else |_| {}
    }
    if (w.failure == null and w.joined) {
        var dir = try Io.Dir.cwd().openDir(real_io, home, .{});
        defer dir.close(real_io);
        var buffer: [512]u8 = undefined;
        const saved = dir.readFile(real_io, "claude.json", &buffer) catch "nothing";
        if (std.mem.find(u8, saved, joined_access) == null) w.fail(
            "G4: a sign-in's login is gone, and the file holds {s}",
            .{saved},
        );
    }
    if (w.failure == null and (!w.excused() or w.savedNewest())) {
        // G4: the login is still saved.
        var dir = try Io.Dir.cwd().openDir(real_io, home, .{});
        defer dir.close(real_io);
        if (dir.access(real_io, "claude.json", .{})) |_| {} else |_| w.fail(
            "G4: the login is gone after a run that saved it with no crash or lost login",
            .{},
        );
    }
    if (w.failure) |f| return try gpa.dupe(u8, f);
    return null;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const seeds = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 500;
    const flag = if (args.len > 3) args[3] else "";
    const survey = std.mem.eql(u8, flag, "--survey");
    var path: [96]u8 = undefined;
    home = sim_io.scratch(init.io, &path, "login");
    defer Io.Dir.cwd().deleteTree(init.io, home) catch {};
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
                "login sim: seed {d} failed: {s}\n  replay: zig build sim -Dsim=login -Dseed={d}\n",
                .{ seed, f, seed },
            );
            if (!survey) std.process.exit(1);
            safe.allocator().free(f);
        }
        if (safe.deinit() != 0) {
            failures += 1;
            std.debug.print("login sim: seed {d} leaked memory\n", .{seed});
            if (!survey) std.process.exit(1);
        }
    }
    std.debug.print(
        "login sim: {d} seeds from {d}, {d} failures ({d} rotations, {d} spent refresh tokens " ++
            "refused, {d} recoveries, {d} failed recoveries, {d} crashes, {d} lost logins, " ++
            "{d} pauses, {d} refreshes after one, {d} sign-outs, {d} sign-ins)\n",
        .{
            seeds,
            first,
            failures,
            totals.rotations,
            totals.refused,
            totals.recovered,
            totals.failed,
            totals.crashes,
            totals.lost,
            totals.pauses,
            totals.late,
            totals.left,
            totals.joined,
        },
    );
    if (failures != 0) std.process.exit(1);
}
