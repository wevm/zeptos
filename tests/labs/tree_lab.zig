//! Conformance lab for `src/core/tree.zig` against `specs/010-tree/tla/Tree.tla`.
//!
//! Usage: tree_lab <graph.dot> <MaxDepth> <Cap> <Budget> <Kin>
//!
//! Walks the real module along every edge of TLC's state graph (the shortest path to the edge's
//! source, then the edge) and along seeded random walks. The lab is the host: it keeps the
//! messages, the routes it carries, and the parent's journal keys, and rebuilds them from the
//! plans `step` returns. The model numbers nodes from 1 and the module from 0, and the model's
//! host is N + 1. After each step it compares the two through `refines`. At the end of each walk
//! it probes a copy of the module with the events the model has no edge for: a close, a message, a
//! spawn, a host spawn, and a spend from every caller to every node, a recovery, and the next stop,
//! and
//! requires the module to accept exactly when the model's action is enabled. A mismatch prints
//! the path and exits 1. Same mechanism as `inbox_lab.zig`. The model's `Kin` is the policy's
//! `max_up` for every action.
const std = @import("std");
const tree = @import("tree");
const graph = @import("graph");

/// The most nodes a config may have (`ASSUME N \in 2..5` in the model).
const max_n = 5;
/// The most messages a config may send (`ASSUME MaxMsgs \in 0..3`).
const max_msgs = 3;

const Msg = enum { unsent, queued, read, refused, dropped };
const Flight = enum { none, route, delivered };

var config: struct { max_depth: u8 = 0, cap: u32 = 0, budget: u64 = 0, kin: u8 = 0 } = .{};

/// The module's policy for the config's `Kin`.
fn policy() tree.Policy {
    const rule: tree.Rule = .{ .max_up = config.kin };
    return .{ .delegate = rule, .interrupt = rule, .close = rule, .budget = rule };
}

