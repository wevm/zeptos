//! Conformance lab for `src/core/compaction.zig` against `specs/005-compaction/tla/Compaction.tla`.
//!
//! Usage: compaction_lab <graph.dot> <Limit> <Provider>
//!
//! Walks the real module along every edge of TLC's state graph (the shortest path to the edge's
//! source, then the edge) and along seeded random walks, and after each step compares the
//! module's state, and the history the lab rebuilds from its plans, with the model's through
//! `refines`. The lab plays the engine and the host: it keeps history as the model's messages,
//! swaps it with `pack` when a plan commits, counts the entries the plans make, and stores one
//! when the model's store acknowledges one. At every state it also sends events the model
//! has no edge for to a copy of the module: a boundary during a batch, a manual compaction while
//! a turn runs or with nothing to summarize, and a summary reply, failure, or cancel with no
//! summary call out. Each must change nothing. The arguments are the config's `Limit`, the
//! threshold, and `Provider` as 1 or 0. A mismatch prints the path and exits 1. Same
//! mechanism as `journal_lab.zig`.
const std = @import("std");
const compaction = @import("compaction");
const graph = @import("graph");

/// The model's messages. `r` is a batch's results, `n` a notice, `S` the local summary, and `B`
/// the provider's block.
const Msg = enum { p, a0, a1, a2, a3, r, s, n, S, B };
/// A reply by its number of tool calls.
const replies = [_]Msg{ .a0, .a1, .a2, .a3 };
const max_msgs = 16;

fn isHead(m: Msg) bool {
    return switch (m) {
        .p, .a0, .a1, .a2, .a3 => true,
        else => false,
    };
}

/// What the lab keeps beside the module: the engine's history and entries, the host's store, and
/// the world, rebuilt from events and the plans `step` returns.
const Lab = struct {
    state: compaction.State,
    history: [max_msgs]Msg = undefined,
    len: usize = 0,
    made: usize = 0,
    stored: usize = 0,
    pending: u8 = 0,
    steps: u32 = 0,

    fn init() Lab {
        return .{ .state = .{ .threshold = config_limit, .provider = config_provider } };
    }

    fn push(lab: *Lab, m: Msg) void {
        lab.history[lab.len] = m;
        lab.len += 1;
    }

    /// Applies one model action. Returns false when a plan contradicts the action.
    fn apply(lab: *Lab, label: []const u8) bool {
        const s = &lab.state;
        if (std.mem.eql(u8, label, "Done")) return true;
        if (std.mem.eql(u8, label, "Steer")) {
            lab.pending = 1;
            return true;
        }
        if (std.mem.eql(u8, label, "Prompt")) {
            if (compaction.step(s, .{ .prompt = 1 }) != .none) return false;
            lab.push(.p);
            lab.made += 1;
            lab.steps = 0;
            return true;
        }
        if (std.mem.eql(u8, label, "Decide")) {
            // C18: a block the model cannot read compacts whatever the estimate.
            const mode: compaction.Mode = if (s.foreign) .switch_model else .auto;
            const plan = compaction.step(
                s,
                .{ .boundary = .{ .steers = lab.pending, .tokens = lab.pending } },
            );
            switch (plan) {
                .compact => |start| {
                    if (start.mode != mode) return false;
                    lab.made += 1;
                },
                .call => |k| for (0..k) |_| {
                    lab.push(.s);
                    lab.made += 1;
                },
                else => return false,
            }
            lab.pending = 0;
            return true;
        }
        // A turn ends at a hold, or fails or is cancelled during a model call or a batch (Stop).
        if (std.mem.eql(u8, label, "Hold") or std.mem.eql(u8, label, "Stop")) {
            if (compaction.step(s, .end) != .none) return false;
            lab.made += 1;
            lab.pending = 0;
            return true;
        }
        if (std.mem.startsWith(u8, label, "Reply(")) {
            const calls = label["Reply(".len] - '0';
            const r: compaction.Reply = .{ .calls = calls, .tokens = lab.len + 1 };
            if (compaction.step(s, .{ .reply = r }) != .none) return false;
            lab.push(replies[calls]);
            lab.made += 1;
            lab.steps += 1;
            return true;
        }
        if (std.mem.eql(u8, label, "Result")) {
            // The batch's results join history as one message, with its last result's estimate,
            // as the engine counts them.
            const last = s.open == 1;
            if (compaction.step(s, .{ .result = @intFromBool(last) }) != .none) return false;
            if (last) lab.push(.r);
            lab.made += 1;
            return true;
        }
        if (std.mem.eql(u8, label, "Notice")) {
            const plan = compaction.step(s, .{ .appended = .{ .messages = 1, .tokens = 1 } });
            if (plan != .none) return false;
            lab.push(.n);
            return true;
        }
        if (std.mem.eql(u8, label, "Refused")) {
            switch (compaction.step(s, .overflow)) {
                .compact => |start| {
                    if (start.mode != .recovery) return false;
                    lab.made += 1;
                },
                .fail => {
                    lab.made += 1;
                    lab.pending = 0;
                },
                else => return false,
            }
            return true;
        }
        if (std.mem.eql(u8, label, "SummaryOk")) {
            const cut = s.cut;
            const tokens = 1 + (s.len - cut) + s.held;
            // C19: the summary counts one token and replaces two, so it shrinks history.
            const summary: compaction.Summary = .{
                .tokens = tokens,
                .summary = 1,
                .replaced = 2,
                .held = s.held,
            };
            const plan = compaction.step(s, .{ .summarized = summary });
            if (plan != .commit or plan.commit.cut != cut) return false;
            const head: Msg = if (plan.commit.block) .B else .S;
            lab.len = compaction.pack(Msg, lab.history[0..lab.len], plan.commit.cut, head).len;
            for (0..plan.commit.steers) |_| lab.push(.s);
            lab.made += 1;
            return true;
        }
        if (std.mem.eql(u8, label, "SummaryNoShrink")) {
            // C19: a summary as large as what it replaces never replaces it.
            const summary: compaction.Summary = .{
                .tokens = 1,
                .summary = 1,
                .replaced = 1,
                .held = s.held,
            };
            switch (compaction.step(s, .{ .summarized = summary })) {
                .discard => |steers| {
                    for (0..steers) |_| lab.push(.s);
                    lab.made += 1;
                },
                .fail => {
                    lab.made += 1;
                    lab.pending = 0;
                },
                else => return false,
            }
            return true;
        }
        if (std.mem.eql(u8, label, "SummaryFail") or std.mem.eql(u8, label, "SummaryCancel")) {
            const event: compaction.Event = if (label[7] == 'F') .failed else .cancelled;
            // C16: a failed block asks for the local summary and makes no record.
            if (event == .failed and s.asking == .provider) {
                return compaction.step(s, event) == .local;
            }
            if (compaction.step(s, event) != .fail) return false;
            lab.made += 1;
            lab.pending = 0;
            return true;
        }
        if (std.mem.eql(u8, label, "ManualCompact")) {
            const plan = compaction.step(s, .compact);
            if (plan != .compact or plan.compact.mode != .manual) return false;
            lab.made += 1;
            return true;
        }
        if (std.mem.eql(u8, label, "Switch")) {
            return compaction.step(s, .{ .switched = true }) == .none;
        }
        if (std.mem.eql(u8, label, "Land")) {
            if (compaction.step(s, .stored) != .none) return false;
            lab.stored += 1;
            return true;
        }
        std.debug.panic("unmapped action {s}", .{label});
    }
};

