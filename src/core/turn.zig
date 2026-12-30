//! One request's agent loop. The engine reports an event, `step` answers with a `Plan`, and the
//! engine carries out the plan. Pure: no I/O, no clock, no allocation.
//!
//! Model: `specs/001-turn/tla/Turn.tla`. Laws: `specs/001-turn/README.md`. Each rule below names
//! its law. Retries of a failed model call belong to `core.retry`: `model_failed` here means the
//! call has given up. The loop sends, waits for every tool call, sends again, and ends on a reply
//! with no tool calls or on cancel. A reply with no tool calls first holds the turn: the host
//! answers whether it has background notices to report, and a notice sends the next call
//! instead of finishing. A turn that asks for structured output holds once a tool call reports a
//! valid output (L7), and sends one enforcement message when it would complete without one (L8).
//! A turn whose host has Stop hooks asks them before it completes (L9). A Stop hook that blocks
//! the stop sends the next call, at most `max_continues` times (L10), Claude Code 2.1.337's
//! `CLAUDE_CODE_STOP_HOOK_BLOCK_CAP` default of 8, observed in a run of the pinned binary whose
//! Stop hook always blocked: 9 Stop hook calls, 9 model calls, and the turn ended.
//! A turn may yield instead of sending a model call after its first: it stops in this process,
//! sends nothing more, and reports no end, so a restart continues it from the journal (L11).
//! A turn sends at most `max_calls` model calls, and the call past the cap fails it with reason
//! `model_calls` (L4). zeptos's own bound: Claude Code and Codex CLI set no cap by default, and
//! Claude Code's `--max-turns` is the closest option.
const std = @import("std");

pub const Phase = enum(u8) {
    queued,
    calling,
    holding,
    stopping,
    tools,
    completed,
    failed,
    cancelled,
    /// The turn stopped before a planned model call acted, and stays open for a restart (L11).
    yielded,
};

pub const FailReason = enum(u8) {
    none,
    model,
    cut_off,
    /// The turn planned a model call past `max_calls` (L4).
    model_calls,
};

pub const State = struct {
    phase: Phase = .queued,
    /// Tool calls of the last reply that have not reported.
    pending: u16 = 0,
    /// Model calls sent.
    sent: u32 = 0,
    reason: FailReason = .none,
    /// The turn asks for structured output.
    schema: bool = false,
    /// A tool call reported a valid structured output.
    output: bool = false,
    /// The turn sent its one enforcement message.
    enforced: bool = false,
    /// The host has Stop hooks, which the turn asks before it completes.
    stop: bool = false,
    /// Model calls a Stop hook sent by blocking the stop.
    continues: u8 = 0,
    /// The most calls Stop hooks may send. The lab sets the model's bound.
    max_continues: u8 = max_continues,
    /// The most model calls the turn sends, from 1: `Limits.model_calls`. The lab sets the
    /// model's bound.
    max_calls: u32 = default_calls,

    pub fn terminal(self: State) bool {
        return switch (self.phase) {
            .completed, .failed, .cancelled => true,
            .queued, .calling, .holding, .stopping, .tools, .yielded => false,
        };
    }
};

/// Claude Code's default cap on Stop hook blocks in one turn.
pub const max_continues: u8 = 8;

/// The default cap on a turn's model calls, `Limits.model_calls`.
pub const default_calls: u32 = 500;

pub const Event = union(enum) {
    /// The host starts the turn.
    start: Start,
    /// A complete reply with this many tool calls.
    reply: u16,
    /// The reply was cut off by the output limit.
    cut_off,
    /// The model call failed and recovery gave up.
    model_failed,
    /// One tool call of the last reply reported.
    tool_done,
    /// A pending tool call is a valid structured output. Reported before that call's
    /// `tool_done`.
    output,
    /// The host answered the hold. True means it queued notices for the model to read.
    held: bool,
    /// The Stop hooks answered. True means one blocked the stop, so the turn goes on.
    stopped: bool,
    cancel,
    /// The journal stopped the turn at a safe point, before the planned model call acted.
    yield,
};

