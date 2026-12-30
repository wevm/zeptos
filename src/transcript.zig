//! The text of a history that a session carries across a switch of harness: the user prompts,
//! the assistant's text, each tool call with its input and result, and the readable summary of
//! an earlier compaction, oldest first, as one user message the new harness's model reads.
//! History holds its protocol's wire shape (Messages blocks, Responses items, Chat messages, or
//! Interactions steps),
//! and no model reads another protocol's shape, so a switch replaces history with this text.
//!
//! The text leaves out:
//! - Reasoning and thinking, with their signatures and encrypted content.
//! - Images, and a Responses `compaction` item, whose summary is encrypted.
//! - The harness's own context: system messages and `<system-reminder>` texts on Messages,
//!   developer items, `<environment_context>`, and `<permissions instructions>` on Responses,
//!   and system messages on Chat. The new harness writes its own before the text.
//! - What the host's hooks added, as system messages, developer items, `<hook_prompt>`, or
//!   `<system-reminder>` texts. The SessionStart hooks run again after a switch.
//!
//! Each tool result keeps its first and last `result_bytes`. The text keeps the newest entries
//! within the caller's budget and names how many older ones it left out, so a long session
//! fits a model with a smaller window.
const std = @import("std");
const core = @import("core");

const json = core.json;

/// The wire shape of the history a transcript reads.
pub const Protocol = enum { messages, responses, chat, interactions };

/// The bytes of a tool result's head and of its tail that a transcript keeps.
pub const result_bytes = 2000;

const intro = "This session continues a conversation that another model began. Its transcript " ++
    "follows, oldest first. Reasoning, images, and the earlier harness's own context are left " ++
    "out, and tool calls name the tools of that harness, which may differ from the tools " ++
    "offered now.";

/// Writes the transcript of `segments`, history in `protocol`'s shape, into `out`: at most
/// `budget` bytes of entries, the newest kept. Returns `error.Corrupt` for a segment that is
/// not its protocol's JSON.
pub fn write(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    protocol: Protocol,
    segments: []const []const u8,
    budget: usize,
) error{ OutOfMemory, Corrupt }!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var entries: std.ArrayList([]const u8) = .empty;
    for (segments) |segment| {
        const list = try core.protocol.openai_chat.segmentList(arena, segment);
        const read = switch (protocol) {
            .messages => readMessages(arena, &entries, list),
            .responses => readResponses(arena, &entries, list),
            .chat => readChat(arena, &entries, list),
            .interactions => readInteractions(arena, &entries, list),
        };
        read catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Corrupt,
        };
    }
    // The newest entries that fit the budget, and always the newest one.
    var first = entries.items.len;
    var bytes: usize = 0;
    while (first > 0) {
        const size = entries.items[first - 1].len + 2;
        if (bytes + size > budget and first < entries.items.len) break;
        bytes += size;
        first -= 1;
    }
    try out.appendSlice(gpa, intro);
    if (first > 0) try out.print(gpa, " The {d} oldest entries are left out to fit the context.", .{first});
    try out.appendSlice(gpa, "\n\n<transcript>\n");
    for (entries.items[first..]) |entry| {
        try out.appendSlice(gpa, entry);
        try out.appendSlice(gpa, "\n\n");
    }
    try out.appendSlice(gpa, "</transcript>");
}

const ParseError = json.ParseError;

/// Every field the readers take from any protocol's messages, blocks, items, or parts. One
/// type keeps the parse to one instance in the wasm module, since each type `json.parse` reads
/// is code of its own.
const Node = struct {
    type: ?json.String = null,
    role: ?json.String = null,
    text: ?json.String = null,
    name: ?json.String = null,
    content: json.Raw = .{},
    input: json.Raw = .{},
    arguments: json.Raw = .{},
    output: json.Raw = .{},
    result: json.Raw = .{},
    function: json.Raw = .{},
    tool_calls: json.Raw = .{},
    is_error: ?bool = null,
};

