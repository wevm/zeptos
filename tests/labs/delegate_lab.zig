//! Conformance lab for `src/core/delegate.zig` against `specs/012-delegate/tla/Delegate.tla`.
//!
//! Usage: delegate_lab <graph.dot>
//!
//! Walks the real module along every edge of TLC's state graph (the shortest path to the edge's
//! source, then the edge) and along seeded random walks. The module is the brain: each brain
//! action of the model is a `step` call whose plan must be the one the action takes. The hand,
//! the sandbox's files, and the checkpoint are the model's, read from the states on either side
//! of the edge. After each step the lab compares the phase, the outcome, and the journal's
//! records through `refines`. A mismatch prints the path and exits 1. Same mechanism as
//! `hands_lab.zig`.
const std = @import("std");
const delegate = @import("delegate");
const graph = @import("graph");

/// Applies one model action. Returns false when a plan contradicts the action.
fn apply(state: *delegate.State, label: []const u8, before: graph.Node, after: graph.Node) bool {
    if (eql(label, "Edit") or eql(label, "Mark")) return true;
    if (eql(label, "Base")) return same(delegate.step(state, .pass), .write_base);
    if (eql(label, "Intent")) return same(delegate.step(state, .stored_intent), .send);
    if (eql(label, "Run")) {
        const want: delegate.Plan = if (eql(text(before.get("phase")), "sent")) .save else .none;
        return same(delegate.step(state, .replied), want);
    }
    if (eql(label, "Save")) return same(delegate.step(state, .stored_result), .answer);
    if (eql(label, "Land")) {
        if (!same(delegate.step(state, .answered), .apply)) return false;
        const conflict = eql(text(after.get("outcome")), "conflict");
        const plan = delegate.step(state, .{ .applied = if (conflict) .conflict else .committed });
        return same(plan, .{ .settle = if (conflict) .conflict else .ok });
    }
    if (eql(label, "Crash")) {
        const snap = before.get("snap");
        const settled = std.mem.indexOf(u8, snap, "settled |-> TRUE") != null;
        const restart: delegate.Restart = .{ .settled = if (!settled) .none else outcome(snap) };
        const stored = text(before.get("stored"));
        const want: delegate.Plan = if (eql(stored, "intent"))
            .interrupt
        else if (eql(stored, "result") and !settled)
            .answer
        else
            .none;
        return same(delegate.step(state, .{ .restarted = restart }), want);
    }
    std.debug.panic("unknown action {s}", .{label});
}

fn same(a: delegate.Plan, b: delegate.Plan) bool {
    return std.meta.eql(a, b);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// A string value with its escaped quotes removed.
fn text(value: []const u8) []const u8 {
    if (std.mem.startsWith(u8, value, "\\\"") and std.mem.endsWith(u8, value, "\\\"")) {
        return value[2 .. value.len - 2];
    }
    return value;
}

/// The `outcome` field of a checkpoint record.
fn outcome(snap: []const u8) delegate.Outcome {
    const key = "outcome |-> ";
    const at = (std.mem.indexOf(u8, snap, key) orelse std.debug.panic("{s}", .{snap})) + key.len;
    const end = std.mem.indexOfAnyPos(u8, snap, at, ",]") orelse snap.len;
    const name = text(std.mem.trim(u8, snap[at..end], " "));
    return std.meta.stringToEnum(delegate.Outcome, name) orelse
        std.debug.panic("{s} names no outcome", .{snap});
}

/// The refinement mapping: the brain's phase, what the cell read, and the journal's records.
fn refines(state: delegate.State, node: graph.Node) ?[]const u8 {
    if (!eql(@tagName(state.phase), text(node.get("phase")))) return "phase";
    if (!eql(@tagName(state.outcome), text(node.get("outcome")))) return "outcome";
    if (!eql(@tagName(state.stored), text(node.get("stored")))) return "stored";
    return null;
}

const Failure = error{Mismatch};

fn replay(g: graph.Graph, path: []const usize) Failure!void {
    var state: delegate.State = .{};
    if (refines(state, g.nodes[g.initials[0]])) |field| return report(g, path, 0, field, state);
    for (path, 1..) |e, i| {
        const edge = g.edges[e];
        if (!apply(&state, edge.label, g.nodes[edge.from], g.nodes[edge.to])) {
            return report(g, path, i, "plan", state);
        }
        if (refines(state, g.nodes[edge.to])) |field| return report(g, path, i, field, state);
    }
}

fn report(
    g: graph.Graph,
    path: []const usize,
    steps: usize,
    field: []const u8,
    state: delegate.State,
) Failure {
    std.debug.print("MISMATCH on {s} after {d} steps:", .{ field, steps });
    for (path[0..steps]) |e| std.debug.print(" {s}", .{g.edges[e].label});
    std.debug.print("\n  module: phase={t} outcome={t} stored={t}\n", .{
        state.phase,
        state.outcome,
        state.stored,
    });
    if (steps > 0) {
        const node = g.nodes[g.edges[path[steps - 1]].to];
        std.debug.print("  model:  phase={s} outcome={s} stored={s}\n", .{
            node.get("phase"),
            node.get("outcome"),
            node.get("stored"),
        });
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
    var node = target;
    while (g.parent[node]) |e| : (node = g.edges[e].from) try out.append(arena, e);
    if (!g.nodes[node].initial) return error.Unreachable;
    std.mem.reverse(usize, out.items);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("usage: delegate_lab <graph.dot>\n", .{});
        std.process.exit(2);
    }
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 30));
    const g = try graph.Graph.parse(arena, bytes);
    if (g.initials.len != 1) return error.OneInitialState;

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
    var rng: std.Random.DefaultPrng = .init(20261222);
    const random = rng.random();
    const taken = try arena.alloc(u32, g.edges.len);
    @memset(taken, 0);
    var walks: usize = 0;
    while (walks < 1000) : (walks += 1) {
        path.clearRetainingCapacity();
        var node = g.initials[0];
        for (0..40) |_| {
            const out = g.outgoing[node];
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
            node = g.edges[chosen].to;
        }
        replay(g, path.items) catch std.process.exit(1);
    }
    std.debug.print(
        "conformance: {d} states, {d} edges walked, {d} random walks of up to 40 steps\n",
        .{ g.nodes.len, walked, walks },
    );
}
