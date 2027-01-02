//! A session's journal: the record a turn appends next, when a step may act, and what a restart
//! does with the records the store holds. The engine reports an event, `step` answers with a
//! `Plan`, and the engine carries out the plan: it appends records through the host, which
//! acknowledges them in order. After a crash `fold` reads the stored records into the state the
//! turn continues from. Pure: no I/O, no clock, no allocation. The state counts records, borrows
//! the stored log, and keeps one slot per step of the open batch in a buffer the engine sizes by
//! the most calls one batch holds, so its size does not grow with the turn.
//!
//! Model: `specs/006-journal/tla/Journal.tla`. Laws: `specs/006-journal/README.md` (J1 to J16).
//! Each rule below names its law.
//!
//! A turn is the steps it begins in order, numbered from 0: model calls and tool calls. Steps run
//! in batches: the tool calls of one batch of `core.tools`, or a step alone, as every model call
//! is. A batch's steps begin in call order and act together, each with its own phase, and the
//! step after a batch begins only when every step of the batch has its outcome. Every step
//! stores an intent before it acts, whatever its effect class, so any tool call a crash cut off,
//! external or safe, reads interrupted, each call of a batch with its own record. A step acts
//! once its own intent and every record made before it are stored, so the calls of a batch need
//! not wait for each other. Every step makes a result after it acts, in any order within its
//! batch, and the result needs no wait of its own: it is stored before anything that acts later.
//! The turn ends with one finished record. The engine hashes each step's input into a `Digest`
//! and keeps each record's payload, the reply or the tool result, beside the record.
//!
//! A Code Mode cell's nested calls are journaled too, each in a nest slot of its own: an intent
//! before the call acts and a result after, as a tool step has. A nested call belongs to no batch.
//! It names the step that started its cell, and may begin while later steps run, since a yielded
//! cell runs on. A cell never runs again after a crash, so `fold` collects every nested call a
//! crash cut off, and the restart appends its interrupted record before any step begins (J10).
//!
//! Design choices:
//! - A safe tool, effect class `idempotent` or `none`, stores an intent like an external one, as
//!   jxom decided.
//! - Steps are numbered in the order the turn begins them, and `begin` reads the stored log from
//!   a cursor.
//! - A record names its place in its batch, and a step stored in another batch refuses the turn,
//!   as changed input does, so a resume must batch calls as the run before it did.
//! - Input is compared by the engine's digest. What the model step's digest covers is the
//!   engine's choice.
//! - A tool step a crash cut off always ends interrupted.
//! - `fold` refuses a log the core could not have written. It checks the rules that apply to one
//!   turn: records follow in order and nothing follows the finished record. Within a batch,
//!   records of its steps may interleave, and across batches they may not.
const std = @import("std");

/// The engine's hash of a step's input: the request of a model call, the call of a tool.
pub const Digest = u64;

pub const Kind = enum(u8) {
    /// A model call.
    model,
    /// A tool call with effect class `external`.
    external,
    /// A tool call with effect class `idempotent` or `none`. The journal records it as it does an
    /// external call, so a crash that cuts it off reads interrupted.
    safe,
    /// A compaction's summary call (`compaction.zig`), which the journal treats as a model call.
    /// Its result commits the compaction.
    compact,
    /// A Code Mode cell's nested call. Its record's `step` is the step that started the cell, its
    /// `input` is the call's ordinal among the turn's nested calls, and its `offset` is 0.
    nested,

    /// A model call, the summary included: a crash never interrupts it, and one with no stored
    /// reply is sent again.
    pub fn call(kind: Kind) bool {
        return kind == .model or kind == .compact;
    }
};

pub const Type = enum(u8) {
    /// The step is about to act.
    intent,
    /// The step's outcome: the reply or the tool result.
    result,
    /// The outcome of a tool call a crash cut off. Its result is unknown.
    interrupted,
    /// The turn ended. Its `kind` and `input` are unused, and its `offset` is 0.
    finished = 3,
    /// The host cancelled the turn: no step acts after it, and a restart ends the turn
    /// cancelled (J12). Its `step` is the step the turn would begin next, its `kind` is unused, and
    /// its `offset` is 0. The engine keeps in `input` whether the next prompt names the cancel, and
    /// this core does not read it. The value 4 is the engine's record of a request that
    /// ended without a turn, which never reaches this core.
    cancelling = 5,
};

