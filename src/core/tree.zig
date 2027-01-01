//! A session's agent tree: which nodes exist and under whom, who may message and manage whom, which
//! message a node reads next, when a finished node's completion goes to its
//! parent and whether the parent admits it, how a close stops a subtree, and how budgets are
//! reserved and returned. The host reports an event, `step` answers with a `Plan`, and the host
//! carries out the plan: it starts and stops sessions, stores and drops messages, and delivers
//! completions. Pure: no I/O, no clock, no allocation. The node table is the caller's buffer, and
//! ids index it.
//!
//! Model: `specs/010-tree/tla/Tree.tla`. Laws: `specs/010-tree/README.md` (E1 to E6). Each rule
//! below names its law.
//!
//! Design choices (`specs/010-tree/README.md`, D-2 to D-6 and Decisions):
//! - The root is node 0 and takes messages (D-2).
//! - Every parent receives its children's completions (D-3).
//! - A child's budget is reserved from its parent's at spawn and returns when it closes (D-5).
//! - Depth is bounded by `limits.max_depth`, 0 by default, so a session has no children unless
//!   its host asks.
//! - A node holds at most `limits.unread` unread messages, 64 by default.
//! - Concurrency is bounded per depth by `limits.max_concurrent`, 16 by default. A spawn counts
//!   the resident nodes at the child's depth. A retained idle session needs no drive.
//! - A host may widen who manages whom with `State.policy`, a rule per action over `relation`
//!   (amended E4). The default lets only strict ancestors manage.
//! - No node waits on another (jxom, 2026-11-22): a child's completion always goes to its parent
//!   as mail, so the tree has no `wait` event.
//! - The host spawns for a node in a conversation with it (D-10, jxom, 2026-11-23), so a started
//!   parent suffices for a host spawn.
const std = @import("std");

/// A node's id, its index in the table. The root is 0.
pub const Id = u32;
/// No node: the root's parent.
pub const none: Id = std.math.maxInt(Id);
/// The caller id of the host, which manages every node.
pub const host: Id = none - 1;
/// A message's place in its target's inbox, assigned by the host in send order.
pub const Seq = u64;

/// `limits.unread` when the host sets none (`specs/010-tree/README.md`, Decisions).
pub const default_unread = 64;
/// `limits.max_concurrent` when the host sets none: zeptos's own, the 16 calls a native host runs
/// at once (`max_running` in `bindings/zig/host/drive.zig`), so one depth holds no more open agents than a
/// turn runs calls.
pub const default_max_concurrent = 16;

pub const Status = enum(u8) {
    pending,
    running,
    completed,
    interrupted,
    failed,
    closing,
    closed,

    /// Managed, and closed by a close (`can_manage`).
    fn open(status: Status) bool {
        return status != .closing and status != .closed;
    }

    /// Takes messages and reads them (`can_message`).
    fn started(status: Status) bool {
        return status.open() and status != .pending;
    }
};

pub const Node = struct {
    parent: Id = none,
    depth: u8 = 0,
    status: Status = .pending,
    /// The host can recover a retained session from its journal without holding a drive.
    parked: bool = false,
    /// Messages admitted and not yet read.
    unread: u32 = 0,
    /// Children that are not closed.
    live: u32 = 0,
    /// The node's budget.
    grant: u64 = 0,
    /// Its own spending, with that of its closed descendants.
    spent: u64 = 0,
    /// The grants of its children that are not closed.
    held: u64 = 0,
    /// Finished revisions.
    revision: u32 = 0,
    /// The last revision whose route the host confirmed.
    routed: u32 = 0,
};

/// A management action, which the policy allows by kinship.
pub const Action = enum(u8) { delegate, interrupt, close, budget };

/// Which callers may take one action: those at most `max_up` steps up from the target's common
/// ancestor with them, and at least one and at most `max_down` steps down from it to the target.
pub const Rule = struct {
    max_up: u8 = 0,
    max_down: u8 = std.math.maxInt(u8),
};

/// The host's policy over kinship (`Policy.allows(action, up, down)`, `specs/010-tree/README.md`,
/// amended E4). The default allows only strict ancestors, `up = 0`.
pub const Policy = struct {
    delegate: Rule = .{},
    interrupt: Rule = .{},
    close: Rule = .{},
    budget: Rule = .{},

    /// E4: a caller at `(up, down)` may take `action`. `down` is at least 1 under every policy,
    /// so no node manages itself or one of its ancestors.
    pub fn allows(policy: Policy, action: Action, up: u8, down: u8) bool {
        if (down == 0) return false;
        const rule = switch (action) {
            .delegate => policy.delegate,
            .interrupt => policy.interrupt,
            .close => policy.close,
            .budget => policy.budget,
        };
        return up <= rule.max_up and down <= rule.max_down;
    }
};

pub const Limits = struct {
    /// The deepest a node may sit. The root is at depth 0.
    max_depth: u8 = 0,
    /// The most unread messages a node holds.
    unread: u32 = default_unread,
    /// The most resident nodes at one depth.
    max_concurrent: u32 = default_max_concurrent,
};

