//! Differential test of `src/core/journal.zig` against the executable model in
//! `specs/006-journal/lean/Journal.lean`, whose laws hold for every turn and every crash.
//!
//! Usage: journal_model_lab LEAN Journal.lean
//!
//! A case is one turn: its events, and crashes that keep every stored record and maybe some that
//! were not yet stored. The cases are every sequence of 6 moves on a short turn under the
//! smallest limits, and 3,000 seeded turns of up to 120 moves with other limits. Each turn's log
//! then goes to `fold` cut, with a record moved, repeated, dropped, or changed. A move that `step`
//! asserts cannot happen is left out.
const std = @import("std");
const journal = @import("journal");
const lean = @import("lean");

const max_slots = 5;
const max_nests = 3;
const max_records = 512;

const Lines = struct { cases: *std.Io.Writer, expected: *std.Io.Writer };

const Move = union(enum) {
    event: journal.Event,
    crash: struct { kept: u32, eager: bool },
};

/// What the turn asks for at each step, so a restart presents the same steps again.
const Script = struct {
    kinds: [64]journal.Kind,
    joins: [64]bool,
    inputs: [64]u8,

    fn begin(s: *const Script, step: u32) journal.Begin {
        const k = step % 64;
        return .{ .kind = s.kinds[k], .input = s.inputs[k], .joins = s.joins[k] };
    }
};

const Turn = struct {
    state: journal.State,
    slots: [max_slots]journal.Slot = @splat(.{}),
    nests: [max_nests]journal.Nest = @splat(.{}),
    cap: u32,
    nest_cap: u32,
    /// Every record this process holds, the stored ones first, and the log it opened.
    made: [max_records]journal.Record = undefined,
    log: [max_records]journal.Record = undefined,

    fn init(t: *Turn, cap: u32, nest_cap: u32, eager: bool) void {
        t.* = .{ .state = undefined, .cap = cap, .nest_cap = nest_cap };
        t.state = .{ .slots = t.slots[0..cap], .nests = t.nests[0..nest_cap], .eager = eager };
    }

    fn copy(t: *Turn, from: *const Turn) void {
        t.* = from.*;
        t.state.slots = t.slots[0..t.cap];
        t.state.nests = t.nests[0..t.nest_cap];
        t.state.log = t.log[0..from.state.log.len];
    }

    fn records(t: *const Turn) []const journal.Record {
        return t.made[0..t.state.made];
    }

    /// Whether `step` takes the move, as its assertions say.
    fn valid(t: *const Turn, move: Move) bool {
        const s = &t.state;
        const steps = s.phase == .running and s.stage == .steps;
        const event = switch (move) {
            .crash => |c| return c.kept >= s.stored and c.kept <= s.made,
            .event => |e| e,
        };
        if (s.made + 2 >= max_records) return false;
        return switch (event) {
            .begin => |b| journal.mayBegin(s, b.joins),
            .result => |k| steps and t.acts(k),
            .finish => journal.mayFinish(s),
            .skip => steps and s.cut == 0,
            .stored => s.stored < s.made,
            .pump => true,
            .ended => s.phase == .running and s.stage == .close and s.stored == s.made,
            .nest => |n| journal.mayNest(s, n.step) != null and n.slot < s.nests.len and
                s.nests[n.slot].phase == .done,
            .nest_result => |i| steps and s.cut == 0 and i < s.nests.len and
                s.nests[i].phase == .act and s.stored >= s.nests[i].barrier,
            .nest_cancel => |i| steps and s.cut == 0 and i < s.nests.len and
                s.nests[i].phase != .done,
            .recover => steps,
            .cancel => s.phase == .running and s.made > 0,
            .yield => |y| steps and t.acts(y.step) and s.slots[y.step - s.batch].kind.call(),
        };
    }

    fn acts(t: *const Turn, k: u32) bool {
        const s = &t.state;
        if (k < s.batch or k >= s.step) return false;
        const slot = s.slots[k - s.batch];
        return slot.phase == .act and s.stored >= slot.barrier;
    }

    fn apply(t: *Turn, lines: Lines, move: Move) !void {
        std.debug.assert(t.valid(move));
        try writeMove(lines.cases, move);
        const w = lines.expected;
        switch (move) {
            .event => |event| {
                const at = t.state.made;
                const plan = journal.step(&t.state, event);
                switch (plan) {
                    .append, .interrupted => |r| t.made[at] = r,
                    else => std.debug.assert(t.state.made == at),
                }
                try writePlan(w, plan);
            },
            .crash => |c| {
                @memcpy(t.log[0..c.kept], t.made[0..c.kept]);
                const log = t.log[0..c.kept];
                const folded = journal.fold(log, t.slots[0..t.cap], t.nests[0..t.nest_cap]);
                // The core reads each start of a log it wrote.
                t.state = folded.state;
                t.state.eager = c.eager;
                try w.writeAll("crash");
            },
        }
        try writeState(w, &t.state);
        try w.writeByte(' ');
    }
};