/// The type byte of a record that names a request which waits or ended without a turn. Its
/// payload is the request's id and text, then its files when it has some, and its kind byte is 0
/// when the request was steered, 1 when dequeued, 2 when it waits, and 3 when it failed before its
/// turn stored a record, which adds the reason after the files. A later record of the same id
/// supersedes it. No turn holds one, so `fold` never reads it.
pub const request_record: u8 = 4;

/// One journal record of a turn. The engine stores the payload of a `result` with it.
pub const Record = struct {
    input: Digest,
    step: u32,
    type: Type,
    kind: Kind,
    /// How many steps of the step's batch come before it, 0 for the batch's first step. A batch
    /// is the steps that act together: a maximal run of tool calls that may share one, or a step
    /// alone, as every model call is. `fold` reads the batches of a stored log from it.
    offset: u16,

    comptime {
        std.debug.assert(@sizeOf(Record) == 16);
    }
};

pub const Phase = enum(u8) {
    running,
    finished,
    refused,
    /// The turn stopped at a safe point (J11) and stays open: a restart continues it.
    yielded,
};

pub const Stage = enum(u8) {
    /// The turn begins steps, or finishes once every step has its outcome.
    steps,
    /// The finished record waits to be stored.
    close,
};

/// A begun step's phase.
pub const StepPhase = enum(u8) {
    /// It acts once its own intent and every record made before it are stored.
    wait,
    /// A `run` plan let it act, and its `result` is due.
    act,
    /// Its outcome is made: its result, its interrupted record, or a replayed one.
    done,
};

/// A nested call that began, or a free nest slot when its phase is `done`.
pub const Nest = struct {
    /// The call's ordinal among the turn's nested calls, its record's `input`.
    ordinal: u64 = 0,
    /// The step that started the call's cell.
    step: u32 = 0,
    /// The call acts once this many records of the turn are stored.
    barrier: u32 = 0,
    phase: StepPhase = .done,
};

/// A begun step of the open batch.
pub const Slot = struct {
    input: Digest = 0,
    /// The step acts once this many records of the turn are stored.
    barrier: u32 = 0,
    kind: Kind = .model,
    phase: StepPhase = .done,
};

pub const Begin = struct {
    kind: Kind,
    input: Digest,
    /// The step shares the open batch, as the call after it in the same batch of `core.tools`.
    /// Otherwise it starts a batch.
    joins: bool = false,
};

pub const Event = union(enum) {
    /// The turn begins its next step, number `state.step`.
    begin: Begin,
    /// The step acted after a `run` plan: the reply arrived or the tool returned.
    result: u32,
    /// The turn has no step left.
    finish,
    /// The run failed before it began every step its log holds, as on a stored result past a limit
    /// the host lowered. Those steps begin without acting, so each gets its outcome and the
    /// finished record follows all of them (J7).
    skip,
    /// The host acknowledged the oldest record not yet stored.
    stored,
    /// The engine carried the plan of `stored`, and asks for the next step or nested call that
    /// acknowledgement lets act. A model call sent again after a restart waits for no intent of
    /// its own, so it and a thawed cell's nested call can wait for the same record (J10).
    pump,
    /// The engine reported the turn's end after an `end` plan.
    ended,
    /// A cell started by step `step` makes a nested call, in free nest slot `slot`.
    nest: struct { slot: u16, step: u32 },
    /// The nested call in slot `slot` acted after a `run_nested` plan: the tool returned.
    nest_result: u16,
    /// The nested call in slot `slot` stopped before its result, as when its cell or the turn
    /// ended. Its outcome is unknown.
    nest_cancel: u16,
    /// A restart writes the next interrupted record of a nested call a crash cut off.
    recover,
    /// The host cancelled the turn. The cancelling record goes out at once, ahead of the
    /// outcomes the turn's end gives the steps that act (J12).
    cancel,
    /// The host asks the turn to stop before model call `step` acts, which a `run` plan just let
    /// act. `quiet` says nothing outside this core is open: no Code Mode cell lives, and the
    /// engine holds no unread steer, notice, or unacknowledged record of a request.
    yield: Yield,
};

