//! Conformance lab for `src/core/journal.zig` against `specs/006-journal/tla/Journal.tla`.
//!
//! Usage: journal_lab <graph.dot>
//!
//! Walks the real module along every edge of TLC's state graph (the shortest path to the edge's
//! source, then the edge) and along seeded random walks, and after each step compares the
//! module's state and the records it planned with the model's through `refines`. The lab plays
//! the engine and the host: it appends the records the plans name, stores them when the model's
//! store acknowledges one, drops the unstored ones at a crash, and folds the stored ones at a
//! restart. At every state it also sends events the model has no edge for to a copy of the
//! module: a begin with another kind, a begin with other input in a config without `Drift`, and
//! a fold of the stored log with two records swapped (of one step or of two batches), one
//! repeated, the first dropped, an intent dropped before its outcome, a record after the
//! finished one, or a step of the next batch while a step of this one has no outcome. Each must
//! be refused. Where a model step may act, a copy of the module must yield exactly when the
//! model has a `Yield` edge, and a begin after a cancel must never plan a run. The model's
//! `Cancel`, `Abandon`, `Fail`, and `Yield` map to the module's `cancel`, `result`, `skip`, and
//! `yield`, and a yield ends the process as a crash does, with every record stored. A mismatch prints the path
//! and exits 1.
//! Same mechanism as `queue_lab.zig`.
const std = @import("std");
const journal = @import("journal");
const graph = @import("graph");

/// Every config checks `Kinds <- TurnKinds` and `Share <- TurnShare`: a model call, an external
/// and a safe tool that share one batch, and the closing model call.
const turn_kinds = [_]journal.Kind{ .model, .external, .safe, .model };
/// The model's `Joins(k)`: step k shares the batch of step k - 1.
const turn_joins = [_]bool{ false, false, true, false };
const s = turn_kinds.len;
/// The model's largest `Nested`.
const max_nests = 2;
/// The most records one turn makes: an intent and an outcome per step and per nested call, the
/// cancelling record, and the finished record.
const max_records = 2 * s + 2 * max_nests + 2;

/// The model's `First(k)`, numbered from 0.
fn first(k: usize) usize {
    var j = k;
    while (turn_joins[j]) j -= 1;
    return j;
}

const Records = struct {
    items: [max_records]journal.Record = undefined,
    len: usize = 0,

    fn slice(r: *const Records) []const journal.Record {
        return r.items[0..r.len];
    }

    fn append(r: *Records, record: journal.Record) void {
        r.items[r.len] = record;
        r.len += 1;
    }
};

