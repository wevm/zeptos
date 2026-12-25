//! Conformance lab for `src/core/follow.zig` against `specs/009-follow/tla/Follow.tla`.
//!
//! Usage: follow_lab <graph.dot> <Cap> <PendCap>
//!
//! Walks the real module along every edge of TLC's state graph (the shortest path to the edge's
//! source, then the edge) and along seeded random walks. Each device of the model has its own
//! `follow.State`. The lab rebuilds the device's durable state (its pending list and its copy)
//! from the plans `step` returns, and plays the store, the lease, and the brain itself. After
//! each step it compares the two through `refines`. At every state it also probes each device:
//! the module sends or admits an input exactly when the model allows it, and it never copies
//! rows past a gap or rows it holds. A mismatch prints the path and exits 1. Same mechanism as
//! `inbox_lab.zig`.
const std = @import("std");
const follow = @import("follow");
const graph = @import("graph");

/// The most devices, inputs, and messages a config reaches.
const max_devices = 3;
const max_entries = 4;
const max_messages = 16;

/// The model's `EntStates` and `MsgStates`.
const Ent = enum { none, pending, done, refused, full };
const Msg = enum { queued, claimed, admitted, answered, refused };
const Message = struct { e: u32, st: Msg, by: u32 };

const List = struct {
    items: [max_entries]u32 = @splat(0),
    len: u32 = 0,

    fn add(list: *List, e: u32) void {
        list.items[list.len] = e;
        list.len += 1;
    }

    fn has(list: *const List, e: u32) bool {
        return std.mem.indexOfScalar(u32, list.items[0..list.len], e) != null;
    }
};

var cap: u32 = 0;
var pend_cap: u32 = 0;

