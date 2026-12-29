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
//! Its origin and license are in `THIRD_PARTY_NOTICES.md`. It is compared with the reference
//! outputs in `tests/oracle/openai-chat` on `tests/fixtures/openai-chat`:
//!
//! - `[DONE]` before a finish reason is incomplete, and after one it ends the reply.
//! - A payload nested past 64 levels is refused before parsing. Text that is not JSON is
//!   `MalformedChunk`, valid JSON of the wrong shape `InvalidChunk`.
//! - A non-null `error` fails the reply with the `failed` output, with `error.type` as
//!   `raw` and `error.message`.
//! - `choices` holds at most one choice, with `index` 0.
//! - `role` is "assistant", and `function_call` and `audio` are refused.
//! - Reasoning comes from `reasoning`, then `reasoning_content`, before `content`.
//!   `reasoning_details` must be an array of objects.
//! - A non-empty `refusal` ends the reply as refused.
//! - Tool call fragments: at most `calls.len` per chunk and by index, no repeated index in one
//!   chunk, `type` "function", a stable id unique across calls, names concatenated up to 128
//!   bytes, and arguments concatenated per index. A call while `tool_choice` is `none` is
//!   refused.
//! - At `[DONE]`, `content_filter` and a refusal end the reply. Every call needs an id, a name of
//!   `[A-Za-z0-9_.-]`, and arguments within the nesting limit.
//!
//! Differences from the reference. Servers other than OpenAI's send what it refuses, as the
//! replies in `tests/fixtures/providers` show, and `zig build recordings` reads all of them:
//!
//! - `id` and `model` are not compared between chunks.
//! - An empty `choices` is allowed before the finish. A choice without `index` is choice 0, and
//!   one without `delta` adds nothing.
//! - After the finish reason, a chunk may add usage and repeat the reason, and nothing else.
//! - `stop` with tool calls finishes as `tool_calls`. `tool_calls` without one is refused.
//! - A call fragment without `index` belongs to the call of its id, a new id opens a call, and
//!   one without either continues the last call. An empty id or type counts as absent.
//! - `content` may be a list of parts, whose `thinking` parts are reasoning.
//! - Usage never fails the reply. The largest count stands. `total_tokens` is read only to tell
//!   whether `completion_tokens` leaves out the reasoning, as xAI's does and OpenAI's does not.
//! - Equal `reasoning` and `reasoning_content` in one chunk are one text.
//! - Reasoning, `reasoning_details`, `extra_content`, and `thought_signature` are kept as the
//!   reply's echo (`writeEcho`), which goes back only to the provider and model that wrote it.
//! - `content_filter` returns `finished` with reason `content_filter` and `raw` "content_filter",
//!   and a refusal returns it with `raw` "refusal", as Anthropic's refusal stop reason does.
//!   Neither emits the calls.
//! - No content or reasoning byte limit, event count limit, or wire byte limit applies here. The
//!   caller's buffers and SSE framer bound the reply.
//! - `generation_id`, the model, and `reasoning_tokens` are not reported, and a count the server
//!   never sent is 0. `input_tokens` includes the cached tokens, unlike Anthropic's.
//! - A repeated key or unknown field inside a value the reducer does not read is not checked, and
//!   an `error` that is not an object with string fields is `InvalidChunk`.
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
    /// Every call's id, name, and argument fragments for the whole reply, and its echo.
    log: []u8,
};

const max_identity_bytes = 256;
const max_name_bytes = 128;
const max_depth = 64;
const record_header = 7;
/// The record index of a value that belongs to the message, not to one of its calls.
const message_slot = std.math.maxInt(u16);

const Finish = enum { stop, tool_calls, length, content_filter };
const RecordKind = enum(u8) {
    id = 1,
    name = 2,
    arguments = 3,
    /// JSON of `extra_content` and of `thought_signature`, for one call or for the message.
    extra_content = 4,
    thought_signature = 5,
    /// The merged `reasoning_details` objects as JSON text, in pieces.
    details = 6,
    /// A `type` or `id` of the open reasoning detail, kept to compare the next fragment with.
    detail_key = 7,
};

