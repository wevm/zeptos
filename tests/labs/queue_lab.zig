//! Conformance lab for `src/core/queue.zig` against `specs/004-queue/tla/Queue.tla`.
//!
//! Usage: queue_lab <graph.dot> <Cap> <MaxSteps> <MaxSteers>
//!
//! Walks the real module along every edge of TLC's state graph (the shortest path to the edge's
//! source, then the edge) and along seeded random walks, and after each step compares the
//! module's state with the model's through `refines`. At every state it also sends each event the
//! model has no edge for, such as a send into a full queue or a resend of a known id, to a copy
//! of the module, and requires a refusal that changes nothing. The last three arguments are the
//! config's `Cap`, `MaxSteps`, and `MaxSteers`. A mismatch prints the path and exits 1. Same mechanism as
//! `retry_lab.zig`.
const std = @import("std");
const queue = @import("queue");
const graph = @import("graph");

/// The most requests a config the lab walks has. The model allows 8.
const max_n = 4;

/// The model's `state` values, in `States` order.
const Status = enum { absent, queued, running, completed, failed, cancelled };

/// What the lab keeps beside the module: the world the model records, rebuilt from events and the
/// plans `step` returns, since the engine acts on plans and nothing else. Index 0 is request 1.
const Lab = struct {
    state: queue.State,
    status: [max_n]Status = @splat(.absent),
    rank: [max_n]u32 = @splat(0),
    clock: u32 = 1,
    steps: u32 = 0,
    into: [max_n]u32 = @splat(0),
    reads: [max_n]u32 = @splat(0),
    withdrawn: [max_n]bool = @splat(false),
    slotless: bool = false,

    fn init() Lab {
        return .{ .state = .{ .limit = config_cap, .steer_limit = config_max_steers } };
    }

    /// Applies one model action. Returns false when a plan contradicts the action.
    fn apply(lab: *Lab, label: []const u8) bool {
        if (std.mem.eql(u8, label, "Idle")) return true;
        if (argument(label, "Send(")) |i| {
            if (queue.step(&lab.state, .{ .send = .{ .id = i } }) != .none) return false;
            lab.status[i - 1] = .queued;
            lab.rank[i - 1] = lab.clock;
            lab.clock += 1;
            return true;
        }
        if (argument(label, "SendSteer(")) |i| {
            const running = lab.state.running;
            const full = lab.state.queued == lab.state.limit;
            const sent: queue.Sent = .{ .id = i, .steer = true };
            if (queue.step(&lab.state, .{ .send = sent }) != .steered) return false;
            lab.status[i - 1] = .cancelled;
            lab.rank[i - 1] = lab.clock;
            lab.clock += 1;
            lab.into[i - 1] = running;
            lab.slotless = lab.slotless or full;
            return true;
        }
        if (argument(label, "Steer(")) |i| {
            const running = lab.state.running;
            if (queue.step(&lab.state, .{ .steer = i }) != .steered) return false;
            lab.status[i - 1] = .cancelled;
            lab.into[i - 1] = running;
            return true;
        }
        if (argument(label, "MoveUp(")) |i| {
            const s = lab.state;
            const at = std.mem.indexOfScalar(queue.Id, s.queue[0..s.queued], i) orelse return false;
            if (at == 0) return false;
            const ahead = s.queue[at - 1];
            if (queue.step(&lab.state, .{ .move = .{ .id = i, .before = ahead } }) != .none) return false;
            std.mem.swap(u32, &lab.rank[i - 1], &lab.rank[ahead - 1]);
            return true;
        }
        if (argument(label, "CancelQueued(")) |i| {
            if (queue.step(&lab.state, .{ .cancel = i }) != .dequeued) return false;
            lab.status[i - 1] = .cancelled;
            lab.withdrawn[i - 1] = true;
            return true;
        }
        if (std.mem.eql(u8, label, "Start")) {
            const plan = queue.step(&lab.state, .start);
            if (plan != .start) return false;
            lab.status[plan.start - 1] = .running;
            lab.reads[plan.start - 1] += 1;
            lab.steps = 1;
            return true;
        }
        if (std.mem.eql(u8, label, "Round")) {
            lab.call(queue.step(&lab.state, .next_call));
            return true;
        }
        if (std.mem.eql(u8, label, "Hold")) {
            const plan = queue.step(&lab.state, .hold);
            switch (plan) {
                .read => lab.call(plan),
                // The turn closes, and its end comes later.
                .complete => {},
                else => return false,
            }
            return true;
        }
        if (std.mem.eql(u8, label, "Extra")) {
            const plan = queue.step(&lab.state, .next_call);
            if (plan != .none) return false;
            lab.call(plan);
            return true;
        }
        if (std.mem.eql(u8, label, "End")) {
            lab.end(.completed);
            return true;
        }
        if (std.mem.eql(u8, label, "Fail")) {
            lab.end(.failed);
            return true;
        }
        if (std.mem.eql(u8, label, "Cancel")) {
            lab.end(.cancelled);
            return true;
        }
        std.debug.panic("unmapped action {s}", .{label});
    }

    /// The turn's next model call, which carries the steers the plan reads.
    fn call(lab: *Lab, plan: queue.Plan) void {
        if (plan == .read) for (plan.read) |id| {
            lab.reads[id - 1] += 1;
        };
        // The model stops counting at MaxSteps, since a turn has no step limit.
        if (lab.steps < config_max_steps) lab.steps += 1;
    }

    fn end(lab: *Lab, outcome: queue.Outcome) void {
        const running = lab.state.running;
        _ = queue.step(&lab.state, .{ .end = outcome });
        lab.status[running - 1] = switch (outcome) {
            .completed => .completed,
            .failed => .failed,
            .cancelled => .cancelled,
        };
        lab.steps = 0;
    }
};

