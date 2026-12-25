//! A session's prompt queue: which request runs next, which steers the running turn reads at its
//! next model call, and when a send is refused. The engine reports an event, `step` answers with
//! a `Plan`, and the engine carries out the plan. Pure: no I/O, no clock, no allocation. The
//! queue and the unread steers are fixed arrays of `max_limit` slots.
//!
//! Model: `specs/004-queue/tla/Queue.tla`. Laws: `specs/004-queue/README.md` (Q1 to Q9). Each rule
//! below names its law.
//!
//! A request is an `Id` the engine assigns and never reuses in a session. The engine keeps each
//! request's text and digest, so it decides that a sent id is known, and whether its prompt
//! conflicts, before it reports `resend`.
//!
//! Bounds and edges:
//! - The queue holds at most `limit` requests, `limits.queue`, 16 by default, and a send past it
//!   is refused with queue-full (Q7).
//! - A running turn takes at most `steer_limit` steers, `max_limit` outside the lab, read or not
//!   (Q9). A steer past that is refused with not-running and stays queued to run on its own, so
//!   a host that keeps steering cannot hold a turn open. The count also bounds the unread steers.
//! - A send with `steer` that the running turn takes needs no queue slot, so a full queue does not
//!   refuse it.
//! - `start` takes the oldest queued request only. Resuming an interrupted turn belongs to the
//!   journal core.
//! - Steering a request that was already steered returns `not_queued`, since the request has left
//!   the queue. The engine reads its own record to answer such a resend.
//! - A move puts a queued request right before another queued one, or at the back. Moving it to
//!   where it already is changes nothing, so the same move twice is one move (Q2).
const std = @import("std");

/// A request, numbered by the engine.
pub const Id = u32;

/// The largest `limits.queue`, which sizes both arrays.
pub const max_limit = 64;
/// `limits.queue` when the host sets none (`specs/004-queue/README.md`, Decisions).
pub const default_limit = 16;

comptime {
    std.debug.assert(default_limit <= max_limit);
    // The counts are u8.
    std.debug.assert(max_limit <= std.math.maxInt(u8));
}

pub const Turn = enum(u8) {
    /// No request runs.
    idle,
    /// A request runs and takes steers.
    accepting,
    /// A request runs, a hold decided how it ends, and it takes no more steers.
    closing,
};

/// The host reorders the queue.
pub const Move = struct {
    id: Id,
    /// The queued request it starts right before. Null puts it at the back.
    before: ?Id,
};

pub const Sent = struct {
    id: Id,
    /// Steer the request into the running turn instead of leaving it queued.
    steer: bool = false,
};

/// How the running turn ended.
pub const Outcome = enum(u8) { completed, failed, cancelled };

pub const Event = union(enum) {
    /// The host sent a request with an id the session does not know.
    send: Sent,
    /// The host sent an id the session knows, with the same prompt.
    resend: Sent,
    /// The host steers a queued request into the running turn.
    steer: Id,
    /// The host moves a queued request. `none` once it is in its new place.
    move: Move,
    /// The host cancels a request. Only a queued one ends here. The engine cancels a running turn
    /// and reports its `end`.
    cancel: Id,
    /// The engine can start a turn, as `TurnInbox::drive` does after each send and each end.
    start,
    /// The running turn sends its next model call after a reply with tool calls.
    next_call,
    /// The running turn replied without tool calls and holds.
    hold,
    /// The running turn ended.
    end: Outcome,
};

pub const Plan = union(enum) {
    /// Nothing to do. For a send, the request is queued.
    none,
    /// Start this request's turn and send its first model call.
    start: Id,
    /// Write these steered prompts, in this order, into the next model call. The slice points into
    /// the state and holds until the next step.
    read: []const Id,
    /// No steer is pending at the hold. End the turn as completed.
    complete,
    /// The request left the queue into the running turn. It ends `cancelled` with `steered`.
    steered,
    /// The queued request ends `cancelled` without running.
    dequeued,
    /// Refused: the queue already holds its limit.
    queue_full,
    /// The request is not queued.
    not_queued,
    /// No running turn takes steers, or it took `steer_limit` (Q9). The request stays queued.
    not_running,
};