fn value(field: ?json.String) []const u8 {
    return if (field) |f| f.value else "";
}

fn nodes(arena: std.mem.Allocator, raw: json.Raw) ParseError![]const Node {
    const bytes = std.mem.trim(u8, raw.bytes, " \n\t\r");
    if (bytes.len == 0 or std.mem.eql(u8, bytes, "null")) return &.{};
    return json.parse([]const Node, arena, bytes);
}

/// A JSON string as its text, or any other value as its JSON.
fn text(arena: std.mem.Allocator, raw: json.Raw) ParseError![]const u8 {
    const bytes = std.mem.trim(u8, raw.bytes, " \n\t\r");
    if (bytes.len == 0 or std.mem.eql(u8, bytes, "null")) return "";
    if (bytes[0] != '"') return bytes;
    return (try json.parse(json.String, arena, bytes)).value;
}

/// A content value as text: a string, or the texts of an array of content parts.
fn contentText(arena: std.mem.Allocator, raw: json.Raw) ParseError![]const u8 {
    const bytes = std.mem.trim(u8, raw.bytes, " \n\t\r");
    if (bytes.len == 0 or bytes[0] != '[') return text(arena, raw);
    var out: std.ArrayList(u8) = .empty;
    for (try nodes(arena, raw)) |part| if (part.text) |t| {
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, t.value);
    };
    return out.items;
}

fn add(
    arena: std.mem.Allocator,
    entries: *std.ArrayList([]const u8),
    label: []const u8,
    body: []const u8,
) error{OutOfMemory}!void {
    const trimmed = std.mem.trim(u8, body, " \n");
    if (trimmed.len == 0) return;
    try entries.append(arena, try std.mem.concat(arena, u8, &.{ label, ": ", trimmed }));
}

fn addCall(
    arena: std.mem.Allocator,
    entries: *std.ArrayList([]const u8),
    name: []const u8,
    input: []const u8,
) error{OutOfMemory}!void {
    try entries.append(arena, try std.mem.concat(arena, u8, &.{ "Tool call ", name, ": ", input }));
}

/// A tool result, cut to its first and last `result_bytes`.
fn addResult(
    arena: std.mem.Allocator,
    entries: *std.ArrayList([]const u8),
    failed: bool,
    result: []const u8,
) error{OutOfMemory}!void {
    const label = if (failed) "Tool error: " else "Tool result: ";
    const body = std.mem.trimEnd(u8, result, " \n");
    if (body.len <= 2 * result_bytes) {
        return entries.append(arena, try std.mem.concat(arena, u8, &.{ label, body }));
    }
    var head: usize = result_bytes;
    var tail = body.len - result_bytes;
    // Each cut falls on a UTF-8 boundary.
    while (head > 0 and body[head] & 0xC0 == 0x80) head -= 1;
    while (tail < body.len and body[tail] & 0xC0 == 0x80) tail += 1;
    const gap = try arena.print("\n[{d} bytes left out]\n", .{tail - head});
    try entries.append(arena, try std.mem.concat(arena, u8, &.{ label, body[0..head], gap, body[tail..] }));
}

fn readMessages(
    arena: std.mem.Allocator,
    entries: *std.ArrayList([]const u8),
    list: []const u8,
) ParseError!void {
    for (try json.parse([]const Node, arena, list)) |m| {
        const role = value(m.role);
        if (std.mem.eql(u8, role, "system")) continue;
        const label = if (std.mem.eql(u8, role, "user")) "User" else "Assistant";
        const bytes = std.mem.trim(u8, m.content.bytes, " \n\t\r");
        if (bytes.len > 0 and bytes[0] == '"') {
            try add(arena, entries, label, try text(arena, m.content));
            continue;
        }
        for (try nodes(arena, m.content)) |b| {
            const kind = value(b.type);
            if (std.mem.eql(u8, kind, "text")) {
                const t = value(b.text);
                if (std.mem.startsWith(u8, t, "<system-reminder>")) continue;
                try add(arena, entries, label, t);
            } else if (std.mem.eql(u8, kind, "tool_use")) {
                try addCall(arena, entries, value(b.name), try text(arena, b.input));
            } else if (std.mem.eql(u8, kind, "tool_result")) {
                try addResult(arena, entries, b.is_error orelse false, try contentText(arena, b.content));
            } else if (std.mem.eql(u8, kind, "compaction")) {
                try add(arena, entries, "Summary", try contentText(arena, b.content));
            }
        }
    }
}

