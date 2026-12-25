//! The voice (`conversation.zig`) as a wasm32-freestanding module for JavaScript hosts, built by
//! `zig build voice-wasm` into `zeptos-voice.wasm`. The host relays the voice model's events and
//! the session's events into `zv_step` and carries out the actions it returns. The Zig SDK
//! runs `conversation.zig` natively (`src/sdk/voice.zig`).
//!
//! All sizes and pointers are u32 offsets into this module's memory. The Swift binding links
//! the module natively (src/swift.zig), where pointers take the native width and lengths stay
//! u32. Strings are UTF-8 byte ranges given as a pointer and a length. A handle or result is a
//! nonzero u32, and 0 means out of memory or a wrong argument.
//!
//! Exports:
//!
//! - `zv_allocate(len) -> ptr` and `zv_free(ptr, len)`: memory for arguments.
//! - `zv_open(dialect) -> voice` and `zv_close(voice)`, with `dialect` 0 for GPT-Live and 1 for
//!   Gemini Live.
//! - `zv_step(voice, input) -> result`: one input as JSON, and the actions as a JSON array.
//!   Inputs: `{"type":"live","json":TEXT}`, `{"type":"disconnected","reason":TEXT}`,
//!   `{"type":"history"|"event","kind":KIND,...}` with
//!   KIND one of `prompt` (`request_id`, `text`), `steered` (`request_id`, `from`), `started`,
//!   `message` (`request_id`, `text`), `tool` (`request_id`, `tool`), `completed`, and `failed`
//!   (`request_id`, `reason`), `{"type":"routed","id":ID,"request_id":ID}` or with `failed`
//!   instead of `request_id`, and `{"type":"close"}`. Actions are `Action`'s variants with the
//!   same field names: `{"type":"send","event":TEXT}`, `route`, `delegated`, `routed`,
//!   `settled` (`ids`, `outcome` of `answered` or `failed`, `text`), `live_error`, `unexpected`
//!   (`text`), and `ended` (`reason`).
//! - `zv_session_config(config) -> result`: the session config for
//!   `{"dialect":"gpt-live"|"gemini","model":TEXT,"voice":TEXT}`, each optional, with
//!   `gpt-live` the default. GPT-Live's is the `session` of `POST /v1/live/sessions`, and
//!   Gemini's the `setup` of its first WebSocket message.
//! - Result accessors: `zv_result_ptr`, `zv_result_len`, and `zv_result_free`.
const std = @import("std");
const voice = @import("conversation.zig");

const Conversation = voice.Conversation;
const gpa = @import("wasm_heap").allocator(512 << 10);
const assert = std.debug.assert;

comptime {
    // A `u32` length is the pointer-sized integer of wasm32, so the exports keep their signature.
    // The Swift binding links the module natively (src/swift.zig) on 64-bit targets, where
    // lengths narrow with a check instead.
    assert(@bitSizeOf(*u8) == 32 or @bitSizeOf(*u8) == 64);
}

const Result = struct { text: []u8 };

fn bytesOf(ptr: ?[*]const u8, len: u32) ?[]const u8 {
    if (len == 0) return "";
    const bytes = (ptr orelse return null)[0..len];
    assert(bytes.len == len);
    return bytes;
}

fn result(text: []u8) ?*Result {
    const out = gpa.create(Result) catch {
        gpa.free(text);
        return null;
    };
    out.* = .{ .text = text };
    // Every result is JSON: an array of actions or a session object.
    assert(out.text.len >= 2);
    return out;
}

export fn zv_allocate(len: u32) ?[*]u8 {
    const bytes = gpa.alloc(u8, len) catch return null;
    assert(bytes.len == len);
    return bytes.ptr;
}

export fn zv_free(ptr: ?[*]u8, len: u32) void {
    gpa.free((ptr orelse return)[0..len]);
}

export fn zv_open(dialect: u32) ?*Conversation {
    const chosen: voice.Dialect = switch (dialect) {
        0 => .gpt_live,
        1 => .gemini,
        else => return null,
    };
    const c = gpa.create(Conversation) catch return null;
    c.* = .init(gpa, chosen);
    assert(c.state == .open);
    return c;
}

export fn zv_close(c: ?*Conversation) void {
    const conversation = c orelse return;
    conversation.deinit();
    gpa.destroy(conversation);
}

const In = struct {
    type: []const u8,
    json: []const u8 = "",
    kind: []const u8 = "",
    request_id: ?[]const u8 = null,
    text: []const u8 = "",
    from: []const u8 = "",
    tool: []const u8 = "",
    reason: []const u8 = "",
    id: []const u8 = "",
    failed: ?[]const u8 = null,
};

