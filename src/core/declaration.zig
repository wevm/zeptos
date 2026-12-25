//! A host tool's entry in Code Mode's `exec` description: its heading, its description, and its
//! TypeScript declaration, as Codex CLI renders a nested tool (`build_exec_tool_description_and_
//! definitions`, `render_code_mode_sample`, and `normalize_code_mode_identifier` in
//! `codex-rs/code-mode-protocol/src/description.rs`, and `render_json_schema_to_typescript` in
//! `codex-rs/code-mode-protocol/src/json_schema_types.rs`, at openai/codex `rust-v0.174.0`, in
//! its legacy catalog format).
//!
//! The rules follow Codex's:
//! - A tool's global name is its name with each character outside `[A-Za-z0-9_$]`, or a digit
//!   first, replaced by `_`. The heading names the raw name too when the two differ.
//! - The declaration is `declare const tools: { name(args: T): Promise<unknown>; };`, where `T`
//!   is the input schema as TypeScript, and the output is `unknown`, since a host tool declares no
//!   output schema.
//!
//! zeptos's own addition: a host tool named `namespace__action`, both parts identifiers, as the
//! `tool` plugins name an action, is an action. Its heading is `namespace.action`, its declaration
//! is `declare const tools: { namespace: { action(args: T): Promise<unknown>; }; };`, and a cell
//! calls it as `tools.namespace.action(input)`, which Zembed reports as `namespace.action`. The
//! model APIs allow no dot in a tool name, so direct calls keep the `__` name, as MCP's
//! `mcp__server__tool` does. The engine keeps MCP tools flat, as Codex CLI does.
//! - The schema renders `const`, `enum`, `anyOf`, `oneOf`, `allOf`, `type`, objects with their
//!   properties in name order, arrays, and local `$ref`s, with each property's description as
//!   `//` lines when any property has one. A local `$ref` expands at most twice on one path and
//!   32 times in all, and one under a nested `$id` stays `unknown`. A type longer than 16,000
//!   bytes, or one whose rendering passes four times that, is `unknown`.
//!
//! Differences from Codex, each zeptos's own: numbers in `const` and `enum` print as the
//! schema wrote them, where serde prints its parsed value, and description lines trim ASCII
//! whitespace, where Rust trims Unicode whitespace. A schema with more than 127 nested arrays and
//! objects is refused, as serde_json's default recursion limit refuses it. The schema parses into
//! `Node`, a
//! tree of slices over the schema's bytes, whose objects look keys up in order, since a schema's
//! objects are small and the engine links no hash map for them. Pure: it allocates from the
//! caller's arena.
const std = @import("std");
const json = @import("json.zig");

/// The most bytes a rendered type keeps (`DEFAULT_INPUT_SCHEMA_MAX_BYTES`).
const max_bytes = 16_000;
/// Expansions of one local `$ref` on one path, and of all local `$ref`s in one rendering.
const max_ref_path = 2;
const max_ref_total = 32;
/// serde_json's `RECURSION_LIMIT`, which allows 127 nested arrays and objects.
const max_depth = 128;

/// A JSON value whose strings and numbers are slices of the schema or the arena.
const Node = union(enum) {
    null,
    bool: bool,
    number: []const u8,
    string: []const u8,
    array: []const Node,
    object: []const Member,

    const Member = struct { key: []const u8, value: Node };

    /// The value of `key`, the last one when the object repeats it, as serde keeps.
    fn get(n: Node, key: []const u8) ?Node {
        if (n != .object) return null;
        var i = n.object.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, n.object[i].key, key)) return n.object[i].value;
        }
        return null;
    }

    fn has(n: Node, key: []const u8) bool {
        return n.get(key) != null;
    }
};

pub const ParseError = error{ OutOfMemory, InvalidSchema };

fn parse(arena: std.mem.Allocator, bytes: []const u8) ParseError!Node {
    var scanner: std.json.Scanner = .initCompleteInput(arena, bytes);
    const node = try parseNode(arena, &scanner, 0);
    if ((scanner.next() catch return error.InvalidSchema) != .end_of_document) return error.InvalidSchema;
    return node;
}

