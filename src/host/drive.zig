//! The native host's run loop: queue the operations the engine asks for, then perform them in
//! order until the engine waits for nothing. Shared by `zeptos` and the replay driver.
//!
//! Background Bash notices reach the engine as `notice` commands at two points: before each tool
//! answer, so a task that ended during the round is written after its results, and at a hold,
//! which waits until a notice was pushed or no background task is busy. A notice that ends while
//! a request streams waits for the next of these points.
//!
//! A loop with an inbox or an agent's mail reads it every `tick_ms` while it waits for the model, a
//! retry's delay, a call on a hand, or a hold, so a cancel stops the turn also when the model is
//! silent. Mail for an agent ends its wait for Bash at once (`Workspace.kick`).
//!
//! The tool operations of one batch run together. The engine emits every call of a batch at once
//! (`core.tools`), and the loop starts each with `Workspace.begin` on this thread, so their Bash
//! processes overlap. Once the queue is empty it waits for the first command to end, finishes it
//! on this thread, and answers it. Answers go in the order the calls end, which the tools core
//! accepts, and the engine writes the results in call order. Only this thread touches the pure
//! workspace. Each call's cwd marker is read when it finishes, so the shell's directory after a
//! batch is the one the last call to end left.
//! At most `max_running` calls run at once. A journaled engine emits a batch's intents at once,
//! which `store` writes with one sync, and each call once its own intent is stored, so a
//! journaled batch overlaps here too. A `cancel` of a call stops it
//! unanswered, and a `std.Io` cancelation of the wait stops every call.
//!
//! A `wait`, a delay before a model call's next attempt or a Code Mode observer's yield, is a
//! timer (`Timers`) that runs beside tool calls, and a `cancel` drops it.
//!
//! A `store` goes to the session's journal file with every other `store` queued at that moment,
//! in one write and one sync, and each is answered in order once the sync returns
//! (`src/host/journal.zig`). Without a journal every `store` fails.
//!
//! With `deadline_ms` set, the loop sends the engine one `yield` command once that Unix time in
//! ms passed while a run is open, as the Zig SDK's `Session.next` does for `deadline_ms`, and the
//! same once `yield_signal` reads true, which `zeptos`'s SIGTERM handler sets. The check runs before
//! each operation, and a yield waits for every tool call anyway, so a blocked tool call delays
//! nothing it could stop.
const std = @import("std");
const core = @import("core");
const engine = @import("engine");
const Net = @import("net.zig").Net;
const Workspace = @import("workspace.zig").Workspace;
const journal_file = @import("journal.zig");
const Journal = journal_file.Journal;
const Inbox = @import("inbox.zig").Inbox;
const tree = @import("tree.zig");
const hand_mod = @import("hand.zig");
const Hand = hand_mod.Hand;
const Mcp = @import("mcp.zig").Mcp;
const Cells = @import("cell.zig").Cells;
const cell_steps = @import("cell_steps.zig");
const piece_bytes = cell_steps.piece_bytes;

const debug = @import("builtin").mode == .debug;

/// The most tool calls a drive loop runs at once. A batch's later calls start as earlier ones
/// end. Half of `tasks.max_tasks` (32), since every running command holds a task and background
/// tasks need room too.
pub const max_running = 16;

/// The most cell operations and ended calls one sync waits for (`Queue.gather`).
const max_gather = 1024;

