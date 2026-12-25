//! Checks a structured output against the session's JSON Schema, as the `StructuredOutput` tool
//! of Claude Code 2.1.325 does. Claude Code compiles the schema with ajv 8 (`allErrors`,
//! `validateFormats: false`) and joins every error as `<instancePath or root>: <message>` with
//! ", ", adding the value's length or the allowed values to some messages (`je` in the bundled
//! JavaScript). This module follows ajv's keyword order and English messages for the draft-07
//! keywords below, which covers the schemas Zod and Pydantic emit.
//!
//! Differences from ajv, each stated here: `pattern`, `patternProperties`, `multipleOf`,
//! `uniqueItems`, tuple `items`, `not`, `if`, and the other keywords outside `keywords` make the
//! schema invalid, where ajv runs them. Numbers compare as exact decimals, where JavaScript rounds
//! to doubles, and print with their decimal digits, where JavaScript rounds to 17. A string's
//! length counts code points, as Claude Code's `(got N)` does, where ajv's own limit also counts
//! code points. At most `max_errors` errors are reported.
//!
//! The checker uses no recursion: one explicit stack of frames in an arena, bounded by
//! `max_frames`, walks the schema and the value in ajv's order.
const std = @import("std");

pub const Error = error{ OutOfMemory, InvalidSchema, InvalidValue, TooComplex };

/// The most errors one check reports.
pub const max_errors: u32 = 100;
/// The most frames one check walks, which bounds a schema that refers to itself.
pub const max_frames: u32 = 1 << 18;
/// The deepest nesting a schema or value may have.
pub const max_depth: u32 = 64;

const Value = union(enum) {
    null,
    bool: bool,
    /// The number's literal, valid JSON.
    number: []const u8,
    /// The decoded string.
    string: []const u8,
    array: []const Value,
    object: []const Member,
};

const Member = struct { key: []const u8, value: Value };

/// The keywords a schema may hold. Annotations are allowed and ignored, and so is `format`,
/// since Claude Code turns off format validation.
const keywords = [_][]const u8{
    "$ref",                 "const",       "enum",             "anyOf",            "oneOf",         "allOf",
    "maximum",              "minimum",     "exclusiveMaximum", "exclusiveMinimum", "maxLength",     "minLength",
    "maxItems",             "minItems",    "items",            "maxProperties",    "minProperties", "required",
    "additionalProperties", "properties",  "type",             "$schema",          "$id",           "$comment",
    "$defs",                "definitions", "title",            "description",      "default",       "examples",
    "format",               "deprecated",  "readOnly",         "writeOnly",
};

const Group = enum { number, string, array, object };

/// Each type group's keywords, in ajv's rule order. `format` checks nothing, but ajv counts it
/// among a number's and a string's rules, which decides where a type error comes.
const group_keywords = [_][]const []const u8{
    &.{ "maximum", "minimum", "exclusiveMaximum", "exclusiveMinimum", "format" },
    &.{ "maxLength", "minLength", "format" },
    &.{ "maxItems", "minItems", "items" },
    &.{ "maxProperties", "minProperties", "required", "additionalProperties", "properties" },
};

/// Parses `bytes` as one JSON value into `arena`, without recursion.
fn parse(arena: std.mem.Allocator, bytes: []const u8) error{ OutOfMemory, Invalid }!Value {
    // Below 4 GiB of text, every length and count in the value fits a u32.
    if (bytes.len > std.math.maxInt(u32)) return error.Invalid;
    var scanner: std.json.Scanner = .initCompleteInput(arena, bytes);
    var stack: std.ArrayList(Open) = .empty;
    var keys: std.ArrayList(?[]const u8) = .empty;
    while (true) {
        const token = scanner.nextAlloc(arena, .alloc_always) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Invalid,
        };
        const value: Value = switch (token) {
            .object_begin, .array_begin => {
                if (stack.items.len >= max_depth) return error.Invalid;
                try stack.append(arena, .{ .object = token == .object_begin });
                try keys.append(arena, null);
                continue;
            },
            .object_end, .array_end => blk: {
                const open = stack.pop().?;
                _ = keys.pop();
                break :blk if (open.object) .{
                    .object = open.members.items,
                } else .{ .array = open.items.items };
            },
            .allocated_string => |s| str: {
                if (stack.items.len > 0 and stack.items[stack.items.len - 1].object and
                    keys.items[keys.items.len - 1] == null)
                {
                    keys.items[keys.items.len - 1] = s;
                    continue;
                }
                break :str .{ .string = s };
            },
            .allocated_number => |n| .{ .number = n },
            .true => .{ .bool = true },
            .false => .{ .bool = false },
            .null => .null,
            .end_of_document => return error.Invalid,
            else => unreachable,
        };
        if (stack.items.len == 0) {
            const end = scanner.next() catch return error.Invalid;
            if (end != .end_of_document) return error.Invalid;
            return value;
        }
        try add(arena, &stack.items[stack.items.len - 1], &keys.items[keys.items.len - 1], value);
    }
}