fn letter(kind: journal.Kind) u8 {
    return switch (kind) {
        .model => 'm',
        .external => 'e',
        .safe => 's',
        .compact => 'c',
        .nested => 'n',
    };
}

fn writeRecord(w: *std.Io.Writer, r: journal.Record) !void {
    const t: u8 = switch (r.type) {
        .intent => 'i',
        .result => 'r',
        .interrupted => 'x',
        .finished => 'f',
        .cancelling => 'c',
    };
    try w.print("{c}{c}{d},{d},{d}", .{ t, letter(r.kind), r.step, r.input, r.offset });
}

fn writeMove(w: *std.Io.Writer, move: Move) !void {
    switch (move) {
        .crash => |c| try w.print(" K{d},{d}", .{ c.kept, @intFromBool(c.eager) }),
        .event => |event| switch (event) {
            .begin => |b| {
                const joins: u8 = if (b.joins) 'j' else 'b';
                try w.print(" {c}{c}{d}", .{ joins, letter(b.kind), b.input });
            },
            .result => |k| try w.print(" r{d}", .{k}),
            .finish => try w.writeAll(" f"),
            .skip => try w.writeAll(" k"),
            .stored => try w.writeAll(" s"),
            .pump => try w.writeAll(" p"),
            .ended => try w.writeAll(" e"),
            .nest => |n| try w.print(" n{d},{d}", .{ n.slot, n.step }),
            .nest_result => |i| try w.print(" o{d}", .{i}),
            .nest_cancel => |i| try w.print(" x{d}", .{i}),
            .recover => try w.writeAll(" v"),
            .cancel => try w.writeAll(" c"),
            .yield => |y| try w.print(" y{d},{d}", .{ y.step, @intFromBool(y.quiet) }),
        },
    }
}

fn writePlan(w: *std.Io.Writer, plan: journal.Plan) !void {
    try w.print("{t}", .{plan});
    switch (plan) {
        .append, .interrupted => |r| {
            try w.writeByte(':');
            try writeRecord(w, r);
        },
        .replay => |r| {
            try w.writeByte(':');
            try writeRecord(w, r.record);
        },
        .run => |k| try w.print(":{d}", .{k}),
        .run_nested => |i| try w.print(":{d}", .{i}),
        else => {},
    }
}

fn phaseLetter(phase: journal.StepPhase) u8 {
    return switch (phase) {
        .wait => 'w',
        .act => 'a',
        .done => 'd',
    };
}

