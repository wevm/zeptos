//! The hand's side of cells whose engine runs on the brain. The brain keeps the cell loop, the
//! journal, and the snapshots, and each cell operation reaches this file as a `CellStep`, which
//! runs one pass of the cell in the hand's sandbox and returns its report. A nested call comes back
//! to the brain in the report, and the brain sends it to the hand as any other call.
//!
//! A frame holds at most 1 MiB, and a report with a snapshot can hold more. A payload therefore
//! arrives in pieces, and a report leaves in pieces: the step's reply carries the first one, and
//! `CellRead` returns the rest.
//!
//! A session's cells outlive a connection, so a brain that dials again resumes its step. `run` names
//! the brain's own cells. A step with another `run` comes from a brain that restarted, so the
//! session's old cells go, and that brain thaws its own from the journal.
const std = @import("std");
const decide = @import("hand");
const Cells = @import("cell.zig").Cells;

/// The bytes of a payload or a report that one frame carries. Base64 grows them by a third, to
/// 699,052 bytes of the frame's 1 MiB.
pub const piece_bytes: u32 = 512 << 10;

/// The longest payload or report. A thaw carries a snapshot and the turn's answers, which the engine bounds
/// at 32 MiB together, inside JSON strings.
pub const max_transfer_bytes: u64 = 64 << 20;

const missing: decide.Result = .{
    .err = "a piece of this cell operation is missing; nothing ran",
};

/// The sessions whose cells the hand holds. One past it replaces the oldest that runs no step.
const max_sessions: u32 = 64;

/// The drops that wait for a session's running operations: one for each request a brain can have open.
const max_dropped: u32 = 64;

/// The cells that a turn holds at once, as the engine bounds them (C8).
pub const max_cells: u32 = 8;

const encoder = std.base64.standard.Encoder;
const decoder = std.base64.standard.Decoder;