/// The id in a label such as `Send(2)`, or null for another action.
fn argument(label: []const u8, prefix: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, label, prefix)) return null;
    return std.fmt.parseInt(
        u32,
        label[prefix.len .. label.len - 1],
        10,
    ) catch std.debug.panic("bad label {s}", .{label});
}

/// The refinement mapping: the model's variables as a function of the module's state and the
/// world rebuilt from its plans. `queue`, `pending`, `taken`, `turn`, and `accepting` are the
/// module's own fields. `state`, `rank`, `clock`, `steps`, `into`, `reads`, `withdrawn`, and
/// `slotless` are rebuilt from events and plans. `stuck` is a planted defect of the model, FALSE in every config walked.
fn refines(lab: Lab, node: graph.Node) ?[]const u8 {
    const s = lab.state;
    const n = graph.tupleLen(node.get("state"));
    for (0..n) |k| {
        if (!std.mem.eql(
            u8,
            @tagName(lab.status[k]),
            graph.element(node.get("state"), k),
        )) return "state";
        if (lab.rank[k] != tupleInt(node.get("rank"), k)) return "rank";
        if (lab.into[k] != tupleInt(node.get("into"), k)) return "into";
        if (lab.reads[k] != tupleInt(node.get("reads"), k)) return "reads";
        if (lab.withdrawn[k] != std.mem.eql(
            u8,
            graph.element(node.get("withdrawn"), k),
            "TRUE",
        )) return "withdrawn";
    }
    if (!sameIds(s.queue[0..s.queued], node.get("queue"))) return "queue";
    if (!sameIds(s.steers[0..s.pending], node.get("pending"))) return "pending";
    const running: u32 = if (s.turn == .idle) 0 else s.running;
    if (running != node.int("turn")) return "turn";
    if ((s.turn == .accepting) != node.boolean("accepting")) return "accepting";
    if (lab.steps != node.int("steps")) return "steps";
    if (lab.clock != node.int("clock")) return "clock";
    if (s.taken != node.int("taken")) return "taken";
    if (lab.slotless != node.boolean("slotless")) return "slotless";
    if (node.boolean("stuck")) return "stuck";
    return null;
}

