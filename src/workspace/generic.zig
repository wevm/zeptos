//! The generic harness's file tools, `read_file`, `write_file`, `edit_file`, `glob_files`, and
//! `grep_files`, over the host filesystem interface in `fs.zig`, and the two halves of `shell`
//! around the host's process, `prepareShell` and `finishShell`. This layer does no I/O. The
//! native host (`src/host/workspace.zig`) and JavaScript hosts (through `wasm.zig`) share it.
//!
//! Ported from fx at 1ed36ddd (vercel-labs/fx, Apache-2.0, Copyright 2025 Vercel, Inc.), which
//! owns the behavior and every result text. `tests/oracle/fx/generic-tools` and
//! `generic-tool-edges` hold the texts fx returned for these calls:
//! - `src/tools/filesystem/read_file.zig`: `formatReadOutput` (`:387-435`), line selection and
//!   clipping (`:262-364`), the binary text (`:160-167`), and `Path not found`.
//! - `src/tools/filesystem/write_file.zig` and `edit_file.zig`: `wrote` and `edited` with the
//!   file's new size.
//! - `src/core/tooling/file_mutation.zig:1529-1690`: the not-found text and the not-unique text
//!   with its occurrence lines and snippets.
//! - `src/tools/filesystem/glob_files.zig:85-212` and `src/core/workspace/glob_pattern.zig:56-171`:
//!   the search root, a slash-free pattern matched against each basename, `**` segments, and
//!   the output and its cap of 100 entries (`tool_dispatch.zig:52`).
//! - `src/tools/filesystem/grep_files.zig:309-525`: literal search, the three modes, context
//!   lines (at most 5), `head_limit` (default 200) and `offset`, and their texts.
//! - `src/core/workspace/tool_files.zig`: candidates sorted bytewise, the default skipped names
//!   (`tool_dispatch.zig:42-51`), and hidden folders skipped unless the root or the pattern names
//!   one (`:175-183`).
//! - `src/core/tooling/tool_dispatch.zig:968`: `Unsupported tool` for a name outside the catalog,
//!   as the fx binary answered it.
//!
//! Differences from fx:
//! - No read tracker: a write or an edit never asks for a read first, and fx's freshness checks
//!   and its closest-match hint for a missing `old_string` are not ported, so that failure
//!   always has fx's plain text.
//! - Images are not attached: an image file reads as binary.
//! - Inside a git repository fx lists files by git's ignore rules. Here the skipped names and
//!   hidden folders apply everywhere, and symbolic links are not followed in a listing.
//! - Case-insensitive grep folds ASCII only, where fx folds Unicode simple case.
//! - Argument errors, unreadable files, and failed writes have zeptos's texts, not fx's
//!   structured JSON failures.
//! - A read shows at most 400 lines and 2,000 bytes a line, as fx's defaults, without fx's
//!   256 KiB total budget, and reads at most 10 MiB of a file.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const fs = @import("fs.zig");
const Fs = fs.Fs;
const tasks = @import("tasks.zig");
const workspace = @import("workspace.zig");

pub const Result = workspace.Workspace.Result;

/// Runs one call on `files`, with relative paths resolved against `root`, an absolute path.
/// `input` is the call's arguments as JSON text. A name outside these five tools returns fx's
/// `Unsupported tool` text, never a Zig error.
pub fn run(
    gpa: Allocator,
    files: Fs,
    root: []const u8,
    name: []const u8,
    input: []const u8,
) error{OutOfMemory}!Result {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const call: Call = .{ .arena = arena_state.allocator(), .fs = files, .root = root };
    const reply: Reply = blk: {
        const Tool = enum { read_file, write_file, edit_file, glob_files, grep_files };
        const tool = std.meta.stringToEnum(
            Tool,
            name,
        ) orelse break :blk .{
            .text = try call.arena.print("Unsupported tool: {s}", .{name}),
            .is_error = true,
        };
        const parsed = std.json.parseFromSliceLeaky(
            std.json.Value,
            call.arena,
            input,
            .{ .duplicate_field_behavior = .use_last },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :blk try call.failure("{s} arguments must be a JSON object", .{name}),
        };
        if (parsed != .object) break :blk try call.failure(
            "{s} arguments must be a JSON object",
            .{name},
        );
        const args: Args = .{ .call = &call, .tool = name, .object = parsed.object };
        break :blk switch (tool) {
            .read_file => try call.read(args),
            .write_file => try call.write(args),
            .edit_file => try call.edit(args),
            .glob_files => try call.glob(args),
            .grep_files => try call.grep(args),
        };
    };
    // Every reply, a failure included, says something.
    assert(reply.text.len != 0);
    // A reply may quote a file that is not UTF-8, and it goes into JSON.
    const text = try workspace.lossy(call.arena, reply.text);
    return .{ .text = try gpa.dupe(u8, text), .is_error = reply.is_error };
}

const Reply = struct { text: []const u8, is_error: bool = false };

/// A `shell` command for the host to run with `bash -c script` in `cwd`.
pub const Shell = struct { script: []const u8, cwd: []const u8 };

pub const PreparedShell = union(enum) {
    /// The call's result, text owned by the caller, free with gpa.
    reply: Result,
    /// A command to run, its slices in the arena given to `prepareShell`.
    run: Shell,
};

