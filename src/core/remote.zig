//! The hand protocol's remote frames: the JSON text a brain and a hand exchange over the hands
//! wire, one per WebSocket text message or stdio line. `decode` reads any of the 12 frame types
//! into a `Frame` whose JSON values stay as their bytes, for the side that reads them: a brain
//! reads a hand's `catalog`, `reply`, `update`, `callback`, and the rest, and a hand reads
//! `request`, `ack`, `resume`, and `callback_result`. The ledger frames a brain writes are
//! `hands.zig`'s, and the operations inside its requests are `writeOperation`'s.
//! `outputFromWire` rebuilds a compact reply's tool output. Pure: no I/O, no clock. Allocations
//! go to the caller's arena for one frame.
//!
//! The decoder fixes the frame types and their field names, which fields are required, `false`
//! for an absent flag, unknown keys skipped, a repeated key refused, the type key anywhere in the
//! object, and the size check before any parse. Checked against the frames recorded in
//! `tests/golden/hand-direct-exec`, which `fixtures/hand_direct_exec.frames` holds as the
//! brain and the hand sent them.
//!
//! Errors are typed, and a `RemoteOperation` stays as its bytes for the code that runs it.
//! `writeOperation` covers the eight operations that carry no cell (`Call`, `CancelTurn`,
//! `Cancel`, `CancelCall`, `BeginTurn`, `EndTurn`, `Capabilities`, `HostInfo`), and leaves
//! `tool_settings` out, since zeptos sets none. It also writes zeptos's own `Execute` and `Wait`,
//! an `exec` or `wait` call a hand runs as a cell (`src/hand/cells.zig`), and the `callback`,
//! `callback_result`, and `callback_cancel` frames through which such a cell calls the brain's
//! host tools. `CellStep`, `CellRead`, and `CellDrop` are zeptos's own too: the brain's engine drives
//! a cell whose sandbox the hand holds (`src/host/cell_steps.zig`). `outputFromWire` keeps a structured result's bytes as
//! the output text without parsing and writing it again, which is the same text for a hand that
//! writes with serde. It leaves `output_images` unapplied, so a structured result keeps `null`
//! where the hand shared an image with the output, since the model reads only the output.
const std = @import("std");
const json = @import("json.zig");
const hands = @import("hands.zig");
const codex = @import("harness/codex.zig");

pub const Error = error{
    /// The frame is longer than the connection's `max_frame_bytes` ("remote frame exceeds
    /// caller max_frame_bytes policy").
    TooLarge,
    /// Not one JSON object, or a field of the wrong type.
    Malformed,
    UnknownType,
    MissingField,
    OutOfMemory,
};

/// A `Result` as serde writes it: `{"Ok": value}` or `{"Err": "message"}`.
pub const Result = union(enum) {
    /// The value's bytes, `null` included.
    ok: []const u8,
    err: []const u8,
};

pub const Catalog = struct {
    /// The tool definitions, a JSON array.
    definitions: []const u8,
    name: ?[]const u8 = null,
    workspace: ?[]const u8 = null,
    runtime_id: ?[]const u8 = null,
    max_frame_bytes: ?u64 = null,
    resumable: bool = false,
    tool_selection: bool = false,
    cancels_calls: bool = false,
    caches_local_tools: bool = false,
    job_notices: bool = false,
    /// `HandEnvironment`, a JSON object.
    environment: ?[]const u8 = null,
    /// `HandCapability` values, a JSON array.
    capabilities: ?[]const u8 = null,
    tools_only: bool = false,
    version: ?[]const u8 = null,
    host: ?[]const u8 = null,
};

pub const Frame = union(enum) {
    catalog: Catalog,
    request: struct { id: u64, operation: []const u8, flags: hands.Flags },
    reply: struct { id: u64, result: Result },
    update: struct { id: u64, update: []const u8 },
    callback: struct {
        id: u64,
        name: []const u8,
        input: []const u8,
        freeform: bool,
        context: []const u8,
        hand: ?[]const u8,
        compact: bool,
        output_prefix: bool,
        answers: bool,
        asked: bool,
    },
    callback_cancel: u64,
    detached_update: struct {
        session_id: []const u8,
        origin_call_id: []const u8,
        update: []const u8,
    },
    detached_complete: struct { session_id: []const u8, origin_call_id: []const u8 },
    callback_result: struct { id: u64, result: Result },
    ack: []const u64,
    @"resume": []const u64,
    move,
};

