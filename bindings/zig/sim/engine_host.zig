//! The part of the engine simulation's host (`bindings/zig/sim/engine.zig`) that a session's settings
//! change: which hooks it has, whether tools ask for a permit, the output schema, the context
//! window, and the limits. It draws them once per seed, writes the hooks' answers, and holds what
//! the host answered, so it can check what the engine does next against it.
//!
//! Checks, each for one tool call by its id, across crashes and resumes:
//! - **Permit before run (T3, K3).** A call runs only once its PreToolUse hooks and its permit let
//!   it, and a permit goes out only when the hooks left the call to it.
//! - **Asked once (K4).** A call that ran is never asked about again, and neither is a denied one
//!   once a later model call went out.
//! - **Its own result.** The result a request holds for a call is that call's: the host's answer
//!   once the engine took it, and never one for a denied call.
//! - **Its own denial (K11).** The result a request holds for a denied call is the reason its hook
//!   or its permit gave.
//! - **Hooks around the turn (K1, L9).** SessionStart runs once per process and before any
//!   UserPromptSubmit, a blocked prompt reaches no model, and a turn completes only after its Stop
//!   hooks answered.
//! - **History only grows.** Without a compaction each request starts with the messages of the
//!   last one, across every crash. After the last reply the user messages come first, and the
//!   system messages follow them, so each of the two grows on its own there.
const std = @import("std");
const engine_mod = @import("engine");

const Host = @This();

/// What the hooks and the permit decided for a tool call.
const Verdict = enum { unasked, hook, permit, allowed, denied };

/// The engine's text for a denial without a reason.
const denied_text = "The user denied this tool call.";

const Call = struct {
    verdict: Verdict = .unasked,
    /// What the model reads for a denied call. Empty when a cancel denied it.
    denial: []const u8 = "",
    /// How many records the store held or had taken when the call was denied.
    denied_at: u32 = 0,
    ran: bool = false,
    /// A model call went out after the denial, so its intent holds the call's result.
    settled: bool = false,
    /// The engine took the host's ok answer in this process, past any PostToolUse hook.
    taken: bool = false,
};

const Events = struct {
    session_start: bool = false,
    user_prompt_submit: bool = false,
    pre_tool_use: bool = false,
    post_tool_use: bool = false,
    stop: bool = false,
};

arena: std.mem.Allocator,
/// Tools that change something ask for a permit.
ask: bool = false,
hooks: Events = .{},
schema: bool = false,
/// The window is small and replies report large usage, so compactions run.
compacts: bool = false,
/// The model is unknown, so the harness's prompt asks for each summary.
local: bool = false,
/// Some tool results pass the smaller `reply_bytes`.
large: bool = false,
parallel: bool = false,
eager: bool = false,
limits: engine_mod.Limits = .{},
calls: std.StringHashMapUnmanaged(Call) = .empty,
/// How many records the store holds or has taken.
records: u32 = 0,
/// Prompts whose UserPromptSubmit hook blocked them, by text.
blocked: std.StringHashMapUnmanaged(void) = .empty,
/// Prompts whose UserPromptSubmit hooks let them pass, by text.
passed: std.StringHashMapUnmanaged(void) = .empty,
/// SessionStart answered in this process.
session: bool = false,
/// The last hook or model call to answer was a Stop hook that let the turn end.
stop_ok: bool = false,
/// Stop hooks blocked this turn this many times. The log keeps the count, and a crash may lose the
/// last of them, so the engine counts no more than this (L10).
stops: u8 = 0,
/// A compaction started, as a recovery from an overflow may in any world.
compacted: bool = false,
/// The messages of the last request, hashed one by one.
messages: std.ArrayList(Sent) = .empty,
why: [320]u8 = undefined,

const Result = ?[]const u8;

