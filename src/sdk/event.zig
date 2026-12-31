//! Agent events: what the engine publishes while a request runs, and the queue's lifecycle
//! events, typed. The engine writes each
//! in the event wire format (`src/core/events.zig` and the tool events of `src/engine.zig`),
//! and `parse` reads one, as the TypeScript package's `Event.fromWire` does
//! (`bindings/ts/src/Event.ts`).
const std = @import("std");

/// One event the session published.
pub const Event = struct {
    /// The agent whose engine published the event: 0 for the session, and a child's id for the
    /// agents' events that `Session.Options.child_events` adds. TypeScript sends those to the
    /// session's `child` listeners instead, since it pushes events.
    agent: u32 = 0,
    /// The request the event belongs to.
    request_id: []const u8,
    /// The event's position in the session's log, from 0, and 0 for a live delta.
    seq: u64,
    /// When the session published the event, in milliseconds since the Unix epoch by the clock of
    /// the process that ran it. Null for an event stored before events carried a time, and for a
    /// live delta from another process.
    at: ?i64 = null,
    /// A delta the `stream` plugin delivers live, which takes no seq. TypeScript sends these to
    /// the session's `live` listeners instead.
    live: bool = false,
    payload: Payload,
};

/// A file a prompt carried, without its bytes.
pub const Attachment = struct {
    media_type: []const u8,
    name: []const u8 = "",
    /// The SHA-256 of the file's bytes, in lowercase hex.
    sha256: []const u8,
};

pub const Payload = union(enum) {
    /// A prompt the turn accepted: the request's own, or with `steer` the id of a request steered
    /// into it, and the files sent with it.
    input_accepted: struct {
        input: []const u8,
        session_id: []const u8,
        steer: ?[]const u8 = null,
        attachments: []const Attachment = &.{},
        /// The metadata sent with the prompt, an object the model never reads, or null.
        meta: ?std.json.Value = null,
    },
    /// A `prompt.submit` listener blocked the prompt of request `steer`, which was steered into the
    /// request. No model reads it, and the request goes on without it.
    input_blocked: struct {
        steer: []const u8,
        /// The listener's reason, or empty.
        reason: []const u8,
    },
    run_started: struct { model: []const u8 },
    assistant_delta: Text,
    assistant_message: Text,
    /// A piece of a tool call's input as the model writes it, with the `stream` plugin's
    /// `tool_input`.
    tool_input_delta: struct {
        call_id: []const u8,
        tool: []const u8,
        /// Which model call of the request wrote the input, from 0.
        model_call_index: u32,
        /// The piece of the input's JSON text.
        text: []const u8,
    },
    tool_call: struct {
        call_id: []const u8,
        tool: []const u8,
        /// The input the model wrote, unchanged.
        arguments: std.json.Value,
        model_call_index: u32,
        /// The `exec` call whose cell made this call (`Session.Options.nested_events`). Null for a
        /// call the model made itself.
        parent_call_id: ?[]const u8 = null,
    },
    tool_result: struct {
        call_id: []const u8,
        /// As `tool_call`'s.
        parent_call_id: ?[]const u8 = null,
        tool: []const u8,
        status: Status,
        /// The text the model reads.
        result: []const u8,
    },
    /// `output` is the request's structured output as JSON, when the session asked for one
    /// and the model gave it.
    run_completed: struct { model: []const u8, usage: Usage, output: ?[]const u8 = null },
    /// `code` types a failure a host acts on, such as `model_calls` for a turn past
    /// `Limits.model_calls` or `crashes` for one that stopped its process 6 times in a row, and is
    /// null otherwise.
    run_failed: struct {
        model: []const u8,
        status: Status,
        message: []const u8,
        code: ?[]const u8 = null,
    },
    /// A failed attempt of a model call is sent again after `delay_ns`, the wire's
    /// `model.attempt.retrying`.
    model_attempt_retrying: Retrying,
    /// The request waits behind the running one.
    queued,
    /// The queued request starts.
    running,
    /// A queued request ended `cancelled` without running. `steered` says it went into the
    /// running turn instead.
    result: struct { steered: bool },
    /// The running turn read a steered prompt into its next model call.
    run_steered: struct {
        /// The turn's steers so far, from 1.
        steer_index: u32,
        /// The steered prompt's length in bytes.
        instruction_bytes: u64,
        /// The request the prompt came from.
        message_id: []const u8,
    },
    /// History neared the context window, so a summary call runs before the next model call,
    /// the wire's `model.compaction.started`.
    model_compaction_started: struct {
        /// The model call the summary goes before: 0 before the turn's first.
        after_model_call_index: u32,
        /// The estimate of the next request.
        active_context_tokens: u64,
        /// The estimate at which compaction is due.
        auto_compact_token_limit: u64,
    },
    /// The summary replaced the older history.
    model_compaction_completed: struct { after_model_call_index: u32, usage: CompactionUsage },
    /// The summary call failed or was cancelled, which ends the request with history as it was.
    model_compaction_failed: struct { after_model_call_index: u32, message: []const u8 },
    /// The request stopped at a safe point after `Session.yield`, before model call
    /// `model_call_index`, and stays open. A session opened on the same store sends that call.
    run_yielded: struct { model_call_index: u32 },

    /// Whether the payload is a delta, which the `stream` plugin delivers live.
    pub fn delta(payload: Payload) bool {
        return payload == .assistant_delta or payload == .tool_input_delta;
    }
};

