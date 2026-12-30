//! A hand server's decisions (`server.zig`) as a wasm32-freestanding module for JavaScript hosts,
//! built by `zig build hand-server-wasm` into `zeptos-hand-server.wasm`. The Node hand server,
//! `zeptos/hand`, reads each frame from the brain and writes each reply here, with the code
//! `zeptos hand` runs (`src/host/hand_server.zig`). The host owns the connection and runs each call on
//! its workspace. It is its own module, apart from `zeptos-hand.wasm`, since a brain never
//! loads the pricing rules and the hand protocol's reader.
//!
//! All sizes and pointers are u32 offsets into this module's memory. The Swift binding links
//! the module natively (src/swift.zig), where pointers take the native width and lengths stay
//! u32. Strings are UTF-8 byte ranges given as a pointer and a length. A result is a nonzero u32, and 0 means out of memory
//! or a wrong argument.
//!
//! Exports:
//!
//! - `zs_allocate(len) -> ptr` and `zs_free(ptr, len)`: memory for arguments.
//! - `zs_server_open(options) -> handle`: a hand server (`server.zig`) from JSON options:
//!   `name`, `workspace`, `platform`, `os_version`, `shell`, `is_git`, `runtime_id`, and
//!   `pricing`, a rules file's text or null. 0 when out of memory or the options do not read.
//! - `zs_server_pricing_error(options) -> result`: kind 0 with the rules file's error text, or
//!   kind 1 when it reads.
//! - `zs_server_catalog(handle) -> result`: the `catalog` frame.
//! - `zs_server_receive(handle, text) -> result`: what to do with one frame from the brain, as
//!   JSON: `send` (frames), `start` (a call or null), `stop` (request ids), and `after` (a frame or
//!   null). Request ids and budgets are decimal strings, since a JavaScript number holds 53
//!   bits. A call is `{"id","session","turn","call_id","name","input","notices_ms","budget","background",
//!   "model","compact","output_prefix","resumable"}`, with `input` the raw JSON as a string and
//!   `notices_ms` and `budget` null when unset.
//! - `zs_server_finish(handle, call, ran) -> result`: the reply frame of `call`, the JSON
//!   `receive` returned, which ended as `ran`: `{"output":T,"is_error":B,"notices":[...]}`,
//!   `{"notices":[...],"busy":B}`, or `{"cancelled":true}`.
//! - `zs_server_stamp(handle, text) -> result`: the frame as it goes to the wire, with its charge.
//! - `zs_server_cell_answer(handle, op, status, text) -> result`: cell operation `op`, a decimal
//!   string, ended with `status` and `text`, as `server.zig`'s `cellAnswer`. The result is an
//! action
//!   as `zs_server_receive` writes it.
//! - `zs_server_disconnected(handle) -> result`: the connection ended, and the result is the cell
//!   operations to carry out, as an action's `cell`.
//! - `zs_server_close(handle)`.
//!
//! An action's `cell` lists the cell operations (`cells.zig`) in order, each
//! `{"id","kind","stream","payload"}` with `kind` one of `cell`, `tool`, `wait`, and `cancel`,
//! ids as decimal strings, and for `tool` the nested call as a call `zs_server_receive` writes,
//! under `call`, whose reply goes to `zs_server_cell_answer`.
//! - Result accessors: `zs_result_error`, `zs_result_kind`, `zs_result_ptr` and `zs_result_len`
//!   (the text), and `zs_result_free`.
const std = @import("std");
const core = @import("core");

const json = core.json;
const assert = std.debug.assert;
const server = @import("server.zig");
const gpa = @import("wasm_heap").allocator(512 << 10);

comptime {
    // A `u32` length is the pointer-sized integer of wasm32, so the exports keep their signature.
    // The Swift binding links the module natively (src/swift.zig) on 64-bit targets, where
    // lengths narrow with a check instead.
    assert(@bitSizeOf(*u8) == 32 or @bitSizeOf(*u8) == 64);
}

const Result = struct {
    kind: u32 = 0,
    err: bool = false,
    text: []u8 = &.{},
};