/// Every field any frame type has, by its wire name.
const Wire = struct {
    type: json.String = .{ .value = "" },
    id: ?json.Uint(u64) = null,
    definitions: json.Raw = .{},
    name: ?json.String = null,
    workspace: ?json.String = null,
    runtime_id: ?json.String = null,
    max_frame_bytes: ?json.Uint(u64) = null,
    resumable: bool = false,
    tool_selection: bool = false,
    cancels_calls: bool = false,
    caches_local_tools: bool = false,
    job_notices: bool = false,
    environment: json.Raw = .{},
    capabilities: json.Raw = .{},
    tools_only: bool = false,
    version: ?json.String = null,
    host: json.Raw = .{},
    operation: json.Raw = .{},
    compact: bool = false,
    output_prefix: bool = false,
    answers: bool = false,
    asks: bool = false,
    shared_images: bool = false,
    fresh: bool = false,
    result: json.Raw = .{},
    update: json.Raw = .{},
    input: json.Raw = .{},
    freeform: ?bool = null,
    context: json.Raw = .{},
    hand: ?json.String = null,
    asked: bool = false,
    session_id: ?json.String = null,
    origin_call_id: ?json.String = null,
    ids: ?[]const json.Uint(u64) = null,
    pending: ?[]const json.Uint(u64) = null,
};

