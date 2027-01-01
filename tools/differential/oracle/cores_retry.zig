//! The attempts of one model call in `src/core/retry.zig` under a script of events.
const std = @import("std");
const retry = @import("core").retry;
const cores = @import("probe_cores.zig");

export fn probe_retry(ptr: ?[*]const u8, len: u32) ?*anyopaque {
    return cores.run(ptr, len, body);
}

fn body(_: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) !void {
    var state: retry.State = .{ .tools_off = s.flag(), .index = s.int(u32), .seed = s.int(u32) };
    while (s.more()) {
        const event: retry.Event = switch (s.below(5)) {
            0 => .start,
            1 => .succeeded,
            2 => .{ .failed = .{
                .kind = @fromBackingInt(s.below(7)),
                .retry_after_ms = if (s.flag()) s.int(u64) else null,
                .opened = s.flag(),
            } },
            3 => .timer_fired,
            else => .cancel,
        };
        switch (retry.step(&state, event)) {
            .none => try w.writeAll("Plan.None"),
            .send => |n| try w.print("Plan.Send {{ attempt: {d} }}", .{n}),
            .wait => |r| {
                try w.writeAll("Plan.Wait { retrying: ");
                try cores.show(w, r);
                try w.writeAll(" }");
            },
            .end => |e| {
                try w.writeAll("Plan.End { phase: ");
                try cores.show(w, e.phase);
                try w.writeAll(", reason: ");
                try cores.show(w, e.reason);
                try w.writeAll(" }");
            },
        }
        try w.writeAll(" ");
        try cores.show(w, state);
        try w.writeAll("\n");
    }
}