const Lab = struct {
    d: u32,
    n: u32,
    cores: [max_devices]follow.State,
    open: [max_devices]bool = @splat(true),
    ent: [max_entries]Ent = @splat(.none),
    copy: [max_devices]List = @splat(.{}),
    box: [max_messages]Message = undefined,
    sent: u32 = 0,
    journal: List = .{},
    log: List = .{},
    term: u32 = 0,
    live: bool = false,
    clean: bool = true,
    ran: u32 = 0,
    mine: [max_devices + 1]u32 = @splat(0),
    woken: bool = false,

    fn init(d: u32, n: u32) Lab {
        return .{ .d = d, .n = n, .cores = @splat(.{ .limit = pend_cap }) };
    }

    fn device(lab: *const Lab, e: u32) u32 {
        return (e - 1) % lab.d;
    }

    fn queued(lab: *const Lab) u32 {
        var count: u32 = 0;
        for (lab.box[0..lab.sent]) |m| count += @intFromBool(m.st == .queued);
        return count;
    }

    fn next(lab: *const Lab, core: *follow.State, d: u32) follow.Plan {
        return follow.step(core, .{ .next = .{
            .unclaimed = lab.queued(),
            .limit = cap,
            .live = lab.live,
            .cut = !lab.clean,
            .current = lab.copy[d].len == lab.log.len,
        } });
    }

    /// The message process `p` claimed and has not answered.
    fn claimed(lab: *Lab, p: u32) ?*Message {
        for (lab.box[0..lab.sent]) |*m| if (m.by == lab.mine[p] and m.by != 0 and
            (m.st == .claimed or m.st == .admitted)) return m;
        return null;
    }

    fn admit(lab: *Lab, e: u32) void {
        if (!lab.journal.has(e)) lab.journal.add(e);
    }

    /// Applies one model action. Returns false when a plan contradicts the action.
    fn apply(lab: *Lab, label: []const u8) bool {
        const args = arguments(label);
        const name = label[0 .. std.mem.indexOfScalar(u8, label, '(') orelse label.len];
        const Action = enum {
            Submit,
            Send,
            Deny,
            Withdraw,
            ReadAnswer,
            Lost,
            Drop,
            Copy,
            Nudge,
            CrashDevice,
            Restart,
            Direct,
            Acquire,
            Claim,
            Admit,
            Answer,
            Refuse,
            Expire,
            Notice,
            Publish,
            Run,
            Release,
            CrashFallback,
            Lapse,
            Idle,
        };
        const action = std.meta.stringToEnum(Action, name) orelse
            std.debug.panic("unmapped action {s}", .{label});
        const a = args[0];
        switch (action) {
            .Idle => {},
            .Submit => {
                const core = &lab.cores[lab.device(a)];
                switch (follow.step(core, .{ .submit = a })) {
                    .keep => |id| lab.ent[id - 1] = .pending,
                    .pending_full => lab.ent[a - 1] = .full,
                    else => return false,
                }
            },
            .Send => {
                const d = lab.device(a);
                const core = &lab.cores[d];
                const plan = lab.next(core, d);
                if (plan != .send or plan.send != a) return false;
                lab.box[lab.sent] = .{ .e = a, .st = .queued, .by = 0 };
                lab.sent += 1;
                lab.woken = lab.woken or !lab.live;
                return follow.step(core, .{ .sent = .{ .id = a, .seq = lab.sent } }) == .none;
            },
            .Deny => {
                const plan = follow.step(&lab.cores[lab.device(a)], .{ .denied = a });
                if (plan != .refuse or plan.refuse != a) return false;
                lab.ent[a - 1] = .refused;
            },
            .Withdraw => {
                const plan = follow.step(&lab.cores[lab.device(a)], .{ .withdraw = a });
                if (plan != .refuse or plan.refuse != a) return false;
                lab.ent[a - 1] = .refused;
            },
            .ReadAnswer => {
                const core = &lab.cores[lab.device(a)];
                const seq = entry(core, a).?.sent.?;
                const status: follow.Status = switch (lab.box[seq - 1].st) {
                    .answered => .admitted,
                    .refused => .refused,
                    else => return false,
                };
                const plan = follow.step(
                    core,
                    .{ .message = .{ .seq = seq, .status = status, .ended = false } },
                );
                switch (plan) {
                    .refuse => |id| lab.ent[id - 1] = .refused,
                    // The store drops it in the model's own `Drop` step.
                    .drop => |id| return id == a and lab.copy[lab.device(a)].has(a),
                    .none => return status == .admitted and !lab.copy[lab.device(a)].has(a),
                    else => return false,
                }
            },
            .Lost => {
                const core = &lab.cores[lab.device(a)];
                const seq = entry(core, a).?.sent.?;
                return follow.step(
                    core,
                    .{ .message = .{ .seq = seq, .status = .claimed, .ended = true } },
                ) == .none;
            },
            .Drop => {
                lab.ent[a - 1] = .done;
                return follow.step(&lab.cores[lab.device(a)], .{ .dropped = a }) == .none;
            },
            .Copy => {
                const d = a - 1;
                const core = &lab.cores[d];
                const list = &lab.copy[d];
                const plan = follow.step(core, .{ .rows = .{ .from = 0, .count = lab.log.len } });
                if (plan != .copy or plan.copy.skip != list.len) return false;
                const e = lab.log.items[plan.copy.skip];
                list.add(e);
                if (follow.step(core, .{ .copied = list.len }) != .none) return false;
                if (lab.device(e) != d) return true;
                const acked = if (entry(core, e)) |kept| kept.admitted else false;
                return (follow.step(core, .{ .shown = e }) == .drop) == acked;
            },
            .Nudge => {
                if (lab.next(&lab.cores[a - 1], a - 1) != .wake) return false;
                lab.woken = true;
            },
            .CrashDevice => {
                lab.open[a - 1] = false;
                lab.mine[a - 1] = 0;
            },
            .Restart => return lab.restart(a - 1),
            .Direct => {
                const core = &lab.cores[a - 1];
                const plan = lab.next(core, a - 1);
                if (plan != .admit or plan.admit != args[1]) return false;
                lab.admit(args[1]);
                const shown = lab.copy[a - 1].has(args[1]);
                return (follow.step(core, .{ .direct = args[1] }) == .drop) == shown;
            },
            .Acquire => {
                lab.term += 1;
                lab.live = true;
                lab.clean = false;
                lab.woken = false;
                lab.mine[a - 1] = lab.term;
                lab.lease(a - 1, true);
            },
            .Claim => for (lab.box[0..lab.sent]) |*m| {
                if (m.st != .queued) continue;
                m.st = .claimed;
                m.by = lab.mine[a - 1];
                break;
            },
            .Admit => {
                const m = lab.claimed(a - 1).?;
                m.st = .admitted;
                lab.admit(m.e);
            },
            .Answer => lab.claimed(a - 1).?.st = .answered,
            .Refuse => lab.claimed(a - 1).?.st = .refused,
            .Publish => lab.log.add(args[1]),
            .Run => lab.ran += 1,
            .Expire, .Lapse => lab.live = false,
            .Notice => {
                lab.mine[a - 1] = 0;
                lab.lease(a - 1, false);
            },
            .Release => {
                lab.live = false;
                lab.clean = true;
                lab.mine[lab.d] = 0;
            },
            .CrashFallback => {
                lab.mine[lab.d] = 0;
                lab.woken = false;
            },
        }
        return true;
    }

    fn lease(lab: *Lab, p: u32, holding: bool) void {
        if (p == lab.d) return;
        const plan = follow.step(&lab.cores[p], .{ .lease = .{ .holding = holding } });
        std.debug.assert(plan == .none);
    }

    /// A restarted device rebuilds its core from its store.
    fn restart(lab: *Lab, d: u32) bool {
        const core = &lab.cores[d];
        const before = core.*;
        core.* = .{ .limit = pend_cap };
        lab.open[d] = true;
        for (1..lab.n + 1) |e| if (lab.device(@intCast(e)) == d and lab.ent[e - 1] == .pending) {
            // The store knows whether the device ever sent the input.
            const fresh = entry(&before, @intCast(e)).?.fresh;
            const input: follow.Event = .{ .restore = .{ .id = e, .fresh = fresh } };
            if (follow.step(core, input) != .none) return false;
        };
        if (follow.step(core, .{ .copied = lab.copy[d].len }) != .none) return false;
        for (lab.copy[d].items[0..lab.copy[d].len]) |e| {
            if (follow.step(core, .{ .shown = e }) != .none) return false;
        }
        return true;
    }
};

