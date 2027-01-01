//! The Zig engine's reply, transcript and summary behind a Wasm module, for the differential calls
//! of `tools/differential/probe_reply.ts`. Build it from the repository root with
//! `tools/differential/oracle/build.sh probe_reply OUT.wasm`. `tools/differential/probes/probe_reply.c` lists the exports.
const std = @import("std");
const core = @import("core");
const reply = @import("reply");
const summary = @import("summary");
const transcript = @import("transcript");
const messages = core.protocol.anthropic_messages;
const responses = core.protocol.openai_responses;
const chat = core.protocol.openai_chat;
const interactions = core.protocol.gemini_interactions;
const Writer = std.Io.Writer;

const gpa = @import("wasm_heap").allocator(512 << 10);

const Result = struct { text: []const u8 };

var scratch: [8 << 20]u8 = undefined;
var frames: [1 << 20]u8 = undefined;
var log: [1 << 20]u8 = undefined;
var slots: [256]chat.Call = undefined;

export fn zr_allocate(len: u32) ?[*]u8 {
    return (gpa.alloc(u8, @max(len, 1)) catch return null).ptr;
}

export fn zr_free(ptr: ?[*]u8, len: u32) void {
    if (ptr) |p| gpa.free(p[0..@max(len, 1)]);
}

export fn zr_result_ptr(result: *const Result) [*]const u8 {
    return result.text.ptr;
}

export fn zr_result_len(result: *const Result) u32 {
    return @intCast(result.text.len);
}

export fn zr_result_free(result: *Result) void {
    gpa.free(result.text);
    gpa.destroy(result);
}

fn give(bytes: []const u8) ?*Result {
    const result = gpa.create(Result) catch return null;
    result.text = gpa.dupe(u8, bytes) catch return null;
    return result;
}

fn failed(w: *Writer, err: reply.Error) !void {
    try w.print("Error.{s}\n", .{@errorName(err)});
}

fn section(w: *Writer, name: []const u8, list: *std.ArrayList(u8)) !void {
    try w.print("\n{s} {d}:", .{ name, list.items.len });
    try w.writeAll(list.items);
    list.clearRetainingCapacity();
}

fn field(w: *Writer, text: []const u8) !void {
    try w.print("{d}:", .{text.len});
    try w.writeAll(text);
    try w.writeByte(' ');
}

/// Feeds the events of `body` to `r` until one fails, and returns whether the reply goes on to its
/// end.
fn feed(w: *Writer, r: *reply.Reply, c: *chat.Reducer, protocol: u32, body: []const u8) !bool {
    var framer: core.sse.Framer = .init(&frames);
    var m: messages.Reducer = .init(&scratch);
    var o: responses.Reducer = .init(&scratch);
    var g: interactions.Reducer = .init(&scratch);
    framer.push(body) catch return false;
    while (framer.next() catch return false) |event| switch (protocol) {
        0 => {
            const output = m.accept(event.name, event.data) catch return true;
            try field(w, (r.accept(output) catch |err| {
                try failed(w, err);
                return false;
            }) orelse continue);
        },
        1 => {
            const output = o.accept(event.name, event.data) catch return true;
            try field(w, (r.acceptResponses(output) catch |err| {
                try failed(w, err);
                return false;
            }) orelse continue);
        },
        else => for (if (protocol == 2) c.accept(event.data) catch return true else g.accept(event.data) catch return true) |output| {
            try field(w, ((if (protocol == 2) r.accept(output) else r.acceptStep(output)) catch |err| {
                try failed(w, err);
                return false;
            }) orelse continue);
        },
    };
    return true;
}

/// Writes all that the engine reads of a reply.
fn show(w: *Writer, r: *reply.Reply, protocol: u32) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (r.texts.items) |text| try field(w, r.text(text));
    for (r.calls.items) |call| {
        try w.print("\ncall {d} ", .{@intFromBool(call.malformed)});
        try field(w, r.text(call.id));
        try field(w, r.toolName(call));
        try field(w, r.text(call.input));
        if (protocol == 1) {
            try field(w, r.namespaceOf(call));
            r.inputOf(call, &out) catch |err| try failed(w, err);
            try w.print("{d} ", .{@intFromBool(r.isFreeform(call))});
            try section(w, "input", &out);
        }
    }
    if (protocol == 1) {
        try r.writeItems(&out);
        try section(w, "items", &out);
        try r.writeOutputs(&out, "s\"1", 7);
        try section(w, "outputs", &out);
        try r.writeOutputs(&out, "", 7);
        try section(w, "outputs", &out);
    } else if (protocol == 2) {
        if (!r.hasChatMessage()) return;
        try r.writeChatMessage(&out);
        try section(w, "message", &out);
        try r.writeToolMessages(&out);
        try section(w, "results", &out);
    } else if (protocol == 3) {
        if (r.empty()) return;
        try r.writeSteps(&out);
        try section(w, "steps", &out);
        for (r.calls.items) |call| if (call.raw) return;
        if (r.calls.items.len == 0) return;
        try r.writeStepResults(&out);
        try section(w, "results", &out);
    } else {
        try r.writeMessage(&out);
        try section(w, "message", &out);
        try r.writeResults(&out);
        try section(w, "results", &out);
    }
}

