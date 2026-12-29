//! Deterministic simulation of brains and `zeptos hand` (`src/host/hand_server.zig`, with its
//! decisions in `src/hand/server.zig`) across dropped connections, lost frames, slow links, hand
//! restarts, brain restarts, a second brain, and cancels, one seed per run.
//!
//! The hand is the real `hand_server.serve` on a loopback listener, with a real workspace under
//! `/tmp/zeptos-sim-hands-*`. Brains reach it through a seeded proxy that forwards each chunk it reads
//! after a seeded delay, and that may cut the link after forwarding a seeded prefix of a chunk:
//! none of it (a frame lost before it reached the hand, or a reply or an ack lost on the way
//! back), part of it (a frame cut in the middle), or all of it. A hand restart kills the hand's
//! process and starts a new one with a new `runtime_id` and nothing kept. One cut in three towards
//! the brain is a hand that dies while it sends. Each call `x` is an
//! `Edit` that puts `run;` before the line `END` of its own file `calls/x.txt`, so a call that ran
//! twice leaves two, and its reply names the file, so a reply read for another call shows.
//!
//! Each seed runs one of two brains:
//! - **Client.** The real brain, `Hand` in `src/host/hand.zig`: `Hand.dial`, then `Hand.request`
//!   for each call, from one to four callers at once, which decides each move with `core.hands`
//!   (`specs/011-hands`) and dials again after a drop. A crashed brain's calls in flight end
//!   interrupted, as `specs/006-journal` reads them, and the next brain goes on with the calls not
//!   yet sent, as a resumed session does. A second brain may dial the same hand while the first
//!   runs. Half of these brains hold a lazy hand (`Hand.lazy`), which dials with its first call and
//!   parks while the callers pause between calls.
//! - **Frames.** A brain that writes `request`, `ack`, `resume`, and `CancelCall` frames with
//!   `core.hands`, as a journaled drive loop would: it records a call as sent before it writes the
//!   request (`specs/011-hands`, H2), and a new brain resumes each call it sent and has no outcome
//!   for, or sends its request again under the same id. It never restarts the hand, since it keeps
//!   no runtime to compare.
//!
//! Everything runs on the sim's `std.Io` (`src/sim/io.zig`), so the tasks interleave by seed.
//! Cells run in a Zembed sandbox, which the sim does not link, so no cell or callback runs here.
//!
//! Checks, after the last brain ends:
//! - **At most once.** No file holds `run;` twice.
//! - **A value is the call's own, and it ran.** A call answered with a value has its `run;`,
//!   and its reply names its own file.
//! - **Not received means it never runs.** A call answered `NOT_RECEIVED`, or that the brain
//!   never sent, has no `run;`.
//! - **One reply per id.** Every reply a frames brain read for one id has the same bytes.
//! - **A parked hand costs no call.** In a run of real brains without a cut, a crash, a restart, a
//!   long silence, or a slow link, every call sent is answered with its value. The hand serves one
//!   brain at a time, so on a delayed link a brain may wait out its handshake behind the other.
//!   That call ends not received, and it never runs.
//! - **Every call ends.** Each call sent ends with a value, `NOT_RECEIVED`, a cancel, or an
//!   unknown outcome within 30 minutes of virtual time, and every allocation was freed.
//!
//! Usage: hands_sim [first_seed] [count] [--trace | --survey], as `src/sim/tree.zig`.
const std = @import("std");
const core = @import("core");
const host = @import("host");
const hand_server = host.hand_server;
const Workspace = host.workspace.Workspace;
const Hand = host.hand.Hand;
const sim_io = @import("io.zig");
const Sim = sim_io.Sim;

const Io = std.Io;
const assert = std.debug.assert;

const max_calls = 12;
const deadline_ms = 30 * 60_000;
/// Hand lives are processes `hand_process + life`.
const hand_process = 100;
const proxy_process = 90;
const intruder_process = 300;
/// The frames brain's `CancelCall` for call `x` has request id `cancel_base + x`.
const cancel_base = 1000;
/// The run's directory, from `scratch`, and the workspace and file inside it.
var root: []const u8 = undefined;
var ws_path: []const u8 = undefined;
var log_path: []const u8 = undefined;
const not_received = core.hands.not_received;
const call_cancelled = hand_server.call_cancelled;

const Call = struct {
    phase: enum { new, sent, value, not_received, cancelled, unknown } = .new,
    /// The bytes of the first reply read, in the world's arena.
    reply: ?[]const u8 = null,
};

