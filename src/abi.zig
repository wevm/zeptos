//! The C ABI: the six boundary functions, exported from the native library and from the wasm
//! module under the same names (spec, "The boundary is six functions").
//!
//! A native host passes two callbacks to `zeptos_open`. A wasm host passes null and provides the
//! imports `env.zeptos_host_op(engine, header, payload, len)` and `env.zeptos_host_emit(engine, event,
//! len)` instead, because a JavaScript host cannot hand wasm a function pointer without a table.
//! The first argument is the handle `zeptos_open` returned, so one module instance serves many
//! engines. Neither may call back into the engine: a host
//! queues each operation and answers it later with `zeptos_complete`.
//!
//! The layout of every type here is pinned by `abi.golden`, so a change to it fails a test
//! instead of breaking a host.
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine");

pub const Engine = engine.Engine;
pub const OpHeader = engine.OpHeader;
pub const Limits = engine.Limits;

const is_wasm = builtin.cpu.arch.isWasm();

// A first turn needs between 1 and 1.5 MB of heap, so wasm memory grows once (src/wasm_heap.zig).
const gpa = if (is_wasm) @import("wasm_heap").allocator(1536 << 10) else std.heap.smp_allocator;

/// Where a host with no engine yet writes the `Limits` it passes to `zeptos_open`, which copies them.
var open_limits: Limits = .{};

pub const Status = enum(i32) {
    ok = 0,
    out_of_memory = -1,
    invalid_command = -2,
    busy = -3,
    no_run = -4,
    unknown_operation = -5,
    invalid_argument = -6,
    queue_full = -7,
    not_queued = -8,
    not_running = -9,
    conflict = -10,
    corrupt = -11,
    limit_exceeded = -12,
    unsupported = -13,
};

pub const Host = extern struct {
    ctx: ?*anyopaque,
    op: *const fn (
        ctx: ?*anyopaque,
        header: *const OpHeader,
        payload: [*]const u8,
        len: usize,
    ) callconv(.c) void,
    emit: *const fn (ctx: ?*anyopaque, event: [*]const u8, len: usize) callconv(.c) void,
};

/// An engine with the host it reports to and the input buffer `zeptos_allocate` hands out.
const Handle = struct {
    engine: *Engine,
    host: Host,
    input: []u8 = &.{},
};

/// Opens an engine. `limits` may be null for the defaults. `host` must be null on wasm and
/// non-null natively. Returns null when memory runs out or the arguments are wrong.
export fn zeptos_open(limits: ?*const Limits, host: ?*const Host) ?*anyopaque {
    if ((host == null) != is_wasm) return null;
    const handle = gpa.create(Handle) catch return null;
    handle.* = .{
        .engine = undefined,
        .host = if (host) |h| h.* else .{ .ctx = handle, .op = wasmOp, .emit = wasmEmit },
    };
    if (is_wasm) std.debug.assert(handle.host.ctx == @as(?*anyopaque, handle));
    if (is_wasm) std.debug.assert(handle.host.op == &wasmOp);
    handle.engine = Engine.open(
        gpa,
        if (limits) |l| l.* else .{},
        .{ .ctx = handle, .op = forwardOp, .emit = forwardEmit },
    ) catch {
        gpa.destroy(handle);
        return null;
    };
    std.debug.assert(handle.input.len == 0);
    return handle;
}

export fn zeptos_close(raw: ?*anyopaque) void {
    const handle = handleOf(raw) orelse return;
    handle.engine.close();
    gpa.free(handle.input);
    gpa.destroy(handle);
}

/// Returns `len` bytes of engine memory for the host to write a command or completion into,
/// valid until the next `zeptos_allocate`. A wasm host needs it because it can only write into the
/// module's memory. A native host may pass its own memory instead. With no engine, it returns
/// memory for the `Limits` of the next `zeptos_open`, valid until the next `zeptos_allocate` with no
/// engine.
export fn zeptos_allocate(raw: ?*anyopaque, len: usize) ?[*]u8 {
    const handle = handleOf(raw) orelse {
        if (len > @sizeOf(Limits)) return null;
        return std.mem.asBytes(&open_limits);
    };
    if (handle.input.len < len) {
        const grown = gpa.realloc(handle.input, @max(len, handle.input.len * 2)) catch return null;
        handle.input = grown;
    }
    std.debug.assert(handle.input.len >= len);
    return handle.input.ptr;
}