/// What the lab keeps beside the module: the engine's appended records, the host's store, and
/// the history the model records, rebuilt from the plans `step` returns.
const Lab = struct {
    state: journal.State = .{},
    slots: [s]journal.Slot = undefined,
    nests: [max_nests]journal.Nest = @splat(.{}),
    /// The model's `Eager`, read from the graph: a model call acts beside its intent.
    eager: bool = false,
    /// The model's `Nested`, read from the graph.
    nested: usize = 0,
    /// The model's `CellStep`, numbered from 0.
    cell_step: u32 = 0,
    /// The nest slot of each nested call this process began, which the model numbers from 1, as
    /// long as the call has no outcome. The core numbers it from 0, as its ordinal.
    slot_of: [max_nests]?u16 = @splat(null),
    /// A `run_nested` plan allowed the nested call to act, and it has not reported its result.
    may_nest: [max_nests]bool = @splat(false),
    nruns: [max_nests]u32 = @splat(0),
    /// The cell step acted in this process, so its cell runs here, and whether the step still
    /// observes it: the step's slot acts and its result is due.
    cell: bool = false,
    /// The restart thawed the cell from the snapshot of a stored nested intent (J10).
    resumed: bool = false,
    watching: bool = false,
    alive: bool = true,
    made: Records = .{},
    store: Records = .{},
    /// The store as the running process folded it, which `state.log` borrows.
    opened: Records = .{},
    /// The input the world gives each step now, as digests.
    input: [s]journal.Digest = @splat(1),
    /// A `run` plan allowed the step to act, and it has not reported its result.
    may_run: [s]bool = @splat(false),
    /// An `end` plan allowed the turn to report its end.
    may_end: bool = false,
    runs: [s]u32 = @splat(0),
    rerun: [s]bool = @splat(false),
    changed: bool = false,
    crashes: u32 = 0,

    fn init(lab: *Lab, options: struct { eager: bool, nested: usize, cell_step: u32 }) void {
        lab.* = .{
            .eager = options.eager,
            .nested = options.nested,
            .cell_step = options.cell_step,
        };
        lab.state = .{
            .slots = &lab.slots,
            .nests = lab.nests[0..options.nested],
            .eager = options.eager,
        };
    }

    /// The model's nested call, numbered from 0, whose phase went from `was` to `now`.
    fn nestChanged(
        lab: *const Lab,
        from: graph.Node,
        to: graph.Node,
        was: []const u8,
        now: []const u8,
    ) ?usize {
        for (0..lab.nested) |n| {
            if (std.mem.eql(
                u8,
                graph.element(from.get("ns"), n),
                was,
            ) and std.mem.eql(u8, graph.element(to.get("ns"), n), now)) return n;
        }
        return null;
    }

    /// Applies one model action. Returns false when a plan contradicts the action.
    fn apply(lab: *Lab, label: []const u8, from: graph.Node, to: graph.Node) bool {
        if (std.mem.eql(u8, label, "Done")) return true;
        if (std.mem.eql(u8, label, "Land")) {
            var plan = journal.step(&lab.state, .stored);
            lab.store.append(lab.made.items[lab.store.len]);
            // The engine pumps each step and nested call the acknowledgement lets act.
            while (plan != .none) {
                switch (plan) {
                    .run => |k| lab.may_run[k] = true,
                    // Nested calls begin in order, so a call's ordinal is the model's number.
                    .run_nested => |slot| lab.may_nest[
                        @intCast(lab.state.nests[slot].ordinal)
                    ] = true,
                    .end => {
                        lab.may_end = true;
                        break;
                    },
                    else => return false,
                }
                plan = journal.step(&lab.state, .pump);
            }
            return true;
        }
        if (std.mem.eql(u8, label, "Begin")) {
            const k = lab.state.step;
            const plan = journal.step(
                &lab.state,
                .{
                    .begin = .{
                        .kind = turn_kinds[k],
                        .input = lab.input[k],
                        .joins = turn_joins[k],
                    },
                },
            );
            switch (plan) {
                .append => |r| {
                    lab.made.append(r);
                    // The engine asks for an eager call right after its intent.
                    if (lab.eager) switch (journal.step(&lab.state, .pump)) {
                        .none => {},
                        .run => |at| {
                            if (at != k or turn_kinds[k] != .model) return false;
                            lab.may_run[k] = true;
                        },
                        else => return false,
                    };
                },
                .run => |at| {
                    // J12: after a cancel no step acts.
                    if (at != k or lab.state.cancelling) return false;
                    lab.may_run[k] = true;
                },
                .replay => |r| {
                    if (!std.meta.eql(lab.opened.items[r.at], r.record)) return false;
                    lab.changed = lab.changed or r.record.input != lab.input[k];
                },
                .interrupted => |r| {
                    const intent = for (lab.opened.slice()) |o| {
                        if (o.step == k and o.kind != .nested and o.type == .intent) break o;
                    } else return false;
                    lab.changed = lab.changed or intent.input != lab.input[k];
                    lab.made.append(r);
                },
                // J12: a model call with no reply after a cancel takes its place without acting.
                .cancel => if (!lab.state.cancelling) return false,
                .none, .refuse => {},
                .end, .run_nested, .yielded => return false,
            }
            return true;
        }
        if (std.mem.eql(u8, label, "Act")) {
            // The step whose phase went from act to done, or the cell step's from act to watch.
            const k = for (0..s) |k| {
                const was = graph.element(from.get("sp"), k);
                const now = graph.element(to.get("sp"), k);
                if (std.mem.eql(u8, was, "act") and !std.mem.eql(u8, now, "act")) break k;
            } else return false;
            if (!lab.may_run[k]) return false;
            lab.runs[k] += 1;
            for (lab.store.slice()) |r| {
                if (r.step == k and r.kind != .nested and (r.type == .result or
                    r.type == .interrupted)) lab.rerun[k] = true;
            }
            lab.may_run[k] = false;
            if (k == lab.cell_step and lab.nested > 0) {
                // The step started its cell, and its result comes when the cell yields or ends.
                lab.cell = true;
                lab.watching = true;
                return true;
            }
            const plan = journal.step(&lab.state, .{ .result = @intCast(k) });
            if (plan != .append) return false;
            lab.made.append(plan.append);
            return true;
        }
        if (std.mem.eql(u8, label, "Observe")) {
            if (!lab.watching) return false;
            lab.watching = false;
            const plan = journal.step(&lab.state, .{ .result = lab.cell_step });
            if (plan != .append) return false;
            lab.made.append(plan.append);
            return true;
        }
        if (std.mem.eql(u8, label, "NBegin")) {
            // The engine makes a nested call only for a cell that runs in this process, and a
            // thawed cell's call whose intent the log holds gets its outcome from the log.
            const n = lab.nestChanged(from, to, "wait", "act") orelse return false;
            if (!lab.cell and !lab.resumed) return false;
            if (hasIntent(lab.made.slice(), n)) return false;
            const slot = journal.mayNest(&lab.state, lab.cell_step) orelse return false;
            lab.slot_of[n] = slot;
            const plan = journal.step(
                &lab.state,
                .{ .nest = .{ .slot = slot, .step = lab.cell_step } },
            );
            if (plan != .append) return false;
            lab.made.append(plan.append);
            return true;
        }
        if (std.mem.eql(u8, label, "NAct") or std.mem.eql(u8, label, "NCancel")) {
            const n = lab.nestChanged(from, to, "act", "done") orelse return false;
            const slot = lab.slot_of[n] orelse return false;
            const acts = std.mem.eql(u8, label, "NAct");
            if (acts) {
                if (!lab.may_nest[n]) return false;
                lab.nruns[n] += 1;
            }
            lab.may_nest[n] = false;
            const plan = journal.step(
                &lab.state,
                if (acts) .{ .nest_result = slot } else .{ .nest_cancel = slot },
            );
            if (plan != .append) return false;
            lab.made.append(plan.append);
            return true;
        }
        if (std.mem.eql(u8, label, "Finish")) {
            if (!journal.mayFinish(&lab.state)) return false;
            const plan = journal.step(&lab.state, .finish);
            if (plan != .append) return false;
            lab.made.append(plan.append);
            return true;
        }
        if (std.mem.eql(u8, label, "Close")) {
            if (!lab.may_end) return false;
            lab.may_end = false;
            return journal.step(&lab.state, .ended) == .none;
        }
        if (std.mem.eql(u8, label, "Cancel")) {
            const plan = journal.step(&lab.state, .cancel);
            if (plan != .append) return false;
            lab.made.append(plan.append);
            return true;
        }
        if (std.mem.eql(u8, label, "Abandon")) {
            // The step whose phase went from act or watch to done gets an outcome without acting.
            const k = for (0..s) |k| {
                const now = graph.element(to.get("sp"), k);
                const was = graph.element(from.get("sp"), k);
                if (!std.mem.eql(u8, was, now) and std.mem.eql(u8, now, "done")) break k;
            } else return false;
            if (k == lab.cell_step) lab.watching = false;
            lab.may_run[k] = false;
            const plan = journal.step(&lab.state, .{ .result = @intCast(k) });
            if (plan != .append) return false;
            lab.made.append(plan.append);
            return true;
        }
        if (std.mem.eql(u8, label, "Yield")) {
            // The model step that may act, and the engine's quiet: no cell lives in this process.
            const k = for (0..s) |k| {
                if (turn_kinds[k] == .model and lab.may_run[k]) break k;
            } else return false;
            const live = (lab.cell and for (0..lab.nested) |n| {
                if (!std.mem.eql(u8, graph.element(from.get("ns"), n), "done")) break true;
            } else false) or (lab.resumed and for (0..lab.nested) |n| {
                if (!hasOutcome(lab.made.slice(), n)) break true;
            } else false);
            const y: journal.Yield = .{ .step = @intCast(k), .quiet = !live };
            if (journal.step(&lab.state, .{ .yield = y }) != .yielded) return false;
            lab.alive = false;
            lab.may_run = @splat(false);
            lab.may_nest = @splat(false);
            lab.may_end = false;
            return true;
        }
        if (std.mem.eql(u8, label, "Fail")) {
            lab.may_run = @splat(false);
            lab.may_nest = @splat(false);
            // The log holds a later model call, so the process leaves the turn to the next one.
            if (!to.boolean("alive")) {
                if (journal.replayed(&lab.state) or journal.mayFinish(&lab.state)) return false;
                lab.alive = false;
                lab.may_end = false;
                lab.crashes += 1;
                return true;
            }
            const plan = journal.step(&lab.state, .skip);
            return plan == .none and journal.replayed(&lab.state);
        }
        // A takeover stops this process as a crash does: the store refuses what it had not stored.
        if (std.mem.eql(u8, label, "Crash") or std.mem.eql(u8, label, "Takeover")) {
            lab.alive = false;
            lab.may_run = @splat(false);
            lab.may_nest = @splat(false);
            lab.may_end = false;
            lab.crashes += 1;
            return true;
        }
        if (std.mem.eql(u8, label, "Resume")) {
            // The world may present other input after the restart.
            for (&lab.input, 0..) |*i, k| i.* = tupleInt(to.get("input"), k);
            lab.opened = lab.store;
            lab.made = lab.store;
            const folded = journal.fold(lab.opened.slice(), &lab.slots, lab.nests[0..lab.nested]);
            if (folded != .state) return false;
            lab.state = folded.state;
            lab.state.eager = lab.eager;
            lab.alive = true;
            lab.cell = false;
            // J10: the engine thaws a cell whose nested intent the store holds.
            lab.resumed = for (0..lab.nested) |n| {
                if (hasIntent(lab.store.slice(), n)) break true;
            } else false;
            lab.watching = false;
            lab.slot_of = @splat(null);
            // J10: the model's restart ends each nested call a crash cut off before any step may
            // begin, so the module refuses to begin until it has made those records.
            if (lab.state.cut > 0 and journal.mayBegin(&lab.state, false)) return false;
            while (true) switch (journal.step(&lab.state, .recover)) {
                .append => |r| lab.made.append(r),
                .none => break,
                else => return false,
            };
            return true;
        }
        std.debug.panic("unmapped action {s}", .{label});
    }
};

