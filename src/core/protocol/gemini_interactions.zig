//! The Gemini Interactions API stream reducer and step writers, for stateless requests with
//! `store: false`. Pure.
//!
//! The reducer takes one SSE data payload and returns the outputs of the Anthropic Messages
//! reducer (`anthropic_messages.Output`), so one engine path serves both. A payload may produce
//! several, since `step.start` can carry text, a summary, a signature, or arguments. Each
//! payload's JSON is parsed into a fixed scratch buffer that resets per payload, so a streamed
//! token costs no heap allocation.
//!
//! Written from Google's documents and published types, both read on 2026-12-28. No live reply
//! has been recorded, so the rules below are Google's words and not observations:
//! - https://ai.google.dev/gemini-api/docs/streaming for the events and their order.
//! - https://ai.google.dev/gemini-api/docs/thinking and /function-calling, "Stateless", for
//!   what a later request sends back: every `thought`, `model_output`, and `function_call` step
//!   as the model wrote it.
//! - https://ai.google.dev/gemini-api/docs/api-errors for the `error` event and its codes.
//! - The types of `@google/genai` 3.12.0 (`InteractionSseEventInteractionStatus`, `StepStart`,
//!   `StepDelta`) for the statuses and optional fields.
//!
//! Rules where the documents leave a choice:
//! - An unknown event or delta type is skipped, as the streaming page asks. An unknown step type
//!   fails the reply with `UnsupportedStep`: history must send each step back, and one that is
//!   dropped would fail a later request instead.
//! - The thinking page says only `thought` steps carry a signature here. The function calling
//!   page shows one on a `function_call` step. One is read on any step and sent back where it
//!   came.
//! - A step has one signature. An empty one counts as absent, since `step.start` sends `""`
//!   before the delta that carries it. A second, different one is `ConflictingSignature`.
//! - `requires_continuation` and `budget_exceeded` end the reply as `incomplete` does. The
//!   continuation token is not used.
//! - `[DONE]` before `interaction.completed` produces nothing, so the stream's end reports the
//!   reply as incomplete and the retry rules apply.
//! - `total_input_tokens` includes the cached tokens, so `input_tokens` leaves them out, as
//!   Anthropic's does. Thought tokens are billed as output and join `output_tokens`.
const std = @import("std");
const json = @import("../json.zig");
const messages = @import("anthropic_messages.zig");
const attachments = @import("../attachments.zig");

pub const Output = messages.Output;

pub const Error = error{
    ConflictingSignature,
    InvalidEvent,
    InvalidStatus,
    ScratchTooSmall,
    StreamClosed,
    UnsupportedStep,
};

/// The step the stream is inside.
const Step = enum { none, thought, model_output, function_call };