const Lab = struct {
    buffer: [max_n]tree.Node = undefined,
    state: tree.State = undefined,
    n: usize,
    flight: [max_n]Flight = @splat(.none),
    known: [max_n]u32 = @splat(0),
    admits: [max_n]u32 = @splat(0),
    to: [max_msgs]u32 = @splat(0),
    msg: [max_msgs]Msg = @splat(.unsent),
    last_read: [max_n]u32 = @splat(0),
    clock: u32 = 1,
    made: [max_n]u32 = @splat(0),
    bad_auth: bool = false,
    bad_msg: bool = false,
    side_close: bool = false,
    spends: u32 = 0,
    crashes: u32 = 0,

    fn init(lab: *Lab) void {
        lab.state = tree.State.init(
            lab.buffer[0..lab.n],
            .{ .max_depth = config.max_depth, .unread = config.cap },
            config.budget,
        );
        lab.state.policy = policy();
        lab.made[0] = 1;
    }

    /// The module's id for the model's node or caller `m`.
    fn id(lab: Lab, m: u32) tree.Id {
        return if (m == lab.n + 1) tree.host else m -% 1;
    }

    /// Applies one model action. Returns false when a plan contradicts the action.
    fn apply(lab: *Lab, label: []const u8) bool {
        const args = arguments(label);
        const a = lab.id(args[0]);
        const b = lab.id(args[1]);
        if (prefixed(label, "Spawn(") or prefixed(label, "HostSpawn(")) {
            const caller = if (prefixed(label, "HostSpawn(")) tree.host else a;
            const plan = tree.step(
                &lab.state,
                .{ .spawn = .{ .caller = caller, .parent = a, .grant = args[1] } },
            );
            if (plan != .created) return false;
            lab.made[plan.created] += 1;
            return true;
        }
        if (prefixed(label, "Start(")) return tree.step(&lab.state, .{ .start = a }) == .none;
        if (prefixed(label, "Send(")) {
            const s = lab.clock - 1;
            const started = lab.state.nodes[b].status == .running or
                lab.state.nodes[b].status == .completed;
            switch (tree.step(&lab.state, .{ .message = .{ .from = a, .to = b } })) {
                .admit => {
                    lab.msg[s] = .queued;
                    lab.bad_msg = lab.bad_msg or !started;
                },
                .refused => lab.msg[s] = .refused,
                else => return false,
            }
            lab.to[s] = args[1];
            lab.clock += 1;
            return true;
        }
        if (prefixed(label, "Read(")) {
            // Listed newest first, so a module that takes the first listed reads the wrong one.
            var seqs: [max_msgs]tree.Seq = undefined;
            var count: usize = 0;
            var s: usize = max_msgs;
            while (s > 0) : (s -= 1) if (lab.msg[s - 1] == .queued and lab.to[s - 1] == args[0]) {
                seqs[count] = s;
                count += 1;
            };
            const plan = tree.step(
                &lab.state,
                .{ .read = .{ .node = a, .pending = seqs[0..count] } },
            );
            if (plan != .take or plan.take == 0 or plan.take > max_msgs) return false;
            lab.msg[plan.take - 1] = .read;
            lab.last_read[a] = @intCast(plan.take);
            return true;
        }
        if (prefixed(label, "Finish(")) {
            if (!std.meta.eql(
                tree.step(&lab.state, .{ .finish = .{ .node = a, .outcome = .completed } }),
                tree.Plan{ .route = lab.state.nodes[a].revision },
            )) return false;
            if (lab.flight[a] != .delivered) lab.flight[a] = .route;
            return true;
        }
        if (prefixed(label, "Deliver(")) {
            switch (tree.step(&lab.state, .{ .deliver = .{ .node = a, .known = lab.known[a] == lab.state.nodes[a].revision } })) {
                .admit => lab.admits[a] += 1,
                .existing => {},
                else => return false,
            }
            lab.known[a] = lab.state.nodes[a].revision;
            lab.flight[a] = .delivered;
            return true;
        }
        if (prefixed(label, "Confirm(")) {
            lab.flight[a] = if (lab.known[a] < lab.state.nodes[a].revision) .route else .none;
            return tree.step(
                &lab.state,
                .{ .routed = .{ .node = a, .revision = lab.known[a] } },
            ) == .none;
        }
        if (std.mem.eql(u8, label, "Crash")) {
            lab.flight = @splat(.none);
            lab.crashes += 1;
            return true;
        }
        if (prefixed(label, "Recover(")) {
            lab.flight[a] = .route;
            return std.meta.eql(
                tree.step(&lab.state, .{ .recover = a }),
                tree.Plan{ .route = lab.state.nodes[a].revision },
            );
        }
        if (prefixed(label, "Close(")) {
            lab.bad_auth = lab.bad_auth or (a != tree.host and !allowed(lab.state, a, b));
            lab.side_close = lab.side_close or (a != tree.host and !lab.state.isAncestor(a, b));
            return tree.step(&lab.state, .{ .close = .{ .caller = a, .node = b } }) == .close;
        }
        if (prefixed(label, "Stop(")) {
            if (!std.meta.eql(
                tree.step(&lab.state, .stop_next),
                tree.Plan{ .stop = a },
            )) return false;
            var queued: u32 = 0;
            for (&lab.msg, lab.to) |*m, t| if (m.* == .queued and t == args[0]) {
                m.* = .dropped;
                queued += 1;
            };
            return std.meta.eql(
                tree.step(&lab.state, .{ .stopped = a }),
                tree.Plan{ .dropped = queued },
            );
        }
        if (prefixed(label, "Spend(")) {
            lab.spends += 1;
            return tree.step(&lab.state, .{ .spend = .{ .node = a, .units = 1 } }) == .none;
        }
        std.debug.panic("unmapped action {s}", .{label});
    }
};

fn prefixed(label: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, label, prefix);
}

/// The model's `Allowed(c, t)` over the module's table: at most `Kin` steps up from `c` to the
/// common ancestor and at least one down to `t`, by explicit ancestor walks.
fn allowed(state: tree.State, c: tree.Id, t: tree.Id) bool {
    if (c == t or state.isAncestor(t, c)) return false;
    var up: u8 = 0;
    var at = c;
    while (at != t and !state.isAncestor(at, t)) : (at = state.nodes[at].parent) up += 1;
    return up <= config.kin;
}