pub const Start = struct {
    /// The turn asks for structured output.
    schema: bool = false,
    /// The host may have Stop hooks when the turn would complete. The engine always passes true,
    /// and answers `stopped` itself when there are none then.
    stop: bool = false,
};

pub const Plan = struct {
    /// Send the next model call.
    send: bool = false,
    /// Run the reply's tool calls.
    run_tools: u16 = 0,
    /// The reply had no tool calls. Ask the host whether it has notices before finishing.
    hold: bool = false,
    /// The turn just reached a terminal phase. Emit `run.completed` or `run.failed` once.
    finished: bool = false,
    /// The call `send` plans carries the enforcement message, which asks for the structured
    /// output.
    enforce: bool = false,
    /// The turn would complete. Ask the Stop hooks first.
    stop: bool = false,
    /// The turn yielded. Report it and stop, with no end.
    yielded: bool = false,
};

pub fn step(state: *State, event: Event) Plan {
    // L11: a yielded turn sends nothing and reports no end in this process.
    if (state.phase == .yielded) return .{};
    // L1: a terminal phase is absorbing. Late tool results are counted down and dropped.
    if (state.terminal()) {
        if (event == .tool_done and state.pending > 0) state.pending -= 1;
        return .{};
    }
    if (state.output) std.debug.assert(state.schema);
    if (state.enforced) std.debug.assert(state.schema);
    if (state.continues != 0) std.debug.assert(state.stop);
    std.debug.assert(state.continues <= state.max_continues);
    std.debug.assert(state.sent <= state.max_calls);
    switch (event) {
        .start => |start| {
            if (state.phase != .queued) return .{};
            state.schema = start.schema;
            state.stop = start.stop;
            return sendNext(state);
        },
        .reply => |calls| {
            if (state.phase != .calling) return .{};
            if (calls == 0) {
                // L6: a reply without tools holds the turn until the host answers.
                state.phase = .holding;
                return .{ .hold = true };
            }
            state.phase = .tools;
            state.pending = calls;
            return .{ .run_tools = calls };
        },
        .cut_off => {
            if (state.phase != .calling) return .{};
            return finish(state, .failed, .cut_off);
        },
        .model_failed => {
            if (state.phase != .calling) return .{};
            return finish(state, .failed, .model);
        },
        .held => |notices| {
            if (state.phase != .holding) return .{};
            // L6: only an empty answer completes the turn. A notice needs another call.
            if (notices) return sendNext(state);
            // L8: an empty answer to a turn that still lacks its structured output sends one
            // enforcement message, and the next empty answer completes it without one.
            if (state.schema and !state.output and !state.enforced) {
                state.enforced = true;
                var plan = sendNext(state);
                plan.enforce = true;
                return plan;
            }
            return complete(state);
        },
        .stopped => |blocked| {
            // L9: only the Stop hooks' answer completes a turn that has them.
            if (state.phase != .stopping) return .{};
            // L10: a blocked stop sends the next call, up to the cap. The block past the cap
            // completes the turn, as Claude Code's does.
            if (blocked and state.continues < state.max_continues) {
                state.continues += 1;
                return sendNext(state);
            }
            return finish(state, .completed, .none);
        },
        .tool_done => {
            if (state.phase != .tools or state.pending == 0) return .{};
            state.pending -= 1;
            if (state.pending != 0) return .{};
            // L7: with its structured output, the round holds instead of sending a call.
            if (state.output) {
                state.phase = .holding;
                return .{ .hold = true };
            }
            // L3: the next call goes only after the last pending tool reports.
            return sendNext(state);
        },
        .output => {
            // L7: only a pending call of a turn that asks for it reports an output.
            if (state.phase != .tools or state.pending == 0 or !state.schema) return .{};
            state.output = true;
            return .{};
        },
        .cancel => {
            // L2: cancel ends the turn; pending tool results arriving later send nothing.
            return finish(state, .cancelled, .none);
        },
        .yield => {
            // L11: only a planned model call after the turn's first yields, with nothing pending.
            if (state.phase != .calling or state.sent < 2) return .{};
            std.debug.assert(state.pending == 0);
            state.phase = .yielded;
            return .{ .yielded = true };
        },
    }
}