pub const Reducer = struct {
    /// Parse space for one payload, reset on every call. It holds the decoded payload and the
    /// outputs of one call.
    scratch: []u8,
    phase: enum { streaming, done, closed } = .streaming,
    step: Step = .none,
    index: u32 = 0,
    calls: u32 = 0,
    /// The open step's signature arrived, with this digest.
    signature: ?u64 = null,

    pub fn init(scratch: []u8) Reducer {
        std.debug.assert(scratch.len > 0);
        return .{ .scratch = scratch };
    }

    /// Reduces one SSE data payload. The outputs borrow `data` and the scratch buffer until the
    /// next call. After an error the reducer refuses every payload.
    pub fn accept(self: *Reducer, data: []const u8) Error![]const Output {
        if (self.phase != .streaming) return error.StreamClosed;
        errdefer self.phase = .closed;
        if (std.mem.eql(u8, std.mem.trim(u8, data, " "), "[DONE]")) return &.{};
        var fba: std.heap.FixedBufferAllocator = .init(self.scratch);
        const gpa = fba.allocator();
        const event = try parse(Event, gpa, data);
        // An error body may arrive without its `event_type`.
        if (event.@"error") |e| return self.failed(gpa, text(e.code), text(e.message));
        const kind = std.meta.stringToEnum(
            enum { @"step.start", @"step.delta", @"step.stop", @"interaction.completed", @"error" },
            text(event.event_type),
        ) orelse return &.{};
        switch (kind) {
            .@"step.start" => return self.start(gpa, event),
            .@"step.delta" => return self.delta(gpa, event),
            .@"step.stop" => {
                if (self.step == .none) return error.InvalidEvent;
                try self.sameStep(event);
                self.step = .none;
                return one(gpa, .{ .block_stop = self.index });
            },
            .@"interaction.completed" => return self.completed(gpa, event),
            .@"error" => return self.failed(gpa, "", ""),
        }
    }

    fn start(self: *Reducer, gpa: std.mem.Allocator, event: Event) Error![]const Output {
        // Steps do not nest or interleave.
        if (self.step != .none) return error.InvalidEvent;
        const step = event.step orelse return error.InvalidEvent;
        const index = event.index orelse return error.InvalidEvent;
        self.step = std.meta.stringToEnum(Step, text(step.type)) orelse
            return error.UnsupportedStep;
        if (self.step == .none) return error.UnsupportedStep;
        self.index = index.value;
        self.signature = null;
        // Its own text, one signature, and one more for a call.
        const contents = try parts(gpa, if (self.step == .thought) step.summary else step.content);
        var out: std.ArrayList(Output) = .empty;
        const capacity = contents.len + 3;
        out.ensureTotalCapacityPrecise(gpa, capacity) catch return error.ScratchTooSmall;
        switch (self.step) {
            .none => unreachable,
            // An empty thought opens the step too, so a thought with no signature goes back.
            .thought => {
                out.appendAssumeCapacity(.{ .thinking = .{ .index = self.index, .text = "" } });
                for (contents) |part| out.appendAssumeCapacity(
                    .{ .thinking = .{ .index = self.index, .text = text(part.text) } },
                );
            },
            .model_output => for (contents) |part| out.appendAssumeCapacity(
                .{ .text = .{ .index = self.index, .text = text(part.text) } },
            ),
            .function_call => {
                const id = text(step.id);
                const name = text(step.name);
                if (id.len == 0 or name.len == 0) return error.InvalidEvent;
                self.calls += 1;
                out.appendAssumeCapacity(
                    .{ .tool_start = .{ .index = self.index, .id = id, .name = name } },
                );
                // The start holds `{}` before deltas, or the whole object without any.
                const arguments = std.mem.trim(u8, step.arguments.bytes, " \t\r\n");
                if (arguments.len > 0 and !emptyObject(arguments)) out.appendAssumeCapacity(
                    .{ .tool_input = .{ .index = self.index, .partial_json = arguments } },
                );
            },
        }
        if (try self.sign(text(step.signature))) |signature| out.appendAssumeCapacity(signature);
        std.debug.assert(out.items.len <= capacity);
        return out.items;
    }

    fn delta(self: *Reducer, gpa: std.mem.Allocator, event: Event) Error![]const Output {
        if (self.step == .none) return error.InvalidEvent;
        try self.sameStep(event);
        const d = event.delta orelse return error.InvalidEvent;
        const kind = std.meta.stringToEnum(
            enum { text, thought_summary, thought_signature, arguments_delta },
            text(d.type),
        ) orelse return &.{};
        switch (kind) {
            .text => {
                if (self.step != .model_output) return error.InvalidEvent;
                return one(gpa, .{ .text = .{ .index = self.index, .text = text(d.text) } });
            },
            .thought_summary => {
                if (self.step != .thought) return error.InvalidEvent;
                if (d.content.bytes.len == 0) return &.{};
                const content = try parse(Node, gpa, d.content.bytes);
                return one(
                    gpa,
                    .{ .thinking = .{ .index = self.index, .text = text(content.text) } },
                );
            },
            .thought_signature => {
                const signature = try self.sign(text(d.signature)) orelse return &.{};
                return one(gpa, signature);
            },
            .arguments_delta => {
                if (self.step != .function_call) return error.InvalidEvent;
                if (d.arguments.bytes.len == 0) return &.{};
                const arguments = try parse(json.String, gpa, d.arguments.bytes);
                return one(gpa, .{
                    .tool_input = .{ .index = self.index, .partial_json = arguments.value },
                });
            },
        }
    }

    fn completed(self: *Reducer, gpa: std.mem.Allocator, event: Event) Error![]const Output {
        const interaction = event.interaction orelse return error.InvalidEvent;
        const raw = text(interaction.status);
        const status = std.meta.stringToEnum(enum {
            budget_exceeded,
            cancelled,
            completed,
            failed,
            incomplete,
            requires_action,
            requires_continuation,
        }, raw) orelse return error.InvalidStatus;
        const reason: messages.StopReason = switch (status) {
            .completed, .requires_action => reason: {
                // A finished reply closed its steps, and one that waits for results made calls.
                if (self.step != .none) return error.InvalidEvent;
                if (status == .requires_action and self.calls == 0) return error.InvalidStatus;
                break :reason if (self.calls > 0) .tool_calls else .stop;
            },
            .budget_exceeded, .incomplete, .requires_continuation => .length,
            .cancelled, .failed => return self.failed(gpa, raw, "the interaction did not finish"),
        };
        const usage = interaction.usage orelse Usage{};
        const cached = count(usage.total_cached_tokens);
        self.phase = .done;
        return one(gpa, .{ .finished = .{ .reason = reason, .raw = raw, .usage = .{
            .input_tokens = count(usage.total_input_tokens) -| cached,
            .output_tokens = count(usage.total_output_tokens) +|
                count(usage.total_thought_tokens),
            .cache_read_tokens = cached,
        } } });
    }

    fn failed(
        self: *Reducer,
        gpa: std.mem.Allocator,
        code: []const u8,
        message: []const u8,
    ) Error![]const Output {
        std.debug.assert(self.phase == .streaming);
        const outputs = try one(
            gpa,
            .{ .failed = .{ .kind = .provider_error, .raw = code, .message = message } },
        );
        self.phase = .done;
        return outputs;
    }

    /// The signature's output, or null when it is empty or repeats the one the step has.
    fn sign(self: *Reducer, signature: []const u8) Error!?Output {
        std.debug.assert(self.step != .none);
        if (signature.len == 0) return null;
        const digest = std.hash.Wyhash.hash(0, signature);
        if (self.signature) |known| {
            if (known != digest) return error.ConflictingSignature;
            return null;
        }
        self.signature = digest;
        return .{ .signature = .{ .index = self.index, .signature = signature } };
    }

    fn sameStep(self: *const Reducer, event: Event) Error!void {
        std.debug.assert(self.step != .none);
        const index = event.index orelse return error.InvalidEvent;
        if (index.value != self.index) return error.InvalidEvent;
    }
};

