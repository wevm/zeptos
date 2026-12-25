//! Server-sent events framing, push style: the host feeds bytes as they arrive and the engine
//! pulls whole events. Pure: no I/O and no allocation. The caller owns the buffer, sized at open.
//!
//! Follows the WHATWG event stream rules: lines end in CRLF, LF, or CR. A blank line ends an
//! event, and `data` lines join with LF. A leading space after the colon is dropped. Comments and
//! unknown fields are ignored, and a leading UTF-8 BOM is skipped. A limit is a typed error. The
//! host feeds this framer, since the engine does no I/O.
const std = @import("std");

pub const Event = struct {
    /// The `event` field, or "" when the event named none. Borrowed until the next call.
    name: []const u8,
    /// The joined `data` lines. Borrowed until the next call.
    data: []const u8,
};

pub const Error = error{EventTooLarge};

pub const Framer = struct {
    buffer: []u8,
    /// `buffer[start..end]` is unread input. Bytes before `start` belong to the last event. Both
    /// stay within `buffer.len`, which `init` bounds by `u32`.
    start: u32 = 0,
    end: u32 = 0,
    first: bool = true,
    /// The previous line ended in CR, so a leading LF belongs to it.
    skip_lf: bool = false,
    /// Event names are short protocol words; a longer one is a typed error, not a truncation.
    name: [max_name]u8 = undefined,

    pub const max_name = 64;

    pub fn init(buffer: []u8) Framer {
        std.debug.assert(buffer.len >= 2);
        std.debug.assert(buffer.len <= std.math.maxInt(u32));
        return .{ .buffer = buffer };
    }

    /// Appends input. Fails when unread input would exceed the buffer, a bound the caller chose.
    pub fn push(self: *Framer, bytes: []const u8) Error!void {
        self.compact();
        std.debug.assert(self.start == 0);
        if (bytes.len > self.buffer.len - self.end) return error.EventTooLarge;
        @memcpy(self.buffer[self.end..][0..bytes.len], bytes);
        // The check above keeps `end` within `buffer.len`.
        self.end += @intCast(bytes.len);
        std.debug.assert(self.end <= self.buffer.len);
    }

    /// Returns the next complete event, or null when more input is needed. Nothing is consumed
    /// until an event is complete, so a null leaves the framer ready for more input.
    pub fn next(self: *Framer) Error!?Event {
        if (self.first) {
            const head = self.buffer[self.start..self.end];
            if (head.len < 3 and std.mem.startsWith(u8, "\xef\xbb\xbf", head)) return null;
            self.first = false;
            if (std.mem.startsWith(u8, head, "\xef\xbb\xbf")) self.start += 3;
        }
        // Each pass either returns, consumes a data-less event, or stops for more input.
        while (true) {
            const before = self.start;
            if (try self.nextEvent()) |event| return event;
            if (self.start == before) return null;
        }
    }

    /// Consumes one event. Returns null both when input is incomplete and when the event had no
    /// data, which `next` tells apart by whether input was consumed.
    fn nextEvent(self: *Framer) Error!?Event {
        // Scan first without writing, so an incomplete event leaves the buffer untouched.
        var cursor = self.start;
        var skip_lf = self.skip_lf;
        var blank: ?u32 = null;
        while (blank == null) {
            if (skip_lf and cursor < self.end and self.buffer[cursor] == '\n') cursor += 1;
            skip_lf = false;
            const len = lineEnd(self.buffer[cursor..self.end]) orelse return null;
            std.debug.assert(cursor + len < self.end);
            if (self.buffer[cursor + len] == '\r') skip_lf = true;
            if (len == 0) blank = cursor;
            cursor += len + 1;
        }
        // The event is lines in `buffer[start..blank]`. Join data in place: the write position
        // never passes the read position, because joined data is never longer than its lines.
        const event_start = self.start;
        var read = self.start;
        var data_len: u32 = 0;
        var name_len: u32 = 0;
        var saw_data = false;
        var crlf = self.skip_lf;
        while (read < blank.?) {
            if (crlf and self.buffer[read] == '\n') read += 1;
            crlf = false;
            if (read >= blank.?) break;
            const len = lineEnd(self.buffer[read .. blank.? + 1]).?;
            const line = self.buffer[read..][0..len];
            if (self.buffer[read + len] == '\r') crlf = true;
            read += len + 1;
            if (line.len == 0) continue;
            const field = classify(line);
            switch (field.kind) {
                .data => {
                    if (saw_data) {
                        self.buffer[event_start + data_len] = '\n';
                        data_len += 1;
                    }
                    std.mem.copyForwards(
                        u8,
                        self.buffer[event_start + data_len ..][0..field.value.len],
                        field.value,
                    );
                    // Joined data is never longer than its lines, which `buffer` holds.
                    data_len += @intCast(field.value.len);
                    std.debug.assert(event_start + data_len <= read);
                    saw_data = true;
                },
                .event => {
                    if (field.value.len > max_name) return error.EventTooLarge;
                    @memcpy(self.name[0..field.value.len], field.value);
                    name_len = @intCast(field.value.len);
                },
                .ignored => {},
            }
        }
        std.debug.assert(cursor <= self.end);
        self.start = cursor;
        self.skip_lf = skip_lf;
        // An event without data is not dispatched (WHATWG).
        if (!saw_data) return null;
        return .{ .name = self.name[0..name_len], .data = self.buffer[event_start..][0..data_len] };
    }

    fn compact(self: *Framer) void {
        if (self.start == 0) return;
        const unread = self.end - self.start;
        std.mem.copyForwards(u8, self.buffer[0..unread], self.buffer[self.start..self.end]);
        self.start = 0;
        self.end = unread;
        std.debug.assert(self.end <= self.buffer.len);
    }
};

