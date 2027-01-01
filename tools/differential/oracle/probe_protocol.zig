//! The provider protocols of the Zig engine behind a Wasm module, for the differential calls of
//! `tools/differential/probe_protocol.ts`. Build it from the repository root with
//! `tools/differential/oracle/build.sh probe_protocol OUT.wasm`. `tools/differential/probes/probe_protocol.c` lists the
//! exports.
const std = @import("std");
const core = @import("core");
const messages = core.protocol.anthropic_messages;
const responses = core.protocol.openai_responses;
const chat = core.protocol.openai_chat;
const interactions = core.protocol.gemini_interactions;
const Writer = std.Io.Writer;

const gpa = @import("wasm_heap").allocator(512 << 10);

const Result = struct { text: []const u8 };

/// Larger than any event, so no call meets the bound that the port lacks.
var scratch: [8 << 20]u8 = undefined;
var frames: [1 << 20]u8 = undefined;
var log: [1 << 20]u8 = undefined;
var calls: [256]chat.Call = undefined;

export fn zp_allocate(len: u32) ?[*]u8 {
    return (gpa.alloc(u8, @max(len, 1)) catch return null).ptr;
}

export fn zp_free(ptr: ?[*]u8, len: u32) void {
    if (ptr) |p| gpa.free(p[0..@max(len, 1)]);
}

export fn zp_result_ptr(result: *const Result) [*]const u8 {
    return result.text.ptr;
}

export fn zp_result_len(result: *const Result) u32 {
    return @intCast(result.text.len);
}

export fn zp_result_free(result: *Result) void {
    gpa.free(result.text);
    gpa.destroy(result);
}

fn give(out: *Writer.Allocating) ?*Result {
    const result = gpa.create(Result) catch return null;
    result.text = gpa.dupe(u8, out.written()) catch return null;
    return result;
}

fn string(w: *Writer, text: []const u8) !void {
    try w.print("{d}:", .{text.len});
    try w.writeAll(text);
    try w.writeByte(' ');
}

fn finished(w: *Writer, reason: messages.StopReason, raw: []const u8, usage: messages.Usage) !void {
    try w.print("finished {d} {d} {d} {d} {d} ", .{
        @backingInt(reason),     usage.input_tokens,       usage.output_tokens,
        usage.cache_read_tokens, usage.cache_write_tokens,
    });
    try string(w, raw);
}

fn print(w: *Writer, output: messages.Output) !void {
    switch (output) {
        .none => return,
        .text => |o| {
            try w.writeAll("text ");
            try string(w, o.text);
        },
        .thinking => |o| {
            try w.writeAll("thinking ");
            try string(w, o.text);
        },
        .signature => |o| {
            try w.writeAll("signature ");
            try string(w, o.signature);
        },
        .redacted_thinking => |o| {
            try w.writeAll("redacted ");
            try string(w, o.data);
        },
        .tool_start => |o| {
            try w.writeAll("start ");
            try string(w, o.id);
            try string(w, o.name);
        },
        .tool_input => |o| {
            try w.writeAll("input ");
            try string(w, o.partial_json);
        },
        .compaction => |o| {
            try w.writeAll("compaction ");
            try string(w, o.content);
            try string(w, o.signature);
        },
        .block_stop => try w.writeAll("stop"),
        .finished => |o| try finished(w, o.reason, o.raw, o.usage),
        .failed => |o| {
            try w.writeAll("failed ");
            try string(w, o.raw);
            try string(w, o.message);
        },
    }
    try w.writeByte('\n');
}

