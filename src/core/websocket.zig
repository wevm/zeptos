//! RFC 6455 WebSocket framing, push style, for the hands wire (`specs/011-hands`). The host feeds
//! the bytes it reads and pulls whole messages, and writes the frames this module encodes. Pure: no
//! I/O, no entropy, and no allocation. The caller owns the buffer, which bounds a frame and a
//! fragmented message together, and supplies each client mask key.
//!
//! The module holds the header layout and close code classes, the read rules in a fixed order,
//! the text collector, and the accept key derivation. A ping read while active queues a pong,
//! and a close read while active queues its echo, which the host writes before it reads again.
//!
//! The bound is the caller's buffer, not separate frame and message limits, so a frame and the
//! fragments before it share one limit, and both overflows are `error.MessageTooLong`. The host
//! reports the end of input through `finish`.
const std = @import("std");

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xa,
    _,

    fn isControl(op: Opcode) bool {
        return @backingInt(op) >= 0x8;
    }
};

/// Which end this is. A server reads masked frames and a client unmasked ones (RFC 6455 5.1).
pub const Role = enum { server, client };

/// A connection's close state. Termination is the host's: it ends the connection.
pub const State = enum {
    active,
    closed_by_us,
    closed_by_peer,
    close_acknowledged,

    fn canRead(state: State) bool {
        return state == .active or state == .closed_by_us;
    }
};

/// The protocol and UTF-8 failures that the read path returns.
pub const Error = error{
    InvalidOpcode,
    MessageTooLong,
    UnmaskedFrameFromClient,
    ReceivedAfterClosing,
    NonZeroReservedBits,
    MaskedFrameFromServer,
    FragmentedControlFrame,
    ControlFrameTooBig,
    InvalidCloseSequence,
    UnexpectedContinueFrame,
    ExpectedFragment,
    InvalidUtf8,
    ResetWithoutClosingHandshake,
};

pub const max_header = 14;
pub const max_control = 125;

/// The reason for a close code a peer may not send, echoed with 1002.
pub const protocol_violation = "Protocol violation";

pub const Close = struct {
    code: u16,
    /// Borrowed until the next call.
    reason: []const u8,
};

pub const Message = union(enum) {
    /// Each payload is borrowed until the next call.
    text: []const u8,
    binary: []const u8,
    ping: []const u8,
    pong: []const u8,
    /// A close frame, or null for one with no payload.
    close: ?Close,
};

/// A control frame the host owes the peer: a pong for a ping, or the echo of a close.
pub const Reply = struct {
    opcode: Opcode,
    payload_len: u8 = 0,
    payload: [max_control]u8 = undefined,

    pub fn bytes(reply: *const Reply) []const u8 {
        return reply.payload[0..reply.payload_len];
    }
};

