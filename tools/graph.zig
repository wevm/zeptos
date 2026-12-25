//! Reads the state graph TLC writes with `-dump dot,actionlabels`. Each node is a state of
//! named variables, each edge an action label. A graph may have several initial states. A lab
//! replays every edge through the real
//! module and compares states.
//!
//! Values are kept as text: numbers, strings without their quotes, TRUE or FALSE, and tuples
//! such as `<<0, 1>>`, which `element` splits. A lab maps them to the module's own fields.
const std = @import("std");

pub const Var = struct { name: []const u8, value: []const u8 };

pub const Node = struct {
    id: []const u8,
    vars: []Var,
    initial: bool,

    pub fn get(self: Node, name: []const u8) []const u8 {
        for (self.vars) |v| if (std.mem.eql(u8, v.name, name)) return v.value;
        std.debug.panic("state has no variable {s}", .{name});
    }

    pub fn int(self: Node, name: []const u8) u32 {
        return std.fmt.parseInt(
            u32,
            self.get(name),
            10,
        ) catch std.debug.panic("{s} is not a number", .{name});
    }

    pub fn boolean(self: Node, name: []const u8) bool {
        return std.mem.eql(u8, self.get(name), "TRUE");
    }
};

/// Item `k` of a tuple value such as `<<\"a\", \"b\">>` or `<<FALSE, TRUE>>`, with a string's
/// escaped quotes removed. Items must not contain ", " themselves.
pub fn element(value: []const u8, k: usize) []const u8 {
    if (!std.mem.startsWith(u8, value, "<<") or !std.mem.endsWith(u8, value, ">>")) std.debug.panic(
        "{s} is not a tuple",
        .{value},
    );
    var items = std.mem.splitSequence(u8, value[2 .. value.len - 2], ", ");
    var i: usize = 0;
    while (items.next()) |item| : (i += 1) {
        if (i != k) continue;
        if (std.mem.startsWith(
            u8,
            item,
            "\\\"",
        ) and std.mem.endsWith(u8, item, "\\\"")) return item[2 .. item.len - 2];
        return item;
    }
    std.debug.panic("{s} has no item {d}", .{ value, k });
}

/// The number of items in a tuple value.
pub fn tupleLen(value: []const u8) usize {
    if (std.mem.eql(u8, value, "<<>>")) return 0;
    return std.mem.count(u8, value, ", ") + 1;
}

pub const Edge = struct { from: usize, to: usize, label: []const u8 };

pub const Graph = struct {
    nodes: []Node,
    edges: []Edge,
    /// The initial states, in file order.
    initials: []usize,
    /// `outgoing[n]`: the edges that leave node `n`.
    outgoing: []const []const usize,
    /// `parent[n]`: the last edge of a shortest path from the nearest initial state to `n`, or
    /// null for an initial or unreachable state.
    parent: []const ?usize,

    /// Every slice borrows `text` or `arena`.
    pub fn parse(arena: std.mem.Allocator, text: []const u8) !Graph {
        var nodes: std.ArrayList(Node) = .empty;
        var edges: std.ArrayList(
            struct { from: []const u8, to: []const u8, label: []const u8 },
        ) = .empty;
        var wrapped: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            const id = line[0..space];
            if (id.len == 0 or !(std.ascii.isDigit(id[0]) or id[0] == '-')) continue;
            const rest = line[space + 1 ..];
            if (std.mem.startsWith(u8, rest, "-> ")) {
                const to_end = std.mem.indexOfScalar(u8, rest[3..], ' ') orelse continue;
                const to = rest[3..][0..to_end];
                const label = attribute(rest, "label=\"") orelse continue;
                try edges.append(arena, .{ .from = id, .to = to, .label = label });
            } else if (attribute(rest, "label=\"")) |label| {
                try nodes.append(arena, .{
                    .id = id,
                    .vars = try parseVars(arena, &wrapped, label),
                    .initial = std.mem.indexOf(u8, rest, "style = filled") != null,
                });
            }
        }
        var index: std.StringHashMapUnmanaged(usize) = .empty;
        var initials: std.ArrayList(usize) = .empty;
        for (nodes.items, 0..) |node, i| {
            try index.put(arena, node.id, i);
            if (node.initial) try initials.append(arena, i);
        }
        if (initials.items.len == 0) return error.NoInitialState;
        const out = try arena.alloc(Edge, edges.items.len);
        for (edges.items, out) |edge, *slot| {
            slot.* = .{
                .from = index.get(edge.from) orelse return error.UnknownNode,
                .to = index.get(edge.to) orelse return error.UnknownNode,
                .label = edge.label,
            };
        }

        // Outgoing edges per node, then one breadth-first search from every initial state.
        const counts = try arena.alloc(usize, nodes.items.len);
        @memset(counts, 0);
        for (out) |edge| counts[edge.from] += 1;
        const outgoing = try arena.alloc([]usize, nodes.items.len);
        for (outgoing, counts) |*slot, count| slot.* = try arena.alloc(usize, count);
        @memset(counts, 0);
        for (out, 0..) |edge, e| {
            outgoing[edge.from][counts[edge.from]] = e;
            counts[edge.from] += 1;
        }
        const parent = try arena.alloc(?usize, nodes.items.len);
        @memset(parent, null);
        const seen = try arena.alloc(bool, nodes.items.len);
        @memset(seen, false);
        var queue: std.ArrayList(usize) = .empty;
        for (initials.items) |i| {
            seen[i] = true;
            try queue.append(arena, i);
        }
        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            for (outgoing[queue.items[head]]) |e| {
                const to = out[e].to;
                if (seen[to]) continue;
                seen[to] = true;
                parent[to] = e;
                try queue.append(arena, to);
            }
        }
        return .{
            .nodes = nodes.items,
            .edges = out,
            .initials = initials.items,
            .outgoing = outgoing,
            .parent = parent,
        };
    }

    /// The shortest path of edges from the nearest initial state to `target`.
    pub fn pathTo(self: Graph, arena: std.mem.Allocator, target: usize) ![]const usize {
        var path: std.ArrayList(usize) = .empty;
        var at = target;
        while (self.parent[at]) |e| : (at = self.edges[e].from) try path.append(arena, e);
        if (!self.nodes[at].initial) return error.Unreachable;
        std.mem.reverse(usize, path.items);
        return path.items;
    }
};