pub const Queue = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList(Pending) = .empty,
    /// The first operation not yet taken. The engine's queue limit bounds the operations it
    /// emits at once, far below 2^32.
    head: u32 = 0,
    calls: Calls = .{},
    /// The session's inbox while this process holds its lease: its messages become commands
    /// before each operation and during a tool call, at most every 100 ms, and once more when the
    /// queue runs dry.
    inbox: ?*Inbox = null,
    /// The node of an agent tree this loop drives: its mail becomes commands before each
    /// operation and once more when the queue runs dry, and it answers the agent tools.
    agent: ?tree.Handle = null,
    /// The hand this loop runs its tool calls on, one at a time, in place of the workspace.
    hand: ?*Hand = null,
    hand_context: HandContext = .{},
    /// The hands that a `run_on_hand` call of this loop reaches. The loop needs `hand` too.
    offload: ?Remote.Named = null,
    /// The host tools that this loop runs, before the hand or the workspace.
    host_tools: ?HostTools = null,
    remote: Remote = .{},
    /// Where Code Mode cells run. Without it every cell fails.
    cells: ?*Cells = null,
    /// The MCP servers whose tools this loop calls, before the hand or the workspace.
    mcp: ?*Mcp = null,
    timers: Timers = .{},
    model: Model = .{},
    /// The hold the engine waits on, answered once a notice was pushed or no background task runs.
    held: ?u64 = null,
    /// A Unix time in ms. Once it passed while a run is open, the loop asks the engine to yield.
    deadline_ms: ?i64 = null,
    /// Asks about gated calls. Null denies them.
    permit: ?Permit = null,
    /// Asks the host's listeners about an agent's tool calls. zeptos has none.
    hooks: ?Hooks = null,
    /// A flag a signal handler sets. Once it reads true while a run is open, the loop asks the
    /// engine to yield.
    yield_signal: ?*const std.atomic.Value(bool) = null,
    yield_sent: bool = false,

    /// An operation the engine asked for. A `fetch` borrows the engine's request bytes, which
    /// stay unchanged until the engine closes that stream (`engine.Sink`), so a request near the
    /// 32 MiB `request_bytes` is not copied once per step. A checkpoint `store` borrows its
    /// record, which holds all of history, until the engine reads its completion. Every other
    /// payload is a copy, since the engine reuses those buffers before the host performs it.
    pub const Pending = struct {
        header: engine.OpHeader,
        payload: []const u8,
        /// The payload is this queue's copy, freed once the operation ran.
        owned: bool,
        /// In Debug builds, the borrowed bytes' hash at the `Sink.op`, which `check` compares.
        digest: u64 = 0,

        /// Copies the operation unless it borrows (`Pending`).
        pub fn take(
            gpa: std.mem.Allocator,
            header: *const engine.OpHeader,
            payload: []const u8,
        ) error{OutOfMemory}!Pending {
            if (borrows(header, payload)) return .{
                .header = header.*,
                .payload = payload,
                .owned = false,
                .digest = if (debug) std.hash.Wyhash.hash(0, payload) else 0,
            };
            return .{ .header = header.*, .payload = try gpa.dupe(u8, payload), .owned = true };
        }

        fn borrows(header: *const engine.OpHeader, payload: []const u8) bool {
            if (header.kind == .fetch) return true;
            return header.kind == .store and journal_file.isCheckpoint(payload);
        }

        pub fn free(p: Pending, gpa: std.mem.Allocator) void {
            if (p.owned) gpa.free(p.payload);
        }

        /// Asserts in Debug builds that borrowed bytes did not change since the `Sink.op`.
        pub fn check(p: Pending) void {
            if (!debug or p.owned) return;
            std.debug.assert(std.hash.Wyhash.hash(0, p.payload) == p.digest);
            std.debug.assert(borrows(&p.header, p.payload));
        }

        /// For a `close`, removes the queued `fetch` or `read` of its stream from `pending`, which
        /// the engine stopped waiting for. A fetch's borrowed bytes may already be gone, and one
        /// that never ran sends no request, so the close finds no open stream. A read would hold
        /// the loop until a stalled reply sends more. The engine awaits one of them at a time.
        pub fn dropClosed(
            gpa: std.mem.Allocator,
            pending: *std.ArrayList(Pending),
            from: u32,
            close: *const engine.OpHeader,
        ) void {
            if (close.kind != .close) return;
            std.debug.assert(from <= pending.items.len);
            for (pending.items[from..], from..) |p, i| {
                const stream = switch (p.header.kind) {
                    .fetch => p.header.id,
                    .read => p.header.stream,
                    else => continue,
                };
                if (stream != close.stream) continue;
                std.debug.assert(p.header.kind == .read or !p.owned);
                pending.orderedRemove(i).free(gpa);
                return;
            }
        }
    };

    /// Whether a command, such as a cancel, can reach this loop while it waits.
    fn listens(self: *const Queue) bool {
        return self.inbox != null or self.agent != null;
    }

    /// Sends `yield` once `deadline_ms` passed or `yield_signal` is set while a run is open. A
    /// run that already ended keeps its end, so an idle engine is not stopped.
    fn checkYield(self: *Queue, e: *engine.Engine, io: std.Io) engine.Error!void {
        if (self.yield_sent or e.phase == .idle) return;
        const signaled = if (self.yield_signal) |s| s.load(.monotonic) else false;
        const due = if (self.deadline_ms) |deadline|
            std.Io.Timestamp.now(io, .real).toMilliseconds() >= deadline
        else
            false;
        if (!signaled and !due) return;
        self.yield_sent = true;
        try e.command("{\"type\":\"yield\"}");
        std.debug.assert(self.yield_sent);
    }

    pub fn deinit(self: *Queue) void {
        std.debug.assert(self.calls.len == 0);
        self.remote.stopAll();
        for (self.items.items[self.head..]) |p| p.free(self.gpa);
        self.items.deinit(self.gpa);
    }

    /// For a `Sink.op`: queues the operation, a copy unless it borrows (`Pending`).
    pub fn push(
        self: *Queue,
        header: *const engine.OpHeader,
        payload: []const u8,
    ) error{OutOfMemory}!void {
        try self.items.ensureUnusedCapacity(self.gpa, 1);
        Pending.dropClosed(self.gpa, &self.items, self.head, header);
        self.model.dropClosed(self.gpa, header);
        self.items.appendAssumeCapacity(try Pending.take(self.gpa, header, payload));
    }

    /// Performs queued operations until none are left and no tool call runs. The engine queues
    /// more as it goes. Tool calls run on `workspace`, those of a batch together (module doc).
    /// Without a workspace every tool call fails. Without `permit` a gated call is denied, and
    /// `bypass` mode gates none.
    pub fn drain(
        self: *Queue,
        e: *engine.Engine,
        net: *Net,
        workspace: ?*Workspace,
        journal: ?*Journal,
    ) engine.Error!void {
        errdefer if (workspace) |ws| self.calls.stopAll(ws);
        errdefer self.remote.stopAll();
        errdefer self.model.ditch(self.gpa);
        var writer: Writer = .{ .queue = self, .journal = journal };
        if (self.inbox) |inbox| inbox.commit = .{ .ctx = &writer, .flush = Writer.flush };
        defer if (self.inbox) |inbox| {
            inbox.commit = null;
        };
        while (true) {
            try self.checkYield(e, net.io);
            _ = e.poll();
            if (self.inbox) |inbox| _ = try serve(inbox, e, true);
            // A command takes effect at the next poll.
            if (self.agent) |agent| if (try agent.serve(e) > 0) continue;
            std.debug.assert(self.head <= self.items.items.len);
            std.debug.assert(self.calls.len <= max_running);
            if (self.head == self.items.items.len) {
                if (self.model.flight != null) {
                    if (self.listens() and !self.model.landed()) continue;
                    try self.model.land(self.gpa, e);
                    continue;
                }
                if (try self.timers.fireDue(e, net.io)) continue;
                if (self.remote.busy()) {
                    try self.awaitRemote(e, net.io, workspace);
                    continue;
                }
                if (self.held) |id| {
                    const ws = workspace.?;
                    if (try pushNotices(e, ws) > 0 or !ws.busy()) {
                        self.held = null;
                        try e.complete(id, 0, "");
                        continue;
                    }
                    const until = callDeadline(net.io, &self.timers, self.listens());
                    _ = ws.waitForNotice(if (until) |t| .{ .deadline = t } else .none);
                    continue;
                }
                // Calls run only on a workspace.
                if (self.calls.len == 0) {
                    if (self.timers.len > 0) {
                        try self.timers.sleep(net.io, self.listens());
                        continue;
                    }
                    if (self.inbox) |inbox| if (try serve(inbox, e, false) > 0) continue;
                    break;
                }
                try self.calls.finishFirst(
                    e,
                    workspace.?,
                    callDeadline(net.io, &self.timers, self.inbox != null),
                );
                continue;
            }
            if (self.listens() and !self.model.ready(net, &self.items, self.head)) continue;
            const op = self.items.items[self.head];
            if (try self.full(op)) {
                // The call keeps its place, and the loop goes on reading mail and cancels.
                if (!try self.timers.fireDue(e, net.io))
                    try self.awaitRemote(e, net.io, workspace);
                continue;
            }
            self.head += 1;
            defer op.free(self.gpa);
            switch (op.header.kind) {
                .fetch, .read, .close => {
                    op.check();
                    try self.model.land(self.gpa, e);
                    try net.perform(e, op.header, op.payload);
                },
                .hook => {
                    var arena: std.heap.ArenaAllocator = .init(self.gpa);
                    defer arena.deinit();
                    // The engine asks only about the events that these hooks name.
                    const h = self.hooks.?;
                    const agent = self.agent.?.id;
                    const answers = try h.ask(h.ctx, arena.allocator(), agent, op.payload);
                    try e.complete(op.header.id, 0, answers);
                },
                // Only SDK sessions register named hands. Never route one to the CLI workspace.
                .select_hand => {
                    if (cancelled(self.items.items[self.head..], op.header.id)) continue;
                    if (self.agent) |agent| {
                        try agent.selectHand(self, op.header.id, op.payload, e);
                        continue;
                    }
                    try e.complete(op.header.id, 1, "Unknown hand");
                },
                .tool => {
                    if (cancelled(self.items.items[self.head..], op.header.id)) continue;
                    if (self.agent) |agent| if (agentTool(op.payload)) {
                        var arena: std.heap.ArenaAllocator = .init(self.gpa);
                        defer arena.deinit();
                        const reply = try agent.call(e, arena.allocator(), op.payload);
                        try Writer.flush(&writer, e);
                        try e.complete(op.header.id, @intFromBool(reply.err), reply.text);
                        continue;
                    };
                    if (self.host_tools) |tools| if (try self.hostCall(tools, op)) continue;
                    if (comptime engine.serves_mcp) if (self.mcp) |m| if (try self.mcpCall(
                        e,
                        m,
                        op.header.id,
                        op.payload,
                    )) continue;
                    if (comptime engine.serves(.codex)) if (self.hand) |h| {
                        if (self.offload) |named| if (callsTool(op.payload, core.offload.tool_name)) {
                            try offloadOp(
                                e,
                                h,
                                self.hand_context,
                                op.header,
                                op.payload,
                                named,
                                &self.remote,
                            );
                            continue;
                        };
                        try handOp(e, h, self.hand_context, op.header, op.payload, null, &self.remote);
                        continue;
                    };
                    const ws = workspace orelse {
                        try e.complete(op.header.id, 1, "This host runs no tools.");
                        continue;
                    };
                    if (self.calls.len == max_running) try self.calls.finishFirst(e, ws, null);
                    try self.calls.start(e, ws, op.header.id, op.payload);
                },
                .permit => if (self.permit) |permit| try self.ask(
                    e,
                    permit,
                    op.header.id,
                    op.payload,
                ) else try e.complete(
                    op.header.id,
                    1,
                    "zeptos runs without a terminal to ask for permission, so this call was denied. " ++
                        "Run with --permission-mode bypass to allow tools.",
                ),
                .cancel => {
                    // The engine drops a late answer to a cancelled hold.
                    if (self.held == op.header.stream) self.held = null;
                    self.timers.cancel(op.header.stream);
                    self.remote.stop(op.header.stream);
                    if (workspace) |ws| self.calls.stop(ws, op.header.stream);
                    if (comptime engine.serves(
                        .codex,
                    ) or engine.serves(.claude)) if (self.cells) |c| c.cancel(op.header.stream);
                    if (comptime engine.serves(.codex)) if (self.hand) |h|
                        self.remote.dropCell(h, self.hand_context.session_id, op.header.stream);
                },
                .cell => try self.cell(e, op),
                // Only a workspace runs background tasks. The loop answers the hold once it is idle.
                .hold => {
                    std.debug.assert(self.held == null);
                    if (workspace != null) self.held = op.header.id else try e.complete(
                        op.header.id,
                        0,
                        "",
                    );
                },
                .wait => try self.timers.arm(
                    e,
                    net.io,
                    op.header,
                    op.payload,
                    self.items.items[self.head..],
                ),
                .store => {
                    try self.gather(e, workspace);
                    try self.store(e, journal, op);
                },
            }
        }
        self.items.clearRetainingCapacity();
        self.head = 0;
    }

    /// Answers the calls of `remote` and `calls` that ended, or waits for one of `remote`, for the
    /// earliest timer, or for the next look at the mail.
    fn awaitRemote(
        self: *Queue,
        e: *engine.Engine,
        io: std.Io,
        workspace: ?*Workspace,
    ) engine.Error!void {
        // A host tool runs beside the workspace's calls.
        if (self.calls.len > 0 and try self.calls.finishEnded(e, workspace.?)) return;
        try self.remote.finish(e, callDeadline(io, &self.timers, self.listens()));
    }

    /// Whether `op`, the next operation, calls a hand or a host tool while `remote` has no room.
    fn full(self: *Queue, op: Pending) error{OutOfMemory}!bool {
        if (op.header.kind != .tool or self.remote.calls() < max_running) return false;
        if (cancelled(self.items.items[self.head + 1 ..], op.header.id)) return false;
        if (self.agent != null and agentTool(op.payload)) return false;
        if (self.hand != null) return true;
        const tools = self.host_tools orelse return false;
        return self.offers(tools, op);
    }

    /// Whether `op` calls one of `tools`.
    fn offers(self: *Queue, tools: HostTools, op: Pending) error{OutOfMemory}!bool {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const call = parseCall(arena.allocator(), op.payload) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => false,
        };
        return tools.offers(tools.ctx, call.name);
    }

    /// Starts tool operation `op` beside the loop when it calls one of `tools`, and returns whether
    /// it did. `full` left room.
    fn hostCall(
        self: *Queue,
        tools: HostTools,
        op: Pending,
    ) engine.Error!bool {
        if (!try self.offers(tools, op)) return false;
        std.debug.assert(self.remote.calls() < max_running);
        try self.remote.launch(.{ .host = tools }, self.hand_context, op.header.id, op.payload, .{});
        return true;
    }

    /// Performs cell operation `op`. Only the claude and codex harnesses run cells, so a build
    /// without them links no cell host.
    fn cell(self: *Queue, e: *engine.Engine, op: Pending) engine.Error!void {
        if (comptime !engine.serves(.codex) and !engine.serves(.claude)) unreachable;
        const c = self.cells orelse
            return e.complete(op.header.id, 2, "{\"error\":\"This host runs no cells.\"}");
        if (comptime engine.serves(.codex)) if (c.limits.on_hand) if (self.hand) |h| {
            if (cancelled(self.items.items[self.head..], op.header.id)) return;
            return self.remote.startCell(h, self.hand_context, op.header.id, op.payload, c.limits);
        };
        try c.perform(e, op.header.id, op.payload);
    }

    /// Group commit: before a sync, the cell operations queued among the stores and the tool
    /// calls that already ended answer first, so the stores their answers add share the sync.
    /// The engine sent each of them without waiting on a queued store, so none needs one
    /// durable, and a call still starts only once its own intent is answered. The order of
    /// every other operation stays: a cell operation behind another kind waits, and ended calls
    /// answer only once nothing but stores is queued, as the loop would answer them next.
    fn gather(self: *Queue, e: *engine.Engine, workspace: ?*Workspace) engine.Error!void {
        // Each round answers a cell operation or an ended call, and a turn has finitely many.
        var rounds: u32 = 0;
        while (rounds < max_gather) : (rounds += 1) {
            var i = self.head;
            const performed = while (i < self.items.items.len) {
                switch (self.items.items[i].header.kind) {
                    .store => i += 1,
                    .cell => break true,
                    else => return,
                }
            } else false;
            if (performed) {
                const op = self.items.orderedRemove(i);
                defer op.free(self.gpa);
                try self.cell(e, op);
                continue;
            }
            const ws = workspace orelse return;
            if (self.calls.len == 0) return;
            if (!try self.calls.finishEnded(e, ws)) return;
        }
    }

    /// Even during a blocked MCP call, poll an idle admission and sync its records. Never
    /// dispatch a cell, model request, or tool from inside the inbox.
    pub const Writer = struct {
        queue: *Queue,
        journal: ?*Journal,

        pub fn flush(ctx: *anyopaque, e: *engine.Engine) engine.Error!void {
            const writer: *Writer = @ptrCast(@alignCast(ctx));
            const q = writer.queue;
            _ = e.poll();
            for (q.items.items[q.head..], q.head..) |op, i| {
                if (op.header.kind != .store) continue;
                const first = q.items.orderedRemove(i);
                defer first.free(q.gpa);
                return q.store(e, writer.journal, first);
            }
            std.debug.assert(e.stores.items.len == 0);
        }
    };

    /// Stores `first` and every later `store` in the queue with one append, then answers each in
    /// order. The other operations keep their order.
    fn store(
        self: *Queue,
        e: *engine.Engine,
        journal: ?*Journal,
        first: Pending,
    ) engine.Error!void {
        var batch: std.ArrayList(Pending) = .empty;
        defer {
            if (batch.items.len > 1) for (batch.items[1..]) |p| p.free(self.gpa);
            batch.deinit(self.gpa);
        }
        try batch.append(self.gpa, first);
        var i = self.head;
        while (i < self.items.items.len) {
            if (self.items.items[i].header.kind != .store) {
                i += 1;
                continue;
            }
            try batch.ensureUnusedCapacity(self.gpa, 1);
            batch.appendAssumeCapacity(self.items.orderedRemove(i));
        }
        const failure: ?[]const u8 = if (journal) |j| fail: {
            const payloads = try self.gpa.alloc([]const u8, batch.items.len);
            defer self.gpa.free(payloads);
            for (payloads, batch.items) |*p, op| {
                op.check();
                p.* = op.payload;
            }
            j.append(payloads) catch |err| {
                // The records may not be durable, so the engine stops. The drive loop's next
                // wait sees the cancelation again.
                if (err == error.Canceled) j.io.recancel();
                break :fail @errorName(err);
            };
            break :fail null;
        } else "This host keeps no journal.";
        if (failure == null) for (batch.items) |op| self.remote.committed(op.header.stream);
        for (batch.items) |op| try e.complete(
            op.header.id,
            @intFromBool(failure != null),
            failure orelse "",
        );
    }

    /// Answers permit operation `id` with what `permit` decides. It runs beside the loop, which
    /// serves the inbox, the lease, and the agent's mail every `tick_ms` while a person thinks, so
    /// a cancel ends the question.
    fn ask(
        self: *Queue,
        e: *engine.Engine,
        permit: Permit,
        id: u64,
        payload: []const u8,
    ) engine.Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const call = parseCall(arena.allocator(), payload) catch |err|
            return e.complete(id, 1, try callText(err));
        std.debug.assert(call.name.len > 0);
        const U = union(enum) { done: ?[]const u8, tick: std.Io.Cancelable!void };
        var buffer: [2]U = undefined;
        var select: std.Io.Select(U) = .init(permit.io, &buffer);
        const session_id = self.hand_context.session_id;
        select.concurrent(.done, Permit.answer, .{ permit, arena.allocator(), session_id, call }) catch
            return e.complete(id, 1, "zeptos has no thread to ask on, so this call was denied.");
        defer select.cancelDiscard();
        while (true) {
            const tick: std.Io.Duration = .fromMilliseconds(tick_ms);
            select.concurrent(.tick, std.Io.sleep, .{ permit.io, tick, .awake }) catch {};
            // A cancelation of the wait leaves the question unanswered and is passed on.
            const first = select.await() catch return permit.io.recancel();
            if (first == .done)
                return e.complete(id, @intFromBool(first.done != null), first.done orelse "");
            // A cancel, a steer, or a yield reaches the engine during the question, also from the
            // agent that started this one.
            try self.checkYield(e, permit.io);
            if (self.inbox) |inbox| _ = try serve(inbox, e, false);
            if (self.agent) |agent| {
                _ = try agent.serve(e);
            }
            _ = e.poll();
            if (cancelled(self.items.items[self.head..], id)) return;
        }
    }

    /// Answers tool operation `id` when it calls one of `mcp`'s tools, and returns whether it
    /// did. The call runs beside the loop, which serves the inbox every `tick_ms` meanwhile, so a
    /// cancel stops the wait. The call ends itself at its deadline.
    fn mcpCall(
        self: *Queue,
        e: *engine.Engine,
        mcp: *Mcp,
        id: u64,
        payload: []const u8,
    ) engine.Error!bool {
        var arena: std.heap.ArenaAllocator = .init(mcp.gpa);
        defer arena.deinit();
        const call = parseCall(arena.allocator(), payload) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => false,
        };
        if (!mcp.has(call.name)) return false;
        const Answer = error{OutOfMemory}!@import("mcp.zig").Answer;
        const U = union(enum) { done: Answer, tick: std.Io.Cancelable!void };
        var buffer: [2]U = undefined;
        var select: std.Io.Select(U) = .init(mcp.io, &buffer);
        // Without a unit of concurrency the call runs alone, as before.
        select.concurrent(.done, Mcp.call, .{ mcp, arena.allocator(), call.name, call.input }) catch {
            const reply = try mcp.call(arena.allocator(), call.name, call.input);
            try e.complete(id, @intFromBool(reply.failed), reply.text);
            return true;
        };
        while (true) {
            select.concurrent(.tick, std.Io.sleep, .{
                mcp.io,
                .fromMilliseconds(tick_ms),
                .awake,
            }) catch {};
            // A cancelation of the wait stops the call unanswered and is passed on.
            const first = select.await() catch {
                select.cancelDiscard();
                mcp.io.recancel();
                return true;
            };
            switch (first) {
                .done => |outcome| {
                    select.cancelDiscard();
                    const reply = try outcome;
                    try e.complete(id, @intFromBool(reply.failed), reply.text);
                    return true;
                },
                .tick => {},
            }
            // A cancel, a steer, or a yield reaches the engine during the call.
            try self.checkYield(e, mcp.io);
            if (self.inbox) |inbox| _ = try serve(inbox, e, false);
            _ = e.poll();
            if (cancelled(self.items.items[self.head..], id)) {
                select.cancelDiscard();
                return true;
            }
        }
    }
};

