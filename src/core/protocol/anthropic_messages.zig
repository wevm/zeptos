//! The Anthropic Messages stream reducer: one SSE event in, at most one output out. Pure.
//!
//! It keeps no history. Text and tool input reach the caller as deltas, so the caller owns the
//! only copy of the reply and the reducer's memory is constant per stream. Each event's JSON is
//! parsed into a fixed scratch buffer that the caller sizes at open and that resets per event,
//! so a streamed token costs no heap allocation.
//!
//! Stop reasons map as follows: end_turn and stop_sequence stop, tool_use calls tools, max_tokens
//! is cut off, and refusal is filtered. A reply must reach `message_stop`, and its stop reason
//! must agree with whether tools were called. Thinking
//! blocks are passed through as deltas so a later writer can replay them with their signature.
const std = @import("std");

pub const Error = error{
    InvalidEvent,
    ScratchTooSmall,
    IncompleteStream,
    InconsistentFinishReason,
    StreamClosed,
};

pub const StopReason = enum { stop, tool_calls, length, content_filter, pause, other };

pub const FailureKind = enum {
    invalid_request,
    unauthorized,
    forbidden,
    request_too_large,
    rate_limited,
    server_error,
    gateway_timeout,
    provider_error,
};

pub const Usage = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
};

/// What one event produced. Slices borrow the event's bytes or the scratch buffer and are valid
/// until the next call.
pub const Output = union(enum) {
    none,
    text: struct { index: u32, text: []const u8 },
    thinking: struct { index: u32, text: []const u8 },
    signature: struct { index: u32, signature: []const u8 },
    redacted_thinking: struct { index: u32, data: []const u8 },
    tool_start: struct { index: u32, id: []const u8, name: []const u8 },
    tool_input: struct { index: u32, partial_json: []const u8 },
    /// A server summary, whole in its block's start: the reply to a request with `compaction`.
    compaction: struct { index: u32, content: []const u8, signature: []const u8 },
    block_stop: u32,
    /// The reply ended: `message_stop` after a `message_delta` with its stop reason.
    finished: struct { reason: StopReason, raw: []const u8, usage: Usage },
    /// The server reported an error inside the stream. `raw` is its `type` as the server wrote
    /// it, which the retry rules and the error text read.
    failed: struct { kind: FailureKind, raw: []const u8, message: []const u8 },
};