/// The field a reply's reasoning text came in, which is the field it goes back in.
pub const ReasoningField = enum(u8) {
    none = '0',
    reasoning = '1',
    reasoning_content = '2',
    /// `thinking` parts of a `content` array.
    content = '3',
};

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
    /// The field of the first reasoning text.
    reasoning: ReasoningField = .none,
    detail: Detail = .{},

    pub fn init(buffers: Buffers, tool_choice: ToolChoice) Reducer {
        std.debug.assert(buffers.calls.len <= message_slot);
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
        const choices = chunk.choices orelse return error.InvalidChunk;
        if (choices.len > 1) return error.InvalidChunk;
        self.usage.accept(gpa, chunk.usage);
        if (choices.len == 0) return &.{};
        const choice = choices[0];
        if (uint(choice.index) orelse 0 != 0) return error.InvalidChunk;
        const delta: Delta = choice.delta orelse .{};
        const finish: ?Finish = if (filled(choice.finish_reason)) |reason|
            finishOf(reason) orelse return error.InvalidFinishReason
        else
            null;
        if (self.phase == .finished) {
            if (finish) |f| if (f != self.finish) return error.InconsistentFinishReason;
            if (!delta.empty()) return error.InconsistentFinishReason;
            return &.{};
        }
        if (filled(delta.role)) |role| if (!std.mem.eql(
            u8,
            role,
            "assistant",
        )) return error.InvalidChunk;
        if (delta.function_call != null or delta.audio != null) return error.InvalidChunk;
        const outputs = try self.acceptText(gpa, delta);
        if (filled(delta.refusal) != null) self.refusal = true;
        if (delta.reasoning_details) |details| for (details) |detail| try self.acceptDetail(detail);
        try self.acceptExtras(message_slot, delta.extra_content, delta.thought_signature);
        if (delta.tool_calls) |fragments| try self.acceptTools(fragments);
        if (finish) |f| {
            self.finish = f;
            self.phase = .finished;
        }
        return outputs;
    }

    /// The outputs of one delta: its reasoning, then the text or the parts of its `content`.
    fn acceptText(self: *Reducer, gpa: std.mem.Allocator, delta: Delta) Error![]const Output {
        var outputs: std.ArrayList(Output) = .empty;
        const reasoning = filled(delta.reasoning);
        if (reasoning) |t| try self.addThinking(gpa, &outputs, .reasoning, t);
        // Some servers send the same text in both fields.
        if (filled(delta.reasoning_content)) |t| if (reasoning == null or
            !std.mem.eql(u8, reasoning.?, t))
        {
            try self.addThinking(gpa, &outputs, .reasoning_content, t);
        };
        const content = delta.content orelse return outputs.items;
        switch (content) {
            .string => |t| try addText(gpa, &outputs, t),
            .other => |parts| for (parts) |part| {
                if (!present(part.thinking)) {
                    try addText(gpa, &outputs, value(part.text) orelse "");
                    continue;
                }
                const thinking = json.parse(Content, gpa, part.thinking.bytes) catch |err|
                    return if (err == error.OutOfMemory) error.ScratchTooSmall else error.InvalidChunk;
                switch (thinking) {
                    .string => |t| try self.addThinking(gpa, &outputs, .content, t),
                    .other => |pieces| for (pieces) |piece| {
                        const t = filled(piece.text) orelse continue;
                        try self.addThinking(gpa, &outputs, .content, t);
                    },
                }
            },
        }
        return outputs.items;
    }

    fn addThinking(
        self: *Reducer,
        gpa: std.mem.Allocator,
        outputs: *std.ArrayList(Output),
        field: ReasoningField,
        text: []const u8,
    ) Error!void {
        std.debug.assert(field != .none);
        if (self.reasoning == .none) self.reasoning = field;
        outputs.append(gpa, .{ .thinking = .{ .index = 0, .text = text } }) catch
            return error.ScratchTooSmall;
    }

    /// Keeps the `extra_content` and `thought_signature` of a call or of the message as their
    /// JSON. The last one sent stands.
    fn acceptExtras(self: *Reducer, slot: u16, extra: json.Raw, signature: json.Raw) Error!void {
        if (present(extra)) _ = try self.record(.extra_content, slot, extra.bytes);
        if (present(signature)) _ = try self.record(.thought_signature, slot, signature.bytes);
    }

    /// Adds one fragment of `reasoning_details` to the array the reply goes back with. A
    /// fragment continues the open detail when `continues` says so, and else opens the next.
    fn acceptDetail(self: *Reducer, wire: Part) Error!void {
        if (!self.continues(wire)) {
            if (self.detail.opened) {
                try self.closeDetailText();
                try self.detailRaw("},");
            }
            const kind = filled(wire.type) orelse "";
            self.detail = .{ .opened = true, .index = uint(wire.index) };
            self.detail.kind = try self.detailKey(kind);
            try self.detailRaw("{\"type\":\"");
            try self.detailEscaped(kind);
            try self.detailRaw("\"");
            if (uint(wire.index)) |index| {
                var digits: [20]u8 = undefined;
                var out: json.Out = .init(&digits);
                out.int(index) catch unreachable;
                try self.detailRaw(",\"index\":");
                try self.detailRaw(out.written());
            }
        }
        const detail = &self.detail;
        std.debug.assert(detail.opened);
        if (filled(wire.id)) |id| if (detail.id.len == 0) {
            detail.id = try self.detailKey(id);
            // The text stays open for its next piece, so a member that arrives during it waits.
            if (detail.streaming != null) detail.late_id = true else try self.detailMember("id", id);
        };
        if (filled(wire.format)) |format| if (!detail.has.contains(.format)) {
            detail.has.insert(.format);
            if (detail.streaming != null)
                detail.late_format = try self.detailKey(format)
            else
                try self.detailMember("format", format);
        };
        try self.detailText(.text, wire.text);
        try self.detailText(.summary, wire.summary);
        if (filled(wire.data)) |data| {
            detail.has.insert(.data);
            try self.detailMember("data", data);
        }
        if (filled(wire.signature)) |signature| {
            detail.has.insert(.signature);
            try self.detailMember("signature", signature);
        }
    }

    /// Whether `wire` adds to the open detail: the same `type` and `index`, no other `id`, and
    /// no field the open detail has closed.
    fn continues(self: *const Reducer, wire: Part) bool {
        const detail = &self.detail;
        if (!detail.opened or detail.index != uint(wire.index)) return false;
        if (!std.mem.eql(u8, detail.kind.of(self.buffers.log), filled(wire.type) orelse "")) return false;
        if (filled(wire.id)) |id| if (detail.id.len > 0 and
            !std.mem.eql(u8, detail.id.of(self.buffers.log), id)) return false;
        for ([_]DetailField{ .text, .summary, .data, .signature }, [_]?json.String{
            wire.text, wire.summary, wire.data, wire.signature,
        }) |field, sent| {
            if (filled(sent) == null) continue;
            // A fragment's text goes first and closes an open summary.
            const open = detail.streaming == field and
                (field != .summary or filled(wire.text) == null);
            if (open) continue;
            if (detail.has.contains(field)) return false;
        }
        return true;
    }

    /// Appends to the detail's `text` or `summary`, which stream in pieces.
    fn detailText(self: *Reducer, field: DetailField, sent: ?json.String) Error!void {
        std.debug.assert(field == .text or field == .summary);
        const piece = filled(sent) orelse return;
        if (self.detail.streaming != field) {
            try self.closeDetailText();
            std.debug.assert(!self.detail.has.contains(field));
            try self.detailRaw(if (field == .text) ",\"text\":\"" else ",\"summary\":\"");
            self.detail.streaming = field;
            self.detail.has.insert(field);
        }
        try self.detailEscaped(piece);
    }

    fn closeDetailText(self: *Reducer) Error!void {
        if (self.detail.streaming == null) return;
        try self.detailRaw("\"");
        const late = self.detail;
        self.detail.streaming = null;
        self.detail.late_id = false;
        self.detail.late_format = .{};
        // The keys live in the log, which these only append to.
        if (late.late_id) try self.detailMember("id", late.id.of(self.buffers.log));
        if (late.late_format.len > 0)
            try self.detailMember("format", late.late_format.of(self.buffers.log));
        std.debug.assert(self.detail.streaming == null);
    }

    fn detailMember(self: *Reducer, comptime name: []const u8, bytes: []const u8) Error!void {
        try self.closeDetailText();
        try self.detailRaw(",\"" ++ name ++ "\":\"");
        try self.detailEscaped(bytes);
        try self.detailRaw("\"");
    }

    fn detailRaw(self: *Reducer, bytes: []const u8) Error!void {
        _ = try self.record(.details, message_slot, bytes);
    }

    fn detailKey(self: *Reducer, bytes: []const u8) Error!Span {
        const start = try self.record(.detail_key, message_slot, bytes);
        return .{ .start = start, .len = self.log_len - start };
    }

    /// Records `bytes` as the inside of a JSON string.
    fn detailEscaped(self: *Reducer, bytes: []const u8) Error!void {
        const start = try self.record(.details, message_slot, "");
        var out: json.Out = .init(self.buffers.log[start..]);
        out.escaped(bytes) catch return error.ArgumentsTooLarge;
        std.mem.writeInt(u32, self.buffers.log[start - 4 ..][0..4], out.len, .little);
        self.log_len = start + out.len;
        std.debug.assert(self.log_len <= self.buffers.log.len);
    }

    /// Whether the reply came with anything its provider wants back beside text and calls.
    pub fn hasEcho(self: *const Reducer) bool {
        std.debug.assert(self.phase == .done);
        if (self.reasoning != .none or self.detail.opened) return true;
        var records: Records = .{ .log = self.buffers.log[0..self.log_len] };
        while (records.nextRecord()) |r| {
            if (r.kind == .extra_content or r.kind == .thought_signature) return true;
        }
        return false;
    }

    /// Writes the reply's echo in the form `Echo` reads: `echo_mark`, the tag of the writer,
    /// the reasoning field, and the members of the message and of each call, each group ended
    /// by `echo_end`. The reasoning text itself stays with the reply. `reasoning_details`
    /// hold that text too, so a reply with details names no field for it.
    pub fn writeEcho(self: *const Reducer, out: *json.Out, tag: Tag) json.Error!void {
        std.debug.assert(self.hasEcho());
        const before = out.len;
        const field: ReasoningField = if (self.detail.opened and self.reasoning != .content)
            .none
        else
            self.reasoning;
        try out.byte(echo_mark);
        try out.raw(&tag);
        try out.byte(@backingInt(field));
        if (self.detail.opened) {
            try out.raw(",\"reasoning_details\":[");
            var records = self.logOf(.details, message_slot);
            while (records.next()) |bytes| try out.raw(bytes);
            if (self.detail.streaming != null) try out.byte('"');
            if (self.detail.late_id) try member(out, "id", self.detail.id.of(self.buffers.log));
            if (self.detail.late_format.len > 0)
                try member(out, "format", self.detail.late_format.of(self.buffers.log));
            try out.raw("}]");
        }
        try self.writeExtras(out, message_slot);
        for (0..self.call_count) |slot| try self.writeExtras(out, @intCast(slot));
        std.debug.assert(out.len - before > 1 + tag.len);
    }

    fn member(out: *json.Out, comptime name: []const u8, bytes: []const u8) json.Error!void {
        try out.raw(",\"" ++ name ++ "\":\"");
        try out.escaped(bytes);
        try out.byte('"');
    }

    fn writeExtras(self: *const Reducer, out: *json.Out, slot: u16) json.Error!void {
        std.debug.assert(slot == message_slot or slot < self.call_count);
        inline for (.{ RecordKind.extra_content, RecordKind.thought_signature }) |kind| {
            var last: ?[]const u8 = null;
            var records = self.logOf(kind, slot);
            while (records.next()) |bytes| last = bytes;
            if (last) |bytes| {
                try out.raw(",\"" ++ @tagName(kind) ++ "\":");
                try out.raw(bytes);
            }
        }
        try out.byte(echo_end);
    }

    /// Call at end of input. A stream that ended before `[DONE]` is incomplete. A host whose
    /// server closes the stream after the finish reason passes `[DONE]` itself.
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
            const index = uint(fragment.index) orelse self.slotOf(filled(fragment.id));
            if (index >= calls.len) return error.TooManyTools;
            for (fragments[0..n]) |prior| {
                if (uint(prior.index) == index) return error.ConflictingIdentity;
            }
            const slot: u16 = @intCast(index);
            // A call below the highest index that never arrives has no id, which `complete`
            // refuses.
            self.call_count = @max(self.call_count, @as(u32, slot) + 1);
            if (filled(fragment.type)) |kind| if (!std.mem.eql(
                u8,
                kind,
                "function",
            )) return error.InvalidChunk;
            const call = &calls[slot];
            if (filled(fragment.id)) |id| {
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
            try self.acceptExtras(slot, fragment.extra_content, fragment.thought_signature);
            const function = fragment.function orelse continue;
            if (filled(function.name)) |name| {
                if (name.len > max_name_bytes - call.name_len) return error.IdentityTooLarge;
                _ = try self.record(.name, slot, name);
                call.name_len += @intCast(name.len);
            }
            if (filled(function.arguments)) |arguments| {
                _ = try self.record(.arguments, slot, arguments);
            }
        }
    }

    /// The call a fragment without an `index` belongs to: the one with its id, a new one for a
    /// new id, and the last one without an id.
    fn slotOf(self: *const Reducer, id: ?[]const u8) u32 {
        const known = id orelse return self.call_count -| 1;
        std.debug.assert(known.len > 0);
        for (self.buffers.calls[0..self.call_count], 0..) |call, slot| {
            if (call.id_len != 0 and std.mem.eql(u8, self.idOf(call), known)) return @intCast(slot);
        }
        return self.call_count;
    }

    /// Appends one fragment to the log and returns where its bytes start.
    fn record(self: *Reducer, kind: RecordKind, index: u16, bytes: []const u8) Error!u32 {
        const log = self.buffers.log;
        std.debug.assert(self.log_len <= log.len);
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
        // Many servers finish a reply that made calls with `stop`. The calls are whole either way,
        // so they run. A reply that names calls and holds none is broken.
        if (self.finish == .stop and self.call_count != 0) self.finish = .tool_calls;
        // A cut-off reply may stop anywhere, so only a finished one must agree with its calls.
        if (self.finish != .length) {
            if (self.finish == .tool_calls and
                self.call_count == 0) return error.InconsistentFinishReason;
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

/// The log's records, oldest first.
const Records = struct {
    log: []const u8,
    /// The next record's offset, within the log of `log_len` bytes, a `u32`.
    at: u32 = 0,
    /// What `next` returns: the fragments of one kind for one call.
    kind: RecordKind = .id,
    index: u16 = 0,

    const Record = struct { kind: RecordKind, index: u16, bytes: []const u8 };

    fn nextRecord(self: *Records) ?Record {
        std.debug.assert(self.at <= self.log.len);
        if (self.at == self.log.len) return null;
        const header = self.log[self.at..][0..record_header];
        const len = std.mem.readInt(u32, header[3..7], .little);
        const bytes = self.log[self.at + record_header ..][0..len];
        self.at += record_header + len;
        std.debug.assert(self.at <= self.log.len);
        return .{
            .kind = @fromBackingInt(header[0]),
            .index = std.mem.readInt(u16, header[1..3], .little),
            .bytes = bytes,
        };
    }

    fn next(self: *Records) ?[]const u8 {
        while (self.nextRecord()) |r| {
            if (r.kind == self.kind and r.index == self.index) return r.bytes;
        }
        return null;
    }
};

const Span = struct {
    start: u32 = 0,
    len: u32 = 0,

    fn of(self: Span, log: []const u8) []const u8 {
        return log[self.start..][0..self.len];
    }
};

const DetailField = enum { format, text, summary, data, signature };

/// The `reasoning_details` object being merged.
const Detail = struct {
    /// Whether the reply sent any detail. The last one stays open until `writeEcho`.
    opened: bool = false,
    kind: Span = .{},
    id: Span = .{},
    index: ?u64 = null,
    has: std.EnumSet(DetailField) = .empty,
    /// The field whose string is open.
    streaming: ?DetailField = null,
    /// Members that arrived while the string was open, which follow it.
    late_id: bool = false,
    late_format: Span = .{},
};

/// Names the provider and model that wrote a reply. What a reply echoes, such as a signature,
/// goes back only to the pair whose tag it carries.
pub const Tag = [16]u8;

pub fn tagOf(provider: []const u8, model: []const u8) Tag {
    var hash: std.hash.Fnv1a_64 = .init();
    // The length keeps `a` with `bc` apart from `ab` with `c`.
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(provider.len), .little);
    hash.update(&len);
    hash.update(provider);
    hash.update(model);
    const tag = std.fmt.hex(hash.final());
    comptime std.debug.assert(tag.len == @sizeOf(Tag));
    return tag;
}

/// Starts an echo, and a history segment that holds one. No JSON holds these control bytes.
pub const echo_mark = 0x01;
/// Ends each group of an echo's members.
const echo_end = 0x02;
/// Bounds the bytes of a segment that only the tagged provider and model read.
pub const only_begin = 0x03;
pub const only_end = 0x04;

/// A reply's echo, as `Reducer.writeEcho` wrote it.
pub const Echo = struct {
    tag: Tag,
    field: ReasoningField,
    /// Members of the message, each with its leading comma.
    message: []const u8,
    /// The groups of the calls, in call order.
    rest: []const u8,

    /// Splits the echo off the end of a reply's content, or returns null without one.
    pub fn read(content: []const u8) ?Echo {
        const mark = std.mem.lastIndexOfScalar(u8, content, echo_mark) orelse return null;
        var echo: Echo = .{ .tag = undefined, .field = undefined, .message = "", .rest = "" };
        const bytes = content[mark + 1 ..];
        if (bytes.len < echo.tag.len + 2) return null;
        echo.tag = bytes[0..echo.tag.len].*;
        echo.field = std.enums.fromInt(ReasoningField, bytes[echo.tag.len]) orelse return null;
        echo.rest = bytes[echo.tag.len + 1 ..];
        echo.message = echo.next();
        return echo;
    }

    /// The members of the next call, empty past the last one.
    pub fn next(self: *Echo) []const u8 {
        const end = std.mem.indexOfScalar(u8, self.rest, echo_end) orelse return "";
        defer self.rest = self.rest[end + 1 ..];
        std.debug.assert(end < self.rest.len);
        return self.rest[0..end];
    }

    /// Writes `bytes` for the tagged provider and model alone.
    pub fn only(
        self: *const Echo,
        gpa: std.mem.Allocator,
        out: *std.ArrayList(u8),
        bytes: []const u8,
    ) error{OutOfMemory}!void {
        std.debug.assert(bytes.len > 0);
        std.debug.assert(std.mem.indexOfScalar(u8, bytes, only_end) == null);
        try out.append(gpa, only_begin);
        try out.appendSlice(gpa, &self.tag);
        try out.appendSlice(gpa, bytes);
        try out.append(gpa, only_end);
    }
};

/// Writes one history segment as JSON. The parts an echo added go out when `tag` is the tag of
/// the provider and model that wrote them, and with a null `tag` never.
pub fn writeSegment(out: *json.Out, segment: []const u8, tag: ?*const Tag) json.Error!void {
    if (segment.len == 0 or segment[0] != echo_mark) return out.raw(segment);
    var rest = segment[1..];
    while (std.mem.indexOfScalar(u8, rest, only_begin)) |begin| {
        try out.raw(rest[0..begin]);
        const run = rest[begin + 1 ..];
        const end = std.mem.indexOfScalar(u8, run, only_end) orelse run.len;
        std.debug.assert(end >= @sizeOf(Tag));
        if (tag) |t| if (std.mem.eql(u8, run[0..t.len], t)) try out.raw(run[t.len..end]);
        rest = run[@min(end + 1, run.len)..];
    }
    try out.raw(rest);
}

/// The messages of one history segment as a JSON array in `arena`, without what an echo added,
/// for a reader that is no provider, such as a transcript.
pub fn segmentList(arena: std.mem.Allocator, segment: []const u8) error{OutOfMemory}![]const u8 {
    const buffer = try arena.alloc(u8, segment.len + 2);
    var out: json.Out = .init(buffer);
    out.byte('[') catch unreachable;
    writeSegment(&out, segment, null) catch unreachable;
    out.byte(']') catch unreachable;
    std.debug.assert(out.len <= buffer.len);
    return out.written();
}

/// The finish reasons of the protocol, and the ones Mistral and Z.ai document beside them.
fn finishOf(reason: []const u8) ?Finish {
    std.debug.assert(reason.len > 0);
    if (std.meta.stringToEnum(Finish, reason)) |finish| return finish;
    if (std.mem.eql(u8, reason, "model_length")) return .length;
    if (std.mem.eql(u8, reason, "sensitive")) return .content_filter;
    return null;
}

fn stopReason(finish: Finish) StopReason {
    return switch (finish) {
        .stop => .stop,
        .tool_calls => .tool_calls,
        .length => .length,
        .content_filter => .content_filter,
    };
}

fn addText(
    gpa: std.mem.Allocator,
    outputs: *std.ArrayList(Output),
    text: []const u8,
) Error!void {
    if (text.len == 0) return;
    outputs.append(gpa, .{ .text = .{ .index = 0, .text = text } }) catch
        return error.ScratchTooSmall;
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

/// The largest counts the reply reported. Servers send usage once at the end, or as it grows,
/// and some repeat it with fewer fields, so the largest stands. Usage is a report beside the
/// reply: a count that is missing or malformed is left out and never fails the reply.
const UsageState = struct {
    input: u64 = 0,
    output: u64 = 0,
    cache_read: u64 = 0,

    fn accept(self: *UsageState, gpa: std.mem.Allocator, raw: json.Raw) void {
        if (!present(raw)) return;
        const wire = json.parse(WireUsage, gpa, raw.bytes) catch return;
        self.input = @max(self.input, countOf(wire.prompt_tokens) orelse 0);
        self.output = @max(self.output, outputOf(gpa, wire));
        const details: WireUsage = if (present(wire.prompt_tokens_details))
            json.parse(WireUsage, gpa, wire.prompt_tokens_details.bytes) catch .{}
        else
            .{};
        // DeepSeek and Moonshot report cached tokens beside the count, not under it.
        const cached = countOf(details.cached_tokens) orelse
            countOf(wire.prompt_cache_hit_tokens) orelse countOf(wire.cached_tokens) orelse 0;
        // Cached tokens are part of the input, so a larger count is left out.
        if (cached <= self.input) self.cache_read = @max(self.cache_read, cached);
        std.debug.assert(self.cache_read <= self.input);
    }

    fn report(self: UsageState) Usage {
        std.debug.assert(self.cache_read <= self.input);
        return .{
            .input_tokens = self.input,
            .output_tokens = self.output,
            .cache_read_tokens = self.cache_read,
        };
    }
};

/// The output tokens of `wire`, reasoning included. OpenAI counts the reasoning in
/// `completion_tokens`. xAI counts it apart and bills both, so its `total_tokens` is the sum of
/// the prompt, the completion, and the reasoning. Any other total leaves the completion as it is.
fn outputOf(gpa: std.mem.Allocator, wire: WireUsage) u64 {
    const completion = countOf(wire.completion_tokens) orelse 0;
    if (!present(wire.completion_tokens_details)) return completion;
    const details = json.parse(WireUsage, gpa, wire.completion_tokens_details.bytes) catch
        return completion;
    const reasoning = countOf(details.reasoning_tokens) orelse 0;
    const prompt = countOf(wire.prompt_tokens) orelse return completion;
    const total = countOf(wire.total_tokens) orelse return completion;
    // Each count is below 2^63, so the sum of two fits.
    const output = completion + reasoning;
    std.debug.assert(output >= completion);
    return if (total >= prompt and total - prompt == output) output else completion;
}

/// A count of plain digits below 2^63, the range of an `i64`, or null for any other value.
fn countOf(raw: json.Raw) ?u64 {
    return std.fmt.parseInt(u63, raw.bytes, 10) catch null;
}

/// Whether a raw field holds a value: it is not absent, null, or the empty string.
fn present(raw: json.Raw) bool {
    return raw.bytes.len > 0 and !std.mem.eql(u8, raw.bytes, "null") and
        !std.mem.eql(u8, raw.bytes, "\"\"");
}

fn value(field: ?json.String) ?[]const u8 {
    return if (field) |f| f.value else null;
}

/// A string field's text, or null when it is absent, null, or empty. Servers send all three.
fn filled(field: ?json.String) ?[]const u8 {
    const t = value(field) orelse return null;
    return if (t.len == 0) null else t;
}

fn uint(field: ?json.Uint(u63)) ?u64 {
    return if (field) |f| f.value else null;
}

// Indexes are `Uint(u63)`: plain digits below 2^63, the range of an `i64`, and never std.json's
// float fallback. Fields the reducer never reads are left out, so the parser skips them.
/// The counts of `usage`, and of its details: `cached_tokens` of the prompt's and
/// `reasoning_tokens` of the completion's. One type for all three keeps the parse to one instance.
const WireUsage = struct {
    prompt_tokens: json.Raw = .{},
    completion_tokens: json.Raw = .{},
    total_tokens: json.Raw = .{},
    prompt_tokens_details: json.Raw = .{},
    completion_tokens_details: json.Raw = .{},
    reasoning_tokens: json.Raw = .{},
    prompt_cache_hit_tokens: json.Raw = .{},
    cached_tokens: json.Raw = .{},
};

/// Any object. Its fields are skipped.
const Opaque = struct {};

const ToolFragment = struct {
    index: ?json.Uint(u63) = null,
    id: ?json.String = null,
    type: ?json.String = null,
    function: ?struct { name: ?json.String = null, arguments: ?json.String = null } = null,
    extra_content: json.Raw = .{},
    thought_signature: json.Raw = .{},
};

/// One entry of `reasoning_details`, or one part of a `content` list. One type for both keeps
/// the parse to one instance in the wasm module.
const Part = struct {
    type: ?json.String = null,
    id: ?json.String = null,
    format: ?json.String = null,
    index: ?json.Uint(u63) = null,
    text: ?json.String = null,
    summary: ?json.String = null,
    data: ?json.String = null,
    signature: ?json.String = null,
    /// A part's thinking, a `Content` of text parts.
    thinking: json.Raw = .{},
};

const Content = json.StringOr([]const Part);

const Delta = struct {
    role: ?json.String = null,
    content: ?Content = null,
    refusal: ?json.String = null,
    reasoning: ?json.String = null,
    reasoning_content: ?json.String = null,
    reasoning_details: ?[]const Part = null,
    extra_content: json.Raw = .{},
    thought_signature: json.Raw = .{},
    tool_calls: ?[]const ToolFragment = null,
    function_call: ?Opaque = null,
    audio: ?Opaque = null,

    /// Whether the delta adds nothing to a reply.
    fn empty(self: Delta) bool {
        if (self.content) |content| switch (content) {
            .string => |t| if (t.len > 0) return false,
            .other => |parts| if (parts.len > 0) return false,
        };
        if (self.reasoning_details) |details| if (details.len > 0) return false;
        if (self.tool_calls) |calls| if (calls.len > 0) return false;
        for ([_]?json.String{ self.refusal, self.reasoning, self.reasoning_content }) |field| {
            if (filled(field) != null) return false;
        }
        return self.function_call == null and self.audio == null and
            !present(self.extra_content) and !present(self.thought_signature);
    }
};

const Chunk = struct {
    choices: ?[]const struct {
        index: ?json.Uint(u63) = null,
        delta: ?Delta = null,
        finish_reason: ?json.String = null,
    } = null,
    usage: json.Raw = .{},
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
    /// `reasoning_effort`, such as `high`. Empty omits the field and leaves the server's default.
    effort: []const u8 = "",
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
            try writeTool(out, tool);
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
    try writeLimits(out, request);
}

/// One function tool.
pub fn writeTool(out: *json.Out, tool: Tool) json.Error!void {
    std.debug.assert(tool.name.len > 0);
    std.debug.assert(tool.parameters.len > 0);
    try out.raw("{\"type\":\"function\",\"function\":{\"name\":");
    try out.string(tool.name);
    try out.raw(",\"description\":");
    try out.string(tool.description);
    try out.raw(",\"parameters\":");
    try out.raw(tool.parameters);
    try out.raw("}}");
}

/// The end of the body after the tools: the output limit and the effort.
pub fn writeLimits(out: *json.Out, request: Request) json.Error!void {
    if (request.max_tokens) |limit| {
        try out.raw(",\"");
        try out.raw(@tagName(request.limit_field));
        try out.raw("\":");
        try out.int(limit);
    }
    if (request.effort.len > 0) {
        try out.raw(",\"reasoning_effort\":");
        try out.string(request.effort);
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

test "usage comes from the final chunk" {
    var f: Fixture = .{};
    var r = f.reducer(.auto);
    _ = try r.accept(deltaChunk("\"content\":\"hi\""));
    const usage_only = "{\"choices\":[],\"usage\":{\"prompt_tokens\":40,\"prompt_tokens_details" ++
        "\":{\"cached_tokens\":32},\"completion_tokens\":6,\"total_tokens\":46}}";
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

test "the largest usage stands, and malformed usage never fails the reply" {
    // The likely mistake is that the last report wins, which loses counts to the zeros and
    // partial repeats that servers send.
    var f: Fixture = .{};
    var r = f.reducer(.auto);
    for ([_][]const u8{
        "{\"prompt_tokens\":10,\"completion_tokens\":4,\"total_tokens\":99}",
        "{\"prompt_tokens\":0,\"completion_tokens\":0}",
        "{\"prompt_tokens\":1.5,\"completion_tokens\":\"7\"}",
        "[]",
        "null",
        "{\"completion_tokens\":6,\"prompt_cache_hit_tokens\":8}",
    }) |usage| {
        var buffer: [256]u8 = undefined;
        var out: json.Out = .init(&buffer);
        try out.raw("{\"choices\":[{\"index\":0,\"delta\":{}}],\"usage\":");
        try out.raw(usage);
        try out.byte('}');
        try testing.expectEqual(0, (try r.accept(out.written())).len);
    }
    _ = try r.accept(finishChunk("stop"));
    const outputs = try r.accept("[DONE]");
    try testing.expectEqualDeep(
        Usage{ .input_tokens = 10, .output_tokens = 6, .cache_read_tokens = 8 },
        outputs[0].finished.usage,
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
    const called = try stop_with_call.accept("[DONE]");
    try testing.expectEqual(StopReason.tool_calls, called[called.len - 1].finished.reason);
    var calls_without = f.reducer(.auto);
    _ = try calls_without.accept(finishChunk("tool_calls"));
    try testing.expectError(error.InconsistentFinishReason, calls_without.accept("[DONE]"));
}

test "a chunk after the finish adds nothing but usage" {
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

test "an index is plain digits below 2^63, anything else is a typed error" {
    // The likely mistake is std.json's float fallback, which reads `1e0` as 1.
    var f: Fixture = .{};
    const rejected = [_][]const u8{
        "{\"choices\":[{\"index\":1e0,\"delta\":{}}]}",
        "{\"choices\":[{\"index\":0.0,\"delta\":{}}]}",
        "{\"choices\":[{\"index\":\"0\",\"delta\":{}}]}",
        "{\"choices\":[{\"index\":1,\"delta\":{}}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":-1}]}}]}",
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

test "the tool choice is enforced" {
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

/// The values a fuzzed detail fragment takes, picked by one digit of a byte each. A null leaves
/// the member out, and `\x01` escapes to six bytes.
const detail_picks = struct {
    const index = [_]?u8{ null, 0, 1 };
    const id = [_]?[]const u8{ null, "a", "\x01b" };
    const format = [_]?[]const u8{ null, "f" };
    const text = [_]?[]const u8{ null, "x", "\x01y" };
    const data = [_]?[]const u8{ null, "d" };
    const signature = [_]?[]const u8{ null, "s" };
};

/// Sends fragments of `reasoning_details` and reads the array the reply goes back with through
/// `std.json`: no object names a member twice, and the texts, summaries, data, and signatures join
/// to the ones sent.
fn fuzzDetails(_: void, smith: *testing.Smith) anyerror!void {
    // The testing allocator traces the stack of each allocation, which slows the search.
    const memory = struct {
        var bytes: [1 << 20]u8 = undefined;
    };
    var fixed: std.heap.FixedBufferAllocator = .init(&memory.bytes);
    const arena = fixed.allocator();
    // A fragment meets the open detail alone, so 12 fragments reach every pair and stay cheap.
    var picks: [24]u8 = undefined;
    const sent = picks[0..smith.slice(&picks)];
    var scratch: [4096]u8 = undefined;
    var calls: [1]Call = undefined;
    var log: [16 << 10]u8 = undefined;
    var reducer: Reducer = .init(.{ .scratch = &scratch, .calls = &calls, .log = &log }, .auto);
    const names = [_][]const u8{ "text", "summary", "data", "signature" };
    var expected: [names.len]std.ArrayList(u8) = @splat(.empty);
    var opened = false;
    for (0..sent.len / 2) |i| {
        var digits: u32 = sent[2 * i] + @as(u32, 256) * sent[2 * i + 1];
        const pick = struct {
            fn of(left: *u32, values: anytype) @TypeOf(values[0]) {
                defer left.* /= values.len;
                return values[left.* % values.len];
            }
        }.of;
        const wire = .{
            .type = "t",
            .index = pick(&digits, detail_picks.index),
            .id = pick(&digits, detail_picks.id),
            .format = pick(&digits, detail_picks.format),
            .text = pick(&digits, detail_picks.text),
            .summary = pick(&digits, detail_picks.text),
            .data = pick(&digits, detail_picks.data),
            .signature = pick(&digits, detail_picks.signature),
        };
        inline for (names, &expected) |name, *joined|
            if (@field(wire, name)) |bytes| try joined.appendSlice(arena, bytes);
        var payload: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&payload);
        try std.json.Stringify.value(
            .{ .choices = .{.{ .delta = .{ .reasoning_details = .{wire} } }} },
            .{ .emit_null_optional_fields = false },
            &writer,
        );
        _ = try reducer.accept(writer.buffered());
        opened = true;
    }
    if (!opened) return;
    _ = try reducer.accept(
        "{\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}",
    );
    _ = try reducer.accept("[DONE]");
    var buffer: [64 << 10]u8 = undefined;
    var out: json.Out = .init(&buffer);
    try reducer.writeEcho(&out, tagOf("p", "m"));
    const message = try arena.print("{{\"role\":0{s}}}", .{Echo.read(out.written()).?.message});
    const read = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        message,
        .{ .duplicate_field_behavior = .@"error" },
    );
    var joined: [names.len]std.ArrayList(u8) = @splat(.empty);
    for (read.object.get("reasoning_details").?.array.items) |detail| {
        for (names, &joined) |name, *list| if (detail.object.get(name)) |bytes|
            try list.appendSlice(arena, bytes.string);
    }
    for (expected, joined) |want, got| try testing.expectEqualStrings(want.items, got.items);
}

test "details fuzz: any fragments of reasoning details go back whole, each member once" {
    // A summary, then a text and a summary in one fragment, which once opened the summary twice.
    try testing.fuzz({}, fuzzDetails, .{ .corpus = &.{&.{ 4, 0, 0, 0, 55, 0, 73, 0 }} });
}