fn bytesOf(ptr: ?[*]const u8, len: u32) ?[]const u8 {
    if (len == 0) return "";
    return (ptr orelse return null)[0..len];
}

fn text(kind: u32, err: bool, bytes: []const u8) ?*Result {
    const owned = gpa.dupe(u8, bytes) catch return null;
    const out = gpa.create(Result) catch {
        gpa.free(owned);
        return null;
    };
    out.* = .{ .kind = kind, .err = err, .text = owned };
    assert(out.text.len == bytes.len);
    // Kinds 0 and 1 are the only ones a result carries.
    assert(kind <= 1);
    return out;
}

export fn zs_allocate(len: u32) ?[*]u8 {
    if (len == 0) return null;
    const bytes = gpa.alloc(u8, len) catch return null;
    assert(bytes.len == len);
    return bytes.ptr;
}

export fn zs_free(ptr: ?[*]u8, len: u32) void {
    if (len == 0) return;
    gpa.free((ptr orelse return)[0..len]);
}

/// A server and the strings its options borrow.
const Handle = struct { arena: std.heap.ArenaAllocator, server: server.Server };

const OptionsWire = struct {
    name: json.String,
    workspace: json.String,
    platform: json.String,
    os_version: json.String,
    shell: json.String,
    is_git: bool = false,
    runtime_id: json.String,
    pricing: ?json.String = null,
    cells: bool = false,
};

export fn zs_server_open(ptr: ?[*]const u8, len: u32) ?*Handle {
    const bytes = bytesOf(ptr, len) orelse return null;
    const h = gpa.create(Handle) catch return null;
    h.arena = .init(gpa);
    const a = h.arena.allocator();
    const o = json.parse(
        OptionsWire,
        a,
        a.dupe(u8, bytes) catch return closeOpen(h),
    ) catch return closeOpen(h);
    const rules: ?server.pricing.Pricing = if (o.pricing) |p| switch (server.pricing.Pricing.parse(
        a,
        p.value,
    ) catch return closeOpen(h)) {
        .ok => |r| r,
        else => return closeOpen(h),
    } else null;
    h.server = server.Server.init(
        gpa,
        .{
            .name = o.name.value,
            .workspace = o.workspace.value,
            .platform = o.platform.value,
            .os_version = o.os_version.value,
            .shell = o.shell.value,
            .is_git = o.is_git,
            .runtime_id = o.runtime_id.value,
            .pricing = rules,
            .cells = o.cells,
        },
    ) catch return closeOpen(h);
    assert(h.server.options.cells == o.cells);
    if (rules != null) assert(h.server.capability != null);
    return h;
}

fn closeOpen(h: *Handle) ?*Handle {
    h.arena.deinit();
    gpa.destroy(h);
    return null;
}

export fn zs_server_pricing_error(ptr: ?[*]const u8, len: u32) ?*Result {
    const bytes = bytesOf(ptr, len) orelse return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    return switch (server.pricing.Pricing.parse(arena.allocator(), bytes) catch return null) {
        .ok => text(1, false, ""),
        .err => |message| text(0, true, message),
    };
}

export fn zs_server_close(h: ?*Handle) void {
    const handle = h orelse return;
    handle.server.deinit();
    handle.arena.deinit();
    gpa.destroy(handle);
}

export fn zs_server_disconnected(h: ?*Handle) ?*Result {
    const handle = h orelse return null;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ops = handle.server.disconnected(arena) catch return null;
    assert(handle.server.calls.items.len == 0);
    return written(arena, .{ .cell = ops });
}

export fn zs_server_cell_answer(
    h: ?*Handle,
    op_ptr: ?[*]const u8,
    op_len: u32,
    status: u32,
    ptr: ?[*]const u8,
    len: u32,
) ?*Result {
    const handle = h orelse return null;
    const op = std.fmt.parseInt(
        u64,
        bytesOf(op_ptr, op_len) orelse return null,
        10,
    ) catch return null;
    const bytes = bytesOf(ptr, len) orelse return null;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    return written(arena, handle.server.cellAnswer(arena, op, status, bytes) catch return null);
}

