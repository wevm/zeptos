//! Hook answers: the events a host may hook, the input the engine sends for each, and the merge
//! of every matching hook's answer into one outcome. Pure: no I/O, no clock. Parsing takes the
//! caller's arena, as the reducers do.
//!
//! Each answer is Claude Code's hook output (`HookJSONOutput` of the Agent SDK, as Claude Code
//! 2.1.337 reads a callback's answer over its control protocol): `decision` (`"block"`, or the
//! older `"approve"`), `reason`, and `hookSpecificOutput` with `hookEventName`,
//! `permissionDecision` (`allow`, `ask`, `deny`), `permissionDecisionReason`, `updatedInput`,
//! `additionalContext`, and `updatedToolOutput`. A block is a deny.
//!
//! The merge: the strictest decision wins, deny over ask over allow over proceed, and its reason
//! is the first answer's with that decision. The first updated input counts, unless the outcome
//! is deny. The first updated output counts. Every added context counts, in order. A field the
//! event does not accept is dropped. Claude Code's PreToolUse ranks the same way: deny over ask
//! over allow.
//!
//! zeptos differs from Claude Code:
//! - An answer that is not a JSON object, or whose `hookEventName` names another event, counts as
//!   a failed hook, and a failed hook adds nothing, as a Claude Code callback that throws.
//! - `updatedToolOutput` replaces any tool's result. Claude Code 2.1.337 declares it ("Replaces
//!   the tool output before it is sent to the model"), but three offline runs of the pinned binary
//!   (an SDK callback, a flag-settings hook, a user-settings hook) left a Bash result unchanged.
const std = @import("std");
const json = @import("json.zig");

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

/// The events a host has hooks for, one bit per event.
pub const Set = struct {
    bits: u8 = 0,

    pub fn has(self: Set, event: Event) bool {
        return self.bits & bit(event) != 0;
    }

    pub fn add(self: *Set, event: Event) void {
        self.bits |= bit(event);
        std.debug.assert(self.has(event));
    }

    fn bit(event: Event) u8 {
        return @as(u8, 1) << @intCast(@backingInt(event));
    }
};

/// The engine's `hooks` command that names the events of `bits`, a `Set`'s.
pub fn command(buffer: *[128]u8, bits: u8) []const u8 {
    var out: json.Out = .init(buffer);
    // The five names take 66 bytes of the 128.
    writeCommand(&out, bits) catch unreachable;
    return out.written();
}

fn writeCommand(out: *json.Out, bits: u8) !void {
    std.debug.assert(bits >> names.len == 0);
    try out.raw("{\"type\":\"hooks\",\"hooks\":[");
    var left = bits;
    for (names, 0..) |text, i| {
        const one = @as(u8, 1) << @intCast(i);
        if (left & one == 0) continue;
        left &= ~one;
        try out.raw("\"");
        try out.raw(text);
        try out.raw(if (left == 0) "\"" else "\",");
    }
    std.debug.assert(left == 0);
    try out.raw("]}");
}

/// The stance of a hook on the action, from weakest to strictest. A block is a deny.
pub const Decision = enum(u8) { proceed, allow, ask, deny };

/// What every hook that ran for one event answered, merged. Slices point into the arena given
/// to `merge` and into the answer bytes.
pub const Outcome = struct {
    decision: Decision = .proceed,
    /// The reason of the first answer with the winning decision, decoded, or empty.
    reason: []const u8 = "",
    /// PreToolUse: the replacement input, a JSON object as the hook wrote it.
    updated_input: ?[]const u8 = null,
    /// PostToolUse: the replacement result text, decoded.
    updated_output: ?[]const u8 = null,
    /// Every added context, decoded, in answer order.
    contexts: []const []const u8 = &.{},
};

/// The decisions and fields each event accepts. Claude Code's Stop and UserPromptSubmit take a
/// block, which is a deny here.
const Accepts = struct {
    deny: bool = false,
    allow: bool = false,
    input: bool = false,
    output: bool = false,
    context: bool = false,
};

fn accepts(event: Event) Accepts {
    return switch (event) {
        .session_start => .{ .context = true },
        .user_prompt_submit => .{ .deny = true, .context = true },
        .pre_tool_use => .{ .deny = true, .allow = true, .input = true, .context = true },
        .post_tool_use => .{ .deny = true, .output = true, .context = true },
        .stop => .{ .deny = true },
    };
}