pub const State = struct {
    /// `limits.queue`, from 1 to `max_limit`.
    limit: u8 = default_limit,
    /// The most steers a turn takes, from 1 to `max_limit` (Q9). The lab sets the model's
    /// `MaxSteers`.
    steer_limit: u8 = max_limit,
    /// The steers the running turn took, read or not.
    taken: u8 = 0,
    turn: Turn = .idle,
    /// The number of queued requests, at the front of `queue`.
    queued: u8 = 0,
    /// The number of steers the running turn accepted and has not read, at the front of `steers`.
    pending: u8 = 0,
    /// The running request. Meaningless while `turn` is idle.
    running: Id = 0,
    /// The queued requests, oldest first.
    queue: [max_limit]Id = @splat(0),
    steers: [max_limit]Id = @splat(0),

    comptime {
        // One per session.
        std.debug.assert(@sizeOf(State) == 524);
    }
};

pub fn step(state: *State, event: Event) Plan {
    std.debug.assert(state.limit >= 1);
    std.debug.assert(state.limit <= max_limit);
    std.debug.assert(state.queued <= state.limit);
    std.debug.assert(state.steer_limit >= 1);
    std.debug.assert(state.steer_limit <= max_limit);
    std.debug.assert(state.pending <= state.taken);
    std.debug.assert(state.taken <= state.steer_limit);
    switch (event) {
        .send => |sent| {
            std.debug.assert(indexOf(state.queue[0..state.queued], sent.id) == null);
            if (state.turn != .idle) std.debug.assert(sent.id != state.running);
            // A send with `steer` that the running turn takes goes straight into it and needs no
            // queue slot. Otherwise it queues to run on its own.
            if (sent.steer and takes(state)) {
                take(state, sent.id);
                return .steered;
            }
            // Q7: a full queue refuses a new request and changes nothing.
            if (state.queued >= state.limit) return .queue_full;
            // Q2: a new request joins the back, since pending requests start in the order
            // they were sent.
            state.queue[state.queued] = sent.id;
            state.queued += 1;
            return .none;
        },
        .resend => |sent| {
            // Q3: a known id returns its request and writes nothing.
            // With `steer`, it is steered as a new one is.
            if (!sent.steer or indexOf(state.queue[0..state.queued], sent.id) == null) return .none;
            const plan = steer(state, sent.id);
            return if (plan == .steered) .steered else .none;
        },
        .steer => |id| return steer(state, id),
        .move => |m| {
            const queued = state.queue[0..state.queued];
            const at = indexOf(queued, m.id) orelse return .not_queued;
            if (m.before) |b| if (indexOf(queued, b) == null) return .not_queued;
            // Q2: the queue is the host's order, which a move changes. The request takes its new
            // place and the others keep their order around it.
            dequeue(state, at);
            const to = if (m.before) |b|
                if (b == m.id) at else indexOf(state.queue[0..state.queued], b).?
            else
                state.queued;
            const rest = state.queue[to..state.queued];
            @memmove(state.queue[to + 1 ..][0..rest.len], rest);
            state.queue[to] = m.id;
            state.queued += 1;
            return .none;
        },
        .cancel => |id| {
            // Q6: a queued request ends cancelled without running.
            const at = indexOf(state.queue[0..state.queued], id) orelse return .not_queued;
            dequeue(state, at);
            return .dequeued;
        },
        .start => {
            // Q1: one turn runs at a time.
            if (state.turn != .idle) return .none;
            if (state.queued == 0) return .none;
            // Q2: the oldest pending request.
            const id = state.queue[0];
            dequeue(state, 0);
            state.running = id;
            state.turn = .accepting;
            // Q9: each turn takes its own `steer_limit` steers.
            state.taken = 0;
            std.debug.assert(state.pending == 0);
            return .{ .start = id };
        },
        .next_call => {
            // Q4: every pending steer, in order, goes into the next call once.
            if (state.turn != .accepting) return .none;
            return read(state);
        },
        .hold => {
            if (state.turn != .accepting) return .none;
            // Q5: the turn looks at its steers and closes acceptance in one step, so a steer lands
            // before and is read, or after and stays queued.
            if (state.pending == 0) {
                state.turn = .closing;
                return .complete;
            }
            return read(state);
        },
        .end => |outcome| {
            if (state.turn == .idle) return .none;
            // Q5: only a hold completes a turn, and it found no steer pending.
            if (outcome == .completed) std.debug.assert(state.pending == 0);
            // Q5, Q8: unread steers end with their turn, and the turn slot is released, so
            // `start` takes the next request.
            state.pending = 0;
            state.taken = 0;
            state.turn = .idle;
            return .none;
        },
    }
}

