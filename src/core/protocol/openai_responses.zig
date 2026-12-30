//! The OpenAI Responses stream reducer and request writer. Pure: one SSE event in, at most one
//! output out, and a request written into a caller-owned `json.Out`.
//!
//! The reducer keeps no history, as the Messages reducer keeps none: text and function call
//! arguments reach the caller as deltas, each event's JSON is parsed into a fixed scratch buffer
//! that resets per event, and a streamed token costs no heap allocation. Its outputs are the
//! engine's reply events: an item opens, text or arguments stream into it, and it closes.
//!
//! What it reads and writes:
//! - The event types read (`response.output_text.delta`, `response.function_call_arguments.delta`,
//!   `response.output_item.added`, `response.output_item.done`, `response.completed`), the
//!   failures (`response.failed`, `response.incomplete`, `error`), and every other type ignored.
//! - An item's `id`, a function call's `call_id`, `name`, `namespace`, and `arguments`, where
//!   `namespace` names the namespace tool a call belongs to, such as `mcp__docs` for an MCP
//!   server's tools (Codex CLI 0.174.0, `tests/oracle/codex/mcp.json`), a custom tool call's
//!   `input`, whose pieces come in `response.custom_tool_call_input.delta`, and a reasoning
//!   item's `summary`, `content`, and `encrypted_content`, which the engine sends back in later
//!   requests.
//! - The request field order, which the writer keeps because replay compares bodies with the
//!   recorded goldens under `tests/golden` byte for byte, and the client metadata.
//!
//! Design choices:
//! - An item's text and arguments are taken from its deltas, and from its `output_item.done`
//!   only when no delta came. The two agree for every server that streams, and the deltas are
//!   what `assistant.delta` shows.
//! - A message item's text parts join into one `output_text` part, and its `annotations` are
//!   always written empty.
//! - Reasoning items keep their summary texts, their `reasoning_text` content, and their encrypted
//!   content, but no `status`. The texts come from `output_item.done` alone, so their deltas
//!   (`response.reasoning_text.delta`) are ignored.
//! - xAI opens and ends the calls of a reply inside its message, and ends the message last. The
//!   message has streamed its text by then, so the call ends it, and its own end is skipped. Text
//!   after such a call is an error, since the reply has closed the message.
//! - `response.incomplete` ends the reply cut off (`max_output_tokens`) or filtered
//!   (`content_filter`), as the Messages `max_tokens` and `refusal` do.
const std = @import("std");
const json = @import("../json.zig");
const messages = @import("anthropic_messages.zig");

pub const Error = error{ InvalidEvent, ScratchTooSmall, IncompleteStream, StreamClosed };

/// The stop reasons, usage, and failure kinds the engine already reads from Messages.
pub const StopReason = messages.StopReason;
pub const Usage = messages.Usage;

pub const ItemKind = enum { message, function_call, custom_tool_call, reasoning };

/// What one event produced. Slices borrow the event's bytes or the scratch buffer and are valid
/// until the next call.
pub const Output = union(enum) {
    none,
    /// An output item opened: a message or a function call. A call also ends the message that is
    /// still open. `id` is the server's item id, which later requests send back.
    item_start: struct {
        index: u32,
        kind: ItemKind,
        id: []const u8,
        call_id: []const u8 = "",
        name: []const u8 = "",
        namespace: []const u8 = "",
    },
    /// Text of the open message item.
    text: struct { index: u32, text: []const u8 },
    /// Arguments of the open function call, a piece of its JSON text, or a piece of the open
    /// custom tool call's freeform input.
    arguments: struct { index: u32, delta: []const u8 },
    /// The item closed. `rest` is the text or arguments its deltas did not carry, the whole of it
    /// when none came, and empty otherwise.
    item_done: struct { index: u32, rest: []const u8 },
    /// A reasoning item, whole, as `output_item.done` carries it.
    reasoning: struct {
        index: u32,
        id: []const u8,
        summary: []const json.String,
        /// The `reasoning_text` parts of its `content`, which a server without encrypted
        /// reasoning sends, such as DeepSeek's.
        content: []const json.String = &.{},
        encrypted_content: ?[]const u8,
    },
    /// A remote compaction's `compaction` item, whole, as `output_item.done` carries it. Codex
    /// CLI reads `compaction_summary` as the same item (`codex-rs/protocol/src/models.rs:1397`).
    compaction: struct { index: u32, id: []const u8, encrypted_content: []const u8 },
    /// The reply ended. `raw` is `completed` or the reason a `response.incomplete` gave.
    finished: struct { reason: StopReason, raw: []const u8, usage: Usage },
    /// The server failed the response: `response.failed` or an `error` event. `code` is the
    /// error's `code`, or its `type` when it has no code, which the retry rules read
    /// (`core.retry`), and `event` the event's JSON, which its error text
    /// quotes.
    failed: struct {
        event_type: []const u8,
        code: []const u8,
        message: []const u8,
        event: []const u8,
    },
};

fn isCompaction(kind: []const u8) bool {
    const result = std.mem.eql(u8, kind, "compaction") or
        std.mem.eql(u8, kind, "compaction_summary");
    // A compaction item is no item kind the reducer streams.
    if (result) std.debug.assert(std.meta.stringToEnum(ItemKind, kind) == null);
    return result;
}

