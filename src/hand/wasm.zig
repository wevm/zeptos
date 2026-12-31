//! The brain's hand frames as a wasm32-freestanding module for JavaScript hosts, built by
//! `zig build hand-wasm` into `zeptos-hand.wasm`. A JavaScript brain, the TypeScript `hand()`
//! plugin, writes its requests and reads the hand's frames here, with the code `zeptos exec
//! --runner-connect` runs (`src/host/hand.zig` and `src/host/drive.zig`): `core.remote` writes each
//! operation and reads each frame, and `core.hands` writes the request with its flags. The host
//! owns
//! the connection.
//!
//! All sizes and pointers are u32 offsets into this module's memory. Strings are UTF-8 byte
//! ranges given as a pointer and a length. Request ids are u64. A result is a nonzero u32, and 0
//! means out of memory or a wrong argument.
//!
//! Exports:
//!
//! - `zh_allocate(len) -> ptr` and `zh_free(ptr, len)`: memory for arguments.
//! - `zh_call(id, resumable, harness, model, session, call_id, turn, host_context, name, input) ->
//! result`:
//!   the `request` frame of a `Call`, each string a pointer and a length. `resumable` has
//!   bit 0 set for a hand whose catalog says `resumable`, and bit 1 for a `Write` of a session
//!   without a past, each of which sets its flag in the request. `turn` counts the session's
//!   turns from 1 and names the `turn_id`. `harness`, `codex` or `claude`, picks the output token
//!   budget (`core.remote.outputTokenBudget`). The frame is the result's text.
//! - `zh_cell(id, resumable, harness, model, session, call_id, turn, host_context, name, input,
//! host_tools) -> result`:
//!   the `request` frame of an `Execute`, or of a `Wait` when `name` is `wait`, that runs a Code
//!   Mode call on a hand that runs cells (`src/hand/cells.zig`). `input` is the call's input JSON,
//!   `harness` names the texts and yields the cell takes, and `host_tools` the brain's host tools,
//!   joined by newlines, which the cell calls through `callback` frames.
//! - `zh_callback_result(id, failed, text) -> result`: the `callback_result` frame that answers
//!   `callback` frame `id` with a host tool's text, as `Err` when `failed` is 1.
//! - `zh_cell_reply(text, id) -> result`: as `zh_reply`, with the cell's output JSON as the text,
//!   which the engine takes as the call's result (`handCell` in `src/host/drive.zig`).
//! - `zh_cell_step(id, resumable, session, run, op, at, payload, more, max_checks, memory_bytes) ->
//! result`:
//!   the `request` frame of a `CellStep`, one piece of a cell operation of the brain's engine
//!   (`src/host/cell_steps.zig`). `payload` is the piece's bytes, which the frame holds in base64.
//! - `zh_cell_read(id, resumable, session, run, op, at) -> result` and
//!   `zh_cell_drop(id, session, run, op) -> result`: the frames of a `CellRead` and a `CellDrop`,
//!   whose `op` 0 drops every cell of the session.
//! - `zh_value(text, id) -> result`: as `zh_reply`, with the reply's JSON value as the text.
//! - `zh_cancel_turn(id, resumable, session) -> result`: the `request` frame of a `CancelTurn`.
//! - `zh_catalog(text) -> result`: kind 0 for a `catalog` frame, with the hand's name as the text
//!   (`hand` when it names none), its tool count as the value, and its workspace as the extra
//!   text, present when `zh_result_extra` is 1, and `zh_result_error` 1 when it says
//!   `tools_only`, so the hand runs no cells. Kind 1 for any other frame or bytes.
//! - `zh_reply(text, id) -> result`: kind 0 for the reply to request `id`, its text what the model
//!   reads and `zh_result_error` 1 when the call failed or the hand answered `Err`. Kind 1 for
//!   another frame, which the brain skips. Kind 2 for bytes that are not a frame, or a reply that
//!   does not rebuild, which end the call as `zeptos` ends it.
//! - `zh_offload_tool(hands) -> result`: the `run_on_hand` tool (`src/core/offload.zig`) for the described
//!   hands, `[{"id","description"}]`: its description as the text, its input's JSON Schema as the
//!   extra text.
//! - `zh_offload_open(input, own, key) -> handle`: one call of it, with the model's input JSON,
//!   the id of the hand that runs the turn, and a random `key`.
//! - `zh_offload_hand(handle) -> result`: the id of the hand to reach as the text, or
//!   `zh_result_error` 1 with the call's result.
//! - `zh_offload_start(handle, found, here, there) -> result` and
//!   `zh_offload_next(handle, failed, reply) -> result`: the next step. Kind 1 runs `sh.command`
//!   with the text as input on the turn's hand and kind 2 on the other, whose reply goes to
//!   `zh_offload_next`, `failed` 1 when it is an error. Kind 0 ends the call with its result.
//!   `found` is 0 when no such hand answers, and `here` and `there` are the workspaces'
//!   directories.
//! - `zh_offload_close(handle)`: frees the call.
//! - Result accessors: `zh_result_kind`, `zh_result_error`, `zh_result_value`, `zh_result_ptr`
//!   and `zh_result_len` (the text), `zh_result_extra`, `zh_result_extra_ptr` and
//!   `zh_result_extra_len`, and `zh_result_free`.
const std = @import("std");
const core = @import("core");