/// The value at `scanner` inside `depth` arrays and objects.
fn parseNode(arena: std.mem.Allocator, scanner: *std.json.Scanner, depth: u32) ParseError!Node {
    // Each container checks the bound before it descends, so no call passes it.
    std.debug.assert(depth < max_depth);
    const token = scanner.nextAlloc(arena, .alloc_if_needed) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidSchema,
    };
    switch (token) {
        .object_begin => {
            if (depth + 1 >= max_depth) return error.InvalidSchema;
            var members: std.ArrayList(Node.Member) = .empty;
            while (true) {
                const key = switch (scanner.nextAlloc(
                    arena,
                    .alloc_if_needed,
                ) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.InvalidSchema,
                }) {
                    .object_end => return .{ .object = members.items },
                    .string, .allocated_string => |k| k,
                    else => return error.InvalidSchema,
                };
                try members.append(
                    arena,
                    .{ .key = key, .value = try parseNode(arena, scanner, depth + 1) },
                );
            }
        },
        .array_begin => {
            if (depth + 1 >= max_depth) return error.InvalidSchema;
            var items: std.ArrayList(Node) = .empty;
            while ((scanner.peekNextTokenType() catch return error.InvalidSchema) != .array_end) try items.append(arena, try parseNode(arena, scanner, depth + 1));
            _ = scanner.next() catch return error.InvalidSchema;
            return .{ .array = items.items };
        },
        .string, .allocated_string => |text| return .{ .string = text },
        .number, .allocated_number => |text| return .{ .number = text },
        .true => return .{ .bool = true },
        .false => return .{ .bool = false },
        .null => return .null,
        else => return error.InvalidSchema,
    }
}

/// Whether `candidate` is `name`'s global name.
pub fn isGlobalName(name: []const u8, candidate: []const u8) bool {
    if (candidate.len != @max(name.len, 1)) return false;
    if (name.len == 0) return std.mem.eql(u8, candidate, "_");
    for (name, candidate, 0..) |c, g, i| if (g != (if (valid(c, i == 0)) c else '_')) return false;
    return true;
}

fn valid(c: u8, first: bool) bool {
    return c == '_' or c == '$' or (if (first) std.ascii.isAlphabetic(
        c,
    ) else std.ascii.isAlphanumeric(c));
}

/// An action's namespace and name, each an identifier.
pub const Action = struct { namespace: []const u8, name: []const u8 };

/// The action a host tool `name` names, `namespace__action`, or null for any other name.
pub fn action(name: []const u8) ?Action {
    const cut = std.mem.indexOf(u8, name, "__") orelse return null;
    const result: Action = .{ .namespace = name[0..cut], .name = name[cut + 2 ..] };
    if (!identifier(result.namespace) or !identifier(result.name)) return null;
    std.debug.assert(result.namespace.len + result.name.len + 2 == name.len);
    return result;
}

/// Whether `candidate` is action `name`'s call in a cell, `namespace.action`.
pub fn isActionName(name: []const u8, candidate: []const u8) bool {
    const parts = action(name) orelse return false;
    std.debug.assert(parts.namespace.len > 0);
    return candidate.len == name.len - 1 and
        std.mem.startsWith(u8, candidate, parts.namespace) and
        candidate[parts.namespace.len] == '.' and
        std.mem.endsWith(u8, candidate, parts.name);
}

fn identifier(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text, 0..) |c, i| if (!valid(c, i == 0)) return false;
    return true;
}

/// `name`'s global name, owned by the caller.
pub fn globalName(gpa: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try appendGlobalName(gpa, &out, name);
    return out.toOwnedSlice(gpa);
}

fn appendGlobalName(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    name: []const u8,
) error{OutOfMemory}!void {
    if (name.len == 0) return out.append(arena, '_');
    for (name, 0..) |c, i| try out.append(arena, if (valid(c, i == 0)) c else '_');
}