/// Moves a queued request into the running turn's unread steers.
fn steer(state: *State, id: Id) Plan {
    const at = indexOf(state.queue[0..state.queued], id) orelse return .not_queued;
    // A turn that no longer takes steers, or took `steer_limit` (Q9), refuses.
    if (!takes(state)) return .not_running;
    // Q4: the request leaves the queue as its prompt joins the turn.
    dequeue(state, at);
    take(state, id);
    return .steered;
}

/// Whether the running turn takes another steer. Q9: at most `steer_limit` per turn, which also
/// bounds `steers`, since the unread ones are among those taken.
fn takes(state: *const State) bool {
    return state.turn == .accepting and state.taken < state.steer_limit;
}

/// Adds `id` to the running turn's unread steers.
fn take(state: *State, id: Id) void {
    std.debug.assert(takes(state));
    std.debug.assert(state.pending <= state.taken);
    state.steers[state.pending] = id;
    state.pending += 1;
    state.taken += 1;
}

fn read(state: *State) Plan {
    if (state.pending == 0) return .none;
    const n = state.pending;
    state.pending = 0;
    return .{ .read = state.steers[0..n] };
}

fn dequeue(state: *State, at: u32) void {
    std.debug.assert(at < state.queued);
    const rest = state.queue[at + 1 .. state.queued];
    @memmove(state.queue[at..][0..rest.len], rest);
    state.queued -= 1;
}

fn indexOf(ids: []const Id, id: Id) ?u32 {
    // The queue holds at most `max_limit` ids, so an index fits.
    std.debug.assert(ids.len <= max_limit);
    const at: u32 = @intCast(std.mem.indexOfScalar(Id, ids, id) orelse return null);
    std.debug.assert(ids[at] == id);
    return at;
}

test "a move puts a queued request before another or at the back" {
    var state: State = .{};
    for ([_]Id{ 1, 2, 3, 4 }) |id| try std.testing.expectEqual(Plan.none, step(&state, .{ .send = .{ .id = id } }));
    try std.testing.expectEqual(Plan.none, step(&state, .{ .move = .{ .id = 3, .before = 2 } }));
    try std.testing.expectEqualSlices(Id, &.{ 1, 3, 2, 4 }, state.queue[0..state.queued]);
    // The same move again changes nothing, as does a move before itself.
    try std.testing.expectEqual(Plan.none, step(&state, .{ .move = .{ .id = 3, .before = 2 } }));
    try std.testing.expectEqual(Plan.none, step(&state, .{ .move = .{ .id = 3, .before = 3 } }));
    try std.testing.expectEqualSlices(Id, &.{ 1, 3, 2, 4 }, state.queue[0..state.queued]);
    try std.testing.expectEqual(Plan.none, step(&state, .{ .move = .{ .id = 1, .before = 4 } }));
    try std.testing.expectEqualSlices(Id, &.{ 3, 2, 1, 4 }, state.queue[0..state.queued]);
    try std.testing.expectEqual(Plan.none, step(&state, .{ .move = .{ .id = 3, .before = null } }));
    try std.testing.expectEqualSlices(Id, &.{ 2, 1, 4, 3 }, state.queue[0..state.queued]);
    // Q2: the moved order is the order requests start in.
    try std.testing.expectEqual(Plan{ .start = 2 }, step(&state, .start));
    // Either id must be queued, and a refusal changes nothing.
    try std.testing.expectEqual(Plan.not_queued, step(&state, .{ .move = .{ .id = 2, .before = 1 } }));
    try std.testing.expectEqual(Plan.not_queued, step(&state, .{ .move = .{ .id = 1, .before = 2 } }));
    try std.testing.expectEqual(Plan.not_queued, step(&state, .{ .move = .{ .id = 9, .before = null } }));
    try std.testing.expectEqualSlices(Id, &.{ 1, 4, 3 }, state.queue[0..state.queued]);
}
