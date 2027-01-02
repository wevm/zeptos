//! The native host's agent tree: the agent tools served over `core.tree`, with each child
//! a session of its own. A child has its own engine, network client, and workspace over the same
//! working directory, kept on the heap from its first drive until it stops. A drive is a task
//! that runs a child's mail through the drive loop until the child has none, then takes the next
//! child from the ready queue. At most `max_drives` drives run, not counting those blocked in
//! `interrupt_agent`, so an idle child holds no thread and a tree of 10,000
//! agents runs on about 64 (`bench --tree-agents`). Every child journals, to its file in a
//! saved tree and in memory otherwise, and keeps its records, so past `max_engines` open engines
//! a child that goes idle closes its engine and resumes it from them on its next mail. One mutex
//! guards the table, the per-node
//! records, the mailboxes, and the queue, and one condition is broadcast on every change, so
//! waits and closes wake on it.
//!
//! A saved session keeps the tree beside its journal: `<root>.tree` holds a row per
//! change of a node, written before the change reaches another node, and each child journals to
//! `<session>.journal` like the root. A host with a store of its own gives `Config.store` and a
//! `log` in it, and the tree keeps the same rows there. `restore` takes the latest row of each
//! node to restore ids, results, and usage. It routes a completion again only when the
//! recipient's journal lacks its request key (E3). The
//! engine also refuses a request id its journal holds, so a prompt is never read twice. A host's
//! orderly exit stops the children without writing a close, so a resumed tree finds them open.
//!
//! The tree's semantics, each node's record, and every model-facing text live in `src/tree`,
//! which every host shares. This file owns the threads, the sessions, and the waits: a tool that
//! blocks there blocks here on the tree's condition, and the table reaches the sessions through
//! its `Hooks`. Design choices in this host:
//! - A restored child goes on with a turn a crash cut off from its own journal, by the engine's
//!   durable step rule, as the root does. A message the target had not read when the process
//!   died is lost.
//! - A cancel, an interrupt, or a close stops a child at its next operation, or at once while it
//!   waits on Bash or `interrupt_agent`. A wait for the model, a retry's delay, a call on a hand,
//!   or a background task ends within 100 ms (`src/host/drive.zig`).
//! - With more than `max_drives` children running, the rest wait for a drive in arrival order.
const std = @import("std");
const core = @import("core");
const engine = @import("engine");
const semantics = @import("tree");
const drive = @import("drive.zig");
const Net = @import("net.zig").Net;
const Workspace = @import("workspace.zig").Workspace;
const Journal = @import("journal.zig").Journal;
const Cells = @import("cell.zig").Cells;

const Io = std.Io;
const tree = core.tree;
const Id = tree.Id;
const Table = semantics.Table;

/// What an agent takes from the provider it runs on.
pub const Profile = struct {
    provider: @import("net.zig").Provider,
    /// The subscription login the provider runs on, which each agent reads for itself, so every
    /// agent's 401 goes through the shared refresh.
    login: ?@import("login.zig").Source = null,
    /// Holds the requests of every session on the provider after a throttled answer, borrowed.
    limiter: *@import("net.zig").Limiter,
    /// The harness that writes the agent's requests and whose catalog its workspace serves.
    harness: semantics.Harness,
    /// The root's `settings` command without its closing brace, its session id, or its journal
    /// flag. A child's settings are these with its own session id.
    settings: []const u8,
    /// The window of an agent's own model, which `settings` leaves out. Null when the root's
    /// settings name one for every model, or the provider lists none.
    models: ?Models = null,
};

/// The other providers that agents may run on. Called from drive threads without the tree's lock.
pub const Profiles = struct {
    ctx: *anyopaque,
    /// Makes the profile of an agent on another provider than the root's, which outlives the tree.
    of: *const fn (
        *anyopaque,
        provider: []const u8,
        harness: semantics.Harness,
    ) error{OutOfMemory}!*const Profile,
    /// Places the child of a `spawn_agent` call of an agent on provider `own`, empty for the
    /// root's, and readies the profile that `of` then returns.
    place: *const fn (
        *anyopaque,
        own: []const u8,
        named: Table.Named,
    ) error{OutOfMemory}!Table.Place,
};

/// What every child shares with the root.
pub const Config = struct {
    /// The SDK owner of each child. File-backed CLI sessions have no SDK event store.
    root_id: []const u8 = "",
    /// How many holders of the session's lease stopped in a row, for a child's open turn.
    crashes: u32 = 0,
    /// The root's provider, which a child runs on unless its creation names another.
    profile: Profile,
    /// The other providers. Null for a host that has only the root's.
    profiles: ?Profiles = null,
    deadlines: @import("net.zig").Deadlines = .{},
    workdir: []const u8,
    environ: ?*const std.process.Environ.Map = null,
    counted_task_ids: bool = false,
    max_depth: u8,
    /// Who may manage whom by kinship (`specs/010-tree/README.md`, amended E4). The default is
    /// strict ancestors only.
    policy: tree.Policy = .{},
    /// `send_agent_message` takes `"parent"` and `list_agents` a `relation` filter
    /// (`src/tree/tree.zig`, D-7).
    relative_addressing: bool = false,
    /// The labels that `spawn_agent` takes. They outlive the tree.
    labels: []const []const u8 = &.{},
    /// The most nodes the table holds, the root included.
    max_nodes: u32 = 256,
    /// The most children whose sessions drive at once, not counting those blocked on another
    /// node. Each drive is a thread, and the rest wait in a queue.
    max_drives: u32 = 64,
    /// The most children whose engines stay open while they wait for mail. A child that goes
    /// idle past it closes its engine and reopens it from its records on its next mail.
    max_engines: u32 = 64,
    /// Where a saved tree keeps each child's journal, `<session>.journal`, beside the root's.
    /// Null for an ephemeral run, whose children journal nothing.
    sessions: ?std.Io.Dir = null,
    /// Where a tree keeps each child's journal when its host keeps sessions in a store, the
    /// scope `journal/<session>`, as the TypeScript package keeps them. Used when `sessions`
    /// is null.
    store: ?@import("journal.zig").Store = null,
    /// The tree's log, `<root>.tree`: one row per change of a node, the latest row of each node
    /// its state (module doc). Appended under the tree's mutex.
    log: ?*Journal = null,
    /// Where each child runs its Code Mode cells: the root's runtime, in which each child with
    /// an open engine opens cells of its own at its first cell and drops them when its engine
    /// closes. Null when the settings ask for no Code Mode.
    cells: ?CellLimits = null,
    /// Asks about the children's gated calls. Null denies them.
    permit: ?drive.Permit = null,
    /// Asks the host's listeners about the children's tool calls.
    hooks: ?drive.Hooks = null,
    /// Receives every event of every child's engine, from the child's drive thread and without
    /// the tree's lock, so it must be safe to call from several threads at once. The root's
    /// events go to its own sink.
    events: ?Events = null,
    /// The hand every child runs its file and Bash calls on, in place of its workspace, with the
    /// root's call context. A child's calls name its own session and model, and the root's turn
    /// when the child opened, as the TypeScript package's children name theirs. Children do not
    /// end turns on the hand, and the root's `CancelTurn` names only the root.
    hand: ?ChildHand = null,
    /// A named hand belongs to the spawning turn, even when its child outlives that turn.
    named: ?NamedHands = null,
    /// The hands that the children's `run_on_hand` calls reach. The settings then offer the tool.
    offload: ?drive.Remote.Named = null,
    /// The host tools that the children's loops run. The settings then offer them.
    host_tools: ?drive.HostTools = null,
};