/// Appends tool `name`'s entry to `out`, unescaped: `### \`global\``, the raw name in
/// parentheses when it differs, then `description` and the declaration of `schema_bytes`, the
/// tool's input schema as JSON. With `nest`, an action's entry declares it in its namespace.
pub fn appendEntry(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    name: []const u8,
    description: []const u8,
    schema_bytes: []const u8,
    nest: bool,
) ParseError!void {
    const schema = try parse(arena, schema_bytes);
    const parts = if (nest) action(name) else null;
    try out.appendSlice(arena, "### `");
    if (parts) |p| try out.appendSlice(arena, try cat(arena, &.{ p.namespace, ".", p.name }));
    if (parts == null) try appendGlobalName(arena, out, name);
    try out.append(arena, '`');
    if (parts != null or !isGlobalName(name, name)) try out.appendSlice(
        arena,
        try cat(arena, &.{ " (`", name, "`)" }),
    );
    // `nested_description.trim()`: an empty description leaves the declaration first.
    var sample: std.ArrayList(u8) = .empty;
    try sample.appendSlice(arena, try cat(arena, &.{ description, "\n\n" }));
    try appendDeclaration(arena, &sample, name, parts, schema, "unknown");
    try out.append(arena, '\n');
    try out.appendSlice(arena, std.mem.trim(u8, sample.items, &std.ascii.whitespace));
}

/// Appends tool `name`'s `exec tool declaration` block, whose promise resolves to `output`, such
/// as `CallToolResult` for an MCP tool, as Codex declares one in `ALL_TOOLS`.
pub fn appendDeclarationOf(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    name: []const u8,
    schema_bytes: []const u8,
    output: []const u8,
) ParseError!void {
    const schema = try parse(arena, schema_bytes);
    try appendDeclaration(arena, out, name, null, schema, output);
}

fn appendDeclaration(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    name: []const u8,
    parts: ?Action,
    schema: Node,
    output: []const u8,
) error{OutOfMemory}!void {
    std.debug.assert(output.len > 0);
    std.debug.assert(name.len > 0 or parts == null);
    try out.appendSlice(arena, "exec tool declaration:\n```ts\ndeclare const tools: { ");
    if (parts) |p| try out.appendSlice(arena, try cat(arena, &.{ p.namespace, ": { ", p.name }));
    if (parts == null) try appendGlobalName(arena, out, name);
    var renderer: Renderer = .{ .arena = arena, .root = schema };
    const rendered = try renderer.render(schema);
    try out.appendSlice(
        arena,
        try cat(
            arena,
            &.{
                "(args: ",
                if (rendered.len > max_bytes) "unknown" else rendered,
                "): Promise<",
                output,
                if (parts == null) ">; };\n```" else ">; }; };\n```",
            },
        ),
    );
}