/// What the runs covered, summed over seeds for the summary line.
var totals: struct {
    calls: u64 = 0,
    resumes: u64 = 0,
    resends: u64 = 0,
    not_received: u64 = 0,
    unknown: u64 = 0,
    cancelled: u64 = 0,
    crashes: u64 = 0,
    cuts: u64 = 0,
    restarts: u64 = 0,
    intruders: u64 = 0,
    parks: u64 = 0,
} = .{};

const World = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    sim: *Sim,
    rng: std.Random.DefaultPrng,
    client: bool,
    /// The port brains dial, the proxy's, and the port of the hand's current life.
    proxy_port: u16 = 0,
    hand_port: u16 = 0,
    /// The calls of the first brain and its restarts. Frames call `x` has request id `x + 2`,
    /// and id 1 is each frames brain's opening `Read`.
    calls: []Call,
    /// The second brain's calls, whose files follow the first brain's.
    intruder: []Call,
    /// What the hand allocates, freed with the run, since the run ends the hand as a crash does.
    hand_heap: std.mem.Allocator,
    life: u32 = 0,
    /// The proxy cuts one chunk in `cut_odds`, at most `cuts_left` more times, and delays each
    /// chunk up to `slow_ms`.
    cut_odds: u32,
    cuts_left: u32,
    slow_ms: u32,
    /// One chunk in 40 waits up to 25 s, longer than the hand's 20 s heartbeat.
    spikes: bool,
    /// Out of 256, how often a frames brain cancels a call it sent.
    cancel_odds: u8,
    brain_done: bool = false,
    /// The hand died while it sent, so its next life starts.
    hand_died: bool = false,
    /// A cut, a crash, a restart, or a silence past the heartbeat may cost a call its value.
    calm: bool = true,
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
            .{@divTrunc(w.sim.elapsed().nanoseconds, std.time.ns_per_ms)} ++ args,
        );
    }

    fn random(w: *World) std.Random {
        return w.rng.random();
    }
};

fn callPath(buf: []u8, x: u64) []const u8 {
    // Each brain's calls have their own files, `max_calls` for each of the two.
    assert(x < 2 * max_calls);
    const path = std.fmt.bufPrint(buf, "{s}/ws/calls/{d}.txt", .{ root, x }) catch unreachable;
    assert(std.mem.startsWith(u8, path, root));
    return path;
}

/// Call `x`'s `Edit` operation, its strings in `arena`.
fn editCall(arena: std.mem.Allocator, x: u64) !core.remote.Operation {
    assert(x < 2 * max_calls);
    var path: [160]u8 = undefined;
    return .{ .call = .{
        .name = "Edit",
        .input = try arena.print(
            "{{\"file_path\":\"{s}\",\"old_string\":\"END\",\"new_string\":\"run;\\nEND\"}}",
            .{callPath(&path, x)},
        ),
        .context = .{
            .model = "claude-opus-5-5",
            .session_id = "s",
            .call_id = try arena.print("c{d}", .{x}),
            .output_token_budget = 10_000,
        },
    } };
}

/// Checks the value a call read: its Edit succeeded on its own file.
fn checkValue(w: *World, x: u64, value: []const u8) void {
    assert(x < 2 * max_calls);
    var path: [160]u8 = undefined;
    var want: [200]u8 = undefined;
    const own = std.fmt.bufPrint(
        &want,
        "The file {s} has been updated",
        .{callPath(&path, x)},
    ) catch unreachable;
    if (std.mem.indexOf(
        u8,
        value,
        own,
    ) == null or std.mem.indexOf(u8, value, "\"success\":true") == null)
        w.fail("call {d} read a value that is not its own successful Edit: {s}", .{ x, value });
}

/// Writes the request frame of id `id`: the opening `Read`, or call `x`'s `Edit`.
fn sendRequest(hand: *Hand, arena: std.mem.Allocator, id: u64) !void {
    // Id 1 is the opening `Read`, and call `x` is id `x + 2`.
    assert(id >= 1);
    if (id != 1) assert(id - 2 < max_calls);
    var input_buf: [256]u8 = undefined;
    const operation = if (id == 1) read: {
        var op: core.json.Out = .init(try arena.alloc(u8, 1024));
        try core.remote.writeOperation(&op, .{ .call = .{ .name = "Read", .input = try std.fmt.bufPrint(&input_buf, "{{\"file_path\":\"{s}\"}}", .{log_path}), .context = .{
            .model = "claude-opus-5-5",
            .session_id = "s",
            .call_id = "c-read",
            .output_token_budget = 10_000,
        } } });
        break :read op.written();
    } else edit: {
        var op: core.json.Out = .init(try arena.alloc(u8, 4096));
        try core.remote.writeOperation(&op, try editCall(arena, id - 2));
        break :edit op.written();
    };
    var out: core.json.Out = .init(try arena.alloc(u8, operation.len + 256));
    // Resumable, as a brain that resumes asks, so the hand keeps the reply until an ack.
    try core.hands.writeRequest(&out, id, operation, .{ .resumable = true });
    try hand.send(out.written());
}

