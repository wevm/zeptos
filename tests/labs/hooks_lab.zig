//! Conformance lab for the engine's hooks (`src/engine.zig`) against `specs/015-hooks/tla/Hooks.tla`.
//!
//! Usage: hooks_lab <graph.dot>
//!
//! No pure core owns the hooks, so the lab drives the whole engine as a host does, through
//! `command`, `complete` and `poll`. It covers every edge of TLC's state graph with sessions that
//! start at an initial state and prefer edges no session took yet. After each step it compares
//! what the engine waits for with the model's phases: each hook by its event and call, each permit
//! and tool call, and the model call. Each model call's request must hold the model's texts in the
//! model's order and no others. A mismatch prints the path and exits 1.
//!
//! The host acknowledges each record at once and crashes only between two steps, as the model
//! does. The engine simulation (`src/sim/engine.zig`) crashes at every record.
const std = @import("std");
const engine_mod = @import("engine");
const graph = @import("graph");

const Engine = engine_mod.Engine;
const Header = engine_mod.OpHeader;

/// The model's texts and what marks each in a request.
const marks = [_]struct { []const u8, []const u8 }{
    .{ "prompt", "PROMPT" },
    .{ "steer", "STEERED" },
    .{ "session", "SESSION-CONTEXT" },
    .{ "context", "SUBMIT-CONTEXT" },
    .{ "text", "REPLY-TEXT" },
    .{ "feedback", "Stop hook feedback:" },
    .{ "lead", "LEAD-CONTEXT" },
    .{ "tail", "TAIL-CONTEXT" },
    .{ "again", "BLOCK-REASON" },
    .{ "ok", "RESULT-OK" },
    .{ "output", "RESULT-OUTPUT" },
    .{ "error", "RESULT-ERROR" },
    .{ "deny", "DENY-REASON" },
    .{ "refuse", "The user denied this tool call." },
    .{ "cut", "This tool call was interrupted, so its outcome is unknown." },
    .{ "unknown", "The host crashed while this tool call ran, so its outcome is unknown." },
};

/// Room for the lab's short texts. A safe build fills each new buffer, so the default 32 MiB for a
/// request costs more than the walk.
const limits: engine_mod.Limits = .{
    .reply_bytes = 64 << 10,
    .request_bytes = 1 << 20,
    .result_bytes = 64 << 10,
};

comptime {
    for (marks) |m| std.debug.assert(std.mem.indexOfScalar(u8, "PSRLTBD", m[1][0]) != null);
}

const Op = struct { header: Header, payload: []const u8 };

const Failure = error{ Mismatch, OutOfMemory };

