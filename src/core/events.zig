//! Agent events in the event wire format's envelope: `{protocol_version, request_id, seq, type,
//! payload}`, protocol version 1. Pure: each event is written into a caller buffer.
//!
//! Payloads carry the fields milestone 1 can fill. `queued`, `running`, and `result` are the
//! request lifecycle rows of a session's log, sent in the same envelope with their fields as the
//! payload.
const std = @import("std");
const json = @import("json.zig");
const price = @import("price.zig");
const attachments = @import("attachments.zig");

pub const protocol_version = 1;

pub const Kind = enum {
    input_accepted,
    input_blocked,
    run_started,
    assistant_delta,
    assistant_message,
    run_completed,
    run_failed,
    model_attempt_retrying,
    queued,
    running,
    result,
    run_steered,
    model_compaction_started,
    model_compaction_completed,
    model_compaction_failed,
    tool_input_delta,
    run_yielded,

    pub fn wireName(kind: Kind) []const u8 {
        return switch (kind) {
            .input_accepted => "input.accepted",
            .input_blocked => "input.blocked",
            .run_started => "run.started",
            .assistant_delta => "assistant.delta",
            .assistant_message => "assistant.message",
            .run_completed => "run.completed",
            .run_failed => "run.failed",
            .model_attempt_retrying => "model.attempt.retrying",
            .queued => "queued",
            .running => "running",
            .result => "result",
            .run_steered => "run.steered",
            .model_compaction_started => "model.compaction.started",
            .model_compaction_completed => "model.compaction.completed",
            .model_compaction_failed => "model.compaction.failed",
            .tool_input_delta => "tool.input.delta",
            .run_yielded => "run.yielded",
        };
    }

    pub fn terminal(kind: Kind) bool {
        const result = kind == .run_completed or kind == .run_failed;
        // A terminal event ends a run, so its wire name is a `run.` one.
        if (result) std.debug.assert(std.mem.startsWith(u8, wireName(kind), "run."));
        return result;
    }
};

pub const Status = enum { completed, cancelled, failed };

/// An assistant delta or message: `model_call_index`, `item_id`, `phase`, `text`.
/// Milestone 1 has no item ids or phases and writes both as null.
pub const AssistantText = struct { model_call_index: u32, text: []const u8 };

pub const Payload = union(Kind) {
    /// `steer` names the request a steered prompt came from. Null for a request's own prompt.
    /// `files` is the prompt's files as `attachments.encode` writes them. The event names each by
    /// its media type, name, and digest, without its bytes.
    input_accepted: struct {
        session_id: []const u8,
        text: []const u8,
        steer: ?[]const u8 = null,
        files: []const u8 = "",
        /// The host's metadata, a JSON object the engine checked, or empty.
        meta: []const u8 = "",
    },
    /// A UserPromptSubmit hook blocked the prompt of request `steer`, which no model reads.
    /// `reason` is the hook's, or empty.
    input_blocked: struct { steer: []const u8, reason: []const u8 },
    run_started: struct { model: []const u8 },
    assistant_delta: AssistantText,
    assistant_message: AssistantText,
    /// The run's terminal status plus token usage, and its structured output, raw JSON, when the
    /// session asked for one and the turn has it.
    run_completed: struct {
        status: Status,
        model: []const u8,
        input_tokens: u64,
        output_tokens: u64,
        /// The turn's model calls at list price, in pico-dollars. Null without a price.
        cost: ?u64 = null,
        output: []const u8 = "",
    },
    /// `code` types a failure a host acts on, such as `model_calls` for a turn past its cap.
    run_failed: struct {
        status: Status,
        model: []const u8,
        message: []const u8,
        code: ?[]const u8 = null,
    },
    model_attempt_retrying: Retrying,
    /// The request waits behind the running one.
    queued,
    /// The queued request starts.
    running,
    /// A queued request ended without running: `cancelled` with `cancelled: true`, and
    /// `steered: true` when it went into the running turn.
    result: struct { steered: bool },
    /// The running turn read a steered prompt into its next model call.
    /// `steer_index` counts the turn's steers from 1, and `instruction_bytes` is the prompt's
    /// length.
    run_steered: struct { steer_index: u32, instruction_bytes: u64, message_id: []const u8 },
    /// A compaction starts after a model call, with the context estimate and the threshold.
    model_compaction_started: struct {
        after_model_call_index: u32,
        active_context_tokens: u64,
        auto_compact_token_limit: u64,
    },
    /// A compaction committed, with the summary call's usage and no durations.
    model_compaction_completed: struct { after_model_call_index: u32, usage: Tokens },
    /// A compaction failed, with no duration.
    model_compaction_failed: struct { after_model_call_index: u32, message: []const u8 },
    /// A piece of a tool call's input as the model writes it, with `call_id` and `tool` and no
    /// `item_id` or `phase`.
    tool_input_delta: struct {
        model_call_index: u32,
        call_id: []const u8,
        tool: []const u8,
        text: []const u8,
    },
    /// The turn stopped at a safe point before model call `model_call_index`, after a `yield`.
    /// The request stays open, and the session resumed from the store sends that call.
    run_yielded: struct { model_call_index: u32 },
};