fn writeState(w: *std.Io.Writer, s: *const journal.State) !void {
    try w.print("|{t}{d}{d}{d}|{d},{d},{d},{d},{d},{d}|", .{
        s.phase,
        @intFromBool(s.stage == .close),
        @intFromBool(s.replied),
        @intFromBool(s.cancelling),
        s.step,
        s.batch,
        s.made,
        s.stored,
        s.nested,
        s.cut,
    });
    for (s.slots[0 .. s.step - s.batch], 0..) |x, i| try w.print("{s}{c}{c}{d},{d}", .{
        if (i == 0) "" else ";",
        letter(x.kind),
        phaseLetter(x.phase),
        x.barrier,
        x.input,
    });
    try w.writeByte('|');
    for (s.nests, 0..) |n, i| try w.print("{s}{c}{d},{d},{d}", .{
        if (i == 0) "" else ";",
        phaseLetter(n.phase),
        n.barrier,
        n.ordinal,
        n.step,
    });
    try w.print("|{d}{d}{d}", .{
        @intFromBool(journal.mayBegin(s, false)),
        @intFromBool(journal.mayBegin(s, true)),
        @intFromBool(journal.mayFinish(s)),
    });
    const slot = if (s.step == 0) null else journal.mayNest(s, s.step - 1);
    if (slot) |i| try w.print("{d}", .{i}) else try w.writeByte('-');
}

/// Reads `log` with `fold`, where a refusal of either kind reads as one.
fn readLog(lines: Lines, log: []const journal.Record, cap: u32, nest_cap: u32) !bool {
    var slots: [max_slots]journal.Slot = undefined;
    var nests: [max_nests]journal.Nest = undefined;
    try lines.cases.print("f {d} {d}", .{ cap, nest_cap });
    for (log) |r| {
        try lines.cases.writeByte(' ');
        try writeRecord(lines.cases, r);
    }
    try lines.cases.writeByte('\n');
    const folded = journal.fold(log, slots[0..cap], nests[0..nest_cap]);
    if (folded == .state)
        try writeState(lines.expected, &folded.state)
    else
        try lines.expected.writeAll("refused");
    try lines.expected.writeByte('\n');
    return folded == .state;
}

/// The moves of one enumerated case.
const enumerated = 5;

/// Every sequence of `enumerated` moves on a turn of a model call and two tool calls that share a
/// batch.
fn enumerate(lines: Lines, eager: bool) !void {
    const script: Script = .{
        .kinds = @splat(.safe),
        .joins = @splat(true),
        .inputs = @splat(1),
    };
    const Frame = struct { turn: Turn, next: u8 };
    var frames: [enumerated + 1]Frame = undefined;
    frames[0].turn.init(2, 1, eager);
    frames[0].next = 0;
    // The first step is a model call that replied, so the moves meet the batch, its cell and a
    // crash.
    var moves: [enumerated]Move = undefined;
    var depth: u32 = 0;
    var void_line: std.Io.Writer.Discarding = .init(&.{});
    const silent: Lines = .{ .cases = &void_line.writer, .expected = &void_line.writer };
    const opening = [_]journal.Event{
        .{ .begin = .{ .kind = .model, .input = 1 } },
        .stored,
        .{ .result = 0 },
    };
    // An eager call acts at the pump, before its intent is stored.
    if (eager) {
        const first = [_]journal.Event{ opening[0], .pump, opening[2] };
        for (first) |e| try frames[0].turn.apply(silent, .{ .event = e });
    } else for (opening) |e| try frames[0].turn.apply(silent, .{ .event = e });
    while (true) {
        const f = &frames[depth];
        const move = if (depth < enumerated) choice(&f.turn, &script, f.next) else null;
        if (move) |m| {
            f.next += 1;
            if (!f.turn.valid(m)) continue;
            moves[depth] = m;
            frames[depth + 1].turn.copy(&f.turn);
            try frames[depth + 1].turn.apply(silent, m);
            frames[depth + 1].next = 0;
            depth += 1;
            if (depth < enumerated) continue;
            // Only whole sequences are cases: each shorter one starts another.
            try lines.cases.print("t 2 1 {d}", .{@intFromBool(eager)});
            var turn: Turn = undefined;
            turn.init(2, 1, eager);
            for (opening, 0..) |e, i| {
                const event: journal.Event = if (eager and i == 1) .pump else e;
                try turn.apply(lines, .{ .event = event });
            }
            for (moves) |x| try turn.apply(lines, x);
            try lines.cases.writeByte('\n');
            try lines.expected.writeByte('\n');
            depth -= 1;
        } else {
            if (depth == 0) return;
            depth -= 1;
        }
    }
}