/// The model's `Cut(hist)`, from the lab's history.
fn cutOf(history: []const Msg) u32 {
    var i = history.len;
    while (i > 0) : (i -= 1) if (isHead(history[i - 1])) return @intCast(i - 1);
    return 0;
}

/// A string value without its escaped quotes.
fn text(node: graph.Node, name: []const u8) []const u8 {
    const v = node.get(name);
    if (std.mem.startsWith(
        u8,
        v,
        "\\\"",
    ) and std.mem.endsWith(u8, v, "\\\"")) return v[2 .. v.len - 2];
    return v;
}

/// The number of items in a tuple whose items may be tuples.
fn items(value: []const u8) usize {
    if (std.mem.eql(u8, value, "<<>>")) return 0;
    var depth: usize = 0;
    var count: usize = 1;
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        if (std.mem.startsWith(u8, value[i..], "<<")) {
            depth += 1;
            i += 1;
        } else if (std.mem.startsWith(u8, value[i..], ">>")) {
            depth -= 1;
            i += 1;
        } else if (value[i] == ',' and depth == 1) count += 1;
    }
    return count;
}

/// The refinement mapping: the model's variables as a function of the module's state and the
/// world the lab rebuilt from its plans. `ph`, `open`, `fresh`, `rapid`, `rounds`, `recovered`,
/// `foreign`, `ccut`, `mode`, `asking`, `held`, and the count of `unstored` are the module's own
/// fields.
/// `hist` is the lab's history, which the module's length, estimate, cut, and summary flag must
/// match. The ghost variables are the model's checks and have no counterpart.
fn refines(lab: *const Lab, node: graph.Node) ?[]const u8 {
    const s = lab.state;
    const hist = node.get("hist");
    if (lab.len != graph.tupleLen(hist)) return "hist";
    for (lab.history[0..lab.len], 0..) |m, k| if (!std.mem.eql(
        u8,
        @tagName(m),
        graph.element(hist, k),
    )) return "hist";
    if (s.len != lab.len or s.estimate != lab.len) return "len";
    const headed = lab.len > 0 and (lab.history[0] == .S or lab.history[0] == .B);
    if (s.summary != headed) return "summary";
    if (!std.mem.eql(u8, @tagName(s.phase), text(node, "ph"))) return "ph";
    if (s.open != node.int("open")) return "open";
    if (lab.steps != node.int("steps")) return "steps";
    if (s.fresh != node.boolean("fresh")) return "fresh";
    if (s.rapid != node.int("rapid")) return "rapid";
    if (s.rounds != node.int("rounds")) return "rounds";
    if (s.recovered != node.boolean("recovered")) return "recovered";
    if (s.foreign != node.boolean("foreign")) return "foreign";
    if (s.held != node.int("held")) return "held";
    if (lab.pending != node.int("pending")) return "pending";
    if (s.phase == .compacting) {
        if (s.cut != node.int("ccut")) return "ccut";
        // The model's mode "switch" is the module's `switch_model`, since `switch` is a keyword.
        const mode = if (s.mode == .switch_model) "switch" else @tagName(s.mode);
        if (!std.mem.eql(u8, mode, text(node, "mode"))) return "mode";
        if (!std.mem.eql(u8, @tagName(s.asking), text(node, "asking"))) return "asking";
    }
    if ((s.phase == .tools or s.phase == .call) and s.anchor != cutOf(
        lab.history[0..lab.len],
    )) return "anchor";
    if (s.made != lab.made or s.stored != lab.stored) return "made";
    if (s.made - s.stored != items(node.get("unstored"))) return "unstored";
    return null;
}