fn readResponses(
    arena: std.mem.Allocator,
    entries: *std.ArrayList([]const u8),
    list: []const u8,
) ParseError!void {
    for (try json.parse([]const Node, arena, list)) |item| {
        const kind = if (item.type) |t| t.value else "message";
        if (std.mem.eql(u8, kind, "message")) {
            const role = value(item.role);
            if (std.mem.eql(u8, role, "developer") or std.mem.eql(u8, role, "system")) continue;
            const body = try contentText(arena, item.content);
            const user = std.mem.eql(u8, role, "user");
            // The next harness sends its own rules.
            if (user and (std.mem.startsWith(u8, body, "# AGENTS.md instructions") or
                std.mem.startsWith(u8, body, "<environment_context>") or
                std.mem.startsWith(u8, body, "<hook_prompt ") or
                std.mem.startsWith(u8, body, "<system-reminder>") or
                std.mem.startsWith(u8, body, "<permissions instructions>"))) continue;
            try add(arena, entries, if (user) "User" else "Assistant", body);
        } else if (std.mem.eql(u8, kind, "function_call")) {
            try addCall(arena, entries, value(item.name), try text(arena, item.arguments));
        } else if (std.mem.eql(u8, kind, "custom_tool_call")) {
            try addCall(arena, entries, value(item.name), try text(arena, item.input));
        } else if (std.mem.eql(u8, kind, "function_call_output") or
            std.mem.eql(u8, kind, "custom_tool_call_output"))
        {
            try addResult(arena, entries, false, try contentText(arena, item.output));
        }
    }
}

fn readInteractions(
    arena: std.mem.Allocator,
    entries: *std.ArrayList([]const u8),
    list: []const u8,
) ParseError!void {
    for (try json.parse([]const Node, arena, list)) |step| {
        const kind = value(step.type);
        if (std.mem.eql(u8, kind, "user_input")) {
            const body = try contentText(arena, step.content);
            if (std.mem.startsWith(u8, body, "<system-reminder>")) continue;
            try add(arena, entries, "User", body);
        } else if (std.mem.eql(u8, kind, "model_output")) {
            try add(arena, entries, "Assistant", try contentText(arena, step.content));
        } else if (std.mem.eql(u8, kind, "function_call")) {
            try addCall(arena, entries, value(step.name), try text(arena, step.arguments));
        } else if (std.mem.eql(u8, kind, "function_result")) {
            const failed = step.is_error orelse false;
            try addResult(arena, entries, failed, try contentText(arena, step.result));
        }
    }
}

fn readChat(
    arena: std.mem.Allocator,
    entries: *std.ArrayList([]const u8),
    list: []const u8,
) ParseError!void {
    for (try json.parse([]const Node, arena, list)) |m| {
        const role = value(m.role);
        if (std.mem.eql(u8, role, "system")) continue;
        const body = try contentText(arena, m.content);
        if (std.mem.eql(u8, role, "user") and
            std.mem.startsWith(u8, body, "<system-reminder>")) continue;
        if (std.mem.eql(u8, role, "tool")) {
            try addResult(arena, entries, false, body);
            continue;
        }
        try add(arena, entries, if (std.mem.eql(u8, role, "user")) "User" else "Assistant", body);
        for (try nodes(arena, m.tool_calls)) |call| {
            const function = try json.parse(Node, arena, call.function.bytes);
            try addCall(arena, entries, value(function.name), try text(arena, function.arguments));
        }
    }
}