/// The turn would complete. L9: with Stop hooks it asks them first.
fn complete(state: *State) Plan {
    if (!state.stop) return finish(state, .completed, .none);
    state.phase = .stopping;
    return .{ .stop = true };
}

fn sendNext(state: *State) Plan {
    std.debug.assert(state.max_calls > 0);
    // L4: the call past the cap fails the turn instead of going out.
    if (state.sent >= state.max_calls) return finish(state, .failed, .model_calls);
    state.phase = .calling;
    state.sent += 1;
    return .{ .send = true };
}

fn finish(state: *State, phase: Phase, reason: FailReason) Plan {
    state.phase = phase;
    state.reason = reason;
    // A cancelled turn keeps its pending count so late results are absorbed (L1, L2).
    if (phase != .cancelled) state.pending = 0;
    return .{ .finished = true };
}

const testing = std.testing;

fn drive(state: *State, events: []const Event) Plan {
    var total: Plan = .{};
    for (events) |event| {
        const plan = step(state, event);
        total.send = total.send or plan.send;
        total.run_tools +|= plan.run_tools;
        total.hold = total.hold or plan.hold;
        total.finished = total.finished or plan.finished;
    }
    return total;
}

test "a reply without tools completes the turn after one call" {
    var state: State = .{};
    try testing.expect(step(&state, .{ .start = .{} }).send);
    _ = step(&state, .{ .reply = 0 });
    const plan = step(&state, .{ .held = false });
    try testing.expect(plan.finished);
    try testing.expectEqual(Phase.completed, state.phase);
    try testing.expectEqual(@as(u32, 1), state.sent);
}

test "a reply without tools holds and completes only on an empty hold answer" {
    var state: State = .{};
    _ = step(&state, .{ .start = .{} });
    const hold = step(&state, .{ .reply = 0 });
    try testing.expect(hold.hold);
    try testing.expect(!hold.finished and !hold.send);
    try testing.expectEqual(Phase.holding, state.phase);

    // Events other than the hold answer and cancel change nothing while holding.
    const ignored = drive(
        &state,
        &.{ .{ .start = .{} }, .{ .reply = 0 }, .cut_off, .model_failed, .tool_done },
    );
    try testing.expect(!ignored.send and !ignored.finished and !ignored.hold);
    try testing.expectEqual(Phase.holding, state.phase);

    // A notice sends the next call, and its reply holds again.
    try testing.expect(step(&state, .{ .held = true }).send);
    try testing.expectEqual(Phase.calling, state.phase);
    try testing.expectEqual(@as(u32, 2), state.sent);
    try testing.expect(step(&state, .{ .reply = 0 }).hold);

    const done = step(&state, .{ .held = false });
    try testing.expect(done.finished and !done.send);
    try testing.expectEqual(Phase.completed, state.phase);
    try testing.expectEqual(FailReason.none, state.reason);
}

test "cancel ends a hold" {
    var held: State = .{};
    _ = drive(&held, &.{ .{ .start = .{} }, .{ .reply = 0 } });
    try testing.expect(step(&held, .cancel).finished);
    try testing.expectEqual(Phase.cancelled, held.phase);
    const late = drive(&held, &.{ .{ .held = true }, .{ .held = false } });
    try testing.expect(!late.send and !late.finished);
    try testing.expectEqual(Phase.cancelled, held.phase);
}

test "the next model call waits for the last of three tool results" {
    var state: State = .{};
    _ = step(&state, .{ .start = .{} });
    try testing.expectEqual(@as(u16, 3), step(&state, .{ .reply = 3 }).run_tools);
    try testing.expect(!step(&state, .tool_done).send);
    try testing.expect(!step(&state, .tool_done).send);
    try testing.expect(step(&state, .tool_done).send);
    try testing.expectEqual(@as(u32, 2), state.sent);
}

test "cancel during tool calls sends nothing and drops late tool results" {
    var state: State = .{};
    _ = step(&state, .{ .start = .{} });
    _ = step(&state, .{ .reply = 2 });
    try testing.expect(step(&state, .cancel).finished);
    const late = drive(&state, &.{ .tool_done, .tool_done, .tool_done });
    try testing.expect(!late.send);
    try testing.expectEqual(Phase.cancelled, state.phase);
    try testing.expectEqual(@as(u16, 0), state.pending);
    try testing.expectEqual(@as(u32, 1), state.sent);
}

