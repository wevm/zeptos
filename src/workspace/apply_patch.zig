//! `apply_patch` for the codex harness: the patch grammar, its parser, the hunk planner, and the
//! heredoc form a model writes inside `exec_command`. Files are reached only through `Fs`, so the
//! native host and a JavaScript host share it. Every function allocates in the caller's arena.
//!
//! What it holds:
//! - The markers and the parser in its lenient boundary mode, which also takes a patch wrapped in
//!   `<<'EOF'` lines, and the error texts.
//! - The line grammar, fed the whole patch at once, and every hunk error text with its line
//!   number.
//! - The line search: exact lines, then without trailing whitespace, then trimmed, then with
//!   Unicode dashes, quotes, and spaces read as ASCII.
//! - The heredoc and `cd` prefix forms, path normalization, unique targets, the hunk plan, and
//!   the summary.
//!
//! Design choices:
//! - Lenient matching is not served, and neither is the `*** Environment ID:` line, which names
//!   a remote environment zeptos does not have.
//! - A file is written with `Fs.writeAtomic`, which keeps the existing file's permissions. A
//!   failure's text carries the host's failure text.
//! - A file is read as bytes, so a file that is not UTF-8 is patched as it is.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const fs = @import("fs.zig");

const begin_marker = "*** Begin Patch";
const end_marker = "*** End Patch";
const add_marker = "*** Add File: ";
const delete_marker = "*** Delete File: ";
const update_marker = "*** Update File: ";
const move_marker = "*** Move to: ";
const eof_marker = "*** End of File";
const context_marker = "@@ ";
const empty_context_marker = "@@";

const Chunk = struct {
    context: ?[]const u8 = null,
    old: std.ArrayList([]const u8) = .empty,
    new: std.ArrayList([]const u8) = .empty,
    /// Where each line parsed as context sits in `old` and in `new`, so it stays in the file
    /// with its own line ending rather than being replaced by an equal line.
    kept: std.ArrayList(Kept) = .empty,
    eof: bool = false,
};

const Kept = struct { old: u32, new: u32 };

const Hunk = union(enum) {
    add: struct { path: []const u8, contents: std.ArrayList(u8) = .empty },
    delete: struct { path: []const u8 },
    update: struct { path: []const u8, move_path: ?[]const u8 = null, chunks: std.ArrayList(
        Chunk,
    ) = .empty },

    fn source(hunk: Hunk) []const u8 {
        return switch (hunk) {
            inline else => |h| h.path,
        };
    }
};

/// An outcome with the failure's text.
pub const Result = union(enum) { ok: []const u8, failed: []const u8 };

/// A patch a model wrote as `apply_patch <<'EOF'` inside a shell command: the patch, the
/// directory of a leading `cd DIR &&`, and the command after the heredoc, trimmed.
pub const Heredoc = struct { patch: []const u8, cd: ?[]const u8, rest: []const u8 };

/// A heredoc's patch to apply, or the refusal of an unquoted body that Bash would expand.
pub const Parsed = union(enum) { patch: Heredoc, refused: []const u8 };

/// The heredoc form: null unless `script` is an `apply_patch` or `applypatch` heredoc. An
/// unquoted delimiter whose body holds `$`, a backtick, or a backslash is refused before anything
/// runs, since Bash would expand the body and the raw bytes could differ from it.
pub fn heredoc(arena: Allocator, script: []const u8) Allocator.Error!?Parsed {
    const trimmed = std.mem.trimStart(u8, script, &std.ascii.whitespace);
    var directory: ?[]const u8 = null;
    var invocation = trimmed;
    if (cdPrefix(trimmed)) |cd| {
        directory = cd.directory;
        invocation = cd.rest;
    }
    const after_name = for ([_][]const u8{ "apply_patch", "applypatch" }) |name| {
        if (std.mem.startsWith(u8, invocation, name)) break invocation[name.len..];
    } else return null;
    const spaced = std.mem.trimStart(u8, after_name, " \t");
    if (!std.mem.startsWith(u8, spaced, "<<")) return null;
    const redirect = std.mem.trimStart(u8, spaced[2..], " \t");
    const newline = std.mem.indexOfScalar(u8, redirect, '\n') orelse return null;
    const header = std.mem.trimEnd(u8, redirect[0..newline], " \t");
    const delimiter = heredocDelimiter(header) orelse return null;
    var lines = std.mem.splitScalar(u8, redirect[newline + 1 ..], '\n');
    var patch: std.ArrayList(u8) = .empty;
    var first = true;
    while (true) {
        const line = lines.next() orelse return null;
        if (std.mem.eql(u8, line, delimiter)) break;
        if (!first) try patch.append(arena, '\n');
        first = false;
        try patch.appendSlice(arena, line);
    }
    const quoted = header[0] == '\'' or header[0] == '"';
    if (!quoted and std.mem.indexOfAny(u8, patch.items, "$`\\") != null)
        return .{
            .refused = "apply_patch heredoc may require shell expansion; quote the delimiter or " ++
                "use the apply_patch tool with the intended literal patch",
        };
    return .{ .patch = .{
        .patch = std.mem.trimEnd(u8, patch.items, "\n"),
        .cd = directory,
        .rest = std.mem.trim(u8, lines.rest(), &std.ascii.whitespace),
    } };
}

/// The `cd` prefix: `cd DIR &&`, with DIR bare, single quoted, or double quoted without
/// expansions.
fn cdPrefix(script: []const u8) ?struct { directory: []const u8, rest: []const u8 } {
    if (!std.mem.startsWith(u8, script, "cd")) return null;
    const after = script[2..];
    if (after.len == 0 or (after[0] != ' ' and after[0] != '\t')) return null;
    const argument = std.mem.trimStart(u8, after[1..], " \t");
    if (argument.len == 0) return null;
    var directory: []const u8 = undefined;
    var rest: []const u8 = undefined;
    switch (argument[0]) {
        '\'' => {
            const close = std.mem.indexOfScalarPos(u8, argument, 1, '\'') orelse return null;
            directory = argument[1..close];
            rest = argument[close + 1 ..];
        },
        '"' => {
            const close = std.mem.indexOfScalarPos(u8, argument, 1, '"') orelse return null;
            directory = argument[1..close];
            if (std.mem.indexOfAny(u8, directory, "$`\\") != null) return null;
            rest = argument[close + 1 ..];
        },
        else => {
            const end = for (argument, 0..) |byte, i| {
                if (std.ascii.isWhitespace(byte)) break i;
                if (std.mem.indexOfScalar(u8, "'\"&|;<>()$`\\", byte) != null) break i;
            } else argument.len;
            directory = argument[0..end];
            rest = argument[end..];
        },
    }
    const spaced = std.mem.trimStart(u8, rest, " \t");
    if (!std.mem.startsWith(u8, spaced, "&&")) return null;
    if (directory.len == 0) return null;
    return .{ .directory = directory, .rest = std.mem.trimStart(u8, spaced[2..], " \t") };
}

/// The heredoc's delimiter from its header line.
fn heredocDelimiter(header: []const u8) ?[]const u8 {
    if (header.len == 0) return null;
    var delimiter = header;
    if (header[0] == '\'' or header[0] == '"') {
        if (header.len < 2 or header[header.len - 1] != header[0]) return null;
        delimiter = header[1 .. header.len - 1];
    }
    if (delimiter.len == 0) return null;
    for (delimiter) |c| if (std.ascii.isWhitespace(
        c,
    ) or std.mem.indexOfScalar(u8, "'\"&|;<>()", c) != null) return null;
    return delimiter;
}