export fn zeptos_command(raw: ?*anyopaque, ptr: ?[*]const u8, len: usize) Status {
    const handle = handleOf(raw) orelse return .invalid_argument;
    handle.engine.command(
        bytesOf(ptr, len) orelse return .invalid_argument,
    ) catch |err| return statusOf(err);
    return .ok;
}

export fn zeptos_complete(
    raw: ?*anyopaque,
    id: u64,
    status: u32,
    ptr: ?[*]const u8,
    len: usize,
) Status {
    const handle = handleOf(raw) orelse return .invalid_argument;
    handle.engine.complete(
        id,
        status,
        bytesOf(ptr, len) orelse return .invalid_argument,
    ) catch |err| return statusOf(err);
    return .ok;
}

/// Runs until no progress is possible. Returns the operations the engine waits for.
export fn zeptos_poll(raw: ?*anyopaque) u32 {
    const handle = handleOf(raw) orelse return 0;
    return handle.engine.poll();
}

fn handleOf(raw: ?*anyopaque) ?*Handle {
    return @ptrCast(@alignCast(raw orelse return null));
}

fn bytesOf(ptr: ?[*]const u8, len: usize) ?[]const u8 {
    if (len == 0) return &.{};
    const bytes = (ptr orelse return null)[0..len];
    std.debug.assert(bytes.len == len);
    return bytes;
}

fn statusOf(err: engine.Error) Status {
    const status: Status = switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.InvalidCommand => .invalid_command,
        error.Busy => .busy,
        error.NoRun => .no_run,
        error.UnknownOperation => .unknown_operation,
        error.QueueFull => .queue_full,
        error.NotQueued => .not_queued,
        error.NotRunning => .not_running,
        error.Conflict => .conflict,
        error.Corrupt => .corrupt,
        error.LimitExceeded => .limit_exceeded,
        error.Unsupported => .unsupported,
    };
    // Every error maps to a negative code, and 0 stays success.
    std.debug.assert(status != .ok);
    return status;
}

fn forwardOp(ctx: ?*anyopaque, header: *const OpHeader, payload: []const u8) void {
    const handle: *Handle = @ptrCast(@alignCast(ctx.?));
    // The header's length is the payload's, which the host reads after it.
    std.debug.assert(header.len == payload.len);
    handle.host.op(handle.host.ctx, header, payload.ptr, payload.len);
}

fn forwardEmit(ctx: ?*anyopaque, event: []const u8) void {
    const handle: *Handle = @ptrCast(@alignCast(ctx.?));
    // An event is one JSON object.
    std.debug.assert(event.len > 0);
    handle.host.emit(handle.host.ctx, event.ptr, event.len);
}

const imports = if (is_wasm) struct {
    extern "env" fn zeptos_host_op(
        engine: ?*anyopaque,
        header: *const OpHeader,
        payload: [*]const u8,
        len: u32,
    ) void;
    extern "env" fn zeptos_host_emit(engine: ?*anyopaque, event: [*]const u8, len: u32) void;
} else struct {
    // Never called natively: a native host always passes callbacks.
    fn zeptos_host_op(_: ?*anyopaque, _: *const OpHeader, _: [*]const u8, _: u32) void {
        unreachable;
    }
    fn zeptos_host_emit(_: ?*anyopaque, _: [*]const u8, _: u32) void {
        unreachable;
    }
};

fn wasmOp(
    ctx: ?*anyopaque,
    header: *const OpHeader,
    payload: [*]const u8,
    len: usize,
) callconv(.c) void {
    std.debug.assert(is_wasm);
    std.debug.assert(header.len == len);
    // On wasm32 a length is 32 bits wide, so the cast never narrows.
    imports.zeptos_host_op(ctx, header, payload, @intCast(len));
}

fn wasmEmit(ctx: ?*anyopaque, event: [*]const u8, len: usize) callconv(.c) void {
    std.debug.assert(is_wasm);
    std.debug.assert(len > 0);
    imports.zeptos_host_emit(ctx, event, @intCast(len));
}