const Specific = struct {
    hookEventName: ?json.String = null,
    permissionDecision: ?json.String = null,
    permissionDecisionReason: ?json.String = null,
    updatedInput: json.Raw = .{},
    additionalContext: ?json.String = null,
    updatedToolOutput: ?json.String = null,
};

const Answer = struct {
    decision: ?json.String = null,
    reason: ?json.String = null,
    hookSpecificOutput: ?Specific = null,
};

/// One hook's answer, normalized against what its event accepts.
const Normal = struct {
    decision: Decision = .proceed,
    reason: []const u8 = "",
    input: ?[]const u8 = null,
    output: ?[]const u8 = null,
    context: ?[]const u8 = null,
};

/// Merges `bytes`, a JSON array with one answer per hook in the host's order, into one outcome.
/// Bytes that are not an array merge as no answer. The outcome's slices live in `arena` and
/// `bytes`.
pub fn merge(arena: std.mem.Allocator, event: Event, bytes: []const u8) error{OutOfMemory}!Outcome {
    const raws = json.parse([]const json.Raw, arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    var normals: std.ArrayList(Normal) = .initBuffer(try arena.alloc(Normal, raws.len));
    for (raws) |raw| {
        normals.appendAssumeCapacity(normalize(arena, event, raw.bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => continue,
        });
    }
    std.debug.assert(normals.items.len <= raws.len);
    const outcome = try fold(arena, normals.items);
    if (outcome.updated_input != null) std.debug.assert(outcome.decision != .deny);
    std.debug.assert(outcome.contexts.len <= raws.len);
    return outcome;
}

fn normalize(
    arena: std.mem.Allocator,
    event: Event,
    bytes: []const u8,
) error{ OutOfMemory, Invalid }!Normal {
    const answer = json.parse(Answer, arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Invalid,
    };
    const can = accepts(event);
    var normal: Normal = .{};
    if (answer.decision) |d| {
        if (std.mem.eql(u8, d.value, "block") and can.deny) normal.decision = .deny;
        if (std.mem.eql(u8, d.value, "approve") and can.allow) normal.decision = .allow;
    }
    if (answer.reason) |r| normal.reason = r.value;
    const specific = answer.hookSpecificOutput orelse return normal;
    if (specific.hookEventName) |n| if (!std.mem.eql(
        u8,
        n.value,
        event.name(),
    )) return error.Invalid;
    if (specific.permissionDecision) |d| if (can.allow) {
        // A permission decision overrides a top-level one, as Claude Code reads PreToolUse.
        if (std.mem.eql(u8, d.value, "allow")) normal.decision = .allow;
        if (std.mem.eql(u8, d.value, "ask")) normal.decision = .ask;
        if (std.mem.eql(u8, d.value, "deny")) normal.decision = .deny;
        if (specific.permissionDecisionReason) |r| normal.reason = r.value;
    };
    if (can.input and specific.updatedInput.bytes.len > 0 and
        specific.updatedInput.bytes[0] == '{') normal.input = specific.updatedInput.bytes;
    if (can.output) if (specific.updatedToolOutput) |o| {
        normal.output = o.value;
    };
    if (can.context) if (specific.additionalContext) |c| {
        if (c.value.len > 0) normal.context = c.value;
    };
    if (normal.decision == .ask) std.debug.assert(can.allow);
    if (normal.decision == .deny) std.debug.assert(can.deny);
    return normal;
}

fn fold(arena: std.mem.Allocator, normals: []const Normal) error{OutOfMemory}!Outcome {
    var outcome: Outcome = .{};
    for (normals) |n| if (@backingInt(n.decision) > @backingInt(outcome.decision)) {
        outcome.decision = n.decision;
        outcome.reason = n.reason;
    };
    if (outcome.decision != .deny) for (normals) |n| if (n.input) |input| {
        outcome.updated_input = input;
        break;
    };
    for (normals) |n| if (n.output) |output| {
        outcome.updated_output = output;
        break;
    };
    var contexts: std.ArrayList([]const u8) = .empty;
    for (normals) |n| if (n.context) |c| try contexts.append(arena, c);
    outcome.contexts = contexts.items;
    std.debug.assert(outcome.contexts.len <= normals.len);
    return outcome;
}