/// Applies `patch` with relative paths resolved against `directory`, and returns the summary or
/// the error text, without the `apply_patch verification failed: `
/// prefix its caller adds.
pub fn apply(
    arena: Allocator,
    files: fs.Fs,
    patch: []const u8,
    directory: []const u8,
) Allocator.Error!Result {
    const hunks = switch (try parse(arena, patch)) {
        .ok => |h| h,
        .failed => |text| return .{ .failed = text },
    };
    // `validate_unique_targets`: a Delete File then an Add File of the same target is one
    // replacement, and any other repeated target is refused.
    var targets: std.ArrayList([]const u8) = .empty;
    var deleted_targets: std.ArrayList([]const u8) = .empty;
    for (hunks) |hunk| {
        if (hunk == .add) {
            const target = try normalizePath(arena, try resolve(arena, directory, hunk.source()));
            if (indexOf(deleted_targets.items, target)) |i| {
                _ = deleted_targets.swapRemove(i);
                continue;
            }
        }
        const move: ?[]const u8 = if (hunk == .update) hunk.update.move_path else null;
        for ([_]?[]const u8{ hunk.source(), move }) |maybe| {
            const path = maybe orelse continue;
            const target = try normalizePath(arena, try resolve(arena, directory, path));
            if (hunk == .delete) try deleted_targets.append(arena, target);
            if (indexOf(targets.items, target) != null) return .{
                .failed = try arena.print("multiple operations target {s}", .{target}),
            };
            try targets.append(arena, target);
        }
    }
    // `required_files_from_hunks`, read in order.
    var contents: Table = .{};
    {
        var produced: Table = .{};
        for (hunks) |hunk| switch (hunk) {
            .add => |h| try produced.put(arena, h.path, ""),
            .delete => |h| produced.remove(h.path),
            .update => |h| {
                if (produced.get(h.path) == null and contents.get(h.path) == null) {
                    const source = try resolve(arena, directory, h.path);
                    const text = switch (try readAll(arena, files, source)) {
                        .ok => |t| t,
                        .failed => |why| return .{
                            .failed = try arena.print(
                                "Failed to read file to update {s}: {s}",
                                .{ source, why },
                            ),
                        },
                    };
                    try contents.put(arena, h.path, text);
                }
                produced.remove(h.path);
                try produced.put(arena, h.move_path orelse h.path, "");
            },
        };
    }
    // `plan_hunks`.
    const Operation = union(enum) {
        write: struct { path: []const u8, bytes: []const u8 },
        delete: []const u8,
        /// A file that a later write replaces, so the patch fails here when none is there.
        replaced: []const u8,
    };
    var operations: std.ArrayList(Operation) = .empty;
    var added: std.ArrayList([]const u8) = .empty;
    var modified: std.ArrayList([]const u8) = .empty;
    var deleted: std.ArrayList([]const u8) = .empty;
    for (hunks) |hunk| switch (hunk) {
        .add => |h| {
            try contents.put(arena, h.path, h.contents.items);
            // An Add File after a Delete File of the same target replaces it: one write, reported
            // as modified.
            const target = try normalizePath(arena, try resolve(arena, directory, h.path));
            const replaced = for (deleted.items, 0..) |path, i| {
                if (std.mem.eql(
                    u8,
                    try normalizePath(arena, try resolve(arena, directory, path)),
                    target,
                )) break i;
            } else null;
            if (replaced) |i| {
                _ = deleted.orderedRemove(i);
                for (operations.items) |*op| if (op.* == .delete and std.mem.eql(
                    u8,
                    try normalizePath(arena, try resolve(arena, directory, op.delete)),
                    target,
                )) {
                    const deletes = op.delete;
                    op.* = .{ .replaced = deletes };
                };
                try modified.append(arena, h.path);
            } else try added.append(arena, h.path);
            try operations.append(
                arena,
                .{ .write = .{ .path = h.path, .bytes = h.contents.items } },
            );
        },
        .delete => |h| {
            contents.remove(h.path);
            try operations.append(arena, .{ .delete = h.path });
            try deleted.append(arena, h.path);
        },
        .update => |h| {
            const original = contents.get(
                h.path,
            ) orelse return .{
                .failed = try arena.print("Failed to read file to update {s}", .{h.path}),
            };
            const updated = switch (try applyChunks(arena, original, h.chunks.items, h.path)) {
                .ok => |u| u,
                .failed => |text| return .{ .failed = text },
            };
            if (h.move_path) |destination| {
                contents.remove(h.path);
                try contents.put(arena, destination, updated);
                try operations.append(
                    arena,
                    .{ .write = .{ .path = destination, .bytes = updated } },
                );
                try operations.append(arena, .{ .delete = h.path });
                try modified.append(arena, destination);
            } else {
                try contents.put(arena, h.path, updated);
                try operations.append(arena, .{ .write = .{ .path = h.path, .bytes = updated } });
                try modified.append(arena, h.path);
            }
        },
    };
    for (operations.items) |operation| switch (operation) {
        .write => |w| {
            const target = try resolve(arena, directory, w.path);
            if (parentOf(target)) |parent| switch (try files.makePath(arena, parent)) {
                .ok => {},
                else => |o| return .{
                    .failed = try arena.print(
                        "Failed to create parent directories for {s}: {s}",
                        .{ target, fs.problem(o) },
                    ),
                },
            };
            switch (try files.writeAtomic(arena, target, w.bytes)) {
                .ok => {},
                else => |o| return .{
                    .failed = try arena.print(
                        "Failed to write file {s}: {s}",
                        .{ target, fs.problem(o) },
                    ),
                },
            }
        },
        .delete, .replaced => |path| {
            const target = try resolve(arena, directory, path);
            if (operation == .replaced) {
                const found = try files.stat(arena, target, false);
                if (found == .ok and found.ok.kind != .directory) continue;
            }
            switch (try files.remove(arena, target)) {
                .ok => {},
                else => |o| return .{
                    .failed = try arena.print(
                        "Failed to delete file {s}: {s}",
                        .{ target, fs.problem(o) },
                    ),
                },
            }
        },
    };
    var summary: std.ArrayList(u8) = .empty;
    try summary.appendSlice(arena, "Success. Updated the following files:\n");
    for ([_]struct { u8, []const []const u8 }{ .{
        'A',
        added.items,
    }, .{ 'M', modified.items }, .{ 'D', deleted.items } }) |group| {
        for (group[1]) |path| try summary.print(arena, "{c} {s}\n", .{ group[0], path });
    }
    return .{ .ok = summary.items };
}

/// Paths and their bytes, searched in order. A patch names few files, and two string hash maps
/// cost zeptos 16 KB.
const Table = struct {
    entries: std.ArrayList(struct { path: []const u8, bytes: []const u8 }) = .empty,

    fn get(t: *const Table, path: []const u8) ?[]const u8 {
        for (t.entries.items) |e| if (std.mem.eql(u8, e.path, path)) return e.bytes;
        return null;
    }

    fn put(t: *Table, arena: Allocator, path: []const u8, bytes: []const u8) Allocator.Error!void {
        for (t.entries.items) |*e| if (std.mem.eql(u8, e.path, path)) {
            e.bytes = bytes;
            return;
        };
        try t.entries.append(arena, .{ .path = path, .bytes = bytes });
    }

    fn remove(t: *Table, path: []const u8) void {
        for (t.entries.items, 0..) |e, i| if (std.mem.eql(u8, e.path, path)) {
            _ = t.entries.swapRemove(i);
            return;
        };
    }
};

fn indexOf(paths: []const []const u8, path: []const u8) ?u32 {
    // Targets come two per hunk of a patch under 4 GiB.
    assert(paths.len <= std.math.maxInt(u32));
    for (paths, 0..) |p, i| if (std.mem.eql(u8, p, path)) return @intCast(i);
    return null;
}