pub const Reducer = struct {
    scratch: []u8,
    phase: enum { initial, streaming, done, failed } = .initial,
    usage: Usage = .{},
    stop: ?StopReason = null,
    stop_raw: [32]u8 = undefined,
    stop_raw_len: u8 = 0,
    tool_blocks: u32 = 0,
    /// The open block when its type is unknown, whose deltas go unread as its start did.
    skipped: ?u32 = null,

    pub fn init(scratch: []u8) Reducer {
        return .{ .scratch = scratch };
    }

    /// Reduces one SSE event. `name` is the SSE `event` field and `data` its payload.
    pub fn accept(self: *Reducer, name: []const u8, data: []const u8) Error!Output {
        _ = name; // The JSON `type` field is authoritative; the SSE name repeats it.
        if (self.phase == .done or self.phase == .failed) return error.StreamClosed;
        if (self.phase == .streaming) if (plainTextDelta(data)) |out|
            return if (self.skipped == out.text.index) .none else out;
        var fba: std.heap.FixedBufferAllocator = .init(self.scratch);
        const event = json.parse(Event, fba.allocator(), data) catch |err| return switch (err) {
            error.OutOfMemory => error.ScratchTooSmall,
            else => self.unread(data),
        };
        const kind = std.meta.stringToEnum(EventType, event.type.value) orelse return .none;
        switch (kind) {
            .message_start => {
                if (self.phase != .initial) return error.InvalidEvent;
                self.phase = .streaming;
                const message = event.message orelse return error.InvalidEvent;
                if (message.usage) |usage| self.addUsage(usage);
                return .none;
            },
            .ping => return .none,
            .content_block_start => {
                try self.expectStreaming();
                const index = (event.index orelse return error.InvalidEvent).value;
                const block = event.content_block orelse return error.InvalidEvent;
                const block_type = std.meta.stringToEnum(
                    BlockType,
                    block.type.value,
                ) orelse {
                    self.skipped = index;
                    return .none;
                };
                return switch (block_type) {
                    .text => if (block.text) |text| if (text.value.len > 0) .{
                        .text = .{ .index = index, .text = text.value },
                    } else .none else .none,
                    .thinking => .none,
                    .redacted_thinking => .{
                        .redacted_thinking = .{
                            .index = index,
                            .data = value(block.data) orelse return error.InvalidEvent,
                        },
                    },
                    .compaction => .{ .compaction = .{
                        .index = index,
                        .content = value(block.content) orelse return error.InvalidEvent,
                        .signature = value(block.signature) orelse return error.InvalidEvent,
                    } },
                    .tool_use => blk: {
                        self.tool_blocks += 1;
                        break :blk .{ .tool_start = .{
                            .index = index,
                            .id = value(block.id) orelse return error.InvalidEvent,
                            .name = value(block.name) orelse return error.InvalidEvent,
                        } };
                    },
                };
            },
            .content_block_delta => {
                try self.expectStreaming();
                const index = (event.index orelse return error.InvalidEvent).value;
                if (self.skipped == index) return .none;
                const delta = event.delta orelse return error.InvalidEvent;
                const delta_type = std.meta.stringToEnum(
                    DeltaType,
                    value(delta.type) orelse return error.InvalidEvent,
                ) orelse return .none;
                return switch (delta_type) {
                    .text_delta => .{
                        .text = .{
                            .index = index,
                            .text = value(delta.text) orelse return error.InvalidEvent,
                        },
                    },
                    .thinking_delta => .{
                        .thinking = .{
                            .index = index,
                            .text = value(delta.thinking) orelse return error.InvalidEvent,
                        },
                    },
                    .signature_delta => .{
                        .signature = .{
                            .index = index,
                            .signature = value(delta.signature) orelse return error.InvalidEvent,
                        },
                    },
                    .input_json_delta => .{
                        .tool_input = .{
                            .index = index,
                            .partial_json = value(
                                delta.partial_json,
                            ) orelse return error.InvalidEvent,
                        },
                    },
                };
            },
            .content_block_stop => {
                try self.expectStreaming();
                const index = (event.index orelse return error.InvalidEvent).value;
                if (self.skipped == index) {
                    self.skipped = null;
                    return .none;
                }
                return .{ .block_stop = index };
            },
            .message_delta => {
                try self.expectStreaming();
                if (event.usage) |usage| self.addUsage(usage);
                if (event.delta) |delta| if (value(delta.stop_reason)) |raw| {
                    // A second, different stop reason is a server contradiction.
                    const reason = stopReasonOf(raw);
                    if (self.stop) |previous| if (previous != reason) return error.InconsistentFinishReason;
                    self.stop = reason;
                    const len: u8 = @intCast(@min(raw.len, self.stop_raw.len));
                    @memcpy(self.stop_raw[0..len], raw[0..len]);
                    self.stop_raw_len = len;
                };
                return .none;
            },
            .message_stop => {
                try self.expectStreaming();
                const reason = self.stop orelse return error.IncompleteStream;
                // Only a finished reply must agree with its tool calls. A cut-off one may stop
                // anywhere.
                if (reason == .stop and
                    self.tool_blocks != 0) return error.InconsistentFinishReason;
                if (reason == .tool_calls and
                    self.tool_blocks == 0) return error.InconsistentFinishReason;
                self.phase = .done;
                return .{
                    .finished = .{
                        .reason = reason,
                        .raw = self.stop_raw[0..self.stop_raw_len],
                        .usage = self.usage,
                    },
                };
            },
            .@"error" => {
                self.phase = .failed;
                const failure = event.@"error" orelse return .{
                    .failed = .{ .kind = .provider_error, .raw = "", .message = "" },
                };
                const raw = value(failure.type) orelse "";
                return .{ .failed = .{
                    .kind = failureKindOf(raw),
                    .raw = raw,
                    .message = value(failure.message) orelse "",
                } };
            },
        }
    }

    /// Call at end of input. A stream that ended before `message_stop` is incomplete.
    pub fn end(self: *const Reducer) Error!void {
        switch (self.phase) {
            .done, .failed => {},
            .initial, .streaming => return error.IncompleteStream,
        }
    }

    /// An event that `Event` does not describe. An unknown event, block or delta type may give a
    /// field another shape, as a `web_search_tool_result` block's `content` is an array, so it is
    /// skipped, and any other event is malformed.
    fn unread(self: *Reducer, data: []const u8) Error!Output {
        std.debug.assert(self.phase == .initial or self.phase == .streaming);
        var fba: std.heap.FixedBufferAllocator = .init(self.scratch);
        const event = json.parse(struct {
            type: json.String,
            index: json.Raw = .{},
            content_block: json.Raw = .{},
            delta: json.Raw = .{},
        }, fba.allocator(), data) catch return error.InvalidEvent;
        const kind = std.meta.stringToEnum(EventType, event.type.value) orelse return .none;
        const starts = kind == .content_block_start;
        if (!starts and kind != .content_block_delta) return error.InvalidEvent;
        try self.expectStreaming();
        const index = std.fmt.parseInt(u32, event.index.bytes, 10) catch return error.InvalidEvent;
        if (!starts and self.skipped == index) return .none;
        const part = if (starts) event.content_block.bytes else event.delta.bytes;
        const typed = json.parse(struct { type: json.String }, fba.allocator(), part) catch
            return error.InvalidEvent;
        const known = if (starts)
            std.meta.stringToEnum(BlockType, typed.type.value) != null
        else
            std.meta.stringToEnum(DeltaType, typed.type.value) != null;
        if (known) return error.InvalidEvent;
        if (starts) self.skipped = index;
        return .none;
    }

    fn expectStreaming(self: *const Reducer) Error!void {
        if (self.phase != .streaming) return error.InvalidEvent;
    }

    fn addUsage(self: *Reducer, usage: WireUsage) void {
        // Later counts replace earlier ones: message_delta reports the running total.
        if (usage.input_tokens) |n| self.usage.input_tokens = n.value;
        if (usage.output_tokens) |n| self.usage.output_tokens = n.value;
        if (usage.cache_read_input_tokens) |n| self.usage.cache_read_tokens = n.value;
        if (usage.cache_creation_input_tokens) |n| self.usage.cache_write_tokens = n.value;
    }
};

