//! JSON output into a caller-owned buffer. Pure and allocation-free: the caller sizes the buffer
//! at open, and a full buffer is `error.Full`, never a reallocation. Readers use `parse` below
//! over a fixed scratch buffer or an arena (see the reducers), with the `String` and `Uint` field
//! types.
//!
//! Escaping follows RFC 8259 section 7 and matches `serde_json`'s output: `"` `\` and
//! the controls `\b \f \n \r \t` get short escapes, other bytes below 0x20 get `\u00XX`, and
//! everything else, including non-ASCII UTF-8, is copied as is.
const std = @import("std");

pub const Error = error{Full};

/// The length of the prefix of `text` that needs no escape in a JSON string: no quote, no
/// backslash, and no control byte. Scans a vector at a time.
pub fn plainLen(text: []const u8) usize {
    const n = comptime std.simd.suggestVectorLength(u8) orelse 1;
    const V = @Vector(n, u8);
    var i: usize = 0;
    while (n > 1 and i + n <= text.len) : (i += n) {
        const chunk: V = text[i..][0..n].*;
        const special = (chunk < @as(V, @splat(0x20))) | (chunk == @as(V, @splat('"'))) |
            (chunk == @as(V, @splat('\\')));
        if (std.simd.firstTrue(special)) |at| return i + at;
    }
    std.debug.assert(i <= text.len);
    for (text[i..], i..) |c, at| if (c < 0x20 or c == '"' or c == '\\') return at;
    return text.len;
}

pub const Out = struct {
    buffer: []u8,
    len: u32 = 0,

    pub fn init(buffer: []u8) Out {
        return .{ .buffer = buffer };
    }

    pub fn written(self: *const Out) []const u8 {
        std.debug.assert(self.len <= self.buffer.len);
        return self.buffer[0..self.len];
    }

    /// Bytes copied verbatim. The caller vouches that they are valid JSON in this position.
    pub fn raw(self: *Out, bytes: []const u8) Error!void {
        std.debug.assert(self.len <= self.buffer.len);
        if (self.buffer.len - self.len < bytes.len) return error.Full;
        @memcpy(self.buffer[self.len..][0..bytes.len], bytes);
        self.len += @intCast(bytes.len);
        std.debug.assert(self.len <= self.buffer.len);
    }

    pub fn byte(self: *Out, c: u8) Error!void {
        std.debug.assert(self.len <= self.buffer.len);
        if (self.len == self.buffer.len) return error.Full;
        self.buffer[self.len] = c;
        self.len += 1;
        std.debug.assert(self.buffer[self.len - 1] == c);
    }

    /// A quoted, escaped string.
    pub fn string(self: *Out, text: []const u8) Error!void {
        const before = self.len;
        try self.byte('"');
        try self.escaped(text);
        try self.byte('"');
        std.debug.assert(self.len >= before + text.len + 2);
        std.debug.assert(self.buffer[before] == '"');
    }

    /// The escaped body of a string, without quotes. Lets a caller build one string from parts.
    pub fn escaped(self: *Out, text: []const u8) Error!void {
        // The bytes after the last escape, which `raw` copies at the next escape or the end.
        var rest = text;
        const before = self.len;
        const start = plainLen(text);
        for (text[start..], start..) |c, i| {
            const short: ?u8 = switch (c) {
                '"' => '"',
                '\\' => '\\',
                '\n' => 'n',
                '\r' => 'r',
                '\t' => 't',
                0x08 => 'b',
                0x0c => 'f',
                else => null,
            };
            if (short == null and c >= 0x20) continue;
            std.debug.assert(rest.len >= text.len - i);
            try self.raw(rest[0 .. rest.len - (text.len - i)]);
            rest = text[i + 1 ..];
            if (short) |s| {
                try self.raw(&.{ '\\', s });
            } else {
                const hex = "0123456789abcdef";
                try self.raw(&.{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0xf] });
            }
        }
        try self.raw(rest);
        std.debug.assert(self.len - before >= text.len);
    }

    pub fn int(self: *Out, value: u64) Error!void {
        var digits: [20]u8 = undefined;
        var i: u32 = digits.len;
        var v = value;
        while (true) {
            // The largest `u64` has 20 digits, so the loop ends before `i` passes zero.
            std.debug.assert(i > 0);
            i -= 1;
            digits[i] = '0' + @as(u8, @intCast(v % 10));
            v /= 10;
            if (v == 0) break;
        }
        if (value > 0) std.debug.assert(digits[i] != '0');
        try self.raw(digits[i..]);
    }

    /// `"name":` for an object field. `name` is a literal and is not escaped.
    pub fn key(self: *Out, name: []const u8) Error!void {
        std.debug.assert(name.len > 0);
        std.debug.assert(std.mem.indexOfScalar(u8, name, '"') == null);
        try self.byte('"');
        try self.raw(name);
        try self.raw("\":");
    }
};