/// The numbers in a label such as `Close(1,3)`, 0 where there are none.
fn arguments(label: []const u8) [2]u32 {
    var out: [2]u32 = .{ 0, 0 };
    const open = std.mem.indexOfScalar(u8, label, '(') orelse return out;
    var parts = std.mem.splitScalar(u8, label[open + 1 .. label.len - 1], ',');
    var k: usize = 0;
    while (parts.next()) |part| : (k += 1) out[k] = std.fmt.parseInt(
        u32,
        std.mem.trim(u8, part, " "),
        10,
    ) catch std.debug.panic("bad label {s}", .{label});
    return out;
}

/// The model's `st` for the module's node `i`.
fn status(lab: Lab, i: usize) []const u8 {
    if (i >= lab.state.count) return "absent";
    return switch (lab.state.nodes[i].status) {
        .interrupted, .failed => unreachable,
        else => |s| @tagName(s),
    };
}

/// A module id as the model writes it: `none` is 0, every other id one more.
fn model(x: tree.Id) u32 {
    return if (x == tree.none) 0 else x + 1;
}

/// The refinement mapping: the module's table is `st`, `parent`, `depth`, `grant`, `spent`,
/// `held`, `rev`, `routed`, and `next`, and each node's unread count is the number of
/// its queued messages. Every other variable is the world the lab rebuilt from plans.
fn refines(lab: Lab, node: graph.Node) ?[]const u8 {
    for (0..lab.n) |i| {
        if (!std.mem.eql(u8, status(lab, i), graph.element(node.get("st"), i))) return "st";
        const n = if (i < lab.state.count) lab.state.nodes[i] else tree.Node{ .grant = 0 };
        if (i < lab.state.count) {
            if (model(n.parent) != tupleInt(node.get("parent"), i)) return "parent";
            if (n.depth != tupleInt(node.get("depth"), i)) return "depth";
        }
        if (n.grant != tupleInt(node.get("grant"), i)) return "grant";
        if (n.spent != tupleInt(node.get("spent"), i)) return "spent";
        if (n.held != tupleInt(node.get("held"), i)) return "held";
        if (n.revision != tupleInt(node.get("rev"), i)) return "rev";
        if (n.routed != tupleInt(node.get("routed"), i)) return "routed";
        var queued: u32 = 0;
        for (lab.msg, lab.to) |m, t| queued += @intFromBool(m == .queued and t == i + 1);
        if (n.unread != queued) return "unread";
        if (!std.mem.eql(
            u8,
            @tagName(lab.flight[i]),
            graph.element(node.get("flight"), i),
        )) return "flight";
        if (lab.known[i] != tupleInt(node.get("known"), i)) return "known";
        if (lab.admits[i] != tupleInt(node.get("admits"), i)) return "admits";
        if (lab.last_read[i] != tupleInt(node.get("lastRead"), i)) return "lastRead";
        if (lab.made[i] != tupleInt(node.get("made"), i)) return "made";
    }
    const msgs = graph.tupleLen(node.get("msg"));
    for (0..msgs) |s| {
        if (!std.mem.eql(u8, @tagName(lab.msg[s]), graph.element(node.get("msg"), s))) return "msg";
        if (lab.to[s] != tupleInt(node.get("to"), s)) return "to";
    }
    if (lab.state.count + 1 != node.int("next")) return "next";
    if (lab.clock != node.int("clock")) return "clock";
    if (lab.bad_auth != node.boolean("badAuth")) return "badAuth";
    if (lab.bad_msg != node.boolean("badMsg")) return "badMsg";
    if (lab.side_close != node.boolean("sideClose")) return "sideClose";
    if (lab.spends != node.int("spends")) return "spends";
    if (lab.crashes != node.int("crashes")) return "crashes";
    return null;
}

fn tupleInt(value: []const u8, k: usize) u32 {
    return std.fmt.parseInt(
        u32,
        graph.element(value, k),
        10,
    ) catch std.debug.panic("{s} is not a tuple of numbers", .{value});
}