const Field = struct { kind: enum { data, event, ignored }, value: []const u8 };

fn classify(line: []const u8) Field {
    // A line holds no line break, and the caller skips an empty one.
    std.debug.assert(line.len > 0);
    std.debug.assert(line[line.len - 1] != '\n');
    std.debug.assert(line[line.len - 1] != '\r');
    if (line[0] == ':') return .{ .kind = .ignored, .value = "" };
    const colon = std.mem.findScalar(u8, line, ':') orelse line.len;
    var value = if (colon < line.len) line[colon + 1 ..] else line[line.len..];
    if (value.len > 0 and value[0] == ' ') value = value[1..];
    const key = line[0..colon];
    if (std.mem.eql(u8, key, "data")) return .{ .kind = .data, .value = value };
    if (std.mem.eql(u8, key, "event")) return .{ .kind = .event, .value = value };
    return .{ .kind = .ignored, .value = "" };
}

/// The index of the first CR or LF, or null when no line is complete.
fn lineEnd(bytes: []const u8) ?u32 {
    // Every caller passes a slice of the framer's buffer, which `init` bounds by `u32`.
    std.debug.assert(bytes.len <= std.math.maxInt(u32));
    // A reply's text arrives in data lines of 16 KiB, so the scan takes a vector at a time.
    const n = comptime std.simd.suggestVectorLength(u8) orelse 1;
    const V = @Vector(n, u8);
    var i: usize = 0;
    while (n > 1 and i + n <= bytes.len) : (i += n) {
        const chunk: V = bytes[i..][0..n].*;
        const hits = (chunk == @as(V, @splat('\r'))) | (chunk == @as(V, @splat('\n')));
        if (std.simd.firstTrue(hits)) |at| return @intCast(i + at);
    }
    for (bytes[i..], i..) |byte, index| {
        if (byte == '\r' or byte == '\n') return @intCast(index);
    }
    std.debug.assert(i <= bytes.len);
    return null;
}

const testing = std.testing;

fn collect(gpa: std.mem.Allocator, chunks: []const []const u8, buffer: []u8) ![]const u8 {
    var framer: Framer = .init(buffer);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (chunks) |chunk| {
        try framer.push(chunk);
        while (try framer.next()) |event| {
            try out.print(gpa, "[{s}|{s}]", .{ event.name, event.data });
        }
    }
    return out.toOwnedSlice(gpa);
}