/// Whether `records` hold the intent of the model's nested call `n`, numbered from 0.
fn hasIntent(records: []const journal.Record, n: usize) bool {
    for (records) |r| if (r.kind == .nested and r.type == .intent and r.input == n) return true;
    return false;
}

/// Whether `records` hold an outcome of the model's nested call `n`, numbered from 0.
fn hasOutcome(records: []const journal.Record, n: usize) bool {
    for (records) |r| {
        if (r.kind == .nested and r.input == n and r.type != .intent) return true;
    }
    return false;
}

/// The refinement mapping. `made` and `stored` are the records the plans named and the store
/// acknowledged, and the module's counts must match them. `phase`, `next`, `sp`, `bar`, and
/// `stage` are the module's own: steps before its open batch are done, the batch's steps are its
/// slots, and later steps wait. `alive`, `input`, `runs`, `rerun`, `changed`, and `crashes` are
/// rebuilt from plans and world actions. The model's `Act` for a step and `Close` are enabled
/// exactly when a plan allowed them, and its `Begin` exactly when `mayBegin` says so.
fn refines(lab: *const Lab, node: graph.Node) ?[]const u8 {
    if (lab.alive != node.boolean("alive")) return "alive";
    if (lab.crashes != node.int("crashes")) return "crashes";
    if (lab.changed != node.boolean("changed")) return "changed";
    if (lab.cell != node.boolean("cell")) return "cell";
    if (lab.resumed != node.boolean("resumed")) return "resumed";
    for (0..lab.nested) |n| if (lab.nruns[n] != tupleInt(node.get("nruns"), n)) return "nruns";
    for (0..s) |k| {
        if (lab.input[k] != tupleInt(node.get("input"), k)) return "input";
        if (lab.runs[k] != tupleInt(node.get("runs"), k)) return "runs";
        if (lab.rerun[k] != std.mem.eql(
            u8,
            graph.element(node.get("rerun"), k),
            "TRUE",
        )) return "rerun";
    }
    if (!sameRecords(lab.made.slice(), node.get("made"))) return "made";
    if (!sameRecords(lab.store.slice(), node.get("stored"))) return "stored";
    if (liveCut(lab) != 0) return "cut";
    if (!lab.alive) return null;
    const st = lab.state;
    if (!std.mem.eql(u8, @tagName(st.phase), node.get("phase"))) return "phase";
    if (st.step + 1 != node.int("next")) return "next";
    if (!std.mem.eql(u8, @tagName(st.stage), node.get("stage"))) return "stage";
    if (st.made != lab.made.len or st.stored != lab.store.len) return "counts";
    if (st.replied != node.boolean("replied")) return "replied";
    const running = st.phase == .running;
    // J12: after a cancel no step acts, and the engine abandons a step a plan let act. A failed run
    // does the same.
    const failed = std.mem.indexOf(u8, node.get("stop"), "fail") != null;
    const acts = running and !st.cancelling and !failed;
    for (0..s) |k| {
        const model = graph.element(node.get("sp"), k);
        const phase: []const u8 =
            if (k < st.batch) "done" else if (k >= st.step) "wait" else switch (st.slots[k - st.batch].phase) {
                .wait => "act",
                .act => if (k == lab.cell_step and lab.watching) "watch" else "act",
                .done => "done",
            };
        if (!std.mem.eql(u8, phase, model)) return "sp";
        if (!std.mem.eql(u8, model, "act")) {
            if (lab.may_run[k]) return "act";
            continue;
        }
        const barrier = tupleInt(node.get("bar"), k);
        if (st.slots[k - st.batch].barrier != barrier) return "bar";
        if ((lab.may_run[k] and acts) != (acts and lab.store.len >= barrier)) return "act";
    }
    for (0..lab.nested) |n| {
        const model = graph.element(node.get("ns"), n);
        const slot = lab.slot_of[n] orelse {
            if (!std.mem.eql(u8, model, "wait") or lab.may_nest[n]) return "ns";
            continue;
        };
        // A done call's slot may serve a later call.
        const nest: journal.Nest = if (st.nests[slot].ordinal == n) st.nests[slot] else .{};
        const phase: []const u8 = switch (nest.phase) {
            .wait, .act => "act",
            .done => "done",
        };
        if (!std.mem.eql(u8, phase, model)) return "ns";
        if (nest.phase == .done) {
            if (lab.may_nest[n]) return "nact";
            continue;
        }
        if (nest.barrier != tupleInt(node.get("nbar"), n)) return "nbar";
        if ((lab.may_nest[n] and acts) != (acts and lab.store.len >= nest.barrier)) return "nact";
    }
    if (lab.may_end != (running and st.stage == .close and
        lab.made.len == lab.store.len)) return "close";
    // The model's `Begin` guard: the step joins the open batch, or every step before it is done.
    const next = node.int("next") - 1;
    const model_begin = running and st.stage == .steps and next < s and (turn_joins[next] or
        for (0..next) |j| {
            if (!std.mem.eql(u8, graph.element(node.get("sp"), j), "done")) break false;
        } else true);
    // After a cancel the engine, not `mayBegin`, holds back the steps (J12). The turn finishes
    // only once this process began every step the log holds (J14).
    if (st.cancelling or failed) {
        const early = running and st.stage == .steps and !lastBegun(lab);
        return if (early and journal.mayFinish(&st)) "finish early" else null;
    }
    if (next < s and journal.mayBegin(&st, turn_joins[next]) != model_begin) return "begin";
    // The model's `Finish` guard, once every step began: every step is done and no nested call
    // acts.
    const model_finish = running and st.stage == .steps and for (0..s) |j| {
        if (!std.mem.eql(u8, graph.element(node.get("sp"), j), "done")) break false;
    } else true and for (0..lab.nested) |n| {
        if (std.mem.eql(u8, graph.element(node.get("ns"), n), "act")) break false;
    } else true;
    if (next == s and journal.mayFinish(&st) != model_finish) return "finish";
    return null;
}

