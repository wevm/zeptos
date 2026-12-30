//! Hook listeners: functions that a client asks at five points of a turn, on every harness. A
//! listener returns what should change, or `.{}` when it has no opinion. `Client.on` adds one. The
//! module mirrors `Hook.ts` and `internal/Hooks.ts` in the TypeScript package.
//!
//! Listeners of an event run one at a time, in the order the client added them. Each reads a tool's
//! input as the ones before it changed it, and the first `deny` ends the round. A listener added
//! during a turn answers from the next event on.
//!
//! When the process ends before the session stores an answer, a resumed turn asks again, so a
//! listener's own effects must be safe to repeat (specs/015-hooks/README.md, Restart).
//!
//! The engine sends one hook operation for each event it reaches (`OpKind.hook`), writes Claude
//! Code's hook input, and merges answers in Claude Code's shape (`src/core/hooks.zig`), so this
//! module turns both into the events below and back.
//!
//! What Zig forces to differ from TypeScript:
//! - A listener is a context and a function. It returns at once, with no abort signal and no
//!   `deadlines.hookMs`, since Zig cannot stop a call from outside.
//! - A lead's listener runs on the thread that calls `next`, and an agent's on the thread that
//!   drives the agent. A client runs one listener at a time, so listeners share a context without a
//!   lock of their own. A listener that waits for an agent therefore waits forever.
//! - An event's strings live until the listener returns, and `arena` holds what an answer
//!   allocates.
//! - `continue` and `error` are Zig keywords, so they are written `@"continue"` and `@"error"`.
const std = @import("std");
const core = @import("core");

/// The events a client's listeners answer, and `error`, which only reports.
pub const Event = enum {
    /// Before the first prompt after a session opens. Asked for the lead only.
    session_start,
    /// Before a model reads a prompt, also one sent with `steer` or by an agent. Asked for the lead
    /// only.
    prompt_submit,
    /// Before a tool call runs, in its permit's place, also one from a Code Mode cell.
    tool_call,
    /// After a tool call ran without an error.
    tool_result,
    /// When the model would end its turn. Asked for the lead only.
    turn_end,
    /// A listener of another event failed.
    @"error",

    /// What a listener of the event reads.
    pub fn Input(comptime event: Event) type {
        return switch (event) {
            .session_start => SessionStart,
            .prompt_submit => PromptSubmit,
            .tool_call => ToolCall,
            .tool_result => ToolResult,
            .turn_end => TurnEnd,
            .@"error" => Failure,
        };
    }

    /// What a listener of the event returns.
    pub fn Answer(comptime event: Event) type {
        return switch (event) {
            .session_start => Context,
            .prompt_submit => PromptAnswer,
            .tool_call => CallAnswer,
            .tool_result => ResultAnswer,
            .turn_end => EndAnswer,
            .@"error" => void,
        };
    }
};

/// A listener of `event`. A `tool_call` listener that returns an error denies the call, since a
/// broken guard must not approve. In the other events an error adds nothing. The `error` listeners
/// read each failure.
pub fn Listener(comptime event: Event) type {
    return struct {
        ctx: ?*anyopaque = null,
        run: *const fn (ctx: ?*anyopaque, event: event.Input()) anyerror!event.Answer(), // tidy: vtable
    };
}

pub const SessionStart = struct {
    session_id: []const u8,
    /// `startup`, or `resume` for a session restored from its store.
    source: []const u8,
    arena: std.mem.Allocator,
};

pub const PromptSubmit = struct {
    session_id: []const u8,
    prompt: []const u8,
    arena: std.mem.Allocator,
};

pub const ToolCall = struct {
    /// The id of the session, also when one of its agents asks.
    session_id: []const u8,
    /// The id in `session.child()` of the agent that asks. Null for the lead.
    agent_id: ?u32,
    /// The model's id for the call. After a crash it names a call that was already asked about.
    call_id: []const u8,
    /// The command line of a shell tool, whatever the harness calls the tool.
    command: ?[]const u8,
    /// The tool's input as JSON.
    input: []const u8,
    /// The tool's name on the session's harness, such as `Bash` or `exec_command`.
    tool: []const u8,
    arena: std.mem.Allocator,
};