pub const Reader = struct {
    role: Role,
    buffer: []u8,
    state: State = .active,
    /// `buffer[0..message_len]` holds the fragments of an unfinished message. Every offset stays
    /// within `buffer.len`, which `init` bounds by `u32`.
    message_len: u32 = 0,
    /// The opcode of the unfinished message, text or binary, or null when none is open.
    message: ?Opcode = null,
    /// `buffer[message_len..utf8_checked]` of a text message ends in an incomplete sequence.
    utf8_checked: u32 = 0,
    /// `buffer[start..end]` is unread input, and `start >= message_len`.
    start: u32 = 0,
    end: u32 = 0,
    /// The frame the host must write before it reads again.
    reply: ?Reply = null,

    pub fn init(role: Role, buffer: []u8) Reader {
        std.debug.assert(buffer.len >= max_header + max_control);
        std.debug.assert(buffer.len <= std.math.maxInt(u32));
        return .{ .role = role, .buffer = buffer };
    }

    /// Appends what fits of `bytes` and returns how many bytes it took. Take the rest after
    /// `next` returns a message. A frame larger than the buffer fails in `next`, not here.
    pub fn push(self: *Reader, bytes: []const u8) u32 {
        std.debug.assert(self.message_len <= self.start);
        std.debug.assert(self.start <= self.end);
        if (self.start > self.message_len) {
            @memmove(
                self.buffer[self.message_len..][0 .. self.end - self.start],
                self.buffer[self.start..self.end],
            );
            self.end -= self.start - self.message_len;
            self.start = self.message_len;
        }
        // At most the free room of `buffer`, so it fits a `u32`.
        const n: u32 = @intCast(@min(bytes.len, self.buffer.len - self.end));
        @memcpy(self.buffer[self.end..][0..n], bytes[0..n]);
        self.end += n;
        std.debug.assert(self.end <= self.buffer.len);
        return n;
    }

    /// Returns the next whole message, or null when more input is needed. A non-final data frame
    /// is kept and the next frame read, so one call can consume several frames.
    pub fn next(self: *Reader) Error!?Message {
        if (self.message == null and self.message_len > 0) {
            // The last call returned an assembled message from `buffer[0..message_len]`.
            self.message_len = 0;
        }
        while (true) {
            const f = try self.takeFrame() orelse return null;
            if (try self.read(f)) |message| return message;
        }
    }

    /// Reports the end of input. A peer that ends before the closing handshake is an error.
    pub fn finish(self: *Reader) Error!void {
        switch (self.state) {
            .closed_by_peer, .close_acknowledged => {},
            .active, .closed_by_us => return error.ResetWithoutClosingHandshake,
        }
    }

    /// Records that the host sends a close. Returns false when a close was already sent or
    /// answered, so the host sends nothing, as `Protocol::close` writes only while active.
    pub fn sendClose(self: *Reader) bool {
        if (self.state != .active) return false;
        self.state = .closed_by_us;
        return true;
    }

    const Frame = struct {
        fin: bool,
        rsv: u3,
        opcode: Opcode,
        masked: bool,
        payload: []u8,
    };

    /// Consumes one whole frame, unmasked in place. `FrameHeader::parse` and `finish`.
    fn takeFrame(self: *Reader) Error!?Frame {
        const input = self.buffer[self.start..self.end];
        if (input.len < 2) return null;
        const extended: u32 = switch (input[1] & 0x7f) {
            126 => 2,
            127 => 8,
            else => 0,
        };
        const masked = input[1] & 0x80 != 0;
        const consumed: u32 = 2 + extended + @as(u32, if (masked) 4 else 0);
        std.debug.assert(consumed <= max_header);
        // The fragments held so far can leave less room than a header needs. Waiting for the rest
        // of it would then wait forever, since no more input fits.
        const room = self.buffer.len - self.message_len;
        if (consumed > room) return error.MessageTooLong;
        if (input.len < consumed) return null;
        const length: u64 = switch (extended) {
            2 => std.mem.readInt(u16, input[2..4], .big),
            8 => std.mem.readInt(u64, input[2..10], .big),
            else => input[1] & 0x7f,
        };
        const key: [4]u8 = if (masked) input[consumed - 4 ..][0..4].* else undefined;
        const opcode: Opcode = @fromBackingInt(@as(u4, @truncate(input[0])));
        switch (opcode) {
            .continuation, .text, .binary, .close, .ping, .pong => {},
            _ => return error.InvalidOpcode,
        }
        if (length > room - consumed) return error.MessageTooLong;
        // The check above bounds the payload by the buffer, so it fits a `u32`.
        const len: u32 = @intCast(length);
        if (input.len < consumed + len) return null;
        const payload = input[consumed..][0..len];
        self.start += consumed + len;
        std.debug.assert(self.start <= self.end);
        if (self.role == .server) {
            if (!masked) return error.UnmaskedFrameFromClient;
            mask(payload, key, 0);
        }
        return .{
            .fin = input[0] & 0x80 != 0,
            .rsv = @truncate(input[0] >> 4),
            .opcode = opcode,
            .masked = masked,
            .payload = payload,
        };
    }

    /// The checks on a frame after it is read, in a fixed order.
    fn read(self: *Reader, f: Frame) Error!?Message {
        if (!self.state.canRead()) return error.ReceivedAfterClosing;
        if (f.rsv != 0) return error.NonZeroReservedBits;
        if (self.role == .client and f.masked) return error.MaskedFrameFromServer;
        if (f.opcode.isControl()) return self.control(f);
        return self.data(f);
    }

    fn control(self: *Reader, f: Frame) Error!?Message {
        if (!f.fin) return error.FragmentedControlFrame;
        if (f.payload.len > max_control) return error.ControlFrameTooBig;
        switch (f.opcode) {
            .ping => {
                if (self.state == .active) self.queue(.pong, f.payload);
                return .{ .ping = f.payload };
            },
            .pong => return .{ .pong = f.payload },
            .close => return self.close(f.payload),
            else => unreachable,
        }
    }

    /// `Frame::into_close` and `do_close`.
    fn close(self: *Reader, payload: []const u8) Error!?Message {
        const got: ?Close = switch (payload.len) {
            0 => null,
            1 => return error.InvalidCloseSequence,
            else => .{ .code = std.mem.readInt(u16, payload[0..2], .big), .reason = payload[2..] },
        };
        if (got) |c| if (!std.unicode.utf8ValidateSlice(c.reason)) return error.InvalidUtf8;
        switch (self.state) {
            .active => {
                self.state = .closed_by_peer;
                var echo = got;
                if (echo) |c| if (!allowed(c.code)) {
                    echo = .{ .code = 1002, .reason = protocol_violation };
                };
                var bytes: [max_control]u8 = undefined;
                self.queue(.close, if (echo) |c| closePayload(&bytes, c) else "");
                return .{ .close = echo };
            },
            .closed_by_us => {
                self.state = .close_acknowledged;
                return .{ .close = got };
            },
            .closed_by_peer, .close_acknowledged => return null,
        }
    }

    fn data(self: *Reader, f: Frame) Error!?Message {
        if (f.opcode == .continuation) {
            const op = self.message orelse return error.UnexpectedContinueFrame;
            try self.extend(op, f.payload);
            if (!f.fin) return null;
            self.message = null;
            if (op == .text and self.utf8_checked != self.message_len) return error.InvalidUtf8;
            const whole = self.buffer[0..self.message_len];
            return if (op == .text) .{ .text = whole } else .{ .binary = whole };
        }
        if (self.message != null) return error.ExpectedFragment;
        if (f.fin) {
            if (f.opcode == .text) {
                if (!std.unicode.utf8ValidateSlice(f.payload)) return error.InvalidUtf8;
                return .{ .text = f.payload };
            }
            return .{ .binary = f.payload };
        }
        std.debug.assert(self.message_len == 0);
        self.message = f.opcode;
        self.utf8_checked = 0;
        try self.extend(f.opcode, f.payload);
        return null;
    }

    /// Moves a fragment's payload behind the fragments before it. The payload was unread input,
    /// which starts at or after `message_len`, so the move never overwrites what it copies.
    fn extend(self: *Reader, op: Opcode, payload: []const u8) Error!void {
        std.debug.assert(op != .continuation);
        @memmove(self.buffer[self.message_len..][0..payload.len], payload);
        // The payload lies in `buffer`, so the sum stays within `buffer.len`.
        self.message_len += @intCast(payload.len);
        std.debug.assert(self.message_len <= self.start);
        if (op != .text) return;
        // The text collector: fail at the first invalid byte, not at the end.
        const checked = self.buffer[self.utf8_checked..self.message_len];
        self.utf8_checked += try validPrefix(checked);
        std.debug.assert(self.utf8_checked <= self.message_len);
    }

    /// `set_additional`: a new reply replaces a pending pong. It never meets a pending close,
    /// since a peer's close ends reading and a ping read while closing queues nothing.
    fn queue(self: *Reader, op: Opcode, payload: []const u8) void {
        if (self.reply != null) std.debug.assert(self.reply.?.opcode == .pong);
        var reply: Reply = .{ .opcode = op, .payload_len = @intCast(payload.len) };
        @memcpy(reply.payload[0..payload.len], payload);
        self.reply = reply;
    }
};