/// Whether this process began every step the log it opened holds a record of.
fn lastBegun(lab: *const Lab) bool {
    for (lab.opened.slice()) |r| {
        if (r.kind == .nested or r.type == .cancelling) continue;
        if (r.type != .finished and r.step >= lab.state.step) return false;
    }
    return true;
}

/// A live process never holds a nested call a crash cut off: `Resume` ends each at once.
fn liveCut(lab: *const Lab) u32 {
    return if (lab.alive) lab.state.cut else 0;
}

fn tupleInt(value: []const u8, k: usize) u32 {
    return std.fmt.parseInt(
        u32,
        graph.element(value, k),
        10,
    ) catch std.debug.panic("{s} is not a tuple of numbers", .{value});
}

/// Compares records with a model sequence such as
/// `<<[step |-> 1, type |-> \"intent\", input |-> 1, nest |-> 0]>>`. The model numbers steps from
/// 1, and its finished record's input means nothing. A record's offset is its step's place in its
/// batch. A nested call's record has `nest` n, numbered from 1 in the order the calls began, and
/// the module's record holds its ordinal, n - 1, as its input.
fn sameRecords(records: []const journal.Record, value: []const u8) bool {
    var rest = value;
    for (records) |r| {
        const at = std.mem.indexOf(u8, rest, "[step |-> ") orelse return false;
        rest = rest[at + "[step |-> ".len ..];
        const step_end = std.mem.indexOfScalar(u8, rest, ',').?;
        const model_step = std.fmt.parseInt(u32, rest[0..step_end], 10) catch return false;
        const type_at = std.mem.indexOf(u8, rest, "type |-> \\\"").? + "type |-> \\\"".len;
        const type_end = type_at + std.mem.indexOf(u8, rest[type_at..], "\\\"").?;
        const input_at = std.mem.indexOf(u8, rest, "input |-> ").? + "input |-> ".len;
        const input_end = input_at + std.mem.indexOfScalar(u8, rest[input_at..], ',').?;
        const input = std.fmt.parseInt(u32, rest[input_at..input_end], 10) catch return false;
        const nest_at = std.mem.indexOf(u8, rest, "nest |-> ").? + "nest |-> ".len;
        const nest_end = nest_at + std.mem.indexOfScalar(u8, rest[nest_at..], ']').?;
        const nest = std.fmt.parseInt(u32, rest[nest_at..nest_end], 10) catch return false;
        if (r.step + 1 != model_step) return false;
        if (!std.mem.eql(u8, @tagName(r.type), rest[type_at..type_end])) return false;
        if (nest > 0) {
            if (r.kind != .nested or r.input != nest - 1 or r.offset != 0) return false;
        } else if (r.kind == .nested) {
            return false;
        } else if (r.type == .finished or r.type == .cancelling) {
            if (r.offset != 0) return false;
        } else {
            if (r.input != input or r.kind != turn_kinds[r.step]) return false;
            if (r.offset != r.step - first(r.step)) return false;
        }
        rest = rest[nest_end..];
    }
    return std.mem.indexOf(u8, rest, "[step |-> ") == null;
}

