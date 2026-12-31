//! `zeptos hand`: a hand that listens for one brain at a time and runs the brain's `Call` requests
//! on this machine's workspace. It runs no cells, so its catalog says `tools_only`, and a brain
//! calls its tools by name from cells that run elsewhere. `zeptos hand --stdio` serves one brain on
//! stdin and stdout instead, one frame a line.
//!
//! The upgrade takes two bearer forms (`Authorization: Bearer` or `Sec-WebSocket-Protocol:
//! bearer, <token>`, answered with `bearer`). A wrong subprotocol token is refused after the
//! upgrade with close code 1008 and "invalid runner credential", and any other wrong credential
//! with a 401 and that text. A plaintext listener is loopback only. The catalog fields and their
//! order are the frame in zeptos's recorded `tests/golden/hand-direct-exec`. Replies are retained
//! until `ack`, a retained reply is sent again for a repeated id or a `resume`, an id the hand
//! never saw answers `NOT_RECEIVED`, the session operations answer `{"Ok":null}`, `Capabilities`
//! answers `{"capabilities":[]}`, and `Execute` on a tools-only hand, `Wait` without cells, and
//! `HostInfo` answer with their texts. Calls run on their own tasks, and `Cancel`, `CancelTurn`,
//! and `CancelCall` stop the calls they name with `CALL_CANCELLED`. The heartbeat pings every
//! 20 s and drops a brain that sent nothing for a whole period. A call's `selected_tools` set its
//! session's tools, a tool left out answers as a failed call, and a new selection is refused
//! while the session's calls run (`tests/golden/hand-selected-tools`). A background Bash task's
//! notice joins the next call's output as a text block, and a `Notices` request returns the
//! waiting notices or waits for one while a task runs (`tests/golden/hand-job-notices`). A reply
//! longer than the least `max_frame_bytes` a request named is sent as the error that says so
//! (`tests/golden/hand-frame-limit`). An `exec_command` output is cut to the call's
//! `output_token_budget`, by bytes for an unknown model (`tests/golden/hand-exec-cut`). Read
//! takes the call's budget as the room `allow_large` may use (`tests/golden/hand-read-room`).
//!
//! Design choices: the catalog leaves out `caches_local_tools`. At most 256 sessions keep a
//! selection, and at most 256 replies and 16 MiB of them are kept for a `resume`
//! (`tests/golden/hand-kept-bound`). Background tasks are one table for every session, and a Claude
//! tool's reply has no
//! structured result. zeptos's tools return no images. `max_frame_bytes` is 1 MiB, the frame buffer.
//! The catalog offers twelve tools, and the five zeptos's workspace does not run (`hand/README.md`)
//! answer `unsupported call`. The Claude tools run one call at a time, since they share read
//! state and a task table, and at most 16 calls run at once. A canceled `exec_command` sends its
//! shell SIGTERM, not its process group. A call that runs when the brain's connection ends runs
//! to its end before the hand takes another brain, so its reply waits for a `resume`. An
//! `exec_command` reply carries a structured result and process trace, read back from the
//! workspace's text: in compact form, with the text before the output as `output_prefix`, when
//! the request sets `compact` and `output_prefix` and the output is not empty, and otherwise in
//! full form. A resumable one keeps the full form for a resend (`tests/golden/hand-exec-forms`).
//! Every other reply carries the output text with no process trace, and a structured result only
//! for an apply_patch that applies, which is empty. With `--pricing`, the hand screens requests
//! and stamps replies as `src/hand/pricing.zig` states.
//!
//! A brain can keep the loop of its cells and run each one's script here (`cell_steps.zig`). Those
//! steps have slots of their own.
//!
//! The decisions above live in `src/hand/server.zig`, which the Node hand server shares through
//! `zeptos-hand-server.wasm`. This file owns the socket or stdio, the heartbeat, the tasks, and
//! the
//! workspace, and asks the server what each frame means and how each call's output reads.
const std = @import("std");
const core = @import("core");
const decide = @import("hand");
const ws = core.websocket;
const Workspace = @import("workspace.zig").Workspace;
const Wire = @import("hand.zig").Wire;
const Lines = @import("hand.zig").Lines;
const Server = decide.Server;
const pricing = decide.pricing;
const CellRuntime = @import("cell.zig").Cells;
const Steps = @import("cell_steps.zig").Steps;

/// `CALL_CANCELLED`, the reply of a call a cancel stopped.
pub const call_cancelled = decide.call_cancelled;

/// The frame buffer, which bounds a brain's message, advertised as `max_frame_bytes`.
pub const max_frame_bytes = decide.max_frame_bytes;

/// The most calls that run at once. With every slot taken, the oldest call ends first.
const max_calls = 16;

/// The most operations on the brain's cells that run at once, apart from the calls: every request
/// that zeptos's brain has open. The reader refuses one past it, since a wait for a script that
/// computes would hold up every other request.
const max_steps = @import("hand.zig").max_requests;

/// The most nested calls and timers of cells that run at once. One past it fails at once.
const max_cell_tasks = 64;

pub const Options = struct {
    name: []const u8,
    token: []const u8,
    /// The workspace's absolute path, which the catalog advertises.
    workspace: []const u8,
    platform: []const u8,
    os_version: []const u8,
    shell: []const u8,
    is_git: bool,
    /// A random id for this process, which tells a brain the hand restarted.
    runtime_id: []const u8,
    /// The heartbeat period: a ping each period, and a brain silent for a whole period drops.
    heartbeat_ms: u64 = 20_000,
    /// The rules `--pricing` read, which charge for the operations they price.
    pricing: ?pricing.Pricing = null,
    /// The cells, in a Zembed sandbox, which run the brain's Code Mode cells here. Without them
    /// the hand is tools-only.
    cells: ?*CellRuntime = null,

    fn server(o: Options) decide.Options {
        return .{
            .name = o.name,
            .workspace = o.workspace,
            .platform = o.platform,
            .os_version = o.os_version,
            .shell = o.shell,
            .is_git = o.is_git,
            .runtime_id = o.runtime_id,
            .pricing = o.pricing,
            .cells = o.cells != null,
            .steps = o.cells != null,
        };
    }
};

/// A call that runs on its own task, with its strings in `arena`.
const Slot = struct {
    arena: std.heap.ArenaAllocator,
    call: decide.Call,
    /// The session whose cells a `CellStep` or `CellRead` uses.
    cells: ?*Steps.Session = null,
    future: std.Io.Future(void) = undefined,
    /// Both under the connection's `mutex`.
    cancelled: bool = false,
    done: bool = false,
};

/// A cell's nested call or timer that runs on its own task, with its strings in `arena`.
const CellTask = struct {
    arena: std.heap.ArenaAllocator,
    op: u64,
    /// The nested call, or null for a timer of `ms` milliseconds.
    call: ?decide.Call,
    ms: u64 = 0,
    future: std.Io.Future(void) = undefined,
    /// Under the connection's `mutex`.
    done: bool = false,
};

/// One brain's connection: the socket, its frame reader, and the calls that run.
const Connection = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    wire: Wire,
    reader: ws.Reader,
    /// The line being read on the stdio transport, in the reader's buffer.
    lines: Lines = .{ .buffer = &.{} },
    input: [16384]u8 = undefined,
    pending: []const u8 = &.{},
    /// Runs the Claude tools, whose read state and task table one call owns at a time.
    workspace: *Workspace,
    /// Runs the codex tools, which keep no state between calls, so they overlap.
    codex: *Workspace,
    /// The hand's decisions, which outlive a connection, under `mutex`.
    server: *Server,
    /// Guards writes to the socket, `server`, and each slot's flags.
    mutex: std.Io.Mutex = .init,
    /// Holds `workspace` for one call at a time.
    serial: std.Io.Mutex = .init,
    slots: [max_calls]?*Slot = @splat(null),
    /// The cells whose engine the brain runs, which outlive a connection.
    steps: ?*Steps = null,
    step_slots: [max_steps]?*Slot = @splat(null),
    /// Runs the cells' `cell` operations, one at a time, under `cell_mutex`.
    cells: ?*CellRuntime = null,
    cell_mutex: std.Io.Mutex = .init,
    /// The cells' nested calls and timers, under `mutex`.
    cell_tasks: [max_cell_tasks]?*CellTask = @splat(null),
    /// Set by the reader on every frame, and taken by the heartbeat at each ping.
    heard: std.atomic.Value(bool) = .init(true),
    /// Set when the heartbeat drops a brain that answered nothing for a whole period.
    unresponsive: std.atomic.Value(bool) = .init(false),
    heartbeat_ms: u64,
};

pub const Error = error{ OutOfMemory, Canceled, Unsupported };

/// Serves brains on `listener` until the process ends, one brain at a time. Each connection
/// upgrades in its own task within `upgrade_ms`, so a socket that never finishes its request
/// head holds no brain back.
pub fn serve(
    gpa: std.mem.Allocator,
    io: std.Io,
    listener: *std.Io.net.Server,
    options: Options,
    workspace: *Workspace,
    log: *std.Io.Writer,
) Error!void {
    return run(gpa, io, .{ .socket = listener }, options, workspace, log);
}

/// Serves the one brain on stdin and stdout, one frame a line, until it closes its end.
pub fn serveStdio(
    gpa: std.mem.Allocator,
    io: std.Io,
    options: Options,
    workspace: *Workspace,
    log: *std.Io.Writer,
) Error!void {
    return run(gpa, io, .stdio, options, workspace, log);
}

fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    from: union(enum) { socket: *std.Io.net.Server, stdio },
    options: Options,
    workspace: *Workspace,
    log: *std.Io.Writer,
) Error!void {
    var server: Server = try .init(gpa, options.server());
    defer server.deinit();
    var steps: ?Steps = if (options.cells) |c| .{ .gpa = gpa, .io = io, .runtime = c.runtime } else null;
    defer if (steps) |*s| s.deinit();
    var codex: Workspace = .init(gpa, io, workspace.root);
    defer codex.deinit();
    codex.codex = true;
    codex.environ = workspace.environ;
    codex.session = workspace.session;
    const buffer = try gpa.alloc(u8, max_frame_bytes);
    defer gpa.free(buffer);
    var journal: Log = .{ .writer = log };
    const listener = switch (from) {
        .socket => |listener| listener,
        .stdio => {
            var c: Connection = .{
                .gpa = gpa,
                .io = io,
                .wire = .{ .lines = .{ .in = .stdin(), .out = .stdout() } },
                .reader = .init(.server, buffer),
                .lines = .{ .buffer = buffer },
                .workspace = workspace,
                .codex = &codex,
                .server = &server,
                .heartbeat_ms = options.heartbeat_ms,
                .cells = options.cells,
                .steps = if (steps) |*s| s else null,
            };
            journal.outcome(io, session(&c));
            return;
        },
    };
    var queue_buffer: [max_upgrades]std.Io.net.Stream = undefined;
    var queue: std.Io.Queue(std.Io.net.Stream) = .init(&queue_buffer);
    var acceptor: Acceptor = .{
        .io = io,
        .listener = listener,
        .token = options.token,
        .queue = &queue,
        .log = &journal,
    };
    // A host without concurrency serves no socket, as a brain could not upgrade while one runs.
    var accepting = io.concurrent(Acceptor.run, .{&acceptor}) catch return error.Unsupported;
    defer {
        accepting.cancel(io);
        var left: [max_upgrades]std.Io.net.Stream = undefined;
        const n = queue.getUncancelable(io, &left, 0) catch 0;
        for (left[0..n]) |stream| stream.close(io);
    }
    while (true) {
        const stream = queue.getOne(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => return,
        };
        defer stream.close(io);
        var c: Connection = .{
            .gpa = gpa,
            .io = io,
            .wire = .{ .socket = stream },
            .reader = .init(.server, buffer),
            .lines = .{ .buffer = buffer },
            .workspace = workspace,
            .codex = &codex,
            .server = &server,
            .heartbeat_ms = options.heartbeat_ms,
            .cells = options.cells,
            .steps = if (steps) |*s| s else null,
        };
        journal.outcome(io, session(&c));
    }
}

/// Upgrades that may wait on their request head at once. A connection past them closes at once.
const max_upgrades = 8;
/// How long a connection may take to send its whole upgrade request, from its accept.
const upgrade_ms: u64 = 10_000;

/// The hand's log, which the serving loop and the upgrade tasks share.
const Log = struct {
    writer: *std.Io.Writer,
    mutex: std.Io.Mutex = .init,

    fn outcome(l: *Log, io: std.Io, o: Outcome) void {
        l.mutex.lockUncancelable(io);
        defer l.mutex.unlock(io);
        l.writer.print("hand: {s}\n", .{switch (o) {
            .closed => "the brain closed the connection",
            .refused => "refused a brain without the token",
            .dropped => "the brain's connection dropped",
            .unresponsive => "the brain answered no heartbeat ping",
        }}) catch {};
        l.writer.flush() catch {};
    }
};

/// Accepts connections and upgrades each in a slot of its own, bounded by `upgrade_ms`. An
/// upgraded brain goes to `queue`, whose reader serves one at a time.
const Acceptor = struct {
    io: std.Io,
    listener: *std.Io.net.Server,
    token: []const u8,
    queue: *std.Io.Queue(std.Io.net.Stream),
    log: *Log,
    slots: [max_upgrades]?std.Io.Future(void) = @splat(null),
    done: [max_upgrades]std.atomic.Value(bool) = @splat(.init(false)),

    fn run(a: *Acceptor) void {
        const io = a.io;
        defer for (&a.slots) |*slot| if (slot.*) |*f| {
            f.cancel(io);
            slot.* = null;
        };
        while (true) {
            const stream = a.listener.accept(io) catch |err| switch (err) {
                error.Canceled => return,
                else => continue,
            };
            a.reap();
            comptime std.debug.assert(max_upgrades <= std.math.maxInt(u32));
            const open: u32 = for (a.slots, 0..) |slot, i| {
                if (slot == null) break @intCast(i);
            } else {
                stream.close(io);
                continue;
            };
            std.debug.assert(open < max_upgrades);
            std.debug.assert(a.slots[open] == null);
            a.done[open].store(false, .release);
            a.slots[open] = io.concurrent(upgradeOne, .{ a, open, stream }) catch {
                stream.close(io);
                continue;
            };
        }
    }

    /// Frees the slots whose upgrade ended.
    fn reap(a: *Acceptor) void {
        for (&a.slots, &a.done) |*slot, *done| if (slot.* != null and done.load(.acquire)) {
            slot.*.?.await(a.io);
            slot.* = null;
        };
    }

    /// Upgrades `stream` within `upgrade_ms`, then queues it, or logs why it ended and closes it.
    fn upgradeOne(a: *Acceptor, index: u32, stream: std.Io.net.Stream) void {
        const io = a.io;
        std.debug.assert(index < max_upgrades);
        // Only this task marks its slot done, as it returns.
        std.debug.assert(!a.done[index].load(.acquire));
        defer a.done[index].store(true, .release);
        var deadline = io.concurrent(expire, .{ io, stream }) catch null;
        const upgraded = upgrade(io, stream, a.token);
        if (deadline) |*d| d.cancel(io);
        const outcome: Outcome = if (upgraded) |ok| (if (ok) {
            a.queue.putOne(io, stream) catch return stream.close(io);
            return;
        } else .refused) else |_| .dropped;
        a.log.outcome(io, outcome);
        stream.close(io);
    }

    /// Shuts `stream` down once `upgrade_ms` passes, which ends its upgrade's read.
    fn expire(io: std.Io, stream: std.Io.net.Stream) void {
        io.sleep(.fromMilliseconds(upgrade_ms), .awake) catch return;
        stream.shutdown(io, .both) catch {};
    }
};

const Outcome = enum { closed, refused, dropped, unresponsive };

fn session(c: *Connection) Outcome {
    // A connection starts on a socket or the stdio pipes, never on a dropped wire.
    std.debug.assert(c.wire != .down);
    std.debug.assert(c.heard.load(.acquire));
    var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena_state.deinit();
    const catalog = c.server.catalog(arena_state.allocator()) catch return .dropped;
    writeFrame(c, .text, catalog) catch return .dropped;
    var beat = if (c.wire == .socket) c.io.concurrent(heartbeat, .{c}) catch null else null;
    defer if (beat) |*b| b.cancel(c.io);
    // A call still running when the connection ends runs to its end, and its reply stays
    // retained for a brain that reconnects and resumes it. Every cell ends, with what it runs.
    defer {
        for (&c.slots) |*slot| if (slot.*) |s| {
            s.future.await(c.io);
            free(c, slot);
        };
        for (&c.step_slots) |*slot| if (slot.*) |s| {
            s.future.await(c.io);
            free(c, slot);
        };
        var ended: std.heap.ArenaAllocator = .init(c.gpa);
        defer ended.deinit();
        c.mutex.lockUncancelable(c.io);
        const ops = c.server.disconnected(ended.allocator());
        c.mutex.unlock(c.io);
        perform(c, ops catch &.{}, 0);
        // A task may still stop another through `stopTask`, so each one leaves its slot under the
        // mutex, and only the side that took it out cancels and frees it.
        for (&c.cell_tasks) |*slot| {
            c.mutex.lockUncancelable(c.io);
            var task = slot.*;
            slot.* = null;
            c.mutex.unlock(c.io);
            const t = task orelse continue;
            t.future.cancel(c.io);
            freeTask(&task);
        }
    }
    const outcome = loop(c, &arena_state);
    return if (c.unresponsive.load(.acquire)) .unresponsive else outcome;
}

fn loop(c: *Connection, arena_state: *std.heap.ArenaAllocator) Outcome {
    while (true) {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const text = (readText(c) catch return .dropped) orelse return .closed;
        // After the read, so a request that reuses the id of a call that just ended finds no
        // slot for it.
        reap(c);
        c.mutex.lockUncancelable(c.io);
        const received = c.server.receive(arena, text);
        c.mutex.unlock(c.io);
        const action = received catch return .dropped;
        for (action.send) |frame| writeFrame(c, .text, frame) catch return .dropped;
        if (action.start) |call| spawn(c, call) catch return .dropped;
        // Each stopped call sends its `CALL_CANCELLED` reply before the cancel's own.
        for (action.stop) |id| stop(c, id);
        if (action.after) |frame| writeFrame(c, .text, frame) catch return .dropped;
        perform(c, action.cell, 0);
    }
}

/// Carries out cell operations `ops` and every operation their answers lead to: a `cell`
/// operation on the cell runtime, a nested call or a timer on its own task, and a `cancel`.
/// `self` is the operation of the task that runs this, which a cancel leaves to end on its own.
/// Holds no lock while it waits.
fn perform(c: *Connection, ops: []const decide.cells.Op, self: u64) void {
    var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Answer = struct { op: u64, status: u32, bytes: []const u8 };
    var todo: std.ArrayList(decide.cells.Op) = .empty;
    var answers: std.ArrayList(Answer) = .empty;
    todo.appendSlice(arena, ops) catch return;
    std.debug.assert(todo.items.len == ops.len);
    while (todo.items.len > 0 or answers.items.len > 0) {
        if (todo.items.len > 0) {
            const o = todo.orderedRemove(0);
            switch (o.kind) {
                .cell => {
                    var answer: Answer = .{
                        .op = o.id,
                        .status = 2,
                        .bytes = "{\"error\":\"the hand ran out of memory for this cell\"}",
                    };
                    c.cell_mutex.lockUncancelable(c.io);
                    if (c.cells) |rt| if (rt.run(arena, o.id, o.payload)) |ran| {
                        answer.status = ran.status;
                        answer.bytes = ran.report;
                    } else |_| {};
                    c.cell_mutex.unlock(c.io);
                    answers.append(arena, answer) catch return;
                },
                .wait => {
                    const ms = std.fmt.parseInt(u64, o.payload, 10) catch 0;
                    // A 0 ms wait stamps an `exec` or `wait` with the clock at once.
                    if (ms == 0) {
                        answers.append(
                            arena,
                            .{ .op = o.id, .status = 0, .bytes = now(c, arena) },
                        ) catch return;
                    } else if (!spawnTask(c, o.id, null, ms)) answers.append(
                        arena,
                        .{ .op = o.id, .status = 0, .bytes = now(c, arena) },
                    ) catch return;
                },
                .tool => {
                    const call: decide.Call = .{
                        .id = o.id,
                        .session = o.session,
                        .turn = o.turn,
                        .call_id = o.call_id,
                        .name = o.name,
                        .input = o.input,
                        .budget = o.budget,
                        .model = o.model,
                    };
                    if (!spawnTask(c, o.id, call, 0)) answers.append(
                        arena,
                        .{
                            .op = o.id,
                            .status = 1,
                            .bytes = "the hand runs 64 cell calls and timers already; this call " ++
                                "did not run",
                        },
                    ) catch return;
                },
                .cancel => {
                    stopTask(c, o.stream, self);
                    c.cell_mutex.lockUncancelable(c.io);
                    if (c.cells) |rt| rt.cancel(o.stream);
                    c.cell_mutex.unlock(c.io);
                },
            }
            continue;
        }
        const a = answers.orderedRemove(0);
        const action = deliver(c, arena, a.op, a.status, a.bytes) orelse continue;
        todo.appendSlice(arena, action.cell) catch return;
    }
}