const Open = struct {
    object: bool,
    items: std.ArrayList(Value) = .empty,
    members: std.ArrayList(Member) = .empty,
};

/// Adds a value to the open array or object. A repeated key keeps its first place and takes the
/// last value, as `JSON.parse` does.
fn add(
    arena: std.mem.Allocator,
    open: *Open,
    key: *?[]const u8,
    value: Value,
) error{OutOfMemory}!void {
    if (!open.object) return open.items.append(arena, value);
    const name = key.*.?;
    key.* = null;
    for (open.members.items) |*m| if (std.mem.eql(u8, m.key, name)) {
        m.value = value;
        return;
    };
    try open.members.append(arena, .{ .key = name, .value = value });
}

fn get(object: Value, key: []const u8) ?*const Value {
    if (object != .object) return null;
    for (object.object) |*m| if (std.mem.eql(u8, m.key, key)) return &m.value;
    return null;
}

/// A JSON number as `digits` times ten to `exp`, with neither leading nor trailing zeros in
/// `digits`. Zero has no digits.
const Decimal = struct {
    negative: bool,
    digits: []const u8,
    exp: i64,

    fn of(arena: std.mem.Allocator, literal: []const u8) error{OutOfMemory}!Decimal {
        // A literal lies in text that `parse` bounds below 4 GiB.
        std.debug.assert(literal.len <= std.math.maxInt(u32));
        var i: u32 = 0;
        const negative = literal[0] == '-';
        if (negative) i = 1;
        var digits: std.ArrayList(u8) = .empty;
        var exp: i64 = 0;
        var fraction = false;
        while (i < literal.len) : (i += 1) switch (literal[i]) {
            '0'...'9' => |c| {
                try digits.append(arena, c);
                if (fraction) exp -= 1;
            },
            '.' => fraction = true,
            'e', 'E' => {
                exp +|= std.fmt.parseInt(i64, literal[i + 1 ..], 10) catch std.math.maxInt(i32);
                break;
            },
            else => unreachable,
        };
        var d = digits.items;
        while (d.len > 0 and d[0] == '0') d = d[1..];
        while (d.len > 0 and d[d.len - 1] == '0') : (exp += 1) d = d[0 .. d.len - 1];
        return .{ .negative = negative and d.len > 0, .digits = d, .exp = exp };
    }

    /// The position of the decimal point after the first digit, as JavaScript's `n`.
    fn point(self: Decimal) i64 {
        return @as(i64, @intCast(self.digits.len)) + self.exp;
    }

    fn order(a: Decimal, b: Decimal) std.math.Order {
        if (a.negative != b.negative) return if (a.negative) .lt else .gt;
        const magnitude = orderMagnitude(a, b);
        return if (a.negative) magnitude.invert() else magnitude;
    }

    fn orderMagnitude(a: Decimal, b: Decimal) std.math.Order {
        if (a.digits.len == 0 or b.digits.len == 0) return std.math.order(
            a.digits.len,
            b.digits.len,
        );
        if (a.point() != b.point()) return std.math.order(a.point(), b.point());
        const n = @max(a.digits.len, b.digits.len);
        for (0..n) |i| {
            const x: u8 = if (i < a.digits.len) a.digits[i] else '0';
            const y: u8 = if (i < b.digits.len) b.digits[i] else '0';
            if (x != y) return std.math.order(x, y);
        }
        return .eq;
    }

    fn integer(self: Decimal) bool {
        return self.digits.len == 0 or self.exp >= 0;
    }

    /// Writes the number as JavaScript's `Number.prototype.toString` does.
    fn write(
        self: Decimal,
        out: *std.ArrayList(u8),
        arena: std.mem.Allocator,
    ) error{OutOfMemory}!void {
        if (self.digits.len == 0) return out.append(arena, '0');
        if (self.negative) try out.append(arena, '-');
        const k: i64 = @intCast(self.digits.len);
        const n = self.point();
        if (k <= n and n <= 21) {
            try out.appendSlice(arena, self.digits);
            return out.appendNTimes(arena, '0', @intCast(n - k));
        }
        if (0 < n and n <= 21) {
            try out.appendSlice(arena, self.digits[0..@intCast(n)]);
            try out.append(arena, '.');
            return out.appendSlice(arena, self.digits[@intCast(n)..]);
        }
        if (-6 < n and n <= 0) {
            try out.appendSlice(arena, "0.");
            try out.appendNTimes(arena, '0', @intCast(-n));
            return out.appendSlice(arena, self.digits);
        }
        try out.append(arena, self.digits[0]);
        if (k > 1) {
            try out.append(arena, '.');
            try out.appendSlice(arena, self.digits[1..]);
        }
        try out.print(arena, "e{s}{d}", .{ if (n - 1 >= 0) "+" else "-", @abs(n - 1) });
    }
};

