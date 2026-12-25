//! The Claude Code bridge of `bridge.zig` as a wasm32-freestanding module for JavaScript hosts,
//! built by `zig build claude-code-wasm` into `zeptos-claude-code.wasm`. The TypeScript
//! `claudeCode()` provider decides every line it writes to `claude` and every byte of the response
//! here, with the code the Zig SDK's provider runs (`src/sdk/claude_code.zig`). The host owns the
//! processes and their pipes.
//!
//! All sizes and pointers are u32 offsets into this module's memory. Strings are UTF-8 byte ranges
//! given as a pointer and a length. A result is a nonzero u32, and 0 means out of memory or a
//! wrong argument.
//!
//! Exports:
//!
//! - `zk_allocate(len) -> ptr` and `zk_free(ptr, len)`: memory for arguments.
//! - `zk_constants() -> result`: `{"probeArgs","probeLine","env","unset"}`, the probe's arguments
//!   and its one line, the variables each process gets as `[name, value]` pairs, and the ones it
//!   never inherits.
//! - `zk_new() -> bridge` and `zk_delete(bridge)`: one session's bridge.
//! - `zk_request(bridge, body, fresh) -> result`: one Messages request. `fresh` points at 72 bytes,
//!   two random UUIDs in their text form. The result is a JSON line
//!   `{"stop","start","failure","stdin"}`, then the bytes for stdin. `stop` asks the host to stop
//!   the running process, `start` is null or the arguments of a process to start after the
//!   program's name, and `failure` is null or the failed response, below. `stdin` counts the bytes
//!   after the line.
//! - `zk_line(bridge, bytes) -> result`: one line the process wrote. The result is a JSON line
//!   `{"event","failure","stdin"}`, then `stdin` bytes for stdin, then the response's next bytes.
//!   `event` is `none`, `head` (the response opened with status 200), `end` (its body ended), or
//!   `failed` (it failed before it opened, with `failure`).
//! - `zk_exited(bridge) -> result`: the process exited, in the form of `zk_line`.
//! - `zk_close(bridge) -> result`: the host closed the response, and the result is the bytes for
//!   stdin, which interrupt a turn that had not ended.
//! - `zk_probe(bytes) -> result`: one line a probe read, as `null`, or as
//!   `{"version","signedIn","email","subscription"}` once it is the answer to `initialize`.
//! - Result accessors: `zk_result_ptr` and `zk_result_len` (the text), and `zk_result_free`.
//!
//! A failure is `{"status","body","resetsAt"}`: the HTTP status, the error body the Messages API
//! sends, and when the provider asked to wait, in Unix seconds, or null.
const std = @import("std");
const bridge = @import("bridge.zig");

const gpa = @import("wasm_heap").allocator(1 << 20);
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Bridge = bridge.Bridge;

const Result = struct { text: []u8 };

fn bytesOf(ptr: ?[*]const u8, len: u32) ?[]const u8 {
    if (len == 0) return "";
    return (ptr orelse return null)[0..len];
}

/// A result that takes what `out` wrote.
fn result(out: *Writer.Allocating) ?*Result {
    const r = gpa.create(Result) catch return null;
    r.* = .{ .text = out.toOwnedSlice() catch {
        gpa.destroy(r);
        return null;
    } };
    assert(out.written().len == 0);
    return r;
}

export fn zk_allocate(len: u32) ?[*]u8 {
    const bytes = gpa.alloc(u8, len) catch return null;
    assert(bytes.len == len);
    return bytes.ptr;
}

export fn zk_free(ptr: ?[*]u8, len: u32) void {
    gpa.free((ptr orelse return)[0..len]);
}

export fn zk_result_ptr(r: ?*const Result) ?[*]const u8 {
    return (r orelse return null).text.ptr;
}

export fn zk_result_len(r: ?*const Result) u32 {
    return @intCast((r orelse return 0).text.len);
}

export fn zk_result_free(r: ?*Result) void {
    const owned = r orelse return;
    gpa.free(owned.text);
    gpa.destroy(owned);
}

export fn zk_constants() ?*Result {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    writeConstants(&out.writer) catch return null;
    return result(&out);
}

fn writeConstants(w: *Writer) Writer.Error!void {
    try w.writeAll("{\"probeArgs\":");
    try std.json.Stringify.value(bridge.probe_args, .{}, w);
    try w.writeAll(",\"probeLine\":");
    try std.json.Stringify.encodeJsonString(bridge.probe_line, .{}, w);
    try w.writeAll(",\"env\":");
    try std.json.Stringify.value(bridge.env, .{}, w);
    try w.writeAll(",\"unset\":");
    try std.json.Stringify.value(bridge.unset, .{}, w);
    try w.writeAll("}");
}

export fn zk_new() ?*Bridge {
    const b = gpa.create(Bridge) catch return null;
    b.* = .init(gpa);
    assert(b.phase == .stopped);
    return b;
}