/// Answers cell operation `op` and sends the replies that follow. Null when out of memory.
fn deliver(
    c: *Connection,
    arena: std.mem.Allocator,
    op: u64,
    status: u32,
    bytes: []const u8,
) ?decide.Action {
    c.mutex.lockUncancelable(c.io);
    const action = c.server.cellAnswer(arena, op, status, bytes);
    c.mutex.unlock(c.io);
    const got = action catch return null;
    // A frame to a brain that left is kept for a `resume` when it can be.
    for (got.send) |frame| writeFrame(c, .text, frame) catch {};
    return got;
}

/// The host's monotonic clock in milliseconds, as decimal digits in `arena`.
fn now(c: *Connection, arena: std.mem.Allocator) []const u8 {
    const ms: u64 = @intCast(std.Io.Timestamp.now(c.io, .awake).toMilliseconds());
    return arena.print("{d}", .{ms}) catch "0";
}

/// Starts a cell's nested call, or a timer when `call` is null, on its own task. False when
/// every task slot is taken.
fn spawnTask(c: *Connection, op: u64, call: ?decide.Call, ms: u64) bool {
    // A timer waits a positive time, since `perform` answers a 0 ms wait at once, and a nested
    // call waits none.
    if (call == null) std.debug.assert(ms > 0);
    if (call != null) std.debug.assert(ms == 0);
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    const slot = for (&c.cell_tasks) |*slot| {
        if (slot.* == null) break slot;
        // A task that ended frees its slot once it returned, which `done` follows.
        if (slot.*.?.done) {
            slot.*.?.future.await(c.io);
            freeTask(slot);
            break slot;
        }
    } else return false;
    const t = c.gpa.create(CellTask) catch return false;
    t.* = .{ .arena = .init(c.gpa), .op = op, .call = null, .ms = ms };
    if (call) |nested| {
        const a = t.arena.allocator();
        var copy = nested;
        copy.session = a.dupe(u8, nested.session) catch return abandon(t);
        copy.turn = a.dupe(u8, nested.turn) catch return abandon(t);
        copy.call_id = a.dupe(u8, nested.call_id) catch return abandon(t);
        copy.name = a.dupe(u8, nested.name) catch return abandon(t);
        copy.input = a.dupe(u8, nested.input) catch return abandon(t);
        copy.model = a.dupe(u8, nested.model) catch return abandon(t);
        t.call = copy;
    }
    slot.* = t;
    t.future = c.io.concurrent(runTask, .{ c, t }) catch c.io.async(runTask, .{ c, t });
    return true;
}

fn abandon(t: *CellTask) bool {
    // A task is abandoned while its call is copied, before it holds the copy.
    std.debug.assert(t.call == null);
    std.debug.assert(!t.done);
    t.arena.deinit();
    t.arena.child_allocator.destroy(t);
    return false;
}

fn freeTask(slot: *?*CellTask) void {
    const t = slot.*.?;
    const gpa = t.arena.child_allocator;
    t.arena.deinit();
    gpa.destroy(t);
    slot.* = null;
}

/// Stops the nested call or timer of operation `op`, unanswered, unless it is `self`, the
/// task that asks, which ends on its own.
fn stopTask(c: *Connection, op: u64, self: u64) void {
    if (op == self) return;
    c.mutex.lockUncancelable(c.io);
    const found: ?*?*CellTask = for (&c.cell_tasks) |*slot| {
        if (slot.*) |t| if (t.op == op) break slot;
    } else null;
    const task = if (found) |slot| slot.* else null;
    if (found) |slot| slot.* = null;
    c.mutex.unlock(c.io);
    const t = task orelse return;
    std.debug.assert(t.op == op);
    t.future.cancel(c.io);
    var holder: ?*CellTask = t;
    freeTask(&holder);
}

/// A cell's nested call or timer: it runs, then its answer goes to the server.
fn runTask(c: *Connection, t: *CellTask) void {
    defer {
        c.mutex.lockUncancelable(c.io);
        t.done = true;
        c.mutex.unlock(c.io);
    }
    if (t.call == null) std.debug.assert(t.ms > 0);
    var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (t.call) |call| {
        const ran = toolRun(c, arena, call) catch return;
        const action = deliver(c, arena, t.op, @intFromBool(ran.is_error), ran.text) orelse return;
        perform(c, action.cell, t.op);
        return;
    }
    c.io.sleep(.fromMilliseconds(@intCast(t.ms)), .awake) catch return;
    const action = deliver(c, arena, t.op, 0, now(c, arena)) orelse return;
    perform(c, action.cell, t.op);
}

/// Runs a cell's nested call on the workspace as a `Call` runs, in `arena`. Background
/// notices stay for the brain's next call.
fn toolRun(
    c: *Connection,
    arena: std.mem.Allocator,
    call: decide.Call,
) error{ OutOfMemory, Canceled }!struct { text: []const u8, is_error: bool } {
    const codex = std.mem.eql(
        u8,
        call.name,
        "exec_command",
    ) or std.mem.eql(u8, call.name, "apply_patch");
    const workspace = if (codex) c.codex else c.workspace;
    if (!codex) try c.serial.lock(c.io);
    defer if (!codex) c.serial.unlock(c.io);
    if (!codex) workspace.background = call.background;
    if (!codex) workspace.tools.resumed = !call.flags.fresh;
    if (!codex) workspace.tools.read_room = if (call.budget == std.math.maxInt(
        u64,
    )) null else call.budget;
    const ran = if (codex) try workspace.codexCall(
        call.name,
        call.input,
        call.model,
        call.budget,
    ) else try workspace.run(call.name, call.input, call.call_id);
    defer workspace.gpa.free(ran.text);
    return .{ .text = try arena.dupe(u8, ran.text), .is_error = ran.is_error };
}

/// Pings the brain each period, and drops it when it sent no frame since the last ping.
fn heartbeat(c: *Connection) void {
    // Only a socket has pings, so `session` starts the heartbeat only on one.
    std.debug.assert(c.wire == .socket);
    while (true) {
        c.io.sleep(.fromMilliseconds(@intCast(c.heartbeat_ms)), .awake) catch return;
        if (!c.heard.swap(false, .acq_rel)) {
            c.unresponsive.store(true, .release);
            c.wire.socket.shutdown(c.io, .both) catch {};
            return;
        }
        writeFrame(c, .ping, "") catch return;
    }
}

/// Frees the slots of calls that ended.
fn reap(c: *Connection) void {
    reapSlots(c, &c.slots);
    reapSlots(c, &c.step_slots);
}

fn reapSlots(c: *Connection, slots: []?*Slot) void {
    for (slots) |*slot| if (slot.*) |s| {
        c.mutex.lockUncancelable(c.io);
        const done = s.done;
        c.mutex.unlock(c.io);
        if (!done) continue;
        s.future.await(c.io);
        free(c, slot);
    };
}

fn free(c: *Connection, slot: *?*Slot) void {
    const s = slot.*.?;
    if (s.cells) |cells| c.steps.?.leave(cells);
    s.arena.deinit();
    c.gpa.destroy(s);
    slot.* = null;
}

/// Reads the upgrade request on `stream` and answers it. False when the brain lacks the token.
fn upgrade(io: std.Io, stream: std.Io.net.Stream, token: []const u8) !bool {
    var head: [8192]u8 = undefined;
    var n: u32 = 0;
    while (n < 4 or !std.mem.eql(u8, head[n - 4 .. n], "\r\n\r\n")) {
        if (n == head.len) return error.TooLong;
        var one = [_][]u8{head[n .. n + 1]};
        if (try stream.read(io, &one) == 0) return error.EndOfStream;
        n += 1;
    }
    std.debug.assert(n >= 4);
    std.debug.assert(n <= head.len);
    var key: ?[]const u8 = null;
    var bearer: ?[]const u8 = null;
    // Wins over `authorization`, which a proxy in front of the hand may read and pass on.
    var own: ?[]const u8 = null;
    var protocol: ?[]const u8 = null;
    var lines = std.mem.splitSequence(u8, head[0 .. n - 4], "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const sep = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = line[0..sep];
        const value = std.mem.trim(u8, line[sep + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "sec-websocket-key")) key = value;
        if (std.ascii.eqlIgnoreCase(
            name,
            "authorization",
        ) and std.mem.startsWith(u8, value, "Bearer ")) bearer = value["Bearer ".len..];
        if (std.ascii.eqlIgnoreCase(name, @import("hand.zig").token_header)) own = value;
        if (std.ascii.eqlIgnoreCase(name, "sec-websocket-protocol")) {
            var values = std.mem.splitScalar(u8, value, ',');
            if (std.mem.eql(
                u8,
                std.mem.trim(u8, values.first(), " "),
                "bearer",
            )) if (values.next()) |v| {
                protocol = std.mem.trim(u8, v, " ");
            };
        }
    }
    var buf: [512]u8 = undefined;
    var w = stream.writer(io, &buf);
    if (own) |value| bearer = value;
    const offered = bearer orelse protocol;
    const refused = offered == null or !std.mem.eql(u8, offered.?, token);
    // A wrong subprotocol token is refused after the upgrade, with close code 1008 and its text,
    // and any other wrong credential with a 401.
    if (key == null or (refused and (bearer != null or protocol == null))) {
        try w.interface.writeAll(
            "HTTP/1.1 401 Unauthorized\r\ncontent-length: 25\r\n\r\ninvalid runner credential",
        );
        try w.interface.flush();
        return false;
    }
    std.debug.assert(key != null);
    if (refused) std.debug.assert(bearer == null);
    try w.interface.print(
        "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: " ++
            "websocket\r\nSec-WebSocket-Accept: {s}\r\n",
        .{&ws.acceptKey(key.?)},
    );
    // A brain that sent the token as a subprotocol gets `bearer` back.
    if (protocol != null) try w.interface.writeAll("Sec-WebSocket-Protocol: bearer\r\n");
    try w.interface.writeAll("\r\n");
    if (refused) {
        var head_: [ws.max_header]u8 = undefined;
        const reason = "\x03\xf0invalid runner credential";
        try w.interface.writeAll(ws.header(&head_, .close, true, reason.len, null));
        try w.interface.writeAll(reason);
    }
    try w.interface.flush();
    return !refused;
}