/// `JsonSchemaTypeRenderer`. Every rendering returns `unknown` once the work budget is spent.
const Renderer = struct {
    arena: std.mem.Allocator,
    root: Node,
    /// Nested `$id` resources on the current path, at most `max_depth`.
    nested_resources: u32 = 0,
    /// Local `$ref` pointers being expanded, with their depth on the current path, at most
    /// `max_ref_path`.
    active: std.ArrayList(struct { pointer: []const u8, depth: u32 }) = .empty,
    refs_left: u32 = max_ref_total,
    work_left: u32 = max_bytes * 4,
    exhausted: bool = false,

    const Error = error{OutOfMemory};
    const unknown = "unknown";

    fn render(r: *Renderer, schema: Node) Error![]const u8 {
        if (r.exhausted) return unknown;
        // A nested `$id` starts a schema resource, whose fragment refs are not the root's.
        // The root is the one object whose keys live where the root's do.
        const enters = schema.has(
            "$id",
        ) and !(r.root == .object and schema.object.ptr == r.root.object.ptr);
        if (enters) r.nested_resources += 1;
        const rendered: []const u8 = switch (schema) {
            .bool => |b| if (b) unknown else "never",
            .object => try r.renderMap(schema),
            else => unknown,
        };
        if (enters) r.nested_resources -= 1;
        return if (r.consume(rendered.len)) rendered else unknown;
    }

    fn consume(r: *Renderer, bytes: u64) bool {
        if (bytes > r.work_left) {
            r.exhausted = true;
            return false;
        }
        const before = r.work_left;
        // The check above bounds `bytes` by `work_left`, a `u32`.
        r.work_left -= @intCast(bytes);
        std.debug.assert(r.work_left <= before);
        std.debug.assert(before - r.work_left == bytes);
        return true;
    }

    fn renderMap(r: *Renderer, map: Node) Error![]const u8 {
        if (r.exhausted) return unknown;
        if (map.has("$ref")) return r.renderRef(map);
        if (map.get("const")) |value| return r.literal(value);
        if (map.get("enum")) |values| if (values == .array and values.array.len > 0) return r.join(
            map,
            values.array,
            .literal,
        );
        if (map.get(
            "anyOf",
        )) |variants| if (variants == .array and variants.array.len > 0) return r.join(
            map,
            variants.array,
            .schema,
        );
        if (map.get(
            "oneOf",
        )) |variants| if (variants == .array and variants.array.len > 0) return r.join(
            map,
            variants.array,
            .schema,
        );
        if (map.get(
            "allOf",
        )) |variants| if (variants == .array and variants.array.len > 0) return r.join(
            map,
            variants.array,
            .intersection,
        );
        if (map.get("type")) |schema_type| switch (schema_type) {
            .array => |types| {
                const text = try r.join(map, types, .type_name);
                if (text.len > 0) return text;
            },
            .string => |t| return r.renderType(map, t),
            else => {},
        };
        if (map.has(
            "properties",
        ) or map.has("additionalProperties") or map.has("required")) return r.renderObject(map);
        if (map.has("items") or map.has("prefixItems")) return r.renderArray(map);
        return unknown;
    }

    /// Renders each item as `how` names and joins them: ` & ` for an intersection, whose
    /// unions are parenthesized, and ` | ` otherwise. Type names that are not strings are skipped.
    fn join(
        r: *Renderer,
        map: Node,
        items: []const Node,
        how: enum { literal, schema, intersection, type_name },
    ) Error![]const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        for (items) |item| {
            if (r.exhausted) return unknown;
            const text = switch (how) {
                .literal => try r.literal(item),
                .schema, .intersection => try r.render(item),
                .type_name => if (item == .string) try r.renderType(map, item.string) else continue,
            };
            if (how == .literal and (r.exhausted or !r.consume(text.len))) return unknown;
            try parts.append(
                r.arena,
                if (how == .intersection and std.mem.indexOf(u8, text, " | ") != null) try cat(
                    r.arena,
                    &.{ "(", text, ")" },
                ) else text,
            );
        }
        return std.mem.join(r.arena, if (how == .intersection) " & " else " | ", parts.items);
    }

    fn renderRef(r: *Renderer, map: Node) Error![]const u8 {
        const referenced: []const u8 = blk: {
            if (r.nested_resources > 0) break :blk unknown;
            const reference = map.get("$ref").?;
            if (reference != .string) break :blk unknown;
            const pointer = try localPointer(r.arena, reference.string) orelse break :blk unknown;
            // The innermost expansion of `pointer` holds its depth on this path.
            const depth = for (0..r.active.items.len) |i| {
                const a = r.active.items[r.active.items.len - 1 - i];
                if (std.mem.eql(u8, a.pointer, pointer)) break a.depth;
            } else 0;
            if (depth >= max_ref_path or r.refs_left == 0) break :blk unknown;
            const target = resolve(r.root, pointer) orelse break :blk unknown;
            r.refs_left -= 1;
            std.debug.assert(depth + 1 <= max_ref_path);
            try r.active.append(r.arena, .{ .pointer = pointer, .depth = depth + 1 });
            const rendered = try r.render(target);
            _ = r.active.pop();
            break :blk rendered;
        };
        if (r.exhausted) return unknown;
        var siblings: std.ArrayList(Node.Member) = .empty;
        var renderable = false;
        for (map.object) |member| {
            if (std.mem.eql(
                u8,
                member.key,
                "$ref",
            ) or std.mem.eql(
                u8,
                member.key,
                "$defs",
            ) or std.mem.eql(u8, member.key, "definitions")) continue;
            try siblings.append(r.arena, member);
            for ([_][]const u8{
                "const",
                "enum",
                "anyOf",
                "oneOf",
                "allOf",
                "type",
                "properties",
                "additionalProperties",
                "required",
                "items",
                "prefixItems",
            }) |keyword| {
                if (std.mem.eql(u8, keyword, member.key)) renderable = true;
            }
        }
        if (!renderable) return referenced;
        const sibling = try r.renderMap(.{ .object = siblings.items });
        if (std.mem.eql(u8, referenced, unknown)) return sibling;
        if (std.mem.eql(u8, sibling, unknown)) return referenced;
        return cat(r.arena, &.{ "(", referenced, ") & (", sibling, ")" });
    }

    fn renderType(r: *Renderer, map: Node, name: []const u8) Error![]const u8 {
        if (std.mem.eql(u8, name, "string")) return "string";
        if (std.mem.eql(u8, name, "number") or std.mem.eql(u8, name, "integer")) return "number";
        if (std.mem.eql(u8, name, "boolean")) return "boolean";
        if (std.mem.eql(u8, name, "null")) return "null";
        if (std.mem.eql(u8, name, "array")) return r.renderArray(map);
        if (std.mem.eql(u8, name, "object")) return r.renderObject(map);
        return unknown;
    }

    fn renderArray(r: *Renderer, map: Node) Error![]const u8 {
        if (map.get("items")) |items| {
            const item = try r.render(items);
            if (r.exhausted) return unknown;
            return cat(r.arena, &.{ "Array<", item, ">" });
        }
        if (map.get("prefixItems")) |items| if (items == .array and items.array.len > 0) {
            var parts: std.ArrayList([]const u8) = .empty;
            for (items.array) |item| {
                if (r.exhausted) return unknown;
                try parts.append(r.arena, try r.render(item));
            }
            return cat(r.arena, &.{ "[", try std.mem.join(r.arena, ", ", parts.items), "]" });
        };
        return "unknown[]";
    }

    fn renderObject(r: *Renderer, map: Node) Error![]const u8 {
        const listed: []const Node.Member = if (map.get(
            "properties",
        )) |p| (if (p == .object) p.object else &.{}) else &.{};
        const required: []const Node = if (map.get(
            "required",
        )) |q| (if (q == .array) q.array else &.{}) else &.{};
        // Properties in name order, as Codex sorts its map's entries, each name once, as a map
        // keeps the last value of a name.
        var properties: std.ArrayList(Node.Member) = .empty;
        for (listed) |member| if (map.get("properties").?.get(member.key)) |value| {
            const seen = for (properties.items) |p| {
                if (std.mem.eql(u8, p.key, member.key)) break true;
            } else false;
            if (!seen) try properties.append(r.arena, .{ .key = member.key, .value = value });
        };
        std.sort.insertion(Node.Member, properties.items, {}, struct {
            fn less(_: void, a: Node.Member, b: Node.Member) bool {
                return std.mem.lessThan(u8, a.key, b.key);
            }
        }.less);
        const described = for (properties.items) |member| {
            if (member.value.get(
                "description",
            )) |d| if (d == .string and d.string.len > 0) break true;
        } else false;
        var lines: std.ArrayList([]const u8) = .empty;
        const prefix = if (described) "  " else "";
        if (described and !try r.line(&lines, "{")) return unknown;
        for (properties.items) |member| {
            const name = member.key;
            const value = member.value;
            if (described) if (value.get("description")) |d| if (d == .string) {
                var it = std.mem.splitScalar(u8, d.string, '\n');
                while (it.next()) |raw| {
                    const text = std.mem.trim(u8, raw, &std.ascii.whitespace);
                    if (text.len == 0) continue;
                    if (text.len + 5 > r.work_left or !try r.line(
                        &lines,
                        try cat(r.arena, &.{ "  // ", text }),
                    )) return unknown;
                }
            };
            if (name.len > r.work_left) {
                r.exhausted = true;
                return unknown;
            }
            const optional = for (required) |q| {
                if (q == .string and std.mem.eql(u8, q.string, name)) break "";
            } else "?";
            const shown = if (isGlobalName(name, name)) name else try stringLiteral(r.arena, name);
            const property_type = try r.render(value);
            if (r.exhausted) return unknown;
            if (!try r.line(
                &lines,
                try cat(r.arena, &.{ prefix, shown, optional, ": ", property_type, ";" }),
            )) return unknown;
        }
        if (map.get("additionalProperties")) |additional| {
            const property_type: ?[]const u8 = switch (additional) {
                .bool => |b| if (b) unknown else null,
                else => try r.render(additional),
            };
            if (property_type) |t| if (!try r.line(
                &lines,
                try cat(r.arena, &.{ prefix, "[key: string]: ", t, ";" }),
            )) return unknown;
        } else if (properties.items.len == 0) {
            if (!try r.line(
                &lines,
                try cat(r.arena, &.{ prefix, "[key: string]: unknown;" }),
            )) return unknown;
        }
        if (described) {
            if (!try r.line(&lines, "}")) return unknown;
            return std.mem.join(r.arena, "\n", lines.items);
        }
        if (lines.items.len == 0) return "{}";
        return cat(r.arena, &.{ "{ ", try std.mem.join(r.arena, " ", lines.items), " }" });
    }

    fn line(r: *Renderer, lines: *std.ArrayList([]const u8), text: []const u8) Error!bool {
        if (!r.consume(text.len)) return false;
        try lines.append(r.arena, text);
        return true;
    }

    /// A `const` or `enum` value as JSON, or `unknown` once its size passes the work budget.
    fn literal(r: *Renderer, value: Node) Error![]const u8 {
        if (literalBound(value) > r.work_left) {
            r.exhausted = true;
            return unknown;
        }
        var out: std.ArrayList(u8) = .empty;
        try appendLiteral(r.arena, &out, value);
        return out.items;
    }
};

