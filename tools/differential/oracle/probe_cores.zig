//! The pure cores of the Zig engine behind test-only exports, the oracle of the differential calls in
//! `tools/differential/probe_cores.ts`. `tools/differential/probes/probe_cores*` writes the same texts from Blood.
//!
//! Each export takes one script of bytes and returns one text. A script for a core with a state holds
//! the state's settings, then events. Both sides read it with the same few functions, skip an event
//! whose precondition does not hold, and print the plan and the whole state after each event.
const std = @import("std");

const gpa = @import("wasm_heap").allocator(1 << 20);

pub const Writer = std.Io.Writer;

/// How a script ends early. `run` traps on each.
pub const Error = error{ Full, OutOfMemory, WriteFailed };

comptime {
    _ = @import("cores_turn.zig");
    _ = @import("cores_tools.zig");
    _ = @import("cores_queue.zig");
    _ = @import("cores_retry.zig");
    _ = @import("cores_classify.zig");
    _ = @import("cores_journal.zig");
    _ = @import("cores_compaction.zig");
    _ = @import("cores_hooks.zig");
    _ = @import("cores_cells.zig");
    _ = @import("cores_attachments.zig");
    _ = @import("cores_events.zig");
    _ = @import("cores_digest.zig");
    _ = @import("cores_price.zig");
    _ = @import("cores_catalog.zig");
}

const Result = struct { text: []u8 };

export fn probe_allocate(len: u32) ?[*]u8 {
    return (gpa.alloc(u8, len) catch return null).ptr;
}

export fn probe_free(ptr: ?[*]u8, len: u32) void {
    if (len > 0) gpa.free(ptr.?[0..len]);
}

export fn probe_result_ptr(r: *const Result) [*]const u8 {
    return r.text.ptr;
}

export fn probe_result_len(r: *const Result) u32 {
    return r.text.len;
}

export fn probe_result_free(r: *Result) void {
    gpa.free(r.text);
    gpa.destroy(r);
}

/// Runs `body` on the script at `ptr`, with an arena that lives as long as the call.
pub fn run(ptr: ?[*]const u8, len: u32, comptime body: fn (std.mem.Allocator, *Script, *Writer) Error!void) ?*Result {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var out: Writer.Allocating = .init(gpa);
    var script: Script = .{ .bytes = if (len == 0) "" else ptr.?[0..len] };
    body(arena.allocator(), &script, &out.writer) catch @trap();
    const r = gpa.create(Result) catch @trap();
    r.* = .{ .text = out.toOwnedSlice() catch @trap() };
    return r;
}

/// Reads a script. Past the end every number is 0 and every text is empty.
pub const Script = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn more(s: *const Script) bool {
        return s.at < s.bytes.len;
    }

    /// A little-endian number.
    pub fn int(s: *Script, comptime T: type) T {
        var n: u64 = 0;
        for (0..@sizeOf(T)) |i| {
            if (s.at < s.bytes.len) {
                n |= @as(u64, s.bytes[s.at]) << @intCast(8 * i);
                s.at += 1;
            }
        }
        return @intCast(n);
    }

    /// One byte, folded below `n`.
    pub fn below(s: *Script, n: u8) u8 {
        return s.int(u8) % n;
    }

    pub fn flag(s: *Script) bool {
        return s.int(u8) & 1 == 1;
    }

    /// A text after its `u32` length.
    pub fn text(s: *Script) []const u8 {
        const len = @min(s.int(u32), s.bytes.len - s.at);
        defer s.at += len;
        return s.bytes[s.at..][0..len];
    }

    /// A text that may be absent, after a flag.
    pub fn maybe(s: *Script) ?[]const u8 {
        return if (s.flag()) s.text() else null;
    }
};

/// Writes `value` as Blood's derived `Show` does.
pub fn show(w: *Writer, value: anytype) Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int, .comptime_int => try w.print("{d}", .{value}),
        .bool => try w.writeAll(if (value) "true" else "false"),
        .optional => if (value) |v| {
            try w.writeAll("Option.Some { value: ");
            try show(w, v);
            try w.writeAll(" }");
        } else try w.writeAll("Option.None"),
        .@"enum" => {
            try w.print("{s}.", .{comptime last(@typeName(T))});
            try pascal(w, @tagName(value));
        },
        .pointer, .array => {
            try w.writeAll("[");
            for (value, 0..) |v, i| {
                if (i > 0) try w.writeAll(", ");
                try show(w, v);
            }
            try w.writeAll("]");
        },
        .@"struct" => {
            try w.print("{s} {{", .{comptime last(@typeName(T))});
            inline for (comptime std.meta.fieldNames(T), 0..) |name, i| {
                try w.writeAll(if (i == 0) " " else ", ");
                try w.print("{s}: ", .{if (std.mem.eql(u8, name, "type")) "tag" else name});
                try show(w, @field(value, name));
            }
            try w.writeAll(" }");
        },
        else => @compileError("show: " ++ @typeName(T)),
    }
}

/// Writes a snake case name in Pascal case.
pub fn pascal(w: *Writer, name: []const u8) !void {
    var upper = true;
    for (name) |c| {
        if (c == '_') {
            upper = true;
            continue;
        }
        try w.writeByte(if (upper) std.ascii.toUpper(c) else c);
        upper = false;
    }
}

fn last(comptime name: []const u8) []const u8 {
    return name[if (std.mem.lastIndexOfScalar(u8, name, '.')) |i| i + 1 else 0..];
}
