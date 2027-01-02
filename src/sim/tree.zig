//! Deterministic simulation of the agent tree's table (`src/tree/tree.zig`) under the native
//! host's interleavings, one seed per run.
//!
//! The world plays every node's session as the native host does (`src/host/tree.zig`): a node's
//! mail goes to its engine through `serve`, its engine runs turns that call the agent tools
//! through `call`, an `interrupt_agent` blocks until the table says it ends, and a run's start,
//! steers, and end go back through `onRun` (`onTurn` for the root). Each engine is a small model
//! of the real one: a `send` starts a turn when idle and queues behind one otherwise, a steer
//! joins the running turn and is read at its next step, and a cancel or failure ends the running
//! turn and drops the steers it had not read. A seeded scheduler picks the next enabled action
//! from every node, so turns, interrupts, mail, closes, and crashes interleave in any order.
//!
//! The `stop` hook is where the native host releases its lock: a node that a drive holds stops
//! at its next operation, and the closer waits for it while every other node goes on. The sim
//! runs other actions inside the hook until the node stops.
//!
//! A crash drops the table and every session and rebuilds them from the tree's log and each
//! node's journal, as `Tree.restore` and `openLive` do. A journal holds the request id of each
//! turn that started, which the engine keeps with the turn, and a turn that had not ended goes
//! on after the restart.
//!
//! Checks, after every action:
//! - **Structure (E1).** A node's parent is older, its depth is its parent's plus one and within
//!   `max_depth`, and `live` counts the children that are not closed.
//! - **Close freezes usage.** A node in a subtree being closed counts no turn that ends after
//!   the close began, as zeptos's recorded requests in `tests/golden/claude-direct-agents-subtree`
//!   show.
//! - **Completion at most once (E3).** A completion reaches its parent's model, as a prompt in a
//!   turn that starts or as a steer its running turn reads, at most once per revision.
//! - **Restore keeps state.** The table rebuilt from the log after a crash holds each node's
//!   parent, status, revision, usage, and result.
//! - **Delivery (E2) and authority (E4).** A message the table admits by id found its target
//!   started, not closing, and under `unread`, which each world draws from 1 to 3, and no node
//!   holds more unread messages than that. Deferred messages wait in the order they were sent, and
//!   after a crash an urgent one still joins the turn of a running node.
//! - **Management authority (E4).** A close, an interrupt, or a delegate message goes through
//!   exactly when the target hangs below a node that the policy lets the caller act for, found by
//!   walking the parents, not by the relation the table computes.
//! - **Placement, across restores.** In one seed of three the host first starts an agent on another
//!   provider. That agent and every node below it run on that provider and its harness, and every
//!   other node on the root's.
//! - **Concurrency.** At most 16 nodes of one depth are open and hold a place. One seed in five is
//!   wide: a shallow tree of up to 24 nodes whose agents mostly spawn, so a depth fills. In one
//!   seed in three the host creates node 1, which holds no place while it is idle. A completion
//!   wakes it past either limit, and a crash then restores the tree as it was.
//! - **No child of a closing node (E5).** A spawn the table admits found its caller started and
//!   not closing, in its own turn or in a conversation with the host (D-10), which the world's
//!   host messages start.
//!
//! And once the run drains, with no new work started:
//! - **Liveness.** Every stop returned, every session is idle or stopped, no open node holds
//!   mail, and every open child has finished.
//! - **Completion arrives (E3).** The latest revision of every open child of an open parent
//!   reached the parent.
//! - **No leak.** Every allocation was freed.
//!
//! Usage: tree_sim [first_seed] [count] [--trace]. A failure prints the seed, the check, and
//! the actions that led to it, and exits 1. `zig build sim -Dsim=tree -Dseed=N` runs one seed.
const std = @import("std");
const core = @import("core");
const semantics = @import("tree");

const Table = semantics.Table;
const Id = core.tree.Id;
const Usage = semantics.Usage;
const assert = std.debug.assert;

/// The most ids a world hands out, the root included: a wide world's limit of 24, and one more for
/// the host's agent, which leaves its place while it is idle and keeps its id.
const max_nodes = 25;
/// The open nodes one depth may hold, `limits.max_concurrent` when a host sets none.
const max_concurrent = 16;
/// Tool calls in a world before it drains.
const call_budget = 80;
/// The most crashes in a world.
const max_crashes = 6;
/// Nested actions inside one stop before the sim calls it hung.
const stop_limit = 20_000;
/// Stops nested deeper than this let only the stopping node act.
const max_nest = 3;

const Phase = enum { off, opening, idle, turn, interrupt, stopped };

/// A node's session: the engine model and the durable journal it resumes from.
const Type = core.journal.Type;

/// The type byte of the engine's checkpoint record.
const checkpoint_record = 6;

/// A record's head and the length of the request id after it.
const head_bytes = 20;

/// The moments at which the engine stores a record that a restore reads.
const Stored = enum {
    /// A turn's first model call, which names its request.
    start,
    /// A later model call, which reads the steers before it.
    read,
    /// The turn took a request as a steer.
    steer,
    /// A request waits behind the turn.
    queue,
    /// The turn ended.
    finish,
    /// The requests so far, in place of their records.
    checkpoint,
};