/// The listeners of an SDK client, which the agents of a tree ask from their own threads.
pub const Hooks = struct {
    ctx: *anyopaque,
    /// The events with a listener, one bit for each of `core.hooks.Event`.
    events: *const fn (ctx: *anyopaque) u8,
    /// Answers the hook operation `payload` of node `agent` with a JSON array in `arena`.
    ask: *const fn (
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        agent: u32,
        payload: []const u8,
    ) error{OutOfMemory}![]const u8,
};

/// The tools of an SDK client that the agents of a tree call from their own threads.
pub const HostTools = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    ctx: *anyopaque,
    /// Whether an agent can call the tool `name`.
    offers: *const fn (ctx: *anyopaque, name: []const u8) bool,
    /// Runs the call `payload` of the agent whose session is `session_id`. The result borrows
    /// `arena`. Called on a task of its own, which a cancel cancels.
    run: *const fn (
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        session_id: []const u8,
        payload: []const u8,
    ) error{ OutOfMemory, Canceled }!Result,

    pub const Result = struct { text: []const u8, failed: bool };
};

/// Asks whether each call that `ask` mode gates may run.
pub const Permit = struct {
    io: std.Io,
    ctx: *anyopaque,
    /// Returns null to allow the call of the session `session_id`, or the reason it is denied,
    /// which the model reads and which may borrow `arena`. Agent threads call it too, so it must
    /// be safe to call from several threads at once.
    call: *const fn (
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        session_id: []const u8,
        call: Call,
    ) ?[]const u8,

    fn answer(
        permit: Permit,
        arena: std.mem.Allocator,
        session_id: []const u8,
        call: Call,
    ) ?[]const u8 {
        return permit.call(permit.ctx, arena, session_id, call);
    }
};

/// What a hand call's `RemoteContext` carries besides the call: the session's facts.
pub const HandContext = struct {
    model: []const u8 = "",
    session_id: []const u8 = "",
    /// This process's turn, from 1, as the codex harness counts it.
    turn: u32 = 1,
    /// The tool output budget in tokens: 2,500 for a model the codex harness does not know, and
    /// `u64` max, an unbounded budget, for one it knows.
    output_token_budget: u64 = 2500,
    /// The id drawn for the session's host, which the hand keys its state by.
    host_context: []const u8 = "",
    /// The harness of the session or the agent, whose tools the hand may run and whose texts and
    /// yields its cells take.
    harness: []const u8 = "codex",
    /// The session has no past, so its model read no file before this process.
    fresh: bool = false,
};

/// Runs tool operation `header` on the hand: an `exec` or `wait` call the engine marks with
/// `cell_flag` as a cell there, whose calls to `host_tools` come back as callbacks, and any other
/// call as a tool call.
pub fn handOp(
    e: *engine.Engine,
    h: *Hand,
    context: HandContext,
    header: engine.OpHeader,
    payload: []const u8,
    host_tools: ?hand_mod.HostTools,
    remote: *Remote,
) engine.Error!void {
    if (header.flags == engine.cell_flag) return handCell(
        e,
        h,
        context,
        header.id,
        payload,
        host_tools,
    );
    // The hand runs as many calls side by side as a workspace does.
    while (remote.calls() >= max_running) try remote.finish(e, null);
    try remote.start(h, context, header, payload, null);
}

/// Runs `run_on_hand` call `header` with the files of `h`'s workspace, beside the turn's calls.
pub fn offloadOp(
    e: *engine.Engine,
    h: *Hand,
    context: HandContext,
    header: engine.OpHeader,
    payload: []const u8,
    named: Remote.Named,
    remote: *Remote,
) engine.Error!void {
    while (remote.calls() >= max_running) try remote.finish(e, null);
    try remote.start(h, context, header, payload, named);
}

