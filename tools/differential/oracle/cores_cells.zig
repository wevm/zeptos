//! The Code Mode cells of a turn in `src/core/cells.zig` under a script of events.
const std = @import("std");
const cells = @import("core").cells;
const cores = @import("probe_cores.zig");

export fn probe_cells(ptr: ?[*]const u8, len: u32) ?*anyopaque {
    return cores.run(ptr, len, body);
}

fn body(_: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) !void {
    var state: cells.State = .{ .limit = s.below(9) };
    while (s.more()) {
        const kind = s.below(9);
        const at = s.below(8);
        const count = s.int(u8);
        const slot = &state.slots[at];
        const lives = slot.id != 0 and !slot.ended;
        const event: cells.Event = switch (kind) {
            0 => .{ .exec = count },
            1 => .{ .next = count },
            2 => thaw: {
                const id: u32 = @as(u32, at) + 1;
                const live = for (state.slots) |other| {
                    if (other.id == id) break true;
                } else false;
                if (live) continue;
                break :thaw .{ .thaw = id };
            },
            3 => if (lives and slot.busy) .{ .report = .{ .slot = at, .ended = count % 4 == 0, .calls = count / 4 % 3, .output = count >= 128 } } else continue,
            4 => if (lives and slot.nested > 0) .{ .settled = at } else continue,
            5 => if (lives and slot.timer) .{ .fired = .{ .slot = at, .quiet = count % 2 == 0 } } else continue,
            // Most calls name the cell of a slot.
            6, 7 => .{ .wait = .{ .call = count, .id = if (count % 8 == 0) at else slot.id, .terminate = kind == 7 } },
            else => .end,
        };
        const plan = cells.step(&state, event);
        try w.print("{d} {} {} {} {} {} {d} Timer.", .{ plan.slot, plan.start, plan.resolve, plan.stop, plan.abandon, plan.free, plan.dropped });
        try cores.pascal(w, @tagName(plan.timer));
        try w.writeAll(" Answer.");
        try cores.pascal(w, @tagName(plan.result));
        if (plan.call == cells.no_call) try w.writeAll(" -") else try w.print(" {d}", .{plan.call});
        try w.print(" | {d}", .{state.next_id});
        for (state.slots) |c| {
            if (c.id == 0) continue;
            try w.print(" {d}", .{c.id});
            if (c.observer == cells.no_call) try w.writeAll(" -") else try w.print(" {d}", .{c.observer});
            try w.print(" {} {} {} {} {d} {d};", .{ c.ended, c.busy, c.timer, c.holding, c.nested, c.settled });
        }
        try w.writeAll("\n");
    }
}