const remote = core.remote;
const json = core.json;
const offload = core.offload;
const assert = std.debug.assert;
const gpa = @import("wasm_heap").allocator(512 << 10);

/// The flags `zeptos` sends on every request, as `tests/golden/hand-direct-exec` records them, with
/// `resumable` set for a hand that keeps replies.
const flags: core.hands.Flags = .{
    .max_frame_bytes = 64 << 20,
    .compact = true,
    .output_prefix = true,
    .answers = true,
    .asks = true,
    .shared_images = true,
};

const Result = struct {
    kind: u32 = 0,
    err: bool = false,
    value: u32 = 0,
    text: []u8 = &.{},
    extra: ?[]u8 = null,
};

fn bytesOf(ptr: ?[*]const u8, len: u32) ?[]const u8 {
    if (len == 0) return "";
    return (ptr orelse return null)[0..len];
}

fn result(r: Result) ?*Result {
    // Kinds 0 to 2 are the only ones a result carries.
    assert(r.kind <= 2);
    if (r.kind != 0) assert(r.extra == null);
    const out = gpa.create(Result) catch {
        gpa.free(r.text);
        if (r.extra) |e| gpa.free(e);
        return null;
    };
    out.* = r;
    return out;
}

fn text(kind: u32, err: bool, bytes: []const u8) ?*Result {
    return result(.{ .kind = kind, .err = err, .text = gpa.dupe(u8, bytes) catch return null });
}

/// Writes `operation` inside a `request` frame with id `id`.
fn request(id: u64, bits: u32, operation: remote.Operation, size: u32) ?*Result {
    assert(size > 0);
    if (bits > 3) return null;
    const op_buf = gpa.alloc(u8, size) catch return null;
    defer gpa.free(op_buf);
    var op: json.Out = .init(op_buf);
    remote.writeOperation(&op, operation) catch return null;
    const frame_buf = gpa.alloc(u8, op.written().len + 512) catch return null;
    var out: json.Out = .init(frame_buf);
    var with = flags;
    with.resumable = bits & 1 != 0;
    with.fresh = bits & 2 != 0;
    core.hands.writeRequest(&out, id, op.written(), with) catch unreachable;
    assert(out.written().len > op.written().len);
    const frame = gpa.realloc(frame_buf, out.written().len) catch frame_buf[0..out.written().len];
    return result(.{ .text = frame });
}

export fn zh_allocate(len: u32) ?[*]u8 {
    const bytes = gpa.alloc(u8, len) catch return null;
    assert(bytes.len == len);
    return bytes.ptr;
}

export fn zh_free(ptr: ?[*]u8, len: u32) void {
    const p = ptr orelse return;
    gpa.free(p[0..len]);
}