/// One session of the engine and the host that answers it. Everything lives in the arena.
const World = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    settings: []const u8,
    engine: ?*Engine = null,
    /// Operations the engine waits for, in order.
    ops: std.ArrayList(Op) = .empty,
    durable: std.ArrayList([]const u8) = .empty,
    /// The reply the reads serve.
    body: []const u8 = "",
    /// The last model call's request.
    request: []const u8 = "",
    broken: ?[]const u8 = null,
    /// `input.blocked` events that name a steer and the hook's reason.
    blocked: u32 = 0,

    fn onOp(ctx: ?*anyopaque, header: *const Header, payload: []const u8) void {
        const w: *World = @ptrCast(@alignCast(ctx.?));
        w.op(header.*, payload) catch {
            w.broken = "out of memory";
        };
    }

    fn op(w: *World, header: Header, payload: []const u8) error{OutOfMemory}!void {
        if (header.kind == .cancel or header.kind == .close) {
            for (w.ops.items, 0..) |o, i| if (o.header.id == header.stream) {
                _ = w.ops.orderedRemove(i);
                return;
            };
            return;
        }
        const copy = try w.arena.dupe(u8, payload);
        if (header.kind == .fetch) w.request = copy;
        try w.ops.append(w.arena, .{ .header = header, .payload = copy });
    }

    fn onEmit(ctx: ?*anyopaque, event: []const u8) void {
        const w: *World = @ptrCast(@alignCast(ctx.?));
        if (std.mem.indexOf(u8, event, "\"type\":\"input.blocked\"") == null) return;
        const reason = std.mem.endsWith(u8, event, "\"reason\":\"BLOCK-REASON\"}}");
        w.blocked += @intFromBool(reason);
    }

    fn open(w: *World) Failure!void {
        std.debug.assert(w.engine == null);
        const sink: engine_mod.Sink = .{ .ctx = w, .op = onOp, .emit = onEmit };
        const e = Engine.open(w.gpa, limits, sink) catch return error.OutOfMemory;
        w.engine = e;
        try w.command(w.settings);
        if (w.durable.items.len == 0) return;
        var out: std.Io.Writer.Allocating = .init(w.arena);
        write(&out.writer, w.durable.items) catch return error.OutOfMemory;
        try w.command(out.written());
        try w.settle();
    }

    fn write(out: *std.Io.Writer, entries: []const []const u8) std.Io.Writer.Error!void {
        try out.writeAll("{\"type\":\"resume\",\"entries\":[");
        for (entries, 0..) |entry, i| {
            try out.writeAll(if (i == 0) "\"" else ",\"");
            try std.base64.standard.Encoder.encodeWriter(out, entry);
            try out.writeByte('"');
        }
        try out.writeAll("]}");
    }

    fn close(w: *World) void {
        if (w.engine) |e| e.close();
        w.engine = null;
        w.ops.clearRetainingCapacity();
    }

    fn command(w: *World, text: []const u8) Failure!void {
        w.engine.?.command(text) catch |err| {
            std.debug.print("command {s} refused: {t}\n", .{ text[0..@min(text.len, 80)], err });
            return error.Mismatch;
        };
    }

    /// Answers what no step of the model stands for: records, reads and holds.
    fn settle(w: *World) Failure!void {
        for (0..10_000) |_| {
            _ = w.engine.?.poll();
            const at = for (w.ops.items, 0..) |o, i| switch (o.header.kind) {
                .store, .read, .hold => break i,
                else => {},
            } else return;
            const o = w.ops.orderedRemove(at);
            const bytes = switch (o.header.kind) {
                .store => stored: {
                    try w.durable.append(w.arena, o.payload);
                    break :stored "";
                },
                .read => piece: {
                    const n = @min(w.body.len, o.header.limit);
                    defer w.body = w.body[n..];
                    break :piece w.body[0..n];
                },
                else => "",
            };
            try w.complete(o.header.id, 0, bytes);
        }
        w.broken = "the engine never settles";
    }

    fn complete(w: *World, id: u64, status: u32, bytes: []const u8) Failure!void {
        w.engine.?.complete(id, status, bytes) catch |err| {
            std.debug.print("answer to op {d} failed: {t}\n", .{ id, err });
            return error.Mismatch;
        };
    }

    /// Answers the open operation that `want` names, as `writeOp` prints it.
    fn answer(w: *World, want: []const u8, status: u32, bytes: []const u8) Failure!void {
        for (w.ops.items, 0..) |o, i| {
            var buffer: [80]u8 = undefined;
            if (!std.mem.eql(u8, name(&buffer, o), want)) continue;
            _ = w.ops.orderedRemove(i);
            try w.complete(o.header.id, status, bytes);
            return w.settle();
        }
        std.debug.print("the engine does not wait for {s}\n", .{want});
        return error.Mismatch;
    }
};

/// An open operation as the lab compares it: `fetch`, `hook Stop`, or `tool 1` for call 1.
fn name(buffer: []u8, o: Op) []const u8 {
    const call: u8 = if (std.mem.indexOf(u8, o.payload, "toolu_")) |at| o.payload[at + 6] else '-';
    const event = "\"hook_event_name\":\"";
    const text = switch (o.header.kind) {
        .hook => hook: {
            const at = std.mem.indexOf(u8, o.payload, event).? + event.len;
            const end = std.mem.indexOfScalarPos(u8, o.payload, at, '"').?;
            break :hook std.fmt.bufPrint(buffer, "{s} {c}", .{ o.payload[at..end], call });
        },
        .fetch => return "fetch",
        else => std.fmt.bufPrint(buffer, "{t} {c}", .{ o.header.kind, call }),
    };
    return text catch unreachable;
}