/// Sends events the model has no edge for to a copy of the module and requires each to be
/// refused. Returns the event that was not.
fn probe(lab: *const Lab) ?[]const u8 {
    var scratch: [s]journal.Slot = undefined;
    var nests: [max_nests]journal.Nest = undefined;
    const nest_scratch = nests[0..lab.nested];
    // Fold the stored log with one record out of place, or one the core never writes.
    const store = lab.store.slice();
    if (journal.fold(store, &scratch, nest_scratch) != .state) return "fold";
    var bad: [max_records + 1]journal.Record = undefined;
    if (store.len >= 2) {
        // Two records of one step, or of two batches, keep their order. Two steps of one batch
        // may come in either order. A nested call's records keep theirs, and may come in any
        // order with a step's.
        const a = store[store.len - 2];
        const b = store[store.len - 1];
        // The cancelling record and an outcome may come in either order.
        const ordered = if (a.type == .cancelling or b.type == .cancelling)
            false
        else if (a.kind == .nested or b.kind == .nested)
            a.kind == b.kind and a.input == b.input
        else
            a.step == b.step or a.step - a.offset != b.step - b.offset;
        if (!std.meta.eql(a, b) and ordered) {
            @memcpy(bad[0..store.len], store);
            std.mem.swap(journal.Record, &bad[store.len - 1], &bad[store.len - 2]);
            if (journal.fold(
                bad[0..store.len],
                &scratch,
                nest_scratch,
            ) != .corrupt) return "fold swapped";
        }
    }
    if (store.len >= 1) {
        @memcpy(bad[0..store.len], store);
        bad[store.len] = store[store.len - 1];
        if (journal.fold(
            bad[0 .. store.len + 1],
            &scratch,
            nest_scratch,
        ) != .corrupt) return "fold repeated";
        // Dropping the first record, the first model call's intent, leaves its reply alone.
        if (store.len >= 2 and journal.fold(
            store[1..],
            &scratch,
            nest_scratch,
        ) != .corrupt) return "fold dropped";
        // J3: every step's outcome follows its intent, a safe tool's and a nested call's too, so
        // dropping an intent that has an outcome after it leaves a log the core never writes.
        for (store, 0..) |r, i| {
            if (r.type != .intent) continue;
            for (store[i + 1 ..]) |later| {
                // A cancelling record is no outcome, though its step may be this one's.
                if (later.type == .cancelling) continue;
                if (later.kind == .nested and r.kind == .nested and later.input == r.input) break;
                if (later.kind != .nested and r.kind != .nested and later.step == r.step) break;
            } else continue;
            @memcpy(bad[0..i], store[0..i]);
            @memcpy(bad[i .. store.len - 1], store[i + 1 ..]);
            if (journal.fold(
                bad[0 .. store.len - 1],
                &scratch,
                nest_scratch,
            ) != .corrupt) return "fold without intent";
        }
        const last = store[store.len - 1];
        if (last.type == .finished) {
            bad[store.len] = .{
                .step = last.step,
                .type = .result,
                .kind = .safe,
                .input = 1,
                .offset = 0,
            };
            if (journal.fold(
                bad[0 .. store.len + 1],
                &scratch,
                nest_scratch,
            ) != .corrupt) return "fold after finished";
        } else {
            // J9: a step of the next batch while a step of this one has no outcome.
            // A nested call without an outcome holds back no batch.
            var top: u32 = 0;
            for (store) |r| top = @max(top, r.step);
            const open = for (store) |r| {
                if (r.type != .intent or r.kind == .nested) continue;
                for (store) |o| {
                    if (o.kind != .nested and o.step == r.step and (o.type == .result or
                        o.type == .interrupted)) break;
                } else break true;
            } else false;
            if (open and top + 1 < s) {
                bad[store.len] = .{
                    .step = top + 1,
                    .type = .intent,
                    .kind = turn_kinds[top + 1],
                    .input = 1,
                    .offset = 0,
                };
                if (journal.fold(
                    bad[0 .. store.len + 1],
                    &scratch,
                    nest_scratch,
                ) != .corrupt) return "fold next batch";
            }
        }
    }

    const st = lab.state;
    if (!lab.alive or st.step >= s or !journal.mayBegin(&st, turn_joins[st.step])) return null;
    // Whatever the process opened the turn with for this step.
    var intent = false;
    var outcome = false;
    for (lab.opened.slice()) |r| {
        if (r.step != st.step or r.kind == .nested) continue;
        intent = intent or r.type == .intent;
        outcome = outcome or r.type == .result or r.type == .interrupted;
    }
    if (!intent and !outcome) return null;
    const kind = turn_kinds[st.step];
    const joins = turn_joins[st.step];
    // A copy of the module, with its own copy of the slots.
    var slots = lab.slots;
    var copy = st;
    copy.slots = &slots;
    // J6: another kind is `StepChanged`, even for a model call without a reply.
    for ([_]journal.Kind{ .model, .external, .safe }) |other| {
        if (other == kind) continue;
        slots = lab.slots;
        copy = st;
        copy.slots = &slots;
        if (journal.step(
            &copy,
            .{ .begin = .{ .kind = other, .input = lab.input[st.step], .joins = joins } },
        ) != .refuse) return "begin kind";
    }
    // J6: other input refuses, except that a model call without a reply is sent again.
    slots = lab.slots;
    copy = st;
    copy.slots = &slots;
    const plan = journal.step(&copy, .{ .begin = .{ .kind = kind, .input = 3, .joins = joins } });
    if (kind == .model and !outcome) {
        const held = plan == .cancel and st.cancelling;
        if (plan != .run and plan != .none and !held) return "begin input";
        if (copy.made != st.made) return "begin input";
    } else if (plan != .refuse or copy.phase != .refused) return "begin input";
    return null;
}