/// Runs a call, or a `Notices` wait, on its own task, in a free slot or the oldest's.
fn spawn(c: *Connection, call: decide.Call) !void {
    // The reader drops cells itself, so a drop never takes those of a later step, and never waits
    // for a slot.
    if (call.cell) |cell| if (cell.does == .drop) {
        try c.steps.?.drop(call.session, cell.run, cell.does.drop);
        return answerCell(c, call, .{ .ok = "null" });
    };
    if (call.cell != null) for (c.step_slots) |slot| {
        if (slot == null) break;
    } else return answerCell(c, call, .{ .err = "the hand runs too many scripts; nothing ran" });
    const slots: []?*Slot = if (call.cell == null) &c.slots else &c.step_slots;
    const slot = for (slots) |*slot| {
        if (slot.* == null) break slot;
    } else oldest: {
        slots[0].?.future.await(c.io);
        free(c, &slots[0]);
        break :oldest &slots[0];
    };
    const s = try c.gpa.create(Slot);
    s.* = .{ .arena = .init(c.gpa), .call = call };
    errdefer {
        s.arena.deinit();
        c.gpa.destroy(s);
    }
    const a = s.arena.allocator();
    s.call.session = try a.dupe(u8, call.session);
    s.call.turn = try a.dupe(u8, call.turn);
    s.call.call_id = try a.dupe(u8, call.call_id);
    s.call.name = try a.dupe(u8, call.name);
    s.call.input = try a.dupe(u8, call.input);
    s.call.model = try a.dupe(u8, call.model);
    if (call.cell) |cell| {
        if (cell.does == .step) s.call.cell.?.does.step.data = try a.dupe(u8, cell.does.step.data);
        // The reader takes the cells here, so a `CellDrop` after this one waits for it.
        s.cells = try c.steps.?.enter(call.session, cell.run);
    }
    slot.* = s;
    // A host without threads runs the call here, to its end.
    s.future = c.io.concurrent(runCall, .{ c, s }) catch c.io.async(runCall, .{ c, s });
}

/// Answers a cell operation on the reader's own task.
fn answerCell(c: *Connection, call: decide.Call, result: core.remote.Result) !void {
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena.deinit();
    c.mutex.lockUncancelable(c.io);
    const text = c.server.finish(arena.allocator(), call, .{ .cell = result });
    c.mutex.unlock(c.io);
    try writeFrame(c, .text, try text);
}

/// Stops call `id`, which ends with the `CALL_CANCELLED` reply unless it ended first.
fn stop(c: *Connection, id: u64) void {
    for (&c.slots) |*slot| if (slot.*) |s| {
        if (s.call.id != id) continue;
        c.mutex.lockUncancelable(c.io);
        s.cancelled = !s.done;
        c.mutex.unlock(c.io);
        s.future.cancel(c.io);
        free(c, slot);
    };
    // A script that computes reads no cancel, and the reader must not wait for its end. The step
    // answers `CALL_CANCELLED` once it ends, or its report if that went first.
    for (&c.step_slots) |*slot| if (slot.*) |s| {
        if (s.call.id != id) continue;
        c.mutex.lockUncancelable(c.io);
        s.cancelled = !s.done;
        c.mutex.unlock(c.io);
    };
}

/// Runs one call on its task, then sends the reply the server writes for it.
fn runCall(c: *Connection, s: *Slot) void {
    const ran = callRun(c, s) catch return;
    // A stopped call's command passes the cancel on with `recancel`, and the reply still goes
    // out, so the write runs with cancelation blocked and the cancel stays pending past it.
    const protection = c.io.swapCancelProtection(.blocked);
    defer _ = c.io.swapCancelProtection(protection);
    c.mutex.lockUncancelable(c.io);
    // Done before the reply goes out, so a brain that answers the reply with a new request
    // finds the session idle.
    std.debug.assert(!s.done);
    s.done = true;
    const text = c.server.finish(s.arena.allocator(), s.call, ran);
    c.mutex.unlock(c.io);
    writeFrame(c, .text, text catch return) catch {};
}

/// How the call ended, its strings in the slot's arena.
fn callRun(c: *Connection, s: *Slot) error{OutOfMemory}!decide.Ran {
    const arena = s.arena.allocator();
    if (s.call.notices_ms) |ms| return noticesRun(c, s, ms);
    if (s.call.cell) |cell| {
        const result = try c.steps.?.perform(arena, s.cells.?, cell.does);
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        return if (s.cancelled) .cancelled else .{ .cell = result };
    }
    // The codex tools run as the codex harness runs them, and the rest as the Claude
    // harness does.
    const codex = std.mem.eql(
        u8,
        s.call.name,
        "exec_command",
    ) or std.mem.eql(u8, s.call.name, "apply_patch");
    const workspace = if (codex) c.codex else c.workspace;
    if (!codex) c.serial.lock(c.io) catch return .cancelled;
    defer if (!codex) c.serial.unlock(c.io);
    // The hand gives Read the call's budget as its room.
    if (!codex) workspace.background = s.call.background;
    if (!codex) workspace.tools.resumed = !s.call.flags.fresh;
    if (!codex) workspace.tools.read_room = if (s.call.budget == std.math.maxInt(
        u64,
    )) null else s.call.budget;
    const ran = if (codex) try workspace.codexCall(
        s.call.name,
        s.call.input,
        s.call.model,
        s.call.budget,
    ) else try workspace.run(s.call.name, s.call.input, s.call.call_id);
    defer workspace.gpa.free(ran.text);
    // Background tasks that ended join the call's output. A codex call leaves them to the Claude
    // tool that holds `serial`, since an agent's command must not wait for its lead's Bash.
    const tail: []const []const u8 = if (!codex)
        try drain(c, arena)
    else if (c.serial.tryLock()) tail: {
        defer c.serial.unlock(c.io);
        break :tail try drain(c, arena);
    } else &.{};
    c.mutex.lockUncancelable(c.io);
    const cancelled = s.cancelled;
    c.mutex.unlock(c.io);
    if (cancelled) return .cancelled;
    return .{
        .output = .{
            .text = try arena.dupe(u8, ran.text),
            .is_error = ran.is_error,
            .notices = tail,
        },
    };
}

/// Every notice of a background task not reported yet, in `arena`. The caller holds `serial`.
fn drain(c: *Connection, arena: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
    var notices: std.ArrayList([]const u8) = .empty;
    while (try c.workspace.nextNotice()) |text| {
        defer c.gpa.free(text);
        try notices.append(arena, try arena.dupe(u8, text));
    }
    return notices.items;
}

/// A `Notices` request: the notices not reported yet, and when there are none while a task
/// runs, those that arrive within `ms`.
/// The hand's tasks are one table, not one per session.
fn noticesRun(c: *Connection, s: *Slot, ms: u64) error{OutOfMemory}!decide.Ran {
    const arena = s.arena.allocator();
    c.serial.lock(c.io) catch return .cancelled;
    var notices = drain(c, arena);
    var busy = c.workspace.busy();
    c.serial.unlock(c.io);
    if ((try notices).len == 0 and busy) {
        _ = c.workspace.waitForNotice(
            .{ .duration = .{ .raw = .fromMilliseconds(@intCast(ms)), .clock = .awake } },
        );
        c.serial.lockUncancelable(c.io);
        notices = drain(c, arena);
        busy = c.workspace.busy();
        c.serial.unlock(c.io);
    }
    return .{ .notices = .{ .notices = try notices, .busy = busy } };
}

/// Reads until a text message, answering pings. Null when the brain closed the connection.
fn readText(c: *Connection) !?[]const u8 {
    while (true) {
        std.debug.assert(c.pending.len <= c.input.len);
        if (c.wire == .lines) {
            if (try c.lines.take(&c.pending)) |line| return line;
            const n = try c.wire.read(c.io, &c.input);
            if (n == 0) return null;
            c.pending = c.input[0..n];
            continue;
        }
        if (c.pending.len > 0) c.pending = c.pending[c.reader.push(c.pending)..];
        const message = try c.reader.next();
        if (c.reader.reply) |r| {
            c.reader.reply = null;
            try writeFrame(c, r.opcode, r.bytes());
        }
        if (message != null) c.heard.store(true, .release);
        if (message) |m| switch (m) {
            .text => |t| return t,
            .close => return null,
            else => continue,
        };
        if (c.pending.len > 0) continue;
        const n = try c.wire.read(c.io, &c.input);
        if (n == 0) {
            try c.reader.finish();
            return null;
        }
        c.pending = c.input[0..n];
    }
}

