//! Conformance lab for `bindings/zig/core/inbox.zig` against `specs/008-inbox/tla/Inbox.tla`.
//!
//! Usage: inbox_lab <graph.dot> <Cap>
//!
//! Walks the real module along every edge of TLC's state graph (the shortest path to the edge's
//! source, then the edge) and along seeded random walks. Each process of the model has its own
//! `inbox.State`, and the lab rebuilds the world the model records (the lease, the messages, the
//! journal) from the plans `step` returns, since the host acts on plans and nothing else. After
//! each step it compares the two through `refines`. At every state it also probes each process
//! with the events the model has no edge for: a lease the host could not take, and a release
//! check where the model allows none. The last argument is the config's `Cap`. A mismatch prints
//! the path and exits 1. Same mechanism as `queue_lab.zig`.
const std = @import("std");
const inbox = @import("inbox");
const graph = @import("graph");

/// The most processes a config may have (`ASSUME P \in 2..4` in the model).
const max_p = 4;

/// The model's `msg` values, in `MsgStates` order.
const Msg = enum { absent, queued, claimed, handled, answered, served, lost, refused };

const Lab = struct {
    cores: [max_p]inbox.State,
    crashed: [max_p]bool = @splat(false),
    lease: u32 = 0,
    msg: [max_p]Msg = @splat(.absent),
    seq: [max_p]u32 = @splat(0),
    clock: u32 = 1,
    by: [max_p]u32 = @splat(0),
    journal: [max_p]bool = @splat(false),
    admitted: [max_p]u32 = @splat(0),
    takes: [max_p]u32 = @splat(0),
    bad_release: bool = false,
    crashes: u32 = 0,
    /// Processes whose lease ended by its deadline while they ran.
    expired: [max_p]bool = @splat(false),
    /// The claimed message each holder decided and has not persisted, 0 for none, and the plan
    /// the module returned for it.
    pending: [max_p]u32 = @splat(0),
    decided: [max_p]inbox.Plan = @splat(.none),
    known: [max_p]bool = @splat(false),
    seen: [max_p]u32 = @splat(0),
    version: u32 = 0,
    bad_act: bool = false,
    n: usize,

    fn init(n: usize) Lab {
        return .{ .cores = @splat(.{ .limit = config_cap }), .n = n };
    }

    fn queued(lab: Lab) u32 {
        var count: u32 = 0;
        for (lab.msg[0..lab.n]) |m| count += @intFromBool(m == .queued);
        return count;
    }

    /// Carries out the host's part of a `handle` plan for request `r`.
    fn admit(lab: *Lab, r: usize, plan: inbox.Plan) bool {
        switch (plan) {
            .admit => {
                lab.admitted[r] += 1;
                lab.version += 1;
            },
            .existing => {},
            else => return false,
        }
        lab.journal[r] = true;
        return true;
    }

    /// The model's `Persist`: the decided append lands only on the journal version the holder
    /// read, as the store's compare-and-set allows. A refused one stops the holder.
    fn persist(lab: *Lab, p: usize) bool {
        const m = lab.pending[p] - 1;
        const plan = lab.decided[p];
        lab.pending[p] = 0;
        lab.decided[p] = .none;
        if (lab.seen[p] != lab.version) {
            lab.crashed[p] = true;
            if (lab.lease == p + 1) lab.lease = 0;
            return true;
        }
        if (lab.msg[m] == .claimed and lab.by[m] == p + 1) lab.msg[m] = .handled;
        if ((plan == .existing) != lab.known[p]) return false;
        return lab.admit(m, plan);
    }

    /// Applies one model action. Returns false when a plan contradicts the action.
    fn apply(lab: *Lab, label: []const u8) bool {
        if (std.mem.eql(u8, label, "Idle")) return true;
        const args = arguments(label);
        const p: usize = args[0] -% 1;
        const core = &lab.cores[p];
        if (prefixed(label, "Acquire(")) {
            const was = core.role;
            // X5: a waiting sender polls before it tries the lease again.
            if (was == .waiting and inbox.step(
                core,
                .{ .poll = .{ .answered = false } },
            ) != .try_lease) return false;
            const mine: inbox.Mine = if (lab.msg[p] == .queued) .queued else .claimed;
            const plan = inbox.step(core, .{ .lease = .{ .acquired = true, .mine = mine } });
            lab.lease = args[0];
            switch (plan) {
                .own, .withdraw => {
                    if (plan == .withdraw) lab.takes[p] += 1;
                    lab.msg[p] = .served;
                    return lab.admit(
                        p,
                        inbox.step(core, .{ .handle = .{ .own = true, .known = lab.journal[p] } }),
                    );
                },
                .lost => lab.msg[p] = .lost,
                else => return false,
            }
            return true;
        }
        if (prefixed(label, "ServeLost(")) {
            lab.msg[p] = .served;
            return lab.admit(
                p,
                inbox.step(core, .{ .handle = .{ .own = true, .known = lab.journal[p] } }),
            );
        }
        if (prefixed(label, "Strand(")) {
            lab.msg[p] = .lost;
            return inbox.step(core, .stranded) == .again;
        }
        if (prefixed(label, "Send(")) {
            switch (inbox.step(core, .{ .held = .{ .unclaimed = lab.queued() } })) {
                .enqueue => {
                    lab.msg[p] = .queued;
                    lab.seq[p] = lab.clock;
                    lab.clock += 1;
                    lab.by[p] = 0;
                    lab.takes[p] = 0;
                },
                .inbox_full => lab.msg[p] = .refused,
                else => return false,
            }
            return true;
        }
        if (prefixed(label, "Claim(")) {
            // Listed newest first, so a module that takes the first listed claims the wrong one.
            var seqs: [max_p]inbox.Seq = undefined;
            var count: usize = 0;
            var s = lab.clock;
            while (s > 0) : (s -= 1) for (0..lab.n) |m| if (lab.msg[m] == .queued and
                lab.seq[m] == s)
            {
                seqs[count] = s;
                count += 1;
            };
            const plan = inbox.step(core, .{ .listed = seqs[0..count] });
            if (plan != .claim) return false;
            const m = for (0..lab.n) |m| {
                if (lab.msg[m] == .queued and lab.seq[m] == plan.claim) break m;
            } else return false;
            lab.msg[m] = .claimed;
            lab.by[m] = args[0];
            lab.takes[m] += 1;
            return true;
        }
        if (prefixed(label, "Handle(")) {
            const m: usize = args[1] - 1;
            lab.pending[p] = args[1];
            lab.known[p] = lab.journal[m];
            lab.seen[p] = lab.version;
            lab.decided[p] = inbox.step(
                core,
                .{ .handle = .{ .own = false, .known = lab.journal[m] } },
            );
            return lab.decided[p] == .admit or lab.decided[p] == .existing;
        }
        if (prefixed(label, "Persist(")) return lab.persist(p);
        if (prefixed(label, "Expire(")) {
            lab.expired[p] = true;
            lab.lease = 0;
            return true;
        }
        if (prefixed(label, "Notice(")) return inbox.step(core, .stopped) == .stop;
        if (prefixed(label, "Answer(")) {
            if (inbox.step(core, .answered) != .none) return false;
            lab.msg[args[1] - 1] = .answered;
            return true;
        }
        if (prefixed(label, "Receive(")) {
            return inbox.step(core, .{ .poll = .{ .answered = true } }) == .done;
        }
        if (prefixed(label, "Release(")) {
            var claimed = false;
            for (0..lab.n) |m| claimed = claimed or ((lab.msg[m] == .claimed or
                lab.msg[m] == .handled) and lab.by[m] == args[0]);
            lab.bad_release = lab.bad_release or claimed or lab.queued() != 0;
            if (inbox.step(
                core,
                .{ .quiet = .{ .unclaimed = lab.queued() } },
            ) != .release) return false;
            lab.lease = 0;
            return true;
        }
        if (prefixed(label, "Crash(")) {
            lab.crashed[p] = true;
            lab.crashes += 1;
            lab.pending[p] = 0;
            lab.decided[p] = .none;
            if (lab.lease == args[0]) lab.lease = 0;
            return true;
        }
        std.debug.panic("unmapped action {s}", .{label});
    }
};

