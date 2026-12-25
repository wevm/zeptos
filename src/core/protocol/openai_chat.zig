//! The OpenAI Chat Completions stream reducer and request writer. Pure.
//!
//! The reducer takes one SSE data payload and returns the outputs of the Anthropic Messages
//! reducer (`anthropic_messages.Output`), so one reply assembler serves both protocols. Text and
//! reasoning stream through as deltas, as there. Tool calls cannot: a chunk may carry fragments
//! of several calls, interleaved by `index`, and a name may arrive in pieces. So the reducer logs
//! each call's id, name, and argument fragments in a caller buffer and emits every call, in index
//! order, at `[DONE]`. Each payload's JSON is parsed into a fixed scratch buffer that resets per
//! payload, so a streamed token costs no heap allocation.
//!
//! Ported from fx `src/gateway/chat_completions_protocol.zig` at 1ed36ddd, the oracle for Chat
//! Completions (Apache-2.0), and compared with it on `tests/fixtures/openai-chat`:
//!
//! - `[DONE]` before a finish reason is incomplete, and after one it ends the reply (`:646-650`).
//!   Input that ends before `[DONE]` is incomplete (`consume_stream`, `:1013`).
//! - A payload nested past 64 levels is refused before parsing (`:651`, `json_depth.zig:14-37`).
//!   Text that is not JSON is `MalformedChunk`, valid JSON of the wrong shape `InvalidChunk`
//!   (`:652-659`).
//! - A non-null `error` fails the reply (`:661`) with the `failed` output, with `error.type` as
//!   `raw` and `error.message`.
//! - `id` and `model` are non-empty, at most 256 and 1,024 bytes, and the same on every chunk
//!   (`:662-663`, `:791-798`).
//! - `choices` holds at most one choice, with `index` 0 and a `delta` (`:664-675`). An empty
//!   `choices` is allowed only after the finish reason and must carry usage (`:668-672`).
//! - After the finish reason, a chunk repeats the same reason, carries usage, and its delta holds
//!   only `role` "assistant" and empty `content` (`:676-689`).
//! - `role` is "assistant", and `function_call` and `audio` are refused (`:690-692`).
//! - Reasoning comes from `reasoning`, then `reasoning_content`, before `content` (`:713-728`,
//!   `:1016-1023`). `reasoning_details` must be an array of objects (`:730-747`).
//! - A non-empty `refusal` ends the reply as refused (`:696-699`, `:890`).
//! - Tool call fragments: at most `calls.len` per chunk and by index, no repeated index in one
//!   chunk, `type` "function", a stable id unique across calls, names concatenated up to 128
//!   bytes, and arguments concatenated per index (`:800-827`). A call while `tool_choice` is
//!   `none` is refused (`:803`).
//! - Usage: counts are plain integers below 2^63, a later report never lowers one, a final count
//!   never changes, `total_tokens` agrees with the sum, and `prompt_tokens_details.cached_tokens`
//!   counts only when it is an integer no larger than `prompt_tokens` (`:829-872`, `:979-986`).
//! - Finish reasons are `stop`, `tool_calls`, `length`, and `content_filter` (`:702-706`). At
//!   `[DONE]`, `content_filter` and a refusal end the reply, and any other finish but `length`
//!   must agree with whether calls were made. Every call needs an id, a name of
//!   `[A-Za-z0-9_.-]`, and arguments within the nesting limit (`:879-904`).
//!
//! Differences from the ported code, each forced by the outputs or by holding no history:
//!
//! - `content_filter` returns `finished` with reason `content_filter` and `raw` "content_filter",
//!   and a refusal returns it with `raw` "refusal", as Anthropic's refusal stop reason does.
//!   Neither emits the calls.
//! - Text and reasoning are not kept, so no content or reasoning byte limit, replay state from
//!   reasoning fields, event count limit, or wire byte limit applies here. The caller's buffers
//!   and SSE framer bound the reply.
//! - `reasoning_details` is checked and dropped, and the refusal text is not emitted. No output
//!   carries them.
//! - `generation_id`, the model, and `reasoning_tokens` are not reported, and a count the server
//!   never sent is 0. `input_tokens` includes the cached tokens, unlike Anthropic's.
//! - A repeated key or unknown field inside a value the reducer does not read is not checked, a
//!   null known field counts as absent after the finish reason, and an `error` that is not an
//!   object with string fields is `InvalidChunk`.
const std = @import("std");
const json = @import("../json.zig");
const messages = @import("anthropic_messages.zig");

pub const Output = messages.Output;
pub const StopReason = messages.StopReason;
pub const Usage = messages.Usage;

pub const Error = error{
    MalformedChunk,
    InvalidChunk,
    ScratchTooSmall,
    JsonTooDeep,
    ConflictingIdentity,
    IdentityTooLarge,
    InvalidFinishReason,
    InconsistentFinishReason,
    IncompleteStream,
    TooManyTools,
    ArgumentsTooLarge,
    UnexpectedToolCall,
    RequiredToolMissing,
    InvalidToolCallId,
    InvalidToolName,
    StreamClosed,
};

pub const ToolChoice = enum { auto, none, required };

/// One slot per tool call a reply may hold. Fields are the reducer's.
pub const Call = struct {
    /// Where the id's bytes start in the log. Valid when `id_len` is not zero.
    id_start: u32 = 0,
    id_len: u16 = 0,
    name_len: u16 = 0,
};

/// Memory the caller sizes at open. The reducer allocates nothing else.
pub const Buffers = struct {
    /// Parse space for one payload, reset on every call. It holds the decoded payload and the
    /// outputs of one call, so it is sized to the largest event the framer accepts.
    scratch: []u8,
    /// `calls.len` is the most tool calls a reply may make, and bounds `tool_calls[].index`.
    calls: []Call,
    /// Every call's id, name, and argument fragments for the whole reply.
    log: []u8,
};

const max_identity_bytes = 256;
const max_model_bytes = 1024;
const max_name_bytes = 128;
const max_depth = 64;
const record_header = 7;

const Finish = enum { stop, tool_calls, length, content_filter };
const RecordKind = enum(u8) { id = 1, name = 2, arguments = 3 };

