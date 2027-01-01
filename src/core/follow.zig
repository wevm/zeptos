//! One device's side of a session that several devices share through a remote store: which
//! pending input it sends next, when an input is sent again, when it leaves the pending list,
//! which log rows join the device's own copy, and when the device asks the server to start the
//! fallback brain. The host reports an event, `step` answers with a `Plan`, and the host carries
//! out the plan. Pure: no I/O, no clock, no allocation.
//!
//! Model: `specs/009-follow/tla/Follow.tla`. Laws: `specs/009-follow/README.md` (F1 to F9). Each
//! rule below names its law. The lease, the claims, and the answers are `bindings/zig/core/inbox.zig`'s.
//!
//! The host keeps two scopes in the device's store: the pending list, which it writes before it
//! shows an input and rewrites when one leaves, and the copy of the session's log. After a
//! restart it sends `restore` for each stored input, oldest first, `copied` with the copy's
//! length, and `shown` for each input the copy names.
//!
//! Decisions:
//! - One input is on its way at a time (F3). The next leaves once the holder answered the one
//!   before it, which it does when the journal holds the request, not when its turn ends.
//! - An input leaves the list only with both the holder's answer and a row in the copy. The
//!   engine publishes `input.accepted` before the journal record lands, so a row alone may
//!   name a request that a crash loses (F5), and an answer alone would hide the input until the
//!   row arrives (F4).
//! - After a restart the device sends an input again even when its message still waits. The
//!   journal answers the second one with the request it holds (`specs/008-inbox` X6).
const std = @import("std");

const assert = std.debug.assert;

/// The device's number for an input, which grows with each one.
pub const Id = u64;
/// A message's place in the inbox.
pub const Seq = u64;

/// The most inputs a device keeps pending, as many as an inbox holds unclaimed (F8).
pub const max_pending = 64;

const Entry = struct {
    id: Id,
    /// No attempt of any process of the device to send or admit the input can have worked.
    fresh: bool = true,
    /// This device, as the brain, is admitting the input into the journal.
    admitting: bool = false,
    /// This process appended a message that it has not read back.
    sending: bool = false,
    /// The message that carries it, or null when none is on its way.
    sent: ?Seq = null,
    /// The holder answered, so the journal holds it.
    admitted: bool = false,
    /// The device's copy of the log names it.
    shown: bool = false,
};

pub const State = struct {
    /// The most inputs that wait, at most `max_pending`.
    limit: u32 = max_pending,
    /// This device holds the session's lease, so it is the brain.
    holding: bool = false,
    /// The rows the device's copy holds.
    copied: u32 = 0,
    count: u32 = 0,
    entries: [max_pending]Entry = undefined,

    pub fn pending(state: *const State) []const Entry {
        return state.entries[0..state.count];
    }
};

/// How a message stands, as the device reads it from the inbox.
pub const Status = enum(u8) {
    /// No holder claimed it.
    queued,
    /// A holder claimed it and has not answered.
    claimed,
    /// The journal holds the request, admitted by this message or an earlier one.
    admitted,
    /// The holder refused the request, such as `queue-full`.
    refused,
};

pub const Event = union(enum) {
    /// The user sent an input.
    submit: Id,
    /// An input the device's store holds from before a restart.
    restore: struct { id: Id, fresh: bool },
    /// Whether this device holds the session's lease.
    lease: struct { holding: bool },
    /// The device looks for its next action, once it read the inbox to its end.
    next: struct {
        /// The messages that wait in an inbox that holds `limit` of them.
        unclaimed: u32,
        limit: u32,
        /// Some process holds the lease.
        live: bool,
        /// The last holder stopped without a release, so it may have left a turn open.
        cut: bool,
        /// The copy holds every row of the log.
        current: bool,
    },
    /// The device read a message with input `id` in the inbox at `seq`.
    sent: struct { id: Id, seq: Seq },
    /// This device, as the brain, admitted its own input `id` into the journal.
    direct: Id,
    /// The server refused the append of input `id`'s message for good, or this device, as the
    /// brain, refused to admit the input.
    denied: Id,
    /// The user takes input `id` back.
    withdraw: Id,
    /// How message `seq` stands. `ended`: the term of the holder that claimed it ended.
    message: struct { seq: Seq, status: Status, ended: bool },
    /// The device's copy names input `id`.
    shown: Id,
    /// The device's store no longer holds input `id` in the pending list, after a `drop`.
    dropped: Id,
    /// The device read `count` rows of the log from position `from`.
    rows: struct { from: u32, count: u32 },
    /// The device's copy holds `length` rows.
    copied: u32,
};

