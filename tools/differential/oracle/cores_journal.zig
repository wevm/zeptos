//! The journal of `src/core/journal.zig` under a script of events, with crashes: each cuts the unstored
//! end of the log, may damage one record, and folds the rest into a new process.
const std = @import("std");
const journal = @import("core").journal;
const cores = @import("probe_cores.zig");

export fn probe_journal(ptr: ?[*]const u8, len: u32) ?*anyopaque {
    return cores.run(ptr, len, body);
}

fn body(arena: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) !void {
    var width: usize = @as(usize, s.below(4)) + 1;
    const nests: usize = s.below(4);
    var log: std.ArrayList(journal.Record) = .empty;
    var state = fresh(arena, width, nests);
    while (s.more()) {
        const kind = s.below(16);
        const pick = s.int(u8);
        const event: journal.Event = switch (kind) {
            0, 1 => begin: {
                var b: journal.Begin = .{ .kind = kindOf(pick % 4), .input = pick / 4 % 3, .joins = pick & 64 != 0 };
                // A resumed turn begins the steps of its log again, now and then with a change.
                if (kind == 0) for (state.log) |r| {
                    if (r.type == .intent and r.kind != .nested and r.step == state.step)
                        b = .{ .kind = r.kind, .input = r.input, .joins = r.offset > 0 };
                };
                if (!journal.mayBegin(&state, b.joins)) continue;
                state.eager = pick & 128 != 0;
                break :begin .{ .begin = b };
            },
            2 => .{ .result = nth(journal.Slot, &state, state.slots[0 .. state.step - state.batch], pick) orelse continue },
            3 => if (journal.mayFinish(&state)) .finish else continue,
            4 => if (runs(&state) and state.cut == 0) .skip else continue,
            5, 6 => if (state.stored < state.made) .stored else continue,
            7 => .pump,
            8 => if (state.phase == .running and state.stage == .close and state.stored == state.made) .ended else continue,
            9 => nest: {
                const step = pick % (state.step + 1);
                break :nest .{ .nest = .{ .slot = journal.mayNest(&state, step) orelse continue, .step = step } };
            },
            10 => if (state.cut == 0 and state.phase == .running)
                .{ .nest_result = @intCast(nth(journal.Nest, &state, state.nests, pick) orelse continue) }
            else
                continue,
            11 => cancel: {
                if (state.cut > 0 or state.phase != .running or nests == 0) continue;
                const slot: u16 = @intCast(pick % nests);
                if (state.nests[slot].phase == .done) continue;
                break :cancel .{ .nest_cancel = slot };
            },
            12 => .recover,
            13 => if (state.phase == .running) .cancel else continue,
            14 => yield: {
                if (!runs(&state)) continue;
                const step = nth(journal.Slot, &state, state.slots[0 .. state.step - state.batch], pick / 2) orelse continue;
                if (!state.slots[step - state.batch].kind.call()) continue;
                break :yield .{ .yield = .{ .step = step, .quiet = pick & 1 == 1 } };
            },
            else => {
                // The store holds every acknowledged record, and may hold more.
                log.shrinkRetainingCapacity(state.stored + pick % (state.made - state.stored + 1));
                if (s.below(8) == 0) width = @as(usize, s.below(4)) + 1;
                if (s.below(6) == 0 and log.items.len > 0) damage(s, log.items);
                const held = try arena.dupe(journal.Record, log.items);
                const slots = try arena.alloc(journal.Slot, width);
                const kept = try arena.alloc(journal.Nest, nests);
                switch (journal.fold(held, slots, kept)) {
                    .state => |folded| state = folded,
                    .corrupt => return w.writeAll("Refusal.Corrupt"),
                    .too_wide => return w.writeAll("Refusal.TooWide"),
                }
                try w.writeAll("crash ");
                try print(w, &state);
                continue;
            },
        };
        const plan = journal.step(&state, event);
        switch (plan) {
            .append, .interrupted => |r| {
                try log.append(arena, r);
                try w.writeAll(if (plan == .append) "Plan.Append { record: " else "Plan.Interrupted { record: ");
                try cores.show(w, r);
                try w.writeAll(" }");
            },
            .run => |k| try w.print("Plan.Run {{ step: {d} }}", .{k}),
            .run_nested => |slot| try w.print("Plan.RunNested {{ slot: {d} }}", .{slot}),
            .replay => |r| {
                try w.writeAll("Plan.Replay { record: ");
                try cores.show(w, r.record);
                try w.print(", at: {d} }}", .{r.at});
            },
            inline else => |_, tag| {
                try w.writeAll("Plan.");
                try cores.pascal(w, @tagName(tag));
            },
        }
        try w.writeAll(" ");
        try print(w, &state);
    }
}

