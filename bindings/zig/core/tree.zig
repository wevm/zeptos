//! The table of an agent tree as the host reads it: ids, statuses, nodes and the policy. `src/core/tree` decides,
//! behind the C library (`bindings/zig/tree.zig`).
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

/// How `b` is related to `a`: the steps up from `a` to their lowest common ancestor, then down to `b`. A parent
/// is (1, 0), a child (0, 1), a sibling (1, 1), an uncle (2, 1), a cousin (2, 2). Both nodes exist.
pub fn relation(nodes: []const Node, a: Id, b: Id) struct { up: u8, down: u8 } {
    const da = nodes[a].depth;
    const db = nodes[b].depth;
    var x = a;
    var y = b;
    while (nodes[x].depth > nodes[y].depth) x = nodes[x].parent;
    while (nodes[y].depth > nodes[x].depth) y = nodes[y].parent;
    while (x != y) {
        x = nodes[x].parent;
        y = nodes[y].parent;
    }
    const d = nodes[x].depth;
    return .{ .up = da - d, .down = db - d };
}