pub const Reducer = struct {
    buffers: Buffers,
    tool_choice: ToolChoice,
    phase: enum { receiving, finished, done, failed, closed } = .receiving,
    finish: Finish = .stop,
    refusal: bool = false,
    /// One past the highest tool call index seen.
    call_count: u32 = 0,
    log_len: u32 = 0,
    usage: UsageState = .{},
    id: Identity(max_identity_bytes) = .{},
    model: Identity(max_model_bytes) = .{},

    pub fn init(buffers: Buffers, tool_choice: ToolChoice) Reducer {
        std.debug.assert(buffers.calls.len <= std.math.maxInt(u16) + 1);
        std.debug.assert(buffers.log.len <= std.math.maxInt(u32));
        @memset(buffers.calls, .{});
        return .{ .buffers = buffers, .tool_choice = tool_choice };
    }

    /// Reduces one SSE data payload. The outputs borrow the payload, the scratch buffer, and the
    /// log, and are valid until the next call. An error closes the stream.
    pub fn accept(self: *Reducer, data: []const u8) Error![]const Output {
        switch (self.phase) {
            .done, .failed, .closed => return error.StreamClosed,
            .receiving, .finished => {},
        }
        errdefer self.phase = .closed;
        var fba: std.heap.FixedBufferAllocator = .init(self.buffers.scratch);
        const gpa = fba.allocator();
        if (std.mem.eql(u8, data, "[DONE]")) {
            if (self.phase != .finished) return error.IncompleteStream;
            const outputs = try self.complete(gpa);
            self.phase = .done;
            return outputs;
        }
        var depth: Depth = .{};
        if (depth.exceeds(data)) return error.JsonTooDeep;
        const chunk = json.parse(Chunk, gpa, data) catch |err| return switch (err) {
            error.OutOfMemory => error.ScratchTooSmall,
            error.SyntaxError, error.UnexpectedEndOfInput => error.MalformedChunk,
            else => error.InvalidChunk,
        };
        if (chunk.@"error") |failure| {
            self.phase = .failed;
            const outputs = try alloc(gpa, 1);
            outputs[0] = .{
                .failed = .{
                    .kind = .provider_error,
                    .raw = value(failure.type) orelse "",
                    .message = value(failure.message) orelse "",
                },
            };
            return outputs;
        }
        try self.id.accept(value(chunk.id));
        try self.model.accept(value(chunk.model));
        const choices = chunk.choices orelse return error.InvalidChunk;
        if (choices.len > 1) return error.InvalidChunk;
        if (choices.len == 0) {
            if (self.phase != .finished) return error.InvalidChunk;
            try self.usage.accept(
                chunk.usage orelse return error.InvalidChunk,
                try cachedTokens(gpa, data),
                true,
            );
            return &.{};
        }
        const choice = choices[0];
        if ((choice.index orelse return error.InvalidChunk).value != 0) return error.InvalidChunk;
        const delta = choice.delta orelse return error.InvalidChunk;
        if (self.phase == .finished) {
            const reason = value(choice.finish_reason) orelse return error.InconsistentFinishReason;
            if (!std.mem.eql(
                u8,
                reason,
                @tagName(self.finish),
            )) return error.InconsistentFinishReason;
            if (delta.role) |role| if (!std.mem.eql(
                u8,
                role.value,
                "assistant",
            )) return error.InconsistentFinishReason;
            if (delta.content) |content| if (content.value.len != 0) return error.InconsistentFinishReason;
            if (delta.refusal != null or delta.reasoning != null or
                delta.reasoning_content != null or
                delta.reasoning_details != null or delta.tool_calls != null or
                delta.function_call != null or
                delta.audio != null) return error.InconsistentFinishReason;
            try self.usage.accept(
                chunk.usage orelse return error.InconsistentFinishReason,
                try cachedTokens(gpa, data),
                true,
            );
            return &.{};
        }
        if (delta.role) |role| if (!std.mem.eql(
            u8,
            role.value,
            "assistant",
        )) return error.InvalidChunk;
        if (delta.function_call != null or delta.audio != null) return error.InvalidChunk;
        // At most one output each for `reasoning`, `reasoning_content`, and `content`, in that
        // order.
        var outputs = try alloc(gpa, 3);
        var count: u32 = 0;
        for ([_]?json.String{
            delta.reasoning,
            delta.reasoning_content,
        }) |field| if (value(field)) |text| if (text.len != 0) {
            outputs[count] = .{ .thinking = .{ .index = 0, .text = text } };
            count += 1;
        };
        if (value(delta.content)) |text| if (text.len != 0) {
            outputs[count] = .{ .text = .{ .index = 0, .text = text } };
            count += 1;
        };
        if (value(delta.refusal)) |text| self.refusal = self.refusal or text.len != 0;
        if (delta.tool_calls) |fragments| try self.acceptTools(fragments);
        const finish = value(choice.finish_reason);
        if (chunk.usage) |usage| try self.usage.accept(
            usage,
            try cachedTokens(gpa, data),
            finish != null,
        );
        if (finish) |reason| {
            self.finish = std.meta.stringToEnum(
                Finish,
                reason,
            ) orelse return error.InvalidFinishReason;
            self.phase = .finished;
        }
        std.debug.assert(count <= outputs.len);
        return outputs[0..count];
    }

    /// Call at end of input. A stream that ended before `[DONE]` is incomplete.
    pub fn end(self: *const Reducer) Error!void {
        switch (self.phase) {
            .done, .failed => {},
            .closed => return error.StreamClosed,
            .receiving, .finished => return error.IncompleteStream,
        }
    }

    fn acceptTools(self: *Reducer, fragments: []const ToolFragment) Error!void {
        const calls = self.buffers.calls;
        if (fragments.len > calls.len) return error.TooManyTools;
        if (fragments.len != 0 and self.tool_choice == .none) return error.UnexpectedToolCall;
        for (fragments, 0..) |fragment, n| {
            const index = (fragment.index orelse return error.InvalidChunk).value;
            if (index >= calls.len) return error.TooManyTools;
            for (fragments[0..n]) |prior| {
                if ((prior.index orelse
                    return error.InvalidChunk).value == index) return error.ConflictingIdentity;
            }
            const slot: u16 = @intCast(index);
            // A call below the highest index that never arrives has no id, which `complete`
            // refuses.
            self.call_count = @max(self.call_count, @as(u32, slot) + 1);
            if (fragment.type) |kind| if (!std.mem.eql(
                u8,
                kind.value,
                "function",
            )) return error.InvalidChunk;
            const call = &calls[slot];
            if (value(fragment.id)) |id| {
                if (id.len == 0) return error.InvalidChunk;
                if (id.len > max_identity_bytes) return error.IdentityTooLarge;
                if (call.id_len != 0) {
                    if (!std.mem.eql(u8, self.idOf(call.*), id)) return error.ConflictingIdentity;
                } else {
                    for (calls[0..self.call_count], 0..) |other, other_index| {
                        if (other_index != slot and other.id_len != 0 and std.mem.eql(
                            u8,
                            self.idOf(other),
                            id,
                        )) return error.ConflictingIdentity;
                    }
                    call.id_start = try self.record(.id, slot, id);
                    call.id_len = @intCast(id.len);
                }
            }
            const function = fragment.function orelse continue;
            if (value(function.name)) |name| if (name.len != 0) {
                if (name.len > max_name_bytes - call.name_len) return error.IdentityTooLarge;
                _ = try self.record(.name, slot, name);
                call.name_len += @intCast(name.len);
            };
            if (value(function.arguments)) |arguments| if (arguments.len != 0) {
                _ = try self.record(.arguments, slot, arguments);
            };
        }
    }

    /// Appends one fragment to the log and returns where its bytes start.
    fn record(self: *Reducer, kind: RecordKind, index: u16, bytes: []const u8) Error!u32 {
        const log = self.buffers.log;
        if (bytes.len > log.len - self.log_len or
            record_header > log.len - self.log_len - bytes.len) return error.ArgumentsTooLarge;
        const at = self.log_len;
        log[at] = @backingInt(kind);
        std.mem.writeInt(u16, log[at + 1 ..][0..2], index, .little);
        std.mem.writeInt(u32, log[at + 3 ..][0..4], @intCast(bytes.len), .little);
        @memcpy(log[at + record_header ..][0..bytes.len], bytes);
        self.log_len = @intCast(at + record_header + bytes.len);
        return at + record_header;
    }

    fn idOf(self: *const Reducer, call: Call) []const u8 {
        std.debug.assert(call.id_len != 0);
        return self.buffers.log[call.id_start..][0..call.id_len];
    }

    /// The outputs of `[DONE]`: every call in index order, then `finished`.
    fn complete(self: *Reducer, gpa: std.mem.Allocator) Error![]const Output {
        const usage = self.usage.report();
        if (self.finish == .content_filter or self.refusal) {
            const outputs = try alloc(gpa, 1);
            const raw = if (self.finish == .content_filter) "content_filter" else "refusal";
            outputs[0] = .{
                .finished = .{ .reason = .content_filter, .raw = raw, .usage = usage },
            };
            return outputs;
        }
        // A cut-off reply may stop anywhere, so only a finished one must agree with its calls.
        if (self.finish != .length) {
            if ((self.finish == .tool_calls) != (self.call_count != 0)) return error.InconsistentFinishReason;
            if (self.tool_choice == .required and
                self.call_count == 0) return error.RequiredToolMissing;
        }
        const calls = self.buffers.calls[0..self.call_count];
        // Each fragment is a record of at least `record_header` bytes in the `u32`-sized log.
        var fragments: u32 = 0;
        for (0..calls.len) |index| {
            var records = self.logOf(.arguments, @intCast(index));
            while (records.next()) |_| fragments += 1;
        }
        // Errors come in this order: per call, its id, then its name, then its arguments.
        const total = 2 * @as(u64, calls.len) + fragments + 1;
        // No scratch holds 2^32 outputs, so a larger count is a scratch too small.
        const n = std.math.cast(u32, total) orelse return error.ScratchTooSmall;
        const outputs = try alloc(gpa, n);
        var count: u32 = 0;
        for (calls, 0..) |call, index| {
            const slot: u16 = @intCast(index);
            if (call.id_len == 0) return error.InvalidToolCallId;
            const name = self.joinName(gpa, call, slot) catch return error.ScratchTooSmall;
            if (!validName(name)) return error.InvalidToolName;
            outputs[count] = .{
                .tool_start = .{ .index = slot, .id = self.idOf(call), .name = name },
            };
            count += 1;
            var depth: Depth = .{};
            var records = self.logOf(.arguments, slot);
            while (records.next()) |bytes| {
                if (depth.exceeds(bytes)) return error.JsonTooDeep;
                outputs[count] = .{ .tool_input = .{ .index = slot, .partial_json = bytes } };
                count += 1;
            }
            outputs[count] = .{ .block_stop = slot };
            count += 1;
        }
        outputs[count] = .{
            .finished = .{
                .reason = stopReason(self.finish),
                .raw = @tagName(self.finish),
                .usage = usage,
            },
        };
        count += 1;
        std.debug.assert(count == outputs.len);
        return outputs;
    }

    fn joinName(
        self: *const Reducer,
        gpa: std.mem.Allocator,
        call: Call,
        index: u16,
    ) error{OutOfMemory}![]const u8 {
        const name = try gpa.alloc(u8, call.name_len);
        var len: u32 = 0;
        var records = self.logOf(.name, index);
        while (records.next()) |bytes| {
            @memcpy(name[len..][0..bytes.len], bytes);
            // The name's fragments sum to `name_len`, a `u16`.
            len += @intCast(bytes.len);
        }
        std.debug.assert(len == name.len);
        return name;
    }

    fn logOf(self: *const Reducer, kind: RecordKind, index: u16) Records {
        return .{ .log = self.buffers.log[0..self.log_len], .kind = kind, .index = index };
    }
};

