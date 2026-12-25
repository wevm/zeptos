//! Differential test of `merge` in `src/core/hooks.zig` against the executable model in
//! `specs/015-hooks/lean/Hooks.lean`, whose laws hold for every number of answers.
//!
//! Usage: hooks_model_lab LEAN Hooks.lean
//!
//! The cases are every single answer at every event, with each field absent, usable or useless, and
//! 20,000 seeded lists of up to six answers. The lab writes each answer as the JSON that a host
//! sends, so the core's parser takes part.
const std = @import("std");
const hooks = @import("hooks");
const lean = @import("lean");

const events = [_]hooks.Event{
    .session_start, .user_prompt_submit, .pre_tool_use, .post_tool_use, .stop,
};
const tops = [_][]const u8{ "absent", "block", "approve", "other" };
const names = [_][]const u8{ "absent", "same", "other" };
const permissions = [_][]const u8{ "absent", "allow", "ask", "deny", "other" };

/// One hook's answer as indexes into the tables above. A text is a number, and 0 is empty.
const Answer = struct {
    ok: bool = true,
    top: u8 = 0,
    reason: ?u8 = null,
    specific: bool = false,
    named: u8 = 0,
    permission: u8 = 0,
    why: ?u8 = null,
    input: ?u8 = null,
    object: bool = true,
    output: ?u8 = null,
    context: ?u8 = null,
};

const Lines = struct { cases: *std.Io.Writer, expected: *std.Io.Writer };

fn writeField(w: *std.Io.Writer, value: ?u8) !void {
    if (value) |v| try w.print(",{d}", .{v}) else try w.writeAll(",-");
}

/// The answer as the model reads it.
fn writeCase(w: *std.Io.Writer, a: Answer) !void {
    try w.print(" {d},{s}", .{ @intFromBool(a.ok), tops[a.top] });
    try writeField(w, a.reason);
    try w.print(",{d},{s},{s}", .{
        @intFromBool(a.specific), names[a.named], permissions[a.permission],
    });
    try writeField(w, a.why);
    try writeField(w, a.input);
    try w.print(",{d}", .{@intFromBool(a.object)});
    try writeField(w, a.output);
    try writeField(w, a.context);
}

const Json = struct {
    w: *std.Io.Writer,
    first: bool = true,

    fn key(self: *Json, name: []const u8) !void {
        try self.w.print("{s}\"{s}\":", .{ if (self.first) "" else ",", name });
        self.first = false;
    }

    /// Text `v` is `t<v>`, and 0 is empty.
    fn text(self: *Json, name: []const u8, value: ?u8) !void {
        const v = value orelse return;
        try self.key(name);
        if (v == 0) try self.w.writeAll("\"\"") else try self.w.print("\"t{d}\"", .{v});
    }
};

/// The answer as a host sends it. A failed hook alternates between bytes of another JSON type.
fn writeJson(w: *std.Io.Writer, event: hooks.Event, a: Answer) !void {
    if (!a.ok) return w.writeAll(if (a.top % 2 == 0) "null" else "[1]");
    try w.writeByte('{');
    var out: Json = .{ .w = w };
    if (a.top != 0) {
        try out.key("decision");
        try w.print("\"{s}\"", .{tops[a.top]});
    }
    try out.text("reason", a.reason);
    if (a.specific) {
        try out.key("hookSpecificOutput");
        try writeSpecific(w, event, a);
    }
    try w.writeByte('}');
}

fn writeSpecific(w: *std.Io.Writer, event: hooks.Event, a: Answer) !void {
    try w.writeByte('{');
    var out: Json = .{ .w = w };
    if (a.named != 0) {
        const other: []const u8 = if (event == .stop) "PreToolUse" else "Stop";
        try out.key("hookEventName");
        try w.print("\"{s}\"", .{if (a.named == 1) event.name() else other});
    }
    if (a.permission != 0) {
        try out.key("permissionDecision");
        try w.print("\"{s}\"", .{permissions[a.permission]});
    }
    try out.text("permissionDecisionReason", a.why);
    if (a.input) |v| {
        try out.key("updatedInput");
        if (a.object) try w.print("{{\"n\":{d}}}", .{v}) else try w.print("[{d}]", .{v});
    }
    try out.text("updatedToolOutput", a.output);
    try out.text("additionalContext", a.context);
    try w.writeByte('}');
}