/// What a host knows of a model: its context window in tokens, or 0, and its price
/// (`core/price.zig`), or empty.
pub const Known = struct { window: u32 = 0, price: []const u8 = "" };

/// What the host knows of each model on the tree's provider. Called from any drive thread, so what
/// `ctx` points at does not change.
pub const Models = struct {
    ctx: *const anyopaque,
    of: *const fn (*const anyopaque, model: []const u8) Known,
};

pub const NamedHands = struct {
    ctx: *anyopaque,
    resolve: *const fn (*anyopaque, []const u8) error{OutOfMemory}!?*@import("hand.zig").Hand,
    context: *const drive.HandContext,
};

pub const ChildHand = struct {
    hand: *@import("hand.zig").Hand,
    /// The root's context, which outlives the tree. Its turn moves on the root's thread.
    context: *const drive.HandContext,
    /// Set when each child runs its calls on a hand of its own instead of `hand`.
    own: ?OwnHand = null,
};

/// Makes the hand of a child. `agent` is the session of the child, or of its ancestor below the
/// root. Called from drive threads. The child closes the hand.
pub const OwnHand = struct {
    ctx: *anyopaque,
    attach: *const fn (
        *anyopaque,
        agent: *const [32]u8,
    ) error{OutOfMemory}!?*@import("hand.zig").Hand,
};

/// The runtime that runs each child's cells, the root's, and each cell's limits.
pub const CellLimits = struct {
    runtime: Cells.Runtime,
    limits: Cells.Limits = .{},
};

/// A host's view of the children's events: node `node`'s engine emitted `event`, which lives
/// until the call returns. A host with a store appends it to the log of `session`, which holds
/// `rows` rows, and returns false when the store refuses it.
pub const Events = struct {
    ctx: ?*anyopaque = null,
    claim: ?*const fn (?*anyopaque, *const [32]u8) bool = null,
    call: *const fn (
        ctx: ?*anyopaque,
        node: Id,
        session: *const [32]u8,
        rows: *u32,
        event: []const u8,
    ) bool,
};

/// This host's state for a node beside its record in the table.
const Slot = struct {
    stopped: bool = false,
    owned: bool = false,
    history_rows: u32 = 0,
    /// The last run in the child's log, when an earlier process logged no end of it.
    unended: ?Unended = null,
    /// The running child's workspace, kicked to stop a Bash wait.
    workspace: ?*Workspace = null,
    /// The node's drive loop runs, from taking its mail until its engine is idle.
    busy: bool = false,
    /// A drive task holds the node, from taking it until its mail runs out or it stops.
    driving: bool = false,
    /// The node waits in the ready queue for a drive.
    queued: bool = false,
    /// The node's session, from its first drive until it stops.
    live: ?*Live = null,
    /// The node comes from the log of an earlier process, so its session resumes from its
    /// journal.
    restored: bool = false,
    cold: bool = false,
};

/// A run that a child's log starts and does not end.
pub const Unended = struct {
    request_id: []const u8,
    model: []const u8,

    /// Reads one row of the log. `gpa` owns the run's texts.
    pub fn read(run: *?Unended, gpa: std.mem.Allocator, row: []const u8) error{OutOfMemory}!void {
        const kind = eventTypeStart(row);
        if (!std.mem.startsWith(u8, kind, "run.")) return;
        if (std.mem.startsWith(u8, kind, "run.steered\"")) return;
        deinit(run, gpa);
        if (!std.mem.startsWith(u8, kind, "run.started\"")) return;
        const Started = struct { request_id: []const u8, payload: struct { model: []const u8 } };
        const lax: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const parsed = std.json.parseFromSlice(Started, gpa, row, lax) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory;
        defer parsed.deinit();
        const id = try gpa.dupe(u8, parsed.value.request_id);
        errdefer gpa.free(id);
        run.* = .{ .request_id = id, .model = try gpa.dupe(u8, parsed.value.payload.model) };
    }

    pub fn deinit(run: *?Unended, gpa: std.mem.Allocator) void {
        const old = run.* orelse return;
        gpa.free(old.request_id);
        gpa.free(old.model);
        run.* = null;
    }

    /// Asks `e`, which resumed, for the end that its journal may hold. A run that goes on, or
    /// that the journal never held, has none, and the engine refuses.
    fn report(run: Unended, e: *engine.Engine) void {
        const command = std.json.Stringify.valueAlloc(e.gpa, .{
            .type = "report",
            .request_id = run.request_id,
            .model = run.model,
        }, .{}) catch return;
        defer e.gpa.free(command);
        e.command(command) catch return;
    }
};

/// A child's session: its engine and the host parts its operations use. It lives on the heap
/// between drives, so a child waiting for mail holds no thread. Its journal keeps every record
/// in `entries` too, so an idle child's engine can close and resume from them (`park`).
const Live = struct {
    host: ChildHost,
    net: Net,
    ws: Workspace,
    entries: std.ArrayList([]u8) = .empty,
    /// The file journal of a saved tree, or one kept only in `entries`.
    journal: Journal,
    /// Null while the child is parked.
    engine: ?*engine.Engine = null,
    /// The child's cells, with Code Mode. They live as long as its engine.
    cells: ?Cells = null,
    /// The hand that only this child uses.
    hand: ?*@import("hand.zig").Hand = null,

    /// Drops the child's cells, which its closed engine no longer names, and leaves them ready
    /// to open again at the next cell.
    fn endCells(live: *Live) void {
        const c = &(live.cells orelse return);
        live.dropCells();
        const fresh: Cells = .{ .gpa = c.gpa, .io = c.io, .runtime = c.runtime, .limits = c.limits };
        c.deinit();
        live.cells = fresh;
    }

    /// Ends the child's cells in the sandbox of its hand.
    fn dropCells(live: *Live) void {
        const c = live.cells orelse return;
        const h = live.host.queue.hand orelse return;
        if (c.limits.on_hand) h.tell(.{ .cell_drop = .{
            .session_id = live.host.queue.hand_context.session_id,
            .run = h.cell_run,
            .op = null,
        } });
    }

    /// Closes what is open and frees the session.
    fn free(live: *Live, gpa: std.mem.Allocator) void {
        if (live.engine) |e| e.close();
        if (live.cells) |*c| c.deinit();
        live.journal.deinit();
        for (live.entries.items) |entry| gpa.free(entry);
        live.entries.deinit(gpa);
        live.ws.deinit();
        live.net.deinit();
        live.host.queue.deinit();
        std.debug.assert(live.hand == null);
        gpa.destroy(live);
    }
};