/// Plans one `shell` call in `root`. A `run` answers as fx's `formatSnapshotRaw` does
/// (`src/tools/shell/shell.zig:2394-2453`) once `finishShell` has the output, and `interact` or
/// `stop` answers fx's text for a session that does not exist, as the fx binary did in
/// `tests/oracle/fx/generic-tool-edges`.
///
/// Differences from fx:
/// - The command runs to its end under `bash -c` with stderr merged into stdout, in the
///   workspace's environment, with no PTY and no startup files. fx starts the user's shell,
///   returns a `session_id` after `yield_time_ms`, and kills at `timeout_ms`. Here
///   `yield_time_ms`, `timeout_ms`, and `profile` are not read, so no session outlives its call.
/// - No `full_output_handle`: fx saves the whole output to a file and names it. The output is
///   never cut, so it is the whole output.
/// - No `retry_guidance` for a shell parse error or a usage banner, and a command that a
///   signal ends reads `exit_code` 128 plus the signal, where fx writes `signal`.
/// - Arguments that are not an object with a string `action` (and `command`, for `run`)
///   fail with zeptos's text.
pub fn prepareShell(
    gpa: Allocator,
    arena: Allocator,
    root: []const u8,
    input: []const u8,
) error{OutOfMemory}!PreparedShell {
    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        input,
        .{ .duplicate_field_behavior = .use_last },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => std.json.Value.null,
    };
    const object = if (parsed == .object) parsed.object else return .{
        .reply = .{
            .text = try gpa.dupe(u8, "shell arguments must be an object with a string action"),
            .is_error = true,
        },
    };
    const field = struct {
        fn of(o: std.json.ObjectMap, name: []const u8) error{Invalid}!?[]const u8 {
            return switch (o.get(name) orelse return null) {
                .null => null,
                .string => |text| text,
                else => error.Invalid,
            };
        }
    }.of;
    const action = (field(object, "action") catch null) orelse return .{
        .reply = .{
            .text = try gpa.dupe(u8, "shell arguments must be an object with a string action"),
            .is_error = true,
        },
    };
    const command = field(
        object,
        "command",
    ) catch return .{
        .reply = .{
            .text = try gpa.dupe(u8, "shell arguments must be an object with a string action"),
            .is_error = true,
        },
    };
    const cwd = field(
        object,
        "cwd",
    ) catch return .{
        .reply = .{
            .text = try gpa.dupe(u8, "shell arguments must be an object with a string action"),
            .is_error = true,
        },
    };
    if (!std.mem.eql(u8, action, "run")) return .{
        .reply = .{
            .text = try gpa.dupe(
                u8,
                "{\"error\":{\"tool\":\"shell\",\"code\":\"ExecutionNotFound\",\"retryable\":fal" ++
                    "se}}",
            ),
            .is_error = true,
        },
    };
    const text = command orelse return .{
        .reply = .{
            .text = try gpa.dupe(u8, "shell field \"command\" must be a string for run"),
            .is_error = true,
        },
    };
    const script = try std.mem.concat(arena, u8, &.{ "exec 2>&1\n", text });
    const directory = try resolve(arena, root, cwd orelse "");
    assert(std.mem.endsWith(u8, script, text));
    assert(directory[0] == '/');
    return .{ .run = .{ .script = script, .cwd = directory } };
}

/// The result of a `shell` run the host carried out: `output` is what the command printed,
/// `code` its exit code or 128 plus the signal, and `duration_ms` its wall time.
pub fn finishShell(
    gpa: Allocator,
    output: []const u8,
    code: u32,
    duration_ms: u64,
) error{OutOfMemory}!Result {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(
        arena,
        try arena.print(
            "{{\"state\":\"completed\",\"exit_code\":{d},\"duration_ms\":{d},\"output_delta\":",
            .{ code, duration_ms },
        ),
    );
    try tasks.jsonString(arena, &out, output);
    try out.append(arena, '}');
    assert(out.items.len > output.len);
    assert(out.items[0] == '{');
    return .{ .text = try gpa.dupe(u8, out.items), .is_error = false };
}

/// fx's defaults: `default_max_list_entries`, `default_max_read_file_lines`, and
/// `default_max_read_file_line_len` (`tool_dispatch.zig:52-55`), grep's `output_cap`
/// (`grep_search.zig:13`), its context cap (`grep_files.zig:17`), and read_file's snapshot cap
/// (`read_file.zig:16`).
const max_list_entries = 100;
const max_read_lines = 400;
const max_line_bytes = 2000;
const grep_output_cap = 200;
const max_context_lines = 5;
const max_file_bytes = 10 * 1024 * 1024;
comptime {
    // Offsets and line numbers in a loaded file fit a u32.
    assert(max_file_bytes < std.math.maxInt(u32));
}
/// fx's `default_candidate_cap` (`tool_files.zig:20`).
const max_candidates = 100_000;
const line_truncated_suffix = "... (line truncated)";
const skipped_names = [_][]const u8{
    ".git",
    ".zig-cache",
    "zig-out",
    "node_modules",
    ".next",
    "dist",
    "build",
    "coverage",
};
const not_found_message = "edit_file failed: old_string not found in file. Re-read the file to " ++
    "see its current contents; if the change is already applied, do not retry this edit.";

const Args = struct {
    call: *const Call,
    tool: []const u8,
    object: std.json.ObjectMap,

    const Missing = error{Invalid};

    fn string(a: Args, name: []const u8) ?[]const u8 {
        const value = a.object.get(name) orelse return null;
        return if (value == .string) value.string else null;
    }

    fn integer(a: Args, name: []const u8) ?i64 {
        const value = a.object.get(name) orelse return null;
        return if (value == .integer) value.integer else null;
    }

    fn boolean(a: Args, name: []const u8) bool {
        const value = a.object.get(name) orelse return false;
        return value == .bool and value.bool;
    }
};