/// The log's fragments of one kind for one call, oldest first.
const Records = struct {
    log: []const u8,
    /// The next record's offset, within the log of `log_len` bytes, a `u32`.
    at: u32 = 0,
    kind: RecordKind,
    index: u16,

    fn next(self: *Records) ?[]const u8 {
        while (self.at < self.log.len) {
            const header = self.log[self.at..][0..record_header];
            const len = std.mem.readInt(u32, header[3..7], .little);
            const bytes = self.log[self.at + record_header ..][0..len];
            self.at += record_header + len;
            std.debug.assert(self.at <= self.log.len);
            if (header[0] == @backingInt(
                self.kind,
            ) and std.mem.readInt(u16, header[1..3], .little) == self.index) return bytes;
        }
        return null;
    }
};

fn stopReason(finish: Finish) StopReason {
    return switch (finish) {
        .stop => .stop,
        .tool_calls => .tool_calls,
        .length => .length,
        .content_filter => .content_filter,
    };
}

/// Whether `name` is 1 to `max_name_bytes` bytes of `[A-Za-z0-9_.-]`.
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(
        byte,
    ) and byte != '_' and byte != '-' and byte != '.') return false;
    return true;
}

fn alloc(gpa: std.mem.Allocator, n: u32) Error![]Output {
    std.debug.assert(n > 0);
    const outputs = gpa.alloc(Output, n) catch return error.ScratchTooSmall;
    std.debug.assert(outputs.len == n);
    return outputs;
}

/// Whether JSON nests past `max_depth`, resumable across fragments: brackets
/// inside strings do not count, and a stray closer never drops below zero.
const Depth = struct {
    /// At most `max_depth`.
    depth: u32 = 0,
    quoted: bool = false,
    escaped: bool = false,

    fn exceeds(self: *Depth, text: []const u8) bool {
        for (text) |byte| {
            if (self.quoted) {
                if (self.escaped) {
                    self.escaped = false;
                } else if (byte == '\\') {
                    self.escaped = true;
                } else if (byte == '"') self.quoted = false;
            } else switch (byte) {
                '"' => self.quoted = true,
                '{', '[' => {
                    if (self.depth == max_depth) return true;
                    self.depth += 1;
                },
                '}', ']' => self.depth -|= 1,
                else => {},
            }
        }
        return false;
    }
};

/// A string the server must repeat unchanged on every chunk, such as the completion id.
fn Identity(comptime max: u16) type {
    return struct {
        bytes: [max]u8 = undefined,
        len: ?u16 = null,

        fn accept(self: *@This(), text: ?[]const u8) Error!void {
            const t = text orelse return;
            if (t.len == 0) return error.InvalidChunk;
            if (t.len > max) return error.IdentityTooLarge;
            if (self.len) |len| {
                if (!std.mem.eql(u8, self.bytes[0..len], t)) return error.ConflictingIdentity;
                return;
            }
            @memcpy(self.bytes[0..t.len], t);
            self.len = @intCast(t.len);
        }
    };
}

/// The usage rules. Counts carried from progress
/// reports are lower bounds, and a count reported in a final chunk is fixed.
const UsageState = struct {
    input: ?u64 = null,
    output: ?u64 = null,
    total: ?u64 = null,
    cache_read: ?u64 = null,
    final_input: bool = false,
    final_output: bool = false,
    final_total: bool = false,

    fn accept(self: *UsageState, wire: WireUsage, cached: ?u64, final: bool) Error!void {
        const incoming_input = uint(wire.prompt_tokens);
        const incoming_output = uint(wire.completion_tokens);
        const incoming_total = uint(wire.total_tokens);
        var next = self.*;
        next.input = incoming_input orelse self.input;
        next.output = incoming_output orelse self.output;
        next.total = incoming_total orelse self.total;
        // A detail is part of its count, not more tokens, so one larger than its count is dropped.
        if (cached) |c| if (next.input) |whole| if (c <= whole) {
            next.cache_read = c;
        };
        if (final) {
            next.final_input = self.final_input or incoming_input != null;
            next.final_output = self.final_output or incoming_output != null;
            next.final_total = self.final_total or incoming_total != null;
        }
        if (next.total) |total| {
            const sum = std.math.add(
                u64,
                next.input orelse 0,
                next.output orelse 0,
            ) catch return error.InvalidChunk;
            const exact = (incoming_input != null and incoming_output != null) or
                (next.final_input and next.final_output);
            if (incoming_total != null or next.final_total) {
                if (total < sum or (exact and total != sum)) return error.InvalidChunk;
            } else if (exact and sum < total) return error.InvalidChunk;
        }
        for (
            [_]?u64{ self.input, self.output, self.total },
            [_]?u64{ next.input, next.output, next.total },
            [_]bool{ self.final_input, self.final_output, self.final_total },
        ) |previous, current, was_final| {
            const prior = previous orelse continue;
            if (current.? < prior or (was_final and
                current.? != prior)) return error.ConflictingIdentity;
        }
        self.* = next;
    }

    fn report(self: UsageState) Usage {
        return .{
            .input_tokens = self.input orelse 0,
            .output_tokens = self.output orelse 0,
            .cache_read_tokens = self.cache_read orelse 0,
        };
    }
};

/// `usage.prompt_tokens_details.cached_tokens`, or null when any part of that path is missing,
/// null, or not the expected type. A malformed detail is left out and the reply kept, so this
/// second parse reads only that path and never fails the chunk.
fn cachedTokens(gpa: std.mem.Allocator, data: []const u8) Error!?u64 {
    const Details = struct {
        usage: ?struct {
            prompt_tokens_details: ?struct { cached_tokens: ?json.Uint(u63) = null } = null,
        } = null,
    };
    const details = json.parse(Details, gpa, data) catch |err| return switch (err) {
        error.OutOfMemory => error.ScratchTooSmall,
        else => null,
    };
    const usage = details.usage orelse return null;
    const prompt = usage.prompt_tokens_details orelse return null;
    return uint(prompt.cached_tokens);
}