/// The model's label split into its name and arguments, such as `PreHook`, `1` and `deny`.
const Action = struct { name: []const u8, args: [2][]const u8 };

fn parse(label: []const u8) Action {
    const paren = std.mem.indexOfScalar(u8, label, '(') orelse
        return .{ .name = label, .args = .{ "", "" } };
    var action: Action = .{ .name = label[0..paren], .args = .{ "", "" } };
    var parts = std.mem.splitScalar(u8, label[paren + 1 .. label.len - 1], ',');
    for (&action.args) |*arg| arg.* = std.mem.trim(u8, parts.next() orelse break, "\\\"");
    return action;
}

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Plays one model action through the engine.
fn play(w: *World, label: []const u8, from: graph.Node) Failure!void {
    const a = parse(label);
    if (is(a.name, "Done")) return;
    if (is(a.name, "Cancel")) {
        try w.command("{\"type\":\"cancel\"}");
        return w.settle();
    }
    if (is(a.name, "Crash")) {
        w.close();
        return w.open();
    }
    if (is(a.name, "Prompt")) {
        const text = try w.arena.print(
            "{{\"type\":\"send\",\"request_id\":\"r{d}\",\"text\":\"PROMPT\"}}",
            .{from.int("turn") + 1},
        );
        try w.command(text);
        return w.settle();
    }
    if (is(a.name, "Steer")) {
        const text = try w.arena.print(
            "{{\"type\":\"send\",\"request_id\":\"s{d}\",\"text\":\"STEERED\",\"steer\":true}}",
            .{from.int("sent") + 1},
        );
        try w.command(text);
        return w.settle();
    }
    if (is(a.name, "Reply")) {
        w.body = try reply(w.arena, a.args[0][0] - '0');
        return w.answer("fetch", 200, "");
    }
    if (is(a.name, "Permit")) return w.answer(
        try w.arena.print("permit {s}", .{a.args[0]}),
        @intFromBool(is(a.args[1], "FALSE")),
        "",
    );
    if (is(a.name, "Ran")) {
        const ok = is(a.args[1], "TRUE");
        const text = if (ok) "RESULT-OK" else "RESULT-ERROR";
        return w.answer(try w.arena.print("tool {s}", .{a.args[0]}), @intFromBool(!ok), text);
    }
    try hook(w, a);
}

fn hook(w: *World, a: Action) Failure!void {
    const session = is(a.name, "Session") or is(a.name, "Resume");
    const submit = is(a.name, "Submit") or is(a.name, "SteerHook");
    const event = if (session) "SessionStart -" else if (submit)
        "UserPromptSubmit -"
    else if (is(a.name, "Stop"))
        "Stop -"
    else
        try w.arena.print("{s} {s}", .{
            if (is(a.name, "PreHook")) "PreToolUse" else "PostToolUse", a.args[0],
        });
    const says = if (a.args[1].len > 0) a.args[1] else a.args[0];
    if (is(says, "fail")) return w.answer(event, 1, "the hook process died");
    if (is(says, "none")) return w.answer(event, 0, "[]");
    const fields = if (is(says, "context")) try w.arena.print("\"additionalContext\":\"{s}\"", .{
        if (session) "SESSION-CONTEXT" else if (submit)
            "SUBMIT-CONTEXT"
        else if (is(a.name, "PreHook")) "LEAD-CONTEXT" else "TAIL-CONTEXT",
    }) else if (is(says, "input"))
        "\"updatedInput\":{\"command\":\"REWRITTEN\"}"
    else if (is(says, "output"))
        "\"updatedToolOutput\":\"RESULT-OUTPUT\""
    else if (is(says, "block")) {
        // The app learns of a blocked steer from its event alone, since the request has ended.
        const blocked = w.blocked + @intFromBool(is(a.name, "SteerHook"));
        try w.answer(event, 0, try w.arena.print(
            "[{{\"decision\":\"block\",\"reason\":\"{s}\"}}]",
            .{if (is(a.name, "Stop")) "STOP-REASON" else "BLOCK-REASON"},
        ));
        if (w.blocked == blocked) return;
        std.debug.print("{d} input.blocked events, not {d}\n", .{ w.blocked, blocked });
        return error.Mismatch;
    } else try w.arena.print(
        "\"permissionDecision\":\"{s}\",\"permissionDecisionReason\":\"DENY-REASON\"",
        .{says},
    );
    const short = event[0..std.mem.indexOfScalar(u8, event, ' ').?];
    try w.answer(event, 0, try w.arena.print(
        "[{{\"hookSpecificOutput\":{{\"hookEventName\":\"{s}\",{s}}}}}]",
        .{ short, fields },
    ));
}