pub const Yield = struct { step: u32, quiet: bool };

/// A stored outcome and its index in the stored log, where the engine keeps its payload.
pub const Replay = struct { record: Record, at: u32 };

pub const Plan = union(enum) {
    /// Wait for the next acknowledgement.
    none,
    /// Append this record. After an intent the step waits for a `run` plan, after a result the
    /// turn may begin its next step, and after the finished record it waits for `end`.
    append: Record,
    /// Step `run` may act: its own intent and every record before it are stored. Send the model
    /// call or run the tool, then report `result`.
    run: u32,
    /// The step's stored outcome, a result or an interrupted record. The step is done without
    /// acting.
    replay: Replay,
    /// Append this interrupted record and give the tool call the interrupted outcome without
    /// running it.
    interrupted: Record,
    /// The step's records were made for other input or another batch. The turn fails.
    refuse,
    /// The finished record is stored. Report the turn's end, then step `ended`.
    end,
    /// The nested call in slot `run_nested` may act: its own intent and every record before it
    /// are stored. Run it, then report `nest_result`.
    run_nested: u16,
    /// The turn holds a cancelling record and this step has no stored outcome. It does not
    /// begin: end the turn cancelled (J12).
    cancel,
    /// The turn stopped at a safe point before the model call acted. Report the yield and stop
    /// (J11).
    yielded,
};

/// One turn of one process. A fresh turn starts from `.{ .slots = slots, .nests = nests }` with
/// every nest slot free, a restarted one from `fold`.
pub const State = struct {
    phase: Phase = .running,
    stage: Stage = .steps,
    /// The step the turn begins next.
    step: u32 = 0,
    /// The first step of the open batch. Steps `batch` to `step - 1` have begun.
    batch: u32 = 0,
    /// Records of this turn: those in the store, then those appended and not yet acknowledged.
    made: u32 = 0,
    stored: u32 = 0,
    /// The first record of `log` that may belong to the open batch or a later one.
    cursor: u32 = 0,
    /// The open batch's steps, `slots[i]` for step `batch + i`. Owned by the engine, which sizes
    /// it by the most calls one batch holds, and valid while the turn runs.
    slots: []Slot = &.{},
    /// The records the store held when this process resumed the turn. The engine keeps them
    /// valid until the turn ends.
    log: []const Record = &.{},
    /// The turn's nest slots, owned and sized by the engine as `slots` is. A nested call waits
    /// for a free one.
    nests: []Nest = &.{},
    /// The ordinal of the turn's next nested call.
    nested: u64 = 0,
    /// Nested calls a crash cut off whose interrupted record is not made yet, each in a nest
    /// slot that acts.
    cut: u32 = 0,
    /// A model call of this turn replied in this process, so a yield moves the turn on (J11).
    replied: bool = false,
    /// The turn holds a cancelling record, made here or folded from the store (J12).
    cancelling: bool = false,
    /// A model call goes out beside its intent, before any record it follows is stored, so a
    /// store across a network costs it no wait. A crash may then send the call twice. A tool call
    /// waits as before (J3). The engine sets it before each `begin` and sends `pump` after it.
    eager: bool = false,

    comptime {
        // One per running turn. The slots are the engine's.
        std.debug.assert(@sizeOf(State) == 40 + 3 * @sizeOf([]const u8));
    }
};

pub const Folded = union(enum) {
    state: State,
    /// The core could not have written this log. The engine refuses to open the session.
    corrupt,
    /// A batch holds more steps than `slots`, as after a host lowered its limit on calls per
    /// reply. The log is sound, and more slots resume it.
    too_wide,
};

