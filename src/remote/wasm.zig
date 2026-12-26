//! `src/remote` as a wasm32-freestanding module for JavaScript hosts, built by `zig build
//! remote-wasm` into `zeptos-remote.wasm`: a device's pending list and inbox (`device.zig`), its
//! prompts' files (`files.zig`), and the store server's rules (`rules.zig`). The host owns both
//! stores and the HTTP.
//!
//! All sizes and pointers are u32 offsets into this module's memory. Strings are UTF-8 byte
//! ranges given as a pointer and a length. A handle or result is a nonzero u32, and 0 means out
//! of memory or a wrong argument. Ids and times are u64, and times are wall clock milliseconds.
//!
//! Exports:
//!
//! - `zr_allocate(len) -> ptr` and `zr_free(ptr, len)`: memory for arguments.
//! - `zr_open(me, pending_limit, inbox_limit) -> device` and `zr_close(device)`.
//! - `zr_add(device, command, ready) -> result`: kind 0 with the pending row that adds a command,
//!   to append at `zr_pending_length`, kind 1 when the list is full, kind 2 when the command is longer
//!   than a server takes, or kind 3 when the list holds the request already.
//! - `zr_withdraw(device, request) -> plan`: `refuse` with the row that takes back an input that no
//!   attempt began, to append at `zr_pending_length`, or none.
//! - `zr_pending_base(row) -> u32`: 1 when a reader of the pending list may start at the row, with
//!   `zr_pending_begin(device, position)`.
//! - `zr_pending(device, row) -> u32` and `zr_pending_length(device) -> u32`: reads the next
//!   pending row, and counts those read. 1, or 0 when out of memory.
//! - `zr_uploaded(device, id)`: the remote store holds the file that the last `upload` named.
//! - `zr_file(data) -> result`: the digest of a file from its base64, with its size in bytes as
//!   `value`. Kind 1 when it is not base64.
//! - `zr_start(device)`: the stored list was read to its end.
//! - `zr_inbox_begin`, `zr_inbox`, and `zr_inbox_length`: the same for the session's inbox, whose
//!   base rows `zi_base` of `zeptos-inbox.wasm` finds.
//! - `zr_holder(device, now) -> u32`: 0 when no process holds the session's lease, else 2.
//! - `zr_hold(device, holding)`: whether this device is the brain.
//! - `zr_rows(device, from, count) -> plan`, `zr_copied(device, length)`, and
//!   `zr_show(device, row) -> plan`: log rows read, the copy's length, and a row the copy holds.
//! - `zr_direct(device, id) -> plan`: the brain on this device admitted its own input.
//! - `zr_deny(device, id, code) -> plan`: the server or the brain on this device refused the
//!   input.
//! - `zr_again(device, row) -> plan`: the row that marks or ends an input, after rows of another
//!   process of the device took its place.
//! - `zr_next(device, now, current) -> plan`: the next step, with the inbox read to its end.
//! - `zr_route(method, path, query) -> result`: kind is `rules.Action`, the text the session, a
//!   zero byte, and the scope or topic, `value` is `Route.from`, and `id` the most rows.
//! - `zr_place(namespace, scope) -> result`: the scope in the server's store.
//! - `zr_may_read(session, scope) -> u32` and `zr_may_append(session, scope, fence) -> u32`:
//!   `rules.Verdict`.
//! - `zr_unclaimed(device) -> u32`: the messages that wait in the inbox.
//! - Result accessors: `zr_result_kind`, `zr_result_id`, `zr_result_value`, `zr_result_ptr`,
//!   `zr_result_len`, and `zr_result_free`. A plan's kind is `Plan.Kind` in `device.zig`.
const std = @import("std");
const device_mod = @import("device.zig");
const files = @import("files.zig");
const rules = @import("rules.zig");

const Device = device_mod.Device;
const assert = std.debug.assert;
const gpa = @import("wasm_heap").allocator(512 << 10);

comptime {
    // The Swift binding links the module natively (src/swift.zig), where lengths narrow with a
    // check instead.
    assert(@bitSizeOf(*u8) == 32 or !@import("builtin").cpu.arch.isWasm());
}

const Result = struct { kind: u32, id: u64 = 0, value: u32 = 0, text: []u8 = &.{} };