/// Reads frames until the reply to one of the ids in flight. Returns its id.
fn readReply(w: *World, hand: *Hand, arena: std.mem.Allocator) !u64 {
    while (true) switch (try hand.readFrame(arena)) {
        .reply => |r| {
            if (r.id == 1 or r.id >= cancel_base) return r.id;
            if (r.id < 2 or r.id - 2 >= w.calls.len) {
                w.fail("the hand replied to id {d}, which the brain never sent", .{r.id});
                return error.Unexpected;
            }
            const c = &w.calls[r.id - 2];
            const text = switch (r.result) {
                .ok => |v| v,
                .err => |e| e,
            };
            if (c.reply) |first| {
                if (!std.mem.eql(u8, first, text)) w.fail(
                    "id {d} was answered {s}, then {s}",
                    .{ r.id, first, text },
                );
            } else c.reply = try w.arena.dupe(u8, text);
            switch (r.result) {
                .ok => |v| {
                    checkValue(w, r.id - 2, v);
                    c.phase = .value;
                },
                .err => |e| if (std.mem.eql(u8, e, not_received)) {
                    c.phase = .not_received;
                    totals.not_received += 1;
                } else if (std.mem.eql(u8, e, call_cancelled)) {
                    c.phase = .cancelled;
                    totals.cancelled += 1;
                } else w.fail("call {d} was refused: {s}", .{ r.id - 2, e }),
            }
            w.note("brain reads the reply to {d} ({s})", .{ r.id, @tagName(c.phase) });
            // A refusal fails the run and leaves the phase as it was.
            if (w.failure == null) assert(c.phase != .sent);
            assert(c.phase != .new);
            return r.id;
        },
        else => {},
    };
}

fn brainUrl(buf: []u8, w: *World) []const u8 {
    assert(w.proxy_port != 0);
    return std.fmt.bufPrint(buf, "ws://127.0.0.1:{d}/", .{w.proxy_port}) catch unreachable;
}

/// One frames brain: dials, settles what an earlier brain left, then sends calls until none is
/// left.
fn framesBrain(w: *World, process: u32, heap: *std.heap.ArenaAllocator) void {
    framesRun(w, process, heap.allocator()) catch |err| switch (err) {
        // The connection ended under a crash or a drop. The world starts the next brain.
        error.Dropped, error.ConnectFailed, error.TimedOut => {},
        else => w.fail("brain {d}: {s}", .{ process, @errorName(err) }),
    };
}