fn prefixed(label: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, label, prefix);
}

/// The one or two numbers in a label such as `Claim(2)` or `Handle(1,3)`.
fn arguments(label: []const u8) [2]u32 {
    const open = std.mem.indexOfScalar(
        u8,
        label,
        '(',
    ) orelse std.debug.panic("bad label {s}", .{label});
    var out: [2]u32 = .{ 0, 0 };
    var parts = std.mem.splitScalar(u8, label[open + 1 .. label.len - 1], ',');
    var k: usize = 0;
    while (parts.next()) |part| : (k += 1) out[k] = std.fmt.parseInt(
        u32,
        std.mem.trim(u8, part, " "),
        10,
    ) catch std.debug.panic("bad label {s}", .{label});
    return out;
}

/// The model's `pc` for process `p`: `crashed`, or the module's role.
fn pc(lab: Lab, p: usize) []const u8 {
    if (lab.crashed[p]) return "crashed";
    return @tagName(lab.cores[p].role);
}

/// The refinement mapping: `pc` is the module's role, or `crashed`. Every other variable is the
/// world rebuilt from plans.
fn refines(lab: Lab, node: graph.Node) ?[]const u8 {
    for (0..lab.n) |p| {
        if (!std.mem.eql(u8, pc(lab, p), graph.element(node.get("pc"), p))) return "pc";
        if (!std.mem.eql(u8, @tagName(lab.msg[p]), graph.element(node.get("msg"), p))) return "msg";
        if (lab.seq[p] != tupleInt(node.get("seq"), p)) return "seq";
        if (lab.by[p] != tupleInt(node.get("by"), p)) return "by";
        if (lab.admitted[p] != tupleInt(node.get("admitted"), p)) return "admitted";
        if (lab.takes[p] != tupleInt(node.get("takes"), p)) return "takes";
        if (lab.journal[p] != inSet(node.get("journal"), p + 1)) return "journal";
        if (lab.expired[p] != inSet(node.get("expired"), p + 1)) return "expired";
        if (lab.pending[p] != tupleInt(node.get("pending"), p)) return "pending";
        if (lab.pending[p] != 0 and !std.mem.eql(
            u8,
            if (lab.known[p]) "TRUE" else "FALSE",
            graph.element(node.get("known"), p),
        )) return "known";
        if (lab.pending[p] != 0 and lab.seen[p] != tupleInt(node.get("seen"), p)) return "seen";
    }
    if (lab.version != node.int("version")) return "version";
    if (lab.bad_act != node.boolean("badAct")) return "badAct";
    if (lab.lease != node.int("lease")) return "lease";
    if (lab.clock != node.int("clock")) return "clock";
    if (lab.crashes != node.int("crashes")) return "crashes";
    if (lab.bad_release != node.boolean("badRelease")) return "badRelease";
    return null;
}