fn writeFrame(c: *Connection, opcode: ws.Opcode, payload: []const u8) !void {
    // Calls end on their own tasks, and the heartbeat pings from its own, so one frame is
    // written at a time.
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    std.debug.assert(c.wire != .down);
    var stamped: std.heap.ArenaAllocator = .init(c.gpa);
    defer stamped.deinit();
    const text = if (opcode == .text) try c.server.stamp(stamped.allocator(), payload) else payload;
    if (c.wire == .lines) {
        // Text frames only, one a line: JSON escapes every newline inside a frame.
        if (opcode != .text) return;
        return c.wire.writeFrame(c.io, text, "\n");
    }
    var head: [ws.max_header]u8 = undefined;
    try c.wire.writeFrame(c.io, ws.header(&head, opcode, true, text.len, null), text);
}

/// One connection accepted and served, for the test below.
const TestHand = struct {
    listener: std.Io.net.Server,
    workspace: *Workspace,
    heartbeat_ms: u64 = 20_000,
    /// The hand's decisions, kept across connections as `run` keeps them, made on first use.
    server: ?Server = null,
    /// The brain's cells, kept across connections as `run` keeps them, made on first use.
    steps: ?Steps = null,
    outcome: ?Outcome = null,
    pricing: ?pricing.Pricing = null,
    runtime_id: []const u8 = "r",
    /// Runs cells in a Zembed sandbox.
    cells: ?*CellRuntime = null,
    /// The server's bound on kept reply bytes, when a test sets a small one.
    max_kept_bytes: ?u32 = null,

    fn run(t: *TestHand, gpa: std.mem.Allocator, io: std.Io) !void {
        const buffer = try gpa.alloc(u8, max_frame_bytes);
        defer gpa.free(buffer);
        var codex: Workspace = .init(gpa, io, t.workspace.root);
        defer codex.deinit();
        codex.codex = true;
        const stream = try t.listener.accept(io);
        defer stream.close(io);
        const options: Options = .{
            .name = "h1",
            .token = "t",
            .workspace = t.workspace.root,
            .platform = "linux",
            .os_version = "x",
            .shell = "bash",
            .is_git = false,
            .runtime_id = t.runtime_id,
            .pricing = t.pricing,
            .cells = t.cells,
        };
        if (t.steps == null) if (t.cells) |cells| {
            t.steps = .{ .gpa = gpa, .io = io, .runtime = cells.runtime };
        };
        if (t.server == null) {
            t.server = try .init(gpa, options.server());
            if (t.max_kept_bytes) |m| t.server.?.memory.options.max_kept_bytes = m;
        }
        var c: Connection = .{
            .gpa = gpa,
            .io = io,
            .wire = .{ .socket = stream },
            .reader = .init(.server, buffer),
            .workspace = t.workspace,
            .codex = &codex,
            .server = &t.server.?,
            .heartbeat_ms = t.heartbeat_ms,
            .cells = t.cells,
            .steps = if (t.steps) |*s| s else null,
        };
        const upgraded = upgrade(io, stream, options.token) catch {
            t.outcome = .dropped;
            return;
        };
        t.outcome = if (upgraded) session(&c) else .refused;
    }
};

/// Names a background task's directory and id, which differ by product and draw, in a reply's
/// text.
fn nameTasks(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var named = try std.mem.replaceOwned(
        u8,
        arena,
        text,
        "/tmp/zeptos/local/tasks/",
        "<tasks>/",
    );
    for ([_][]const u8{ "with ID: ", "<tasks>/", "<task-id>" }) |marker| {
        var at: u32 = 0;
        while (std.mem.indexOfPos(u8, named, at, marker)) |i| {
            const from = i + marker.len;
            if (from + 9 > named.len) break;
            named = try std.mem.concat(
                arena,
                u8,
                &.{ named[0..from], "<task>", named[from + 9 ..] },
            );
            // A reply's text fits a frame, which `max_frame_bytes` bounds.
            at = @intCast(from);
        }
    }
    return named;
}

/// Names the measured times of a cell's result in a reply's text: the wall time of its header and
/// how long a nested call still running at a yield ran.
fn nameTimes(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var named = text;
    for ([_][2][]const u8{ .{ "Wall time ", " seconds" }, .{ "running for ", " s" } }) |span| {
        var at: u32 = 0;
        while (std.mem.indexOfPos(u8, named, at, span[0])) |i| {
            const from = i + span[0].len;
            const end = std.mem.indexOfPos(u8, named, from, span[1]) orelse break;
            named = try std.mem.concat(arena, u8, &.{ named[0..from], "<t>", named[end..] });
            at = @intCast(from);
        }
    }
    return named;
}

/// Names the machine facts of a reply value as the golden names them.
fn nameFacts(arena: std.mem.Allocator, value: *std.json.Value) !void {
    switch (value.*) {
        .object => |*o| for (o.keys(), o.values()) |k, *v| {
            // `zeptos`'s Claude Bash writes no structured result, so a recorded one reads as null.
            if (std.mem.eql(
                u8,
                k,
                "structured_result",
            ) and v.* == .object and v.object.get(
                "stdout",
            ) != null) v.* = .null else if (std.mem.eql(u8, k, "wall_time_seconds")) v.* = .{
                .string = "<seconds>",
            } else if (std.mem.eql(u8, k, "chunk_id")) v.* = .{
                .string = "<chunk>",
            } else if (std.mem.eql(
                u8,
                k,
                "Err",
            ) and std.mem.startsWith(u8, v.string, "remote frame of ")) {
                // The unsent frame's size counts the fields above, which differ.
                const s = v.string;
                v.* = .{
                    .string = try std.mem.concat(
                        arena,
                        u8,
                        &.{
                            "remote frame of <n>",
                            s[std.mem.indexOf(u8, s, " bytes exceeds").?..],
                        },
                    ),
                };
            } else if ((std.mem.eql(
                u8,
                k,
                "output_prefix",
            ) or std.mem.eql(
                u8,
                k,
                "output",
            )) and v.* == .string and std.mem.startsWith(u8, v.string, "Chunk ID: ")) {
                // The text's first two lines hold the chunk id and the wall time.
                const s = v.string;
                const second = std.mem.indexOfScalarPos(
                    u8,
                    s,
                    std.mem.indexOfScalar(u8, s, '\n').? + 1,
                    '\n',
                ).?;
                v.* = .{
                    .string = try std.mem.concat(
                        arena,
                        u8,
                        &.{ "Chunk ID: <chunk>\nWall time: <seconds> seconds", s[second..] },
                    ),
                };
            } else try nameFacts(arena, v);
        },
        else => {},
    }
}

test "a cell's call on the hand gets the recorded tools-only hand reply" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The recorded hand's replies to the call and to `CancelTurn`, in order, from
    // tests/golden/hand-cell-call.
    const golden = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "tests/golden/hand-cell-call/frames.jsonl",
        arena,
        .limited(1 << 20),
    );
    const Line = struct {
        from: []const u8,
        frame: ?struct { type: []const u8, result: ?struct { Ok: std.json.Value } = null } = null,
    };
    var want: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, golden, "\n"), '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSliceLeaky(
            Line,
            arena,
            line,
            .{ .ignore_unknown_fields = true },
        );
        const frame = parsed.frame orelse continue;
        if (!std.mem.eql(u8, frame.type, "reply")) continue;
        try want.append(arena, try std.json.Stringify.valueAlloc(arena, frame.result.?.Ok, .{}));
    }
    try std.testing.expectEqual(2, want.items.len);

    var root: [std.fs.max_path_bytes]u8 = undefined;
    var workspace: Workspace = .init(
        gpa,
        io,
        root[0..try std.Io.Dir.cwd().realPathFile(io, ".", &root)],
    );
    defer workspace.deinit();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var t: TestHand = .{ .listener = try address.listen(io, .{}), .workspace = &workspace };
    defer {
        if (t.server) |*server| server.deinit();
        t.listener.deinit(io);
    }
    var future = try io.concurrent(TestHand.run, .{ &t, gpa, io });
    const Hand = @import("hand.zig").Hand;
    const hand = try Hand.dial(
        gpa,
        io,
        .{
            .url = try arena.print("ws://127.0.0.1:{d}/", .{t.listener.socket.address.getPort()}),
            .token = "t",
        },
        40_000,
    );
    // A failed check still closes the hand, so the served connection ends and the test fails
    // instead of waiting on it.
    var open = true;
    defer if (open) {
        hand.close();
        future.await(io) catch {};
    };
    try std.testing.expectEqualStrings("h1", hand.name);
    try std.testing.expectEqual(@as(u32, 12), hand.tools);
    const session_id = "01a1f8c8-bd08-7000-bda7-0c8646608763";
    const value = try hand.request(arena, .{ .call = .{ .name = "exec_command", .input = "{\"cmd\":\"echo hi\"}", .context = .{
        .model = "custom-gpt",
        .session_id = session_id,
        .call_id = "call_zcCell/code-1",
        .turn_id = session_id ++ ":1",
        .output_token_budget = 10000,
    } } }, .{});
    var got = try std.json.parseFromSliceLeaky(std.json.Value, arena, value, .{});
    try nameFacts(arena, &got);
    try std.testing.expectEqualStrings(
        want.items[0],
        try std.json.Stringify.valueAlloc(arena, got, .{}),
    );
    try std.testing.expectEqualStrings(
        want.items[1],
        try hand.request(arena, .{ .cancel_turn = .{ .session_id = session_id } }, .{}),
    );
    open = false;
    hand.close();
    try future.await(io);
    try std.testing.expectEqual(Outcome.closed, t.outcome.?);
}

/// A `Call` request frame for `exec_command` with `cmd`, in session `s`, turn `s:1`.
fn testCall(arena: std.mem.Allocator, id: u64, call_id: []const u8, cmd: []const u8) ![]const u8 {
    return arena.print(
        "{{\"type\":\"request\",\"id\":{d},\"operation\":{{\"Call\":{{\"name\":\"exec_command\"," ++
            "\"input\":{{\"cmd\":\"{s}\"}},\"context\":{{\"model\":\"m\",\"session_id\":\"s\",\"" ++
            "call_id\":\"{s}\",\"turn_id\":\"s:1\",\"output_token_budget\":1,\"instruction_revis" ++
            "ion\":null,\"host_context\":null}}}}}}}}",
        .{ id, cmd, call_id },
    );
}