fn readAll(arena: Allocator, files: fs.Fs, path: []const u8) Allocator.Error!Result {
    var bytes: std.ArrayList(u8) = .empty;
    var chunk: [64 << 10]u8 = undefined;
    while (true) switch (try files.read(arena, path, bytes.items.len, &chunk)) {
        .ok => |n| {
            if (n == 0) return .{ .ok = bytes.items };
            try bytes.appendSlice(arena, chunk[0..n]);
        },
        else => |o| return .{ .failed = fs.problem(o) },
    };
}

/// An absolute path as it is, a relative one joined to `directory`, as
/// Rust's `Path::join` joins POSIX paths.
fn resolve(arena: Allocator, directory: []const u8, path: []const u8) Allocator.Error![]const u8 {
    if (std.mem.startsWith(u8, path, "/")) return path;
    if (directory.len == 0 or std.mem.endsWith(u8, directory, "/")) return std.mem.concat(
        arena,
        u8,
        &.{ directory, path },
    );
    return std.mem.concat(arena, u8, &.{ directory, "/", path });
}

/// Rust `Path::parent` of an absolute path with no trailing slash.
fn parentOf(path: []const u8) ?[]const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return null;
    return if (slash == 0) "/" else path[0..slash];
}

/// A normalized path: `.` dropped, `..` pops a normal component, stays at the root,
/// and is kept at the start of a relative path.
fn normalizePath(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    const rooted = std.mem.startsWith(u8, path, "/");
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                _ = parts.pop();
                continue;
            }
            if (rooted) continue;
        }
        try parts.append(arena, part);
    }
    const joined = try std.mem.join(arena, "/", parts.items);
    return if (rooted) std.mem.concat(arena, u8, &.{ "/", joined }) else joined;
}

/// The parsed patch: the hunks with normalized paths, or the
/// parse error's text.
fn parse(
    arena: Allocator,
    patch: []const u8,
) Allocator.Error!union(enum) { ok: []Hunk, failed: []const u8 } {
    // `patch.trim().lines()`: split at `\n`, each line without a trailing `\r`, no last empty line.
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, patch, &std.ascii.whitespace), '\n');
    while (it.next()) |line| try lines.append(arena, std.mem.trimEnd(u8, line, "\r"));
    if (lines.items.len == 1 and lines.items[0].len == 0) lines.items.len = 0;
    // A patch is model output, which the engine's `reply_bytes` (a u32) or a wasm32 address
    // space bounds, so its line numbers fit a u32.
    assert(lines.items.len < std.math.maxInt(u32));
    const body = boundaries(lines.items) orelse {
        const first_ok = lines.items.len > 0 and std.mem.eql(
            u8,
            std.mem.trim(u8, lines.items[0], &std.ascii.whitespace),
            begin_marker,
        );
        return .{
            .failed = if (first_ok) "invalid patch: The last line of the patch must be '*** End " ++
                "Patch'" else "invalid patch: The first line of the patch must be '*** Begin " ++
                "Patch'",
        };
    };
    var parser: Parser = .{ .arena = arena };
    for (body, 0..) |line, i| {
        parser.line_number += 1;
        // The joined patch ends without a newline, so its last line goes through `finish`.
        const failure = if (i + 1 < body.len) try parser.processLine(
            line,
        ) else try parser.finish(line);
        if (failure) |text| return .{ .failed = text };
    }
    if (parser.hunks.items.len == 0) return .{ .failed = "No files were modified." };
    for (parser.hunks.items) |*hunk| switch (hunk.*) {
        inline else => |*h| {
            h.path = try normalizePath(arena, h.path);
            if (@hasField(@TypeOf(h.*), "move_path")) if (h.move_path) |m| {
                h.move_path = try normalizePath(arena, m);
            };
        },
    };
    return .{ .ok = parser.hunks.items };
}

/// `check_patch_boundaries_lenient`: the lines when they start and end with the markers, the
/// lines inside a `<<EOF` wrapper when those do, or null.
fn boundaries(lines: []const []const u8) ?[]const []const u8 {
    if (strictBoundaries(lines)) return lines;
    if (lines.len < 4) return null;
    const first = lines[0];
    const wrapped = std.mem.eql(
        u8,
        first,
        "<<EOF",
    ) or std.mem.eql(u8, first, "<<'EOF'") or std.mem.eql(u8, first, "<<\"EOF\"");
    if (!wrapped or !std.mem.endsWith(u8, lines[lines.len - 1], "EOF")) return null;
    const inner = lines[1 .. lines.len - 1];
    return if (strictBoundaries(inner)) inner else null;
}

fn strictBoundaries(lines: []const []const u8) bool {
    if (lines.len == 0) return false;
    const ws = &std.ascii.whitespace;
    return std.mem.eql(
        u8,
        std.mem.trim(u8, lines[0], ws),
        begin_marker,
    ) and std.mem.eql(u8, std.mem.trim(u8, lines[lines.len - 1], ws), end_marker);
}