fn cat(arena: std.mem.Allocator, parts: []const []const u8) error{OutOfMemory}![]u8 {
    return std.mem.concat(arena, u8, parts);
}

/// `json_literal_serialization_upper_bound`.
fn literalBound(value: Node) u64 {
    return switch (value) {
        .null, .bool => 5,
        .number => |s| s.len,
        .string => |s| @as(u64, s.len) *| 6 +| 2,
        .array => |a| blk: {
            var size: u64 = 2;
            for (a) |item| size = size +| 1 +| literalBound(item);
            break :blk size;
        },
        .object => |o| blk: {
            var size: u64 = 2;
            for (o) |m| size = size +| 4 +| @as(u64, m.key.len) *| 6 +| literalBound(m.value);
            break :blk size;
        },
    };
}

fn appendLiteral(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    value: Node,
) error{OutOfMemory}!void {
    switch (value) {
        .null => try out.appendSlice(arena, "null"),
        .bool => |b| try out.appendSlice(arena, if (b) "true" else "false"),
        .number => |s| try out.appendSlice(arena, s),
        .string => |s| try out.appendSlice(arena, try stringLiteral(arena, s)),
        .array => |a| {
            try out.append(arena, '[');
            for (a, 0..) |item, i| {
                if (i > 0) try out.append(arena, ',');
                try appendLiteral(arena, out, item);
            }
            try out.append(arena, ']');
        },
        .object => |o| {
            try out.append(arena, '{');
            for (o, 0..) |m, i| {
                if (i > 0) try out.append(arena, ',');
                try out.appendSlice(arena, try stringLiteral(arena, m.key));
                try out.append(arena, ':');
                try appendLiteral(arena, out, m.value);
            }
            try out.append(arena, '}');
        },
    }
}