/// `arena` is the brain's, which the world frees, since a crash runs no defer.
fn framesRun(w: *World, process: u32, arena: std.mem.Allocator) !void {
    const io = w.sim.io();
    var url_buf: [64]u8 = undefined;
    const hand = try Hand.dial(arena, io, .{ .url = brainUrl(&url_buf, w), .token = "t" }, 40_000);
    defer hand.close();
    w.note("brain {d} connects", .{process});
    // The opening `Read`, sent by each brain under one id, so a later brain may read the first
    // one's kept reply.
    try sendRequest(hand, arena, 1);
    while (try readReply(w, hand, arena) != 1) {}
    // The ids this connection waits on.
    var flight: std.ArrayList(u64) = .empty;
    // H5: a call sent with no outcome is resumed or sent again under its id.
    var resume_ids: std.ArrayList(u64) = .empty;
    for (w.calls, 0..) |c, x| if (c.phase == .sent) {
        if (w.random().boolean()) {
            try resume_ids.append(arena, x + 2);
        } else {
            totals.resends += 1;
            try sendRequest(hand, arena, x + 2);
        }
        try flight.append(arena, x + 2);
    };
    if (resume_ids.items.len > 0) {
        var buf: [1024]u8 = undefined;
        var out: core.json.Out = .init(&buf);
        try core.hands.writeResume(&out, resume_ids.items);
        totals.resumes += 1;
        try hand.send(out.written());
    }
    while (true) {
        const next = for (w.calls, 0..) |c, x| {
            if (c.phase == .new) break x;
        } else null;
        const read_one = flight.items.len > 0 and (next == null or w.random().boolean());
        if (read_one) {
            const id = try readReply(w, hand, arena);
            const i = std.mem.indexOfScalar(u64, flight.items, id) orelse {
                w.fail("the hand replied to {d}, which this connection did not wait on", .{id});
                return;
            };
            _ = flight.orderedRemove(i);
            if (id != 1 and id < cancel_base and w.random().boolean()) {
                var buf: [64]u8 = undefined;
                var out: core.json.Out = .init(&buf);
                try core.hands.writeAck(&out, &.{id});
                try hand.send(out.written());
            }
        } else if (next) |x| {
            // H2: recorded as sent before the frame goes out.
            w.calls[x].phase = .sent;
            totals.calls += 1;
            w.note("brain {d} sends call {d}", .{ process, x });
            try sendRequest(hand, arena, x + 2);
            try flight.append(arena, x + 2);
            // A cancel that races the call's end. Its reply is not kept, so only this
            // connection waits for it.
            if (w.random().int(u8) < w.cancel_odds) {
                var buf: [256]u8 = undefined;
                const frame = try std.fmt.bufPrint(
                    &buf,
                    "{{\"type\":\"request\",\"id\":{d},\"operation\":{{\"CancelCall\":{{\"sessio" ++
                        "n_id\":\"s\",\"call_id\":\"c{d}\"}}}}}}",
                    .{ cancel_base + x, x },
                );
                try hand.send(frame);
                try flight.append(arena, cancel_base + x);
            }
        } else break;
    }
    // The loop ends only when nothing waits and no call is left to send.
    assert(flight.items.len == 0);
    for (w.calls) |c| assert(c.phase != .new);
    w.note("brain {d} ends", .{process});
    w.brain_done = true;
}

/// One real brain: dials, then runs each of `calls` not yet sent with `Hand.request`. `first`
/// is the index of `calls[0]`, which names its file. Ends the world's run when `done` is set.
fn clientBrain(
    w: *World,
    process: u32,
    calls: []Call,
    first: u64,
    done: *bool,
    heap: *std.heap.ArenaAllocator,
) void {
    assert(first + calls.len <= 2 * max_calls);
    clientRun(w, process, calls, first, done, heap.allocator()) catch |err| switch (err) {
        // The hand could not be reached or the dial was cut. The world starts the next brain.
        error.Dropped, error.ConnectFailed, error.TimedOut, error.Refused, error.BadFrame => w.note(
            "brain {d} fails to dial: {s}",
            .{ process, @errorName(err) },
        ),
        else => w.fail("brain {d}: {s}", .{ process, @errorName(err) }),
    };
}

fn clientRun(
    w: *World,
    process: u32,
    calls: []Call,
    first: u64,
    done: *bool,
    arena: std.mem.Allocator,
) !void {
    assert(first + calls.len <= 2 * max_calls);
    const io = w.sim.io();
    var url_buf: [64]u8 = undefined;
    const url = brainUrl(&url_buf, w);
    // A lazy hand dials with the first call, and parks after a turn of its session.
    const lazy = w.random().boolean();
    const hand = if (lazy) try Hand.lazy(arena, io, .{
        .address = .{ .url = url, .token = "t" },
        .idle_ms = 1 + w.random().uintLessThan(u32, 200),
        .workspace = ws_path,
    }) else try Hand.dial(arena, io, .{ .url = url, .token = "t" }, host.hand.handshake_ms);
    w.note("brain {d} {s}", .{ process, if (lazy) "takes a lazy hand" else "connects" });
    // One to four callers share the connection, as a reply's calls and a tree's agents do.
    var callers: [4]?Io.Future(void) = @splat(null);
    const width = 1 + w.random().uintLessThan(u32, callers.len);
    var ending = false;
    for (callers[0..width]) |*caller|
        caller.* = try io.concurrent(clientCalls, .{ w, hand, process, calls, first, &ending, arena });
    // A session stops its own calls before its turn ends, and the agents beside it call on. So a
    // turn that ends during a call belongs to another session. One that ends when no turn of the
    // session follows parks the hand between their calls.
    if (lazy) while (for (calls) |c| {
        if (c.phase == .new or c.phase == .sent) break true;
    } else false) {
        const calling = for (calls) |c| {
            if (c.phase == .sent) break true;
        } else false;
        ending = !calling;
        try hand.endTurn(if (calling) "root" else "s");
        ending = false;
        sleepMs(io, 1 + w.random().uintLessThan(u32, 1_000));
        if (hand.parked) totals.parks += 1;
        if (w.failure != null) break;
    };
    for (callers[0..width]) |*caller| caller.*.?.await(io);
    for (calls) |c| assert(c.phase != .new);
    hand.close();
    done.* = true;
}