pub const Reducer = struct {
    scratch: []u8,
    phase: enum { streaming, done, failed } = .streaming,
    /// The open item, or none.
    open: ?struct { index: u32, kind: ItemKind, streamed: bool } = null,
    /// The message a call ended, whose own end is still to come.
    ended: ?u32 = null,
    calls: u32 = 0,

    pub fn init(scratch: []u8) Reducer {
        return .{ .scratch = scratch };
    }

    /// Reduces one SSE event. `name` is the SSE `event` field and `data` its payload.
    pub fn accept(self: *Reducer, name: []const u8, data: []const u8) Error!Output {
        _ = name; // The JSON `type` field is authoritative.
        if (self.phase != .streaming) return error.StreamClosed;
        // A reasoning item is taken whole at its end, so it is never the open one.
        if (self.open) |open| std.debug.assert(open.kind != .reasoning);
        std.debug.assert(self.scratch.len > 0);
        var fba: std.heap.FixedBufferAllocator = .init(self.scratch);
        const event = json.parse(Event, fba.allocator(), data) catch |err| return switch (err) {
            error.OutOfMemory => error.ScratchTooSmall,
            else => self.unread(data),
        };
        const kind = std.meta.stringToEnum(EventType, event.type.value) orelse return .none;
        switch (kind) {
            .@"response.output_item.added" => {
                const item = event.item orelse return error.InvalidEvent;
                // A compaction item is taken whole at its end.
                if (isCompaction(item.type.value)) return .none;
                const item_kind = std.meta.stringToEnum(
                    ItemKind,
                    item.type.value,
                ) orelse return .none;
                // A reasoning item is taken whole at its end.
                if (item_kind == .reasoning) return .none;
                if (self.open) |open| {
                    if (open.kind != .message or !open.streamed) return error.InvalidEvent;
                    if (item_kind == .message) return error.InvalidEvent;
                    self.ended = open.index;
                }
                const index = indexOf(event);
                self.open = .{ .index = index, .kind = item_kind, .streamed = false };
                const calls = self.calls;
                defer if (item_kind != .message) std.debug.assert(self.calls == calls + 1);
                const id = value(item.id) orelse "";
                if (item_kind == .message) return .{
                    .item_start = .{ .index = index, .kind = .message, .id = id },
                };
                self.calls += 1;
                return .{ .item_start = .{
                    .index = index,
                    .kind = item_kind,
                    .id = id,
                    .call_id = value(item.call_id) orelse return error.InvalidEvent,
                    .name = value(item.name) orelse return error.InvalidEvent,
                    .namespace = value(item.namespace) orelse "",
                } };
            },
            .@"response.output_text.delta" => {
                const open = try self.expectOpen(.message);
                open.streamed = true;
                return .{
                    .text = .{
                        .index = open.index,
                        .text = value(event.delta) orelse return error.InvalidEvent,
                    },
                };
            },
            .@"response.function_call_arguments.delta" => {
                const open = try self.expectOpen(.function_call);
                open.streamed = true;
                return .{
                    .arguments = .{
                        .index = open.index,
                        .delta = value(event.delta) orelse return error.InvalidEvent,
                    },
                };
            },
            .@"response.custom_tool_call_input.delta" => {
                const open = try self.expectOpen(.custom_tool_call);
                open.streamed = true;
                return .{
                    .arguments = .{
                        .index = open.index,
                        .delta = value(event.delta) orelse return error.InvalidEvent,
                    },
                };
            },
            .@"response.output_item.done" => {
                const item = event.item orelse return error.InvalidEvent;
                if (isCompaction(item.type.value)) {
                    if (self.open != null) return error.InvalidEvent;
                    const content = value(item.encrypted_content) orelse return error.InvalidEvent;
                    return .{ .compaction = .{
                        .index = indexOf(event),
                        .id = value(item.id) orelse "",
                        .encrypted_content = content,
                    } };
                }
                const item_kind = std.meta.stringToEnum(
                    ItemKind,
                    item.type.value,
                ) orelse return .none;
                if (item_kind == .reasoning) {
                    if (self.open != null) return error.InvalidEvent;
                    return .{ .reasoning = .{
                        .index = indexOf(event),
                        .id = value(item.id) orelse "",
                        .summary = if (item.summary) |parts| try partTexts(
                            fba.allocator(),
                            parts,
                            null,
                        ) else &.{},
                        .content = if (item.content) |parts| try partTexts(
                            fba.allocator(),
                            parts,
                            "reasoning_text",
                        ) else &.{},
                        .encrypted_content = value(item.encrypted_content),
                    } };
                }
                if (item_kind == .message and self.ended == indexOf(event)) {
                    self.ended = null;
                    return .none;
                }
                const open = (try self.expectOpen(item_kind)).*;
                self.open = null;
                if (open.streamed) return .{ .item_done = .{ .index = open.index, .rest = "" } };
                const rest = switch (item_kind) {
                    .function_call => value(item.arguments) orelse "",
                    .custom_tool_call => value(item.input) orelse "",
                    .message => text: {
                        // The text parts of a message that streamed none.
                        const parts = item.content orelse break :text "";
                        if (parts.len == 1) break :text value(parts[0].text) orelse "";
                        var joined: std.ArrayList(u8) = .empty;
                        for (parts) |part| joined.appendSlice(
                            fba.allocator(),
                            value(part.text) orelse "",
                        ) catch return error.ScratchTooSmall;
                        break :text joined.items;
                    },
                    .reasoning => unreachable,
                };
                return .{ .item_done = .{ .index = open.index, .rest = rest } };
            },
            .@"response.completed" => {
                if (self.open != null) return error.InvalidEvent;
                self.phase = .done;
                const usage = if (event.response) |r| usageOf(r.usage) else Usage{};
                return .{
                    .finished = .{
                        .reason = if (self.calls > 0) .tool_calls else .stop,
                        .raw = "completed",
                        .usage = usage,
                    },
                };
            },
            .@"response.incomplete" => {
                self.phase = .done;
                const response = event.response orelse return error.InvalidEvent;
                const raw = if (response.incomplete_details) |d| value(d.reason) orelse "" else "";
                const reason: StopReason = if (std.mem.eql(u8, raw, "max_output_tokens"))
                    .length
                else if (std.mem.eql(u8, raw, "content_filter"))
                    .content_filter
                else
                    .other;
                return .{
                    .finished = .{ .reason = reason, .raw = raw, .usage = usageOf(response.usage) },
                };
            },
            .@"response.failed", .@"error" => {
                self.phase = .failed;
                // `ApiErrorEnvelope::code`: the event's own code, then its error's, then the
                // error's type. `response.failed` nests the error in `response`.
                const failure = event.@"error" orelse if (event.response) |r| r.@"error" else null;
                const code = value(
                    event.code,
                ) orelse if (failure) |f| value(f.code) orelse value(f.type) orelse "" else "";
                const message = value(
                    event.message,
                ) orelse if (failure) |f| value(f.message) orelse "" else "";
                return .{
                    .failed = .{
                        .event_type = event.type.value,
                        .code = code,
                        .message = message,
                        .event = data,
                    },
                };
            },
        }
    }

    /// Call at end of input. A stream that ended before `response.completed` is incomplete.
    pub fn end(self: *const Reducer) Error!void {
        if (self.phase == .streaming) return error.IncompleteStream;
    }

    /// An event that `Event` does not describe. An unknown event or item type may give a field
    /// another shape, as a `tool_search_call` item's `arguments` are an object, so it is skipped,
    /// and any other event is malformed.
    fn unread(self: *const Reducer, data: []const u8) Error!Output {
        std.debug.assert(self.phase == .streaming);
        var fba: std.heap.FixedBufferAllocator = .init(self.scratch);
        const event = json.parse(struct {
            type: json.String,
            item: json.Raw = .{},
        }, fba.allocator(), data) catch return error.InvalidEvent;
        const kind = std.meta.stringToEnum(EventType, event.type.value) orelse return .none;
        if (kind != .@"response.output_item.added" and
            kind != .@"response.output_item.done") return error.InvalidEvent;
        const item = json.parse(
            struct { type: json.String },
            fba.allocator(),
            event.item.bytes,
        ) catch return error.InvalidEvent;
        if (isCompaction(item.type.value)) return error.InvalidEvent;
        if (std.meta.stringToEnum(ItemKind, item.type.value) != null) return error.InvalidEvent;
        return .none;
    }

    fn expectOpen(self: *Reducer, kind: ItemKind) Error!*@TypeOf(self.open.?) {
        std.debug.assert(kind != .reasoning);
        std.debug.assert(self.phase == .streaming);
        if (self.open) |*open| if (open.kind == kind) return open;
        return error.InvalidEvent;
    }
};