fn bytesOf(ptr: ?[*]const u8, len: u32) ?[]const u8 {
    if (len == 0) return "";
    return (ptr orelse return null)[0..len];
}

/// A result that takes `text`, which `gpa` owns.
fn result(r: Result) ?*Result {
    const out = gpa.create(Result) catch {
        gpa.free(r.text);
        return null;
    };
    out.* = r;
    assert(out.text.len <= std.math.maxInt(u32));
    return out;
}

fn planned(plan: error{OutOfMemory}!device_mod.Plan) ?*Result {
    const p = plan catch return null;
    return result(.{ .kind = @backingInt(p.kind), .id = p.id, .value = p.value, .text = p.text });
}

export fn zr_allocate(len: u32) ?[*]u8 {
    const bytes = gpa.alloc(u8, len) catch return null;
    assert(bytes.len == len);
    return bytes.ptr;
}

export fn zr_free(ptr: ?[*]u8, len: u32) void {
    gpa.free((ptr orelse return)[0..len]);
}

export fn zr_open(ptr: ?[*]const u8, len: u32, pending: u32, inbox: u32) ?*Device {
    const me = bytesOf(ptr, len) orelse return null;
    if (pending == 0 or pending > @import("core").follow.max_pending) return null;
    const device = gpa.create(Device) catch return null;
    device.* = Device.init(gpa, me, .{ .pending = pending, .inbox = inbox }) catch {
        gpa.destroy(device);
        return null;
    };
    assert(device.length == 0);
    return device;
}

export fn zr_close(device: ?*Device) void {
    const d = device orelse return;
    d.deinit();
    gpa.destroy(d);
}

export fn zr_add(device: ?*const Device, ptr: ?[*]const u8, len: u32, ready: u32) ?*Result {
    const command = bytesOf(ptr, len) orelse return null;
    const added = (device orelse return null).add(command, ready == 1) catch |err| switch (err) {
        error.OutOfMemory => return null,
        error.TooLarge => return result(.{ .kind = 2 }),
    };
    return result(switch (added) {
        .row => |text| .{ .kind = 0, .text = text },
        .full => .{ .kind = 1 },
        .kept => .{ .kind = 3 },
    });
}

export fn zr_withdraw(device: ?*const Device, ptr: ?[*]const u8, len: u32) ?*Result {
    const request = bytesOf(ptr, len) orelse return null;
    return planned((device orelse return null).withdraw(request));
}

export fn zr_pending_base(ptr: ?[*]const u8, len: u32) u32 {
    return @intFromBool(device_mod.isBase(gpa, bytesOf(ptr, len) orelse return 0));
}

export fn zr_pending_begin(device: ?*Device, position: u32) void {
    (device orelse return).begin(position);
}

export fn zr_start(device: ?*Device) void {
    (device orelse return).start();
}

export fn zr_pending_length(device: ?*const Device) u32 {
    return (device orelse return 0).length;
}

export fn zr_pending(device: ?*Device, ptr: ?[*]const u8, len: u32) u32 {
    const row = bytesOf(ptr, len) orelse return 0;
    (device orelse return 0).pending(row) catch return 0;
    return 1;
}

export fn zr_inbox_begin(device: ?*Device, position: u32) void {
    (device orelse return).log.begin(position);
}

export fn zr_inbox_length(device: ?*const Device) u32 {
    return (device orelse return 0).log.length;
}

export fn zr_inbox(device: ?*Device, ptr: ?[*]const u8, len: u32) u32 {
    const row = bytesOf(ptr, len) orelse return 0;
    (device orelse return 0).ingest(row) catch return 0;
    return 1;
}

export fn zr_holder(device: ?*const Device, now: u64) u32 {
    return @backingInt((device orelse return 0).log.holder(now));
}

export fn zr_hold(device: ?*Device, holding: u32) void {
    (device orelse return).hold(holding == 1);
}

export fn zr_rows(device: ?*Device, from: u32, count: u32) ?*Result {
    return planned((device orelse return null).rows(from, count));
}

export fn zr_copied(device: ?*Device, length: u32) void {
    (device orelse return).copied(length);
}

export fn zr_show(device: ?*Device, ptr: ?[*]const u8, len: u32) ?*Result {
    const row = bytesOf(ptr, len) orelse return null;
    return planned((device orelse return null).show(row));
}