/// `StreamingPatchParser`, fed one line at a time. Each step returns null or the error's text.
const Parser = struct {
    arena: Allocator,
    mode: enum { not_started, started, add, delete, update, ended } = .not_started,
    hunks: std.ArrayList(Hunk) = .empty,
    line_number: u32 = 0,
    hunk_line_number: u32 = 0,

    const unexpected_header = "is not a valid hunk header. Valid hunk headers: '*** Add File: " ++
        "{{path}}', '*** Delete File: {{path}}', '*** Update File: {{path}}'";
    const unexpected_line = "Every line should start with ' ' (context line), '+' (added line), " ++
        "or '-' (removed line)";

    fn hunkError(
        p: *Parser,
        comptime format: []const u8,
        args: anytype,
    ) Allocator.Error!?[]const u8 {
        return try p.arena.print("invalid hunk at line {d}, " ++ format, .{p.line_number} ++ args);
    }

    fn finish(p: *Parser, line: []const u8) Allocator.Error!?[]const u8 {
        if (line.len > 0) {
            const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
            if (std.mem.eql(u8, trimmed, end_marker)) {
                if (try p.ensureUpdateNotEmpty(trimmed)) |e| return e;
                p.mode = .ended;
            } else if (try p.processLine(line)) |e| return e;
        }
        if (p.mode != .ended) return "invalid patch: The last line of the patch must be '*** " ++
            "End Patch'";
        return null;
    }

    fn lastChunk(p: *Parser) ?*Chunk {
        if (p.hunks.items.len == 0) return null;
        const hunk = &p.hunks.items[p.hunks.items.len - 1];
        if (hunk.* != .update or hunk.update.chunks.items.len == 0) return null;
        return &hunk.update.chunks.items[hunk.update.chunks.items.len - 1];
    }

    fn ensureUpdateNotEmpty(p: *Parser, line: []const u8) Allocator.Error!?[]const u8 {
        if (p.hunks.items.len == 0) return null;
        const hunk = p.hunks.items[p.hunks.items.len - 1];
        if (hunk != .update) return null;
        if (hunk.update.chunks.items.len == 0 and p.mode == .update) {
            return try p.arena.print(
                "invalid hunk at line {d}, Update file hunk for path '{s}' is empty",
                .{ p.hunk_line_number, hunk.update.path },
            );
        }
        if (p.lastChunk()) |chunk| if (chunk.old.items.len == 0 and chunk.new.items.len == 0) {
            if (std.mem.eql(u8, line, end_marker)) return p.hunkError(
                "Update hunk does not contain any lines",
                .{},
            );
            return p.hunkError(
                "Unexpected line found in update hunk: '{s}'. " ++ unexpected_line,
                .{line},
            );
        };
        return null;
    }

    /// `handle_hunk_headers_and_end_patch`: true when the line was a header or the end.
    fn header(p: *Parser, trimmed: []const u8, failure: *?[]const u8) Allocator.Error!bool {
        const kinds = [_][]const u8{ end_marker, add_marker, delete_marker, update_marker };
        const kind = for (kinds, 0..) |marker, k| {
            if (k == 0 and std.mem.eql(u8, trimmed, marker)) break k;
            if (k > 0 and std.mem.startsWith(u8, trimmed, marker)) break k;
        } else return false;
        failure.* = try p.ensureUpdateNotEmpty(trimmed);
        if (failure.* != null) return true;
        const path = trimmed[kinds[kind].len..];
        switch (kind) {
            0 => p.mode = .ended,
            1 => {
                try p.hunks.append(p.arena, .{ .add = .{ .path = path } });
                p.mode = .add;
            },
            2 => {
                try p.hunks.append(p.arena, .{ .delete = .{ .path = path } });
                p.mode = .delete;
            },
            else => {
                try p.hunks.append(p.arena, .{ .update = .{ .path = path } });
                p.mode = .update;
                p.hunk_line_number = p.line_number;
            },
        }
        return true;
    }

    fn processLine(p: *Parser, line: []const u8) Allocator.Error!?[]const u8 {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
        var failure: ?[]const u8 = null;
        switch (p.mode) {
            .not_started => {
                if (std.mem.eql(u8, trimmed, begin_marker)) {
                    p.mode = .started;
                    return null;
                }
                return "invalid patch: The first line of the patch must be '*** Begin Patch'";
            },
            .started, .delete => {
                if (try p.header(trimmed, &failure)) return failure;
                return p.hunkError("'{s}' " ++ unexpected_header, .{trimmed});
            },
            .add => {
                if (try p.header(trimmed, &failure)) return failure;
                if (std.mem.startsWith(u8, line, "+")) {
                    const contents = &p.hunks.items[p.hunks.items.len - 1].add.contents;
                    try contents.appendSlice(p.arena, line[1..]);
                    try contents.append(p.arena, '\n');
                    return null;
                }
                return p.hunkError("'{s}' " ++ unexpected_header, .{trimmed});
            },
            .update => return p.updateLine(line),
            .ended => {
                if (trimmed.len == 0) return null;
                return "invalid patch: The last line of the patch must be '*** End Patch'";
            },
        }
    }

    fn updateLine(p: *Parser, line: []const u8) Allocator.Error!?[]const u8 {
        const update_line = std.mem.trimEnd(u8, line, &std.ascii.whitespace);
        var failure: ?[]const u8 = null;
        if (try p.header(update_line, &failure)) return failure;
        const hunk = &p.hunks.items[p.hunks.items.len - 1].update;
        const chunks = &hunk.chunks;
        const is_context = std.mem.eql(
            u8,
            update_line,
            empty_context_marker,
        ) or std.mem.startsWith(u8, update_line, context_marker);
        if (p.lastChunk()) |chunk| if (chunk.eof) {
            if (update_line.len == 0) return null;
            if (!is_context) return p.hunkError(
                "Expected update hunk to start with a @@ context marker, got: '{s}'",
                .{line},
            );
        };
        if (chunks.items.len == 0 and hunk.move_path == null and std.mem.startsWith(
            u8,
            update_line,
            move_marker,
        )) {
            hunk.move_path = update_line[move_marker.len..];
            return null;
        }
        const last_empty = if (p.lastChunk()) |chunk| chunk.old.items.len == 0 and
            chunk.new.items.len == 0 else false;
        if (is_context and last_empty) return p.hunkError(
            "Unexpected line found in update hunk: '{s}'. " ++ unexpected_line,
            .{line},
        );
        if (std.mem.eql(u8, update_line, empty_context_marker)) {
            try chunks.append(p.arena, .{});
            return null;
        }
        if (std.mem.startsWith(u8, update_line, context_marker)) {
            try chunks.append(p.arena, .{ .context = update_line[context_marker.len..] });
            return null;
        }
        if (std.mem.eql(u8, update_line, eof_marker)) {
            if (last_empty) return p.hunkError("Update hunk does not contain any lines", .{});
            if (p.lastChunk()) |chunk| chunk.eof = true;
            return null;
        }
        const kind: ?enum { both, add, remove } = if (line.len == 0) .both else switch (line[0]) {
            ' ' => .both,
            '+' => .add,
            '-' => .remove,
            else => null,
        };
        if (kind) |k| {
            if (chunks.items.len == 0) try chunks.append(p.arena, .{});
            const chunk = &chunks.items[chunks.items.len - 1];
            const text = if (line.len == 0) "" else line[1..];
            // A chunk's lines are lines of the patch, which number fewer than 2^32 (`parse`).
            if (k == .both) try chunk.kept.append(
                p.arena,
                .{ .old = @intCast(chunk.old.items.len), .new = @intCast(chunk.new.items.len) },
            );
            if (k != .add) try chunk.old.append(p.arena, text);
            if (k != .remove) try chunk.new.append(p.arena, text);
            return null;
        }
        if (p.lastChunk()) |chunk| if (chunk.old.items.len != 0 or chunk.new.items.len != 0)
            return p.hunkError(
                "Expected update hunk to start with a @@ context marker, got: '{s}'",
                .{line},
            );
        return p.hunkError(
            "Unexpected line found in update hunk: '{s}'. " ++ unexpected_line,
            .{line},
        );
    }
};

/// One replacement of a hunk plan: `old_len` lines from `start` give way to `new`.
const Replacement = struct { start: u32, old_len: u32, new: []const []const u8 };

/// The lines of a file being patched, each without its line ending, and the ending it had.
const Source = struct {
    texts: []const []const u8,
    /// Each line's `\n`, `\r\n`, or `\r`, or "" for a last line with none.
    endings: []const []const u8,
    /// The first ending in the file, or `\n` when it has none, for every line a hunk adds.
    preferred: []const u8,

    fn parse(arena: Allocator, original: []const u8) Allocator.Error!Source {
        var texts: std.ArrayList([]const u8) = .empty;
        var endings: std.ArrayList([]const u8) = .empty;
        var preferred: ?[]const u8 = null;
        var rest = original;
        while (std.mem.indexOfAny(u8, rest, "\r\n")) |at| {
            const crlf = rest[at] == '\r' and at + 1 < rest.len and rest[at + 1] == '\n';
            const ending = rest[at..][0 .. @as(u8, 1) + @intFromBool(crlf)];
            if (preferred == null) preferred = ending;
            try texts.append(arena, rest[0..at]);
            try endings.append(arena, ending);
            rest = rest[at + ending.len ..];
        }
        if (rest.len != 0) {
            try texts.append(arena, rest);
            try endings.append(arena, "");
        }
        std.debug.assert(texts.items.len == endings.items.len);
        if (original.len != 0) std.debug.assert(texts.items.len != 0);
        return .{
            .texts = texts.items,
            .endings = endings.items,
            .preferred = preferred orelse "\n",
        };
    }
};

