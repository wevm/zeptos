//! `zeptos-mock claude <recording.jsonl> ARGS...`: stands in for Claude Code over stream-json, as
//! `zeptos-mock` stands in for a provider's HTTP API. It replays a recorded session of the real
//! `claude`: each line `claude` wrote goes to stdout, and each line the recording's host wrote
//! must arrive on stdin, equal to the recorded one. The recordings and their provenance are in
//! `tests/fixtures/claude-code`.
//!
//! A recording holds a header line, then one segment per process: a `spawn` line with the
//! process's arguments, then `{"from":"sdk"|"claude","message":...}` lines in the order the
//! recorder read them. The process replays the first segment whose arguments equal ARGS. Ids the
//! two sides draw differ between runs, so they map: the transcript id from `--session-id=` or
//! `--resume=`, each control request id, each user message `uuid`, and a background task id. A
//! line compares as JSON after the mapping, with object keys in any order. The value after
//! `--system-prompt` holds machine facts, such as the working directory, and compares as present
//! only.
//!
//! A line that differs, or arguments no segment has, are written to stderr, and the process
//! exits 1, which ends the host's turn. Stdin closing ends the replay with exit 0.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The longest line either side writes.
const max_line_bytes = 8 << 20;

const Pair = struct { recorded: []const u8, ours: []const u8 };

pub fn run(io: Io, arena: Allocator, path: []const u8, args: []const []const u8) !u8 {
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20)) catch |err| {
        return fail(io, "cannot read {s}: {t}", .{ path, err });
    };
    var lines: std.ArrayList(Value) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(
        arena,
        std.json.parseFromSliceLeaky(Value, arena, line, .{}) catch
            return fail(io, "{s}: a line is not JSON", .{path}),
    );

    var ids: std.ArrayList(Pair) = .empty;
    const start = segment(lines.items, args, arena, &ids) catch |err| switch (err) {
        error.NoSegment => return fail(
            io,
            "{s}: no process was started with these arguments",
            .{path},
        ),
        error.OutOfMemory => return error.OutOfMemory,
    };

    const in_buffer = try arena.alloc(u8, max_line_bytes);
    var stdin = Io.File.stdin().readerStreaming(io, in_buffer);
    var out_buffer: [64 << 10]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buffer);
    var n: u32 = 0;
    for (lines.items[start..]) |line| {
        n += 1;
        const from = stringField(line, "from") orelse "";
        if (std.mem.eql(u8, from, "spawn")) break;
        const message = line.object.get("message") orelse continue;
        if (std.mem.eql(u8, from, "claude")) {
            const json = try std.json.Stringify.valueAlloc(arena, message, .{});
            try stdout.interface.writeAll(try replace(arena, json, ids.items, .to_ours));
            try stdout.interface.writeByte('\n');
            continue;
        }
        try stdout.interface.flush();
        const got = (stdin.interface.takeDelimiter('\n') catch null) orelse return 0;
        const parse_options: std.json.ParseOptions = .{ .allocate = .alloc_always };
        const ours = std.json.parseFromSliceLeaky(Value, arena, got, parse_options) catch
            return fail(io, "line {d}: the host wrote a line that is not JSON", .{n});
        try learn(arena, &ids, message, ours);
        try learnTask(arena, &ids, try std.json.Stringify.valueAlloc(arena, message, .{}), got);
        const mapped = try replace(arena, try arena.dupe(u8, got), ids.items, .to_recorded);
        var back = std.json.parseFromSliceLeaky(Value, arena, mapped, .{}) catch unreachable;
        var want_value = message;
        if (!try equal(arena, &want_value, &back)) {
            const want = try std.json.Stringify.valueAlloc(arena, want_value, .{});
            return fail(
                io,
                "line {d}: the host wrote\n{s}\nwhere the recording has\n{s}",
                .{ n, mapped, want },
            );
        }
    }
    try stdout.interface.flush();
    // The recording ends here. Claude Code waits for more input until stdin closes.
    while (stdin.interface.takeDelimiter('\n') catch null) |extra| {
        if (std.mem.trim(u8, extra, " \r\n").len == 0) continue;
        return fail(io, "the host wrote past the end of the recording:\n{s}", .{extra});
    }
    return 0;
}

fn fail(io: Io, comptime format: []const u8, args: anytype) u8 {
    var buffer: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &buffer);
    stderr.interface.print("zeptos-mock claude: " ++ format ++ "\n", args) catch {};
    stderr.interface.flush() catch {};
    return 1;
}