/// Writes `value` as `JSON.stringify` does, with numbers as JavaScript prints them.
fn stringify(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    root: Value,
) error{OutOfMemory}!void {
    // Each entry is a value to write, or a byte to close with.
    const Item = union(enum) { value: *const Value, byte: u8, comma };
    var stack: std.ArrayList(Item) = .empty;
    try stack.append(arena, .{ .value = &root });
    while (stack.pop()) |item| switch (item) {
        .byte => |b| try out.append(arena, b),
        .comma => try out.append(arena, ','),
        .value => |v| switch (v.*) {
            .null => try out.appendSlice(arena, "null"),
            .bool => |b| try out.appendSlice(arena, if (b) "true" else "false"),
            .number => |n| try (try Decimal.of(arena, n)).write(out, arena),
            .string => |s| try quote(arena, out, s),
            .array => |items| {
                try out.append(arena, '[');
                try stack.append(arena, .{ .byte = ']' });
                var i = items.len;
                while (i > 0) : (i -= 1) {
                    try stack.append(arena, .{ .value = &items[i - 1] });
                    if (i > 1) try stack.append(arena, .comma);
                }
            },
            .object => |members| {
                try out.append(arena, '{');
                try stack.append(arena, .{ .byte = '}' });
                var i = members.len;
                while (i > 0) : (i -= 1) {
                    try stack.append(arena, .{ .value = &members[i - 1].value });
                    try stack.append(arena, .{ .byte = ':' });
                    const key = try arena.create(Value);
                    key.* = .{ .string = members[i - 1].key };
                    try stack.append(arena, .{ .value = key });
                    if (i > 1) try stack.append(arena, .comma);
                }
            },
        },
    };
}

/// Writes a string as `JSON.stringify` quotes it: `"` and `\` escaped, control characters as
/// their short escape or `\u00XX`, and every other byte as it is.
fn quote(arena: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) error{OutOfMemory}!void {
    try out.append(arena, '"');
    for (s) |c| switch (c) {
        '"' => try out.appendSlice(arena, "\\\""),
        '\\' => try out.appendSlice(arena, "\\\\"),
        '\n' => try out.appendSlice(arena, "\\n"),
        '\r' => try out.appendSlice(arena, "\\r"),
        '\t' => try out.appendSlice(arena, "\\t"),
        0x08 => try out.appendSlice(arena, "\\b"),
        0x0c => try out.appendSlice(arena, "\\f"),
        0...0x07, 0x0b, 0x0e...0x1f => try out.print(arena, "\\u{x:0>4}", .{c}),
        else => try out.append(arena, c),
    };
    try out.append(arena, '"');
}

/// Deep equality as ajv's `equal` decides it, with numbers compared by value.
fn equal(arena: std.mem.Allocator, a: *const Value, b: *const Value) error{OutOfMemory}!bool {
    const Pair = struct { a: *const Value, b: *const Value };
    var stack: std.ArrayList(Pair) = .empty;
    try stack.append(arena, .{ .a = a, .b = b });
    while (stack.pop()) |p| {
        if (std.meta.activeTag(p.a.*) != std.meta.activeTag(p.b.*)) return false;
        switch (p.a.*) {
            .null => {},
            .bool => |x| if (x != p.b.bool) return false,
            .number => |x| if ((try Decimal.of(arena, x)).order(
                try Decimal.of(arena, p.b.number),
            ) != .eq) return false,
            .string => |x| if (!std.mem.eql(u8, x, p.b.string)) return false,
            .array => |x| {
                if (x.len != p.b.array.len) return false;
                for (x, p.b.array) |*l, *r| try stack.append(arena, .{ .a = l, .b = r });
            },
            .object => |x| {
                if (x.len != p.b.object.len) return false;
                for (x) |*m| try stack.append(
                    arena,
                    .{ .a = &m.value, .b = get(p.b.*, m.key) orelse return false },
                );
            },
        }
    }
    return true;
}

