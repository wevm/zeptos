//! One command the brain's Zembed sandbox delegates to a hand: the brain's phase of the call,
//! what the cell reads, and what a restart does with the journal's records. The host reports an
//! event, `step` answers with a `Plan`, and the host carries it out. Pure: no I/O, no clock,
//! no allocation.
//!
//! Model: `specs/012-delegate/tla/Delegate.tla`. Laws: `specs/012-delegate/README.md` (G1 to G5).
//! Each rule below names its law. The journal core carries out the intent, result, and interrupted
//! records (`specs/006-journal`, J3, J4, J10), and Zembed's `fs.apply` lands the changes all or
//! none against the base (Zembed `specs/core/009-durability`, D3 and D4, at `120e9579`).
//!
//! `bindings/zig/sdk/sandbox.zig` drives the landing: a delegated answer reaches the sandbox only from a
//! saved result, so it starts the call at `saved` (`landing`), and `step` decides whether the
//! cell resolves or rejects once `fs.apply` returns. `Cell.ts` and `Cell.swift` follow the same
//! rules. The engine carries out the rest of the plans, and the delegate sim checks it against
//! the same laws.
const std = @import("std");
const assert = std.debug.assert;

pub const Phase = enum(u8) {
    /// The cell has not stopped on the call.
    idle,
    /// A pass wrote the call with its base. Its intent is not stored.
    based,
    /// The intent is stored and the call went out.
    sent,
    /// The hand's reply arrived and its result is not stored.
    ran,
    /// The result is stored and the cell has not read it.
    saved,
    /// The cell read the result: its changes landed, or they conflicted and none did.
    landed,
    /// The cell read an unknown outcome, from the interrupted record.
    unknown,
};

pub const Outcome = enum(u8) { none, ok, conflict, unknown };

/// The journal's records of the call.
pub const Stored = enum(u8) { none, intent, result, interrupted };

/// What `fs.apply` returned.
pub const Applied = enum(u8) { committed, conflict };

pub const State = struct {
    phase: Phase = .idle,
    outcome: Outcome = .none,
    stored: Stored = .none,
};

/// A restart's facts: what the restored checkpoint holds of the call. `settled` is the outcome
/// the cell read before the checkpoint, or `none` when the call was still pending in it.
pub const Restart = struct { settled: Outcome = .none };

pub const Event = union(enum) {
    /// The cell stopped on the call.
    pass,
    /// The journal acknowledged the intent.
    stored_intent,
    /// The hand's reply arrived.
    replied,
    /// The journal acknowledged the result.
    stored_result,
    /// The cell's answer reached the sandbox.
    answered,
    /// `fs.apply` returned.
    applied: Applied,
    /// The brain restarted from the journal.
    restarted: Restart,
};

pub const Plan = union(enum) {
    none,
    /// Write the call with the sandbox's files as its base.
    write_base,
    /// Send the call to the hand.
    send,
    /// Store the reply as the call's result.
    save,
    /// Answer the cell from the stored result.
    answer,
    /// Land the changes with `fs.apply(mount, changes, { base })`.
    apply,
    /// Settle the cell's call with this outcome.
    settle: Outcome,
    /// Store the interrupted record, then settle the cell's call as unknown.
    interrupt,
};

/// The state of a call whose answer reaches the sandbox: the engine sends one only from a
/// saved result (G2).
pub const landing: State = .{ .phase = .saved, .stored = .result };

pub fn step(state: *State, event: Event) Plan {
    const before = state.phase;
    defer assert(state.outcome == .none or state.phase == .landed or state.phase == .unknown);
    defer assert(@backingInt(state.stored) >= @backingInt(Stored.intent) or
        @backingInt(state.phase) <= @backingInt(Phase.based));
    switch (event) {
        .pass => {
            if (before != .idle) return .none;
            state.phase = .based;
            return .write_base;
        },
        .stored_intent => {
            // G1: the call goes out once, after its intent (J3).
            if (before != .based) return .none;
            state.phase = .sent;
            state.stored = .intent;
            return .send;
        },
        .replied => {
            // A reply that reaches a restarted brain finds no call waiting for it.
            if (before != .sent) return .none;
            state.phase = .ran;
            return .save;
        },
        .stored_result => {
            // G2: the cell reads nothing the journal lacks.
            if (before != .ran) return .none;
            state.phase = .saved;
            state.stored = .result;
            return .answer;
        },
        .answered => return if (before == .saved) .apply else .none,
        .applied => |applied| {
            if (before != .saved) return .none;
            state.phase = .landed;
            // G3: the cell reads success only when every change landed.
            state.outcome = switch (applied) {
                .committed => .ok,
                .conflict => .conflict,
            };
            return .{ .settle = state.outcome };
        },
        .restarted => |restart| return restarted(state, restart),
    }
}

/// G1, G2: a call with no intent starts again from its pass, one with an intent and no result
/// ends interrupted and never goes out again (J4, J10), and one with a result lands again
/// unless the restored checkpoint holds its landing.
fn restarted(state: *State, restart: Restart) Plan {
    assert(restart.settled != .unknown);
    switch (state.stored) {
        .none => {
            state.phase = .idle;
            state.outcome = .none;
            return .none;
        },
        .intent, .interrupted => {
            state.phase = .unknown;
            state.outcome = .unknown;
            if (state.stored == .interrupted) return .none;
            state.stored = .interrupted;
            return .interrupt;
        },
        .result => {
            if (restart.settled != .none) {
                state.phase = .landed;
                state.outcome = restart.settled;
                return .none;
            }
            state.phase = .saved;
            state.outcome = .none;
            return .answer;
        },
    }
}