/// The number of a text or an input that the core returned.
fn number(text: []const u8) !u8 {
    if (text.len == 0) return 0;
    if (text[0] == 't') return std.fmt.parseInt(u8, text[1..], 10);
    std.debug.assert(std.mem.startsWith(u8, text, "{\"n\":"));
    return std.fmt.parseInt(u8, text[5 .. text.len - 1], 10);
}

fn check(gpa: std.mem.Allocator, lines: Lines, event: hooks.Event, answers: []const Answer) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bytes: std.Io.Writer.Allocating = .init(arena);
    try lines.cases.print("{t}", .{event});
    try bytes.writer.writeByte('[');
    for (answers, 0..) |a, i| {
        if (i > 0) try bytes.writer.writeByte(',');
        try writeJson(&bytes.writer, event, a);
        try writeCase(lines.cases, a);
    }
    try bytes.writer.writeByte(']');
    try lines.cases.writeByte('\n');

    const o = try hooks.merge(arena, event, bytes.written());
    const w = lines.expected;
    try w.print("{t} {d} ", .{ o.decision, try number(o.reason) });
    if (o.updated_input) |x| try w.print("{d} ", .{try number(x)}) else try w.writeAll("- ");
    if (o.updated_output) |x| try w.print("{d} ", .{try number(x)}) else try w.writeAll("- ");
    try w.writeByte('[');
    for (o.contexts, 0..) |c, i| {
        try w.print("{s}{d}", .{ if (i == 0) "" else ",", try number(c) });
    }
    try w.writeAll("]\n");
}

/// Every answer with its fields at the edges: absent, empty or useless, and usable.
fn every(gpa: std.mem.Allocator, lines: Lines, event: hooks.Event) !void {
    const texts = [_]?u8{ null, 0, 7 };
    for (0..tops.len) |top| for (texts) |reason| {
        var a: Answer = .{ .top = @intCast(top), .reason = reason };
        try check(gpa, lines, event, &.{a});
        a.specific = true;
        for (0..names.len) |named| for (0..permissions.len) |permission| {
            a.named = @intCast(named);
            a.permission = @intCast(permission);
            for (texts) |why| for (texts) |output| for (texts) |context| {
                a.why = why;
                a.output = output;
                a.context = context;
                for ([_]?u8{ null, 5 }) |input| for ([_]bool{ true, false }) |object| {
                    if (input == null and !object) continue;
                    a.input = input;
                    a.object = object;
                    try check(gpa, lines, event, &.{a});
                };
            };
        };
    };
    try check(gpa, lines, event, &.{});
    try check(gpa, lines, event, &.{.{ .ok = false }});
}

fn some(r: std.Random) ?u8 {
    return if (r.boolean()) r.uintLessThan(u8, 100) else null;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    const lines: Lines = .{ .cases = &cases.writer, .expected = &expected.writer };
    for (events) |event| try every(init.gpa, lines, event);

    var rng: std.Random.DefaultPrng = .init(20261225);
    const r = rng.random();
    for (0..20_000) |_| {
        var answers: [6]Answer = undefined;
        const n = r.uintAtMost(usize, answers.len);
        for (answers[0..n]) |*a| a.* = .{
            .ok = r.uintLessThan(u8, 6) != 0,
            .top = r.uintLessThan(u8, tops.len),
            .reason = some(r),
            .specific = r.uintLessThan(u8, 4) != 0,
            .named = if (r.uintLessThan(u8, 8) == 0) 2 else r.uintLessThan(u8, 2),
            .permission = r.uintLessThan(u8, permissions.len),
            .why = some(r),
            .input = some(r),
            .object = r.uintLessThan(u8, 4) != 0,
            .output = some(r),
            .context = some(r),
        };
        try check(init.gpa, lines, events[r.uintLessThan(usize, events.len)], answers[0..n]);
    }
    try model.compare(arena, init.io, .{ .cases = cases.written(), .expected = expected.written() });
}
