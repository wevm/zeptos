//! The tool calls of one reply in `src/core/tools.zig` under a script of events.
const std = @import("std");
const tools = @import("core").tools;
const cores = @import("probe_cores.zig");

export fn probe_tools(ptr: ?[*]const u8, len: u32) ?*anyopaque {
    return cores.run(ptr, len, body);
}

fn body(arena: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) !void {
    const parallel = s.flag();
    const calls = try arena.alloc(tools.Call, @as(usize, s.below(8)) + 1);
    for (calls) |*call| call.* = .{ .gated = s.flag(), .safe = s.flag() };
    var reply: tools.Reply = .init(calls, parallel);
    while (s.more()) {
        const event: tools.Event = switch (s.below(6)) {
            0 => .start,
            1, 2 => .{ .permitted = .{ .index = s.below(10), .allowed = s.flag() } },
            3, 4 => .{ .ran = .{ .index = s.below(10), .ok = s.flag() } },
            else => .cancel,
        };
        const plan = tools.step(&reply, event);
        if (plan.finished) {
            try w.writeAll("Plan.Finished");
        } else if (plan.run) |index| {
            try w.print("Plan.Run {{ index: {d} }}", .{index});
        } else if (plan.started_end > plan.started_begin) {
            try w.print("Plan.Started {{ from: {d}, to: {d} }}", .{ plan.started_begin, plan.started_end });
        } else try w.writeAll("Plan.None");
        try w.writeAll(" ");
        try cores.show(w, reply);
        try w.writeAll("\n");
    }
}
