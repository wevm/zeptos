//! Differential test of `src/core/websocket.zig` against the executable model in
//! `specs/018-streams/lean/Websocket.lean`, whose laws hold for every input, division and buffer.
//!
//! Usage: websocket_model_lab LEAN Websocket.lean
//!
//! The cases are each short wire cut at every point and byte by byte, headers at both sides of each
//! length bound, and 6,000 seeded wires. A seeded wire holds up to 12 frames, most of them legal, in
//! a buffer of 139 to 300 bytes that the fragments often fill, cut into chunks of 1 to 80 bytes.
const std = @import("std");
const ws = @import("websocket");
const lean = @import("lean");

/// RFC 6455 section 5.7's frames, then one wire for each rule the reader checks.
const wires = [_]struct { role: ws.Role, bytes: []const u8 }{
    .{ .role = .client, .bytes = "\x81\x05Hello" },
    .{ .role = .server, .bytes = "\x81\x85\x37\xfa\x21\x3d\x7f\x9f\x4d\x51\x58" },
    .{ .role = .client, .bytes = "\x01\x03Hel\x89\x01p\x80\x02lo\x82\x00" },
    .{ .role = .client, .bytes = "\x01\x02a\xe2\x00\x01\x82\x80\x01\xac" },
    .{ .role = .client, .bytes = "\x01\x02a\xe2\x80\x01\x82" },
    .{ .role = .client, .bytes = "\x01\x01\xed\x80\x02\xa0\x80" },
    .{ .role = .client, .bytes = "\x82\x7e\x00\x02ab\x82\x7f\x00\x00\x00\x00\x00\x00\x00\x01c" },
    .{ .role = .client, .bytes = "\x82\x7f\x80\x00\x00\x00\x00\x00\x00\x01" },
    .{ .role = .client, .bytes = "\x88\x02\x03\xe8\x89\x00" },
    .{ .role = .client, .bytes = "\x88\x02\x03\xed\x81\x00" },
    .{ .role = .client, .bytes = "\x88\x04\x03\xe8a\xff" },
    .{ .role = .client, .bytes = "\x88\x01\x03" },
    .{ .role = .client, .bytes = "\x88\x00" },
    .{ .role = .client, .bytes = "\x83\x00" },
    .{ .role = .client, .bytes = "\x91\x00" },
    .{ .role = .client, .bytes = "\x09\x00" },
    .{ .role = .client, .bytes = "\x80\x01a" },
    .{ .role = .client, .bytes = "\x01\x01a\x81\x01b" },
    .{ .role = .client, .bytes = "\x81\x81\x00\x00\x00\x00a" },
    .{ .role = .server, .bytes = "\x81\x01a" },
    .{ .role = .server, .bytes = "\xc1\x01a" },
    .{ .role = .client, .bytes = "\x89\x7e\x00\x7e" ++ @as([126]u8, @splat('p')) },
};

const Lines = struct { cases: *std.Io.Writer, expected: *std.Io.Writer };

/// Reads as the host does: push what fits, take every message, and push the rest.
const Host = struct {
    lines: Lines,
    reader: ws.Reader,
    failed: bool = false,

    fn init(lines: Lines, role: ws.Role, buffer: []u8) !Host {
        try lines.cases.print("read {t} {d}", .{ role, buffer.len });
        return .{ .lines = lines, .reader = .init(role, buffer) };
    }

    fn feed(host: *Host, chunk: []const u8) !void {
        if (host.failed) return;
        if (chunk.len == 0)
            try host.lines.cases.writeAll(" -")
        else
            try host.lines.cases.print(" {x}", .{chunk});
        const w = host.lines.expected;
        var rest = chunk;
        while (true) {
            const took = host.reader.push(rest);
            rest = rest[took..];
            while (true) {
                const message = host.reader.next() catch |err| {
                    host.failed = true;
                    return w.print("{t};", .{err});
                } orelse break;
                try write(w, message);
                if (host.reader.reply) |reply| try w.print("reply:{d}:{x};", .{
                    @backingInt(reply.opcode),
                    reply.bytes(),
                });
                host.reader.reply = null;
            }
            if (rest.len == 0) break;
            if (took == 0) {
                host.failed = true;
                return w.writeAll("stuck");
            }
        }
        const r = &host.reader;
        try w.print("{d},{d} ", .{ r.end - r.start, r.message_len });
    }

    fn close(host: *Host) !void {
        if (host.failed) return;
        try host.lines.cases.writeAll(" close");
        _ = host.reader.sendClose();
    }

    fn end(host: *Host) !void {
        try host.lines.cases.writeByte('\n');
        try host.lines.expected.writeByte('\n');
    }
};

fn write(w: *std.Io.Writer, message: ws.Message) !void {
    switch (message) {
        .close => |c| if (c) |v|
            try w.print("close:{d}:{x};", .{ v.code, v.reason })
        else
            try w.writeAll("close;"),
        inline else => |bytes, tag| try w.print("{t}:{x};", .{ tag, bytes }),
    }
}

