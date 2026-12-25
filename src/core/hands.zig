//! The brain's ledger of hand requests: what a session does with each hand operation between
//! the step that admits it and the step that commits its outcome. The host reports an event and
//! `step` answers with a `Plan`, and `act` returns the brain's next move for one call. The host
//! carries out each plan: it provisions and connects the hand, keeps the request and reply rows
//! in the ledger, writes the frames `writeRequest`, `writeAck`, and `writeResume`
//! encode, and commits the outcome. Pure: no I/O, no clock, no allocation. The caller owns the
//! call table, one slot per hand operation of the session, and a slot's request id is its index
//! plus one, so an id names one call across reconnects and brain restarts.
//!
//! Model: `specs/011-hands/tla/Hands.tla`. Laws: `specs/011-hands/README.md` (H1 to H6 and H9).
//! Each rule names its law. The `request`, `ack`, and `resume` frames are the hand protocol's
//! (`core.remote`).
//!
//! The ledger lives in the brain's memory. The session's journal is the durable record: it holds
//! the call's intent before the request goes out (J3), and a call it holds no outcome for resumes
//! interrupted (J4). The chapter's alternatives give the reason. A request id is the call's slot, not
//! a count per connection. The host attaches the hand and starts each brain with an empty ledger, so
//! the core neither provisions nor restores.
const std = @import("std");
const json = @import("json.zig");

pub const Phase = enum(u8) {
    new,
    /// The step that admits the call is durable.
    admitted,
    /// The host writes the request row.
    recording,
    /// The ledger holds the request row.
    recorded,
    /// The request or its resume went out.
    sent,
    /// The reply arrived, and the host writes its row.
    replied,
    /// The ledger holds the reply row.
    stored,
    /// The ack went out.
    acked,
    /// The outcome is unknown: the hand restarted or the deadline passed.
    unknown,
    /// The outcome is committed.
    done,
};

/// A reply: the hand ran the call, or answered `resume` with NOT_RECEIVED.
pub const Reply = enum(u8) { value, not_received };

pub const Outcome = enum(u8) { value, not_dispatched, unknown };

pub const Call = struct {
    phase: Phase = .new,
    /// The connection the request was recorded or resumed on. 0 names none.
    conn: u32 = 0,
    /// The hand runtime the request row names.
    runtime: u64 = 0,
    reply: ?Reply = null,
};

pub const State = struct {
    calls: []Call,
    /// The connection number, raised by each connect. 0 before the first.
    conn: u32 = 0,
    up: bool = false,
    /// The runtime the live hand's catalog names.
    runtime: u64 = 0,
};

pub const Event = union(enum) {
    /// The step that admits a hand operation is durable.
    admit: u32,
    /// The hand connected, and its catalog names this runtime.
    connected: u64,
    /// The connection dropped.
    dropped,
    /// The ledger holds the request row of a call.
    recorded: u32,
    /// A `reply` frame with this request id arrived.
    reply: struct { id: u64, reply: Reply },
    /// The ledger holds the reply row of a call.
    stored: u32,
    /// A sent request passed its operation deadline (NOT_ANSWERED).
    deadline: u32,
};

pub const Plan = union(enum) {
    none,
    /// Write the call's request row for this runtime.
    record: struct { call: u32, runtime: u64 },
    /// Write the call's `request` frame.
    send: u32,
    /// Write a `resume` frame naming the call.
    resume_call: u32,
    /// Write the call's reply row.
    store: struct { call: u32, reply: Reply },
    /// Write an `ack` frame naming the call.
    ack: u32,
    /// Commit the call's outcome with the step that answers it.
    commit: struct { call: u32, outcome: Outcome },
};

/// The `Err` a hand answers `resume` with for an id it never received: the call did not run.
pub const not_received = "the hand never received this operation before its connection dropped; " ++
    "it was not dispatched";

pub fn id(call: u32) u64 {
    const result = @as(u64, call) + 1;
    // Id 0 names no call, so a reply with it is dropped.
    std.debug.assert(result > 0);
    std.debug.assert(result - 1 == call);
    return result;
}

pub fn step(state: *State, event: Event) Plan {
    std.debug.assert(state.calls.len > 0);
    if (state.up) std.debug.assert(state.conn > 0);
    switch (event) {
        .admit => |x| {
            std.debug.assert(x < state.calls.len);
            const c = &state.calls[x];
            if (c.phase != .new) return .none;
            c.phase = .admitted;
            return .none;
        },
        .connected => |runtime| {
            state.up = true;
            state.conn += 1;
            state.runtime = runtime;
            std.debug.assert(state.conn > 0);
            return .none;
        },
        .dropped => {
            state.up = false;
            return .none;
        },
        .recorded => |x| {
            std.debug.assert(x < state.calls.len);
            const c = &state.calls[x];
            if (c.phase != .recording) return .none;
            c.phase = .recorded;
            return .none;
        },
        .reply => |r| {
            // H9: a reply is stored only for the call whose request id it names.
            if (r.id == 0 or r.id > state.calls.len) return .none;
            const x: u32 = @intCast(r.id - 1);
            const c = &state.calls[x];
            if (c.phase != .sent or !state.up) return .none;
            std.debug.assert(c.conn > 0);
            c.phase = .replied;
            c.reply = r.reply;
            // H5: the ack waits for the reply's row.
            return .{ .store = .{ .call = x, .reply = r.reply } };
        },
        .stored => |x| {
            std.debug.assert(x < state.calls.len);
            const c = &state.calls[x];
            if (c.phase != .replied) return .none;
            std.debug.assert(c.reply != null);
            c.phase = .stored;
            return .none;
        },
        .deadline => |x| {
            std.debug.assert(x < state.calls.len);
            const c = &state.calls[x];
            // H3: unknown only after the deadline passed.
            if (c.phase != .sent) return .none;
            c.phase = .unknown;
            return .none;
        },
    }
}