const EventType = enum {
    message_start,
    ping,
    content_block_start,
    content_block_delta,
    content_block_stop,
    message_delta,
    message_stop,
    @"error",
};
const BlockType = enum { text, thinking, redacted_thinking, tool_use, compaction };
/// A text delta in the field order the API sends, whose text needs no unescaping, read in place
/// without the JSON parser. A reply's text streams as these. The text holds no quote, backslash,
/// or control byte and is valid UTF-8, so the parser would return the same bytes. Any other
/// shape returns null and goes through the parser.
fn plainTextDelta(data: []const u8) ?Output {
    const head = "{\"type\":\"content_block_delta\",\"index\":";
    const middle = ",\"delta\":{\"type\":\"text_delta\",\"text\":\"";
    const tail = "\"}}";
    if (!std.mem.startsWith(u8, data, head) or !std.mem.endsWith(u8, data, tail)) return null;
    var end: usize = head.len;
    while (end < data.len and end - head.len < 10 and std.ascii.isDigit(data[end])) end += 1;
    const digits = data[head.len..end];
    // JSON numbers have no leading zero.
    if (digits.len == 0 or (digits.len > 1 and digits[0] == '0')) return null;
    const index = std.fmt.parseInt(u32, digits, 10) catch return null;
    if (!std.mem.startsWith(u8, data[end..], middle)) return null;
    const start = end + middle.len;
    if (start > data.len - tail.len) return null;
    const text = data[start .. data.len - tail.len];
    if (json.plainLen(text) != text.len or !std.unicode.utf8ValidateSlice(text)) return null;
    std.debug.assert(start + text.len + tail.len == data.len);
    return .{ .text = .{ .index = index, .text = text } };
}

const DeltaType = enum { text_delta, thinking_delta, signature_delta, input_json_delta };

// String and integer fields are `json.String` and `json.Uint`: a string only as a JSON string and
// an integer only as plain digits, the only spellings Anthropic sends. std.json's own `[]const u8`
// and integer parsing would also accept byte arrays and `1e3`, which links its f128 float parser.
const WireUsage = struct {
    input_tokens: ?json.Uint(u64) = null,
    output_tokens: ?json.Uint(u64) = null,
    cache_read_input_tokens: ?json.Uint(u64) = null,
    cache_creation_input_tokens: ?json.Uint(u64) = null,
};

