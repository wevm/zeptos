//! `sh.command`: a command the brain's Zembed sandbox cannot run, such as `cargo build`, which
//! a workspace runs on real programs over a copy of the sandbox's files. Zembed's shell yields
//! the command with `argv`, `cwd`, `env` and `stdin` (`site/src/content/shell.md` at Zembed
//! `120e9579`), and the brain adds `base`, the sandbox's edits to its read-only mount, and
//! `mount`, that mount's path. This layer does no I/O beyond the host filesystem interface:
//! `prepare` writes the base into a scratch tree and returns the script the host runs, and
//! `finish` reads the tree back.
//!
//! The reply is `{"status":N,"stdout":S,"stderr":"","base":B,"changes":C}`: the exit code,
//! stdout and stderr merged on one pipe, as Zembed's shell accepts them, the base as sent, and
//! the tree as Zembed's `fs.changes` would report it from a sandbox that started from the
//! base. The brain lands `changes` with `fs.apply(mount, changes, { base })`, all or nothing
//! (Zembed `specs/core/009-durability`, D3 and D4). The base comes back so a brain that
//! restores the cell from its checkpoint applies against the base it sent.
//!
//! Changes travel as zeptos's own JSON, `{"files":[{"path","data","mode"}],"directories",
//! "deleted","links":[{"path","target"}],"modes":[{"path","mode"}],"moved":[{"from","to"}],
//! "version"}`, with each file's bytes in standard base64, since a file may hold any bytes.
//!
//! Design choices:
//! - The scratch tree is `{temp}/zeptos/{session}/sh-{random}/tree`, and the host deletes
//!   `{temp}/zeptos/{session}/sh-{random}` once `finish` returns, so the workspace's own files
//!   never change. Stdin waits in that directory's `stdin` file.
//! - A base holds the sandbox's edits only, so the scratch tree starts without the files the mount
//!   was made with. A directory of theirs that the base edits below stands empty but for those
//!   edits, as does the target of a move of one.
//! - `record.zig` turns the tree into changes against the mount, which the base alone names.
//! - The script sets the base's modes and links before it runs the command, since the host
//!   filesystem interface writes plain files. The command sees each directory of the base with
//!   the host's default mode. A file the command leaves keeps the base's mode, or 0o644 when it is
//!   new: a mode the command changes is not reported.
//! - `PWD`, `OLDPWD`, `SHLVL`, `PATH` and `HOME` from the sandbox's shell are dropped, since they
//!   name the sandbox's paths, and the host's own take their place.
//! - At most `max_entries` paths and `max_tree_bytes` of file bytes come back. A tree past
//!   either fails the call, and the brain applies nothing.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const fs = @import("fs.zig");
const record = @import("record.zig");
const Changes = record.Changes;

/// The most paths the scratch tree may hold when the command ends.
pub const max_entries: u32 = 4096;
/// The most file bytes the scratch tree may hold when the command ends.
pub const max_tree_bytes: u32 = 16 << 20;
/// The deepest directory the walk enters below the tree.
const max_depth: u32 = 64;

/// Variables of the sandbox's shell that name its own state, which the command never takes.
const dropped_variables = [_][]const u8{ "PWD", "OLDPWD", "SHLVL", "PATH", "HOME" };

/// The facts a host supplies: its temporary directory, the session, and 8 fresh random bytes
/// that name the scratch directory.
pub const Facts = struct {
    temp_dir: []const u8,
    session: []const u8,
    random: [8]u8,
};

/// A command for the host to run as `bash -c script` in `workdir`, with stdout and stderr on
/// one pipe. `work` is the directory to delete once `finish` returns. Slices live in the arena
/// given to `prepare`.
pub const Command = struct {
    script: []const u8,
    workdir: []const u8,
    work: []const u8,
    tree: []const u8,
    /// The base as the call sent it, JSON text.
    base: []const u8,

    /// Frees nothing, since the arena holds the slices. A command of the C library holds more
    /// (`bindings/zig/workspace.zig`).
    pub fn deinit(_: Command) void {}
};

/// A reply, its text owned by the caller and freed with gpa.
pub const Result = struct { text: []u8, is_error: bool };

pub const Prepared = union(enum) {
    reply: Result,
    command: Command,
};

/// The call's input, as the brain sends it.
const Input = struct {
    argv: []const []const u8,
    cwd: []const u8 = "",
    env: std.json.ArrayHashMap([]const u8) = .{},
    stdin: []const u8 = "",
    mount: []const u8 = "/workspace",
};