/// The text of `key"…"` in `rest`, without TLC's escapes resolved.
fn attribute(rest: []const u8, key: []const u8) ?[]const u8 {
    const start = (std.mem.indexOf(u8, rest, key) orelse return null) + key.len;
    var i = start;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '\\') {
            i += 1;
            continue;
        }
        if (rest[i] == '"') return rest[start..i];
    }
    return null;
}

/// Splits `/\ name = value\n/\ ...` (with TLC's escaped newlines and quotes) into variables.
/// `wrapped` collects a value TLC wrapped onto several lines, and is empty between values, so a
/// wrapped value costs its length once, not once per line.
fn parseVars(arena: std.mem.Allocator, wrapped: *std.ArrayList(u8), label: []const u8) ![]Var {
    std.debug.assert(wrapped.items.len == 0);
    var vars: std.ArrayList(Var) = .empty;
    var parts = std.mem.splitSequence(u8, label, "\\n");
    while (parts.next()) |part| {
        // TLC wraps a long value onto lines that do not start with `/\`.
        if (!std.mem.startsWith(u8, part, "/\\") and vars.items.len > 0) {
            if (wrapped.items.len == 0) try wrapped.appendSlice(
                arena,
                vars.items[vars.items.len - 1].value,
            );
            try wrapped.append(arena, ' ');
            try wrapped.appendSlice(arena, std.mem.trim(u8, part, " "));
            continue;
        }
        try unwrap(arena, wrapped, vars.items);
        const line = std.mem.trimStart(u8, part, "/\\ ");
        const eq = std.mem.indexOf(u8, line, " = ") orelse continue;
        var value = line[eq + 3 ..];
        if (std.mem.startsWith(
            u8,
            value,
            "\\\"",
        ) and std.mem.endsWith(u8, value, "\\\"")) value = value[2 .. value.len - 2];
        try vars.append(arena, .{ .name = line[0..eq], .value = value });
    }
    try unwrap(arena, wrapped, vars.items);
    std.debug.assert(wrapped.items.len == 0);
    return vars.items;
}

/// Ends the last of `vars` with the lines in `wrapped`, if any, and empties `wrapped`.
fn unwrap(arena: std.mem.Allocator, wrapped: *std.ArrayList(u8), vars: []Var) !void {
    if (wrapped.items.len == 0) return;
    std.debug.assert(vars.len > 0);
    vars[vars.len - 1].value = try arena.dupe(u8, wrapped.items);
    wrapped.clearRetainingCapacity();
}

test "a TLC dot line parses into a node with its variables, and an edge with its label" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const dot =
        \\1 [label="/\\ phase = \"queued\"\n/\\ sent = 0\n/\\ inflight = FALSE",style = filled]
        \\1 -> -2 [label="Start",color="black",fontcolor="black"];
        \\-2 [label="/\\ phase = \"calling\"\n/\\ sent = 1\n/\\ inflight = TRUE",tooltip="x"];
    ;
    const graph = try Graph.parse(arena.allocator(), dot);
    try std.testing.expectEqual(@as(usize, 2), graph.nodes.len);
    try std.testing.expectEqual(@as(usize, 1), graph.initials.len);
    try std.testing.expectEqualStrings("queued", graph.nodes[graph.initials[0]].get("phase"));
    try std.testing.expectEqual(@as(u32, 1), graph.nodes[graph.edges[0].to].int("sent"));
    try std.testing.expect(graph.nodes[graph.edges[0].to].boolean("inflight"));
    try std.testing.expectEqualStrings("Start", graph.edges[0].label);
}

test "a value TLC wraps onto several lines parses whole" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const dot =
        \\1 [label="/\\ log = << [step |-> 1],\n   [step |-> 2] >>\n/\\ pc = 1",style = filled]
    ;
    const graph = try Graph.parse(arena.allocator(), dot);
    try std.testing.expectEqualStrings(
        "<< [step |-> 1], [step |-> 2] >>",
        graph.nodes[0].get("log"),
    );
    try std.testing.expectEqual(@as(u32, 1), graph.nodes[0].int("pc"));
}