/// J11, J13: where a model step may act, a copy of the module yields exactly when the model has a
/// `Yield` edge from `node`. `max_yields` is the config's `MaxYields`, the most any state records.
fn probeYield(lab: *const Lab, g: graph.Graph, node: usize, max_yields: u32) ?[]const u8 {
    if (!lab.alive or g.nodes[node].int("yields") >= max_yields) return null;
    if (lab.state.phase != .running or lab.state.stage != .steps) return null;
    const k = for (0..s) |k| {
        if (turn_kinds[k] == .model and lab.may_run[k]) break k;
    } else return null;
    const model = for (g.outgoing[node]) |e| {
        if (std.mem.eql(u8, g.edges[e].label, "Yield")) break true;
    } else false;
    const live = lab.cell and for (0..lab.nested) |n| {
        if (!std.mem.eql(u8, graph.element(g.nodes[node].get("ns"), n), "done")) break true;
    } else false;
    // A yield changes only the copy's phase, so the copy may share the slots.
    var copy = lab.state;
    const plan = journal.step(&copy, .{ .yield = .{ .step = @intCast(k), .quiet = !live } });
    if ((plan == .yielded) != model) return "yield";
    return null;
}

const Failure = error{Mismatch};

const Walk = struct { eager: bool, max_yields: u32, cell_step: u32 };