/// The code points of `s`, a string `parse` decoded, so below 2^32.
fn codepoints(s: []const u8) u32 {
    std.debug.assert(s.len <= std.math.maxInt(u32));
    return @intCast(std.unicode.utf8CountCodepoints(s) catch s.len);
}

/// Checks that `bytes` is a schema this module can apply: valid JSON, every subschema an object
/// or a boolean, every keyword known and well formed, and every `$ref` naming such a subschema.
pub fn check(arena: std.mem.Allocator, bytes: []const u8) Error!void {
    const root = parse(arena, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => error.InvalidSchema,
    };
    if (root != .object) return error.InvalidSchema;
    var stack: std.ArrayList(*const Value) = .empty;
    try stack.append(arena, &root);
    // What a `$ref` names may lie outside every subschema, such as a `title`. Each is checked once,
    // so a schema that refers to itself ends.
    var targets: std.ArrayList(*const Value) = .empty;
    var walked: u32 = 0;
    while (stack.pop()) |schema| : (walked += 1) {
        if (walked >= max_frames) return error.TooComplex;
        if (schema.* == .bool) continue;
        if (schema.* != .object) return error.InvalidSchema;
        for (schema.object) |*m| try checkKeyword(arena, &root, m, &stack);
        const ref = get(schema.*, "$ref") orelse continue;
        const target = resolve(&root, ref.string).?;
        if (std.mem.indexOfScalar(*const Value, targets.items, target) != null) continue;
        try targets.append(arena, target);
        try stack.append(arena, target);
    }
}

fn checkKeyword(
    arena: std.mem.Allocator,
    root: *const Value,
    m: *const Member,
    stack: *std.ArrayList(*const Value),
) Error!void {
    const known = for (keywords) |k| {
        if (std.mem.eql(u8, k, m.key)) break k;
    } else return error.InvalidSchema;
    const v = &m.value;
    const eql = struct {
        fn f(a: []const u8, comptime b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.f;
    if (eql(known, "properties") or eql(known, "$defs") or eql(known, "definitions")) {
        if (v.* != .object) return error.InvalidSchema;
        for (v.object) |*sub| try stack.append(arena, &sub.value);
    } else if (eql(known, "items") or eql(known, "additionalProperties")) {
        if (v.* != .object and v.* != .bool) return error.InvalidSchema;
        try stack.append(arena, v);
    } else if (eql(known, "anyOf") or eql(known, "oneOf") or eql(known, "allOf")) {
        if (v.* != .array or v.array.len == 0) return error.InvalidSchema;
        for (v.array) |*sub| try stack.append(arena, sub);
    } else if (eql(known, "type")) {
        const names: []const Value = if (v.* == .array) v.array else v[0..1];
        if (names.len == 0) return error.InvalidSchema;
        for (names) |n| if (n != .string or typeName(n.string) == null) return error.InvalidSchema;
    } else if (eql(known, "required")) {
        if (v.* != .array) return error.InvalidSchema;
        for (v.array) |n| if (n != .string) return error.InvalidSchema;
    } else if (eql(known, "enum")) {
        if (v.* != .array) return error.InvalidSchema;
    } else if (eql(known, "$ref")) {
        if (v.* != .string or resolve(root, v.string) == null) return error.InvalidSchema;
    } else if (std.mem.startsWith(
        u8,
        known,
        "max",
    ) or std.mem.startsWith(u8, known, "min") or std.mem.startsWith(u8, known, "exclusive")) {
        if (v.* != .number) return error.InvalidSchema;
        const limit = try Decimal.of(arena, v.number);
        if (!std.mem.endsWith(
            u8,
            known,
            "imum",
        ) and (limit.negative or !limit.integer())) return error.InvalidSchema;
    }
}

const TypeName = enum { null, boolean, object, array, number, integer, string };

fn typeName(name: []const u8) ?TypeName {
    return std.meta.stringToEnum(TypeName, name);
}

/// The subschema a local `$ref` names: `#` or a JSON Pointer after it.
fn resolve(root: *const Value, ref: []const u8) ?*const Value {
    if (ref.len == 0 or ref[0] != '#') return null;
    var at = root;
    if (ref.len == 1) return at;
    if (ref[1] != '/') return null;
    var parts = std.mem.splitScalar(u8, ref[2..], '/');
    var buf: [256]u8 = undefined;
    while (parts.next()) |raw| {
        if (raw.len > buf.len) return null;
        const part = unescapePointer(&buf, raw);
        at = switch (at.*) {
            .object => get(at.*, part) orelse return null,
            .array => |items| item: {
                const index = std.fmt.parseInt(u32, part, 10) catch return null;
                if (index >= items.len) return null;
                break :item &items[index];
            },
            else => return null,
        };
    }
    return at;
}

fn unescapePointer(buf: []u8, raw: []const u8) []const u8 {
    std.debug.assert(raw.len <= buf.len);
    std.debug.assert(buf.len <= std.math.maxInt(u32));
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '~' and i + 1 < raw.len and (raw[i + 1] == '0' or raw[i + 1] == '1')) {
            buf[n] = if (raw[i + 1] == '0') '~' else '/';
            i += 1;
        } else buf[n] = raw[i];
        n += 1;
    }
    std.debug.assert(n <= raw.len);
    return buf[0..n];
}

