//! Differential test of `src/core/sse.zig` against the executable model in
//! `specs/018-streams/lean/Sse.lean`, whose laws hold for every input and division.
//!
//! Usage: sse_model_lab LEAN Sse.lean
//!
//! The cases are every sequence of at most 4 of the 11 tokens below, cut once at a place that
//! moves with the case, and 4,000 seeded streams of up to 40 tokens in chunks of 1 to 24 bytes. A
//! buffer of 24 to 400 bytes makes some of them overflow.
const std = @import("std");
const sse = @import("sse");
const lean = @import("lean");

const tokens = [_][]const u8{
    "data", "event", ":", " ", "\n", "\r", "x", "\xef\xbb\xbf", "\xef", ": c", "",
};

const Lines = struct { cases: *std.Io.Writer, expected: *std.Io.Writer };

/// Pushes each chunk and takes every event, as the engine does.
const Host = struct {
    lines: Lines,
    framer: sse.Framer,
    ended: bool = false,

    fn init(lines: Lines, buffer: []u8) !Host {
        try lines.cases.print("{d}", .{buffer.len});
        return .{ .lines = lines, .framer = .init(buffer) };
    }

    fn feed(host: *Host, chunk: []const u8) !void {
        if (host.ended) return;
        const w = host.lines.expected;
        if (chunk.len == 0)
            try host.lines.cases.writeAll(" -")
        else
            try host.lines.cases.print(" {x}", .{chunk});
        host.framer.push(chunk) catch {
            host.ended = true;
            return w.writeAll("full");
        };
        while (true) {
            const event = host.framer.next() catch {
                host.ended = true;
                return w.writeAll("large;");
            } orelse break;
            try w.print("{x}:{x};", .{ event.name, event.data });
        }
        try w.print("{d}{d}{d} ", .{
            @intFromBool(host.framer.first),
            @intFromBool(host.framer.skip_lf),
            host.framer.end - host.framer.start,
        });
    }

    fn end(host: *Host) !void {
        try host.lines.cases.writeByte('\n');
        try host.lines.expected.writeByte('\n');
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    const lines: Lines = .{ .cases = &cases.writer, .expected = &expected.writer };
    var buffer: [400]u8 = undefined;

    var count: u32 = 0;
    for (tokens) |a| for (tokens) |b| for (tokens) |c| for (tokens) |d| {
        const text = try std.mem.concat(arena, u8, &.{ a, b, c, d, "\n\ndata:z\r\n\r" });
        var host: Host = try .init(lines, buffer[0..64]);
        const cut = count % (text.len + 1);
        try host.feed(text[0..cut]);
        try host.feed(text[cut..]);
        try host.end();
        count += 1;
    };

    var rng: std.Random.DefaultPrng = .init(20261225);
    const random = rng.random();
    const long = "event:" ++ @as([64]u8, @splat('n'));
    for (0..4000) |_| {
        var text: std.ArrayList(u8) = .empty;
        if (random.uintLessThan(u32, 4) == 0) try text.appendSlice(arena, "\xef\xbb\xbf");
        for (0..random.uintAtMost(u32, 40)) |_| switch (random.uintLessThan(u32, 8)) {
            // Lines with a field, so most streams hold events.
            0, 1 => try text.print(arena, "data: {d}\n", .{random.int(u16)}),
            2 => try text.appendSlice(arena, "event: e\r\n"),
            3 => try text.appendSlice(arena, "\r\n"),
            // A name of exactly 64 bytes, and one past the bound.
            4 => if (random.uintLessThan(u32, 8) == 0) {
                try text.appendSlice(arena, long);
                if (random.boolean()) try text.append(arena, 'n');
                try text.append(arena, '\r');
            },
            else => try text.appendSlice(arena, tokens[random.uintLessThan(u32, tokens.len)]),
        };
        const size: u32 = if (random.boolean()) 400 else random.intRangeAtMost(u32, 24, 160);
        var host: Host = try .init(lines, buffer[0..size]);
        var rest: []const u8 = text.items;
        while (rest.len > 0) {
            const n = @min(random.intRangeAtMost(u32, 1, 24), rest.len);
            try host.feed(rest[0..n]);
            rest = rest[n..];
        }
        try host.end();
    }
    try model.compare(arena, init.io, .{ .cases = cases.written(), .expected = expected.written() });
}