pub const State = struct {
    /// The table, owned by the caller. Ids index it and are never handed out twice.
    nodes: []Node,
    /// Ids handed out so far, the root included.
    count: Id = 1,
    limits: Limits = .{},
    policy: Policy = .{},

    /// A tree whose root runs with `budget`. `nodes` holds at least the root.
    pub fn init(nodes: []Node, limits: Limits, budget: u64) State {
        std.debug.assert(nodes.len > 0);
        nodes[0] = .{ .status = .running, .grant = budget };
        return .{ .nodes = nodes, .limits = limits };
    }

    /// The node `id`, or null when it was never handed out.
    pub fn get(state: State, id: Id) ?*Node {
        return if (id < state.count) &state.nodes[id] else null;
    }

    /// Spawning and waking compete for the same places at one depth.
    pub fn atCapacity(state: State, depth: u8) bool {
        std.debug.assert(depth > 0);
        std.debug.assert(state.count <= state.nodes.len);
        var resident: u32 = 0;
        for (state.nodes[1..state.count]) |n| {
            if (n.depth == depth and n.status.open() and !n.parked) resident += 1;
        }
        return resident >= state.limits.max_concurrent;
    }

    /// `a` is a strict ancestor of `b`. Walks at most `max_depth` parents.
    pub fn isAncestor(state: State, a: Id, b: Id) bool {
        var at = (state.get(b) orelse return false).parent;
        while (at != none) : (at = state.nodes[at].parent) if (at == a) return true;
        return false;
    }

    /// How `b` is related to `a`: the steps up from `a` to their lowest common ancestor, then
    /// down to `b`. A parent is (1, 0), a child (0, 1), a sibling (1, 1), an uncle (2, 1), a
    /// cousin (2, 2). Both nodes exist.
    pub fn relation(state: State, a: Id, b: Id) struct { up: u8, down: u8 } {
        const da = state.nodes[a].depth;
        const db = state.nodes[b].depth;
        var x = a;
        var y = b;
        while (state.nodes[x].depth > state.nodes[y].depth) x = state.nodes[x].parent;
        while (state.nodes[y].depth > state.nodes[x].depth) y = state.nodes[y].parent;
        while (x != y) {
            x = state.nodes[x].parent;
            y = state.nodes[y].parent;
        }
        const d = state.nodes[x].depth;
        return .{ .up = da - d, .down = db - d };
    }

    /// The host, or a node the policy allows at its kinship to the target, takes `action` on
    /// it (`authorize`, `can_manage`). Both nodes exist unless `caller` is the host.
    pub fn allows(state: State, action: Action, caller: Id, target: Id) bool {
        if (caller == host) return true;
        if (state.get(caller) == null or state.get(target) == null) return false;
        // E4: the policy decides by `(up, down)`, and `down >= 1` keeps out the caller itself
        // and its ancestors.
        const r = state.relation(caller, target);
        return state.policy.allows(action, r.up, r.down);
    }
};

/// Why an event was refused. The host words each one.
pub const Refusal = enum(u8) {
    /// The node was never handed out.
    unknown,
    /// The policy does not allow the caller to take the action on the target.
    unauthorized,
    /// The caller of an action, or the target of an interrupt, is not in a turn.
    not_running,
    /// The child would sit deeper than `limits.max_depth`.
    too_deep,
    /// The grant or the spending exceeds what is left of the budget.
    over_budget,
    /// `limits.max_concurrent` nodes are open at the child's depth.
    capacity,
    /// The table is full.
    full,
    /// The target has not started.
    not_started,
    /// The target is closing or closed.
    closing,
    /// The target holds `limits.unread` unread messages.
    unread_full,
    /// A node messages or manages itself.
    self,
    /// The node is not in a state the event applies to, such as a route or stop that does not
    /// apply.
    busy,
};

pub const Outcome = enum(u8) { completed, interrupted, failed };

pub const Event = union(enum) {
    /// `caller` spawns a child of `parent` with `grant`. A node spawns only its own children, in
    /// its turn. The host spawns under any started node (D-10).
    spawn: struct { caller: Id, parent: Id, grant: u64 },
    /// The host started a pending child's session.
    start: Id,
    /// `from`, a node or the host, sends `to` a message.
    message: struct { from: Id, to: Id },
    /// The node reads one of its unread messages, which the host lists in any order.
    read: struct { node: Id, pending: []const Seq },
    /// The node's turn ended.
    finish: struct { node: Id, outcome: Outcome },
    /// The host delivered the node's completion into its parent. `known`: the parent's journal
    /// holds its key, the node and its revision.
    deliver: struct { node: Id, known: bool },
    /// The host stored that the parent holds this revision of the node.
    routed: struct { node: Id, revision: u32 },
    /// After a restore, the host asks whether the node owes its parent a completion.
    recover: Id,
    /// The node spent `units` of its budget.
    spend: struct { node: Id, units: u64 },
    /// `caller` sets the node's budget.
    budget: struct { caller: Id, node: Id, grant: u64 },
    /// `caller` interrupts the node's turn.
    interrupt: struct { caller: Id, node: Id },
    /// `caller` closes the node and every open node below it.
    close: struct { caller: Id, node: Id },
    /// The host asks which closing node to stop next.
    stop_next,
    /// The host stopped the node's session.
    stopped: Id,
};