/// Reads one frame. Each returned slice borrows `text` or `arena`.
pub fn decode(arena: std.mem.Allocator, text: []const u8, max_frame_bytes: u64) Error!Frame {
    if (text.len > max_frame_bytes) return error.TooLarge;
    const w = json.parse(Wire, arena, text) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
    const t = w.type.value;
    if (t.len == 0) return error.MissingField;
    std.debug.assert(t.len <= text.len);
    if (eql(t, "catalog")) return .{ .catalog = .{
        .definitions = try required(w.definitions),
        .name = str(w.name),
        .workspace = str(w.workspace),
        .runtime_id = str(w.runtime_id),
        .max_frame_bytes = if (w.max_frame_bytes) |m| m.value else null,
        .resumable = w.resumable,
        .tool_selection = w.tool_selection,
        .cancels_calls = w.cancels_calls,
        .caches_local_tools = w.caches_local_tools,
        .job_notices = w.job_notices,
        .environment = optional(w.environment),
        .capabilities = optional(w.capabilities),
        .tools_only = w.tools_only,
        .version = str(w.version),
        .host = optional(w.host),
    } };
    if (eql(t, "request")) return .{ .request = .{
        .id = try id(w),
        .operation = try required(w.operation),
        .flags = .{
            .max_frame_bytes = if (w.max_frame_bytes) |m| m.value else null,
            .compact = w.compact,
            .output_prefix = w.output_prefix,
            .resumable = w.resumable,
            .answers = w.answers,
            .asks = w.asks,
            .shared_images = w.shared_images,
            .fresh = w.fresh,
        },
    } };
    if (eql(t, "reply")) return .{
        .reply = .{ .id = try id(w), .result = try result(arena, w.result) },
    };
    if (eql(t, "update")) return .{
        .update = .{ .id = try id(w), .update = try required(w.update) },
    };
    if (eql(t, "callback")) return .{ .callback = .{
        .id = try id(w),
        .name = str(w.name) orelse return error.MissingField,
        .input = try required(w.input),
        .freeform = w.freeform orelse return error.MissingField,
        .context = try required(w.context),
        .hand = str(w.hand),
        .compact = w.compact,
        .output_prefix = w.output_prefix,
        .answers = w.answers,
        .asked = w.asked,
    } };
    if (eql(t, "callback_cancel")) return .{ .callback_cancel = try id(w) };
    if (eql(t, "detached_update")) return .{ .detached_update = .{
        .session_id = str(w.session_id) orelse return error.MissingField,
        .origin_call_id = str(w.origin_call_id) orelse return error.MissingField,
        .update = try required(w.update),
    } };
    if (eql(t, "detached_complete")) return .{ .detached_complete = .{
        .session_id = str(w.session_id) orelse return error.MissingField,
        .origin_call_id = str(w.origin_call_id) orelse return error.MissingField,
    } };
    if (eql(t, "callback_result")) {
        const r = try result(arena, w.result);
        return .{ .callback_result = .{ .id = try id(w), .result = r } };
    }
    if (eql(t, "ack")) return .{
        .ack = try numbers(arena, w.ids orelse return error.MissingField),
    };
    if (eql(t, "resume")) return .{
        .@"resume" = try numbers(arena, w.pending orelse return error.MissingField),
    };
    if (eql(t, "move")) return .move;
    return error.UnknownType;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn str(s: ?json.String) ?[]const u8 {
    return if (s) |v| v.value else null;
}

fn optional(r: json.Raw) ?[]const u8 {
    return if (r.bytes.len == 0) null else r.bytes;
}

/// A required value. serde reads an absent `Value` field as missing, and `null` as a value.
fn required(r: json.Raw) Error![]const u8 {
    return optional(r) orelse error.MissingField;
}

fn id(w: Wire) Error!u64 {
    return (w.id orelse return error.MissingField).value;
}

fn numbers(arena: std.mem.Allocator, list: []const json.Uint(u64)) Error![]const u64 {
    const out = try arena.alloc(u64, list.len);
    for (list, out) |n, *o| o.* = n.value;
    std.debug.assert(out.len == list.len);
    if (out.len > 0) std.debug.assert(out[0] == list[0].value);
    return out;
}

/// serde's externally tagged `Result`: one key, `Ok` or `Err`.
fn result(arena: std.mem.Allocator, r: json.Raw) Error!Result {
    const bytes = try required(r);
    const T = struct { Ok: json.Raw = .{}, Err: ?json.String = null };
    const v = json.parse(T, arena, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
    if (v.Ok.bytes.len > 0 and v.Err != null) return error.Malformed;
    if (v.Ok.bytes.len > 0) {
        // The value is a slice of the result's bytes, inside its braces.
        std.debug.assert(v.Ok.bytes.len < bytes.len);
        return .{ .ok = v.Ok.bytes };
    }
    if (v.Err) |e| return .{ .err = e.value };
    return error.Malformed;
}

/// A call's `output_token_budget`. On the codex harness it is `Model::tool_output_token_budget`:
/// unbounded for a model the harness knows, and 2,500 for any other, which the generic and gemini
/// harnesses share. The claude and grok harnesses' tools keep their own caps, as on a local
/// workspace, so their budget is unbounded.
pub fn outputTokenBudget(harness: []const u8, model: []const u8) u64 {
    const own_caps = std.mem.eql(u8, harness, "claude") or std.mem.eql(u8, harness, "grok");
    const budget: u64 = if (own_caps or codex.known(model) != null) std.math.maxInt(u64) else 2500;
    if (own_caps) std.debug.assert(budget == std.math.maxInt(u64));
    std.debug.assert(budget > 0);
    return budget;
}

/// The tools a session on `harness` may run on a hand, or null for every tool. A hand serves the
/// claude and codex catalogs at once, so a grok model could run `apply_patch`, which its harness
/// never offers. `sh.command` carries `run_on_hand`. The claude and codex harnesses send none, as
/// before.
pub fn selectedTools(harness: []const u8) ?[]const []const u8 {
    const Row = struct { harness: []const u8, tools: []const []const u8 };
    const rows = [_]Row{
        .{ .harness = "gemini", .tools = &.{ "exec_command", "apply_patch", "sh.command" } },
        .{ .harness = "generic", .tools = &.{ "exec_command", "apply_patch", "sh.command" } },
        .{ .harness = "grok", .tools = &.{ "Bash", "Read", "Edit", "sh.command" } },
    };
    for (rows) |row| {
        std.debug.assert(row.tools.len > 0);
        if (std.mem.eql(u8, row.harness, harness)) return row.tools;
    }
    return null;
}

/// A `RemoteContext` as serde writes it: `turn_id`, `instruction_revision`, and `host_context`
/// always present, `null` when unset, and `tool_settings` left out at its default.
pub const Context = struct {
    model: []const u8,
    session_id: []const u8,
    call_id: []const u8,
    turn_id: ?[]const u8 = null,
    output_token_budget: u64,
    instruction_revision: ?u64 = null,
    host_context: ?[]const u8 = null,
};

/// The operations a brain sends, as serde writes the externally tagged `RemoteOperation`: a unit
/// variant as its name in a string, any other as a one-key object.
pub const Operation = union(enum) {
    /// `input` is the tool input's JSON bytes.
    call: struct {
        name: []const u8,
        input: []const u8,
        context: Context,
        selected_tools: ?[]const []const u8 = null,
        run_time_ms: ?u64 = null,
    },
    cancel_turn: struct { session_id: []const u8, turn_id: ?[]const u8 = null },
    cancel: []const u8,
    cancel_call: struct { session_id: []const u8, call_id: []const u8 },
    begin_turn: []const u8,
    end_turn: struct { session_id: []const u8, turn_id: []const u8, hook_event_name: []const u8 },
    capabilities,
    host_info,
    /// An `exec` call as a cell on the hand.
    execute: Cell,
    /// A `wait` call on a cell on the hand.
    wait: Cell,
    /// A piece of one cell operation of the brain's engine, whose last piece runs it on the hand.
    cell_step: CellStep,
    /// Asks for the piece at byte `at` of an operation's report.
    cell_read: struct { session_id: []const u8, run: u64, op: u64, at: u64 },
    /// Drops the cell that operation `op` last drove, or with null every cell of the session.
    cell_drop: struct { session_id: []const u8, run: u64, op: ?u64 },

    /// `run` names the brain's cells, so a step from a brain that restarted finds none of the old.
    /// `data` is base64 of the payload's bytes from `at`, and `more` says that pieces follow.
    pub const CellStep = struct {
        session_id: []const u8,
        run: u64,
        op: u64,
        at: u64,
        data: []const u8,
        more: bool,
        max_checks: u64,
        memory_bytes: u64,
    };

    /// An `exec` or `wait` call: its input as the engine writes it, its context, the harness
    /// whose texts and yields the cell takes, `codex` or `claude`, and the names of the brain's
    /// host tools, which the cell calls through `callback` frames. No names writes no field.
    pub const Cell = struct {
        input: []const u8,
        context: Context,
        harness: []const u8,
        host_tools: []const []const u8 = &.{},
    };
};

/// The bytes `writeOperation` writes at most for `operation`, capped at the `u32` maximum. A
/// buffer of the capped size makes `writeOperation` return `error.Full` instead.
pub fn operationSize(operation: Operation) u32 {
    const c = switch (operation) {
        .call => |c| c.context,
        .execute, .wait => |cell| cell.context,
        .cell_step => |step| return @intCast(@min(
            step.data.len + step.session_id.len * 6 + 512,
            std.math.maxInt(u32),
        )),
        else => return 4096,
    };
    const body: u64 = switch (operation) {
        .call => |call| call.input.len + call.name.len * 6,
        .execute, .wait => |cell| cell.input.len + cell.harness.len,
        else => 0,
    };
    var size = body;
    const listed: []const []const u8 = switch (operation) {
        .call => |call| call.selected_tools orelse &.{},
        .execute, .wait => |cell| cell.host_tools,
        else => &.{},
    };
    for (listed) |t| size += t.len * 6 + 3;
    std.debug.assert(size >= body + listed.len * 3);
    const context_bytes: u64 = c.model.len + c.session_id.len + c.call_id.len +
        (if (c.turn_id) |t| t.len else 0) + (if (c.host_context) |h| h.len else 0);
    return @intCast(@min(size + 6 * context_bytes + 512, std.math.maxInt(u32)));
}

pub fn writeOperation(out: *json.Out, operation: Operation) json.Error!void {
    const before = out.len;
    defer std.debug.assert(out.len - before <= operationSize(operation));
    switch (operation) {
        .call => |c| {
            try out.raw("{\"Call\":{\"name\":");
            try out.string(c.name);
            try out.raw(",\"input\":");
            try out.raw(c.input);
            try out.raw(",\"context\":");
            try writeContext(out, c.context);
            if (c.selected_tools) |tools| try names(out, ",\"selected_tools\":[", tools);
            if (c.run_time_ms) |ms| {
                try out.raw(",\"run_time_ms\":");
                try out.int(ms);
            }
            try out.raw("}}");
        },
        .cancel_turn => |c| {
            try out.raw("{\"CancelTurn\":{\"session_id\":");
            try out.string(c.session_id);
            if (c.turn_id) |t| {
                try out.raw(",\"turn_id\":");
                try out.string(t);
            }
            try out.raw("}}");
        },
        .cancel => |s| try session(out, "Cancel", s),
        .begin_turn => |s| try session(out, "BeginTurn", s),
        .cancel_call => |c| {
            try out.raw("{\"CancelCall\":{\"session_id\":");
            try out.string(c.session_id);
            try out.raw(",\"call_id\":");
            try out.string(c.call_id);
            try out.raw("}}");
        },
        .end_turn => |e| {
            try out.raw("{\"EndTurn\":{\"session_id\":");
            try out.string(e.session_id);
            try out.raw(",\"turn_id\":");
            try out.string(e.turn_id);
            try out.raw(",\"hook_event_name\":");
            try out.string(e.hook_event_name);
            try out.raw("}}");
        },
        .capabilities => try out.raw("\"Capabilities\""),
        .host_info => try out.raw("\"HostInfo\""),
        .execute, .wait => |cell| {
            try out.raw(
                if (operation == .execute) "{\"Execute\":{\"input\":" else "{\"Wait\":{\"input\":",
            );
            try out.raw(cell.input);
            try out.raw(",\"context\":");
            try writeContext(out, cell.context);
            try out.raw(",\"harness\":");
            try out.string(cell.harness);
            if (cell.host_tools.len > 0) try names(out, ",\"host_tools\":[", cell.host_tools);
            try out.raw("}}");
        },
        .cell_step => |step| {
            try cellHead(out, "CellStep", step.session_id, step.run);
            inline for (.{ "op", "at", "max_checks", "memory_bytes" }) |name| {
                try out.raw(",\"" ++ name ++ "\":");
                try out.int(@field(step, name));
            }
            if (step.more) try out.raw(",\"more\":true");
            try out.raw(",\"data\":");
            try out.string(step.data);
            try out.raw("}}");
        },
        .cell_read => |read| {
            try cellHead(out, "CellRead", read.session_id, read.run);
            try out.raw(",\"op\":");
            try out.int(read.op);
            try out.raw(",\"at\":");
            try out.int(read.at);
            try out.raw("}}");
        },
        .cell_drop => |drop| {
            try cellHead(out, "CellDrop", drop.session_id, drop.run);
            if (drop.op) |op| {
                try out.raw(",\"op\":");
                try out.int(op);
            }
            try out.raw("}}");
        },
    }
}

/// The start of a cell operation, up to its `run`.
fn cellHead(out: *json.Out, name: []const u8, session_id: []const u8, run: u64) json.Error!void {
    std.debug.assert(name.len > 0);
    std.debug.assert(run > 0);
    try out.raw("{\"");
    try out.raw(name);
    try out.raw("\":{\"session_id\":");
    try out.string(session_id);
    try out.raw(",\"run\":");
    try out.int(run);
}

/// `head`, then `list` as JSON strings and the closing bracket.
fn names(out: *json.Out, head: []const u8, list: []const []const u8) json.Error!void {
    std.debug.assert(head.len > 0);
    std.debug.assert(head[head.len - 1] == '[');
    try out.raw(head);
    for (list, 0..) |t, i| {
        if (i > 0) try out.byte(',');
        try out.string(t);
    }
    try out.byte(']');
}

/// The `callback` frame a hand sends for a cell's call to the brain's host tool `name`: `input`
/// is the call's input JSON, and `call_id` the id the brain's engine gives the same nested call.
/// zeptos's own use of the frame: `freeform` is false, and `context` holds only `call_id`.
pub fn writeCallback(
    out: *json.Out,
    callback: u64,
    name: []const u8,
    input: []const u8,
    call_id: []const u8,
) json.Error!void {
    const before = out.len;
    try out.raw("{\"type\":\"callback\",\"id\":");
    try out.int(callback);
    try out.raw(",\"name\":");
    try out.string(name);
    try out.raw(",\"input\":");
    try out.raw(input);
    try out.raw(",\"freeform\":false,\"context\":{\"call_id\":");
    try out.string(call_id);
    try out.raw("}}");
    std.debug.assert(out.len - before > name.len + input.len + call_id.len);
    std.debug.assert(out.buffer[out.len - 1] == '}');
}

/// The `callback_result` frame a brain sends for the `callback` frame numbered `callback`: the host
/// tool's text as `Ok`,
/// or as `Err` when the tool failed.
pub fn writeCallbackResult(
    out: *json.Out,
    callback: u64,
    failed: bool,
    text: []const u8,
) json.Error!void {
    try out.raw("{\"type\":\"callback_result\",\"id\":");
    try out.int(callback);
    const before = out.len;
    try out.raw(if (failed) ",\"result\":{\"Err\":" else ",\"result\":{\"Ok\":");
    try out.string(text);
    try out.raw("}}");
    std.debug.assert(out.len - before >= text.len + 2);
}

/// The `callback_cancel` frame a hand sends once the cell that made the `callback` frame numbered
/// `callback` ends.
pub fn writeCallbackCancel(out: *json.Out, callback: u64) json.Error!void {
    try out.raw("{\"type\":\"callback_cancel\",\"id\":");
    try out.int(callback);
    try out.byte('}');
}

fn session(out: *json.Out, name: []const u8, session_id: []const u8) json.Error!void {
    // The name is a serde variant: a literal that needs no escape.
    std.debug.assert(name.len > 0);
    std.debug.assert(std.ascii.isUpper(name[0]));
    try out.raw("{\"");
    try out.raw(name);
    try out.raw("\":{\"session_id\":");
    try out.string(session_id);
    try out.raw("}}");
}

fn writeContext(out: *json.Out, c: Context) json.Error!void {
    const before = out.len;
    try out.raw("{\"model\":");
    try out.string(c.model);
    try out.raw(",\"session_id\":");
    try out.string(c.session_id);
    try out.raw(",\"call_id\":");
    try out.string(c.call_id);
    try out.raw(",\"turn_id\":");
    if (c.turn_id) |t| try out.string(t) else try out.raw("null");
    try out.raw(",\"output_token_budget\":");
    try out.int(c.output_token_budget);
    try out.raw(",\"instruction_revision\":");
    if (c.instruction_revision) |r| try out.int(r) else try out.raw("null");
    try out.raw(",\"host_context\":");
    if (c.host_context) |h| try out.string(h) else try out.raw("null");
    try out.byte('}');
    std.debug.assert(out.buffer[before] == '{');
    std.debug.assert(out.len - before > c.model.len + c.session_id.len + c.call_id.len);
}

/// A tool's output read from a reply.
pub const Output = struct {
    /// The text the model reads, or the JSON array of content blocks when `blocks`.
    output: []const u8,
    blocks: bool,
    success: bool,
    structured_result: ?[]const u8,
    metadata: ?[]const u8,
};

/// Rebuilds a compact reply's output: an `output_prefix`
/// joined with the structured result's `output`, or the structured result's JSON text when
/// the hand left the output out because it equals that text.
pub fn outputFromWire(arena: std.mem.Allocator, value: []const u8) Error!Output {
    const T = struct {
        output: json.Raw = .{},
        output_prefix: json.Raw = .{},
        success: ?bool = null,
        structured_result: json.Raw = .{},
        metadata: json.Raw = .{},
    };
    const w = json.parse(T, arena, value) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
    const structured = optional(w.structured_result);
    var out: Output = .{
        .output = undefined,
        .blocks = false,
        .success = w.success orelse return error.MissingField,
        .structured_result = if (structured) |s| (if (eql(s, "null")) null else s) else null,
        .metadata = if (optional(w.metadata)) |m| (if (eql(m, "null")) null else m) else null,
    };
    if (optional(w.output)) |text| {
        if (text[0] == '[') {
            out.output = text;
            out.blocks = true;
            return out;
        }
        out.output = (json.parse(json.String, arena, text) catch return error.Malformed).value;
        return out;
    }
    if (optional(w.output_prefix)) |head_bytes| {
        const head = json.parse(json.String, arena, head_bytes) catch return error.Malformed;
        const S = struct { output: ?json.String = null };
        const s = json.parse(
            S,
            arena,
            structured orelse return error.Malformed,
        ) catch return error.Malformed;
        const tail = (s.output orelse return error.Malformed).value;
        out.output = try std.mem.concat(arena, u8, &.{ head.value, tail });
        std.debug.assert(out.output.len == head.value.len + tail.len);
        return out;
    }
    out.output = structured orelse return error.MissingField;
    return out;
}

const testing = std.testing;
const recorded = @embedFile("fixtures/hand_direct_exec.frames");

test "every recorded frame decodes, and the brain's frames encode to the recorded bytes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, recorded, "\n"), '\n');
    var kinds: std.ArrayList([]const u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (lines.next()) |line| {
        const space = std.mem.indexOfScalar(u8, line, ' ').?;
        const text = line[space + 1 ..];
        const frame = try decode(arena, text, 67108864);
        try kinds.append(arena, @tagName(frame));
        // The brain's ledger frames, written again from what was read, equal the recorded bytes.
        var out: json.Out = .init(&buf);
        switch (frame) {
            .ack => |ids| {
                try testing.expectEqual(0, ids.len);
                try hands.writeAck(&out, &.{});
            },
            .request => |r| {
                try testing.expectEqual(@as(?u64, 67108864), r.flags.max_frame_bytes);
                try testing.expect(
                    r.flags.compact and r.flags.output_prefix and r.flags.answers and
                        r.flags.asks and r.flags.shared_images and !r.flags.resumable,
                );
                try hands.writeRequest(&out, r.id, r.operation, r.flags);
            },
            .catalog => |c| {
                // The hand's 12 tools, its name, and every capability the recorded hand sends.
                const defs = try std.json.parseFromSliceLeaky(
                    std.json.Value,
                    arena,
                    c.definitions,
                    .{},
                );
                try testing.expectEqual(12, defs.array.items.len);
                try testing.expectEqualStrings("h1", c.name.?);
                try testing.expectEqual(@as(?u64, 67108864), c.max_frame_bytes);
                try testing.expect(
                    c.resumable and c.tool_selection and c.cancels_calls and
                        c.caches_local_tools and c.job_notices and !c.tools_only,
                );
                try testing.expect(
                    std.mem.startsWith(u8, c.environment.?, "{\"platform\":\"linux\""),
                );
                continue;
            },
            .reply => |r| {
                try testing.expect(r.result == .ok);
                if (r.id == 3175391999199813) try testing.expectEqualStrings("null", r.result.ok);
                if (r.id == 3175391999199812) try testing.expect(
                    std.mem.indexOf(u8, r.result.ok, "\"output\":\"hi\\n\"") != null,
                );
                continue;
            },
            else => return error.UnexpectedFrame,
        }
        try testing.expectEqualStrings(text, out.written());
    }
    const want = [_][]const u8{ "ack", "request", "request", "catalog", "reply", "reply" };
    try testing.expectEqual(want.len, kinds.items.len);
    for (want, kinds.items) |w, k| try testing.expectEqualStrings(w, k);
}

test "each frame type reads with its required fields and defaults" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // The type key may come last, and an unknown key is skipped.
    const late = try decode(a, "{\"id\":7,\"x\":1,\"update\":{\"p\":2},\"type\":\"update\"}", 1024);
    try testing.expectEqualStrings("{\"p\":2}", late.update.update);
    // `Ok` with null is a value, `Err` carries the message, and neither is malformed.
    try testing.expectEqualStrings(
        "null",
        (try decode(
            a,
            "{\"type\":\"callback_result\",\"id\":1,\"result\":{\"Ok\":null}}",
            1024,
        )).callback_result.result.ok,
    );
    try testing.expectEqualStrings(
        "no",
        (try decode(
            a,
            "{\"type\":\"reply\",\"id\":1,\"result\":{\"Err\":\"no\"}}",
            1024,
        )).reply.result.err,
    );
    try testing.expectError(
        error.Malformed,
        decode(a, "{\"type\":\"reply\",\"id\":1,\"result\":{}}", 1024),
    );
    try testing.expectError(
        error.Malformed,
        decode(a, "{\"type\":\"reply\",\"id\":1,\"result\":{\"Ok\":1,\"Err\":\"x\"}}", 1024),
    );
    // Required fields: a reply's result, a callback's freeform and context, an update's value.
    try testing.expectError(error.MissingField, decode(a, "{\"type\":\"reply\",\"id\":1}", 1024));
    try testing.expectError(
        error.MissingField,
        decode(
            a,
            "{\"type\":\"callback\",\"id\":1,\"name\":\"n\",\"input\":{},\"context\":{}}",
            1024,
        ),
    );
    try testing.expectError(
        error.MissingField,
        decode(
            a,
            "{\"type\":\"detached_update\",\"session_id\":\"s\",\"origin_call_id\":\"c\"}",
            1024,
        ),
    );
    try testing.expectError(error.MissingField, decode(a, "{\"id\":1}", 1024));
    // Absent flags read false, and lists of ids read in order.
    const cb = (try decode(
        a,
        "{\"type\":\"callback\",\"id\":2,\"name\":\"Read\",\"input\":\"x\",\"freeform\":true,\"c" ++
            "ontext\":{}}",
        1024,
    )).callback;
    try testing.expect(cb.freeform and !cb.compact and !cb.asked and cb.hand == null);
    try testing.expectEqualSlices(
        u64,
        &.{ 3, 1 },
        (try decode(a, "{\"type\":\"resume\",\"pending\":[3,1]}", 1024)).@"resume",
    );
    try testing.expectEqual(Frame.move, try decode(a, "{\"type\":\"move\"}", 1024));
    try testing.expectEqual(
        @as(u64, 9),
        (try decode(a, "{\"type\":\"callback_cancel\",\"id\":9}", 1024)).callback_cancel,
    );
    // A repeated key, an unknown type, and a frame one byte over the limit are refused.
    try testing.expectError(
        error.Malformed,
        decode(a, "{\"type\":\"ack\",\"ids\":[],\"ids\":[]}", 1024),
    );
    try testing.expectError(error.UnknownType, decode(a, "{\"type\":\"hello\"}", 1024));
    const ack = "{\"type\":\"ack\",\"ids\":[]}";
    try testing.expectError(error.TooLarge, decode(a, ack, ack.len - 1));
    _ = try decode(a, ack, ack.len);
}

test "the brain's operations are serde's bytes, and a compact reply rebuilds the output the model read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var lines = std.mem.splitScalar(u8, recorded, '\n');
    var ops: [2][]const u8 = undefined;
    var replies: [2][]const u8 = undefined;
    var n_ops: u32 = 0;
    var n_replies: u32 = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        switch (try decode(a, line[std.mem.indexOfScalar(u8, line, ' ').? + 1 ..], 1 << 26)) {
            .request => |r| {
                ops[n_ops] = r.operation;
                n_ops += 1;
            },
            .reply => |r| {
                replies[n_replies] = r.result.ok;
                n_replies += 1;
            },
            else => {},
        }
    }
    var buf: [1024]u8 = undefined;
    // The recorded `Call` and `CancelTurn` operations, written from their fields.
    var out: json.Out = .init(&buf);
    const session_id = "01a1f816-d94e-7000-91ed-b64012a98ba9";
    try writeOperation(&out, .{ .call = .{ .name = "exec_command", .input = "{\"cmd\":\"echo hi\"}", .context = .{
        .model = "custom-gpt",
        .session_id = session_id,
        .call_id = "call_zcEcho",
        .turn_id = session_id ++ ":1",
        .output_token_budget = 2500,
        .host_context = "01a1f816-d950-7001-b85f-9b95aeccf0c5",
    } } });
    try testing.expectEqualStrings(ops[0], out.written());
    out = .init(&buf);
    try writeOperation(&out, .{ .cancel_turn = .{ .session_id = session_id } });
    try testing.expectEqualStrings(ops[1], out.written());
    // The unit variants are strings, and the rest one-key objects.
    out = .init(&buf);
    try writeOperation(&out, .capabilities);
    try testing.expectEqualStrings("\"Capabilities\"", out.written());
    out = .init(&buf);
    try writeOperation(&out, .{ .cancel_call = .{ .session_id = "s", .call_id = "c" } });
    try testing.expectEqualStrings(
        "{\"CancelCall\":{\"session_id\":\"s\",\"call_id\":\"c\"}}",
        out.written(),
    );
    // The exec reply carries an output prefix, and the joined text is the
    // `function_call_output` the brain sent the model in its next request.
    const exec = try outputFromWire(a, replies[0]);
    try testing.expectEqualStrings(
        "Chunk ID: e5bd20\nWall time: 0.0075 seconds\nProcess exited with code 0\nOriginal " ++
            "token count: 1\nOutput:\nhi\n",
        exec.output,
    );
    try testing.expect(exec.success and !exec.blocks and exec.metadata == null);
    // A structured result whose JSON text is the output, a plain output, and blocks.
    const same = try outputFromWire(
        a,
        "{\"success\":true,\"structured_result\":{\"a\":1},\"metadata\":null}",
    );
    try testing.expectEqualStrings("{\"a\":1}", same.output);
    try testing.expectEqualStrings("{\"a\":1}", same.structured_result.?);
    const plain = try outputFromWire(
        a,
        "{\"output\":\"x\\ny\",\"success\":false,\"structured_result\":null,\"metadata\":{\"m\":" ++
            "2}}",
    );
    try testing.expectEqualStrings("x\ny", plain.output);
    try testing.expect(!plain.success and plain.structured_result == null);
    try testing.expectEqualStrings("{\"m\":2}", plain.metadata.?);
    const blocks = try outputFromWire(
        a,
        "{\"output\":[{\"type\":\"text\",\"text\":\"t\"}],\"success\":true}",
    );
    try testing.expect(blocks.blocks);
    // A prefix without a structured output string is refused. Shared images leave the output
    // blocks as they are.
    try testing.expectError(
        error.Malformed,
        outputFromWire(
            a,
            "{\"output_prefix\":\"p\",\"success\":true,\"structured_result\":{\"o\":1}}",
        ),
    );
    const shared = try outputFromWire(
        a,
        "{\"output\":[{\"type\":\"image\",\"image_url\":\"u\"}],\"output_images\":{\"/i\":0},\"s" ++
            "uccess\":true,\"structured_result\":{\"i\":null}}",
    );
    try testing.expectEqualStrings("[{\"type\":\"image\",\"image_url\":\"u\"}]", shared.output);
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var text_buffer: [32768]u8 = undefined;
    const text = text_buffer[0..smith.slice(&text_buffer)];
    const max: u64 = smith.value(u16);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const frame = decode(arena.allocator(), text, max) catch |err| {
        // The size check comes before any parse, and only it refuses for size.
        try testing.expectEqual(text.len > max, err == error.TooLarge);
        return;
    };
    try testing.expect(text.len <= max);
    // `std.json`, an independent reader, must agree that a decoded frame is one JSON object whose
    // string `type` names the frame decoded. A key repeated inside a kept value or among skipped
    // keys is no error, as serde reads them, so std.json keeps the first of each.
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        text,
        .{ .duplicate_field_behavior = .use_first },
    );
    defer parsed.deinit();
    try testing.expect(parsed.value == .object);
    try testing.expectEqualStrings(@tagName(frame), parsed.value.object.get("type").?.string);
}

