//! The live Code Mode cells of a turn: which call observes each cell, when a cell operation goes
//! out, when an observer's yield timer runs, and which call each result goes to. The engine
//! reports an event, `step` answers with a `Plan`, and the engine carries out the plan. Pure: no
//! I/O, no clock, no allocation. The cells are a fixed array of `max_cells` slots.
//!
//! Model: `specs/007-cells/tla/Cells.tla`. Laws: `specs/007-cells/README.md` (C1 to C11). Each rule
//! below names its law.
//!
//! An `exec` call starts a cell and observes it. The observer gets the cell's result when it ends,
//! or the running status once its yield timer fires, after which the cell runs on with no
//! observer. A `wait` call names a cell by id: it takes an ended cell's result, terminates the
//! cell, or observes it until its own timer. A cell waits on its nested calls between cell
//! operations, and one settled call goes back to it per operation.
//!
//! Bounds and edges:
//! - A turn holds at most `limit` live cells, `max_cells` by default (C8). An `exec` past it
//!   waits while an observed cell can still free a slot, and is refused once none can (C11). The
//!   engine keeps the waiting calls in order and offers the oldest through `next` after every
//!   event, so a reply of more `exec` calls than slots runs them all, `limit` at a time.
//! - Every cell ends with its turn, whether the turn completes, is cancelled, or fails, so no
//!   later turn waits on it.
//! - A steer yields every observed cell at once, through `fired`, as Codex CLI's
//!   `InstantInterrupt` preempts an observer on user input. A background notice does not.
const std = @import("std");

/// The most live cells of a turn.
pub const max_cells = 8;

/// No call observes the cell.
pub const no_call = std.math.maxInt(u16);

comptime {
    // A slot index is a u8.
    std.debug.assert(max_cells <= std.math.maxInt(u8));
}

pub const Slot = struct {
    /// The cell's id in its session, 0 for a free slot.
    id: u32 = 0,
    /// The cell ended, and its result waits for a `wait` call.
    ended: bool = false,
    /// The call index of the observer, or `no_call`.
    observer: u16 = no_call,
    /// A cell operation is in flight.
    busy: bool = false,
    /// The observer's timer runs.
    timer: bool = false,
    /// Past the yield time with nothing to report, held until something is (`quiet_until`).
    holding: bool = false,
    /// Nested calls that run.
    nested: u16 = 0,
    /// Settled nested calls not sent to the cell yet.
    settled: u16 = 0,
};

pub const State = struct {
    slots: [max_cells]Slot = @splat(.{}),
    /// The next cell's id. Ids count up in a session (`CellRegistry::allocate_cell_id`).
    next_id: u32 = 1,
    /// The most live cells, at most `max_cells`.
    limit: u8 = max_cells,
};

pub const Event = union(enum) {
    /// An `exec` call `call` starts a cell, waits for a slot, or is refused.
    exec: u16,
    /// The oldest waiting `exec` call is `call`: it starts a cell, waits on, or is refused. The
    /// engine sends it after every event while a call waits.
    next: u16,
    /// A restart thaws cell `id` from its snapshot: it runs on unobserved, with the thaw as its
    /// operation in flight (`specs/006-journal` J10). The id names no live cell.
    thaw: u32,
    /// The answer of slot `slot`'s cell operation: the cell waits on `calls` new nested calls, or
    /// `ended`. `output` says the report printed something, which ends a hold.
    report: struct { slot: u8, ended: bool, calls: u16 = 0, output: bool = false },
    /// One of slot `slot`'s nested calls returned.
    settled: u8,
    /// Slot `slot`'s observer timer fired. `quiet` says nothing was reported since the last yield
    /// and the observer's quiet time is not over.
    fired: struct { slot: u8, quiet: bool = false },
    /// A `wait` call `call` names cell `id`.
    wait: struct { call: u16, id: u32, terminate: bool = false },
    /// The turn ends.
    end,
};

