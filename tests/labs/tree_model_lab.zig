//! Differential test of `src/core/tree.zig` against the executable model in
//! `specs/010-tree/lean/Tree.lean`, whose laws hold for every shape, policy and limit.
//!
//! Usage: tree_model_lab LEAN Tree.lean
//!
//! The cases are 2,000 seeded runs of 80 events. A run draws its limits, its policy and its budget,
//! and one in eight budgets is the largest `u64`. Runs reach depth 6, tables of 12 nodes and every
//! refusal. Half of the callers are agents, and the ids reach past the table.
const std = @import("std");
const tree = @import("tree");
const lean = @import("lean");

const max_nodes = 12;

const Run = struct {
    random: std.Random,
    state: *tree.State,
    cases: *std.Io.Writer,
    expected: *std.Io.Writer,
    seen: *Seen,

    /// An id from the table, or one past it.
    fn id(self: Run) tree.Id {
        return self.random.uintAtMost(tree.Id, self.state.count);
    }

    fn caller(self: Run) tree.Id {
        return if (self.random.boolean()) tree.host else self.id();
    }

    /// An amount near what the node `of` has left, zero, or the most there is.
    fn units(self: Run, of: tree.Id) u64 {
        const node = self.state.get(of) orelse return 1;
        const left = node.grant - node.spent - node.held;
        return switch (self.random.uintLessThan(u32, 8)) {
            0 => std.math.maxInt(u64),
            1 => left +| 1,
            2 => left,
            3 => 0,
            else => left / (1 + self.random.uintLessThan(u64, 4)),
        };
    }

    /// A node in one of `statuses`, or any id.
    fn find(self: Run, statuses: []const tree.Status) tree.Id {
        const start = self.random.uintLessThan(tree.Id, self.state.count);
        for (0..self.state.count) |k| {
            const at: tree.Id = @intCast((start + k) % self.state.count);
            if (std.mem.indexOfScalar(tree.Status, statuses, self.state.nodes[at].status) != null) return at;
        }
        return self.id();
    }

    fn event(self: Run, pending: *[3]tree.Seq) tree.Event {
        const started = [_]tree.Status{ .running, .completed, .interrupted, .failed };
        return switch (self.random.uintLessThan(u32, 24)) {
            0...3 => spawn: {
                const parent = self.find(&started);
                break :spawn .{ .spawn = .{
                    .caller = if (self.random.uintLessThan(u32, 4) == 0) self.caller() else parent,
                    .parent = parent,
                    .grant = self.units(parent),
                } };
            },
            4...6 => .{ .start = self.find(&.{.pending}) },
            7...8 => .{ .message = .{ .from = self.caller(), .to = self.id() } },
            9...10 => read: {
                const len = self.random.uintAtMost(u32, pending.len);
                for (pending) |*seq| seq.* = self.random.uintLessThan(tree.Seq, 9);
                break :read .{ .read = .{ .node = self.id(), .pending = pending[0..len] } };
            },
            11...12 => .{ .finish = .{
                .node = self.find(&.{.running}),
                .outcome = self.random.enumValue(tree.Outcome),
            } },
            13 => .{ .deliver = .{
                .node = self.find(&.{ .completed, .failed, .interrupted }),
                .known = self.random.boolean(),
            } },
            14 => .{ .routed = .{
                .node = self.find(&started),
                .revision = self.random.uintAtMost(u32, 4),
            } },
            15 => .{ .recover = self.id() },
            16 => spend: {
                const node = self.find(&.{.running});
                break :spend .{ .spend = .{ .node = node, .units = self.units(node) } };
            },
            17...18 => budget: {
                const node = self.id();
                const parent = if (self.state.get(node)) |n| n.parent else node;
                const grant = self.units(if (self.random.boolean()) node else parent);
                break :budget .{ .budget = .{ .caller = self.caller(), .node = node, .grant = grant } };
            },
            19 => .{ .interrupt = .{ .caller = self.caller(), .node = self.id() } },
            // A close of the root ends the run, so most closes name another node.
            20 => .{ .close = .{
                .caller = self.caller(),
                .node = @max(self.id(), self.random.uintAtMost(tree.Id, 1)),
            } },
            21...22 => .{ .stopped = self.find(&.{.closing}) },
            else => .stop_next,
        };
    }

    fn step(self: Run) !void {
        if (self.random.uintLessThan(u32, 20) == 0) return self.park();
        var pending: [3]tree.Seq = undefined;
        const chosen = self.event(&pending);
        try writeEvent(self.cases, chosen);
        var before: [max_nodes]tree.Node = undefined;
        const count = self.state.count;
        @memcpy(before[0..count], self.state.nodes[0..count]);

        const plan = tree.step(self.state, chosen);

        self.seen.add(plan);
        try writePlan(self.expected, plan);
        for (self.state.nodes[0..self.state.count], 0..) |n, i| {
            if (i < count and std.meta.eql(n, before[i])) continue;
            try self.expected.print(" {d}:{d},{d},{t},{d},{d},{d},{d},{d},{d},{d}", .{
                i,        if (n.parent == tree.none) 0 else n.parent,
                n.depth,  n.status,
                n.unread, n.live,
                n.grant,  n.spent,
                n.held,   n.revision,
                n.routed,
            });
        }
        try self.expected.writeByte(';');
    }

    /// The host parks a node and wakes it. `step` never does.
    fn park(self: Run) !void {
        const node = self.id();
        const parked = self.random.boolean();
        try self.cases.print(" park,{d},{d}", .{ node, @intFromBool(parked) });
        if (self.state.get(node)) |n| n.parked = parked;
        try self.expected.writeAll("parked;");
    }
};