/// The text of the top-level field `name` of a JSON object, or null when it has none. A typed
/// parse of the base through `std.json.Value` would link a second parser.
fn rawField(arena: Allocator, input: []const u8, name: []const u8) ?[]const u8 {
    assert(name.len > 0);
    var scanner = std.json.Scanner.initCompleteInput(arena, input);
    if ((scanner.next() catch return null) != .object_begin) return null;
    for (0..input.len) |_| {
        const key = switch (scanner.next() catch return null) {
            .string => |key| key,
            else => return null,
        };
        const start = scanner.cursor;
        scanner.skipValue() catch return null;
        if (std.mem.eql(u8, key, name)) {
            const value = std.mem.trim(u8, input[start..scanner.cursor], " \t\r\n:");
            assert(value.len > 0);
            return value;
        }
    }
    return null;
}

fn failed(gpa: Allocator, text: []const u8) error{OutOfMemory}!Prepared {
    assert(text.len > 0);
    return .{ .reply = .{ .text = try gpa.dupe(u8, text), .is_error = true } };
}

/// Plans one `sh.command` call: writes the base into a scratch tree and returns the script.
/// Never returns a Zig error but OutOfMemory.
pub fn prepare(
    gpa: Allocator,
    arena: Allocator,
    files: fs.Fs,
    facts: Facts,
    input: []const u8,
) error{OutOfMemory}!Prepared {
    assert(facts.temp_dir.len > 0);
    const parsed = std.json.parseFromSliceLeaky(Input, arena, input, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return failed(gpa, "sh.command: the input is not a command");
    if (parsed.argv.len == 0) return failed(gpa, "sh.command: argv is empty");
    if (parsed.mount.len == 0 or parsed.mount[0] != '/')
        return failed(gpa, "sh.command: mount is not an absolute path");
    const relative = below(parsed.mount, parsed.cwd) orelse
        return failed(gpa, "sh.command: the working directory is outside the mount");
    // The base travels as written, and the reply echoes those bytes. The command outlives the
    // input, which a wasm host frees once `prepare` returns.
    const base_text = try arena.dupe(u8, rawField(arena, input, "base") orelse "null");
    const null_base = std.mem.eql(u8, base_text, "null");
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const base: Changes = if (null_base) .{} else std.json.parseFromSliceLeaky(
        Changes,
        arena,
        base_text,
        options,
    ) catch return failed(gpa, "sh.command: the base is not a record of changes");
    const session = if (facts.session.len > 0) facts.session else "local";
    const hex = std.fmt.bytesToHex(facts.random, .lower);
    const work = try arena.print("{s}/zeptos/{s}/sh-{s}", .{
        std.mem.trimEnd(u8, facts.temp_dir, "/"),
        session,
        &hex,
    });
    const tree = try arena.print("{s}/tree", .{work});
    if (try materialize(arena, files, tree, base)) |text| return failed(gpa, text);
    const stdin_path = try arena.print("{s}/stdin", .{work});
    switch (try files.writeAtomic(arena, stdin_path, parsed.stdin)) {
        .ok => {},
        else => |outcome| return failed(gpa, fs.problem(outcome)),
    }
    const workdir = try std.mem.concat(arena, u8, &.{ tree, relative });
    const script = try writeScript(arena, .{
        .tree = tree,
        .workdir = workdir,
        .stdin = stdin_path,
        .base = base,
        .input = parsed,
    });
    assert(script.len > 0);
    return .{ .command = .{
        .script = script,
        .workdir = tree,
        .work = work,
        .tree = tree,
        .base = base_text,
    } };
}

/// The part of `path` below `mount`, starting with `/` or empty, or null when `path` is not
/// `mount` or below it.
fn below(mount: []const u8, path: []const u8) ?[]const u8 {
    assert(mount.len > 0);
    const root = std.mem.trimEnd(u8, mount, "/");
    if (path.len == 0) return "";
    if (!std.mem.startsWith(u8, path, root)) return null;
    const rest = path[root.len..];
    if (rest.len > 0 and rest[0] != '/') return null;
    // A `..` would leave the scratch tree, which only the sandbox's own paths may name.
    if (std.mem.indexOf(u8, rest, "/..") != null) return null;
    assert(rest.len <= path.len);
    return rest;
}

/// Writes the base's directories and files under `tree`, and an empty directory where the base
/// moved one of the mount's. Returns a failure text, or null.
fn materialize(
    arena: Allocator,
    files: fs.Fs,
    tree: []const u8,
    base: Changes,
) error{OutOfMemory}!?[]const u8 {
    assert(tree.len > 0);
    switch (try files.makePath(arena, tree)) {
        .ok => {},
        else => |outcome| return fs.problem(outcome),
    }
    const outside = "sh.command: the base names a path outside the mount";
    for (base.directories) |dir| {
        if (!safe(dir)) return outside;
        if (try makeDirectory(arena, files, tree, dir)) |text| return text;
    }
    for (base.moved) |move| {
        if (!safe(move.to)) return outside;
        if (try makeDirectory(arena, files, tree, move.to)) |text| return text;
    }
    for (base.links) |link| {
        if (!safe(link.path)) return outside;
        const parent = link.path[0..std.mem.lastIndexOfScalar(u8, link.path, '/').?];
        if (try makeDirectory(arena, files, tree, parent)) |text| return text;
    }
    const decoder = std.base64.standard.Decoder;
    for (base.files) |file| {
        if (!safe(file.path)) return outside;
        const size = decoder.calcSizeForSlice(file.data) catch
            return "sh.command: a base file is not base64";
        const bytes = try arena.alloc(u8, size);
        decoder.decode(bytes, file.data) catch return "sh.command: a base file is not base64";
        const path = try std.mem.concat(arena, u8, &.{ tree, file.path });
        const parent = file.path[0..std.mem.lastIndexOfScalar(u8, file.path, '/').?];
        if (try makeDirectory(arena, files, tree, parent)) |text| return text;
        switch (try files.writeAtomic(arena, path, bytes)) {
            .ok => {},
            else => |outcome| return fs.problem(outcome),
        }
    }
    return null;
}

/// Makes `path` below the tree and every directory above it. Returns a failure text, or null.
fn makeDirectory(
    arena: Allocator,
    files: fs.Fs,
    tree: []const u8,
    path: []const u8,
) error{OutOfMemory}!?[]const u8 {
    assert(tree.len > 0);
    const full = try std.mem.concat(arena, u8, &.{ tree, path });
    return switch (try files.makePath(arena, full)) {
        .ok => null,
        else => |outcome| fs.problem(outcome),
    };
}

/// Whether `path` is absolute and names no `..` component, so it stays below the tree.
fn safe(path: []const u8) bool {
    if (path.len < 2 or path[0] != '/') return false;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, "..")) return false;
        if (std.mem.eql(u8, part, ".")) return false;
    }
    return true;
}