export fn zh_call(
    id: u64,
    resumable: u32,
    harness_ptr: ?[*]const u8,
    harness_len: u32,
    model_ptr: ?[*]const u8,
    model_len: u32,
    session_ptr: ?[*]const u8,
    session_len: u32,
    call_id_ptr: ?[*]const u8,
    call_id_len: u32,
    turn: u32,
    host_context_ptr: ?[*]const u8,
    host_context_len: u32,
    name_ptr: ?[*]const u8,
    name_len: u32,
    input_ptr: ?[*]const u8,
    input_len: u32,
) ?*Result {
    const harness = bytesOf(harness_ptr, harness_len) orelse return null;
    const model = bytesOf(model_ptr, model_len) orelse return null;
    const session = bytesOf(session_ptr, session_len) orelse return null;
    const call_id = bytesOf(call_id_ptr, call_id_len) orelse return null;
    const host_context = bytesOf(host_context_ptr, host_context_len) orelse return null;
    const name = bytesOf(name_ptr, name_len) orelse return null;
    const input = bytesOf(input_ptr, input_len) orelse return null;
    var turn_buf: [512]u8 = undefined;
    const turn_id = std.fmt.bufPrint(&turn_buf, "{s}:{d}", .{ session, turn }) catch return null;
    assert(turn_id.len > session.len);
    // An escaped string takes at most 6 bytes a byte, and the rest of the operation fits 1 KiB.
    const size = input.len + 6 * (model.len + session.len + call_id.len + host_context.len +
        name.len + turn_id.len) + 1024;
    assert(size > input.len);
    return request(id, resumable, .{
        .call = .{
            .name = name,
            .input = input,
            .context = .{
                .model = model,
                .session_id = session,
                .call_id = call_id,
                .turn_id = turn_id,
                .output_token_budget = remote.outputTokenBudget(harness, model),
                .host_context = host_context,
            },
            .selected_tools = remote.selectedTools(harness),
        },
    }, std.math.cast(u32, size) orelse return null);
}

export fn zh_cell(
    id: u64,
    resumable: u32,
    harness_ptr: ?[*]const u8,
    harness_len: u32,
    model_ptr: ?[*]const u8,
    model_len: u32,
    session_ptr: ?[*]const u8,
    session_len: u32,
    call_id_ptr: ?[*]const u8,
    call_id_len: u32,
    turn: u32,
    host_context_ptr: ?[*]const u8,
    host_context_len: u32,
    name_ptr: ?[*]const u8,
    name_len: u32,
    input_ptr: ?[*]const u8,
    input_len: u32,
    host_tools_ptr: ?[*]const u8,
    host_tools_len: u32,
) ?*Result {
    const harness = bytesOf(harness_ptr, harness_len) orelse return null;
    const model = bytesOf(model_ptr, model_len) orelse return null;
    const session = bytesOf(session_ptr, session_len) orelse return null;
    const call_id = bytesOf(call_id_ptr, call_id_len) orelse return null;
    const host_context = bytesOf(host_context_ptr, host_context_len) orelse return null;
    const name = bytesOf(name_ptr, name_len) orelse return null;
    const input = bytesOf(input_ptr, input_len) orelse return null;
    const host_tools = bytesOf(host_tools_ptr, host_tools_len) orelse return null;
    var turn_buf: [512]u8 = undefined;
    const turn_id = std.fmt.bufPrint(&turn_buf, "{s}:{d}", .{ session, turn }) catch return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    if (host_tools.len > 0) {
        var it = std.mem.splitScalar(u8, host_tools, '\n');
        while (it.next()) |n| names.append(arena.allocator(), n) catch return null;
        assert(names.items.len == std.mem.count(u8, host_tools, "\n") + 1);
    }
    if (host_tools.len == 0) assert(names.items.len == 0);
    const cell: remote.Operation.Cell = .{ .input = input, .harness = harness, .host_tools = names.items, .context = .{
        .model = model,
        .session_id = session,
        .call_id = call_id,
        .turn_id = turn_id,
        .output_token_budget = remote.outputTokenBudget(harness, model),
        .host_context = host_context,
    } };
    const operation: remote.Operation = if (std.mem.eql(u8, name, "wait")) .{
        .wait = cell,
    } else .{ .execute = cell };
    return request(id, resumable, operation, remote.operationSize(operation));
}