fn tupleInt(value: []const u8, k: usize) u32 {
    return std.fmt.parseInt(
        u32,
        graph.element(value, k),
        10,
    ) catch std.debug.panic("{s} is not a tuple of numbers", .{value});
}

fn sameIds(ids: []const queue.Id, value: []const u8) bool {
    if (ids.len != graph.tupleLen(value)) return false;
    for (ids, 0..) |id, k| if (id != tupleInt(value, k)) return false;
    return true;
}

/// Sends every event the model has no edge for in this state to a copy of the module, and
/// requires its refusal and an unchanged state. Returns the event that failed.
fn probe(lab: Lab, n: usize) ?[]const u8 {
    const s = lab.state;
    const model_start = s.turn == .idle and s.queued > 0;
    if (!model_start and !unchanged(s, .start, .none)) return "start";
    if (s.turn == .idle) {
        if (!unchanged(s, .next_call, .none)) return "next_call";
        if (!unchanged(s, .hold, .none)) return "hold";
        if (!unchanged(s, .{ .end = .failed }, .none)) return "end";
    }
    // Q5: a closing turn reads nothing more, and holding again does not end it.
    if (s.turn == .closing) {
        if (!unchanged(s, .next_call, .none)) return "next_call";
        if (!unchanged(s, .hold, .none)) return "hold";
    }
    for (1..n + 1) |i| {
        const id: queue.Id = @intCast(i);
        const status = lab.status[i - 1];
        const takes = s.turn == .accepting and s.taken < s.steer_limit;
        // Q7: a new id into a full queue, unless the running turn takes it as a steer.
        if (status == .absent and s.queued == s.limit) {
            if (!unchanged(s, .{ .send = .{ .id = id } }, .queue_full)) return "send";
            if (!takes and !unchanged(
                s,
                .{ .send = .{ .id = id, .steer = true } },
                .queue_full,
            )) return "send steer";
        }
        // Q2: a move to where the request already is changes nothing.
        if (status == .queued and
            !unchanged(s, .{ .move = .{ .id = id, .before = id } }, .none)) return "move";
        if (status == .queued and s.queue[s.queued - 1] == id and
            !unchanged(s, .{ .move = .{ .id = id, .before = null } }, .none)) return "move";
        // Q3: a known id, without a steer.
        if (status != .absent and !unchanged(
            s,
            .{ .resend = .{ .id = id } },
            .none,
        )) return "resend";
        if (status != .queued) {
            if (!unchanged(s, .{ .steer = id }, .not_queued)) return "steer";
            if (!unchanged(s, .{ .cancel = id }, .not_queued)) return "cancel";
            if (!unchanged(s, .{ .move = .{ .id = id, .before = null } }, .not_queued)) return "move";
            // Q2: a move before a request that is not queued is refused.
            if (s.queued > 0 and !unchanged(
                s,
                .{ .move = .{ .id = s.queue[0], .before = id } },
                .not_queued,
            )) return "move before";
        } else if (!takes) {
            // Q9: a turn that took `steer_limit` steers refuses as one that takes none.
            if (!unchanged(s, .{ .steer = id }, .not_running)) return "steer";
        }
    }
    return null;
}

fn unchanged(before: queue.State, event: queue.Event, want: std.meta.Tag(queue.Plan)) bool {
    var after = before;
    const plan = queue.step(&after, event);
    if (plan != want) return false;
    if (after.turn != before.turn or after.limit != before.limit) return false;
    if (after.turn != .idle and after.running != before.running) return false;
    if (!std.mem.eql(
        queue.Id,
        after.queue[0..after.queued],
        before.queue[0..before.queued],
    )) return false;
    return std.mem.eql(queue.Id, after.steers[0..after.pending], before.steers[0..before.pending]);
}

const Failure = error{Mismatch};

/// The config's `Cap`, `MaxSteps`, and `MaxSteers`, from the command line.
var config_cap: u8 = 0;
var config_max_steps: u32 = 0;
var config_max_steers: u8 = 0;