// Field types for `std.json` typed parsing that keep its f128 float parser, about 8 KB of wasm,
// out of the build. `std.json` reads an integer field through an f128 parse when it is not plain
// digits, so `1e3` reads as 1000, and it reads a `[]const u8` field from either a string or an
// array of byte numbers, which goes through that same integer parse.

/// A field of any JSON value, null included, kept as its bytes in the input. Its default, empty
/// bytes, means the key was absent.
pub const Raw = struct {
    bytes: []const u8 = "",
};

/// A string field that accepts only a JSON string, not an array of byte numbers.
pub const String = struct {
    value: []const u8,

    pub fn jsonParse(
        gpa: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!String {
        return switch (try source.nextAllocMax(gpa, options.allocate.?, options.max_value_len.?)) {
            inline .string, .allocated_string => |slice| .{ .value = slice },
            else => error.UnexpectedToken,
        };
    }
};

/// A field that holds a string or a `T`, as a message's `content` is text or a list of parts.
pub fn StringOr(comptime T: type) type {
    return union(enum) {
        string: []const u8,
        other: T,

        /// Marks the type for `parse`, which `@hasDecl` sees only when public.
        pub const other_type = T;
    };
}

/// An unsigned integer field that accepts only plain decimal digits. A sign, fraction, or
/// exponent is `error.InvalidNumber` and a value past `T` is `error.Overflow`, both in
/// `std.json`'s error set.
pub fn Uint(comptime T: type) type {
    return struct {
        value: T,

        /// Marks the type for `parse`, which `@hasDecl` sees only when public.
        pub const uint_type = T;

        pub fn jsonParse(
            gpa: std.mem.Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!@This() {
            const token = try source.nextAllocMax(gpa, .alloc_if_needed, options.max_value_len.?);
            defer switch (token) {
                inline .allocated_number, .allocated_string => |slice| gpa.free(slice),
                else => {},
            };
            const digits = switch (token) {
                inline .number, .allocated_number => |slice| slice,
                else => return error.UnexpectedToken,
            };
            comptime std.debug.assert(@typeInfo(T).int.signedness == .unsigned);
            var value: T = 0;
            for (digits) |c| {
                if (c < '0' or c > '9') return error.InvalidNumber;
                value = try std.math.add(T, try std.math.mul(T, value, 10), c - '0');
            }
            if (digits.len == 1) std.debug.assert(value <= 9);
            return .{ .value = value };
        }
    };
}

pub const ParseError = std.json.ParseError(std.json.Scanner);

/// Parses `bytes` as one JSON value into `T`, as `std.json.parseFromSliceLeaky` does with
/// `.ignore_unknown_fields = true` and its other defaults: an unknown key is skipped, a repeated
/// key is `error.DuplicateField`, null reads as null for an optional, a field without a default
/// is required, and no value is longer than `bytes`. `T` is built from `String`, `Uint`,
/// `StringOr`, `bool`, optionals, slices, and structs of them. One loop over the keys at runtime replaces std.json's
/// inlined comparison and parse per field, so each struct costs one switch. Allocations go to
/// `gpa` untracked, so it is an arena or a fixed buffer.
pub fn parse(comptime T: type, gpa: std.mem.Allocator, bytes: []const u8) ParseError!T {
    var source: Source = .{
        .scanner = .initCompleteInput(gpa, bytes),
        .gpa = gpa,
    };
    std.debug.assert(source.scanner.input.len == bytes.len);
    defer source.scanner.deinit();
    const result = try parseValue(T, &source);
    if (try source.scanner.next() != .end_of_document) return error.UnexpectedToken;
    std.debug.assert(source.scanner.cursor <= bytes.len);
    return result;
}

const Source = struct {
    scanner: std.json.Scanner,
    gpa: std.mem.Allocator,

    /// The next string or number token, which may be allocated when it holds escapes. No value
    /// is longer than the input.
    fn text(self: *Source) ParseError!std.json.Token {
        std.debug.assert(self.scanner.cursor <= self.scanner.input.len);
        return self.scanner.nextAllocMax(self.gpa, .alloc_if_needed, self.scanner.input.len);
    }
};

fn parseValue(comptime T: type, source: *Source) ParseError!T {
    if (T == Raw) {
        // The peek skips the whitespace before the value, so the cursor is at its first byte.
        _ = try source.scanner.peekNextTokenType();
        const start = source.scanner.cursor;
        try source.scanner.skipValue();
        std.debug.assert(start < source.scanner.cursor);
        return .{ .bytes = source.scanner.input[start..source.scanner.cursor] };
    }
    if (T == String) return switch (try source.text()) {
        .string, .allocated_string => |slice| .{ .value = slice },
        else => error.UnexpectedToken,
    };
    if (@typeInfo(T) == .@"union") {
        if (try source.scanner.peekNextTokenType() != .string) return .{
            .other = try parseValue(T.other_type, source),
        };
        return .{ .string = (try parseValue(String, source)).value };
    }
    if (T == bool) return switch (try source.scanner.next()) {
        .true => true,
        .false => false,
        else => error.UnexpectedToken,
    };
    switch (@typeInfo(T)) {
        .optional => |info| {
            if (try source.scanner.peekNextTokenType() == .null) {
                _ = try source.scanner.next();
                return null;
            }
            return try parseValue(info.child, source);
        },
        .@"struct" => {
            if (@hasDecl(T, "uint_type")) return .{
                .value = std.math.cast(
                    T.uint_type,
                    try parseDigits(source),
                ) orelse return error.Overflow,
            };
            if (std.meta.hasFn(T, "jsonParse")) @compileError(
                "json.parse does not read " ++ @typeName(T),
            );
            return parseObject(T, source);
        },
        .pointer => |info| {
            if (info.size != .slice) @compileError("json.parse does not read " ++ @typeName(T));
            if (try source.scanner.next() != .array_begin) return error.UnexpectedToken;
            var list: std.ArrayList(info.child) = .empty;
            while (try source.scanner.peekNextTokenType() != .array_end) {
                try list.append(source.gpa, try parseValue(info.child, source));
            }
            _ = try source.scanner.next();
            return list.items;
        },
        else => @compileError("json.parse does not read " ++ @typeName(T)),
    }
}

fn parseObject(comptime T: type, source: *Source) ParseError!T {
    const Key = std.meta.FieldEnum(T);
    const info = @typeInfo(T).@"struct";
    var result: T = undefined;
    var seen: std.EnumSet(Key) = .empty;
    if (try source.scanner.next() != .object_begin) return error.UnexpectedToken;
    while (true) {
        const name = switch (try source.text()) {
            .string, .allocated_string => |slice| slice,
            .object_end => break,
            else => return error.UnexpectedToken,
        };
        const key = std.meta.stringToEnum(Key, name) orelse {
            try source.scanner.skipValue();
            continue;
        };
        if (seen.contains(key)) return error.DuplicateField;
        seen.insert(key);
        std.debug.assert(seen.contains(key));
        switch (key) {
            inline else => |k| @field(
                result,
                @tagName(k),
            ) = try parseValue(@FieldType(T, @tagName(k)), source),
        }
    }
    inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
        if (!seen.contains(@field(Key, name))) @field(
            result,
            name,
        ) = attrs.defaultValue(F) orelse return error.MissingField;
    }
    return result;
}

/// Plain decimal digits only, as `Uint.jsonParse` reads them. One `u64` reader serves every
/// `Uint` width, and the caller narrows.
fn parseDigits(source: *Source) ParseError!u64 {
    const digits = switch (try source.text()) {
        .number, .allocated_number => |slice| slice,
        else => return error.UnexpectedToken,
    };
    std.debug.assert(digits.len > 0);
    var value: u64 = 0;
    for (digits) |c| {
        if (c < '0' or c > '9') return error.InvalidNumber;
        value = try std.math.add(u64, try std.math.mul(u64, value, 10), c - '0');
    }
    if (digits.len == 1) std.debug.assert(value <= 9);
    return value;
}

const testing = std.testing;

test "escaping matches serde_json byte for byte" {
    var buffer: [128]u8 = undefined;
    var out: Out = .init(&buffer);
    // Every short escape, a bare control as \u00XX, DEL and UTF-8 copied through.
    try out.string("a\"b\\c\nd\re\tf\x08g\x0ch\x01i\x1fj\x7fk\u{e9}l");
    try testing.expectEqualStrings(
        "\"a\\\"b\\\\c\\nd\\re\\tf\\bg\\fh\\u0001i\\u001fj\x7fk\u{e9}l\"",
        out.written(),
    );
}

test "escaping agrees with std.json for every byte" {
    // `std.json`'s writer is an independent implementation of the same RFC rules.
    var all: [256]u8 = undefined;
    for (&all, 0..) |*c, i| c.* = @intCast(i);
    const ascii = all[0..128];
    var buffer: [1024]u8 = undefined;
    var out: Out = .init(&buffer);
    try out.string(ascii);
    const expected = try std.json.Stringify.valueAlloc(
        testing.allocator,
        @as([]const u8, ascii),
        .{},
    );
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, out.written());
}