/// The next reply's id and its `Err` text, or null for an `Ok`.
fn testReply(hand: anytype, arena: std.mem.Allocator) !struct { u64, ?[]const u8 } {
    while (true) switch (try hand.readFrame(arena)) {
        .reply => |r| return .{ r.id, switch (r.result) {
            .ok => null,
            .err => |e| e,
        } },
        else => {},
    };
}

/// Serves the brain's first connection, then a second one as the same hand, or with `restart`
/// as a hand that restarted: a new runtime that kept nothing.
fn serveTwice(t: *TestHand, gpa: std.mem.Allocator, io: std.Io, restart: bool) !void {
    try t.run(gpa, io);
    if (restart) {
        t.server.?.deinit();
        t.server = null;
        t.runtime_id = "r2";
    }
    try t.run(gpa, io);
}

/// Shuts the brain's socket once the call it runs has started, as a network that drops would.
fn dropWhenStarted(io: std.Io, dir: std.Io.Dir, socket: std.Io.net.Stream) void {
    while (true) {
        dir.access(io, "started", .{}) catch {
            io.sleep(.fromMilliseconds(10), .awake) catch return;
            continue;
        };
        socket.shutdown(io, .both) catch {};
        return;
    }
}

test "a brain whose connection drops mid-call dials again and resumes it, so the call runs once" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Hand = @import("hand.zig").Hand;
    for ([_]bool{ false, true }) |restart| {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root: [std.fs.max_path_bytes]u8 = undefined;
        var workspace: Workspace = .init(
            gpa,
            io,
            root[0..try tmp.dir.realPathFile(io, ".", &root)],
        );
        defer workspace.deinit();
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var t: TestHand = .{ .listener = try address.listen(io, .{}), .workspace = &workspace };
        defer {
            if (t.server) |*server| server.deinit();
            t.listener.deinit(io);
        }
        var future = try io.concurrent(serveTwice, .{ &t, gpa, io, restart });
        const hand = try Hand.dial(
            gpa,
            io,
            .{
                .url = try arena.print("ws://127.0.0.1:{d}/", .{t.listener.socket.address.getPort()}),
                .token = "t",
            },
            40_000,
        );
        var dropper = try io.concurrent(dropWhenStarted, .{ io, tmp.dir, hand.wire.socket });
        // The call counts its runs in a file, so a second run shows as a second line.
        const output = hand.call(arena, .{ .call = .{ .name = "exec_command", .input = "{\"cmd\":\"echo run >> runs; touch started; sleep 0.5; echo done\"}", .context = .{
            .model = "m",
            .session_id = "s",
            .call_id = "c1",
            .turn_id = "s:1",
            .output_token_budget = 2500,
            .host_context = "h",
        } } }, .{});
        dropper.await(io);
        if (restart) {
            // The new runtime lost the call, so its outcome is unknown and it is not sent again.
            try std.testing.expectError(error.Dropped, output);
        } else {
            const o = try output;
            try std.testing.expect(std.mem.endsWith(u8, o.output, "done\n"));
        }
        hand.close();
        try future.await(io);
        try std.testing.expectEqualStrings(
            "run\n",
            try tmp.dir.readFileAlloc(io, "runs", arena, .limited(64)),
        );
    }
}

test "calls overlap, and a cancel stops the one it names with the cancel reply" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root: [std.fs.max_path_bytes]u8 = undefined;
    var workspace: Workspace = .init(
        gpa,
        io,
        root[0..try std.Io.Dir.cwd().realPathFile(io, ".", &root)],
    );
    defer workspace.deinit();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var t: TestHand = .{ .listener = try address.listen(io, .{}), .workspace = &workspace };
    defer {
        if (t.server) |*server| server.deinit();
        t.listener.deinit(io);
    }
    var future = try io.concurrent(TestHand.run, .{ &t, gpa, io });
    const hand = try @import(
        "hand.zig",
    ).Hand.dial(
        gpa,
        io,
        .{
            .url = try arena.print("ws://127.0.0.1:{d}/", .{t.listener.socket.address.getPort()}),
            .token = "t",
        },
        40_000,
    );
    var open = true;
    defer if (open) {
        hand.close();
        future.await(io) catch {};
    };
    const started: std.Io.Timestamp = .now(io, .awake);
    try hand.send(try testCall(arena, 1, "slow", "sleep 30; echo late"));
    // The same id again while the call runs: the call runs once.
    try hand.send(try testCall(arena, 1, "slow", "sleep 30; echo late"));
    try hand.send(try testCall(arena, 3, "fast", "echo hi"));
    // The fast call answers while the slow one runs.
    try std.testing.expectEqual(@as(u64, 3), (try testReply(hand, arena))[0]);
    try hand.send(
        "{\"type\":\"request\",\"id\":2,\"operation\":{\"CancelCall\":{\"session_id\":\"s\",\"ca" ++
            "ll_id\":\"slow\"}}}",
    );
    const stopped = try testReply(hand, arena);
    try std.testing.expectEqual(@as(u64, 1), stopped[0]);
    try std.testing.expectEqualStrings(decide.call_cancelled, stopped[1].?);
    const cancel = try testReply(hand, arena);
    try std.testing.expectEqual(@as(u64, 2), cancel[0]);
    try std.testing.expectEqual(@as(?[]const u8, null), cancel[1]);
    try std.testing.expect(started.untilNow(io, .awake).toMilliseconds() < 10_000);
    open = false;
    hand.close();
    try future.await(io);
    try std.testing.expectEqual(Outcome.closed, t.outcome.?);
}

test "a reused request id runs again unless its request was resumable, since the hand keeps only resumable replies, and a dropped one never runs again" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root: [std.fs.max_path_bytes]u8 = undefined;
    var workspace: Workspace = .init(
        gpa,
        io,
        root[0..try std.Io.Dir.cwd().realPathFile(io, ".", &root)],
    );
    defer workspace.deinit();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    // Two `exec_command` replies of about 500 bytes each fit, and a third drops the oldest.
    var t: TestHand = .{
        .listener = try address.listen(io, .{}),
        .workspace = &workspace,
        .max_kept_bytes = 1200,
    };
    defer {
        if (t.server) |*server| server.deinit();
        t.listener.deinit(io);
    }
    var future = try io.concurrent(TestHand.run, .{ &t, gpa, io });
    const hand = try @import(
        "hand.zig",
    ).Hand.dial(
        gpa,
        io,
        .{
            .url = try arena.print("ws://127.0.0.1:{d}/", .{t.listener.socket.address.getPort()}),
            .token = "t",
        },
        40_000,
    );
    var open = true;
    defer if (open) {
        hand.close();
        future.await(io) catch {};
    };
    const output = struct {
        fn of(h: anytype, a: std.mem.Allocator) ![]const u8 {
            while (true) switch (try h.readFrame(a)) {
                .reply => |r| return switch (r.result) {
                    .ok, .err => |text| text,
                },
                else => {},
            };
        }
    }.of;
    const resumable = struct {
        fn of(a: std.mem.Allocator, frame: []const u8) ![]const u8 {
            return std.mem.concat(a, u8, &.{ frame[0 .. frame.len - 1], ",\"resumable\":true}" });
        }
    }.of;
    // Each output fits the call's budget of one token, four bytes.
    // Without `resumable` the hand keeps nothing, so the second request with id 1 runs.
    try hand.send(try testCall(arena, 1, "c1", "echo x1"));
    try std.testing.expect(std.mem.indexOf(u8, try output(hand, arena), "x1") != null);
    try hand.send(try testCall(arena, 1, "c2", "echo x2"));
    try std.testing.expect(std.mem.indexOf(u8, try output(hand, arena), "x2") != null);
    // With it the kept reply answers the id again, and the command does not run twice.
    try hand.send(try resumable(arena, try testCall(arena, 2, "c3", "echo x3")));
    try std.testing.expect(std.mem.indexOf(u8, try output(hand, arena), "x3") != null);
    try hand.send(try resumable(arena, try testCall(arena, 2, "c4", "echo x4")));
    try std.testing.expect(std.mem.indexOf(u8, try output(hand, arena), "x3") != null);
    // Two newer kept replies pass the byte bound, so id 2's is dropped, and its id neither runs
    // again nor resumes, while the newer ones still answer from what the hand keeps.
    try hand.send(try resumable(arena, try testCall(arena, 3, "c5", "echo x5")));
    try std.testing.expect(std.mem.indexOf(u8, try output(hand, arena), "x5") != null);
    try hand.send(try resumable(arena, try testCall(arena, 4, "c6", "echo x6")));
    try std.testing.expect(std.mem.indexOf(u8, try output(hand, arena), "x6") != null);
    try hand.send(try resumable(arena, try testCall(arena, 2, "c7", "echo x7")));
    try std.testing.expectStringStartsWith(
        try output(hand, arena),
        "the hand dropped this operation's kept reply",
    );
    try hand.send("{\"type\":\"resume\",\"pending\":[2,3,4]}");
    try std.testing.expectStringStartsWith(
        try output(hand, arena),
        "the hand dropped this operation's kept reply",
    );
    try std.testing.expect(std.mem.indexOf(u8, try output(hand, arena), "x5") != null);
    try std.testing.expect(std.mem.indexOf(u8, try output(hand, arena), "x6") != null);
    // Push id 2 past all 4,096 dropped replies. A literal repeat must still fail closed,
    // while an attachment with a lower starting id remains usable.
    for (5..4102) |id| {
        try hand.send(try arena.print(
            "{{\"type\":\"request\",\"id\":{d},\"operation\":\"Capabilities\"}}",
            .{id},
        ));
        try std.testing.expectEqual(id, (try testReply(hand, arena))[0]);
    }
    try hand.send(try resumable(arena, try testCall(arena, 2, "c7", "echo x7")));
    try std.testing.expectStringStartsWith(
        try output(hand, arena),
        "the hand dropped this operation's kept reply",
    );
    try hand.send(try resumable(arena, try testCall(arena, 1, "c8", "echo x8")));
    try std.testing.expect(std.mem.indexOf(u8, try output(hand, arena), "x8") != null);
    open = false;
    hand.close();
    try future.await(io);
    try std.testing.expectEqual(Outcome.closed, t.outcome.?);
}