/// `apply_chunks` without lenient matching, as Codex CLI 0.174.0 applies a hunk
/// (`codex-rs/apply-patch/src/file_update.rs` and `text_file.rs` at rust-v0.174.0). A line the
/// patch leaves alone, a context line included, keeps its own line ending. A line it adds takes
/// the file's first ending, `\n` when it has none, and every line of the result ends with one.
/// An addition without old lines goes after every line, trailing blank lines included.
fn applyChunks(
    arena: Allocator,
    original: []const u8,
    chunks: []const Chunk,
    path: []const u8,
) Allocator.Error!Result {
    const source = try Source.parse(arena, original);
    // zeptos bound: line indices are u32, so a file of 2^32 lines or more is refused.
    if (source.texts.len >= std.math.maxInt(u32)) return .{
        .failed = try arena.print("{s} has more lines than apply_patch indexes", .{path}),
    };
    var replacements: std.ArrayList(Replacement) = .empty;
    var line_index: u32 = 0;
    for (chunks) |chunk| {
        if (chunk.context) |context| {
            const found = seekSequence(source.texts, &.{context}, line_index, false) orelse
                return .{
                    .failed = try arena.print(
                        "Failed to find context '{s}' in {s}",
                        .{ context, path },
                    ),
                };
            line_index = found + 1;
        }
        if (chunk.old.items.len == 0) {
            try replacements.append(
                arena,
                .{ .start = @intCast(source.texts.len), .old_len = 0, .new = chunk.new.items },
            );
            continue;
        }
        // `locate`: the old lines, then without a trailing empty line, which a patch's last
        // blank line adds.
        var old = chunk.old.items;
        var new = chunk.new.items;
        const found = seekSequence(source.texts, old, line_index, chunk.eof) orelse retry: {
            if (old[old.len - 1].len != 0) break :retry null;
            old = old[0 .. old.len - 1];
            if (new.len > 0 and new[new.len - 1].len == 0) new = new[0 .. new.len - 1];
            break :retry seekSequence(source.texts, old, line_index, chunk.eof);
        } orelse return .{
            .failed = try arena.print(
                "Failed to find expected lines in {s}:\n{s}",
                .{ path, try std.mem.join(arena, "\n", chunk.old.items) },
            ),
        };
        // The old lines matched lines of the file, so they number fewer than 2^32.
        const old_len: u32 = @intCast(old.len);
        try planAround(arena, &replacements, chunk.kept.items, found, old_len, new);
        line_index = found + old_len;
        assert(line_index <= source.texts.len);
    }
    // A stable insertion sort by start, as `sort_by_key` is stable. Patches hold few chunks, and
    // `std.mem.sort` costs zeptos 17 KB.
    for (0..replacements.items.len) |n| {
        var k = n;
        while (k > 0 and replacements.items[k - 1].start > replacements.items[k].start) : (k -= 1) {
            std.mem.swap(Replacement, &replacements.items[k - 1], &replacements.items[k]);
        }
    }
    return .{ .ok = try rebuild(arena, source, replacements.items) };
}

/// Appends the replacements of one hunk found at `start`, split around its context lines so
/// each stays in the file. A trailing context line the search dropped ends the split.
fn planAround(
    arena: Allocator,
    out: *std.ArrayList(Replacement),
    kept: []const Kept,
    start: u32,
    old_len: u32,
    new: []const []const u8,
) Allocator.Error!void {
    var old_at: u32 = 0;
    var new_at: u32 = 0;
    for (kept) |k| {
        if (k.old >= old_len or k.new >= new.len) break;
        std.debug.assert(k.old >= old_at);
        std.debug.assert(k.new >= new_at);
        if (old_at != k.old or new_at != k.new) try out.append(
            arena,
            .{ .start = start + old_at, .old_len = k.old - old_at, .new = new[new_at..k.new] },
        );
        old_at = k.old + 1;
        new_at = k.new + 1;
    }
    assert(old_at <= old_len);
    assert(new_at <= new.len);
    if (old_at != old_len or new_at != new.len) try out.append(
        arena,
        .{ .start = start + old_at, .old_len = old_len - old_at, .new = new[new_at..] },
    );
}

/// The file after `replacements`, ordered by start and not overlapping, with each line's ending.
fn rebuild(
    arena: Allocator,
    source: Source,
    replacements: []const Replacement,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: u32 = 0;
    for (replacements) |r| {
        std.debug.assert(r.start >= at);
        std.debug.assert(r.start + r.old_len <= source.texts.len);
        for (at..r.start) |i| try appendLine(
            arena,
            &out,
            source.texts[i],
            source.endings[i],
            source.preferred,
        );
        for (r.new) |text| try appendLine(arena, &out, text, source.preferred, source.preferred);
        at = r.start + r.old_len;
    }
    for (at..source.texts.len) |i| try appendLine(
        arena,
        &out,
        source.texts[i],
        source.endings[i],
        source.preferred,
    );
    return out.items;
}

fn appendLine(
    arena: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    ending: []const u8,
    preferred: []const u8,
) Allocator.Error!void {
    try out.appendSlice(arena, text);
    try out.appendSlice(arena, if (ending.len == 0) preferred else ending);
}

/// The line search: where `pattern` matches in `lines` from `start`, under the rules above.
fn seekSequence(
    lines: []const []const u8,
    pattern: []const []const u8,
    start: u32,
    eof: bool,
) ?u32 {
    // `applyChunks` refuses a file of 2^32 lines or more.
    assert(lines.len < std.math.maxInt(u32));
    assert(start <= lines.len);
    if (pattern.len == 0) return start;
    if (pattern.len > lines.len) return null;
    const last: u32 = @intCast(lines.len - pattern.len);
    const search_start = if (eof) @max(last, start) else start;
    if (search_start > last) return null;
    const passes = [_]*const fn ([]const u8, []const u8) bool{
        exact,
        trailing,
        trimmedSame,
        normalised,
    };
    for (passes) |same| {
        var at = search_start;
        while (at <= last) : (at += 1) {
            for (pattern, 0..) |want, k| {
                if (!same(lines[at + k], want)) break;
            } else return at;
        }
    }
    return null;
}

fn exact(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn trailing(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, trimEndUnicode(a), trimEndUnicode(b));
}

fn trimmedSame(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, trimUnicode(a), trimUnicode(b));
}

/// The fourth pass: trimmed, with the dashes, quotes, and spaces `normalise` maps read as ASCII.
fn normalised(a: []const u8, b: []const u8) bool {
    var x = std.unicode.Utf8View.initUnchecked(trimUnicode(a)).iterator();
    var y = std.unicode.Utf8View.initUnchecked(trimUnicode(b)).iterator();
    if (!std.unicode.utf8ValidateSlice(a) or !std.unicode.utf8ValidateSlice(b)) return false;
    while (true) {
        const p = x.nextCodepoint();
        const q = y.nextCodepoint();
        if (p == null or q == null) return p == null and q == null;
        if (normalise(p.?) != normalise(q.?)) return false;
    }
}

fn normalise(c: u21) u21 {
    return switch (c) {
        0x2010...0x2015, 0x2212 => '-',
        0x2018...0x201B => '\'',
        0x201C...0x201F => '"',
        0x00A0, 0x2002...0x200A, 0x202F, 0x205F, 0x3000 => ' ',
        else => c,
    };
}

/// Rust's `str::trim_end`, which trims Unicode white space. Lines that are not UTF-8 trim ASCII.
fn trimEndUnicode(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0) {
        const last = lastCodepoint(text[0..end]);
        // `utf8Decode` needs as many bytes as the first one names, and other bytes are no space.
        const len = std.unicode.utf8ByteSequenceLength(last[0]) catch break;
        if (len != last.len) break;
        const c = std.unicode.utf8Decode(last) catch break;
        if (!isUnicodeSpace(c)) break;
        end -= last.len;
    }
    assert(end <= text.len);
    return text[0..end];
}

fn trimUnicode(text: []const u8) []const u8 {
    const end_trimmed = trimEndUnicode(text);
    var view = std.unicode.Utf8View.init(
        end_trimmed,
    ) catch return std.mem.trimStart(u8, end_trimmed, &std.ascii.whitespace);
    var it = view.iterator();
    const start = while (it.nextCodepointSlice()) |slice| {
        const c = std.unicode.utf8Decode(slice) catch break it.i - slice.len;
        if (!isUnicodeSpace(c)) break it.i - slice.len;
    } else it.i;
    assert(start <= end_trimmed.len);
    return end_trimmed[start..];
}