fn value(field: ?json.String) ?[]const u8 {
    return if (field) |f| f.value else null;
}

fn uint(field: ?json.Uint(u63)) ?u64 {
    return if (field) |f| f.value else null;
}

// Counts and indexes are `Uint(u63)`: plain digits below 2^63, the range of an `i64`, and never
// std.json's float fallback. Fields the reducer never reads
// are left out, so the parser skips them.
const WireUsage = struct {
    prompt_tokens: ?json.Uint(u63) = null,
    completion_tokens: ?json.Uint(u63) = null,
    total_tokens: ?json.Uint(u63) = null,
};

/// Any object. Its fields are skipped.
const Opaque = struct {};

const ToolFragment = struct {
    index: ?json.Uint(u63) = null,
    id: ?json.String = null,
    type: ?json.String = null,
    function: ?struct { name: ?json.String = null, arguments: ?json.String = null } = null,
};

const Chunk = struct {
    id: ?json.String = null,
    model: ?json.String = null,
    choices: ?[]const struct {
        index: ?json.Uint(u63) = null,
        delta: ?struct {
            role: ?json.String = null,
            content: ?json.String = null,
            refusal: ?json.String = null,
            reasoning: ?json.String = null,
            reasoning_content: ?json.String = null,
            reasoning_details: ?[]const Opaque = null,
            tool_calls: ?[]const ToolFragment = null,
            function_call: ?Opaque = null,
            audio: ?Opaque = null,
        } = null,
        finish_reason: ?json.String = null,
    } = null,
    usage: ?WireUsage = null,
    @"error": ?struct { type: ?json.String = null, message: ?json.String = null } = null,
};

// The request writer, in a fixed field order. History arrives as
// already-serialized message objects, so a request is a fixed prefix followed by slices of
// history, as in the Messages writer.

pub const LimitField = enum { max_tokens, max_completion_tokens };

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    /// The JSON schema of the arguments, copied as is. The caller vouches that it is valid JSON.
    parameters: []const u8,
};

pub const Request = struct {
    model: []const u8,
    /// Sent as the first message, with role `system`. Omitted when empty.
    system: []const u8 = "",
    /// Serialized message objects, oldest first, as the `write*Message` functions produce them.
    messages: []const []const u8,
    tools: []const Tool = &.{},
    /// Function tool objects the caller serialized, comma-joined, sent after `tools`.
    host_tools: []const u8 = "",
    /// Sent only with tools. Null omits the field and leaves the server's default.
    tool_choice: ?ToolChoice = null,
    /// Sent only with tools.
    parallel_tool_calls: ?bool = null,
    max_tokens: ?u32 = null,
    /// Servers differ on which field they read for the output limit.
    limit_field: LimitField = .max_tokens,
};

/// Writes a streaming Chat Completions request body that asks for usage in the last chunk.
pub fn writeRequest(out: *json.Out, request: Request) json.Error!void {
    try writeHead(out, request.model);
    if (request.system.len > 0) try writeTextMessage(out, .system, request.system);
    for (request.messages, 0..) |message, i| {
        if (i > 0 or request.system.len > 0) try out.byte(',');
        try out.raw(message);
    }
    try writeTail(out, request);
}

/// The body up to the first message: `writeRequest` without its messages and `writeTail`, for a
/// caller that writes messages it builds in place, such as a harness's system messages.
pub fn writeHead(out: *json.Out, model: []const u8) json.Error!void {
    try out.raw("{\"model\":");
    try out.string(model);
    try out.raw(",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"messages\":[");
}

/// The body after the last message: the tools, `host_tools` after them, and the limits.
/// `request.model`, `system`, and `messages` are not read.
pub fn writeTail(out: *json.Out, request: Request) json.Error!void {
    try out.byte(']');
    if (request.tools.len > 0 or request.host_tools.len > 0) {
        try out.raw(",\"tools\":[");
        for (request.tools, 0..) |tool, i| {
            if (i > 0) try out.byte(',');
            try out.raw("{\"type\":\"function\",\"function\":{\"name\":");
            try out.string(tool.name);
            try out.raw(",\"description\":");
            try out.string(tool.description);
            try out.raw(",\"parameters\":");
            try out.raw(tool.parameters);
            try out.raw("}}");
        }
        if (request.host_tools.len > 0) {
            if (request.tools.len > 0) try out.byte(',');
            try out.raw(request.host_tools);
        }
        try out.byte(']');
        if (request.tool_choice) |choice| {
            try out.raw(",\"tool_choice\":");
            try out.string(@tagName(choice));
        }
        if (request.parallel_tool_calls) |parallel| try out.raw(
            if (parallel) ",\"parallel_tool_calls\":true" else ",\"parallel_tool_calls\":false",
        );
    }
    if (request.max_tokens) |limit| {
        try out.raw(",\"");
        try out.raw(@tagName(request.limit_field));
        try out.raw("\":");
        try out.int(limit);
    }
    try out.byte('}');
}

pub const Role = enum { system, user, assistant };

/// One message with string content.
pub fn writeTextMessage(out: *json.Out, role: Role, text: []const u8) json.Error!void {
    try out.raw("{\"role\":\"");
    try out.raw(@tagName(role));
    try out.raw("\",\"content\":");
    try out.string(text);
    try out.byte('}');
}

/// A prompt. Without files its content is a string, as `writeTextMessage` writes it. With files
/// it is a list of parts: the files, then the text.
pub fn writeUserMessage(
    out: *json.Out,
    text: []const u8,
    files: []const attachments.Attachment,
) json.Error!void {
    if (files.len == 0) return writeTextMessage(out, .user, text);
    try out.raw("{\"role\":\"user\",\"content\":[");
    try attachments.writeChat(out, files);
    try out.raw("{\"type\":\"text\",\"text\":");
    try out.string(text);
    try out.raw("}]}");
}

const attachments = @import("../attachments.zig");

pub const ToolCall = struct { id: []const u8, name: []const u8, arguments: []const u8 };

/// An assistant reply with optional text and its tool calls. `content` is null without text.
/// An assistant message with neither is not valid, so the caller must not pass one.
pub fn writeAssistantMessage(
    out: *json.Out,
    text: ?[]const u8,
    calls: []const ToolCall,
) json.Error!void {
    std.debug.assert(text != null or calls.len > 0);
    try out.raw("{\"role\":\"assistant\",\"content\":");
    if (text) |t| try out.string(t) else try out.raw("null");
    if (calls.len > 0) {
        try out.raw(",\"tool_calls\":[");
        for (calls, 0..) |call, i| {
            if (i > 0) try out.byte(',');
            try out.raw("{\"id\":");
            try out.string(call.id);
            try out.raw(",\"type\":\"function\",\"function\":{\"name\":");
            try out.string(call.name);
            try out.raw(",\"arguments\":");
            try out.string(call.arguments);
            try out.raw("}}");
        }
        try out.byte(']');
    }
    try out.byte('}');
}

/// The result of one tool call, as a `tool` message.
pub fn writeToolResult(out: *json.Out, call_id: []const u8, content: []const u8) json.Error!void {
    try out.raw("{\"role\":\"tool\",\"content\":");
    try out.string(content);
    try out.raw(",\"tool_call_id\":");
    try out.string(call_id);
    try out.byte('}');
}

const testing = std.testing;

/// A reducer over buffers sized for these tests.
const Fixture = struct {
    scratch: [4096]u8 = undefined,
    calls: [4]Call = undefined,
    log: [1024]u8 = undefined,

    fn reducer(self: *Fixture, tool_choice: ToolChoice) Reducer {
        return .init(
            .{ .scratch = &self.scratch, .calls = &self.calls, .log = &self.log },
            tool_choice,
        );
    }
};