fn entry(core: *const follow.State, e: u32) ?@TypeOf(core.pending()[0]) {
    for (core.pending()) |kept| if (kept.id == e) return kept;
    return null;
}

/// The numbers in a label such as `Claim(2)` or `Publish(1,3)`, or zeros without any.
fn arguments(label: []const u8) [2]u32 {
    const open = std.mem.indexOfScalar(u8, label, '(') orelse return .{ 0, 0 };
    var out: [2]u32 = .{ 0, 0 };
    var parts = std.mem.splitScalar(u8, label[open + 1 .. label.len - 1], ',');
    var k: u32 = 0;
    while (parts.next()) |part| : (k += 1) out[k] = std.fmt.parseInt(
        u32,
        std.mem.trim(u8, part, " "),
        10,
    ) catch std.debug.panic("bad label {s}", .{label});
    return out;
}

/// The refinement mapping. `at` and `ack` are the module's `sent` and `admitted` for an input
/// that a running device keeps. Every other variable is the world rebuilt from plans.
fn refines(lab: *const Lab, node: graph.Node) ?[]const u8 {
    for (0..lab.n) |i| {
        const e: u32 = @intCast(i + 1);
        if (!std.mem.eql(u8, @tagName(lab.ent[i]), graph.element(node.get("ent"), i))) return "ent";
        const core = &lab.cores[lab.device(e)];
        if (!lab.open[lab.device(e)]) continue;
        const kept = entry(core, e);
        if ((kept != null) != (lab.ent[i] == .pending)) return "pending";
        if (kept) |k| {
            if ((k.sent orelse 0) != number(graph.element(node.get("at"), i))) return "at";
            if (k.fresh != truth(graph.element(node.get("fresh"), i))) return "fresh";
            if (k.admitted != truth(graph.element(node.get("ack"), i))) return "ack";
        }
    }
    for (0..lab.d) |i| {
        if (lab.open[i] != truth(graph.element(node.get("open"), i))) return "open";
        if (lab.open[i] and lab.cores[i].copied != lab.copy[i].len) return "copied";
        if (lab.open[i] and lab.cores[i].holding != (lab.mine[i] != 0)) return "holding";
    }
    for (0..lab.d + 1) |i| if (lab.mine[i] != number(graph.element(node.get("mine"), i)))
        return "mine";
    if (!same(&lab.journal, node.get("journal"))) return "journal";
    if (!same(&lab.log, node.get("log"))) return "log";
    if (!sameCopies(lab, node.get("copy"))) return "copy";
    if (!sameBox(lab, node.get("box"))) return "box";
    if (lab.term != node.int("term")) return "term";
    if (lab.live != node.boolean("live")) return "live";
    if (lab.clean != node.boolean("clean")) return "clean";
    if (lab.ran != node.int("ran")) return "ran";
    if (lab.woken != node.boolean("woken")) return "woken";
    return null;
}