fn choice(turn: *const Turn, script: *const Script, n: u8) ?Move {
    const s = &turn.state;
    return switch (n) {
        0 => .{ .event = .{ .begin = .{
            .kind = if (s.step == 0) .model else script.kinds[0],
            .input = 1,
            .joins = s.step > 1,
        } } },
        1 => .{ .event = .{ .result = s.batch } },
        2 => .{ .event = .{ .result = s.batch + 1 } },
        3 => .{ .event = .finish },
        4 => .{ .event = .stored },
        5 => .{ .event = .{ .nest = .{ .slot = 0, .step = s.step -| 1 } } },
        6 => .{ .event = .{ .nest_result = 0 } },
        7 => .{ .event = .{ .nest_cancel = 0 } },
        8 => .{ .event = .recover },
        9 => .{ .event = .cancel },
        10 => .{ .event = .skip },
        11 => .{ .crash = .{ .kept = s.stored, .eager = false } },
        12 => .{ .crash = .{ .kept = s.made, .eager = false } },
        else => null,
    };
}

const Run = struct {
    random: std.Random,
    script: Script,

    fn below(r: *Run, n: u32) u32 {
        return r.random.uintLessThan(u32, n);
    }

    fn move(r: *Run, t: *const Turn) Move {
        const s = &t.state;
        const step = s.batch + r.below(@max(1, s.step - s.batch));
        const slot: u16 = @intCast(r.below(@max(1, t.nest_cap)));
        // A yield needs a call that may act, so one that may meets a yield more often.
        if (t.acts(step) and s.slots[step - s.batch].kind.call() and r.below(4) == 0)
            return .{ .event = .{ .yield = .{ .step = step, .quiet = r.below(4) != 0 } } };
        return switch (r.below(40)) {
            0...9 => begin: {
                var b = r.script.begin(s.step);
                if (r.below(60) == 0) b.input += 1;
                if (r.below(120) == 0) b.kind = .external;
                if (r.below(60) == 0) b.joins = !b.joins;
                break :begin .{ .event = .{ .begin = b } };
            },
            10...15 => .{ .event = .{ .result = step } },
            16...25 => .{ .event = .stored },
            26 => .{ .event = .pump },
            27 => .{ .event = if (r.below(2) == 0) .skip else .pump },
            28, 29 => .{ .event = .{ .nest = .{
                .slot = slot,
                .step = r.below(@max(1, s.step)),
            } } },
            30, 31 => .{ .event = .{ .nest_result = slot } },
            32 => .{ .event = .{ .nest_cancel = slot } },
            33 => .{ .event = .recover },
            34, 35 => .{ .event = if (r.below(8) == 0) .finish else .stored },
            36 => .{ .event = if (r.below(4) == 0) .cancel else .stored },
            37 => .{ .event = .ended },
            else => .{ .crash = .{
                .kept = s.stored + r.below(s.made - s.stored + 1),
                .eager = r.below(4) == 0,
            } },
        };
    }
};

const Seen = struct {
    crashes: u32 = 0,
    recovered: u32 = 0,
    skipped: u32 = 0,
    interrupted: u32 = 0,
    refused: u32 = 0,
    yielded: u32 = 0,
    finished: u32 = 0,
    cancelled: u32 = 0,
    good_logs: u32 = 0,
    bad_logs: u32 = 0,
};

