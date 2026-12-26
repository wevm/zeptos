//! Conformance lab for `src/core/retry.zig` against `specs/003-retry/tla/Retry.tla`.
//!
//! Usage: retry_lab <graph.dot> <tools_off 0|1> <index> <seed>
//!
//! Walks the real module along every edge of TLC's state graph (the shortest path to the edge's
//! source, then the edge) and along seeded random walks, and after each step compares the
//! module's state with the model's through `refines`. The last three arguments are the config's
//! `ToolsOff`, `Index`, and `Seed`, which are constants, not state. A mismatch prints the path and exits 1.
//! Same mechanism as `turn_lab.zig`.
const std = @import("std");
const retry = @import("retry");
const graph = @import("graph");

/// The model's failure record, `[kind |-> k, ra |-> r]` or with `delay |-> d`.
const Record = struct { kind: []const u8, ra: u64, delay: u64 };

/// What the lab keeps beside the module: the history the model records, rebuilt from events and
/// the plans `step` returns, since the engine acts on plans and nothing else.
const Lab = struct {
    state: retry.State,
    cancelled: bool = false,
    sent_after_cancel: bool = false,
    stalls: u32 = 0,
    announced: bool = false,
    /// Failures of attempts that left the machine.
    counted: u32 = 0,
    last: Record = .{ .kind = "none", .ra = 0, .delay = 0 },
    /// The plan of the last step said the call ended.
    ended: bool = false,

    fn init() Failure!Lab {
        var lab: Lab = .{ .state = .{
            .tools_off = config_tools_off,
            .index = config_index,
            .seed = config_seed,
        } };
        // The model starts with the first attempt in flight, which `start` sends.
        const plan = retry.step(&lab.state, .start);
        if (plan != .send or plan.send != 1) return error.Mismatch;
        return lab;
    }

    /// Applies one model action. Returns false when the plan contradicts the step.
    fn apply(lab: *Lab, label: []const u8) bool {
        const event = eventFor(label) orelse {
            lab.ended = false;
            return true;
        };
        const before = lab.state;
        const plan = retry.step(&lab.state, event);
        lab.ended = plan == .end;
        switch (event) {
            .failed => |f| {
                // The attempt deadline is the model's `stall` with no Retry-After.
                const fields: Record = if (f.kind == .offline)
                    .{ .kind = "offline", .ra = 0, .delay = 0 }
                else if (std.mem.eql(u8, label, "Deadline"))
                    .{ .kind = "stall", .ra = 0, .delay = 0 }
                else
                    record(label);
                lab.last = .{
                    .kind = fields.kind,
                    .ra = fields.ra,
                    .delay = if (plan == .wait) plan.wait.delay_ms else lab.last.delay,
                };
                if (f.kind != .offline) lab.counted += 1;
                if (f.kind == .timeout) lab.stalls = @min(lab.stalls + 1, 2);
                lab.announced = plan == .wait;
            },
            .timer_fired => lab.announced = false,
            .cancel => lab.cancelled = true,
            else => {},
        }
        switch (plan) {
            .none => {},
            .send => |n| {
                if (lab.cancelled) lab.sent_after_cancel = true;
                if (n != lab.state.attempt or lab.state.phase != .sending) return false;
            },
            .wait => |w| {
                const offline = event.failed.kind == .offline;
                if (w.attempt != before.attempt) return false;
                if (w.next_attempt != before.attempt + @intFromBool(!offline)) return false;
                const waited = lab.state.waited_ms - before.waited_ms;
                const away = lab.state.offline_ms - before.offline_ms;
                if (waited != if (offline) 0 else w.delay_ms) return false;
                if (away != if (offline) w.delay_ms else 0) return false;
            },
            .end => |e| if (e.phase != lab.state.phase or
                e.reason != lab.state.reason) return false,
        }
        return true;
    }
};

/// The event the module sees for one model action, or null for a world-only action.
fn eventFor(label: []const u8) ?retry.Event {
    if (std.mem.eql(u8, label, "Succeed")) return .succeeded;
    if (std.mem.eql(u8, label, "Wake")) return .timer_fired;
    if (std.mem.eql(u8, label, "Cancel")) return .cancel;
    if (std.mem.eql(u8, label, "Done")) return null;
    // A ping reaches no core: the host's attempt deadline ignores it.
    if (std.mem.eql(u8, label, "Ping")) return null;
    // The attempt deadline, here before the head arrived, which counts as a timeout all the same.
    if (std.mem.eql(u8, label, "Deadline")) return .{ .failed = .{ .kind = .timeout } };
    if (std.mem.eql(u8, label, "Offline")) return .{ .failed = .{ .kind = .offline } };
    if (std.mem.startsWith(u8, label, "Fail(")) {
        const fields = record(label);
        const after: ?u64 = if (fields.ra == 0) null else fields.ra;
        // The model's kinds, from its header comment: HTTP kinds fail before the stream opens,
        // stream kinds after it.
        const kinds = [_]struct { name: []const u8, kind: retry.Kind, opened: bool }{
            .{ .name = "rejected", .kind = .rejected, .opened = false },
            .{ .name = "server", .kind = .server, .opened = false },
            .{ .name = "unavailable", .kind = .unavailable, .opened = false },
            .{ .name = "throttled", .kind = .throttled, .opened = false },
            .{ .name = "stream_throttled", .kind = .stream_throttled, .opened = true },
            .{ .name = "stall", .kind = .timeout, .opened = true },
        };
        for (kinds) |k| if (std.mem.eql(u8, k.name, fields.kind)) {
            return .{ .failed = .{ .kind = k.kind, .opened = k.opened, .retry_after_ms = after } };
        };
        std.debug.panic("unmapped failure kind {s}", .{fields.kind});
    }
    std.debug.panic("unmapped action {s}", .{label});
}