pub const Plan = union(enum) {
    none,
    refused: Refusal,
    /// The child exists with this id, pending until the host starts it.
    created: Id,
    /// Store the message, or the completion, for the target to read.
    admit,
    /// The parent's journal holds the completion: answer with it.
    existing,
    /// Hand the node the message with this seq.
    take: Seq,
    /// Deliver the node's completion for this revision to its parent.
    route: u32,
    /// Cancel the target's turn, which then finishes as interrupted.
    interrupt,
    /// The subtree is closing: stop it with `stop_next`.
    close,
    /// Stop this node's session.
    stop: Id,
    /// The node is closed, and this many unread messages were dropped.
    dropped: u32,
};

pub fn step(state: *State, event: Event) Plan {
    switch (event) {
        .spawn => |e| {
            const parent = state.get(e.parent) orelse return .{ .refused = .unknown };
            if (e.caller != host and e.caller != e.parent) return .{ .refused = .unauthorized };
            // D-10: the host also spawns for a node in a conversation with it, a turn the core
            // does not count, so it needs only a started parent. A node spawns only in its turn.
            const ready = if (e.caller == host) parent.status.started() else parent.status == .running;
            if (!ready) return .{ .refused = .not_running };
            // E1: a child sits one below its parent, at most `max_depth` deep.
            if (parent.depth >= state.limits.max_depth) return .{ .refused = .too_deep };
            // E6: the grant comes out of what the parent neither spent nor granted.
            if (e.grant > parent.grant - parent.spent - parent.held) return .{
                .refused = .over_budget,
            };
            // One scan of the ids handed out, at most the table's length.
            std.debug.assert(state.count <= state.nodes.len);
            if (state.atCapacity(parent.depth + 1)) return .{ .refused = .capacity };
            // E1: ids come from one counter and are never handed out twice.
            if (state.count >= state.nodes.len) return .{ .refused = .full };
            const id = state.count;
            state.count += 1;
            state.nodes[id] = .{ .parent = e.parent, .depth = parent.depth + 1, .grant = e.grant };
            parent.held += e.grant;
            parent.live += 1;
            return .{ .created = id };
        },
        .start => |id| {
            const node = state.get(id) orelse return .{ .refused = .unknown };
            if (node.status != .pending) return .{ .refused = .busy };
            node.status = .running;
            return .none;
        },
        .message => |e| {
            if (e.from == e.to) return .{ .refused = .self };
            if (e.from != host) {
                const from = state.get(e.from) orelse return .{ .refused = .unknown };
                if (from.status != .running) return .{ .refused = .not_running };
            }
            const to = state.get(e.to) orelse return .{ .refused = .unknown };
            // E4: a message goes only to a node that has started and is not closing.
            if (!to.status.open()) return .{ .refused = .closing };
            if (to.status == .pending) return .{ .refused = .not_started };
            // E2: at most `limits.unread` unread messages.
            if (to.unread >= state.limits.unread) return .{ .refused = .unread_full };
            to.unread += 1;
            return .admit;
        },
        .read => |e| {
            const node = state.get(e.node) orelse return .{ .refused = .unknown };
            if (!node.status.started() or node.unread == 0 or e.pending.len == 0) return .none;
            // E2: the oldest message first, whatever order the host listed them in.
            var oldest = e.pending[0];
            for (e.pending[1..]) |s| oldest = @min(oldest, s);
            node.unread -= 1;
            node.status = .running;
            return .{ .take = oldest };
        },
        .finish => |e| {
            const node = state.get(e.node) orelse return .{ .refused = .unknown };
            if (node.status != .running) return .{ .refused = .busy };
            node.status = switch (e.outcome) {
                .completed => .completed,
                .interrupted => .interrupted,
                .failed => .failed,
            };
            node.revision += 1;
            // E3: the completion goes to the parent. The root's goes to the host.
            return if (node.parent == none) .none else .{ .route = node.revision };
        },
        .deliver => |e| {
            const node = state.get(e.node) orelse return .{ .refused = .unknown };
            if (node.parent == none or node.routed >= node.revision) return .{ .refused = .busy };
            if (!state.nodes[node.parent].status.open()) return .{ .refused = .closing };
            // E3: the parent admits a completion once, and answers a key its journal holds.
            return if (e.known) .existing else .admit;
        },
        .routed => |e| {
            const node = state.get(e.node) orelse return .{ .refused = .unknown };
            // E3: only what the parent holds counts, so a revision that finished since still
            // has its route.
            node.routed = @max(node.routed, @min(e.revision, node.revision));
            return .none;
        },
        .recover => |id| {
            const node = state.get(id) orelse return .{ .refused = .unknown };
            // E3: a revision whose route is unconfirmed is routed again after a restore.
            if (node.parent == none or node.routed >= node.revision) return .none;
            return .{ .route = node.revision };
        },
        .spend => |e| {
            const node = state.get(e.node) orelse return .{ .refused = .unknown };
            if (node.status != .running) return .{ .refused = .not_running };
            // E6: spending stays within what the node has not granted to its children.
            if (e.units > node.grant - node.spent - node.held) return .{ .refused = .over_budget };
            node.spent += e.units;
            return .none;
        },
        .budget => |e| {
            const node = state.get(e.node) orelse return .{ .refused = .unknown };
            if (!state.allows(.budget, e.caller, e.node)) return .{ .refused = .unauthorized };
            if (!node.status.open()) return .{ .refused = .closing };
            // E6: a grant covers what the node spent and granted, and fits in its parent's.
            if (e.grant < node.spent + node.held) return .{ .refused = .over_budget };
            if (node.parent != none) {
                const parent = &state.nodes[node.parent];
                // Subtracted, not summed: two grants near the largest u64 overflow a sum.
                const others = parent.held - node.grant;
                if (e.grant > parent.grant - parent.spent - others) return .{
                    .refused = .over_budget,
                };
                parent.held = others + e.grant;
            }
            node.grant = e.grant;
            return .none;
        },
        .interrupt => |e| {
            const node = state.get(e.node) orelse return .{ .refused = .unknown };
            if (e.caller == e.node) return .{ .refused = .self };
            if (!state.allows(.interrupt, e.caller, e.node)) return .{ .refused = .unauthorized };
            if (node.status != .running) return .{ .refused = .not_running };
            return .interrupt;
        },
        .close => |e| {
            const node = state.get(e.node) orelse return .{ .refused = .unknown };
            if (e.caller == e.node) return .{ .refused = .self };
            // E4: the host or a running node the policy allows closes a node.
            if (!state.allows(.close, e.caller, e.node)) return .{ .refused = .unauthorized };
            if (e.caller != host and state.nodes[e.caller].status != .running) return .{
                .refused = .not_running,
            };
            if (!node.status.open()) return .{ .refused = .closing };
            // E5: the node and every open node below it close, so none gets a child or a
            // message from here on.
            for (state.nodes[0..state.count], 0..) |*n, i| {
                if (n.status.open() and (i == e.node or state.isAncestor(
                    e.node,
                    @intCast(i),
                ))) n.status = .closing;
            }
            return .close;
        },
        .stop_next => {
            // E5: the lowest closing node whose children are all closed, so leaves stop first.
            for (state.nodes[0..state.count], 0..) |n, i| {
                if (n.status == .closing and n.live == 0) return .{ .stop = @intCast(i) };
            }
            return .none;
        },
        .stopped => |id| {
            const node = state.get(id) orelse return .{ .refused = .unknown };
            if (node.status != .closing or node.live != 0) return .{ .refused = .busy };
            node.status = .closed;
            // E5: a closed node holds no unread message.
            const dropped = node.unread;
            node.unread = 0;
            // E6: the spending returns to the parent with the rest of the grant.
            if (node.parent != none) {
                const parent = &state.nodes[node.parent];
                parent.held -= node.grant;
                parent.spent += node.spent;
                parent.live -= 1;
            }
            return .{ .dropped = dropped };
        },
    }
}

