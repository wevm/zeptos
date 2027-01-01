//! The turn loop of `src/core/turn.zig` under a script of events.
const std = @import("std");
const turn = @import("core").turn;
const cores = @import("probe_cores.zig");

export fn probe_turn(ptr: ?[*]const u8, len: u32) ?*anyopaque {
    return cores.run(ptr, len, body);
}

fn body(_: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) !void {
    var state: turn.State = .{ .max_continues = s.below(4), .max_calls = @as(u32, s.below(12)) + 1 };
    while (s.more()) {
        const event: turn.Event = switch (s.below(11)) {
            0 => .{ .start = .{ .schema = s.flag(), .stop = s.flag() } },
            1 => .{ .reply = s.int(u16) },
            2 => .{ .reply = 0 },
            3 => .cut_off,
            4 => .model_failed,
            5 => .tool_done,
            6 => .output,
            7 => .{ .held = s.flag() },
            8 => .{ .stopped = s.flag() },
            9 => .cancel,
            else => .yield,
        };
        const plan = turn.step(&state, event);
        // The cap ends an enforcing send, which the Blood plan does not tell apart from any other end.
        if (plan.finished) {
            try w.writeAll("Plan.Finished");
        } else if (plan.send) {
            try w.print("Plan.Send {{ enforce: {} }}", .{plan.enforce});
        } else if (plan.run_tools > 0) {
            try w.print("Plan.RunTools {{ calls: {d} }}", .{plan.run_tools});
        } else try w.writeAll(if (plan.hold) "Plan.Hold" else if (plan.stop) "Plan.Stop" else if (plan.yielded) "Plan.Yielded" else "Plan.None");
        try w.writeAll(" ");
        try cores.show(w, state);
        try w.writeAll("\n");
    }
}