/// One caller of a real brain: runs each of `calls` that no other caller took.
fn clientCalls(
    w: *World,
    hand: *Hand,
    process: u32,
    calls: []Call,
    first: u64,
    /// The turn of the calls' own session ends, so none starts.
    ending: *const bool,
    arena: std.mem.Allocator,
) void {
    for (calls, first..) |*c, x| {
        if (hand.is_lazy) sleepMs(w.sim.io(), 1 + w.random().uintLessThan(u32, 600));
        while (ending.*) sleepMs(w.sim.io(), 1);
        if (c.phase != .new) continue;
        c.phase = .sent;
        totals.calls += 1;
        w.note("brain {d} sends call {d}", .{ process, x });
        const operation = editCall(arena, x) catch return w.fail("out of memory", .{});
        var message: []const u8 = "";
        const value = hand.request(arena, operation, .{ .message = &message }) catch |err| {
            switch (err) {
                error.NotDispatched => {
                    c.phase = .not_received;
                    totals.not_received += 1;
                },
                error.Dropped => {
                    c.phase = .unknown;
                    totals.unknown += 1;
                },
                error.Refused => w.fail("call {d} was refused: {s}", .{ x, message }),
                else => w.fail("call {d}: {s}", .{ x, @errorName(err) }),
            }
            w.note("brain {d} ends call {d}: {s}", .{ process, x, @tagName(c.phase) });
            continue;
        };
        checkValue(w, x, value);
        c.phase = .value;
        w.note("brain {d} reads call {d}'s value", .{ process, x });
    }
    assert(w.failure != null or calls.len > 0);
}

fn serveHand(
    w: *World,
    listener: *Io.net.Server,
    workspace: *Workspace,
    runtime_id: []const u8,
) void {
    var log_buffer: [256]u8 = undefined;
    var log: Io.Writer.Discarding = .init(&log_buffer);
    hand_server.serve(w.hand_heap, w.sim.io(), listener, .{
        .name = "sim",
        .token = "t",
        .workspace = ws_path,
        .platform = "linux",
        .os_version = "sim",
        .shell = "sh",
        .is_git = false,
        .runtime_id = runtime_id,
    }, workspace, &log.writer) catch {};
}

/// Starts the hand's next life: a new process, listener, and workspace, and a new runtime id.
fn startHand(w: *World) !void {
    w.life += 1;
    const process = hand_process + w.life;
    const io = w.sim.io();
    w.sim.spawning = process;
    defer w.sim.spawning = 0;
    const workspace = try w.hand_heap.create(Workspace);
    workspace.* = .init(w.hand_heap, io, ws_path);
    const listener = try w.hand_heap.create(Io.net.Server);
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    listener.* = try address.listen(io, .{});
    w.hand_port = listener.socket.address.getPort();
    const runtime_id = try w.hand_heap.print("{x:0>32}", .{w.life});
    assert(w.hand_port != 0);
    assert(runtime_id.len == 32);
    w.sim.spawning = 0;
    _ = try w.sim.spawnProcess(process, serveHand, .{ w, listener, workspace, runtime_id });
}

/// A brain's connection through the proxy: both sockets, and how many pumps still run.
const Link = struct { down: Io.net.Stream, up: Io.net.Stream, pumps: u8 = 2, cut: bool = false };

/// Accepts each brain connection, dials the hand's current life, and pumps both ways.
fn proxy(w: *World, listener: *Io.net.Server) void {
    const io = w.sim.io();
    while (true) {
        const down = listener.accept(io) catch return;
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(w.hand_port) };
        const up = address.connect(io, .{ .mode = .stream }) catch {
            down.close(io);
            continue;
        };
        const link = w.arena.create(Link) catch return;
        link.* = .{ .down = down, .up = up };
        _ = io.concurrent(pump, .{ w, link, true }) catch return;
        _ = io.concurrent(pump, .{ w, link, false }) catch return;
    }
}

