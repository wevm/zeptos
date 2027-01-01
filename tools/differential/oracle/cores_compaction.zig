//! The compaction of `src/core/compaction.zig` under a script of events, with a history of numbers
//! that `pack` rewrites at each commit, and its threshold.
const std = @import("std");
const compaction = @import("core").compaction;
const cores = @import("probe_cores.zig");

export fn probe_compaction(ptr: ?[*]const u8, len: u32) ?*anyopaque {
    return cores.run(ptr, len, body);
}

fn body(arena: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) !void {
    const rule: compaction.Rule = @fromBackingInt(s.below(3));
    const window = s.int(u64) +| 1;
    const limit = if (s.flag()) s.int(u64) else null;
    const most = compaction.threshold(window, limit, rule);
    try w.print("{d}\n", .{most});
    var history: std.ArrayList(u32) = .empty;
    const held = s.below(6);
    for (0..held) |i| try history.append(arena, @intCast(i));
    const summary = s.flag() and held > 0;
    var state: compaction.State = .{
        .threshold = if (s.flag()) most else null,
        .provider = s.flag(),
        .summary = summary,
        .len = held,
        .anchor = s.below(held + 1),
    };
    var next: u32 = 100;
    while (s.more()) {
        const kind = s.below(13);
        const tokens: u64 = s.int(u16);
        const count = s.below(4);
        const event: compaction.Event = switch (kind) {
            0 => if (state.phase == .idle) .{ .prompt = tokens } else continue,
            1 => if (state.phase == .call and state.stored == state.made)
                .{ .reply = .{ .calls = count, .tokens = tokens, .message = count > 0 or tokens % 2 == 0 } }
            else
                continue,
            2 => if (state.phase == .tools and state.open > 0) .{ .result = tokens } else continue,
            3 => if (state.phase == .tools and state.open == 0) .{ .appended = .{ .messages = count, .tokens = tokens } } else continue,
            4, 5 => boundary: {
                const logged: compaction.Logged = if (kind == 4) .none else if (tokens % 2 == 0) .call else .compact;
                // A log holds a summary only where one could start.
                const floor: u32 = @intFromBool(state.summary and !state.foreign);
                if (logged == .compact and state.anchor <= floor) continue;
                break :boundary .{ .boundary = .{ .steers = count, .tokens = tokens, .logged = logged } };
            },
            6 => if (state.phase == .call) .overflow else continue,
            7 => .{ .summarized = .{ .tokens = tokens, .summary = tokens, .replaced = @as(u64, count) * 20_000, .held = count } },
            8 => if (tokens % 2 == 0) .failed else .cancelled,
            9 => .compact,
            10 => if (state.phase == .tools or state.phase == .call) .end else continue,
            11 => {
                while (state.stored < state.made) _ = compaction.step(&state, .stored);
                continue;
            },
            else => if (state.phase == .idle and (count % 2 == 0 or state.summary)) .{ .switched = count % 2 == 1 } else continue,
        };
        const plan = compaction.step(&state, event);
        switch (plan) {
            .call => |steers| try w.print("Plan.Call {{ steers: {d} }}", .{steers}),
            .discard => |steers| try w.print("Plan.Discard {{ steers: {d} }}", .{steers}),
            .compact => |c| {
                try w.print("Plan.Compact {{ cut: {d}, mode: ", .{c.cut});
                try cores.show(w, c.mode);
                try w.writeAll(", asking: ");
                try cores.show(w, c.asking);
                try w.print(", steers: {d} }}", .{c.steers});
            },
            .commit => |c| {
                try w.print("Plan.Commit {{ cut: {d}, steers: {d}, block: {} }}", .{ c.cut, c.steers, c.block });
                if (c.cut > 0) {
                    history.items = compaction.pack(u32, history.items, c.cut, 7);
                } else try history.insert(arena, 0, 7);
            },
            inline else => |_, tag| {
                try w.writeAll("Plan.");
                try cores.pascal(w, @tagName(tag));
            },
        }
        // The engine appends what the core counts.
        while (history.items.len < state.len) : (next += 1) try history.append(arena, next);
        try w.writeAll(" ");
        try cores.show(w, state);
        try cores.show(w, @as([]const u32, history.items));
        try w.writeAll("\n");
    }
}