/// A step, a delta, or a content part: one type, since each type `json.parse` reads is code of
/// its own in the wasm module.
const Node = struct {
    type: ?json.String = null,
    text: ?json.String = null,
    signature: ?json.String = null,
    id: ?json.String = null,
    name: ?json.String = null,
    arguments: json.Raw = .{},
    content: json.Raw = .{},
    summary: json.Raw = .{},
};

const Usage = struct {
    total_input_tokens: ?json.Uint(u64) = null,
    total_cached_tokens: ?json.Uint(u64) = null,
    total_output_tokens: ?json.Uint(u64) = null,
    total_thought_tokens: ?json.Uint(u64) = null,
};

const Event = struct {
    event_type: ?json.String = null,
    index: ?json.Uint(u32) = null,
    step: ?Node = null,
    delta: ?Node = null,
    interaction: ?struct { status: ?json.String = null, usage: ?Usage = null } = null,
    @"error": ?struct { code: ?json.String = null, message: ?json.String = null } = null,
};

fn parse(comptime T: type, gpa: std.mem.Allocator, bytes: []const u8) Error!T {
    return json.parse(T, gpa, bytes) catch |err| switch (err) {
        error.OutOfMemory => error.ScratchTooSmall,
        else => error.InvalidEvent,
    };
}