export fn zk_delete(b: ?*Bridge) void {
    const owned = b orelse return;
    owned.deinit();
    gpa.destroy(owned);
}

export fn zk_request(
    b: ?*Bridge,
    body_ptr: ?[*]const u8,
    body_len: u32,
    fresh_ptr: ?[*]const u8,
) ?*Result {
    const self = b orelse return null;
    const body = bytesOf(body_ptr, body_len) orelse return null;
    const fresh_bytes = (fresh_ptr orelse return null)[0..72];
    const fresh: [2][36]u8 = .{ fresh_bytes[0..36].*, fresh_bytes[36..72].* };
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var stdin: Writer.Allocating = .init(gpa);
    defer stdin.deinit();
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();

    const plan = self.request(arena_state.allocator(), body, fresh, &stdin.writer) catch
        return null;
    const failure = if (self.response.open) null else self.failure;
    writePlan(&out.writer, plan, failure, stdin.written()) catch return null;
    return result(&out);
}

export fn zk_line(b: ?*Bridge, ptr: ?[*]const u8, len: u32) ?*Result {
    const self = b orelse return null;
    const bytes = bytesOf(ptr, len) orelse return null;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var stdin: Writer.Allocating = .init(gpa);
    defer stdin.deinit();
    var sse: Writer.Allocating = .init(gpa);
    defer sse.deinit();

    const event = self.line(arena_state.allocator(), bytes, &stdin.writer, &sse.writer) catch
        return null;
    return stepResult(self, event, stdin.written(), sse.written());
}

export fn zk_exited(b: ?*Bridge) ?*Result {
    const self = b orelse return null;
    var sse: Writer.Allocating = .init(gpa);
    defer sse.deinit();
    const event = self.exited(&sse.writer) catch return null;
    assert(self.phase == .stopped);
    return stepResult(self, event, "", sse.written());
}

export fn zk_close(b: ?*Bridge) ?*Result {
    const self = b orelse return null;
    var stdin: Writer.Allocating = .init(gpa);
    defer stdin.deinit();
    self.close(&stdin.writer) catch return null;
    assert(!self.response.open);
    return result(&stdin);
}

export fn zk_probe(ptr: ?[*]const u8, len: u32) ?*Result {
    const bytes = bytesOf(ptr, len) orelse return null;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    const status = bridge.readProbe(arena_state.allocator(), bytes);
    writeStatus(&out.writer, status) catch return null;
    return result(&out);
}

fn writeStatus(w: *Writer, status: ?bridge.Status) Writer.Error!void {
    const s = status orelse return w.writeAll("null");
    try w.writeAll("{\"version\":");
    try std.json.Stringify.value(s.version, .{}, w);
    try w.print(",\"signedIn\":{},\"email\":", .{s.signed_in});
    try std.json.Stringify.value(s.email, .{}, w);
    try w.writeAll(",\"subscription\":");
    try std.json.Stringify.value(s.subscription, .{}, w);
    try w.writeAll("}");
}

/// The result of a line or an exit: its header line, the bytes for stdin, and the response's.
fn stepResult(self: *Bridge, event: bridge.Event, stdin: []const u8, sse: []const u8) ?*Result {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    const failure = if (event == .failed) self.failure else null;
    writeStep(&out.writer, event, failure, stdin, sse) catch return null;
    return result(&out);
}

fn writePlan(
    w: *Writer,
    plan: bridge.Plan,
    failure: ?bridge.Failure,
    stdin: []const u8,
) Writer.Error!void {
    try w.print("{{\"stop\":{},\"start\":", .{plan.stop});
    try std.json.Stringify.value(plan.start, .{}, w);
    try w.writeAll(",\"failure\":");
    try writeFailure(w, failure);
    try w.print(",\"stdin\":{d}}}\n", .{stdin.len});
    try w.writeAll(stdin);
}

fn writeStep(
    w: *Writer,
    event: bridge.Event,
    failure: ?bridge.Failure,
    stdin: []const u8,
    sse: []const u8,
) Writer.Error!void {
    try w.print("{{\"event\":\"{t}\",\"failure\":", .{event});
    try writeFailure(w, failure);
    try w.print(",\"stdin\":{d}}}\n", .{stdin.len});
    try w.writeAll(stdin);
    try w.writeAll(sse);
}

/// A failed response as the host returns it. A failure with no status is a 500.
fn writeFailure(w: *Writer, failure: ?bridge.Failure) Writer.Error!void {
    var f = failure orelse return w.writeAll("null");
    if (f.status == 0) f.status = 500;
    try w.print("{{\"status\":{d},\"body\":", .{f.status});
    var body: [4096]u8 = undefined;
    var bw: Writer = .fixed(&body);
    f.writeBody(&bw) catch {};
    try std.json.Stringify.encodeJsonString(bw.buffered(), .{}, w);
    try w.writeAll(",\"resetsAt\":");
    try std.json.Stringify.value(f.resets_at, .{}, w);
    try w.writeAll("}");
}