/// A Messages stream with `calls` calls of `Bash`, or the text that ends a turn.
fn reply(arena: std.mem.Allocator, calls: u8) error{OutOfMemory}![]const u8 {
    std.debug.assert(calls <= 9);
    var out: std.Io.Writer.Allocating = .init(arena);
    stream(&out.writer, calls) catch return error.OutOfMemory;
    return out.written();
}

fn stream(o: *std.Io.Writer, calls: u8) std.Io.Writer.Error!void {
    try o.writeAll("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":" ++
        "\"msg_lab\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\"," ++
        "\"content\":[],\"stop_reason\":null,\"stop_sequence\":null," ++
        "\"usage\":{\"input_tokens\":40,\"output_tokens\":1}}}\n\n");
    for (0..@max(1, calls)) |i| {
        const start = "event: content_block_start\ndata: {{\"type\":\"content_block_start\"," ++
            "\"index\":{d},\"content_block\":{{";
        const delta = "event: content_block_delta\ndata: {{\"type\":\"content_block_delta\"," ++
            "\"index\":{d},\"delta\":{{";
        if (calls == 0) {
            try o.print(start ++ "\"type\":\"text\",\"text\":\"\"}}}}\n\n", .{i});
            try o.print(delta ++ "\"type\":\"text_delta\",\"text\":\"REPLY-TEXT\"}}}}\n\n", .{i});
        } else {
            try o.print(start ++ "\"type\":\"tool_use\",\"id\":\"toolu_{d}\"," ++
                "\"name\":\"Bash\",\"input\":{{}}}}}}\n\n", .{ i, i + 1 });
            try o.print(delta ++ "\"type\":\"input_json_delta\"," ++
                "\"partial_json\":\"{{\\\"command\\\": \\\"echo hi\\\"}}\"}}}}\n\n", .{i});
        }
        try o.print("event: content_block_stop\ndata: {{\"type\":\"content_block_stop\"," ++
            "\"index\":{d}}}\n\n", .{i});
    }
    try o.print("event: message_delta\ndata: {{\"type\":\"message_delta\",\"delta\":" ++
        "{{\"stop_reason\":\"{s}\",\"stop_sequence\":null}},\"usage\":{{\"output_tokens\":12}}}}" ++
        "\n\nevent: message_stop\ndata: {{\"type\":\"message_stop\"}}\n\n", .{
        if (calls > 0) "tool_use" else "end_turn",
    });
}

/// Compares the engine with the model's state, and returns what differs.
fn differs(w: *World, node: graph.Node) error{OutOfMemory}!?[]const u8 {
    if (w.broken) |why| return why;
    const ph = node.get("ph");
    // The run waits for a prompt's hooks with its round done.
    const asks = is(ph, "steer") or is(ph, "resume");
    if (asks != (w.engine.?.asked_len > 0)) return "whether a steer's hooks answer";
    if (is(ph, "idle") != (w.engine.?.phase == .idle)) return "whether the turn goes on";
    var want: std.ArrayList([]const u8) = .empty;
    if (is(ph, "session") or is(ph, "resume")) try want.append(w.arena, "SessionStart -");
    if (is(ph, "prompt") or is(ph, "steer")) try want.append(w.arena, "UserPromptSubmit -");
    if (is(ph, "stop")) try want.append(w.arena, "Stop -");
    if (is(ph, "call")) try want.append(w.arena, "fetch");
    for (0..graph.tupleLen(node.get("st"))) |i| {
        const st = graph.element(node.get("st"), i);
        const kind = if (is(st, "pre")) "PreToolUse" else if (is(st, "post")) "PostToolUse" else if (is(
            st,
            "permit",
        )) "permit" else if (is(st, "run")) "tool" else continue;
        try want.append(w.arena, try w.arena.print("{s} {d}", .{ kind, i + 1 }));
    }
    if (want.items.len != w.ops.items.len) return "how many operations are open";
    for (w.ops.items) |o| {
        var buffer: [80]u8 = undefined;
        const open = name(&buffer, o);
        for (want.items) |x| {
            if (is(x, open)) break;
        } else return "which operations are open";
        if (payloadDiffers(o, node)) |why| return why;
    }
    return if (is(ph, "call")) requestDiffers(w, node) else null;
}