/// Runs `exec` or `wait` call `id` as a cell on the hand (`src/hand/cells.zig`) and answers it
/// with the call's result. The cell calls `host_tools` through callbacks the hand sends while
/// the request waits. A refused request answers with the hand's message, and a dropped
/// connection with zeptos's text, which the engine takes as text.
pub fn handCell(
    e: *engine.Engine,
    h: *Hand,
    context: HandContext,
    id: u64,
    payload: []const u8,
    host_tools: ?hand_mod.HostTools,
) engine.Error!void {
    // A remote cell could dispatch nested calls without the brain checking each name.
    if (h.allowed_tools != null) return e.complete(id, 1, "Tool not allowed by this hand.");
    var arena_state: std.heap.ArenaAllocator = .init(h.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call = parseCall(arena, payload) catch |err|
        return e.complete(id, 1, try callText(err));
    const turn_id = try arena.print("{s}:{d}", .{ context.session_id, context.turn });
    const cell: core.remote.Operation.Cell = .{ .input = call.input, .harness = context.harness, .host_tools = if (host_tools) |t| t.names else &.{}, .context = .{
        .model = context.model,
        .session_id = context.session_id,
        .call_id = call.id,
        .turn_id = turn_id,
        .output_token_budget = context.output_token_budget,
        .host_context = context.host_context,
    } };
    var answered: std.ArrayList(hand_mod.Answered) = .empty;
    var message: []const u8 = "";
    const value = h.request(
        arena,
        if (std.mem.eql(u8, call.name, "wait")) .{ .wait = cell } else .{ .execute = cell },
        .{ .alone = true, .answered = &answered, .host_tools = host_tools, .message = &message },
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => h.io.recancel(),
        error.Refused => e.complete(id, 1, message),
        error.NotDispatched => e.complete(
            id,
            1,
            "The hand's connection dropped before the hand received this call, so it did not run.",
        ),
        else => e.complete(id, 1, try lostCellText(arena, answered.items)),
    };
    const Reply = struct { output: core.json.Raw = .{}, success: bool = false };
    const reply = core.json.parse(
        Reply,
        arena,
        value,
    ) catch return e.complete(id, 1, "The hand sent a cell result zeptos cannot read.");
    try e.complete(id, @intFromBool(!reply.success), reply.output.bytes);
}

/// The longest host tool result a lost cell's text repeats, as the engine's crash text (J10)
/// repeats a nested call's result.
const lost_result_bytes = 2000;

/// The text of a cell whose hand connection failed while it ran: its outcome is unknown, and
/// each host tool call it made through the brain, with its result, so the model can see what
/// already ran before it runs the cell again. zeptos's own text, shaped as the crash text.
fn lostCellText(
    arena: std.mem.Allocator,
    answered: []const hand_mod.Answered,
) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(
        arena,
        "The hand's connection failed while it ran this cell, so its outcome is unknown and it " ++
            "was not retried.",
    );
    if (answered.len > 0) try out.appendSlice(
        arena,
        " Before the connection failed, the cell called these host tools:",
    );
    for (answered) |a| {
        const text = a.result.text;
        var cut = @min(text.len, lost_result_bytes);
        while (cut < text.len and cut > 0 and text[cut] & 0xc0 == 0x80) cut -= 1;
        std.debug.assert(cut <= lost_result_bytes);
        try out.print(
            arena,
            "\n- {s} {s}:\n{s}",
            .{ a.name, if (a.result.failed) "failed" else "returned", text[0..cut] },
        );
        if (cut < text.len) try out.print(arena, "\n[{d} more bytes]", .{text.len - cut});
    }
    std.debug.assert(out.items.len > 0);
    return out.items;
}

const RemoteResult = struct { status: u32 = 1, text: []const u8 };

/// The calls of one session that run on its hand or in its host's tools, side by side. Each waits
/// for its reply on a task of its own, off the engine thread, so a cell can yield, wait or terminate
/// during a long action.
pub const Remote = struct {
    const Job = struct {
        arena: std.heap.ArenaAllocator,
        remote: *Remote,
        where: Where,
        context: HandContext,
        id: u64,
        /// A cell's call, whose ack waits until the journal holds the result.
        nested: bool,
        payload: []const u8 = "",
        /// Set for a `run_on_hand` call: the hand it names, resolved on the job's task.
        named: ?Named = null,
        /// Set for a cell operation: the limits of the sandbox that the hand opens.
        cell: ?Cells.Limits = null,
        done: std.atomic.Value(bool) = .init(false),
        task: ?std.Io.Future(engine.Error!RemoteResult) = null,
        ack: ?Hand.Ack = null,

        fn run(job: *Job) engine.Error!RemoteResult {
            defer {
                job.done.store(true, .release);
                job.remote.ended.set(job.where.io());
            }
            switch (job.where) {
                .host => |tools| return hostTool(job, tools),
                .hand => |h| {
                    if (comptime !engine.serves(.codex)) unreachable;
                    if (job.named) |named| return offload(job, h, named);
                    if (job.cell) |limits| return cellStep(job, h, limits);
                    return handTool(job.arena.allocator(), h, job.context, job.payload, .{
                        .ack = if (job.nested) &job.ack else null,
                        .lease = &job.remote.lease,
                    });
                },
            }
        }

        fn hostTool(job: *Job, tools: HostTools) engine.Error!RemoteResult {
            const result = tools.run(
                tools.ctx,
                job.arena.allocator(),
                job.context.session_id,
                job.payload,
            ) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                // A cancel drops the answer. Without one, the tool failed by itself.
                error.Canceled => .{ .text = @errorName(err) },
            };
            return .{ .status = @intFromBool(result.failed), .text = result.text };
        }

        fn free(job: *Job) void {
            if (job.task) |*task| _ = task.cancel(job.where.io()) catch {};
            job.arena.deinit();
            job.where.gpa().destroy(job);
        }
    };

    /// What runs a call.
    const Where = union(enum) {
        hand: *Hand,
        host: HostTools,

        fn io(self: Where) std.Io {
            return switch (self) {
                inline else => |w| w.io,
            };
        }

        fn gpa(self: Where) std.mem.Allocator {
            return switch (self) {
                inline else => |w| w.gpa,
            };
        }
    };

    jobs: std.ArrayList(*Job) = .empty,
    /// Set as each call ends.
    ended: std.Io.Event = .unset,
    /// The last instant the SDK's lease permits a first send, which its owner moves on renewal.
    lease: Hand.Lease = .init(std.math.maxInt(i64)),
    /// The acks of results on their way to the journal.
    pending: std.ArrayList(struct { op: u64, ack: Hand.Ack }) = .empty,
    /// The live cells on the hand: the hash of each one's slot, and the operation that last drove it.
    cells: [core.cells.max_cells]struct { slot: u64 = 0, op: u64 = 0 } = @splat(.{}),
    /// The turn ran a cell on the hand. A cancel forgets the cell while its script still computes.
    reached: bool = false,

    /// The hands a `run_on_hand` call can reach. `resolve` runs on the call's own task.
    pub const Named = struct {
        ctx: *anyopaque,
        resolve: *const fn (*anyopaque, []const u8) error{OutOfMemory}!?*Hand,
        /// The id of the hand that runs the turn, or empty for a hand without one.
        own: []const u8 = "",
        /// The calls are an agent's. The session's own turn then does not end them on the hand.
        agent: bool = false,
    };

    pub fn busy(self: *const Remote) bool {
        return self.jobs.items.len > 0;
    }

    /// The tool calls that run, without the cell operations.
    fn calls(self: *const Remote) u32 {
        var n: u32 = 0;
        for (self.jobs.items) |job| n += @intFromBool(job.cell == null);
        return n;
    }

    /// Runs cell operation `id` in the hand's sandbox, beside the loop, which then still serves a
    /// message or a cancel while the script computes or the hand is out of reach.
    pub fn startCell(
        self: *Remote,
        h: *Hand,
        context: HandContext,
        id: u64,
        payload: []const u8,
        limits: Cells.Limits,
    ) error{OutOfMemory}!void {
        std.debug.assert(limits.on_hand);
        var scratch: std.heap.ArenaAllocator = .init(h.gpa);
        defer scratch.deinit();
        const Slot = struct { slot: core.json.String };
        // The engine wrote the payload, so only memory can run out here.
        const read = core.json.parse(Slot, scratch.allocator(), payload) catch
            return error.OutOfMemory;
        const slot = std.hash.Wyhash.hash(0, read.slot.value);
        // An entry with operation 0 is free. A turn holds at most `max_cells` cells.
        const entry = for (&self.cells) |*cell| {
            if (cell.op != 0 and cell.slot == slot) break cell;
        } else for (&self.cells) |*cell| {
            if (cell.op == 0) break cell;
        } else &self.cells[0];
        entry.* = .{ .slot = slot, .op = id };
        self.reached = true;
        try self.launch(.{ .hand = h }, context, id, payload, .{ .cell = limits });
    }

    /// Forgets the cell that operation `op` last drove, and returns whether one was.
    fn forgetCell(self: *Remote, op: u64) bool {
        std.debug.assert(op != 0);
        for (&self.cells) |*cell| if (cell.op == op) {
            cell.op = 0;
            return true;
        };
        return false;
    }

    /// Drops every cell on the hand at the turn's end. The engine's own cancels wait for the host's
    /// next step, and a session that goes idle takes none, so a script would compute on. A cancelled
    /// script still holds the session's sandbox, and only this drop gives the next turn another one.
    pub fn dropCells(self: *Remote, h: *Hand, session_id: []const u8) void {
        if (!self.reached) return;
        self.reached = false;
        self.cells = @splat(.{});
        h.tell(.{ .cell_drop = .{ .session_id = session_id, .run = h.cell_run, .op = null } });
    }

    /// Drops the hand's cell that operation `op` last drove, if the engine cancelled one.
    pub fn dropCell(self: *Remote, h: *Hand, session_id: []const u8, op: u64) void {
        if (op == 0 or !self.forgetCell(op)) return;
        h.tell(.{ .cell_drop = .{ .session_id = session_id, .run = h.cell_run, .op = op } });
    }

    fn start(
        self: *Remote,
        h: *Hand,
        context: HandContext,
        header: engine.OpHeader,
        payload: []const u8,
        named: ?Named,
    ) !void {
        std.debug.assert(self.calls() < max_running);
        return self.launch(.{ .hand = h }, context, header.id, payload, .{
            .nested = header.flags == engine.nested_flag,
            .named = named,
        });
    }

    fn launch(
        self: *Remote,
        where: Where,
        context: HandContext,
        id: u64,
        payload: []const u8,
        kind: struct { nested: bool = false, named: ?Named = null, cell: ?Cells.Limits = null },
    ) error{OutOfMemory}!void {
        const gpa = where.gpa();
        const io = where.io();
        const job = try gpa.create(Job);
        job.* = .{
            .arena = .init(gpa),
            .remote = self,
            .where = where,
            .context = context,
            .id = id,
            .nested = kind.nested,
            .named = kind.named,
            .cell = kind.cell,
        };
        errdefer job.free();
        job.payload = try job.arena.allocator().dupe(u8, payload);
        try self.jobs.append(gpa, job);
        // `async` runs the call on this thread once the process has more busy tasks than processors,
        // and the loop then reads no steer and no cancel until the call ends.
        job.task = io.concurrent(Job.run, .{job}) catch io.async(Job.run, .{job});
    }

    /// Answers every call that ended, and waits for one to end first when none has. The results
    /// that end together so share a journal append.
    pub fn finish(
        self: *Remote,
        e: *engine.Engine,
        until: ?std.Io.Clock.Timestamp,
    ) engine.Error!void {
        std.debug.assert(self.busy());
        const io = self.jobs.items[0].where.io();
        self.ended.reset();
        if (try self.finishEnded(e)) return;
        const timeout: std.Io.Timeout = if (until) |t| .{ .deadline = t } else .none;
        self.ended.waitTimeout(io, timeout) catch |err| switch (err) {
            error.Timeout => return,
            error.Canceled => return io.recancel(),
        };
        _ = try self.finishEnded(e);
    }

    fn finishEnded(self: *Remote, e: *engine.Engine) engine.Error!bool {
        var any = false;
        // The engine starts no call before the loop returns to it, so only ends move the list.
        var i: u32 = 0;
        while (i < self.jobs.items.len) {
            const job = self.jobs.items[i];
            if (!job.done.load(.acquire)) {
                i += 1;
                continue;
            }
            any = true;
            defer self.stop(job.id);
            const result = try job.task.?.await(job.where.io());
            job.task = null;
            const ack = job.ack;
            if (job.cell != null and result.status != 0) _ = self.forgetCell(job.id);
            if (ack) |a| if (e.journal_on) try self.pending.append(
                job.where.gpa(),
                .{ .op = job.id, .ack = a },
            );
            try e.complete(job.id, result.status, result.text);
            if (ack) |a| if (!e.journal_on) a.send();
        }
        return any;
    }

    pub fn committed(self: *Remote, op: u64) void {
        if (comptime !engine.serves(.codex)) return;
        for (self.pending.items, 0..) |pending, i| {
            if (pending.op != op) continue;
            _ = self.pending.swapRemove(i);
            pending.ack.send();
            if (self.pending.items.len == 0) self.pending.clearAndFree(pending.ack.hand.gpa);
            return;
        }
    }

    pub fn stop(self: *Remote, id: u64) void {
        for (self.jobs.items, 0..) |job, i| {
            if (job.id != id) continue;
            _ = self.jobs.orderedRemove(i);
            if (!self.busy()) self.jobs.clearAndFree(job.where.gpa());
            return job.free();
        }
    }

    pub fn stopAll(self: *Remote) void {
        if (self.pending.items.len > 0)
            self.pending.clearAndFree(self.pending.items[0].ack.hand.gpa);
        while (self.busy()) self.stop(self.jobs.items[0].id);
    }
};