pub fn init(arena: std.mem.Allocator, r: std.Random) Host {
    var host: Host = .{ .arena = arena, .parallel = r.boolean() };
    // One seed in 4 has the default settings.
    if (r.uintLessThan(u8, 4) == 0) return host;
    host.ask = r.uintLessThan(u8, 3) == 0;
    if (r.boolean()) host.hooks = .{
        .session_start = r.boolean(),
        .user_prompt_submit = r.boolean(),
        .pre_tool_use = r.boolean(),
        .post_tool_use = r.boolean(),
        .stop = r.uintLessThan(u8, 3) == 0,
    };
    host.schema = r.uintLessThan(u8, 4) == 0;
    host.compacts = r.uintLessThan(u8, 3) == 0;
    host.local = r.boolean();
    host.eager = r.uintLessThan(u8, 4) == 0;
    if (r.uintLessThan(u8, 4) == 0) {
        host.large = true;
        host.limits.reply_bytes = 900 + r.uintLessThan(u32, 1_200);
        host.limits.result_bytes = host.limits.reply_bytes;
    }
    if (r.uintLessThan(u8, 6) == 0) host.limits.model_calls = 1 + r.uintLessThan(u32, 4);
    if (r.uintLessThan(u8, 6) == 0) host.limits.queue = 1 + r.uintLessThan(u32, 3);
    if (r.uintLessThan(u8, 6) == 0) host.limits.tool_calls = 1 + r.uintLessThan(u32, 3);
    return host;
}

/// The session's `settings` command.
pub fn settings(host: *const Host, buf: []u8) []const u8 {
    var out: std.Io.Writer = .fixed(buf);
    write(host, &out) catch unreachable;
    return out.buffered();
}

fn write(host: *const Host, out: *std.Io.Writer) std.Io.Writer.Error!void {
    try out.print("{{\"type\":\"settings\",\"workdir\":\"/w\",\"date\":\"2026-11-21\"," ++
        "\"session_id\":\"s1\",\"journal\":true,\"parallel_tools\":{},\"eager_calls\":{}," ++
        "\"permission_mode\":\"{s}\",\"model\":\"{s}\"", .{
        host.parallel,
        host.eager,
        if (host.ask) "ask" else "bypass",
        if (host.local) "sim-model" else "claude-opus-5-5",
    });
    if (host.compacts) try out.writeAll(",\"context_window_tokens\":100000");
    if (host.schema) try out.writeAll(",\"output_schema\":{\"type\":\"object\",\"properties\":" ++
        "{\"n\":{\"type\":\"integer\"}},\"required\":[\"n\"]}");
    try out.writeAll(",\"hooks\":[");
    var first = true;
    inline for (.{
        .{ "session_start", "SessionStart" },
        .{ "user_prompt_submit", "UserPromptSubmit" },
        .{ "pre_tool_use", "PreToolUse" },
        .{ "post_tool_use", "PostToolUse" },
        .{ "stop", "Stop" },
    }) |event| if (@field(host.hooks, event[0])) {
        try out.print("{s}\"{s}\"", .{ if (first) "" else ",", event[1] });
        first = false;
    };
    try out.writeAll("]}");
}

fn fail(host: *Host, comptime fmt: []const u8, args: anytype) Result {
    return std.fmt.bufPrint(&host.why, fmt, args) catch "a failure too long to print";
}

fn call(host: *Host, id: []const u8) error{OutOfMemory}!*Call {
    const entry = try host.calls.getOrPut(host.arena, id);
    if (!entry.found_existing) {
        entry.key_ptr.* = try host.arena.dupe(u8, id);
        entry.value_ptr.* = .{};
    }
    return entry.value_ptr;
}

/// A tool or permit operation's payload.
const Named = struct { id: []const u8, name: []const u8 };

fn named(host: *Host, payload: []const u8) ?Named {
    return std.json.parseFromSliceLeaky(
        Named,
        host.arena,
        payload,
        .{ .ignore_unknown_fields = true },
    ) catch null;
}