/// Returns how many bytes of `bytes` are whole valid UTF-8, leaving at most an incomplete but
/// so far valid sequence at the end, as Rust's `from_utf8` reports `error_len() == None`.
fn validPrefix(bytes: []const u8) Error!u32 {
    // The bytes are a slice of a reader's buffer, which `Reader.init` bounds by `u32`.
    std.debug.assert(bytes.len <= std.math.maxInt(u32));
    var i: u32 = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        const n: u32 = if (b < 0x80) 1 else if (b >= 0xc2 and b <= 0xdf) 2 else if (b >= 0xe0 and
            b <= 0xef) 3 else if (b >= 0xf0 and b <= 0xf4) 4 else return error.InvalidUtf8;
        std.debug.assert(n <= 4);
        var k: u32 = 1;
        while (k < n) : (k += 1) {
            if (i + k == bytes.len) return i;
            const c = bytes[i + k];
            // Unicode Table 3-7: the second byte's range depends on the first.
            const lo: u8, const hi: u8 = if (k > 1) .{ 0x80, 0xbf } else switch (b) {
                0xe0 => .{ 0xa0, 0xbf },
                0xed => .{ 0x80, 0x9f },
                0xf0 => .{ 0x90, 0xbf },
                0xf4 => .{ 0x80, 0x8f },
                else => .{ 0x80, 0xbf },
            };
            if (c < lo or c > hi) return error.InvalidUtf8;
        }
        i += n;
    }
    return i;
}

