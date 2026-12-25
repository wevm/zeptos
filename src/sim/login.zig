//! Deterministic simulation of the shared subscription login (`src/host/login.zig`,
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
//! Everything runs on the sim's `std.Io` (`src/sim/io.zig`), so every file and socket call is a
//! point where another process may run first, and token lifetimes and the lock waits pass in
//! virtual time. A seeded crash kills a process at any of those calls, including between a redeem
//! and its save.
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
//! [--trace | --survey], as `src/sim/tree.zig`.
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
    /// Out of 256, how often the issuer answers 500, closes without an answer, or never answers,
    /// before or after it rotates.
    fault: u8,
    /// Out of 256, how often the issuer deletes the reply's temporary file before it answers.
    save_fault: u8,
    /// Refresh tokens the issuer redeemed whose successor no process saved, in `arena`.
    lost: std.ArrayList([]const u8) = .empty,
    /// The issuer refused a spent refresh token whose successor was lost, which revokes the login.
    refused_lost: bool = false,
    crashes: u32 = 0,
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
        return w.crashes != 0 or w.refused_lost;
    }

    fn isLost(w: *World, refresh: []const u8) bool {
        for (w.lost.items) |t| if (std.mem.eql(u8, t, refresh)) return true;
        return false;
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
        "http://127.0.0.1:{d}/v1/oauth/token",
        .{w.port},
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
        opened.recover(&client) catch |err| {
            totals.failed += 1;
            w.note("p{d} fails: {s}", .{ p.id, @errorName(err) });
            switch (err) {
                error.SignedOut => if (!w.excused()) w.fail(
                    "G4: p{d} was signed out with no crash or lost login",
                    .{p.id},
                ),
                error.IssuerUnreachable => if (w.fault == 0) w.fail(
                    "p{d} found the issuer unreachable with no issuer fault",
                    .{p.id},
                ),
                // Without a stalled issuer or a dead holder's lock file, every holder lets go
                // within a few seconds, well inside `lock_wait_ms`.
                error.LockTimeout => if (w.fault == 0 and w.crashes == 0) w.fail(
                    "p{d} timed out on the lock with no issuer fault or crash",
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
    sleepMs(io, w.rng.random().uintLessThan(u64, 3000));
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
    const redeemed = parsed.value.refresh_token;
    if (!std.mem.eql(u8, redeemed, w.newest_refresh)) {
        // G3: a spent refresh token reaches the issuer only after a crash or a lost reply or
        // save lost its successor.
        if (w.crashes == 0 and !w.isLost(redeemed)) w.fail(
            "G3: the issuer saw the spent refresh token {s} with no crash and its successor saved",
            .{redeemed},
        );
        totals.refused += 1;
        if (w.isLost(redeemed)) w.refused_lost = true;
        w.note("issuer refuses spent {s}", .{redeemed});
        request.respond(
            "{\"error\":\"invalid_grant\"}",
            .{ .status = .bad_request, .keep_alive = false },
        ) catch {};
        return;
    }
    // G1, G2: the newest access token is redeemed again only once it has expired.
    const newest = w.issued.items[w.issued.items.len - 1];
    if (w.nowMs() < newest.expires_ms and w.crashes == 0) w.fail(
        "G1: the issuer redeemed while {s} was live",
        .{newest.access},
    );
    const k = w.issued.items.len;
    assert(k > 0);
    const access = w.arena.print("access-{d}", .{k}) catch return w.fail("out of memory", .{});
    w.newest_refresh = w.arena.print("refresh-{d}", .{k}) catch return w.fail("out of memory", .{});
    w.issued.append(
        w.arena,
        .{ .access = access, .expires_ms = w.nowMs() + @as(i64, w.ttl_s) * 1000 },
    ) catch return w.fail("out of memory", .{});
    assert(w.issued.items.len == k + 1);
    totals.rotations += 1;
    w.note("issuer rotates to {s}", .{access});
    const replied = loseRotation(w, .{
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

/// The faults after a rotation: the reply lost, closed now or held past the run, or the reply's
/// save made to fail. Records `redeemed` as lost either way. False when no reply goes out.
fn loseRotation(w: *World, options: struct {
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
    var path: [128]u8 = undefined;
    const tmp = std.fmt.bufPrint(&path, "{s}/claude.json.tmp", .{home}) catch {
        w.fail("the home path is too long", .{});
        return false;
    };
    Io.Dir.cwd().deleteFile(io, tmp) catch |err| {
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
        .procs = procs,
        .newest_refresh = "refresh-0",
        .arena = arena,
        .ttl_s = 5 + random.uintLessThan(u32, 30),
        .fault = if (random.boolean()) 0 else random.uintAtMost(u8, 60),
        .save_fault = if (random.uintLessThan(u8, 3) == 0) random.uintAtMost(u8, 80) else 0,
        .trace = trace,
    };
    const io = sim.io();
    // The saved login: its access token has expired, so the first request of each process
    // meets a 401.
    try w.issued.append(arena, .{ .access = "access-0", .expires_ms = w.nowMs() - 1 });
    {
        var dir = try Io.Dir.cwd().openDir(real_io, home, .{});
        defer dir.close(real_io);
        try login.save(
            real_io,
            dir,
            "claude.json",
            .{
                .access_token = "access-0",
                .refresh_token = "refresh-0",
                .expires_at_ms = w.nowMs() - 1,
            },
        );
    }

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
        if (w.crashes < max_crashes and random.uintLessThan(u32, 20) == 0) {
            const p = &procs[random.uintLessThan(u64, procs.len)];
            if (!p.done and !p.killed) {
                sim.killProcess(p.id);
                p.killed = true;
                w.crashes += 1;
                totals.crashes += 1;
                w.note("p{d} crashes", .{p.id});
            }
        }
    }
    for (procs) |*p| if (!p.killed) {
        if (Sim.finished(p.future.?)) p.future.?.await(io) else sim.killProcess(p.id);
    };
    sim.killProcess(issuer_process);
    sim.killProcess(reader_process);

    if (w.failure == null and !w.excused()) {
        // G4: the login is still saved.
        var dir = try Io.Dir.cwd().openDir(real_io, home, .{});
        defer dir.close(real_io);
        if (dir.access(real_io, "claude.json", .{})) |_| {} else |_| w.fail(
            "G4: the login is gone after a run with no crash or lost login",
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
            "refused, {d} recoveries, {d} failed recoveries, {d} crashes, {d} lost logins)\n",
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
        },
    );
    if (failures != 0) std.process.exit(1);
}
