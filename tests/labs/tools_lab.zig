//! Conformance lab for `src/core/tools.zig` against `specs/002-tools/tla/Tools.tla`.
//!
//! Usage: tools_lab <graph.dot>
//!
//! Walks the real module along every edge of TLC's state graph (the shortest path from the
//! nearest initial state to the edge's source, then the edge) and along seeded random walks, and
//! after each step compares the module's state with the model's through `refines`. The graph has
//! one initial state per `parallel`, `gated` and `safe` choice, and each walk builds its reply
//! from the initial state it starts at. A mismatch prints the path and exits 1. Same mechanism as
//! `turn_lab.zig`.
const std = @import("std");
const tools = @import("tools");
const graph = @import("graph");

const max_calls = 4;

/// What the lab keeps beside the module: the reply, and the history the model records, rebuilt
/// from the plans `step` returns, since the engine acts on plans and nothing else.
const Lab = struct {
    calls: [max_calls]tools.Call,
    reply: tools.Reply,
    permits: [max_calls]u32 = @splat(0),
    runs: [max_calls]u32 = @splat(0),
    granted: [max_calls]bool = @splat(false),
    started_after_cancel: bool = false,
    /// The plan of the last step said the reply finished.
    announced: bool = false,

    /// The reply of an initial state. `lab.reply.calls` points into `lab.calls`, so a Lab must
    /// not move after this.
    fn init(lab: *Lab, node: graph.Node) void {
        const n = graph.tupleLen(node.get("gated"));
        std.debug.assert(n >= 1 and n <= max_calls);
        lab.* = .{ .calls = undefined, .reply = undefined };
        for (lab.calls[0..n], 0..) |*call, i| call.* = .{
            .gated = isTrue(graph.element(node.get("gated"), i)),
            .safe = isTrue(graph.element(node.get("safe"), i)),
        };
        lab.reply = .init(lab.calls[0..n], node.boolean("parallel"));
    }

    /// Applies one model action. `from` is the state the action leaves.
    fn apply(lab: *Lab, label: []const u8, from: graph.Node) void {
        const event = eventFor(label, from) orelse {
            lab.announced = false;
            return;
        };
        const cancelled_before = lab.reply.cancelled;
        const plan = tools.step(&lab.reply, event);
        var started = false;
        for (plan.started_begin..plan.started_end) |i| {
            started = true;
            const call = lab.reply.calls[i];
            switch (call.phase) {
                .permitting => lab.permits[i] += 1,
                .running => lab.runs[i] += 1,
                // Left waiting and was interrupted in the same step: it was asked or dispatched.
                .done => if (call.gated) {
                    lab.permits[i] += 1;
                } else {
                    lab.runs[i] += 1;
                },
                .waiting => {},
            }
        }
        if (plan.run) |i| {
            started = true;
            lab.runs[i] += 1;
            lab.granted[i] = true;
        }
        if (started and (cancelled_before or event == .cancel)) lab.started_after_cancel = true;
        lab.announced = plan.finished;
    }
};

fn isTrue(value: []const u8) bool {
    if (std.mem.eql(u8, value, "TRUE")) return true;
    if (std.mem.eql(u8, value, "FALSE")) return false;
    std.debug.panic("{s} is not a boolean", .{value});
}

/// The 0-based call index of a TLA call number.
fn callIndex(text: []const u8) u16 {
    const n = std.fmt.parseInt(u16, text, 10) catch std.debug.panic("bad call number {s}", .{text});
    std.debug.assert(n >= 1);
    return n - 1;
}

/// The arguments of `Name(a,b)`.
fn args(label: []const u8, name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, label, name) or label.len < name.len + 2) return null;
    if (label[name.len] != '(' or label[label.len - 1] != ')') return null;
    return label[name.len + 1 .. label.len - 1];
}

/// The event the module sees for one model action, or null for a world-only action. `Late(i)`
/// is a second run report for a call that is already done, which the module must ignore. Its
/// `ok` is the opposite of the outcome the call has, so a module that overwrites it shows.
/// `LatePermit(i)` is a second permit answer, the opposite of the first.
fn eventFor(label: []const u8, from: graph.Node) ?tools.Event {
    if (std.mem.eql(u8, label, "Start")) return .start;
    if (std.mem.eql(u8, label, "Cancel")) return .cancel;
    if (std.mem.eql(u8, label, "Done")) return null;
    if (args(label, "Permitted")) |a| {
        const comma = std.mem.indexOfScalar(
            u8,
            a,
            ',',
        ) orelse std.debug.panic("bad label {s}", .{label});
        return .{
            .permitted = .{ .index = callIndex(a[0..comma]), .allowed = isTrue(a[comma + 1 ..]) },
        };
    }
    if (args(label, "Ran")) |a| {
        const comma = std.mem.indexOfScalar(
            u8,
            a,
            ',',
        ) orelse std.debug.panic("bad label {s}", .{label});
        return .{ .ran = .{ .index = callIndex(a[0..comma]), .ok = isTrue(a[comma + 1 ..]) } };
    }
    if (args(label, "LatePermit")) |a| {
        const index = callIndex(a);
        const denied = std.mem.eql(u8, graph.element(from.get("outcome"), index), "denied");
        return .{ .permitted = .{ .index = index, .allowed = denied } };
    }
    if (args(label, "Late")) |a| {
        const index = callIndex(a);
        const outcome = graph.element(from.get("outcome"), index);
        return .{ .ran = .{ .index = index, .ok = !std.mem.eql(u8, outcome, "ok") } };
    }
    std.debug.panic("unmapped action {s}", .{label});
}