/// `CloseCode::is_allowed`: codes under 1000, 1005, 1006, 1015, and 1016 to 2999 are not
/// sent on the wire, nor any code above 4999.
fn allowed(code: u16) bool {
    return switch (code) {
        1000...1004, 1007...1014, 3000...4999 => true,
        else => false,
    };
}

/// Writes a frame header for a payload of `len` bytes and returns it. A client passes the
/// mask key it masks the payload with, and a server passes null.
pub fn header(out: *[max_header]u8, opcode: Opcode, fin: bool, len: u64, key: ?[4]u8) []const u8 {
    if (opcode.isControl()) {
        std.debug.assert(fin);
        std.debug.assert(len <= max_control);
    }
    out[0] = @as(u8, @backingInt(opcode)) | if (fin) @as(u8, 0x80) else 0;
    const bit: u8 = if (key != null) 0x80 else 0;
    var n: u32 = 2;
    if (len < 126) {
        out[1] = bit | @as(u8, @intCast(len));
    } else if (len <= std.math.maxInt(u16)) {
        out[1] = bit | 126;
        std.mem.writeInt(u16, out[2..4], @intCast(len), .big);
        n = 4;
    } else {
        out[1] = bit | 127;
        std.mem.writeInt(u64, out[2..10], len, .big);
        n = 10;
    }
    if (key) |k| {
        out[n..][0..4].* = k;
        n += 4;
    }
    std.debug.assert(n <= max_header);
    return out[0..n];
}

/// XORs `bytes` with the mask key in place, where `bytes` starts `offset` bytes into the payload,
/// so a host can mask a payload in pieces.
pub fn mask(bytes: []u8, key: [4]u8, offset: u64) void {
    // Only the offset modulo 4 picks the key byte, so the low two bits of each sum suffice.
    const shift: u2 = @truncate(offset);
    for (bytes, 0..) |*b, i| b.* ^= key[@as(u2, @truncate(i)) +% shift];
}

/// Writes a close payload, the code then the reason, and returns it.
pub fn closePayload(out: *[max_control]u8, close: Close) []const u8 {
    std.debug.assert(close.reason.len <= max_control - 2);
    std.mem.writeInt(u16, out[0..2], close.code, .big);
    @memcpy(out[2..][0..close.reason.len], close.reason);
    return out[0 .. 2 + close.reason.len];
}

/// `Sec-WebSocket-Accept` for a `Sec-WebSocket-Key` (RFC 6455 4.2.2, `derive_accept_key`).
pub fn acceptKey(key: []const u8) [28]u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

const testing = std.testing;

/// Feeds `wire` split at every point, and byte at a time, and requires the same messages each way.
fn expectMessages(role: Role, wire: []const u8, expected: []const []const u8) !void {
    var splits: u32 = 0;
    while (splits <= wire.len + 1) : (splits += 1) {
        var storage: [512]u8 = undefined;
        var reader: Reader = .init(role, &storage);
        var got: u32 = 0;
        var rest = wire;
        var first = true;
        // `splits == wire.len + 1` feeds one byte at a time.
        while (true) {
            const chunk_len = if (splits == wire.len + 1) @min(
                1,
                rest.len,
            ) else if (first) @min(splits, rest.len) else rest.len;
            first = false;
            const took = reader.push(rest[0..chunk_len]);
            rest = rest[took..];
            while (try reader.next()) |message| {
                try testing.expect(got < expected.len);
                try testing.expectEqualStrings(expected[got], describe(message));
                got += 1;
            }
            if (rest.len == 0) break;
        }
        try testing.expectEqual(expected.len, got);
    }
}