/// Folds the records the store holds for a turn after a restart. `slots` and `nests` are the
/// state's, as `State.slots` and `State.nests` say, and serve as scratch while the log is
/// checked. A nested call with an intent and no outcome was cut off by a crash: it stays in its
/// nest slot, acting, until `recover` makes its interrupted record.
pub fn fold(log: []const Record, slots: []Slot, nests: []Nest) Folded {
    // The batch being read: its first step, and how many of its steps have an intent.
    var batch: u32 = 0;
    var begun: u32 = 0;
    var nested: u64 = 0;
    var cancelling = false;
    @memset(nests, .{});
    for (log, 0..) |r, i| {
        if (r.type == .cancelling) {
            // J12: one cancelling record, after a step began, and it names no batch. Its step is
            // the one its process would begin next, which after a restart may come before steps
            // the log began.
            if (cancelling or r.offset != 0) return .corrupt;
            if (batch + begun == 0 or r.step > batch + begun) return .corrupt;
            cancelling = true;
            continue;
        }
        // J12: no step or nested call begins after the cancel.
        if (cancelling and r.type == .intent) return .corrupt;
        if (r.type == .finished) {
            // J7: nothing follows the finished record, and it comes after
            // every step's outcome and every nested call's.
            if (i + 1 != log.len or r.offset != 0 or r.step != batch + begun) return .corrupt;
            if (!settled(slots[0..begun]) or open(nests) > 0) return .corrupt;
            break;
        }
        if (r.kind == .nested) {
            // J3: a nested call's outcome follows its intent, and its cell's step began first.
            // Intents come in ordinal order, each in a free nest slot.
            if (r.offset != 0 or r.step >= batch + begun) return .corrupt;
            if (r.type == .intent) {
                if (r.input != nested) return .corrupt;
                const free = for (nests) |*n| {
                    if (n.phase == .done) break n;
                } else return .corrupt;
                free.* = .{ .ordinal = nested, .step = r.step, .phase = .act };
                nested += 1;
                continue;
            }
            const n = for (nests) |*n| {
                if (n.phase == .act and n.ordinal == r.input) break n;
            } else return .corrupt;
            if (n.step != r.step) return .corrupt;
            n.phase = .done;
            continue;
        }
        if (r.offset > r.step) return .corrupt;
        const first = r.step - r.offset;
        if (first != batch) {
            // J2, J9: the next batch starts at the next step, and only once every step of the
            // batch before has its outcome, so a record that does not follow the last is
            // refused.
            if (first != batch + begun) return .corrupt;
            if (!settled(slots[0..begun])) return .corrupt;
            batch = first;
            begun = 0;
        }
        if (r.offset > begun) return .corrupt;
        if (r.offset == begun) {
            // J3, J9: a batch's steps begin in call order, each with its intent.
            if (r.type != .intent) return .corrupt;
            if (begun == slots.len) return .too_wide;
            slots[begun] = .{ .kind = r.kind, .phase = .wait };
            begun += 1;
            continue;
        }
        const slot = &slots[r.offset];
        switch (r.type) {
            .intent, .finished, .cancelling => return .corrupt,
            // J3: every step's outcome follows its intent, and a step has one.
            .result => if (slot.phase == .done or slot.kind != r.kind) return .corrupt,
            // Only a tool call ends interrupted. A model call without a reply is sent again.
            .interrupted => if (r.kind.call() or slot.phase == .done or
                slot.kind != r.kind) return .corrupt,
        }
        slot.phase = .done;
    }
    // J1: every stored record stays, and the next one appended follows them.
    var state: State = .{
        .made = @intCast(log.len),
        .stored = @intCast(log.len),
        .log = log,
        .slots = slots,
        .nests = nests,
        .nested = nested,
        .cancelling = cancelling,
    };
    // J10: the cell of a nested call a crash cut off is gone. Its interrupted record comes first.
    state.cut = open(nests);
    // J7: a stored finished record ends the turn from the log, since only turns that are not
    // finished resume.
    if (log.len > 0 and log[log.len - 1].type == .finished) state.phase = .finished;
    return .{ .state = state };
}

/// J9: whether the turn may begin its next step now. A step that joins the open batch begins at
/// once, in call order, while the batch has a slot for it. A step that starts a batch waits until
/// every step of the open batch has its outcome.
pub fn mayBegin(state: *const State, joins: bool) bool {
    // J10: a restart first ends every nested call a crash cut off.
    if (state.phase != .running or state.stage != .steps or state.cut > 0) return false;
    const begun = state.step - state.batch;
    if (joins) return begun > 0 and begun < state.slots.len;
    return state.slots.len > 0 and settled(state.slots[0..begun]);
}

/// J7: whether the turn may write its finished record now: every step has its outcome, and so
/// does every nested call. Nested calls do not hold back the next batch (J9).
pub fn mayFinish(state: *const State) bool {
    return mayBegin(state, false) and open(state.nests) == 0 and replayed(state);
}