const Session = struct {
    phase: Phase = .off,
    /// Tool calls left in the running turn.
    steps: u8 = 0,
    /// The running turn was sent a cancel.
    cancel: bool = false,
    /// The request id of the running turn.
    request: ?[]u8 = null,
    /// Sends the engine holds behind the running turn, oldest first.
    queued: std.ArrayList([]u8) = .empty,
    /// The engine's records, which survive a crash: a 16-byte head, then the request id it names and
    /// its prompt as fields, each its length and its bytes.
    journal: std.ArrayList([]u8) = .empty,
    /// The last journaled turn has not ended.
    open_turn: bool = false,
    /// Steers the running turn holds and has not read, oldest first.
    steers: std.ArrayList([]u8) = .empty,
    /// What a blocked `interrupt_agent` waits on.
    target: Id = 0,
    /// Inside a tool call or a stop that another action runs within, so not schedulable.
    busy: u8 = 0,

    fn clearVolatile(s: *Session, gpa: std.mem.Allocator) void {
        for (s.queued.items) |q| gpa.free(q);
        s.queued.clearRetainingCapacity();
        if (s.request) |r| gpa.free(r);
        s.request = null;
        for (s.steers.items) |q| gpa.free(q);
        s.steers.clearRetainingCapacity();
        s.cancel = false;
        s.steps = 0;
        s.busy = 0;
        assert(s.request == null);
        assert(s.queued.items.len == 0);
    }

    fn deinit(s: *Session, gpa: std.mem.Allocator) void {
        s.clearVolatile(gpa);
        s.queued.deinit(gpa);
        s.steers.deinit(gpa);
        for (s.journal.items) |j| gpa.free(j);
        s.journal.deinit(gpa);
    }

    /// Appends the record that `Engine` stores at this point, with the bytes that a reader needs.
    fn store(s: *Session, gpa: std.mem.Allocator, record: Stored, request: []const u8) !void {
        // The prompt names a message, as a model's text can. It is not that message's record.
        var buf: [40]u8 = undefined;
        const text = if (request.len == 0) "" else std.fmt.bufPrint(
            &buf,
            "see agent-message-{d}",
            .{s.journal.items.len % 8 + 1},
        ) catch unreachable;
        const bytes = try gpa.alloc(u8, head_bytes + request.len + 4 + text.len);
        errdefer gpa.free(bytes);
        @memset(bytes[0..16], 0);
        std.mem.writeInt(u32, bytes[16..20], @intCast(request.len), .little);
        bytes[12], bytes[13] = switch (record) {
            .start, .read => .{ @backingInt(Type.intent), @backingInt(core.journal.Kind.model) },
            .steer => .{ core.journal.request_record, 0 },
            .queue => .{ core.journal.request_record, 2 },
            .finish => .{ @backingInt(Type.finished), 0 },
            .checkpoint => .{ checkpoint_record, 1 },
        };
        bytes[8] = @intFromBool(record == .read);
        @memcpy(bytes[head_bytes..][0..request.len], request);
        std.mem.writeInt(u32, bytes[head_bytes + request.len ..][0..4], @intCast(text.len), .little);
        @memcpy(bytes[head_bytes + request.len + 4 ..], text);
        try s.journal.append(gpa, bytes);
    }

    /// Whether the journal names `request`, whose resend the engine ignores.
    fn knows(s: *const Session, request: []const u8) bool {
        for (s.journal.items) |entry| {
            var rest = entry[16..];
            while (rest.len > 0) {
                const len = std.mem.readInt(u32, rest[0..4], .little);
                if (std.mem.eql(u8, rest[4..][0..len], request)) return true;
                rest = rest[4 + len ..];
            }
        }
        return false;
    }

    /// Replaces the journal with a checkpoint that names every request in it.
    fn checkpoint(s: *Session, gpa: std.mem.Allocator) !void {
        try s.store(gpa, .checkpoint, "");
        var all: std.ArrayList(u8) = .empty;
        errdefer all.deinit(gpa);
        try all.appendSlice(gpa, s.journal.items[s.journal.items.len - 1][0..16]);
        for (s.journal.items) |entry| try all.appendSlice(gpa, entry[16..]);
        for (s.journal.items) |entry| gpa.free(entry);
        s.journal.clearRetainingCapacity();
        s.journal.appendAssumeCapacity(try all.toOwnedSlice(gpa));
    }

    /// Takes up what the journal holds after a crash, as `Engine.restore` does: the open turn, the
    /// steers it had not read, and the requests that wait.
    fn reload(s: *Session, gpa: std.mem.Allocator) !void {
        assert(s.request == null);
        for (s.journal.items) |entry| {
            const request = entry[head_bytes..][0..std.mem.readInt(u32, entry[16..20], .little)];
            switch (entry[12]) {
                @backingInt(Type.intent), @backingInt(Type.finished) => {
                    for (s.steers.items) |q| gpa.free(q);
                    s.steers.clearRetainingCapacity();
                    if (entry[12] == @backingInt(Type.finished) or entry[8] != 0) continue;
                    if (s.request) |old| gpa.free(old);
                    s.request = null;
                    s.request = try gpa.dupe(u8, request);
                    for (s.queued.items, 0..) |q, i| if (std.mem.eql(u8, q, request)) {
                        gpa.free(s.queued.orderedRemove(i));
                        break;
                    };
                },
                core.journal.request_record => {
                    const list = if (entry[13] == 0) &s.steers else &s.queued;
                    try list.append(gpa, try gpa.dupe(u8, request));
                },
                else => {},
            }
        }
        if (s.open_turn) return;
        if (s.request) |old| gpa.free(old);
        s.request = null;
    }
};

const Kind = enum { serve, stop, open, step, wake, host_close, crash, prompt, host_message };
const Action = struct { kind: Kind, id: Id };