fn value(field: ?json.String) ?[]const u8 {
    return if (field) |f| f.value else null;
}

const Event = struct {
    type: json.String,
    index: ?json.Uint(u32) = null,
    message: ?struct { usage: ?WireUsage = null } = null,
    content_block: ?struct {
        type: json.String,
        text: ?json.String = null,
        id: ?json.String = null,
        name: ?json.String = null,
        data: ?json.String = null,
        content: ?json.String = null,
        signature: ?json.String = null,
    } = null,
    delta: ?struct {
        type: ?json.String = null,
        text: ?json.String = null,
        thinking: ?json.String = null,
        signature: ?json.String = null,
        partial_json: ?json.String = null,
        stop_reason: ?json.String = null,
    } = null,
    usage: ?WireUsage = null,
    @"error": ?struct { type: ?json.String = null, message: ?json.String = null } = null,
};

pub fn stopReasonOf(raw: []const u8) StopReason {
    const table = [_]struct { []const u8, StopReason }{
        .{ "end_turn", .stop },
        .{ "stop_sequence", .stop },
        .{ "tool_use", .tool_calls },
        .{ "max_tokens", .length },
        .{ "model_context_window_exceeded", .length },
        .{ "refusal", .content_filter },
        .{ "pause_turn", .pause },
    };
    for (table) |entry| if (std.mem.eql(u8, entry[0], raw)) return entry[1];
    return .other;
}

pub fn failureKindOf(name: []const u8) FailureKind {
    const table = [_]struct { []const u8, FailureKind }{
        .{ "invalid_request_error", .invalid_request },
        .{ "authentication_error", .unauthorized },
        .{ "permission_error", .forbidden },
        .{ "request_too_large", .request_too_large },
        .{ "rate_limit_error", .rate_limited },
        .{ "api_error", .server_error },
        .{ "overloaded_error", .server_error },
        .{ "timeout_error", .gateway_timeout },
    };
    for (table) |entry| if (std.mem.eql(u8, entry[0], name)) return entry[1];
    return .provider_error;
}

// The request writer. History arrives as already-serialized message objects, so a request is
// the fixed prefix followed by slices of history: one copy of the conversation lives in memory,
// not one per request (spec, "Memory is bounded at open").

pub const Request = struct {
    model: []const u8,
    max_tokens: u32,
    /// Omitted when empty.
    system: []const u8 = "",
    /// Serialized message objects, oldest first, as `writeTextMessage` produces them.
    messages: []const []const u8,
};

/// Writes a streaming Messages request body up to its closing brace, so the caller may add members.
/// The field set is the one the Messages API requires plus `system`. The Claude harness, not this
/// writer, adds its extra fields (metadata, thinking, context management), so a generic
/// Anthropic-compatible server accepts it.
pub fn writeRequest(out: *json.Out, request: Request) json.Error!void {
    try out.byte('{');
    try out.key("model");
    try out.string(request.model);
    try out.raw(",");
    try out.key("max_tokens");
    try out.int(request.max_tokens);
    try out.raw(",\"stream\":true");
    if (request.system.len > 0) {
        try out.raw(",");
        try out.key("system");
        try out.string(request.system);
    }
    try out.raw(",");
    try out.key("messages");
    try out.byte('[');
    for (request.messages, 0..) |message, i| {
        if (i > 0) try out.byte(',');
        try out.raw(message);
    }
    try out.byte(']');
}

pub const Role = enum { user, assistant };

/// One message with one text block, the shape of a prompt and of a text-only reply.
/// The API rejects an empty text block, so the caller must not pass empty `text`.
pub fn writeTextMessage(out: *json.Out, role: Role, text: []const u8) json.Error!void {
    std.debug.assert(text.len > 0);
    try out.raw("{\"role\":\"");
    try out.raw(@tagName(role));
    try out.raw("\",\"content\":[{\"type\":\"text\",\"text\":");
    try out.string(text);
    try out.raw("}]}");
}

/// A prompt: its files as image and document blocks, then its text block.
pub fn writeUserMessage(
    out: *json.Out,
    text: []const u8,
    files: []const attachments.Attachment,
) json.Error!void {
    std.debug.assert(text.len > 0);
    try out.raw("{\"role\":\"user\",\"content\":[");
    try attachments.writeMessages(out, files);
    try out.raw("{\"type\":\"text\",\"text\":");
    try out.string(text);
    try out.raw("}]}");
}