const Call = struct {
    arena: Allocator,
    fs: Fs,
    root: []const u8,

    fn failure(c: Call, comptime format: []const u8, args: anytype) error{OutOfMemory}!Reply {
        return .{ .text = try c.arena.print(format, args), .is_error = true };
    }

    fn required(
        c: Call,
        a: Args,
        name: []const u8,
    ) error{OutOfMemory}!union(enum) { ok: []const u8, failed: Reply } {
        if (a.string(name)) |value| return .{ .ok = value };
        return .{
            .failed = try c.failure("{s} field \"{s}\" must be a string", .{ a.tool, name }),
        };
    }

    /// `pathing.resolveWorkspaceOrExternalPath`: absolute, or relative to the workspace.
    fn resolve(c: Call, path: []const u8) error{OutOfMemory}![]const u8 {
        return normalize(
            c.arena,
            if (std.mem.startsWith(u8, path, "/")) path else try join(c.arena, c.root, path),
        );
    }

    /// `pathing.workspaceRelativePath`: relative to the workspace when inside it, else absolute.
    fn display(c: Call, absolute: []const u8) []const u8 {
        assert(absolute.len != 0);
        if (std.mem.eql(u8, absolute, c.root)) return ".";
        if (std.mem.startsWith(
            u8,
            absolute,
            c.root,
        ) and absolute.len > c.root.len and
            absolute[c.root.len] == '/') return absolute[c.root.len + 1 ..];
        if (std.mem.eql(u8, c.root, "/") and absolute.len > 1) return absolute[1..];
        return absolute;
    }

    /// The whole file, at most `max_file_bytes`, or why not.
    fn load(
        c: Call,
        path: []const u8,
    ) error{OutOfMemory}!union(enum) { ok: []const u8, not_found, not_file, failed: []const u8 } {
        const stat = switch (try c.fs.stat(c.arena, path, true)) {
            .ok => |s| s,
            .not_found => return .not_found,
            .failed => |text| return .{ .failed = text },
        };
        if (stat.kind != .file) return .not_file;
        const buffer = try c.arena.alloc(u8, @intCast(@min(stat.size, max_file_bytes)));
        assert(buffer.len <= max_file_bytes);
        var len: u32 = 0;
        while (len < buffer.len) {
            const n = switch (try c.fs.read(c.arena, path, len, buffer[len..])) {
                .ok => |n| n,
                .not_found => return .not_found,
                .failed => |text| return .{ .failed = text },
            };
            if (n == 0) break;
            // `Fs.read` returns at most the `buffer.len - len` bytes asked for.
            len += @intCast(n);
        }
        assert(len <= buffer.len);
        return .{ .ok = buffer[0..len] };
    }

    fn read(c: Call, a: Args) error{OutOfMemory}!Reply {
        const raw = switch (try c.required(a, "path")) {
            .ok => |p| p,
            .failed => |r| return r,
        };
        const path = std.mem.trim(u8, raw, " \t\r\n");
        if (path.len == 0) return c.failure("read_file field \"path\" must not be empty", .{});
        var start_line: u64 = 1;
        var line_count: u64 = max_read_lines;
        inline for (.{ .{ "start_line", &start_line }, .{ "line_count", &line_count } }) |field| {
            if (a.object.get(field[0])) |value| {
                if (value != .integer or value.integer < 1) return c.failure(
                    "read_file field \"{s}\" must be a positive integer",
                    .{field[0]},
                );
                field[1].* = @intCast(value.integer);
            }
        }
        line_count = @min(line_count, max_read_lines);
        assert(start_line >= 1);
        assert(line_count >= 1);
        const target = try c.resolve(path);
        const content = switch (try c.load(target)) {
            .ok => |bytes| bytes,
            .not_found => return c.failure("Path not found: {s}", .{path}),
            .not_file => return c.failure("Not a regular file: {s}", .{path}),
            .failed => |text| return c.failure("read_file failed: {s}", .{text}),
        };
        const rel = c.display(target);
        var out: std.ArrayList(u8) = .empty;
        try out.print(c.arena, "<path>{s}</path>\n<content>", .{rel});
        if (!modelSafe(content)) {
            try out.print(
                c.arena,
                "binary or non-utf8 file omitted ({d} bytes)</content>",
                .{content.len},
            );
            return .{ .text = out.items };
        }
        try out.append(c.arena, '\n');
        // Selected lines, each clipped, and the width of the last line number.
        // A loaded file holds at most `max_file_bytes`, so its offsets and line numbers fit.
        assert(content.len <= max_file_bytes);
        const Line = struct { number: u32, text: []const u8, clipped: bool };
        var lines: std.ArrayList(Line) = .empty;
        var total: u32 = 0;
        var truncated = false;
        var stopped = false;
        var at: u32 = 0;
        while (at < content.len) {
            const end = std.mem.indexOfScalarPos(u8, content, at, '\n') orelse content.len;
            total += 1;
            if (total >= start_line and !stopped) {
                if (lines.items.len >= line_count) {
                    truncated = true;
                    stopped = true;
                } else {
                    const text = content[at..end];
                    const clipped = text.len > max_line_bytes;
                    truncated = truncated or clipped;
                    try lines.append(
                        c.arena,
                        .{
                            .number = total,
                            .text = text[0..@min(text.len, max_line_bytes)],
                            .clipped = clipped,
                        },
                    );
                }
            }
            if (end == content.len) break;
            at = @intCast(end + 1);
        }
        assert(lines.items.len <= line_count);
        if (lines.items.len > 0) {
            const width = digits(lines.items[lines.items.len - 1].number);
            for (lines.items) |line| {
                try out.print(c.arena, "{d}", .{line.number});
                try out.appendNTimes(c.arena, ' ', width - digits(line.number));
                try out.append(c.arena, '\t');
                try out.appendSlice(c.arena, line.text);
                if (line.clipped) try out.appendSlice(c.arena, line_truncated_suffix);
                try out.append(c.arena, '\n');
            }
        } else if (total > 0 and start_line > total) {
            try out.print(
                c.arena,
                "... [start_line {d} is beyond end of file; total lines {d}]\n",
                .{ start_line, total },
            );
        }
        const covers = !truncated and start_line == 1 and lines.items.len == total;
        if (!covers and (lines.items.len > 0 or truncated)) try out.print(
            c.arena,
            "... [showing {d} of {d} lines; use start_line/line_count to read more.]\n",
            .{ lines.items.len, total },
        );
        try out.appendSlice(c.arena, "</content>");
        return .{ .text = out.items };
    }

    fn write(c: Call, a: Args) error{OutOfMemory}!Reply {
        const path = switch (try c.required(a, "path")) {
            .ok => |p| p,
            .failed => |r| return r,
        };
        const content = switch (try c.required(a, "content")) {
            .ok => |p| p,
            .failed => |r| return r,
        };
        const target = try c.resolve(path);
        if (parentOf(target)) |dir| switch (try c.fs.makePath(c.arena, dir)) {
            .ok => {},
            .not_found => return c.failure("write_file failed: {s}", .{fs.not_found_text}),
            .failed => |text| return c.failure("write_file failed: {s}", .{text}),
        };
        switch (try c.fs.writeAtomic(c.arena, target, content)) {
            .ok => {},
            .not_found => return c.failure("write_file failed: {s}", .{fs.not_found_text}),
            .failed => |text| return c.failure("write_file failed: {s}", .{text}),
        }
        return .{
            .text = try c.arena.print("wrote {s} ({d} bytes)", .{ c.display(target), content.len }),
        };
    }

    fn edit(c: Call, a: Args) error{OutOfMemory}!Reply {
        var fields: [3][]const u8 = undefined;
        for ([_][]const u8{
            "path",
            "old_string",
            "new_string",
        }, &fields) |name, *field| field.* = switch (try c.required(a, name)) {
            .ok => |p| p,
            .failed => |r| return r,
        };
        const path, const old, const new = fields;
        if (old.len == 0) return c.failure("edit_file field \"old_string\" must not be empty", .{});
        const target = try c.resolve(path);
        const content = switch (try c.load(target)) {
            .ok => |bytes| bytes,
            .not_found => return c.failure(
                "file mutation target resolution failed: file_not_found",
                .{},
            ),
            .not_file => return c.failure(
                "file mutation target resolution failed: not_regular_file",
                .{},
            ),
            .failed => |text| return c.failure("edit_file failed: {s}", .{text}),
        };
        const count = std.mem.count(u8, content, old);
        if (count == 0) return c.failure(not_found_message, .{});
        if (count > 1) return .{
            // A loaded file holds at most `max_file_bytes`, so the count fits.
            .text = try notUnique(c.arena, content, old, @intCast(count)),
            .is_error = true,
        };
        const at = std.mem.indexOf(u8, content, old).?;
        const edited = try std.mem.concat(
            c.arena,
            u8,
            &.{ content[0..at], new, content[at + old.len ..] },
        );
        assert(edited.len + old.len == content.len + new.len);
        switch (try c.fs.writeAtomic(c.arena, target, edited)) {
            .ok => {},
            .not_found => return c.failure("edit_file failed: {s}", .{fs.not_found_text}),
            .failed => |text| return c.failure("edit_file failed: {s}", .{text}),
        }
        return .{
            .text = try c.arena.print("edited {s} ({d} bytes)", .{ c.display(target), edited.len }),
        };
    }

    /// The search root: the workspace, or `path` resolved against it, and whether it is a folder.
    fn searchRoot(
        c: Call,
        a: Args,
    ) error{
        OutOfMemory,
    }!union(enum) { ok: struct { absolute: []const u8, folder: bool }, failed: Reply } {
        const path = a.string("path") orelse "";
        const absolute = try c.resolve(path);
        return switch (try c.fs.stat(c.arena, absolute, true)) {
            .ok => |s| .{ .ok = .{ .absolute = absolute, .folder = s.kind == .directory } },
            .not_found => .{
                .failed = try c.failure(
                    "Unable to resolve {s} search root: {s} (FileNotFound)",
                    .{ if (std.mem.eql(u8, a.tool, "glob_files")) "glob" else "grep", path },
                ),
            },
            .failed => |text| .{ .failed = try c.failure("{s} failed: {s}", .{ a.tool, text }) },
        };
    }

    /// Every file under `root`, relative to it, sorted bytewise, as fx's `tool_files.list`.
    fn list(c: Call, root: []const u8, hidden: bool) error{OutOfMemory}![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        var pending: std.ArrayList([]const u8) = .empty;
        try pending.append(c.arena, "");
        while (pending.pop()) |relative| {
            const dir = if (relative.len == 0) root else try join(c.arena, root, relative);
            const names = switch (try c.fs.list(c.arena, dir)) {
                .ok => |n| n,
                .not_found, .failed => continue,
            };
            for (names) |name| {
                if (skipped(name)) continue;
                const child = if (relative.len == 0) name else try join(c.arena, relative, name);
                const stat = switch (try c.fs.stat(
                    c.arena,
                    try join(c.arena, root, child),
                    false,
                )) {
                    .ok => |s| s,
                    .not_found, .failed => continue,
                };
                switch (stat.kind) {
                    .file => if (found.items.len < max_candidates) try found.append(c.arena, child),
                    .directory => if (hidden or name[0] != '.') try pending.append(c.arena, child),
                    .sym_link, .other => {},
                }
            }
        }
        assert(found.items.len <= max_candidates);
        // A heap sort, since names are unique and `std.mem.sort` costs zeptos 17 KB.
        std.sort.heap([]const u8, found.items, {}, lessThan);
        return found.items;
    }

    fn glob(c: Call, a: Args) error{OutOfMemory}!Reply {
        const pattern = switch (try c.required(a, "pattern")) {
            .ok => |p| p,
            .failed => |r| return r,
        };
        const count_only = if (a.string("mode")) |mode| std.mem.eql(u8, mode, "count") else false;
        const root = switch (try c.searchRoot(a)) {
            .ok => |r| r,
            .failed => |r| return r,
        };
        const root_relative = c.display(root.absolute);
        var matches: std.ArrayList([]const u8) = .empty;
        // At most `max_candidates` files, or the one file named.
        var total: u32 = 0;
        var truncated = false;
        if (root.folder) {
            const hidden = hiddenFolder(root_relative) or hiddenFolder(pattern);
            for (try c.list(root.absolute, hidden)) |candidate| {
                if (!matchesPath(pattern, candidate)) continue;
                total += 1;
                if (count_only) continue;
                if (matches.items.len >= max_list_entries) {
                    truncated = true;
                    break;
                }
                try matches.append(
                    c.arena,
                    if (std.mem.eql(u8, root_relative, ".")) candidate else try join(
                        c.arena,
                        root_relative,
                        candidate,
                    ),
                );
            }
        } else if (matchesPath(pattern, basename(root_relative))) {
            total += 1;
            try matches.append(c.arena, root_relative);
        }
        assert(matches.items.len <= max_list_entries);
        assert(matches.items.len <= total);
        if (count_only) return .{
            .text = try c.arena.print("[glob] count {d} matches for {s}\n", .{ total, pattern }),
        };
        if (matches.items.len == 0) return .{
            .text = try c.arena.print("[glob] no matches for {s}\n", .{pattern}),
        };
        var out: std.ArrayList(u8) = .empty;
        try out.print(c.arena, "[glob] {d} matches for {s}\n", .{ matches.items.len, pattern });
        for (matches.items) |match| try out.print(c.arena, " - {s}\n", .{match});
        if (truncated) try out.print(
            c.arena,
            "... truncated to first {d} matches\n",
            .{max_list_entries},
        );
        return .{ .text = out.items };
    }

    fn grep(c: Call, a: Args) error{OutOfMemory}!Reply {
        const pattern = switch (try c.required(a, "pattern")) {
            .ok => |p| p,
            .failed => |r| return r,
        };
        if (pattern.len == 0) return c.failure(
            "grep_files field \"pattern\" must not be empty",
            .{},
        );
        const Mode = enum { matches, files_with_matches, count };
        const mode = std.meta.stringToEnum(
            Mode,
            a.string("mode") orelse "matches",
        ) orelse return c.failure(
            "grep_files field \"mode\" must be matches, files_with_matches, or count",
            .{},
        );
        var head_limit: u64 = grep_output_cap;
        var offset: u64 = 0;
        var context: u64 = 0;
        inline for (.{
            .{ "head_limit", &head_limit, 1, "positive" },
            .{ "offset", &offset, 0, "non-negative" },
            .{ "context_lines", &context, 0, "non-negative" },
        }) |field| {
            if (a.object.get(field[0])) |value| {
                if (value != .integer or value.integer < field[2]) return c.failure(
                    "grep_files field \"{s}\" must be a {s} integer",
                    .{ field[0], field[3] },
                );
                field[1].* = @intCast(value.integer);
            }
        }
        context = @min(context, max_context_lines);
        assert(head_limit >= 1);
        assert(context <= max_context_lines);
        const insensitive = a.boolean("case_insensitive");
        const include = a.string("include");
        const root = switch (try c.searchRoot(a)) {
            .ok => |r| r,
            .failed => |r| return r,
        };
        const candidates: []const []const u8 = if (root.folder) try c.list(
            root.absolute,
            hiddenFolder(c.display(root.absolute)),
        ) else &.{""};
        const Match = struct {
            path: []const u8,
            content: []const u8,
            line: u32,
            text: []const u8,
        };
        var matches: std.ArrayList(Match) = .empty;
        // At most `max_candidates` files, or the one file named.
        var files: u32 = 0;
        for (candidates) |candidate| {
            if (include) |glob_pattern| if (!matchesPath(
                glob_pattern,
                if (candidate.len == 0) basename(root.absolute) else candidate,
            )) continue;
            const absolute = if (candidate.len == 0) root.absolute else try join(
                c.arena,
                root.absolute,
                candidate,
            );
            const content = switch (try c.load(absolute)) {
                .ok => |bytes| bytes,
                else => continue,
            };
            if (!modelSafe(content)) continue;
            // A loaded file holds at most `max_file_bytes`, so its offsets and line numbers fit.
            assert(content.len <= max_file_bytes);
            var number: u32 = 1;
            var at: u32 = 0;
            var any = false;
            while (at < content.len) : (number += 1) {
                const end = std.mem.indexOfScalarPos(u8, content, at, '\n') orelse content.len;
                const line = content[at..end];
                if (contains(line, pattern, insensitive)) {
                    any = true;
                    try matches.append(
                        c.arena,
                        .{
                            .path = c.display(absolute),
                            .content = content,
                            .line = number,
                            .text = line,
                        },
                    );
                }
                if (end == content.len) break;
                at = @intCast(end + 1);
            }
            files += @intFromBool(any);
        }
        assert(files <= candidates.len);
        var out: std.ArrayList(u8) = .empty;
        switch (mode) {
            .count => try out.print(
                c.arena,
                "[grep] count {d} matching lines in {d} files for {s}\n",
                .{ matches.items.len, files, pattern },
            ),
            .matches => {
                const total = matches.items.len;
                const start = @min(offset, total);
                const end = @min(start + @min(head_limit, max_list_entries), total);
                if (total == 0) {
                    try out.print(c.arena, "[grep] no matches for {s}\n", .{pattern});
                } else if (end == start) {
                    try out.print(
                        c.arena,
                        "[grep] no matches for {s} at offset {d} ({d} total matches)\n",
                        .{ pattern, offset, total },
                    );
                } else {
                    try out.print(c.arena, "[grep] {d} matches for {s}", .{ end - start, pattern });
                    if (start != 0 or end != total) try out.print(
                        c.arena,
                        " (showing {d}-{d} of {d})",
                        .{ start + 1, end, total },
                    );
                    try out.append(c.arena, '\n');
                    // Both ends are at most `total`, a length, so they fit an index.
                    for (matches.items[@intCast(start)..@intCast(end)]) |match| {
                        if (context > 0) try contextLines(
                            c.arena,
                            &out,
                            match.path,
                            match.content,
                            match.line -| context,
                            match.line,
                        );
                        try out.print(c.arena, " - {s}:{d}: ", .{ match.path, match.line });
                        try writeClipped(c.arena, &out, match.text);
                        if (context > 0) try contextLines(
                            c.arena,
                            &out,
                            match.path,
                            match.content,
                            match.line + 1,
                            match.line + context + 1,
                        );
                    }
                }
                if (end < total) try out.print(
                    c.arena,
                    "... more matches available; use offset {d} to continue\n",
                    .{end},
                );
            },
            .files_with_matches => {
                var paths: std.ArrayList([]const u8) = .empty;
                for (matches.items) |match| {
                    if (paths.items.len > 0 and std.mem.eql(
                        u8,
                        paths.items[paths.items.len - 1],
                        match.path,
                    )) continue;
                    try paths.append(c.arena, match.path);
                }
                const total = paths.items.len;
                const start = @min(offset, total);
                const end = @min(start + @min(head_limit, max_list_entries), total);
                if (total == 0) {
                    try out.print(c.arena, "[grep] no files with matches for {s}\n", .{pattern});
                } else if (end == start) {
                    try out.print(
                        c.arena,
                        "[grep] no files with matches for {s} at offset {d} ({d} total files)\n",
                        .{ pattern, offset, total },
                    );
                } else {
                    try out.print(
                        c.arena,
                        "[grep] {d} files with matches for {s}",
                        .{ end - start, pattern },
                    );
                    if (start != 0 or end != total) try out.print(
                        c.arena,
                        " (showing {d}-{d} of {d})",
                        .{ start + 1, end, total },
                    );
                    try out.append(c.arena, '\n');
                    // Both ends are at most `total`, a length, so they fit an index.
                    for (paths.items[@intCast(start)..@intCast(end)]) |path| try out.print(
                        c.arena,
                        " - {s}\n",
                        .{path},
                    );
                }
                if (end < total) try out.print(
                    c.arena,
                    "... more files available; use offset {d} to continue\n",
                    .{end},
                );
            },
        }
        return .{ .text = out.items };
    }
};