/// What the call named in a plan gets.
pub const Result = enum(u8) {
    none,
    /// The running status: the cell runs on without an observer.
    yielded,
    /// The cell's result: it completed or failed.
    ended,
    /// "Script terminated".
    terminated,
    /// "exec cell N not found".
    not_found,
    /// "exec cell N already has an active observer".
    observed,
    /// The turn's cells are at `limit`, and no observed cell can free a slot.
    full,
    /// The turn's cells are at `limit`: the `exec` waits for an observed cell to free a slot.
    queued,
};

pub const Timer = enum(u8) {
    none,
    /// Start the observer's yield timer.
    yield,
    /// Start the timer for the rest of the observer's quiet time.
    quiet,
    /// Cancel the running timer.
    cancel,
};

pub const Plan = struct {
    /// The slot the plan acts on.
    slot: u8 = 0,
    /// Send the cell's first operation.
    start: bool = false,
    /// Send the oldest settled nested call to the cell.
    resolve: bool = false,
    timer: Timer = .none,
    /// Cancel the cell's last operation, which drops the cell on the host.
    stop: bool = false,
    /// Cancel the nested calls that run: their cell is gone.
    abandon: bool = false,
    result: Result = .none,
    /// The call that `result` goes to.
    call: u16 = no_call,
    /// The slot is free after the plan.
    free: bool = false,
    /// For `end`: the slots whose cells the turn's end drops, one bit each.
    dropped: u16 = 0,
};

pub fn step(state: *State, event: Event) Plan {
    switch (event) {
        .exec => |call| {
            std.debug.assert(call != no_call);
            // C8: at most `limit` live cells. C11: past it the call waits while an observed cell
            // can free a slot, since only an observed cell's end frees one before the next reply.
            if (freeSlot(state) == null) {
                const result: Result = if (observed(state)) .queued else .full;
                return .{ .result = result, .call = call };
            }
            return start(state, call);
        },
        .next => |call| {
            std.debug.assert(call != no_call);
            // C11: the oldest waiting call takes the first free slot, and is refused once no
            // observed cell is left to free one, so it never waits on a cell no call watches.
            if (freeSlot(state) != null) return start(state, call);
            if (observed(state)) return .{};
            return .{ .result = .full, .call = call };
        },
        .thaw => |id| {
            std.debug.assert(id != 0);
            for (state.slots) |slot| std.debug.assert(slot.id != id);
            // C8: a thawed cell counts against `limit` as a started one does.
            const at = for (state.slots[0..state.limit], 0..) |slot, i| {
                if (slot.id == 0) break i;
            } else return .{ .result = .full };
            // C2, C6: the thaw is the cell's one operation, and no call observes it.
            state.slots[at] = .{ .id = id, .busy = true };
            state.next_id = @max(state.next_id, id + 1);
            return .{ .slot = @intCast(at), .start = true };
        },
        .report => |report| {
            const slot = &state.slots[report.slot];
            std.debug.assert(slot.id != 0);
            std.debug.assert(slot.busy);
            std.debug.assert(!slot.ended);
            slot.busy = false;
            if (report.ended) {
                // C6: an ended cell runs nothing: its nested calls and its timer stop.
                var plan: Plan = .{ .slot = report.slot, .abandon = slot.nested > 0, .timer = if (slot.timer) .cancel else .none };
                slot.* = .{ .id = slot.id, .ended = true, .observer = slot.observer };
                // C3, C5: the observer takes the result, or it waits for a `wait`.
                if (slot.observer != no_call) {
                    plan.result = .ended;
                    plan.call = slot.observer;
                    plan.free = true;
                    slot.* = .{};
                }
                return plan;
            }
            slot.nested += report.calls;
            var plan: Plan = .{ .slot = report.slot };
            // C9: a settled call waits only while an operation is in flight.
            if (slot.settled > 0) {
                slot.settled -= 1;
                slot.busy = true;
                plan.resolve = true;
            }
            if (report.output) yieldHeld(slot, &plan);
            return plan;
        },
        .settled => |at| {
            const slot = &state.slots[at];
            std.debug.assert(slot.id != 0);
            std.debug.assert(!slot.ended);
            std.debug.assert(slot.nested > 0);
            slot.nested -= 1;
            var plan: Plan = .{ .slot = at };
            // C2: one operation in flight. C9: a settled call goes out when none is.
            if (slot.busy) {
                slot.settled += 1;
            } else {
                slot.busy = true;
                plan.resolve = true;
            }
            yieldHeld(slot, &plan);
            return plan;
        },
        .fired => |fired| {
            const slot = &state.slots[fired.slot];
            std.debug.assert(slot.id != 0);
            std.debug.assert(slot.timer);
            std.debug.assert(!slot.ended);
            std.debug.assert(slot.observer != no_call);
            slot.timer = false;
            // `quiet_until`: past the yield with nothing to report, the observer holds once.
            if (fired.quiet and !slot.holding) {
                slot.holding = true;
                slot.timer = true;
                return .{ .slot = fired.slot, .timer = .quiet };
            }
            // C4: the running status goes to the observer of a running cell.
            var plan: Plan = .{ .slot = fired.slot };
            yieldTo(slot, &plan);
            return plan;
        },
        .wait => |wait| {
            const at = for (state.slots, 0..) |slot, i| {
                if (slot.id != 0 and slot.id == wait.id) break i;
            } else return .{ .result = .not_found, .call = wait.call };
            const slot = &state.slots[at];
            // C1: a cell has one observer.
            if (slot.observer != no_call) return .{ .slot = @intCast(at), .result = .observed, .call = wait.call };
            // C3, C4, C5: an ended cell's result, never the running status, goes to the first
            // `wait` that names it.
            if (slot.ended) {
                slot.* = .{};
                return .{ .slot = @intCast(at), .result = .ended, .call = wait.call, .free = true };
            }
            if (wait.terminate) {
                // C6: a terminated cell runs nothing.
                const plan: Plan = .{ .slot = @intCast(at), .stop = true, .abandon = slot.nested > 0, .result = .terminated, .call = wait.call, .free = true };
                slot.* = .{};
                return plan;
            }
            // C10: the observer's timer runs, so the call is answered even if the cell never ends.
            slot.observer = wait.call;
            slot.timer = true;
            slot.holding = false;
            return .{ .slot = @intCast(at), .timer = .yield };
        },
        .end => {
            // C7: the turn's end drops every cell.
            var plan: Plan = .{};
            for (&state.slots, 0..) |*slot, i| if (slot.id != 0) {
                plan.dropped |= @as(u16, 1) << @intCast(i);
                slot.* = .{};
            };
            return plan;
        },
    }
}