fn number(text: []const u8) u32 {
    return std.fmt.parseInt(u32, text, 10) catch std.debug.panic("{s} is no number", .{text});
}

fn truth(text: []const u8) bool {
    return std.mem.eql(u8, text, "TRUE");
}

/// Whether `value` holds exactly the numbers of `list`, in order.
fn same(list: *const List, value: []const u8) bool {
    var items = std.mem.tokenizeAny(u8, value, "<>, ");
    var i: u32 = 0;
    while (items.next()) |item| : (i += 1) {
        if (i >= list.len or number(item) != list.items[i]) return false;
    }
    return i == list.len;
}

/// Compares a tuple of sequences such as `<<<<1, 2>>, <<>>>>`.
fn sameCopies(lab: *const Lab, value: []const u8) bool {
    var rest = value[2 .. value.len - 2];
    for (0..lab.d) |i| {
        const end = std.mem.indexOf(u8, rest, ">>") orelse return false;
        if (!same(&lab.copy[i], rest[0..end])) return false;
        rest = rest[end + 2 ..];
    }
    return true;
}

/// Compares a sequence of records such as `<<[e |-> 1, st |-> "queued", by |-> 0]>>`.
fn sameBox(lab: *const Lab, value: []const u8) bool {
    var records = std.mem.splitScalar(u8, value, '[');
    _ = records.next();
    var i: u32 = 0;
    while (records.next()) |record| : (i += 1) {
        if (i >= lab.sent) return false;
        const m = lab.box[i];
        if (number(field(record, "e")) != m.e) return false;
        if (number(field(record, "by")) != m.by) return false;
        if (!std.mem.eql(u8, field(record, "st"), @tagName(m.st))) return false;
    }
    return i == lab.sent;
}

/// The value of `name` in a record, without quotes.
fn field(record: []const u8, name: []const u8) []const u8 {
    var fields = std.mem.splitSequence(u8, record, ", ");
    while (fields.next()) |pair| {
        const arrow = std.mem.indexOf(u8, pair, " |-> ") orelse continue;
        if (!std.mem.eql(u8, pair[0..arrow], name)) continue;
        const rest = pair[arrow + 5 ..];
        const end = std.mem.indexOfAny(u8, rest, "]>") orelse rest.len;
        return std.mem.trim(u8, rest[0..end], "\\\"");
    }
    std.debug.panic("{s} has no field {s}", .{ record, name });
}