fn replay(g: graph.Graph, path: []const usize, walk: Walk) Failure!void {
    var lab: Lab = undefined;
    lab.init(.{
        .eager = walk.eager,
        .nested = graph.tupleLen(g.nodes[g.initials[0]].get("ns")),
        .cell_step = walk.cell_step,
    });
    if (refines(&lab, g.nodes[g.initials[0]])) |field| return report(g, path, 0, field, &lab);
    for (path, 1..) |e, i| {
        const edge = g.edges[e];
        const to = g.nodes[edge.to];
        if (!lab.apply(edge.label, g.nodes[edge.from], to)) return report(g, path, i, "plan", &lab);
        if (refines(&lab, to)) |field| return report(g, path, i, field, &lab);
        if (probe(&lab)) |event| return report(g, path, i, event, &lab);
        if (probeYield(&lab, g, edge.to, walk.max_yields)) |event|
            return report(g, path, i, event, &lab);
    }
}

fn report(
    g: graph.Graph,
    path: []const usize,
    at: usize,
    field: []const u8,
    lab: *const Lab,
) Failure {
    std.debug.print("MISMATCH on {s} after {d} steps:", .{ field, at });
    for (path[0..at]) |e| std.debug.print(" {s}", .{g.edges[e].label});
    const st = lab.state;
    std.debug.print(
        "\n  module: alive={} phase={s} step={d} batch={d} stage={s} made={d} stored={d}\n",
        .{
            lab.alive,
            @tagName(st.phase),
            st.step,
            st.batch,
            @tagName(st.stage),
            st.made,
            st.stored,
        },
    );
    if (at > 0) {
        const node = g.nodes[g.edges[path[at - 1]].to];
        std.debug.print(
            "  model:  phase={s} next={s} sp={s} stage={s} made={s} stored={s}\n",
            .{
                node.get("phase"),
                node.get("next"),
                node.get("sp"),
                node.get("stage"),
                node.get("made"),
                node.get("stored"),
            },
        );
    }
    return error.Mismatch;
}

