//! A session's inbox and lease rows (`log.zig`) as a wasm32-freestanding module for JavaScript
//! hosts, built by `zig build inbox-wasm` into `zeptos-inbox.wasm`. The host owns the store:
//! it reads rows into `zi_ingest`, appends the rows this module writes with the length it names,
//! and ingests each row it appended. The Zig SDK runs `log.zig` natively (`src/sdk/inbox.zig`).
//!
//! All sizes and pointers are u32 offsets into this module's memory. Strings are UTF-8 byte
//! ranges given as a pointer and a length. A handle or result is a nonzero u32, and 0 means out
//! of memory or a wrong argument. Times are u64 wall clock milliseconds, and seqs are u64.
//!
//! Exports:
//!
//! - `zi_allocate(len) -> ptr` and `zi_free(ptr, len)`: memory for arguments.
//! - `zi_open(me, limit) -> log` and `zi_close(log)`: a log for this process, `me` its id in
//!   lease rows and `limit` the most messages that wait unclaimed.
//! - `zi_identify(log, host, pid) -> u32`: names this process's machine and process in its lease
//!   rows. 1, or 0 when out of memory.
//! - `zi_begin(log, position)`: starts reading at `position`, a row `zi_base` accepts.
//! - `zi_base(row) -> u32`: 1 when the row is a lease row with `open`, where a reader may start.
//! - `zi_length(log) -> u32`: the rows ingested, the length the next append names.
//! - `zi_ingest(log, row) -> u32`: reads the next row. 1, or 0 when out of memory.
//! - `zi_holder(log, now) -> u32`: 0 when no process holds the lease, 1 this one, 2 another.
//! - `zi_probe(log, now) -> u32`: the holder's pid when another process on this machine holds
//!   the lease, or 0.
//! - `zi_may_lease(log, now, dead) -> u32`: 1 when this process may take the lease, `dead` 1 when
//!   the probed holder no longer runs.
//! - `zi_lease_row(log, until) -> result`: this process's lease row until `until`, 0 to release.
//! - `zi_owned(log) -> u32`: after its lease row was ingested, 1 while no other process's lease
//!   row followed it (X1).
//! - `zi_crashes(log) -> u32`: the holders in a row that stopped in the middle of the open turn,
//!   which the host names in the engine's `resume` command.
//! - `zi_storing(log, head) -> u32`: the host is about to store a journal record that starts with the
//!   16 bytes at `head`. 1 when it writes its lease row again first, since the record opens a turn
//!   and the row counts crashes from before it.
//! - `zi_next(log) -> u64`: the seq of the oldest message that waits (X3), or 0.
//! - `zi_claim_row(log, seq) -> result` and `zi_answer_row(log, seq, text) -> result`.
//! - `zi_claimed(log, seq) -> result`: after the claim row was ingested, kind 0 with the command
//!   when this process holds the claim, or kind 1 when a withdraw came first (X2). An empty
//!   command means the host reads row `seq - 1` and passes it to `zi_body`.
//! - `zi_body(log, seq, row) -> result`: the claimed message's command from its row.
//! - `zi_existing(log, known) -> u32`: 1 when a claimed message is answered `existing` (X6).
//! - `zi_answered(log)`: after an answer row was ingested.
//! - `zi_quiet(log) -> u32`: 1 when the owner may release the lease (X4).
//! - `zi_send(log, command, now) -> result`: the sender's next step. Kind 0 appends the text at
//!   length `zi_result_value`, then the host calls `zi_sent(log, expected)`. Kind 1 waits about
//!   100 ms. Kind 2 is the owner's answer as the text. Kind 3 is inbox-full (X7). Kind 4 means
//!   no process holds the lease, with value 0 for unowned, 1 for withdrawn, and 2 for lost (X5).
//! - Result accessors: `zi_result_kind`, `zi_result_value`, `zi_result_ptr`, `zi_result_len`,
//!   and `zi_result_free`.
const std = @import("std");
const log_mod = @import("inbox_log");

const Log = log_mod.Log;
const assert = std.debug.assert;
const gpa = @import("wasm_heap").allocator(512 << 10);

comptime {
    // A `u32` length is the pointer-sized integer of wasm32, so the exports keep their signature.
    // The Swift binding links the module natively (src/swift.zig), where lengths narrow with a
    // check instead.
    assert(@bitSizeOf(*u8) == 32 or !@import("builtin").cpu.arch.isWasm());
}

const Result = struct {
    kind: u32 = 0,
    value: u32 = 0,
    text: []u8 = &.{},
};

fn bytesOf(ptr: ?[*]const u8, len: u32) ?[]const u8 {
    if (len == 0) return "";
    return (ptr orelse return null)[0..len];
}

/// A result that takes `text`, which `gpa` owns.
fn result(kind: u32, value: u32, text: []u8) ?*Result {
    const out = gpa.create(Result) catch {
        gpa.free(text);
        return null;
    };
    out.* = .{ .kind = kind, .value = value, .text = text };
    // Kinds 0 to 4 are the only ones `zi_send` documents.
    assert(kind <= 4);
    if (kind != 0 and kind != 4) assert(value == 0);
    return out;
}

fn copy(kind: u32, value: u32, text: []const u8) ?*Result {
    return result(kind, value, gpa.dupe(u8, text) catch return null);
}