pub const Tree = struct {
    gpa: std.mem.Allocator,
    io: Io,
    config: Config,
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    table: Table,
    slots: []Slot,
    group: Io.Group = .init,
    /// Drive tasks running and not blocked on the tree (`yieldDrive`).
    drives: u32 = 0,
    /// Children whose engines are open, parked ones not counted.
    engines: u32 = 0,
    /// Children with mail and no drive, in arrival order from `ready_head`.
    ready: std.ArrayList(Id) = .empty,
    ready_head: u32 = 0,
    /// `notify` was called since `awaitRoot` last returned.
    notified: bool = false,
    history_failed: std.atomic.Value(bool) = .init(false),
    restoring: bool = false,
    creating: bool = false,
    saved: bool = false,

    pub fn historyFailed(t: *Tree) bool {
        return t.history_failed.load(.acquire);
    }

    /// A tree whose root runs on the caller's engine. `config` must outlive it.
    pub fn create(gpa: std.mem.Allocator, io: Io, config: Config) error{OutOfMemory}!*Tree {
        const t = try gpa.create(Tree);
        errdefer gpa.destroy(t);
        const slots = try gpa.alloc(Slot, config.max_nodes);
        errdefer gpa.free(slots);
        for (slots) |*s| s.* = .{};
        t.* = .{ .gpa = gpa, .io = io, .config = config, .slots = slots, .table = undefined };
        t.table = try .init(gpa, .{
            .max_depth = config.max_depth,
            .policy = config.policy,
            .max_nodes = config.max_nodes,
            .relative_addressing = config.relative_addressing,
            .labels = config.labels,
            .harness = config.profile.harness,
        }, .{
            .ctx = t,
            .reserve = hookReserve,
            .post = hookPost,
            .kick = hookKick,
            .stop = hookStop,
            .save = hookSave,
        });
        std.debug.assert(t.slots.len == config.max_nodes);
        std.debug.assert(t.drives == 0);
        return t;
    }

    /// Closes every open child, waits for their sessions to stop, and frees the tree.
    pub fn destroy(t: *Tree) void {
        t.mutex.lockUncancelable(t.io);
        // The host's exit stops the children without closing them in the log, so a resumed
        // tree finds them as they were.
        t.config.log = null;
        for (1..t.table.state.count) |i| {
            const n = t.table.nodes[i];
            if (n.parent == 0 and n.status != .closing and
                n.status != .closed) _ = t.table.closeSubtree(
                tree.host,
                @intCast(i),
                null,
            ) catch {};
        }
        t.mutex.unlock(t.io);
        t.group.await(t.io) catch {};
        t.table.deinit();
        t.ready.deinit(t.gpa);
        for (t.slots) |*slot| Unended.deinit(&slot.unended, t.gpa);
        t.gpa.free(t.slots);
        t.gpa.destroy(t);
    }

    fn of(ctx: ?*anyopaque) *Tree {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn hookReserve(ctx: ?*anyopaque, size: u32) error{OutOfMemory}!void {
        const t = of(ctx);
        const before = t.slots.len;
        std.debug.assert(size > before);
        std.debug.assert(t.table.state.count <= before);
        t.slots = try t.gpa.realloc(t.slots, size);
        @memset(t.slots[before..], .{});
    }

    /// Mail for the root wakes `awaitRoot`, and mail for a child gives it a drive. A node that
    /// waits on Bash is kicked out of the wait, so its loop serves the mail and a completion
    /// steers in before the call's answer starts the next model call.
    fn hookPost(ctx: ?*anyopaque, id: Id) bool {
        const t = of(ctx);
        std.debug.assert(id < t.slots.len);
        defer t.broadcast();
        // Resume schedules every open child once its owner has indexed the committed logs.
        if (t.restoring) return true;
        if (id != 0 and !t.claim(id)) {
            t.history_failed.store(true, .release);
            return false;
        }
        if (t.creating) return true;
        if (t.slots[id].workspace) |ws| ws.kick();
        return id == 0 or t.schedule(id);
    }

    // Claim before the tree exposes a new id, even when all drives are busy.
    fn claim(t: *Tree, id: Id) bool {
        const events = t.config.events orelse return true;
        const reserve = events.claim orelse return true;
        if (t.slots[id].owned) return true;
        if (!reserve(events.ctx, &t.table.agents[id].session)) return false;
        t.slots[id].owned = true;
        return true;
    }

    fn hookKick(ctx: ?*anyopaque, id: Id) void {
        const t = of(ctx);
        std.debug.assert(id < t.slots.len);
        if (t.slots[id].workspace) |ws| ws.kick();
        t.broadcast();
    }

    /// A node no drive holds stops here. A driving one stops at its next operation, and the
    /// closer waits for it on the tree's condition.
    fn hookStop(ctx: ?*anyopaque, id: Id) void {
        const t = of(ctx);
        std.debug.assert(id < t.slots.len);
        const slot = &t.slots[id];
        if (!slot.driving and !slot.stopped) t.stopLocked(id);
        if (slot.workspace) |ws| ws.kick();
        t.broadcast();
        while (!t.slots[id].stopped) t.changed.waitUncancelable(t.io, &t.mutex);
        t.broadcast();
    }

    fn hookSave(ctx: ?*anyopaque, row: []const u8) void {
        const t = of(ctx);
        const log = t.config.log orelse return;
        if (t.creating and !t.claim(t.table.state.count - 1)) {
            t.history_failed.store(true, .release);
            return;
        }
        log.append(&.{row}) catch {
            if (t.creating or std.mem.indexOf(u8, row, "\"create_id\":") != null)
                t.history_failed.store(true, .release);
            return;
        };
        if (t.creating) t.saved = true;
    }

    /// Names the workspace the root's tool calls run on, which mail for the root kicks out of a
    /// Bash wait (`hookPost`). It must outlive the tree.
    pub fn watchRoot(t: *Tree, ws: *Workspace) void {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        t.slots[0].workspace = ws;
    }

    /// The root's handle for its drive loop.
    pub fn root(t: *Tree) Handle {
        return .{ .tree = t, .id = 0 };
    }

    /// Blocks until the root has mail, and says so, or until no child runs or holds mail that
    /// starts a turn, and says not.
    pub fn awaitRoot(t: *Tree) bool {
        return t.awaitRootUntil(null) == .woke;
    }

    /// What `awaitRootUntil` saw: mail or a notice for the root, no agent left that may send
    /// one, or the deadline.
    pub const Await = enum { woke, idle, timeout };

    /// `awaitRoot`, which waits at most until `deadline`, so a session with an inbox serves it
    /// and renews its lease while an agent runs, as it does during a tool call.
    pub fn awaitRootUntil(t: *Tree, deadline: ?Io.Clock.Timestamp) Await {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        while (true) {
            if (t.table.agents[0].mail.items.len > 0) return .woke;
            if (t.notified) {
                t.notified = false;
                return .woke;
            }
            const count = t.table.state.count;
            // The root is node 0, so the table holds at least it.
            std.debug.assert(count >= 1);
            var live = false;
            for (t.table.nodes[1..count], t.table.agents[1..count], t.slots[1..count]) |n, a, slot| {
                const open = n.status != .closing and n.status != .closed;
                live = live or n.status == .pending or n.status == .running or (open and
                    (slot.busy or a.mail.items.len > 0));
            }
            if (!live) return .idle;
            const until = deadline orelse {
                t.changed.waitUncancelable(t.io, &t.mutex);
                continue;
            };
            // Uncancelable, as the wait without a deadline: the root's loop decides when it ends.
            const protection = t.io.swapCancelProtection(.blocked);
            defer _ = t.io.swapCancelProtection(protection);
            t.changed.waitTimeout(t.io, &t.mutex, .{ .deadline = until }) catch |err| switch (err) {
                error.Timeout => return .timeout,
                error.Canceled => unreachable,
            };
        }
    }

    /// Rebuilds the table from the log's rows before any child runs, then routes each completion
    /// a recipient's journal does not hold (E3). `root_entries` is the root's journal. Each open
    /// child resumes from its own journal once `resumeChildren` starts it.
    pub fn restore(
        t: *Tree,
        rows: []const []const u8,
        root_entries: []const []const u8,
    ) error{ OutOfMemory, Corrupt }!void {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        const Journals = struct {
            tree: *Tree,
            root: []const []const u8,
            fn load(j: @This(), id: Id, entries: *std.ArrayList([]u8)) void {
                if (id == 0) {
                    for (j.root) |e| {
                        const copy = j.tree.gpa.dupe(u8, e) catch return;
                        entries.append(j.tree.gpa, copy) catch return j.tree.gpa.free(copy);
                    }
                    return;
                }
                j.tree.loadJournal(id, entries);
            }
        };
        t.restoring = true;
        defer t.restoring = false;
        try t.table.restore(rows, Journals{ .tree = t, .root = root_entries }, Journals.load);
        std.debug.assert(t.table.state.count >= 1);
        std.debug.assert(t.table.state.count <= t.slots.len);
        for (t.table.nodes[1..t.table.state.count], t.slots[1..t.table.state.count], 1..) |n, *slot, i| {
            if ((t.table.agents[i].hand.len != 0) != (t.config.named != null)) return error.Corrupt;
            slot.cold = n.parked and t.config.store != null;
            if (!slot.cold and !t.claim(@intCast(i))) return error.Corrupt;
            slot.restored = true;
            if (n.status == .closed) slot.stopped = true;
        }
    }

    /// Only the owner calls this between restore and resumeChildren.
    pub fn idle(t: *Tree, id: Id) bool {
        std.debug.assert(t.slots[id].restored);
        std.debug.assert(!t.slots[id].driving);
        return t.slots[id].cold;
    }

    /// The SDK replays the log before resumeChildren. A checkpoint can shorten only the journal.
    /// The tree takes `unended`, whose texts its allocator owns, and `resumeChildren` ends it.
    /// Returns whether it does, which a closed child never does.
    pub fn restoreCursor(t: *Tree, id: Id, rows: u32, unended: ?Unended) bool {
        std.debug.assert(t.slots[id].restored);
        std.debug.assert(!t.slots[id].driving);
        std.debug.assert(t.slots[id].unended == null);
        t.slots[id].history_rows = rows;
        t.slots[id].unended = unended;
        // The root waits for the turn or its end, also when the turn is a conversation's.
        t.slots[id].busy = unended != null and !t.slots[id].stopped;
        return t.slots[id].busy;
    }

    /// Appends child `id`'s journal entries to `entries`, or none when it has no journal yet.
    fn loadJournal(t: *Tree, id: Id, entries: *std.ArrayList([]u8)) void {
        // The root's journal is the host's, which `restore` passes in.
        std.debug.assert(id != 0);
        if (t.config.sessions == null) if (t.config.store) |store| {
            var scope: [64]u8 = undefined;
            _ = store.load(
                store.ctx,
                std.fmt.bufPrint(
                    &scope,
                    "journal/{s}",
                    .{&t.table.agents[id].session},
                ) catch unreachable,
                t.gpa,
                entries,
            );
            return;
        };
        const dir = t.config.sessions orelse return;
        var name: [48]u8 = undefined;
        const file = std.fmt.bufPrint(
            &name,
            "{s}.journal",
            .{&t.table.agents[id].session},
        ) catch unreachable;
        var j = Journal.open(t.gpa, t.io, dir, file, .open, entries) catch return;
        j.deinit();
    }

    /// Gives every open child `restore` rebuilt a drive, which reopens its session.
    pub fn resumeChildren(t: *Tree) void {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        for (1..t.table.state.count) |i| {
            const id: Id = @intCast(i);
            if (t.table.nodes[id].status == .closed or t.slots[id].cold) continue;
            if (!t.schedule(id)) {
                t.slots[id].stopped = true;
                t.table.nodes[id].status = .closed;
            }
        }
    }

    /// Gives child `id` a drive for its mail, with the mutex held: a task of its own while
    /// fewer than `max_drives` run, else a place in the ready queue, which a drive takes from
    /// when its node goes idle. False when no drive runs and none can start, so nothing would
    /// ever take the node's mail.
    fn schedule(t: *Tree, id: Id) bool {
        // The root runs on the host's own drive loop, never on a drive of the tree.
        std.debug.assert(id != 0);
        const slot = &t.slots[id];
        if (slot.driving or slot.queued or slot.stopped) return true;
        if (t.drives < t.config.max_drives and t.startDrive(id)) return true;
        if (t.drives == 0) return false;
        t.ready.append(t.gpa, id) catch return false;
        slot.queued = true;
        std.debug.assert(t.ready_head < t.ready.items.len);
        return true;
    }

    fn startDrive(t: *Tree, id: Id) bool {
        std.debug.assert(id != 0);
        std.debug.assert(!t.slots[id].driving);
        t.slots[id].driving = true;
        t.drives += 1;
        t.group.concurrent(t.io, Tree.drive, .{ t, id }) catch {
            t.slots[id].driving = false;
            t.drives -= 1;
            return false;
        };
        return true;
    }

    /// The next queued node a drive takes, marked driving, or null. The mutex is held.
    fn takeReady(t: *Tree) ?Id {
        std.debug.assert(t.ready_head <= t.ready.items.len);
        while (t.ready_head < t.ready.items.len) {
            const id = t.ready.items[t.ready_head];
            std.debug.assert(id != 0);
            t.ready_head += 1;
            const slot = &t.slots[id];
            slot.queued = false;
            if (slot.stopped) continue;
            slot.driving = true;
            return id;
        }
        t.ready.clearRetainingCapacity();
        t.ready_head = 0;
        return null;
    }

    /// A child's drive is about to block on another node, as `interrupt_agent` does, so its
    /// slot goes to a queued node, which may be the one it waits on. The mutex is
    /// held. `rejoin` takes the slot back without waiting for one, so `max_drives` bounds the
    /// drives that are not blocked on the tree.
    fn yieldDrive(t: *Tree, id: Id) void {
        if (id == 0) return;
        std.debug.assert(t.drives > 0);
        t.drives -= 1;
        while (t.drives < t.config.max_drives) {
            const next = t.takeReady() orelse break;
            t.slots[next].driving = false;
            if (!t.startDrive(next)) {
                t.ready.append(t.gpa, next) catch {};
                t.slots[next].queued = true;
                break;
            }
        }
    }

    fn rejoin(t: *Tree, id: Id) void {
        if (id != 0) t.drives += 1;
    }

    /// A node as the host lists it, the root included.
    pub const Info = struct {
        id: Id,
        node: tree.Node,
        session: []const u8,
        mode: @FieldType(ChildOptions, "mode"),
        /// The initial prompt lives in the snapshot arena.
        prompt: []const u8,
        /// Empty for the root, whose session holds its model.
        model: []const u8,
        /// The provider's id, empty for the root's.
        provider: []const u8,
        harness: semantics.Harness,
        /// Empty without one.
        label: []const u8,
    };

    /// Every node in id order, the root first, copied into `arena`.
    pub fn snapshot(t: *Tree, arena: std.mem.Allocator) error{OutOfMemory}![]Info {
        return t.page(arena, 0, std.math.maxInt(Id), std.math.maxInt(u8));
    }

    /// Copy at most `limit` matching records starting at `first` into the caller's arena.
    pub fn page(t: *Tree, arena: std.mem.Allocator, first: Id, limit: u32, depth: u8) error{OutOfMemory}![]Info {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        const count = t.table.state.count;
        const infos = try arena.alloc(Info, @min(count -| first, limit));
        var used: u32 = 0;
        var i = first;
        while (i < count and used < infos.len) : (i += 1) {
            const n = t.table.nodes[i];
            if (n.depth > depth) continue;
            const a = &t.table.agents[i];
            infos[used] = .{
                .id = i,
                .node = n,
                .session = try arena.dupe(u8, if (i == 0) t.config.root_id else &a.session),
                .mode = if (i == 0 or a.foreground) .foreground else .background,
                .prompt = try arena.dupe(u8, a.task),
                .model = try arena.dupe(u8, a.model),
                .provider = try arena.dupe(u8, a.provider),
                .harness = t.table.harnessOf(i),
                .label = try arena.dupe(u8, a.label),
            };
            used += 1;
        }
        std.debug.assert(used <= limit);
        std.debug.assert(used <= count);
        return infos[0..used];
    }

    /// Closes node `id` and its subtree for the host, leaves first (E5), and waits until each
    /// stopped. Returns why the core refused, such as an unknown or already closed node, and
    /// `self` for the root, whose session the host closes instead.
    pub fn closeNode(t: *Tree, id: Id) error{OutOfMemory}!?tree.Refusal {
        if (id == 0) return .self;
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        defer t.broadcast();
        return t.table.closeSubtree(tree.host, id, null);
    }

    /// Wakes `awaitRoot`, which returns true once, as for mail, so a host reads what a child's
    /// events left it.
    pub fn notify(t: *Tree) void {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        t.notified = true;
        t.broadcast();
    }

    /// Sends the host's `prompt` to child `id` (`Table.hostMessage`): an idle child starts a
    /// conversation turn on it whose result stays with it, and a running one reads it after its
    /// turn, or now with `steer`. Returns why the core
    /// refused, such as an unknown or closed node, and `self` for the root.
    pub fn message(
        t: *Tree,
        id: Id,
        prompt: []const u8,
        steer: bool,
    ) error{OutOfMemory}!?tree.Refusal {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        defer t.broadcast();
        return t.table.hostMessage(id, prompt, steer);
    }

    pub const ChildOptions = Table.ChildOptions;
    pub const Placement = Table.Placement;
    pub const Place = Table.Place;
    pub const Named = Table.Named;
    pub const Completion = Table.Completion;
    pub const Target = Table.Target;

    pub fn retain(t: *Tree, id: Id) error{ Closed, ChildRefused, UnknownChild, OutOfMemory }!void {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        if (t.historyFailed()) return error.Closed;
        try t.table.retain(id);
        if (t.historyFailed()) return error.Closed;
        const slot = &t.slots[id];
        if (t.config.store == null or slot.driving or slot.queued) return;
        if (t.table.nodes[id].parked) {
            if (slot.live) |live| t.evictLocked(id, live);
        }
    }

    /// Publish the creation receipt before the first drive can open this session.
    pub fn createChild(
        t: *Tree,
        parent: Id,
        request_id: []const u8,
        prompt: []const u8,
        e: *engine.Engine,
        hand: []const u8,
        options: ChildOptions,
    ) error{ OutOfMemory, Conflict, InvalidCommand, UnknownChild, ChildRefused, Closed }!Id {
        var random: [16]u8 = undefined;
        t.io.random(&random);
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        if (t.historyFailed()) return error.Closed;
        const before = t.table.state.count;
        std.debug.assert(!t.creating);
        t.creating = true;
        defer t.creating = false;
        t.saved = t.config.log == null;
        const result = try t.table.createChild(parent, request_id, prompt, .{
            .options = options,
            .model = e.model,
            .effort = e.childEffort(),
            .random = random,
            .hand = hand,
        });
        if (t.historyFailed()) return error.Closed;
        const id = switch (result) {
            .created => |id| id,
            else => return error.ChildRefused,
        };
        if (id < before) return id;
        std.debug.assert(id == before);
        if (!t.saved or (!t.table.nodes[id].parked and !t.schedule(id))) {
            t.history_failed.store(true, .release);
            return error.Closed;
        }
        return id;
    }

    pub fn submit(
        t: *Tree,
        id: Id,
        prompt: []const u8,
        steer: bool,
        request_id: []const u8,
        completion: ?Completion,
    ) error{OutOfMemory}!?tree.Refusal {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        defer t.broadcast();
        return t.table.submit(id, prompt, steer, request_id, completion);
    }

    /// The drive alone calls its engine. A late cancel always names the original request.
    pub fn cancelRequest(t: *Tree, id: Id, request_id: []const u8) error{OutOfMemory}!bool {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        defer t.broadcast();
        if (id == 0 or id >= t.table.state.count or t.slots[id].stopped) return false;
        const prefix = "host-message-id-";
        if (std.mem.startsWith(u8, request_id, prefix) and
            t.table.withdraw(id, request_id[prefix.len..])) return true;
        const command = try std.json.Stringify.valueAlloc(t.gpa, .{
            .type = "cancel",
            .request_id = request_id,
        }, .{});
        errdefer t.gpa.free(command);
        _ = try t.table.post(id, .{ .command = command });
        return false;
    }

    fn broadcast(t: *Tree) void {
        t.changed.broadcast(t.io);
    }

    /// A drive task: serves node `id`'s mail until it has none, then takes the next queued node,
    /// and ends when the queue is empty, so an idle child holds no thread.
    fn drive(t: *Tree, first: Id) Io.Cancelable!void {
        std.debug.assert(first != 0);
        var id = first;
        while (true) {
            t.serveNode(id);
            t.mutex.lockUncancelable(t.io);
            defer t.mutex.unlock(t.io);
            id = t.takeReady() orelse {
                std.debug.assert(t.drives > 0);
                t.drives -= 1;
                return;
            };
        }
    }

    /// The node's session failed with `text`, with the mutex held: its turn fails and it closes.
    fn failLocked(t: *Tree, id: Id, text: []const u8) void {
        std.debug.assert(id != 0);
        std.debug.assert(text.len > 0);
        t.table.fail(id, text);
        t.broadcast();
    }

    /// Opens child `id`'s session on its first drive. A restored child resumes from its journal,
    /// goes on with a turn a crash cut off, and finishes on what the log saved when its turn had
    /// ended. Null when the session cannot open, which fails the node.
    fn openLive(t: *Tree, id: Id) ?*Live {
        std.debug.assert(id != 0);
        const gpa = t.gpa;
        // The directory can grow while a drive runs. Only the live session has a stable address.
        t.mutex.lockUncancelable(t.io);
        const session = t.table.agents[id].session;
        const cold = t.slots[id].cold;
        const virgin = t.table.agents[id].virgin;
        const rows = t.slots[id].history_rows;
        var unended = t.slots[id].unended;
        t.slots[id].unended = null;
        // Set once at spawn and freed with the table, which outlives every child's session.
        const model = t.table.agents[id].model;
        t.mutex.unlock(t.io);
        defer Unended.deinit(&unended, gpa);
        const profile = t.profileOf(id) orelse return null;
        const live = gpa.create(Live) catch return null;
        live.* = .{
            .host = .{ .tree = t, .id = id, .session = session, .queue = .{ .gpa = gpa } },
            .net = .init(gpa, t.io, profile.provider),
            .ws = .init(gpa, t.io, t.config.workdir),
            .journal = undefined,
        };
        live.net.deadlines = t.config.deadlines;
        live.net.limiter = profile.limiter;
        // A transport keeps one conversation per session, such as one `claude` process.
        live.net.session = &live.host.session;
        if (profile.login) |source| _ = live.net.useLogin(source) catch false;
        live.ws.environ = t.config.environ;
        live.ws.background = true;
        live.ws.counted_task_ids = t.config.counted_task_ids;
        live.ws.session = &live.host.session;
        // The codex catalog, which the generic and gemini harnesses share, cuts `exec_command`
        // output by the child's own model.
        live.ws.codex = switch (profile.harness) {
            .codex, .generic, .gemini => true,
            .claude, .grok, .plain => false,
        };
        if (live.ws.codex) live.ws.model = model;
        live.host.queue.agent = .{ .tree = t, .id = id };
        live.host.queue.hand_context.session_id = &live.host.session;
        live.host.queue.permit = t.config.permit;
        live.host.queue.hooks = t.config.hooks;
        live.host.queue.offload = t.config.offload;
        live.host.queue.host_tools = t.config.host_tools;
        if (live.host.queue.offload) |*named| named.agent = true;
        if (t.config.hand) |h| {
            live.host.queue.hand = h.hand;
            live.host.queue.hand_context = h.context.*;
            live.host.queue.hand_context.turn = @atomicLoad(u32, &h.context.turn, .monotonic);
            live.host.queue.hand_context.session_id = &live.host.session;
            live.host.queue.hand_context.model = model;
            live.host.queue.hand_context.harness = @tagName(profile.harness);
            live.host.queue.hand_context.output_token_budget = core.remote.outputTokenBudget(
                @tagName(profile.harness),
                model,
            );
        }
        // A new agent has no past, even in a session that has one.
        live.host.queue.hand_context.fresh = true;
        // Code Mode runs on two harnesses. An agent on another one calls its tools directly.
        if (t.config.cells) |limits| if (profile.harness == .claude or profile.harness == .codex) {
            live.cells = .{
                .gpa = gpa,
                .io = t.io,
                .runtime = limits.runtime,
                .limits = limits.limits,
            };
            live.host.queue.cells = &live.cells.?;
        };
        // A saved tree journals each child as the root is journaled, beside it or in the host's
        // store, and an ephemeral one in memory only.
        var name: [64]u8 = undefined;
        live.journal = if (t.config.sessions) |dir| Journal.open(
            gpa,
            t.io,
            dir,
            std.fmt.bufPrint(&name, "{s}.journal", .{&session}) catch unreachable,
            .create,
            &live.entries,
        ) catch {
            live.ws.deinit();
            live.net.deinit();
            live.host.queue.deinit();
            for (live.entries.items) |entry| gpa.free(entry);
            live.entries.deinit(gpa);
            gpa.destroy(live);
            return null;
        } else if (t.config.store) |store| Journal.external(
            gpa,
            t.io,
            store,
            std.fmt.bufPrint(&name, "journal/{s}", .{&session}) catch unreachable,
            &live.entries,
        ) catch {
            live.ws.deinit();
            live.net.deinit();
            live.host.queue.deinit();
            for (live.entries.items) |entry| gpa.free(entry);
            live.entries.deinit(gpa);
            gpa.destroy(live);
            return null;
        } else .memory(gpa, t.io, &live.entries);
        live.journal.kept = &live.entries;
        live.journal.checkpoints = true;
        live.host.rows = rows;
        if (t.config.hand) |h| if (h.own) |own| {
            t.mutex.lockUncancelable(t.io);
            var top = id;
            while (t.table.nodes[top].parent != 0) top = t.table.nodes[top].parent;
            const agent = t.table.agents[top].session;
            t.mutex.unlock(t.io);
            live.hand = own.attach(own.ctx, &agent) catch null;
            if (live.hand == null) {
                live.free(gpa);
                return null;
            }
            live.host.queue.hand = live.hand;
        };
        if (cold) {
            const store = t.config.store.?;
            var events: std.ArrayList([]u8) = .empty;
            defer {
                for (events.items) |event| gpa.free(event);
                events.deinit(gpa);
            }
            if ((live.entries.items.len == 0 and !virgin) or
                !store.load(store.ctx, &("log/".* ++ session), gpa, &events))
            {
                t.history_failed.store(true, .release);
                t.freeLive(live);
                return null;
            }
            live.host.rows = @intCast(events.items.len);
        }
        if (!t.openEngine(live, id, false)) {
            t.freeLive(live);
            return null;
        }
        t.mutex.lockUncancelable(t.io);
        t.slots[id].workspace = &live.ws;
        t.slots[id].cold = false;
        const restored = t.slots[id].restored;
        t.mutex.unlock(t.io);
        if (!restored) return live;
        const e = live.engine.?;
        live.ws.tools.resumed = live.entries.items.len > 0;
        live.host.queue.hand_context.fresh = live.entries.items.len == 0;
        if (live.entries.items.len > 0) {
            if (!resumeFrom(e, live.entries.items, .{
                .crashes = t.config.crashes,
                .rows = live.host.rows,
            })) return live;
            // The log ends a finished turn before the child does anything else (J17).
            if (unended) |run| run.report(e);
        }
        if (live.entries.items.len == 0) {
            t.mutex.lockUncancelable(t.io);
            defer t.mutex.unlock(t.io);
            t.table.retask(id) catch return live;
        }
        // A turn a crash cut off runs again from the child's journal before any mail.
        if (e.phase != .idle) {
            if (live.hand) |h| h.beginTurn();
            defer if (live.hand) |h| h.endAgentTurn();
            live.host.queue.drain(e, &live.net, &live.ws, &live.journal) catch |err| {
                t.mutex.lockUncancelable(t.io);
                defer t.mutex.unlock(t.io);
                t.failLocked(id, @errorName(err));
                return live;
            };
            if (e.stopped) {
                t.mutex.lockUncancelable(t.io);
                defer t.mutex.unlock(t.io);
                t.failLocked(id, e.broken.?);
                return live;
            }
            live.ws.reap();
        }
        // A running child whose journal holds no unfinished turn ended its turn before the
        // crash: it finishes on what the log saved.
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        if (t.table.nodes[id].status == .running and t.table.agents[id].mail.items.len == 0 and e.phase == .idle) {
            t.table.finish(id);
            t.broadcast();
        }
        return live;
    }

    /// Serves child `id`'s mail, one drive of its engine per batch, until it has none or is
    /// told to close, which stops its session.
    fn serveNode(t: *Tree, id: Id) void {
        std.debug.assert(id != 0);
        t.mutex.lockUncancelable(t.io);
        const existing = t.slots[id].live;
        t.mutex.unlock(t.io);
        const live = existing orelse t.openLive(id) orelse {
            t.mutex.lockUncancelable(t.io);
            defer t.mutex.unlock(t.io);
            t.slots[id].driving = false;
            t.slots[id].busy = false;
            return t.failLocked(id, "the host cannot open the agent's session");
        };
        while (true) {
            {
                t.mutex.lockUncancelable(t.io);
                defer t.mutex.unlock(t.io);
                const slot = &t.slots[id];
                const a = &t.table.agents[id];
                slot.live = live;
                if (slot.busy) t.broadcast();
                slot.busy = false;
                // Only this drive clears the flag, or a stop that finds the node not driving.
                std.debug.assert(slot.driving);
                if (a.close) return t.stopLocked(id);
                if (a.mail.items.len == 0) {
                    return t.parkLocked(id, live);
                }
                slot.busy = true;
            }
            // A parked child's engine opens again from its records first.
            if (live.engine == null and !t.openEngine(live, id, true)) {
                t.mutex.lockUncancelable(t.io);
                defer t.mutex.unlock(t.io);
                t.failLocked(id, "the host cannot reopen the agent's session");
                continue;
            }
            if (live.hand) |h| h.beginTurn();
            const failed = if (live.host.queue.drain(
                live.engine.?,
                &live.net,
                &live.ws,
                &live.journal,
            )) |_| stopped: {
                // A failed store stopped the engine with the turn open.
                if (!live.engine.?.stopped) break :stopped false;
                t.mutex.lockUncancelable(t.io);
                defer t.mutex.unlock(t.io);
                t.failLocked(id, live.engine.?.broken.?);
                break :stopped true;
            } else |err| failed: {
                t.mutex.lockUncancelable(t.io);
                defer t.mutex.unlock(t.io);
                // The engine cannot go on, so the node fails and its session stops.
                t.failLocked(id, @errorName(err));
                break :failed true;
            };
            if (!failed) live.ws.reap();
            if (live.hand) |h| h.endAgentTurn();
            t.mutex.lockUncancelable(t.io);
            t.slots[id].busy = false;
            t.broadcast();
            t.mutex.unlock(t.io);
        }
    }

    fn evictLocked(t: *Tree, id: Id, live: *Live) void {
        const slot = &t.slots[id];
        std.debug.assert(!slot.driving);
        std.debug.assert(!slot.busy);
        slot.history_rows = live.host.rows;
        slot.live = null;
        slot.workspace = null;
        slot.restored = true;
        if (live.engine != null) t.engines -= 1;
        t.freeLive(live);
    }

    /// Frees a child's session. The end of its hand's process can take a while, and callers hold
    /// the mutex, so another task waits for it. `destroy` waits for that task.
    fn freeLive(t: *Tree, live: *Live) void {
        live.dropCells();
        if (live.hand) |hand| {
            live.hand = null;
            defer t.group.concurrent(t.io, closeHand, .{hand}) catch hand.close();
            return live.free(t.gpa);
        }
        live.free(t.gpa);
    }

    fn closeHand(hand: *@import("hand.zig").Hand) Io.Cancelable!void {
        hand.close();
    }

    fn parkLocked(t: *Tree, id: Id, live: *Live) void {
        const slot = &t.slots[id];
        std.debug.assert(slot.driving);
        std.debug.assert(!slot.busy);
        slot.driving = false;
        if (t.table.nodes[id].parked and t.config.store != null) return t.evictLocked(id, live);
        live.net.closeIdle();
        if (t.engines > t.config.max_engines) if (live.engine) |e| {
            e.close();
            live.engine = null;
            live.endCells();
            t.engines -= 1;
        };
    }

    /// Opens child `id`'s engine with its settings, and with `again`, resumes it from the
    /// records its journal kept. Counts it among the open engines.
    fn openEngine(t: *Tree, live: *Live, id: Id, again: bool) bool {
        std.debug.assert(live.engine == null);
        std.debug.assert(id != 0);
        const e = engine.Engine.open(t.gpa, .{}, live.host.sink()) catch return false;
        if (!t.configure(
            e,
            id,
        ) or (again and live.entries.items.len > 0 and !resumeFrom(
            e,
            live.entries.items,
            .{ .rows = live.host.rows },
        ))) {
            e.close();
            return false;
        }
        live.engine = e;
        t.mutex.lockUncancelable(t.io);
        t.engines += 1;
        t.mutex.unlock(t.io);
        return true;
    }

    /// Stops child `id`'s session, with the mutex held: its engine, client, and workspace close,
    /// and the node counts as stopped. A closer calls it for a node no drive holds.
    fn stopLocked(t: *Tree, id: Id) void {
        const slot = &t.slots[id];
        if (slot.live) |live| {
            if (live.engine != null) t.engines -= 1;
            t.freeLive(live);
        }
        Unended.deinit(&slot.unended, t.gpa);
        slot.* = .{ .stopped = true, .restored = slot.restored };
        t.broadcast();
    }

    /// What child `id` takes from its provider. Null when the host has none to give.
    fn profileOf(t: *Tree, id: Id) ?*const Profile {
        std.debug.assert(id != 0);
        t.mutex.lockUncancelable(t.io);
        // Set once at spawn and freed with the table, as the child's model is.
        const provider = t.table.agents[id].provider;
        const harness = t.table.harnessOf(id);
        t.mutex.unlock(t.io);
        if (provider.len == 0) return &t.config.profile;
        const profiles = t.config.profiles orelse return null;
        const profile = profiles.of(profiles.ctx, provider, harness) catch return null;
        std.debug.assert(profile.harness == harness);
        return profile;
    }

    /// Sends a child's settings, which the table writes. False when the engine refuses them.
    fn configure(t: *Tree, e: *engine.Engine, id: Id) bool {
        const profile = t.profileOf(id) orelse return false;
        var commands: std.Io.Writer.Allocating = .init(t.gpa);
        defer commands.deinit();
        {
            t.mutex.lockUncancelable(t.io);
            defer t.mutex.unlock(t.io);
            t.table.writeSettings(&commands.writer, id, profile.settings) catch return false;
            const known: Known = if (profile.models) |m| m.of(m.ctx, t.table.agents[id].model) else .{};
            if (known.window > 0) commands.writer.print(
                "{{\"type\":\"settings\",\"context_window_tokens\":{d}}}\x00",
                .{known.window},
            ) catch return false;
            // A price holds digits and separators only, which a string holds as they are.
            if (known.price.len > 0) commands.writer.print(
                "{{\"type\":\"settings\",\"price\":\"{s}\"}}\x00",
                .{known.price},
            ) catch return false;
        }
        var it = std.mem.splitScalar(u8, commands.written(), 0);
        while (it.next()) |command| if (command.len > 0) e.command(command) catch return false;
        return true;
    }
};

/// A child's sink: its operations go to its drive loop, and its run events to its record.
const ChildHost = struct {
    tree: *Tree,
    id: Id,
    session: [32]u8,
    queue: drive.Queue,
    rows: u32 = 0,

    fn sink(self: *ChildHost) engine.Sink {
        return .{ .ctx = self, .op = onOp, .emit = onEmit, .hooks = hookEvents };
    }

    fn hookEvents(ctx: ?*anyopaque) u8 {
        const self: *const ChildHost = @ptrCast(@alignCast(ctx.?));
        const h = self.queue.hooks orelse return 0;
        return h.events(h.ctx);
    }

    fn onOp(ctx: ?*anyopaque, header: *const engine.OpHeader, payload: []const u8) void {
        const self: *ChildHost = @ptrCast(@alignCast(ctx.?));
        self.queue.push(header, payload) catch @panic("out of memory");
    }

    fn onEmit(ctx: ?*anyopaque, event: []const u8) void {
        const self: *ChildHost = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(event.len > 0);
        std.debug.assert(self.id != 0);
        const kind = eventTypeStart(event);
        // As the root does, so a script that an interrupt stopped holds no sandbox of the next turn.
        if (std.mem.startsWith(u8, kind, "run.completed\"") or
            std.mem.startsWith(u8, kind, "run.failed\"")) if (self.queue.hand) |h|
            self.queue.remote.dropCells(h, self.queue.hand_context.session_id);
        if (self.tree.config.events) |events| {
            if (self.tree.historyFailed()) return;
            if (!events.call(events.ctx, self.id, &self.session, &self.rows, event)) {
                self.tree.history_failed.store(true, .release);
                self.tree.notify();
                return;
            }
        }
        // Routed turns need the final assistant text, not the streamed tokens.
        if (!std.mem.startsWith(u8, kind, "run.") and !std.mem.startsWith(u8, kind, "result\"") and
            !std.mem.startsWith(u8, kind, "input.blocked\"") and !std.mem.startsWith(u8, kind, "assistant.message\"")) return;
        const t = self.tree;
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        t.table.onRun(self.id, event);
        t.broadcast();
    }
};

// The engine writes the type after a variable-length request id, before the payload.
// Return the suffix of the event that starts at the type name.
fn eventTypeStart(bytes: []const u8) []const u8 {
    const marker = ",\"type\":\"";
    const start = std.mem.indexOf(u8, bytes, marker) orelse return "";
    return bytes[start + marker.len ..];
}

/// A node's view of the tree for its drive loop: its mail before each operation, and its agent
/// tool calls.
pub const Handle = struct {
    tree: *Tree,
    id: Id,

    /// Resolve only this node's saved id. A failed selection must never use the local workspace.
    pub fn selectHand(h: Handle, q: *drive.Queue, op: u64, name: []const u8, e: *engine.Engine) engine.Error!void {
        const t = h.tree;
        const named = t.config.named orelse return e.complete(op, 1, "Unknown hand");
        std.debug.assert(h.id != 0);
        t.mutex.lockUncancelable(t.io);
        const model = t.table.agents[h.id].model;
        const own = t.table.agents[h.id].hand;
        const matches = std.mem.eql(u8, name, own);
        const harness = t.table.harnessOf(h.id);
        t.mutex.unlock(t.io);
        if (!matches) return e.complete(op, 1, "Wrong hand");
        const hand = try named.resolve(named.ctx, name) orelse return e.complete(op, 1, "Unknown hand");
        q.hand = hand;
        // The table keeps the name, which never changes, for the node's life.
        if (q.offload) |*o| o.own = own;
        q.hand_context = .{
            .harness = @tagName(harness),
            .host_context = named.context.host_context,
            .model = model,
            .output_token_budget = core.remote.outputTokenBudget(
                @tagName(harness),
                model,
            ),
            .session_id = q.hand_context.session_id,
            .turn = @atomicLoad(u32, &named.context.turn, .monotonic),
            .fresh = q.hand_context.fresh,
        };
        try e.complete(op, 0, hand.workspace orelse t.config.workdir);
    }

    /// Moves the node's mail into its engine and returns how many commands it sent. The
    /// completions in its mail go as one prompt, steered into a running turn or starting one. A
    /// close or an interrupt cancels the running turn.
    pub fn serve(h: Handle, e: *engine.Engine) engine.Error!u32 {
        const t = h.tree;
        var mail = mail: {
            t.mutex.lockUncancelable(t.io);
            defer t.mutex.unlock(t.io);
            break :mail try t.table.serve(h.id, e.phase == .idle);
        };
        defer mail.deinit(t.gpa);
        if (mail.cancel) e.command("{\"type\":\"cancel\"}") catch {};
        for (mail.commands.items) |c| e.command(c) catch {};
        // A mailbox holds at most the table's unread limit of messages.
        std.debug.assert(mail.commands.items.len < std.math.maxInt(u32));
        return @intCast(mail.commands.items.len + @intFromBool(mail.cancel));
    }

    /// The root's run events, the `result` of each steer its turn took, and each steer that a hook
    /// blocked. Child sinks call onRun.
    pub fn event(h: Handle, bytes: []const u8) void {
        const kind = eventTypeStart(bytes);
        if (!std.mem.startsWith(u8, kind, "run.") and !std.mem.startsWith(u8, kind, "result\"") and
            !std.mem.startsWith(u8, kind, "input.blocked\"")) return;
        const t = h.tree;
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        defer t.broadcast();
        t.table.onTurn(h.id, bytes);
    }

    /// Returns the agent tool reply in `arena`. Commit any mail the call delivered before
    /// completing the operation, since its answer can end the round.
    pub fn call(
        h: Handle,
        e: *engine.Engine,
        arena: std.mem.Allocator,
        payload: []const u8,
    ) engine.Error!semantics.Answer {
        const t = h.tree;
        const parsed = drive.parseCall(
            arena,
            payload,
        ) catch |err| return .{ .err = true, .text = try drive.callText(err) };
        var random: [16]u8 = undefined;
        t.io.random(&random);
        const place = try h.placeOf(arena, parsed.name, parsed.input);
        // The engine emits events while it takes the answer, and `onEmit` takes the mutex, so
        // the answer goes to the engine after the mutex is released.
        const reply: semantics.Answer = reply: {
            t.mutex.lockUncancelable(t.io);
            defer t.mutex.unlock(t.io);
            defer t.broadcast();
            break :reply try h.answer(arena, e, random, parsed, place);
        };
        // Mail that arrived while the call blocked, such as an urgent steer sent during an
        // `interrupt_agent`, reaches the engine before the answer ends the round, as the wasm host
        // serves mail when it arrives.
        _ = try h.serve(e);
        return reply;
    }

    /// Where a call of agent tool `name` puts its child, asked without the mutex, since the host
    /// may read files for a provider that no agent used yet.
    fn placeOf(
        h: Handle,
        arena: std.mem.Allocator,
        name: []const u8,
        input: []const u8,
    ) error{OutOfMemory}!Table.Place {
        const t = h.tree;
        const profiles = t.config.profiles orelse return .parent;
        if (!std.mem.eql(u8, name, "spawn_agent")) return .parent;
        t.mutex.lockUncancelable(t.io);
        // Set once at spawn and freed with the table.
        const own = if (h.id == 0) "" else t.table.agents[h.id].provider;
        t.mutex.unlock(t.io);
        return profiles.place(profiles.ctx, own, try Table.named(arena, input));
    }

    /// The answer to an agent tool call, with the mutex held, after any wait it blocks on.
    fn answer(
        h: Handle,
        arena: std.mem.Allocator,
        e: *engine.Engine,
        random: [16]u8,
        parsed: anytype,
        place: Table.Place,
    ) engine.Error!semantics.Answer {
        const t = h.tree;
        return switch (try t.table.call(
            arena,
            h.id,
            parsed.name,
            parsed.input,
            .{
                .model = e.model,
                .effort = e.childEffort(),
                .random = random,
                .hand = e.active_hand,
                .place = place,
            },
        )) {
            .answer => |done| done,
            .interrupt => |id| answer: {
                t.yieldDrive(h.id);
                // A log that refused a row drops the end of the child's turn, so the node runs
                // on in the table. The root's session closes on the failure.
                while (t.table.interrupting(h.id, id) and
                    !t.slots[id].stopped and
                    !t.historyFailed()) t.changed.waitUncancelable(t.io, &t.mutex);
                t.rejoin(h.id);
                break :answer .{ .text = try t.table.report(arena, h.id, id) };
            },
        };
    }
};

/// Sends `e` the `resume` command for `entries`. False when the engine refuses it.
fn resumeFrom(
    e: *engine.Engine,
    entries: []const []u8,
    log: struct { crashes: u32 = 0, rows: u32 },
) bool {
    // Each caller resumes only from a journal that holds records.
    std.debug.assert(entries.len > 0);
    var command: std.Io.Writer.Allocating = .init(e.gpa);
    defer command.deinit();
    @import("journal.zig").writeResume(&command.writer, @ptrCast(entries)) catch return false;
    command.writer.end -= 1;
    if (log.rows != 0) command.writer.print(",\"seq\":{d}", .{log.rows}) catch return false;
    command.writer.print(",\"crashes\":{d}}}", .{log.crashes}) catch return false;
    e.command(command.written()) catch return false;
    return true;
}
