//! Conformance lab for `src/core/cells.zig` against `specs/007-cells/tla/Cells.tla`.
//!
//! Usage: cells_lab <graph.dot> <Cap>
//!
//! Walks the real module along every edge of TLC's state graph (the shortest path to the edge's
//! source, then the edge) and along seeded random walks, and after each step compares the
//! module's state with the model's through `refines`. At every state it also sends a `wait` for a
//! cell that never lived to a copy of the module, and requires `not_found` and an unchanged state.
//! The last argument is the config's `Cap`. A mismatch prints the path and exits 1. Same
//! mechanism as `queue_lab.zig`.
const std = @import("std");
const cells = @import("cells");
const graph = @import("graph");

/// The most cells and calls a config may have (`cells-deep.cfg` has K = 3 and M = 6).
const max_k = 3;
const max_m = 6;

const CallStatus = enum { none, open, queued, done, cut };

/// What the lab keeps beside the module: the world the model records, rebuilt from events and the
/// plans `step` returns, since the engine acts on plans and nothing else. Index 0 is cell or call
/// 1.
const Lab = struct {
    state: cells.State,
    /// Cell operations in flight, as the engine counts the ones it sent.
    busy: [max_k]u32 = @splat(0),
    issued: [max_k]u32 = @splat(0),
    takes: [max_k]u32 = @splat(0),
    call: [max_m]CallStatus = @splat(.none),
    bad_yield: bool = false,
    /// An exec was refused while a slot was free or an observed cell ran (C11).
    bad_refuse: bool = false,
    /// The latest call that started a cell.
    last_start: u16 = 0,
    /// The waiting exec calls, oldest first, as the engine keeps them.
    waiting: [max_m]u16 = @splat(0),
    waiting_len: u8 = 0,
    next_call: u16 = 1,
    turn_on: bool = true,

    fn init() Lab {
        return .{ .state = .{ .limit = config_cap } };
    }

    /// Applies one model action that leads to `to`. Returns false when a plan contradicts it.
    fn apply(lab: *Lab, label: []const u8, to: graph.Node) bool {
        if (std.mem.eql(u8, label, "Idle")) return true;
        if (std.mem.eql(u8, label, "Exec")) {
            const k = lab.next_call;
            lab.next_call += 1;
            const was_observed = lab.observed();
            const plan = cells.step(&lab.state, .{ .exec = k });
            if (plan.start) return lab.started(k, plan);
            if (plan.call != k) return false;
            switch (plan.result) {
                .queued => {
                    lab.waiting[lab.waiting_len] = k;
                    lab.waiting_len += 1;
                    lab.call[k - 1] = .queued;
                },
                .full => {
                    lab.call[k - 1] = .done;
                    lab.bad_refuse = lab.bad_refuse or was_observed;
                },
                else => return false,
            }
            return true;
        }
        if (std.mem.eql(u8, label, "Pump")) {
            if (lab.waiting_len == 0) return false;
            const k = lab.waiting[0];
            const plan = cells.step(&lab.state, .{ .next = k });
            if (!plan.start and plan.result != .full) return false;
            for (1..lab.waiting_len) |i| lab.waiting[i - 1] = lab.waiting[i];
            lab.waiting_len -= 1;
            if (plan.start) return lab.started(k, plan);
            if (plan.call != k) return false;
            lab.call[k - 1] = .done;
            return true;
        }
        if (std.mem.eql(u8, label, "Thaw")) {
            // The engine thaws the cell under the id its snapshot names, the next one here.
            const id = lab.state.next_id;
            const plan = cells.step(&lab.state, .{ .thaw = id });
            if (!plan.start or plan.timer != .none or plan.call != cells.no_call) return false;
            lab.busy[id - 1] = 1;
            return true;
        }
        if (std.mem.eql(u8, label, "EndTurn")) {
            _ = cells.step(&lab.state, .end);
            for (&lab.call) |*c| if (c.* == .open or c.* == .queued) {
                c.* = .cut;
            };
            lab.waiting_len = 0;
            lab.busy = @splat(0);
            lab.turn_on = false;
            return true;
        }
        var args: [4][]const u8 = undefined;
        const name = parse(label, &args);
        const c = std.fmt.parseInt(
            u32,
            args[0],
            10,
        ) catch std.debug.panic("bad label {s}", .{label});
        if (std.mem.eql(u8, name, "Wait")) {
            const k = lab.next_call;
            lab.next_call += 1;
            const terminate = std.mem.eql(u8, args[1], "TRUE");
            const before = lab.slotOf(c);
            const plan = cells.step(
                &lab.state,
                .{ .wait = .{ .call = k, .id = c, .terminate = terminate } },
            );
            if (plan.result == .none) {
                if (plan.timer != .yield) return false;
                lab.call[k - 1] = .open;
                return true;
            }
            if (plan.call != k) return false;
            lab.call[k - 1] = .done;
            switch (plan.result) {
                .ended, .terminated => lab.takes[c - 1] += 1,
                .yielded => {
                    lab.takes[c - 1] += 1;
                    lab.bad_yield = lab.bad_yield or before == null or before.?.ended;
                },
                else => {},
            }
            if (plan.stop) lab.busy[c - 1] = 0;
            return true;
        }
        const at = lab.slotIndex(c) orelse return false;
        const before = lab.state.slots[at];
        const plan = if (std.mem.eql(u8, name, "Report")) report: {
            lab.busy[c - 1] -= 1;
            const ended = std.mem.eql(u8, args[1], "TRUE");
            const calls = std.fmt.parseInt(u16, args[2], 10) catch unreachable;
            if (!ended) lab.issued[c - 1] += calls;
            break :report cells.step(
                &lab.state,
                .{
                    .report = .{
                        .slot = at,
                        .ended = ended,
                        .calls = calls,
                        .output = std.mem.eql(u8, args[3], "TRUE"),
                    },
                },
            );
        } else if (std.mem.eql(u8, name, "Settle"))
            cells.step(&lab.state, .{ .settled = at })
        else if (std.mem.eql(u8, name, "Fire"))
            // The model picks the hold or the yield; the next state says which.
            cells.step(
                &lab.state,
                .{
                    .fired = .{
                        .slot = at,
                        .quiet = std.mem.eql(u8, graph.element(to.get("holding"), c - 1), "TRUE"),
                    },
                },
            )
        else
            std.debug.panic("unmapped action {s}", .{label});
        if (plan.slot != at) return false;
        if (plan.resolve) lab.busy[c - 1] += 1;
        switch (plan.result) {
            .none => {},
            .yielded, .ended => {
                if (plan.call == cells.no_call or lab.call[plan.call - 1] != .open) return false;
                lab.call[plan.call - 1] = .done;
                if (plan.result == .ended) lab.takes[c - 1] += 1;
                if (plan.result == .yielded) lab.bad_yield = lab.bad_yield or before.ended;
            },
            else => return false,
        }
        return true;
    }

    /// Call `k` started the cell `plan` names, observed, with its first operation and timer.
    fn started(lab: *Lab, k: u16, plan: cells.Plan) bool {
        if (plan.timer != .yield) return false;
        const id = lab.state.slots[plan.slot].id;
        if (lab.state.slots[plan.slot].observer != k) return false;
        lab.call[k - 1] = .open;
        lab.busy[id - 1] = 1;
        lab.last_start = k;
        return true;
    }

    fn observed(lab: Lab) bool {
        for (lab.state.slots) |slot| {
            if (slot.id != 0 and slot.observer != cells.no_call) return true;
        }
        return false;
    }

    fn slotIndex(lab: Lab, id: u32) ?u8 {
        for (lab.state.slots, 0..) |slot, i| if (slot.id == id) return @intCast(i);
        return null;
    }

    fn slotOf(lab: Lab, id: u32) ?cells.Slot {
        return lab.state.slots[lab.slotIndex(id) orelse return null];
    }
};