export fn zi_allocate(len: u32) ?[*]u8 {
    const bytes = gpa.alloc(u8, len) catch return null;
    assert(bytes.len == len);
    return bytes.ptr;
}

export fn zi_free(ptr: ?[*]u8, len: u32) void {
    gpa.free((ptr orelse return)[0..len]);
}

export fn zi_open(me_ptr: ?[*]const u8, me_len: u32, limit: u32) ?*Log {
    const me = bytesOf(me_ptr, me_len) orelse return null;
    const log = gpa.create(Log) catch return null;
    log.* = Log.init(gpa, me, limit) catch {
        gpa.destroy(log);
        return null;
    };
    assert(log.length == 0);
    assert(log.state.limit == limit);
    return log;
}

export fn zi_close(log: ?*Log) void {
    const l = log orelse return;
    l.deinit();
    gpa.destroy(l);
}

export fn zi_identify(log: ?*Log, ptr: ?[*]const u8, len: u32, pid: u32) u32 {
    (log orelse return 0).identify(bytesOf(ptr, len) orelse return 0, pid) catch return 0;
    return 1;
}

export fn zi_begin(log: ?*Log, position: u32) void {
    (log orelse return).begin(position);
}

export fn zi_base(ptr: ?[*]const u8, len: u32) u32 {
    return @intFromBool(log_mod.isBase(gpa, bytesOf(ptr, len) orelse return 0));
}

export fn zi_length(log: ?*const Log) u32 {
    return (log orelse return 0).length;
}

export fn zi_ingest(log: ?*Log, ptr: ?[*]const u8, len: u32) u32 {
    const l = log orelse return 0;
    const before = l.length;
    l.ingest(bytesOf(ptr, len) orelse return 0) catch return 0;
    assert(l.length == before + 1);
    return 1;
}

export fn zi_holder(log: ?*const Log, now: u64) u32 {
    return @backingInt((log orelse return 0).holder(now));
}

export fn zi_lease_row(log: ?*const Log, until: u64) ?*Result {
    return result(0, 0, (log orelse return null).leaseRow(until) catch return null);
}

export fn zi_probe(log: ?*const Log, now: u64) u32 {
    return ((log orelse return 0).probe(now)) orelse 0;
}

export fn zi_may_lease(log: ?*const Log, now: u64, dead: u32) u32 {
    return @intFromBool((log orelse return 0).mayLease(now, dead == 1));
}

export fn zi_owned(log: ?*Log) u32 {
    return @intFromBool((log orelse return 0).owned());
}

export fn zi_crashes(log: ?*const Log) u32 {
    return (log orelse return 0).crashes();
}

export fn zi_storing(log: ?*Log, head: ?*const [16]u8) u32 {
    return @intFromBool((log orelse return 0).storing(head orelse return 0));
}

export fn zi_next(log: ?*const Log) u64 {
    return ((log orelse return 0).next() catch return 0) orelse 0;
}

export fn zi_claim_row(log: ?*Log, seq: u64) ?*Result {
    return result(0, 0, (log orelse return null).claimRow(seq) catch return null);
}

export fn zi_claimed(log: ?*Log, seq: u64) ?*Result {
    const command = (log orelse return null).claimed(seq) orelse return copy(1, 0, "");
    return copy(0, 0, command);
}

export fn zi_body(log: ?*Log, seq: u64, ptr: ?[*]const u8, len: u32) ?*Result {
    const l = log orelse return null;
    return copy(0, 0, l.body(seq, bytesOf(ptr, len) orelse return null) catch return null);
}

export fn zi_existing(log: ?*Log, known: u32) u32 {
    return @intFromBool((log orelse return 0).existing(known == 1));
}

export fn zi_answer_row(log: ?*const Log, seq: u64, ptr: ?[*]const u8, len: u32) ?*Result {
    return result(
        0,
        0,
        (log orelse return null).answerRow(
            seq,
            bytesOf(ptr, len) orelse return null,
        ) catch return null,
    );
}

export fn zi_answered(log: ?*Log) void {
    (log orelse return).answered();
}

export fn zi_quiet(log: ?*Log) u32 {
    return @intFromBool((log orelse return 0).quiet());
}

export fn zi_send(log: ?*Log, ptr: ?[*]const u8, len: u32, now: u64) ?*Result {
    const l = log orelse return null;
    const command = bytesOf(ptr, len) orelse return null;
    return switch (l.send(command, now) catch return null) {
        .append => |a| result(0, a.expected, a.row),
        .wait => copy(1, 0, ""),
        .answered => |text| copy(2, 0, text),
        .inbox_full => copy(3, 0, ""),
        .unowned => |why| copy(4, @backingInt(why), ""),
    };
}

export fn zi_sent(log: ?*Log, expected: u32) void {
    (log orelse return).sent(expected);
}

export fn zi_result_kind(r: ?*const Result) u32 {
    return (r orelse return 0).kind;
}

export fn zi_result_value(r: ?*const Result) u32 {
    return (r orelse return 0).value;
}

export fn zi_result_ptr(r: ?*const Result) ?[*]const u8 {
    return (r orelse return null).text.ptr;
}

export fn zi_result_len(r: ?*const Result) u32 {
    return @intCast((r orelse return 0).text.len);
}

export fn zi_result_free(r: ?*Result) void {
    const out = r orelse return;
    gpa.free(out.text);
    gpa.destroy(out);
}