/// The first free slot within `limit`, or null when the turn's cells are at it.
fn freeSlot(state: *const State) ?u8 {
    std.debug.assert(state.limit <= max_cells);
    for (state.slots[0..state.limit], 0..) |slot, i| if (slot.id == 0) return @intCast(i);
    return null;
}

/// Whether some live cell has an observer, whose end or yield is still to come.
fn observed(state: *const State) bool {
    std.debug.assert(state.limit <= max_cells);
    for (state.slots) |slot| if (slot.id != 0 and slot.observer != no_call) return true;
    return false;
}

/// C1, C2, C10: call `call` observes a new cell in the first free slot, whose first operation is
/// the only one, and its timer runs.
fn start(state: *State, call: u16) Plan {
    const at = freeSlot(state).?;
    std.debug.assert(state.slots[at].id == 0);
    state.slots[at] = .{ .id = state.next_id, .observer = call, .busy = true, .timer = true };
    state.next_id += 1;
    return .{ .slot = at, .start = true, .timer = .yield };
}

/// A held observer takes the running status as soon as something is reported.
fn yieldHeld(slot: *Slot, plan: *Plan) void {
    if (!slot.holding) return;
    plan.timer = .cancel;
    slot.timer = false;
    yieldTo(slot, plan);
}

fn yieldTo(slot: *Slot, plan: *Plan) void {
    plan.result = .yielded;
    plan.call = slot.observer;
    slot.observer = no_call;
    slot.holding = false;
}