const attachments = @import("../attachments.zig");
const json = @import("../json.zig");
const testing = std.testing;
const sse = @import("../sse.zig");

test "a two-turn request lists history in order and parses back to the same values" {
    var segment_buffers: [3][128]u8 = undefined;
    var segments: [3][]const u8 = undefined;
    const turns = [_]struct { Role, []const u8 }{ .{
        .user,
        "ping",
    }, .{ .assistant, "pong \"quoted\"" }, .{ .user, "again\n" } };
    for (turns, 0..) |turn, i| {
        var seg: json.Out = .init(&segment_buffers[i]);
        try writeTextMessage(&seg, turn[0], turn[1]);
        segments[i] = seg.written();
    }
    var buffer: [1024]u8 = undefined;
    var out: json.Out = .init(&buffer);
    try writeRequest(
        &out,
        .{
            .model = "claude-haiku-5-5",
            .max_tokens = 1024,
            .system = "be brief",
            .messages = &segments,
        },
    );
    try out.byte('}');

    // Parse with std.json, an independent reader, and compare values, not bytes.
    const Parsed = struct {
        model: []const u8,
        max_tokens: u32,
        stream: bool,
        system: []const u8,
        messages: []const struct {
            role: []const u8,
            content: []const struct { type: []const u8, text: []const u8 },
        },
    };
    const parsed = try std.json.parseFromSlice(Parsed, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("claude-haiku-5-5", parsed.value.model);
    try testing.expectEqual(@as(u32, 1024), parsed.value.max_tokens);
    try testing.expect(parsed.value.stream);
    try testing.expectEqualStrings("be brief", parsed.value.system);
    try testing.expectEqual(3, parsed.value.messages.len);
    for (turns, parsed.value.messages) |turn, message| {
        try testing.expectEqualStrings(@tagName(turn[0]), message.role);
        try testing.expectEqualStrings(turn[1], message.content[0].text);
    }
}

test "an empty system prompt is omitted and a full buffer is a typed error" {
    var buffer: [256]u8 = undefined;
    var out: json.Out = .init(&buffer);
    try writeRequest(&out, .{ .model = "m", .max_tokens = 1, .messages = &.{} });
    try testing.expectEqualStrings(
        "{\"model\":\"m\",\"max_tokens\":1,\"stream\":true,\"messages\":[]",
        out.written(),
    );
    var tiny: [8]u8 = undefined;
    var small: json.Out = .init(&tiny);
    try testing.expectError(
        error.Full,
        writeRequest(&small, .{ .model = "m", .max_tokens = 1, .messages = &.{} }),
    );
}

const Collected = struct {
    text: std.ArrayList(u8) = .empty,
    tools: std.ArrayList(u8) = .empty,
    finished: ?StopReason = null,
    usage: Usage = .{},

    fn deinit(self: *Collected) void {
        self.text.deinit(testing.allocator);
        self.tools.deinit(testing.allocator);
    }
};

/// Feeds one recorded body through the SSE framer and the reducer, as the engine will.
fn reduceBody(body: []const u8) !Collected {
    var frame_buffer: [8192]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    var framer: sse.Framer = .init(&frame_buffer);
    var reducer: Reducer = .init(&scratch);
    var out: Collected = .{};
    errdefer out.deinit();
    try framer.push(body);
    while (try framer.next()) |event| {
        switch (try reducer.accept(event.name, event.data)) {
            .text => |t| try out.text.appendSlice(testing.allocator, t.text),
            .tool_start => |t| try out.tools.print(
                testing.allocator,
                "{s}:{s}(",
                .{ t.id, t.name },
            ),
            .tool_input => |t| try out.tools.appendSlice(testing.allocator, t.partial_json),
            .finished => |f| {
                out.finished = f.reason;
                out.usage = f.usage;
            },
            else => {},
        }
    }
    try reducer.end();
    return out;
}

test "the recorded hello reply reduces to its text, stop reason, and usage" {
    // Expected values read by hand from tests/fixtures/anthropic/hello.json.
    var got = try reduceBody(@embedFile("../fixtures/anthropic_hello.sse"));
    defer got.deinit();
    try testing.expectEqualStrings("Hello from zeptos.", got.text.items);
    try testing.expectEqual(StopReason.stop, got.finished.?);
    try testing.expectEqual(@as(u64, 24), got.usage.input_tokens);
    try testing.expectEqual(@as(u64, 6), got.usage.output_tokens);
}

test "the recorded tool reply reduces to one call with its streamed input" {
    // The fixture holds two exchanges; the first is the tool call.
    const body = @embedFile("../fixtures/anthropic_tool.sse");
    const second = std.mem.indexOf(u8, body[1..], "event: message_start").? + 1;
    var got = try reduceBody(body[0..second]);
    defer got.deinit();
    try testing.expectEqualStrings(
        "toolu_01Weather:weather({\"city\": \"Paris\"}",
        got.tools.items,
    );
    try testing.expectEqual(StopReason.tool_calls, got.finished.?);
    try testing.expectEqualStrings("", got.text.items);
}

test "the recorded server summary reduces to its compaction block and stop reason" {
    // The second exchange of tests/fixtures/anthropic/compact.json, read by hand.
    var scratch: [1024]u8 = undefined;
    var reducer: Reducer = .init(&scratch);
    _ = try reducer.accept(
        "",
        "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":40,\"output_tokens" ++
            "\":1}}}",
    );
    const block = try reducer.accept(
        "",
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"compaction" ++
            "\",\"content\":\"The user asked for a greeting, and the assistant said " ++
            "hello.\",\"signature\":\"c2lnbmF0dXJl\"}}",
    );
    try testing.expectEqual(@as(u32, 0), block.compaction.index);
    try testing.expectEqualStrings(
        "The user asked for a greeting, and the assistant said hello.",
        block.compaction.content,
    );
    try testing.expectEqualStrings("c2lnbmF0dXJl", block.compaction.signature);
    try testing.expectEqual(
        Output{ .block_stop = 0 },
        try reducer.accept("", "{\"type\":\"content_block_stop\",\"index\":0}"),
    );
    _ = try reducer.accept(
        "",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"compaction\"},\"usage\":{\"out" ++
            "put_tokens\":14}}",
    );
    const done = try reducer.accept("", "{\"type\":\"message_stop\"}");
    try testing.expectEqual(StopReason.other, done.finished.reason);
    try testing.expectEqualStrings("compaction", done.finished.raw);
    try testing.expectEqual(@as(u64, 14), done.finished.usage.output_tokens);
    // A compaction block without its signature is not accepted.
    var other: Reducer = .init(&scratch);
    _ = try other.accept("", "{\"type\":\"message_start\",\"message\":{}}");
    try testing.expectError(
        error.InvalidEvent,
        other.accept(
            "",
            "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"compact" ++
                "ion\",\"content\":\"x\"}}",
        ),
    );
}

test "a stream that ends before message_stop is incomplete" {
    var scratch: [1024]u8 = undefined;
    var reducer: Reducer = .init(&scratch);
    _ = try reducer.accept("", "{\"type\":\"message_start\",\"message\":{}}");
    _ = try reducer.accept(
        "",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}",
    );
    try testing.expectError(error.IncompleteStream, reducer.end());
}