const testing = std.testing;

/// A tree of `n` table slots whose root runs with `budget` and allows depth 3.
fn testTree(buffer: []Node, budget: u64) State {
    return State.init(buffer, .{ .max_depth = 3, .unread = 2 }, budget);
}

/// Spawns and starts a child of `parent` with `grant`.
fn child(state: *State, parent: Id, grant: u64) !Id {
    const plan = step(state, .{ .spawn = .{ .caller = parent, .parent = parent, .grant = grant } });
    try testing.expect(plan == .created);
    try testing.expectEqual(Plan.none, step(state, .{ .start = plan.created }));
    return plan.created;
}

test "a child sits one below its parent, no deeper than max_depth, under a fresh id" {
    // E1: both sides of the depth bound, and an id never handed out again after a close.
    var buffer: [8]Node = undefined;
    var state = State.init(&buffer, .{ .max_depth = 2 }, 10);
    const a = try child(&state, 0, 1);
    const b = try child(&state, a, 1);
    try testing.expectEqual(@as(u8, 2), state.nodes[b].depth);
    try testing.expectEqual(
        Plan{ .refused = .too_deep },
        step(&state, .{ .spawn = .{ .caller = b, .parent = b, .grant = 1 } }),
    );
    try testing.expectEqual(Plan.close, step(&state, .{ .close = .{ .caller = host, .node = a } }));
    try testing.expectEqual(Plan{ .stop = b }, step(&state, .stop_next));
    _ = step(&state, .{ .stopped = b });
    _ = step(&state, .{ .stopped = a });
    try testing.expectEqual(
        Plan{ .created = 3 },
        step(&state, .{ .spawn = .{ .caller = 0, .parent = 0, .grant = 1 } }),
    );
    // A node spawns only its own children, and the table bounds every id.
    try testing.expectEqual(
        Plan{ .refused = .unauthorized },
        step(&state, .{ .spawn = .{ .caller = 3, .parent = 0, .grant = 1 } }),
    );
    var small: [1]Node = undefined;
    var full = State.init(&small, .{ .max_depth = 1 }, 1);
    try testing.expectEqual(
        Plan{ .refused = .full },
        step(&full, .{ .spawn = .{ .caller = host, .parent = 0, .grant = 1 } }),
    );
}