/// The action name of a label such as `Report(1,TRUE,0,FALSE)`, with its arguments in `args`.
fn parse(label: []const u8, args: *[4][]const u8) []const u8 {
    const open = std.mem.indexOfScalar(
        u8,
        label,
        '(',
    ) orelse std.debug.panic("bad label {s}", .{label});
    var parts = std.mem.splitScalar(u8, label[open + 1 .. label.len - 1], ',');
    var i: usize = 0;
    while (parts.next()) |part| : (i += 1) args[i] = part;
    return label[0..open];
}

/// The refinement mapping: the model's variables as a function of the module's state and the
/// world rebuilt from its plans. `obs`, `timer`, `holding`, `nested`, `settled`, and `nextCell`
/// are the module's own fields, and `phase` follows from its slots. `busy`, `issued`, `takes`,
/// `call`, `badYield`, `badRefuse`, `lastStart`, `nextCall`, and `turn` are rebuilt from events
/// and plans.
fn refines(lab: Lab, node: graph.Node) ?[]const u8 {
    const k_cells = graph.tupleLen(node.get("phase"));
    for (0..k_cells) |i| {
        const id: u32 = @intCast(i + 1);
        const slot = lab.slotOf(id);
        const phase: []const u8 =
            if (slot) |s| (if (s.ended) "ended" else "running") else if (id < lab.state.next_id) "closed" else "none";
        if (!std.mem.eql(u8, phase, graph.element(node.get("phase"), i))) return "phase";
        const s = slot orelse cells.Slot{};
        const observer: u32 = if (s.observer == cells.no_call) 0 else s.observer;
        if (observer != tupleInt(node.get("obs"), i)) return "obs";
        if (lab.busy[i] != tupleInt(node.get("busy"), i)) return "busy";
        if (s.timer != tupleBool(node.get("timer"), i)) return "timer";
        if (s.holding != tupleBool(node.get("holding"), i)) return "holding";
        if (s.nested != tupleInt(node.get("nested"), i)) return "nested";
        if (s.settled != tupleInt(node.get("settled"), i)) return "settled";
        if (lab.issued[i] != tupleInt(node.get("issued"), i)) return "issued";
        if (lab.takes[i] != tupleInt(node.get("takes"), i)) return "takes";
        // The module's busy flag is the engine's count of operations in flight.
        if (s.busy != (lab.busy[i] > 0)) return "busy flag";
    }
    for (0..graph.tupleLen(node.get("call"))) |k| {
        if (!std.mem.eql(
            u8,
            @tagName(lab.call[k]),
            graph.element(node.get("call"), k),
        )) return "call";
    }
    if (lab.bad_yield != node.boolean("badYield")) return "badYield";
    if (lab.bad_refuse != node.boolean("badRefuse")) return "badRefuse";
    if (lab.last_start != node.int("lastStart")) return "lastStart";
    if (lab.state.next_id != node.int("nextCell")) return "nextCell";
    if (lab.next_call != node.int("nextCall")) return "nextCall";
    if (lab.turn_on != std.mem.eql(u8, node.get("turn"), "on")) return "turn";
    return null;
}