export fn zh_callback_result(
    id: u64,
    failed: u32,
    text_ptr: ?[*]const u8,
    text_len: u32,
) ?*Result {
    const bytes = bytesOf(text_ptr, text_len) orelse return null;
    const buffer = gpa.alloc(u8, bytes.len * 6 + 96) catch return null;
    var out: json.Out = .init(buffer);
    remote.writeCallbackResult(&out, id, failed != 0, bytes) catch unreachable;
    assert(out.written().len > bytes.len);
    const frame = gpa.realloc(buffer, out.written().len) catch buffer[0..out.written().len];
    assert(frame.len == out.written().len);
    return result(.{ .text = frame });
}

export fn zh_cell_reply(text_ptr: ?[*]const u8, text_len: u32, id: u64) ?*Result {
    const bytes = bytesOf(text_ptr, text_len) orelse return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const frame = remote.decode(
        arena.allocator(),
        bytes,
        flags.max_frame_bytes.?,
    ) catch |err| return switch (err) {
        error.OutOfMemory => null,
        else => text(2, false, ""),
    };
    const reply = switch (frame) {
        .reply => |r| if (r.id == id) r else return text(1, false, ""),
        else => return text(1, false, ""),
    };
    return switch (reply.result) {
        .err => |message| text(0, true, message),
        .ok => |value| {
            const Reply = struct { output: json.Raw = .{}, success: bool = false };
            const cell = json.parse(
                Reply,
                arena.allocator(),
                value,
            ) catch |err| return switch (err) {
                error.OutOfMemory => null,
                else => text(2, false, ""),
            };
            return text(0, !cell.success, cell.output.bytes);
        },
    };
}

export fn zh_cell_step(
    id: u64,
    resumable: u32,
    session_ptr: ?[*]const u8,
    session_len: u32,
    run: u64,
    op: u64,
    at: u64,
    payload_ptr: ?[*]const u8,
    payload_len: u32,
    more: u32,
    max_checks: u64,
    memory_bytes: u64,
) ?*Result {
    const session = bytesOf(session_ptr, session_len) orelse return null;
    const payload = bytesOf(payload_ptr, payload_len) orelse return null;
    if (run == 0) return null;
    const encoder = std.base64.standard.Encoder;
    const data = gpa.alloc(u8, encoder.calcSize(payload.len)) catch return null;
    defer gpa.free(data);
    const operation: remote.Operation = .{ .cell_step = .{
        .session_id = session,
        .run = run,
        .op = op,
        .at = at,
        .data = encoder.encode(data, payload),
        .more = more != 0,
        .max_checks = max_checks,
        .memory_bytes = memory_bytes,
    } };
    return request(id, resumable, operation, remote.operationSize(operation));
}

export fn zh_cell_read(
    id: u64,
    resumable: u32,
    session_ptr: ?[*]const u8,
    session_len: u32,
    run: u64,
    op: u64,
    at: u64,
) ?*Result {
    const session = bytesOf(session_ptr, session_len) orelse return null;
    if (run == 0) return null;
    const operation: remote.Operation = .{
        .cell_read = .{ .session_id = session, .run = run, .op = op, .at = at },
    };
    return request(id, resumable, operation, remote.operationSize(operation));
}

export fn zh_cell_drop(
    id: u64,
    session_ptr: ?[*]const u8,
    session_len: u32,
    run: u64,
    op: u64,
) ?*Result {
    const session = bytesOf(session_ptr, session_len) orelse return null;
    if (run == 0) return null;
    const operation: remote.Operation = .{
        .cell_drop = .{ .session_id = session, .run = run, .op = if (op == 0) null else op },
    };
    return request(id, 0, operation, remote.operationSize(operation));
}