/// Asks a copy of each running device's module what it does now, and requires what the model
/// allows. Returns the event that failed.
fn probe(lab: *const Lab) ?[]const u8 {
    for (0..lab.d) |i| {
        const d: u32 = @intCast(i);
        if (!lab.open[d]) continue;
        // F3: the oldest input without an answer, and only when no message carries it.
        const first: ?u64 = for (1..lab.n + 1) |e| {
            if (lab.device(@intCast(e)) != d or lab.ent[e - 1] != .pending) continue;
            const kept = entry(&lab.cores[d], @intCast(e)) orelse return "pending";
            if (!kept.admitted) break if (kept.sent == null) @intCast(e) else null;
        } else null;
        var core = lab.cores[d];
        const plan = lab.next(&core, d);
        const holding = lab.mine[d] != 0;
        const sends: ?u64 = if (!holding and lab.queued() < cap) first else null;
        const admits: ?u64 = if (holding) first else null;
        const sent: ?u64 = if (plan == .send) plan.send else null;
        const admitted: ?u64 = if (plan == .admit) plan.admit else null;
        if (sent != sends) return "send";
        if (admitted != admits) return "admit";
        // F1, F9: with no holder, the device wakes the server for a holder that stopped, or for
        // an input of its own once its copy is current.
        const waits = for (core.pending()) |kept| {
            if (!kept.admitted) break lab.copy[d].len == lab.log.len;
        } else false;
        const wakes = plan != .send and !holding and !lab.live and (!lab.clean or waits);
        if ((plan == .wake) != wakes) return "wake";
        // F7, F3: a message that this process did not send says nothing.
        for (lab.cores[d].pending()) |kept| {
            if (kept.admitted or kept.sent != null) continue;
            var other = lab.cores[d];
            const found: follow.Event = .{ .sent = .{ .id = kept.id, .seq = max_messages + 1 } };
            if (follow.step(&other, found) != .none) return "old message";
            if (entry(&other, @intCast(kept.id)).?.sent != null) return "old message";
        }
        // F7: an input that may have been sent before is never refused by a denied append, and the
        // user cannot take it back.
        for (lab.cores[d].pending()) |kept| {
            if (kept.fresh) continue;
            var other = lab.cores[d];
            if (follow.step(&other, .{ .denied = kept.id }) != .none) return "denied";
            if (follow.step(&other, .{ .withdraw = kept.id }) != .none) return "withdraw";
        }
        // F7: nor one whose attempt is under way.
        if (plan == .send or plan == .admit) {
            var other = lab.cores[d];
            _ = lab.next(&other, d);
            const id = if (plan == .send) plan.send else plan.admit;
            if (follow.step(&other, .{ .withdraw = id }) != .none) return "withdraw";
        }
        // F7: a message that got no answer may still land, so an input that this device sent is not
        // refused once the device is the brain.
        if (plan == .send) {
            var brain = lab.cores[d];
            _ = lab.next(&brain, d);
            _ = follow.step(&brain, .{ .lease = .{ .holding = true } });
            if (lab.next(&brain, d) != .admit) return "admit";
            if (follow.step(&brain, .{ .denied = plan.send }) != .none) return "unanswered";
        }
        // F6: rows past the copy's end leave a gap, and rows it holds add nothing.
        const length = lab.copy[d].len;
        const gap = follow.step(&core, .{ .rows = .{ .from = length + 1, .count = 1 } });
        if (gap != .read or gap.read != length) return "gap";
        const held = follow.step(&core, .{ .rows = .{ .from = 0, .count = length } });
        if (held != .none) return "held rows";
        // F7: a refusal of a message the device no longer waits for says nothing.
        const old = follow.step(
            &core,
            .{ .message = .{ .seq = max_messages + 1, .status = .refused, .ended = false } },
        );
        if (old != .none) return "old refusal";
    }
    return null;
}

const Failure = error{Mismatch};

fn replay(g: graph.Graph, path: []const usize) Failure!void {
    const first = g.nodes[g.initials[0]];
    var lab: Lab = .init(
        @intCast(graph.tupleLen(first.get("open"))),
        @intCast(graph.tupleLen(first.get("ent"))),
    );
    if (refines(&lab, first)) |name| return report(g, path, 0, name);
    for (path, 1..) |e, i| {
        const edge = g.edges[e];
        if (!lab.apply(edge.label)) return report(g, path, i, "plan");
        if (refines(&lab, g.nodes[edge.to])) |name| return report(g, path, i, name);
        if (probe(&lab)) |event| return report(g, path, i, event);
    }
}

fn report(g: graph.Graph, path: []const usize, at: usize, name: []const u8) Failure {
    std.debug.print("MISMATCH on {s} after {d} steps:", .{ name, at });
    for (path[0..at]) |e| std.debug.print(" {s}", .{g.edges[e].label});
    std.debug.print("\n", .{});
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
    if (args.len != 4) {
        std.debug.print("usage: follow_lab <graph.dot> <Cap> <PendCap>\n", .{});
        std.process.exit(2);
    }
    cap = try std.fmt.parseInt(u32, args[2], 10);
    pend_cap = try std.fmt.parseInt(u32, args[3], 10);
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 30));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1) return error.OneInitialState;

    // Every edge, by the shortest path to its source.
    var walked: u64 = 0;
    var path: std.ArrayList(usize) = .empty;
    for (g.edges, 0..) |edge, e| {
        try pathInto(g, &path, arena, edge.from);
        try path.append(arena, e);
        replay(g, path.items) catch std.process.exit(1);
        walked += 1;
    }

    // Seeded random walks, preferring edges taken less often.
    var rng: std.Random.DefaultPrng = .init(20261223);
    const random = rng.random();
    const taken = try arena.alloc(u32, g.edges.len);
    @memset(taken, 0);
    var walks: u32 = 0;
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