/// Whether the turn began every step its stored log holds. Until then it cannot finish: the log
/// goes past the step a finished record would name, so no restart could read it (J7, J14).
pub fn replayed(state: *const State) bool {
    // A batch's intents follow each other, so the last intent names the last step.
    var i = state.log.len;
    while (i > 0) : (i -= 1) {
        const r = state.log[i - 1];
        if (r.type == .intent and r.kind != .nested) return r.step < state.step;
    }
    return true;
}

/// Whether a cell started by step `k` may make a nested call now, and the free nest slot it
/// takes. The call waits while every slot is taken.
pub fn mayNest(state: *const State, k: u32) ?u16 {
    if (state.phase != .running or state.stage != .steps or state.cut > 0 or
        k >= state.step) return null;
    // J12: no nested call begins after the cancel, as in a cell that thawed under one.
    if (state.cancelling) return null;
    for (state.nests, 0..) |n, i| if (n.phase == .done) return @intCast(i);
    return null;
}

pub fn step(state: *State, event: Event) Plan {
    std.debug.assert(state.stored <= state.made);
    std.debug.assert(state.cursor <= state.log.len);
    std.debug.assert(state.batch <= state.step);
    std.debug.assert(state.step - state.batch <= state.slots.len);
    switch (event) {
        .begin => |b| return begin(state, b),
        .result => |k| {
            std.debug.assert(state.phase == .running);
            std.debug.assert(state.stage == .steps);
            std.debug.assert(k >= state.batch);
            std.debug.assert(k < state.step);
            const slot = &state.slots[k - state.batch];
            std.debug.assert(slot.phase == .act);
            std.debug.assert(ready(state, slot.*));
            const r = record(state, k, .result);
            state.made += 1;
            slot.phase = .done;
            // J11: a reply that arrived in this process lets a later model call yield. A call the
            // cancel abandons did not reply.
            if (slot.kind.call() and !state.cancelling) state.replied = true;
            return .{ .append = r };
        },
        .finish => {
            std.debug.assert(mayFinish(state));
            // J7: the finished record is made once, and the turn waits for it to be stored before
            // it
            // reports the end.
            const r: Record = .{
                .step = state.step,
                .type = .finished,
                .kind = .model,
                .input = 0,
                .offset = 0,
            };
            state.made += 1;
            state.stage = .close;
            return .{ .append = r };
        },
        .skip => {
            skip(state);
            return .none;
        },
        .stored => {
            // J2: the host stores records in the order they were appended, so an acknowledgement
            // stores the oldest.
            std.debug.assert(state.stored < state.made);
            state.stored += 1;
            if (state.phase != .running) return .none;
            switch (state.stage) {
                .close => return if (state.stored == state.made) .end else .none,
                .steps => return next(state),
            }
        },
        .pump => {
            std.debug.assert(state.stored <= state.made);
            if (state.phase != .running or state.stage != .steps) return .none;
            return next(state);
        },
        .ended => {
            std.debug.assert(state.phase == .running);
            std.debug.assert(state.stage == .close);
            std.debug.assert(state.stored == state.made);
            state.phase = .finished;
            return .none;
        },
        .nest => |n| {
            std.debug.assert(mayNest(state, n.step) != null);
            std.debug.assert(state.nests[n.slot].phase == .done);
            // J3: the nested call's intent first. It acts once the intent and every record before
            // it are stored.
            state.nests[n.slot] = .{ .ordinal = state.nested, .step = n.step, .barrier = state.made + 1, .phase = .wait };
            state.nested += 1;
            state.made += 1;
            return .{ .append = nestRecord(state.nests[n.slot], .intent) };
        },
        .nest_result => |slot| {
            const n = &state.nests[slot];
            std.debug.assert(state.phase == .running);
            std.debug.assert(n.phase == .act);
            std.debug.assert(state.stored >= n.barrier);
            n.phase = .done;
            state.made += 1;
            return .{ .append = nestRecord(n.*, .result) };
        },
        .nest_cancel => |slot| {
            // J4: a nested call stopped before its result may or may not have run.
            const n = &state.nests[slot];
            std.debug.assert(state.phase == .running);
            std.debug.assert(state.cut == 0);
            if (n.phase != .wait) std.debug.assert(n.phase == .act);
            n.phase = .done;
            state.made += 1;
            return .{ .append = nestRecord(n.*, .interrupted) };
        },
        .cancel => {
            std.debug.assert(state.phase == .running);
            // J12: the cancel's commit point. One record, made at once, so it reaches the store
            // ahead of the outcomes of the steps that act and of the finished record.
            if (state.cancelling or state.stage != .steps) return .none;
            state.cancelling = true;
            const r: Record = .{
                .step = state.step,
                .type = .cancelling,
                .kind = .model,
                .input = 0,
                .offset = 0,
            };
            state.made += 1;
            return .{ .append = r };
        },
        .yield => |y| {
            std.debug.assert(state.phase == .running);
            std.debug.assert(state.stage == .steps);
            std.debug.assert(y.step >= state.batch);
            std.debug.assert(y.step < state.step);
            const slot = state.slots[y.step - state.batch];
            std.debug.assert(slot.phase == .act);
            std.debug.assert(slot.kind.call());
            // J11: a safe point. The model call has not acted, a call of this process replied,
            // every record is stored, and no tool call, nested call, or cell is open, so a
            // restart sends this call once and interrupts nothing.
            if (!y.quiet or !state.replied or state.cancelling) return .none;
            if (state.stored != state.made or open(state.nests) > 0) return .none;
            if (y.step != state.batch or state.step != state.batch + 1) return .none;
            state.phase = .yielded;
            return .yielded;
        },
        .recover => {
            // J4, J10: each nested call a crash cut off ends interrupted, in slot order, before
            // any step begins. Its cell is gone, so it never runs again.
            if (state.cut == 0) return .none;
            const n = for (state.nests) |*n| {
                if (n.phase == .act) break n;
            } else unreachable;
            n.phase = .done;
            state.cut -= 1;
            state.made += 1;
            return .{ .append = nestRecord(n.*, .interrupted) };
        },
    }
}