/// The bytes of the last character of a nonempty text: the last byte that is not a
/// continuation byte, through the end.
fn lastCodepoint(text: []const u8) []const u8 {
    assert(text.len != 0);
    var i = text.len - 1;
    while (i > 0 and text[i] & 0xC0 == 0x80) i -= 1;
    assert(i < text.len);
    return text[i..];
}

/// `char::is_whitespace`: the White_Space property.
fn isUnicodeSpace(c: u21) bool {
    return switch (c) {
        0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

const testing = std.testing;
const Memory = @import("memory_test.zig").Memory;

test "the heredoc form gives the patch, the cd directory, and the rest of the command" {
    // Expected by hand from the heredoc and `cd` prefix rules.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The command of zeptos's recorded request tests/golden/codex-direct-apply-patch req-1.
    const golden = (try heredoc(
        a,
        "apply_patch <<'EOF'\n*** Begin Patch\n*** Update File: notes.txt\n@@\n-old line\n+new " ++
            "line\n*** End Patch\nEOF\n",
    )).?.patch;
    try testing.expectEqualStrings(
        "*** Begin Patch\n*** Update File: notes.txt\n@@\n-old line\n+new line\n*** End Patch",
        golden.patch,
    );
    try testing.expectEqual(@as(?[]const u8, null), golden.cd);
    try testing.expectEqualStrings("", golden.rest);
    const cd = (try heredoc(
        a,
        "  cd 'my dir' && applypatch << \"END\"\nP\nEND\n echo done \n",
    )).?.patch;
    try testing.expectEqualStrings("my dir", cd.cd.?);
    try testing.expectEqualStrings("P", cd.patch);
    try testing.expectEqualStrings("echo done", cd.rest);
    const bare = (try heredoc(a, "cd sub&&apply_patch <<EOF\nX\n\nEOF")).?.patch;
    try testing.expectEqualStrings("sub", bare.cd.?);
    try testing.expectEqualStrings("X", bare.patch);
    // No closing delimiter, a quoted directory with an expansion, no `&&`, a delimiter with a
    // space, and another command are not heredocs.
    for ([_][]const u8{
        "apply_patch <<EOF\nX\n",
        "cd \"$HOME\" && apply_patch <<EOF\nX\nEOF",
        "cd sub; apply_patch <<EOF\nX\nEOF",
        "apply_patch <<'A B'\nX\nA B",
        "cat <<EOF\nX\nEOF",
        "apply_patch < file",
    }) |script| {
        try testing.expectEqual(@as(?Parsed, null), try heredoc(a, script));
    }
}

test "an unquoted heredoc whose body Bash would expand is refused, and a quoted one is literal" {
    // Bash expands an unquoted body, so `$`, a backtick, or a backslash there is refused before
    // anything runs.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const refusal = "apply_patch heredoc may require shell expansion; quote the delimiter or " ++
        "use the apply_patch tool with the intended literal patch";
    for ([_][]const u8{ "+$HOME", "+`date`", "+left\\\nright", "+a\\$b", "+$((1+1))" }) |body| {
        const script = try std.mem.concat(
            a,
            u8,
            &.{
                "apply_patch <<PATCH\n*** Begin Patch\n*** Add File: sample.txt\n",
                body,
                "\n*** End Patch\nPATCH\nprintf done",
            },
        );
        try testing.expectEqualStrings(refusal, (try heredoc(a, script)).?.refused);
    }
    try testing.expectEqualStrings(
        refusal,
        (try heredoc(
            a,
            "apply_patch <<PATCH\n*** Begin Patch\n*** Add File: $PROJECT_FILE\n+value\n*** End " ++
                "Patch\nPATCH\n",
        )).?.refused,
    );
    // Either quote keeps the body literal, and a plain unquoted body is applied as before.
    for ([_][]const u8{ "'PATCH'", "\"PATCH\"" }) |delimiter| {
        const script = try std.mem.concat(
            a,
            u8,
            &.{
                "cd 'folder name' && applypatch <<",
                delimiter,
                "\n*** Begin Patch\n*** Add File: a\n+$literal `x` \\\n*** End " ++
                    "Patch\nPATCH\nprintf done",
            },
        );
        const literal = (try heredoc(a, script)).?.patch;
        try testing.expectEqualStrings(
            "*** Begin Patch\n*** Add File: a\n+$literal `x` \\\n*** End Patch",
            literal.patch,
        );
        try testing.expectEqualStrings("printf done", literal.rest);
    }
    try testing.expectEqualStrings(
        "*** Begin Patch\n*** Add File: a\n+plain\n*** End Patch",
        (try heredoc(
            a,
            "apply_patch <<PATCH\n*** Begin Patch\n*** Add File: a\n+plain\n*** End Patch\nPATCH\n",
        )).?.patch.patch,
    );
}

test "an update ends every line and keeps the file's trailing blank lines, and a delete then add of one file is a replacement" {
    // Expected values by hand from Codex CLI 0.169.1's rule (`text_file.rs`, and its scenario
    // `014_update_file_appends_trailing_newline`): every line of an update ends with a newline,
    // trailing blank lines stay, and a delete then add of one path is one write.
    var memory: Memory = try .init(testing.allocator);
    defer memory.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, []const u8, []const u8 };
    const edit = "*** Begin Patch\n*** Update File: sample.txt\n@@\n";
    for ([_]Case{
        .{ "head\nold\ntail", "-old\n+new\n", "head\nnew\ntail\n" },
        .{ "head\nold\ntail\n\n\n", "-old\n+new\n", "head\nnew\ntail\n\n\n" },
        .{ "old", "-old\n+new\n*** End of File\n", "new\n" },
        .{ "head", "+new\n", "head\nnew\n" },
        .{ "head\n\n", "+new\n", "head\n\nnew\n" },
        .{ "old", "-old\n", "" },
        .{ "old\n", "-old\n", "" },
        .{ "head\nold\n\n", "-old\n-\n+new\n", "head\nnew\n" },
        .{ "", "+new\n", "new\n" },
    }) |case| {
        try memory.put("/w/sample.txt", case[0]);
        const result = try apply(
            a,
            memory.files(),
            try std.mem.concat(a, u8, &.{ edit, case[1], "*** End Patch" }),
            "/w",
        );
        try testing.expectEqualStrings(
            "Success. Updated the following files:\nM sample.txt\n",
            result.ok,
        );
        try testing.expectEqualStrings(case[2], memory.file("/w/sample.txt").?);
    }
    // One write reported as modified, also when the two spellings differ: `parse` normalizes both.
    try memory.put("/w/sample.txt", "old");
    const replaced = try apply(
        a,
        memory.files(),
        "*** Begin Patch\n*** Delete File: ./sample.txt\n*** Add File: " ++
            "folder/../sample.txt\n+new\n*** End Patch",
        "/w",
    );
    try testing.expectEqualStrings(
        "Success. Updated the following files:\nM sample.txt\n",
        replaced.ok,
    );
    try testing.expectEqualStrings("new\n", memory.file("/w/sample.txt").?);
    // Other repeated targets stay refused.
    for ([_][]const u8{
        "*** Begin Patch\n*** Add File: sample.txt\n+a\n*** Add File: ./sample.txt\n+b\n*** End " ++
            "Patch",
        "*** Begin Patch\n*** Delete File: sample.txt\n*** Add File: sample.txt\n+a\n*** Add " ++
            "File: sample.txt\n+b\n*** End Patch",
        "*** Begin Patch\n*** Update File: sample.txt\n*** Move to: " ++
            "other.txt\n@@\n-new\n+x\n*** Add File: sample.txt\n+a\n*** End Patch",
    }) |patch| {
        try testing.expectEqualStrings(
            "multiple operations target /w/sample.txt",
            (try apply(a, memory.files(), patch, "/w")).failed,
        );
    }
    try testing.expectEqualStrings("new\n", memory.file("/w/sample.txt").?);
}

test "a patch adds, updates with context, moves, and deletes files, and reports each" {
    var memory: Memory = try .init(testing.allocator);
    defer memory.deinit();
    try memory.put("/w/a.txt", "one\ntwo\nthree\nfour\n");
    try memory.put("/w/old.txt", "keep\n");
    try memory.put("/w/gone.txt", "bye\n");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const patch =
        \\*** Begin Patch
        \\*** Add File: sub/new.txt
        \\+hello
        \\+world
        \\*** Update File: a.txt
        \\@@ two
        \\-three
        \\+THREE
        \\*** Update File: old.txt
        \\*** Move to: moved.txt
        \\@@
        \\ keep
        \\+more
        \\*** Delete File: gone.txt
        \\*** End Patch
    ;
    const result = try apply(arena.allocator(), memory.files(), patch, "/w");
    // `plan_hunks`: added, then modified (a move counts as its destination), then deleted.
    try testing.expectEqualStrings(
        "Success. Updated the following files:\nA sub/new.txt\nM a.txt\nM moved.txt\nD gone.txt\n",
        result.ok,
    );
    try testing.expectEqualStrings("hello\nworld\n", memory.file("/w/sub/new.txt").?);
    try testing.expectEqualStrings("one\ntwo\nTHREE\nfour\n", memory.file("/w/a.txt").?);
    try testing.expectEqualStrings("keep\nmore\n", memory.file("/w/moved.txt").?);
    try testing.expectEqual(@as(?[]const u8, null), memory.file("/w/old.txt"));
    try testing.expectEqual(@as(?[]const u8, null), memory.file("/w/gone.txt"));
}

test "line matching falls back to trimmed and Unicode-normalised lines, and the end of file" {
    var memory: Memory = try .init(testing.allocator);
    defer memory.deinit();
    try memory.put("/w/t.txt", "x = 1  \n  say(\u{201C}hi\u{201D}) \u{2014} ok\nend\nend\n");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Trailing spaces, then the curly quotes and the em dash read as ASCII.
    const fuzzy = try apply(
        a,
        memory.files(),
        "*** Begin Patch\n*** Update File: t.txt\n@@\n-x = 1\n-say(\"hi\") - ok\n+x = 2\n*** " ++
            "End Patch",
        "/w",
    );
    try testing.expectEqualStrings("Success. Updated the following files:\nM t.txt\n", fuzzy.ok);
    try testing.expectEqualStrings("x = 2\nend\nend\n", memory.file("/w/t.txt").?);
    // `*** End of File` matches the last `end`, not the first.
    _ = try apply(
        a,
        memory.files(),
        "*** Begin Patch\n*** Update File: t.txt\n@@\n-end\n+last\n*** End of File\n*** End Patch",
        "/w",
    );
    try testing.expectEqualStrings("x = 2\nend\nlast\n", memory.file("/w/t.txt").?);
}

test "chunks apply in file order, so an append before an earlier edit lands at the end" {
    var memory: Memory = try .init(testing.allocator);
    defer memory.deinit();
    try memory.put("/w/t.txt", "one\ntwo\n");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The append chunk comes first and does not move the search start, so the edit of `one`
    // still matches. `apply_chunks` sorts by start and applies from the end: expected by hand.
    _ = try apply(
        arena.allocator(),
        memory.files(),
        "*** Begin Patch\n*** Update File: t.txt\n@@\n+three\n@@\n-one\n+ONE\n+ONE2\n*** End Patch",
        "/w",
    );
    try testing.expectEqualStrings("ONE\nONE2\ntwo\nthree\n", memory.file("/w/t.txt").?);
}

test "patch errors carry their texts" {
    var memory: Memory = try .init(testing.allocator);
    defer memory.deinit();
    try memory.put("/w/a.txt", "one\n");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Texts by hand from the parser and planner rules, and the missing file's from zeptos's recorded
    // request tests/golden/codex-direct-errors req-3, whose `<workdir>` is `/w`.
    const cases = [_][2][]const u8{
        .{
            "*** Begin Patch\n*** Update File: missing.txt\n@@\n-x\n+y\n*** End Patch",
            "Failed to read file to update /w/missing.txt: No such file or directory (os error 2)",
        },
        .{ "hello", "invalid patch: The first line of the patch must be '*** Begin Patch'" },
        .{
            "*** Begin Patch\n*** Add File: b\n+x",
            "invalid patch: The last line of the patch must be '*** End Patch'",
        },
        .{ "*** Begin Patch\n*** End Patch", "No files were modified." },
        .{
            "*** Begin Patch\nbogus\n*** End Patch",
            "invalid hunk at line 2, 'bogus' is not a valid hunk header. Valid hunk headers: " ++
                "'*** Add File: {path}', '*** Delete File: {path}', '*** Update File: {path}'",
        },
        .{
            "*** Begin Patch\n*** Update File: a.txt\n*** End Patch",
            "invalid hunk at line 2, Update file hunk for path 'a.txt' is empty",
        },
        .{
            "*** Begin Patch\n*** Update File: a.txt\n@@\n*** End Patch",
            "invalid hunk at line 4, Update hunk does not contain any lines",
        },
        .{
            "*** Begin Patch\n*** Update File: a.txt\n-one\nwhat\n*** End Patch",
            "invalid hunk at line 4, Expected update hunk to start with a @@ context marker, " ++
                "got: 'what'",
        },
        .{
            "*** Begin Patch\n*** Update File: a.txt\n@@ nope\n-one\n+two\n*** End Patch",
            "Failed to find context 'nope' in a.txt",
        },
        .{
            "*** Begin Patch\n*** Update File: a.txt\n-two\n+three\n*** End Patch",
            "Failed to find expected lines in a.txt:\ntwo",
        },
        .{
            "*** Begin Patch\n*** Add File: a.txt\n+x\n*** Delete File: ./a.txt\n*** End Patch",
            "multiple operations target /w/a.txt",
        },
    };
    for (cases) |case| {
        const result = try apply(a, memory.files(), case[0], "/w");
        try testing.expectEqualStrings(case[1], result.failed);
    }
    // A patch wrapped in heredoc lines is read as its inside, as the lenient boundary mode does.
    const wrapped = try apply(
        a,
        memory.files(),
        "<<'EOF'\n*** Begin Patch\n*** Update File: a.txt\n-one\n+uno\n*** End Patch\nEOF",
        "/w",
    );
    try testing.expectEqualStrings("Success. Updated the following files:\nM a.txt\n", wrapped.ok);
    try testing.expectEqualStrings("uno\n", memory.file("/w/a.txt").?);
}

/// Lines of a patch and of a script around one, for `expectSound`.
const fuzz_pieces = [_][]const u8{
    "*** Begin Patch\n",               "*** End Patch\n",      "*** Add File: a\n",
    "*** Add File: d/../b\n",          "*** Delete File: a\n", "*** Delete File: b\n",
    "*** Update File: a\n",            "*** Update File: b\n", "*** Move to: c\n",
    "*** Move to: a\n",                "*** End of File\n",    "@@\n",
    "@@ one\n",                        " one\n",               "-one\n",
    "-two\n",                          "+three\n",             "+\n",
    "\n",                              " \n",                  "-\n",
    " t\u{2010}o \u{201c}x\u{201d}\n", "-\xff\n",              "\r\n",
    "<<'EOF'\n",                       "EOF\n",                "cd 'd' && apply_patch <<'EOF'\n",
    "apply_patch <<EOF\n",             "+$x\n",                "echo done",
};

test "fuzz: a patch written from an edit makes that edit, and any other patch is all or nothing" {
    // Fuzzed with `zig build fuzz --fuzz`. Without it, the corpus runs once: three lines of which
    // one stays, one goes, and one changes, then a patch of two files, a move onto its own path,
    // and a script around a patch.
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        fuzzEntry(&.{ 3, 0, 0, 0, 0, 1, 3, 1, 2, 2, 1, 0, 1, 1, 1, 1, 0 }, &.{ 0, 2, 16, 5, 1 }),
        fuzzEntry(&.{ 2, 0, 0, 0, 3, 0, 0, 1, 2, 1, 0, 0, 0 }, &.{ 0, 6, 9, 11, 14, 16, 1 }),
        fuzzEntry(&.{ 0, 1, 0, 0 }, &.{ 0, 6, 12, 15, 16, 10, 7, 11, 13, 17, 1 }),
        fuzzEntry(&.{ 0, 0, 0, 0 }, &.{ 26, 0, 6, 11, 14, 28, 1, 25, 29 }),
    } });
}