test "fields, comments, multi-line data, and every line ending" {
    var buffer: [256]u8 = undefined;
    const got = try collect(
        testing.allocator,
        &.{
            "\xef\xbb\xbf: comment\nevent: a\ndata: one\ndata:two\r\nid: 7\r\rdata\n\nevent: " ++
                "b\n\ndata: x\n\n",
        },
        &buffer,
    );
    defer testing.allocator.free(got);
    // An event with no data (`event: b`) is not dispatched; a bare `data` line is an empty value.
    try testing.expectEqualStrings("[a|one\ntwo][|][|x]", got);
}

test "an event name survives data lines written after it" {
    var buffer: [256]u8 = undefined;
    const got = try collect(
        testing.allocator,
        &.{
            "event: content_block_delta\ndata: " ++
                "{\"long\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}\n\n",
        },
        &buffer,
    );
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(
        "[content_block_delta|{\"long\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}]",
        got,
    );
}

test "the recorded hello stream frames into its eight named events" {
    // Expected names written by hand from tests/fixtures/anthropic/hello.json, not from the framer.
    const body = @embedFile("fixtures/anthropic_hello.sse");
    var buffer: [4096]u8 = undefined;
    var framer: Framer = .init(&buffer);
    try framer.push(body);
    const want = [_][]const u8{
        "message_start",
        "content_block_start",
        "ping",
        "content_block_delta",
        "content_block_delta",
        "content_block_stop",
        "message_delta",
        "message_stop",
    };
    for (want) |name| {
        const event = (try framer.next()).?;
        try testing.expectEqualStrings(name, event.name);
        try testing.expect(std.mem.startsWith(u8, event.data, "{\"type\":\""));
    }
    try testing.expectEqual(null, try framer.next());
}

test "an event larger than the buffer is a typed error" {
    var buffer: [8]u8 = undefined;
    var framer: Framer = .init(&buffer);
    try testing.expectError(error.EventTooLarge, framer.push("data: 123456789\n\n"));
}

test "every recorded fixture frames the same at every split point" {
    // Exhaustively tested (domain): every single split of every recorded SSE body.
    const fixtures = .{
        @embedFile("fixtures/anthropic_hello.sse"),
        @embedFile("fixtures/anthropic_tool.sse"),
    };
    inline for (fixtures) |body| {
        var whole_buffer: [8192]u8 = undefined;
        const whole = try collect(testing.allocator, &.{body}, &whole_buffer);
        defer testing.allocator.free(whole);
        try testing.expect(whole.len > 0);
        for (0..body.len + 1) |split| {
            var buffer: [8192]u8 = undefined;
            const got = try collect(
                testing.allocator,
                &.{ body[0..split], body[split..] },
                &buffer,
            );
            defer testing.allocator.free(got);
            try testing.expectEqualStrings(whole, got);
        }
        // Byte at a time, the worst case for CR then LF across chunks.
        var buffer: [8192]u8 = undefined;
        var framer: Framer = .init(&buffer);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        for (0..body.len) |i| {
            try framer.push(body[i..][0..1]);
            while (try framer.next()) |event| try out.print(
                testing.allocator,
                "[{s}|{s}]",
                .{ event.name, event.data },
            );
        }
        try testing.expectEqualStrings(whole, out.items);
    }
}

test "CRLF split across chunks yields one boundary, not two" {
    var buffer: [64]u8 = undefined;
    const got = try collect(
        testing.allocator,
        &.{ "data: a\r", "\n\r", "\ndata: b\r\n\r\n" },
        &buffer,
    );
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("[|a][|b]", got);
}