/// The shortest path from the initial state to `target`, written into `out`.
fn pathInto(
    g: graph.Graph,
    out: *std.ArrayList(usize),
    arena: std.mem.Allocator,
    target: usize,
) !void {
    out.clearRetainingCapacity();
    var at = target;
    while (g.parent[at]) |e| : (at = g.edges[e].from) try out.append(arena, e);
    if (!g.nodes[at].initial) return error.Unreachable;
    std.mem.reverse(usize, out.items);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("usage: journal_lab <graph.dot>\n", .{});
        std.process.exit(2);
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(2 << 30));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1) return error.OneInitialState;
    if (graph.tupleLen(g.nodes[g.initials[0]].get("input")) != s) return error.NotTurnKinds;

    var max_yields: u32 = 0;
    for (g.nodes) |n| max_yields = @max(max_yields, n.int("yields"));

    // Only the step that starts the cell watches it.
    const cell_step: u32 = for (g.nodes) |n| {
        const phases = n.get("sp");
        const at = for (0..s) |k| {
            if (std.mem.eql(u8, graph.element(phases, k), "watch")) break k;
        } else continue;
        break @intCast(at);
    } else 0;

    // Only an eager model call acts with no record stored.
    const eager = for (g.nodes) |n| {
        const acts = std.mem.eql(u8, graph.element(n.get("sp"), 0), "act");
        if (acts and tupleInt(n.get("bar"), 0) == 0) break true;
    } else false;

    const walk: Walk = .{ .eager = eager, .max_yields = max_yields, .cell_step = cell_step };

    // Every edge, by the shortest path to its source.
    var walked: usize = 0;
    var path: std.ArrayList(usize) = .empty;
    for (g.edges, 0..) |edge, e| {
        try pathInto(g, &path, arena, edge.from);
        try path.append(arena, e);
        replay(g, path.items, walk) catch std.process.exit(1);
        walked += 1;
    }

    // Seeded random walks, preferring edges taken less often.
    var rng: std.Random.DefaultPrng = .init(20261118);
    const random = rng.random();
    const taken = try arena.alloc(u32, g.edges.len);
    @memset(taken, 0);
    var walks: usize = 0;
    while (walks < 1000) : (walks += 1) {
        path.clearRetainingCapacity();
        var at = g.initials[0];
        for (0..60) |_| {
            const out = g.outgoing[at];
            if (out.len == 0) break;
            var total: f64 = 0;
            for (out) |e| total += 1.0 / @as(f64, @floatFromInt(1 + taken[e]));
            var pick = random.float(f64) * total;
            const chosen = for (out) |e| {
                pick -= 1.0 / @as(f64, @floatFromInt(1 + taken[e]));
                if (pick <= 0) break e;
            } else out[out.len - 1];
            taken[chosen] += 1;
            try path.append(arena, chosen);
            at = g.edges[chosen].to;
        }
        replay(g, path.items, walk) catch std.process.exit(1);
    }
    std.debug.print(
        "conformance: {d} states, {d} edges walked, {d} random walks of up to 60 steps\n",
        .{ g.nodes.len, walked, walks },
    );
}