/// Sends every event the model has no edge for in this state to a copy of the module, and
/// requires the plan named and an unchanged state. Returns the event that failed.
fn probe(lab: *const Lab) ?[]const u8 {
    const s = lab.state;
    // C1: a boundary during a batch waits.
    if (s.phase == .tools and s.open > 0 and !unchanged(
        s,
        .{ .boundary = .{} },
        .none,
    )) return "boundary";
    if (s.phase != .idle and !unchanged(s, .compact, .busy)) return "compact";
    if (s.phase == .idle and s.len <= @intFromBool(
        s.summary and !s.foreign,
    ) and !unchanged(s, .compact, .none)) return "compact";
    if (s.phase != .compacting or s.stored < s.made) {
        if (!unchanged(s, .{ .summarized = .{ .tokens = 1, .summary = 1, .replaced = 2, .held = 0 } }, .none)) return "summarized";
    }
    if (s.phase != .compacting) {
        if (!unchanged(s, .failed, .none)) return "failed";
        if (!unchanged(s, .cancelled, .none)) return "cancelled";
    }
    return null;
}

fn unchanged(
    before: compaction.State,
    event: compaction.Event,
    want: std.meta.Tag(compaction.Plan),
) bool {
    var after = before;
    if (compaction.step(&after, event) != want) return false;
    return std.meta.eql(before, after);
}

const Failure = error{Mismatch};

/// The config's `Limit`, from the command line.
var config_limit: u64 = 0;
/// The config's `Provider`, from the command line.
var config_provider: bool = false;

fn replay(g: graph.Graph, path: []const usize, lab: *Lab) Failure!void {
    lab.* = Lab.init();
    if (refines(lab, g.nodes[g.initials[0]])) |field| return report(g, path, 0, field, lab);
    for (path, 1..) |e, i| {
        const edge = g.edges[e];
        if (!lab.apply(edge.label)) return report(g, path, i, "plan", lab);
        if (refines(lab, g.nodes[edge.to])) |field| return report(g, path, i, field, lab);
        if (probe(lab)) |event| return report(g, path, i, event, lab);
    }
}

fn report(
    g: graph.Graph,
    path: []const usize,
    at: usize,
    field: []const u8,
    lab: *const Lab,
) Failure {
    std.debug.print("MISMATCH on {s} after {d} steps:", .{ field, at });
    for (path[0..at]) |e| std.debug.print(" {s}", .{g.edges[e].label});
    const s = lab.state;
    std.debug.print(
        "\n  module: phase={s} len={d} anchor={d} cut={d} open={d} made={d} stored={d} " ++
            "history={any}\n",
        .{
            @tagName(s.phase),
            s.len,
            s.anchor,
            s.cut,
            s.open,
            s.made,
            s.stored,
            lab.history[0..lab.len],
        },
    );
    if (at > 0) {
        const node = g.nodes[g.edges[path[at - 1]].to];
        std.debug.print(
            "  model:  ph={s} hist={s} open={s} unstored={s}\n",
            .{ node.get("ph"), node.get("hist"), node.get("open"), node.get("unstored") },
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
    if (args.len != 4) {
        std.debug.print("usage: compaction_lab <graph.dot> <Limit> <Provider>\n", .{});
        std.process.exit(2);
    }
    config_limit = try std.fmt.parseInt(u64, args[2], 10);
    config_provider = std.mem.eql(u8, args[3], "1");
    const dot = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 31));
    const g = try graph.Graph.parse(arena, dot);
    if (g.initials.len != 1) return error.OneInitialState;

    // Every edge, by the shortest path to its source.
    var lab: Lab = undefined;
    var walked: usize = 0;
    var path: std.ArrayList(usize) = .empty;
    for (g.edges, 0..) |edge, e| {
        try pathInto(g, &path, arena, edge.from);
        try path.append(arena, e);
        replay(g, path.items, &lab) catch std.process.exit(1);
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
        replay(g, path.items, &lab) catch std.process.exit(1);
    }
    std.debug.print(
        "conformance: {d} states, {d} edges walked, {d} random walks of up to 60 steps\n",
        .{ g.nodes.len, walked, walks },
    );
}