test "a full buffer fails without writing past it" {
    var buffer: [4]u8 = undefined;
    var out: Out = .init(&buffer);
    try testing.expectError(error.Full, out.string("abcd"));
    try testing.expect(out.len <= buffer.len);
}

test "parse follows std.json's typed rules for every field kind" {
    // `std.json` is the independent reader: each input goes through both parsers, and the expected
    // value or error is written out here as well. The likely mistakes are a repeated key that
    // overwrites, a missing field read as undefined, and a number or array that slips through.
    const Item = struct { name: String };
    const T = struct {
        type: String,
        text: ?String = null,
        count: ?Uint(u32) = null,
        flag: bool = false,
        items: ?[]const Item = null,
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const std_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const rejected = [_]struct { []const u8, ParseError }{
        .{ "{\"type\":\"a\",\"type\":\"b\"}", error.DuplicateField },
        .{ "{\"text\":\"x\"}", error.MissingField },
        .{ "{\"type\":\"a\",\"count\":1e3}", error.InvalidNumber },
        .{ "{\"type\":\"a\",\"count\":4294967296}", error.Overflow },
        .{ "{\"type\":[104,105]}", error.UnexpectedToken },
        .{ "{\"type\":null}", error.UnexpectedToken },
    };
    for (rejected) |case| {
        try testing.expectError(
            case[1],
            std.json.parseFromSliceLeaky(T, gpa, case[0], std_options),
        );
        try testing.expectError(case[1], parse(T, gpa, case[0]));
    }

    const input = "{\"other\":{\"type\":[1]},\"type\":\"a\\nb\",\"text\":null,\"count\":42949672" ++
        "95,\"flag\":true,\"items\":[{\"name\":\"x\"},{\"name\":\"y\"}]}";
    const ours = try parse(T, gpa, input);
    const theirs = try std.json.parseFromSliceLeaky(T, gpa, input, std_options);
    for ([_]T{ ours, theirs }) |v| {
        try testing.expectEqualStrings("a\nb", v.type.value);
        try testing.expectEqual(null, v.text);
        try testing.expectEqual(4294967295, v.count.?.value);
        try testing.expect(v.flag);
        try testing.expectEqual(2, v.items.?.len);
        try testing.expectEqualStrings("y", v.items.?[1].name.value);
    }
    const defaults = try parse(T, gpa, "{\"type\":\"a\"}");
    try testing.expectEqual(null, defaults.count);
    try testing.expect(!defaults.flag);
}

test "parse reads an escaped string as long as its input, past the scanner's 4 MiB default" {
    // An escaped string must be copied, and `nextAlloc` caps the copy at 4 MiB where
    // `parseFromSliceLeaky` allows the whole input.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const len = std.json.default_max_value_len + 1;
    const input = try arena.allocator().alloc(u8, len + "{\"type\":\"\\n\"}".len - 1);
    @memcpy(input[0..11], "{\"type\":\"\\n");
    @memset(input[11 .. input.len - 2], 'a');
    @memcpy(input[input.len - 2 ..], "\"}");
    const result = try parse(struct { type: String }, arena.allocator(), input);
    try testing.expectEqual(len, result.type.value.len);
    try testing.expectEqual('\n', result.type.value[0]);
}

test "a raw field keeps any value's bytes, and null is a value, not an absent key" {
    var buf: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const T = struct { a: Raw = .{}, b: Raw = .{}, c: Raw = .{}, d: Raw = .{}, e: Raw = .{} };
    // A number ends at its delimiter, and whitespace around a value stays outside it.
    const got = try parse(
        T,
        fba.allocator(),
        "{\"a\" : 12 ,\"b\":null,\"c\":{\"x\":[1,\"]\"]},\"d\":\"s\\\"\"}",
    );
    try std.testing.expectEqualStrings("12", got.a.bytes);
    try std.testing.expectEqualStrings("null", got.b.bytes);
    try std.testing.expectEqualStrings("{\"x\":[1,\"]\"]}", got.c.bytes);
    try std.testing.expectEqualStrings("\"s\\\"\"", got.d.bytes);
    try std.testing.expectEqualStrings("", got.e.bytes);
}

/// Pieces of a document for `fuzzOne`. A random text of them reaches the typed reader far more often than
/// random bytes do.
const fuzz_pieces = [_][]const u8{
    "{",                  "}",           "[",                    "]",
    ":",                  ",",           " ",                    "\n",
    "\"type\"",           "\"text\"",    "\"count\"",            "\"flag\"",
    "\"items\"",          "\"name\"",    "\"\\u0074ype\"",       "\"other\"",
    "null",               "true",        "false",                "0",
    "4294967295",         "4294967296",  "18446744073709551616", "1e3",
    "-1",                 "01",          "1.0",                  "\"a\\nb\"",
    "\"\\ud83d\\ude00\"", "\"\\ud800\"", "\"\xff\"",             "\"\x01\"",
    "{\"type\":\"a\"",    "{\"name\":",  "\"items\":[",          "\"other\":{\"type\":[1]},",
};

test "fuzz: strings and typed objects read as std.json reads them" {
    // Fuzzed with `zig build fuzz --fuzz`. Without it, the corpus runs once: a whole object, a
    // repeated key, a lone surrogate, a number past `u32`, a repeated key that no field reads, and
    // text with every kind of escape.
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        fuzzEntry("", &.{ 32, 5, 11, 4, 17, 5, 34, 33, 27, 1, 3, 1 }),
        fuzzEntry("", &.{ 32, 5, 8, 4, 16, 1 }),
        fuzzEntry("", &.{ 0, 8, 4, 29, 1 }),
        fuzzEntry("", &.{ 32, 5, 10, 4, 21, 1 }),
        fuzzEntry("", &.{ 32, 5, 15, 4, 19, 5, 15, 4, 16, 1 }),
        fuzzEntry("a\"b\\c\n\x01\x7f\u{e9} and thirty-two plain bytes after", &.{17}),
    } });
}