fn deltaChunk(comptime fields: []const u8) []const u8 {
    return "{\"choices\":[{\"index\":0,\"delta\":{" ++ fields ++ "}}]}";
}

fn finishChunk(comptime reason: []const u8) []const u8 {
    return "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"" ++ reason ++ "\"}]}";
}

test "parallel calls interleaved by index come out whole and in index order at [DONE]" {
    // The likely mistake
    // is appending each fragment to the last call seen, which gives call 1 the "a" of call 0.
    var f: Fixture = .{};
    var r = f.reducer(.auto);
    try testing.expectEqual(
        0,
        (try r.accept(
            deltaChunk(
                "\"tool_calls\":[{\"index\":1,\"id\":\"call-2\",\"function\":{\"name\":\"sh\",\"" ++
                    "arguments\":\"{\\\"request\\\":\"}},{\"index\":0,\"id\":\"call-1\",\"functi" ++
                    "on\":{\"name\":\"read_\",\"arguments\":\"{\\\"path\\\":\"}}]",
            ),
        )).len,
    );
    try testing.expectEqual(
        0,
        (try r.accept(
            deltaChunk(
                "\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"file\",\"arguments\":\"\\" ++
                    "\"a\\\"}\"}},{\"index\":1,\"function\":{\"name\":\"ell\",\"arguments\":\"{" ++
                    "\\\"command\\\":\\\"pwd\\\"}}\"}}]",
            ),
        )).len,
    );
    try testing.expectEqual(0, (try r.accept(finishChunk("tool_calls"))).len);
    const outputs = try r.accept("[DONE]");
    const expected = [_]Output{
        .{ .tool_start = .{ .index = 0, .id = "call-1", .name = "read_file" } },
        .{ .tool_input = .{ .index = 0, .partial_json = "{\"path\":" } },
        .{ .tool_input = .{ .index = 0, .partial_json = "\"a\"}" } },
        .{ .block_stop = 0 },
        .{ .tool_start = .{ .index = 1, .id = "call-2", .name = "shell" } },
        .{ .tool_input = .{ .index = 1, .partial_json = "{\"request\":" } },
        .{ .tool_input = .{ .index = 1, .partial_json = "{\"command\":\"pwd\"}}" } },
        .{ .block_stop = 1 },
        .{ .finished = .{ .reason = .tool_calls, .raw = "tool_calls", .usage = .{} } },
    };
    try testing.expectEqualDeep(@as([]const Output, &expected), outputs);
    try r.end();
}

test "arguments split into one-byte deltas join back in order" {
    var f: Fixture = .{};
    var r = f.reducer(.auto);
    _ = try r.accept(
        deltaChunk(
            "\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"type\":\"function\",\"function\":{\"nam" ++
                "e\":\"w\",\"arguments\":\"\"}}]",
        ),
    );
    const arguments = "{\"path\":\"a b\",\"n\":12}";
    var chunk: [128]u8 = undefined;
    for (arguments) |byte| {
        var out: json.Out = .init(&chunk);
        try out.raw(
            "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"" ++
                "arguments\":",
        );
        try out.string(&.{byte});
        try out.raw("}}]}}]}");
        try testing.expectEqual(0, (try r.accept(out.written())).len);
    }
    _ = try r.accept(finishChunk("tool_calls"));
    const outputs = try r.accept("[DONE]");
    try testing.expectEqual(arguments.len + 3, outputs.len);
    var joined: [arguments.len]u8 = undefined;
    for (outputs[1 .. 1 + arguments.len], 0..) |output, i| {
        try testing.expectEqual(1, output.tool_input.partial_json.len);
        joined[i] = output.tool_input.partial_json[0];
    }
    try testing.expectEqualStrings(arguments, &joined);
}

test "usage comes from the final chunk, and a usage chunk before the finish is refused" {
    var f: Fixture = .{};
    var r = f.reducer(.auto);
    _ = try r.accept(deltaChunk("\"content\":\"hi\""));
    const usage_only = "{\"choices\":[],\"usage\":{\"prompt_tokens\":40,\"prompt_tokens_details" ++
        "\":{\"cached_tokens\":32},\"completion_tokens\":6,\"total_tokens\":46}}";
    var early = f.reducer(.auto);
    try testing.expectError(error.InvalidChunk, early.accept(usage_only));
    _ = try r.accept(finishChunk("stop"));
    try testing.expectEqual(0, (try r.accept(usage_only)).len);
    const outputs = try r.accept("[DONE]");
    // 40 input tokens of which 32 were cached, 6 output tokens, all from the usage chunk.
    try testing.expectEqualDeep(
        Output{
            .finished = .{
                .reason = .stop,
                .raw = "stop",
                .usage = .{ .input_tokens = 40, .output_tokens = 6, .cache_read_tokens = 32 },
            },
        },
        outputs[0],
    );
}

test "a cached count that is malformed or larger than its whole is left out, and the reply stands" {
    const cases = [_]struct { []const u8, u64 }{
        .{ "{\"cached_tokens\":-1}", 0 },
        .{ "{\"cached_tokens\":1.5}", 0 },
        .{ "{\"cached_tokens\":\"3\"}", 0 },
        .{ "[]", 0 },
        .{ "{\"cached_tokens\":11}", 0 },
        .{ "{\"cached_tokens\":10}", 10 },
    };
    inline for (cases) |case| {
        var f: Fixture = .{};
        var r = f.reducer(.auto);
        _ = try r.accept(finishChunk("stop"));
        _ = try r.accept(
            "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":1,\"prompt_to" ++
                "kens_details\":" ++ case[0] ++ "}}",
        );
        const outputs = try r.accept("[DONE]");
        try testing.expectEqual(case[1], outputs[0].finished.usage.cache_read_tokens);
        try testing.expectEqual(10, outputs[0].finished.usage.input_tokens);
    }
}

test "usage that shrinks, changes after a final report, or does not add up is refused" {
    // Cases after a progress report of 10 + 1 = 11.
    const cases = [_]struct { []const u8, Error }{
        .{
            "{\"prompt_tokens\":9,\"completion_tokens\":2,\"total_tokens\":11}",
            error.ConflictingIdentity,
        },
        .{
            "{\"prompt_tokens\":10,\"completion_tokens\":0,\"total_tokens\":10}",
            error.ConflictingIdentity,
        },
        .{
            "{\"prompt_tokens\":10,\"completion_tokens\":2,\"total_tokens\":11}",
            error.InvalidChunk,
        },
        .{ "{\"prompt_tokens\":10,\"total_tokens\":9}", error.InvalidChunk },
    };
    inline for (cases) |case| {
        var f: Fixture = .{};
        var r = f.reducer(.auto);
        _ = try r.accept(
            "{\"choices\":[{\"index\":0,\"delta\":{}}],\"usage\":{\"prompt_tokens\":10,\"complet" ++
                "ion_tokens\":1,\"total_tokens\":11}}",
        );
        try testing.expectError(
            case[1],
            r.accept("{\"choices\":[{\"index\":0,\"delta\":{}}],\"usage\":" ++ case[0] ++ "}"),
        );
    }
    var f: Fixture = .{};
    var r = f.reducer(.auto);
    _ = try r.accept(finishChunk("stop"));
    _ = try r.accept(
        "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens" ++
            "\":13}}",
    );
    try testing.expectError(
        error.ConflictingIdentity,
        r.accept(
            "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":4,\"total_tok" ++
                "ens\":14}}",
        ),
    );
}