test "message_stop without a stop reason is incomplete" {
    var scratch: [1024]u8 = undefined;
    var reducer: Reducer = .init(&scratch);
    _ = try reducer.accept("", "{\"type\":\"message_start\",\"message\":{}}");
    try testing.expectError(
        error.IncompleteStream,
        reducer.accept("", "{\"type\":\"message_stop\"}"),
    );
}

test "a stop reason that contradicts the tool calls is rejected both ways" {
    var scratch: [1024]u8 = undefined;
    {
        var reducer: Reducer = .init(&scratch);
        _ = try reducer.accept("", "{\"type\":\"message_start\",\"message\":{}}");
        _ = try reducer.accept(
            "",
            "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_us" ++
                "e\",\"id\":\"t\",\"name\":\"n\",\"input\":{}}}",
        );
        _ = try reducer.accept(
            "",
            "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}",
        );
        try testing.expectError(
            error.InconsistentFinishReason,
            reducer.accept("", "{\"type\":\"message_stop\"}"),
        );
    }
    {
        var reducer: Reducer = .init(&scratch);
        _ = try reducer.accept("", "{\"type\":\"message_start\",\"message\":{}}");
        _ = try reducer.accept(
            "",
            "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}",
        );
        try testing.expectError(
            error.InconsistentFinishReason,
            reducer.accept("", "{\"type\":\"message_stop\"}"),
        );
    }
    {
        // A reply cut off by max_tokens may hold a partial call.
        var reducer: Reducer = .init(&scratch);
        _ = try reducer.accept("", "{\"type\":\"message_start\",\"message\":{}}");
        _ = try reducer.accept(
            "",
            "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_us" ++
                "e\",\"id\":\"t\",\"name\":\"n\",\"input\":{}}}",
        );
        _ = try reducer.accept(
            "",
            "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}",
        );
        const out = try reducer.accept("", "{\"type\":\"message_stop\"}");
        try testing.expectEqual(StopReason.length, out.finished.reason);
    }
}