test "the heartbeat keeps a brain that answers pings, and drops one that does not" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root: [std.fs.max_path_bytes]u8 = undefined;
    var workspace: Workspace = .init(
        gpa,
        io,
        root[0..try std.Io.Dir.cwd().realPathFile(io, ".", &root)],
    );
    defer workspace.deinit();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var t: TestHand = .{
        .listener = try address.listen(io, .{}),
        .workspace = &workspace,
        .heartbeat_ms = 150,
    };
    defer {
        if (t.server) |*server| server.deinit();
        t.listener.deinit(io);
    }
    var future = try io.concurrent(TestHand.run, .{ &t, gpa, io });
    const hand = try @import(
        "hand.zig",
    ).Hand.dial(
        gpa,
        io,
        .{
            .url = try arena.print("ws://127.0.0.1:{d}/", .{t.listener.socket.address.getPort()}),
            .token = "t",
        },
        40_000,
    );
    defer hand.close();
    // A failed check still waits for the hand, which drops this brain once it stops reading.
    errdefer future.await(io) catch {};
    // A call that spans several periods, while the brain reads and answers each ping.
    try hand.send(try testCall(arena, 1, "c1", "sleep 1"));
    const ran = try testReply(hand, arena);
    try std.testing.expectEqual(@as(?[]const u8, null), ran[1]);
    // A brain that stops reading answers no ping and is dropped after two periods.
    future.await(io) catch {};
    try std.testing.expectEqual(Outcome.unresponsive, t.outcome.?);
}

test "a cell's call to a host tool that runs longer than the heartbeat still ends with the tool's answer" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.fs.max_path_bytes]u8 = undefined;
    var workspace: Workspace = .init(gpa, io, root[0..try tmp.dir.realPathFile(io, ".", &root)]);
    defer workspace.deinit();
    var cells: CellRuntime = .{ .gpa = gpa, .io = io, .runtime = @import("sandbox").default };
    defer cells.deinit();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var t: TestHand = .{
        .listener = try address.listen(io, .{}),
        .workspace = &workspace,
        .heartbeat_ms = 150,
        .cells = &cells,
    };
    defer {
        if (t.server) |*server| server.deinit();
        t.listener.deinit(io);
    }
    var future = try io.concurrent(TestHand.run, .{ &t, gpa, io });
    const Hand = @import("hand.zig").Hand;
    const hand = try Hand.dial(
        gpa,
        io,
        .{
            .url = try arena.print("ws://127.0.0.1:{d}/", .{t.listener.socket.address.getPort()}),
            .token = "t",
        },
        40_000,
    );
    var open = true;
    defer if (open) {
        hand.close();
        future.await(io) catch {};
    };
    // The host tool takes four heartbeat periods, as a long plugin tool would.
    const Slow = struct {
        fn run(
            ctx: *anyopaque,
            a: std.mem.Allocator,
            name: []const u8,
            input: []const u8,
            call_id: []const u8,
        ) error{OutOfMemory}!@import("hand.zig").HostResult {
            _ = .{ a, name, input, call_id };
            const slow_io: *const std.Io = @ptrCast(@alignCast(ctx));
            slow_io.sleep(.fromMilliseconds(600), .awake) catch {};
            return .{ .text = "sunny in Paris", .failed = false };
        }
    };
    var io_ctx = io;
    const value = try hand.request(arena, .{ .execute = .{
        .input = "\"const r = await tools.weather({ city: 'Paris' });\\ntext(r);\"",
        .context = .{
            .model = "m",
            .session_id = "s",
            .call_id = "c1",
            .turn_id = "s:1",
            .output_token_budget = 10_000,
        },
        .harness = "codex",
        .host_tools = &.{"weather"},
    } }, .{
        .alone = true,
        .host_tools = .{ .names = &.{"weather"}, .ctx = &io_ctx, .run = Slow.run },
    });
    try std.testing.expect(std.mem.indexOf(u8, value, "sunny in Paris") != null);
    open = false;
    hand.close();
    try future.await(io);
    // A ping that crosses the close resets the connection, so the hand may miss the close frame.
    try std.testing.expect(t.outcome.? != .unresponsive);
}

test "a hand runs exec and wait as cells, with nested calls, the store, cancels, and refusals, as recorded" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.fs.max_path_bytes]u8 = undefined;
    var workspace: Workspace = .init(gpa, io, root[0..try tmp.dir.realPathFile(io, ".", &root)]);
    defer workspace.deinit();
    var cells: CellRuntime = .{ .gpa = gpa, .io = io, .runtime = @import("sandbox").default };
    defer cells.deinit();
    for ([_][]const u8{ "run", "cancel", "callback", "cap" }) |name| try probeWith(
        arena,
        &workspace,
        "tests/golden/hand-cells/",
        name,
        null,
        &cells,
    );
}

/// Orders reply frames by their request id, which each starts with as `{"type":"reply","id":N`.
fn byReplyId(_: void, a: []const u8, b: []const u8) bool {
    return replyId(a) < replyId(b);
}

fn replyId(text: []const u8) u64 {
    const key = "\"id\":";
    const at = (std.mem.indexOf(u8, text, key) orelse return 0) + key.len;
    var end = at;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return std.fmt.parseInt(u64, text[at..end], 10) catch 0;
}

/// Sends a probe's steps to a served hand and compares each reply, charge included, with the one
/// the recorded hand sent, after naming the workspace, tasks, and machine facts.
fn probeWith(
    arena: std.mem.Allocator,
    workspace: *Workspace,
    dir: []const u8,
    name: []const u8,
    rules: ?pricing.Pricing,
    cells: ?*CellRuntime,
) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // Each step is a frame the recorded hand received and how many replies the probe then read.
    const Step = struct { send: std.json.Value, wait: u32 = 1 };
    const steps = try std.Io.Dir.cwd().readFileAlloc(
        io,
        try arena.print("{s}{s}.steps.jsonl", .{ dir, name }),
        arena,
        .limited(1 << 20),
    );
    const replies = try std.Io.Dir.cwd().readFileAlloc(
        io,
        try arena.print("{s}{s}.replies.jsonl", .{ dir, name }),
        arena,
        .limited(1 << 20),
    );
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var t: TestHand = .{
        .listener = try address.listen(io, .{}),
        .workspace = workspace,
        .pricing = rules,
        .cells = cells,
    };
    defer {
        if (t.server) |*server| server.deinit();
        t.listener.deinit(io);
    }
    var future = try io.concurrent(TestHand.run, .{ &t, gpa, io });
    const hand = try @import(
        "hand.zig",
    ).Hand.dial(
        gpa,
        io,
        .{
            .url = try arena.print("ws://127.0.0.1:{d}/", .{t.listener.socket.address.getPort()}),
            .token = "t",
        },
        40_000,
    );
    var open = true;
    defer if (open) {
        hand.close();
        future.await(io) catch {};
    };
    var want = std.mem.splitScalar(u8, std.mem.trimEnd(u8, replies, "\n"), '\n');
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, steps, "\n"), '\n');
    while (lines.next()) |line| {
        const step = try std.json.parseFromSliceLeaky(Step, arena, line, .{});
        try hand.send(try std.json.Stringify.valueAlloc(arena, step.send, .{}));
        // The replies a step waits for come in the order their calls end, which concurrent calls
        // race for, so both sides are compared in id order.
        const gots = try arena.alloc([]const u8, step.wait);
        const raws = try arena.alloc([]const u8, step.wait);
        for (gots, raws) |*got, *raw| {
            got.* = while (true) {
                const text = try hand.readText(arena);
                // A cell's callbacks to the brain's host tools go out as the replies do.
                if (std.mem.indexOf(
                    u8,
                    text,
                    "\"type\":\"reply\"",
                ) != null or std.mem.indexOf(u8, text, "\"type\":\"callback") != null) break text;
            };
            raw.* = want.next().?;
        }
        std.mem.sort([]const u8, gots, {}, byReplyId);
        std.mem.sort([]const u8, raws, {}, byReplyId);
        for (gots, raws) |got, raw| {
            // A charge is compared as bytes, since its number is written as serde_json writes it.
            if (std.mem.indexOf(u8, raw, ",\"charge\":")) |at| {
                try std.testing.expectEqualStrings(
                    raw[at..],
                    got[std.mem.indexOf(u8, got, ",\"charge\":") orelse got.len ..],
                );
            }
            // The probe's workspace was /tmp/selhw, and times and chunk ids are named.
            const expected = try nameTimes(
                arena,
                try nameTasks(arena, try std.mem.replaceOwned(u8, arena, raw, "/tmp/selhw", "<w>")),
            );
            var a = try std.json.parseFromSliceLeaky(std.json.Value, arena, expected, .{});
            var b = try std.json.parseFromSliceLeaky(
                std.json.Value,
                arena,
                try nameTimes(
                    arena,
                    try nameTasks(
                        arena,
                        try std.mem.replaceOwned(u8, arena, got, workspace.root, "<w>"),
                    ),
                ),
                .{},
            );
            try nameFacts(arena, &a);
            try nameFacts(arena, &b);
            try std.testing.expectEqualStrings(
                try std.json.Stringify.valueAlloc(arena, a, .{}),
                try std.json.Stringify.valueAlloc(arena, b, .{}),
            );
        }
    }
    try std.testing.expectEqual(@as(?[]const u8, null), want.next());
    open = false;
    hand.close();
    try future.await(io);
}

