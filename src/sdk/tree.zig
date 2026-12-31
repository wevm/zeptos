//! A snapshot of a session's agent tree, with kinship (`specs/010-tree`, the tree section of the
//! spec): every node and its parent at one moment, and the queries derived from `parent` alone. The
//! TypeScript package's `session.tree()` returns the same nodes, with `Tree.relation` and
//! `Tree.relatives` as module functions.
const std = @import("std");
const core = @import("core");
const host = @import("host");

pub const Tree = struct {
    arena: std.heap.ArenaAllocator,
    /// Every node in id order, the root (id 0) first.
    nodes: []const Node,
    /// The core's records, in the same order, which `relation` walks.
    records: []core.tree.Node,

    /// The seven agent statuses.
    pub const Status = core.tree.Status;
    pub const Mode = @FieldType(host.tree.Tree.ChildOptions, "mode");
    pub const Recipient = host.tree.Tree.Target;
    pub const Completion = host.tree.Tree.Completion;

    pub const Node = struct {
        /// The node's id. The root is 0, and an id is never handed out twice.
        id: u32,
        /// The durable session id of this node, independent of the tree's numeric ids.
        session_id: []const u8,
        /// The node's parent, or null for the root.
        parent_id: ?u32,
        /// The root's depth is 0, and a child's is its parent's plus one.
        depth: u8,
        status: Status,
        mode: Mode,
        /// The initial prompt, empty for the root.
        prompt: []const u8,
        /// The id of the provider the node runs on.
        provider: []const u8,
        model: []const u8,
        harness: Harness,
        /// Which of the session's `agent_labels` the agent that started the node gave it, or null.
        label: ?[]const u8 = null,

        pub const Harness = @import("session.zig").Session.Harness;
    };

    /// How `b` is related to `a`: the steps up from `a` to their lowest common ancestor, then down
    /// to `b`. A parent is (1, 0), a child (0, 1), a sibling (1, 1), an uncle (2, 1), and a cousin
    /// (2, 2).
    pub const Relation = struct { up: u8, down: u8 };

    /// The host's policy over kinship: a `Rule` per management action (`specs/010-tree/README.md`,
    /// amended E4).
    pub const Policy = core.tree.Policy;
    /// Callers at most `max_up` steps up to the common ancestor and between 1 and `max_down`
    /// steps down from it to the target.
    pub const Rule = core.tree.Rule;

    pub fn deinit(self: *Tree) void {
        self.arena.deinit();
    }

    /// How node `b` is related to node `a`, or null when either id is not in the snapshot.
    pub fn relation(self: *const Tree, a: u32, b: u32) ?Relation {
        // A snapshot keeps one record for each node it lists.
        std.debug.assert(self.nodes.len == self.records.len);
        if (a >= self.nodes.len or b >= self.nodes.len) return null;
        const state: core.tree.State = .{
            .nodes = self.records,
            .count = @intCast(self.records.len),
        };
        const r = state.relation(a, b);
        return .{ .up = r.up, .down = r.down };
    }

    /// The ids of the nodes at relation (`up`, `down`) from `of`, in id order, owned by `gpa`.
    /// Siblings are (1, 1), uncles (2, 1), and cousins (2, 2).
    pub fn relatives(
        self: *const Tree,
        gpa: std.mem.Allocator,
        of: u32,
        up: u8,
        down: u8,
    ) error{OutOfMemory}![]u32 {
        std.debug.assert(self.nodes.len == self.records.len);
        var ids: std.ArrayList(u32) = .empty;
        errdefer ids.deinit(gpa);
        for (self.nodes) |n| {
            const r = self.relation(of, n.id) orelse continue;
            if (r.up == up and r.down == down) try ids.append(gpa, n.id);
        }
        return ids.toOwnedSlice(gpa);
    }

    /// What the tree's records leave to the root's session.
    pub const Root = struct {
        /// What the root runs on now, which a switch changes.
        provider: []const u8,
        model: []const u8,
        /// The provider the root opened on, which its agents keep through a switch.
        opened: []const u8,
    };

    /// The node that `info` describes. Its slices are `info`'s and `root`'s.
    pub fn nodeOf(info: host.tree.Tree.Info, root: Root) Node {
        std.debug.assert(root.provider.len > 0);
        std.debug.assert(root.opened.len > 0);
        const inherited = if (info.id == 0) root.provider else root.opened;
        return .{
            .id = info.id,
            .session_id = info.session,
            .parent_id = if (info.node.parent == core.tree.none) null else info.node.parent,
            .depth = info.node.depth,
            .status = info.node.status,
            .mode = info.mode,
            .prompt = info.prompt,
            .provider = if (info.provider.len == 0) inherited else info.provider,
            .model = if (info.id == 0) root.model else info.model,
            .harness = switch (info.harness) {
                inline else => |named| @field(Node.Harness, @tagName(named)),
            },
            .label = if (info.label.len == 0) null else info.label,
        };
    }

    /// Copies `agents`' table and `root` at this moment.
    pub fn snapshot(
        gpa: std.mem.Allocator,
        agents: *host.tree.Tree,
        root: Root,
    ) error{OutOfMemory}!Tree {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const infos = try agents.snapshot(a);
        // The root, node 0, is always in the tree.
        std.debug.assert(infos.len >= 1);
        const nodes = try a.alloc(Node, infos.len);
        const records = try a.alloc(core.tree.Node, infos.len);
        // A session can switch its model while the caller still holds the tree.
        const held: Root = .{
            .provider = try a.dupe(u8, root.provider),
            .model = try a.dupe(u8, root.model),
            .opened = try a.dupe(u8, root.opened),
        };
        for (infos, nodes, records) |info, *n, *r| {
            r.* = info.node;
            n.* = nodeOf(info, held);
            if (n.parent_id) |parent| std.debug.assert(parent < infos.len);
        }
        return .{ .arena = arena, .nodes = nodes, .records = records };
    }
};