/// `a/b`, for an `a` that does not end in a slash, unless it is the root.
pub fn join(arena: Allocator, a: []const u8, b: []const u8) error{OutOfMemory}![]const u8 {
    const joined = try std.mem.concat(
        arena,
        u8,
        &.{ a, if (std.mem.endsWith(u8, a, "/")) "" else "/", b },
    );
    assert(joined.len >= a.len + b.len);
    assert(std.mem.endsWith(u8, joined, b));
    return joined;
}

/// `path` resolved against the absolute `base`, as Zig's POSIX `path.resolve` does: an
/// absolute `path` alone, else `base/path`, normalized.
pub fn resolve(arena: Allocator, base: []const u8, path: []const u8) error{OutOfMemory}![]const u8 {
    return normalize(
        arena,
        if (std.mem.startsWith(u8, path, "/")) path else try join(arena, base, path),
    );
}

/// An absolute path with `.` dropped and `..` popping a component, staying at the root.
fn normalize(arena: Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            _ = parts.pop();
            continue;
        }
        try parts.append(arena, part);
    }
    const normal = try std.mem.concat(
        arena,
        u8,
        &.{ "/", try std.mem.join(arena, "/", parts.items) },
    );
    assert(normal[0] == '/');
    if (normal.len > 1) assert(normal[normal.len - 1] != '/');
    return normal;
}