test "a cut-off reply and a failed call each fail the turn with their reason" {
    var a: State = .{};
    _ = drive(&a, &.{ .{ .start = .{} }, .cut_off });
    try testing.expectEqual(FailReason.cut_off, a.reason);
    var b: State = .{};
    _ = drive(&b, &.{ .{ .start = .{} }, .model_failed });
    try testing.expectEqual(FailReason.model, b.reason);
}

/// A small exhaustive domain: phases x pending 0..3 x sent 0..4, every event.
fn forEachState(comptime body: fn (State, Event) anyerror!void) !void {
    const events = [_]Event{
        .{ .start = .{} }, .{ .reply = 0 }, .{ .reply = 1 }, .{ .reply = 3 },
        .cut_off,          .model_failed,   .tool_done,      .{ .held = false },
        .{ .held = true }, .cancel,
    };
    for (std.enums.values(Phase)) |phase| {
        // A yielded turn ends this process's part of the turn, which the lab walks (L11).
        if (phase == .yielded) continue;
        for (0..4) |pending| for (0..5) |sent| {
            const state: State = .{ .phase = phase, .pending = @intCast(pending), .sent = @intCast(sent) };
            // Only states the module can reach: only the tools phase or a cancelled turn hold
            // pending tool calls.
            if (pending != 0 and phase != .tools and phase != .cancelled) continue;
            if (phase == .tools and pending == 0) continue;
            if (phase == .queued and sent != 0) continue;
            if (phase != .queued and sent == 0 and phase != .cancelled) continue;
            for (events) |event| try body(state, event);
        };
    }
}

test "every (phase, event) pair keeps terminal phases absorbing" {
    // Exhaustively tested (domain): the reachable states of forEachState, every event.
    try forEachState(struct {
        fn check(before: State, event: Event) !void {
            var state = before;
            const plan = step(&state, event);
            if (before.terminal()) {
                try testing.expectEqual(before.phase, state.phase);
                try testing.expect(!plan.send and !plan.finished and plan.run_tools == 0);
            }
            // L2, L3: a send happens only from a non-terminal state with nothing pending after.
            if (plan.send) {
                try testing.expect(!before.terminal());
                try testing.expectEqual(Phase.calling, state.phase);
                try testing.expectEqual(@as(u16, 0), state.pending);
            }
            // L6: a hold is planned exactly on entering holding, only an empty hold answer
            // completes the turn, and a notice sends the next call.
            try testing.expectEqual(
                before.phase != .holding and state.phase == .holding,
                plan.hold,
            );
            if (plan.hold) try testing.expectEqual(Phase.calling, before.phase);
            if (!before.terminal() and state.phase == .completed) {
                try testing.expectEqual(Phase.holding, before.phase);
                try testing.expect(event == .held and !event.held);
            }
            if (before.phase == .holding and event == .held and event.held) {
                try testing.expect(plan.send);
            }
            // `finished` is reported exactly on the step that enters a terminal phase.
            try testing.expectEqual(!before.terminal() and state.terminal(), plan.finished);
        }
    }.check);
}

test "every reachable state of the exhaustive walk can reach a terminal state" {
    // L5: from each state, the world's own answers (replies of 0 tools, empty hold answers,
    // every tool reporting) finish the turn within a bounded number of steps.
    try forEachState(struct {
        fn check(before: State, event: Event) !void {
            var state = before;
            _ = step(&state, event);
            var budget: u32 = 16;
            while (!state.terminal()) : (budget -= 1) {
                if (budget == 0) return error.TurnCannotFinish;
                const next: Event = switch (state.phase) {
                    .queued => .{ .start = .{} },
                    .calling => .{ .reply = 0 },
                    .holding => .{ .held = false },
                    .stopping => .{ .stopped = false },
                    .tools => .tool_done,
                    else => unreachable,
                };
                _ = step(&state, next);
            }
        }
    }.check);
}