test "[DONE] ends a finished reply, is incomplete before the finish, and closes the stream" {
    var f: Fixture = .{};
    var early = f.reducer(.auto);
    _ = try early.accept(deltaChunk("\"content\":\"half\""));
    try testing.expectError(error.IncompleteStream, early.end());
    try testing.expectError(error.IncompleteStream, early.accept("[DONE]"));
    try testing.expectError(error.StreamClosed, early.accept("[DONE]"));

    var r = f.reducer(.auto);
    _ = try r.accept(deltaChunk("\"content\":\"ok\""));
    _ = try r.accept(finishChunk("stop"));
    // The finish reason alone does not end the reply: usage may still follow.
    try testing.expectError(error.IncompleteStream, r.end());
    const outputs = try r.accept("[DONE]");
    try testing.expectEqual(1, outputs.len);
    try testing.expectEqual(StopReason.stop, outputs[0].finished.reason);
    try r.end();
    try testing.expectError(error.StreamClosed, r.accept(deltaChunk("\"content\":\"more\"")));
}

test "each finish reason maps to its stop reason, and filtered or refused replies emit no calls" {
    var f: Fixture = .{};
    {
        // A reply cut off by the output limit returns its partial call.
        var r = f.reducer(.auto);
        _ = try r.accept(
            deltaChunk(
                "\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"name\":\"w\",\"argume" ++
                    "nts\":\"{\\\"a\"}}]",
            ),
        );
        _ = try r.accept(finishChunk("length"));
        const outputs = try r.accept("[DONE]");
        try testing.expectEqual(4, outputs.len);
        try testing.expectEqualStrings("{\"a", outputs[1].tool_input.partial_json);
        try testing.expectEqual(StopReason.length, outputs[3].finished.reason);
    }
    {
        var r = f.reducer(.auto);
        _ = try r.accept(
            deltaChunk(
                "\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"name\":\"w\",\"argume" ++
                    "nts\":\"{}\"}}]",
            ),
        );
        _ = try r.accept(finishChunk("content_filter"));
        const outputs = try r.accept("[DONE]");
        try testing.expectEqualDeep(
            @as(
                []const Output,
                &.{
                    .{
                        .finished = .{
                            .reason = .content_filter,
                            .raw = "content_filter",
                            .usage = .{},
                        },
                    },
                },
            ),
            outputs,
        );
    }
    {
        var r = f.reducer(.auto);
        _ = try r.accept(deltaChunk("\"content\":null,\"refusal\":\"\""));
        _ = try r.accept(deltaChunk("\"refusal\":\"No.\""));
        _ = try r.accept(finishChunk("stop"));
        const outputs = try r.accept("[DONE]");
        try testing.expectEqualDeep(
            @as(
                []const Output,
                &.{.{ .finished = .{ .reason = .content_filter, .raw = "refusal", .usage = .{} } }},
            ),
            outputs,
        );
    }
    {
        // An empty refusal is not a refusal.
        var r = f.reducer(.auto);
        _ = try r.accept(deltaChunk("\"content\":\"ok\",\"refusal\":\"\""));
        _ = try r.accept(finishChunk("stop"));
        try testing.expectEqual(StopReason.stop, (try r.accept("[DONE]"))[0].finished.reason);
    }
    var unknown = f.reducer(.auto);
    try testing.expectError(
        error.InvalidFinishReason,
        unknown.accept(finishChunk("function_call")),
    );
    var stop_with_call = f.reducer(.auto);
    _ = try stop_with_call.accept(
        deltaChunk("\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"name\":\"w\"}}]"),
    );
    _ = try stop_with_call.accept(finishChunk("stop"));
    try testing.expectError(error.InconsistentFinishReason, stop_with_call.accept("[DONE]"));
    var calls_without = f.reducer(.auto);
    _ = try calls_without.accept(finishChunk("tool_calls"));
    try testing.expectError(error.InconsistentFinishReason, calls_without.accept("[DONE]"));
}

test "a chunk after the finish may only repeat it with usage" {
    var f: Fixture = .{};
    var r = f.reducer(.auto);
    _ = try r.accept(deltaChunk("\"content\":\"ok\""));
    _ = try r.accept(finishChunk("stop"));
    try testing.expectEqual(
        0,
        (try r.accept(
            "{\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\"},\"fi" ++
                "nish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":16,\"completion_tokens\":" ++
                "6,\"total_tokens\":22}}",
        )).len,
    );
    try testing.expectEqual(16, (try r.accept("[DONE]"))[0].finished.usage.input_tokens);
    const refused = [_][]const u8{
        "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"late\"},\"finish_reason\":\"stop\"}" ++
            "],\"usage\":{\"prompt_tokens\":1}}",
        "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}],\"usage\":{\"pro" ++
            "mpt_tokens\":1}}",
        "{\"choices\":[{\"index\":0,\"delta\":{}}],\"usage\":{\"prompt_tokens\":1}}",
        "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":\"late\"},\"finish_reason\":\"stop" ++
            "\"}],\"usage\":{\"prompt_tokens\":1}}",
    };
    for (refused) |chunk| {
        var late = f.reducer(.auto);
        _ = try late.accept(finishChunk("stop"));
        try testing.expectError(error.InconsistentFinishReason, late.accept(chunk));
    }
}

test "an error object fails the reply with its type and message and closes the stream" {
    var f: Fixture = .{};
    var r = f.reducer(.auto);
    _ = try r.accept(deltaChunk("\"content\":\"Partial\""));
    const outputs = try r.accept(
        "{\"error\":{\"message\":\"The server had an " ++
            "error.\",\"type\":\"server_error\",\"param\":null,\"code\":null}}",
    );
    try testing.expectEqualDeep(
        @as(
            []const Output,
            &.{
                .{
                    .failed = .{
                        .kind = .provider_error,
                        .raw = "server_error",
                        .message = "The server had an error.",
                    },
                },
            },
        ),
        outputs,
    );
    try r.end();
    try testing.expectError(error.StreamClosed, r.accept("[DONE]"));
}

test "an index or count is plain digits below 2^63, anything else is a typed error" {
    // The likely mistake is std.json's float fallback, which reads `1e0` as 1.
    var f: Fixture = .{};
    const rejected = [_][]const u8{
        "{\"choices\":[{\"index\":1e0,\"delta\":{}}]}",
        "{\"choices\":[{\"index\":0.0,\"delta\":{}}]}",
        "{\"choices\":[{\"index\":\"0\",\"delta\":{}}]}",
        "{\"choices\":[{\"index\":1,\"delta\":{}}]}",
        "{\"choices\":[{\"delta\":{}}]}",
        "{\"choices\":[{\"index\":0}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":-1}]}}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{}}],\"usage\":{\"prompt_tokens\":9223372036854775" ++
            "808}}",
        "{\"choices\":[{\"index\":0,\"delta\":{}}],\"usage\":{\"prompt_tokens\":1.5}}",
        "{\"choices\":[{\"index\":0,\"delta\":{}},{\"index\":1,\"delta\":{}}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"role\":\"user\"}}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"content\":[104,105]}}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"function_call\":{\"name\":\"x\"}}}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_details\":[null]}}]}",
        "{\"choices\":[],\"choices\":[]}",
        "{}",
    };
    for (rejected) |chunk| {
        var r = f.reducer(.auto);
        try testing.expectError(error.InvalidChunk, r.accept(chunk));
        try testing.expectError(error.StreamClosed, r.accept(chunk));
    }
    var r = f.reducer(.auto);
    _ = try r.accept(
        "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"promp" ++
            "t_tokens\":9223372036854775807}}",
    );
    try testing.expectEqual(
        9223372036854775807,
        (try r.accept("[DONE]"))[0].finished.usage.input_tokens,
    );

    var malformed = f.reducer(.auto);
    try testing.expectError(error.MalformedChunk, malformed.accept("{\"choices\":["));
    var deep = f.reducer(.auto);
    try testing.expectError(
        error.JsonTooDeep,
        deep.accept("{\"choices\":" ++ @as([64]u8, @splat('[')) ++ @as([64]u8, @splat(']')) ++ "}"),
    );
}