export fn zh_cancel_turn(
    id: u64,
    resumable: u32,
    session_ptr: ?[*]const u8,
    session_len: u32,
) ?*Result {
    const session = bytesOf(session_ptr, session_len) orelse return null;
    return request(
        id,
        resumable,
        .{ .cancel_turn = .{ .session_id = session } },
        std.math.cast(u32, 6 * session.len + 64) orelse return null,
    );
}

export fn zh_catalog(text_ptr: ?[*]const u8, text_len: u32) ?*Result {
    const bytes = bytesOf(text_ptr, text_len) orelse return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const frame = remote.decode(
        arena.allocator(),
        bytes,
        flags.max_frame_bytes.?,
    ) catch |err| return switch (err) {
        error.OutOfMemory => null,
        else => text(1, false, ""),
    };
    const catalog = switch (frame) {
        .catalog => |c| c,
        else => return text(1, false, ""),
    };
    const definitions = json.parse(
        []const json.Raw,
        arena.allocator(),
        catalog.definitions,
    ) catch |err| return switch (err) {
        error.OutOfMemory => null,
        else => text(1, false, ""),
    };
    const name = gpa.dupe(u8, catalog.name orelse "hand") catch return null;
    const workspace = if (catalog.workspace) |w| gpa.dupe(u8, w) catch {
        gpa.free(name);
        return null;
    } else null;
    return result(
        .{
            .err = catalog.tools_only,
            .value = @intCast(definitions.len),
            .text = name,
            .extra = workspace,
        },
    );
}

export fn zh_reply(text_ptr: ?[*]const u8, text_len: u32, id: u64) ?*Result {
    const bytes = bytesOf(text_ptr, text_len) orelse return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const frame = remote.decode(
        arena.allocator(),
        bytes,
        flags.max_frame_bytes.?,
    ) catch |err| return switch (err) {
        error.OutOfMemory => null,
        else => text(2, false, ""),
    };
    const reply = switch (frame) {
        .reply => |r| if (r.id == id) r else return text(1, false, ""),
        else => return text(1, false, ""),
    };
    return switch (reply.result) {
        // A refused call answers with the hand's message, as `handTool` in `src/host/drive.zig`.
        .err => |message| text(0, true, message),
        .ok => |value| {
            const output = remote.outputFromWire(
                arena.allocator(),
                value,
            ) catch |err| return switch (err) {
                error.OutOfMemory => null,
                else => text(2, false, ""),
            };
            return text(0, !output.success, output.output);
        },
    };
}

export fn zh_value(text_ptr: ?[*]const u8, text_len: u32, id: u64) ?*Result {
    const bytes = bytesOf(text_ptr, text_len) orelse return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const frame = remote.decode(
        arena.allocator(),
        bytes,
        flags.max_frame_bytes.?,
    ) catch |err| return switch (err) {
        error.OutOfMemory => null,
        else => text(2, false, ""),
    };
    const reply = switch (frame) {
        .reply => |r| if (r.id == id) r else return text(1, false, ""),
        else => return text(1, false, ""),
    };
    return switch (reply.result) {
        .err => |message| text(0, true, message),
        .ok => |value| text(0, false, value),
    };
}

export fn zh_offload_tool(ptr: ?[*]const u8, len: u32) ?*Result {
    const bytes = bytesOf(ptr, len) orelse return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const Hand = struct { id: json.String, description: json.String };
    const read = json.parse([]const Hand, arena.allocator(), bytes) catch return null;
    assert(read.len > 0);
    const hands = arena.allocator().alloc(offload.Described, read.len) catch return null;
    for (hands, read) |*hand, r|
        hand.* = .{ .id = r.id.value, .description = r.description.value };
    const tool = offload.definition(arena.allocator(), hands) catch return null;
    const description = gpa.dupe(u8, tool.description) catch return null;
    const schema = gpa.dupe(u8, tool.input_schema) catch {
        gpa.free(description);
        return null;
    };
    return result(.{ .text = description, .extra = schema });
}