/// Runs a `run_on_hand` call: `core.offload` decides each step, and each is an `sh.command` on the
/// turn's hand or on the named one. The reply borrows the job's arena.
fn offload(job: *Remote.Job, own: *Hand, named: Remote.Named) engine.Error!RemoteResult {
    const steps = core.offload;
    const arena = job.arena.allocator();
    const call = parseCall(arena, job.payload) catch |err| return .{ .text = try callText(err) };
    const input = try steps.Input.read(arena, call.input) orelse
        return .{ .text = steps.invalid_input };
    if (std.mem.eql(u8, input.hand, named.own)) return .{ .text = steps.own_hand };
    const there = try named.resolve(named.ctx, input.hand) orelse
        return .{ .text = steps.unknown_hand };
    std.debug.assert(there != own);
    if (named.agent) there.beginCall() else there.beginTurn();
    defer if (named.agent) there.endCall();
    var key: u64 = undefined;
    own.io.random(std.mem.asBytes(&key));
    var run: steps.Call = .init(arena, .{
        .command = input.command,
        .hand = input.hand,
        .here = own.workspace orelse "",
        .there = there.workspace orelse "",
        .key = key,
    });
    // Each holds one piece of a pack at a time: a step's input, and the reply to it.
    var asked: std.heap.ArenaAllocator = .init(own.gpa);
    defer asked.deinit();
    var answered: std.heap.ArenaAllocator = .init(own.gpa);
    defer answered.deinit();
    var step = try run.next(asked.allocator(), "", false);
    var count: u32 = 0;
    while (step == .call) : (count += 1) {
        _ = answered.reset(.retain_capacity);
        const hand = if (step.call.side == .here) own else there;
        const reply = try handCall(answered.allocator(), hand, job.context, .{
            .id = try answered.allocator().print("{s}-{d}", .{ call.id, count }),
            .name = "sh.command",
            .input = step.call.input,
        }, .{ .lease = &job.remote.lease });
        _ = asked.reset(.retain_capacity);
        step = try run.next(asked.allocator(), reply.text, reply.status != 0);
    }
    return .{
        .status = @intFromBool(step.done.is_error),
        .text = try arena.dupe(u8, step.done.text),
    };
}

/// Runs one cell operation in the hand's sandbox: its payload goes out in pieces, and its report
/// comes back in pieces. A hand that fails ends the cell, since the sandbox held its state.
fn cellStep(job: *Remote.Job, h: *Hand, limits: Cells.Limits) engine.Error!RemoteResult {
    const arena = job.arena.allocator();
    var message: []const u8 = "";
    const report = cellReport(job, h, limits, &message) catch |err| {
        const text = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => interrupted: {
                h.io.recancel();
                break :interrupted "The script was interrupted.";
            },
            error.Refused => message,
            error.BadFrame => "The hand runs an older zeptos that cannot run this session's " ++
                "scripts. Update zeptos on the hand.",
            error.NotDispatched => "The hand was out of reach, so the script stopped here.",
            else => "The hand's connection failed while it ran this script, so the script ended.",
        };
        const failed = try arena.print("{{\"error\":{f}}}", .{std.json.fmt(text, .{})});
        return .{ .status = 2, .text = try Cells.stamp(h.io, arena, failed) };
    };
    return .{ .status = report.status, .text = try Cells.stamp(h.io, arena, report.bytes) };
}

/// The times one cell operation goes out again after a drop that kept it from the hand.
const max_resends = 8;

/// The report of a cell operation, as the hand's sandbox wrote it.
fn cellReport(
    job: *Remote.Job,
    h: *Hand,
    limits: Cells.Limits,
    message: *[]const u8,
) hand_mod.Error!struct { status: u32, bytes: []const u8 } {
    const standard = std.base64.standard;
    // Each holds one piece at a time.
    var scratch: std.heap.ArenaAllocator = .init(h.gpa);
    defer scratch.deinit();
    const Piece = struct {
        status: core.json.Uint(u32),
        size: core.json.Uint(u32),
        data: core.json.String,
    };
    const session_id = job.context.session_id;
    const asks: Hand.Options = .{ .lease = &job.remote.lease, .message = message };
    var report: []u8 = &.{};
    var at: usize = 0;
    var sent: usize = 0;
    var resent: u32 = 0;
    while (true) {
        _ = scratch.reset(.retain_capacity);
        const a = scratch.allocator();
        const sending = sent < job.payload.len;
        const operation: core.remote.Operation = if (sending) step: {
            const bytes = job.payload[sent..@min(job.payload.len, sent + piece_bytes)];
            const data = try a.alloc(u8, standard.Encoder.calcSize(bytes.len));
            break :step .{ .cell_step = .{
                .session_id = session_id,
                .run = h.cell_run,
                .op = job.id,
                .at = sent,
                .data = standard.Encoder.encode(data, bytes),
                .more = sent + bytes.len < job.payload.len,
                .max_checks = limits.max_checks,
                .memory_bytes = limits.memory_bytes,
            } };
        } else .{ .cell_read = .{
            .session_id = session_id,
            .run = h.cell_run,
            .op = job.id,
            .at = at,
        } };
        const value = h.request(a, operation, asks) catch |err| {
            // The link dropped before the hand read the request, and stands again, so nothing ran.
            if (err == error.NotDispatched and resent < max_resends and h.attached()) {
                resent += 1;
                continue;
            }
            // The message lives in the piece's arena.
            if (err == error.Refused) message.* = try job.arena.allocator().dupe(u8, message.*);
            return err;
        };
        // An older hand answers `null` to an operation it does not know.
        const piece = core.json.parse(Piece, a, value) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.BadFrame,
        };
        if (sending) sent += @min(job.payload.len - sent, piece_bytes);
        if (sent < job.payload.len) continue;
        // The hand names the size, so a faulty one must not exhaust this process.
        if (piece.size.value > cell_steps.max_transfer_bytes) return error.Dropped;
        if (sending) report = try job.arena.allocator().alloc(u8, piece.size.value);
        const size = standard.Decoder.calcSizeForSlice(piece.data.value) catch return error.Dropped;
        if (size == 0 or size > report.len - at) return error.Dropped;
        standard.Decoder.decode(report[at..][0..size], piece.data.value) catch return error.Dropped;
        at += size;
        if (at < report.len) continue;
        if (report.len < 2 or report[0] != '{') return error.Dropped;
        return .{ .status = @min(piece.status.value, 2), .bytes = report };
    }
}

/// The reply borrows the job's arena until the engine copies it.
fn handTool(
    arena: std.mem.Allocator,
    h: *Hand,
    context: HandContext,
    payload: []const u8,
    asks: Hand.Options,
) engine.Error!RemoteResult {
    const call = parseCall(arena, payload) catch |err| return .{ .text = try callText(err) };
    return handCall(arena, h, context, call, asks);
}

fn handCall(
    arena: std.mem.Allocator,
    h: *Hand,
    context: HandContext,
    call: Call,
    asks: Hand.Options,
) engine.Error!RemoteResult {
    if (h.allowed_tools) |tools| {
        for (tools) |name| {
            if (std.mem.eql(u8, name, call.name)) break;
        } else return .{ .text = "Tool not allowed by this hand." };
    }
    const turn_id = try arena.print("{s}:{d}", .{ context.session_id, context.turn });
    var message: []const u8 = "";
    var asked = asks;
    asked.message = &message;
    asked.fresh = context.fresh and std.mem.eql(u8, call.name, "Write");
    const output = h.call(arena, .{
        .call = .{
            .name = call.name,
            .input = call.input,
            .context = .{
                .model = context.model,
                .session_id = context.session_id,
                // The workspace recognizes structured Bash by the /code- in a nested id.
                .call_id = if (call.operation_id) |op| try arena.print("zeptos/code-{s}", .{op}) else call.id,
                .turn_id = turn_id,
                .output_token_budget = context.output_token_budget,
                .host_context = context.host_context,
            },
            .selected_tools = core.remote.selectedTools(context.harness),
        },
    }, asked) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => blk: {
            h.io.recancel();
            break :blk .{ .text = "The hand call was interrupted. Its outcome is unknown." };
        },
        error.Refused => .{ .text = message },
        error.NotDispatched => .{ .text = "The hand's connection dropped before the hand " ++
            "received this call, so it did not run." },
        else => .{ .text = "The hand's connection failed while it held this call, so its " ++
            "outcome is unknown and it was not retried." },
    };
    return .{ .status = @intFromBool(!output.success), .text = output.output };
}