const Script = struct {
    tree: []const u8,
    workdir: []const u8,
    stdin: []const u8,
    base: Changes,
    input: Input,
};

/// The script: enter the tree, restore the base's modes and links, then run the command in its
/// directory with its variables and stdin.
fn writeScript(arena: Allocator, s: Script) error{OutOfMemory}![]const u8 {
    assert(s.tree.len > 0);
    assert(s.input.argv.len > 0);
    var out: Out = .{ .arena = arena };
    const w = &out;
    try w.add("cd ");
    try quote(w, s.tree);
    try w.add(" || exit 126\n");
    for (s.base.files) |file| if (file.mode != 0o644) {
        var octal: [16]u8 = undefined;
        try w.add(std.fmt.bufPrint(&octal, "chmod {o} ", .{file.mode & 0o7777}) catch unreachable);
        try quote(w, file.path[1..]);
        try w.add(&.{'\n'});
    };
    for (s.base.links) |link| {
        if (!safe(link.path)) continue;
        try w.add("ln -s ");
        try quote(w, link.target);
        try w.add(&.{' '});
        try quote(w, link.path[1..]);
        try w.add(&.{'\n'});
    }
    try w.add("cd ");
    try quote(w, s.workdir);
    try w.add(" || exit 126\nexec env");
    var it = s.input.env.map.iterator();
    while (it.next()) |entry| {
        if (!passed(entry.key_ptr.*)) continue;
        try w.add(&.{' '});
        const pair = try std.mem.concat(arena, u8, &.{ entry.key_ptr.*, "=", entry.value_ptr.* });
        try quote(w, pair);
    }
    for (s.input.argv) |arg| {
        try w.add(&.{' '});
        try quote(w, arg);
    }
    try w.add(" < ");
    try quote(w, s.stdin);
    try w.add(&.{'\n'});
    return out.list.items;
}

/// Whether the command takes the sandbox's variable `name`.
fn passed(name: []const u8) bool {
    if (name.len == 0) return false;
    for (dropped_variables) |d| if (std.mem.eql(u8, d, name)) return false;
    for (name, 0..) |c, i| {
        const ok = c == '_' or std.ascii.isAlphabetic(c) or (i > 0 and std.ascii.isDigit(c));
        if (!ok) return false;
    }
    return true;
}

/// The script as it grows, in the arena.
const Out = struct {
    arena: Allocator,
    list: std.ArrayList(u8) = .empty,

    fn add(out: *Out, bytes: []const u8) error{OutOfMemory}!void {
        try out.list.appendSlice(out.arena, bytes);
    }
};