pub const ToolResult = struct {
    /// The id of the session, also when one of its agents asks.
    session_id: []const u8,
    /// The id in `session.child()` of the agent that asks. Null for the lead.
    agent_id: ?u32,
    /// The model's id for the call. After a crash it names a call that was already asked about.
    call_id: []const u8,
    /// The command line of a shell tool, whatever the harness calls the tool.
    command: ?[]const u8,
    /// The input the call ran with, as JSON.
    input: []const u8,
    /// The result as JSON: a string, or a cell's output object.
    result: []const u8,
    /// The tool's name on the session's harness, such as `Bash` or `exec_command`.
    tool: []const u8,
    arena: std.mem.Allocator,
};

pub const TurnEnd = struct {
    session_id: []const u8,
    /// Whether a listener already kept this turn going.
    continued: bool,
    /// The text of the model's last reply.
    message: []const u8,
    arena: std.mem.Allocator,
};

/// A listener of `event` returned `err`.
pub const Failure = struct { event: Event, err: anyerror }; // tidy: vtable

pub const Context = struct {
    /// Text that the model reads with the event.
    context: ?[]const u8 = null,
};

pub const PromptAnswer = struct {
    /// Text that the model reads with the prompt.
    context: ?[]const u8 = null,
    /// Blocks the prompt with a reason, which the caller reads.
    deny: ?[]const u8 = null,
};

pub const Decision = enum {
    /// Skips the permit.
    allow,
    /// Asks for the permit.
    ask,
};

pub const CallAnswer = struct {
    /// Text that the model reads after the round's results.
    context: ?[]const u8 = null,
    decision: ?Decision = null,
    /// Stops the call with a reason, which the model reads. It takes precedence over the rest.
    deny: ?[]const u8 = null,
    /// The input the call runs with instead, a JSON object.
    input: ?[]const u8 = null,
};

pub const ResultAnswer = struct {
    /// Text that the model reads after the round's results.
    context: ?[]const u8 = null,
    /// The text the model reads instead of the result.
    result: ?[]const u8 = null,
};

pub const EndAnswer = struct {
    /// Keeps the turn going, up to eight times a turn. The model reads it as the reason to go on.
    @"continue": ?[]const u8 = null,
};

/// The events the engine asks about, in the order of `core.hooks.Event`.
const asked = [_]Event{ .session_start, .prompt_submit, .tool_call, .tool_result, .turn_end };

comptime {
    std.debug.assert(core.hooks.parseEvent("PreToolUse").? == .pre_tool_use);
    std.debug.assert(asked[@backingInt(core.hooks.Event.pre_tool_use)] == .tool_call);
    std.debug.assert(asked[@backingInt(core.hooks.Event.stop)] == .turn_end);
}

/// What the model reads when a guard broke. The error itself goes to the `error` listeners.
const broken = "A `tool.call` listener of the application failed, so this call did not run.";

const Entry = union(Event) {
    session_start: Listener(.session_start),
    prompt_submit: Listener(.prompt_submit),
    tool_call: Listener(.tool_call),
    tool_result: Listener(.tool_result),
    turn_end: Listener(.turn_end),
    @"error": Listener(.@"error"),
};