const World = struct {
    gpa: std.mem.Allocator,
    rng: std.Random.DefaultPrng,
    seed: u64,
    config: semantics.Config,
    /// Spawns outnumber the other calls, so one depth fills.
    wide: bool = false,
    /// The host created node 1 on another provider than the root's. It holds no place while it is
    /// idle.
    hosted: bool = false,
    /// The steps up a caller may take to a node it acts for: 0 without a kin policy.
    max_up: u8 = 0,
    table: Table = undefined,
    sessions: [max_nodes]Session = @splat(.{}),
    /// The tree's log, every row in order.
    rows: std.ArrayList([]u8) = .empty,
    /// Usage of each node when the close of its subtree began, once the close took it.
    frozen: [max_nodes]?Usage = @splat(null),
    /// Deliveries of each completion `(node, revision)` to the parent's model.
    deliveries: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// The target of each message the table admitted, by message id, and whether it is urgent.
    admitted: std.AutoHashMapUnmanaged(u64, struct { to: Id, urgent: bool }) = .empty,
    /// The messages that reached their target's model.
    read: std.AutoHashMapUnmanaged(u64, void) = .empty,
    calls: u32 = 0,
    prompts: u32 = 0,
    crashes: u32 = 0,
    /// A crash is rebuilding the world.
    restoring: bool = false,
    draining: bool = false,
    /// The run reached an interleaving one stack cannot play (`hookStop`).
    skipped: bool = false,
    depth: u32 = 0,
    failure: ?[]const u8 = null,
    failure_buf: [512]u8 = undefined,
    trace: Trace = .{},

    fn rand(w: *World) std.Random {
        return w.rng.random();
    }

    fn hooks(w: *World) semantics.Hooks {
        return .{
            .ctx = w,
            .post = hookPost,
            .kick = hookKick,
            .stop = hookStop,
            .save = hookSave,
        };
    }

    fn of(ctx: ?*anyopaque) *World {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn fail(w: *World, comptime fmt: []const u8, args: anytype) void {
        if (w.failure != null) return;
        w.failure = std.fmt.bufPrint(&w.failure_buf, fmt, args) catch "a failure too long to print";
        assert(w.failure.?.len > 0);
    }

    fn note(w: *World, comptime fmt: []const u8, args: anytype) void {
        w.trace.add(w.depth, fmt, args);
    }

    /// Mail for a node opens a spawned child's session, as `schedule` gives it a drive.
    fn hookPost(ctx: ?*anyopaque, id: Id) bool {
        const w = of(ctx);
        assert(id < max_nodes);
        const s = &w.sessions[id];
        if (s.phase == .off) s.phase = .idle;
        assert(s.phase != .off);
        return true;
    }

    /// An interrupt ends through `Table.interrupting`, so a kick has nothing more to do here.
    fn hookKick(_: ?*anyopaque, _: Id) void {}

    /// A node no drive holds stops at once. A driving one stops at its next operation, and the
    /// closer waits while every other node goes on, as the native host's lock is released.
    fn hookStop(ctx: ?*anyopaque, id: Id) void {
        const w = of(ctx);
        assert(id < max_nodes);
        const s = &w.sessions[id];
        w.note("stop hook {d} ({s})", .{ id, @tagName(s.phase) });
        if (!driving(s)) return w.stopSession(id);
        // A node inside its own call further down this stack resumes only once the stack
        // unwinds, which threads allow and one stack does not. The seed ends as skipped.
        if (s.busy > 0) {
            w.skipped = true;
            return;
        }
        w.depth += 1;
        defer w.depth -= 1;
        var n: u32 = 0;
        while (s.phase != .stopped and w.failure == null and !w.skipped) : (n += 1) {
            if (n > stop_limit or !w.tick(id)) return w.fail(
                "the stop of node {d} never returns (phase {s})",
                .{ id, @tagName(s.phase) },
            );
        }
    }

    fn hookSave(ctx: ?*anyopaque, row: []const u8) void {
        const w = of(ctx);
        // Each row is one JSON object.
        assert(row.len >= 2);
        assert(row[0] == '{');
        const copy = w.gpa.dupe(u8, row) catch return w.fail("out of memory", .{});
        w.rows.append(w.gpa, copy) catch {
            w.gpa.free(copy);
            w.fail("out of memory", .{});
        };
    }

    fn driving(s: *const Session) bool {
        return s.busy > 0 or switch (s.phase) {
            .turn, .interrupt, .opening => true,
            else => false,
        };
    }

    fn stopSession(w: *World, id: Id) void {
        assert(id < max_nodes);
        const s = &w.sessions[id];
        s.clearVolatile(w.gpa);
        s.phase = .stopped;
        s.open_turn = false;
        assert(!driving(s));
    }

    /// The journal entries of node `id` for `Table.restore`.
    fn journal(w: *World, id: Id, entries: *std.ArrayList([]u8)) void {
        assert(id < max_nodes);
        assert(entries.items.len == 0);
        for (w.sessions[id].journal.items) |j| {
            const copy = w.gpa.dupe(u8, j) catch return;
            entries.append(w.gpa, copy) catch return w.gpa.free(copy);
        }
    }

    fn count(w: *const World) Id {
        const n: Id = @intCast(w.table.state.count);
        // The root always exists, and only the host's agent takes an id past the limit.
        assert(n >= 1);
        assert(n <= max_nodes);
        return n;
    }

    /// Every action enabled now. Below `max_nest` stops every node may act. Deeper, only the
    /// node a stop waits on.
    fn enabled(w: *World, focus: ?Id, out: *std.ArrayList(Action)) error{OutOfMemory}!void {
        assert(out.items.len == 0);
        if (focus) |f| assert(f < w.count());
        const only = if (w.depth >= max_nest) focus else null;
        for (0..w.count()) |i| {
            const id: Id = @intCast(i);
            if (only) |f| if (f != id) continue;
            const s = &w.sessions[id];
            const a = &w.table.agents[id];
            if (s.busy > 0) continue;
            switch (s.phase) {
                .off, .stopped => {},
                .opening => try out.append(w.gpa, .{ .kind = .open, .id = id }),
                .idle, .turn => {
                    if (a.close and s.phase == .idle and id != 0) try out.append(
                        w.gpa,
                        .{ .kind = .stop, .id = id },
                    );
                    const cancel = s.phase == .turn and (a.close or a.interrupt) and !a.cancel_sent;
                    if (a.mail.items.len > 0 or cancel) try out.append(
                        w.gpa,
                        .{ .kind = .serve, .id = id },
                    );
                    if (s.phase == .turn) try out.append(w.gpa, .{ .kind = .step, .id = id });
                },
                .interrupt => {
                    if (!w.table.interrupting(
                        id,
                        s.target,
                    ) or w.sessions[s.target].phase == .stopped) try out.append(
                        w.gpa,
                        .{ .kind = .wake, .id = id },
                    );
                },
            }
        }
        if (w.depth > 0 or w.draining) {
            if (w.depth > 0 and w.depth < max_nest and !w.draining and
                w.count() > 1) try out.append(w.gpa, .{ .kind = .host_close, .id = 0 });
            return;
        }
        if (w.count() > 1) try out.append(w.gpa, .{ .kind = .host_close, .id = 0 });
        if (w.crashes < max_crashes) try out.append(w.gpa, .{ .kind = .crash, .id = 0 });
        if (w.prompts < 4 and w.sessions[0].busy == 0) try out.append(
            w.gpa,
            .{ .kind = .prompt, .id = 0 },
        );
        if (w.count() > 1 and w.calls < call_budget) try out.append(
            w.gpa,
            .{ .kind = .host_message, .id = 0 },
        );
    }

    /// Runs one enabled action. False when none is enabled.
    fn tick(w: *World, focus: ?Id) bool {
        if (w.skipped) return false;
        var list: std.ArrayList(Action) = .empty;
        defer list.deinit(w.gpa);
        w.enabled(focus, &list) catch {
            w.fail("out of memory", .{});
            return false;
        };
        if (list.items.len == 0) return false;
        // Rare actions are drawn rarely, so a world crashes or closes from the host a few times.
        const pick = pick: while (true) {
            const a = list.items[w.rand().uintLessThan(u64, list.items.len)];
            const keep: u32 = switch (a.kind) {
                .crash => 2,
                .host_close => 4,
                .prompt => 10,
                .host_message => 30,
                else => 100,
            };
            if (w.rand().uintLessThan(u32, 100) < keep or list.items.len == 1) break :pick a;
        };
        w.run(pick) catch w.fail("out of memory", .{});
        if (w.failure == null and !w.skipped) w.check();
        return true;
    }

    fn run(w: *World, a: Action) error{OutOfMemory}!void {
        const id = a.id;
        assert(id < w.count());
        // Only the host's actions name the root without being the root's own.
        if (a.kind == .host_close) assert(w.count() > 1);
        const s = &w.sessions[id];
        switch (a.kind) {
            .serve => try w.serve(id),
            .stop => {
                w.note("{d} stops at its next operation", .{id});
                w.stopSession(id);
            },
            .open => try w.open(id),
            .step => try w.step(id),
            .wake => try w.wake(id),
            .host_close => {
                const target: Id = @intCast(1 + w.rand().uintLessThan(u32, w.count() - 1));
                w.note("host closes {d}", .{target});
                var freeze: Freeze = .{};
                w.freezeBegin(&freeze, target);
                _ = try w.table.closeSubtree(core.tree.host, target, null);
                w.freezeEnd(&freeze);
            },
            .crash => try w.crash(),
            .host_message => {
                // D-9: the host talks to a child alone, which starts a conversation turn, and in
                // it the child spawns through the host (D-10).
                const target: Id = @intCast(1 + w.rand().uintLessThan(u32, w.count() - 1));
                const steer = w.rand().boolean();
                const refused = try w.table.hostMessage(target, "hi", steer);
                w.note("host messages {d} (steer {}): {s}", .{
                    target,
                    steer,
                    if (refused) |r| @tagName(r) else "sent",
                });
            },
            .prompt => {
                w.prompts += 1;
                // A host picks the id, and a batch of completions has one as long as this.
                var buf: [400]u8 = undefined;
                const long: []const u8 = if (w.prompts % 2 == 0) &@as([300]u8, @splat('x')) else "";
                const request = std.fmt.bufPrint(&buf, "user-{d}{s}", .{ w.prompts, long }) catch
                    unreachable;
                w.note("user prompt {s} to the root", .{request});
                if (s.phase == .idle) try w.startTurn(
                    0,
                    request,
                ) else try w.queue(s, request);
            },
        }
    }

    /// The node's mail becomes engine commands (`Handle.serve`).
    fn serve(w: *World, id: Id) error{OutOfMemory}!void {
        const s = &w.sessions[id];
        // A node serves mail between operations, idle or in a turn.
        if (s.phase != .idle) assert(s.phase == .turn);
        assert(s.busy == 0);
        var mail = try w.table.serve(id, s.phase == .idle);
        defer mail.deinit(w.gpa);
        w.note(
            "{d} serves: cancel {}, {d} commands",
            .{ id, mail.cancel, mail.commands.items.len },
        );
        if (mail.cancel and s.phase == .turn) s.cancel = true;
        for (mail.commands.items) |command| {
            const Command = struct { type: []const u8, request_id: []const u8 = "", steer: bool =
                false };
            const parsed = std.json.parseFromSlice(
                Command,
                w.gpa,
                command,
                .{ .ignore_unknown_fields = true },
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return w.fail(
                    "{d} was served a command that is not JSON: {s}",
                    .{ id, command },
                ),
            };
            defer parsed.deinit();
            if (s.phase == .stopped or s.phase == .off) continue;
            if (s.knows(parsed.value.request_id)) {
                w.note("{d} ignores {s}, which it knows", .{ id, parsed.value.request_id });
                continue;
            }
            if (s.phase != .idle) {
                // A turn that was sent its cancel takes no more steers, so the send queues, as
                // the engine's queue core refuses a steer once the turn stops accepting. A turn that
                // took its last steer or is about to end does the same, which the table cannot see.
                if (parsed.value.steer and !s.cancel and w.rand().uintLessThan(u8, 8) != 0) {
                    w.note("{d} steers {s} into its turn", .{ id, parsed.value.request_id });
                    try s.steers.append(w.gpa, try w.gpa.dupe(u8, parsed.value.request_id));
                    try s.store(w.gpa, .steer, parsed.value.request_id);
                    w.onRun(
                        id,
                        parsed.value.request_id,
                        "{{\"request_id\":\"{s}\",\"seq\":1,\"type\":\"result\",\"payload\":{{\"" ++
                            "status\":\"cancelled\",\"cancelled\":true,\"steered\":true}}}}",
                        .{},
                    );
                } else try w.queue(s, parsed.value.request_id);
                continue;
            }
            const crashes = w.crashes;
            try w.startTurn(id, parsed.value.request_id);
            if (w.crashes != crashes) return;
        }
        // A restart between a steer's record and the call that reads it takes the steer up again.
        if (s.steers.items.len > 0) _ = try w.stopsHere(4);
    }

    /// Whether the process stops between two effects of one action, once in `odds`.
    fn stopsHere(w: *World, odds: u8) error{OutOfMemory}!bool {
        if (w.depth > 0 or w.draining or w.restoring or w.crashes == max_crashes) return false;
        if (w.rand().uintLessThan(u8, odds) != 0) return false;
        try w.crash();
        return true;
    }

    fn queue(w: *World, s: *Session, request: []const u8) error{OutOfMemory}!void {
        try s.queued.append(w.gpa, try w.gpa.dupe(u8, request));
        try s.store(w.gpa, .queue, request);
    }

    /// The engine starts the oldest request that waits once no turn runs.
    fn startNext(w: *World, id: Id) error{OutOfMemory}!void {
        const s = &w.sessions[id];
        if (s.phase != .idle or s.queued.items.len == 0) return;
        const next = s.queued.orderedRemove(0);
        defer w.gpa.free(next);
        try w.startTurn(id, next);
    }

    fn startTurn(w: *World, id: Id, request: []const u8) error{OutOfMemory}!void {
        const s = &w.sessions[id];
        s.phase = .turn;
        s.cancel = false;
        s.steps = if (w.draining or w.calls >= call_budget) 0 else w.rand().uintLessThan(u8, 5);
        if (s.request) |r| w.gpa.free(r);
        s.request = try w.gpa.dupe(u8, request);
        assert(s.request != null);
        assert(s.steps < 5);
        w.note("{d} starts turn {s} with {d} calls", .{ id, request, s.steps });
        w.onRun(
            id,
            request,
            "{{\"request_id\":\"{s}\",\"seq\":1,\"type\":\"run.started\",\"payload\":{{}}}}",
            .{},
        );
        // The engine reports the start before its store holds the turn.
        if (try w.stopsHere(40)) return;
        try s.store(w.gpa, .start, request);
        s.open_turn = true;
        // A completion prompt reaches the parent's model when its turn starts.
        try w.deliverAll(id, request, "prompt");
    }

    /// The model of node `id` read the message that `request` names, at most once (E2).
    fn readMessage(w: *World, id: Id, request: []const u8) error{OutOfMemory}!void {
        const prefix = "agent-message-";
        if (!std.mem.startsWith(u8, request, prefix)) return;
        const end = std.mem.indexOfScalar(u8, request, '~') orelse request.len;
        const message = std.fmt.parseInt(u64, request[prefix.len..end], 10) catch unreachable;
        const entry = try w.read.getOrPut(w.gpa, message);
        if (entry.found_existing) w.fail("message {d} reached node {d} twice (E2)", .{ message, id });
    }

    /// Counts each completion key in a completion prompt's request id as delivered, or the message.
    fn deliverAll(w: *World, id: Id, request: []const u8, how: []const u8) error{OutOfMemory}!void {
        assert(id < max_nodes);
        assert(how.len > 0);
        try w.readMessage(id, request);
        const prefix = "agent-completion-";
        if (!std.mem.startsWith(u8, request, prefix)) return;
        const end = std.mem.indexOfScalar(u8, request, '~') orelse request.len;
        var keys = std.mem.splitScalar(u8, request[prefix.len..end], '+');
        while (keys.next()) |key| {
            const dot = std.mem.indexOfScalar(u8, key, '.') orelse continue;
            const child = std.fmt.parseInt(u32, key[0..dot], 10) catch continue;
            const revision = std.fmt.parseInt(u32, key[dot + 1 ..], 10) catch continue;
            try w.deliver(id, child, revision, how);
        }
    }

    fn deliver(
        w: *World,
        parent: Id,
        child: u32,
        revision: u32,
        how: []const u8,
    ) error{OutOfMemory}!void {
        assert(parent < max_nodes);
        const entry = try w.deliveries.getOrPut(w.gpa, @as(u64, child) << 32 | revision);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* += 1;
        assert(entry.value_ptr.* >= 1);
        w.note("{d} receives completion {d}.{d} by {s}", .{ parent, child, revision, how });
        if (entry.value_ptr.* > 1) w.fail(
            "completion {d}.{d} reached node {d} {d} times (E3)",
            .{ child, revision, parent, entry.value_ptr.* },
        );
    }

    /// A run event of node `id`: a child's goes to `onRun`, and the root's to `onTurn`, as the
    /// native host's root sink sends it.
    fn onRun(w: *World, id: Id, request: []const u8, comptime fmt: []const u8, args: anytype) void {
        assert(id < w.count());
        assert(request.len > 0);
        var buf: [1024]u8 = undefined;
        const event = std.fmt.bufPrint(&buf, fmt, .{request} ++ args) catch unreachable;
        if (id == 0) w.table.onTurn(0, event) else w.table.onRun(id, event);
    }

    /// One step of a running turn: end it when cancelled or out of calls, else call a tool.
    fn step(w: *World, id: Id) error{OutOfMemory}!void {
        const s = &w.sessions[id];
        // The scheduler offers a step only to a node in a turn and outside a call.
        assert(s.phase == .turn);
        assert(s.busy == 0);
        if (s.cancel) return w.endTurn(id, .cancelled);
        // The next model call reads every steer the turn holds, which a failure may still beat.
        if (s.steers.items.len > 0 and w.rand().uintLessThan(u8, 3) != 0) {
            for (s.steers.items) |request| {
                // A hook may block a steer, which settles it as the model's read does.
                if (w.rand().uintLessThan(u8, 8) == 0) w.onRun(
                    id,
                    s.request.?,
                    "{{\"request_id\":\"{s}\",\"seq\":3,\"type\":\"input.blocked\",\"payload\":{{" ++
                        "\"request_id\":\"{s}\",\"reason\":\"no\"}}}}",
                    .{request},
                ) else w.onRun(
                    id,
                    s.request.?,
                    "{{\"request_id\":\"{s}\",\"seq\":3,\"type\":\"run.steered\",\"payload\":{{" ++
                        "\"steer_index\":1,\"instruction_bytes\":1,\"message_id\":\"{s}\"}}}}",
                    .{request},
                );
            }
            // The engine reports the steers before its store holds the call that reads them.
            if (try w.stopsHere(40)) return;
            try s.store(w.gpa, .read, "");
            for (s.steers.items) |request| {
                defer w.gpa.free(request);
                try w.deliverAll(id, request, "steer");
            }
            s.steers.clearRetainingCapacity();
            return;
        }
        if (s.steers.items.len > 0) return w.endTurn(id, .failed);
        if (s.steps == 0 or w.draining or w.calls >= call_budget) return w.endTurn(
            id,
            if (w.rand().uintLessThan(u8, 20) == 0) .failed else .completed,
        );
        s.steps -= 1;
        w.calls += 1;
        try w.callTool(id);
    }

    const End = enum { completed, failed, cancelled };

    fn endTurn(w: *World, id: Id, end: End) error{OutOfMemory}!void {
        const s = &w.sessions[id];
        assert(s.phase == .turn);
        assert(s.busy == 0);
        const owned = s.request;
        s.request = null;
        defer if (owned) |r| w.gpa.free(r);
        const request = owned orelse "none";
        s.open_turn = false;
        s.phase = .idle;
        s.cancel = false;
        // A failed or cancelled turn drops the steers it had not read, and the table must post
        // each completion in them back to the mail while its revision is the latest (E3).
        var dropped: std.ArrayList(u8) = .empty;
        defer dropped.deinit(w.gpa);
        if (end != .completed) for (s.steers.items) |q| try dropped.print(w.gpa, "{s} ", .{q});
        for (s.steers.items) |q| w.gpa.free(q);
        s.steers.clearRetainingCapacity();
        assert(s.request == null);
        w.note("{d} ends turn {s}: {s}", .{ id, request, @tagName(end) });
        try s.store(w.gpa, .finish, "");
        // The process can stop after the engine stored the end and before the table heard of it.
        if (try w.stopsHere(40)) return;
        if (s.queued.items.len == 0 and w.rand().uintLessThan(u8, 4) == 0) try s.checkpoint(w.gpa);
        defer w.checkReposted(id, dropped.items);
        switch (end) {
            .completed => w.onRun(
                id,
                request,
                "{{\"request_id\":\"{s}\",\"seq\":2,\"type\":\"run.completed\",\"payload\":{{\"s" ++
                    "tatus\":\"completed\",\"usage\":{{\"input_tokens\":{d},\"output_tokens\":{d" ++
                    "}}}}}}}",
                .{ 10 + w.rand().uintLessThan(u32, 90), 1 + w.rand().uintLessThan(u32, 50) },
            ),
            .failed => w.onRun(
                id,
                request,
                "{{\"request_id\":\"{s}\",\"seq\":2,\"type\":\"run.failed\",\"payload\":{{\"stat" ++
                    "us\":\"failed\",\"error\":{{\"message\":\"boom\"}}}}}}",
                .{},
            ),
            .cancelled => w.onRun(
                id,
                request,
                "{{\"request_id\":\"{s}\",\"seq\":2,\"type\":\"run.failed\",\"payload\":{{\"stat" ++
                    "us\":\"cancelled\"}}}}",
                .{},
            ),
        }
        // The dropped steers wait in the mail, and the journal still names them.
        if (dropped.items.len > 0 and try w.stopsHere(10)) return;
        // The engine starts the next queued send once a turn ends.
        try w.startNext(id);
    }

    /// Each completion key in `dropped`, the request ids of steers node `id`'s ended turn did
    /// not read, whose child is open and still at that revision, is back in `id`'s mail.
    fn checkReposted(w: *World, id: Id, dropped: []const u8) void {
        assert(id < w.count());
        if (w.failure != null) return;
        var requests = std.mem.tokenizeScalar(u8, dropped, ' ');
        while (requests.next()) |request| {
            const prefix = "agent-completion-";
            if (!std.mem.startsWith(u8, request, prefix)) continue;
            const end = std.mem.indexOfScalar(u8, request, '~') orelse request.len;
            var keys = std.mem.splitScalar(u8, request[prefix.len..end], '+');
            while (keys.next()) |key| {
                const dot = std.mem.indexOfScalar(u8, key, '.') orelse continue;
                const child = std.fmt.parseInt(Id, key[0..dot], 10) catch continue;
                const revision = std.fmt.parseInt(u32, key[dot + 1 ..], 10) catch continue;
                const node = w.table.nodes[child];
                if (node.revision != revision or node.status == .closing or
                    node.status == .closed) continue;
                const parent = w.table.nodes[id].status;
                if (parent == .closing or parent == .closed) continue;
                for (w.table.agents[id].mail.items) |m| switch (m) {
                    .completion => |c| if (c == child) break,
                    else => {},
                } else return w.fail(
                    "completion {d}.{d} that node {d}'s turn did not read is not back in its " ++
                        "mail (E3)",
                    .{ child, revision, id },
                );
            }
        }
    }

    fn callTool(w: *World, id: Id) error{OutOfMemory}!void {
        const r = w.rand();
        const s = &w.sessions[id];
        var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const n = w.count();
        const other: Id = if (r.uintLessThan(u8, 12) == 0) n else r.uintLessThan(Id, n);
        // One draw in twelve names the next node, which does not exist yet.
        assert(other <= n);
        const Tool = enum {
            spawn_agent,
            send_agent_message,
            list_agents,
            interrupt_agent,
            close_agent,
            submit_result,
        };
        const weights = [_]u32{
            if (n >= w.config.max_nodes) 1 else if (w.wide) 30 else 4,
            3,
            1,
            1,
            if (w.wide) 1 else 2,
            if (id == 0) 0 else 4,
        };
        var total: u32 = 0;
        for (weights) |x| total += x;
        var roll = r.uintLessThan(u32, total);
        const tool: Tool = for (weights, 0..) |x, i| {
            if (roll < x) break @fromBackingInt(@intCast(i));
            roll -= x;
        } else unreachable;
        const purpose = ([_][]const u8{
            "delegate",
            "coordinate",
            "finding",
            "question",
            "reply",
        })[r.uintLessThan(u64, 5)];
        const input: []const u8 = switch (tool) {
            .spawn_agent => switch (r.uintLessThan(u8, 20)) {
                0 => "{\"prompt\":\"t\",\"budget_usd\":1}",
                1 => "{\"prompt\":\"t\",\"harness\":\"codex\"}",
                2 => "{}",
                else => "{\"prompt\":\"do it\"}",
            },
            .send_agent_message => try arena.print("{{\"agent_id\":{s},\"message\":\"m\",\"prior" ++
                "ity\":\"{s}\",\"purpose\":\"{s}\"}}", .{
                if (w.config.relative_addressing and r.uintLessThan(
                    u8,
                    4,
                ) == 0) "\"parent\"" else try arena.print("{d}", .{other}),
                if (r.boolean()) "urgent" else "deferred",
                purpose,
            }),
            .list_agents => "{\"include_completed\":true}",
            .interrupt_agent => try arena.print("{{\"agent_id\":{d}}}", .{other}),
            .close_agent => try arena.print("{{\"agent_id\":{d}}}", .{other}),
            .submit_result => if (r.uintLessThan(
                u8,
                10,
            ) == 0) "{\"output\":7}" else "{\"output\":\"done\"}",
        };
        w.note("{d} calls {s} {s}", .{ id, @tagName(tool), input });
        var random: [16]u8 = undefined;
        r.bytes(&random);
        // E2, E4: the target of a message by id as it stands before the call, which a message the
        // table admits must find started, open, and under its cap.
        const addressed: ?core.tree.Node = if (tool == .send_agent_message and other < n and
            std.mem.indexOf(u8, input, "\"parent\"") == null) w.table.nodes[other] else null;
        // E4: whether the policy lets the caller manage the target, when this call would.
        const managed: ?bool = switch (tool) {
            // Only the host closes an agent that it created.
            .close_agent => if (w.hosted and other == 1 and id != 1 and
                w.table.nodes[1].status != .closed) false else w.manages(id, other),
            .interrupt_agent => w.manages(id, other),
            .send_agent_message => if (addressed != null and id != 0 and
                std.mem.eql(u8, purpose, "delegate")) w.manages(id, other) else null,
            else => null,
        };
        // E5: a node closing or closed receives no child, from its own turn or from the host.
        const spawner = w.table.nodes[id];
        var freeze: Freeze = .{};
        if (tool == .close_agent and other < n) w.freezeBegin(&freeze, other);
        // A node in a call is not schedulable, so it never starts a second one.
        assert(s.busy == 0);
        s.busy += 1;
        const outcome = try w.table.call(
            arena,
            id,
            @tagName(tool),
            input,
            .{ .model = "m", .effort = "medium", .random = random },
        );
        assert(s.busy == 1);
        s.busy -= 1;
        w.freezeEnd(&freeze);
        switch (outcome) {
            .answer => |answer| {
                w.note(
                    "{d} <- {s}{s}",
                    .{
                        id,
                        if (answer.err) "error: " else "",
                        answer.text[0..@min(answer.text.len, 160)],
                    },
                );
                if (managed) |may| w.checkManaged(id, other, may, answer.err, answer.text);
                if (addressed) |t| if (!answer.err) w.checkAdmitted(other, t);
                if (tool == .send_agent_message and !answer.err) {
                    const Receipt = struct { message_id: u64, to_agent_id: Id };
                    const sent = std.json.parseFromSliceLeaky(
                        Receipt,
                        arena,
                        answer.text,
                        .{ .ignore_unknown_fields = true },
                    ) catch return w.fail("a message's receipt is not JSON", .{});
                    try w.admitted.put(w.gpa, sent.message_id, .{
                        .to = sent.to_agent_id,
                        .urgent = std.mem.indexOf(u8, input, "\"urgent\"") != null,
                    });
                }
                if (tool == .spawn_agent and !answer.err) switch (spawner.status) {
                    .pending, .closing, .closed => w.fail(
                        "agent {d} spawned a child while {s} (E5)",
                        .{ id, @tagName(spawner.status) },
                    ),
                    else => {},
                };
                try w.afterAnswer(id);
            },
            .interrupt => |target| {
                w.checkManaged(id, target, managed.?, false, "");
                s.phase = .interrupt;
                s.target = target;
                w.note("{d} blocks in interrupt_agent on {d}", .{ id, target });
            },
        }
    }

    /// Whether the policy lets `caller` manage `target`: the lowest node at or above `caller` with
    /// `target` at or below it is at most `max_up` steps up, and is not `target` itself. Null for a
    /// target that does not exist or is the caller, which the table refuses before it asks.
    fn manages(w: *const World, caller: Id, target: Id) ?bool {
        assert(caller < w.count());
        if (target >= w.count() or target == caller) return null;
        var above: [max_nodes]bool = @splat(false);
        var at = target;
        for (0..max_nodes) |_| {
            above[at] = true;
            if (at == 0) break;
            at = w.table.nodes[at].parent;
        }
        assert(above[0]);
        at = caller;
        var up: u8 = 0;
        while (!above[at]) : (up += 1) at = w.table.nodes[at].parent;
        return at != target and up <= w.max_up;
    }

    /// The answer to a call that manages `target` follows `may` (E4): no call goes through without
    /// authority, and none with it is refused for lack of it.
    fn checkManaged(w: *World, id: Id, target: Id, may: bool, err: bool, text: []const u8) void {
        assert(id < w.count());
        assert(id != target);
        if (!may and !err) return w.fail(
            "agent {d} managed agent {d} without authority (E4)",
            .{ id, target },
        );
        const denied = std.mem.indexOf(u8, text, "only the agent's ancestors") != null or
            std.mem.indexOf(u8, text, "only a manager") != null;
        if (may and err and denied) w.fail(
            "agent {d} was denied its authority over agent {d} (E4)",
            .{ id, target },
        );
    }

    /// A message to `to` was admitted, and `before` is the node as the call found it: started and
    /// not closing (E4), with fewer than `limits.unread` unread messages (E2).
    fn checkAdmitted(w: *World, to: Id, before: core.tree.Node) void {
        std.debug.assert(to < w.count());
        std.debug.assert(w.config.unread > 0);
        switch (before.status) {
            .pending, .closing, .closed => return w.fail(
                "agent {d} admitted a message while {s} (E4)",
                .{ to, @tagName(before.status) },
            ),
            else => {},
        }
        if (before.unread >= w.config.unread) w.fail(
            "agent {d} admitted a message with {d} unread, its cap (E2)",
            .{ to, before.unread },
        );
    }

    /// Mail that arrived during a call reaches the engine before the answer (`Handle.call`).
    fn afterAnswer(w: *World, id: Id) error{OutOfMemory}!void {
        assert(id < w.count());
        const s = &w.sessions[id];
        if (s.phase != .turn) return;
        if (w.table.agents[id].mail.items.len > 0 or w.table.agents[id].close or
            w.table.agents[id].interrupt) try w.serve(id);
    }

    fn wake(w: *World, id: Id) error{OutOfMemory}!void {
        const s = &w.sessions[id];
        // Only a node blocked in `interrupt_agent` wakes, on a node the table holds.
        assert(s.phase == .interrupt);
        assert(s.target < w.count());
        var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena_state.deinit();
        const text = try w.table.report(arena_state.allocator(), id, s.target);
        s.phase = .turn;
        w.note("{d} wakes <- {s}", .{ id, text[0..@min(text.len, 160)] });
        try w.afterAnswer(id);
    }

    /// A restored child's first drive (`openLive`): a running node with an empty journal gets
    /// its task again, a turn a crash cut off goes on, and a running node whose turn had ended
    /// finishes on what the log saved.
    fn open(w: *World, id: Id) error{OutOfMemory}!void {
        const s = &w.sessions[id];
        // A restored child opens once, and the root never waits to open.
        assert(s.phase == .opening);
        assert(id != 0);
        if (s.journal.items.len == 0) try w.table.retask(id);
        if (s.open_turn) {
            s.phase = .turn;
            s.steps = if (w.draining) 0 else w.rand().uintLessThan(u8, 3);
            w.note("{d} reopens and goes on with {s}", .{ id, s.request.? });
            return;
        }
        s.phase = .idle;
        w.note("{d} reopens idle", .{id});
        if (s.queued.items.len > 0) return w.startNext(id);
        if (w.table.nodes[id].status == .running and
            w.table.agents[id].mail.items.len == 0) w.table.finish(id);
    }

    fn crash(w: *World) error{OutOfMemory}!void {
        // The scheduler offers at most `max_crashes`, and none inside a stop.
        assert(w.crashes < max_crashes);
        assert(w.depth == 0);
        w.crashes += 1;
        w.restoring = true;
        defer w.restoring = false;
        w.note("crash {d}: restore from {d} rows", .{ w.crashes, w.rows.items.len });
        var next: Table = try .init(w.gpa, w.config, w.hooks());
        var restored = false;
        defer if (!restored) next.deinit();
        next.restore(@ptrCast(w.rows.items), w, journal) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Corrupt => return w.fail("the tree's log does not restore: Corrupt", .{}),
        };
        // Restore keeps what the log saved. A closing node comes back closed.
        for (1..w.count()) |i| {
            const old = w.table.nodes[i];
            const new = next.nodes[i];
            const status = if (old.status == .closing) .closed else old.status;
            const oa = &w.table.agents[i];
            const na = &next.agents[i];
            if (old.parent != new.parent or status != new.status or old.revision != new.revision or
                !std.meta.eql(
                    oa.usage,
                    na.usage,
                ) or !std.mem.eql(u8, oa.result orelse "", na.result orelse ""))
                return w.fail(
                    "restore changed node {d}: status {s} -> {s}, revision {d} -> {d}, turns " ++
                        "{d} -> {d}",
                    .{
                        i,
                        @tagName(old.status),
                        @tagName(new.status),
                        old.revision,
                        new.revision,
                        oa.usage.turns,
                        na.usage.turns,
                    },
                );
        }
        if (next.state.count != w.table.state.count) return w.fail(
            "restore holds {d} nodes, not {d}",
            .{ next.state.count, w.table.state.count },
        );
        w.table.deinit();
        w.table = next;
        restored = true;
        for (w.table.nodes[1..w.count()], w.table.agents[1..w.count()], 1..) |node, a, i| {
            if (node.status != .running) continue;
            for (a.mail.items) |m| if (m == .message) if (w.admitted.get(m.message.id)) |sent| {
                if (sent.urgent) return w.fail(
                    "urgent message {d} waits for the running turn of node {d} to end (E2)",
                    .{ m.message.id, i },
                );
            };
        }
        for (&w.sessions, 0..) |*s, i| {
            s.clearVolatile(w.gpa);
            if (i >= w.count()) continue;
            if (i == 0) {
                s.phase = if (s.open_turn) .turn else .idle;
                try s.reload(w.gpa);
                try w.startNext(0);
            } else if (w.table.nodes[i].status == .closed) {
                s.phase = .stopped;
            } else {
                s.phase = .opening;
                try s.reload(w.gpa);
            }
        }
    }

    const Freeze = struct { usage: [max_nodes]?Usage = @splat(null) };

    /// Notes the usage of every open node under `target` as a close of it begins.
    fn freezeBegin(w: *World, f: *Freeze, target: Id) void {
        assert(target < w.count());
        for (1..w.count()) |i| {
            var at: Id = @intCast(i);
            while (at != target and at != 0) at = w.table.nodes[at].parent;
            const status = w.table.nodes[i].status;
            if (at == target and status != .closed and status != .closing) f.usage[i] =
                w.table.agents[i].usage;
        }
    }

    /// Every node the close stopped keeps the usage it had when the close began.
    fn freezeEnd(w: *World, f: *const Freeze) void {
        for (f.usage, 0..) |u, i| if (u) |usage| {
            if (w.table.nodes[i].status != .closed) continue;
            if (w.frozen[i] == null) w.frozen[i] = usage;
        };
    }

    fn check(w: *World) void {
        const n = w.count();
        assert(w.failure == null);
        var live: [max_nodes]u32 = @splat(0);
        var places: [4]u32 = @splat(0);
        for (1..n) |i| {
            const node = w.table.nodes[i];
            if (node.parent >= i) return w.fail(
                "node {d} has parent {d} (E1)",
                .{ i, node.parent },
            );
            if (node.depth != w.table.nodes[node.parent].depth + 1 or
                node.depth > w.config.max_depth) return w.fail(
                "node {d} has depth {d} under {d} (E1)",
                .{ i, node.depth, node.parent },
            );
            var top: Id = @intCast(i);
            while (w.table.nodes[top].parent != 0) top = w.table.nodes[top].parent;
            const moved = w.hosted and top == 1;
            const provider = w.table.agents[i].provider;
            const harness = w.table.harnessOf(@intCast(i));
            if (!std.mem.eql(u8, provider, if (moved) "other" else "") or
                harness != @as(semantics.Harness, if (moved) .codex else .claude)) return w.fail(
                "node {d} runs on provider '{s}' and harness {t}, not its parent's",
                .{ i, provider, harness },
            );
            if (node.status != .closed) live[node.parent] += 1;
            const open_node = node.status != .closing and node.status != .closed;
            if (open_node and !node.parked) places[node.depth] += 1;
            if (node.unread > w.config.unread) return w.fail(
                "node {d} holds {d} unread messages, past its cap of {d} (E2)",
                .{ i, node.unread, w.config.unread },
            );
            if (w.frozen[i]) |usage| if (!std.meta.eql(usage, w.table.agents[i].usage))
                return w.fail(
                    "node {d} counted a turn after the close of its subtree began: turns {d} -> " ++
                        "{d}",
                    .{ i, usage.turns, w.table.agents[i].usage.turns },
                );
        }
        for (places, 0..) |held, depth| {
            // A completion wakes the host's idle agent whether or not its depth has a place.
            const most: u32 = max_concurrent + @as(u32, @intFromBool(w.hosted and depth == 1));
            if (held > most) return w.fail(
                "{d} agents hold places at depth {d}, past {d}",
                .{ held, depth, most },
            );
        }
        full = @max(full, places[1], places[2]);
        for (w.table.agents[0..n], 0..) |a, i| {
            var last: u64 = 0;
            for (a.mail.items) |m| if (m == .message) {
                if (m.message.id < last) return w.fail(
                    "message {d} waits at node {d} behind a later one (E2)",
                    .{ m.message.id, i },
                );
                last = m.message.id;
            };
        }
        for (0..n) |i| if (w.table.nodes[i].live != live[i]) return w.fail(
            "node {d} counts {d} live children, not {d}",
            .{ i, w.table.nodes[i].live, live[i] },
        );
    }

    /// Stops new work, lets every turn end, and checks that the tree settles.
    fn drain(w: *World) void {
        w.draining = true;
        w.note("drain", .{});
        var n: u32 = 0;
        while (w.failure == null and w.tick(null)) : (n += 1) if (n > 200_000) return w.fail(
            "the world never settles",
            .{},
        );
        if (w.failure != null) return;
        var sent = w.admitted.iterator();
        while (sent.next()) |message| {
            const status = w.table.nodes[message.value_ptr.to].status;
            if (status != .closed and !w.read.contains(message.key_ptr.*)) return w.fail(
                "message {d} never reached open node {d} (E2)",
                .{ message.key_ptr.*, message.value_ptr.to },
            );
        }
        for (0..w.count()) |i| {
            const s = &w.sessions[i];
            const node = w.table.nodes[i];
            const a = &w.table.agents[i];
            if (s.phase != .idle and s.phase != .stopped and s.phase != .off) return w.fail(
                "node {d} is left {s}",
                .{ i, @tagName(s.phase) },
            );
            const open_node = node.status != .closing and node.status != .closed;
            if (open_node and a.mail.items.len > 0) return w.fail(
                "open node {d} is left with {d} mail",
                .{ i, a.mail.items.len },
            );
            if (i == 0) continue;
            if (open_node and (node.status == .pending or node.status == .running)) return w.fail(
                "open node {d} is left {s}",
                .{ i, @tagName(node.status) },
            );
            const parent = w.table.nodes[node.parent].status;
            if (open_node and parent != .closing and parent != .closed and node.revision > 0 and
                w.deliveries.get(@as(u64, @intCast(i)) << 32 | node.revision) == null)
                return w.fail(
                    "completion {d}.{d} never reached node {d} (E3)",
                    .{ i, node.revision, node.parent },
                );
        }
    }

    fn deinit(w: *World) void {
        w.table.deinit();
        for (&w.sessions) |*s| s.deinit(w.gpa);
        for (w.rows.items) |r| w.gpa.free(r);
        w.rows.deinit(w.gpa);
        w.deliveries.deinit(w.gpa);
        w.admitted.deinit(w.gpa);
        w.read.deinit(w.gpa);
    }
};

