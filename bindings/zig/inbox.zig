//! A session's inbox and lease rows behind the C library's `zi_*`, with the names the SDK uses.
//! src/capi/inbox.c describes each call.
const std = @import("std");

const assert = std.debug.assert;

/// The decisions of a host that keeps its inbox in files.
pub const files = @import("inbox_files.zig");

/// A message's place in the inbox: its row's position plus one.
pub const Seq = u64;

/// Who holds the lease at a moment.
pub const Holder = enum(u32) { free, mine, other };

/// What a process is to its session's inbox.
pub const Role = enum(u32) { idle, waiting, owning, done };

/// What `send` asks the host to do next, or how the message ended.
pub const Next = union(enum) {
    /// Append `row` at `expected`, ingest it on success, and read new rows on a conflict.
    append: struct { row: []u8, expected: u32 },
    /// Wait about 100 ms, read new rows, and ask again.
    wait,
    /// The owner's answer.
    answered: []const u8,
    /// The inbox is full (X7).
    inbox_full,
    /// No process holds the lease, so the host serves the command itself: `unowned` before it
    /// queued, `withdrawn` after, or `lost` when an owner claimed it and stopped (X5). Another
    /// process may hold the lease after `lost` for a command without a request id.
    unowned: enum(u32) { unowned, withdrawn, lost },
};

const Handle = opaque {};
const Result = opaque {};

/// Where a log stands, as `zi_look` writes it.
const Look = extern struct { until: u64, length: u32, role: Role };

extern fn zi_open(me: [*]const u8, len: u32, limit: u32) ?*Handle;
extern fn zi_close(log: *Handle) void;
extern fn zi_identify(log: *Handle, host: [*]const u8, len: u32, pid: u32) u32;
extern fn zi_base(row: [*]const u8, len: u32) u32;
extern fn zi_begin(log: *Handle, position: u32) void;
extern fn zi_ingest(log: *Handle, row: [*]const u8, len: u32) u32;
extern fn zi_look(log: *Handle, out: *Look) void;
extern fn zi_holder(log: *const Handle, now: u64) Holder;
extern fn zi_probe(log: *const Handle, now: u64) u32;
extern fn zi_unclaimed(log: *const Handle) u32;
extern fn zi_crashes(log: *const Handle) u32;
extern fn zi_storing(log: *Handle, head: *const [16]u8) u32;
extern fn zi_lease_row(log: *const Handle, until: u64) ?*Result;
extern fn zi_may_lease(log: *const Handle, now: u64, dead: u32) u32;
extern fn zi_owned(log: *Handle) u32;
extern fn zi_next(log: *const Handle) u64;
extern fn zi_claim_row(log: *Handle, seq: u64) ?*Result;
extern fn zi_claimed(log: *Handle, seq: u64) ?*Result;
extern fn zi_body(log: *Handle, seq: u64, row: [*]const u8, len: u32) ?*Result;
extern fn zi_existing(log: *Handle, known: u32) u32;
extern fn zi_answer_row(log: *const Handle, seq: u64, text: [*]const u8, len: u32) ?*Result;
extern fn zi_answered(log: *Handle) void;
extern fn zi_quiet(log: *Handle) u32;
extern fn zi_send(log: *Handle, command: [*]const u8, len: u32, now: u64) ?*Result;
extern fn zi_sent(log: *Handle, expected: u32) void;
extern fn zi_result_kind(result: *const Result) u32;
extern fn zi_result_value(result: *const Result) u32;
extern fn zi_result_ptr(result: *const Result) [*]const u8;
extern fn zi_result_len(result: *const Result) u32;
extern fn zi_result_free(result: *Result) void;

/// Whether `row` is a lease row with `open`, from which a reader may start.
pub fn isBase(_: std.mem.Allocator, row: []const u8) bool {
    return zi_base(row.ptr, @intCast(row.len)) == 1;
}