/// The folder an absolute path is in, or null for the root.
pub fn parentOf(path: []const u8) ?[]const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return null;
    if (path.len == 1) return null;
    assert(slash < path.len);
    return if (slash == 0) "/" else path[0..slash];
}

pub fn basename(path: []const u8) []const u8 {
    const name = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0..];
    assert(std.mem.indexOfScalar(u8, name, '/') == null);
    return name;
}

/// `writeContextRange`: lines `first` (from 1) up to `end`, exclusive.
fn contextLines(
    arena: Allocator,
    out: *std.ArrayList(u8),
    path: []const u8,
    content: []const u8,
    first: u64,
    end: u64,
) error{OutOfMemory}!void {
    assert(first < end);
    // A loaded file holds at most `max_file_bytes`, so its offsets and line numbers fit.
    assert(content.len <= max_file_bytes);
    var number: u32 = 1;
    var at: u32 = 0;
    while (at < content.len) : (number += 1) {
        const line_end = std.mem.indexOfScalarPos(u8, content, at, '\n') orelse content.len;
        if (number >= end) break;
        if (number >= @max(first, 1)) {
            try out.print(arena, "   {s}:{d}- ", .{ path, number });
            try writeClipped(arena, out, content[at..line_end]);
        }
        at = @intCast(line_end + 1);
    }
}