var describe_buf: [256]u8 = undefined;

fn describe(message: Message) []const u8 {
    return switch (message) {
        .text => |t| std.fmt.bufPrint(&describe_buf, "text {s}", .{t}),
        .binary => |b| std.fmt.bufPrint(&describe_buf, "binary {x}", .{b}),
        .ping => |p| std.fmt.bufPrint(&describe_buf, "ping {s}", .{p}),
        .pong => |p| std.fmt.bufPrint(&describe_buf, "pong {s}", .{p}),
        .close => |c| if (c) |v| std.fmt.bufPrint(
            &describe_buf,
            "close {d} {s}",
            .{ v.code, v.reason },
        ) else std.fmt.bufPrint(&describe_buf, "close", .{}),
    } catch unreachable;
}

fn readAll(role: Role, wire: []const u8) Error!?Message {
    var storage: [512]u8 = undefined;
    var reader: Reader = .init(role, &storage);
    _ = reader.push(wire);
    return reader.next();
}

test "the RFC 6455 section 5.7 frames decode at every split point" {
    // RFC 6455 5.7: an unmasked "Hello", the same masked with 37 fa 21 3d, a fragmented "Hel"
    // and "lo", and an unmasked ping and its masked pong.
    try expectMessages(.client, "\x81\x05\x48\x65\x6c\x6c\x6f", &.{"text Hello"});
    try expectMessages(.server, "\x81\x85\x37\xfa\x21\x3d\x7f\x9f\x4d\x51\x58", &.{"text Hello"});
    try expectMessages(.client, "\x01\x03\x48\x65\x6c\x80\x02\x6c\x6f", &.{"text Hello"});
    try expectMessages(.client, "\x89\x05\x48\x65\x6c\x6c\x6f", &.{"ping Hello"});
    try expectMessages(.server, "\x8a\x85\x37\xfa\x21\x3d\x7f\x9f\x4d\x51\x58", &.{"pong Hello"});
}

test "the RFC 6455 section 5.7 lengths encode as the RFC writes them" {
    var out: [max_header]u8 = undefined;
    // 256 bytes of binary data in a single unmasked frame: 0x82 0x7E 0x0100.
    try testing.expectEqualSlices(u8, "\x82\x7e\x01\x00", header(&out, .binary, true, 256, null));
    // 64 KiB: 0x82 0x7F 0x0000000000010000.
    try testing.expectEqualSlices(
        u8,
        "\x82\x7f\x00\x00\x00\x00\x00\x01\x00\x00",
        header(&out, .binary, true, 65536, null),
    );
    // Both sides of each length bound: 125 and 126, 65535 and 65536.
    try testing.expectEqual(2, header(&out, .binary, true, 125, null).len);
    try testing.expectEqual(4, header(&out, .binary, true, 126, null).len);
    try testing.expectEqual(4, header(&out, .binary, true, 65535, null).len);
    try testing.expectEqual(10, header(&out, .binary, true, 65536, null).len);
    // The masked "Hello" of 5.7.
    var hello = "Hello".*;
    mask(&hello, .{ 0x37, 0xfa, 0x21, 0x3d }, 0);
    try testing.expectEqualSlices(
        u8,
        "\x81\x85\x37\xfa\x21\x3d",
        header(&out, .text, true, 5, .{ 0x37, 0xfa, 0x21, 0x3d }),
    );
    try testing.expectEqualSlices(u8, "\x7f\x9f\x4d\x51\x58", &hello);
    // Masking in two pieces equals masking at once.
    var split = "Hello".*;
    mask(split[0..3], .{ 0x37, 0xfa, 0x21, 0x3d }, 0);
    mask(split[3..], .{ 0x37, 0xfa, 0x21, 0x3d }, 3);
    try testing.expectEqualSlices(u8, &hello, &split);
}