/// The input a call runs with, and what a Stop hook reads of the blocks before it.
fn payloadDiffers(o: Op, node: graph.Node) ?[]const u8 {
    if (o.header.kind == .tool) {
        const call = std.mem.indexOf(u8, o.payload, "toolu_").? + 6;
        const verdict = graph.element(node.get("verdict"), o.payload[call] - '1');
        const rewritten = std.mem.indexOf(u8, o.payload, "REWRITTEN") != null;
        if (rewritten != is(verdict, "input")) return "the input a call runs with";
    }
    if (o.header.kind == .hook and is(node.get("ph"), "stop")) {
        const active = std.mem.indexOf(u8, o.payload, "\"stop_hook_active\":true") != null;
        if (active != (node.int("blocks") > 0)) return "stop_hook_active";
    }
    return null;
}

/// The request holds the model's texts, in its order.
fn requestDiffers(w: *World, node: graph.Node) error{OutOfMemory}!?[]const u8 {
    var found: std.ArrayList(u8) = .empty;
    try found.appendSlice(w.arena, "<<");
    const messages = std.mem.indexOf(u8, w.request, "\"messages\":").?;
    var at = messages;
    while (at < w.request.len) {
        at = std.mem.indexOfAnyPos(u8, w.request, at, "PSRLTBD") orelse break;
        const rest = w.request[at..];
        const mark = for (marks) |m| {
            if (std.mem.startsWith(u8, rest, m[1])) break m;
        } else {
            at += 1;
            continue;
        };
        if (found.items.len > 2) try found.append(w.arena, ',');
        try found.print(w.arena, "\\\"{s}\\\"", .{mark[0]});
        at += mark[1].len;
    }
    try found.appendSlice(w.arena, ">>");
    const expected = try sent(w.arena, node.get("hist"));
    if (is(found.items, expected)) return null;
    return try w.arena.print("the texts of the request: {s}, not {s}", .{ found.items, expected });
}

/// The model's history as a request holds it. The API takes no user message after a system one, so
/// between two replies the user messages come first.
fn sent(arena: std.mem.Allocator, hist: []const u8) error{OutOfMemory}![]const u8 {
    const systems = [_][]const u8{ "session", "context", "lead", "tail", "again" };
    const results = [_][]const u8{ "ok", "output", "error", "deny", "refuse", "cut", "unknown" };
    var out: std.ArrayList(u8) = .empty;
    var held: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "<<");
    // TLC spaces a tuple, and breaks a long one over several lines.
    var items = std.mem.tokenizeAny(u8, hist, "<>, \\\"\n");
    var last: []const u8 = "";
    while (items.next()) |item| : (last = item) {
        // A reply's calls are no item, so the first result after another text shows one.
        if (is(item, "text") or (among(&results, item) and !among(&results, last))) {
            try out.appendSlice(arena, held.items);
            held.clearRetainingCapacity();
        }
        const list = if (among(&systems, item)) &held else &out;
        try list.print(arena, "\\\"{s}\\\",", .{item});
    }
    try out.appendSlice(arena, held.items);
    if (out.items.len > 2) out.items.len -= 1;
    try out.appendSlice(arena, ">>");
    return out.items;
}

fn among(names: []const []const u8, item: []const u8) bool {
    for (names) |n| if (is(n, item)) return true;
    return false;
}