/// `writeClippedLine`.
fn writeClipped(
    arena: Allocator,
    out: *std.ArrayList(u8),
    line: []const u8,
) error{OutOfMemory}!void {
    const before = out.items.len;
    try out.appendSlice(arena, line[0..@min(line.len, max_line_bytes)]);
    if (line.len > max_line_bytes) try out.appendSlice(arena, "...");
    try out.append(arena, '\n');
    assert(out.items.len > before);
    assert(out.items.len - before <= max_line_bytes + 4);
}

/// `notUniqueMessage`, `occurrenceLines`, and `appendOccurrenceSnippets` (`file_mutation.zig:
/// 1598-1690`): up to 5 lines named, and up to 3 occurrences shown from 2 lines above each,
/// within 2,048 bytes.
fn notUnique(
    arena: Allocator,
    content: []const u8,
    old: []const u8,
    count: u32,
) error{OutOfMemory}![]const u8 {
    assert(count > 1);
    assert(old.len != 0);
    // A loaded file holds at most `max_file_bytes`, so its offsets and line numbers fit.
    assert(content.len <= max_file_bytes);
    var numbers: [5]u32 = undefined;
    var listed: u32 = 0;
    var more = false;
    var line: u32 = 1;
    var scanned: u32 = 0;
    var index: u32 = 0;
    while (std.mem.indexOfPos(u8, content, index, old)) |position| {
        line += @intCast(std.mem.count(u8, content[scanned..position], "\n"));
        scanned = @intCast(position);
        index = @intCast(position + old.len);
        if (listed > 0 and numbers[listed - 1] == line) continue;
        if (listed == numbers.len) {
            more = true;
            break;
        }
        numbers[listed] = line;
        listed += 1;
    }
    // Two or more occurrences exist, so at least one line is named.
    assert(listed >= 1);
    var out: std.ArrayList(u8) = .empty;
    try out.print(
        arena,
        "edit_file failed: old_string is not unique (found {d} occurrences, on line{s} ",
        .{ count, if (listed == 1) "" else "s" },
    );
    for (numbers[0..listed], 0..) |number, i| try out.print(
        arena,
        "{s}{d}",
        .{ if (i == 0) "" else ", ", number },
    );
    if (more) try out.appendSlice(arena, ", ...");
    try out.appendSlice(arena, "), provide more context");
    var shown: u32 = 0;
    var shown_bytes: u32 = 0;
    var previous_end: u32 = 0;
    var search: u32 = 0;
    while (shown < 3) {
        const position = std.mem.indexOfPos(u8, content, search, old) orelse break;
        search = @intCast(position + old.len);
        if (shown > 0 and position < previous_end) continue;
        var begin = position;
        var back: u32 = 0;
        while (begin > 0) : (begin -= 1) {
            if (content[begin - 1] != '\n') continue;
            if (back == 2) break;
            back += 1;
        }
        if (shown > 0) begin = @min(@max(begin, previous_end + 1), position);
        const line_end = if (old[old.len - 1] == '\n') search - 1 else std.mem.indexOfScalarPos(
            u8,
            content,
            search,
            '\n',
        ) orelse content.len;
        const end = if (line_end > begin and
            content[line_end - 1] == '\r') line_end - 1 else line_end;
        if (shown_bytes + (end - begin) > 2048) break;
        const first = 1 + std.mem.count(u8, content[0..begin], "\n");
        const last = first + std.mem.count(u8, content[begin..end], "\n");
        if (first == last) try out.print(
            arena,
            "\nLine {d} reads:\n",
            .{first},
        ) else try out.print(arena, "\nLines {d}-{d} read:\n", .{ first, last });
        try out.appendSlice(arena, content[begin..end]);
        shown += 1;
        // The check above keeps `end - begin` within 2,048 bytes.
        shown_bytes += @intCast(end - begin);
        previous_end = @intCast(line_end);
    }
    assert(shown_bytes <= 2048);
    return out.items;
}