/// A summary call's tokens, in the Messages API's names.
pub const CompactionUsage =
    struct {
        input_tokens: u64,
        cache_creation_input_tokens: u64,
        cache_read_input_tokens: u64,
        output_tokens: u64,
    };

pub const Retrying = struct {
    /// Which model call of the request failed, from 0.
    model_call_index: u32,
    /// What failed, such as `http_server`, or `offline` for a machine without a network.
    error_class: []const u8,
    /// The attempt that failed, from 1.
    attempt: u32,
    /// The next attempt, or `attempt` again when the request never left the machine.
    next_attempt: u32,
    max_attempts: u32,
    /// How long the session waits before the next attempt.
    delay_ns: u64,
    /// The server asked for the wait with `retry-after-ms` or `retry-after`.
    server_requested_delay: bool,
    throttled: bool,
    /// The failure's text.
    message: []const u8,
};

/// Assistant text: a delta as the model writes it, or the whole message.
pub const Text = struct {
    /// Which model call of the request wrote the text, from 0.
    model_call_index: u32,
    text: []const u8,
};

pub const Usage = struct {
    input_tokens: u64,
    output_tokens: u64,
    /// The turn's model calls at the provider's list price, in dollars. Null when the price is
    /// unknown or a subscription pays.
    cost_usd: ?f64 = null,
};

pub const Status = enum { completed, cancelled, failed };

/// The engine's event `wire` with its last field `at`, the time now. The engine reads no clock, so
/// the host adds it. The caller frees the result.
pub fn stamp(gpa: std.mem.Allocator, io: std.Io, wire: []const u8) error{OutOfMemory}![]u8 {
    std.debug.assert(wire.len > 1);
    std.debug.assert(wire[wire.len - 1] == '}');
    const now = std.Io.Clock.real.now(io).toMilliseconds();
    var buffer: [32]u8 = undefined;
    const at = std.fmt.bufPrint(&buffer, ",\"at\":{d}}}", .{now}) catch unreachable;
    return std.mem.concat(gpa, u8, &.{ wire[0 .. wire.len - 1], at });
}