test "reasoning comes before content, from reasoning then reasoning_content, and empty text emits nothing" {
    var f: Fixture = .{};
    var r = f.reducer(.auto);
    try testing.expectEqual(
        0,
        (try r.accept(
            deltaChunk("\"content\":\"\",\"reasoning\":null,\"reasoning_content\":\"\""),
        )).len,
    );
    const outputs = try r.accept(
        deltaChunk(
            "\"content\":\"answer\",\"reasoning_content\":\"second\",\"reasoning\":\"first\"",
        ),
    );
    try testing.expectEqualDeep(@as([]const Output, &.{
        .{ .thinking = .{ .index = 0, .text = "first" } },
        .{ .thinking = .{ .index = 0, .text = "second" } },
        .{ .text = .{ .index = 0, .text = "answer" } },
    }), outputs);
}

test "tool call identities are stable, unique, and well formed" {
    var f: Fixture = .{};
    const call = "\"tool_calls\":[{\"index\":0,\"id\":\"call-1\",\"type\":\"function\",\"functio" ++
        "n\":{\"name\":\"read_file\",\"arguments\":\"{}\"}}]";
    const cases = [_]struct { []const u8, Error }{
        .{
            deltaChunk("\"tool_calls\":[{\"index\":0,\"id\":\"other\"}]"),
            error.ConflictingIdentity,
        },
        .{
            deltaChunk("\"tool_calls\":[{\"index\":1,\"id\":\"call-1\"}]"),
            error.ConflictingIdentity,
        },
        .{ deltaChunk("\"tool_calls\":[{\"index\":1},{\"index\":1}]"), error.ConflictingIdentity },
        .{
            deltaChunk("\"tool_calls\":[{\"index\":1,\"type\":\"web_search\"}]"),
            error.InvalidChunk,
        },
        .{ deltaChunk("\"tool_calls\":[{\"index\":1,\"id\":\"\"}]"), error.InvalidChunk },
        .{ deltaChunk("\"tool_calls\":[{\"index\":4}]"), error.TooManyTools },
        .{
            deltaChunk(
                "\"tool_calls\":[{\"index\":0},{\"index\":1},{\"index\":2},{\"index\":3},{\"inde" ++
                    "x\":0}]",
            ),
            error.TooManyTools,
        },
        .{
            deltaChunk(
                "\"tool_calls\":[{\"index\":1,\"id\":\"" ++ @as([257]u8, @splat('i')) ++ "\"}]",
            ),
            error.IdentityTooLarge,
        },
        .{
            deltaChunk(
                "\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"" ++ @as(
                    [120]u8,
                    @splat('n'),
                ) ++ "\"}}]",
            ),
            error.IdentityTooLarge,
        },
    };
    for (cases) |case| {
        var r = f.reducer(.auto);
        _ = try r.accept(deltaChunk(call));
        try testing.expectError(case[1], r.accept(case[0]));
    }
    // Index 1 never arrives, so it has no id. A name outside `[A-Za-z0-9_.-]` is refused.
    const finished = [_]struct { []const u8, Error }{
        .{
            deltaChunk(
                "\"tool_calls\":[{\"index\":2,\"id\":\"c2\",\"function\":{\"name\":\"w\"}}]",
            ),
            error.InvalidToolCallId,
        },
        .{
            deltaChunk(
                "\"tool_calls\":[{\"index\":1,\"id\":\"c2\",\"function\":{\"name\":\"read " ++
                    "file\"}}]",
            ),
            error.InvalidToolName,
        },
        .{ deltaChunk("\"tool_calls\":[{\"index\":1,\"id\":\"c2\"}]"), error.InvalidToolName },
        .{
            deltaChunk(
                "\"tool_calls\":[{\"index\":1,\"id\":\"c2\",\"function\":{\"name\":\"w\",\"argum" ++
                    "ents\":\"" ++ @as([65]u8, @splat('[')) ++ "\"}}]",
            ),
            error.JsonTooDeep,
        },
    };
    for (finished) |case| {
        var r = f.reducer(.auto);
        _ = try r.accept(deltaChunk(call));
        _ = try r.accept(case[0]);
        _ = try r.accept(finishChunk("tool_calls"));
        try testing.expectError(case[1], r.accept("[DONE]"));
    }
}

test "the tool choice is enforced and chunk identities must not change" {
    var f: Fixture = .{};
    var none = f.reducer(.none);
    try testing.expectError(
        error.UnexpectedToolCall,
        none.accept(deltaChunk("\"tool_calls\":[{\"index\":0,\"id\":\"c\"}]")),
    );
    var required = f.reducer(.required);
    _ = try required.accept(deltaChunk("\"content\":\"no\""));
    _ = try required.accept(finishChunk("stop"));
    try testing.expectError(error.RequiredToolMissing, required.accept("[DONE]"));

    var r = f.reducer(.auto);
    _ = try r.accept(
        "{\"id\":\"chat-1\",\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"a" ++
            "\"}}]}",
    );
    _ = try r.accept(
        "{\"id\":\"chat-1\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"b\"}}]}",
    );
    try testing.expectError(
        error.ConflictingIdentity,
        r.accept("{\"model\":\"other\",\"choices\":[]}"),
    );
    var empty = f.reducer(.auto);
    try testing.expectError(error.InvalidChunk, empty.accept("{\"id\":\"\",\"choices\":[]}"));
}

test "full buffers are typed errors" {
    var scratch: [4096]u8 = undefined;
    var calls: [2]Call = undefined;
    var log: [34]u8 = undefined;
    var r: Reducer = .init(.{ .scratch = &scratch, .calls = &calls, .log = &log }, .auto);
    // Each record costs 7 bytes of header: an id of 2, a name of 1, and arguments of 10 fill 34.
    _ = try r.accept(
        deltaChunk(
            "\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"w\",\"arguments" ++
                "\":\"0123456789\"}}]",
        ),
    );
    try testing.expectEqual(34, r.log_len);
    try testing.expectError(
        error.ArgumentsTooLarge,
        r.accept(deltaChunk("\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"x\"}}]")),
    );

    var tiny: [16]u8 = undefined;
    var small: Reducer = .init(.{ .scratch = &tiny, .calls = &calls, .log = &log }, .auto);
    try testing.expectError(
        error.ScratchTooSmall,
        small.accept(deltaChunk("\"content\":\"a\\nb\"")),
    );
}

test "escaped text decodes into scratch, and streaming a token allocates nothing" {
    // The reducer takes no allocator; a long reply runs through one small scratch buffer.
    var scratch: [2048]u8 = undefined;
    var log: [0]u8 = .{};
    var r: Reducer = .init(.{ .scratch = &scratch, .calls = &.{}, .log = &log }, .auto);
    try testing.expectEqualStrings(
        "a\n\u{e9}\u{1f600}",
        (try r.accept(deltaChunk("\"content\":\"a\\n\\u00e9\\ud83d\\ude00\"")))[0].text.text,
    );
    for (0..10_000) |_| try testing.expectEqualStrings(
        "tok",
        (try r.accept(deltaChunk("\"content\":\"tok\"")))[0].text.text,
    );
}