fn run(
    w: *Writer,
    protocol: u32,
    max_bytes: u32,
    max_results: u32,
    max_calls: u16,
    body: []const u8,
    results: []const u8,
) !void {
    var r: reply.Reply = .{
        .gpa = gpa,
        .max_bytes = max_bytes,
        .max_result_bytes = max_results,
        .max_calls = max_calls,
        .drop_blank = protocol != 2,
        .writer = chat.tagOf("p", "m"),
    };
    defer r.deinit();
    var c: chat.Reducer = .init(.{ .scratch = &scratch, .calls = &slots, .log = &log }, .auto);
    if (!try feed(w, &r, &c, protocol, body)) return;
    r.close() catch |err| return failed(w, err);
    if (protocol == 2 and c.phase == .done and c.hasEcho())
        r.setEcho(&c, chat.tagOf("p", "m")) catch |err| return failed(w, err);
    for (r.calls.items, 0..) |call, i| {
        const namespace = r.namespaceOf(call);
        if (protocol == 1 and namespace.len > 0)
            try r.setKey(@intCast(i), &.{ namespace, r.toolName(call) })
        else if (std.mem.eql(u8, r.text(call.name), "a"))
            try r.setKey(@intCast(i), &.{"Read"});
    }
    var parts = std.mem.splitScalar(u8, results, 0);
    for (0..r.calls.items.len) |i| {
        const part = parts.next() orelse break;
        if (part.len == 0) continue;
        r.calls.items[i].is_error = part[0] & 1 != 0;
        (if (part[0] & 2 != 0) r.setRaw(@intCast(i), part[1..]) else r.setResult(@intCast(i), part[1..])) catch |err|
            try failed(w, err);
    }
    try show(w, &r, protocol);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try r.writeStored(&out);
    try section(w, "stored", &out);
    try r.writeStored(&out);
    const stored = try gpa.dupe(u8, out.items);
    defer gpa.free(stored);
    try r.readStored(stored);
    try show(w, &r, protocol);
}

export fn zr_reply(
    protocol: u32,
    max_bytes: u32,
    max_results: u32,
    max_calls: u32,
    body: [*]const u8,
    body_len: u32,
    results: [*]const u8,
    results_len: u32,
) ?*Result {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    run(&out.writer, protocol, max_bytes, max_results, @intCast(max_calls), body[0..body_len], results[0..results_len]) catch return null;
    return give(out.written());
}

/// Restores a damaged reply, and returns its count of calls and texts.
export fn zr_stored(max_bytes: u32, max_calls: u32, bytes: [*]const u8, len: u32) ?*Result {
    var r: reply.Reply = .{
        .gpa = gpa,
        .max_bytes = max_bytes,
        .max_result_bytes = 0,
        .max_calls = @intCast(max_calls),
    };
    defer r.deinit();
    r.readStored(bytes[0..len]) catch return give("corrupt");
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    for (r.texts.items) |text| field(w, r.text(text)) catch return null;
    for (r.calls.items) |call| {
        w.writeAll("call ") catch return null;
        field(w, r.text(call.id)) catch return null;
        field(w, r.text(call.name)) catch return null;
        field(w, r.text(call.input)) catch return null;
    }
    w.print("{d} {s}", .{ @intFromBool(r.empty()), r.content.items }) catch return null;
    return give(out.written());
}

fn split(arena: std.mem.Allocator, bytes: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, bytes, 0);
    while (parts.next()) |part| try list.append(arena, part);
    return list.items;
}

export fn zr_transcript(protocol: u32, budget: u32, bytes: [*]const u8, len: u32) ?*Result {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    transcript.write(
        gpa,
        &out,
        switch (protocol) {
            0 => .messages,
            1 => .responses,
            2 => .chat,
            else => .interactions,
        },
        split(arena_state.allocator(), bytes[0..len]) catch return null,
        budget,
    ) catch return give("corrupt");
    return give(out.items);
}

export fn zr_summary(notes: [*]const u8, notes_len: u32, bytes: [*]const u8, len: u32) ?*Result {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const segments = split(arena_state.allocator(), bytes[0..len]) catch return null;
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(gpa);
    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(gpa);
    summary.writeRequest(gpa, &request, segments) catch return give("corrupt");
    summary.writeMessage(gpa, &message, segments, notes[0..notes_len]) catch return give("corrupt");
    request.appendSlice(gpa, message.items) catch return null;
    return give(request.items);
}