/// The fields of a record printed by TLC, with its quotes still escaped.
fn record(text: []const u8) Record {
    return .{
        .kind = between(text, "kind |-> \\\"", "\\\""),
        .ra = number(text, "ra |-> "),
        .delay = if (std.mem.indexOf(u8, text, "delay |-> ") != null) number(
            text,
            "delay |-> ",
        ) else 0,
    };
}

fn between(text: []const u8, open: []const u8, close: []const u8) []const u8 {
    const start = (std.mem.indexOf(
        u8,
        text,
        open,
    ) orelse std.debug.panic("no {s} in {s}", .{ open, text })) + open.len;
    const end = std.mem.indexOfPos(
        u8,
        text,
        start,
        close,
    ) orelse std.debug.panic("unclosed {s}", .{text});
    return text[start..end];
}

fn number(text: []const u8, key: []const u8) u64 {
    const start = (std.mem.indexOf(
        u8,
        text,
        key,
    ) orelse std.debug.panic("no {s} in {s}", .{ key, text })) + key.len;
    var end = start;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return std.fmt.parseInt(
        u64,
        text[start..end],
        10,
    ) catch std.debug.panic("bad number in {s}", .{text});
}

/// The refinement mapping: the model's variables as a function of the module's state and the
/// history rebuilt from its plans. `phase`, `attempt`, `waited`, `offline`, and `stalled` are the
/// module's own fields. `stalls`, `counted`, `announced`, `cancelled`, `sentAfterCancel`, and
/// `last` are rebuilt from events and plans, and `last.delay` is compared while a wait runs, the
/// only time a plan reports it. `ended` checks that a plan says the call ended exactly on the step
/// that ends it.
fn refines(lab: Lab, node: graph.Node, terminal_before: bool) ?[]const u8 {
    const s = lab.state;
    if (!std.mem.eql(u8, @tagName(s.phase), node.get("phase"))) return "phase";
    if (s.attempt != node.int("attempt")) return "attempt";
    if (s.waited_ms != node.int("waited")) return "waited";
    if (s.stalled != node.boolean("stalled")) return "stalled";
    const offline = node.get("offline");
    if (s.offline_waits != number(offline, "waits |-> ")) return "offline.waits";
    if (s.offline_ms != number(offline, "ms |-> ")) return "offline.ms";
    if (lab.counted != node.int("counted")) return "counted";
    if (lab.stalls != node.int("stalls")) return "stalls";
    if (lab.announced != node.boolean("announced")) return "announced";
    if (lab.cancelled != node.boolean("cancelled")) return "cancelled";
    if (lab.sent_after_cancel != node.boolean("sentAfterCancel")) return "sentAfterCancel";
    const last = record(node.get("last"));
    if (!std.mem.eql(u8, lab.last.kind, last.kind)) return "last.kind";
    if (lab.last.ra != last.ra) return "last.ra";
    if (s.phase == .waiting and lab.last.delay != last.delay) return "last.delay";
    if (lab.ended != (s.terminal() and !terminal_before)) return "plan.end";
    return null;
}

const Failure = error{Mismatch};

/// The config's `ToolsOff`, `Index`, and `Seed`, from the command line.
var config_tools_off = false;
var config_index: u32 = 0;
var config_seed: u32 = 0;

fn replay(g: graph.Graph, path: []const usize) Failure!void {
    var lab = try Lab.init();
    if (refines(lab, g.nodes[g.initials[0]], false)) |field| return report(g, path, 0, field, lab);
    for (path, 1..) |e, i| {
        const edge = g.edges[e];
        const terminal_before = lab.state.terminal();
        if (!lab.apply(edge.label)) return report(g, path, i, "plan", lab);
        if (refines(lab, g.nodes[edge.to], terminal_before)) |field| return report(
            g,
            path,
            i,
            field,
            lab,
        );
    }
}

fn report(g: graph.Graph, path: []const usize, at: usize, field: []const u8, lab: Lab) Failure {
    std.debug.print("MISMATCH on {s} after {d} steps:", .{ field, at });
    for (path[0..at]) |e| std.debug.print(" {s}", .{g.edges[e].label});
    const s = lab.state;
    std.debug.print(
        "\n  module: phase={s} attempt={d} waited={d} stalled={} reason={s}\n",
        .{ @tagName(s.phase), s.attempt, s.waited_ms, s.stalled, @tagName(s.reason) },
    );
    if (at > 0) {
        const n = g.nodes[g.edges[path[at - 1]].to];
        std.debug.print(
            "  model:  phase={s} attempt={s} waited={s} stalled={s} last={s}\n",
            .{ n.get("phase"), n.get("attempt"), n.get("waited"), n.get("stalled"), n.get("last") },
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
        std.debug.print("usage: retry_lab <graph.dot> <tools_off 0|1> <index> <seed>\n", .{});
        std.process.exit(2);
    }
    config_tools_off = std.mem.eql(u8, args[2], "1");
    config_index = try std.fmt.parseInt(u32, args[3], 10);
    config_seed = try std.fmt.parseInt(u32, args[4], 10);
    // The largest graph, of `retry-hint`, is 1.1 GB of dot.
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(5 << 28));
    const g = try graph.Graph.parse(arena, text);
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
