//! Differential test of `src/core/compaction.zig` against the executable model in
//! `specs/005-compaction/lean/Compaction.lean`, whose laws hold for every history and every run.
//!
//! Usage: compaction_model_lab LEAN Compaction.lean
//!
//! The cases are the threshold of 47 windows and 12 limits under each rule, `pack` at every cut of
//! a history of up to 12 messages, and 5,000 seeded runs of a session. A run draws each event from
//! those the core accepts in its phase, a late answer or a resumed turn's choice included, and
//! compares the whole state and the plan after each. It draws thresholds and estimates from small
//! numbers and from all of `u64`, so runs meet a due compaction, both sides of each bound, and the
//! saturating sums. The lab requires every kind of plan and a commit of every mode.
const std = @import("std");
const compaction = @import("compaction");
const lean = @import("lean");
const assert = std.debug.assert;

const max = std.math.maxInt(u64);

const Lines = struct { cases: *std.Io.Writer, expected: *std.Io.Writer };

/// What the runs reached.
const Seen = struct {
    plans: std.EnumSet(std.meta.Tag(compaction.Plan)) = .empty,
    commits: std.EnumSet(compaction.Mode) = .empty,
};

fn bit(b: bool) u8 {
    return if (b) '1' else '0';
}

fn optional(w: *std.Io.Writer, n: ?u64) !void {
    if (n) |v| try w.print("{d}", .{v}) else try w.writeByte('-');
}

fn writeEvent(w: *std.Io.Writer, event: compaction.Event) !void {
    try w.print(" {t}", .{event});
    switch (event) {
        .prompt, .result => |tokens| try w.print(":{d}", .{tokens}),
        .reply => |r| try w.print(":{d}:{d}:{c}", .{ r.calls, r.tokens, bit(r.message) }),
        .appended => |a| try w.print(":{d}:{d}", .{ a.messages, a.tokens }),
        .boundary => |b| try w.print(":{d}:{d}:{t}", .{ b.steers, b.tokens, b.logged }),
        .summarized => |s| {
            try w.print(":{d}:{d}:{d}:{d}", .{ s.tokens, s.summary, s.replaced, s.held });
        },
        .switched => |foreign| try w.print(":{c}", .{bit(foreign)}),
        .overflow, .failed, .cancelled, .compact, .end, .stored => {},
    }
}

fn writeState(w: *std.Io.Writer, s: compaction.State) !void {
    try w.print("{t},{t},{t},{c}{c}{c}{c},{d},{d},{d},{d},", .{
        s.phase,          s.mode,         s.asking, bit(s.summary), bit(s.fresh),
        bit(s.recovered), bit(s.foreign), s.open,   s.held,         s.rapid,
        s.rounds,
    });
    try w.print("{d},{d},{d},{d},{d},{d},", .{
        s.len, s.anchor, s.cut, s.made, s.stored, s.estimate,
    });
}

/// Steps the core and writes the event and the answer in the model's form.
fn step(lines: Lines, seen: *Seen, state: *compaction.State, event: compaction.Event) !void {
    const plan = compaction.step(state, event);
    seen.plans.insert(plan);
    if (plan == .commit) seen.commits.insert(state.mode);
    try writeEvent(lines.cases, event);
    const w = lines.expected;
    try writeState(w, state.*);
    switch (plan) {
        .none, .local, .fail, .busy => try w.print("{t} ", .{plan}),
        .call, .discard => |steers| try w.print("{t}:{d} ", .{ plan, steers }),
        .compact => |s| {
            try w.print("compact:{d}:{t}:{t}:{d} ", .{ s.cut, s.mode, s.asking, s.steers });
        },
        .commit => |c| try w.print("commit:{d}:{d}:{c} ", .{ c.cut, c.steers, bit(c.block) }),
    }
}

/// The engine writes both between steps.
fn settings(lines: Lines, state: *compaction.State, threshold: ?u64, provider: bool) !void {
    state.threshold = threshold;
    state.provider = provider;
    try lines.cases.writeAll(" settings:");
    try optional(lines.cases, threshold);
    try lines.cases.print(":{c}", .{bit(provider)});
    try writeState(lines.expected, state.*);
    try lines.expected.writeAll("none ");
}

fn thresholds(lines: Lines) !void {
    const edges = [_]u64{ 1, 9, 10, 11, 99, 100, 101, 32_999, 33_000, 33_001, 200_000, max };
    const limits = [_]?u64{ null, 0, 1, 9, 10, 90, 100, 32_999, 33_001, 180_000, 180_001, max };
    for (0..47) |i| {
        // Past the edges, windows whose remainders by 10 and by 100 differ.
        const window: u64 = if (i < edges.len) edges[i] else 100_000 + 7 * i;
        for (limits) |limit| for (std.enums.values(compaction.Rule)) |rule| {
            const names = [_][]const u8{ "claude", "codex", "generic" };
            try lines.cases.print("T {d} ", .{window});
            try optional(lines.cases, limit);
            try lines.cases.print(" {s}\n", .{names[@backingInt(rule)]});
            try lines.expected.print("{d}\n", .{compaction.threshold(window, limit, rule)});
        };
    }
}