/// Writes `text` in single quotes, each quote in it as `'\''`.
fn quote(w: *Out, text: []const u8) error{OutOfMemory}!void {
    try w.add(&.{'\''});
    var rest = text;
    while (std.mem.indexOfScalar(u8, rest, '\'')) |at| {
        try w.add(rest[0..at]);
        try w.add("'\\''");
        rest = rest[at + 1 ..];
    }
    try w.add(rest);
    try w.add(&.{'\''});
}

/// What the walk of the tree found.
const Walk = struct {
    files: std.ArrayList(record.File) = .empty,
    directories: std.ArrayList([]const u8) = .empty,
    links: std.ArrayList(record.Link) = .empty,
    entries: u32 = 0,
    bytes: u32 = 0,
};

/// The reply for a command the host ran, with `output` its stdout and stderr and `code` its
/// exit code, or 128 plus its signal.
pub fn finish(
    gpa: Allocator,
    files: fs.Fs,
    command: Command,
    output: []const u8,
    code: u32,
) error{OutOfMemory}!Result {
    assert(command.tree.len > 0);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base: Changes = std.json.parseFromSliceLeaky(Changes, arena, command.base, .{
        .ignore_unknown_fields = true,
    }) catch .{};
    var walk: Walk = .{};
    if (try visit(arena, files, &walk, command.tree, "", 0)) |text| {
        return .{ .text = try gpa.dupe(u8, text), .is_error = true };
    }
    const changes = try record.of(arena, base, .{
        .files = walk.files.items,
        .directories = walk.directories.items,
        .links = walk.links.items,
    });
    const text = try gpa.print("{{\"status\":{d},\"stdout\":{f},\"stderr\":\"\"," ++
        "\"base\":{s},\"changes\":{f}}}", .{
        code,
        std.json.fmt(output, .{}),
        if (command.base.len > 0) command.base else "null",
        std.json.fmt(changes, .{}),
    });
    assert(text.len > 0);
    return .{ .text = text, .is_error = false };
}

/// Reads directory `dir` below the tree into `walk`. Returns a failure text, or null.
fn visit(
    arena: Allocator,
    files: fs.Fs,
    walk: *Walk,
    tree: []const u8,
    dir: []const u8,
    depth: u32,
) error{OutOfMemory}!?[]const u8 {
    assert(depth <= max_depth);
    const here = try std.mem.concat(arena, u8, &.{ tree, dir });
    const names = switch (try files.list(arena, here)) {
        .ok => |names| names,
        else => |outcome| return fs.problem(outcome),
    };
    const sorted = try arena.dupe([]const u8, names);
    std.mem.sort([]const u8, sorted, {}, lessThan);
    for (sorted) |name| {
        walk.entries += 1;
        if (walk.entries > max_entries) return "sh.command: the command left more than 4096 paths";
        const path = try std.mem.concat(arena, u8, &.{ dir, "/", name });
        const full = try std.mem.concat(arena, u8, &.{ tree, path });
        const stat = switch (try files.stat(arena, full, false)) {
            .ok => |stat| stat,
            else => |outcome| return fs.problem(outcome),
        };
        switch (stat.kind) {
            .directory => {
                try walk.directories.append(arena, path);
                if (depth + 1 > max_depth) return "sh.command: the command left a tree too deep";
                if (try visit(arena, files, walk, tree, path, depth + 1)) |text| return text;
            },
            .file => if (try readFile(arena, files, walk, full, path, stat.size)) |text| {
                return text;
            },
            .sym_link => switch (try files.readLink(arena, full)) {
                .ok => |target| try walk.links.append(arena, .{ .path = path, .target = target }),
                else => |outcome| return fs.problem(outcome),
            },
            .other => {},
        }
    }
    return null;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Reads one file of the tree into `walk`, its bytes in base64. Returns a failure text, or null.
fn readFile(
    arena: Allocator,
    files: fs.Fs,
    walk: *Walk,
    full: []const u8,
    path: []const u8,
    size: u64,
) error{OutOfMemory}!?[]const u8 {
    assert(path.len > 1);
    const too_big = "sh.command: the command left more than 16 MiB of files";
    if (size > max_tree_bytes - walk.bytes) return too_big;
    const bytes = try arena.alloc(u8, @intCast(size));
    var at: u32 = 0;
    while (at < bytes.len) {
        const n = switch (try files.read(arena, full, at, bytes[at..])) {
            .ok => |n| n,
            else => |outcome| return fs.problem(outcome),
        };
        if (n == 0) break;
        at += n;
    }
    walk.bytes += at;
    assert(walk.bytes <= max_tree_bytes);
    const encoder = std.base64.standard.Encoder;
    const data = try arena.alloc(u8, encoder.calcSize(at));
    _ = encoder.encode(data, bytes[0..at]);
    try walk.files.append(arena, .{ .path = path, .data = data });
    return null;
}