test "the accept key is RFC 6455 section 1.3's" {
    try testing.expectEqualStrings(
        "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
        &acceptKey("dGhlIHNhbXBsZSBub25jZQ=="),
    );
}

test "a frame of 126 and of 65536 bytes decodes through the extended lengths" {
    var storage: [70_000]u8 = undefined;
    for ([_]u32{ 126, 65536 }) |len| {
        var wire: [65536 + max_header]u8 = undefined;
        const head = header(wire[0..max_header], .binary, true, len, null);
        @memset(wire[head.len..][0..len], 'x');
        var reader: Reader = .init(.client, &storage);
        try testing.expectEqual(head.len + len, reader.push(wire[0 .. head.len + len]));
        const message = (try reader.next()).?;
        try testing.expectEqual(len, message.binary.len);
    }
}

test "control frames interleave with fragments, and the message survives them" {
    // "Hel", a ping, "lo": the reader returns the ping, then the whole text.
    try expectMessages(.client, "\x01\x03Hel\x89\x01p\x80\x02lo", &.{ "ping p", "text Hello" });
    // A binary message in three fragments, a pong between the second and third.
    try expectMessages(
        .client,
        "\x02\x01\x01\x00\x01\x02\x8a\x00\x80\x01\x03",
        &.{ "pong ", "binary 010203" },
    );
}

test "the read rules fail in their order with their errors" {
    // An opcode RFC 6455 reserves.
    try testing.expectError(error.InvalidOpcode, readAll(.client, "\x83\x00"));
    // An unmasked frame to a server, a masked one to a client.
    try testing.expectError(error.UnmaskedFrameFromClient, readAll(.server, "\x81\x01a"));
    try testing.expectError(
        error.MaskedFrameFromServer,
        readAll(.client, "\x81\x81\x00\x00\x00\x00a"),
    );
    // A reserved bit, checked after the mask rule of a server.
    try testing.expectError(error.NonZeroReservedBits, readAll(.client, "\xc1\x01a"));
    try testing.expectError(error.UnmaskedFrameFromClient, readAll(.server, "\xc1\x01a"));
    // Control frames: fragmented, 126 bytes, a 1-byte close.
    try testing.expectError(error.FragmentedControlFrame, readAll(.client, "\x09\x00"));
    var big: [130]u8 = @splat(0);
    big[0] = 0x89;
    big[1] = 126;
    big[2] = 0;
    big[3] = 126;
    try testing.expectError(error.ControlFrameTooBig, readAll(.client, big[0..]));
    try testing.expectError(error.InvalidCloseSequence, readAll(.client, "\x88\x01\x03"));
    // Fragment order: a continuation with nothing open, a new message while one is open.
    try testing.expectError(error.UnexpectedContinueFrame, readAll(.client, "\x80\x01a"));
    try testing.expectError(error.ExpectedFragment, readAll(.client, "\x01\x01a\x81\x01b"));
    // UTF-8: an invalid final text, an invalid byte in a first fragment before the message ends,
    // a sequence split across fragments, and a text that ends inside a sequence.
    try testing.expectError(error.InvalidUtf8, readAll(.client, "\x81\x01\xff"));
    try testing.expectError(error.InvalidUtf8, readAll(.client, "\x01\x02a\xc0"));
    try expectMessages(.client, "\x01\x02a\xc3\x80\x01\xa9", &.{"text a\xc3\xa9"});
    try testing.expectError(error.InvalidUtf8, readAll(.client, "\x01\x01\xe2\x80\x01\x82"));
    try testing.expectError(error.InvalidUtf8, readAll(.client, "\x01\x02\xe0\x80\x80\x01\x80"));
    // A frame larger than the buffer, declared by its header before any payload arrives.
    try testing.expectError(
        error.MessageTooLong,
        readAll(.client, "\x82\x7f\x00\x00\x00\x00\x00\x01\x00\x00"),
    );
}