/// `text` as a JSON string, escaped as serde escapes it.
fn stringLiteral(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const buffer = try arena.alloc(u8, text.len * 6 + 2);
    var out: json.Out = .init(buffer);
    out.string(text) catch unreachable;
    return out.written();
}

/// The JSON pointer of a local `$ref` (`#` then a percent-encoded pointer), or null.
fn localPointer(arena: std.mem.Allocator, reference: []const u8) error{OutOfMemory}!?[]const u8 {
    if (reference.len == 0 or reference[0] != '#') return null;
    const fragment = reference[1..];
    var decoded: std.ArrayList(u8) = .empty;
    // The bytes not yet decoded. Each round takes one byte or one `%XX` escape.
    var rest = fragment;
    while (rest.len > 0) {
        if (rest[0] == '%') {
            if (rest.len < 3) return null;
            const high = std.fmt.charToDigit(rest[1], 16) catch return null;
            const low = std.fmt.charToDigit(rest[2], 16) catch return null;
            try decoded.append(arena, high << 4 | low);
            rest = rest[3..];
        } else {
            try decoded.append(arena, rest[0]);
            rest = rest[1..];
        }
    }
    std.debug.assert(decoded.items.len <= fragment.len);
    if (!std.unicode.utf8ValidateSlice(decoded.items)) return null;
    if (decoded.items.len > 0 and decoded.items[0] != '/') return null;
    return decoded.items;
}