/// The last actions of a run, printed with a failure.
const Trace = struct {
    lines: [64][200]u8 = undefined,
    lens: [64]u8 = @splat(0),
    next: u32 = 0,
    all: bool = false,

    fn add(t: *Trace, depth: u32, comptime fmt: []const u8, args: anytype) void {
        const slot = &t.lines[t.next % t.lines.len];
        var w: std.Io.Writer = .fixed(slot);
        w.splatByteAll(' ', @min(depth, 8) * 2) catch {};
        w.print(fmt, args) catch {};
        comptime assert(@sizeOf(@TypeOf(slot.*)) <= std.math.maxInt(u8));
        t.lens[t.next % t.lines.len] = @intCast(w.end);
        t.next += 1;
        if (t.all) std.debug.print("{s}\n", .{slot[0..w.end]});
    }

    fn dump(t: *const Trace) void {
        const start = t.next -| t.lines.len;
        for (start..t.next) |i| std.debug.print(
            "  {s}\n",
            .{t.lines[i % t.lines.len][0..t.lens[i % t.lines.len]]},
        );
    }
};

/// Runs one seed. Returns the failure, or null.
/// Seeds that ended as skipped (`World.skipped`).
var skips: u64 = 0;
/// The most places one depth held in any seed, which the summary reports.
var full: u32 = 0;