/// Only a tool that changes something asks for a permit.
fn gated(host: *const Host, name: []const u8) bool {
    return host.ask and std.mem.eql(u8, name, "Bash");
}

/// K4: what the engine may still ask about a call.
fn askable(host: *Host, id: []const u8, c: *const Call) Result {
    if (c.ran) return host.fail("call {s} was asked about again after it ran (K4)", .{id});
    if (c.settled) return host.fail("call {s} was asked about again after a denial the model " ++
        "read (K4)", .{id});
    return null;
}

pub fn permitAsked(host: *Host, payload: []const u8) Result {
    const op = host.named(payload) orelse return "a permit payload is not JSON";
    const c = host.call(op.id) catch return "out of memory";
    if (host.askable(op.id, c)) |why| return why;
    if (!host.hooks.pre_tool_use and !host.gated(op.name))
        return host.fail("call {s} needs no permit (T3)", .{op.id});
    if (host.hooks.pre_tool_use and c.verdict != .permit)
        return host.fail("a permit for call {s} went out before its hook asked for one (K3)", .{op.id});
    c.verdict = .permit;
    return null;
}

/// The permit answered. A denial names its `reason`, or none for the engine's own text.
pub fn permitAnswered(host: *Host, payload: []const u8, allowed: bool, reason: []const u8) void {
    const op = host.named(payload) orelse return;
    const c = host.call(op.id) catch return;
    c.verdict = if (allowed) .allowed else .denied;
    c.denial = if (allowed) "" else if (reason.len > 0) reason else denied_text;
    c.denied_at = host.records;
}

/// T3: the call goes out only once it was allowed.
pub fn ran(host: *Host, payload: []const u8) Result {
    const op = host.named(payload) orelse return "a tool payload is not JSON";
    const c = host.call(op.id) catch return "out of memory";
    if (std.mem.eql(u8, op.name, "StructuredOutput")) return "the host was asked for the output tool";
    const asked = host.hooks.pre_tool_use or host.gated(op.name);
    if (asked and c.verdict != .allowed) return host.fail(
        "call {s} ran with its verdict {t} (T3)",
        .{ op.id, c.verdict },
    );
    c.ran = true;
    return null;
}

/// The engine took an ok answer, and no PostToolUse hook stands before the result.
pub fn answered(host: *Host, payload: []const u8) void {
    // A result past the limit fails the turn, which leaves the call's text open.
    if (host.hooks.post_tool_use or host.large) return;
    const op = host.named(payload) orelse return;
    const c = host.call(op.id) catch return;
    c.taken = true;
}

const Hook = struct {
    hook_event_name: []const u8,
    tool_name: []const u8 = "",
    tool_use_id: []const u8 = "",
    prompt: []const u8 = "",
};

fn hook(host: *Host, payload: []const u8) ?Hook {
    return std.json.parseFromSliceLeaky(
        Hook,
        host.arena,
        payload,
        .{ .ignore_unknown_fields = true },
    ) catch null;
}

fn is(h: Hook, event: []const u8) bool {
    return std.mem.eql(u8, h.hook_event_name, event);
}

pub fn hookAsked(host: *Host, payload: []const u8) Result {
    const h = host.hook(payload) orelse return "a hook payload is not JSON";
    if (is(h, "SessionStart")) return if (!host.hooks.session_start)
        "a hook the host does not have went out"
    else if (host.session) "SessionStart ran twice in one process (K1)" else null;
    if (is(h, "UserPromptSubmit")) {
        if (host.hooks.session_start and !host.session)
            return "UserPromptSubmit ran before SessionStart answered (K1)";
        _ = host.blocked.remove(h.prompt);
        return if (host.hooks.user_prompt_submit) null else "a hook the host does not have went out";
    }
    if (is(h, "Stop")) return if (host.hooks.stop) null else "a hook the host does not have went out";
    const c = host.call(h.tool_use_id) catch return "out of memory";
    if (is(h, "PostToolUse")) {
        if (!host.hooks.post_tool_use) return "a hook the host does not have went out";
        return if (c.ran) null else host.fail("PostToolUse ran for call {s}, which did not", .{h.tool_use_id});
    }
    if (!host.hooks.pre_tool_use) return "a hook the host does not have went out";
    if (host.askable(h.tool_use_id, c)) |why| return why;
    c.verdict = .hook;
    return null;
}