test "a node reads its oldest message first and holds at most limits.unread" {
    // E2: an order where the first and the last listed are both wrong, and both sides of the cap.
    var buffer: [4]Node = undefined;
    var state = testTree(&buffer, 4);
    const a = try child(&state, 0, 1);
    try testing.expectEqual(Plan.admit, step(&state, .{ .message = .{ .from = 0, .to = a } }));
    try testing.expectEqual(Plan.admit, step(&state, .{ .message = .{ .from = host, .to = a } }));
    try testing.expectEqual(
        Plan{ .refused = .unread_full },
        step(&state, .{ .message = .{ .from = 0, .to = a } }),
    );
    try testing.expectEqual(
        Plan{ .take = 3 },
        step(&state, .{ .read = .{ .node = a, .pending = &.{ 9, 3, 7 } } }),
    );
    try testing.expectEqual(Plan.admit, step(&state, .{ .message = .{ .from = 0, .to = a } }));
    try testing.expectEqual(
        Plan{ .refused = .self },
        step(&state, .{ .message = .{ .from = a, .to = a } }),
    );
}

test "a completion is routed once, routed again after a restore, and admitted once" {
    // E3: the route, a restore before the confirmation, and the parent's known key.
    var buffer: [4]Node = undefined;
    var state = testTree(&buffer, 4);
    const a = try child(&state, 0, 1);
    try testing.expectEqual(Plan.none, step(&state, .{ .recover = a }));
    try testing.expectEqual(
        Plan{ .route = 1 },
        step(&state, .{ .finish = .{ .node = a, .outcome = .completed } }),
    );
    try testing.expectEqual(
        Plan.admit,
        step(&state, .{ .deliver = .{ .node = a, .known = false } }),
    );
    try testing.expectEqual(Plan{ .route = 1 }, step(&state, .{ .recover = a }));
    try testing.expectEqual(
        Plan.existing,
        step(&state, .{ .deliver = .{ .node = a, .known = true } }),
    );
    try testing.expectEqual(Plan.none, step(&state, .{ .routed = .{ .node = a, .revision = 1 } }));
    try testing.expectEqual(Plan.none, step(&state, .{ .recover = a }));
    try testing.expectEqual(
        Plan{ .refused = .busy },
        step(&state, .{ .deliver = .{ .node = a, .known = false } }),
    );
    // The root's completion goes to the host.
    try testing.expectEqual(
        Plan.none,
        step(&state, .{ .finish = .{ .node = 0, .outcome = .completed } }),
    );
}

test "only the host or a node the policy allows manages, and messages reach started open nodes" {
    // E4: under the default policy a sibling, a child managing its parent, and a node managing
    // itself are refused.
    var buffer: [6]Node = undefined;
    var state = testTree(&buffer, 6);
    const a = try child(&state, 0, 1);
    const b = try child(&state, 0, 1);
    const c = try child(&state, a, 0);
    try testing.expectEqual(
        Plan{ .refused = .unauthorized },
        step(&state, .{ .interrupt = .{ .caller = a, .node = b } }),
    );
    try testing.expectEqual(
        Plan{ .refused = .unauthorized },
        step(&state, .{ .close = .{ .caller = c, .node = a } }),
    );
    try testing.expectEqual(
        Plan{ .refused = .self },
        step(&state, .{ .interrupt = .{ .caller = a, .node = a } }),
    );
    try testing.expectEqual(
        Plan{ .refused = .unauthorized },
        step(&state, .{ .budget = .{ .caller = b, .node = c, .grant = 0 } }),
    );
    try testing.expectEqual(
        Plan.interrupt,
        step(&state, .{ .interrupt = .{ .caller = 0, .node = c } }),
    );
    const pending = step(&state, .{ .spawn = .{ .caller = b, .parent = b, .grant = 0 } }).created;
    try testing.expectEqual(
        Plan{ .refused = .not_started },
        step(&state, .{ .message = .{ .from = a, .to = pending } }),
    );
    try testing.expectEqual(Plan.close, step(&state, .{ .close = .{ .caller = host, .node = b } }));
    try testing.expectEqual(
        Plan{ .refused = .closing },
        step(&state, .{ .message = .{ .from = a, .to = b } }),
    );
    try testing.expectEqual(
        Plan{ .refused = .closing },
        step(&state, .{ .close = .{ .caller = 0, .node = b } }),
    );

    // A policy that lets siblings interrupt admits a sibling (1, 1) and a nephew (1, 2) but not
    // an uncle (2, 1), and still never the parent (1, 0), whatever its bounds.
    var kin_buffer: [6]Node = undefined;
    var kin = testTree(&kin_buffer, 6);
    kin.policy.interrupt = .{ .max_up = 1, .max_down = 2 };
    const x = try child(&kin, 0, 1);
    const y = try child(&kin, 0, 1);
    const z = try child(&kin, y, 0);
    try testing.expectEqual(
        Plan.interrupt,
        step(&kin, .{ .interrupt = .{ .caller = x, .node = z } }),
    );
    try testing.expectEqual(
        Plan.interrupt,
        step(&kin, .{ .interrupt = .{ .caller = x, .node = y } }),
    );
    try testing.expectEqual(
        Plan{ .refused = .unauthorized },
        step(&kin, .{ .interrupt = .{ .caller = z, .node = x } }),
    );
    try testing.expectEqual(
        Plan{ .refused = .unauthorized },
        step(&kin, .{ .interrupt = .{ .caller = z, .node = y } }),
    );
    try testing.expectEqual(
        Plan{ .refused = .unauthorized },
        step(&kin, .{ .close = .{ .caller = x, .node = y } }),
    );
    kin.policy.close = .{ .max_up = 255 };
    try testing.expectEqual(
        Plan{ .refused = .unauthorized },
        step(&kin, .{ .close = .{ .caller = z, .node = y } }),
    );
    try testing.expectEqual(
        Plan{ .refused = .unauthorized },
        step(&kin, .{ .close = .{ .caller = z, .node = 0 } }),
    );
}