test "an error event fails the reply with its mapped kind and closes the stream" {
    var scratch: [1024]u8 = undefined;
    var reducer: Reducer = .init(&scratch);
    _ = try reducer.accept("", "{\"type\":\"message_start\",\"message\":{}}");
    const out = try reducer.accept(
        "",
        "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}",
    );
    try testing.expectEqual(FailureKind.server_error, out.failed.kind);
    try testing.expectEqualStrings("overloaded_error", out.failed.raw);
    try testing.expectEqualStrings("Overloaded", out.failed.message);
    try testing.expectError(error.StreamClosed, reducer.accept("", "{\"type\":\"ping\"}"));
}

test "escaped text decodes into scratch and a too-small scratch is a typed error" {
    var scratch: [1024]u8 = undefined;
    var reducer: Reducer = .init(&scratch);
    _ = try reducer.accept("", "{\"type\":\"message_start\",\"message\":{}}");
    const out = try reducer.accept(
        "",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text" ++
            "\":\"a\\nb\\u00e9\"}}",
    );
    try testing.expectEqualStrings("a\nb\u{e9}", out.text.text);

    var tiny: [8]u8 = undefined;
    var small: Reducer = .init(&tiny);
    try testing.expectError(
        error.ScratchTooSmall,
        small.accept(
            "",
            "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":1}}}",
        ),
    );
}

test "an integer field is plain digits within its type, anything else is a typed error" {
    // The likely mistake is accepting any JSON number by truncating or by std.json's float
    // fallback. Each rejected spelling is a valid JSON number, so only the integer rule rejects it.
    var scratch: [1024]u8 = undefined;
    const rejected = [_][]const u8{
        "{\"type\":\"content_block_stop\",\"index\":1e0}",
        "{\"type\":\"content_block_stop\",\"index\":-1}",
        "{\"type\":\"content_block_stop\",\"index\":1.0}",
        "{\"type\":\"content_block_stop\",\"index\":4294967296}", // maxInt(u32) + 1
        "{\"type\":\"content_block_stop\",\"index\":\"1\"}",
        // `maxInt(u64)` + 1.
        "{\"type\":\"message_delta\",\"usage\":{\"output_tokens\":18446744073709551616}}",
        // `std.json` reads `[]const u8` from an array of byte numbers too; a string is only a
        // string.
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text" ++
            "\":[104,105]}}",
    };
    for (rejected) |data| {
        var reducer: Reducer = .init(&scratch);
        _ = try reducer.accept("", "{\"type\":\"message_start\",\"message\":{}}");
        try testing.expectError(error.InvalidEvent, reducer.accept("", data));
    }
    var reducer: Reducer = .init(&scratch);
    _ = try reducer.accept("", "{\"type\":\"message_start\",\"message\":{}}");
    try testing.expectEqual(
        Output{ .block_stop = 4294967295 },
        try reducer.accept("", "{\"type\":\"content_block_stop\",\"index\":4294967295}"),
    );
    _ = try reducer.accept(
        "",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"outpu" ++
            "t_tokens\":18446744073709551615}}",
    );
    const out = try reducer.accept("", "{\"type\":\"message_stop\"}");
    try testing.expectEqual(@as(u64, 18446744073709551615), out.finished.usage.output_tokens);
}

test "unknown event and block types are ignored, so a new server feature does not break a reply" {
    var scratch: [1024]u8 = undefined;
    var reducer: Reducer = .init(&scratch);
    _ = try reducer.accept("", "{\"type\":\"message_start\",\"message\":{}}");
    try testing.expectEqual(Output.none, try reducer.accept("", "{\"type\":\"future_event\"}"));
    try testing.expectEqual(
        Output.none,
        try reducer.accept(
            "",
            "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_" ++
                "tool_use\"}}",
        ),
    );
}