pub const Answer = struct { status: u32 = 0, bytes: []const u8 };

/// Answers a hook. `calm` lets the turn go on, as a draining world's hooks do.
pub fn answer(host: *Host, r: std.Random, payload: []const u8, calm: bool) Answer {
    const h = host.hook(payload).?;
    if (is(h, "SessionStart")) {
        host.session = true;
        return plain(r, calm, "[{\"hookSpecificOutput\":{\"hookEventName\":\"SessionStart\"," ++
            "\"additionalContext\":\"session context\"}}]");
    }
    if (is(h, "UserPromptSubmit")) {
        if (!calm and r.uintLessThan(u8, 5) == 0) {
            const text = host.arena.dupe(u8, h.prompt) catch return .{ .bytes = "[]" };
            host.blocked.put(host.arena, text, {}) catch return .{ .bytes = "[]" };
            return .{ .bytes = "[{\"decision\":\"block\",\"reason\":\"blocked by the sim\"}]" };
        }
        const text = host.arena.dupe(u8, h.prompt) catch return .{ .bytes = "[]" };
        host.passed.put(host.arena, text, {}) catch return .{ .bytes = "[]" };
        return plain(r, calm, "[{\"hookSpecificOutput\":{\"hookEventName\":\"UserPromptSubmit\"," ++
            "\"additionalContext\":\"prompt context\"}}]");
    }
    if (is(h, "Stop")) {
        const blocks = !calm and r.uintLessThan(u8, 3) != 0;
        host.stops += @intFromBool(blocks);
        // L10: the block past the cap of 8 completes the turn.
        host.stop_ok = !blocks or host.stops > 8;
        return if (blocks)
            .{ .bytes = "[{\"decision\":\"block\",\"reason\":\"keep going\"}]" }
        else
            plain(r, calm, "[{\"decision\":\"approve\"}]");
    }
    if (is(h, "PostToolUse")) return host.post(r, h, calm);
    return host.pre(r, h, calm);
}

/// No hook spoke, one gave `context`, the hooks failed, or their answer is not JSON.
fn plain(r: std.Random, calm: bool, context: []const u8) Answer {
    return switch (if (calm) 0 else r.uintLessThan(u8, 6)) {
        0, 1 => .{ .bytes = "[]" },
        2 => .{ .status = 1, .bytes = "the hook process died" },
        3 => .{ .bytes = "not json" },
        else => .{ .bytes = context },
    };
}

fn post(host: *Host, r: std.Random, h: Hook, calm: bool) Answer {
    const c = host.call(h.tool_use_id) catch return .{ .bytes = "[]" };
    c.taken = !host.large;
    if (calm or r.uintLessThan(u8, 3) != 0) return plain(r, calm, "[{\"hookSpecificOutput\":{" ++
        "\"hookEventName\":\"PostToolUse\",\"additionalContext\":\"tool context\"}}]");
    if (r.boolean()) return .{ .bytes = "[{\"decision\":\"block\",\"reason\":\"look again\"}]" };
    const text = host.arena.print("[{{\"hookSpecificOutput\":{{\"hookEventName\":" ++
        "\"PostToolUse\",\"updatedToolOutput\":\"replaced output of call {s}\"}}}}]", .{h.tool_use_id}) catch
        return .{ .bytes = "[]" };
    return .{ .bytes = text };
}