/// `glob_pattern.Pattern.matchesPath`: a pattern without `/` matches the basename, and one with
/// it matches segment by segment, with `**` for any number of segments.
pub fn matchesPath(pattern: []const u8, path: []const u8) bool {
    if (std.mem.indexOfScalar(u8, pattern, '/') == null) return matchSegment(
        pattern,
        basename(path),
    );
    var segments: [64][]const u8 = undefined;
    var count: u32 = 0;
    var it = std.mem.splitScalar(u8, pattern, '/');
    while (it.next()) |segment| {
        if (segment.len == 0) continue;
        if (count == segments.len) return false;
        segments[count] = segment;
        count += 1;
    }
    assert(count <= segments.len);
    var previous: [65]bool = @splat(false);
    var current: [65]bool = @splat(false);
    previous[0] = true;
    for (segments[0..count], 0..) |segment, i| previous[i + 1] = previous[i] and std.mem.eql(
        u8,
        segment,
        "**",
    );
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        @memset(current[0 .. count + 1], false);
        for (segments[0..count], 0..) |segment, i| current[i + 1] = if (std.mem.eql(
            u8,
            segment,
            "**",
        ))
            current[i] or previous[i + 1]
        else
            previous[i] and matchSegment(segment, part);
        @memcpy(previous[0 .. count + 1], current[0 .. count + 1]);
    }
    return previous[count];
}

