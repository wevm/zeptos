//! The prompt queue of `src/core/queue.zig` under a script of events.
const std = @import("std");
const queue = @import("core").queue;
const cores = @import("probe_cores.zig");

export fn probe_queue(ptr: ?[*]const u8, len: u32) ?*anyopaque {
    return cores.run(ptr, len, body);
}

fn body(_: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) !void {
    var state: queue.State = .{ .limit = s.below(64) + 1, .steer_limit = s.below(64) + 1 };
    while (s.more()) {
        const kind = s.below(9);
        const id: u32 = s.below(80);
        const event: queue.Event = switch (kind) {
            0 => .{ .send = .{ .id = id, .steer = s.flag() } },
            1 => .{ .resend = .{ .id = id, .steer = s.flag() } },
            2 => .{ .steer = id },
            3 => .{ .move = .{ .id = id, .before = if (s.flag()) s.below(80) else null } },
            4 => .{ .cancel = id },
            5 => .start,
            6 => .next_call,
            7 => .hold,
            else => .{ .end = @fromBackingInt(s.below(3)) },
        };
        const queued = state.queue[0..state.queued];
        switch (event) {
            .send => if (std.mem.indexOfScalar(u32, queued, id) != null or (state.turn != .idle and state.running == id)) continue,
            .end => |outcome| if (outcome == .completed and state.pending > 0) continue,
            else => {},
        }
        switch (queue.step(&state, event)) {
            .start => |next| try w.print("Plan.Start {{ id: {d} }}", .{next}),
            .read => |ids| {
                try w.writeAll("Plan.Read { ids: ");
                try cores.show(w, ids);
                try w.writeAll(" }");
            },
            inline else => |_, tag| {
                try w.writeAll("Plan.");
                try cores.pascal(w, @tagName(tag));
            },
        }
        try w.print(" {d} {d} {d} ", .{ state.limit, state.steer_limit, state.taken });
        try cores.show(w, state.turn);
        try w.print(" {d} ", .{state.running});
        try cores.show(w, @as([]const u32, state.queue[0..state.queued]));
        try cores.show(w, @as([]const u32, state.steers[0..state.pending]));
        try w.writeAll("\n");
    }
}