/// Reads one event of the engine's wire format. Every slice is allocated in `arena`.
pub fn parse(arena: std.mem.Allocator, bytes: []const u8) error{ OutOfMemory, InvalidEvent }!Event {
    const Wire = struct {
        request_id: []const u8,
        seq: u64,
        type: []const u8,
        payload: struct {
            input: []const u8 = "",
            attachments: []const Attachment = &.{},
            meta: ?std.json.Value = null,
            session_id: []const u8 = "",
            kind: []const u8 = "",
            request_id: ?[]const u8 = null,
            reason: []const u8 = "",
            steered: bool = false,
            steer_index: u32 = 0,
            instruction_bytes: u64 = 0,
            message_id: []const u8 = "",
            model: []const u8 = "",
            text: []const u8 = "",
            model_call_index: u32 = 0,
            call_id: []const u8 = "",
            parent_call_id: ?[]const u8 = null,
            tool: []const u8 = "",
            arguments: std.json.Value = .null,
            status: Status = .completed,
            result: []const u8 = "",
            usage: Usage = .{ .input_tokens = 0, .output_tokens = 0 },
            @"error": struct { message: []const u8, code: ?[]const u8 = null } = .{ .message = "" },
        },
    };
    // `error` is an object in `run.failed` and a string in `model.attempt.retrying` and
    // `model.compaction.failed`, so the type decides the shape the payload is read as.
    const head = try read(struct { type: []const u8, at: ?i64 = null }, arena, bytes);
    const Type = enum {
        @"input.accepted",
        @"input.blocked",
        @"run.started",
        @"assistant.delta",
        @"assistant.message",
        @"tool.call",
        @"tool.result",
        @"run.completed",
        @"run.failed",
        @"model.attempt.retrying",
        queued,
        running,
        result,
        @"run.steered",
        @"model.compaction.started",
        @"model.compaction.completed",
        @"model.compaction.failed",
        @"tool.input.delta",
        @"run.yielded",
    };
    const kind = std.meta.stringToEnum(Type, head.type) orelse return error.InvalidEvent;
    switch (kind) {
        .@"model.compaction.started" => {
            const C = struct { request_id: []const u8, seq: u64, payload: @FieldType(
                Payload,
                "model_compaction_started",
            ) };
            const c = try read(C, arena, bytes);
            return .{
                .request_id = c.request_id,
                .seq = c.seq,
                .at = head.at,
                .payload = .{ .model_compaction_started = c.payload },
            };
        },
        .@"model.compaction.completed" => {
            const C = struct { request_id: []const u8, seq: u64, payload: @FieldType(
                Payload,
                "model_compaction_completed",
            ) };
            const c = try read(C, arena, bytes);
            return .{
                .request_id = c.request_id,
                .seq = c.seq,
                .at = head.at,
                .payload = .{ .model_compaction_completed = c.payload },
            };
        },
        .@"model.compaction.failed" => {
            const C = struct {
                request_id: []const u8,
                seq: u64,
                payload: struct { after_model_call_index: u32, @"error": []const u8 },
            };
            const c = try read(C, arena, bytes);
            return .{
                .request_id = c.request_id,
                .seq = c.seq,
                .at = head.at,
                .payload = .{
                    .model_compaction_failed = .{
                        .after_model_call_index = c.payload.after_model_call_index,
                        .message = c.payload.@"error",
                    },
                },
            };
        },
        else => {},
    }
    // Each compaction event returned above with its own payload shape.
    std.debug.assert(kind != .@"model.compaction.started");
    std.debug.assert(kind != .@"model.compaction.failed");
    if (kind == .@"model.attempt.retrying") {
        const R = struct {
            request_id: []const u8,
            seq: u64,
            payload: struct {
                model_call_index: u32,
                error_class: []const u8,
                attempt: u32,
                next_attempt: u32,
                max_attempts: u32,
                delay_ns: u64,
                server_requested_delay: bool,
                throttled: bool,
                @"error": []const u8,
            },
        };
        const r = try read(R, arena, bytes);
        const q = r.payload;
        return .{
            .request_id = r.request_id,
            .seq = r.seq,
            .at = head.at,
            .payload = .{ .model_attempt_retrying = .{
                .model_call_index = q.model_call_index,
                .error_class = q.error_class,
                .attempt = q.attempt,
                .next_attempt = q.next_attempt,
                .max_attempts = q.max_attempts,
                .delay_ns = q.delay_ns,
                .server_requested_delay = q.server_requested_delay,
                .throttled = q.throttled,
                .message = q.@"error",
            } },
        };
    }
    const wire = try read(Wire, arena, bytes);
    const p = wire.payload;
    const payload: Payload = switch (kind) {
        .@"input.accepted" => .{
            .input_accepted = .{
                .input = p.input,
                .session_id = p.session_id,
                .steer = if (std.mem.eql(u8, p.kind, "steer")) p.request_id else null,
                .attachments = p.attachments,
                .meta = p.meta,
            },
        },
        .@"input.blocked" => .{ .input_blocked = .{
            .steer = p.request_id orelse return error.InvalidEvent,
            .reason = p.reason,
        } },
        .@"run.started" => .{ .run_started = .{ .model = p.model } },
        .@"assistant.delta" => .{
            .assistant_delta = .{ .model_call_index = p.model_call_index, .text = p.text },
        },
        .@"assistant.message" => .{
            .assistant_message = .{ .model_call_index = p.model_call_index, .text = p.text },
        },
        .@"tool.input.delta" => .{
            .tool_input_delta = .{
                .call_id = p.call_id,
                .tool = p.tool,
                .model_call_index = p.model_call_index,
                .text = p.text,
            },
        },
        .@"tool.call" => .{
            .tool_call = .{
                .call_id = p.call_id,
                .tool = p.tool,
                .arguments = p.arguments,
                .model_call_index = p.model_call_index,
                .parent_call_id = p.parent_call_id,
            },
        },
        .@"tool.result" => .{
            .tool_result = .{
                .call_id = p.call_id,
                .parent_call_id = p.parent_call_id,
                .tool = p.tool,
                .status = p.status,
                .result = p.result,
            },
        },
        .@"run.completed" => .{
            .run_completed = .{
                .model = p.model,
                .usage = p.usage,
                .output = try rawOutput(arena, bytes),
            },
        },
        .@"run.failed" => .{
            .run_failed = .{
                .model = p.model,
                .status = p.status,
                .message = p.@"error".message,
                .code = p.@"error".code,
            },
        },
        .@"model.attempt.retrying", .@"model.compaction.started", .@"model.compaction.completed", .@"model.compaction.failed" => unreachable,
        .queued => .queued,
        .running => .running,
        .result => .{ .result = .{ .steered = p.steered } },
        .@"run.steered" => .{
            .run_steered = .{
                .steer_index = p.steer_index,
                .instruction_bytes = p.instruction_bytes,
                .message_id = p.message_id,
            },
        },
        .@"run.yielded" => .{ .run_yielded = .{ .model_call_index = p.model_call_index } },
    };
    return .{ .request_id = wire.request_id, .seq = wire.seq, .at = head.at, .payload = payload };
}