fn printItem(w: *Writer, output: responses.Output) !void {
    switch (output) {
        .none => return,
        .item_start => |o| {
            try w.print("start {d} ", .{switch (o.kind) {
                .message => @as(u32, 0),
                .function_call => 1,
                .custom_tool_call => 2,
                else => 9,
            }});
            try string(w, o.id);
            try string(w, o.call_id);
            try string(w, o.name);
            try string(w, o.namespace);
        },
        .text => |o| {
            try w.writeAll("text ");
            try string(w, o.text);
        },
        .arguments => |o| {
            try w.writeAll("arguments ");
            try string(w, o.delta);
        },
        .item_done => |o| {
            try w.writeAll("done ");
            try string(w, o.rest);
        },
        .reasoning => |o| {
            try w.writeAll("reasoning ");
            try string(w, o.id);
            for (o.summary) |t| try string(w, t.value);
            try w.writeAll("/ ");
            for (o.content) |t| try string(w, t.value);
            if (o.encrypted_content) |t| try string(w, t) else try w.writeAll("none");
        },
        .compaction => |o| {
            try w.writeAll("compaction ");
            try string(w, o.id);
            try string(w, o.encrypted_content);
        },
        .finished => |o| try finished(w, o.reason, o.raw, o.usage),
        .failed => |o| {
            try w.writeAll("failed ");
            try string(w, o.code);
            try string(w, o.event);
        },
    }
    try w.writeByte('\n');
}

/// Frames `body` in two parts and reduces each event.
fn stream(w: *Writer, protocol: u32, split: u32, max_calls: u32, max_bytes: u32, body: []const u8) !void {
    var framer: core.sse.Framer = .init(&frames);
    var m: messages.Reducer = .init(&scratch);
    var r: responses.Reducer = .init(&scratch);
    var c: chat.Reducer = .init(.{
        .scratch = &scratch,
        .calls = calls[0..max_calls],
        .log = log[0..max_bytes],
    }, .auto);
    var g: interactions.Reducer = .init(&scratch);
    for ([_][]const u8{ body[0..split], body[split..] }) |part| {
        framer.push(part) catch return w.writeAll("too large");
        while (framer.next() catch return w.writeAll("too large")) |event| {
            switch (protocol) {
                0 => print(w, m.accept(event.name, event.data) catch |err| return w.print("Error.{s}", .{@errorName(err)})) catch return,
                1 => printItem(w, r.accept(event.name, event.data) catch |err| return w.print("Error.{s}", .{@errorName(err)})) catch return,
                2 => if (c.accept(event.data)) |outputs| {
                    for (outputs) |output| try print(w, output);
                } else |err| try w.print("Error.{s}", .{@errorName(err)}),
                else => if (g.accept(event.data)) |outputs| {
                    for (outputs) |output| try print(w, output);
                } else |err| try w.print("Error.{s}", .{@errorName(err)}),
            }
            if (protocol == 2) try w.writeAll(if (c.phase == .finished) "F;" else ";");
        }
    }
    switch (protocol) {
        0 => m.end() catch |err| try w.print("Error.{s}", .{@errorName(err)}),
        1 => r.end() catch |err| try w.print("Error.{s}", .{@errorName(err)}),
        2 => if (c.phase == .done and c.hasEcho()) {
            const buffer = gpa.alloc(u8, 8 << 20) catch return;
            defer gpa.free(buffer);
            var out: core.json.Out = .init(buffer);
            c.writeEcho(&out, chat.tagOf("p", "m")) catch return;
            try w.writeAll(out.written());
        },
        else => {},
    }
}

export fn zp_stream(protocol: u32, split: u32, max_calls: u32, max_bytes: u32, ptr: [*]const u8, len: u32) ?*Result {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    stream(&out.writer, protocol, @min(split, len), max_calls, max_bytes, ptr[0..len]) catch return null;
    return give(&out);
}

/// Reduces the events of `body` `rounds` times, and returns the bytes of their outputs.
export fn zp_bench(protocol: u32, rounds: u32, ptr: [*]const u8, len: u32) u32 {
    var total: u32 = 0;
    for (0..rounds) |_| {
        var framer: core.sse.Framer = .init(&frames);
        var m: messages.Reducer = .init(&scratch);
        var r: responses.Reducer = .init(&scratch);
        var c: chat.Reducer = .init(.{ .scratch = &scratch, .calls = &calls, .log = &log }, .auto);
        var g: interactions.Reducer = .init(&scratch);
        framer.push(ptr[0..len]) catch return 0;
        while (framer.next() catch return 0) |event| switch (protocol) {
            0 => total +%= switch (m.accept(event.name, event.data) catch continue) {
                .text => |o| @intCast(o.text.len),
                .tool_input => |o| @intCast(o.partial_json.len),
                else => 0,
            },
            1 => total +%= switch (r.accept(event.name, event.data) catch continue) {
                .text => |o| @intCast(o.text.len),
                .arguments => |o| @intCast(o.delta.len),
                else => 0,
            },
            else => for (if (protocol == 2) c.accept(event.data) catch continue else g.accept(event.data) catch continue) |output| {
                total +%= switch (output) {
                    .text => |o| @intCast(o.text.len),
                    .tool_input => |o| @intCast(o.partial_json.len),
                    else => 0,
                };
            },
        };
    }
    return total;
}