const EventType = enum {
    @"response.output_item.added",
    @"response.output_text.delta",
    @"response.function_call_arguments.delta",
    @"response.custom_tool_call_input.delta",
    @"response.output_item.done",
    @"response.completed",
    @"response.incomplete",
    @"response.failed",
    @"error",
};

// String and integer fields are `json.String` and `json.Uint`, as the Messages reducer reads
// them, so no float parser is linked.
const WireUsage = struct {
    input_tokens: ?json.Uint(u64) = null,
    output_tokens: ?json.Uint(u64) = null,
    input_tokens_details: ?struct { cached_tokens: ?json.Uint(u64) = null } = null,
};

const WireError = struct {
    type: ?json.String = null,
    code: ?json.String = null,
    message: ?json.String = null,
};

const Part = struct { type: ?json.String = null, text: ?json.String = null };

const Event = struct {
    type: json.String,
    output_index: ?json.Uint(u32) = null,
    delta: ?json.String = null,
    code: ?json.String = null,
    message: ?json.String = null,
    item: ?struct {
        type: json.String,
        id: ?json.String = null,
        call_id: ?json.String = null,
        name: ?json.String = null,
        namespace: ?json.String = null,
        arguments: ?json.String = null,
        input: ?json.String = null,
        // One part type for both lists, so the parser is instantiated once for them.
        content: ?[]const Part = null,
        summary: ?[]const Part = null,
        encrypted_content: ?json.String = null,
    } = null,
    response: ?struct {
        usage: ?WireUsage = null,
        incomplete_details: ?struct { reason: ?json.String = null } = null,
        @"error": ?WireError = null,
    } = null,
    @"error": ?WireError = null,
};

fn value(field: ?json.String) ?[]const u8 {
    return if (field) |f| f.value else null;
}

fn indexOf(event: Event) u32 {
    return if (event.output_index) |i| i.value else 0;
}

fn usageOf(wire: ?WireUsage) Usage {
    const usage = wire orelse return .{};
    return .{
        .input_tokens = if (usage.input_tokens) |n| n.value else 0,
        .output_tokens = if (usage.output_tokens) |n| n.value else 0,
        .cache_read_tokens = if (usage.input_tokens_details) |d| if (d.cached_tokens) |n| n.value else 0 else 0,
    };
}

/// The texts of a reasoning item's summary or content parts, in order. `kind` keeps only the
/// parts of that type.
fn partTexts(
    gpa: std.mem.Allocator,
    parts: []const Part,
    kind: ?[]const u8,
) Error![]const json.String {
    const texts = gpa.alloc(json.String, parts.len) catch return error.ScratchTooSmall;
    var list: std.ArrayList(json.String) = .initBuffer(texts);
    for (parts) |part| {
        const text = part.text orelse continue;
        if (kind) |k| if (!std.mem.eql(u8, k, value(part.type) orelse "")) continue;
        list.appendAssumeCapacity(text);
    }
    std.debug.assert(list.items.len <= parts.len);
    std.debug.assert(list.items.ptr == texts.ptr);
    return list.items;
}