/// A model call's token counts, in the Messages API's names.
pub const Tokens = struct { input_tokens: u64 = 0, cache_creation_input_tokens: u64 =
    0,
    cache_read_input_tokens: u64 = 0, output_tokens: u64 = 0 };

/// The `model.attempt.retrying` event: a failed attempt of a model call is sent again after
/// `delay_ns`. `next_attempt` is `attempt` when the machine had no network, since the request
/// never left it. `message` is the failure's text, written as `error`.
pub const Retrying = struct {
    model_call_index: u32,
    error_class: []const u8,
    attempt: u8,
    next_attempt: u8,
    max_attempts: u8,
    delay_ns: u64,
    server_requested_delay: bool,
    throttled: bool,
    message: []const u8,
};

pub fn write(out: *json.Out, request_id: []const u8, seq: u64, payload: Payload) json.Error!void {
    const before = out.len;
    std.debug.assert(before <= out.buffer.len);
    try out.raw("{\"protocol_version\":1,\"request_id\":");
    try out.string(request_id);
    try out.raw(",\"seq\":");
    try out.int(seq);
    try out.raw(",\"type\":\"");
    try out.raw(Kind.wireName(payload));
    try out.raw("\",\"payload\":{");
    switch (payload) {
        .input_accepted => |p| {
            try out.key("session_id");
            try out.string(p.session_id);
            if (p.steer) |id| {
                try out.raw(",\"kind\":\"steer\",\"request_id\":");
                try out.string(id);
                try out.raw(",\"input\":");
            } else try out.raw(",\"kind\":\"prompt\",\"input\":");
            try out.string(p.text);
            // The engine validated the files when it accepted the command.
            var files: [attachments.max_count]attachments.Attachment = undefined;
            const list = attachments.decode(p.files, &files) catch unreachable;
            if (list.len > 0) try out.raw(",\"attachments\":[");
            for (list, 0..) |a, i| {
                if (i > 0) try out.byte(',');
                try out.raw("{\"media_type\":\"");
                try out.raw(a.kind.mediaType());
                try out.raw("\",\"name\":");
                try out.string(a.name);
                try out.raw(",\"sha256\":\"");
                try out.raw(&std.fmt.bytesToHex(a.sha256, .lower));
                try out.byte('"');
                try out.byte('}');
            }
            if (list.len > 0) try out.byte(']');
            if (p.meta.len > 0) {
                try out.raw(",\"meta\":");
                try out.raw(p.meta);
            }
        },
        .input_blocked => |p| {
            std.debug.assert(p.steer.len > 0);
            try out.key("request_id");
            try out.string(p.steer);
            try out.raw(",\"reason\":");
            try out.string(p.reason);
        },
        .run_started => |p| {
            try out.key("model");
            try out.string(p.model);
        },
        .assistant_delta, .assistant_message => |p| {
            try out.key("model_call_index");
            try out.int(p.model_call_index);
            try out.raw(",\"item_id\":null,\"phase\":null,\"text\":");
            try out.string(p.text);
        },
        .run_completed => |p| {
            try out.key("status");
            try out.string(@tagName(p.status));
            try out.raw(",\"model\":");
            try out.string(p.model);
            try out.raw(",\"usage\":{\"input_tokens\":");
            try out.int(p.input_tokens);
            try out.raw(",\"output_tokens\":");
            try out.int(p.output_tokens);
            if (p.cost) |cost| {
                try out.raw(",\"cost_usd\":");
                try price.write(out, cost);
            }
            try out.byte('}');
            if (p.output.len > 0) {
                try out.raw(",\"output\":");
                try out.raw(p.output);
            }
        },
        .run_failed => |p| {
            try out.key("status");
            try out.string(@tagName(p.status));
            try out.raw(",\"model\":");
            try out.string(p.model);
            try out.raw(",\"error\":{");
            if (p.code) |code| {
                try out.raw("\"code\":");
                try out.string(code);
                try out.byte(',');
            }
            try out.raw("\"message\":");
            try out.string(p.message);
            try out.byte('}');
        },
        .model_attempt_retrying => |p| {
            // A request that never left the machine is no attempt, so its number goes again.
            std.debug.assert(p.next_attempt - p.attempt <= 1);
            std.debug.assert(p.attempt >= 1);
            std.debug.assert(p.next_attempt <= p.max_attempts);
            try out.key("model_call_index");
            try out.int(p.model_call_index);
            try out.raw(",\"error_class\":");
            try out.string(p.error_class);
            try out.raw(",\"attempt\":");
            try out.int(p.attempt);
            try out.raw(",\"next_attempt\":");
            try out.int(p.next_attempt);
            try out.raw(",\"max_attempts\":");
            try out.int(p.max_attempts);
            try out.raw(",\"delay_ns\":");
            try out.int(p.delay_ns);
            try out.raw(
                if (p.server_requested_delay) ",\"server_requested_delay\":true" else ",\"server_requested_delay\":false",
            );
            try out.raw(
                if (p.throttled) ",\"throttled\":true,\"error\":" else ",\"throttled\":false,\"e" ++
                    "rror\":",
            );
            try out.string(p.message);
        },
        .queued, .running => {},
        .result => |p| {
            try out.raw("\"status\":\"cancelled\",\"cancelled\":true");
            if (p.steered) try out.raw(",\"steered\":true");
        },
        .model_compaction_started => |p| {
            try out.key("after_model_call_index");
            try out.int(p.after_model_call_index);
            try out.raw(",\"active_context_tokens\":");
            try out.int(p.active_context_tokens);
            try out.raw(",\"auto_compact_token_limit\":");
            try out.int(p.auto_compact_token_limit);
        },
        .model_compaction_completed => |p| {
            try out.key("after_model_call_index");
            try out.int(p.after_model_call_index);
            try out.raw(
                ",\"attempt\":1,\"connection_generation\":0,\"status\":\"completed\",\"usage\":{" ++
                    "\"input_tokens\":",
            );
            try out.int(p.usage.input_tokens);
            try out.raw(",\"cache_creation_input_tokens\":");
            try out.int(p.usage.cache_creation_input_tokens);
            try out.raw(",\"cache_read_input_tokens\":");
            try out.int(p.usage.cache_read_input_tokens);
            try out.raw(",\"output_tokens\":");
            try out.int(p.usage.output_tokens);
            try out.byte('}');
        },
        .model_compaction_failed => |p| {
            try out.key("after_model_call_index");
            try out.int(p.after_model_call_index);
            try out.raw(",\"error\":");
            try out.string(p.message);
        },
        .tool_input_delta => |p| {
            try out.key("model_call_index");
            try out.int(p.model_call_index);
            try out.raw(",\"call_id\":");
            try out.string(p.call_id);
            try out.raw(",\"tool\":");
            try out.string(p.tool);
            try out.raw(",\"text\":");
            try out.string(p.text);
        },
        .run_yielded => |p| {
            try out.key("model_call_index");
            try out.int(p.model_call_index);
        },
        .run_steered => |p| {
            // The turn counts its steers from 1.
            std.debug.assert(p.steer_index >= 1);
            try out.key("steer_index");
            try out.int(p.steer_index);
            try out.raw(",\"instruction_bytes\":");
            try out.int(p.instruction_bytes);
            try out.raw(",\"message_id\":");
            try out.string(p.message_id);
        },
    }
    try out.raw("}}");
    std.debug.assert(out.len > before);
    std.debug.assert(out.buffer[out.len - 1] == '}');
}