/// A payload of `len` bytes: mostly text of one to four bytes a character, at times cut inside one.
fn fill(random: std.Random, out: []u8) void {
    const pieces = [_][]const u8{ "a", "\xc3\xa9", "\xe2\x82\xac", "\xf0\x9f\x98\x80", "\xed\x9f\xbf" };
    var at: usize = 0;
    while (at < out.len) {
        const piece = pieces[random.uintLessThan(u32, pieces.len)];
        const n = @min(piece.len, out.len - at);
        @memcpy(out[at..][0..n], piece[0..n]);
        at += n;
    }
    if (out.len > 0 and random.uintLessThan(u32, 24) == 0)
        out[random.uintLessThan(usize, out.len)] = random.int(u8);
}

/// Appends one frame. `open` tracks whether a fragmented message is open, so most frames are legal.
fn frame(random: std.Random, role: ws.Role, wire: []u8, open: *bool) u32 {
    const control = random.uintLessThan(u32, 4) == 0;
    const odd = random.uintLessThan(u32, 40) == 0;
    const opcode: u8 = if (odd)
        random.uintLessThan(u8, 16)
    else if (control)
        if (random.uintLessThan(u32, 8) == 0) 8 else random.intRangeAtMost(u8, 9, 10)
    else if (open.*) 0 else random.intRangeAtMost(u8, 1, 2);
    const fin = if (control) !odd else random.uintLessThan(u32, 3) == 0;
    if (!control) open.* = !fin;
    var payload: [140]u8 = undefined;
    const most: u32 = if (random.boolean()) 12 else 140;
    const len: u32 = random.uintAtMost(u32, if (control and !odd) @min(most, 125) else most);
    fill(random, payload[0..len]);
    if (opcode == 8 and len >= 2)
        std.mem.writeInt(u16, payload[0..2], random.intRangeAtMost(u16, 990, 1020), .big);
    const masked = (role == .server) != odd;
    var n: u32 = 2;
    wire[0] = @as(u8, if (fin) 0x80 else 0) | opcode;
    if (random.uintLessThan(u32, 60) == 0) wire[0] |= 0x10;
    // The long forms of a short length are legal to this reader, so they are fed too.
    const wide = random.uintLessThan(u32, 10);
    if (len >= 126 or wide == 0) {
        wire[1] = 126;
        std.mem.writeInt(u16, wire[2..4], @intCast(len), .big);
        n = 4;
    } else if (wide == 1) {
        wire[1] = 127;
        std.mem.writeInt(u64, wire[2..10], len, .big);
        n = 10;
    } else wire[1] = @intCast(len);
    if (masked) {
        wire[1] |= 0x80;
        const key = random.array(u8, 4);
        wire[n..][0..4].* = key;
        n += 4;
        ws.mask(payload[0..len], key, 0);
    }
    @memcpy(wire[n..][0..len], payload[0..len]);
    return n + len;
}

fn writeHeader(lines: Lines, len: u64, key: ?[4]u8) !void {
    var out: [ws.max_header]u8 = undefined;
    const opcode: ws.Opcode = if (len % 2 == 0) .text else .binary;
    const fin = len % 3 != 0;
    try lines.cases.print("write {d} {d} {d} ", .{ @intFromBool(fin), @backingInt(opcode), len });
    if (key) |k| try lines.cases.print("{x}\n", .{&k}) else try lines.cases.writeAll("-\n");
    try lines.expected.print("{x}\n", .{ws.header(&out, opcode, fin, len, key)});
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    const lines: Lines = .{ .cases = &cases.writer, .expected = &expected.writer };
    var storage: [300]u8 = undefined;
    const smallest = ws.max_header + ws.max_control;

    for (wires) |wire| {
        for (0..wire.bytes.len + 1) |cut| {
            var host: Host = try .init(lines, wire.role, storage[0..smallest]);
            try host.feed(wire.bytes[0..cut]);
            if (cut % 5 == 4) try host.close();
            try host.feed(wire.bytes[cut..]);
            try host.end();
        }
        var host: Host = try .init(lines, wire.role, storage[0..smallest]);
        for (0..wire.bytes.len) |i| try host.feed(wire.bytes[i..][0..1]);
        try host.end();
    }
    for ([_]u64{ 0, 1, 125, 126, 127, 65535, 65536, 1 << 32, std.math.maxInt(u64) }) |len| {
        try writeHeader(lines, len, null);
        try writeHeader(lines, len, .{ 0x37, 0xfa, 0, 0xff });
    }

    var rng: std.Random.DefaultPrng = .init(20261225);
    const random = rng.random();
    for (0..6000) |_| {
        const role: ws.Role = if (random.boolean()) .server else .client;
        var wire: [12 * 160]u8 = undefined;
        var len: u32 = 0;
        var open = false;
        for (0..random.intRangeAtMost(u32, 1, 12)) |_| len += frame(random, role, wire[len..], &open);
        var host: Host = try .init(
            lines,
            role,
            storage[0..random.intRangeAtMost(u32, smallest, storage.len)],
        );
        var at: u32 = 0;
        while (at < len) {
            const n = @min(random.intRangeAtMost(u32, 1, 80), len - at);
            try host.feed(wire[at..][0..n]);
            at += n;
            if (random.uintLessThan(u32, 200) == 0) try host.close();
        }
        try host.end();
    }
    try model.compare(arena, init.io, .{ .cases = cases.written(), .expected = expected.written() });
}