test "a close stops leaves first and drops their unread messages" {
    // E5: a chain closes from the bottom, and a closed node holds nothing and gets no child.
    var buffer: [6]Node = undefined;
    var state = testTree(&buffer, 6);
    const a = try child(&state, 0, 3);
    const b = try child(&state, a, 1);
    const c = try child(&state, a, 1);
    try testing.expectEqual(Plan.admit, step(&state, .{ .message = .{ .from = 0, .to = a } }));
    try testing.expectEqual(Plan.admit, step(&state, .{ .message = .{ .from = 0, .to = c } }));
    try testing.expectEqual(Plan.close, step(&state, .{ .close = .{ .caller = 0, .node = a } }));
    try testing.expectEqual(Plan{ .stop = b }, step(&state, .stop_next));
    try testing.expectEqual(Plan{ .refused = .busy }, step(&state, .{ .stopped = a }));
    try testing.expectEqual(Plan{ .dropped = 0 }, step(&state, .{ .stopped = b }));
    try testing.expectEqual(Plan{ .stop = c }, step(&state, .stop_next));
    try testing.expectEqual(Plan{ .dropped = 1 }, step(&state, .{ .stopped = c }));
    try testing.expectEqual(Plan{ .stop = a }, step(&state, .stop_next));
    try testing.expectEqual(Plan{ .dropped = 1 }, step(&state, .{ .stopped = a }));
    try testing.expectEqual(Plan.none, step(&state, .stop_next));
    try testing.expectEqual(@as(u32, 0), state.nodes[a].unread);
    try testing.expectEqual(
        Plan{ .refused = .not_running },
        step(&state, .{ .spawn = .{ .caller = host, .parent = a, .grant = 0 } }),
    );
}

test "spending and grants stay within the budget, and a close returns the rest" {
    // E6: both sides of the budget for a spawn, a spend, and a new grant.
    var buffer: [4]Node = undefined;
    var state = testTree(&buffer, 5);
    try testing.expectEqual(
        Plan{ .refused = .over_budget },
        step(&state, .{ .spawn = .{ .caller = 0, .parent = 0, .grant = 6 } }),
    );
    const a = try child(&state, 0, 3);
    try testing.expectEqual(
        Plan{ .refused = .over_budget },
        step(&state, .{ .spend = .{ .node = 0, .units = 3 } }),
    );
    try testing.expectEqual(Plan.none, step(&state, .{ .spend = .{ .node = 0, .units = 2 } }));
    try testing.expectEqual(Plan.none, step(&state, .{ .spend = .{ .node = a, .units = 1 } }));
    try testing.expectEqual(
        Plan{ .refused = .over_budget },
        step(&state, .{ .budget = .{ .caller = 0, .node = a, .grant = 4 } }),
    );
    try testing.expectEqual(
        Plan{ .refused = .over_budget },
        step(&state, .{ .budget = .{ .caller = 0, .node = a, .grant = 0 } }),
    );
    try testing.expectEqual(
        Plan.none,
        step(&state, .{ .budget = .{ .caller = 0, .node = a, .grant = 2 } }),
    );
    try testing.expectEqual(@as(u64, 2), state.nodes[0].held);
    _ = step(&state, .{ .close = .{ .caller = host, .node = a } });
    _ = step(&state, .{ .stopped = a });
    try testing.expectEqual(@as(u64, 0), state.nodes[0].held);
    try testing.expectEqual(@as(u64, 3), state.nodes[0].spent);
}

test "concurrency is bounded per depth" {
    var buffer: [6]Node = undefined;
    var state = State.init(&buffer, .{ .max_depth = 2, .max_concurrent = 2 }, 6);
    const a = try child(&state, 0, 2);
    _ = try child(&state, 0, 1);
    try testing.expectEqual(
        Plan{ .refused = .capacity },
        step(&state, .{ .spawn = .{ .caller = 0, .parent = 0, .grant = 1 } }),
    );
    // Another depth has its own count.
    _ = try child(&state, a, 1);
    _ = step(&state, .{ .close = .{ .caller = host, .node = a } });
    try testing.expect(
        step(&state, .{ .spawn = .{ .caller = 0, .parent = 0, .grant = 1 } }) == .created,
    );
}