fn pre(host: *Host, r: std.Random, h: Hook, calm: bool) Answer {
    const c = host.call(h.tool_use_id) catch return .{ .bytes = "[]" };
    // What the call meets when its hooks have no say.
    const proceed: Verdict = if (host.gated(h.tool_name)) .permit else .allowed;
    const open = "[{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",";
    const roll = if (calm) 0 else r.uintLessThan(u8, 10);
    c.verdict = switch (roll) {
        0...3, 8 => proceed,
        4 => .allowed,
        5 => if (host.ask) .permit else .denied,
        9 => .allowed,
        else => .denied,
    };
    c.denied_at = host.records;
    c.denial = if (c.verdict != .denied) "" else switch (roll) {
        5 => denied_text,
        6 => "denied by the hook",
        else => "PreToolUse",
    };
    return switch (roll) {
        0...3 => plain(r, calm, open ++ "\"additionalContext\":\"call context\"}}]"),
        4 => .{ .bytes = open ++ "\"permissionDecision\":\"allow\"}},{}]" },
        5 => .{ .bytes = open ++ "\"permissionDecision\":\"ask\"}},{\"decision\":\"approve\"}]" },
        6 => .{ .bytes = "[{\"decision\":\"block\",\"reason\":\"denied by the hook\"}]" },
        // The strictest answer wins, whatever its place.
        7 => .{ .bytes = open ++ "\"permissionDecision\":\"allow\"}},{\"decision\":\"block\"}]" },
        8 => .{ .bytes = open ++ "\"updatedInput\":{\"command\":\"echo rewritten\"}}}]" },
        else => .{ .bytes = open ++ "\"permissionDecision\":\"allow\",\"updatedInput\":" ++
            "{\"command\":\"echo allowed\"}}}]" },
    };
}

/// A model call goes out: the results of every denied call are in its history.
pub fn fetched(host: *Host) Result {
    host.stop_ok = false;
    var it = host.calls.iterator();
    while (it.next()) |entry| {
        const c = entry.value_ptr;
        // An eager call goes out beside its intent, so a crash may still forget the denial.
        if (c.verdict == .denied and !host.eager) c.settled = true;
        if (c.verdict == .hook or c.verdict == .permit) return host.fail(
            "a model call went out while call {s} waits for its verdict",
            .{entry.key_ptr.*},
        );
    }
    return null;
}

/// A new process holds the session, from the store's records.
pub fn opened(host: *Host, durable: []const []const u8) void {
    host.session = false;
    host.stop_ok = false;
    host.records = @intCast(durable.len);
    var it = host.calls.iterator();
    while (it.next()) |entry| {
        const c = entry.value_ptr;
        c.taken = false;
        if (c.verdict == .hook or c.verdict == .permit) c.verdict = .unasked;
        // The crash took every record that held the denial, so the engine may ask again.
        if (c.verdict == .denied and !c.settled and !holdsDenial(durable, entry.key_ptr.*, c.*))
            c.verdict = .unasked;
    }
}

/// Whether `durable` has a record that must show that call `id` was denied: a later model call or
/// summary, the record of a cancel, or the intent of a later call of its reply.
fn holdsDenial(durable: []const []const u8, id: []const u8, c: Call) bool {
    const number = numberOf(id) orelse return false;
    for (durable[@min(c.denied_at, durable.len)..]) |record| switch (record[12]) {
        0 => switch (record[13]) {
            0, 3 => return true,
            1, 2 => if (numberOf(record[16..])) |later| if (later > number) return true,
            else => {},
        },
        // The record of a cancel must list the denial, whether it does or not.
        5 => return true,
        else => {},
    };
    return false;
}

/// N of the first `toolu_N` in `text`. The sim numbers calls in the order it writes them.
fn numberOf(text: []const u8) ?u32 {
    const label = "toolu_";
    const at = (std.mem.indexOf(u8, text, label) orelse return null) + label.len;
    var end = at;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return std.fmt.parseInt(u32, text[at..end], 10) catch null;
}