fn packs(lines: Lines) !void {
    for (1..13) |len| for (1..len + 1) |cut| {
        var history: [12]u8 = undefined;
        for (history[0..len], 0..) |*m, i| m.* = @intCast('a' + i);
        try lines.cases.print("P {d}", .{cut});
        for (history[0..len]) |m| try lines.cases.print(" {c}", .{m});
        try lines.cases.writeByte('\n');
        for (compaction.pack(u8, history[0..len], @intCast(cut), 'S'), 0..) |m, i| {
            if (i > 0) try lines.expected.writeByte(' ');
            try lines.expected.writeByte(m);
        }
        try lines.expected.writeByte('\n');
    };
}

fn drawTokens(random: std.Random) u64 {
    return switch (random.uintLessThan(u32, 24)) {
        0 => random.int(u64),
        1 => max,
        else => random.uintAtMost(u64, 12),
    };
}

fn drawSummary(random: std.Random) compaction.Summary {
    const replaced = random.uintAtMost(u64, 6);
    // Two of three summaries shrink, and the others are as large or larger.
    const summary = switch (random.uintLessThan(u32, 6)) {
        0 => replaced,
        1 => replaced + 1,
        else => replaced -| 1,
    };
    return .{
        .tokens = drawTokens(random),
        .summary = summary,
        .replaced = replaced,
        .held = random.uintAtMost(u64, 3),
    };
}

fn drawBoundary(random: std.Random, s: compaction.State) compaction.Boundary {
    const floor = @intFromBool(s.summary and !s.foreign);
    const logged: compaction.Logged = switch (random.uintLessThan(u32, 12)) {
        0 => .call,
        // The log holds a summary only where one could start.
        1 => if (s.anchor > floor) .compact else .none,
        else => .none,
    };
    const steers = random.uintLessThan(u8, 3);
    return .{ .steers = steers, .tokens = drawTokens(random), .logged = logged };
}

/// An event that the core accepts in `s`: mostly the next one, and at times one it ignores.
fn draw(random: std.Random, s: compaction.State) compaction.Event {
    switch (random.uintLessThan(u32, 24)) {
        0 => return .{ .summarized = drawSummary(random) },
        1 => return .cancelled,
        2 => return .failed,
        3 => return .compact,
        4 => return .{ .boundary = drawBoundary(random, s) },
        else => {},
    }
    if (s.stored < s.made and random.uintLessThan(u32, 8) != 0) return .stored;
    switch (s.phase) {
        .idle => return switch (random.uintLessThan(u32, 6)) {
            0 => .compact,
            1 => .{ .switched = s.summary and random.boolean() },
            else => .{ .prompt = drawTokens(random) },
        },
        .tools => {
            if (random.uintLessThan(u32, 24) == 0) return .end;
            if (s.open > 0) return .{ .result = drawTokens(random) };
            return switch (random.uintLessThan(u32, 6)) {
                0 => .{ .appended = .{
                    .messages = random.uintLessThan(u8, 3),
                    .tokens = drawTokens(random),
                } },
                else => .{ .boundary = drawBoundary(random, s) },
            };
        },
        .call => {
            const picked = random.uintLessThan(u32, 16);
            if (picked == 0) return .end;
            if (picked < 4) return .overflow;
            // A reply waits for the store.
            if (s.stored < s.made) return .stored;
            const calls = random.uintLessThan(u8, 4);
            const message = calls > 0 or random.uintLessThan(u32, 4) != 0;
            return .{ .reply = .{
                .calls = calls,
                .tokens = drawTokens(random),
                .message = message,
            } };
        },
        .compacting => return switch (random.uintLessThan(u32, 5)) {
            0 => .failed,
            else => .{ .summarized = drawSummary(random) },
        },
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    const lines: Lines = .{ .cases = &cases.writer, .expected = &expected.writer };
    try thresholds(lines);
    try packs(lines);

    var rng: std.Random.DefaultPrng = .init(20261225);
    const random = rng.random();
    var seen: Seen = .{};
    for (0..5_000) |_| {
        try lines.cases.writeByte('S');
        var state: compaction.State = .{};
        const limit: ?u64 = switch (random.uintLessThan(u32, 8)) {
            0 => null,
            1 => max,
            else => random.uintAtMost(u64, 10),
        };
        try settings(lines, &state, limit, random.boolean());
        for (0..80) |_| {
            if (random.uintLessThan(u32, 64) == 0)
                try settings(lines, &state, random.uintAtMost(u64, 12), random.boolean());
            try step(lines, &seen, &state, draw(random, state));
        }
        try lines.cases.writeByte('\n');
        try lines.expected.writeByte('\n');
    }
    assert(seen.plans.eql(.full));
    assert(seen.commits.eql(.full));
    try model.compare(arena, init.io, .{
        .cases = cases.written(),
        .expected = expected.written(),
    });
}
