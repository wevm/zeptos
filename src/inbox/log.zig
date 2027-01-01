//! A session's inbox and lease as rows of one log in a store (`specs/008-inbox`), for the Zig SDK
//! and the TypeScript package, whose stores have two operations: `append` with the length the
//! writer expects, and `read`. This module reads the rows and writes them, and `core.inbox`
//! makes every decision. Each host carries out the store operations: it reads new rows into
//! `ingest`, and after an append succeeds it ingests the rows it appended.
//!
//! The log is the scope `inbox/<session id>`. A row is one JSON object:
//!
//! - `{"lease":OWNER,"until":MS,"host":HOST,"pid":PID,"crashes":N,"cut":true,"open":[SEQ,...]}`:
//!   OWNER, a random id for one process, holds the lease until the wall clock reaches MS, which `0`
//!   sets at once. The holder writes a row again every third of its term. HOST and PID name the
//!   holder's machine and process when its host knows them, so a process on the same machine takes
//!   over at once from a holder that no longer runs (`probe`). `crashes` counts the holders before
//!   this one that stopped in the middle of the open turn, 0 when absent. `cut` ends a term early on
//!   purpose, so its holder is not one of them and the count stays. `open` lists the messages that wait
//!   unclaimed when the row lands, so a reader may start at the last lease row (`begin`).
//! - `{"msg":COMMAND}`: a message, an engine command or an `agent` message as `zeptos send` writes
//!   it (`bindings/zig/host/inbox.zig`). Its seq is its row's position plus one.
//! - `{"claim":SEQ}` and `{"withdraw":SEQ}`: the first of the two for one seq decides it (X2).
//! - `{"answer":SEQ,"text":WORD}`: the owner's answer to a message it claimed.
//!
//! Differences from the native host, which holds an exclusive `flock` on files:
//! - The lease ends at its deadline, not with its process. An owner that stalls past it may lose
//!   the lease to another process (`Expire` and `Takeover` in `specs/008-inbox/tla/Inbox.tla`).
//!   Every append names the log's length, so a lease row another process wrote makes the stalled
//!   owner's next append conflict, and the owner then reads that row and stops (`taken`). So a
//!   stalled owner can claim nothing after another took the lease, and the session's journal
//!   fences its records the same way (X1).
//! - A sender never takes the lease. It withdraws its message, or reads it as lost, once the
//!   lease is free, then returns, and its host opens the session itself. A withdraw needs no
//!   lease, since claim and withdraw rows are ordered in one log (X2). When another
//!   owner's lease row follows the claim of a message, its sender queues it again.
//!
//! Bounds: the log keeps only the messages that may still change for this process (those that
//! wait, its own, and the one it claimed), so its memory follows the open messages, not the
//! log's length. A reader starts at the last lease row, whose `open` holds the state before it,
//! so it reads the rows of about one lease term, not the whole log.
const std = @import("std");
const core = @import("core");

const Core = core.inbox;
const json = core.json;
const assert = std.debug.assert;

pub const Seq = Core.Seq;

/// Who holds the lease at a moment.
pub const Holder = enum { free, mine, other };

/// `lost`: another process took the lease after an owner claimed this process's message, so no
/// answer follows (X5).
pub const Status = enum { queued, claimed, withdrawn, answered, lost };

/// Settled messages between two compactions of `messages`.
const compact_every = 64;

const Message = struct {
    seq: Seq,
    status: Status = .queued,
    /// The command, owned, while it waits. Null for a message that `open` named, whose row lies
    /// before the log's base.
    command: ?[]u8,
    /// The owner's answer, owned.
    answer: ?[]u8 = null,
};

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
    unowned: enum { unowned, withdrawn, lost },
};

const Lease = struct {
    owner: []u8,
    until: u64,
    host: []u8,
    pid: u32,
    crashes: u32,
    cut: bool,
};