test "a cell on the hand outlives a dropped connection, and a new brain finds none of its cells" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.fs.max_path_bytes]u8 = undefined;
    var workspace: Workspace = .init(gpa, io, root[0..try tmp.dir.realPathFile(io, ".", &root)]);
    defer workspace.deinit();
    var cells: CellRuntime = .{ .gpa = gpa, .io = io, .runtime = @import("sandbox").default };
    defer cells.deinit();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var t: TestHand = .{
        .listener = try address.listen(io, .{}),
        .workspace = &workspace,
        .cells = &cells,
    };
    defer {
        if (t.steps) |*steps| steps.deinit();
        if (t.server) |*server| server.deinit();
        t.listener.deinit(io);
    }
    var future = try io.concurrent(serveTwice, .{ &t, gpa, io, false });
    const hand = try @import("hand.zig").Hand.dial(gpa, io, .{
        .url = try arena.print("ws://127.0.0.1:{d}/", .{t.listener.socket.address.getPort()}),
        .token = "t",
    }, 40_000);
    defer {
        hand.close();
        future.await(io) catch {};
    }
    // The brain's own side sends each step, as a session's loop does.
    const drive = @import("drive.zig");
    const Test = struct {
        fn step(a: std.mem.Allocator, h: anytype, op: u64, payload: []const u8) ![]const u8 {
            var remote: drive.Remote = .{};
            defer remote.stopAll();
            try remote.startCell(h, .{ .session_id = "s" }, op, payload, .{ .on_hand = true });
            const job = remote.jobs.items[0];
            const result = try job.task.?.await(std.testing.io);
            job.task = null;
            return a.dupe(u8, result.text);
        }
    };
    const source = "{\"slot\":\"0\",\"source\":\"const kept = 'kept'; " ++
        "text(kept + await tools.weather({}))\"}";
    const answer = "{\"slot\":\"0\",\"call\":1,\"value\":\" sun\",\"failed\":false}";
    const began = try Test.step(arena, hand, 1, source);
    try std.testing.expect(std.mem.indexOf(u8, began, "\"tool\":\"weather\"") != null);
    hand.wire.socket.shutdown(io, .both) catch {};
    const ended = try Test.step(arena, hand, 2, answer);
    try std.testing.expect(std.mem.indexOf(u8, ended, "{\"text\":\"kept sun\"}") != null);

    // A brain that starts again names its cells anew, so an old one never takes its answer.
    _ = try Test.step(arena, hand, 3, source);
    hand.cell_run += 1;
    const lost = try Test.step(arena, hand, 4, answer);
    try std.testing.expect(std.mem.indexOf(u8, lost, "\"error\":\"the cell is not running\"") != null);
    try std.testing.expectEqual(1, t.steps.?.sessions.items.len);
}

test "a drop takes effect before the next step, and with every step slot taken" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A runtime whose operations wait for the gate, as scripts that compute would.
    const Gate = struct {
        io: std.Io,
        open: std.Io.Event = .unset,

        fn begin(
            ctx: ?*anyopaque,
            _: std.mem.Allocator,
            _: std.Io,
            _: CellRuntime.Limits,
        ) error{ OutOfMemory, Unavailable }!*anyopaque {
            return ctx.?;
        }
        fn run(
            state: *anyopaque,
            _: std.mem.Allocator,
            _: u64,
            _: []const u8,
        ) error{OutOfMemory}!CellRuntime.Reply {
            const gate: *@This() = @ptrCast(@alignCast(state));
            gate.open.waitUncancelable(gate.io);
            return .{ .status = 0, .report = "{}" };
        }
        fn cancel(_: *anyopaque, _: u64) void {}
        fn close(_: *anyopaque) void {}

        /// The sessions that hold cells, and the operations that entered and did not leave.
        fn held(steps: *Steps, testing_io: std.Io) struct { usize, usize } {
            steps.mutex.lockUncancelable(testing_io);
            defer steps.mutex.unlock(testing_io);
            var uses: usize = 0;
            for (steps.sessions.items) |session_cells| uses += session_cells.uses;
            return .{ steps.sessions.items.len, uses };
        }
    };
    var gate: Gate = .{ .io = io };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.fs.max_path_bytes]u8 = undefined;
    var workspace: Workspace = .init(gpa, io, root[0..try tmp.dir.realPathFile(io, ".", &root)]);
    defer workspace.deinit();
    var cells: CellRuntime = .{ .gpa = gpa, .io = io, .runtime = .{
        .ctx = &gate,
        .open = Gate.begin,
        .run = Gate.run,
        .cancel = Gate.cancel,
        .close = Gate.close,
    } };
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var t: TestHand = .{
        .listener = try address.listen(io, .{}),
        .workspace = &workspace,
        .cells = &cells,
    };
    defer {
        if (t.steps) |*steps| steps.deinit();
        if (t.server) |*server| server.deinit();
        t.listener.deinit(io);
    }
    var future = try io.concurrent(TestHand.run, .{ &t, gpa, io });
    const hand = try @import("hand.zig").Hand.dial(gpa, io, .{
        .url = try arena.print("ws://127.0.0.1:{d}/", .{t.listener.socket.address.getPort()}),
        .token = "t",
    }, 40_000);
    defer {
        hand.close();
        future.await(io) catch {};
    }
    const drive = @import("drive.zig");
    var remote: drive.Remote = .{};
    defer remote.stopAll();
    // The steps end before `stopAll` and `close` wait for them, also when a check fails.
    defer gate.open.set(io);
    gate.open.set(io);
    const limits: CellRuntime.Limits = .{ .on_hand = true };
    var op: u64 = 1;
    // The turn's end drops its cells, and the next turn's step follows on the same connection.
    for (0..200) |_| {
        for (0..2) |turn| {
            if (turn == 1) hand.tell(.{ .cell_drop = .{
                .session_id = "idle",
                .run = hand.cell_run,
                .op = null,
            } });
            try remote.startCell(hand, .{ .session_id = "idle" }, op, "{\"slot\":\"0\"}", limits);
            _ = try remote.jobs.items[0].task.?.await(io);
            remote.jobs.items[0].task = null;
            remote.stop(op);
            op += 1;
        }
        try std.testing.expectEqual(1, Gate.held(&t.steps.?, io)[0]);
    }

    gate.open.reset();
    const all = @import("hand.zig").max_requests;
    for (0..all) |i| {
        const name = try arena.print("busy-{d}", .{i / 2});
        try remote.startCell(hand, .{ .session_id = name }, op + i, "{\"slot\":\"0\"}", limits);
    }
    for (0..1000) |_| {
        if (Gate.held(&t.steps.?, io)[1] >= all) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.StepsBlockTheReader;
    hand.tell(.{ .cell_drop = .{ .session_id = "idle", .run = hand.cell_run, .op = null } });
    for (0..1000) |_| {
        if (Gate.held(&t.steps.?, io)[0] == all / 2) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.DropBlocksTheReader;
}

test "a host that runs no steps refuses a script's step, and starts no call for it" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    // The Node hand serves whole cells of older brains, and no steps.
    var server: Server = try .init(gpa, .{
        .name = "node",
        .workspace = "/work",
        .platform = "linux",
        .os_version = "6",
        .shell = "bash",
        .is_git = false,
        .runtime_id = "r",
        .cells = true,
    });
    defer server.deinit();
    const action = try server.receive(arena_state.allocator(), "{\"type\":\"request\",\"id\":1," ++
        "\"operation\":{\"CellStep\":{\"session_id\":\"s\",\"run\":1,\"op\":1,\"data\":\"e30=\"}}}");
    try std.testing.expect(action.start == null);
    try std.testing.expectEqual(1, action.send.len);
    try std.testing.expect(std.mem.indexOf(u8, action.send[0], "\"Err\":\"this hand has no sandbox") != null);
}

test "a wrong credential is refused with a 401 or a 1008 close" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var root: [std.fs.max_path_bytes]u8 = undefined;
    var workspace: Workspace = .init(
        gpa,
        io,
        root[0..try std.Io.Dir.cwd().realPathFile(io, ".", &root)],
    );
    defer workspace.deinit();
    // The status line a hand on `--token t` sends for each upgrade: a 401 for a wrong header,
    // and for a wrong subprotocol token the upgrade, then close code 1008 (0x03f0) with the
    // same text.
    const cases = [_][2][]const u8{
        .{ "Authorization: Bearer wrong", "HTTP/1.1 401 Unauthorized\r\n" },
        .{ "Sec-WebSocket-Protocol: bearer", "HTTP/1.1 401 Unauthorized\r\n" },
        .{ "Sec-WebSocket-Protocol: bearer, wrong", "HTTP/1.1 101 Switching Protocols\r\n" },
    };
    for (cases) |case| {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var t: TestHand = .{ .listener = try address.listen(io, .{}), .workspace = &workspace };
        defer {
            if (t.server) |*server| server.deinit();
            t.listener.deinit(io);
        }
        var future = try io.concurrent(TestHand.run, .{ &t, gpa, io });
        const stream = try (std.Io.net.IpAddress{
            .ip4 = .loopback(t.listener.socket.address.getPort()),
        }).connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var wbuf: [512]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        try w.interface.print(
            "GET / HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: " ++
                "websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: " ++
                "dGhlIHNhbXBsZSBub25jZQ==\r\n{s}\r\n\r\n",
            .{case[0]},
        );
        try w.interface.flush();
        try future.await(io);
        try std.testing.expectEqual(Outcome.refused, t.outcome.?);
        var rbuf: [1024]u8 = undefined;
        var r = stream.reader(io, &rbuf);
        const got = try r.interface.allocRemaining(gpa, .limited(1024));
        defer gpa.free(got);
        try std.testing.expectStringStartsWith(got, case[1]);
        const body = got[std.mem.indexOf(u8, got, "\r\n\r\n").? + 4 ..];
        if (case[1][9] == '4') {
            try std.testing.expectEqualStrings("invalid runner credential", body);
        } else {
            try std.testing.expect(
                std.mem.indexOf(u8, got, "\r\nSec-WebSocket-Protocol: bearer\r\n") != null,
            );
            try std.testing.expectEqualStrings("\x88\x1b\x03\xf0invalid runner credential", body);
        }
    }
}
