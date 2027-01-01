//! One process's side of a session's inbox as files (`host/inbox.zig`), behind the C library's `zi_step`: whether
//! it owns the session, queues a message for the owner, or serves its message itself, which message the owner
//! claims next, and when the owner may release the session. `src/core/inbox` decides, and the host carries out
//! each plan.
const std = @import("std");

const assert = std.debug.assert;

/// A message's place in the inbox, which the sender takes when it queues it.
pub const Seq = u64;

/// `limits.inbox` when the host sets none.
pub const default_limit = 64;

pub const Role = enum(u2) {
    /// The process has not tried the lease.
    idle,
    /// The process queued its message and waits for the answer.
    waiting,
    /// The process holds the lease.
    owning,
    /// The process released the lease, read its answer, or was refused.
    done,
};

/// The state of this process's own queued message, as the host reads it from the inbox.
pub const Mine = enum(u1) {
    /// No owner claimed it.
    queued,
    /// An owner claimed it and did not answer.
    claimed,
};

pub const State = struct {
    role: Role = .idle,
    /// `limits.inbox`: the most messages that wait unclaimed.
    limit: u32 = default_limit,
    /// Messages this owner claimed and has not answered.
    active: u32 = 0,
    /// This owner served its own request: the one it came with, withdrew, or read as lost.
    served: bool = false,
    /// This owner read its message as lost and must serve it again.
    lost: bool = false,
};

pub const Event = union(enum) {
    /// The host tried the session's lease. `mine` is the state of this process's message when it
    /// waits.
    lease: struct { acquired: bool, mine: Mine = .queued },
    /// The lease is held by another process, which has `unclaimed` messages waiting.
    held: struct { unclaimed: u32 },
    /// A waiting sender checks for its answer: `answered` when the owner wrote it.
    poll: struct { answered: bool },
    /// The owner that claimed a waiting sender's message stopped without an answer, and another
    /// process took the lease.
    stranded,
    /// The owner lists the unclaimed messages, in any order.
    listed: []const Seq,
    /// The owner runs its own request (`own`) or a claimed message's. `known`: the journal holds
    /// the request's id.
    handle: struct { own: bool, known: bool },
    /// The owner wrote the answer to a message it claimed.
    answered,
    /// The owner checks whether it may release: `unclaimed` messages wait.
    quiet: struct { unclaimed: u32 },
    /// The owner read that its lease ended: another process took it, or its term ran out.
    stopped,
};

pub const Plan = union(enum) {
    none,
    /// Take the role of owner and serve this process's own request.
    own,
    /// Take the role of owner, withdraw this process's unclaimed message, and serve it.
    withdraw,
    /// Take the role of owner and read this process's claimed message as lost, to serve again.
    lost,
    /// Queue this process's message and wait.
    enqueue,
    /// Refuse the message with inbox-full.
    inbox_full,
    /// Try the lease again: the owner may have stopped.
    try_lease,
    /// Read this process's claimed message as lost, and queue it again.
    again,
    /// Read the answer and end.
    done,
    /// Claim this message.
    claim: Seq,
    /// Admit the request into the journal.
    admit,
    /// Answer with the request the journal holds.
    existing,
    /// Release the lease.
    release,
    /// Stop serving and close the session. Claimed messages without an answer stay claimed, so
    /// their senders read them as lost.
    stop,
};

/// The library's form of a `State`. src/capi/inbox.c describes the fields and numbers the events and plans.
const Core = extern struct { limit: u32, active: u32, flags: u32 };

extern fn zi_step(
    core: *Core,
    event: u32,
    a: u32,
    b: u32,
    seqs: ?[*]const Seq,
    count: u32,
    claim: *Seq,
) u32;

pub fn step(state: *State, event: Event) Plan {
    const flags = @as(u32, @backingInt(state.role)) |
        @as(u32, @intFromBool(state.served)) << 2 | @as(u32, @intFromBool(state.lost)) << 3;
    var core: Core = .{ .limit = state.limit, .active = state.active, .flags = flags };
    const a: u32, const b: u32, const seqs: []const Seq = switch (event) {
        .lease => |lease| .{ @intFromBool(lease.acquired), @backingInt(lease.mine), &.{} },
        .held => |held| .{ held.unclaimed, 0, &.{} },
        .poll => |poll| .{ @intFromBool(poll.answered), 0, &.{} },
        .listed => |seqs| .{ 0, 0, seqs },
        .handle => |handle| .{ @intFromBool(handle.own), @intFromBool(handle.known), &.{} },
        .quiet => |quiet| .{ quiet.unclaimed, 0, &.{} },
        .stranded, .answered, .stopped => .{ 0, 0, &.{} },
    };
    var claim: Seq = 0;
    const kind: std.meta.Tag(Event) = event;
    const plan: std.meta.Tag(Plan) = @fromBackingInt(@intCast(zi_step(
        &core,
        @backingInt(kind),
        a,
        b,
        seqs.ptr,
        @intCast(seqs.len),
        &claim,
    )));
    assert(core.limit == state.limit);
    state.role = @fromBackingInt(@truncate(core.flags));
    state.active = core.active;
    state.served = core.flags & 4 != 0;
    state.lost = core.flags & 8 != 0;
    if (plan == .claim) assert(std.mem.findScalar(Seq, seqs, claim) != null);
    return switch (plan) {
        .claim => .{ .claim = claim },
        inline else => |tag| @unionInit(Plan, @tagName(tag), {}),
    };
}