/// One `run_on_hand` call. `step` holds the last step until it is copied out.
const Offload = struct {
    arena: std.heap.ArenaAllocator,
    step: std.heap.ArenaAllocator,
    input: ?offload.Input,
    own: []const u8,
    key: u64,
    call: ?offload.Call = null,

    fn next(self: *Offload, reply: []const u8, failed: bool) ?*Result {
        _ = self.step.reset(.free_all);
        const step = self.call.?.next(self.step.allocator(), reply, failed) catch return null;
        return switch (step) {
            .call => |call| text(@backingInt(call.side), false, call.input),
            .done => |done| text(0, done.is_error, done.text),
        };
    }
};

export fn zh_offload_open(
    input_ptr: ?[*]const u8,
    input_len: u32,
    own_ptr: ?[*]const u8,
    own_len: u32,
    key: u64,
) ?*Offload {
    const input = bytesOf(input_ptr, input_len) orelse return null;
    const own = bytesOf(own_ptr, own_len) orelse return null;
    const self = gpa.create(Offload) catch return null;
    self.* = .{ .arena = .init(gpa), .step = .init(gpa), .input = null, .own = "", .key = key };
    const arena = self.arena.allocator();
    self.own = arena.dupe(u8, own) catch return drop(self);
    const kept = arena.dupe(u8, input) catch return drop(self);
    self.input = offload.Input.read(arena, kept) catch return drop(self);
    return self;
}

fn drop(self: *Offload) ?*Offload {
    zh_offload_close(self);
    return null;
}

export fn zh_offload_hand(handle: ?*const Offload) ?*Result {
    const self = handle orelse return null;
    const input = self.input orelse return text(0, true, offload.invalid_input);
    if (std.mem.eql(u8, input.hand, self.own)) return text(0, true, offload.own_hand);
    return text(0, false, input.hand);
}

export fn zh_offload_start(
    handle: ?*Offload,
    found: u32,
    here_ptr: ?[*]const u8,
    here_len: u32,
    there_ptr: ?[*]const u8,
    there_len: u32,
) ?*Result {
    const self = handle orelse return null;
    if (found == 0) return text(0, true, offload.unknown_hand);
    const here = bytesOf(here_ptr, here_len) orelse return null;
    const there = bytesOf(there_ptr, there_len) orelse return null;
    const arena = self.arena.allocator();
    assert(self.call == null);
    self.call = .init(arena, .{
        .command = self.input.?.command,
        .hand = self.input.?.hand,
        .here = arena.dupe(u8, here) catch return null,
        .there = arena.dupe(u8, there) catch return null,
        .key = self.key,
    });
    return self.next("", false);
}

export fn zh_offload_next(
    handle: ?*Offload,
    failed: u32,
    reply_ptr: ?[*]const u8,
    reply_len: u32,
) ?*Result {
    const self = handle orelse return null;
    return self.next(bytesOf(reply_ptr, reply_len) orelse return null, failed != 0);
}

export fn zh_offload_close(handle: ?*Offload) void {
    const self = handle orelse return;
    self.arena.deinit();
    self.step.deinit();
    gpa.destroy(self);
}

export fn zh_result_kind(r: ?*const Result) u32 {
    return (r orelse return 0).kind;
}

export fn zh_result_error(r: ?*const Result) u32 {
    return @intFromBool((r orelse return 0).err);
}

export fn zh_result_value(r: ?*const Result) u32 {
    return (r orelse return 0).value;
}

export fn zh_result_ptr(r: ?*const Result) ?[*]const u8 {
    return (r orelse return null).text.ptr;
}

export fn zh_result_len(r: ?*const Result) u32 {
    return @intCast((r orelse return 0).text.len);
}

export fn zh_result_extra(r: ?*const Result) u32 {
    return @intFromBool((r orelse return 0).extra != null);
}

export fn zh_result_extra_ptr(r: ?*const Result) ?[*]const u8 {
    return ((r orelse return null).extra orelse return null).ptr;
}

export fn zh_result_extra_len(r: ?*const Result) u32 {
    return @intCast(((r orelse return 0).extra orelse return 0).len);
}

export fn zh_result_free(r: ?*Result) void {
    const out = r orelse return;
    gpa.free(out.text);
    if (out.extra) |e| gpa.free(e);
    gpa.destroy(out);
}