/// The brain's next move for call `x`, or none. A move with no plan, such as an unknown
/// outcome found on reconnect, changes the phase, so the host asks again until none changes.
pub fn act(state: *State, x: u32) Plan {
    std.debug.assert(x < state.calls.len);
    if (state.up) std.debug.assert(state.conn > 0);
    const c = &state.calls[x];
    switch (c.phase) {
        .admitted => {
            if (!state.up) return .none;
            c.phase = .recording;
            c.conn = state.conn;
            c.runtime = state.runtime;
            return .{ .record = .{ .call = x, .runtime = state.runtime } };
        },
        .recorded, .sent => {
            if (!state.up) return .none;
            if (c.conn == state.conn) {
                if (c.phase == .sent) return .none;
                // H4: the request goes out only after the ledger holds its row, on the connection
                // it was recorded on.
                c.phase = .sent;
                return .{ .send = x };
            }
            c.conn = state.conn;
            // H2, H3: a hand that restarted lost the request and what it kept, so the outcome
            // is unknown and the request never goes out again (HAND_RESTARTED).
            if (c.runtime != state.runtime) {
                c.phase = .unknown;
                return .none;
            }
            // H5, H6: the same runtime keeps the reply until it is acked, and answers `resume`.
            c.phase = .sent;
            return .{ .resume_call = x };
        },
        .stored => {
            if (!state.up) return .none;
            // H5: the ack goes out only after the ledger holds the reply's row.
            c.phase = .acked;
            return .{ .ack = x };
        },
        .acked, .unknown => {
            // H3: NOT_RECEIVED means the hand never ran the call.
            const outcome: Outcome = if (c.phase == .unknown) .unknown else switch (c.reply.?) {
                .value => .value,
                .not_received => .not_dispatched,
            };
            c.phase = .done;
            return .{ .commit = .{ .call = x, .outcome = outcome } };
        },
        .new, .recording, .replied, .done => return .none,
    }
}

/// The flags of a `request` frame, each written only when set, as serde skips them.
pub const Flags = struct {
    max_frame_bytes: ?u64 = null,
    compact: bool = false,
    output_prefix: bool = false,
    resumable: bool = false,
    answers: bool = false,
    asks: bool = false,
    shared_images: bool = false,
    /// The session has no past before this hand's process, so the hand knows every file that its
    /// model read. Without it a `Write` over a file the hand never read asks for a Read.
    fresh: bool = false,
};

/// Writes a `request` frame around an operation the engine encoded, as serde writes
/// a request frame: the id from `id`, the operation, then each flag that is set, in the
/// protocol's order. H1: the frame holds the id, the operation, and the flags only, never a
/// host credential.
pub fn writeRequest(
    out: *json.Out,
    request_id: u64,
    operation: []const u8,
    flags: Flags,
) json.Error!void {
    std.debug.assert(operation.len > 0);
    const before = out.len;
    try out.raw("{\"type\":\"request\",\"id\":");
    try out.int(request_id);
    try out.raw(",\"operation\":");
    try out.raw(operation);
    if (flags.max_frame_bytes) |m| {
        try out.raw(",\"max_frame_bytes\":");
        try out.int(m);
    }
    inline for (.{
        "compact",
        "output_prefix",
        "resumable",
        "answers",
        "asks",
        "shared_images",
        "fresh",
    }) |name| {
        if (@field(flags, name)) try out.raw(",\"" ++ name ++ "\":true");
    }
    try out.byte('}');
    std.debug.assert(out.len > before + operation.len);
}

/// Writes an `ack` frame for the replies to request ids `ids` (`RemoteFrame::Ack`).
pub fn writeAck(out: *json.Out, ids: []const u64) json.Error!void {
    try writeIds(out, "{\"type\":\"ack\",\"ids\":[", ids);
}

/// Writes a `resume` frame for the request ids whose outcome the brain lacks
/// (`RemoteFrame::Resume`).
pub fn writeResume(out: *json.Out, ids: []const u64) json.Error!void {
    try writeIds(out, "{\"type\":\"resume\",\"pending\":[", ids);
}

fn writeIds(out: *json.Out, head: []const u8, ids: []const u64) json.Error!void {
    std.debug.assert(head.len > 0);
    std.debug.assert(head[head.len - 1] == '[');
    try out.raw(head);
    for (ids, 0..) |x, i| {
        if (i > 0) try out.byte(',');
        try out.int(x);
    }
    try out.raw("]}");
}