/// The request fields after `input`. `model` and `effort` are repeated in the turn metadata.
pub const Tail = struct {
    model: []const u8,
    /// Comma-joined tool objects: the harness catalog, then the host's.
    tools: []const u8,
    /// Bytes written before `tools`, such as the head of its first tool.
    before: []const u8 = "",
    /// Bytes written inside `tools` at `insert_at`, such as entries in a tool's description.
    insert: []const u8 = "",
    insert_at: u32 = 0,
    /// Bytes written after `insert`, in place of the ones `resume_at` skips.
    after: []const u8 = "",
    /// Where `tools` resumes after the insert, which skips the bytes between `insert_at` and it.
    /// Null resumes at `insert_at`.
    resume_at: ?u32 = null,
    /// Tools the caller writes itself, such as text it splices at request time.
    more: ?More = null,
    host_tools: []const u8 = "",
    parallel_tool_calls: bool,
    /// The reasoning effort. Empty omits `reasoning`.
    effort: []const u8,
    /// The session, which is also the thread and the prompt cache key. Empty omits
    /// `prompt_cache_key` and `client_metadata`.
    session_id: []const u8 = "",
    /// The turn number in the turn metadata's `turn_id`.
    turn: u32 = 1,
    /// The Responses lite shape for a known Codex model: the tools
    /// travel in an `additional_tools` input item, so `tools` is left out, `reasoning` gains
    /// `"context":"all_turns"`, and `"text":{"verbosity":"low"}` follows the prompt cache key.
    lite: bool = false,
    /// Whether `reasoning` asks for a summary.
    summary: bool = true,
    /// The prompt cache key, when it is not the session.
    cache_key: []const u8 = "",
    /// A JSON Schema the final message must follow, which Codex CLI 0.169.1's `--output-schema`
    /// sends as a strict `text.format` named `codex_output_schema`. Empty sends no format.
    output_schema: []const u8 = "",
    /// The request is a compaction's summary call: the turn metadata names the request kind
    /// `compaction` and carries this object in place of the model and the effort.
    compaction: ?Compaction = null,
};

/// Tools a harness writes into `tools` itself: with `nested`, entries in a tool's description at
/// `insert_at` before `insert`, and otherwise tool objects after `tools`, each led by a comma.
pub const More = struct {
    nested: bool,
    /// Passed to `write`, and borrowed for the call.
    ctx: *const anyopaque,
    write: *const fn (ctx: *const anyopaque, out: *json.Out) json.Error!void,
};

/// The `compaction` object of Codex's turn metadata. Its strategy is always `memento`.
pub const Compaction = struct {
    trigger: []const u8,
    reason: []const u8,
    implementation: []const u8,
    phase: []const u8,
};

/// Opens the body: `{"model":...,"input":[`. The caller writes the input items, comma-joined,
/// then `writeTail`. The fields follow this order: `model`,
/// `input`, `tools`, `tool_choice`, `parallel_tool_calls`, `reasoning`, `store`, `stream`,
/// `include`, `prompt_cache_key`, `client_metadata`.
pub fn writeHead(out: *json.Out, model: []const u8) json.Error!void {
    const before = out.len;
    try out.raw("{\"model\":");
    try out.string(model);
    try out.raw(",\"input\":[");
    std.debug.assert(out.len >= before + model.len + "{\"model\":\"\",\"input\":[".len);
    std.debug.assert(out.buffer[out.len - 1] == '[');
}

/// Closes the input and writes the rest of the body. `store` is false, so the request carries
/// the whole conversation and asks for encrypted reasoning to send back, as in API key mode.
/// `client_metadata` holds the session, the thread, and the turn metadata, a JSON object
/// serialized into a string.
pub fn writeTail(out: *json.Out, tail: Tail) json.Error!void {
    // The insert goes inside the harness's own tools, which the caller wrote and measured.
    const nested = if (tail.more) |m| m.nested else false;
    // A resume point skips bytes after the insert, so it places the insert too.
    const placed = tail.insert.len > 0 or nested or tail.resume_at != null;
    if (placed) std.debug.assert(tail.insert_at <= tail.tools.len);
    // Direct tools the caller writes follow its own, so they need some before them.
    if (tail.more != null and !nested) std.debug.assert(tail.tools.len > 0);
    if (tail.lite) try out.raw("],\"tool_choice\":\"auto\",\"parallel_tool_calls\":") else {
        try out.raw("],\"tools\":[");
        const at = if (placed) tail.insert_at else tail.tools.len;
        try out.raw(tail.before);
        try out.raw(tail.tools[0..at]);
        if (nested) try tail.more.?.write(tail.more.?.ctx, out);
        try out.raw(tail.insert);
        try out.raw(tail.after);
        const resume_at = tail.resume_at orelse at;
        std.debug.assert(resume_at >= at);
        std.debug.assert(resume_at <= tail.tools.len);
        try out.raw(tail.tools[resume_at..]);
        if (tail.more) |m| if (!m.nested) try m.write(m.ctx, out);
        if (tail.host_tools.len > 0) {
            if (tail.tools.len > 0) try out.byte(',');
            try out.raw(tail.host_tools);
        }
        try out.raw("],\"tool_choice\":\"auto\",\"parallel_tool_calls\":");
    }
    try out.raw(if (tail.parallel_tool_calls) "true" else "false");
    if (tail.effort.len > 0) {
        try out.raw(",\"reasoning\":{\"effort\":");
        try out.string(tail.effort);
        if (tail.summary) try out.raw(",\"summary\":\"auto\"");
        if (tail.lite) try out.raw(",\"context\":\"all_turns\"");
        try out.byte('}');
    }
    try out.raw(",\"store\":false,\"stream\":true,\"include\":[\"reasoning.encrypted_content\"]");
    if (tail.session_id.len > 0) {
        const id = tail.session_id;
        try out.raw(",\"prompt_cache_key\":");
        try out.string(if (tail.cache_key.len > 0) tail.cache_key else id);
        if (tail.lite or tail.output_schema.len > 0) {
            try out.raw(",\"text\":{");
            if (tail.lite) try out.raw("\"verbosity\":\"low\"");
            if (tail.output_schema.len > 0) {
                if (tail.lite) try out.byte(',');
                try out.raw("\"format\":{\"type\":\"json_schema\",\"strict\":true,\"schema\":");
                try out.raw(tail.output_schema);
                try out.raw(",\"name\":\"codex_output_schema\"}");
            }
            try out.byte('}');
        }
        try out.raw(",\"client_metadata\":{\"session_id\":");
        try out.string(id);
        try out.raw(",\"thread_id\":");
        try out.string(id);
        try out.raw(",\"x-codex-turn-metadata\":\"{\\\"session_id\\\":\\\"");
        try escapedTwice(out, id);
        try out.raw("\\\",\\\"thread_id\\\":\\\"");
        try escapedTwice(out, id);
        try out.raw("\\\",\\\"turn_id\\\":\\\"");
        try escapedTwice(out, id);
        try out.byte(':');
        try out.int(tail.turn);
        if (tail.compaction) |c| {
            try out.raw("\\\",\\\"request_kind\\\":\\\"compaction\\\",\\\"compaction\\\":{");
            inline for (.{ "trigger", "reason", "implementation", "phase" }, 0..) |field, i| {
                try out.raw((if (i == 0) "" else ",") ++ "\\\"" ++ field ++ "\\\":\\\"");
                try escapedTwice(out, @field(c, field));
                try out.raw("\\\"");
            }
            try out.raw(",\\\"strategy\\\":\\\"memento\\\"}}\"}");
            return out.byte('}');
        }
        try out.raw("\\\",\\\"request_kind\\\":\\\"turn\\\",\\\"model\\\":\\\"");
        try escapedTwice(out, tail.model);
        try out.raw("\\\",\\\"reasoning_effort\\\":\\\"");
        try escapedTwice(out, tail.effort);
        try out.raw("\\\"}\"}");
    }
    try out.byte('}');
}