pub const Steps = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    runtime: Cells.Runtime,
    /// Guards the list, and each session's `uses`, `dropped`, and `closed`.
    mutex: std.Io.Mutex = .init,
    /// Oldest use first.
    sessions: std.ArrayList(*Session) = .empty,

    /// One session's cells. `mutex` holds them for one operation at a time.
    pub const Session = struct {
        name: []u8,
        run: u64,
        mutex: std.Io.Mutex = .init,
        state: ?*anyopaque = null,
        /// Oldest first, at most one for each cell.
        transfers: std.ArrayList(Transfer) = .empty,
        /// The operations that entered and did not leave.
        uses: u32 = 0,
        /// The operations whose cells go once no operation that entered before the drop remains.
        dropped: std.ArrayList(u64) = .empty,
        /// The session left the list, and its last operation frees it.
        closed: bool = false,
    };

    /// An operation whose payload still arrives, or whose report still leaves.
    const Transfer = struct {
        op: u64,
        payload: std.ArrayList(u8) = .empty,
        status: u32 = 0,
        report: []u8 = &.{},

        fn free(t: *Transfer, gpa: std.mem.Allocator) void {
            t.payload.deinit(gpa);
            gpa.free(t.report);
        }
    };

    pub fn deinit(self: *Steps) void {
        for (self.sessions.items) |s| {
            std.debug.assert(s.uses == 0);
            self.destroy(s);
        }
        self.sessions.deinit(self.gpa);
    }

    /// Takes the cells of session `name` for one step or read. The hand's reader calls it before
    /// the operation's task starts, so a drop that arrives later waits for the operation.
    pub fn enter(self: *Steps, name: []const u8, run: u64) error{OutOfMemory}!*Session {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.sessions.items, 0..) |s, i| {
            if (!std.mem.eql(u8, s.name, name)) continue;
            _ = self.sessions.orderedRemove(i);
            if (s.run == run) {
                self.sessions.appendAssumeCapacity(s);
                s.uses += 1;
                return s;
            }
            self.retire(s);
            break;
        }
        if (self.sessions.items.len >= max_sessions) for (self.sessions.items, 0..) |s, i| {
            if (s.uses > 0) continue;
            _ = self.sessions.orderedRemove(i);
            self.destroy(s);
            break;
        };
        try self.sessions.ensureUnusedCapacity(self.gpa, 1);
        const s = try self.gpa.create(Session);
        errdefer self.gpa.destroy(s);
        s.* = .{ .name = try self.gpa.dupe(u8, name), .run = run, .uses = 1 };
        self.sessions.appendAssumeCapacity(s);
        return s;
    }

    /// Ends the use that `enter` began.
    pub fn leave(self: *Steps, s: *Session) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        std.debug.assert(s.uses > 0);
        s.uses -= 1;
        if (s.uses > 0) return;
        if (s.closed) return self.destroy(s);
        self.dropAll(s);
    }

    /// Drops the cell that operation `op` last drove, or every cell of the session. Never waits
    /// for a script that computes: its own step drops it at the step's end.
    pub fn drop(self: *Steps, name: []const u8, run: u64, op: ?u64) error{OutOfMemory}!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.sessions.items, 0..) |s, i| {
            if (s.run != run or !std.mem.eql(u8, s.name, name)) continue;
            if (op) |o| {
                if (std.mem.indexOfScalar(u64, s.dropped.items, o) != null) return;
                // The end of the turn still drops the cell that the oldest entry names.
                if (s.dropped.items.len == max_dropped) _ = s.dropped.orderedRemove(0);
                try s.dropped.append(self.gpa, o);
                if (s.uses == 0) self.dropAll(s);
                return;
            }
            _ = self.sessions.orderedRemove(i);
            return self.retire(s);
        }
    }

    /// Answers a step or a read with the reply's value, in `arena`.
    pub fn perform(
        self: *Steps,
        arena: std.mem.Allocator,
        s: *Session,
        does: @FieldType(decide.CellOp, "does"),
    ) error{OutOfMemory}!decide.Result {
        s.mutex.lockUncancelable(self.io);
        defer s.mutex.unlock(self.io);
        switch (does) {
            .drop => unreachable,
            .read => |read| {
                const i = find(s, read.op) orelse
                    return .{ .err = "the hand holds no report for this cell operation" };
                return self.piece(arena, s, i, read.at);
            },
            .step => |step| {
                const i = find(s, step.op) orelse added: {
                    if (step.at != 0) return missing;
                    // Each cell has one operation at a time, so the oldest of more is abandoned.
                    if (s.transfers.items.len == max_cells) self.remove(s, 0);
                    try s.transfers.append(self.gpa, .{ .op = step.op });
                    break :added s.transfers.items.len - 1;
                };
                const t = &s.transfers.items[i];
                if (step.at != t.payload.items.len or t.report.len > 0) {
                    self.remove(s, i);
                    return missing;
                }
                errdefer self.remove(s, i);
                const size = decoder.calcSizeForSlice(step.data) catch return self.unreadable(s, i);
                if (step.at + size > max_transfer_bytes) return self.unreadable(s, i);
                const into = try t.payload.addManyAsSlice(self.gpa, size);
                decoder.decode(into, step.data) catch return self.unreadable(s, i);
                if (step.more) return .{ .ok = "{\"status\":0,\"size\":0,\"data\":\"\"}" };
                if (s.state == null) s.state = self.runtime.open(
                    self.runtime.ctx,
                    self.gpa,
                    self.io,
                    .{ .max_checks = step.max_checks, .memory_bytes = step.memory_bytes },
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Unavailable => {
                        self.remove(s, i);
                        return .{ .err = "the hand could not open a sandbox; nothing ran" };
                    },
                };
                const ran = try self.runtime.run(s.state.?, arena, step.op, t.payload.items);
                std.debug.assert(ran.status <= 2);
                t.payload.clearAndFree(self.gpa);
                t.status = ran.status;
                t.report = if (ran.snapshot) |snapshot|
                    try std.mem.concat(self.gpa, u8, &.{ ran.report, "\n", snapshot })
                else
                    try self.gpa.dupe(u8, ran.report);
                return self.piece(arena, s, i, 0);
            },
        }
    }

    fn unreadable(self: *Steps, s: *Session, i: usize) decide.Result {
        self.remove(s, i);
        return .{ .err = "the hand could not read this cell operation; nothing ran" };
    }

    /// The report's piece at `at`. The last one frees the report, which the reply then holds.
    fn piece(
        self: *Steps,
        arena: std.mem.Allocator,
        s: *Session,
        i: usize,
        at: u64,
    ) error{OutOfMemory}!decide.Result {
        const t = &s.transfers.items[i];
        if (at >= t.report.len) return .{ .err = "the cell operation's report ends before this" };
        const end = @min(t.report.len, at + piece_bytes);
        const bytes = t.report[@intCast(at)..end];
        const data = try arena.alloc(u8, encoder.calcSize(bytes.len));
        const value = try arena.print("{{\"status\":{d},\"size\":{d},\"data\":\"{s}\"}}", .{
            t.status,
            t.report.len,
            encoder.encode(data, bytes),
        });
        if (end == t.report.len) self.remove(s, i);
        return .{ .ok = value };
    }

    fn find(s: *Session, op: u64) ?usize {
        for (s.transfers.items, 0..) |t, i| if (t.op == op) return i;
        return null;
    }

    fn remove(self: *Steps, s: *Session, i: usize) void {
        var t = s.transfers.orderedRemove(i);
        t.free(self.gpa);
    }

    /// Drops what `dropped` names. No operation uses the session.
    fn dropAll(self: *Steps, s: *Session) void {
        std.debug.assert(s.uses == 0);
        for (s.dropped.items) |op| {
            if (s.state) |state| self.runtime.cancel(state, op);
            if (find(s, op)) |i| self.remove(s, i);
        }
        s.dropped.clearRetainingCapacity();
    }

    /// Frees a session that left the list, now or at its last operation's end.
    fn retire(self: *Steps, s: *Session) void {
        s.closed = true;
        if (s.uses == 0) self.destroy(s);
    }

    fn destroy(self: *Steps, s: *Session) void {
        if (s.state) |state| self.runtime.close(state);
        for (s.transfers.items) |*t| t.free(self.gpa);
        s.transfers.deinit(self.gpa);
        s.dropped.deinit(self.gpa);
        self.gpa.free(s.name);
        self.gpa.destroy(s);
    }
};
