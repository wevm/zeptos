//! Hooks: callbacks the engine calls at points of a turn, which may block an action, rewrite a
//! tool call's input or output, or add context the model reads. The shape is Claude Code's Agent
//! SDK `hooks` option (`HookCallbackMatcher`, `HookJSONOutput`, Claude Code 2.1.337 in
//! `oracle.lock`), in Zig's casing, and mirrors `Hook.ts` in the TypeScript package.
//!
//! The engine sends one hook operation for each event it reaches (`OpKind.hook`). The session
//! runs every callback whose matcher matches, in order, and answers with their outputs as one
//! JSON array, which the engine merges (`src/core/hooks.zig`). A callback that fails adds nothing.
//! When the process ends before the session stores an answer, a resumed turn runs the callback
//! again, so its own effects must be safe to repeat (specs/015-hooks/README.md, Restart).
//!
//! A Zig callback runs on the thread that calls `next` and returns at once, with no abort
//! signal, since the session performs one operation at a time. A TypeScript callback may return a
//! promise and reads a `signal`.
//!
//! A matcher matches a tool event's tool name and SessionStart's `source`. It is empty or `*`
//! for any, or names separated by `|`, as Claude Code reads a matcher of plain names. Claude Code
//! also reads a regular expression, which zeptos does not.
const std = @import("std");
const core = @import("core");

/// Each event's matchers, in the order they run.
pub const Hooks = struct {
    /// Once a session, before its first turn's first model call. Adds context.
    session_start: []const Matcher = &.{},
    /// Before a model reads a prompt. Blocks the turn it would start, or drops a prompt sent with
    /// `steer`, or adds context.
    user_prompt_submit: []const Matcher = &.{},
    /// Before a tool call runs, in its permit's place. Allows, asks, denies, rewrites its input,
    /// or adds context. Calls nested in a Code Mode cell come here too.
    pre_tool_use: []const Matcher = &.{},
    /// After a tool call ran without an error. Blocks, which the model reads beside the result,
    /// replaces its output, or adds context. It can run twice about one call after a crash, and
    /// `tool_use_id` names the call it already handled.
    post_tool_use: []const Matcher = &.{},
    /// When the model ends its turn. A block sends the reason to the model and keeps the turn
    /// going, up to eight times a turn.
    stop: []const Matcher = &.{},

    /// The events with at least one matcher, as Claude Code names them.
    pub fn events(self: Hooks, buffer: *[event_names.len][]const u8) []const []const u8 {
        var n: u32 = 0;
        inline for (event_fields, event_names) |field, name| if (@field(self, field).len > 0) {
            buffer[n] = name;
            n += 1;
        };
        std.debug.assert(n <= buffer.len);
        return buffer[0..n];
    }

    fn matchers(self: Hooks, name: []const u8) ?[]const Matcher {
        inline for (event_fields, event_names) |field, event| if (std.mem.eql(
            u8,
            name,
            event,
        )) return @field(self, field);
        return null;
    }
};

const event_fields = [_][]const u8{
    "session_start",
    "user_prompt_submit",
    "pre_tool_use",
    "post_tool_use",
    "stop",
};
const event_names = [_][]const u8{
    "SessionStart",
    "UserPromptSubmit",
    "PreToolUse",
    "PostToolUse",
    "Stop",
};

pub const Matcher = struct {
    /// Empty or `*` for any, or names separated by `|`.
    matcher: []const u8 = "",
    hooks: []const Callback,
};

pub const Callback = struct {
    ctx: ?*anyopaque = null,
    /// Returns the hook's output. An error adds nothing, as a Claude Code callback that throws.
    run: *const fn (ctx: ?*anyopaque, input: Input) anyerror!Output, // tidy: vtable
};

/// What a hook reads: Claude Code's hook input for the event, without its session and directory
/// fields. Slices live until the session answers the hook.
pub const Input = struct {
    /// `SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, or `Stop`.
    hook_event_name: []const u8,
    /// Tool events: the tool's name.
    tool_name: []const u8 = "",
    /// Tool events: the input as JSON. PostToolUse reads the input the call ran with.
    tool_input: []const u8 = "",
    /// Tool events: the model's id for the call.
    tool_use_id: []const u8 = "",
    /// PostToolUse: the result as JSON, a string, or a cell's output object.
    tool_response: []const u8 = "",
    /// UserPromptSubmit: the prompt.
    prompt: []const u8 = "",
    /// SessionStart: `startup`, or `resume` for a session restored from its store.
    source: []const u8 = "",
    /// Stop: whether a Stop hook already kept this turn going.
    stop_hook_active: bool = false,
    /// Stop: the text of the model's last reply.
    last_assistant_message: []const u8 = "",
    /// Freed once the session answers, so an output can be allocated here.
    arena: std.mem.Allocator,
};

pub const Decision = enum { approve, block };

pub const PermissionDecision = enum { allow, ask, deny };

/// A hook's output, Claude Code's `HookJSONOutput`. The default adds nothing.
pub const Output = struct {
    /// `block` denies the action. `approve` allows a tool call.
    decision: ?Decision = null,
    /// Why the action is blocked, which the model reads.
    reason: ?[]const u8 = null,
    hook_specific_output: ?Specific = null,
};