/// Applies the schema in `schema_bytes`, which `check` accepted, to the value in `value_bytes`.
/// Returns whether it holds, and writes its errors to `out` as Claude Code joins them.
pub fn validate(
    arena: std.mem.Allocator,
    schema_bytes: []const u8,
    value_bytes: []const u8,
    out: *std.ArrayList(u8),
) Error!bool {
    const root = parse(arena, schema_bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => error.InvalidSchema,
    };
    const value = parse(arena, value_bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => error.InvalidValue,
    };
    var c: Checker = .{ .arena = arena, .root = &root };
    try c.frames.append(arena, .{ .check = .{ .schema = &root, .value = &value, .path = "" } });
    var walked: u32 = 0;
    while (c.frames.pop()) |frame| : (walked += 1) {
        if (walked >= max_frames) return error.TooComplex;
        switch (frame) {
            .check => |at| try c.node(at),
            .keyword => |k| try c.keyword(k),
            .branch => |i| try c.branch(i),
        }
    }
    std.debug.assert(c.errors.items.len <= max_errors);
    for (c.errors.items, 0..) |e, i| {
        if (i != 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, e);
    }
    return c.count == 0;
}

const At = struct { schema: *const Value, value: *const Value, path: []const u8 };

/// An `anyOf` or `oneOf` in progress: its next branch, how many held, and the error counts
/// before it and before its last branch.
const Combo = struct { at: At, one: bool, list: []const Value, next: u32 = 0, passed: u32 =
    0,
    start: u32, last: u32 };

const Frame = union(enum) {
    check: At,
    /// One keyword of `at.schema`, or its type error when `name` is `type`.
    keyword: struct { at: At, name: []const u8 },
    /// The `anyOf` or `oneOf` at `combos[i]` takes up its next branch, or ends.
    branch: u32,
};