/// The refinement mapping: the model's variables as a function of the module's state and the
/// history rebuilt from its plans. `phase`, `outcome`, `started`, `cancelled` and `finished` are
/// the module's own fields. `permits`, `runs`, `granted` and `startedAfterCancel` are counted
/// from the plans. `announced` checks that a plan says finished exactly on the step that
/// finishes the reply.
fn refines(lab: Lab, node: graph.Node, finished_before: bool) ?[]const u8 {
    const reply = lab.reply;
    if (graph.tupleLen(node.get("phase")) != reply.calls.len) return "calls";
    for (reply.calls, 0..) |call, i| {
        if (!std.mem.eql(
            u8,
            @tagName(call.phase),
            graph.element(node.get("phase"), i),
        )) return "phase";
        if (!std.mem.eql(
            u8,
            @tagName(call.outcome),
            graph.element(node.get("outcome"), i),
        )) return "outcome";
        if (lab.permits[i] != parse(graph.element(node.get("permits"), i))) return "permits";
        if (lab.runs[i] != parse(graph.element(node.get("runs"), i))) return "runs";
        if (lab.granted[i] != isTrue(graph.element(node.get("granted"), i))) return "granted";
    }
    if (reply.started != node.boolean("started")) return "started";
    if (reply.cancelled != node.boolean("cancelled")) return "cancelled";
    if (reply.finished != node.boolean("finished")) return "finished";
    if (lab.started_after_cancel != node.boolean("startedAfterCancel")) return "startedAfterCancel";
    if (lab.announced != (node.boolean("finished") and !finished_before)) return "plan.finished";
    return null;
}

fn parse(value: []const u8) u32 {
    return std.fmt.parseInt(u32, value, 10) catch std.debug.panic("{s} is not a number", .{value});
}

const Failure = error{Mismatch};

fn replay(g: graph.Graph, start: usize, path: []const usize) Failure!void {
    var lab: Lab = undefined;
    lab.init(g.nodes[start]);
    if (refines(lab, g.nodes[start], false)) |field| return report(g, start, path, 0, field, lab);
    for (path, 1..) |e, i| {
        const edge = g.edges[e];
        lab.apply(edge.label, g.nodes[edge.from]);
        if (refines(
            lab,
            g.nodes[edge.to],
            g.nodes[edge.from].boolean("finished"),
        )) |field| return report(g, start, path, i, field, lab);
    }
}

fn report(
    g: graph.Graph,
    start: usize,
    path: []const usize,
    at: usize,
    field: []const u8,
    lab: Lab,
) Failure {
    const init = g.nodes[start];
    std.debug.print(
        "MISMATCH on {s} after {d} steps from parallel={s} gated={s} safe={s}:",
        .{ field, at, init.get("parallel"), init.get("gated"), init.get("safe") },
    );
    for (path[0..at]) |e| std.debug.print(" {s}", .{g.edges[e].label});
    std.debug.print("\n  module:", .{});
    for (lab.reply.calls, 0..) |call, i| std.debug.print(
        " {d}={s}/{s} p{d} r{d}",
        .{ i + 1, @tagName(call.phase), @tagName(call.outcome), lab.permits[i], lab.runs[i] },
    );
    std.debug.print(
        " started={} cancelled={} finished={} announced={}\n",
        .{ lab.reply.started, lab.reply.cancelled, lab.reply.finished, lab.announced },
    );
    if (at > 0) {
        const n = g.nodes[g.edges[path[at - 1]].to];
        std.debug.print(
            "  model:  phase={s} outcome={s} permits={s} runs={s} finished={s}\n",
            .{
                n.get("phase"),
                n.get("outcome"),
                n.get("permits"),
                n.get("runs"),
                n.get("finished"),
            },
        );
    }
    return error.Mismatch;
}

pub fn main(init: std.process.Init) !void {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    if (argv.len != 2) {
        std.debug.print("usage: tools_lab <graph.dot>\n", .{});
        std.process.exit(2);
    }
    const arena = init.arena.allocator();
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, argv[1], arena, .limited(256 << 20));
    const g = try graph.Graph.parse(arena, text);

    // Every edge, by the shortest path from the nearest initial state to its source.
    var walked: usize = 0;
    var path: std.ArrayList(usize) = .empty;
    for (g.edges, 0..) |edge, e| {
        path.clearRetainingCapacity();
        try path.appendSlice(arena, try g.pathTo(arena, edge.from));
        try path.append(arena, e);
        replay(g, g.edges[path.items[0]].from, path.items) catch std.process.exit(1);
        walked += 1;
    }

    // Seeded random walks from a random initial state, preferring edges taken less often.
    var rng: std.Random.DefaultPrng = .init(20261117);
    const random = rng.random();
    const taken = try arena.alloc(u32, g.edges.len);
    @memset(taken, 0);
    var walks: usize = 0;
    while (walks < 1000) : (walks += 1) {
        path.clearRetainingCapacity();
        const start = g.initials[random.uintLessThan(usize, g.initials.len)];
        var at = start;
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
        replay(g, start, path.items) catch std.process.exit(1);
    }
    std.debug.print(
        "conformance: {d} states ({d} initial), {d} edges walked, {d} random walks of up to 60 " ++
            "steps\n",
        .{ g.nodes.len, g.initials.len, walked, walks },
    );
}