/// Forwards one direction of `link`, `to_hand` or back, with the world's delays and cuts. A
/// cut forwards a seeded prefix of the chunk, then ends both directions.
fn pump(w: *World, link: *Link, to_hand: bool) void {
    const io = w.sim.io();
    const from = if (to_hand) link.down else link.up;
    const to = if (to_hand) link.up else link.down;
    var buf: [16384]u8 = undefined;
    var out_buf: [256]u8 = undefined;
    while (!link.cut) {
        var bufs = [_][]u8{&buf};
        const n = from.read(io, &bufs) catch break;
        if (n == 0 or link.cut) break;
        var len = n;
        var cut = false;
        if (w.cuts_left > 0 and w.cut_odds > 0 and w.random().uintLessThan(u32, w.cut_odds) == 0) {
            w.cuts_left -= 1;
            totals.cuts += 1;
            w.calm = false;
            cut = true;
            len = w.random().uintAtMost(u64, n);
            if (!to_hand and w.random().uintLessThan(u8, 3) == 0) w.hand_died = true;
            w.note(
                "proxy cuts the link {s} after {d} of {d} bytes",
                .{ if (to_hand) "to the hand" else "to the brain", len, n },
            );
        }
        assert(len <= n);
        const spike = w.spikes and w.random().uintLessThan(u8, 40) == 0;
        const delay = if (spike) w.random().uintAtMost(
            u32,
            25_000,
        ) else if (w.slow_ms > 0) w.random().uintAtMost(u32, w.slow_ms) else 0;
        if (delay > 0) io.sleep(.fromMilliseconds(delay), .awake) catch break;
        if (len > 0) {
            var writer = to.writer(io, &out_buf);
            writer.interface.writeAll(buf[0..len]) catch break;
            writer.interface.flush() catch break;
        }
        if (cut) break;
    }
    link.cut = true;
    link.down.shutdown(io, .both) catch {};
    link.up.shutdown(io, .both) catch {};
    assert(link.pumps > 0);
    link.pumps -= 1;
    if (link.pumps == 0) {
        link.down.close(io);
        link.up.close(io);
    }
}