/// A string inside a JSON string, so each escape is escaped again.
fn escapedTwice(out: *json.Out, text: []const u8) json.Error!void {
    var unit: [6]u8 = undefined;
    const before = out.len;
    for (text) |c| {
        var once: json.Out = .init(&unit);
        once.escaped(&.{c}) catch unreachable;
        std.debug.assert(once.len > 0);
        try out.escaped(once.written());
    }
    std.debug.assert(out.len - before >= text.len);
}

pub const Role = enum { developer, user };

/// One input message with one `input_text` part, for a prompt, an instruction, or the
/// environment: `{"type":"message","id":...,"role":...,
/// "content":[{"type":"input_text","text":...}]}`.
pub fn writeMessage(out: *json.Out, id: []const u8, role: Role, text: []const u8) json.Error!void {
    const before = out.len;
    try out.raw("{\"type\":\"message\",\"id\":");
    try out.string(id);
    try out.raw(",\"role\":\"");
    try out.raw(@tagName(role));
    try out.raw("\",\"content\":[{\"type\":\"input_text\",\"text\":");
    try out.string(text);
    try out.raw("}]}");
    std.debug.assert(out.len - before > id.len + text.len);
    std.debug.assert(out.buffer[before] == '{');
}

const testing = std.testing;
const sse = @import("../sse.zig");

/// What a reply reduced to, written as one string a test compares with a hand-written one.
fn reduceAll(body: []const u8, split: ?u32) ![]u8 {
    var frame_buffer: [16 << 10]u8 = undefined;
    var scratch: [8 << 10]u8 = undefined;
    var framer: sse.Framer = .init(&frame_buffer);
    var reducer: Reducer = .init(&scratch);
    var got: std.ArrayList(u8) = .empty;
    errdefer got.deinit(testing.allocator);
    const pieces: [2][]const u8 = if (split) |at| .{ body[0..at], body[at..] } else .{ body, "" };
    for (pieces) |piece| {
        try framer.push(piece);
        while (try framer.next()) |event| {
            const a = testing.allocator;
            switch (try reducer.accept(event.name, event.data)) {
                .none, .compaction => {},
                .item_start => |s| try got.print(
                    a,
                    "[{s} {s} {s} {s}]",
                    .{ @tagName(s.kind), s.id, s.call_id, s.name },
                ),
                .text => |t| try got.print(a, "<{s}>", .{t.text}),
                .arguments => |t| try got.print(a, "({s})", .{t.delta}),
                .item_done => |d| try got.print(a, "[done {s}]", .{d.rest}),
                .reasoning => |r| {
                    try got.print(
                        a,
                        "[reasoning {s} {s}",
                        .{ r.id, r.encrypted_content orelse "-" },
                    );
                    for (r.summary) |s| try got.print(a, " {s}", .{s.value});
                    try got.appendSlice(a, "]");
                },
                .finished => |f| try got.print(
                    a,
                    "{{{s} {s} {d} {d} {d}}}",
                    .{
                        @tagName(f.reason),
                        f.raw,
                        f.usage.input_tokens,
                        f.usage.output_tokens,
                        f.usage.cache_read_tokens,
                    },
                ),
                .failed => |f| try got.print(
                    a,
                    "!{s} {s} {s}!",
                    .{ f.event_type, f.code, f.message },
                ),
            }
        }
    }
    try reducer.end();
    return got.toOwnedSlice(testing.allocator);
}

