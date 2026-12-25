//! The Claude Code bridge: one `claude` process stands in for the Anthropic Messages API of a
//! session. A host writes each Messages request the engine sends to `request`, which tells it
//! whether to start a process and which lines to write to the process's stdin, and feeds each
//! line the process writes to `line`, which writes the response's server-sent events. It does no
//! I/O, reads no clock, and draws no entropy: the host owns the process, the clock, and the ids.
//!
//! Oracle: the Agent SDK's stream-json transport, as Claude Code 2.1.337 (`oracle.lock`) writes
//! it in the recordings of `tests/fixtures/claude-code`.
//!
//! - **Tools.** Built-in tools are off (`--tools=`). The request's tools are offered as one SDK MCP
//!   server, `zeptos`, declared in `initialize` with its tool list, so Claude Code names each
//!   `mcp__zeptos__<name>`. The prefix is dropped from every streamed `tool_use`, so the engine
//!   reads its own names.
//! - **Held calls.** Claude Code asks for each tool call as an `mcp_message` `tools/call` after
//!   the model's message. The call is held until the engine's next request carries the
//!   `tool_result` with the same `tool_use_id`, read from the call's
//!   `_meta["claudecode/toolUseId"]`. Versions before 2.1.302 sent no such field, and this bridge
//!   refuses them.
//! - **History.** Claude Code keeps its own transcript, so a request sends only what the process
//!   has not seen. Each message the process holds is kept as a hash of what the engine sends back
//!   for it. A request whose messages start with those hashes continues the process. One that
//!   does not, such as after compaction, starts a fresh transcript whose first message carries the
//!   earlier conversation as a checkpoint, in zeptos's own words.
//! - **System.** The request's `system` and its system-role messages become `--system-prompt`,
//!   since stream-json input carries only user messages.
//! - **Failures.** Claude Code retries its own API calls, so a failure it reports is answered with
//!   its status and `x-should-retry: false`, and the engine does not retry it again.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Value = std.json.Value;
const Wyhash = std.hash.Wyhash;

/// The MCP server that serves the engine's tools.
pub const server_name = "zeptos";
const prefix = "mcp__" ++ server_name ++ "__";

/// The oldest Claude Code whose `tools/call` names its `tool_use_id`.
pub const min_version = Version{ .major = 2, .minor = 1, .patch = 302 };

/// The flags of every process. `--exclude-dynamic-system-prompt-sections` keeps Claude Code from
/// adding an environment of its own to the engine's system prompt.
pub const base_args = [_][]const u8{
    "--output-format",
    "stream-json",
    "--verbose",
    "--input-format",
    "stream-json",
    "--include-partial-messages",
    "--tools=",
    "--allowedTools=" ++ prefix ++ "*",
    "--setting-sources=",
    "--strict-mcp-config",
    "--permission-mode=dontAsk",
    "--exclude-dynamic-system-prompt-sections",
    "--settings",
    "{\"disableAllHooks\":true}",
};

/// Variables every process gets: no project memory, compaction,
/// tool search, or fallbacks of Claude Code's own, and no traffic besides the model's.
pub const env = [_][2][]const u8{
    .{ "CLAUDE_CODE_DISABLE_AUTO_MEMORY", "1" },
    .{ "CLAUDE_CODE_DISABLE_CLAUDE_MDS", "1" },
    .{ "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1" },
    .{ "CLAUDE_CODE_DISABLE_NONSTREAMING_FALLBACK", "1" },
    .{ "CLAUDE_CODE_DISABLE_REFUSAL_FALLBACK", "1" },
    .{ "CLAUDE_CODE_ENTRYPOINT", "zeptos" },
    .{ "DISABLE_AUTO_COMPACT", "1" },
    .{ "DISABLE_TELEMETRY", "1" },
    .{ "ENABLE_TOOL_SEARCH", "false" },
    .{ "MAX_MCP_OUTPUT_TOKENS", "200000" },
};

/// Variables a process never inherits from the host. A key in the environment would make Claude
/// Code bill it in place of the login, and `CLAUDE_CODE_SIMPLE` skips the login.
pub const unset = [_][]const u8{
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "CLAUDE_CODE_EFFORT_LEVEL",
    "CLAUDE_CODE_SIMPLE",
    "CLAUDECODE",
    "MCP_TOOL_TIMEOUT",
};

pub const Error = error{ OutOfMemory, InvalidRequest };

pub const Version = struct {
    major: u32,
    minor: u32,
    patch: u32,

    /// Reads `2.1.337` or `2.1.337 (Claude Code)`. A suffix after the patch is ignored.
    pub fn parse(text: []const u8) ?Version {
        var parts = std.mem.tokenizeAny(u8, text, ". -+(");
        const major = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
        const minor = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
        const patch = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
        return .{ .major = major, .minor = minor, .patch = patch };
    }

    pub fn atLeast(v: Version, min: Version) bool {
        if (v.major != min.major) return v.major > min.major;
        if (v.minor != min.minor) return v.minor > min.minor;
        return v.patch >= min.patch;
    }
};

/// The parts of a Messages request the bridge reads. Slices point into the parsed request.
pub const Request = struct {
    model: []const u8,
    effort: ?[]const u8,
    /// `system` and the system-role messages, joined by blank lines.
    system: []const u8,
    tools: []const Value,
    /// A hash of everything a process is started with: model, effort, system, and tools.
    config: u64,
    /// The user and assistant messages, in order.
    messages: []const Message,
};

pub const Message = struct {
    role: Role,
    content: Value,
    hash: u64,
};

pub const Role = enum { user, assistant };