/// The run was cancelled or failed: a call that waits for its verdict never gets one.
fn ended(host: *Host) void {
    host.stops = 0;
    var it = host.calls.valueIterator();
    while (it.next()) |c| if (c.verdict == .hook or c.verdict == .permit) {
        c.verdict = .denied;
        c.denial = "";
    };
}

pub fn emitted(host: *Host, name: []const u8, payload: std.json.Value) Result {
    if (std.mem.eql(u8, name, "model.compaction.started")) host.compacted = true;
    if (std.mem.eql(u8, name, "run.failed")) {
        host.ended();
        const text = payload.object.get("error") orelse return null;
        const message = text.object.get("message") orelse return null;
        // J6: a resumed turn makes the steps its log holds.
        for ([_][]const u8{ "for other input", "the engine cannot read" }) |bad|
            if (std.mem.indexOf(u8, message.string, bad) != null)
                return host.fail("a resumed turn diverged: {s} (J6)", .{message.string});
    }
    if (!std.mem.eql(u8, name, "run.completed")) return null;
    if (host.hooks.stop and !host.stop_ok) return "a turn completed before its Stop hooks answered (L9)";
    host.stops = 0;
    if (payload.object.get("output") != null and !host.schema) return "a turn without a schema has an output";
    return null;
}

/// K2: UserPromptSubmit hooks answer for each prompt that reaches a model, a steered one too.
fn unasked(host: *Host, block: std.json.ObjectMap) Result {
    if (!host.hooks.user_prompt_submit) return null;
    const text = block.get("text") orelse return null;
    if (text != .string or !std.mem.startsWith(u8, text.string, "prompt ")) return null;
    if (host.passed.contains(text.string)) return null;
    return host.fail("no UserPromptSubmit hook answered for \"{s}\" (K2)", .{text.string});
}

/// Checks the messages of a model call's request against what the host answered.
pub fn request(host: *Host, arena: std.mem.Allocator, body: []const u8) error{OutOfMemory}!Result {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch
        return "a request body is not JSON";
    const list = parsed.object.get("messages") orelse return "a request has no messages";
    var sent: std.ArrayList(Sent) = .empty;
    for (list.array.items) |message| {
        const content = message.object.get("content") orelse continue;
        if (content == .array) for (content.array.items) |*block| {
            if (block.* != .object) continue;
            // The harness moves its cache markers along the messages.
            _ = block.object.orderedRemove("cache_control");
            if (host.resultOf(block.object)) |why| return why;
            if (host.unasked(block.object)) |why| return why;
        };
        const text = try std.json.Stringify.valueAlloc(arena, message, .{});
        var blocked = host.blocked.keyIterator();
        while (blocked.next()) |prompt| if (std.mem.indexOf(u8, text, prompt.*) != null)
            return host.fail("the blocked \"{s}\" reached the model (K2)", .{prompt.*});
        const role = message.object.get("role") orelse return "a message has no role";
        try sent.append(arena, .{
            .role = std.meta.stringToEnum(Sent.Role, role.string) orelse return "a message has a wrong role",
            .hash = std.hash.Wyhash.hash(0, text),
        });
    }
    // An eager call goes out beside its intent, so a crash may lose both.
    if (host.compacts or host.compacted or host.eager) return null;
    if (!grown(host.messages.items, sent.items)) return host.fail(
        "a request of {d} messages does not go on from the last one's {d}",
        .{ sent.items.len, host.messages.items.len },
    );
    host.messages.clearRetainingCapacity();
    try host.messages.appendSlice(host.arena, sent.items);
    return null;
}

/// A message of a request, by its role and its hash.
const Sent = struct {
    const Role = enum { user, assistant, system };
    role: Role,
    hash: u64,
};