fn fresh(arena: std.mem.Allocator, width: usize, nests: usize) journal.State {
    const kept = arena.alloc(journal.Nest, nests) catch @trap();
    @memset(kept, .{});
    return .{ .slots = arena.alloc(journal.Slot, width) catch @trap(), .nests = kept };
}

pub fn kindOf(n: u8) journal.Kind {
    return switch (n) {
        0 => .model,
        1 => .external,
        2 => .safe,
        3 => .compact,
        else => .nested,
    };
}

pub fn typeOf(n: u8) journal.Type {
    return switch (n) {
        0 => .intent,
        1 => .result,
        2 => .interrupted,
        3 => .finished,
        else => .cancelling,
    };
}

/// Changes one field of one record.
fn damage(s: *cores.Script, log: []journal.Record) void {
    const r = &log[s.int(u8) % log.len];
    const field = s.below(5);
    const value = s.below(5);
    switch (field) {
        0 => r.type = typeOf(value),
        1 => r.kind = kindOf(value),
        2 => r.offset = value,
        3 => r.step = value,
        else => r.input = value,
    }
}

fn runs(state: *const journal.State) bool {
    return state.phase == .running and state.stage == .steps;
}

/// The step or nest slot at `pick` among those that act and whose barrier is stored.
fn nth(comptime T: type, state: *const journal.State, items: []const T, pick: u32) ?u32 {
    if (T == journal.Slot and !runs(state)) return null;
    if (items.len == 0) return null;
    const at: u32 = @intCast(pick % items.len);
    if (items[at].phase != .act or items[at].barrier > state.stored) return null;
    return if (T == journal.Slot) state.batch + at else at;
}

fn print(w: *cores.Writer, s: *const journal.State) !void {
    try cores.show(w, s.phase);
    try cores.show(w, s.stage);
    try w.print(" {d} {d} {d} {d} {d} {d} ", .{ s.step, s.batch, s.made, s.stored, s.nested, s.cut });
    try cores.show(w, s.replied);
    try cores.show(w, s.cancelling);
    try cores.show(w, s.slots[0 .. s.step - s.batch]);
    try cores.show(w, s.nests);
    try w.print(" {} {} {}", .{ journal.mayBegin(s, false), journal.mayBegin(s, true), journal.mayFinish(s) });
    try w.writeAll("\n");
}

export fn probe_record(ptr: ?[*]const u8, len: u32) ?*anyopaque {
    return cores.run(ptr, len, recordBody);
}

/// The frame of a record, as `decodeRecord` and `encodeRecord` of `src/engine.zig` read and write it,
/// and the digest of a conversation, as its `conversationDigest` joins the segments.
fn recordBody(_: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) !void {
    const frame = s.text();
    const record: ?journal.Record = if (frame.len < 16) null else read: {
        break :read .{
            .input = std.mem.readInt(u64, frame[0..8], .little),
            .step = std.mem.readInt(u32, frame[8..12], .little),
            .type = std.enums.fromInt(journal.Type, frame[12]) orelse break :read null,
            .kind = std.enums.fromInt(journal.Kind, frame[13]) orelse break :read null,
            .offset = std.mem.readInt(u16, frame[14..16], .little),
        };
    };
    try cores.show(w, record);
    if (record) |r| {
        var out: [16]u8 = undefined;
        std.mem.writeInt(u64, out[0..8], r.input, .little);
        std.mem.writeInt(u32, out[8..12], r.step, .little);
        out[12] = @backingInt(r.type);
        out[13] = @backingInt(r.kind);
        std.mem.writeInt(u16, out[14..16], r.offset, .little);
        try w.writeAll(&out);
    }
    var joined: std.hash.Fnv1a_64 = .init();
    var plain: std.hash.Fnv1a_64 = .init();
    var count: u32 = 0;
    while (s.more()) : (count += 1) {
        const part = s.text();
        if (count > 0) joined.update(",");
        joined.update(part);
        plain.update(part);
        try w.print(" {d}", .{joined.final()});
    }
    try w.print(" {d}", .{plain.final()});
}