test "relation agrees with ancestor chains on every tree of up to seven nodes" {
    // Exhaustive over every parent array where each node's parent has a smaller id, the same
    // shape every table has. The expected value walks explicit ancestor lists, apart from
    // `relation`'s depth walk.
    var buffer: [7]Node = undefined;
    var trees: u32 = 0;
    for (1..8) |n| {
        var parents: [7]Id = @splat(0);
        while (true) {
            var state = State.init(buffer[0..n], .{}, 0);
            state.count = @intCast(n);
            for (1..n) |i| buffer[i] = .{
                .parent = parents[i],
                .depth = buffer[parents[i]].depth + 1,
            };
            trees += 1;
            for (0..n) |a| for (0..n) |b| {
                var chain_a: [7]Id = undefined;
                var chain_b: [7]Id = undefined;
                var la: u32 = 0;
                var lb: u32 = 0;
                var x: Id = @intCast(a);
                while (true) : (x = buffer[x].parent) {
                    chain_a[la] = x;
                    la += 1;
                    if (x == 0) break;
                }
                x = @intCast(b);
                while (true) : (x = buffer[x].parent) {
                    chain_b[lb] = x;
                    lb += 1;
                    if (x == 0) break;
                }
                // The common ancestor is the first of a's chain that b's chain holds.
                const up = for (chain_a[0..la], 0..) |y, k| {
                    if (std.mem.indexOfScalar(Id, chain_b[0..lb], y) != null) break k;
                } else unreachable;
                const down = std.mem.indexOfScalar(Id, chain_b[0..lb], chain_a[up]).?;
                const r = state.relation(@intCast(a), @intCast(b));
                try testing.expectEqual(up, r.up);
                try testing.expectEqual(down, r.down);
                try testing.expectEqual(
                    up == 0 and down > 0,
                    state.isAncestor(@intCast(a), @intCast(b)),
                );
            };
            // The next parent array, counting with parents[i] < i.
            var i: u32 = @intCast(n - 1);
            while (i >= 1) : (i -= 1) {
                parents[i] += 1;
                if (parents[i] < i) break;
                parents[i] = 0;
            }
            if (i == 0) break;
        }
    }
    // 1 + 1 + 2 + 6 + 24 + 120 + 720 recursive trees.
    try testing.expectEqual(874, trees);
}

test "every (state, event) pair in the reachable domain keeps the laws" {
    // Exhaustive over every state reachable in up to eight events from a root with a budget of
    // 2, max depth 2, and one unread at most, in a table of three, with at most one finished
    // revision each, and every event with ids 0..2 and the host, grants 0..1, units of 1, and a
    // list of two seqs, under the default policy and under one that allows every action up to
    // two steps up. The checks are the laws as properties of one step, written apart from
    // `step`'s rules.
    try testing.expectEqual(14_678, try walkDomain(.{}));
    const kin: Rule = .{ .max_up = 2 };
    try testing.expectEqual(
        14_678,
        try walkDomain(.{ .delegate = kin, .interrupt = kin, .close = kin, .budget = kin }),
    );
}

/// Walks every state the exhaustive test reaches under `policy`, checks each step, and returns
/// the number of states.
fn walkDomain(policy: Policy) !u32 {
    const callers = [_]Id{ 0, 1, 2, host };
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    const a = testing.allocator;
    for (callers) |c| for (0..3) |t| {
        const id: Id = @intCast(t);
        for (0..2) |g| try events.append(
            a,
            .{ .spawn = .{ .caller = c, .parent = id, .grant = g } },
        );
        try events.append(a, .{ .message = .{ .from = c, .to = id } });
        try events.append(a, .{ .close = .{ .caller = c, .node = id } });
        try events.append(a, .{ .interrupt = .{ .caller = c, .node = id } });
        try events.append(a, .{ .budget = .{ .caller = c, .node = id, .grant = 1 } });
    };
    for (0..3) |t| {
        const id: Id = @intCast(t);
        try events.append(a, .{ .start = id });
        try events.append(a, .{ .read = .{ .node = id, .pending = &.{ 5, 4 } } });
        try events.append(a, .{ .finish = .{ .node = id, .outcome = .completed } });
        try events.append(a, .{ .deliver = .{ .node = id, .known = false } });
        try events.append(a, .{ .deliver = .{ .node = id, .known = true } });
        try events.append(a, .{ .routed = .{ .node = id, .revision = 1 } });
        try events.append(a, .{ .recover = id });
        try events.append(a, .{ .spend = .{ .node = id, .units = 1 } });
        try events.append(a, .{ .stopped = id });
    }
    try events.append(a, .stop_next);

    // Breadth first, each distinct state once.
    const max_events = 8;
    const Key = struct { nodes: [3]Node, count: Id };
    var seen: std.AutoHashMap(Key, void) = .init(a);
    var levels: std.ArrayList(u8) = .empty;
    defer levels.deinit(a);
    defer seen.deinit();
    var frontier: std.ArrayList(Key) = .empty;
    defer frontier.deinit(a);
    var root: [3]Node = @splat(.{});
    _ = State.init(&root, .{}, 2);
    try frontier.append(a, .{ .nodes = root, .count = 1 });
    try levels.append(a, 0);
    try seen.put(frontier.items[0], {});
    var pairs: u32 = 0;
    var k: u32 = 0;
    while (k < frontier.items.len) : (k += 1) for (events.items) |event| {
        const key = frontier.items[k];
        var nodes = key.nodes;
        var before_nodes = key.nodes;
        const limits: Limits = .{ .max_depth = 2, .unread = 1 };
        var state: State = .{
            .nodes = &nodes,
            .count = key.count,
            .limits = limits,
            .policy = policy,
        };
        const before: State = .{
            .nodes = &before_nodes,
            .count = key.count,
            .limits = limits,
            .policy = policy,
        };
        const plan = step(&state, event);
        pairs += 1;
        try checkLaws(before, state, event, plan);
        const next: Key = .{ .nodes = nodes, .count = state.count };
        // Revisions are bounded at one, which keeps the domain finite.
        const bounded = for (nodes) |n| {
            if (n.revision > 1) break false;
        } else true;
        if (bounded and levels.items[k] < max_events and !seen.contains(next)) {
            try seen.put(next, {});
            try frontier.append(a, next);
            try levels.append(a, levels.items[k] + 1);
        }
    };
    try testing.expectEqual(frontier.items.len * events.items.len, pairs);
    return @intCast(frontier.items.len);
}