pub const Plan = union(enum) {
    none,
    /// Store the input in the pending list, then show it.
    keep: Id,
    /// Refuse the input with `pending-full`.
    pending_full,
    /// Append the input to the inbox.
    send: Id,
    /// Admit the input into the journal without the inbox.
    admit: Id,
    /// Ask the server to start the fallback brain.
    wake,
    /// Take the input out of the pending list, then report `dropped`: the copy shows it.
    drop: Id,
    /// Take the input out of the pending list and report its refusal.
    refuse: Id,
    /// Append the rows after the first `skip` to the copy.
    copy: struct { skip: u32 },
    /// Read the log again from this position.
    read: u32,
};

pub fn step(state: *State, event: Event) Plan {
    assertValid(state);
    defer assertValid(state);
    switch (event) {
        .submit => |id| {
            // F8: at most `limit` inputs wait.
            if (state.count >= state.limit) return .pending_full;
            push(state, id);
            return .{ .keep = id };
        },
        .restore => |input| {
            if (state.count >= max_pending) return .pending_full;
            push(state, input.id);
            state.entries[state.count - 1].fresh = input.fresh;
            return .none;
        },
        .lease => |lease| {
            if (state.holding and !lease.holding) for (state.entries[0..state.count]) |*entry| {
                // F7: the brain stopped, so its append to the journal may have landed.
                if (entry.admitting) entry.fresh = false;
                entry.admitting = false;
            };
            state.holding = lease.holding;
            return .none;
        },
        .next => |now| return next(state, now),
        .sent => |sent| {
            const i = find(state, sent.id) orelse return .none;
            const entry = &state.entries[i];
            // F7, F3: a message that an earlier process of this device sent says nothing. The
            // input may have run since that message was refused, or wait behind an older one.
            if (!entry.sending) return .none;
            entry.sending = false;
            entry.fresh = false;
            entry.sent = sent.seq;
            return .none;
        },
        .direct => |id| {
            const i = find(state, id) orelse return .none;
            state.entries[i].admitted = true;
            state.entries[i].admitting = false;
            state.entries[i].fresh = false;
            return settle(state, i);
        },
        .denied => |id| {
            const i = find(state, id) orelse return .none;
            // F7: an input that was sent before may be in the journal already.
            if (!state.entries[i].fresh) return .none;
            assert(state.entries[i].sent == null);
            return .{ .refuse = remove(state, i) };
        },
        .withdraw => |id| {
            const i = find(state, id) orelse return .none;
            const entry = state.entries[i];
            // F7: an attempt without an answer may still run the input.
            if (!entry.fresh or entry.sending or entry.admitting) return .none;
            assert(entry.sent == null);
            return .{ .refuse = remove(state, i) };
        },
        .message => |message| return heard(state, message),
        .shown => |id| {
            const i = find(state, id) orelse return .none;
            state.entries[i].shown = true;
            return settle(state, i);
        },
        .dropped => |id| {
            const i = find(state, id) orelse return .none;
            const entry = state.entries[i];
            if (entry.admitted and entry.shown) _ = remove(state, i);
            return .none;
        },
        .rows => |rows| {
            // F6: the copy grows only by the row that follows its last one.
            if (rows.from > state.copied) return .{ .read = state.copied };
            const skip = state.copied - rows.from;
            return if (skip < rows.count) .{ .copy = .{ .skip = skip } } else .none;
        },
        .copied => |length| {
            // F6: another process of this device may have copied more rows, never fewer.
            state.copied = @max(state.copied, length);
            return .none;
        },
    }
}