fn parts(gpa: std.mem.Allocator, raw: json.Raw) Error![]const Node {
    if (raw.bytes.len == 0 or std.mem.eql(u8, raw.bytes, "null")) return &.{};
    return parse([]const Node, gpa, raw.bytes);
}

fn one(gpa: std.mem.Allocator, output: Output) Error![]const Output {
    const outputs = gpa.alloc(Output, 1) catch return error.ScratchTooSmall;
    outputs[0] = output;
    return outputs;
}

fn text(field: ?json.String) []const u8 {
    return if (field) |f| f.value else "";
}

fn count(field: ?json.Uint(u64)) u64 {
    return if (field) |f| f.value else 0;
}

fn emptyObject(bytes: []const u8) bool {
    if (bytes[0] != '{' or bytes[bytes.len - 1] != '}') return false;
    return std.mem.trim(u8, bytes[1 .. bytes.len - 1], " \t\r\n").len == 0;
}

/// The start of every `user_input` step, which `keptPrompt` in the harness reads back.
pub const user_head = "{\"type\":\"user_input\",\"content\":[";

/// A prompt as a `user_input` step: the files, then the text.
pub fn writeUserInput(
    out: *json.Out,
    prompt: []const u8,
    files: []const attachments.Attachment,
) json.Error!void {
    const before = out.len;
    try out.raw(user_head);
    try attachments.writeInteractions(out, files);
    try out.raw("{\"type\":\"text\",\"text\":");
    try out.string(prompt);
    try out.raw("}]}");
    std.debug.assert(out.len > before + user_head.len);
}

const testing = std.testing;

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var body_buffer: [8192]u8 = undefined;
    const body = body_buffer[0..smith.slice(&body_buffer)];
    var frame_buffer: [8192]u8 = undefined;
    var scratch: [8192]u8 = undefined;
    var framer: @import("../sse.zig").Framer = .init(&frame_buffer);
    var reducer: Reducer = .init(&scratch);
    try framer.push(body);
    var ended = false;
    while (framer.next() catch return) |event| {
        const outputs = reducer.accept(event.data) catch |err| {
            // A reply that ended or was refused refuses every later payload, and only such a
            // reply returns `StreamClosed`.
            try testing.expectEqual(ended, err == error.StreamClosed);
            ended = true;
            continue;
        };
        try testing.expect(!ended);
        for (outputs, 1..) |output, i| switch (output) {
            .finished, .failed => {
                try testing.expectEqual(outputs.len, i);
                ended = true;
            },
            else => {},
        };
    }
}

test "fuzz: any Interactions stream closes after its end or an error" {
    // Fuzzed with `zig build fuzz --fuzz=N`. Without it, the corpus runs once: a call with a
    // signed thought, and an error event, each followed by one more payload. Each entry is the
    // body's length as a little-endian u32, then the body, which is how `Smith` reads `slice`.
    const call =
        \\data: {"index":0,"step":{"type":"thought"},"event_type":"step.start"}
        \\
        \\data: {"index":0,"delta":{"signature":"c2ln","type":"thought_signature"},"event_type":"step.delta"}
        \\
        \\data: {"index":0,"event_type":"step.stop"}
        \\
        \\data: {"index":1,"step":{"id":"c1","type":"function_call","name":"f","arguments":{}},"event_type":"step.start"}
        \\
        \\data: {"index":1,"delta":{"arguments":"{\"a\":1}","type":"arguments_delta"},"event_type":"step.delta"}
        \\
        \\data: {"index":1,"event_type":"step.stop"}
        \\
        \\data: {"interaction":{"status":"requires_action","usage":{"total_input_tokens":3}},"event_type":"interaction.completed"}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const failed = "data: {\"error\":{\"code\":\"api_error\"},\"event_type\":\"error\"}\n\n" ++
        "data: {}\n\n";
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{ corpusEntry(call), corpusEntry(failed) } });
}

fn corpusEntry(comptime body: []const u8) *const [body.len + 4]u8 {
    const bytes = comptime std.mem.toBytes(
        std.mem.nativeToLittle(u32, body.len),
    ) ++ body[0..body.len].*;
    return &bytes;
}