fn turnOf(lines: Lines, r: *Run, seen: *Seen) !void {
    var turn: Turn = undefined;
    const cap = 1 + r.below(max_slots);
    const nest_cap = r.below(max_nests + 1);
    const eager = r.below(4) == 0;
    turn.init(cap, nest_cap, eager);
    try lines.cases.print("t {d} {d} {d}", .{ cap, nest_cap, @intFromBool(eager) });
    for (0..80) |_| {
        // A few tries for a move that `step` takes, so most of a run's moves count.
        const move = for (0..8) |_| {
            const m = r.move(&turn);
            if (turn.valid(m)) break m;
        } else continue;
        const before = turn.state.phase;
        const step = turn.state.step;
        try turn.apply(lines, move);
        if (before == .running) switch (turn.state.phase) {
            .running => {},
            .finished => seen.finished += 1,
            .refused => seen.refused += 1,
            .yielded => seen.yielded += 1,
        };
        seen.crashes += @intFromBool(move == .crash);
        // A skip past steps that the log holds, not one with nothing left.
        const skips = move == .event and move.event == .skip;
        seen.skipped += @intFromBool(skips and turn.state.step > step);
        seen.recovered += @intFromBool(move == .event and move.event == .recover);
    }
    try lines.cases.writeByte('\n');
    try lines.expected.writeByte('\n');
    for (turn.records()) |x| seen.interrupted += @intFromBool(x.type == .interrupted);
    seen.cancelled += @intFromBool(turn.state.cancelling);

    for (0..4) |_| {
        var log: [max_records + 1]journal.Record = undefined;
        const made = turn.records();
        var len: u32 = @min(r.below(turn.state.made + 1), 40);
        @memcpy(log[0..len], made[0..len]);
        if (len > 0) len = damage(r, log[0 .. len + 1], made);
        // Another process may offer other limits.
        const ok = try readLog(lines, log[0..len], 1 + r.below(max_slots), r.below(max_nests + 1));
        seen.good_logs += @intFromBool(ok);
        seen.bad_logs += @intFromBool(!ok);
    }
}

/// Changes `log`, whose last place is free, and returns its new length.
fn damage(r: *Run, log: []journal.Record, made: []const journal.Record) u32 {
    const len: u32 = @intCast(log.len - 1);
    const at = r.below(len);
    switch (r.below(8)) {
        0, 1 => return len,
        2 => std.mem.swap(journal.Record, &log[at], &log[r.below(len)]),
        3 => {
            log[len] = made[r.below(@intCast(made.len))];
            return len + 1;
        },
        4 => {
            std.mem.copyForwards(journal.Record, log[at .. len - 1], log[at + 1 .. len]);
            return len - 1;
        },
        5 => log[at].type = r.random.enumValue(journal.Type),
        6 => log[at].offset = @intCast(r.below(3)),
        else => switch (r.below(3)) {
            0 => log[at].kind = r.random.enumValue(journal.Kind),
            1 => log[at].step = (log[at].step + r.below(3)) -| 1,
            else => log[at].input = r.below(3),
        },
    }
    return len;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    const lines: Lines = .{ .cases = &cases.writer, .expected = &expected.writer };

    try enumerate(lines, false);
    try enumerate(lines, true);

    var rng: std.Random.DefaultPrng = .init(20261225);
    var seen: Seen = .{};
    for (0..1500) |_| {
        var run: Run = .{ .random = rng.random(), .script = undefined };
        const script = &run.script;
        for (&script.kinds, &script.joins, &script.inputs, 0..) |*kind, *joins, *input, k| {
            kind.* = switch (run.below(6)) {
                0, 1 => .model,
                2, 3 => .external,
                4 => .safe,
                else => .compact,
            };
            input.* = @intCast(run.below(5));
            const tools = k > 0 and !kind.call() and !script.kinds[k - 1].call();
            joins.* = tools and run.random.boolean();
        }
        try turnOf(lines, &run, &seen);
    }
    // The runs reach each path often, or they do not test it.
    inline for (@typeInfo(Seen).@"struct".field_names) |name| {
        if (@field(seen, name) < 40)
            std.debug.panic("the runs reach {s} {d} times", .{ name, @field(seen, name) });
    }
    try model.compare(arena, init.io, .{
        .cases = cases.written(),
        .expected = expected.written(),
    });
}