fn runSeed(gpa: std.mem.Allocator, real_io: Io, seed: u64, trace: bool) !?[]const u8 {
    Io.Dir.cwd().deleteTree(real_io, root) catch {};
    try Io.Dir.cwd().createDirPath(real_io, ws_path);
    try Io.Dir.cwd().writeFile(real_io, .{ .sub_path = log_path, .data = "END\n" });
    var calls_dir: [128]u8 = undefined;
    try Io.Dir.cwd().createDirPath(
        real_io,
        try std.fmt.bufPrint(&calls_dir, "{s}/ws/calls", .{root}),
    );
    for (0..2 * max_calls) |x| {
        var path: [160]u8 = undefined;
        try Io.Dir.cwd().writeFile(real_io, .{ .sub_path = callPath(&path, x), .data = "END\n" });
    }

    var sim: Sim = undefined;
    sim.init(gpa, seed);
    defer sim.deinit();
    var rng: std.Random.DefaultPrng = .init(seed ^ 0x9e3779b97f4a7c15);
    const random = rng.random();
    sim.preempt = random.uintAtMost(u8, 160);
    sim.latency_ms = random.uintAtMost(u32, 40);
    // File calls that wait leave room for a cancel to land while a call runs.
    sim.stall_ms = if (random.boolean()) random.uintAtMost(u32, 30) else 0;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var calls_buf: [max_calls]Call = @splat(.{});
    var intruder_buf: [max_calls]Call = @splat(.{});
    var hand_heap: std.heap.ArenaAllocator = .init(gpa);
    defer hand_heap.deinit();
    const client = random.uintLessThan(u8, 3) != 0;
    var w: World = .{
        .gpa = gpa,
        .arena = arena_state.allocator(),
        .sim = &sim,
        .rng = .init(seed +% 1),
        .client = client,
        .calls = calls_buf[0 .. 1 + random.uintLessThan(u64, max_calls)],
        .intruder = intruder_buf[0..if (client and random.uintLessThan(
            u8,
            3,
        ) == 0) 1 + random.uintLessThan(u64, 4) else 0],
        .hand_heap = hand_heap.allocator(),
        .cut_odds = if (random.uintLessThan(u8, 4) == 0) 0 else 2 + random.uintLessThan(u32, 30),
        .cuts_left = random.uintAtMost(u32, 8),
        .slow_ms = switch (random.uintLessThan(u8, 4)) {
            0 => 500,
            1 => 2_000,
            else => 0,
        },
        .spikes = random.uintLessThan(u8, 4) == 0,
        .cancel_odds = if (client or random.boolean()) 0 else random.int(u8),
        .trace = trace,
    };
    // One seed in eight has no fault, so a call that a parked hand costs shows.
    const quiet = client and seed % 8 == 0;
    if (quiet) {
        w.cuts_left = 0;
        w.spikes = false;
        w.slow_ms = 0;
    }
    const io = sim.io();
    assert(w.calls.len >= 1);
    assert(w.calls.len <= max_calls);

    try startHand(&w);
    sim.spawning = proxy_process;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var proxy_listener = address.listen(io, .{}) catch |err| {
        sim.spawning = 0;
        return err;
    };
    sim.spawning = 0;
    w.proxy_port = proxy_listener.socket.address.getPort();
    _ = try sim.spawnProcess(proxy_process, proxy, .{ &w, &proxy_listener });

    // One heap per brain, freed after the run.
    var heaps: [72]std.heap.ArenaAllocator = undefined;
    var heap_count: u32 = 0;
    defer for (heaps[0..heap_count]) |*h| h.deinit();
    var process: u32 = 1;
    heaps[0] = .init(gpa);
    heap_count = 1;
    var future = if (client)
        try sim.spawnProcess(
            process,
            clientBrain,
            .{ &w, process, w.calls, 0, &w.brain_done, &heaps[0] },
        )
    else
        try sim.spawnProcess(process, framesBrain, .{ &w, process, &heaps[0] });
    var intruder_done = w.intruder.len == 0;
    var intruder: ?Io.Future(void) = null;
    const max_crashes = if (quiet) 0 else random.uintAtMost(u32, 4);
    var crashes: u32 = 0;
    var restarts_left: u32 = if (client and !quiet) random.uintAtMost(u32, 3) else 0;
    // Per tick while a call is in flight, so some restarts land before the hand runs it and some
    // after.
    const restart_odds = 3 + random.uintLessThan(u32, 60);
    while (w.failure == null and !(w.brain_done and intruder_done)) {
        sleepMs(io, 1 + random.uintLessThan(u32, 8));
        if (sim.elapsed().nanoseconds > deadline_ms * std.time.ns_per_ms) {
            w.fail("a call has not ended after {d} s", .{deadline_ms / 1000});
            break;
        }
        if (intruder == null and !intruder_done and random.uintLessThan(u32, 40) == 0) {
            heaps[heap_count] = .init(gpa);
            heap_count += 1;
            totals.intruders += 1;
            w.note("a second brain dials", .{});
            intruder = try sim.spawnProcess(
                intruder_process,
                clientBrain,
                .{
                    &w,
                    intruder_process,
                    w.intruder,
                    w.calls.len,
                    &intruder_done,
                    &heaps[heap_count - 1],
                },
            );
        }
        // The second brain dials once: one that cannot reach the hand leaves its calls unsent.
        if (intruder) |*f| if (!intruder_done and Sim.finished(f.*)) {
            f.await(io);
            intruder = null;
            intruder_done = true;
        };
        // Crashes and restarts land mostly while calls are in flight, where they test something.
        const in_flight = for (w.calls) |c| {
            if (c.phase == .sent) break true;
        } else false;
        if (restarts_left > 0 and (w.hand_died or random.uintLessThan(
            u32,
            if (in_flight) restart_odds else 200,
        ) == 0)) {
            restarts_left -= 1;
            totals.restarts += 1;
            w.calm = false;
            sim.killProcess(hand_process + w.life);
            w.note("the hand restarts ({s})", .{if (w.hand_died) "it died as it sent" else "killed"});
            w.hand_died = false;
            try startHand(&w);
        }
        if (w.brain_done) continue;
        const ended = Sim.finished(future);
        if (!ended and crashes < max_crashes and random.uintLessThan(
            u32,
            if (in_flight) 3 else 30,
        ) == 0) {
            sim.killProcess(process);
            crashes += 1;
            totals.crashes += 1;
            w.calm = false;
            w.note("brain {d} crashes", .{process});
            // A real brain's calls in flight read interrupted after a crash, and are not sent
            // again.
            if (client) for (w.calls) |*c| if (c.phase == .sent) {
                c.phase = .unknown;
                totals.unknown += 1;
            };
        } else if (!ended) continue else future.await(io);
        if (w.brain_done) continue;
        process += 1;
        if (heap_count == heaps.len) {
            w.fail("more than {d} brains", .{heaps.len});
            break;
        }
        heaps[heap_count] = .init(gpa);
        heap_count += 1;
        future = if (client)
            try sim.spawnProcess(
                process,
                clientBrain,
                .{ &w, process, w.calls, 0, &w.brain_done, &heaps[heap_count - 1] },
            )
        else
            try sim.spawnProcess(process, framesBrain, .{ &w, process, &heaps[heap_count - 1] });
    }
    assert(heap_count <= heaps.len);
    if (!Sim.finished(future)) sim.killProcess(process) else future.await(io);
    if (intruder) |*f| if (!Sim.finished(f.*)) sim.killProcess(intruder_process) else f.await(io);
    sim.killProcess(proxy_process);
    sim.killProcess(hand_process + w.life);

    if (w.failure == null) {
        for ([_][]Call{
            w.calls,
            w.intruder,
        }, [_]u64{ 0, w.calls.len }) |calls, first| for (calls, first..) |c, x| {
            var path: [160]u8 = undefined;
            const text = try Io.Dir.cwd().readFileAlloc(
                real_io,
                callPath(&path, x),
                gpa,
                .limited(1 << 16),
            );
            defer gpa.free(text);
            const count = std.mem.count(u8, text, "run;");
            if (count > 1) {
                w.fail("call {d} ran {d} times", .{ x, count });
                break;
            }
            // A brain that never reached the hand over a slow link sent nothing.
            const steady = w.calm and !w.spikes and w.slow_ms < 2_000;
            // The other brain held the hand for a whole handshake, so this one never reached it.
            const queued = w.intruder.len > 0 and w.slow_ms > 0 and c.phase == .not_received;
            if (w.client and steady and !queued and c.phase != .value and c.phase != .new) w.fail(
                "call {d} ended {t} though nothing failed",
                .{ x, c.phase },
            );
            switch (c.phase) {
                .value => if (count != 1) w.fail(
                    "call {d} was answered with a value and did not run",
                    .{x},
                ),
                .not_received => if (count != 0) w.fail(
                    "call {d} was answered NOT_RECEIVED and ran",
                    .{x},
                ),
                .new => if (count != 0) w.fail("call {d} was never sent and ran", .{x}),
                .sent => w.fail("call {d} ended {s}", .{ x, @tagName(c.phase) }),
                .cancelled, .unknown => {},
            }
            if (w.failure != null) break;
        };
    }
    if (w.failure) |f| return try gpa.dupe(u8, f);
    return null;
}