export fn zr_direct(device: ?*Device, id: u64) ?*Result {
    return planned((device orelse return null).direct(id));
}

export fn zr_deny(device: ?*Device, id: u64, ptr: ?[*]const u8, len: u32) ?*Result {
    const code = bytesOf(ptr, len) orelse return null;
    return planned((device orelse return null).deny(id, code));
}

export fn zr_again(device: ?*const Device, ptr: ?[*]const u8, len: u32) ?*Result {
    const row = bytesOf(ptr, len) orelse return null;
    return planned((device orelse return null).again(row));
}

export fn zr_next(device: ?*Device, now: u64, current: u32) ?*Result {
    return planned((device orelse return null).next(now, current == 1));
}

export fn zr_uploaded(device: ?*Device, id: u64) void {
    (device orelse return).uploaded(id);
}

export fn zr_file(ptr: ?[*]const u8, len: u32) ?*Result {
    const file = files.read(bytesOf(ptr, len) orelse return null) orelse
        return result(.{ .kind = 1 });
    const text = gpa.dupe(u8, &file.sha256) catch return null;
    return result(.{ .kind = 0, .value = file.bytes, .text = text });
}

export fn zr_route(
    method_ptr: ?[*]const u8,
    method_len: u32,
    path_ptr: ?[*]const u8,
    path_len: u32,
    query_ptr: ?[*]const u8,
    query_len: u32,
) ?*Result {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const route = rules.route(arena.allocator(), .{
        .method = bytesOf(method_ptr, method_len) orelse return null,
        .path = bytesOf(path_ptr, path_len) orelse return null,
        .query = bytesOf(query_ptr, query_len) orelse return null,
    }) catch return null;
    return result(.{
        .kind = @backingInt(route.action),
        .id = route.limit,
        .value = route.from,
        .text = std.mem.concat(gpa, u8, &.{ route.session, "\x00", route.name }) catch return null,
    });
}

export fn zr_place(
    namespace_ptr: ?[*]const u8,
    namespace_len: u32,
    scope_ptr: ?[*]const u8,
    scope_len: u32,
) ?*Result {
    const namespace = bytesOf(namespace_ptr, namespace_len) orelse return null;
    const scope = bytesOf(scope_ptr, scope_len) orelse return null;
    return result(.{ .kind = 0, .text = rules.place(gpa, namespace, scope) catch return null });
}

export fn zr_may_read(
    session_ptr: ?[*]const u8,
    session_len: u32,
    scope_ptr: ?[*]const u8,
    scope_len: u32,
) u32 {
    const forbidden = @backingInt(rules.Verdict.forbidden);
    const session = bytesOf(session_ptr, session_len) orelse return forbidden;
    const scope = bytesOf(scope_ptr, scope_len) orelse return forbidden;
    return @backingInt(rules.mayRead(session, scope));
}

export fn zr_may_append(
    session_ptr: ?[*]const u8,
    session_len: u32,
    scope_ptr: ?[*]const u8,
    scope_len: u32,
    fence_ptr: ?[*]const u8,
    fence_len: u32,
) u32 {
    const forbidden = @backingInt(rules.Verdict.forbidden);
    const session = bytesOf(session_ptr, session_len) orelse return forbidden;
    const scope = bytesOf(scope_ptr, scope_len) orelse return forbidden;
    const fence = bytesOf(fence_ptr, fence_len) orelse return forbidden;
    return @backingInt(rules.mayAppend(session, scope, fence));
}

export fn zr_unclaimed(device: ?*const Device) u32 {
    return (device orelse return 0).log.unclaimed();
}

export fn zr_result_kind(r: ?*const Result) u32 {
    return (r orelse return 0).kind;
}

export fn zr_result_id(r: ?*const Result) u64 {
    return (r orelse return 0).id;
}

export fn zr_result_value(r: ?*const Result) u32 {
    return (r orelse return 0).value;
}

export fn zr_result_ptr(r: ?*const Result) ?[*]const u8 {
    return (r orelse return null).text.ptr;
}

export fn zr_result_len(r: ?*const Result) u32 {
    return @intCast((r orelse return 0).text.len);
}

export fn zr_result_free(r: ?*Result) void {
    const out = r orelse return;
    gpa.free(out.text);
    gpa.destroy(out);
}