export fn zs_server_catalog(h: ?*Handle) ?*Result {
    const handle = h orelse return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    return text(0, false, handle.server.catalog(arena.allocator()) catch return null);
}

export fn zs_server_stamp(h: ?*Handle, ptr: ?[*]const u8, len: u32) ?*Result {
    const handle = h orelse return null;
    const bytes = bytesOf(ptr, len) orelse return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    return text(0, false, handle.server.stamp(arena.allocator(), bytes) catch return null);
}

export fn zs_server_receive(h: ?*Handle, ptr: ?[*]const u8, len: u32) ?*Result {
    const handle = h orelse return null;
    const bytes = bytesOf(ptr, len) orelse return null;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    return written(arena, handle.server.receive(arena, bytes) catch return null);
}

/// `action` as JSON in a result.
fn written(arena: std.mem.Allocator, action: server.Action) ?*Result {
    var size = action.stop.len * 24 + 256;
    for (action.send) |f| size += f.len * 6 + 4;
    if (action.after) |f| size += f.len * 6;
    if (action.start) |c| size += callSize(c);
    for (action.cell) |o| size += o.payload.len * 6 + callSize(nested(o)) + 128;
    var out: json.Out = .init(arena.alloc(u8, size) catch return null);
    writeAction(&out, action) catch return null;
    assert(out.written()[0] == '{');
    assert(out.written()[out.written().len - 1] == '}');
    return text(0, false, out.written());
}

fn callSize(c: server.Call) u32 {
    const strings = c.session.len + c.turn.len + c.call_id.len + c.name.len + c.input.len +
        c.model.len;
    // On wasm32 a slice length is a `u32`, and the strings share the module's 4 GiB memory.
    assert(strings <= std.math.maxInt(u32) / 6 - 512);
    return @intCast(6 * strings + 512);
}

/// A nested call as the call the host runs, whose id is its operation's.
fn nested(o: server.cells.Op) server.Call {
    assert(o.id != 0);
    if (o.kind != .tool) assert(o.input.len > 0);
    return .{
        .id = o.id,
        .session = o.session,
        .turn = o.turn,
        .call_id = o.call_id,
        .name = o.name,
        .input = o.input,
        .budget = o.budget,
        .model = o.model,
    };
}

fn writeAction(out: *json.Out, action: server.Action) json.Error!void {
    try out.raw("{\"send\":[");
    for (action.send, 0..) |f, i| {
        if (i > 0) try out.byte(',');
        try out.string(f);
    }
    try out.raw("],\"start\":");
    if (action.start) |c| try writeCall(out, c) else try out.raw("null");
    try out.raw(",\"stop\":[");
    for (action.stop, 0..) |id, i| {
        if (i > 0) try out.byte(',');
        try out.byte('"');
        try out.int(id);
        try out.byte('"');
    }
    try out.raw("],\"after\":");
    if (action.after) |f| try out.string(f) else try out.raw("null");
    try out.raw(",\"cell\":[");
    for (action.cell, 0..) |o, i| {
        if (i > 0) try out.byte(',');
        try out.raw("{\"id\":\"");
        try out.int(o.id);
        try out.raw("\",\"kind\":\"");
        try out.raw(@tagName(o.kind));
        try out.raw("\",\"stream\":\"");
        try out.int(o.stream);
        try out.raw("\",\"payload\":");
        try out.string(o.payload);
        if (o.kind == .tool) {
            try out.raw(",\"call\":");
            try writeCall(out, nested(o));
        }
        try out.byte('}');
    }
    try out.raw("]}");
}