/// J3: the waiting step or nested call whose barrier this acknowledgement stored acts. Every
/// barrier is a distinct record, its own intent's, except a model call sent again, whose barrier
/// is the record before it. That record is no nested call's intent, since the step is the last
/// the stored log holds and no cell of this process began before it.
fn next(state: *State) Plan {
    for (state.slots[0 .. state.step - state.batch], 0..) |*slot, i| {
        if (slot.phase != .wait or !ready(state, slot.*)) continue;
        slot.phase = .act;
        return .{ .run = state.batch + @as(u32, @intCast(i)) };
    }
    for (state.nests, 0..) |*n, i| {
        if (n.phase != .wait or state.stored < n.barrier) continue;
        n.phase = .act;
        return .{ .run_nested = @intCast(i) };
    }
    return .none;
}

/// Nest slots whose call began and has no outcome.
fn open(nests: []const Nest) u32 {
    var count: u32 = 0;
    for (nests) |n| count += @intFromBool(n.phase != .done);
    return count;
}

fn nestRecord(n: Nest, t: Type) Record {
    return .{ .step = n.step, .type = t, .kind = .nested, .input = n.ordinal, .offset = 0 };
}

/// Begins a step: replays a stored outcome, sends again a model call with no reply, ends an
/// interrupted tool call, or stores a new intent.
fn begin(state: *State, b: Begin) Plan {
    std.debug.assert(mayBegin(state, b.joins));
    std.debug.assert(b.kind != .nested);
    if (!b.joins) {
        state.batch = state.step;
        // Every record of an earlier step lies before the new batch's records.
        while (state.cursor < state.log.len and
            state.log[state.cursor].step < state.batch) state.cursor += 1;
    }
    const k = state.step;
    const offset: u16 = @intCast(k - state.batch);
    var intent: ?Record = null;
    var outcome: ?Replay = null;
    var i = state.cursor;
    // The records of every batch that starts at or before this step. The log orders batches by
    // their first step, so the scan stops at the first record of a later one.
    while (i < state.log.len) : (i += 1) {
        const r = state.log[i];
        // The cancelling record names the next step and no batch, and outcomes follow it. So do a
        // nested call's records, which name their cell's step: a later step of this batch may start
        // a cell whose calls come before this step's outcome.
        if (r.type == .cancelling or r.kind == .nested) continue;
        if (r.step - r.offset > k) break;
        if (r.step != k) continue;
        switch (r.type) {
            .intent => intent = r,
            .result, .interrupted => outcome = .{ .record = r, .at = i },
            .finished, .cancelling => unreachable,
        }
    }
    if (outcome) |o| {
        const r = o.record;
        // J6: a record made for another kind, input, or batch is `StepChanged`.
        if (r.kind != b.kind or r.input != b.input or r.offset != offset) return refuse(state);
        // J5: a stored outcome is replayed and the step does not act.
        state.slots[offset] = .{ .kind = b.kind, .input = b.input, .phase = .done };
        state.step += 1;
        return .{ .replay = o };
    }
    // J12: after a cancel nothing acts. A tool call a crash cut off still ends interrupted below.
    // A model call with no reply takes its place in the batch without acting, so the cancel
    // gives it the outcome of a call with no reply, and a step with nothing stored does not
    // begin.
    if (state.cancelling and (intent == null or b.kind.call())) {
        const r = intent orelse return .cancel;
        if (r.kind != b.kind or r.offset != offset) return refuse(state);
        state.step += 1;
        state.slots[offset] = .{
            .kind = b.kind,
            .input = b.input,
            .barrier = state.made,
            .phase = .act,
        };
        return .cancel;
    }
    if (intent) |r| {
        // J6: except that a model call with no reply is sent again with its new request.
        // Another kind or batch is still `StepChanged`.
        if (r.kind != b.kind or r.offset != offset or (r.input != b.input and
            !b.kind.call())) return refuse(state);
        state.step += 1;
        // A model call with no reply is sent again, once every record
        // this process made before it is stored.
        if (b.kind.call()) {
            const slot = &state.slots[offset];
            slot.* = .{
                .kind = b.kind,
                .input = b.input,
                .barrier = if (state.eager) 0 else state.made,
                .phase = .wait,
            };
            if (!ready(state, slot.*)) return .none;
            slot.phase = .act;
            return .{ .run = k };
        }
        // J4, J8, J9: a tool call with an intent and no outcome, external or safe, was cut off by
        // a crash, and each one of a batch ends with its own interrupted record. It is never run
        // again.
        state.slots[offset] = .{ .kind = b.kind, .input = b.input, .phase = .done };
        const out = record(state, k, .interrupted);
        state.made += 1;
        return .{ .interrupted = out };
    }
    // J3, J4: the intent first, for every kind. The step acts only once it and every record
    // before it are stored, unless it is an eager model call.
    state.step += 1;
    state.slots[offset] = .{
        .kind = b.kind,
        .input = b.input,
        .barrier = if (state.eager and b.kind.call()) 0 else state.made + 1,
        .phase = .wait,
    };
    const r = record(state, k, .intent);
    state.made += 1;
    return .{ .append = r };
}