/// One process's view of a session's inbox. Every field but `gpa` is read only.
pub const Log = struct {
    /// Owns the rows that a call returns.
    gpa: std.mem.Allocator,
    handle: *Handle,
    /// This process's id in lease rows, owned.
    me: []u8,
    /// Rows ingested, the length the next append names.
    length: u32 = 0,
    /// The last lease row, or null before one and after a release.
    lease: ?struct { until: u64 } = null,
    state: struct { role: Role = .idle } = .{},
    /// The message this owner claimed and has not answered.
    claiming: ?Seq = null,
    /// Holds the text that the last `claimed`, `body` or `send` returned.
    text: ?*Result = null,

    pub fn init(gpa: std.mem.Allocator, me: []const u8, limit: u32) error{OutOfMemory}!Log {
        const name = try gpa.dupe(u8, me);
        errdefer gpa.free(name);
        const handle = zi_open(me.ptr, @intCast(me.len), limit) orelse return error.OutOfMemory;
        return .{ .gpa = gpa, .handle = handle, .me = name };
    }

    pub fn deinit(self: *Log) void {
        if (self.text) |text| zi_result_free(text);
        zi_close(self.handle);
        self.gpa.free(self.me);
    }

    /// Names this process's machine and process in its lease rows.
    pub fn identify(self: *Log, host: []const u8, pid: u32) error{OutOfMemory}!void {
        if (zi_identify(self.handle, host.ptr, @intCast(host.len), pid) == 0)
            return error.OutOfMemory;
    }

    /// Starts reading at `position`, a row `isBase` accepts, instead of at 0. Before any row.
    pub fn begin(self: *Log, position: u32) void {
        assert(self.length == 0);
        zi_begin(self.handle, position);
        self.look();
        assert(self.length == position);
    }

    /// Reads the row at position `length`. A row that does not read takes its position and changes
    /// nothing.
    pub fn ingest(self: *Log, row: []const u8) error{OutOfMemory}!void {
        const position = self.length;
        if (zi_ingest(self.handle, row.ptr, @intCast(row.len)) == 0) return error.OutOfMemory;
        self.look();
        assert(self.length == position + 1);
    }

    pub fn holder(self: *const Log, now: u64) Holder {
        return zi_holder(self.handle, now);
    }

    /// The process id of the holder when another process on this machine holds the lease, or null.
    pub fn probe(self: *const Log, now: u64) ?u32 {
        const pid = zi_probe(self.handle, now);
        return if (pid == 0) null else pid;
    }

    /// The messages that wait unclaimed.
    pub fn unclaimed(self: *const Log) u32 {
        return zi_unclaimed(self.handle);
    }

    /// How many holders stopped in the middle of the turn this process goes on with.
    pub fn crashes(self: *const Log) u32 {
        return zi_crashes(self.handle);
    }

    /// This owner is about to store a journal record that starts with `head`. True when it writes
    /// its lease row again first, since the row counts crashes from before the record's turn.
    pub fn storing(self: *Log, head: *const [16]u8) bool {
        assert(self.state.role == .owning);
        return zi_storing(self.handle, head) == 1;
    }

    /// A lease row for this process until `until`, which the caller frees. `0` releases.
    pub fn leaseRow(self: *const Log, until: u64) error{OutOfMemory}![]u8 {
        return self.rowOf(zi_lease_row(self.handle, until));
    }

    /// Whether this process may take the lease now. `dead` says that the probed holder no longer
    /// runs (X1).
    pub fn mayLease(self: *const Log, now: u64, dead: bool) bool {
        return zi_may_lease(self.handle, now, @intFromBool(dead)) == 1;
    }

    /// After this process's lease row was ingested: whether it still holds the lease (X1).
    pub fn owned(self: *Log) bool {
        defer self.look();
        return zi_owned(self.handle) == 1;
    }

    /// The oldest message that waits, which the owner claims next (X3), or null.
    pub fn next(self: *const Log) error{OutOfMemory}!?Seq {
        const seq = zi_next(self.handle);
        return if (seq == 0) null else seq;
    }

    /// The claim row for `seq`, which the caller frees.
    pub fn claimRow(self: *Log, seq: Seq) error{OutOfMemory}![]u8 {
        return self.rowOf(zi_claim_row(self.handle, seq));
    }

    /// After its claim row was ingested: the command of `seq`, or null when a withdraw came first.
    /// An empty command means that the host reads row `seq - 1` and passes it to `body`. The command
    /// stays until the next `claimed`, `body` or `send`.
    pub fn claimed(self: *Log, seq: Seq) ?[]const u8 {
        assert(self.claiming == null);
        const result = zi_claimed(self.handle, seq) orelse @panic("out of memory");
        const command = self.keep(result);
        if (zi_result_kind(result) == 1) return null;
        if (command.len > 0) self.claiming = seq;
        return command;
    }

    /// The command of claimed message `seq` from its row, which the host read at `seq - 1`. Empty
    /// when the row holds no message. It stays as that of `claimed` does.
    pub fn body(self: *Log, seq: Seq, row: []const u8) error{OutOfMemory}![]const u8 {
        assert(self.claiming == null);
        const result = zi_body(self.handle, seq, row.ptr, @intCast(row.len)) orelse
            return error.OutOfMemory;
        self.claiming = seq;
        return self.keep(result);
    }

    /// Whether the owner answers a claimed message with the request the journal holds (X6), `known`
    /// when it does.
    pub fn existing(self: *Log, known: bool) bool {
        return zi_existing(self.handle, @intFromBool(known)) == 1;
    }

    /// The answer row for `seq`, which the caller frees.
    pub fn answerRow(self: *const Log, seq: Seq, text: []const u8) error{OutOfMemory}![]u8 {
        return self.rowOf(zi_answer_row(self.handle, seq, text.ptr, @intCast(text.len)));
    }

    /// After the answer row was ingested, or once the owner gives the claim up.
    pub fn answered(self: *Log) void {
        zi_answered(self.handle);
        self.claiming = null;
    }

    /// Whether the owner may release the lease: nothing claimed is unanswered and nothing waits
    /// (X4).
    pub fn quiet(self: *Log) bool {
        defer self.look();
        return zi_quiet(self.handle) == 1;
    }

    /// The next step of sending `command`, after the host read every new row. The caller frees an
    /// `append` row. An answer stays as the command of `claimed` does.
    pub fn send(self: *Log, command: []const u8, now: u64) error{OutOfMemory}!Next {
        assert(self.state.role == .idle or self.state.role == .waiting);
        defer self.look();
        const result = zi_send(self.handle, command.ptr, @intCast(command.len), now) orelse
            return error.OutOfMemory;
        const value = zi_result_value(result);
        switch (zi_result_kind(result)) {
            0 => return .{ .append = .{ .row = try self.rowOf(result), .expected = value } },
            2 => return .{ .answered = self.keep(result) },
            else => |kind| {
                zi_result_free(result);
                return switch (kind) {
                    1 => .wait,
                    3 => .inbox_full,
                    4 => .{ .unowned = @fromBackingInt(value) },
                    else => unreachable,
                };
            },
        }
    }

    /// After a `send` row was appended at `expected` and ingested.
    pub fn sent(self: *Log, expected: u32) void {
        zi_sent(self.handle, expected);
        self.look();
    }

    fn look(self: *Log) void {
        var out: Look = undefined;
        zi_look(self.handle, &out);
        self.length = out.length;
        self.lease = if (out.until == 0) null else .{ .until = out.until };
        self.state.role = out.role;
    }

    /// The text of `result`, which the log keeps in place of the last one.
    fn keep(self: *Log, result: *Result) []const u8 {
        if (self.text) |last| zi_result_free(last);
        self.text = result;
        return bytesOf(result);
    }

    /// A copy of the text of `result`, in `gpa`.
    fn rowOf(self: *const Log, result: ?*Result) error{OutOfMemory}![]u8 {
        const row = result orelse return error.OutOfMemory;
        defer zi_result_free(row);
        return self.gpa.dupe(u8, bytesOf(row));
    }
};

fn bytesOf(result: *const Result) []const u8 {
    return zi_result_ptr(result)[0..zi_result_len(result)];
}