fn runSeed(seed: u64, trace: bool, quiet: bool) ?[]const u8 {
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    var w: World = .{
        .gpa = safe.allocator(),
        .rng = .init(seed),
        .seed = seed,
        .config = undefined,
    };
    w.trace.all = trace;
    const r = w.rand();
    w.wide = seed % 5 == 0;
    w.max_up = if (r.uintLessThan(u8, 3) == 0) 1 + r.uintLessThan(u8, 2) else 0;
    const kin: core.tree.Rule = .{ .max_up = w.max_up };
    w.config = .{
        .max_depth = 1 + r.uintLessThan(u8, if (w.wide) 2 else 3),
        .max_nodes = if (w.wide) 18 + r.uintLessThan(u32, max_nodes - 18) else 6 +
            r.uintLessThan(u32, 7),
        .relative_addressing = r.boolean(),
        .policy = .{ .delegate = kin, .interrupt = kin, .close = kin },
        // A cap a world reaches, where the hosts' 64 is out of its reach.
        .unread = 1 + r.uintLessThan(u32, 3),
    };
    assert(w.config.max_nodes >= 6);
    assert(w.config.max_nodes < max_nodes);
    w.table = Table.init(w.gpa, w.config, w.hooks()) catch return "out of memory";
    w.note(
        "seed {d}: max_depth {d}, max_nodes {d}, kin {d}, relative {}",
        .{ seed, w.config.max_depth, w.config.max_nodes, kin.max_up, w.config.relative_addressing },
    );
    w.prompts = 1;
    w.startTurn(0, "user-1") catch w.fail("out of memory", .{});
    w.hosted = seed % 3 == 1;
    if (w.hosted) {
        const created = w.table.createChild(0, "hosted", "t", .{
            .model = "m",
            .effort = "medium",
            .random = @splat(1),
            .options = .{ .model = "n", .provider = .{ .id = "other", .harness = .codex } },
        }) catch return "the host cannot start an agent on another provider";
        assert(created == .created);
        assert(created.created == 1);
    }
    var steps: u32 = 0;
    while (w.failure == null and steps < 2_000 and w.tick(null)) steps += 1;
    if (w.failure == null and !w.skipped) w.drain();
    if (w.skipped and w.failure == null) skips += 1;
    const failure = if (w.failure) |f| (std.heap.page_allocator.dupe(
        u8,
        f,
    ) catch "out of memory") else null;
    if (failure != null and !quiet) w.trace.dump();
    w.deinit();
    if (safe.deinit() != 0 and failure == null) return "leaked memory";
    return failure;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const seeds = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 500;
    const flag = if (args.len > 3) args[3] else "";
    // `--survey` runs every seed and lists each failure without its trace.
    const survey = std.mem.eql(u8, flag, "--survey");
    var failures: u64 = 0;
    for (first..first + seeds) |seed| {
        if (runSeed(seed, std.mem.eql(u8, flag, "--trace"), survey)) |failure| {
            failures += 1;
            std.debug.print(
                "tree sim: seed {d} failed: {s}\n  replay: zig build sim -Dsim=tree -Dseed={d}\n",
                .{ seed, failure, seed },
            );
            if (!survey) std.process.exit(1);
        }
    }
    std.debug.print(
        "tree sim: {d} seeds from {d}, {d} failures, {d} skipped, {d} places held at one " ++
            "depth\n",
        .{ seeds, first, failures, skips, full },
    );
    if (failures != 0) std.process.exit(1);
}