/// J7: begins every step the log holds past `step`. A step with a stored outcome is done, and one
/// without it acts, so the run's end gives it one.
fn skip(state: *State) void {
    std.debug.assert(state.phase == .running);
    std.debug.assert(state.stage == .steps);
    std.debug.assert(state.cut == 0);
    const first = state.step;
    for (state.log[state.cursor..]) |r| {
        // `fold` checked the log: batches come in order, and an outcome follows its intent.
        if (r.type == .cancelling or r.kind == .nested or r.step < first) continue;
        if (r.type != .intent) {
            state.slots[r.step - state.batch].phase = .done;
            continue;
        }
        std.debug.assert(r.step == state.step);
        if (r.offset == 0) state.batch = r.step;
        state.slots[r.offset] = .{ .kind = r.kind, .input = r.input, .phase = .act };
        state.step += 1;
    }
    std.debug.assert(state.step >= first);
}

fn refuse(state: *State) Plan {
    // A refused turn fails (`specs/006-journal/README.md`, Decisions).
    state.phase = .refused;
    return .refuse;
}

/// J3: a step acts only once its own intent and every record made before it are stored. An eager
/// model call has barrier 0.
fn ready(state: *const State, slot: Slot) bool {
    return state.stored >= slot.barrier;
}

/// J9: every step of a batch has its outcome.
fn settled(slots: []const Slot) bool {
    for (slots) |slot| if (slot.phase != .done) return false;
    return true;
}