/// The index after the `spawn` line whose arguments equal `args`, with the transcript id mapped.
fn segment(
    lines: []const Value,
    args: []const []const u8,
    arena: Allocator,
    ids: *std.ArrayList(Pair),
) error{ NoSegment, OutOfMemory }!usize {
    for (lines, 0..) |line, i| {
        if (!std.mem.eql(u8, stringField(line, "from") orelse "", "spawn")) continue;
        const recorded = line.object.get("args") orelse continue;
        if (recorded != .array or recorded.array.items.len != args.len) continue;
        ids.clearRetainingCapacity();
        const same = for (recorded.array.items, args, 0..) |r, ours, k| {
            if (r != .string) break false;
            if (k > 0 and std.mem.eql(u8, args[k - 1], "--system-prompt")) continue;
            if (idFlag(r.string)) |flag| {
                if (!std.mem.startsWith(u8, ours, flag)) break false;
                try ids.append(arena, .{
                    .recorded = r.string[flag.len..],
                    .ours = ours[flag.len..],
                });
                continue;
            }
            if (!std.mem.eql(u8, r.string, ours)) break false;
        } else true;
        if (same) return i + 1;
    }
    return error.NoSegment;
}

fn idFlag(arg: []const u8) ?[]const u8 {
    for ([_][]const u8{ "--session-id=", "--resume=" }) |flag| {
        if (std.mem.startsWith(u8, arg, flag)) return flag;
    }
    return null;
}

/// Maps the ids a host line draws to the recorded ones: a control request's id and a user
/// message's `uuid`.
/// A background task's id, which the workspace draws at random (`src/workspace/tasks.zig`), from
/// the first tool result that names it.
fn learnTask(
    arena: Allocator,
    ids: *std.ArrayList(Pair),
    recorded: []const u8,
    ours: []const u8,
) !void {
    const marker = "running in background with ID: ";
    const id_len = 9;
    const r_at = std.mem.indexOf(u8, recorded, marker) orelse return;
    const o_at = std.mem.indexOf(u8, ours, marker) orelse return;
    const r = recorded[r_at + marker.len ..];
    const o = ours[o_at + marker.len ..];
    if (r.len < id_len or o.len < id_len) return;
    if (std.mem.eql(u8, r[0..id_len], o[0..id_len])) return;
    for (ids.items) |pair| if (std.mem.eql(u8, pair.recorded, r[0..id_len])) return;
    try ids.append(arena, .{
        .recorded = try arena.dupe(u8, r[0..id_len]),
        .ours = try arena.dupe(u8, o[0..id_len]),
    });
}

fn learn(arena: Allocator, ids: *std.ArrayList(Pair), recorded: Value, ours: Value) !void {
    if (recorded != .object or ours != .object) return;
    for ([_][]const u8{ "request_id", "uuid" }) |name| {
        const r = stringField(recorded, name) orelse continue;
        const o = stringField(ours, name) orelse continue;
        if (std.mem.eql(u8, r, o)) continue;
        try ids.append(arena, .{ .recorded = r, .ours = try arena.dupe(u8, o) });
    }
}

/// Replaces each mapped id inside JSON string values, as whole quoted strings or after `=`.
fn replace(
    arena: Allocator,
    text: []const u8,
    ids: []const Pair,
    direction: enum { to_ours, to_recorded },
) ![]const u8 {
    var out = text;
    for (ids) |pair| {
        const from = if (direction == .to_ours) pair.recorded else pair.ours;
        const to = if (direction == .to_ours) pair.ours else pair.recorded;
        if (from.len == 0) continue;
        out = try std.mem.replaceOwned(u8, arena, out, from, to);
    }
    return out;
}

/// JSON equality, with object keys in any order: both sides sort their keys, then compare as
/// written.
fn equal(arena: Allocator, a: *Value, b: *Value) !bool {
    try sortKeys(arena, a);
    try sortKeys(arena, b);
    const x = try std.json.Stringify.valueAlloc(arena, a.*, .{});
    const y = try std.json.Stringify.valueAlloc(arena, b.*, .{});
    return std.mem.eql(u8, x, y);
}

/// Sorts the keys of every object in `root`, with a stack in place of recursion.
fn sortKeys(arena: Allocator, root: *Value) !void {
    var stack: std.ArrayList(*Value) = .empty;
    try stack.append(arena, root);
    while (stack.pop()) |v| switch (v.*) {
        .array => |*a| for (a.items) |*item| try stack.append(arena, item),
        .object => |*o| {
            const Context = struct {
                keys: []const []const u8,
                pub fn lessThan(c: @This(), i: usize, j: usize) bool {
                    return std.mem.lessThan(u8, c.keys[i], c.keys[j]);
                }
            };
            o.sort(Context{ .keys = o.keys() });
            for (o.values()) |*item| try stack.append(arena, item);
        },
        else => {},
    };
}

fn stringField(v: Value, name: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const f = v.object.get(name) orelse return null;
    return if (f == .string) f.string else null;
}
