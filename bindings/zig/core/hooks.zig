//! The events that a host may hook, in the order of the C library's bits (`src/core/hooks`).
const std = @import("std");

/// The events a host may hook. Values are the order of `names`.
pub const Event = enum(u8) {
    session_start,
    user_prompt_submit,
    pre_tool_use,
    post_tool_use,
    stop,

    /// Claude Code's name of the event, as hooks read it in `hook_event_name`.
    pub fn name(self: Event) []const u8 {
        return names[@backingInt(self)];
    }
};

const names = [_][]const u8{
    "SessionStart",
    "UserPromptSubmit",
    "PreToolUse",
    "PostToolUse",
    "Stop",
};

comptime {
    std.debug.assert(names.len == @typeInfo(Event).@"enum".field_names.len);
    std.debug.assert(std.mem.eql(u8, names[@backingInt(Event.stop)], "Stop"));
}

/// The event Claude Code names `text`, or null.
pub fn parseEvent(text: []const u8) ?Event {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, text)) return @fromBackingInt(
        @as(u8, @intCast(i)),
    );
    return null;
}
