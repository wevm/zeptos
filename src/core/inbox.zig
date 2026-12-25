//! One process's side of a session's inbox: whether it owns the session, queues a message for
//! the owner, or serves its message itself, which message the owner claims next, and when the
//! owner may release the session. The host reports an event, `step` answers with a `Plan`, and
//! the host carries out the plan: it takes and frees the lease, lists, claims, withdraws, and
//! answers messages, and turns each message into an engine command. Pure: no I/O, no clock, no
//! allocation.
//!
//! Model: `specs/008-inbox/tla/Inbox.tla`. Laws: `specs/008-inbox/README.md` (X1 to X7). Each rule
//! below names its law. The owner claims in `seq` order and stops only when quiet, answers each
//! message once, and a sender waits for the answer, withdraws a message still unclaimed when the
//! lease frees, and reads a claimed one without an answer as lost, also when another owner took the
//! lease first.
//!
//! Decisions:
//! - A sender tries the lease before it queues, and with the lease serves its request itself, so
//!   a session needs no running owner (`specs/008-inbox/README.md`, Decisions).
//! - At most `limit` messages wait unclaimed, and a send past it is refused with inbox-full (X7).
//! - A message the owner handles names a request the journal may already hold, after a loss and
//!   a resend. The owner answers with that request instead of admitting it again (X6), as the
//!   engine answers a known request id (`specs/004-queue` Q3).
const std = @import("std");

/// A message's place in the inbox, which the sender takes when it queues it.
pub const Seq = u64;

/// `limits.inbox` when the host sets none (`specs/008-inbox/README.md`, Decisions).
pub const default_limit = 64;

pub const Role = enum(u8) {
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
pub const Mine = enum(u8) {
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

pub fn step(state: *State, event: Event) Plan {
    assertValid(state);
    defer assertValid(state);
    switch (event) {
        .lease => |lease| {
            if (state.role != .idle and state.role != .waiting) return .none;
            // X1: only a process that holds the lease owns the session.
            if (!lease.acquired) return .none;
            const was = state.role;
            state.* = .{ .role = .owning, .limit = state.limit };
            if (was == .idle) return .own;
            // X2: a claimed message belongs to the owner that claimed it, so the sender never
            // takes it back. Without an answer that owner stopped, and the message is lost (X5).
            if (lease.mine == .claimed) {
                state.lost = true;
                return .lost;
            }
            return .withdraw;
        },
        .held => |held| {
            if (state.role != .idle) return .none;
            // X7: at most `limit` messages wait unclaimed.
            if (held.unclaimed >= state.limit) {
                state.role = .done;
                return .inbox_full;
            }
            state.role = .waiting;
            return .enqueue;
        },
        .poll => |poll| {
            if (state.role != .waiting) return .none;
            if (poll.answered) {
                state.role = .done;
                return .done;
            }
            // X5: a waiting sender keeps trying the lease, so a stopped owner cannot strand it.
            return .try_lease;
        },
        .stranded => {
            if (state.role != .waiting) return .none;
            // X5: the claimer can answer no more, and the new owner may hold the lease for as long
            // as it runs, so the sender waits for neither.
            state.role = .idle;
            return .again;
        },
        .listed => |seqs| {
            if (state.role != .owning or seqs.len == 0) return .none;
            // X3: the oldest message first, whatever order the host listed them in.
            var oldest = seqs[0];
            for (seqs[1..]) |s| oldest = @min(oldest, s);
            std.debug.assert(std.mem.indexOfScalar(Seq, seqs, oldest) != null);
            state.active += 1;
            std.debug.assert(state.active > 0);
            return .{ .claim = oldest };
        },
        .handle => |handle| {
            if (state.role != .owning) return .none;
            if (handle.own) {
                if (state.served and !state.lost) return .none;
                state.served = true;
                state.lost = false;
            } else if (state.active == 0) return .none;
            // X6: a request the journal holds is answered, never admitted again.
            return if (handle.known) .existing else .admit;
        },
        .answered => {
            if (state.role != .owning or state.active == 0) return .none;
            state.active -= 1;
            return .none;
        },
        .quiet => |quiet| {
            if (state.role != .owning) return .none;
            // X4: release only once the own request is served, every claimed message is
            // answered, and none waits unclaimed.
            if (!state.served or state.lost or state.active != 0 or quiet.unclaimed != 0)
                return .none;
            state.role = .done;
            return .release;
        },
        .stopped => {
            if (state.role != .owning) return .none;
            // X1: an owner whose lease ended acts on nothing more, since another process may
            // own the session now.
            state.role = .done;
            return .stop;
        },
    }
}

/// The invariants of `State` between steps: a sender has no claimed messages and no lost
/// request, since only an owner claims, and an owner that stopped keeps its claims (X5). Only an
/// owner or a process that ended has served its own request.
fn assertValid(state: *const State) void {
    const sender = state.role == .idle or state.role == .waiting;
    if (sender) std.debug.assert(state.active == 0);
    if (sender) std.debug.assert(!state.lost);
    if (state.served) std.debug.assert(state.role != .idle);
    if (state.served) std.debug.assert(state.role != .waiting);
}