/// The model's view of one state, read from the graph, for the probes.
const View = struct {
    node: graph.Node,
    n: usize,

    fn st(v: View, i: usize) []const u8 {
        return graph.element(v.node.get("st"), i);
    }

    fn is(v: View, i: usize, s: []const u8) bool {
        return std.mem.eql(u8, v.st(i), s);
    }

    fn open(v: View, i: usize) bool {
        return v.is(i, "pending") or v.is(i, "running") or v.is(i, "completed");
    }

    fn started(v: View, i: usize) bool {
        return v.is(i, "running") or v.is(i, "completed");
    }

    fn parent(v: View, i: usize) u32 {
        return tupleInt(v.node.get("parent"), i);
    }

    fn num(v: View, name: []const u8, i: usize) u32 {
        return tupleInt(v.node.get(name), i);
    }

    /// `Anc(a, b)` over module ids, walking the model's parents.
    fn anc(v: View, a: usize, b: usize) bool {
        var at = v.parent(b);
        while (at != 0) : (at = v.parent(at - 1)) if (at == a + 1) return true;
        return false;
    }

    /// `Allowed(c, t)` over module ids, from the model's parents and `Kin`.
    fn allowed(v: View, c: usize, t: usize) bool {
        if (c == t or v.anc(t, c)) return false;
        var up: u8 = 0;
        var at = c;
        while (at != t and !v.anc(at, t)) : (at = v.parent(at) - 1) up += 1;
        return up <= config.kin;
    }
};

/// Sends a copy of the module each event the model has no edge for, and requires it to accept
/// exactly when the model's action is enabled. Returns the event that failed.
fn probe(lab: Lab, node: graph.Node) ?[]const u8 {
    const v: View = .{ .node = node, .n = lab.n };
    var scratch: [max_n]tree.Node = undefined;
    const fresh = struct {
        fn copy(l: Lab, buf: *[max_n]tree.Node) tree.State {
            @memcpy(buf[0..l.n], l.buffer[0..l.n]);
            return .{
                .nodes = buf[0..l.n],
                .count = l.state.count,
                .limits = l.state.limits,
                .policy = l.state.policy,
            };
        }
    };
    for (0..lab.n) |c| for (0..lab.n) |t| {
        const ci: tree.Id = @intCast(c);
        const ti: tree.Id = @intCast(t);
        const running = v.is(c, "running");
        // E4, E5: a close from a running node the policy allows, of an open child.
        if (t != 0) {
            var copy = fresh.copy(lab, &scratch);
            const plan = tree.step(&copy, .{ .close = .{ .caller = ci, .node = ti } });
            const enabled = running and c != t and v.open(t) and v.allowed(c, t);
            if ((plan == .close) != enabled) return "close";
        }
        // E2, E4: a message from a running node to another started node below the cap.
        if (running) {
            var copy = fresh.copy(lab, &scratch);
            const plan = tree.step(&copy, .{ .message = .{ .from = ci, .to = ti } });
            const enabled = c != t and v.started(t) and lab.state.nodes[t].unread < config.cap;
            if ((plan == .admit) != enabled) return "message";
        }
    };
    for (0..lab.n) |i| {
        const ii: tree.Id = @intCast(i);
        // E4: the host closes any open child.
        if (i != 0) {
            var copy = fresh.copy(lab, &scratch);
            if ((tree.step(
                &copy,
                .{ .close = .{ .caller = tree.host, .node = ii } },
            ) == .close) != v.open(i)) return "host close";
        }
        // E1, E6: a spawn of one unit from a running node, within depth, budget, and the table.
        if (v.is(i, "running")) {
            var copy = fresh.copy(lab, &scratch);
            const plan = tree.step(
                &copy,
                .{ .spawn = .{ .caller = ii, .parent = ii, .grant = 1 } },
            );
            const enabled = v.num(
                "depth",
                i,
            ) < config.max_depth and v.num(
                "spent",
                i,
            ) + v.num("held", i) + 1 <= v.num("grant", i) and node.int("next") <= lab.n;
            if ((plan == .created) != enabled) return "spawn";
            // E6: a spend of one unit within what the node neither spent nor granted.
            var again = fresh.copy(lab, &scratch);
            const spend = tree.step(&again, .{ .spend = .{ .node = ii, .units = 1 } });
            if ((spend == .none) != (v.num(
                "spent",
                i,
            ) + v.num("held", i) < v.num("grant", i))) return "spend";
        }
        // D-10, E1, E5, E6: a host spawn of one unit for a started node, within depth, budget,
        // and the table.
        {
            var copy = fresh.copy(lab, &scratch);
            const plan = tree.step(
                &copy,
                .{ .spawn = .{ .caller = tree.host, .parent = ii, .grant = 1 } },
            );
            const enabled = v.started(
                i,
            ) and v.num(
                "depth",
                i,
            ) < config.max_depth and v.num(
                "spent",
                i,
            ) + v.num("held", i) + 1 <= v.num("grant", i) and node.int("next") <= lab.n;
            if ((plan == .created) != enabled) return "host spawn";
        }
        // E3: a recovery routes exactly the unconfirmed revisions.
        {
            var copy = fresh.copy(lab, &scratch);
            const plan = tree.step(&copy, .{ .recover = ii });
            if ((plan == .route) != (i != 0 and v.num(
                "routed",
                i,
            ) < v.num("rev", i))) return "recover";
        }
    }
    // E5: the next stop is the lowest closing node with no child that is not closed.
    var want: ?tree.Id = null;
    for (0..lab.n) |i| {
        if (!v.is(i, "closing")) continue;
        const leaf = for (0..lab.n) |j| {
            if (v.parent(j) == i + 1 and !v.is(j, "absent") and !v.is(j, "closed")) break false;
        } else true;
        if (leaf) {
            want = @intCast(i);
            break;
        }
    }
    var copy = fresh.copy(lab, &scratch);
    const plan = tree.step(&copy, .stop_next);
    if (want) |w| {
        if (!std.meta.eql(plan, tree.Plan{ .stop = w })) return "stop_next";
    } else if (plan != .none) return "stop_next";
    return null;
}