/// The WHATWG event stream rules applied to a whole input at once, written apart from `Framer`
/// as its oracle: split lines, then dispatch each event that a blank line ends and that has data.
/// Returns error.EventTooLarge when a complete event names a type longer than `max_name`.
fn reference(gpa: std.mem.Allocator, input: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest = if (std.mem.startsWith(u8, input, "\xef\xbb\xbf")) input[3..] else input;
    var name: []const u8 = "";
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    var saw_data = false;
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    while (std.mem.findAny(u8, rest, "\r\n")) |end| {
        const line = rest[0..end];
        const width: u32 = if (rest[end] == '\r' and end + 1 < rest.len and
            rest[end + 1] == '\n') 2 else 1;
        rest = rest[end + width ..];
        if (line.len > 0) {
            try lines.append(gpa, line);
            continue;
        }
        for (lines.items) |l| {
            if (l[0] == ':') continue;
            const colon = std.mem.findScalar(u8, l, ':');
            const key = l[0 .. colon orelse l.len];
            var value = if (colon) |c| l[c + 1 ..] else "";
            if (std.mem.startsWith(u8, value, " ")) value = value[1..];
            if (std.mem.eql(u8, key, "event")) {
                if (value.len > Framer.max_name) return error.EventTooLarge;
                name = value;
            } else if (std.mem.eql(u8, key, "data")) {
                if (saw_data) try data.append(gpa, '\n');
                try data.appendSlice(gpa, value);
                saw_data = true;
            }
        }
        if (saw_data) try out.print(gpa, "[{s}|{s}]", .{ name, data.items });
        name = "";
        data.clearRetainingCapacity();
        saw_data = false;
        lines.clearRetainingCapacity();
    }
    return out.toOwnedSlice(gpa);
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var input_buffer: [8192]u8 = undefined;
    const input = input_buffer[0..smith.slice(&input_buffer)];
    var a = smith.value(u16) % (input.len + 1);
    var b = smith.value(u16) % (input.len + 1);
    if (a > b) std.mem.swap(@TypeOf(a), &a, &b);
    const expected = reference(testing.allocator, input) catch |err| {
        var buffer: [8192]u8 = undefined;
        try testing.expectError(
            err,
            collect(testing.allocator, &.{ input[0..a], input[a..b], input[b..] }, &buffer),
        );
        return;
    };
    defer testing.allocator.free(expected);
    var buffer: [8192]u8 = undefined;
    const got = try collect(testing.allocator, &.{ input[0..a], input[a..b], input[b..] }, &buffer);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

/// A corpus entry as `fuzzOne` reads it through `Smith`: the input's length as a little-endian
/// u32, the input, then each split point as a little-endian u64.
fn corpusEntry(
    comptime input: []const u8,
    comptime a: u64,
    comptime b: u64,
) *const [input.len + 20]u8 {
    const bytes = comptime std.mem.toBytes(
        std.mem.nativeToLittle(u32, input.len),
    ) ++ input[0..input.len].* ++
        std.mem.toBytes(
            std.mem.nativeToLittle(u64, a),
        ) ++ std.mem.toBytes(std.mem.nativeToLittle(u64, b));
    return &bytes;
}

test "fuzz: framing in three chunks equals the whole-input reference" {
    // Fuzzed with `zig build test --fuzz`. Without it, the corpus runs once: each recorded body,
    // then line endings split between CR and LF, the BOM, comments, a long name, and data-less
    // events.
    const mixed = "\xef\xbb\xbfdata: a\r\n\r\nevent: x\rdata:b\r\rdata\n\n";
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        corpusEntry(@embedFile("fixtures/anthropic_hello.sse"), 100, 400),
        corpusEntry(@embedFile("fixtures/anthropic_tool.sse"), 7, 1000),
        corpusEntry(mixed, 2, std.mem.indexOf(u8, mixed, "\r\n").? + 1),
        corpusEntry("data: a\r\ndata: b\r\n\r\n", 8, 8),
        corpusEntry(": c\nid: 1\nretry: 2\nevent: e\n\ndata:  two spaces\ndata\n\n", 3, 30),
        corpusEntry("event: " ++ @as([65]u8, @splat('n')) ++ "\ndata: x\n\n", 0, 0),
    } });
}