/// Reads a Messages request body. The values live in `arena`.
pub fn parseRequest(arena: Allocator, body: []const u8) Error!Request {
    const root = std.json.parseFromSliceLeaky(Value, arena, body, .{}) catch
        return error.InvalidRequest;
    if (root != .object) return error.InvalidRequest;
    const model = stringField(root, "model") orelse return error.InvalidRequest;
    const effort = if (field(root, "output_config")) |c| stringField(c, "effort") else null;

    var system: Writer.Allocating = .init(arena);
    if (field(root, "system")) |s| try appendText(&system, s);
    const raw = (field(root, "messages") orelse return error.InvalidRequest);
    if (raw != .array) return error.InvalidRequest;
    var messages: std.ArrayList(Message) = .empty;
    try messages.ensureTotalCapacity(arena, raw.array.items.len);
    for (raw.array.items) |m| {
        if (m != .object) return error.InvalidRequest;
        const role = stringField(m, "role") orelse return error.InvalidRequest;
        const content = field(m, "content") orelse return error.InvalidRequest;
        if (std.mem.eql(u8, role, "system")) {
            try appendText(&system, content);
            continue;
        }
        const r: Role = if (std.mem.eql(u8, role, "user"))
            .user
        else if (std.mem.eql(u8, role, "assistant"))
            .assistant
        else
            return error.InvalidRequest;
        messages.appendAssumeCapacity(.{
            .role = r,
            .content = content,
            .hash = hashMessage(r, content),
        });
    }

    const tools: []const Value = if (field(root, "tools")) |t| switch (t) {
        .array => |a| a.items,
        else => return error.InvalidRequest,
    } else &.{};

    var config = Wyhash.init(0);
    config.update(model);
    config.update(&.{0});
    config.update(effort orelse "");
    config.update(&.{0});
    config.update(system.written());
    config.update(&.{0});
    for (tools) |t| {
        const json = std.json.Stringify.valueAlloc(arena, t, .{}) catch return error.OutOfMemory;
        config.update(json);
        config.update(&.{0});
    }
    return .{
        .model = model,
        .effort = effort,
        .system = system.written(),
        .tools = tools,
        .config = config.final(),
        .messages = messages.items,
    };
}

fn appendText(w: *Writer.Allocating, value: Value) Error!void {
    switch (value) {
        .string => |s| try appendPart(w, s),
        .array => |a| for (a.items) |block| {
            if (stringField(block, "text")) |t| try appendPart(w, t);
        },
        else => return error.InvalidRequest,
    }
}

fn appendPart(w: *Writer.Allocating, text: []const u8) Error!void {
    if (text.len == 0) return;
    if (w.written().len > 0) w.writer.writeAll("\n\n") catch return error.OutOfMemory;
    w.writer.writeAll(text) catch return error.OutOfMemory;
}

/// The hash of a message as the engine sends it back: its text, tool calls, tool results, and
/// media, without thinking or cache marks, which the engine may move or drop between requests.
pub fn hashMessage(role: Role, content: Value) u64 {
    var h = Wyhash.init(0);
    h.update(@tagName(role));
    switch (content) {
        .string => |s| hashText(&h, s),
        .array => |a| for (a.items) |block| hashBlock(&h, block),
        else => {},
    }
    return h.final();
}

fn hashText(h: *Wyhash, text: []const u8) void {
    if (text.len == 0) return;
    h.update("t");
    h.update(text);
    h.update(&.{0});
}

fn hashBlock(h: *Wyhash, block: Value) void {
    const kind = stringField(block, "type") orelse return;
    if (std.mem.eql(u8, kind, "text")) return hashText(h, stringField(block, "text") orelse "");
    if (std.mem.eql(u8, kind, "tool_use")) {
        h.update("u");
        h.update(stringField(block, "id") orelse "");
        h.update(&.{0});
        return;
    }
    if (std.mem.eql(u8, kind, "tool_result")) {
        h.update("r");
        h.update(stringField(block, "tool_use_id") orelse "");
        h.update(&.{0});
        if (field(block, "content")) |c| switch (c) {
            .string => |s| hashText(h, s),
            .array => |a| for (a.items) |inner| hashBlock(h, inner),
            else => {},
        };
        return;
    }
    if (std.mem.eql(u8, kind, "image") or std.mem.eql(u8, kind, "document")) {
        h.update(kind);
        const source = field(block, "source") orelse return;
        h.update(stringField(source, "data") orelse stringField(source, "url") orelse "");
        h.update(&.{0});
    }
}

/// What a running process's response reports to its host.
pub const Event = enum {
    /// Nothing the host waits on changed.
    none,
    /// The response opened: return its head, status 200, and start its body.
    head,
    /// The response ended: its body has no more bytes after what was written.
    end,
    /// The response failed before it opened: return `Bridge.failure` as its head and body.
    failed,
};

/// A failure Claude Code reported, or that the bridge found.
pub const Failure = struct {
    status: u16 = 0,
    /// Owned by the bridge until the next failure.
    message: []const u8 = "",
    /// When the provider asked to wait, from the latest `rate_limit_event`, in Unix seconds.
    resets_at: ?i64 = null,

    /// Writes the error body the Messages API sends.
    pub fn writeBody(f: Failure, w: *Writer) Writer.Error!void {
        try w.writeAll("{\"type\":\"error\",\"error\":{\"type\":\"");
        try w.writeAll(errorType(f.status));
        try w.writeAll("\",\"message\":");
        try std.json.Stringify.encodeJsonString(f.message, .{}, w);
        try w.writeAll("}}");
    }
};

/// The Messages API error type of a status.
fn errorType(status: u16) []const u8 {
    return switch (status) {
        400 => "invalid_request_error",
        401 => "authentication_error",
        402 => "billing_error",
        403 => "permission_error",
        404 => "not_found_error",
        413 => "request_too_large",
        429 => "rate_limit_error",
        529 => "overloaded_error",
        else => "api_error",
    };
}

/// What the host does before writing `request`'s lines.
pub const Plan = struct {
    /// Stop the running process first.
    stop: bool = false,
    /// Start a process with these arguments after the program's name, in the request's arena.
    start: ?[]const []const u8 = null,
};

/// The lifecycle of the process the bridge drives.
pub const Phase = enum {
    /// No process runs.
    stopped,
    /// The process runs and no turn is in progress.
    idle,
    /// A turn runs and a response may be open.
    turn,
    /// The model asked for tools and the turn waits for the engine's results.
    holding,
    /// The bridge interrupted the turn and waits for its `result`.
    draining,
};

/// A `tools/call` waiting for its result.
const Call = struct {
    tool_use_id: []u8,
    request_id: []u8,
    rpc_id: i64,
};

/// A result the engine sent before Claude Code asked for it.
const Answer = struct {
    tool_use_id: []u8,
    /// The MCP `CallToolResult` as JSON.
    result: []u8,
};