fn record(state: *const State, k: u32, t: Type) Record {
    const slot = state.slots[k - state.batch];
    return .{
        .step = k,
        .type = t,
        .kind = slot.kind,
        .input = slot.input,
        .offset = @intCast(k - state.batch),
    };
}

const testing = std.testing;

// J2 stays a unit test: only a store edited outside the engine holds a log out of order, no
// integration test edits a store, and the lab walks only logs the model writes.

fn rec(s: u32, t: Type, kind: Kind, input: Digest, offset: u16) Record {
    return .{ .step = s, .type = t, .kind = kind, .input = input, .offset = offset };
}
/// Nest slots for the case below, which makes no nested call.
var no_nests: [2]Nest = @splat(.{});

fn resumed(log: []const Record, slots: []Slot) !State {
    const r = fold(log, slots, &no_nests);
    try testing.expect(r == .state);
    return r.state;
}

/// A model call, an external tool and a safe tool in one batch, and the closing model call, run
/// to its end without a crash: both tool intents together, as the engine begins a batch, then
/// both results. Every input is 7.
const full_log = [_]Record{
    rec(0, .intent, .model, 7, 0),
    rec(0, .result, .model, 7, 0),
    rec(1, .intent, .external, 7, 0),
    rec(2, .intent, .safe, 7, 1),
    rec(1, .result, .external, 7, 0),
    rec(2, .result, .safe, 7, 1),
    rec(3, .intent, .model, 7, 0),
    rec(3, .result, .model, 7, 0),
    rec(4, .finished, .model, 0, 0),
};

test "a log out of order is refused" {
    var slots: [4]Slot = undefined;
    // J2: two steps swapped, an intent after its outcome, and an outcome a step early.
    const swapped = [_]Record{ full_log[2], full_log[4], full_log[0], full_log[1] };
    try testing.expectEqual(Folded.corrupt, fold(&swapped, &slots, &no_nests));
    const late_intent = [_]Record{ full_log[1], full_log[0] };
    try testing.expectEqual(Folded.corrupt, fold(&late_intent, &slots, &no_nests));
    const gap = [_]Record{ full_log[0], full_log[1], full_log[6] };
    try testing.expectEqual(Folded.corrupt, fold(&gap, &slots, &no_nests));
    // A record the core never writes: a second intent, an interrupted model call, a tool result
    // without its intent, two results for one step, and a step whose offset names no batch.
    try testing.expectEqual(
        Folded.corrupt,
        fold(&.{ full_log[0], full_log[0] }, &slots, &no_nests),
    );
    try testing.expectEqual(
        Folded.corrupt,
        fold(&.{ full_log[0], rec(0, .interrupted, .model, 7, 0) }, &slots, &no_nests),
    );
    try testing.expectEqual(
        Folded.corrupt,
        fold(&.{ full_log[0], full_log[1], full_log[4] }, &slots, &no_nests),
    );
    try testing.expectEqual(
        Folded.corrupt,
        fold(&.{rec(0, .result, .safe, 7, 0)}, &slots, &no_nests),
    );
    try testing.expectEqual(
        Folded.corrupt,
        fold(full_log[0..5] ++ &[_]Record{full_log[4]}, &slots, &no_nests),
    );
    try testing.expectEqual(
        Folded.corrupt,
        fold(&.{rec(0, .intent, .model, 7, 1)}, &slots, &no_nests),
    );
    // The second step of the batch before the first.
    try testing.expectEqual(
        Folded.corrupt,
        fold(&.{ full_log[0], full_log[1], full_log[3], full_log[2] }, &slots, &no_nests),
    );
    // Every prefix of the turn's own log is accepted, and so are the batch's results in either
    // order.
    for (0..full_log.len + 1) |n| _ = try resumed(full_log[0..n], &slots);
    const reversed = [_]Record{
        full_log[0],
        full_log[1],
        full_log[2],
        full_log[3],
        full_log[5],
        full_log[4],
        full_log[6],
    };
    _ = try resumed(&reversed, &slots);
}