const Checker = struct {
    arena: std.mem.Allocator,
    root: *const Value,
    frames: std.ArrayList(Frame) = .empty,
    combos: std.ArrayList(Combo) = .empty,
    errors: std.ArrayList([]const u8) = .empty,
    /// Every error found, including those past `max_errors`.
    count: u32 = 0,

    fn fail(
        c: *Checker,
        path: []const u8,
        comptime format: []const u8,
        args: anytype,
    ) error{OutOfMemory}!void {
        c.count += 1;
        if (c.errors.items.len >= max_errors) return;
        const where = if (path.len == 0) "root" else path;
        try c.errors.append(c.arena, try c.arena.print("{s}: " ++ format, .{where} ++ args));
    }

    /// Plans one schema against one value: its keywords in ajv's order, pushed in reverse.
    fn node(c: *Checker, at: At) Error!void {
        if (at.schema.* == .bool) {
            if (!at.schema.bool) try c.fail(at.path, "boolean schema is false", .{});
            return;
        }
        var steps: std.ArrayList([]const u8) = .empty;
        const types = typesOf(at.schema);
        const single = if (types.len == 1) groupOf(typeName(types[0].string).?) else null;
        const grouped = if (single) |g| hasGroup(at.schema, g) else false;
        if (types.len > 0 and !grouped and !try matchesAny(
            c.arena,
            at.value,
            types,
        )) try steps.append(c.arena, "type");
        for ([_][]const u8{
            "$ref",
            "const",
            "enum",
            "anyOf",
            "oneOf",
            "allOf",
        }) |k| if (get(at.schema.*, k) != null) try steps.append(c.arena, k);
        for (group_keywords, 0..) |list, g| {
            const group: Group = @fromBackingInt(@intCast(g));
            if (!hasGroup(at.schema, group)) continue;
            if (!inGroup(at.value, group)) {
                if (grouped and single.? == group) try steps.append(c.arena, "type");
                continue;
            }
            for (list) |k| if (get(at.schema.*, k) != null) try steps.append(c.arena, k);
        }
        var i = steps.items.len;
        while (i > 0) : (i -= 1) try c.frames.append(
            c.arena,
            .{ .keyword = .{ .at = at, .name = steps.items[i - 1] } },
        );
    }

    fn keyword(c: *Checker, k: @FieldType(Frame, "keyword")) Error!void {
        const at = k.at;
        const v = get(at.schema.*, k.name).?;
        const eql = std.mem.eql;
        if (eql(u8, k.name, "format")) return;
        if (eql(u8, k.name, "type")) return c.typeError(at);
        if (eql(u8, k.name, "$ref")) return c.frames.append(
            c.arena,
            .{
                .check = .{
                    .schema = resolve(c.root, v.string).?,
                    .value = at.value,
                    .path = at.path,
                },
            },
        );
        if (eql(u8, k.name, "const")) {
            if (try equal(c.arena, at.value, v)) return;
            return c.fail(at.path, "must be equal to constant: {s}", .{try c.allowed(v)});
        }
        if (eql(u8, k.name, "enum")) {
            for (v.array) |*option| if (try equal(c.arena, at.value, option)) return;
            return c.fail(
                at.path,
                "must be equal to one of the allowed values: {s}",
                .{try c.allowed(v)},
            );
        }
        if (eql(u8, k.name, "anyOf") or eql(u8, k.name, "oneOf")) return c.branches(
            at,
            v.array,
            eql(u8, k.name, "oneOf"),
        );
        if (eql(u8, k.name, "allOf")) {
            var i = v.array.len;
            while (i > 0) : (i -= 1) try c.frames.append(
                c.arena,
                .{ .check = .{ .schema = &v.array[i - 1], .value = at.value, .path = at.path } },
            );
            return;
        }
        return c.typed(at, k.name, v);
    }

    fn typeError(c: *Checker, at: At) Error!void {
        var names: std.ArrayList(u8) = .empty;
        for (typesOf(at.schema), 0..) |t, i| {
            if (i != 0) try names.append(c.arena, ',');
            try names.appendSlice(c.arena, t.string);
        }
        try c.fail(at.path, "must be {s}", .{names.items});
    }

    /// The allowed values as Claude Code appends them: `JSON.stringify`, cut at 300 bytes.
    fn allowed(c: *Checker, v: *const Value) error{OutOfMemory}![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        try stringify(c.arena, &text, v.*);
        if (text.items.len <= 300) return text.items;
        return c.arena.print("{s}\u{2026}", .{prefix(text.items, 300)});
    }

    /// Starts an `anyOf` or `oneOf`: its branches run one at a time, in order.
    fn branches(c: *Checker, at: At, list: []const Value, one: bool) Error!void {
        std.debug.assert(list.len > 0);
        try c.combos.append(
            c.arena,
            .{ .at = at, .one = one, .list = list, .start = c.count, .last = c.count },
        );
        try c.frames.append(c.arena, .{ .branch = @intCast(c.combos.items.len - 1) });
    }

    /// Counts whether the branch before held, then plans the next one, or ends the combination.
    /// `oneOf` stops at its second holding branch and `anyOf` at its first, as ajv does.
    /// `anyOf` keeps no branch error when one branch holds, and `oneOf` none when exactly one
    /// holds, as ajv resets its errors then.
    fn branch(c: *Checker, index: u32) Error!void {
        const k = &c.combos.items[index];
        if (k.next > 0) k.passed += @intFromBool(c.count == k.last);
        k.last = c.count;
        const stop = k.passed >= @as(u32, if (k.one) 2 else 1);
        if (!stop and k.next < k.list.len) {
            const sub = &k.list[k.next];
            k.next += 1;
            try c.frames.append(c.arena, .{ .branch = index });
            return c.frames.append(
                c.arena,
                .{ .check = .{ .schema = sub, .value = k.at.value, .path = k.at.path } },
            );
        }
        const holds = if (k.one) k.passed == 1 else k.passed > 0;
        if (holds) {
            c.count = k.start;
            c.errors.shrinkRetainingCapacity(@min(c.errors.items.len, k.start));
            return;
        }
        if (k.one) return c.fail(k.at.path, "must match exactly one schema in oneOf", .{});
        try c.fail(k.at.path, "must match a schema in anyOf", .{});
    }

    /// The keywords of the number, string, array, and object groups, for a value of the group's
    /// type.
    fn typed(c: *Checker, at: At, name: []const u8, v: *const Value) Error!void {
        const eql = std.mem.eql;
        const Limit = struct { name: []const u8, text: []const u8, max: bool, strict: bool };
        const limits = [_]Limit{
            .{ .name = "maximum", .text = "<=", .max = true, .strict = false },
            .{ .name = "minimum", .text = ">=", .max = false, .strict = false },
            .{ .name = "exclusiveMaximum", .text = "<", .max = true, .strict = true },
            .{ .name = "exclusiveMinimum", .text = ">", .max = false, .strict = true },
        };
        for (limits) |l| if (eql(u8, name, l.name)) {
            const limit = try Decimal.of(c.arena, v.number);
            const order = (try Decimal.of(c.arena, at.value.number)).order(limit);
            const ok = if (l.max) (order == .lt or (!l.strict and
                order == .eq)) else (order == .gt or (!l.strict and order == .eq));
            if (ok) return;
            var text: std.ArrayList(u8) = .empty;
            try limit.write(&text, c.arena);
            return c.fail(at.path, "must be {s} {s}", .{ l.text, text.items });
        };
        // A count in a value that `parse` bounds below 4 GiB fits a u32.
        const count: ?u32 = switch (at.value.*) {
            .string => |s| codepoints(s),
            .array => |items| @intCast(items.len),
            .object => |members| @intCast(members.len),
            else => null,
        };
        const noun = switch (at.value.*) {
            .string => "characters",
            .array => "items",
            else => "properties",
        };
        if (std.mem.startsWith(u8, name, "max") or std.mem.startsWith(u8, name, "min")) {
            var text: std.ArrayList(u8) = .empty;
            try (try Decimal.of(c.arena, v.number)).write(&text, c.arena);
            const limit = std.fmt.parseInt(u64, text.items, 10) catch std.math.maxInt(u64);
            const max = std.mem.startsWith(u8, name, "max");
            if (if (max) count.? <= limit else count.? >= limit) return;
            return c.fail(
                at.path,
                "must NOT have {s} than {s} {s} (got {d})",
                .{ if (max) "more" else "fewer", text.items, noun, count.? },
            );
        }
        if (eql(u8, name, "items")) {
            var i = at.value.array.len;
            while (i > 0) : (i -= 1) try c.frames.append(
                c.arena,
                .{
                    .check = .{
                        .schema = v,
                        .value = &at.value.array[i - 1],
                        .path = try c.child(at.path, null, @intCast(i - 1)),
                    },
                },
            );
            return;
        }
        return c.object(at, name, v);
    }

    fn object(c: *Checker, at: At, name: []const u8, v: *const Value) Error!void {
        const eql = std.mem.eql;
        const members = at.value.object;
        if (eql(u8, name, "required")) {
            for (v.array) |n| if (get(at.value.*, n.string) == null)
                try c.fail(at.path, "must have required property '{s}'", .{n.string});
            return;
        }
        if (eql(u8, name, "additionalProperties")) {
            const declared = get(at.schema.*, "properties");
            var extra: std.ArrayList(*const Member) = .empty;
            for (members) |*m| if (declared == null or get(
                declared.?.*,
                m.key,
            ) == null) try extra.append(c.arena, m);
            if (v.* == .bool and !v.bool) {
                for (extra.items) |m| {
                    const key = if (codepoints(m.key) > 80) try c.arena.print(
                        "{s}\u{2026}",
                        .{prefix(m.key, 80)},
                    ) else m.key;
                    try c.fail(
                        at.path,
                        "must NOT have additional properties ('{s}' is not allowed)",
                        .{key},
                    );
                }
                return;
            }
            var i = extra.items.len;
            while (i > 0) : (i -= 1) {
                const m = extra.items[i - 1];
                try c.frames.append(
                    c.arena,
                    .{
                        .check = .{
                            .schema = v,
                            .value = &m.value,
                            .path = try c.child(at.path, m.key, 0),
                        },
                    },
                );
            }
            return;
        }
        std.debug.assert(eql(u8, name, "properties"));
        var i = v.object.len;
        while (i > 0) : (i -= 1) {
            const declared = &v.object[i - 1];
            const present = get(at.value.*, declared.key) orelse continue;
            try c.frames.append(
                c.arena,
                .{
                    .check = .{
                        .schema = &declared.value,
                        .value = present,
                        .path = try c.child(at.path, declared.key, 0),
                    },
                },
            );
        }
    }

    /// The JSON Pointer of a member, escaped as ajv's `instancePath` is, or of an item.
    fn child(
        c: *Checker,
        path: []const u8,
        key: ?[]const u8,
        index: u32,
    ) error{OutOfMemory}![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(c.arena, path);
        try out.append(c.arena, '/');
        const k = key orelse {
            try out.print(c.arena, "{d}", .{index});
            return out.items;
        };
        for (k) |b| switch (b) {
            '~' => try out.appendSlice(c.arena, "~0"),
            '/' => try out.appendSlice(c.arena, "~1"),
            else => try out.append(c.arena, b),
        };
        return out.items;
    }
};