/// What the device does now, with the inbox read to its end.
fn next(state: *State, now: @FieldType(Event, "next")) Plan {
    const at = oldest(state);
    if (at) |i| if (state.entries[i].sent == null) {
        const id = state.entries[i].id;
        // F7: an append before this step had no answer, so it may still land, also once this
        // device became the brain.
        if (state.entries[i].sending) state.entries[i].fresh = false;
        if (state.holding) {
            state.entries[i].admitting = true;
            return .{ .admit = id };
        }
        if (now.unclaimed < now.limit) {
            state.entries[i].sending = true;
            return .{ .send = id };
        }
    };
    if (state.holding or now.live) return .none;
    // F9: a holder releases only once every turn ended, so one that stopped without a
    // release may have left a turn that no device's input waits for.
    if (now.cut) return .wake;
    // F1: with no holder nothing moves a waiting message or a full inbox, and no new row
    // wakes the server.
    return if (at != null and now.current) .wake else .none;
}

/// What a message's state means for the input it carries.
fn heard(state: *State, message: @FieldType(Event, "message")) Plan {
    // F7: only the latest message of an input speaks for it. An older one may be refused
    // while the latest runs.
    const i: u32 = for (state.pending(), 0..) |entry, i| {
        if (entry.sent == message.seq and !entry.admitted) break @intCast(i);
    } else return .none;
    switch (message.status) {
        .queued => return .none,
        // F1: a holder that stopped never answers, so the input is sent again.
        .claimed => {
            if (message.ended) state.entries[i].sent = null;
            return .none;
        },
        .admitted => {
            state.entries[i].admitted = true;
            return settle(state, i);
        },
        .refused => return .{ .refuse = remove(state, i) },
    }
}

/// F3: the oldest input that the journal is not known to hold, the only one that may leave.
fn oldest(state: *const State) ?u32 {
    for (state.pending(), 0..) |entry, i| if (!entry.admitted) return @intCast(i);
    return null;
}

/// F4, F5: an input leaves the list once the journal holds it and the copy shows it. It counts
/// toward `limit` until the store dropped it, so the stored list stays bounded too (F8).
fn settle(state: *const State, i: u32) Plan {
    assert(i < state.count);
    const entry = state.entries[i];
    if (!entry.admitted or !entry.shown) return .none;
    return .{ .drop = entry.id };
}

fn push(state: *State, id: Id) void {
    assert(state.count < max_pending);
    if (state.count > 0) assert(state.entries[state.count - 1].id < id);
    state.entries[state.count] = .{ .id = id };
    state.count += 1;
}

fn remove(state: *State, i: u32) Id {
    assert(i < state.count);
    const id = state.entries[i].id;
    std.mem.copyForwards(
        Entry,
        state.entries[i .. state.count - 1],
        state.entries[i + 1 .. state.count],
    );
    state.count -= 1;
    return id;
}

fn find(state: *const State, id: Id) ?u32 {
    for (state.pending(), 0..) |entry, i| if (entry.id == id) return @intCast(i);
    return null;
}

/// The invariants of `State` between steps: inputs stay in the order they were sent, and at most
/// one unanswered input is on its way (F3).
fn assertValid(state: *const State) void {
    assert(state.limit <= max_pending);
    assert(state.count <= max_pending);
    var on_way: u32 = 0;
    for (state.pending(), 0..) |entry, i| {
        if (i > 0) assert(state.entries[i - 1].id < entry.id);
        if (entry.sending) assert(entry.sent == null);
        if (entry.admitting) assert(state.holding);
        if (entry.sent != null) assert(!entry.fresh);
        on_way += @intFromBool(entry.sent != null and !entry.admitted);
    }
    assert(on_way <= 1);
}