/// A corpus entry as `fuzzOne` reads it: the edit's values, then the count of pieces and each.
fn fuzzEntry(comptime edit: []const u8, comptime pieces: []const u8) []const u8 {
    const entry = comptime blk: {
        var bytes: []const u8 = "";
        for (edit ++ [_]u8{pieces.len} ++ pieces) |value| {
            bytes = bytes ++ std.mem.toBytes(std.mem.nativeToLittle(u64, value));
        }
        break :blk bytes[0..bytes.len].*;
    };
    return &entry;
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEdit(arena, smith);
    var text: std.ArrayList(u8) = .empty;
    const count = smith.valueRangeAtMost(u8, 0, 40);
    for (0..count) |_| {
        const piece = smith.valueRangeLessThan(u8, 0, fuzz_pieces.len);
        try text.appendSlice(arena, fuzz_pieces[piece]);
    }
    try expectSound(arena, text.items);
}

/// Edits a file of unlike lines, writes the edit as a patch, and requires the patch to make it.
fn expectEdit(arena: Allocator, smith: *testing.Smith) !void {
    const Entry = struct { sign: u8, text: []const u8 };
    // What a line of the file ends with, and how a patch may spell it.
    const tails = [_][3][]const u8{
        .{ "", "", " " },
        .{ "  ", "  ", "" },
        .{ " \u{201c}q\u{201d}\u{2014}", " \u{201c}q\u{201d}\u{2014}\t", " \"q\"-" },
    };
    var entries: std.ArrayList(Entry) = .empty;
    var before: std.ArrayList(u8) = .empty;
    var after: std.ArrayList(u8) = .empty;
    const count = smith.valueRangeAtMost(u8, 0, 8);
    var preferred: ?[]const u8 = null;
    for (0..count) |i| {
        const tail = tails[smith.valueRangeLessThan(u8, 0, tails.len)];
        const spelled = tail[smith.valueRangeLessThan(u8, 0, 3)];
        const last = i + 1 == count and smith.value(bool);
        const ending: []const u8 = if (last) "" else if (smith.value(bool)) "\r\n" else "\n";
        if (preferred == null and ending.len > 0) preferred = ending;
        const first = preferred orelse "\n";
        const line = try arena.print("L{d}{s}", .{ i, tail[0] });
        try before.appendSlice(arena, try cat(arena, &.{ line, ending }));
        const added = try arena.print("N{d}", .{i});
        const operation = smith.valueRangeLessThan(u8, 0, 4);
        if (operation >= 2) {
            // 2 puts a line before this one, and 3 puts it in this one's place.
            try entries.append(arena, .{ .sign = '+', .text = added });
            try after.appendSlice(arena, try cat(arena, &.{ added, first }));
        }
        const kept = operation == 0 or operation == 2;
        const text = try arena.print("L{d}{s}", .{ i, spelled });
        try entries.append(arena, .{ .sign = if (kept) ' ' else '-', .text = text });
        const own = if (ending.len == 0) first else ending;
        if (kept) try after.appendSlice(arena, try cat(arena, &.{ line, own }));
    }
    if (smith.value(bool)) {
        try entries.append(arena, .{ .sign = '+', .text = "tail" });
        try after.appendSlice(arena, try cat(arena, &.{ "tail", preferred orelse "\n" }));
    }
    const whole = smith.value(bool);
    const marked = smith.value(bool);

    var patch: std.ArrayList(u8) = .empty;
    try patch.appendSlice(arena, "*** Begin Patch\n*** Update File: a\n");
    var open = false;
    var changed = false;
    for (entries.items, 0..) |entry, i| {
        // A chunk holds the changed lines and one line on each side of them.
        const near = entries.items[i -| 1..@min(i + 2, entries.items.len)];
        const shown = for (near) |other| {
            if (other.sign != ' ') break true;
        } else false;
        changed = changed or shown;
        if (!whole and !shown) {
            open = false;
            continue;
        }
        if (!open) try patch.appendSlice(arena, "@@\n");
        open = true;
        try patch.print(arena, "{c}{s}\n", .{ entry.sign, entry.text });
    }
    if (!changed) return;
    if (open and marked) try patch.appendSlice(arena, eof_marker ++ "\n");
    try patch.appendSlice(arena, "*** End Patch\n");

    var memory: Memory = try .init(testing.allocator);
    defer memory.deinit();
    try memory.put("/w/a", before.items);
    const result = try apply(arena, memory.files(), patch.items, "/w");
    try testing.expectEqualStrings("Success. Updated the following files:\nM a\n", result.ok);
    try testing.expectEqualStrings(after.items, memory.file("/w/a").?);
}