/// The value at JSON pointer `pointer` in `root` (RFC 6901, as serde's `pointer`), or null.
fn resolve(root: Node, pointer: []const u8) ?Node {
    if (pointer.len == 0) return root;
    var value = root;
    var tokens = std.mem.splitScalar(u8, pointer[1..], '/');
    var buffer: [256]u8 = undefined;
    while (tokens.next()) |raw| {
        // `~1` is `/` and `~0` is `~`, decoded in that order.
        if (raw.len > buffer.len) return null;
        // Both stay within `buffer.len`, which the check above bounds `raw.len` by.
        var len: u32 = 0;
        var i: u32 = 0;
        while (i < raw.len) : (len += 1) {
            std.debug.assert(len <= i);
            if (raw[i] == '~' and i + 1 < raw.len and (raw[i + 1] == '0' or raw[i + 1] == '1')) {
                buffer[len] = if (raw[i + 1] == '0') '~' else '/';
                i += 2;
            } else {
                buffer[len] = raw[i];
                i += 1;
            }
        }
        std.debug.assert(len <= raw.len);
        const token = buffer[0..len];
        value = switch (value) {
            .object => value.get(token) orelse return null,
            .array => |a| blk: {
                if (token.len == 0 or (token.len > 1 and token[0] == '0')) return null;
                // An index past `u32` names no item, as one past the end does.
                const index = std.fmt.parseInt(u32, token, 10) catch return null;
                if (index >= a.len) return null;
                break :blk a[index];
            },
            else => return null,
        };
    }
    return value;
}

const testing = std.testing;

/// Pieces of a tool's input schema, for `fuzzOne`.
const fuzz_pieces = [_][]const u8{
    "{",                                                "}",
    "[",                                                "]",
    ",",                                                ":",
    "\"type\":\"object\"",                              "\"type\":[\"string\",\"null\",3]",
    "\"type\":\"array\"",                               "\"properties\":{",
    "\"a\":",                                           "\"b (c\":",
    "\"required\":[\"a\"]",                             "\"additionalProperties\":",
    "\"items\":",                                       "\"prefixItems\":[",
    "\"anyOf\":[",                                      "\"allOf\":[",
    "\"oneOf\":[",                                      "\"enum\":[",
    "\"const\":",                                       "\"$ref\":\"#\"",
    "\"$ref\":\"#/$defs/a\"",                           "\"$ref\":\"#/$defs/%7E1/~1b\"",
    "\"$defs\":{",                                      "\"$id\":\"x\"",
    "\"description\":\"d\\n [e\"",                      "{\"type\":\"string\"}",
    "{\"type\":\"number\",\"description\":\"n\\n (\"}", "true",
    "false",                                            "null",
    "-1.5e3",                                           "\"\\ud83d\\\"\"",
    "\"\\u00e9\\\"\"",                                  "{\"$ref\":\"#\"}",
};