/// A corpus entry as `fuzzOne` reads it: a text, then the count of pieces and each piece.
fn fuzzEntry(comptime text: []const u8, comptime pieces: []const u8) []const u8 {
    const entry = comptime blk: {
        var bytes: []const u8 = std.mem.toBytes(std.mem.nativeToLittle(u32, text.len)) ++ text;
        bytes = bytes ++ std.mem.toBytes(std.mem.nativeToLittle(u64, pieces.len));
        for (pieces) |p| bytes = bytes ++ std.mem.toBytes(std.mem.nativeToLittle(u64, p));
        break :blk bytes[0..bytes.len].*;
    };
    return &entry;
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var text_buffer: [256]u8 = undefined;
    const text = text_buffer[0..smith.slice(&text_buffer)];
    try expectEscaped(arena.allocator(), text);
    try expectRead(arena.allocator(), text);

    var document: std.ArrayList(u8) = .empty;
    const count = smith.valueRangeAtMost(u8, 0, 40);
    for (0..count) |_| {
        const piece = smith.valueRangeLessThan(u8, 0, fuzz_pieces.len);
        try document.appendSlice(arena.allocator(), fuzz_pieces[piece]);
    }
    try expectRead(arena.allocator(), document.items);
}

/// `text` as `Out` writes it, against std.json's writer, and in a buffer one byte too small.
fn expectEscaped(arena: std.mem.Allocator, text: []const u8) !void {
    const plain = for (text, 0..) |c, i| {
        if (c < 0x20 or c == '"' or c == '\\') break i;
    } else text.len;
    try testing.expectEqual(plain, plainLen(text));
    // std.json writes text that is no UTF-8 as an array of numbers.
    if (!std.unicode.utf8ValidateSlice(text)) return;
    const want = try std.json.Stringify.valueAlloc(arena, text, .{});
    const buffer = try arena.alloc(u8, want.len + 1);
    @memset(buffer, 0xaa);
    var out: Out = .init(buffer[0..want.len]);
    try out.string(text);
    try testing.expectEqualStrings(want, out.written());
    var short: Out = .init(buffer[0 .. want.len - 1]);
    try testing.expectError(error.Full, short.string(text));
    try testing.expectEqual(0xaa, buffer[want.len]);
}