fn sleepMs(io: Io, ms: u64) void {
    assert(ms > 0);
    assert(ms <= deadline_ms);
    io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const seeds = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 500;
    const flag = if (args.len > 3) args[3] else "";
    const survey = std.mem.eql(u8, flag, "--survey");
    var paths: [3][96]u8 = undefined;
    root = sim_io.scratch(init.io, &paths[0], "hands");
    ws_path = try std.fmt.bufPrint(&paths[1], "{s}/ws", .{root});
    log_path = try std.fmt.bufPrint(&paths[2], "{s}/ws/log.txt", .{root});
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
                "hands sim: seed {d} failed: {s}\n  replay: zig build sim -Dsim=hands -Dseed={d}\n",
                .{ seed, f, seed },
            );
            if (!survey) std.process.exit(1);
            safe.allocator().free(f);
        }
        if (safe.deinit() != 0) {
            failures += 1;
            std.debug.print("hands sim: seed {d} leaked memory\n", .{seed});
            if (!survey) std.process.exit(1);
        }
    }
    const t = totals;
    std.debug.print(
        "hands sim: {d} seeds from {d}, {d} failures ({d} calls, {d} resumes, {d} resends, {d} " ++
            "NOT_RECEIVED, {d} unknown, {d} cancelled, {d} cuts, {d} crashes, {d} hand " ++
            "restarts, {d} second brains, {d} parks)\n",
        .{
            seeds,
            first,
            failures,
            t.calls,
            t.resumes,
            t.resends,
            t.not_received,
            t.unknown,
            t.cancelled,
            t.cuts,
            t.crashes,
            t.restarts,
            t.intruders,
            t.parks,
        },
    );
    if (failures != 0) std.process.exit(1);
}