/// The `settings` command of an initial state.
fn settings(arena: std.mem.Allocator, node: graph.Node) error{OutOfMemory}![]const u8 {
    var hooks: std.ArrayList(u8) = .empty;
    const events = [_][2][]const u8{
        .{ "session", "SessionStart" }, .{ "prompt", "UserPromptSubmit" },
        .{ "pre", "PreToolUse" },       .{ "post", "PostToolUse" },
        .{ "stop", "Stop" },
    };
    for (events) |event| {
        const quoted = try arena.print("\\\"{s}\\\"", .{event[0]});
        if (std.mem.indexOf(u8, node.get("on"), quoted) == null) continue;
        if (hooks.items.len > 0) try hooks.append(arena, ',');
        try hooks.print(arena, "\"{s}\"", .{event[1]});
    }
    return arena.print("{{\"type\":\"settings\",\"workdir\":\"/w\",\"date\":\"2026-12-25\"," ++
        "\"session_id\":\"s1\",\"journal\":true,\"parallel_tools\":{},\"permission_mode\":\"{s}\"," ++
        "\"model\":\"claude-opus-5-5\",\"hooks\":[{s}]}}", .{
        node.boolean("par"),
        if (node.boolean("ask")) "ask" else "bypass",
        hooks.items,
    });
}

fn replay(gpa: std.mem.Allocator, g: graph.Graph, path: []const usize) Failure!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    std.debug.assert(path.len > 0);
    const start = g.nodes[g.edges[path[0]].from];
    var w: World = .{ .gpa = gpa, .arena = arena, .settings = try settings(arena, start) };
    defer w.close();
    try w.open();
    for (path, 1..) |e, i| {
        const edge = g.edges[e];
        const why: ?[]const u8 = if (play(&w, edge.label, g.nodes[edge.from])) |_|
            try differs(&w, g.nodes[edge.to])
        else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Mismatch => "how the engine takes the step",
        };
        if (why) |text| return report(&w, g, path[0..i], text);
    }
}

fn report(w: *World, g: graph.Graph, path: []const usize, why: []const u8) Failure {
    std.debug.print("MISMATCH on {s}\n  after:", .{why});
    for (path) |e| std.debug.print(" {s}", .{g.edges[e].label});
    std.debug.print("\n  model:", .{});
    for (g.nodes[g.edges[path[path.len - 1]].to].vars) |v| std.debug.print(
        " {s}={s}",
        .{ v.name, v.value },
    );
    std.debug.print("\n  engine waits for:", .{});
    for (w.ops.items) |o| {
        var buffer: [80]u8 = undefined;
        std.debug.print(" [{s}]", .{name(&buffer, o)});
    }
    std.debug.print("\n", .{});
    return error.Mismatch;
}

/// The most steps of a session after the first new edge.
const most_steps = 60;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("usage: hooks_lab <graph.dot>\n", .{});
        std.process.exit(2);
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(512 << 20));
    const g = try graph.Graph.parse(arena, text);
    const seen = try arena.alloc(bool, g.edges.len);
    @memset(seen, false);
    var sessions: u32 = 0;
    var steps: u64 = 0;
    var path: std.ArrayList(usize) = .empty;
    for (g.edges, 0..) |edge, e| {
        if (seen[e]) continue;
        path.clearRetainingCapacity();
        try path.appendSlice(arena, try g.pathTo(arena, edge.from));
        try path.append(arena, e);
        var at = edge.to;
        for (0..most_steps) |_| {
            const next = for (g.outgoing[at]) |k| {
                if (!seen[k] and g.edges[k].to != at) break k;
            } else break;
            try path.append(arena, next);
            seen[next] = true;
            at = g.edges[next].to;
        }
        seen[e] = true;
        replay(init.gpa, g, path.items) catch std.process.exit(1);
        sessions += 1;
        steps += path.items.len;
    }
    std.debug.assert(sessions > 0);
    std.debug.print("conformance: {d} states, {d} edges walked by {d} sessions of {d} steps\n", .{
        g.nodes.len, g.edges.len, sessions, steps,
    });
}