/// The first `n` code points of `s`.
fn prefix(s: []const u8, n: u32) []const u8 {
    var view = std.unicode.Utf8View.init(s) catch return s[0..@min(s.len, n)];
    var it = view.iterator();
    var taken: u32 = 0;
    while (taken < n) : (taken += 1) _ = it.nextCodepointSlice() orelse break;
    std.debug.assert(it.i <= s.len);
    if (taken < n) std.debug.assert(it.i == s.len);
    return s[0..it.i];
}

fn typesOf(schema: *const Value) []const Value {
    const t = get(schema.*, "type") orelse return &.{};
    return if (t.* == .array) t.array else t[0..1];
}

fn groupOf(name: TypeName) ?Group {
    return switch (name) {
        .number => .number,
        .string => .string,
        .array => .array,
        .object => .object,
        .null, .boolean, .integer => null,
    };
}

fn hasGroup(schema: *const Value, group: Group) bool {
    for (group_keywords[@backingInt(group)]) |k| if (get(schema.*, k) != null) return true;
    return false;
}

fn inGroup(value: *const Value, group: Group) bool {
    return switch (group) {
        .number => value.* == .number,
        .string => value.* == .string,
        .array => value.* == .array,
        .object => value.* == .object,
    };
}

fn matchesAny(
    arena: std.mem.Allocator,
    value: *const Value,
    types: []const Value,
) error{OutOfMemory}!bool {
    for (types) |t| if (try matches(arena, value, typeName(t.string).?)) return true;
    return false;
}

