//! Running one reply's tool calls: which calls start, when a permit is asked, what cancel does,
//! and when the results go back. Pure: no I/O, no clock, no allocation. The caller owns the
//! call array, sized by its limits.
//!
//! Model: `specs/002-tools/tla/Tools.tla`. Laws: `specs/002-tools/README.md`. Each rule below names
//! its law. With `parallel` on the whole reply is one batch, and with it off every call is a batch
//! alone. Batches run in order, and results are kept by call position. Cancel does not wait for
//! running calls. The oracle's per-tool parallel-safe set is empty in zeptos, so no call shares a
//! batch by its tool alone.
const std = @import("std");

pub const Phase = enum(u8) { waiting, permitting, running, done };

pub const Outcome = enum(u8) { none, ok, failed, denied, interrupted };

pub const Call = struct {
    /// The tool needs a permit from the host before it runs.
    gated: bool,
    phase: Phase = .waiting,
    outcome: Outcome = .none,
};

pub const Reply = struct {
    calls: []Call,
    /// Every call may share a batch. Off in `zeptos exec`.
    parallel: bool,
    started: bool = false,
    cancelled: bool = false,
    finished: bool = false,
    /// The current batch is `calls[batch_start..batch_end]`.
    batch_start: u16 = 0,
    batch_end: u16 = 0,

    pub fn init(calls: []Call, parallel: bool) Reply {
        std.debug.assert(calls.len > 0);
        std.debug.assert(calls.len <= std.math.maxInt(u16));
        return .{ .calls = calls, .parallel = parallel };
    }
};

pub const Event = union(enum) {
    start,
    /// The host answered the permit for call `index`.
    permitted: struct { index: u16, allowed: bool },
    /// Call `index` finished running.
    ran: struct { index: u16, ok: bool },
    cancel,
};

/// What the engine does after a step. Calls `started_begin..started_end` just left `waiting`:
/// each is now `permitting` (ask the host for a permit) or `running` (dispatch it). `run` is a
/// call that just got its permit. `finished` is set once, when the last call is done: the
/// results go back in call order.
pub const Plan = struct {
    started_begin: u16 = 0,
    started_end: u16 = 0,
    run: ?u16 = null,
    finished: bool = false,
};

pub fn step(reply: *Reply, event: Event) Plan {
    if (reply.finished) return .{};
    switch (event) {
        .start => {
            if (reply.started) return .{};
            reply.started = true;
            return nextBatch(reply);
        },
        .permitted => |p| {
            if (p.index >= reply.calls.len) return .{};
            const call = &reply.calls[p.index];
            // T4: an answer for a call that is not waiting for one changes nothing.
            if (call.phase != .permitting) return .{};
            if (p.allowed) {
                // T3: a gated call runs only after an allowed permit.
                call.phase = .running;
                return .{ .run = p.index };
            }
            call.phase = .done;
            call.outcome = .denied;
            return afterDone(reply);
        },
        .ran => |r| {
            if (r.index >= reply.calls.len) return .{};
            const call = &reply.calls[r.index];
            // T4: a duplicate or late report changes nothing.
            if (call.phase != .running) return .{};
            call.phase = .done;
            call.outcome = if (r.ok) .ok else .failed;
            return afterDone(reply);
        },
        .cancel => {
            // T5: nothing starts after cancel, and every unfinished call is interrupted.
            reply.cancelled = true;
            for (reply.calls) |*call| if (call.phase != .done) {
                call.phase = .done;
                call.outcome = .interrupted;
            };
            reply.finished = true;
            return .{ .finished = true };
        },
    }
}

/// A call became done. When it was the batch's last, the next batch starts, or the reply
/// finishes when there is none.
fn afterDone(reply: *Reply) Plan {
    for (reply.calls[reply.batch_start..reply.batch_end]) |call| if (call.phase != .done) return .{};
    return nextBatch(reply);
}

fn nextBatch(reply: *Reply) Plan {
    // T6: the reply finishes exactly when the last call is done.
    if (reply.batch_end == reply.calls.len) {
        reply.finished = true;
        return .{ .finished = true };
    }
    // T1 and T2: with `parallel` on the rest of the reply is one batch, else one call.
    const begin = reply.batch_end;
    const end: u16 = if (reply.parallel) @intCast(reply.calls.len) else begin + 1;
    reply.batch_start = begin;
    reply.batch_end = end;
    for (reply.calls[begin..end]) |*call| call.phase = if (call.gated) .permitting else .running;
    return .{ .started_begin = begin, .started_end = end };
}