const testing = std.testing;

test "an event is the wire envelope and parses back with std.json" {
    var buffer: [256]u8 = undefined;
    var out: json.Out = .init(&buffer);
    try write(
        &out,
        "r\"1",
        7,
        .{ .assistant_delta = .{ .model_call_index = 2, .text = "Hel\nlo" } },
    );
    const Envelope = struct {
        protocol_version: u32,
        request_id: []const u8,
        seq: u64,
        type: []const u8,
        payload: struct {
            model_call_index: u32,
            item_id: ?[]const u8,
            phase: ?[]const u8,
            text: []const u8,
        },
    };
    const parsed = try std.json.parseFromSlice(Envelope, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(u32, 1), parsed.value.protocol_version);
    try testing.expectEqualStrings("r\"1", parsed.value.request_id);
    try testing.expectEqual(@as(u64, 7), parsed.value.seq);
    try testing.expectEqualStrings("assistant.delta", parsed.value.type);
    try testing.expectEqual(@as(u32, 2), parsed.value.payload.model_call_index);
    try testing.expectEqualStrings("Hel\nlo", parsed.value.payload.text);
}

test "every kind writes valid JSON and only run.completed and run.failed are terminal" {
    var buffer: [512]u8 = undefined;
    const samples = [_]Payload{
        .{ .input_accepted = .{ .session_id = "s", .text = "ping" } },
        .{ .run_started = .{ .model = "m" } },
        .{ .assistant_delta = .{ .model_call_index = 0, .text = "a" } },
        .{ .assistant_message = .{ .model_call_index = 0, .text = "a" } },
        .{
            .run_completed = .{
                .status = .completed,
                .model = "m",
                .input_tokens = std.math.maxInt(u64),
                .output_tokens = 0,
            },
        },
        .{ .run_failed = .{ .status = .failed, .model = "m", .message = "boom" } },
        .{
            .model_attempt_retrying = .{
                .model_call_index = 0,
                .error_class = "http_server",
                .attempt = 1,
                .next_attempt = 2,
                .max_attempts = 11,
                .delay_ns = 585_000_000,
                .server_requested_delay = false,
                .throttled = false,
                .message = "Messages HTTP 500: {\"a\":1}",
            },
        },
        .{ .input_accepted = .{ .session_id = "s", .text = "too", .steer = "r\"2" } },
        .queued,
        .running,
        .{ .result = .{ .steered = true } },
        .{ .result = .{ .steered = false } },
        .{ .run_steered = .{ .steer_index = 1, .instruction_bytes = 3, .message_id = "r2" } },
        .{
            .model_compaction_started = .{
                .after_model_call_index = 1,
                .active_context_tokens = 170_020,
                .auto_compact_token_limit = 167_000,
            },
        },
        .{
            .model_compaction_completed = .{
                .after_model_call_index = 1,
                .usage = .{ .input_tokens = 170_000, .output_tokens = 40 },
            },
        },
        .{
            .model_compaction_failed = .{
                .after_model_call_index = 0,
                .message = "compaction summary did not end normally",
            },
        },
        .{
            .tool_input_delta = .{
                .model_call_index = 1,
                .call_id = "toolu_1",
                .tool = "weather",
                .text = "{\"city\":\"Lis",
            },
        },
    };
    var terminals: u32 = 0;
    for (samples) |sample| {
        var out: json.Out = .init(&buffer);
        try write(&out, "r", 0, sample);
        // Usage counts come from provider bytes, so the widest u64 must print whole.
        if (sample == .run_completed) try testing.expect(
            std.mem.endsWith(
                u8,
                out.written(),
                "\"usage\":{\"input_tokens\":18446744073709551615,\"output_tokens\":0}}}",
            ),
        );
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            testing.allocator,
            out.written(),
            .{},
        );
        parsed.deinit();
        if (Kind.terminal(sample)) terminals += 1;
    }
    try testing.expectEqual(@as(u32, 2), terminals);
}