/// The bytes of `payload.output` as the engine wrote them, or null when the payload has none.
fn rawOutput(
    arena: std.mem.Allocator,
    bytes: []const u8,
) error{ OutOfMemory, InvalidEvent }!?[]const u8 {
    var scanner: std.json.Scanner = .initCompleteInput(arena, bytes);
    var depth: u32 = 0;
    var in_payload = false;
    while (true) {
        const token = scanner.next() catch return error.InvalidEvent;
        switch (token) {
            .object_begin, .array_begin => depth += 1,
            .object_end, .array_end => {
                // The scanner refuses a close without its open.
                std.debug.assert(depth > 0);
                depth -= 1;
                if (in_payload and depth == 1) return null;
            },
            .string => |key| {
                // Keys and values alternate only within objects, so a key is followed by its value.
                if (depth == 1 and std.mem.eql(u8, key, "payload")) {
                    in_payload = true;
                    continue;
                }
                if (in_payload and depth == 2 and std.mem.eql(u8, key, "output")) {
                    _ = scanner.peekNextTokenType() catch return error.InvalidEvent;
                    const start = scanner.cursor;
                    scanner.skipValue() catch return error.InvalidEvent;
                    std.debug.assert(start <= scanner.cursor);
                    std.debug.assert(scanner.cursor <= bytes.len);
                    return try arena.dupe(u8, bytes[start..scanner.cursor]);
                }
                if (depth >= 1) scanner.skipValue() catch return error.InvalidEvent;
            },
            .end_of_document => return null,
            else => {},
        }
    }
}

fn read(
    comptime T: type,
    arena: std.mem.Allocator,
    bytes: []const u8,
) error{ OutOfMemory, InvalidEvent }!T {
    return std.json.parseFromSliceLeaky(
        T,
        arena,
        bytes,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidEvent,
    };
}