fn write(out: *core.json.Out, kind: u32, flags: u32, n: u32, a: []const u8, b: []const u8, c: []const u8) !void {
    switch (kind) {
        0 => {
            const list = [_][]const u8{ a, b, c };
            const from: u32 = if (flags & 1 == 0) 2 else 0;
            const to: u32 = if (flags & 2 == 0) 2 else 3;
            try messages.writeRequest(out, .{
                .model = a,
                .max_tokens = n,
                .system = b,
                .messages = list[from..to],
            });
        },
        1 => try messages.writeTextMessage(out, if (flags & 1 == 0) .user else .assistant, a),
        2 => try chat.writeHead(out, a),
        3 => try chat.writeTool(out, .{ .name = a, .description = b, .parameters = c }),
        4 => try chat.writeLimits(out, .{
            .model = "",
            .messages = &.{},
            .max_tokens = if (flags & 1 == 0) null else n,
            .effort = a,
        }),
        5 => try chat.writeTextMessage(out, switch (flags % 3) {
            0 => .system,
            1 => .user,
            else => .assistant,
        }, a),
        6 => try responses.writeHead(out, a),
        7 => try responses.writeTail(out, .{
            .model = a,
            .tools = "",
            .effort = b,
            .session_id = c,
            .turn = n,
            .parallel_tool_calls = flags & 1 != 0,
            .lite = flags & 2 != 0,
            .summary = flags & 4 != 0,
            .output_schema = if (flags & 8 != 0) "{\"type\":\"object\"}" else "",
            .cache_key = if (flags & 16 != 0) "key\"" else "",
            .compaction = if (flags & 32 != 0) .{
                .trigger = a,
                .reason = b,
                .implementation = "x",
                .phase = "y",
            } else null,
        }),
        8 => try interactions.writeUserInput(out, a, &.{}),
        else => {
            const files = [_]core.attachments.Attachment{
                .{ .kind = .png, .data = "AAAA" },
                .{ .kind = .pdf, .data = "AAA=", .name = c },
            };
            try messages.writeUserMessage(out, a, files[0..@min(flags & 3, 2)]);
        },
    }
}

export fn zp_write(
    kind: u32,
    flags: u32,
    n: u32,
    a: [*]const u8,
    a_len: u32,
    b: [*]const u8,
    b_len: u32,
    c: [*]const u8,
    c_len: u32,
) ?*Result {
    var json: core.json.Out = .init(&frames);
    write(&json, kind, flags, n, a[0..a_len], b[0..b_len], c[0..c_len]) catch return null;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    out.writer.writeAll(json.written()) catch return null;
    return give(&out);
}

export fn zp_echo(ptr: [*]const u8, len: u32) ?*Result {
    var echo = chat.Echo.read(ptr[0..len]) orelse return null;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    w.print("{d} ", .{@backingInt(echo.field)}) catch return null;
    string(w, &echo.tag) catch return null;
    string(w, echo.message) catch return null;
    for (0..4) |_| string(w, echo.next()) catch return null;
    return give(&out);
}

export fn zp_segment(provider: [*]const u8, provider_len: u32, ptr: [*]const u8, len: u32) ?*Result {
    const tag = chat.tagOf(provider[0..provider_len], "m");
    var json: core.json.Out = .init(&frames);
    chat.writeSegment(&json, ptr[0..len], if (provider_len == 0) null else &tag) catch return null;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    out.writer.writeAll(json.written()) catch return null;
    return give(&out);
}

export fn zp_tag(provider: [*]const u8, provider_len: u32, model: [*]const u8, model_len: u32) ?*Result {
    const tag = chat.tagOf(provider[0..provider_len], model[0..model_len]);
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    out.writer.writeAll(&tag) catch return null;
    return give(&out);
}