/// `bytes` as `parse` reads them, against std.json's reader of the same type.
fn expectRead(arena: std.mem.Allocator, bytes: []const u8) !void {
    const Item = struct { name: String };
    const T = struct {
        type: String,
        text: ?String = null,
        count: ?Uint(u32) = null,
        flag: bool = false,
        items: ?[]const Item = null,
    };
    const theirs = std.json.parseFromSliceLeaky(T, arena, bytes, .{
        .ignore_unknown_fields = true,
        .max_value_len = @max(bytes.len, 1),
    });
    const ours = parse(T, arena, bytes);
    const want = theirs catch {
        // Both refuse the same documents. Which rule fails first can differ between them.
        try testing.expect(std.meta.isError(ours));
        return;
    };
    const got = try ours;
    try testing.expectEqualDeep(want, got);

    // A raw member keeps the bytes of its value, which read alone as the value read in place.
    const RawType = struct { type: Raw = .{}, items: Raw = .{} };
    const raw = try parse(RawType, arena, bytes);
    // A `Value` refuses a key that repeats anywhere, also one that a typed reader skips.
    const Value = std.json.Value;
    const last: std.json.ParseOptions = .{ .duplicate_field_behavior = .use_last };
    const whole = try std.json.parseFromSliceLeaky(Value, arena, bytes, last);
    const kept = [_][]const u8{ raw.type.bytes, raw.items.bytes };
    for ([_][]const u8{ "type", "items" }, kept) |name, member| {
        const value = whole.object.get(name) orelse {
            try testing.expectEqual(0, member.len);
            continue;
        };
        const alone = try std.json.parseFromSliceLeaky(Value, arena, member, last);
        const a = try std.json.Stringify.valueAlloc(arena, value, .{});
        const b = try std.json.Stringify.valueAlloc(arena, alone, .{});
        try testing.expectEqualStrings(a, b);
    }
}
