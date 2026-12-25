//! Conformance lab for `src/core/hands.zig` against `specs/011-hands/tla/Hands.tla`.
//!
//! Usage: hands_lab <graph.dot>
//!
//! Walks the real module along every edge of TLC's state graph (the shortest path to the edge's
//! source, then the edge) and along seeded random walks. The module is the brain: each brain
//! action of the model is an `act` or `step` call whose plan must be the one the action takes,
//! and the hand, the connection, and the log are the model's, read from the states on either
//! side of the edge. After each step the lab compares the brain's phases, connections, and
//! runtimes through `refines`. A mismatch prints the path and exits 1. Same mechanism as
//! `login_lab.zig`.
const std = @import("std");
const hands = @import("hands");
const graph = @import("graph");

/// The most calls a config may have (`S \in 1..2` and `C \in 1..3` in the model).
const max_calls = 6;

const Lab = struct {
    calls: [max_calls]hands.Call = @splat(.{}),
    state: hands.State = undefined,
    s: u32,
    c: u32,

    fn init(s: u32, c: u32) Lab {
        return .{ .s = s, .c = c };
    }

    fn bind(lab: *Lab) void {
        lab.state.calls = lab.calls[0 .. lab.s * lab.c];
    }

    fn slot(lab: Lab, call: [2]u32) u32 {
        return (call[0] - 1) * lab.c + call[1] - 1;
    }

    /// Applies one model action. Returns false when a plan contradicts the action.
    fn apply(lab: *Lab, label: []const u8, before: graph.Node, after: graph.Node) bool {
        const st = &lab.state;
        if (eql(label, "Idle")) return true;
        if (eql(label, "Connect")) return hands.step(
            st,
            .{ .connected = after.int("hrt") },
        ) == .none;
        if (eql(label, "Drop") or eql(label, "Restart")) return hands.step(st, .dropped) == .none;
        if (prefixed(label, "Hand") or prefixed(label, "Finish(")) return true;
        const call = argument(label);
        const x = lab.slot(call);
        if (prefixed(label, "Admit(")) return hands.step(st, .{ .admit = x }) == .none;
        if (prefixed(label, "Record(")) {
            const plan = hands.act(st, x);
            const want: hands.Plan = .{ .record = .{ .call = x, .runtime = before.int("hrt") } };
            return std.meta.eql(plan, want) and hands.step(st, .{ .recorded = x }) == .none;
        }
        if (prefixed(label, "Send(")) return std.meta.eql(
            hands.act(st, x),
            hands.Plan{ .send = x },
        );
        if (prefixed(label, "Recover(")) {
            const plan = hands.act(st, x);
            if (eql(at(after.get("bpc"), call), "sent")) return std.meta.eql(
                plan,
                hands.Plan{ .resume_call = x },
            );
            return plan == .none;
        }
        if (prefixed(label, "Receive(")) {
            const reply = replyOf(at(after.get("got"), call));
            const plan = hands.step(st, .{ .reply = .{ .id = hands.id(x), .reply = reply } });
            return std.meta.eql(plan, hands.Plan{ .store = .{ .call = x, .reply = reply } });
        }
        if (prefixed(label, "Store(")) return hands.step(st, .{ .stored = x }) == .none;
        if (prefixed(label, "Ack(")) return std.meta.eql(hands.act(st, x), hands.Plan{ .ack = x });
        if (prefixed(label, "Commit(")) {
            const name = at(after.get("outcome"), call);
            const outcome: hands.Outcome = if (eql(
                name,
                "value",
            )) .value else if (eql(name, "not_dispatched")) .not_dispatched else .unknown;
            return std.meta.eql(
                hands.act(st, x),
                hands.Plan{ .commit = .{ .call = x, .outcome = outcome } },
            );
        }
        if (prefixed(label, "Deadline(")) return hands.step(st, .{ .deadline = x }) == .none;
        std.debug.panic("unknown action {s}", .{label});
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn prefixed(label: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, label, prefix);
}

fn int(text: []const u8) u32 {
    return std.fmt.parseInt(u32, text, 10) catch std.debug.panic("{s} is not a number", .{text});
}

/// The call an action names, as in `Admit(<<1, 2>>)`.
fn argument(label: []const u8) [2]u32 {
    const open = std.mem.indexOf(
        u8,
        label,
        "<<",
    ) orelse std.debug.panic("{s} names no call", .{label});
    const close = std.mem.indexOfPos(u8, label, open, ">>").?;
    var parts = std.mem.splitSequence(u8, label[open + 2 .. close], ", ");
    return .{ int(parts.next().?), int(parts.next().?) };
}

/// A function's value at a call, from TLC's `(<<1, 1>> :> v @@ <<1, 2>> :> w)`, with a
/// string's escaped quotes removed.
fn at(value: []const u8, call: [2]u32) []const u8 {
    var key: [32]u8 = undefined;
    const needle = std.fmt.bufPrint(
        &key,
        "<<{d}, {d}>> :> ",
        .{ call[0], call[1] },
    ) catch unreachable;
    const start = (std.mem.indexOf(
        u8,
        value,
        needle,
    ) orelse std.debug.panic("{s} has no {s}", .{ value, needle })) + needle.len;
    const end = std.mem.indexOfPos(
        u8,
        value,
        start,
        " @@",
    ) orelse std.mem.lastIndexOfScalar(u8, value, ')').?;
    var item = std.mem.trim(u8, value[start..end], " ");
    if (std.mem.startsWith(
        u8,
        item,
        "\\\"",
    ) and std.mem.endsWith(u8, item, "\\\"")) item = item[2 .. item.len - 2];
    return item;
}

/// The model's `NR` is the record with `rt |-> 98`.
fn replyOf(value: []const u8) hands.Reply {
    return if (std.mem.indexOf(u8, value, "rt |-> 98") != null) .not_received else .value;
}

/// The refinement mapping: the brain's phase of each call, and for a request in flight whether
/// it was recorded on the live connection and which runtime its row names.
fn refines(lab: Lab, node: graph.Node) ?[]const u8 {
    const st = lab.state;
    if (st.up != node.boolean("up")) return "up";
    if (st.up and st.runtime != node.int("hrt")) return "hrt";
    for (0..lab.s) |si| for (0..lab.c) |ci| {
        const call: [2]u32 = .{ @intCast(si + 1), @intCast(ci + 1) };
        const c = st.calls[lab.slot(call)];
        if (!eql(@tagName(c.phase), at(node.get("bpc"), call))) return "bpc";
        if (c.phase == .recorded or c.phase == .sent) {
            // Which connection a request belongs to matters only while one is up.
            if (st.up) {
                const live = int(at(node.get("recConn"), call)) == node.int("conn");
                if ((c.conn == st.conn) != live) return "recConn";
            }
            if (c.runtime != int(at(node.get("rowRt"), call))) return "rowRt";
        }
    };
    return null;
}

const Failure = error{Mismatch};

fn replay(g: graph.Graph, path: []const usize, s: u32, c: u32) Failure!void {
    var lab: Lab = .init(s, c);
    lab.state = .{ .calls = undefined };
    lab.bind();
    const first = g.nodes[g.initials[0]];
    if (refines(lab, first)) |field| return report(g, path, 0, field, lab);
    for (path, 1..) |e, i| {
        const edge = g.edges[e];
        if (!lab.apply(edge.label, g.nodes[edge.from], g.nodes[edge.to])) return report(
            g,
            path,
            i,
            "plan",
            lab,
        );
        if (refines(lab, g.nodes[edge.to])) |field| return report(g, path, i, field, lab);
    }
}

fn report(g: graph.Graph, path: []const usize, steps: usize, field: []const u8, lab: Lab) Failure {
    std.debug.print("MISMATCH on {s} after {d} steps:", .{ field, steps });
    for (path[0..steps]) |e| std.debug.print(" {s}", .{g.edges[e].label});
    std.debug.print(
        "\n  module: up={} conn={d} runtime={d}\n",
        .{ lab.state.up, lab.state.conn, lab.state.runtime },
    );
    for (lab.state.calls, 0..) |c, x| std.debug.print(
        "  call {d}: {s} conn={d} runtime={d}\n",
        .{ x, @tagName(c.phase), c.conn, c.runtime },
    );
    if (steps > 0) {
        const node = g.nodes[g.edges[path[steps - 1]].to];
        std.debug.print(
            "  model:  up={s} conn={s} hrt={s} bpc={s} recConn={s}\n",
            .{
                node.get("up"),
                node.get("conn"),
                node.get("hrt"),
                node.get("bpc"),
                node.get("recConn"),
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
    var node = target;
    while (g.parent[node]) |e| : (node = g.edges[e].from) try out.append(arena, e);
    if (!g.nodes[node].initial) return error.Unreachable;
    std.mem.reverse(usize, out.items);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("usage: hands_lab <graph.dot>\n", .{});
        std.process.exit(2);
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 30));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1) return error.OneInitialState;

    // S and C from the keys of `step`.
    var s: u32 = 0;
    var c: u32 = 0;
    const steps = g.nodes[g.initials[0]].get("step");
    var keys = std.mem.splitSequence(u8, steps, "<<");
    _ = keys.next();
    while (keys.next()) |rest| {
        const close = std.mem.indexOf(u8, rest, ">>").?;
        var parts = std.mem.splitSequence(u8, rest[0..close], ", ");
        s = @max(s, int(parts.next().?));
        c = @max(c, int(parts.next().?));
    }
    if (s * c > max_calls) return error.TooManyCalls;

    // Every edge, by the shortest path to its source.
    var walked: usize = 0;
    var path: std.ArrayList(usize) = .empty;
    for (g.edges, 0..) |edge, e| {
        try pathInto(g, &path, arena, edge.from);
        try path.append(arena, e);
        replay(g, path.items, s, c) catch std.process.exit(1);
        walked += 1;
    }

    // Seeded random walks, preferring edges taken less often.
    var rng: std.Random.DefaultPrng = .init(20261120);
    const random = rng.random();
    const taken = try arena.alloc(u32, g.edges.len);
    @memset(taken, 0);
    var walks: usize = 0;
    while (walks < 1000) : (walks += 1) {
        path.clearRetainingCapacity();
        var node = g.initials[0];
        for (0..60) |_| {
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
        replay(g, path.items, s, c) catch std.process.exit(1);
    }
    std.debug.print(
        "conformance: {d} states, {d} edges walked, {d} random walks of up to 60 steps\n",
        .{ g.nodes.len, walked, walks },
    );
}