/// A client's listeners, which its sessions and their agents ask from their own threads.
pub const Listeners = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Guards `entries`. No listener runs under it.
    mutex: std.Io.Mutex = .init,
    /// Held while a listener runs, so a client runs one at a time.
    turn: std.Io.Mutex = .init,
    entries: std.ArrayList(Entry) = .empty,
    /// The events with a listener, one bit for each of `asked`.
    set: std.atomic.Value(u8) = .init(0),

    pub fn deinit(self: *Listeners) void {
        self.entries.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn add(
        self: *Listeners,
        comptime event: Event,
        listener: Listener(event),
    ) error{OutOfMemory}!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.entries.append(self.gpa, @unionInit(Entry, @tagName(event), listener));
        self.count();
    }

    /// Removes every entry of `event` with `listener`'s context and function.
    pub fn remove(self: *Listeners, comptime event: Event, listener: Listener(event)) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var kept: u32 = 0;
        for (self.entries.items) |entry| {
            if (entry == event) {
                const known = @field(entry, @tagName(event));
                if (known.ctx == listener.ctx and known.run == listener.run) continue;
            }
            self.entries.items[kept] = entry;
            kept += 1;
        }
        std.debug.assert(kept <= self.entries.items.len);
        self.entries.shrinkRetainingCapacity(kept);
        self.count();
    }

    fn count(self: *Listeners) void {
        var set: u8 = 0;
        for (self.entries.items) |entry| for (asked, 0..) |event, i| {
            if (entry == event) set |= @as(u8, 1) << @intCast(i);
        };
        self.set.store(set, .release);
    }

    /// The events with a listener that a lead or an agent asks about, for `command`.
    pub fn events(self: *const Listeners, agent: bool) u8 {
        const set = self.set.load(.acquire);
        // An agent asks about its tools alone, so what guides the lead reaches no helper.
        return if (agent) set & 0b01100 else set;
    }

    /// The listeners of `event` in order, copied into `arena`.
    fn of(
        self: *Listeners,
        arena: std.mem.Allocator,
        comptime event: Event,
    ) error{OutOfMemory}![]const Listener(event) {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var list: std.ArrayList(Listener(event)) = .empty;
        for (self.entries.items) |entry| if (entry == event)
            try list.append(arena, @field(entry, @tagName(event)));
        return list.items;
    }

    /// Asks the listeners of the hook operation `payload` and returns their answers as a JSON
    /// array in `arena`. `agent_id` is null for the lead.
    pub fn ask(
        self: *Listeners,
        arena: std.mem.Allocator,
        from: Origin,
        payload: []const u8,
    ) error{OutOfMemory}![]const u8 {
        const wire = core.json.parse(Wire, arena, payload) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return "[]",
        };
        const event = core.hooks.parseEvent(wire.hook_event_name.value) orelse return "[]";
        return switch (asked[@backingInt(event)]) {
            .@"error" => unreachable,
            inline else => |named| self.round(named, arena, from, wire),
        };
    }

    fn round(
        self: *Listeners,
        comptime event: Event,
        arena: std.mem.Allocator,
        from: Origin,
        wire: Wire,
    ) error{OutOfMemory}![]const u8 {
        var input = inputOf(event, arena, from, wire);
        var answers: std.ArrayList(event.Answer()) = .empty;
        for (try self.of(arena, event)) |listener| {
            // The engine would skip an answer whose input is no object, and the call would run.
            const outcome: anyerror!event.Answer() = if (self.call( // tidy: vtable
                event,
                listener,
                input,
            )) |answer|
                if (try fits(event, arena, answer)) answer else error.InvalidInput
            else |err|
                err;
            const answer = outcome catch |err| {
                try self.report(arena, .{ .event = event, .err = err });
                if (event != .tool_call) continue;
                try answers.append(arena, .{ .deny = broken });
                break;
            };
            // The engine takes the first input and the first result, and the last one counts here.
            if (event == .tool_call) if (answer.input) |changed| {
                input.input = changed;
                input.command = commandOf(arena, input.tool, changed);
                for (answers.items) |*earlier| earlier.input = null;
            };
            if (event == .tool_result) if (answer.result) |changed| {
                input.result = std.json.Stringify.valueAlloc(arena, changed, .{}) catch
                    return error.OutOfMemory;
                for (answers.items) |*earlier| earlier.result = null;
            };
            try answers.append(arena, answer);
            if (ends(event, answer)) break;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        writeAnswers(event, &out.writer, answers.items) catch return error.OutOfMemory;
        std.debug.assert(out.written().len >= 2);
        std.debug.assert(out.written()[0] == '[');
        return out.written();
    }

    fn call(
        self: *Listeners,
        comptime event: Event,
        listener: Listener(event),
        input: event.Input(),
    ) anyerror!event.Answer() { // tidy: vtable
        self.turn.lockUncancelable(self.io);
        defer self.turn.unlock(self.io);
        return listener.run(listener.ctx, input);
    }

    fn report(self: *Listeners, arena: std.mem.Allocator, failure: Failure) error{OutOfMemory}!void {
        for (try self.of(arena, .@"error")) |listener|
            // A failure of an `error` listener is dropped, so a report never loops.
            self.call(.@"error", listener, failure) catch {};
    }
};

/// Who asks: the session, and its agent if not the lead.
pub const Origin = struct { session_id: []const u8, agent_id: ?u32 = null };

/// Whether hook operation `payload` answers before a model reads a prompt: SessionStart and
/// UserPromptSubmit. The engine writes the event's name first.
pub fn beforePrompt(payload: []const u8) bool {
    const head = "{\"hook_event_name\":\"";
    std.debug.assert(std.mem.startsWith(u8, payload, head));
    const name = payload[head.len..];
    return std.mem.startsWith(u8, name, "SessionStart\"") or
        std.mem.startsWith(u8, name, "UserPromptSubmit\"");
}

/// The hook input as the engine writes it.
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