fn writeCall(out: *json.Out, c: server.Call) json.Error!void {
    {
        try out.raw("{\"id\":\"");
        try out.int(c.id);
        try out.raw("\",\"session\":");
        try out.string(c.session);
        try out.raw(",\"turn\":");
        try out.string(c.turn);
        try out.raw(",\"call_id\":");
        try out.string(c.call_id);
        try out.raw(",\"name\":");
        try out.string(c.name);
        try out.raw(",\"input\":");
        try out.string(c.input);
        try out.raw(",\"notices_ms\":");
        if (c.notices_ms) |ms| try out.int(ms) else try out.raw("null");
        try out.raw(",\"budget\":");
        if (c.budget == std.math.maxInt(u64)) try out.raw("null") else {
            try out.byte('"');
            try out.int(c.budget);
            try out.byte('"');
        }
        try out.raw(",\"model\":");
        try out.string(c.model);
        try out.raw(if (c.background) ",\"background\":true" else ",\"background\":false");
        try out.raw(if (c.flags.compact) ",\"compact\":true" else ",\"compact\":false");
        try out.raw(
            if (c.flags.output_prefix) ",\"output_prefix\":true" else ",\"output_prefix\":false",
        );
        try out.raw(if (c.flags.resumable) ",\"resumable\":true" else ",\"resumable\":false");
        try out.raw(if (c.flags.fresh) ",\"fresh\":true}" else ",\"fresh\":false}");
    }
}

const CallWire = struct {
    id: json.String,
    session: json.String,
    turn: json.String,
    call_id: json.String,
    name: json.String,
    input: json.String,
    notices_ms: ?json.Uint(u64) = null,
    budget: ?json.String = null,
    background: bool = true,
    model: json.String,
    compact: bool = false,
    output_prefix: bool = false,
    resumable: bool = false,
};

const RanWire = struct {
    output: ?json.String = null,
    is_error: bool = false,
    notices: []const json.String = &.{},
    busy: bool = false,
    cancelled: bool = false,
};

export fn zs_server_finish(
    h: ?*Handle,
    call_ptr: ?[*]const u8,
    call_len: u32,
    ran_ptr: ?[*]const u8,
    ran_len: u32,
) ?*Result {
    const handle = h orelse return null;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = json.parse(
        CallWire,
        arena,
        bytesOf(call_ptr, call_len) orelse return null,
    ) catch return null;
    const r = json.parse(
        RanWire,
        arena,
        bytesOf(ran_ptr, ran_len) orelse return null,
    ) catch return null;
    const notices = arena.alloc([]const u8, r.notices.len) catch return null;
    for (r.notices, notices) |n, *out| out.* = n.value;
    assert(notices.len == r.notices.len);
    const call: server.Call = .{
        .id = std.fmt.parseInt(u64, c.id.value, 10) catch return null,
        .session = c.session.value,
        .turn = c.turn.value,
        .call_id = c.call_id.value,
        .name = c.name.value,
        .input = c.input.value,
        .notices_ms = if (c.notices_ms) |n| n.value else null,
        .budget = if (c.budget) |b| std.fmt.parseInt(
            u64,
            b.value,
            10,
        ) catch return null else std.math.maxInt(u64),
        .model = c.model.value,
        .flags = .{
            .compact = c.compact,
            .output_prefix = c.output_prefix,
            .resumable = c.resumable,
        },
    };
    const ran: server.Ran = if (r.cancelled) .cancelled else if (r.output) |o| .{
        .output = .{ .text = o.value, .is_error = r.is_error, .notices = notices },
    } else .{ .notices = .{ .notices = notices, .busy = r.busy } };
    return text(0, false, handle.server.finish(arena, call, ran) catch return null);
}

export fn zs_result_kind(r: ?*const Result) u32 {
    return (r orelse return 0).kind;
}

export fn zs_result_error(r: ?*const Result) u32 {
    return @intFromBool((r orelse return 0).err);
}

export fn zs_result_ptr(r: ?*const Result) ?[*]const u8 {
    return (r orelse return null).text.ptr;
}

export fn zs_result_len(r: ?*const Result) u32 {
    // On wasm32 a slice length is a `u32`, so the cast never narrows.
    return @intCast((r orelse return 0).text.len);
}

export fn zs_result_free(r: ?*Result) void {
    const out = r orelse return;
    gpa.free(out.text);
    gpa.destroy(out);
}