/// The plans and refusals that the runs reached.
const Seen = struct {
    plans: std.EnumSet(std.meta.Tag(tree.Plan)) = .empty,
    refusals: std.EnumSet(tree.Refusal) = .empty,

    fn add(self: *Seen, plan: tree.Plan) void {
        self.plans.insert(plan);
        if (plan == .refused) self.refusals.insert(plan.refused);
    }
};

fn writeCaller(w: *std.Io.Writer, caller: tree.Id) !void {
    if (caller == tree.host) return w.writeByte('h');
    try w.print("{d}", .{caller});
}

fn writeEvent(w: *std.Io.Writer, event: tree.Event) !void {
    switch (event) {
        .spawn => |e| {
            try w.writeAll(" spawn,");
            try writeCaller(w, e.caller);
            try w.print(",{d},{d}", .{ e.parent, e.grant });
        },
        .message => |e| {
            try w.writeAll(" message,");
            try writeCaller(w, e.from);
            try w.print(",{d}", .{e.to});
        },
        .read => |e| {
            try w.print(" read,{d}", .{e.node});
            for (e.pending) |seq| try w.print(",{d}", .{seq});
        },
        .finish => |e| try w.print(" {t},{d}", .{ e.outcome, e.node }),
        .deliver => |e| try w.print(" deliver,{d},{d}", .{ e.node, @intFromBool(e.known) }),
        .routed => |e| try w.print(" routed,{d},{d}", .{ e.node, e.revision }),
        .spend => |e| try w.print(" spend,{d},{d}", .{ e.node, e.units }),
        .budget => |e| {
            try w.writeAll(" budget,");
            try writeCaller(w, e.caller);
            try w.print(",{d},{d}", .{ e.node, e.grant });
        },
        inline .interrupt, .close => |e| {
            try w.print(" {t},", .{event});
            try writeCaller(w, e.caller);
            try w.print(",{d}", .{e.node});
        },
        .stop_next => try w.writeAll(" stop"),
        .start, .recover, .stopped => |id| try w.print(" {t},{d}", .{ event, id }),
    }
}

fn writePlan(w: *std.Io.Writer, plan: tree.Plan) !void {
    switch (plan) {
        .refused => |why| try w.print("refused {t}", .{why}),
        .created, .stop, .route, .dropped => |n| try w.print("{t} {d}", .{ plan, n }),
        .take => |seq| try w.print("take {d}", .{seq}),
        else => try w.print("{t}", .{plan}),
    }
}

fn rule(random: std.Random) tree.Rule {
    return switch (random.uintLessThan(u32, 4)) {
        0, 1 => .{},
        2 => .{ .max_up = 255 },
        else => .{ .max_up = random.uintAtMost(u8, 3), .max_down = random.uintAtMost(u8, 3) },
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    var seen: Seen = .{};
    var rng: std.Random.DefaultPrng = .init(20261225);
    const random = rng.random();
    for (0..2000) |_| {
        var nodes: [max_nodes]tree.Node = @splat(.{});
        const slots = random.intRangeAtMost(u32, 1, max_nodes);
        const limits: tree.Limits = .{
            .max_depth = random.uintAtMost(u8, 6),
            .unread = random.uintAtMost(u32, 3),
            .max_concurrent = random.intRangeAtMost(u32, 1, 5),
        };
        const budget = if (random.uintLessThan(u32, 8) == 0) std.math.maxInt(u64) else random.uintAtMost(u64, 100);
        var state: tree.State = .init(nodes[0..slots], limits, budget);
        state.policy = .{
            .delegate = rule(random),
            .interrupt = rule(random),
            .close = rule(random),
            .budget = rule(random),
        };
        const p = state.policy;
        try cases.writer.print("{d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}", .{
            limits.max_depth,  limits.unread,       limits.max_concurrent, slots,                budget,
            p.delegate.max_up, p.delegate.max_down, p.interrupt.max_up,    p.interrupt.max_down, p.close.max_up,
            p.close.max_down,  p.budget.max_up,     p.budget.max_down,
        });
        const run: Run = .{
            .random = random,
            .state = &state,
            .cases = &cases.writer,
            .expected = &expected.writer,
            .seen = &seen,
        };
        for (0..80) |_| try run.step();
        try cases.writer.writeByte('\n');
        try expected.writer.writeByte('\n');
    }
    // A lab that never draws a refusal would not notice one that the core dropped.
    if (!seen.plans.eql(.full) or !seen.refusals.eql(.full)) {
        std.debug.print("the runs missed a plan or a refusal\n", .{});
        std.process.exit(1);
    }
    try model.compare(arena, init.io, .{ .cases = cases.written(), .expected = expected.written() });
}