/// The ABI as text: every exported type's size, alignment, and field offsets, and every status
/// and operation code. `abi.golden` holds the committed copy.
fn describe(out: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    std.debug.assert(out.items.len == 0);
    inline for (.{ OpHeader, Limits }) |T| {
        const info = @typeInfo(T).@"struct";
        try out.print(
            allocator,
            "{s} size={d} align={d}\n",
            .{ shortName(T), @sizeOf(T), @alignOf(T) },
        );
        inline for (info.field_names, info.field_types) |name, F| try out.print(
            allocator,
            "  {s} offset={d} size={d}\n",
            .{ name, @offsetOf(T, name), @sizeOf(F) },
        );
    }
    inline for (.{ Status, engine.OpKind }) |E| {
        const info = @typeInfo(E).@"enum";
        inline for (info.field_names, info.field_values) |name, value| try out.print(
            allocator,
            "{s}.{s}={d}\n",
            .{ shortName(E), name, value },
        );
    }
    const defaults: Limits = .{};
    inline for (@typeInfo(Limits).@"struct".field_names) |name| try out.print(
        allocator,
        "default {s}={d}\n",
        .{ name, @field(defaults, name) },
    );
    std.debug.assert(out.items.len > 0);
    std.debug.assert(out.items[out.items.len - 1] == '\n');
}

fn shortName(comptime T: type) []const u8 {
    const full = @typeName(T);
    const short = full[(std.mem.lastIndexOfScalar(u8, full, '.') orelse return full) + 1 ..];
    std.debug.assert(short.len > 0);
    std.debug.assert(std.mem.indexOfScalar(u8, short, '.') == null);
    return short;
}

const testing = std.testing;

test "the ABI matches the committed golden" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try describe(&out, testing.allocator);
    try testing.expectEqualStrings(@embedFile("abi.golden"), out.items);
}

const Recorder = struct {
    ops: [16]OpHeader = undefined,
    op_count: u32 = 0,
    events: u32 = 0,
    last_event: [512]u8 = undefined,
    last_len: u32 = 0,

    fn op(ctx: ?*anyopaque, header: *const OpHeader, _: [*]const u8, _: usize) callconv(.c) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(self.op_count < self.ops.len);
        self.ops[self.op_count] = header.*;
        self.op_count += 1;
    }
    fn emit(ctx: ?*anyopaque, event: [*]const u8, len: usize) callconv(.c) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx.?));
        self.events += 1;
        self.last_len = @min(len, self.last_event.len);
        std.debug.assert(self.last_len <= len);
        @memcpy(self.last_event[0..self.last_len], event[0..self.last_len]);
    }
};

test "a text turn runs through the six exported functions" {
    var recorder: Recorder = .{};
    const host: Host = .{ .ctx = &recorder, .op = Recorder.op, .emit = Recorder.emit };
    try testing.expectEqual(@as(?*anyopaque, null), zeptos_open(null, null));
    const handle = zeptos_open(null, &host).?;
    defer zeptos_close(handle);

    const send = "{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}";
    const input = zeptos_allocate(handle, send.len).?;
    @memcpy(input[0..send.len], send);
    try testing.expectEqual(Status.ok, zeptos_command(handle, input, send.len));
    try testing.expectEqual(Status.invalid_command, zeptos_command(handle, "{}", 2));
    try testing.expectEqual(@as(u32, 1), zeptos_poll(handle));

    const body = @embedFile("core/fixtures/anthropic_hello.sse");
    var offset: u32 = 0;
    var answered: u32 = 0;
    while (zeptos_poll(handle) != 0) : (answered += 1) {
        const header = recorder.ops[answered];
        switch (header.kind) {
            .fetch => try testing.expectEqual(
                Status.ok,
                zeptos_complete(handle, header.id, 200, null, 0),
            ),
            .read => {
                const n = @min(header.limit, body.len - offset);
                try testing.expectEqual(
                    Status.ok,
                    zeptos_complete(handle, header.id, 0, body[offset..].ptr, n),
                );
                offset += n;
            },
            .hold, .wait => try testing.expectEqual(
                Status.ok,
                zeptos_complete(handle, header.id, 0, null, 0),
            ),
            .close, .cancel, .tool, .permit, .store, .cell, .hook, .select_hand => {},
        }
    }
    try testing.expect(
        std.mem.indexOf(u8, recorder.last_event[0..recorder.last_len], "run.completed") != null,
    );
    try testing.expectEqual(Status.unknown_operation, zeptos_complete(handle, 999, 0, null, 0));
    try testing.expectEqual(Status.invalid_argument, zeptos_complete(handle, 1, 0, null, 5));
}