/// The call names one of the agent tools, which the tree answers.
pub fn agentTool(payload: []const u8) bool {
    for (core.harness.claude.agent_names) |name| if (callsTool(payload, name)) return true;
    return false;
}

/// Whether tool operation `payload` calls the tool `name`.
fn callsTool(payload: []const u8, name: []const u8) bool {
    // The engine writes `{"id":…,"name":…,"input":…}`, and an escaped id holds no bare quote.
    const key = "\"name\":\"";
    const at = std.mem.indexOf(u8, payload, key) orelse return false;
    const rest = payload[at + key.len ..];
    return rest.len > name.len and std.mem.startsWith(u8, rest, name) and rest[name.len] == '"';
}

/// Serves the inbox's messages. A file system failure leaves them for a later listing.
fn serve(inbox: *Inbox, e: *engine.Engine, throttle: bool) engine.Error!u32 {
    return inbox.serve(e, throttle) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unavailable => 0,
    };
}

/// The tool calls a drive loop runs, at most `max_running`: each a foreground Bash command that
/// `Workspace.begin` started, with the operation it answers. The Zig SDK's session runs its
/// workspace calls with it too.
pub const Calls = struct {
    ops: [max_running]u64 = undefined,
    running: [max_running]Workspace.Running = undefined,
    len: u32 = 0,

    /// Starts tool operation `id` on `ws`. A call that needs no wait is answered at once, and a
    /// foreground Bash command runs until `finishFirst` answers it. Room must be left.
    pub fn start(
        calls: *Calls,
        e: *engine.Engine,
        ws: *Workspace,
        id: u64,
        payload: []const u8,
    ) engine.Error!void {
        std.debug.assert(calls.len < max_running);
        var arena: std.heap.ArenaAllocator = .init(ws.gpa);
        defer arena.deinit();
        const call = parseCall(
            arena.allocator(),
            payload,
        ) catch |err| return e.complete(id, 1, try callText(err));
        try calls.startCall(e, ws, id, call.name, call.input, call.id);
    }

    /// `start` for a call already read, as the Zig SDK's session reads it.
    pub fn startCall(
        calls: *Calls,
        e: *engine.Engine,
        ws: *Workspace,
        id: u64,
        name: []const u8,
        input: []const u8,
        call_id: []const u8,
    ) engine.Error!void {
        std.debug.assert(calls.len < max_running);
        switch (try ws.begin(name, input, call_id)) {
            .done => |result| try answer(e, ws, id, result),
            .running => |running| {
                calls.ops[calls.len] = id;
                calls.running[calls.len] = running;
                calls.len += 1;
            },
        }
    }

    /// Waits until a call is done or past its timeout, finishes it, and answers it, or returns
    /// once `until` passes. A cancelation of the wait stops every call unanswered and is passed
    /// on.
    pub fn finishFirst(
        calls: *Calls,
        e: *engine.Engine,
        ws: *Workspace,
        until: ?std.Io.Clock.Timestamp,
    ) engine.Error!void {
        std.debug.assert(calls.len > 0);
        // A kick returns unanswered, so the loop reads the mail that asked to stop the turn.
        const at = (ws.waitAny(calls.running[0..calls.len], until) catch {
            calls.stopAll(ws);
            return ws.io.recancel();
        }) orelse return;
        const id = calls.ops[at];
        var running = calls.remove(at);
        try answer(e, ws, id, try ws.finish(&running));
    }

    /// Answers the first call that already ended, without waiting. Returns whether one did.
    pub fn finishEnded(calls: *Calls, e: *engine.Engine, ws: *Workspace) engine.Error!bool {
        std.debug.assert(calls.len > 0);
        const now: std.Io.Clock.Timestamp = .now(ws.io, .awake);
        const at = (ws.waitAny(calls.running[0..calls.len], now) catch {
            calls.stopAll(ws);
            ws.io.recancel();
            return false;
        }) orelse return false;
        const id = calls.ops[at];
        var running = calls.remove(at);
        try answer(e, ws, id, try ws.finish(&running));
        return true;
    }

    /// Stops the call that answers operation `id`, if it runs. The engine sends a `cancel` for
    /// each call it stopped waiting for, so the call gets no answer.
    pub fn stop(calls: *Calls, ws: *Workspace, id: u64) void {
        const at = std.mem.indexOfScalar(u64, calls.ops[0..calls.len], id) orelse return;
        comptime std.debug.assert(max_running <= std.math.maxInt(u32));
        var running = calls.remove(@intCast(at));
        ws.stop(&running);
    }

    /// Stops every call, unanswered.
    pub fn stopAll(calls: *Calls, ws: *Workspace) void {
        while (calls.len > 0) {
            var running = calls.remove(calls.len - 1);
            ws.stop(&running);
        }
    }

    /// Takes call `at` out, keeping the others in the order they started.
    fn remove(calls: *Calls, at: u32) Workspace.Running {
        std.debug.assert(at < calls.len);
        std.debug.assert(calls.len <= max_running);
        const running = calls.running[at];
        @memmove(calls.ops[at .. calls.len - 1], calls.ops[at + 1 .. calls.len]);
        @memmove(calls.running[at .. calls.len - 1], calls.running[at + 1 .. calls.len]);
        calls.len -= 1;
        return running;
    }
};

/// Pushes the notices of background tasks that ended, then answers tool operation `id` with
/// `result`, whose text it frees.
fn answer(e: *engine.Engine, ws: *Workspace, id: u64, result: Workspace.Result) engine.Error!void {
    defer ws.gpa.free(result.text);
    // A background task that ended during the call is written after its results.
    _ = try pushNotices(e, ws);
    try e.complete(id, @intFromBool(result.is_error), result.text);
}

/// Whether a `cancel` of operation `id` waits in `later`, so the engine stopped waiting for it.
pub fn cancelled(later: []const Queue.Pending, id: u64) bool {
    for (later) |p| if (p.header.kind == .cancel and p.header.stream == id) return true;
    return false;
}

/// A tool or permit operation's call, `{"id":…,"name":…,"input":…}`, with slices into `payload`
/// or `arena`.
pub const Call = struct {
    id: []const u8,
    name: []const u8,
    operation_id: ?[]const u8 = null,
    input: []const u8,
};

pub const CallError = error{ InvalidCall, NoInput, OutOfMemory };

/// The result of a call that `parseCall` could not read. Without memory the turn fails instead,
/// since the model must not read that its call was wrong.
pub fn callText(err: CallError) error{OutOfMemory}![]const u8 {
    return switch (err) {
        error.InvalidCall => "The tool call was not valid JSON.",
        error.NoInput => "The tool call has no input.",
        error.OutOfMemory => error.OutOfMemory,
    };
}

pub fn parseCall(arena: std.mem.Allocator, payload: []const u8) CallError!Call {
    // `core.json.String` keeps std.json's f128 parser out of the binary.
    const Head = struct {
        id: core.json.String,
        name: core.json.String,
        operation_id: ?core.json.String = null,
    };
    const head = core.json.parse(Head, arena, payload) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidCall,
    };
    // The input goes to the tool as the model sent it, because the tool validates the exact
    // bytes (`1000.0` is an invalid Bash timeout). The engine writes it last, after the strings.
    const key = "\",\"input\":";
    const at = std.mem.indexOf(u8, payload, key) orelse return error.NoInput;
    return .{
        .id = head.id.value,
        .name = head.name.value,
        .operation_id = if (head.operation_id) |op| op.value else null,
        .input = payload[at + key.len .. payload.len - 1],
    };
}

/// The model call a loop runs beside its other work, such as a journal append or an inbox. A model
/// that is silent then holds up neither a message, such as a cancel, nor a lease. The Zig SDK's
/// session waits for its model with it too.
pub const Model = struct {
    flight: ?Flight = null,
    /// Set once `flight` has its answer.
    done: std.Io.Event = .unset,

    const Pending = Queue.Pending;
    const Flight = struct { op: Pending, answer: std.Io.Future(Net.Fetched), io: std.Io };

    /// Sends the `fetch` at `head` of `queue`, if one is there, on a task of its own. `done`'s
    /// address and `net` stay until the call lands or is ditched.
    pub fn depart(m: *Model, net: *Net, queue: *std.ArrayList(Pending), head: u32) void {
        if (m.flight != null) return;
        if (head == queue.items.len) return;
        const op = queue.items[head];
        if (op.header.kind != .fetch) return;
        op.check();
        m.done.reset();
        const call = .{ net, op.header, op.payload, &m.done };
        const fetched = net.io.concurrent(fly, call) catch return;
        _ = queue.orderedRemove(head);
        m.flight = .{ .op = op, .answer = fetched, .io = net.io };
    }

    fn fly(
        net: *Net,
        header: engine.OpHeader,
        payload: []const u8,
        done: *std.Io.Event,
    ) Net.Fetched {
        defer done.set(net.io);
        return net.fetchOp(header, payload);
    }

    /// Whether the call has its answer, which it waits for until the next look at the inbox.
    pub fn landed(m: *Model) bool {
        const io = m.flight.?.io;
        m.done.waitTimeout(io, .{ .deadline = nextLook(io) }) catch |err| {
            if (err == error.Timeout) return false;
            // The wait of `land` meets the cancelation.
            io.recancel();
        };
        return true;
    }

    /// Whether the operation at `head` runs now, or the loop looks at its inbox first. A `fetch`
    /// leaves on a task of its own, and a `read` stays queued until it has something to read.
    pub fn ready(m: *Model, net: *Net, queue: *std.ArrayList(Pending), head: u32) bool {
        std.debug.assert(head < queue.items.len);
        const op = queue.items[head];
        if (op.header.kind == .fetch) {
            m.depart(net, queue, head);
            return m.flight == null or m.flight.?.op.header.id != op.header.id;
        }
        if (op.header.kind != .read) return true;
        return net.readable(op.header.stream, nextLook(net.io));
    }

    /// Waits for the call, if one is out, and answers it.
    pub fn land(m: *Model, gpa: std.mem.Allocator, e: *engine.Engine) engine.Error!void {
        var flight = m.flight orelse return;
        const fetched = flight.answer.await(flight.io);
        m.flight = null;
        defer flight.op.free(gpa);
        try e.complete(flight.op.header.id, fetched.status, fetched.answer());
    }

    /// Ends the call without its answer.
    pub fn ditch(m: *Model, gpa: std.mem.Allocator) void {
        var flight = m.flight orelse return;
        _ = flight.answer.cancel(flight.io);
        m.flight = null;
        flight.op.free(gpa);
    }

    /// Ends the call whose stream `close` closes, before the engine reuses the request bytes that
    /// the call borrows (`engine.Sink`).
    pub fn dropClosed(m: *Model, gpa: std.mem.Allocator, close: *const engine.OpHeader) void {
        const flight = m.flight orelse return;
        if (close.kind == .close and close.stream == flight.op.header.id) m.ditch(gpa);
    }

    fn nextLook(io: std.Io) std.Io.Clock.Timestamp {
        return .fromNow(io, .{ .raw = .fromMilliseconds(tick_ms), .clock = .awake });
    }
};