/// `matchSegment`: `*` for any run of bytes and `?` for one byte.
fn matchSegment(pattern: []const u8, candidate: []const u8) bool {
    // A pattern is model input and a candidate a path, both far below 4 GiB: the engine's
    // `reply_bytes` is a u32, and wasm32 addresses are too.
    assert(pattern.len < std.math.maxInt(u32));
    assert(candidate.len < std.math.maxInt(u32));
    var p: u32 = 0;
    var c: u32 = 0;
    var star: ?u32 = null;
    var star_c: u32 = 0;
    while (c < candidate.len) {
        assert(p <= pattern.len);
        if (p < pattern.len) {
            if (pattern[p] == '*') {
                while (p < pattern.len and pattern[p] == '*') p += 1;
                if (p == pattern.len) return true;
                star = p;
                star_c = c;
                continue;
            }
            if (pattern[p] == '?' or pattern[p] == candidate[c]) {
                if (candidate[c] == '/') return false;
                p += 1;
                c += 1;
                continue;
            }
        }
        p = star orelse return false;
        star_c += 1;
        c = star_c;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// `pathContainsHiddenDirectoryComponent`: a folder name, before a `/`, that starts with a dot.
fn hiddenFolder(path: []const u8) bool {
    var rest = path;
    while (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        const component = rest[0..slash];
        if (component.len > 1 and component[0] == '.') return true;
        rest = rest[slash + 1 ..];
    }
    return false;
}

fn skipped(name: []const u8) bool {
    for (skipped_names) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

/// `isModelSafeText`: valid UTF-8 without a NUL byte.
fn modelSafe(text: []const u8) bool {
    return std.mem.indexOfScalar(u8, text, 0) == null and std.unicode.utf8ValidateSlice(text);
}

fn contains(line: []const u8, pattern: []const u8, insensitive: bool) bool {
    if (!insensitive) return std.mem.indexOf(u8, line, pattern) != null;
    if (pattern.len > line.len) return false;
    for (0..line.len - pattern.len + 1) |at| if (std.ascii.eqlIgnoreCase(
        line[at..][0..pattern.len],
        pattern,
    )) return true;
    return false;
}

fn digits(value: u64) u32 {
    var n = value;
    var count: u32 = 1;
    while (n >= 10) : (n /= 10) count += 1;
    // A u64 has at most 20 decimal digits.
    assert(count <= 20);
    return count;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const testing = std.testing;
const Memory = @import("memory_test.zig").Memory;

/// Runs `calls` in order on one workspace and checks each text against `expected`.
fn expectRun(memory: *Memory, calls: []const [2][]const u8, expected: []const []const u8) !void {
    for (calls, expected) |call, text| {
        const result = try run(testing.allocator, memory.files(), "/w", call[0], call[1]);
        defer testing.allocator.free(result.text);
        try testing.expectEqualStrings(text, result.text);
    }
}

test "the file tools return the texts fx returned in generic-tool-edges and generic-tools" {
    var memory: Memory = try .init(testing.allocator);
    defer memory.deinit();
    // `tests/oracle/fx/generic-tool-edges`, every call but `shell`, which the host runs.
    try expectRun(&memory, &.{
        .{
            "write_file",
            "{\"path\":\"sub/dir/a.txt\",\"content\":\"one\\ntwo\\nthree\\ntwo\\n\"}",
        },
        .{ "read_file", "{\"path\":\"sub/dir/a.txt\",\"start_line\":2,\"line_count\":2}" },
        .{ "read_file", "{\"path\":\"missing.txt\"}" },
        .{
            "edit_file",
            "{\"path\":\"sub/dir/a.txt\",\"old_string\":\"two\",\"new_string\":\"2\"}",
        },
        .{
            "edit_file",
            "{\"path\":\"sub/dir/a.txt\",\"old_string\":\"four\",\"new_string\":\"4\"}",
        },
        .{ "edit_file", "{\"path\":\"nofile.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}" },
        .{ "glob_files", "{\"pattern\":\"**/*.txt\"}" },
        .{ "glob_files", "{\"pattern\":\"*.md\"}" },
        .{ "glob_files", "{\"pattern\":\"**/*.txt\",\"mode\":\"count\"}" },
        .{
            "edit_file",
            "{\"path\":\"sub/dir/a.txt\",\"old_string\":\"three\",\"new_string\":\"3\"}",
        },
        .{ "read_file", "{\"path\":\"sub/dir/a.txt\"}" },
        .{ "grep_files", "{\"pattern\":\"TWO\",\"case_insensitive\":true}" },
        .{ "grep_files", "{\"pattern\":\"zzz\"}" },
        .{ "grep_files", "{\"pattern\":\"t\",\"mode\":\"files_with_matches\"}" },
        .{ "grep_files", "{\"pattern\":\"t\",\"mode\":\"count\"}" },
        .{ "grep_files", "{\"pattern\":\"three\",\"context_lines\":1}" },
        .{ "grep_files", "{\"pattern\":\"t\",\"head_limit\":1,\"offset\":1}" },
        .{ "Bash", "{\"command\":\"ls\"}" },
    }, &.{
        "wrote sub/dir/a.txt (18 bytes)",
        "<path>sub/dir/a.txt</path>\n<content>\n2\ttwo\n3\tthree\n... [showing 2 of 4 lines; " ++
            "use start_line/line_count to read more.]\n</content>",
        "Path not found: missing.txt",
        "edit_file failed: old_string is not unique (found 2 occurrences, on lines 2, 4), " ++
            "provide more context\nLines 1-2 read:\none\ntwo\nLines 3-4 read:\nthree\ntwo",
        not_found_message,
        "file mutation target resolution failed: file_not_found",
        "[glob] 1 matches for **/*.txt\n - sub/dir/a.txt\n",
        "[glob] no matches for *.md\n",
        "[glob] count 1 matches for **/*.txt\n",
        "edited sub/dir/a.txt (14 bytes)",
        "<path>sub/dir/a.txt</path>\n<content>\n1\tone\n2\ttwo\n3\t3\n4\ttwo\n</content>",
        "[grep] 2 matches for TWO\n - sub/dir/a.txt:2: two\n - sub/dir/a.txt:4: two\n",
        "[grep] no matches for zzz\n",
        "[grep] 1 files with matches for t\n - sub/dir/a.txt\n",
        "[grep] count 2 matching lines in 1 files for t\n",
        "[grep] no matches for three\n",
        "[grep] 1 matches for t (showing 2-2 of 2)\n - sub/dir/a.txt:4: two\n",
        "Unsupported tool: Bash",
    });
    // `tests/oracle/fx/generic-tools`.
    try expectRun(&memory, &.{
        .{ "write_file", "{\"path\":\"notes.txt\",\"content\":\"old line\\nsecond\\n\"}" },
        .{
            "edit_file",
            "{\"path\":\"notes.txt\",\"old_string\":\"old line\",\"new_string\":\"new line\"}",
        },
        .{ "glob_files", "{\"pattern\":\"*.txt\"}" },
        .{ "grep_files", "{\"pattern\":\"new\"}" },
    }, &.{
        "wrote notes.txt (16 bytes)",
        "edited notes.txt (16 bytes)",
        "[glob] 2 matches for *.txt\n - notes.txt\n - sub/dir/a.txt\n",
        "[grep] 1 matches for new\n - notes.txt:1: new line\n",
    });
    try testing.expectEqualStrings("new line\nsecond\n", memory.file("/w/notes.txt").?);
}

test "grep context lines, paging, and long lines follow fx's formats" {
    var memory: Memory = try .init(testing.allocator);
    defer memory.deinit();
    try memory.put("/w/a.txt", "l1\nl2 x\nl3\nl4\nl5 x\n");
    try expectRun(&memory, &.{
        .{ "write_file", "{\"path\":\".hidden/b.txt\",\"content\":\"x\\n\"}" },
        .{ "write_file", "{\"path\":\"node_modules/c.txt\",\"content\":\"x\\n\"}" },
        .{ "grep_files", "{\"pattern\":\"x\",\"context_lines\":1}" },
        .{ "grep_files", "{\"pattern\":\"x\",\"head_limit\":1}" },
        .{ "grep_files", "{\"pattern\":\"x\",\"offset\":5}" },
        .{ "glob_files", "{\"pattern\":\".hidden/*.txt\"}" },
        .{ "read_file", "{\"path\":\"a.txt\",\"start_line\":9}" },
    }, &.{
        "wrote .hidden/b.txt (2 bytes)",
        "wrote node_modules/c.txt (2 bytes)",
        // `grep_files.zig:357-374`: the hidden and the skipped folder are not searched, and
        // context lines come before and after each match.
        "[grep] 2 matches for x\n   a.txt:1- l1\n - a.txt:2: l2 x\n   a.txt:3- l3\n   a.txt:4- " ++
            "l4\n - a.txt:5: l5 x\n",
        "[grep] 1 matches for x (showing 1-1 of 2)\n - a.txt:2: l2 x\n... more matches " ++
            "available; use offset 1 to continue\n",
        "[grep] no matches for x at offset 5 (2 total matches)\n",
        // A pattern that names a hidden folder searches it.
        "[glob] 1 matches for .hidden/*.txt\n - .hidden/b.txt\n",
        "<path>a.txt</path>\n<content>\n... [start_line 9 is beyond end of file; total lines " ++
            "5]\n</content>",
    });
    var long: [max_line_bytes + 3]u8 = @splat('y');
    long[0] = 'x';
    try memory.put("/w/long.txt", &long);
    const read = try run(
        testing.allocator,
        memory.files(),
        "/w",
        "read_file",
        "{\"path\":\"long.txt\"}",
    );
    defer testing.allocator.free(read.text);
    try testing.expect(
        std.mem.endsWith(
            u8,
            read.text,
            "yy" ++ line_truncated_suffix ++ "\n... [showing 1 of 1 lines; use " ++
                "start_line/line_count to read more.]\n</content>",
        ),
    );
    try memory.put("/w/bin.dat", "a\x00b");
    try expectRun(
        &memory,
        &.{.{ "read_file", "{\"path\":\"bin.dat\"}" }},
        &.{"<path>bin.dat</path>\n<content>binary or non-utf8 file omitted (3 bytes)</content>"},
    );
}

test "glob segments: a slash-free pattern matches any basename, ** spans folders" {
    try testing.expect(matchesPath("*.zig", "src/a/b.zig"));
    try testing.expect(matchesPath("src/**/*.zig", "src/b.zig"));
    try testing.expect(matchesPath("src/**/*.zig", "src/a/b/c.zig"));
    try testing.expect(!matchesPath("src/*.zig", "src/a/b.zig"));
    try testing.expect(matchesPath("a?c", "abc"));
    try testing.expect(!matchesPath("a?c", "ac"));
}