/// The recorded frames as corpus entries: each frame's length as a little-endian u32, the
/// frame, then a `max_frame_bytes` of 65,535 as a u64, which is how `Smith` reads `slice` and
/// `value`.
const recorded_corpus = blk: {
    @setEvalBranchQuota(1_000_000);
    var entries: []const []const u8 = &.{};
    var lines = std.mem.splitScalar(u8, recorded, '\n');
    while (lines.next()) |line| {
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const frame = line[space + 1 ..];
        const bytes = std.mem.toBytes(
            std.mem.nativeToLittle(u32, frame.len),
        ) ++ frame[0..frame.len].* ++
            std.mem.toBytes(std.mem.nativeToLittle(u64, 65535));
        const copy = bytes;
        entries = entries ++ .{@as([]const u8, &copy)};
    }
    break :blk entries;
};

test "fuzz: a decoded frame is one JSON object with a type, and only size refuses for size" {
    // Fuzzed with `zig build fuzz --fuzz=N`. Without it, the corpus runs once: the six frames
    // that the brain and its hand exchanged in tests/golden/hand-direct-exec.
    // Then the ack frame of 29 bytes at both sides of its size bound, and an update whose kept
    // value and skipped keys repeat a key, which decodes.
    const ack = "{\"type\":\"ack\",\"ids\":[]}";
    const le = std.mem.nativeToLittle;
    const at_bound = std.mem.toBytes(
        le(u32, ack.len),
    ) ++ ack.* ++ std.mem.toBytes(le(u64, ack.len));
    const past_bound = std.mem.toBytes(
        le(u32, ack.len),
    ) ++ ack.* ++ std.mem.toBytes(le(u64, ack.len - 1));
    const repeated = "{\"type\":\"update\",\"x\":1,\"x\":2,\"id\":1,\"update\":{\"a\":1,\"a\":2}}";
    const repeated_entry = std.mem.toBytes(
        le(u32, repeated.len),
    ) ++ repeated.* ++ std.mem.toBytes(le(u64, 65535));
    try testing.fuzz(
        {},
        fuzzOne,
        .{ .corpus = recorded_corpus ++ .{ &at_bound, &past_bound, &repeated_entry } },
    );
}