test "a fragmented message and its next frame share the buffer as the bound" {
    var storage: [max_header + max_control + 16]u8 = undefined;
    var reader: Reader = .init(.client, &storage);
    // 100 bytes of fragments in 155 leave 55 for the next frame: a 2-byte header and 53 bytes.
    var wire: [200]u8 = undefined;
    _ = header(wire[0..max_header], .binary, false, 100, null);
    @memset(wire[2..102], 'a');
    _ = reader.push(wire[0..102]);
    try testing.expectEqual(@as(?Message, null), try reader.next());
    _ = header(wire[0..max_header], .continuation, true, 53, null);
    _ = reader.push(wire[0..2]);
    try testing.expectEqual(@as(?Message, null), try reader.next());
    var over: Reader = .init(.client, &storage);
    _ = header(wire[0..max_header], .binary, false, 100, null);
    _ = over.push(wire[0..102]);
    _ = try over.next();
    _ = header(wire[0..max_header], .continuation, true, 54, null);
    _ = over.push(wire[0..2]);
    try testing.expectError(error.MessageTooLong, over.next());
}

test "a ping queues a pong and a close queues its echo, as set_additional does" {
    var storage: [256]u8 = undefined;
    var reader: Reader = .init(.client, &storage);
    _ = reader.push("\x89\x01a\x89\x01b");
    _ = try reader.next();
    _ = try reader.next();
    // The second pong replaces the first.
    try testing.expectEqual(Opcode.pong, reader.reply.?.opcode);
    try testing.expectEqualStrings("b", reader.reply.?.bytes());
    // A close with 1005, which no peer may send, is echoed as 1002 with its reason.
    _ = reader.push("\x88\x02\x03\xed");
    const close = (try reader.next()).?.close.?;
    try testing.expectEqual(@as(u16, 1002), close.code);
    try testing.expectEqualStrings(protocol_violation, close.reason);
    try testing.expectEqualStrings("\x03\xeaProtocol violation", reader.reply.?.bytes());
    try testing.expectEqual(State.closed_by_peer, reader.state);
    // A ping after the peer closed is not read, and the end of input is clean.
    _ = reader.push("\x89\x00");
    try testing.expectError(error.ReceivedAfterClosing, reader.next());
    try reader.finish();
}

test "a close we send is acknowledged by the peer's close" {
    var storage: [256]u8 = undefined;
    var reader: Reader = .init(.client, &storage);
    try testing.expect(reader.sendClose());
    try testing.expect(!reader.sendClose());
    try testing.expectError(error.ResetWithoutClosingHandshake, reader.finish());
    // A ping while closing is returned without a pong, then the peer's 1000 acknowledges.
    _ = reader.push("\x89\x00\x88\x02\x03\xe8");
    try testing.expectEqualStrings("ping ", describe((try reader.next()).?));
    try testing.expectEqual(@as(?Reply, null), reader.reply);
    try testing.expectEqual(@as(u16, 1000), (try reader.next()).?.close.?.code);
    try testing.expectEqual(State.close_acknowledged, reader.state);
    try reader.finish();
    // A close with no payload is echoed with none.
    var other: Reader = .init(.client, &storage);
    _ = other.push("\x88\x00");
    try testing.expectEqual(@as(?Close, null), (try other.next()).?.close);
    try testing.expectEqual(Opcode.close, other.reply.?.opcode);
    try testing.expectEqual(@as(u8, 0), other.reply.?.payload_len);
    // Every allowed and refused class of close code, both sides of each bound.
    for ([_]u16{
        999,
        1000,
        1004,
        1005,
        1006,
        1007,
        1014,
        1015,
        1016,
        2999,
        3000,
        4999,
        5000,
    }, [_]bool{
        false,
        true,
        true,
        false,
        false,
        true,
        true,
        false,
        false,
        false,
        true,
        true,
        false,
    }) |code, ok| {
        try testing.expectEqual(ok, allowed(code));
    }
}