/// `(up, down)` from `a` to `b` by explicit ancestor lists, apart from `State.relation`.
fn kinship(state: State, a: Id, b: Id) struct { u32, u32 } {
    var chain_a: [8]Id = undefined;
    var chain_b: [8]Id = undefined;
    var la: u32 = 0;
    var lb: u32 = 0;
    var x = a;
    while (x != none) : (x = state.nodes[x].parent) {
        chain_a[la] = x;
        la += 1;
    }
    x = b;
    while (x != none) : (x = state.nodes[x].parent) {
        chain_b[lb] = x;
        lb += 1;
    }
    const up = for (chain_a[0..la], 0..) |y, k| {
        if (std.mem.indexOfScalar(Id, chain_b[0..lb], y) != null) break k;
    } else unreachable;
    const down = std.mem.indexOfScalar(Id, chain_b[0..lb], chain_a[up]).?;
    // Both index chains of at most eight ids.
    return .{ @intCast(up), @intCast(down) };
}

/// The laws as properties of one step, written apart from `step`'s rules.
fn checkLaws(before: State, after: State, event: Event, plan: Plan) !void {
    for (after.nodes[0..after.count], 0..) |n, i| {
        // E1: a parent is older than its child and one level up, within max_depth.
        if (i != 0) {
            try testing.expect(n.parent < i);
            try testing.expectEqual(after.nodes[n.parent].depth + 1, n.depth);
            try testing.expect(n.depth <= after.limits.max_depth);
            if (i < before.count) try testing.expectEqual(before.nodes[i].parent, n.parent);
        }
        // E2: unread is bounded.
        try testing.expect(n.unread <= after.limits.unread);
        // E5: a closed node has no live child and holds nothing.
        if (n.status == .closed) try testing.expect(n.unread == 0 and n.live == 0);
        // E6: spending and grants held stay within the grant.
        try testing.expect(n.spent + n.held <= n.grant);
    }
    // E1: ids only grow.
    try testing.expect(after.count >= before.count);
    // E3: a known key is never admitted.
    if (event == .deliver and event.deliver.known) try testing.expect(plan != .admit);
    // E4: management is accepted only from the host or a caller within the policy's bounds
    // for the action, at least one step down.
    const managed: ?struct { Id, Id, Rule } = switch (event) {
        .close => |e| .{ e.caller, e.node, before.policy.close },
        .interrupt => |e| .{ e.caller, e.node, before.policy.interrupt },
        .budget => |e| .{ e.caller, e.node, before.policy.budget },
        else => null,
    };
    if (managed) |m| if (plan != .refused and m[0] != host) {
        const k = kinship(before, m[0], m[1]);
        try testing.expect(k[0] <= m[2].max_up and k[1] >= 1 and k[1] <= m[2].max_down);
    };
    if (event == .message and plan == .admit) try testing.expect(
        before.nodes[event.message.to].status.started(),
    );
    // E5: a stop is offered only for a closing node with no live child.
    if (plan == .stop) try testing.expect(
        after.nodes[plan.stop].status == .closing and after.nodes[plan.stop].live == 0,
    );
    // A refused or ignored event changes nothing.
    if (plan == .refused or (plan == .none and event != .start and event != .routed and
        event != .spend and event != .budget and event != .finish))
    {
        try testing.expectEqual(before.count, after.count);
        for (before.nodes[0..before.count], after.nodes[0..before.count]) |x, y| try testing.expectEqual(x, y);
    }
}