fn inputOf(
    comptime event: Event,
    arena: std.mem.Allocator,
    from: Origin,
    wire: Wire,
) event.Input() {
    const id = from.session_id;
    return switch (event) {
        .@"error" => comptime unreachable,
        .session_start => .{ .session_id = id, .source = textOf(wire.source), .arena = arena },
        .prompt_submit => .{ .session_id = id, .prompt = textOf(wire.prompt), .arena = arena },
        .turn_end => .{
            .session_id = id,
            .continued = wire.stop_hook_active,
            .message = textOf(wire.last_assistant_message),
            .arena = arena,
        },
        .tool_call, .tool_result => {
            var input: event.Input() = undefined;
            input.session_id = id;
            input.agent_id = from.agent_id;
            input.call_id = textOf(wire.tool_use_id);
            input.command = commandOf(arena, textOf(wire.tool_name), wire.tool_input.bytes);
            input.input = wire.tool_input.bytes;
            input.tool = textOf(wire.tool_name);
            input.arena = arena;
            if (event == .tool_result) input.result = wire.tool_response.bytes;
            return input;
        },
    };
}

fn textOf(field: ?core.json.String) []const u8 {
    return if (field) |s| s.value else "";
}

/// The command line in `input` when `tool` is a harness's shell tool.
fn commandOf(arena: std.mem.Allocator, tool: []const u8, input: []const u8) ?[]const u8 {
    const Shell = struct { command: ?core.json.String = null, cmd: ?core.json.String = null };
    const claude = std.mem.eql(u8, tool, "Bash");
    if (!claude and !std.mem.eql(u8, tool, "exec_command")) return null;
    const shell = core.json.parse(Shell, arena, input) catch return null;
    const field = if (claude) shell.command else shell.cmd;
    return if (field) |s| s.value else null;
}

/// Whether the engine can read `answer`: the input of a call is a JSON object.
fn fits(
    comptime event: Event,
    arena: std.mem.Allocator,
    answer: event.Answer(),
) error{OutOfMemory}!bool {
    if (event != .tool_call) return true;
    const input = answer.input orelse return true;
    _ = core.json.parse(struct {}, arena, input) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return true;
}

/// Whether `answer` ends its round: nothing a later listener says could change it.
fn ends(comptime event: Event, answer: event.Answer()) bool {
    return switch (event) {
        .prompt_submit, .tool_call => answer.deny != null,
        .turn_end => answer.@"continue" != null,
        else => false,
    };
}

/// Writes `answers` as Claude Code's hook outputs, which the engine merges.
fn writeAnswers(
    comptime event: Event,
    w: *std.Io.Writer,
    answers: []const event.Answer(),
) std.Io.Writer.Error!void {
    const name = comptime for (asked, 0..) |known, i| {
        if (known == event) break @as(core.hooks.Event, @fromBackingInt(i)).name();
    } else unreachable;
    var json: std.json.Stringify = .{
        .writer = w,
        .options = .{ .emit_null_optional_fields = false },
    };
    try json.beginArray();
    for (answers) |answer| {
        try json.beginObject();
        const blocked: ?[]const u8 = switch (event) {
            .prompt_submit => answer.deny,
            .turn_end => answer.@"continue",
            else => null,
        };
        if (blocked) |reason| {
            try json.objectField("decision");
            try json.write("block");
            try json.objectField("reason");
            try json.write(reason);
        }
        if (event != .turn_end) {
            try json.objectField("hookSpecificOutput");
            try json.beginObject();
            try json.objectField("hookEventName");
            try json.write(name);
            if (answer.context) |context| {
                try json.objectField("additionalContext");
                try json.write(context);
            }
            if (event == .tool_call) try writeVerdict(&json, answer);
            if (event == .tool_result) if (answer.result) |result| {
                try json.objectField("updatedToolOutput");
                try json.write(result);
            };
            try json.endObject();
        }
        try json.endObject();
    }
    try json.endArray();
}

fn writeVerdict(json: *std.json.Stringify, answer: CallAnswer) std.Io.Writer.Error!void {
    const decision: ?[]const u8 =
        if (answer.deny != null) "deny" else if (answer.decision) |d| @tagName(d) else null;
    if (decision) |d| {
        try json.objectField("permissionDecision");
        try json.write(d);
    }
    if (answer.deny) |reason| {
        try json.objectField("permissionDecisionReason");
        try json.write(reason);
    }
    // The input is JSON, written as it is.
    if (answer.input) |input| {
        try json.objectField("updatedInput");
        try json.beginWriteRaw();
        try json.writer.writeAll(input);
        json.endWriteRaw();
    }
}