test "fuzz: a schema renders as one balanced declaration, or is refused where std.json refuses it" {
    // Fuzzed with `zig build fuzz --fuzz`. Without it, the corpus runs once: an object with a
    // description, a union, a schema that refers to itself, and one that does not parse.
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        fuzzEntry(&.{ 0, 9, 10, 28, 4, 11, 27, 1, 4, 12, 1 }, "a_b__c"),
        fuzzEntry(&.{ 0, 16, 27, 4, 35, 3, 4, 20, 34, 1 }, "9 lives"),
        fuzzEntry(&.{ 0, 9, 10, 35, 4, 11, 35, 1, 4, 13, 35, 1 }, "tool__run"),
        fuzzEntry(&.{ 0, 6 }, ""),
    } });
}

/// A corpus entry as `fuzzOne` reads it: the count of pieces, each piece, and the tool's name.
fn fuzzEntry(comptime pieces: []const u8, comptime name: []const u8) []const u8 {
    const entry = comptime blk: {
        var bytes: []const u8 = &std.mem.toBytes(std.mem.nativeToLittle(u64, pieces.len));
        for (pieces) |p| bytes = bytes ++ std.mem.toBytes(std.mem.nativeToLittle(u64, p));
        bytes = bytes ++ std.mem.toBytes(std.mem.nativeToLittle(u32, name.len)) ++ name;
        break :blk bytes[0..bytes.len].*;
    };
    return &entry;
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var schema: std.ArrayList(u8) = .empty;
    const count = smith.valueRangeAtMost(u8, 0, 60);
    for (0..count) |_| {
        const piece = smith.valueRangeLessThan(u8, 0, fuzz_pieces.len);
        try schema.appendSlice(arena, fuzz_pieces[piece]);
    }
    var name_buffer: [32]u8 = undefined;
    const name = name_buffer[0..smith.slice(&name_buffer)];

    const global = try globalName(arena, name);
    try testing.expect(identifier(global) and isGlobalName(name, global));
    try testing.expectEqual(std.mem.eql(u8, name, global), isGlobalName(name, name));
    // The schema's 60 pieces nest less than `max_depth`, so only syntax refuses it.
    const parses = std.json.validate(arena, schema.items) catch false;
    var out: std.ArrayList(u8) = .empty;
    appendDeclarationOf(arena, &out, name, schema.items, "unknown") catch |err| {
        try testing.expectEqual(error.InvalidSchema, err);
        return testing.expect(!parses);
    };
    try testing.expect(parses);
    const head = "exec tool declaration:\n```ts\ndeclare const tools: { ";
    try testing.expect(std.mem.startsWith(u8, out.items, head));
    try testing.expect(std.mem.endsWith(u8, out.items, "): Promise<unknown>; };\n```"));
    try testing.expect(out.items.len < max_bytes + name.len + 128);
    try expectBalanced(out.items);
}

/// Requires each bracket outside a string and a comment to close in order.
fn expectBalanced(text: []const u8) !void {
    var open: [4096]u8 = undefined;
    var depth: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "//")) continue;
        var quoted = false;
        var i: usize = 0;
        while (i < line.len) : (i += 1) switch (line[i]) {
            '\\' => i += 1,
            '"' => quoted = !quoted,
            '{', '(', '[', '<' => |c| if (!quoted) {
                open[depth] = c;
                depth += 1;
            },
            '}', ')', ']', '>' => |c| if (!quoted) {
                try testing.expect(depth > 0);
                depth -= 1;
                const pairs = "{}()[]<>";
                try testing.expectEqual(pairs[std.mem.indexOfScalar(u8, pairs, c).? - 1], open[depth]);
            },
            else => {},
        };
        try testing.expect(!quoted);
    }
    try testing.expectEqual(0, depth);
}