/// One session's process: what it holds, the calls it waits on, and the open response.
pub const Bridge = struct {
    gpa: Allocator,
    /// The id of Claude Code's transcript, a UUID the host drew.
    session_id: [36]u8 = @splat('0'),
    /// The id of the latest user message, whose `result` ends the open response.
    message: [36]u8 = @splat('0'),
    /// A process ran on this transcript, so the next one resumes it.
    resumable: bool = false,
    config: u64 = 0,
    phase: Phase = .stopped,
    /// The hash of each message the process holds.
    known: std.ArrayList(u64) = .empty,
    held: std.ArrayList(Call) = .empty,
    answers: std.ArrayList(Answer) = .empty,
    /// The request id of the latest `initialize`, so its answer is recognized.
    initialize_id: u32 = 0,
    next_id: u32 = 0,
    response: Response = .{},
    failure: Failure = .{},

    pub const Response = struct {
        open: bool = false,
        head: bool = false,
        ended: bool = false,
        /// The hash of the assistant message as the engine will send it back.
        hash: Wyhash = Wyhash.init(0),
        /// The text block in progress wrote text, so it ends with a separator.
        text: bool = false,
        tool_use: bool = false,
    };

    pub fn init(gpa: Allocator) Bridge {
        return .{ .gpa = gpa };
    }

    pub fn deinit(b: *Bridge) void {
        b.clearCalls();
        b.known.deinit(b.gpa);
        b.held.deinit(b.gpa);
        b.answers.deinit(b.gpa);
        b.gpa.free(b.failure.message);
        b.* = undefined;
    }

    fn clearCalls(b: *Bridge) void {
        for (b.held.items) |c| {
            b.gpa.free(c.tool_use_id);
            b.gpa.free(c.request_id);
        }
        b.held.clearRetainingCapacity();
        for (b.answers.items) |a| {
            b.gpa.free(a.tool_use_id);
            b.gpa.free(a.result);
        }
        b.answers.clearRetainingCapacity();
        assert(b.held.items.len == 0);
        assert(b.answers.items.len == 0);
    }

    fn fail(b: *Bridge, status: u16, message: []const u8) Error!void {
        assert(status >= 400 and status <= 599);
        const copy = try b.gpa.dupe(u8, message);
        b.gpa.free(b.failure.message);
        b.failure = .{ .status = status, .message = copy, .resets_at = b.failure.resets_at };
    }

    /// Takes one Messages request, opens its response, and writes the lines for stdin. `fresh`
    /// holds two new UUIDs: the transcript's, used when the request starts a new transcript, and
    /// the id of the user message the request writes. With a failure the response is
    /// already failed, and the host answers with `failure` without starting a process.
    pub fn request(
        b: *Bridge,
        arena: Allocator,
        body: []const u8,
        fresh: [2][36]u8,
        stdin: *Writer,
    ) (Error || Writer.Error)!Plan {
        assert(!b.response.open);
        const req = parseRequest(arena, body) catch |err| switch (err) {
            error.InvalidRequest => {
                try b.fail(400, "Claude Code cannot read this request.");
                return .{};
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (req.messages.len == 0 or req.messages[req.messages.len - 1].role != .user) {
            try b.fail(400, "The request does not end with a user message.");
            return .{};
        }

        const extends = b.known.items.len <= req.messages.len and for (b.known.items, 0..) |h, i| {
            if (req.messages[i].hash != h) break false;
        } else true;
        const same = req.config == b.config and extends and b.known.items.len > 0;
        b.response = .{ .open = true };
        b.message = fresh[1];

        if (!same) return b.restart(arena, req, fresh[0], stdin);
        return b.extend(arena, req, stdin);
    }

    /// A fresh transcript: the process starts over and hears the whole conversation.
    fn restart(
        b: *Bridge,
        arena: Allocator,
        req: Request,
        session_id: [36]u8,
        stdin: *Writer,
    ) (Error || Writer.Error)!Plan {
        assert(b.response.open);
        assert(req.messages.len > 0);
        const stop = b.phase != .stopped;
        b.clearCalls();
        b.known.clearRetainingCapacity();
        b.session_id = session_id;
        b.config = req.config;
        // `args` names the new transcript with `--session-id` and marks it resumable.
        const plan: Plan = .{ .stop = stop, .start = try b.args(arena, req, false) };
        assert(b.resumable);
        try b.writeInitialize(stdin, req.tools);
        b.phase = .turn;
        try writeCatchUp(stdin, req.messages, &b.message);
        try b.remember(req.messages);
        return plan;
    }

    /// The transcript the process holds goes on with the request's new messages.
    fn extend(
        b: *Bridge,
        arena: Allocator,
        req: Request,
        stdin: *Writer,
    ) (Error || Writer.Error)!Plan {
        assert(b.response.open);
        assert(b.known.items.len > 0 and b.known.items.len <= req.messages.len);
        var plan: Plan = .{};
        if (b.phase == .stopped) {
            plan.start = try b.args(arena, req, b.resumable);
            try b.writeInitialize(stdin, req.tools);
            b.phase = .idle;
        }
        const tail = req.messages[b.known.items.len..];
        if (tail.len == 0) {
            try b.fail(400, "The request repeats the conversation without a new message.");
            b.response = .{};
            return plan;
        }

        var rest = tail;
        if (b.phase == .holding and rest[0].role == .user) {
            // The engine's results answer the held calls. Text beside them follows as a message.
            const leftover = try b.answer(arena, rest[0].content, stdin);
            rest = rest[1..];
            if (leftover.len > 0 or rest.len > 0) {
                var follow: std.ArrayList(Message) = .empty;
                if (leftover.len > 0) try follow.append(arena, .{
                    .role = .user,
                    .content = .{ .array = std.json.Array.fromOwnedSlice(arena, leftover) },
                    .hash = 0,
                });
                try follow.appendSlice(arena, rest);
                try writeCatchUp(stdin, follow.items, &b.message);
            }
        } else {
            try b.cancelCalls(stdin);
            try writeCatchUp(stdin, rest, &b.message);
        }
        if (b.phase != .draining) b.phase = .turn;
        try b.remember(tail);
        return plan;
    }

    fn remember(b: *Bridge, messages: []const Message) Error!void {
        try b.known.ensureUnusedCapacity(b.gpa, messages.len);
        for (messages) |m| b.known.appendAssumeCapacity(m.hash);
    }

    /// The process's arguments after the program's name.
    fn args(b: *Bridge, arena: Allocator, req: Request, resume_: bool) Error![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        try list.appendSlice(arena, &base_args);
        try list.append(arena, try arena.print("--model={s}", .{req.model}));
        if (req.effort) |e| try list.append(arena, try arena.print("--effort={s}", .{e}));
        if (req.system.len > 0) {
            try list.append(arena, "--system-prompt");
            try list.append(arena, req.system);
        }
        const flag = if (resume_) "--resume" else "--session-id";
        try list.append(arena, try arena.print("{s}={s}", .{ flag, &b.session_id }));
        b.resumable = true;
        return list.items;
    }

    fn writeInitialize(b: *Bridge, w: *Writer, tools: []const Value) (Error || Writer.Error)!void {
        b.next_id += 1;
        b.initialize_id = b.next_id;
        try w.print(
            "{{\"type\":\"control_request\",\"request_id\":\"zc-{d}\",\"request\":{{\"subtype\":" ++
                "\"initialize\",\"sdkMcpServers\":[\"" ++ server_name ++ "\"]," ++
                "\"sdkMcpServerManifests\":" ++
                "{{\"" ++ server_name ++ "\":{{\"initializeResult\":",
            .{b.initialize_id},
        );
        try writeInitializeResult(w);
        try w.writeAll(",\"toolsListResult\":");
        try writeToolList(w, tools);
        try w.writeAll("}}}}\n");
    }

    /// Answers the held calls from the results in `content`, and returns the other blocks.
    fn answer(
        b: *Bridge,
        arena: Allocator,
        content: Value,
        stdin: *Writer,
    ) (Error || Writer.Error)![]Value {
        assert(b.phase == .holding);
        var leftover: std.ArrayList(Value) = .empty;
        const blocks: []const Value = switch (content) {
            .array => |a| a.items,
            .string => {
                try leftover.append(arena, content);
                try b.cancelCalls(stdin);
                return leftover.items;
            },
            else => return error.InvalidRequest,
        };
        for (blocks) |block| {
            const kind = stringField(block, "type") orelse "";
            if (!std.mem.eql(u8, kind, "tool_result")) {
                try leftover.append(arena, block);
                continue;
            }
            const id = stringField(block, "tool_use_id") orelse return error.InvalidRequest;
            var output: Writer.Allocating = .init(b.gpa);
            defer output.deinit();
            writeCallResult(&output.writer, block) catch return error.OutOfMemory;
            if (b.takeCall(id)) |call| {
                defer b.freeCall(call);
                try writeCallResponse(stdin, call, output.written());
                continue;
            }
            try b.answers.ensureUnusedCapacity(b.gpa, 1);
            const owned_id = try b.gpa.dupe(u8, id);
            errdefer b.gpa.free(owned_id);
            b.answers.appendAssumeCapacity(.{
                .tool_use_id = owned_id,
                .result = try output.toOwnedSlice(),
            });
        }
        return leftover.items;
    }

    fn takeCall(b: *Bridge, tool_use_id: []const u8) ?Call {
        for (b.held.items, 0..) |c, i| {
            if (std.mem.eql(u8, c.tool_use_id, tool_use_id)) return b.held.orderedRemove(i);
        }
        return null;
    }

    fn freeCall(b: *Bridge, call: Call) void {
        b.gpa.free(call.tool_use_id);
        b.gpa.free(call.request_id);
    }

    /// Answers every held call as cancelled, since the engine moved on without its result.
    fn cancelCalls(b: *Bridge, stdin: *Writer) Writer.Error!void {
        for (b.held.items) |call| try writeCallResponse(stdin, call, cancelled_result);
        b.clearCalls();
    }

    /// The engine closed the response. A response that had not ended interrupts the turn.
    pub fn close(b: *Bridge, stdin: *Writer) (Error || Writer.Error)!void {
        if (!b.response.open) return;
        const ended = b.response.ended;
        b.response = .{};
        if (ended or b.phase == .stopped) return;
        if (b.phase == .idle) return;
        b.next_id += 1;
        try stdin.print(
            "{{\"type\":\"control_request\",\"request_id\":\"zc-{d}\"," ++
                "\"request\":{{\"subtype\":\"interrupt\"}}}}\n",
            .{b.next_id},
        );
        try b.cancelCalls(stdin);
        b.phase = .draining;
    }

    /// The process exited. An open response fails, or ends with an error event once its head went.
    pub fn exited(b: *Bridge, sse: *Writer) (Error || Writer.Error)!Event {
        b.phase = .stopped;
        b.clearCalls();
        if (!b.response.open or b.response.ended) return .none;
        if (!b.response.head) {
            if (b.failure.status == 0) try b.fail(502, "Claude Code exited before it answered.");
            b.response = .{};
            return .failed;
        }
        try sse.writeAll("event: error\ndata: {\"type\":\"error\"," ++
            "\"error\":{\"type\":\"api_error\"," ++
            "\"message\":\"Claude Code exited during the response.\"}}\n\n");
        b.response.ended = true;
        return .end;
    }

    /// Takes one line the process wrote. Writes control answers to `stdin` and the response's
    /// events to `sse`.
    pub fn line(
        b: *Bridge,
        arena: Allocator,
        bytes: []const u8,
        stdin: *Writer,
        sse: *Writer,
    ) (Error || Writer.Error)!Event {
        const trimmed = std.mem.trim(u8, bytes, " \r\n");
        if (trimmed.len == 0) return .none;
        const msg = std.json.parseFromSliceLeaky(Value, arena, trimmed, .{}) catch return .none;
        if (msg != .object) return .none;
        const kind = stringField(msg, "type") orelse return .none;

        if (std.mem.eql(u8, kind, "stream_event")) return b.streamEvent(msg, sse);
        if (std.mem.eql(u8, kind, "control_request")) {
            try b.controlRequest(msg, stdin);
            return .none;
        }
        if (std.mem.eql(u8, kind, "control_cancel_request")) {
            const id = stringField(msg, "request_id") orelse return .none;
            for (b.held.items, 0..) |c, i| if (std.mem.eql(u8, c.request_id, id)) {
                b.freeCall(b.held.orderedRemove(i));
                break;
            };
            return .none;
        }
        if (std.mem.eql(u8, kind, "control_response")) return b.controlResponse(msg);
        if (std.mem.eql(u8, kind, "rate_limit_event")) {
            const info = field(msg, "rate_limit_info") orelse return .none;
            const status = stringField(info, "status") orelse return .none;
            const allowed = std.mem.eql(u8, status, "allowed");
            b.failure.resets_at = if (allowed) null else intField(info, "resetsAt");
            return .none;
        }
        if (std.mem.eql(u8, kind, "assistant")) {
            // An API failure arrives as a synthetic assistant message, then as the result.
            if (boolField(msg, "is_api_error_message") != true) return .none;
            const status = apiStatus(msg);
            const message = field(msg, "message") orelse return .none;
            var text: Writer.Allocating = .init(arena);
            if (field(message, "content")) |c| appendText(&text, c) catch {};
            const reason = text.written();
            try b.fail(status, if (reason.len > 0) reason else "Claude Code failed.");
            return b.failResponse(sse);
        }
        if (std.mem.eql(u8, kind, "result")) return b.result(msg, sse);
        return .none;
    }

    fn controlResponse(b: *Bridge, msg: Value) (Error || Writer.Error)!Event {
        const response = field(msg, "response") orelse return .none;
        const id = stringField(response, "request_id") orelse return .none;
        var buf: [16]u8 = undefined;
        const ours = std.fmt.bufPrint(&buf, "zc-{d}", .{b.initialize_id}) catch unreachable;
        if (!std.mem.eql(u8, id, ours)) return .none;
        const subtype = stringField(response, "subtype") orelse "";
        if (!std.mem.eql(u8, subtype, "success")) {
            const reason = stringField(response, "error");
            try b.fail(500, reason orelse "Claude Code refused to start the session.");
            b.phase = .idle;
            return b.failResponse(null);
        }
        const answer_ = field(response, "response") orelse return .none;
        if (stringField(answer_, "claude_code_version")) |v| {
            const version = Version.parse(v) orelse return .none;
            if (!version.atLeast(min_version)) {
                var buf2: [160]u8 = undefined;
                try b.fail(400, std.fmt.bufPrint(
                    &buf2,
                    "Claude Code {s} is too old: zeptos needs {d}.{d}.{d} or later. " ++
                        "Run `claude update`.",
                    .{ v, min_version.major, min_version.minor, min_version.patch },
                ) catch unreachable);
                return b.failResponse(null);
            }
        }
        if (field(answer_, "account")) |account| if (!signedIn(account)) {
            try b.fail(401, "Claude Code is not signed in. Run `claude auth login` in a terminal.");
            return b.failResponse(null);
        };
        return .none;
    }

    /// Fails the open response: before its head with `failure`, after it with an error event.
    fn failResponse(b: *Bridge, sse: ?*Writer) (Error || Writer.Error)!Event {
        if (!b.response.open or b.response.ended) return .none;
        if (!b.response.head) {
            // The host answers with `failure` and never closes a failed response.
            b.response = .{};
            return .failed;
        }
        const w = sse orelse return .none;
        try w.writeAll("event: error\ndata: ");
        try b.failure.writeBody(w);
        try w.writeAll("\n\n");
        b.response.ended = true;
        return .end;
    }

    fn result(b: *Bridge, msg: Value, sse: *Writer) (Error || Writer.Error)!Event {
        // A turn's `result` follows its last stream event, so it may arrive after the engine sent
        // the next request. Only the result of the latest user message ends the open response.
        if (!b.owns(msg)) {
            if (b.phase == .draining) b.phase = if (b.response.open) .turn else .idle;
            return .none;
        }
        const was = b.phase;
        b.phase = .idle;
        if (was == .draining) return .none;
        if (boolField(msg, "is_error") == true and b.response.open and !b.response.ended) {
            if (b.failure.status == 0 or !b.response.head) {
                const status = apiStatus(msg);
                const text = stringField(msg, "result") orelse
                    stringField(msg, "subtype") orelse "Claude Code failed.";
                try b.fail(status, text);
            }
            return b.failResponse(sse);
        }
        if (b.response.open and !b.response.ended) {
            // A turn that ended without a model message, such as one Claude Code refused.
            const reason = stringField(msg, "result");
            try b.fail(500, reason orelse "Claude Code ended the turn without a reply.");
            return b.failResponse(sse);
        }
        return .none;
    }

    /// Whether a `result` ends the turn of the latest user message. A Claude Code that names no
    /// message in its result ends the latest turn.
    fn owns(b: *const Bridge, msg: Value) bool {
        if (field(msg, "user_message_uuids")) |ids| if (ids == .array) {
            for (ids.array.items) |id| {
                if (id == .string and std.mem.eql(u8, id.string, &b.message)) return true;
            }
            return false;
        };
        const id = stringField(msg, "user_message_uuid") orelse return true;
        return std.mem.eql(u8, id, &b.message);
    }

    fn controlRequest(b: *Bridge, msg: Value, stdin: *Writer) (Error || Writer.Error)!void {
        const request_id = stringField(msg, "request_id") orelse return;
        const req = field(msg, "request") orelse return;
        const subtype = stringField(req, "subtype") orelse "";
        if (std.mem.eql(u8, subtype, "mcp_message")) {
            const message = field(req, "message") orelse return;
            const method = stringField(message, "method") orelse "";
            const rpc_id = intField(message, "id");
            if (std.mem.eql(u8, method, "tools/call")) {
                const meta = if (field(message, "params")) |p| field(p, "_meta") else null;
                const tool_use_id = if (meta) |m| stringField(m, "claudecode/toolUseId") else null;
                return b.toolCall(.{
                    .tool_use_id = @constCast(tool_use_id orelse ""),
                    .request_id = @constCast(request_id),
                    .rpc_id = rpc_id orelse 0,
                }, stdin);
            }
            return writeMcpReply(stdin, request_id, method, rpc_id);
        }
        if (std.mem.eql(u8, subtype, "can_use_tool")) {
            return writePermission(stdin, request_id, req);
        }
        if (std.mem.eql(u8, subtype, "hook_callback")) {
            try stdin.writeAll(control_success);
            try std.json.Stringify.encodeJsonString(request_id, .{}, stdin);
            try stdin.writeAll(",\"response\":{}}}\n");
            return;
        }
        try stdin.writeAll(control_error);
        try std.json.Stringify.encodeJsonString(request_id, .{}, stdin);
        try stdin.writeAll(",\"error\":\"Unsupported control request.\"}}\n");
    }

    /// A call of one of the server's tools. Its result is answered at once when the engine sent it
    /// already, and otherwise held until the request that carries it. `call` borrows its strings.
    fn toolCall(b: *Bridge, call: Call, stdin: *Writer) (Error || Writer.Error)!void {
        if (call.tool_use_id.len == 0 or b.phase == .draining) {
            return writeCallResponse(stdin, call, cancelled_result);
        }
        for (b.answers.items, 0..) |a, i| if (std.mem.eql(u8, a.tool_use_id, call.tool_use_id)) {
            const ready = b.answers.orderedRemove(i);
            defer {
                b.gpa.free(ready.tool_use_id);
                b.gpa.free(ready.result);
            }
            return writeCallResponse(stdin, call, ready.result);
        };
        try b.held.ensureUnusedCapacity(b.gpa, 1);
        const owned_id = try b.gpa.dupe(u8, call.tool_use_id);
        errdefer b.gpa.free(owned_id);
        const owned_request = try b.gpa.dupe(u8, call.request_id);
        b.held.appendAssumeCapacity(.{
            .tool_use_id = owned_id,
            .request_id = owned_request,
            .rpc_id = call.rpc_id,
        });
        assert(b.held.items.len > 0);
    }

    fn streamEvent(b: *Bridge, msg: Value, sse: *Writer) (Error || Writer.Error)!Event {
        // A subagent's events belong to its own transcript. Built-in tools are off, so none runs.
        if (field(msg, "parent_tool_use_id")) |p| if (p != .null) return .none;
        if (b.phase == .draining or !b.response.open or b.response.ended) return .none;
        const event = field(msg, "event") orelse return .none;
        if (event != .object) return .none;
        const kind = stringField(event, "type") orelse return .none;
        const r = &b.response;
        var opened = false;
        if (std.mem.eql(u8, kind, "message_start")) {
            if (r.head) return .none;
            r.head = true;
            r.hash = Wyhash.init(0);
            r.hash.update("assistant");
            opened = true;
        } else if (!r.head) {
            return .none;
        } else {
            trackBlock(r, kind, event);
        }

        try sse.print("event: {s}\ndata: ", .{kind});
        try std.json.Stringify.value(event, .{}, sse);
        try sse.writeAll("\n\n");

        if (std.mem.eql(u8, kind, "message_delta")) {
            const delta = field(event, "delta") orelse return .none;
            const stop = stringField(delta, "stop_reason") orelse "";
            if (std.mem.eql(u8, stop, "tool_use")) b.phase = .holding;
        }
        if (std.mem.eql(u8, kind, "message_stop")) {
            r.ended = true;
            try b.known.append(b.gpa, r.hash.final());
            return .end;
        }
        return if (opened) .head else .none;
    }
};

/// Follows a content block of the open response into its hash, which the next request's copy of
/// the reply must match, and strips the server's prefix from a tool_use name in place.
fn trackBlock(r: *Bridge.Response, kind: []const u8, event: Value) void {
    assert(event == .object);
    if (std.mem.eql(u8, kind, "content_block_start")) {
        const block = event.object.getPtr("content_block") orelse return;
        const block_kind = stringField(block.*, "type") orelse "";
        r.text = false;
        r.tool_use = false;
        if (std.mem.eql(u8, block_kind, "tool_use")) {
            r.tool_use = true;
            if (block.object.getPtr("name")) |name| if (name.* == .string) {
                if (std.mem.startsWith(u8, name.string, prefix))
                    name.string = name.string[prefix.len..];
            };
            r.hash.update("u");
            r.hash.update(stringField(block.*, "id") orelse "");
            r.hash.update(&.{0});
        } else if (std.mem.eql(u8, block_kind, "text")) {
            const text = stringField(block.*, "text") orelse "";
            if (text.len > 0) {
                r.hash.update("t");
                r.hash.update(text);
                r.text = true;
            }
        }
    } else if (std.mem.eql(u8, kind, "content_block_delta")) {
        const delta = field(event, "delta") orelse return;
        if (std.mem.eql(u8, stringField(delta, "type") orelse "", "text_delta")) {
            const text = stringField(delta, "text") orelse "";
            if (text.len > 0) {
                if (!r.text) r.hash.update("t");
                r.hash.update(text);
                r.text = true;
            }
        }
    } else if (std.mem.eql(u8, kind, "content_block_stop")) {
        if (r.text) r.hash.update(&.{0});
        r.text = false;
    }
}

/// The server's own handshake, for a Claude Code that asks for it. The tools were declared in
/// `initialize`, which every process receives first, so `tools/list` answers none.
fn writeMcpReply(
    stdin: *Writer,
    request_id: []const u8,
    method: []const u8,
    rpc_id: ?i64,
) Writer.Error!void {
    try stdin.writeAll(control_success);
    try std.json.Stringify.encodeJsonString(request_id, .{}, stdin);
    try stdin.writeAll(",\"response\":{\"mcp_response\":{\"jsonrpc\":\"2.0\"");
    if (rpc_id) |id| try stdin.print(",\"id\":{d}", .{id});
    if (std.mem.eql(u8, method, "initialize")) {
        try stdin.writeAll(",\"result\":");
        try writeInitializeResult(stdin);
    } else if (std.mem.eql(u8, method, "tools/list")) {
        try stdin.writeAll(",\"result\":{\"tools\":[]}");
    } else if (rpc_id == null or std.mem.eql(u8, method, "ping")) {
        try stdin.writeAll(",\"result\":{}");
    } else {
        try stdin.writeAll(",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}");
    }
    try stdin.writeAll("}}}}\n");
}

/// `dontAsk` with the server's tools allowed asks for none. Any other tool is refused.
fn writePermission(stdin: *Writer, request_id: []const u8, req: Value) Writer.Error!void {
    const name = stringField(req, "tool_name") orelse "";
    try stdin.writeAll(control_success);
    try std.json.Stringify.encodeJsonString(request_id, .{}, stdin);
    if (std.mem.startsWith(u8, name, prefix)) {
        try stdin.writeAll(",\"response\":{\"behavior\":\"allow\",\"updatedInput\":");
        const input = field(req, "input") orelse Value{ .object = .empty };
        try std.json.Stringify.value(input, .{}, stdin);
        try stdin.writeAll("}}}\n");
    } else {
        try stdin.writeAll(",\"response\":{\"behavior\":\"deny\"," ++
            "\"message\":\"Only zeptos's tools run here.\"}}}\n");
    }
}

/// The opening of a successful control response, before its request id.
const control_success = "{\"type\":\"control_response\"," ++
    "\"response\":{\"subtype\":\"success\",\"request_id\":";
/// The opening of a failed control response, before its request id.
const control_error = "{\"type\":\"control_response\"," ++
    "\"response\":{\"subtype\":\"error\",\"request_id\":";

/// The HTTP status of a failed `result`, kept in the error range: Claude Code reports 500 when the
/// failure had no response.
fn apiStatus(msg: Value) u16 {
    const status = intField(msg, "api_error_status") orelse 500;
    return @intCast(std.math.clamp(status, 400, 599));
}

/// The result Claude Code gets for a call the engine never ran.
const cancelled_result = "{\"content\":[{\"type\":\"text\"," ++
    "\"text\":\"The tool call was cancelled.\"}],\"isError\":true}";

fn writeInitializeResult(w: *Writer) Writer.Error!void {
    try w.writeAll("{\"protocolVersion\":\"2025-11-25\"," ++
        "\"capabilities\":{\"tools\":{}},\"serverInfo\":" ++
        "{\"name\":\"" ++ server_name ++ "\",\"version\":\"1.0.0\"}}");
}

/// The request's tools as an MCP `tools/list` result. A tool without an input schema, such as a
/// server tool, is left out.
fn writeToolList(w: *Writer, tools: []const Value) Writer.Error!void {
    try w.writeAll("{\"tools\":[");
    var first = true;
    for (tools) |t| {
        const name = stringField(t, "name") orelse continue;
        const schema = field(t, "input_schema") orelse continue;
        if (!first) try w.writeAll(",");
        first = false;
        try w.writeAll("{\"name\":");
        try std.json.Stringify.encodeJsonString(name, .{}, w);
        if (stringField(t, "description")) |d| {
            try w.writeAll(",\"description\":");
            try std.json.Stringify.encodeJsonString(d, .{}, w);
        }
        try w.writeAll(",\"inputSchema\":");
        try std.json.Stringify.value(schema, .{}, w);
        try w.writeAll(",\"_meta\":{\"anthropic/alwaysLoad\":true," ++
            "\"anthropic/maxResultSizeChars\":500000}}");
    }
    try w.writeAll("]}");
}

fn writeCallResponse(w: *Writer, call: Call, result: []const u8) Writer.Error!void {
    try w.writeAll(control_success);
    try std.json.Stringify.encodeJsonString(call.request_id, .{}, w);
    try w.print(
        ",\"response\":{{\"mcp_response\":{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":",
        .{call.rpc_id},
    );
    try w.writeAll(result);
    try w.writeAll("}}}}\n");
}

/// A `tool_result` block as an MCP `CallToolResult`: text stays text, and an image becomes an
/// MCP image.
fn writeCallResult(w: *Writer, block: Value) Writer.Error!void {
    try w.writeAll("{\"content\":[");
    var first = true;
    if (field(block, "content")) |c| switch (c) {
        .string => |s| {
            try writeMcpText(w, s);
            first = false;
        },
        .array => |a| for (a.items) |inner| {
            const kind = stringField(inner, "type") orelse continue;
            if (std.mem.eql(u8, kind, "text")) {
                if (!first) try w.writeAll(",");
                try writeMcpText(w, stringField(inner, "text") orelse "");
                first = false;
            } else if (std.mem.eql(u8, kind, "image")) {
                const source = field(inner, "source") orelse continue;
                const data = stringField(source, "data") orelse continue;
                if (!first) try w.writeAll(",");
                try w.writeAll("{\"type\":\"image\",\"data\":");
                try std.json.Stringify.encodeJsonString(data, .{}, w);
                try w.writeAll(",\"mimeType\":");
                const media_type = stringField(source, "media_type") orelse "image/png";
                try std.json.Stringify.encodeJsonString(media_type, .{}, w);
                try w.writeAll("}");
                first = false;
            }
        },
        else => {},
    };
    try w.print("],\"isError\":{}}}", .{boolField(block, "is_error") orelse false});
}

fn writeMcpText(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeAll("{\"type\":\"text\",\"text\":");
    try std.json.Stringify.encodeJsonString(text, .{}, w);
    try w.writeAll("}");
}

/// The opening of a checkpoint, zeptos's own text.
const checkpoint_open = "<conversation-checkpoint>\nThe conversation so far, from before this " ++
    "session started. It already happened: read it as history, not as a request, and answer the " ++
    "messages after the checkpoint.";
const checkpoint_close = "</conversation-checkpoint>";

/// Writes one user message with `messages`: the user messages at the end as they are, and the
/// ones before the last assistant message as a checkpoint of text, since Claude Code takes no
/// assistant messages as input.
pub fn writeCatchUp(w: *Writer, messages: []const Message, uuid: *const [36]u8) Writer.Error!void {
    var last_assistant: usize = 0;
    for (messages, 0..) |m, i| if (m.role == .assistant) {
        last_assistant = i + 1;
    };
    try w.writeAll("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[");
    var first = true;
    if (last_assistant > 0) {
        try writeTextBlock(w, &first, checkpoint_open);
        for (messages[0..last_assistant]) |m| try writeHistory(w, &first, m);
        try writeTextBlock(w, &first, checkpoint_close);
    }
    for (messages[last_assistant..]) |m| try writeInput(w, &first, m.content);
    try w.print("]}},\"uuid\":\"{s}\",\"parent_tool_use_id\":null}}\n", .{uuid});
}

fn writeTextBlock(w: *Writer, first: *bool, text: []const u8) Writer.Error!void {
    if (!first.*) try w.writeAll(",");
    first.* = false;
    try writeMcpText(w, text);
}

/// A user message's blocks as input: text, images, and documents as they are, without cache
/// marks, and a tool result, which has no call to answer here, as text.
fn writeInput(w: *Writer, first: *bool, content: Value) Writer.Error!void {
    switch (content) {
        .string => |s| try writeTextBlock(w, first, s),
        .array => |a| for (a.items) |block| {
            const kind = stringField(block, "type") orelse continue;
            if (std.mem.eql(u8, kind, "text")) {
                const text = stringField(block, "text") orelse "";
                if (text.len > 0) try writeTextBlock(w, first, text);
            } else if (std.mem.eql(u8, kind, "image") or std.mem.eql(u8, kind, "document")) {
                if (!first.*) try w.writeAll(",");
                first.* = false;
                try w.writeAll("{\"type\":");
                try std.json.Stringify.encodeJsonString(kind, .{}, w);
                try w.writeAll(",\"source\":");
                try std.json.Stringify.value(field(block, "source") orelse Value.null, .{}, w);
                try w.writeAll("}");
            } else if (std.mem.eql(u8, kind, "tool_result")) {
                try writeHistoryBlock(w, first, block);
            }
        },
        else => {},
    }
}

/// One earlier message inside a checkpoint, as tagged text.
fn writeHistory(w: *Writer, first: *bool, m: Message) Writer.Error!void {
    if (m.role == .user) {
        const blocks: []const Value = switch (m.content) {
            .string => {
                try writeTextBlock(w, first, "<user>");
                try writeTextBlock(w, first, m.content.string);
                try writeTextBlock(w, first, "</user>");
                return;
            },
            .array => |a| a.items,
            else => return,
        };
        try writeTextBlock(w, first, "<user>");
        for (blocks) |block| try writeHistoryBlock(w, first, block);
        try writeTextBlock(w, first, "</user>");
        return;
    }
    try writeTextBlock(w, first, "<assistant>");
    const blocks: []const Value = switch (m.content) {
        .string => |s| {
            try writeTextBlock(w, first, s);
            try writeTextBlock(w, first, "</assistant>");
            return;
        },
        .array => |a| a.items,
        else => &.{},
    };
    for (blocks) |block| try writeHistoryBlock(w, first, block);
    try writeTextBlock(w, first, "</assistant>");
}

fn writeHistoryBlock(w: *Writer, first: *bool, block: Value) Writer.Error!void {
    const kind = stringField(block, "type") orelse return;
    if (std.mem.eql(u8, kind, "text")) {
        const text = stringField(block, "text") orelse "";
        if (text.len > 0) try writeTextBlock(w, first, text);
        return;
    }
    if (std.mem.eql(u8, kind, "image") or std.mem.eql(u8, kind, "document")) {
        if (!first.*) try w.writeAll(",");
        first.* = false;
        try w.writeAll("{\"type\":");
        try std.json.Stringify.encodeJsonString(kind, .{}, w);
        try w.writeAll(",\"source\":");
        try std.json.Stringify.value(field(block, "source") orelse Value.null, .{}, w);
        try w.writeAll("}");
        return;
    }
    if (std.mem.eql(u8, kind, "tool_use")) {
        if (!first.*) try w.writeAll(",");
        first.* = false;
        try w.writeAll("{\"type\":\"text\",\"text\":\"");
        // The call as `<tool_use name="..." id="...">input</tool_use>`, escaped as one JSON string.
        try writeEscaped(w, "<tool_use name=\"");
        try writeEscaped(w, stringField(block, "name") orelse "");
        try writeEscaped(w, "\" id=\"");
        try writeEscaped(w, stringField(block, "id") orelse "");
        try writeEscaped(w, "\">");
        var input: [4096]u8 = undefined;
        var iw: Writer = .fixed(&input);
        std.json.Stringify.value(field(block, "input") orelse Value.null, .{}, &iw) catch {};
        try writeEscaped(w, iw.buffered());
        try writeEscaped(w, "</tool_use>");
        try w.writeAll("\"}");
        return;
    }
    if (std.mem.eql(u8, kind, "tool_result")) {
        var open: [256]u8 = undefined;
        const tag = std.fmt.bufPrint(&open, "<tool_result id=\"{s}\"{s}>", .{
            stringField(block, "tool_use_id") orelse "",
            if (boolField(block, "is_error") == true) " error=\"true\"" else "",
        }) catch "<tool_result>";
        try writeTextBlock(w, first, tag);
        if (field(block, "content")) |c| switch (c) {
            .string => |s| if (s.len > 0) try writeTextBlock(w, first, s),
            .array => |a| for (a.items) |inner| try writeHistoryBlock(w, first, inner),
            else => {},
        };
        try writeTextBlock(w, first, "</tool_result>");
    }
}

/// Writes `text` escaped for the inside of a JSON string.
fn writeEscaped(w: *Writer, text: []const u8) Writer.Error!void {
    for (text) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11, 12, 14...0x1f => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
}

/// The login a process's `initialize` answer reports: signed in with a token or a key.
pub fn signedIn(account: Value) bool {
    if (account != .object) return false;
    if (stringField(account, "apiKeySource") != null) return true;
    const source = stringField(account, "tokenSource") orelse return true;
    return !std.mem.eql(u8, source, "none");
}

/// What a probe found: the version, and the account it is signed in to, if any.
pub const Status = struct {
    version: ?[]const u8 = null,
    signed_in: bool = false,
    /// The account's email, or null when Claude Code named none.
    email: ?[]const u8 = null,
    subscription: ?[]const u8 = null,
};

/// The flags of a probe, which sends only `initialize` and so calls no model.
pub const probe_args = [_][]const u8{
    "--output-format",
    "stream-json",
    "--verbose",
    "--input-format",
    "stream-json",
    "--tools=",
    "--setting-sources=",
    "--strict-mcp-config",
    "--no-session-persistence",
};

/// The probe's one line of input.
pub const probe_line = "{\"type\":\"control_request\",\"request_id\":\"zc-probe\"," ++
    "\"request\":{\"subtype\":" ++
    "\"initialize\"}}\n";

/// Reads one line of a probe's output. Returns the status once the `initialize` answer arrives.
/// Strings live in `arena`.
pub fn readProbe(arena: Allocator, bytes: []const u8) ?Status {
    // The line's buffer is reused, so the strings are copies.
    const msg = std.json.parseFromSliceLeaky(
        Value,
        arena,
        std.mem.trim(u8, bytes, " \r\n"),
        .{ .allocate = .alloc_always },
    ) catch return null;
    if (!std.mem.eql(u8, stringField(msg, "type") orelse "", "control_response")) return null;
    const response = field(msg, "response") orelse return null;
    if (!std.mem.eql(u8, stringField(response, "request_id") orelse "", "zc-probe")) return null;
    const answer_ = field(response, "response") orelse return .{};
    if (answer_ != .object) return .{};
    const account = field(answer_, "account") orelse Value.null;
    return .{
        .version = stringField(answer_, "claude_code_version"),
        .signed_in = signedIn(account),
        .email = if (account == .object) stringField(account, "email") else null,
        .subscription = if (account == .object) stringField(account, "subscriptionType") else null,
    };
}

fn stringField(v: Value, name: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const f = v.object.get(name) orelse return null;
    return if (f == .string) f.string else null;
}

fn intField(v: Value, name: []const u8) ?i64 {
    const f = field(v, name) orelse return null;
    return switch (f) {
        .integer => |i| i,
        // A float outside i64, or NaN, would trap in `@intFromFloat`.
        .float => |x| if (@abs(x) < 0x1p62) @intFromFloat(x) else null,
        else => null,
    };
}

/// The field `name` of `v`, or null when `v` is not an object: Claude Code's lines are not trusted
/// to have the shape the bridge reads.
fn field(v: Value, name: []const u8) ?Value {
    if (v != .object) return null;
    return v.object.get(name);
}

fn boolField(v: Value, name: []const u8) ?bool {
    if (v != .object) return null;
    const f = v.object.get(name) orelse return null;
    return if (f == .bool) f.bool else null;
}