fn input(in: In) ?voice.Input {
    const eql = std.mem.eql;
    if (eql(u8, in.type, "live")) return .{ .live = in.json };
    if (eql(u8, in.type, "close")) return .close;
    if (eql(u8, in.type, "disconnected")) return .{ .disconnected = in.reason };
    if (eql(u8, in.type, "routed")) {
        if (in.failed) |why| return .{ .routed = .{ .id = in.id, .result = .{ .failed = why } } };
        return .{
            .routed = .{
                .id = in.id,
                .result = .{ .request_id = in.request_id orelse return null },
            },
        };
    }
    const request = in.request_id orelse return null;
    const event: voice.Event = if (eql(u8, in.kind, "prompt"))
        .{ .prompt = .{ .request_id = request, .text = in.text } }
    else if (eql(u8, in.kind, "steered"))
        .{ .steered = .{ .request_id = request, .from = in.from } }
    else if (eql(u8, in.kind, "started"))
        .{ .started = .{ .request_id = request } }
    else if (eql(u8, in.kind, "message"))
        .{ .message = .{ .request_id = request, .text = in.text } }
    else if (eql(u8, in.kind, "tool"))
        .{ .tool = .{ .request_id = request, .tool = in.tool } }
    else if (eql(u8, in.kind, "completed"))
        .{ .completed = .{ .request_id = request } }
    else if (eql(u8, in.kind, "failed"))
        .{ .failed = .{ .request_id = request, .reason = in.reason } }
    else
        return null;
    if (eql(u8, in.type, "history")) return .{ .history = event };
    if (eql(u8, in.type, "event")) return .{ .event = event };
    return null;
}

fn write(s: *std.json.Stringify, action: voice.Action) std.Io.Writer.Error!void {
    // Each action is one object in the array `encode` opened.
    assert(s.indent_level == 1);
    try s.beginObject();
    try s.objectField("type");
    try s.write(@tagName(action));
    switch (action) {
        .send => |bytes| {
            try s.objectField("event");
            try s.write(bytes);
        },
        .route => |r| {
            try s.objectField("id");
            try s.write(r.id);
            try s.objectField("prompt");
            try s.write(r.prompt);
        },
        .delegated => |d| {
            try s.objectField("id");
            try s.write(d.id);
            try s.objectField("prompt");
            try s.write(d.prompt);
        },
        .routed => |r| {
            try s.objectField("id");
            try s.write(r.id);
            try s.objectField("prompt");
            try s.write(r.prompt);
            try s.objectField("request_id");
            try s.write(r.request_id);
            try s.objectField("failed");
            try s.write(r.failed);
        },
        .settled => |settled| {
            try s.objectField("ids");
            try s.write(settled.ids);
            try s.objectField("outcome");
            try s.write(@tagName(settled.outcome));
            try s.objectField("text");
            try s.write(settled.outcome.text());
        },
        .live_error => |e| {
            try s.objectField("code");
            try s.write(e.code);
            try s.objectField("message");
            try s.write(e.message);
        },
        .unexpected => |text| {
            try s.objectField("text");
            try s.write(text);
        },
        .ended => |reason| {
            try s.objectField("reason");
            try s.write(reason);
        },
    }
    try s.endObject();
}

export fn zv_step(c: ?*Conversation, ptr: ?[*]const u8, len: u32) ?*Result {
    const conversation = c orelse return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const in = std.json.parseFromSliceLeaky(
        In,
        arena.allocator(),
        bytesOf(ptr, len) orelse return null,
        .{ .ignore_unknown_fields = true },
    ) catch return null;
    const actions = conversation.step(input(in) orelse return null) catch return null;
    return result(encode(actions) catch return null);
}

fn encode(actions: []const voice.Action) error{ OutOfMemory, WriteFailed }![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var s: std.json.Stringify = .{ .writer = &out.writer };
    try s.beginArray();
    for (actions) |action| try write(&s, action);
    try s.endArray();
    assert(out.written().len >= 2);
    assert(out.written()[0] == '[');
    return out.toOwnedSlice();
}

export fn zv_session_config(ptr: ?[*]const u8, len: u32) ?*Result {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const Config = struct {
        dialect: []const u8 = "gpt-live",
        model: ?[]const u8 = null,
        voice: ?[]const u8 = null,
        instructions: ?[]const u8 = null,
    };
    const config = std.json.parseFromSliceLeaky(
        Config,
        arena.allocator(),
        bytesOf(ptr, len) orelse return null,
        .{ .ignore_unknown_fields = true },
    ) catch return null;
    const dialect: voice.Dialect = if (std.mem.eql(u8, config.dialect, "gpt-live"))
        .gpt_live
    else if (std.mem.eql(u8, config.dialect, "gemini"))
        .gemini
    else
        return null;
    return result(
        voice.sessionConfig(
            gpa,
            .{
                .dialect = dialect,
                .model = config.model,
                .voice = config.voice,
                .instructions = config.instructions,
            },
        ) catch return null,
    );
}

export fn zv_result_ptr(r: ?*const Result) ?[*]const u8 {
    return (r orelse return null).text.ptr;
}

export fn zv_result_len(r: ?*const Result) u32 {
    return @intCast((r orelse return 0).text.len);
}

export fn zv_result_free(r: ?*Result) void {
    const out = r orelse return;
    gpa.free(out.text);
    gpa.destroy(out);
}