fn tupleInt(value: []const u8, k: usize) u32 {
    return std.fmt.parseInt(
        u32,
        graph.element(value, k),
        10,
    ) catch std.debug.panic("{s} is not a tuple of numbers", .{value});
}

fn tupleBool(value: []const u8, k: usize) bool {
    return std.mem.eql(u8, graph.element(value, k), "TRUE");
}

/// A `wait` for a cell that never lived, sent to a copy of the module, must find nothing and
/// change nothing.
fn probe(lab: Lab) ?[]const u8 {
    for ([_]u32{ 0, lab.state.next_id }) |id| {
        var copy = lab.state;
        const plan = cells.step(&copy, .{ .wait = .{ .call = 9, .id = id } });
        if (plan.result != .not_found or plan.call != 9) return "wait";
        if (!std.meta.eql(copy, lab.state)) return "wait changed state";
    }
    return null;
}

const Failure = error{Mismatch};

/// The config's `Cap`, from the command line.
var config_cap: u8 = 0;

fn replay(g: graph.Graph, path: []const usize) Failure!void {
    var lab = Lab.init();
    const first = g.nodes[g.initials[0]];
    if (refines(lab, first)) |field| return report(g, path, 0, field, lab);
    for (path, 1..) |e, i| {
        const edge = g.edges[e];
        if (!lab.apply(edge.label, g.nodes[edge.to])) return report(g, path, i, "plan", lab);
        if (refines(lab, g.nodes[edge.to])) |field| return report(g, path, i, field, lab);
        if (probe(lab)) |event| return report(g, path, i, event, lab);
    }
}

fn report(g: graph.Graph, path: []const usize, at: usize, field: []const u8, lab: Lab) Failure {
    std.debug.print("MISMATCH on {s} after {d} steps:", .{ field, at });
    for (path[0..at]) |e| std.debug.print(" {s}", .{g.edges[e].label});
    std.debug.print(
        "\n  module: next_id={d} busy={any} calls={any}\n",
        .{ lab.state.next_id, lab.busy, lab.call },
    );
    for (lab.state.slots[0..config_cap]) |slot| std.debug.print("    {any}\n", .{slot});
    if (at > 0) {
        const node = g.nodes[g.edges[path[at - 1]].to];
        std.debug.print(
            "  model:  phase={s} obs={s} busy={s} nested={s} settled={s} call={s}\n",
            .{
                node.get("phase"),
                node.get("obs"),
                node.get("busy"),
                node.get("nested"),
                node.get("settled"),
                node.get("call"),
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
    if (args.len != 3) {
        std.debug.print("usage: cells_lab <graph.dot> <Cap>\n", .{});
        std.process.exit(2);
    }
    config_cap = try std.fmt.parseInt(u8, args[2], 10);
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 30));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1) return error.OneInitialState;
    if (graph.tupleLen(g.nodes[g.initials[0]].get("phase")) > max_k) return error.TooManyCells;
    if (graph.tupleLen(g.nodes[g.initials[0]].get("call")) > max_m) return error.TooManyCalls;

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
    var rng: std.Random.DefaultPrng = .init(20261122);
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