pub const Specific = struct {
    /// The event this output answers. Another event's name fails the hook.
    hook_event_name: []const u8,
    /// PreToolUse: overrides `decision`.
    permission_decision: ?PermissionDecision = null,
    permission_decision_reason: ?[]const u8 = null,
    /// PreToolUse: the input the call runs with instead, as a JSON object.
    updated_input: ?[]const u8 = null,
    /// Context the model reads with the event.
    additional_context: ?[]const u8 = null,
    /// PostToolUse: the result text the model reads instead.
    updated_tool_output: ?[]const u8 = null,
};

/// Whether hook operation `payload` answers before a model reads a prompt: SessionStart and
/// UserPromptSubmit. The engine writes the event's name first.
pub fn beforePrompt(payload: []const u8) bool {
    const head = "{\"hook_event_name\":\"";
    std.debug.assert(std.mem.startsWith(u8, payload, head));
    const name = payload[head.len..];
    return std.mem.startsWith(u8, name, "SessionStart\"") or
        std.mem.startsWith(u8, name, "UserPromptSubmit\"");
}

/// Runs every matching callback for the hook operation `payload` and returns their outputs as a
/// JSON array in `arena`. A payload the session cannot read is answered with no outputs.
pub fn run(
    arena: std.mem.Allocator,
    hooks: Hooks,
    payload: []const u8,
) error{OutOfMemory}![]const u8 {
    const Wire = struct {
        hook_event_name: core.json.String,
        tool_name: ?core.json.String = null,
        tool_input: core.json.Raw = .{},
        tool_use_id: ?core.json.String = null,
        tool_response: core.json.Raw = .{},
        prompt: ?core.json.String = null,
        source: ?core.json.String = null,
        stop_hook_active: bool = false,
        last_assistant_message: ?core.json.String = null,
    };
    const wire = core.json.parse(Wire, arena, payload) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "[]",
    };
    const input: Input = .{
        .hook_event_name = wire.hook_event_name.value,
        .tool_name = if (wire.tool_name) |s| s.value else "",
        .tool_input = wire.tool_input.bytes,
        .tool_use_id = if (wire.tool_use_id) |s| s.value else "",
        .tool_response = wire.tool_response.bytes,
        .prompt = if (wire.prompt) |s| s.value else "",
        .source = if (wire.source) |s| s.value else "",
        .stop_hook_active = wire.stop_hook_active,
        .last_assistant_message = if (wire.last_assistant_message) |s| s.value else "",
        .arena = arena,
    };
    const list = hooks.matchers(input.hook_event_name) orelse return "[]";
    // A tool event matches its tool, SessionStart its source, and other events match always.
    const subject = if (input.tool_name.len > 0) input.tool_name else input.source;
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{ .emit_null_optional_fields = false },
    };
    json.beginArray() catch return error.OutOfMemory;
    for (list) |m| {
        if (subject.len > 0 and !matches(m.matcher, subject)) continue;
        for (m.hooks) |callback| {
            const output = callback.run(callback.ctx, input) catch {
                // A failed hook's place holds null, which the engine skips.
                json.write(null) catch return error.OutOfMemory;
                continue;
            };
            writeOutput(&json, output) catch return error.OutOfMemory;
        }
    }
    json.endArray() catch return error.OutOfMemory;
    std.debug.assert(out.written().len >= 2);
    std.debug.assert(out.written()[0] == '[');
    return out.written();
}

/// Whether `matcher` matches `subject`: empty or `*` matches any, and otherwise one of its
/// `|`-separated names equals it.
fn matches(matcher: []const u8, subject: []const u8) bool {
    if (matcher.len == 0 or std.mem.eql(u8, matcher, "*")) return true;
    var names = std.mem.splitScalar(u8, matcher, '|');
    while (names.next()) |name| if (std.mem.eql(
        u8,
        std.mem.trim(u8, name, " "),
        subject,
    )) return true;
    return false;
}

/// Writes `output` with Claude Code's field names. Updated input is JSON, written as it is.
fn writeOutput(json: *std.json.Stringify, output: Output) std.Io.Writer.Error!void {
    try json.beginObject();
    if (output.decision) |d| {
        try json.objectField("decision");
        try json.write(@tagName(d));
    }
    if (output.reason) |r| {
        try json.objectField("reason");
        try json.write(r);
    }
    if (output.hook_specific_output) |s| {
        try json.objectField("hookSpecificOutput");
        try json.beginObject();
        try json.objectField("hookEventName");
        try json.write(s.hook_event_name);
        if (s.permission_decision) |d| {
            try json.objectField("permissionDecision");
            try json.write(@tagName(d));
        }
        inline for (.{
            .{ "permissionDecisionReason", s.permission_decision_reason },
            .{ "additionalContext", s.additional_context },
            .{ "updatedToolOutput", s.updated_tool_output },
        }) |field| if (field[1]) |v| {
            try json.objectField(field[0]);
            try json.write(v);
        };
        if (s.updated_input) |input| {
            try json.objectField("updatedInput");
            try json.beginWriteRaw();
            try json.writer.writeAll(input);
            json.endWriteRaw();
        }
        try json.endObject();
    }
    try json.endObject();
}