fn replay(g: graph.Graph, path: []const usize) Failure!void {
    var lab = Lab.init();
    const first = g.nodes[g.initials[0]];
    const n = graph.tupleLen(first.get("state"));
    if (refines(lab, first)) |field| return report(g, path, 0, field, lab);
    for (path, 1..) |e, i| {
        const edge = g.edges[e];
        if (!lab.apply(edge.label)) return report(g, path, i, "plan", lab);
        if (refines(lab, g.nodes[edge.to])) |field| return report(g, path, i, field, lab);
        if (probe(lab, n)) |event| return report(g, path, i, event, lab);
    }
}

fn report(g: graph.Graph, path: []const usize, at: usize, field: []const u8, lab: Lab) Failure {
    std.debug.print("MISMATCH on {s} after {d} steps:", .{ field, at });
    for (path[0..at]) |e| std.debug.print(" {s}", .{g.edges[e].label});
    const s = lab.state;
    std.debug.print(
        "\n  module: turn={s} running={d} queue={any} pending={any}\n",
        .{ @tagName(s.turn), s.running, s.queue[0..s.queued], s.steers[0..s.pending] },
    );
    if (at > 0) {
        const node = g.nodes[g.edges[path[at - 1]].to];
        std.debug.print(
            "  model:  state={s} turn={s} queue={s} pending={s} reads={s}\n",
            .{
                node.get("state"),
                node.get("turn"),
                node.get("queue"),
                node.get("pending"),
                node.get("reads"),
            },
        );
    }
    return error.Mismatch;
}

/// The shortest path from the initial state to `target`, written into `out`.
fn pathInto(
    g: graph.Graph,
    out: *std.ArrayList(usize),
    arena: std.mem.Allocator,
    target: usize,
) !void {
    out.clearRetainingCapacity();
    var at = target;
    while (g.parent[at]) |e| : (at = g.edges[e].from) try out.append(arena, e);
    if (!g.nodes[at].initial) return error.Unreachable;
    std.mem.reverse(usize, out.items);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5) {
        std.debug.print("usage: queue_lab <graph.dot> <Cap> <MaxSteps> <MaxSteers>\n", .{});
        std.process.exit(2);
    }
    config_cap = try std.fmt.parseInt(u8, args[2], 10);
    config_max_steps = try std.fmt.parseInt(u32, args[3], 10);
    config_max_steers = try std.fmt.parseInt(u8, args[4], 10);
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 30));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1) return error.OneInitialState;
    if (graph.tupleLen(g.nodes[g.initials[0]].get("state")) > max_n) return error.TooManyRequests;

    // Every edge, by the shortest path to its source.
    var walked: usize = 0;
    var path: std.ArrayList(usize) = .empty;
    for (g.edges, 0..) |edge, e| {
        try pathInto(g, &path, arena, edge.from);
        try path.append(arena, e);
        replay(g, path.items) catch std.process.exit(1);
        walked += 1;
    }

    // Seeded random walks, preferring edges taken less often.
    var rng: std.Random.DefaultPrng = .init(20261118);
    const random = rng.random();
    const taken = try arena.alloc(u32, g.edges.len);
    @memset(taken, 0);
    var walks: usize = 0;
    while (walks < 1000) : (walks += 1) {
        path.clearRetainingCapacity();
        var at = g.initials[0];
        for (0..60) |_| {
            const out = g.outgoing[at];
            if (out.len == 0) break;
            var total: f64 = 0;
            for (out) |e| total += 1.0 / @as(f64, @floatFromInt(1 + taken[e]));
            var pick = random.float(f64) * total;
            const chosen = for (out) |e| {
                pick -= 1.0 / @as(f64, @floatFromInt(1 + taken[e]));
                if (pick <= 0) break e;
            } else out[out.len - 1];
            taken[chosen] += 1;
            try path.append(arena, chosen);
            at = g.edges[chosen].to;
        }
        replay(g, path.items) catch std.process.exit(1);
    }
    std.debug.print(
        "conformance: {d} states, {d} edges walked, {d} random walks of up to 60 steps\n",
        .{ g.nodes.len, walked, walks },
    );
}