const Failure = error{Mismatch};

fn replay(g: graph.Graph, path: []const usize) Failure!void {
    const first = g.nodes[g.initials[0]];
    var lab: Lab = .{ .n = graph.tupleLen(first.get("st")) };
    lab.init();
    if (refines(lab, first)) |field| return report(g, path, 0, field, lab);
    for (path, 1..) |e, i| {
        const edge = g.edges[e];
        if (!lab.apply(edge.label)) return report(g, path, i, "plan", lab);
        if (refines(lab, g.nodes[edge.to])) |field| return report(g, path, i, field, lab);
    }
    const last = if (path.len == 0) first else g.nodes[g.edges[path[path.len - 1]].to];
    if (probe(lab, last)) |event| return report(g, path, path.len, event, lab);
}

fn report(g: graph.Graph, path: []const usize, at: usize, field: []const u8, lab: Lab) Failure {
    std.debug.print("MISMATCH on {s} after {d} steps:", .{ field, at });
    for (path[0..at]) |e| std.debug.print(" {s}", .{g.edges[e].label});
    std.debug.print("\n", .{});
    for (0..lab.state.count) |i| std.debug.print(
        "  module node {d}: {any}\n",
        .{ i, lab.state.nodes[i] },
    );
    std.debug.print("  module msgs: {any} to {any}\n", .{ lab.msg, lab.to });
    if (at > 0) {
        const node = g.nodes[g.edges[path[at - 1]].to];
        for (node.vars) |x| std.debug.print("  model {s} = {s}\n", .{ x.name, x.value });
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
    if (args.len != 6) {
        std.debug.print("usage: tree_lab <graph.dot> <MaxDepth> <Cap> <Budget> <Kin>\n", .{});
        std.process.exit(2);
    }
    config = .{
        .max_depth = try std.fmt.parseInt(u8, args[2], 10),
        .cap = try std.fmt.parseInt(u32, args[3], 10),
        .budget = try std.fmt.parseInt(u64, args[4], 10),
        .kin = try std.fmt.parseInt(u8, args[5], 10),
    };
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 31));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1) return error.OneInitialState;
    if (graph.tupleLen(g.nodes[g.initials[0]].get("st")) > max_n) return error.TooManyNodes;
    if (graph.tupleLen(g.nodes[g.initials[0]].get("msg")) > max_msgs) return error.TooManyMessages;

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
    var rng: std.Random.DefaultPrng = .init(20261119);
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
