//! The classes of failures in `src/core/retry.zig`. A script holds one cause.
const std = @import("std");
const retry = @import("core").retry;
const cores = @import("probe_cores.zig");

export fn probe_classify(ptr: ?[*]const u8, len: u32) ?*anyopaque {
    return cores.run(ptr, len, body);
}

fn body(_: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) !void {
    const cause: retry.Cause = switch (s.below(11)) {
        0 => .{ .http = http(s) },
        1 => .{ .responses_http = http(s) },
        2 => .{ .chat_http = http(s) },
        3 => .{ .interactions_http = http(s) },
        4 => .{ .responses_event = s.text() },
        5 => .{ .interactions_error = s.text() },
        6 => .{ .stream_error = .{ .kind = s.text(), .message = s.text() } },
        7 => .{ .transport = .{ .retryable = s.flag(), .timeout = s.flag(), .unsent = s.flag(), .opened = s.flag() } },
        8 => .offline,
        9 => .incomplete,
        else => .invalid,
    };
    try cores.show(w, retry.classify(cause));
    if (cause == .responses_event) try w.print(" {s}", .{retry.responsesEventClass(cause.responses_event) orelse "-"});
}

fn http(s: *cores.Script) retry.Http {
    return .{
        .status = s.int(u16),
        .body = s.text(),
        .should_retry = s.maybe(),
        .retry_after_ms = s.maybe(),
        .retry_after = s.maybe(),
    };
}