fn cat(arena: Allocator, parts: []const []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, parts);
}

/// Applies `text` over two files. A refusal changes neither, and a success changes only the files
/// its summary names.
fn expectSound(arena: Allocator, text: []const u8) !void {
    const names = [_][]const u8{ "a", "b", "c" };
    const contents = [_]?[]const u8{ "one\ntwo\n\none\n", "one", null };
    var memory: Memory = try .init(testing.allocator);
    defer memory.deinit();
    for (names, contents) |name, bytes| {
        if (bytes) |b| try memory.put(try cat(arena, &.{ "/w/", name }), b);
    }
    const parsed = try heredoc(arena, text);
    const patch = if (parsed) |p| switch (p) {
        .patch => |h| patch: {
            try testing.expect(std.mem.indexOf(u8, text, h.patch) != null);
            try testing.expect(std.mem.endsWith(u8, std.mem.trim(u8, text, &std.ascii.whitespace), h.rest));
            break :patch h.patch;
        },
        .refused => |why| return testing.expect(why.len > 0),
    } else text;
    const result = try apply(arena, memory.files(), patch, "/w");
    for (names, contents) |name, bytes| {
        const now = memory.file(try cat(arena, &.{ "/w/", name }));
        const same = if (bytes == null or now == null)
            bytes == null and now == null
        else
            std.mem.eql(u8, bytes.?, now.?);
        switch (result) {
            .failed => |why| {
                try testing.expect(why.len > 0);
                try testing.expect(same);
            },
            .ok => |summary| {
                const moved = std.mem.indexOf(u8, patch, move_marker) != null;
                const line = try cat(arena, &.{ " ", name, "\n" });
                const named = std.mem.indexOf(u8, summary, line) != null;
                try testing.expect(same or named or (now == null and moved));
            },
        }
    }
}