test "model.attempt.retrying keeps the wire field order" {
    // The keys in the event wire format's order.
    var buffer: [512]u8 = undefined;
    var out: json.Out = .init(&buffer);
    try write(
        &out,
        "r",
        3,
        .{
            .model_attempt_retrying = .{
                .model_call_index = 1,
                .error_class = "http_rate_limit",
                .attempt = 2,
                .next_attempt = 3,
                .max_attempts = 10,
                .delay_ns = 1_200_000_000,
                .server_requested_delay = true,
                .throttled = true,
                .message = "a \"b\"",
            },
        },
    );
    try testing.expectEqualStrings(
        \\{"protocol_version":1,"request_id":"r","seq":3,"type":"model.attempt.retrying","payload":{"model_call_index":1,"error_class":"http_rate_limit","attempt":2,"next_attempt":3,"max_attempts":10,"delay_ns":1200000000,"server_requested_delay":true,"throttled":true,"error":"a \"b\""}}
    , out.written());
}

test "the queue's events keep the wire field order" {
    // A result writes its fields after `status`, and `run.steered` writes `message_id` after
    // its two other keys.
    var buffer: [512]u8 = undefined;
    const cases = [_]struct { Payload, []const u8 }{
        .{
            .queued,
            "{\"protocol_version\":1,\"request_id\":\"r\",\"seq\":3,\"type\":\"queued\",\"payloa" ++
                "d\":{}}",
        },
        .{
            .running,
            "{\"protocol_version\":1,\"request_id\":\"r\",\"seq\":3,\"type\":\"running\",\"paylo" ++
                "ad\":{}}",
        },
        .{
            .{ .result = .{ .steered = false } },
            "{\"protocol_version\":1,\"request_id\":\"r\",\"seq\":3,\"type\":\"result\",\"payloa" ++
                "d\":{\"status\":\"cancelled\",\"cancelled\":true}}",
        },
        .{
            .{ .result = .{ .steered = true } },
            "{\"protocol_version\":1,\"request_id\":\"r\",\"seq\":3,\"type\":\"result\",\"payloa" ++
                "d\":{\"status\":\"cancelled\",\"cancelled\":true,\"steered\":true}}",
        },
        .{
            .{
                .run_steered = .{ .steer_index = 2, .instruction_bytes = 12, .message_id = "r\"2" },
            },
            "{\"protocol_version\":1,\"request_id\":\"r\",\"seq\":3,\"type\":\"run.steered\",\"p" ++
                "ayload\":{\"steer_index\":2,\"instruction_bytes\":12,\"message_id\":\"r\\\"2\"}}",
        },
        .{
            .{ .input_accepted = .{ .session_id = "s", .text = "go", .steer = "r2" } },
            "{\"protocol_version\":1,\"request_id\":\"r\",\"seq\":3,\"type\":\"input.accepted\"," ++
                "\"payload\":{\"session_id\":\"s\",\"kind\":\"steer\",\"request_id\":\"r2\",\"in" ++
                "put\":\"go\"}}",
        },
        .{
            .{ .input_accepted = .{ .session_id = "s", .text = "go" } },
            "{\"protocol_version\":1,\"request_id\":\"r\",\"seq\":3,\"type\":\"input.accepted\"," ++
                "\"payload\":{\"session_id\":\"s\",\"kind\":\"prompt\",\"input\":\"go\"}}",
        },
    };
    for (cases) |case| {
        var out: json.Out = .init(&buffer);
        try write(&out, "r", 3, case[0]);
        try testing.expectEqualStrings(case[1], out.written());
    }
}