/// How often a loop that waits for a call beside it serves the inbox, in milliseconds.
const tick_ms = 100;

/// Runs tool operation `id` on `workspace` to its end and answers it. Replay's session cases
/// call it from their own loop, which sends a second prompt before the tool runs.
pub fn runTool(
    e: *engine.Engine,
    id: u64,
    payload: []const u8,
    workspace: ?*Workspace,
) engine.Error!void {
    const ws = workspace orelse return e.complete(id, 1, "This host runs no tools.");
    var arena: std.heap.ArenaAllocator = .init(ws.gpa);
    defer arena.deinit();
    const call = parseCall(
        arena.allocator(),
        payload,
    ) catch |err| return e.complete(id, 1, try callText(err));
    try answer(e, ws, id, try ws.run(call.name, call.input, call.id));
}

/// Answers a `wait` once its delay has passed. A `cancel` of it already queued in `later` means
/// the engine stopped waiting, so it gets no sleep and no answer. A cancelation of the sleep is
/// passed on, and the wait stays unanswered as after a cancel. The Zig SDK's session answers its
/// waits with it too.
/// The deadline of a wait for a running tool call: the earliest timer, and with an inbox at most
/// 100 ms from now. A message sent during a long call, such as a steer during a Bash `sleep`,
/// then reaches the engine before the call's result starts the next model request, as the
/// TypeScript session reads its inbox on a timer beside the call. The Zig SDK's session waits
/// the same way.
pub fn callDeadline(io: std.Io, timers: *const Timers, inbox: bool) ?std.Io.Clock.Timestamp {
    const timer = timers.earliest();
    if (!inbox) return timer;
    const listing: std.Io.Clock.Timestamp = .fromNow(
        io,
        .{ .raw = .fromMilliseconds(100), .clock = .awake },
    );
    const t = timer orelse return listing;
    return if (t.compare(.lt, listing)) t else listing;
}

/// The engine's `wait` operations: a retry's delay and a Code Mode observer's yield. Each is
/// answered with the host's monotonic clock in milliseconds once it fires, and a 0 ms one at
/// once, which stamps the start of a cell call (`specs/007-cells`). Timers run beside tool calls:
/// the loop waits for the first of a finished command and the earliest deadline. The Zig SDK's
/// session keeps one too.
pub const Timers = struct {
    /// The cells' observers and a retry's delay, with room to spare.
    const max = 16;
    /// The answer to a wait past `max`.
    const full_text = std.fmt.comptimePrint("the host already times {d} waits", .{max});

    ids: [max]u64 = undefined,
    deadlines: [max]std.Io.Clock.Timestamp = undefined,
    len: u32 = 0,

    /// Arms `wait` operation `header` for the milliseconds in `payload`. One cancelled later in
    /// `later` is dropped, and a 0 ms one is answered now. One past `max` is answered with
    /// status 1, which fails a retry's run instead of firing it at once.
    pub fn arm(
        t: *Timers,
        e: *engine.Engine,
        io: std.Io,
        header: engine.OpHeader,
        payload: []const u8,
        later: []const Queue.Pending,
    ) engine.Error!void {
        if (cancelled(later, header.id)) return;
        // The engine writes the delay in milliseconds as decimal digits, and a retry's wait lasts
        // at most the 600 s of patience (`specs/003-retry` R4).
        const ms = std.fmt.parseInt(u32, payload, 10) catch 0;
        if (ms == 0) return fire(e, io, header.id);
        if (t.len == max) return e.complete(header.id, 1, full_text);
        t.ids[t.len] = header.id;
        t.deadlines[t.len] = .fromNow(io, .{ .raw = .fromMilliseconds(ms), .clock = .awake });
        t.len += 1;
    }

    /// Drops the timer of operation `id`, which the engine no longer waits for.
    pub fn cancel(t: *Timers, id: u64) void {
        const at = std.mem.indexOfScalar(u64, t.ids[0..t.len], id) orelse return;
        comptime std.debug.assert(max <= std.math.maxInt(u32));
        t.remove(@intCast(at));
    }

    /// Answers each timer past its deadline, earliest first, and returns whether one fired.
    pub fn fireDue(t: *Timers, e: *engine.Engine, io: std.Io) engine.Error!bool {
        var fired = false;
        while (t.first()) |at| {
            if (t.deadlines[at].compare(.gt, .now(io, .awake))) break;
            const id = t.ids[at];
            t.remove(at);
            try fire(e, io, id);
            fired = true;
        }
        return fired;
    }

    /// The earliest deadline, or null with no timer.
    pub fn earliest(t: *const Timers) ?std.Io.Clock.Timestamp {
        return t.deadlines[t.first() orelse return null];
    }

    /// Sleeps until the earliest deadline, and with `inbox` at most 100 ms (`callDeadline`). A
    /// cancelation of the sleep is passed on.
    pub fn sleep(t: *const Timers, io: std.Io, inbox: bool) engine.Error!void {
        const deadline = callDeadline(io, t, inbox).?;
        io.sleep(
            .fromNanoseconds(
                @intCast(
                    @max(
                        0,
                        std.Io.Clock.Timestamp.now(
                            io,
                            .awake,
                        ).durationTo(deadline).raw.toNanoseconds(),
                    ),
                ),
            ),
            .awake,
        ) catch |err| switch (err) {
            error.Canceled => return io.recancel(),
        };
    }

    fn first(t: *const Timers) ?u32 {
        if (t.len == 0) return null;
        std.debug.assert(t.len <= max);
        var at: u32 = 0;
        for (t.deadlines[1..t.len], 1..) |d, i| if (d.compare(.lt, t.deadlines[at])) {
            at = @intCast(i);
        };
        std.debug.assert(at < t.len);
        return at;
    }

    fn remove(t: *Timers, at: u32) void {
        std.debug.assert(at < t.len);
        std.debug.assert(t.len <= max);
        @memmove(t.ids[at .. t.len - 1], t.ids[at + 1 .. t.len]);
        @memmove(t.deadlines[at .. t.len - 1], t.deadlines[at + 1 .. t.len]);
        t.len -= 1;
    }

    fn fire(e: *engine.Engine, io: std.Io, id: u64) engine.Error!void {
        var digits: [20]u8 = undefined;
        const now: u64 = @intCast(std.Io.Timestamp.now(io, .awake).toMilliseconds());
        try e.complete(id, 0, std.fmt.bufPrint(&digits, "{d}", .{now}) catch unreachable);
    }
};

/// Sends the notice of each background task that ended, in the order they ended, and returns
/// how many the engine took. The Zig SDK's session calls it before each tool answer too.
pub fn pushNotices(e: *engine.Engine, ws: *Workspace) engine.Error!u32 {
    var pushed: u32 = 0;
    while (try ws.nextNotice()) |text| {
        defer ws.gpa.free(text);
        var command: std.Io.Writer.Allocating = .init(ws.gpa);
        defer command.deinit();
        std.json.Stringify.value(
            .{ .type = "notice", .text = text },
            .{},
            &command.writer,
        ) catch return error.OutOfMemory;
        e.command(command.written()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The notice queue is full or the harness has no notice shape, so the notice is lost.
            else => continue,
        };
        pushed += 1;
    }
    return pushed;
}

const testing = std.testing;
const options = @import("options");