/// The response body of exchange `exchange` in a zeptos-mock fixture, as the server sends it.
fn fixtureBody(comptime path: []const u8, exchange: u32) ![]u8 {
    const Fixture = []const struct { response: struct { body: []const u8 } };
    const parsed = try std.json.parseFromSlice(
        Fixture,
        testing.allocator,
        @embedFile(path),
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    return testing.allocator.dupe(u8, parsed.value[exchange].response.body);
}

test "a text reply reduces to its item, deltas, and usage at every split point" {
    // Expected by hand from tests/fixtures/zeptos/codex-ping.json: one message `msg_zc1` streaming
    // `po` and `ng`, then usage 30 in, 5 out, 0 cached.
    const body = try fixtureBody("../fixtures/codex_ping.json", 0);
    defer testing.allocator.free(body);
    const want = "[message msg_zc1  ]<po><ng>[done ]{stop completed 30 5 0}";
    for (0..body.len + 1) |at| {
        const got = try reduceAll(body, @intCast(at));
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
}

test "a function call streams its arguments and ends the reply with tool calls" {
    // `tests/fixtures/zeptos/codex-exec-echo.json`, first exchange: `exec_command` called as
    // `call_zcEcho` with `{"cmd": "echo hi"}` in two deltas split after its ninth byte, of
    // eighteen.
    const body = try fixtureBody("../fixtures/codex_exec_echo.json", 0);
    defer testing.allocator.free(body);
    const want = "[function_call fc_zc1 call_zcEcho exec_command]({\"cmd\": \")(echo " ++
        "hi\"})[done ]{tool_calls completed 30 5 0}";
    for (0..body.len + 1) |at| {
        const got = try reduceAll(body, @intCast(at));
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
}

test "an item without deltas takes its text or arguments from output_item.done" {
    // The recorded `tool.json` streams no argument deltas, only the finished item.
    const body =
        "data: " ++
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"functi" ++
        "on_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"weather\",\"arguments\":\"" ++
        "\"}}\n\n" ++
        "data: " ++
        "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"functio" ++
        "n_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"weather\",\"arguments\":\"{" ++
        "\\\"city\\\":\\\"Lisbon\\\"}\"}}\n\n" ++
        "data: " ++
        "{\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"messag" ++
        "e\",\"id\":\"m\",\"content\":[]}}\n\n" ++
        "data: " ++
        "{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"message" ++
        "\",\"id\":\"m\",\"content\":[{\"type\":\"output_text\",\"text\":\"a\"},{\"type\":\"outp" ++
        "ut_text\",\"text\":\"b\"}]}}\n\n" ++
        "data: " ++
        "{\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":7,\"output_t" ++
        "okens\":2,\"input_tokens_details\":{\"cached_tokens\":4}}}}\n\n";
    const got = try reduceAll(body, null);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(
        "[function_call fc_1 call_1 weather][done {\"city\":\"Lisbon\"}][message m  ][done " ++
            "ab]{tool_calls completed 7 2 4}",
        got,
    );
}

test "a custom tool call takes its input from input deltas or from the finished item" {
    // The item shapes of a Responses stream: the first call streams `*** Begin` and ` Patch`
    // and its done item repeats the input, which must not be added twice, and the second sends
    // only the done item.
    const body =
        "data: " ++
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"custom" ++
        "_tool_call\",\"id\":\"ctc_1\",\"call_id\":\"call_1\",\"name\":\"apply_patch\",\"input\"" ++
        ":\"\"}}\n\n" ++
        "data: " ++
        "{\"type\":\"response.custom_tool_call_input.delta\",\"output_index\":0,\"delta\":\"*** " ++
        "Begin\"}\n\n" ++
        "data: " ++
        "{\"type\":\"response.custom_tool_call_input.delta\",\"output_index\":0,\"delta\":\" " ++
        "Patch\"}\n\n" ++
        "data: " ++
        "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"custom_" ++
        "tool_call\",\"id\":\"ctc_1\",\"call_id\":\"call_1\",\"name\":\"apply_patch\",\"input\":" ++
        "\"*** Begin Patch\"}}\n\n" ++
        "data: " ++
        "{\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"custom" ++
        "_tool_call\",\"id\":\"ctc_2\",\"call_id\":\"call_2\",\"name\":\"apply_patch\",\"input\"" ++
        ":\"\"}}\n\n" ++
        "data: " ++
        "{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"custom_" ++
        "tool_call\",\"id\":\"ctc_2\",\"call_id\":\"call_2\",\"name\":\"apply_patch\",\"input\":" ++
        "\"a\\nb\"}}\n\n" ++
        "data: " ++
        "{\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":3,\"output_t" ++
        "okens\":1}}}\n\n";
    const want = "[custom_tool_call ctc_1 call_1 apply_patch](*** Begin)( Patch)[done " ++
        "][custom_tool_call ctc_2 call_2 apply_patch][done a\nb]{tool_calls completed 3 1 0}";
    for (0..body.len + 1) |at| {
        const got = try reduceAll(body, @intCast(at));
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
}

test "a reasoning item comes whole with its summary and encrypted content" {
    const body =
        "data: " ++
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"reason" ++
        "ing\",\"id\":\"rs_1\",\"summary\":[]}}\n\n" ++
        "data: " ++
        "{\"type\":\"response.reasoning_summary_text.delta\",\"output_index\":0,\"delta\":\"Thin" ++
        "k\"}\n\n" ++
        "data: " ++
        "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoni" ++
        "ng\",\"id\":\"rs_1\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"Think\"},{\"typ" ++
        "e\":\"summary_text\",\"text\":\"More\"}],\"encrypted_content\":\"gAAA\"}}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{}}\n\n";
    const got = try reduceAll(body, null);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("[reasoning rs_1 gAAA Think More]{stop completed 0 0 0}", got);
}

test "failures carry the error code and the event, and incomplete replies are cut off" {
    {
        const got = try reduceAll(
            "data: " ++
                "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"rate_limit_ex" ++
                "ceeded\",\"message\":\"Slow down\"}}}\n\n",
            null,
        );
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("!response.failed rate_limit_exceeded Slow down!", got);
    }
    {
        // An `error` event with only a type: the type is the code.
        const got = try reduceAll(
            "data: " ++
                "{\"type\":\"error\",\"error\":{\"type\":\"server_error\",\"message\":\"boom\"}}" ++
                "\n\n",
            null,
        );
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("!error server_error boom!", got);
    }
    {
        const got = try reduceAll(
            "data: {\"type\":\"error\",\"code\":\"server_is_overloaded\",\"message\":\"busy\"}\n\n",
            null,
        );
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("!error server_is_overloaded busy!", got);
    }
    {
        const got = try reduceAll(
            "data: " ++
                "{\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reaso" ++
                "n\":\"max_output_tokens\"},\"usage\":{\"output_tokens\":9}}}\n\n",
            null,
        );
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("{length max_output_tokens 0 9 0}", got);
    }
}

test "a stream that ends before response.completed is incomplete, and a closed one refuses more" {
    var scratch: [1024]u8 = undefined;
    var reducer: Reducer = .init(&scratch);
    _ = try reducer.accept("", "{\"type\":\"response.created\",\"response\":{}}");
    try testing.expectError(error.IncompleteStream, reducer.end());
    _ = try reducer.accept("", "{\"type\":\"response.completed\",\"response\":{}}");
    try reducer.end();
    try testing.expectError(
        error.StreamClosed,
        reducer.accept("", "{\"type\":\"response.created\"}"),
    );
}

test "deltas outside their item, a second open item, and a float index are invalid" {
    var scratch: [1024]u8 = undefined;
    const cases = [_][]const []const u8{
        &.{"{\"type\":\"response.output_text.delta\",\"delta\":\"x\"}"},
        &.{
            "{\"type\":\"response.output_item.added\",\"item\":{\"type\":\"message\",\"id\":\"m" ++
                "\"}}",
            "{\"type\":\"response.function_call_arguments.delta\",\"delta\":\"x\"}",
        },
        &.{
            "{\"type\":\"response.output_item.added\",\"item\":{\"type\":\"message\",\"id\":\"m" ++
                "\"}}",
            "{\"type\":\"response.output_item.added\",\"item\":{\"type\":\"message\",\"id\":\"n" ++
                "\"}}",
        },
        &.{
            "{\"type\":\"response.output_item.added\",\"output_index\":1e0,\"item\":{\"type\":\"" ++
                "message\",\"id\":\"m\"}}",
        },
        &.{
            "{\"type\":\"response.output_item.added\",\"item\":{\"type\":\"function_call\",\"id" ++
                "\":\"f\",\"name\":\"n\"}}",
        },
    };
    for (cases) |events| {
        var reducer: Reducer = .init(&scratch);
        for (events[0 .. events.len - 1]) |e| _ = try reducer.accept("", e);
        try testing.expectError(error.InvalidEvent, reducer.accept("", events[events.len - 1]));
    }
    // An unknown event type and an unknown item type are ignored.
    var reducer: Reducer = .init(&scratch);
    try testing.expectEqual(
        Output.none,
        try reducer.accept("", "{\"type\":\"response.in_progress\"}"),
    );
    try testing.expectEqual(
        Output.none,
        try reducer.accept(
            "",
            "{\"type\":\"response.output_item.added\",\"item\":{\"type\":\"web_search_call\"}}",
        ),
    );
}

test "the request keeps its field order and parses back to the same values" {
    var buffer: [1024]u8 = undefined;
    var out: json.Out = .init(&buffer);
    try writeHead(&out, "custom-gpt");
    try writeMessage(&out, "msg_1", .user, "ping \"quoted\"\n");
    try writeTail(&out, .{
        .model = "custom-gpt",
        .tools = "{\"type\":\"function\",\"name\":\"t\"}",
        .host_tools = "{\"type\":\"function\",\"name\":\"h\"}",
        .parallel_tool_calls = true,
        .effort = "low",
        .session_id = "s\"1",
        .turn = 2,
    });
    // Expected bytes by hand from tests/golden/codex-direct-ping/req-0.json's key order and
    // its `client_metadata`, whose turn metadata escapes the quote in the session id twice.
    try testing.expectEqualStrings(
        \\{"model":"custom-gpt","input":[{"type":"message","id":"msg_1","role":"user","content":[{"type":"input_text","text":"ping \"quoted\"\n"}]}],"tools":[{"type":"function","name":"t"},{"type":"function","name":"h"}],"tool_choice":"auto","parallel_tool_calls":true,"reasoning":{"effort":"low","summary":"auto"},"store":false,"stream":true,"include":["reasoning.encrypted_content"],"prompt_cache_key":"s\"1","client_metadata":{"session_id":"s\"1","thread_id":"s\"1","x-codex-turn-metadata":"{\"session_id\":\"s\\\"1\",\"thread_id\":\"s\\\"1\",\"turn_id\":\"s\\\"1:2\",\"request_kind\":\"turn\",\"model\":\"custom-gpt\",\"reasoning_effort\":\"low\"}"}}
    , out.written());
    // `std.json`, an independent reader, reads the text and the metadata string back.
    const Parsed = struct {
        input: []const struct { content: []const struct { text: []const u8 } },
        client_metadata: struct { @"x-codex-turn-metadata": []const u8 },
    };
    const parsed = try std.json.parseFromSlice(
        Parsed,
        testing.allocator,
        out.written(),
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    try testing.expectEqualStrings("ping \"quoted\"\n", parsed.value.input[0].content[0].text);
    const Turn = struct { session_id: []const u8, turn_id: []const u8 };
    const turn = try std.json.parseFromSlice(
        Turn,
        testing.allocator,
        parsed.value.client_metadata.@"x-codex-turn-metadata",
        .{ .ignore_unknown_fields = true },
    );
    defer turn.deinit();
    try testing.expectEqualStrings("s\"1", turn.value.session_id);
    try testing.expectEqualStrings("s\"1:2", turn.value.turn_id);

    // Empty optional fields are left out, and a full buffer is a typed error.
    out = .init(&buffer);
    try writeHead(&out, "m");
    try writeTail(&out, .{ .model = "m", .tools = "", .parallel_tool_calls = false, .effort = "" });
    try testing.expectEqualStrings(
        "{\"model\":\"m\",\"input\":[],\"tools\":[],\"tool_choice\":\"auto\",\"parallel_tool_cal" ++
            "ls\":false,\"store\":false,\"stream\":true,\"include\":[\"reasoning.encrypted_conte" ++
            "nt\"]}",
        out.written(),
    );
    var tiny: [24]u8 = undefined;
    var small: json.Out = .init(&tiny);
    try writeHead(&small, "m");
    try testing.expectError(
        error.Full,
        writeTail(
            &small,
            .{ .model = "m", .tools = "", .parallel_tool_calls = false, .effort = "" },
        ),
    );
}

test "streaming a token allocates nothing from the heap" {
    var scratch: [512]u8 = undefined;
    var reducer: Reducer = .init(&scratch);
    _ = try reducer.accept(
        "",
        "{\"type\":\"response.output_item.added\",\"item\":{\"type\":\"message\",\"id\":\"m\"}}",
    );
    for (0..10_000) |_| {
        const out = try reducer.accept(
            "",
            "{\"type\":\"response.output_text.delta\",\"delta\":\"tok\"}",
        );
        try testing.expectEqualStrings("tok", out.text.text);
    }
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var body_buffer: [8192]u8 = undefined;
    const body = body_buffer[0..smith.slice(&body_buffer)];
    var frame_buffer: [8192]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    var framer: sse.Framer = .init(&frame_buffer);
    var reducer: Reducer = .init(&scratch);
    try framer.push(body);
    var terminal = false;
    while (framer.next() catch return) |event| {
        const output = reducer.accept(event.name, event.data) catch |err| {
            // A response that finished or failed refuses every later event, and nothing else does.
            try testing.expectEqual(terminal, err == error.StreamClosed);
            if (terminal) continue;
            return;
        };
        try testing.expect(!terminal);
        switch (output) {
            .finished, .failed => terminal = true,
            else => {},
        }
    }
    // A stream is complete exactly when the reducer returned a finish or a failure.
    if (terminal) try reducer.end() else try testing.expectError(
        error.IncompleteStream,
        reducer.end(),
    );
}

test "fuzz: any Responses stream ends complete exactly when a finish or failure was returned" {
    // Fuzzed with `zig build fuzz --fuzz=N`. Without it, the corpus runs once: the bodies of
    // tests/fixtures/zeptos/codex-ping.json and codex-exec-echo.json, an incomplete response, and a
    // failure, each followed by one more event. Each entry is the body's length as a
    // little-endian u32, then the body, which is how `Smith` reads `slice`.
    const ping =
        \\event: response.created
        \\data: {"type": "response.created", "response": {"id": "resp_zc1", "status": "in_progress"}}
        \\
        \\event: response.output_item.added
        \\data: {"type": "response.output_item.added", "output_index": 0, "item": {"type": "message", "id": "msg_zc1", "role": "assistant", "status": "in_progress", "content": []}}
        \\
        \\event: response.output_text.delta
        \\data: {"type": "response.output_text.delta", "output_index": 0, "item_id": "msg_zc1", "content_index": 0, "delta": "po"}
        \\
        \\event: response.output_text.delta
        \\data: {"type": "response.output_text.delta", "output_index": 0, "item_id": "msg_zc1", "content_index": 0, "delta": "ng"}
        \\
        \\event: response.output_item.done
        \\data: {"type": "response.output_item.done", "output_index": 0, "item": {"type": "message", "id": "msg_zc1", "role": "assistant", "status": "completed", "content": [{"type": "output_text", "text": "pong", "annotations": []}]}}
        \\
        \\event: response.completed
        \\data: {"type": "response.completed", "response": {"id": "resp_zc1", "status": "completed", "model": "custom-gpt", "output": [], "usage": {"input_tokens": 30, "input_tokens_details": {"cached_tokens": 0}, "output_tokens": 5, "output_tokens_details": {"reasoning_tokens": 0}, "total_tokens": 35}}}
        \\
        \\
    ;
    const call =
        \\event: response.created
        \\data: {"type": "response.created", "response": {"id": "resp_zc1", "status": "in_progress"}}
        \\
        \\event: response.output_item.added
        \\data: {"type": "response.output_item.added", "output_index": 0, "item": {"type": "function_call", "id": "fc_zc1", "call_id": "call_zcEcho", "name": "exec_command", "arguments": "", "status": "in_progress"}}
        \\
        \\event: response.function_call_arguments.delta
        \\data: {"type": "response.function_call_arguments.delta", "output_index": 0, "item_id": "fc_zc1", "delta": "{\"cmd\": \""}
        \\
        \\event: response.function_call_arguments.delta
        \\data: {"type": "response.function_call_arguments.delta", "output_index": 0, "item_id": "fc_zc1", "delta": "echo hi\"}"}
        \\
        \\event: response.function_call_arguments.done
        \\data: {"type": "response.function_call_arguments.done", "output_index": 0, "item_id": "fc_zc1", "arguments": "{\"cmd\": \"echo hi\"}"}
        \\
        \\event: response.output_item.done
        \\data: {"type": "response.output_item.done", "output_index": 0, "item": {"type": "function_call", "id": "fc_zc1", "call_id": "call_zcEcho", "name": "exec_command", "arguments": "{\"cmd\": \"echo hi\"}", "status": "completed"}}
        \\
        \\event: response.completed
        \\data: {"type": "response.completed", "response": {"id": "resp_zc1", "status": "completed", "model": "custom-gpt", "output": [], "usage": {"input_tokens": 30, "input_tokens_details": {"cached_tokens": 0}, "output_tokens": 5, "output_tokens_details": {"reasoning_tokens": 0}, "total_tokens": 35}}}
        \\
        \\
    ;
    const after = "event: response.created\ndata: {\"type\":\"response.created\"}\n\n";
    const incomplete = "data: " ++
        "{\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"ma" ++
        "x_output_tokens\"}}}\n\n" ++ after;
    const failed = "data: " ++
        "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\",\"mess" ++
        "age\":\"x\"}}}\n\n" ++ after;
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        corpusEntry(ping),
        corpusEntry(call ++ after),
        corpusEntry(incomplete),
        corpusEntry(failed),
    } });
}

fn corpusEntry(comptime body: []const u8) *const [body.len + 4]u8 {
    const bytes = comptime std.mem.toBytes(
        std.mem.nativeToLittle(u32, body.len),
    ) ++ body[0..body.len].*;
    return &bytes;
}