/// Reads `chunks` as the host does: push what fits, take every message and write its reply, and
/// push the rest. Returns each message, each reply, and the first error, one per line.
fn transcript(gpa: std.mem.Allocator, role: Role, chunks: []const []const u8) ![]const u8 {
    var storage: [512]u8 = undefined;
    var reader: Reader = .init(role, &storage);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (chunks) |chunk| {
        var rest = chunk;
        while (true) {
            const took = reader.push(rest);
            rest = rest[took..];
            var progressed = took > 0;
            while (true) {
                const message = reader.next() catch |err| {
                    try out.print(gpa, "error {t}\n", .{err});
                    return out.toOwnedSlice(gpa);
                } orelse break;
                progressed = true;
                switch (message) {
                    .text => |t| try out.print(gpa, "text {s}\n", .{t}),
                    .binary => |b| try out.print(gpa, "binary {x}\n", .{b}),
                    .ping => |p| try out.print(gpa, "ping {x}\n", .{p}),
                    .pong => |p| try out.print(gpa, "pong {x}\n", .{p}),
                    .close => |c| if (c) |v| try out.print(
                        gpa,
                        "close {d} {x}\n",
                        .{ v.code, v.reason },
                    ) else try out.print(gpa, "close\n", .{}),
                }
                if (reader.reply) |reply| try out.print(
                    gpa,
                    "reply {t} {x}\n",
                    .{ reply.opcode, reply.bytes() },
                );
                reader.reply = null;
            }
            if (rest.len == 0) break;
            // The buffer is full and holds no whole frame, which `next` must have refused.
            if (!progressed) return error.TestUnexpectedResult;
        }
    }
    return out.toOwnedSlice(gpa);
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    const role: Role = if (smith.value(bool)) .server else .client;
    var wire_buffer: [2048]u8 = undefined;
    const wire = wire_buffer[0..smith.slice(&wire_buffer)];
    var a = smith.value(u16) % (wire.len + 1);
    var b = smith.value(u16) % (wire.len + 1);
    if (a > b) std.mem.swap(@TypeOf(a), &a, &b);
    const whole = try transcript(testing.allocator, role, &.{wire});
    defer testing.allocator.free(whole);
    const split = try transcript(testing.allocator, role, &.{ wire[0..a], wire[a..b], wire[b..] });
    defer testing.allocator.free(split);
    try testing.expectEqualStrings(whole, split);
}

/// A corpus entry as `fuzzOne` reads it through `Smith`: the role as a little-endian u64 (1 for
/// server), the wire's length as a u32, the wire, then each split point as a u64.
fn corpusEntry(
    comptime server: bool,
    comptime wire: []const u8,
    comptime a: u64,
    comptime b: u64,
) *const [wire.len + 28]u8 {
    const le = std.mem.nativeToLittle;
    const bytes = comptime std.mem.toBytes(
        le(u64, @intFromBool(server)),
    ) ++ std.mem.toBytes(le(u32, wire.len)) ++
        wire[0..wire.len].* ++ std.mem.toBytes(le(u64, a)) ++ std.mem.toBytes(le(u64, b));
    return &bytes;
}

test "fuzz: a reader fed three chunks reads what it reads from the whole input" {
    // Fuzzed with `zig build fuzz --fuzz=N`. Without it, the corpus runs once: the RFC 6455
    // section 5.7 frames, a fragmented message around a ping, a close, a frame larger than the
    // buffer, and fragments that leave no room for the next header.
    try testing.fuzz({}, fuzzOne, .{
        .corpus = &.{
            corpusEntry(false, "\x81\x05Hello\x01\x03Hel\x89\x01p\x80\x02lo", 3, 9),
            corpusEntry(
                true,
                "\x81\x85\x37\xfa\x21\x3d\x7f\x9f\x4d\x51\x58\x8a\x85\x37\xfa\x21\x3d\x7f\x9f\x4d" ++
                    "\x51\x58",
                5,
                12,
            ),
            corpusEntry(false, "\x88\x02\x03\xe8\x81\x01x", 1, 4),
            corpusEntry(false, "\x82\x7e\x02\x00" ++ @as([512]u8, @splat(7)), 3, 300),
            // Two fragments leave 4 bytes of the buffer, and the next frame's header needs 10.
            corpusEntry(
                false,
                "\x02\x7e\x01\xf4" ++ @as([500]u8, @splat(7)) ++ "\x00\x08" ++ @as([8]u8, @splat(7)) ++
                    "\x80\x7f" ++ @as([7]u8, @splat(0)) ++ "\x01x",
                3,
                300,
            ),
        },
    });
}