/// A running `zeptos-mock replay`, as the SDK's tests start it. `stop` fails the test when it
/// refused a request.
const Mock = struct {
    child: std.process.Child,
    url_buffer: [64]u8 = undefined,
    url_len: u32 = 0,

    fn start(fixture: []const u8, record: []const u8) !Mock {
        const io = testing.io;
        const path = try std.fs.path.join(testing.allocator, &.{ options.fixtures, fixture });
        defer testing.allocator.free(path);
        var mock: Mock = .{
            .child = try std.process.spawn(
                io,
                .{
                    .argv = &.{ options.zeptos_mock, "replay", path, "--record", record },
                    .stdin = .pipe,
                    .stdout = .pipe,
                    .stderr = .pipe,
                },
            ),
        };
        var buffer: [64]u8 = undefined;
        var reader = mock.child.stdout.?.reader(io, &buffer);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        const port = std.mem.trimEnd(u8, line["{\"port\":".len..], "}");
        // The URL fits `url_buffer`, 64 bytes, or `bufPrint` fails.
        mock.url_len = @intCast((try std.fmt.bufPrint(
            &mock.url_buffer,
            "http://127.0.0.1:{s}",
            .{port},
        )).len);
        return mock;
    }

    fn stop(self: *Mock) !void {
        const io = testing.io;
        self.child.stdin.?.close(io);
        self.child.stdin = null;
        var buffer: [4096]u8 = undefined;
        var reader = self.child.stderr.?.reader(io, &buffer);
        const log = try reader.interface.allocRemaining(testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(log);
        _ = try self.child.wait(io);
        if (std.mem.indexOf(u8, log, "zeptos-mock: request ") != null) {
            std.debug.print("{s}", .{log});
            return error.MockRefusedRequest;
        }
    }
};

/// One `zeptos exec` turn on the real engine, workspace, and drive loop against `zeptos-mock`, with
/// `parallel_tools` on. Task files go to the run's own temporary directory.
const Turn = struct {
    /// The allocator of everything the turn runs. It checks leaks as `testing.allocator` does,
    /// without its stack traces: in Debug on macOS, capturing one takes a cancelable lock in std
    /// and drops its error, so an allocation on the drive loop consumed a cancelation.
    safe: std.heap.SafeAllocator,
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    record: []const u8,
    tasks: []const u8,
    environ: std.process.Environ.Map,
    mock: Mock,
    net: Net,
    workspace: Workspace,
    journal: ?Journal = null,
    queue: Queue,
    engine: *engine.Engine,
    /// The `call_id` of each `tool.result` event, in the order the engine emitted them.
    results: std.ArrayList([]const u8) = .empty,

    fn init(turn: *Turn, fixture: []const u8, journaled: bool) !void {
        const io = testing.io;
        turn.safe = .init(std.heap.page_allocator, .{ .stack_trace_frames = 0 });
        turn.arena = .init(turn.safe.allocator());
        const arena = turn.arena.allocator();
        turn.tmp = testing.tmpDir(.{});
        try turn.tmp.dir.createDir(io, "work", .default_dir);
        try turn.tmp.dir.createDir(io, "record", .default_dir);
        const root = try turn.tmp.dir.realPathFileAlloc(io, ".", arena);
        const work = try std.fs.path.join(arena, &.{ root, "work" });
        turn.record = try std.fs.path.join(arena, &.{ root, "record" });
        turn.tasks = try std.fs.path.join(arena, &.{ root, "zeptos", "drive", "tasks" });
        turn.environ = .init(turn.safe.allocator());
        try turn.environ.put("TMPDIR", root);
        turn.mock = try .start(fixture, turn.record);
        turn.net = .init(
            turn.safe.allocator(),
            io,
            .{ .base_url = turn.mock.url_buffer[0..turn.mock.url_len], .api_key = "" },
        );
        turn.workspace = .init(turn.safe.allocator(), io, work);
        turn.workspace.environ = &turn.environ;
        turn.workspace.session = "drive";
        turn.workspace.background = true;
        turn.journal = null;
        if (journaled) {
            var entries: std.ArrayList([]u8) = .empty;
            defer entries.deinit(turn.safe.allocator());
            turn.journal = try .open(
                turn.safe.allocator(),
                io,
                turn.tmp.dir,
                "drive.journal",
                .create,
                &entries,
            );
        }
        turn.queue = .{ .gpa = turn.safe.allocator() };
        turn.results = .empty;
        turn.engine = try .open(
            turn.safe.allocator(),
            .{},
            .{ .ctx = turn, .op = onOp, .emit = onEmit },
        );
        const settings = try arena.print(
            "{{\"type\":\"settings\",\"model\":\"claude-opus-5-5\",\"session_id\":\"drive\",\"wo" ++
                "rkdir\":\"{s}\",\"date\":\"2026-11-18\",\"parallel_tools\":true,\"journal\":{}}}",
            .{ work, journaled },
        );
        try turn.engine.command(settings);
        try turn.engine.command("{\"type\":\"send\",\"request_id\":\"exec\",\"text\":\"go\"}");
    }

    fn deinit(turn: *Turn) void {
        turn.engine.close();
        turn.queue.deinit();
        if (turn.journal) |*j| j.deinit();
        turn.workspace.deinit();
        turn.net.deinit();
        turn.mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        turn.environ.deinit();
        turn.results.deinit(turn.safe.allocator());
        turn.tmp.cleanup();
        turn.arena.deinit();
        if (turn.safe.deinit() != 0) @panic("the turn leaked memory");
    }

    /// Drains the turn and returns how long it took, in milliseconds.
    fn drain(turn: *Turn) !i64 {
        const io = testing.io;
        const started: std.Io.Timestamp = .now(io, .awake);
        try turn.queue.drain(
            turn.engine,
            &turn.net,
            &turn.workspace,
            if (turn.journal) |*j| j else null,
        );
        return started.untilNow(io, .awake).toMilliseconds();
    }

    /// The last user message of the `index`th request the mock recorded.
    fn lastMessage(turn: *Turn, index: u32) !std.json.Value {
        const arena = turn.arena.allocator();
        const path = try arena.print("{s}/req-{d}.json", .{ turn.record, index });
        const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1 << 22));
        const entry = try std.json.parseFromSliceLeaky(
            struct { body: []const u8 },
            arena,
            text,
            .{ .ignore_unknown_fields = true },
        );
        const body = try std.json.parseFromSliceLeaky(std.json.Value, arena, entry.body, .{});
        const messages = body.object.get("messages").?.array.items;
        return messages[messages.len - 1];
    }

    /// How many task files the workspace holds.
    fn taskFiles(turn: *Turn) !u32 {
        var dir = std.Io.Dir.cwd().openDir(
            testing.io,
            turn.tasks,
            .{ .iterate = true },
        ) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        defer dir.close(testing.io);
        var count: u32 = 0;
        var it = dir.iterate();
        while (try it.next(testing.io)) |_| count += 1;
        return count;
    }

    fn onOp(ctx: ?*anyopaque, header: *const engine.OpHeader, payload: []const u8) void {
        const turn: *Turn = @ptrCast(@alignCast(ctx.?));
        turn.queue.push(header, payload) catch @panic("out of memory");
    }

    fn onEmit(ctx: ?*anyopaque, event: []const u8) void {
        const turn: *Turn = @ptrCast(@alignCast(ctx.?));
        const arena = turn.arena.allocator();
        const Event = struct { type: []const u8, payload: struct { call_id: ?[]const u8 = null } =
            .{} };
        const parsed = std.json.parseFromSliceLeaky(
            Event,
            arena,
            event,
            .{ .ignore_unknown_fields = true },
        ) catch @panic("invalid event");
        if (!std.mem.eql(u8, parsed.type, "tool.result")) return;
        // The event's bytes live only during the call.
        const id = arena.dupe(u8, parsed.payload.call_id.?) catch @panic("out of memory");
        turn.results.append(turn.safe.allocator(), id) catch @panic("out of memory");
    }
};

/// The text of each tool result in `message`, in the order the message holds them.
fn resultTexts(arena: std.mem.Allocator, message: std.json.Value) ![]const []const u8 {
    const content = message.object.get("content").?.array.items;
    const texts = try arena.alloc([]const u8, content.len);
    for (content, texts) |block, *text| {
        try testing.expectEqualStrings("tool_result", block.object.get("type").?.string);
        text.* = try arena.print(
            "{s}={s}",
            .{ block.object.get("tool_use_id").?.string, block.object.get("content").?.string },
        );
    }
    return texts;
}

test "the Bash calls of one batch run together" {
    var turn: Turn = undefined;
    try turn.init("zeptos/bash-meet.json", false);
    defer turn.deinit();

    // Each command creates its file and waits up to 10 s for the other's, printing its name only
    // when it saw it, so the results show the two ran together without a bound on time.
    _ = try turn.drain();
    const results = try resultTexts(turn.arena.allocator(), try turn.lastMessage(1));
    try testing.expectEqualDeep(&[_][]const u8{ "toolu_01One=one", "toolu_02Two=two" }, results);
    try testing.expectEqual(0, try turn.taskFiles());
}

test "calls are answered as they end, and their results go back in call order" {
    var turn: Turn = undefined;
    try turn.init("zeptos/bash-parallel-order.json", false);
    defer turn.deinit();

    // `echo fast` ends while `sleep 1; echo slow` runs, so its answer comes first.
    _ = try turn.drain();
    try testing.expectEqualDeep(
        &[_][]const u8{ "toolu_02Fast", "toolu_01Slow" },
        turn.results.items,
    );
    const results = try resultTexts(turn.arena.allocator(), try turn.lastMessage(1));
    try testing.expectEqualDeep(
        &[_][]const u8{ "toolu_01Slow=slow", "toolu_02Fast=fast" },
        results,
    );
}

test "the shell's directory after a batch is the one its last call to end left" {
    var turn: Turn = undefined;
    try turn.init("zeptos/bash-parallel-cwd.json", false);
    defer turn.deinit();
    try turn.tmp.dir.createDir(testing.io, "work/a", .default_dir);
    try turn.tmp.dir.createDir(testing.io, "work/b", .default_dir);

    // `sleep 0.3; cd b` comes first in call order and ends after `cd a`, so the `pwd` of the next
    // reply runs in b. Call order, or the first call to end, would leave a.
    _ = try turn.drain();
    const arena = turn.arena.allocator();
    try testing.expectEqualDeep(
        &[_][]const u8{ "toolu_02Two", "toolu_01One", "toolu_03Pwd" },
        turn.results.items,
    );
    const results = try resultTexts(arena, try turn.lastMessage(2));
    try testing.expectEqualDeep(
        &[_][]const u8{try arena.print("toolu_03Pwd={s}/b", .{turn.workspace.root})},
        results,
    );
}

test "a cancelation during a batch stops every call it runs" {
    const io = testing.io;
    var turn: Turn = undefined;
    try turn.init("zeptos/bash-parallel-stop.json", false);
    defer turn.deinit();

    var future = try io.concurrent(Turn.drain, .{&turn});
    // Each running command has its task file. Wait up to 10 s for both.
    var waited: u32 = 0;
    while (try turn.taskFiles() < 2) : (waited += 1) {
        if (waited == 1000) return error.CommandsNeverStarted;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    const cancelled_at: std.Io.Timestamp = .now(io, .awake);
    _ = future.cancel(io) catch {};
    // Two `sleep 30` commands are killed, waited for, and their files deleted, with no answer.
    // 10 s is far below the 30 s a wait for the commands takes, and above a loaded runner's
    // kill and reap.
    try testing.expect(cancelled_at.untilNow(io, .awake).toMilliseconds() < 10_000);
    try testing.expectEqual(0, try turn.taskFiles());
    try testing.expectEqual(0, turn.results.items.len);
    try testing.expectEqual(0, turn.queue.calls.len);
}

test "a journaled turn runs the calls of a batch together" {
    var turn: Turn = undefined;
    try turn.init("zeptos/bash-meet.json", true);
    defer turn.deinit();

    // The engine emits both intents at once, which go to the file in one write and one sync,
    // and each call once its intent is stored. Each command prints its name only when it saw
    // the other's file, so both names show the calls overlapped.
    _ = try turn.drain();
    const results = try resultTexts(turn.arena.allocator(), try turn.lastMessage(1));
    try testing.expectEqualDeep(&[_][]const u8{ "toolu_01One=one", "toolu_02Two=two" }, results);
}