/// Whether `now` holds the messages of `before` and goes on from them.
fn grown(before: []const Sent, now: []const Sent) bool {
    var closed = before.len;
    while (closed > 0 and before[closed - 1].role != .assistant) closed -= 1;
    if (now.len < before.len) return false;
    for (before[0..closed], now[0..closed]) |a, b| if (a.hash != b.hash) return false;
    for ([_]Sent.Role{ .user, .system }) |role| {
        var at = closed;
        for (before[closed..]) |old| if (old.role == role) {
            while (at < now.len and now[at].role != role) at += 1;
            if (at == now.len or now[at].hash != old.hash) return false;
            at += 1;
        };
    }
    return true;
}

/// One content block: a tool result is its call's own.
fn resultOf(host: *Host, b: std.json.ObjectMap) Result {
    const kind = b.get("type") orelse return null;
    if (!std.mem.eql(u8, kind.string, "tool_result")) return null;
    const id = b.get("tool_use_id").?.string;
    const content = b.get("content") orelse return null;
    const text = if (content == .string) content.string else return null;
    const c = host.calls.get(id) orelse return null;
    // A small limit can leave no room for the reason, which fails the turn. The next request then
    // reads that the call has no message.
    const no_room = host.large and std.mem.indexOf(u8, text, "no message") != null;
    if (c.verdict == .denied and !no_room and std.mem.indexOf(u8, text, c.denial) == null)
        return host.fail("the denied call {s} reads {s} (K11)", .{ id, text[0..@min(80, text.len)] });
    const mark = "output of call ";
    const at = std.mem.indexOf(u8, text, mark) orelse {
        if (c.taken and !std.mem.startsWith(u8, text, "xxx"))
            return host.fail("the result of call {s} is lost: {s}", .{ id, text[0..@min(80, text.len)] });
        return null;
    };
    const rest = text[at + mark.len ..];
    const end = std.mem.indexOfAny(u8, rest, " \n") orelse rest.len;
    if (!std.mem.eql(u8, rest[0..end], id))
        return host.fail("call {s} has the result of call {s}", .{ id, rest[0..end] });
    if (c.verdict == .denied) return host.fail("the denied call {s} has a result (T3)", .{id});
    return null;
}

/// What the host did, counted by the phase the engine stood in.
pub const Act = enum { cancel, steer, send, notice, yield, compact, @"switch", edit, move, crash, late, twice };

pub const Coverage = struct {
    const Phases = enum { idle, queued, fetching, streaming, retrying, holding, hooking, selecting, tools, journaling, closing };

    cells: [@typeInfo(Phases).@"enum".field_names.len][@typeInfo(Act).@"enum".field_names.len]u32 =
        @splat(@splat(0)),

    pub fn add(c: *Coverage, phase: []const u8, act: Act) void {
        const p = std.meta.stringToEnum(Phases, phase).?;
        c.cells[@backingInt(p)][@backingInt(act)] += 1;
    }

    /// The first pair of phase and act no seed reached, among those a host can reach.
    pub fn missing(c: *const Coverage) ?struct { []const u8, []const u8 } {
        for (@typeInfo(Phases).@"enum".field_names, 0..) |phase, p| {
            // A run is `queued` only until the poll after its start, and no session names hands.
            if (p == @backingInt(Phases.queued) or p == @backingInt(Phases.selecting)) continue;
            for (@typeInfo(Act).@"enum".field_names, 0..) |act, a| {
                if (c.cells[p][a] == 0) return .{ phase, act };
            }
        }
        return null;
    }

    pub fn print(c: *const Coverage) void {
        for (@typeInfo(Phases).@"enum".field_names, 0..) |phase, p| {
            std.debug.print("  {s:<10}", .{phase});
            for (@typeInfo(Act).@"enum".field_names, 0..) |act, a|
                std.debug.print(" {s} {d}", .{ act, c.cells[p][a] });
            std.debug.print("\n", .{});
        }
    }
};