fn matches(arena: std.mem.Allocator, value: *const Value, name: TypeName) error{OutOfMemory}!bool {
    return switch (name) {
        .null => value.* == .null,
        .boolean => value.* == .bool,
        .object => value.* == .object,
        .array => value.* == .array,
        .number => value.* == .number,
        .string => value.* == .string,
        // A literal with a fraction or exponent is an integer when its value is.
        .integer => value.* == .number and try isInteger(arena, value.number),
    };
}

fn isInteger(arena: std.mem.Allocator, literal: []const u8) error{OutOfMemory}!bool {
    return (try Decimal.of(arena, literal)).integer();
}

const testing = std.testing;

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [4096]u8 = undefined;
    const n = smith.slice(&buffer);
    const bytes = buffer[0..n];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The oracle is `std.json`: a value parses exactly when std.json reads it, nesting aside.
    const reference = std.json.validate(arena.allocator(), bytes) catch false;
    var out: std.ArrayList(u8) = .empty;
    const result = validate(arena.allocator(), "{}", bytes, &out);
    if (result) |valid| {
        // The empty schema holds for every value, and reports no error.
        try testing.expect(valid);
        try testing.expect(reference);
        try testing.expectEqual(@as(u32, 0), out.items.len);
    } else |err| switch (err) {
        error.InvalidValue => try testing.expect(
            !reference or std.mem.count(
                u8,
                bytes,
                "[",
            ) + std.mem.count(u8, bytes, "{") >= max_depth,
        ),
        else => return err,
    }
    // A schema from the same bytes is checked or refused, never trusted unchecked.
    _ = check(arena.allocator(), bytes) catch {};
}

test "fuzz: values parse exactly when std.json reads them" {
    // Fuzzed with `zig build fuzz --fuzz`. Without it, the corpus runs once.
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        corpusEntry("{\"city\": \"Paris\", \"population\": 2100000}"),
        corpusEntry("[1, 2.5e3, -0, \"\\u00e9\", true, null, {\"a\": [[]]}]"),
        corpusEntry("{\"a\": 1, \"a\": 2}"),
        corpusEntry("{\"a\": "),
        corpusEntry("\"\\ud800\""),
    } });
}

/// A corpus entry as `fuzzOne` reads it through `Smith`: the input's length as a little-endian
/// u32, then the input.
fn corpusEntry(comptime input: []const u8) *const [input.len + 4]u8 {
    const bytes = comptime std.mem.toBytes(
        std.mem.nativeToLittle(u32, input.len),
    ) ++ input[0..input.len].*;
    return &bytes;
}