/// The fields of every row kind. A row is one of them.
const Row = struct {
    lease: ?json.String = null,
    until: ?json.Uint(u64) = null,
    host: ?json.String = null,
    pid: ?json.Uint(u32) = null,
    crashes: ?json.Uint(u32) = null,
    cut: ?bool = null,
    open: ?[]const json.Uint(Seq) = null,
    msg: json.Raw = .{},
    claim: ?json.Uint(Seq) = null,
    withdraw: ?json.Uint(Seq) = null,
    answer: ?json.Uint(Seq) = null,
    text: ?json.String = null,
};

/// Whether `row` is a lease row with `open`, from which a reader may start.
pub fn isBase(gpa: std.mem.Allocator, row: []const u8) bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const r = json.parse(Row, arena.allocator(), row) catch return false;
    return r.lease != null and r.open != null;
}

pub const Log = struct {
    gpa: std.mem.Allocator,
    /// This process's id in lease rows, owned.
    me: []u8,
    /// This process's machine and process id in lease rows, `host` owned. Empty and 0 when the
    /// host does not know them.
    host: []u8 = &.{},
    pid: u32 = 0,
    /// Rows ingested, the length the next append names.
    length: u32 = 0,
    /// The last lease row, its strings owned.
    lease: ?Lease = null,
    /// The messages that may still change for this process, in seq order.
    messages: std.ArrayList(Message) = .empty,
    /// Messages that settled since `messages` was last compacted.
    settled: u32 = 0,
    state: Core.State = .{},
    /// The seq of this process's message once it queued one.
    mine: ?Seq = null,
    /// The owner that claimed this process's message stopped, so the message goes to the next
    /// owner under a new seq. That owner may have admitted it, so `unowned` and `withdrawn`, which
    /// say that nothing ran, read as `lost`.
    again: bool = false,
    /// The message this owner claimed and has not answered.
    claiming: ?Seq = null,
    /// The message this owner last made a claim row for, until `claimed` reads it. Its append may
    /// land and lose its reply.
    trying: ?Seq = null,
    /// Another process wrote a lease row after this one took the lease, so this one no longer
    /// holds it, whatever the clock says (X1).
    taken: bool = false,
    /// False after `begin` until the base lease row is ingested.
    based: bool = true,

    pub fn init(gpa: std.mem.Allocator, me: []const u8, limit: u32) error{OutOfMemory}!Log {
        const log: Log = .{ .gpa = gpa, .me = try gpa.dupe(u8, me), .state = .{ .limit = limit } };
        assert(log.me.len == me.len);
        assert(log.state.role == .idle);
        return log;
    }

    pub fn deinit(self: *Log) void {
        for (self.messages.items) |m| {
            if (m.command) |c| self.gpa.free(c);
            if (m.answer) |a| self.gpa.free(a);
        }
        self.messages.deinit(self.gpa);
        if (self.lease) |l| self.freeLease(l);
        self.gpa.free(self.host);
        self.gpa.free(self.me);
    }

    /// Names this process's machine and process in its lease rows.
    pub fn identify(self: *Log, host: []const u8, pid: u32) error{OutOfMemory}!void {
        const copy = try self.gpa.dupe(u8, host);
        self.gpa.free(self.host);
        self.host = copy;
        self.pid = pid;
    }

    /// Starts reading at `position`, a row `isBase` accepts, instead of at 0. Before any row.
    pub fn begin(self: *Log, position: u32) void {
        std.debug.assert(self.length == 0);
        std.debug.assert(self.messages.items.len == 0);
        self.length = position;
        self.based = position == 0;
    }

    fn freeLease(self: *Log, l: Lease) void {
        self.gpa.free(l.owner);
        self.gpa.free(l.host);
    }

    /// Reads the row at position `length`. A row that does not read, from another writer's
    /// bug, takes its position and changes nothing.
    pub fn ingest(self: *Log, row: []const u8) error{OutOfMemory}!void {
        // A store log holds far fewer than 2^32 rows: each one is a write the lease paces.
        assert(self.length < std.math.maxInt(u32));
        const position = self.length;
        self.length += 1;
        defer assert(self.length == position + 1);
        var buffer: [512]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buffer);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        // Small rows parse in the buffer, and a long command in the arena.
        const a = if (row.len < 256) fba.allocator() else arena.allocator();
        const r = json.parse(Row, a, row) catch return;
        if (r.lease) |owner| return self.ingestLease(r, owner.value);
        if (r.msg.bytes.len > 0) {
            try self.messages.ensureUnusedCapacity(self.gpa, 1);
            self.messages.appendAssumeCapacity(
                .{ .seq = position + 1, .command = try self.gpa.dupe(u8, r.msg.bytes) },
            );
            // Seqs grow with position, which `find` relies on.
            const items = self.messages.items;
            if (items.len >= 2) assert(items[items.len - 2].seq < items[items.len - 1].seq);
        } else if (r.claim orelse r.withdraw) |seq| {
            const m = self.find(seq.value) orelse return;
            // X2: the first claim or withdraw of a message decides it.
            if (m.status != .queued) return;
            m.status = if (r.claim != null) .claimed else .withdrawn;
            if (m.command) |c| if (m.status == .withdrawn) {
                self.gpa.free(c);
                m.command = null;
            };
            self.settle();
        } else if (r.answer) |seq| {
            const m = self.find(seq.value) orelse return;
            if (m.status != .claimed) return;
            const text = try self.gpa.dupe(u8, if (r.text) |t| t.value else "");
            m.status = .answered;
            m.answer = text;
            if (m.command) |c| self.gpa.free(c);
            m.command = null;
            self.settle();
        }
    }

    fn ingestLease(self: *Log, r: Row, owner: []const u8) error{OutOfMemory}!void {
        const owner_copy = try self.gpa.dupe(u8, owner);
        errdefer self.gpa.free(owner_copy);
        const host_copy = try self.gpa.dupe(u8, if (r.host) |h| h.value else "");
        errdefer self.gpa.free(host_copy);
        if (!self.based) {
            // The base row: the messages that waited when it landed, whose rows come before it.
            const open = r.open orelse &.{};
            try self.messages.ensureUnusedCapacity(self.gpa, open.len);
            for (open) |seq| if (seq.value <= self.length - 1 and (self.messages.items.len == 0 or
                self.messages.items[self.messages.items.len - 1].seq < seq.value))
                self.messages.appendAssumeCapacity(.{ .seq = seq.value, .command = null });
            self.based = true;
        }
        // X1: another process's lease row ends this process's hold, even one that already
        // ended by the clock.
        if (!std.mem.eql(u8, owner, self.me) and Core.step(&self.state, .stopped) == .stop)
            self.taken = true;
        if (self.lease) |l| {
            if (!std.mem.eql(u8, l.owner, owner)) self.strand();
            self.freeLease(l);
        }
        self.lease = .{
            .owner = owner_copy,
            .until = if (r.until) |u| u.value else 0,
            .host = host_copy,
            .pid = if (r.pid) |p| p.value else 0,
            .crashes = if (r.crashes) |n| n.value else 0,
            .cut = r.cut orelse false,
        };
    }

    /// X5: another process's lease row makes every later append of the last holder conflict, so a
    /// claimed message without an answer never gets one, however long the new owner holds the lease.
    fn strand(self: *Log) void {
        const m = self.find(self.mine orelse return) orelse return;
        if (m.status == .claimed) m.status = .lost;
    }

    /// A message settled for this process: claimed, withdrawn, or answered. Every
    /// `compact_every` of them, drops the messages that can no longer change for it.
    fn settle(self: *Log) void {
        self.settled += 1;
        if (self.settled < compact_every) return;
        self.settled = 0;
        var kept: u32 = 0;
        for (self.messages.items) |m| {
            const keep = m.status == .queued or m.seq == self.mine or m.seq == self.claiming or
                m.seq == self.trying;
            if (keep) {
                self.messages.items[kept] = m;
                kept += 1;
                continue;
            }
            if (m.command) |c| self.gpa.free(c);
            if (m.answer) |a| self.gpa.free(a);
        }
        self.messages.shrinkRetainingCapacity(kept);
        std.debug.assert(self.messages.items.len == kept);
    }

    fn find(self: *Log, seq: Seq) ?*Message {
        // Seqs grow with position, so a binary search finds one.
        var lo: u32 = 0;
        var hi: u32 = @intCast(self.messages.items.len);
        // Each message is a row, so there are no more messages than rows.
        assert(hi <= self.length);
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            assert(mid < hi);
            const s = self.messages.items[mid].seq;
            if (s == seq) return &self.messages.items[mid];
            if (s < seq) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    pub fn holder(self: *const Log, now: u64) Holder {
        const l = self.lease orelse return .free;
        if (l.until <= now) return .free;
        return if (std.mem.eql(u8, l.owner, self.me)) .mine else .other;
    }

    /// The process id of the holder when another process on this machine holds the lease, so the
    /// host checks whether it still runs, or null. A host that names no machine probes nothing.
    pub fn probe(self: *const Log, now: u64) ?u32 {
        if (self.holder(now) != .other or self.host.len == 0) return null;
        const l = self.lease.?;
        if (l.pid == 0 or !std.mem.eql(u8, l.host, self.host)) return null;
        return l.pid;
    }

    /// The messages that wait unclaimed.
    pub fn unclaimed(self: *const Log) u32 {
        var n: u32 = 0;
        for (self.messages.items) |m| n += @intFromBool(m.status == .queued);
        assert(n <= self.messages.items.len);
        return n;
    }

    /// How many holders stopped in the middle of the turn this process goes on with.
    pub fn crashes(self: *const Log) u32 {
        const l = self.lease orelse return 0;
        if (std.mem.eql(u8, l.owner, self.me)) return l.crashes;
        if (l.until == 0) return 0;
        return if (l.cut) l.crashes else l.crashes +| 1;
    }

    /// This owner is about to store a journal record that starts with `head`. When it is the first
    /// one of a new turn, the holders that stopped before the turn no longer count. True when the
    /// lease row still counts them, so the owner writes it again before it stores the record.
    pub fn storing(self: *Log, head: *const [16]u8) bool {
        assert(self.state.role == .owning);
        const intent = head[12] == @backingInt(core.journal.Type.intent);
        const first = intent and std.mem.readInt(u32, head[8..12], .little) == 0;
        if (!first or self.crashes() == 0) return false;
        self.lease.?.crashes = 0;
        return true;
    }

    /// A lease row for this process until `until`, which the caller frees. `0` releases.
    pub fn leaseRow(self: *const Log, until: u64) error{OutOfMemory}![]u8 {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        errdefer out.deinit();
        const w = &out.writer;
        try writeString(w, "{\"lease\":", self.me);
        w.print(",\"until\":{d}", .{until}) catch return error.OutOfMemory;
        if (self.host.len > 0) try writeString(w, ",\"host\":", self.host);
        if (self.pid != 0) w.print(",\"pid\":{d}", .{self.pid}) catch return error.OutOfMemory;
        const own = self.lease != null and std.mem.eql(u8, self.lease.?.owner, self.me);
        const cut = own and until != 0 and until < self.lease.?.until;
        if (cut) w.writeAll(",\"cut\":true") catch return error.OutOfMemory;
        const count = if (until == 0) 0 else self.crashes();
        if (count > 0) w.print(",\"crashes\":{d}", .{count}) catch return error.OutOfMemory;
        w.writeAll(",\"open\":[") catch return error.OutOfMemory;
        var first = true;
        for (self.messages.items) |m| if (m.status == .queued) {
            w.print("{s}{d}", .{ if (first) "" else ",", m.seq }) catch return error.OutOfMemory;
            first = false;
        };
        w.writeAll("]}") catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    // The owner's side.

    /// Whether this process may take the lease now: free, already its own, or held by a process
    /// on this machine that `dead` says no longer runs (X1).
    pub fn mayLease(self: *const Log, now: u64, dead: bool) bool {
        if (self.taken) return false;
        return self.holder(now) != .other or (dead and self.probe(now) != null);
    }

    /// After this process's lease row was ingested: whether it still holds the lease, which a
    /// later row from another process takes (X1). The rows decide, not the clock: the host keeps
    /// the term on its own monotonic clock.
    pub fn owned(self: *Log) bool {
        if (self.taken) return false;
        const l = self.lease orelse return false;
        if (l.until == 0 or !std.mem.eql(u8, l.owner, self.me)) return false;
        if (self.state.role == .owning) return true;
        _ = Core.step(&self.state, .{ .lease = .{ .acquired = true } });
        // An SDK owner comes with no request of its own, so its own part is served.
        _ = Core.step(&self.state, .{ .handle = .{ .own = true, .known = false } });
        return true;
    }

    /// The message whose claim landed without the owner learning so (X5).
    fn unread(self: *const Log) ?Seq {
        const seq = self.trying orelse return null;
        for (self.messages.items) |m| if (m.seq == seq and m.status == .claimed) return seq;
        return null;
    }

    /// The oldest message that waits, which the owner claims next (X3), or null. A message whose
    /// claim landed without a reply comes first, and a second claim row for it changes nothing.
    pub fn next(self: *const Log) error{OutOfMemory}!?Seq {
        if (self.unread()) |seq| return seq;
        var seqs: std.ArrayList(Seq) = .empty;
        defer seqs.deinit(self.gpa);
        for (self.messages.items) |m| if (m.status == .queued) try seqs.append(self.gpa, m.seq);
        assert(seqs.items.len == self.unclaimed());
        var state = self.state;
        return switch (Core.step(&state, .{ .listed = seqs.items })) {
            .claim => |seq| seq,
            else => null,
        };
    }

    /// The claim row for `seq`, which the caller frees.
    pub fn claimRow(self: *Log, seq: Seq) error{OutOfMemory}![]u8 {
        self.trying = seq;
        return self.gpa.print("{{\"claim\":{d}}}", .{seq});
    }

    /// After its claim row was ingested: whether this process holds the claim of `seq`, which
    /// another process's withdraw may have taken first, and the command it runs. An empty
    /// command means the message's row lies before the log's base, so the host reads row
    /// `seq - 1` and passes it to `body`. The claim is this owner's to answer only then, so a read
    /// that fails leaves it to the next `next`.
    pub fn claimed(self: *Log, seq: Seq) ?[]const u8 {
        const m = self.find(seq);
        if (m == null or m.?.status != .claimed) {
            self.trying = null;
            return null;
        }
        const command = m.?.command orelse return "";
        self.take(seq);
        return command;
    }

    /// This owner answers `seq` from here on.
    fn take(self: *Log, seq: Seq) void {
        assert(self.claiming == null);
        self.trying = null;
        self.claiming = seq;
        _ = Core.step(&self.state, .{ .listed = &.{seq} });
    }

    /// The command of claimed message `seq` from its row, which the host read at `seq - 1`.
    /// Empty when the row holds no message.
    pub fn body(self: *Log, seq: Seq, row: []const u8) error{OutOfMemory}![]const u8 {
        const m = self.find(seq) orelse return "";
        assert(m.command == null);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const message = if (json.parse(Row, arena.allocator(), row)) |r| r.msg.bytes else |_| "";
        if (message.len > 0) m.command = try self.gpa.dupe(u8, message);
        self.take(seq);
        return m.command orelse "";
    }

    /// Whether the owner answers a claimed message with the request the journal holds (X6),
    /// `known` when it does.
    pub fn existing(self: *Log, known: bool) bool {
        return Core.step(
            &self.state,
            .{ .handle = .{ .own = false, .known = known } },
        ) == .existing;
    }

    /// The answer row for `seq`, which the caller frees.
    pub fn answerRow(self: *const Log, seq: Seq, text: []const u8) error{OutOfMemory}![]u8 {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        errdefer out.deinit();
        out.writer.print("{{\"answer\":{d},", .{seq}) catch return error.OutOfMemory;
        try writeString(&out.writer, "\"text\":", text);
        out.writer.writeByte('}') catch return error.OutOfMemory;
        assert(out.written().len > text.len);
        return out.toOwnedSlice();
    }

    /// After the answer row was ingested, or once the owner gives the claim up.
    pub fn answered(self: *Log) void {
        self.claiming = null;
        _ = Core.step(&self.state, .answered);
    }

    /// Whether the owner may release the lease: nothing claimed is unanswered and nothing waits
    /// (X4). True moves the core to done, and the host appends `leaseRow(0)`.
    pub fn quiet(self: *Log) bool {
        if (self.unread() != null) return false;
        return Core.step(&self.state, .{ .quiet = .{ .unclaimed = self.unclaimed() } }) == .release;
    }

    // The sender's side.

    /// The next step of sending `command`, after the host read every new row. The caller frees
    /// an `append` row.
    pub fn send(self: *Log, command: []const u8, now: u64) error{OutOfMemory}!Next {
        const free = self.holder(now) == .free;
        switch (self.state.role) {
            .idle => {
                if (free) return .{ .unowned = if (self.again) .lost else .unowned };
                return self.queue(command);
            },
            .waiting => {
                const m = self.find(self.mine.?).?;
                if (Core.step(
                    &self.state,
                    .{ .poll = .{ .answered = m.status == .answered } },
                ) == .done) return .{ .answered = m.answer.? };
                if (!free) {
                    // X5: a waiting sender reads its message's end once the lease is free, and
                    // queues a lost one again for the new owner, which admits it once (X6).
                    if (m.status != .lost) return .wait;
                    _ = Core.step(&self.state, .stranded);
                    self.mine = null;
                    self.again = true;
                    if (named(command)) return self.queue(command);
                    // Without a request id the new owner would run the message twice.
                    self.state.role = .done;
                    return .{ .unowned = .lost };
                }
                switch (m.status) {
                    .withdrawn => {
                        _ = Core.step(
                            &self.state,
                            .{ .lease = .{ .acquired = true, .mine = .queued } },
                        );
                        self.state.role = .done;
                        return .{ .unowned = if (self.again) .lost else .withdrawn };
                    },
                    .queued => return .{
                        .append = .{
                            .row = try self.gpa.print("{{\"withdraw\":{d}}}", .{m.seq}),
                            .expected = self.length,
                        },
                    },
                    else => {
                        // X2: a claimed message stays the claimer's, so it is lost, never
                        // withdrawn.
                        _ = Core.step(
                            &self.state,
                            .{ .lease = .{ .acquired = true, .mine = .claimed } },
                        );
                        self.state.role = .done;
                        return .{ .unowned = .lost };
                    },
                }
            },
            .owning, .done => unreachable,
        }
    }

    /// The row that queues `command` for the owner, unless the inbox is full (X7).
    fn queue(self: *Log, command: []const u8) error{OutOfMemory}!Next {
        assert(self.mine == null);
        var state = self.state;
        // X7: at most `limit` messages wait unclaimed.
        return switch (Core.step(&state, .{ .held = .{ .unclaimed = self.unclaimed() } })) {
            .enqueue => {
                var out: std.Io.Writer.Allocating = .init(self.gpa);
                errdefer out.deinit();
                out.writer.writeAll("{\"msg\":") catch return error.OutOfMemory;
                out.writer.writeAll(command) catch return error.OutOfMemory;
                out.writer.writeByte('}') catch return error.OutOfMemory;
                assert(out.written().len == command.len + "{\"msg\":}".len);
                return .{ .append = .{ .row = try out.toOwnedSlice(), .expected = self.length } };
            },
            else => {
                // The owner claims what waits, so a message queued again gets its place.
                if (self.again) return .wait;
                self.state = state;
                return .inbox_full;
            },
        };
    }

    /// After a `send` row was appended at `expected` and ingested: the message row names this
    /// process's message.
    pub fn sent(self: *Log, expected: u32) void {
        if (self.state.role != .idle) return;
        _ = Core.step(&self.state, .{ .held = .{ .unclaimed = 0 } });
        self.mine = expected + 1;
        assert(self.mine.? > expected);
    }
};

/// Whether a command names its request, so an owner admits it once. A JSON string escapes its
/// quotes, so the bytes are a key.
fn named(command: []const u8) bool {
    return std.mem.indexOf(u8, command, "\"request_id\":\"") != null;
}

fn writeString(w: *std.Io.Writer, prefix: []const u8, text: []const u8) error{OutOfMemory}!void {
    // Each prefix names a JSON key.
    assert(prefix.len > 0);
    assert(prefix[prefix.len - 1] == ':');
    w.writeAll(prefix) catch return error.OutOfMemory;
    std.json.Stringify.value(text, .{}, w) catch return error.OutOfMemory;
}

const testing = std.testing;

/// A log in memory that two `Log`s append to with the length they expect, as a store does.
const Rows = struct {
    rows: std.ArrayList([]u8) = .empty,

    fn deinit(self: *Rows) void {
        for (self.rows.items) |r| testing.allocator.free(r);
        self.rows.deinit(testing.allocator);
    }

    /// Appends when `expected` is the length, and takes `row`. False on a conflict.
    fn append(self: *Rows, expected: u32, row: []u8) !bool {
        if (expected != self.rows.items.len) {
            testing.allocator.free(row);
            return false;
        }
        try self.rows.append(testing.allocator, row);
        return true;
    }

    fn catchUp(self: *const Rows, log: *Log) !void {
        while (log.length < self.rows.items.len) try log.ingest(self.rows.items[log.length]);
    }
};

test "a message reaches the owner, which claims, answers, and then releases" {
    var rows: Rows = .{};
    defer rows.deinit();
    var owner: Log = try .init(testing.allocator, "o", 64);
    defer owner.deinit();
    var sender: Log = try .init(testing.allocator, "s", 64);
    defer sender.deinit();

    try testing.expect(owner.mayLease(1000, false));
    try testing.expect(try rows.append(0, try owner.leaseRow(31_000)));
    try rows.catchUp(&owner);
    try testing.expect(owner.owned());
    try testing.expectEqual(Holder.mine, owner.holder(1000));

    try rows.catchUp(&sender);
    try testing.expectEqual(Holder.other, sender.holder(1000));
    const queue = try sender.send(
        "{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"hi\"}",
        1000,
    );
    try testing.expect(try rows.append(queue.append.expected, queue.append.row));
    try rows.catchUp(&sender);
    sender.sent(queue.append.expected);
    try testing.expectEqual(Next.wait, try sender.send("", 1000));

    // X4: a waiting message keeps the lease.
    try rows.catchUp(&owner);
    try testing.expect(!owner.quiet());
    const seq = (try owner.next()).?;
    try testing.expectEqual(@as(Seq, 2), seq);
    try testing.expect(try rows.append(owner.length, try owner.claimRow(seq)));
    try rows.catchUp(&owner);
    try testing.expectEqualStrings(
        "{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"hi\"}",
        owner.claimed(seq).?,
    );
    try testing.expect(!owner.existing(false));
    try testing.expect(try rows.append(owner.length, try owner.answerRow(seq, "queued")));
    try rows.catchUp(&owner);
    owner.answered();

    try rows.catchUp(&sender);
    try testing.expectEqualStrings("queued", (try sender.send("", 1000)).answered);
    try testing.expect(owner.quiet());
    try testing.expect(try rows.append(owner.length, try owner.leaseRow(0)));
    try rows.catchUp(&sender);
    try testing.expectEqual(Holder.free, sender.holder(1000));
}

test "a sender withdraws its message once the lease ends, or reads a claimed one as lost" {
    for ([_]bool{ false, true }) |claim| {
        var rows: Rows = .{};
        defer rows.deinit();
        var owner: Log = try .init(testing.allocator, "o", 64);
        defer owner.deinit();
        var sender: Log = try .init(testing.allocator, "s", 64);
        defer sender.deinit();
        _ = try rows.append(0, try owner.leaseRow(5000));
        try rows.catchUp(&owner);
        try testing.expect(owner.owned());
        try rows.catchUp(&sender);
        const queue = try sender.send("{}", 1000);
        _ = try rows.append(queue.append.expected, queue.append.row);
        try rows.catchUp(&sender);
        sender.sent(queue.append.expected);
        if (claim) {
            try rows.catchUp(&owner);
            _ = try rows.append(owner.length, try owner.claimRow((try owner.next()).?));
            try rows.catchUp(&sender);
        }
        // The owner stops: before its deadline the sender waits, and at it the lease is free.
        try testing.expectEqual(Next.wait, try sender.send("", 4999));
        const after = try sender.send("", 5000);
        if (claim) {
            try testing.expectEqual(Next{ .unowned = .lost }, after);
            continue;
        }
        try testing.expect(try rows.append(after.append.expected, after.append.row));
        try rows.catchUp(&sender);
        try testing.expectEqual(Next{ .unowned = .withdrawn }, try sender.send("", 5000));
        // X2: the owner, back before it read the withdraw, claims nothing.
        try rows.catchUp(&owner);
        try testing.expectEqual(@as(?Seq, null), try owner.next());
    }
}

test "a claim and a withdraw of one message: the first row decides" {
    // X2, both orders: the sender of seq 2 reads its message as withdrawn or lost.
    for ([_]bool{ false, true }) |claim_first| {
        var rows: Rows = .{};
        defer rows.deinit();
        var sender: Log = try .init(testing.allocator, "s", 64);
        defer sender.deinit();
        _ = try rows.append(0, try testing.allocator.dupe(u8, "{\"lease\":\"o\",\"until\":5000}"));
        try rows.catchUp(&sender);
        const queue = try sender.send("{}", 1000);
        _ = try rows.append(queue.append.expected, queue.append.row);
        try rows.catchUp(&sender);
        sender.sent(queue.append.expected);
        const first: []const u8 = if (claim_first) "{\"claim\":2}" else "{\"withdraw\":2}";
        const second: []const u8 = if (claim_first) "{\"withdraw\":2}" else "{\"claim\":2}";
        _ = try rows.append(2, try testing.allocator.dupe(u8, first));
        _ = try rows.append(3, try testing.allocator.dupe(u8, second));
        try rows.catchUp(&sender);
        try testing.expectEqual(
            Next{ .unowned = if (claim_first) .lost else .withdrawn },
            try sender.send("", 5000),
        );
    }
}

test "a send to a free lease is unowned, and one past the limit is refused" {
    var rows: Rows = .{};
    defer rows.deinit();
    var sender: Log = try .init(testing.allocator, "s", 1);
    defer sender.deinit();
    try testing.expectEqual(Next{ .unowned = .unowned }, try sender.send("{}", 1000));
    // A lease that ended at 1000 is free at 1000, and held at 999.
    _ = try rows.append(0, try testing.allocator.dupe(u8, "{\"lease\":\"o\",\"until\":1000}"));
    _ = try rows.append(1, try testing.allocator.dupe(u8, "{\"msg\":{}}"));
    try rows.catchUp(&sender);
    try testing.expectEqual(Next{ .unowned = .unowned }, try sender.send("{}", 1000));
    // X7: a limit of one, and one message waits.
    try testing.expectEqual(Next.inbox_full, try sender.send("{}", 999));
}

test "the owner claims the oldest message, and a row that does not read takes its place" {
    var rows: Rows = .{};
    defer rows.deinit();
    var owner: Log = try .init(testing.allocator, "o", 64);
    defer owner.deinit();
    _ = try rows.append(0, try owner.leaseRow(5000));
    _ = try rows.append(1, try testing.allocator.dupe(u8, "not json"));
    _ = try rows.append(2, try testing.allocator.dupe(u8, "{\"msg\":{\"n\":1}}"));
    _ = try rows.append(3, try testing.allocator.dupe(u8, "{\"msg\":{\"n\":2}}"));
    try rows.catchUp(&owner);
    try testing.expect(owner.owned());
    // X3: seq 3 (position 2) before seq 4, and the bad row at position 1 is no message.
    try testing.expectEqual(@as(?Seq, 3), try owner.next());
    try testing.expectEqual(@as(u32, 2), owner.unclaimed());
}
