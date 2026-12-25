//! Conformance lab for `src/core/turn.zig` against `specs/001-turn/tla/Turn.tla`.
//!
//! Usage: turn_lab <graph.dot>
//!
//! Walks the real module along every edge of TLC's state graph (the shortest path to the edge's
//! source, then the edge) and along seeded random walks, and after each step compares the
//! module's state with the model's through `refines`. A mismatch prints the path and exits 1.
const std = @import("std");
const turn = @import("turn");
const graph = @import("graph");

/// The event the module sees for one model action, or null for a world-only action.
fn eventFor(label: []const u8) ?turn.Event {
    if (std.mem.startsWith(u8, label, "Start(")) {
        const comma = std.mem.indexOfScalar(
            u8,
            label,
            ',',
        ) orelse std.debug.panic("bad label {s}", .{label});
        return .{
            .start = .{
                .schema = isTrue(label[6..comma]),
                .stop = isTrue(label[comma + 1 .. label.len - 1]),
            },
        };
    }
    if (std.mem.eql(u8, label, "Stopped(TRUE)")) return .{ .stopped = true };
    if (std.mem.eql(u8, label, "Stopped(FALSE)")) return .{ .stopped = false };
    if (std.mem.eql(u8, label, "Output")) return .output;
    if (std.mem.eql(u8, label, "ModelFailed")) return .model_failed;
    if (std.mem.eql(u8, label, "ToolDone")) return .tool_done;
    if (std.mem.eql(u8, label, "Cancel")) return .cancel;
    if (std.mem.eql(u8, label, "Held(TRUE)")) return .{ .held = true };
    if (std.mem.eql(u8, label, "Held(FALSE)")) return .{ .held = false };
    if (std.mem.eql(u8, label, "Yield")) return .yield;
    if (std.mem.eql(u8, label, "Done")) return null;
    if (std.mem.startsWith(u8, label, "Reply(")) {
        const n = std.fmt.parseInt(
            u16,
            label[6 .. label.len - 1],
            10,
        ) catch std.debug.panic("bad label {s}", .{label});
        return .{ .reply = n };
    }
    std.debug.panic("unmapped action {s}", .{label});
}

fn isTrue(text: []const u8) bool {
    if (std.mem.eql(u8, text, "TRUE")) return true;
    if (std.mem.eql(u8, text, "FALSE")) return false;
    std.debug.panic("bad boolean {s}", .{text});
}

/// `MaxContinues` in `specs/001-turn/tla/*.cfg`. The module's own cap is Claude Code's 8, so the
/// lab sets the model's smaller bound on each state it walks.
const model_max_continues: u8 = 2;

/// `MaxCalls` in `specs/001-turn/tla/*.cfg`, which the lab sets as the module's `max_calls`.
const model_max_calls: u32 = 5;

/// The refinement mapping: the model's variables as a function of the module's state.
/// `inflight` in the model is "phase is calling" in the module, since the module sends exactly
/// when it enters calling. `cancelled`, `sentAfterCancel`, `callAfterOutput`, `enforcements`, and
/// `stopEnded` are world facts or histories the module does not keep. The lab checks them through
/// the laws
/// instead.
fn refines(state: turn.State, node: graph.Node) ?[]const u8 {
    if (!std.mem.eql(u8, @tagName(state.phase), node.get("phase"))) return "phase";
    if (state.pending != node.int("pending")) return "pending";
    if (state.sent != node.int("sent")) return "sent";
    if ((state.phase == .calling) != node.boolean("inflight")) return "inflight";
    if (state.schema != node.boolean("schema")) return "schema";
    if (state.output != node.boolean("output")) return "output";
    if (state.enforced != node.boolean("enforced")) return "enforced";
    if (state.stop != node.boolean("stop")) return "stop";
    if (state.continues != node.int("continues")) return "continues";
    return null;
}

const Failure = error{Mismatch};

fn replay(g: graph.Graph, path: []const usize) Failure!void {
    var state: turn.State = .{
        .max_continues = model_max_continues,
        .max_calls = model_max_calls,
    };
    if (refines(state, g.nodes[g.initials[0]])) |field| return report(g, path, 0, field, state);
    for (path, 1..) |e, i| {
        const edge = g.edges[e];
        if (eventFor(edge.label)) |event| _ = turn.step(&state, event);
        if (refines(state, g.nodes[edge.to])) |field| return report(g, path, i, field, state);
    }
}

fn report(
    g: graph.Graph,
    path: []const usize,
    at: usize,
    field: []const u8,
    state: turn.State,
) Failure {
    std.debug.print("MISMATCH on {s} after {d} steps:", .{ field, at });
    for (path[0..at]) |e| std.debug.print(" {s}", .{g.edges[e].label});
    std.debug.print(
        "\n  module: phase={s} pending={d} sent={d} schema={} output={} enforced={} stop={}" ++
            " continues={d}\n",
        .{
            @tagName(state.phase),
            state.pending,
            state.sent,
            state.schema,
            state.output,
            state.enforced,
            state.stop,
            state.continues,
        },
    );
    return error.Mismatch;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: turn_lab <graph.dot>\n", .{});
        std.process.exit(2);
    }
    const arena = init.arena.allocator();
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(256 << 20));
    const g = try graph.Graph.parse(arena, text);

    // Every edge, by the shortest path to its source.
    var walked: usize = 0;
    for (g.edges, 0..) |edge, e| {
        const prefix = try g.pathTo(arena, edge.from);
        const path = try std.mem.concat(arena, usize, &.{ prefix, &.{e} });
        replay(g, path) catch std.process.exit(1);
        walked += 1;
    }

    // Seeded random walks, preferring edges taken less often.
    var rng: std.Random.DefaultPrng = .init(20261117);
    const random = rng.random();
    const taken = try arena.alloc(u32, g.edges.len);
    @memset(taken, 0);
    var walks: usize = 0;
    var out: std.ArrayList(usize) = .empty;
    while (walks < 300) : (walks += 1) {
        out.clearRetainingCapacity();
        var at = g.initials[0];
        for (0..60) |_| {
            var total: f64 = 0;
            for (g.edges, 0..) |edge, e| if (edge.from == at) {
                total += 1.0 / @as(f64, @floatFromInt(1 + taken[e]));
            };
            if (total == 0) break;
            var pick = random.float(f64) * total;
            const chosen = for (g.edges, 0..) |edge, e| {
                if (edge.from != at) continue;
                pick -= 1.0 / @as(f64, @floatFromInt(1 + taken[e]));
                if (pick <= 0) break e;
            } else blk: {
                var last: usize = 0;
                for (g.edges, 0..) |edge, e| if (edge.from == at) {
                    last = e;
                };
                break :blk last;
            };
            taken[chosen] += 1;
            try out.append(arena, chosen);
            at = g.edges[chosen].to;
        }
        replay(g, out.items) catch std.process.exit(1);
    }
    std.debug.print(
        "conformance: {d} states, {d} edges walked, {d} random walks of up to 60 steps\n",
        .{ g.nodes.len, walked, walks },
    );
}