test "streaming a token allocates nothing from the heap" {
    // The reducer takes no allocator at all; this checks the claim survives refactors by
    // running a long reply through a failing allocator's worth of scratch only.
    var scratch: [512]u8 = undefined;
    var reducer: Reducer = .init(&scratch);
    _ = try reducer.accept("", "{\"type\":\"message_start\",\"message\":{}}");
    for (0..10_000) |_| {
        const out = try reducer.accept(
            "",
            "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"" ++
                "text\":\"tok\"}}",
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
    // A leading space keeps every event off `plainTextDelta`, so this reducer reads each one with
    // the JSON parser, the oracle of the in-place read.
    var parsed_scratch: [4096]u8 = undefined;
    var parsed: Reducer = .init(&parsed_scratch);
    var spaced: [8193]u8 = undefined;
    try framer.push(body);
    var terminal = false;
    while (framer.next() catch return) |event| {
        spaced[0] = ' ';
        @memcpy(spaced[1..][0..event.data.len], event.data);
        const oracle = parsed.accept(event.name, spaced[0 .. event.data.len + 1]);
        const output = reducer.accept(event.name, event.data) catch |err| {
            try testing.expectError(err, oracle);
            // A reply that ended or failed refuses every later event, and nothing else does.
            try testing.expectEqual(terminal, err == error.StreamClosed);
            if (terminal) continue;
            return;
        };
        try testing.expect(!terminal);
        const expected = try oracle;
        try testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(output));
        if (output == .text) {
            try testing.expectEqual(expected.text.index, output.text.index);
            try testing.expectEqualStrings(expected.text.text, output.text.text);
        }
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

test "fuzz: any stream ends complete exactly when a finish or failure was returned" {
    // Fuzzed with `zig build fuzz --fuzz=N`. Without it, the corpus runs once: the recorded
    // replies, then a finished reply followed by more events, and an error event. Each entry is
    // the body's length as a little-endian u32, then the body, which is how `Smith` reads `slice`.
    const after_stop = "event: message_start\ndata: " ++
        "{\"type\":\"message_start\",\"message\":{}}\n\n" ++
        "event: message_delta\ndata: " ++
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n" ++
        "event: ping\ndata: {\"type\":\"ping\"}\n\n";
    const failed = "event: error\ndata: " ++
        "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"x\"}}\n\n" ++
        "event: ping\ndata: {\"type\":\"ping\"}\n\n";
    // Text deltas at the edges of the in-place read, one per entry, since an event the reducer
    // refuses ends the stream: a leading zero, a raw control byte, a bare quote, an escape, a
    // surrogate, a lone UTF-8 lead byte, an index past u32, and text both reads accept.
    const start = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":";
    const text = ",\"delta\":{\"type\":\"text_delta\",\"text\":\"";
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        corpusEntry(@embedFile("../fixtures/anthropic_hello.sse")),
        corpusEntry(@embedFile("../fixtures/anthropic_tool.sse")),
        corpusEntry(after_stop),
        corpusEntry(failed),
        corpusEntry(start ++ "01" ++ text ++ "a\"}}\n\n"),
        corpusEntry(start ++ "0" ++ text ++ "a\x01b\"}}\n\n"),
        corpusEntry(start ++ "0" ++ text ++ "a\"b\"}}\n\n"),
        corpusEntry(start ++ "0" ++ text ++ "a\\nb\"}}\n\n"),
        corpusEntry(start ++ "0" ++ text ++ "\xed\xa0\x80\"}}\n\n"),
        corpusEntry(start ++ "0" ++ text ++ "a\xc3\"}}\n\n"),
        corpusEntry(start ++ "4294967296" ++ text ++ "a\"}}\n\n"),
        corpusEntry(start ++ "3" ++ text ++ "caf\xc3\xa9\"}}\n\n"),
    } });
}

fn corpusEntry(comptime body: []const u8) *const [body.len + 4]u8 {
    const bytes = comptime std.mem.toBytes(
        std.mem.nativeToLittle(u32, body.len),
    ) ++ body[0..body.len].*;
    return &bytes;
}