test "a request body parses back with std.json to the values written" {
    // std.json is the independent reader. The comparison in tests/openai_chat.zig checks bytes.
    var segment_buffers: [4][256]u8 = undefined;
    var segments: [4][]const u8 = undefined;
    const call: ToolCall = .{
        .id = "call_1",
        .name = "weather",
        .arguments = "{\"city\":\"Lisbon\"}",
    };
    for (&segment_buffers, &segments, 0..) |*buffer, *segment, i| {
        var out: json.Out = .init(buffer);
        switch (i) {
            0 => try writeTextMessage(&out, .user, "weather?"),
            1 => try writeAssistantMessage(&out, null, &.{call}),
            2 => try writeToolResult(&out, "call_1", "18C \"sunny\""),
            else => try writeAssistantMessage(&out, "It is 18C.", &.{}),
        }
        segment.* = out.written();
    }
    var buffer: [1024]u8 = undefined;
    var out: json.Out = .init(&buffer);
    try writeRequest(&out, .{
        .model = "m",
        .system = "be brief",
        .messages = &segments,
        .tools = &.{
            .{
                .name = "weather",
                .description = "Weather.",
                .parameters = "{\"type\":\"object\"}",
            },
        },
        .tool_choice = .required,
        .parallel_tool_calls = false,
        .max_tokens = 64,
        .limit_field = .max_completion_tokens,
    });
    const Parsed = struct {
        model: []const u8,
        stream: bool,
        stream_options: struct { include_usage: bool },
        messages: []const struct {
            role: []const u8,
            content: ?[]const u8,
            tool_call_id: ?[]const u8 = null,
            tool_calls: ?[]const struct {
                id: []const u8,
                type: []const u8,
                function: struct { name: []const u8, arguments: []const u8 },
            } = null,
        },
        tools: []const struct {
            type: []const u8,
            function: struct {
                name: []const u8,
                description: []const u8,
                parameters: struct { type: []const u8 },
            },
        },
        tool_choice: []const u8,
        parallel_tool_calls: bool,
        max_completion_tokens: u32,
    };
    const parsed = try std.json.parseFromSlice(Parsed, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    const v = parsed.value;
    try testing.expect(v.stream and v.stream_options.include_usage);
    try testing.expectEqual(5, v.messages.len);
    try testing.expectEqualStrings("system", v.messages[0].role);
    try testing.expectEqualStrings("be brief", v.messages[0].content.?);
    try testing.expectEqual(null, v.messages[2].content);
    try testing.expectEqualStrings(
        "{\"city\":\"Lisbon\"}",
        v.messages[2].tool_calls.?[0].function.arguments,
    );
    try testing.expectEqualStrings("call_1", v.messages[3].tool_call_id.?);
    try testing.expectEqualStrings("18C \"sunny\"", v.messages[3].content.?);
    try testing.expectEqualStrings("It is 18C.", v.messages[4].content.?);
    try testing.expectEqualStrings("object", v.tools[0].function.parameters.type);
    try testing.expectEqualStrings("required", v.tool_choice);
    try testing.expect(!v.parallel_tool_calls);
    try testing.expectEqual(64, v.max_completion_tokens);
}

test "tool controls are omitted without tools, and a full buffer is a typed error" {
    var buffer: [256]u8 = undefined;
    var out: json.Out = .init(&buffer);
    try writeRequest(
        &out,
        .{ .model = "m", .messages = &.{}, .tool_choice = .auto, .parallel_tool_calls = true },
    );
    try testing.expectEqualStrings(
        "{\"model\":\"m\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"messages" ++
            "\":[]}",
        out.written(),
    );
    var tiny: [8]u8 = undefined;
    var small: json.Out = .init(&tiny);
    try testing.expectError(error.Full, writeRequest(&small, .{ .model = "m", .messages = &.{} }));
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    const tool_choice = smith.value(ToolChoice);
    var body_buffer: [8192]u8 = undefined;
    const body = body_buffer[0..smith.slice(&body_buffer)];
    var frame_buffer: [8192]u8 = undefined;
    var scratch: [8192]u8 = undefined;
    var calls: [4]Call = undefined;
    var log: [4096]u8 = undefined;
    var framer: @import("../sse.zig").Framer = .init(&frame_buffer);
    var reducer: Reducer = .init(
        .{ .scratch = &scratch, .calls = &calls, .log = &log },
        tool_choice,
    );
    try framer.push(body);
    var terminal = false;
    var refused = false;
    while (framer.next() catch return) |event| {
        const outputs = reducer.accept(event.data) catch |err| {
            // A reply that ended, failed, or was refused refuses every later payload, and only
            // such a reply returns `StreamClosed`.
            try testing.expectEqual(terminal or refused, err == error.StreamClosed);
            refused = refused or !terminal;
            continue;
        };
        try testing.expect(!terminal and !refused);
        for (outputs) |output| switch (output) {
            .finished, .failed => terminal = true,
            else => {},
        };
    }
    // The end of input is complete after a finish or failure, closed after a refusal, and
    // incomplete otherwise.
    if (terminal) {
        try reducer.end();
    } else if (refused) {
        try testing.expectError(error.StreamClosed, reducer.end());
    } else {
        try testing.expectError(error.IncompleteStream, reducer.end());
    }
}

test "fuzz: any Chat Completions stream closes after a finish, a failure, or an error" {
    // Fuzzed with `zig build fuzz --fuzz=N`. Without it, the corpus runs once: the bodies of
    // tests/fixtures/ollama/ping.json and tools.json, each followed by one more payload, and an
    // error chunk. Each entry is the tool choice as a little-endian u64, the body's length as a
    // u32, then the body, which is how `Smith` reads `value` and `slice`.
    const ping =
        \\data: {"id":"chatcmpl-611","object":"chat.completion.chunk","created":1795031531,"model":"qwen2.5:0.5b","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"role":"assistant","content":"P"},"finish_reason":null}]}
        \\
        \\data: {"id":"chatcmpl-611","object":"chat.completion.chunk","created":1795031531,"model":"qwen2.5:0.5b","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"ONG"},"finish_reason":null}]}
        \\
        \\data: {"id":"chatcmpl-611","object":"chat.completion.chunk","created":1795031531,"model":"qwen2.5:0.5b","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"!"},"finish_reason":null}]}
        \\
        \\data: {"id":"chatcmpl-611","object":"chat.completion.chunk","created":1795031531,"model":"qwen2.5:0.5b","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}
        \\
        \\data: {"id":"chatcmpl-611","object":"chat.completion.chunk","created":1795031531,"model":"qwen2.5:0.5b","system_fingerprint":"fp_ollama","choices":[],"usage":{"prompt_tokens":2452,"prompt_tokens_details":{"cached_tokens":0},"completion_tokens":4,"total_tokens":2456},"timings":{"prompt_n":2452,"prompt_ms":15646,"prompt_per_token_ms":6.3809135399673735,"prompt_per_second":156.7173718522306,"predicted_n":4,"predicted_ms":140,"predicted_per_token_ms":35,"predicted_per_second":28.571428571428573}}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const tools =
        \\data: {"id":"chatcmpl-261","object":"chat.completion.chunk","created":1795031539,"model":"qwen2.5:0.5b","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"role":"assistant","content":"","tool_calls":[{"id":"call_0evhwjra","index":0,"type":"function","function":{"name":"read_file","arguments":"{\"mode\":\"lines\",\"path\":\"notes.txt\"}"}}]},"finish_reason":null}]}
        \\
        \\data: {"id":"chatcmpl-261","object":"chat.completion.chunk","created":1795031539,"model":"qwen2.5:0.5b","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}
        \\
        \\data: {"id":"chatcmpl-261","object":"chat.completion.chunk","created":1795031539,"model":"qwen2.5:0.5b","system_fingerprint":"fp_ollama","choices":[],"usage":{"prompt_tokens":2462,"prompt_tokens_details":{"cached_tokens":2440},"completion_tokens":27,"total_tokens":2489},"timings":{"prompt_n":2462,"prompt_ms":450,"prompt_per_token_ms":0.1827782290820471,"prompt_per_second":5471.111111111111,"predicted_n":27,"predicted_ms":1248,"predicted_per_token_ms":46.22222222222222,"predicted_per_second":21.634615384615383}}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const after = "data: {\"choices\":[]}\n\n";
    const failed = "data: {\"error\":{\"type\":\"server_error\",\"message\":\"x\"}}\n\n" ++ after;
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        corpusEntry(.auto, ping ++ after),
        corpusEntry(.auto, tools ++ after),
        corpusEntry(.none, tools),
        corpusEntry(.required, failed),
    } });
}

fn corpusEntry(
    comptime tool_choice: ToolChoice,
    comptime body: []const u8,
) *const [body.len + 12]u8 {
    const le = std.mem.nativeToLittle;
    const bytes = comptime std.mem.toBytes(
        le(u64, @backingInt(tool_choice)),
    ) ++ std.mem.toBytes(le(u32, body.len)) ++ body[0..body.len].*;
    return &bytes;
}