fn tupleInt(value: []const u8, k: usize) u32 {
    return std.fmt.parseInt(
        u32,
        graph.element(value, k),
        10,
    ) catch std.debug.panic("{s} is not a tuple of numbers", .{value});
}

/// Whether a set value such as `{1, 3}` holds `x`.
fn inSet(value: []const u8, x: usize) bool {
    var items = std.mem.tokenizeAny(u8, value, "{}, ");
    while (items.next()) |item| if ((std.fmt.parseInt(
        usize,
        item,
        10,
    ) catch continue) == x) return true;
    return false;
}

/// Sends each process the events the model has no edge for, to a copy of its module, and
/// requires a refusal. Returns the event that failed.
fn probe(lab: Lab) ?[]const u8 {
    for (0..lab.n) |p| {
        if (lab.crashed[p]) continue;
        const core = lab.cores[p];
        // X1: a lease the host could not take changes nothing.
        if (core.role == .idle or core.role == .waiting) {
            var copy = core;
            if (inbox.step(
                &copy,
                .{ .lease = .{ .acquired = false } },
            ) != .none or !std.meta.eql(copy, core)) return "lease";
        }
        // X4: the module releases exactly when the model's Release is enabled.
        if (core.role == .owning and lab.lease == p + 1 and lab.pending[p] == 0) {
            var claimed = false;
            for (0..lab.n) |m| claimed = claimed or ((lab.msg[m] == .claimed or
                lab.msg[m] == .handled) and lab.by[m] == p + 1);
            const enabled = lab.msg[p] == .served and !claimed and lab.queued() == 0;
            var copy = core;
            if ((inbox.step(
                &copy,
                .{ .quiet = .{ .unclaimed = lab.queued() } },
            ) == .release) != enabled) return "quiet";
        }
    }
    return null;
}

const Failure = error{Mismatch};

/// The config's `Cap`, from the command line.
var config_cap: u32 = 0;

fn replay(g: graph.Graph, path: []const usize) Failure!void {
    const first = g.nodes[g.initials[0]];
    var lab = Lab.init(graph.tupleLen(first.get("pc")));
    if (refines(lab, first)) |field| return report(g, path, 0, field, lab);
    for (path, 1..) |e, i| {
        const edge = g.edges[e];
        if (!lab.apply(edge.label)) return report(g, path, i, "plan", lab);
        if (refines(lab, g.nodes[edge.to])) |field| return report(g, path, i, field, lab);
        if (probe(lab)) |event| return report(g, path, i, event, lab);
    }
}

fn report(g: graph.Graph, path: []const usize, at: usize, field: []const u8, lab: Lab) Failure {
    std.debug.print("MISMATCH on {s} after {d} steps:", .{ field, at });
    for (path[0..at]) |e| std.debug.print(" {s}", .{g.edges[e].label});
    std.debug.print(
        "\n  module: lease={d} msg={any} admitted={any}\n",
        .{ lab.lease, lab.msg[0..lab.n], lab.admitted[0..lab.n] },
    );
    for (0..lab.n) |p| std.debug.print(
        "  process {d}: {s} active={d} served={} lost={}\n",
        .{ p + 1, pc(lab, p), lab.cores[p].active, lab.cores[p].served, lab.cores[p].lost },
    );
    if (at > 0) {
        const node = g.nodes[g.edges[path[at - 1]].to];
        std.debug.print(
            "  model:  lease={s} pc={s} msg={s} admitted={s}\n",
            .{ node.get("lease"), node.get("pc"), node.get("msg"), node.get("admitted") },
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
        std.debug.print("usage: inbox_lab <graph.dot> <Cap>\n", .{});
        std.process.exit(2);
    }
    config_cap = try std.fmt.parseInt(u32, args[2], 10);
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 30));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1) return error.OneInitialState;
    if (graph.tupleLen(g.nodes[g.initials[0]].get("pc")) > max_p) return error.TooManyProcesses;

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
