//! The workspace tools on an in-memory `Fs`, to show the logic runs with no real filesystem.
//! Every expected string is one the native tests in `src/host/workspace.zig` expect, or one
//! recorded for the same calls through `zeptos-mock` (the read state calls).
//! Reads return at most 7 bytes, so every Read crosses many chunk boundaries.
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const workspace = @import("workspace.zig");
const fs = workspace.fs;

/// Files and directories by absolute path. The clock ticks on every write. `apply_patch.zig`
/// tests run on it too.
pub const Memory = struct {
    gpa: Allocator,
    entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    clock: i64 = 0,
    max_read: u32 = 7,

    const Entry = struct { directory: bool, bytes: []u8 = &.{}, mtime_ns: i64 = 0 };

    const vtable: fs.Fs.VTable = .{
        .realPath = realPath,
        .stat = stat,
        .readLink = readLink,
        .read = read,
        .list = list,
        .makePath = makePath,
        .writeAtomic = writeAtomic,
        .remove = remove,
    };

    pub fn init(gpa: Allocator) !Memory {
        var memory: Memory = .{ .gpa = gpa };
        try memory.makeDirectory("/");
        try memory.makeDirectory("/w");
        return memory;
    }

    pub fn deinit(memory: *Memory) void {
        for (memory.entries.keys(), memory.entries.values()) |key, entry| {
            memory.gpa.free(key);
            memory.gpa.free(entry.bytes);
        }
        memory.entries.deinit(memory.gpa);
    }

    pub fn files(memory: *Memory) fs.Fs {
        return .{ .ctx = memory, .vtable = &vtable };
    }

    fn of(ctx: *anyopaque) *Memory {
        return @ptrCast(@alignCast(ctx));
    }

    fn makeDirectory(memory: *Memory, path: []const u8) !void {
        if (memory.entries.contains(path)) return;
        try memory.entries.put(memory.gpa, try memory.gpa.dupe(u8, path), .{ .directory = true });
    }

    /// Creates or replaces a file, as another program would.
    pub fn put(memory: *Memory, path: []const u8, bytes: []const u8) !void {
        memory.clock += 1;
        const copy = try memory.gpa.dupe(u8, bytes);
        if (memory.entries.getPtr(path)) |entry| {
            memory.gpa.free(entry.bytes);
            entry.* = .{ .directory = false, .bytes = copy, .mtime_ns = memory.clock };
            return;
        }
        try memory.entries.put(
            memory.gpa,
            try memory.gpa.dupe(u8, path),
            .{ .directory = false, .bytes = copy, .mtime_ns = memory.clock },
        );
    }

    /// Paths are absolute here and contain no links, so canonical means lexical.
    fn normal(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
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
        return std.mem.concat(arena, u8, &.{ "/", try std.mem.join(arena, "/", parts.items) });
    }

    fn parentOf(path: []const u8) []const u8 {
        const slash = std.mem.findScalarLast(u8, path, '/').?;
        return if (slash == 0) "/" else path[0..slash];
    }

    fn realPath(
        ctx: *anyopaque,
        arena: Allocator,
        path: []const u8,
    ) fs.Fs.Error!fs.Outcome([]const u8) {
        const found = try normal(arena, path);
        return if (of(ctx).entries.contains(found)) .{ .ok = found } else .not_found;
    }

    fn stat(
        ctx: *anyopaque,
        arena: Allocator,
        path: []const u8,
        follow_links: bool,
    ) fs.Fs.Error!fs.Outcome(fs.Stat) {
        _ = follow_links;
        const entry = of(ctx).entries.get(try normal(arena, path)) orelse return .not_found;
        return .{
            .ok = .{
                .kind = if (entry.directory) .directory else .file,
                .size = entry.bytes.len,
                .mtime_ns = entry.mtime_ns,
            },
        };
    }

    fn readLink(
        ctx: *anyopaque,
        arena: Allocator,
        path: []const u8,
    ) fs.Fs.Error!fs.Outcome([]const u8) {
        _ = ctx;
        _ = arena;
        _ = path;
        return .{ .failed = "Invalid argument (os error 22)" };
    }

    fn read(
        ctx: *anyopaque,
        arena: Allocator,
        path: []const u8,
        offset: u64,
        buffer: []u8,
    ) fs.Fs.Error!fs.Outcome(u32) {
        const memory = of(ctx);
        const entry = memory.entries.get(try normal(arena, path)) orelse return .not_found;
        if (entry.directory) return .{ .failed = "Is a directory (os error 21)" };
        const start: u32 = @intCast(@min(offset, entry.bytes.len));
        const n = @min(buffer.len, memory.max_read, entry.bytes.len - start);
        @memcpy(buffer[0..n], entry.bytes[start..][0..n]);
        return .{ .ok = n };
    }

    fn list(
        ctx: *anyopaque,
        arena: Allocator,
        dir: []const u8,
    ) fs.Fs.Error!fs.Outcome([]const []const u8) {
        const memory = of(ctx);
        const where = try normal(arena, dir);
        const entry = memory.entries.get(where) orelse return .not_found;
        if (!entry.directory) return .{ .failed = "Not a directory (os error 20)" };
        var names: std.ArrayList([]const u8) = .empty;
        for (memory.entries.keys()) |key| {
            if (std.mem.eql(u8, key, "/") or !std.mem.eql(u8, parentOf(key), where)) continue;
            try names.append(arena, key[std.mem.findScalarLast(u8, key, '/').? + 1 ..]);
        }
        return .{ .ok = names.items };
    }

    fn makePath(ctx: *anyopaque, arena: Allocator, dir: []const u8) fs.Fs.Error!fs.Outcome(void) {
        const memory = of(ctx);
        const where = try normal(arena, dir);
        var end: u32 = 1;
        while (end <= where.len) : (end += 1) {
            if (end != where.len and where[end] != '/') continue;
            const prefix = where[0..end];
            if (memory.entries.get(prefix)) |entry| {
                if (!entry.directory) return .{ .failed = "Not a directory (os error 20)" };
                continue;
            }
            try memory.makeDirectory(prefix);
        }
        return .ok;
    }

    fn writeAtomic(
        ctx: *anyopaque,
        arena: Allocator,
        path: []const u8,
        bytes: []const u8,
    ) fs.Fs.Error!fs.Outcome(void) {
        const memory = of(ctx);
        const where = try normal(arena, path);
        const directory = memory.entries.get(
            parentOf(where),
        ) orelse return .{ .failed = "create temp file: " ++ fs.not_found_text };
        if (!directory.directory) return .{
            .failed = "create temp file: Not a directory (os error 20)",
        };
        try memory.put(where, bytes);
        return .ok;
    }

    fn remove(ctx: *anyopaque, arena: Allocator, path: []const u8) fs.Fs.Error!fs.Outcome(void) {
        const memory = of(ctx);
        const where = try normal(arena, path);
        const entry = memory.entries.get(where) orelse return .not_found;
        if (entry.directory) return .{ .failed = "Is a directory (os error 21)" };
        const removed = memory.entries.fetchOrderedRemove(where).?;
        memory.gpa.free(removed.key);
        memory.gpa.free(removed.value.bytes);
        return .ok;
    }

    /// A file's bytes, or null when no file has the path.
    pub fn file(memory: *const Memory, path: []const u8) ?[]const u8 {
        const entry = memory.entries.get(path) orelse return null;
        return if (entry.directory) null else entry.bytes;
    }
};

const Fixture = struct {
    memory: Memory,
    ws: workspace.Workspace,

    fn init(fixture: *Fixture) !void {
        fixture.* = .{
            .memory = try .init(testing.allocator),
            .ws = .init(testing.allocator, "/w"),
        };
    }

    fn deinit(fixture: *Fixture) void {
        fixture.ws.deinit();
        fixture.memory.deinit();
    }

    fn expect(
        fixture: *Fixture,
        name: []const u8,
        input: []const u8,
        text: []const u8,
        is_error: bool,
    ) !void {
        const result = try fixture.ws.run(fixture.memory.files(), name, input);
        defer testing.allocator.free(result.text);
        try testing.expectEqualStrings(text, result.text);
        try testing.expectEqual(is_error, result.is_error);
    }
};

fn rep(comptime n: u32, comptime byte: u8) *const [n]u8 {
    const repeated: [n]u8 = comptime @splat(byte);
    return &repeated;
}

test "memory: Read numbers lines and pages with offset and limit" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.memory.put("/w/a.txt", "one\ntwo\nthree\n");
    try f.expect("Read", "{\"file_path\":\"a.txt\"}", "1\tone\n2\ttwo\n3\tthree\n4\t", false);
    try f.expect("Read", "{\"file_path\":\"a.txt\",\"offset\":2,\"limit\":1}", "2\ttwo", false);
    try f.expect(
        "Read",
        "{\"file_path\":\"a.txt\",\"offset\":0,\"limit\":2}",
        "1\tone\n2\ttwo",
        false,
    );
    try f.expect(
        "Read",
        "{\"file_path\":\"a.txt\",\"offset\":10}",
        "<system-reminder>Warning: the file exists but is shorter than the provided offset " ++
            "(10). The file has 4 lines.</system-reminder>",
        false,
    );
    try f.memory.put("/w/empty.txt", "");
    try f.expect(
        "Read",
        "{\"file_path\":\"empty.txt\"}",
        "<system-reminder>Warning: the file exists but the contents are empty.</system-reminder>",
        false,
    );
    try f.memory.put("/w/crlf.txt", "r1\r\nr2\r\n");
    try f.expect("Read", "{\"file_path\":\"crlf.txt\"}", "1\tr1\n2\tr2\n3\t", false);
    try f.memory.put("/w/bom.txt", "\xef\xbb\xbfhi\n");
    try f.expect("Read", "{\"file_path\":\"bom.txt\"}", "1\thi\n2\t", false);
    try f.memory.put("/w/bad.txt", "ok\n\xff\n");
    try f.expect(
        "Read",
        "{\"file_path\":\"bad.txt\"}",
        "read: stream did not contain valid UTF-8",
        true,
    );
}

test "memory: Read of a missing file suggests a sibling, and a directory is refused" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.expect(
        "Read",
        "{\"file_path\":\"missing.txt\"}",
        "File does not exist. Note: your current working directory is /w.",
        true,
    );
    try f.memory.put("/w/a.txt", "x");
    try f.expect(
        "Read",
        "{\"file_path\":\"a.md\"}",
        "File does not exist. Note: your current working directory is /w. Did you mean a.txt?",
        true,
    );
    try f.memory.makeDirectory("/w/sub");
    try f.expect(
        "Read",
        "{\"file_path\":\"sub\"}",
        "EISDIR: illegal operation on a directory, read '/w/sub'",
        true,
    );
    try f.expect(
        "Edit",
        "{\"file_path\":\"nope.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}",
        "<tool_use_error>File does not exist. Note: your current working directory is " ++
            "/w.</tool_use_error>",
        true,
    );
}

test "memory: Read pages a large file across many small reads" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.memory.max_read = 4093;
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(testing.allocator);
    for (0..3000) |i| try big.print(testing.allocator, "L{d:0>4} {s}\n", .{ i, rep(54, 'x') });
    try f.memory.put("/w/big.txt", big.items);
    const result = try f.ws.run(f.memory.files(), "Read", "{\"file_path\":\"big.txt\"}");
    defer testing.allocator.free(result.text);
    try testing.expect(std.mem.startsWith(u8, result.text, "1\tL0000 xxx"));
    try testing.expect(
        std.mem.endsWith(
            u8,
            result.text,
            "\n1393\tL1392 " ++ rep(
                54,
                'x',
            ) ++ "\n<system-reminder>[Truncated: PARTIAL view \u{2014} big.txt: showing lines " ++
                "1-1393 of 3001 total (45750 tokens, cap 25000). Call Read with offset=1394 " ++
                "limit=1393 for the next page, or Grep to find a specific section. Do NOT " ++
                "answer from this page alone if the answer may be further in the " ++
                "file.]</system-reminder>",
        ),
    );
    try f.expect(
        "Read",
        "{\"file_path\":\"big.txt\",\"offset\":5}",
        "File content (45689 tokens) exceeds maximum allowed tokens (25000). Use offset and " ++
            "limit parameters to read specific portions of the file, or search for specific " ++
            "content instead of reading the whole file.",
        true,
    );
    // A truncated view is not a read: Write after the same Read of big.txt.
    try f.expect(
        "Write",
        "{\"file_path\":\"big.txt\",\"content\":\"w\"}",
        "<tool_use_error>File has not been read yet. Read it first before writing to " ++
            "it.</tool_use_error>",
        true,
    );
}

test "memory: Write then Read, and Write into new directories" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.expect(
        "Write",
        "{\"file_path\":\"a.txt\",\"content\":\"one\\ntwo\\nthree\\n\"}",
        "File created successfully at: a.txt (file state is current in your context \u{2014} no " ++
            "need to Read it back)",
        false,
    );
    try f.expect("Read", "{\"file_path\":\"a.txt\"}", "1\tone\n2\ttwo\n3\tthree\n4\t", false);
    try f.expect(
        "Write",
        "{\"file_path\":\"a.txt\",\"content\":\"new\"}",
        "The file a.txt has been updated successfully. (file state is current in your context " ++
            "\u{2014} no need to Read it back)",
        false,
    );
    try f.expect("Read", "{\"file_path\":\"a.txt\"}", "1\tnew", false);
    try f.expect(
        "Write",
        "{\"file_path\":\"deep/er/d.txt\",\"content\":\"d\"}",
        "File created successfully at: deep/er/d.txt (file state is current in your context " ++
            "\u{2014} no need to Read it back)",
        false,
    );
    try testing.expectEqualStrings("d", f.memory.entries.get("/w/deep/er/d.txt").?.bytes);
    try f.memory.makeDirectory("/w/sub");
    try f.expect(
        "Write",
        "{\"file_path\":\"sub\",\"content\":\"x\"}",
        "<tool_use_error>sub is a directory, not a file. To create a file inside it, include " ++
            "the file name in file_path.</tool_use_error>",
        true,
    );
}

test "memory: Edit replaces one match and reports what the model knows" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.memory.put("/w/a.txt", "one\ntwo\nthree\n");
    try f.expect("Read", "{\"file_path\":\"a.txt\"}", "1\tone\n2\ttwo\n3\tthree\n4\t", false);
    try f.expect(
        "Edit",
        "{\"file_path\":\"a.txt\",\"old_string\":\"two\",\"new_string\":\"TWO\"}",
        "The file a.txt has been updated successfully. (file state is current in your context " ++
            "\u{2014} no need to Read it back)",
        false,
    );
    try f.expect("Read", "{\"file_path\":\"a.txt\",\"offset\":2,\"limit\":1}", "2\tTWO", false);
    try f.expect(
        "Edit",
        "{\"file_path\":\"a.txt\",\"old_string\":\"one\",\"new_string\":\"ONE\"}",
        "The file a.txt has been updated successfully.",
        false,
    );
    try testing.expectEqualStrings("ONE\nTWO\nthree\n", f.memory.entries.get("/w/a.txt").?.bytes);
    try f.expect(
        "Edit",
        "{\"file_path\":\"c.txt\",\"old_string\":\"\",\"new_string\":\"created\"}",
        "The file c.txt has been updated successfully. (file state is current in your context " ++
            "\u{2014} no need to Read it back)",
        false,
    );
    try f.expect(
        "Edit",
        "{\"file_path\":\"c.txt\",\"old_string\":\"\",\"new_string\":\"again\"}",
        "<tool_use_error>Cannot create new file - file already exists.</tool_use_error>",
        true,
    );
    try f.expect(
        "Edit",
        "{\"file_path\":\"c.txt\",\"old_string\":\"created\",\"new_string\":\"created\"}",
        "<tool_use_error>No changes to make: old_string and new_string are exactly the " ++
            "same.</tool_use_error>",
        true,
    );
    try f.memory.put("/w/b.txt", "x x x");
    try f.expect(
        "Edit",
        "{\"file_path\":\"b.txt\",\"old_string\":\"x\",\"new_string\":\"y\"}",
        "<tool_use_error>Found 3 matches of the string to replace, but replace_all is false. To " ++
            "replace all occurrences, set replace_all to true. To replace only one occurrence, " ++
            "please provide more context to uniquely identify the instance.\nString: " ++
            "x</tool_use_error>",
        true,
    );
    try f.expect(
        "Edit",
        "{\"file_path\":\"b.txt\",\"old_string\":\"zzz\",\"new_string\":\"y\"}",
        "<tool_use_error>String to replace not found in file.\nString: zzz</tool_use_error>",
        true,
    );
}

test "memory: a file modified since it was read" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Read crlf.txt, another program appends a line, then Edit applies with a note.
    try f.memory.put("/w/crlf.txt", "r1\r\nr2\r\n");
    try f.expect("Read", "{\"file_path\":\"crlf.txt\"}", "1\tr1\n2\tr2\n3\t", false);
    try f.memory.put("/w/crlf.txt", "r1\r\nr2\r\nr3\n");
    try f.expect(
        "Edit",
        "{\"file_path\":\"crlf.txt\",\"old_string\":\"r1\",\"new_string\":\"R1\"}",
        "The file crlf.txt has been updated successfully. (note: the file had been modified on " ++
            "disk since you last read it \u{2014} the edit applied cleanly, but the file " ++
            "contains other changes not in your context. Read it before edits that depend on " ++
            "surrounding content.)",
        false,
    );
    // Read empty.txt, another program writes it, then Write and a failing Edit refuse.
    try f.memory.put("/w/empty.txt", "");
    try f.expect(
        "Read",
        "{\"file_path\":\"empty.txt\"}",
        "<system-reminder>Warning: the file exists but the contents are empty.</system-reminder>",
        false,
    );
    try f.memory.put("/w/empty.txt", "more\n");
    const modified = "<tool_use_error>File has been modified since read, either by the user or " ++
        "by a linter. Read it again before attempting to write it.</tool_use_error>";
    try f.expect("Write", "{\"file_path\":\"empty.txt\",\"content\":\"w\"}", modified, true);
    try f.expect(
        "Edit",
        "{\"file_path\":\"empty.txt\",\"old_string\":\"zz\",\"new_string\":\"y\"}",
        modified,
        true,
    );
    try testing.expectEqualStrings("more\n", f.memory.entries.get("/w/empty.txt").?.bytes);
}

test "memory: Bash plans and results need no process" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const files = f.memory.files();
    // Each task id letter is a random byte mod 36: 0 % 36, 1, 35, 36 % 36, 37 % 36,
    // 255 % 36 = 3, 100 % 36 = 28, 200 % 36 = 20.
    const facts: workspace.TaskFacts = .{
        .call_id = "toolu_1",
        .temp_dir = "/tmp/",
        .session = "s1",
        .random = .{ 0, 1, 35, 36, 37, 255, 100, 200 },
    };
    var prepared = try f.ws.prepareBash(
        files,
        "{\"command\":\"echo it's\",\"timeout\":1000}",
        facts,
    );
    try testing.expect(prepared == .plan);
    const plan = &prepared.plan;
    defer plan.deinit();
    // The task file and the cwd marker under the temporary directory.
    try testing.expectEqualStrings("/tmp/zeptos/s1/tasks/b01z013sk.output", plan.output);
    try testing.expectEqualStrings("/tmp/zeptos-s1-b01z013sk-cwd", plan.marker);
    try testing.expectEqualStrings(
        "eval 'echo it'\\''s' < /dev/null 2>&1 && pwd -P >| '/tmp/zeptos-s1-b01z013sk-cwd'",
        plan.script,
    );
    try testing.expectEqualStrings("/w", plan.cwd);
    try testing.expectEqual(1000, plan.timeout_ms);
    // An id in use is drawn again, here by the host.
    try testing.expect(try f.ws.prepareBash(files, "{\"command\":\"pwd\"}", facts) == .retry);
    const done = try f.ws.finishBash(
        files,
        plan,
        .{
            .ran = .{
                .stdout = "it's\n",
                .stderr = "",
                .status = .{ .exited = 0 },
                .timed_out = false,
                .capped = false,
                .stdout_cut = false,
                .stderr_cut = false,
                .cwd = "/w/sub\n",
            },
        },
    );
    defer testing.allocator.free(done.text);
    try testing.expectEqualStrings("it's", done.text);
    try testing.expect(!done.keep_output);
    try f.memory.makeDirectory("/w/sub");
    var next = try f.ws.prepareBash(
        files,
        "{\"command\":\"pwd\"}",
        .{ .call_id = "toolu_2", .temp_dir = "/tmp", .session = "s1", .random = @splat(2) },
    );
    defer next.plan.deinit();
    try testing.expectEqualStrings("/w/sub", next.plan.cwd);
    // A timed out command shows the head of its task file.
    try f.memory.put(next.plan.output, "so far\n");
    const timed = try f.ws.finishBash(
        files,
        &next.plan,
        .{
            .ran = .{
                .stdout = "",
                .stderr = "",
                .status = .{ .signal = 9 },
                .timed_out = true,
                .capped = false,
                .stdout_cut = false,
                .stderr_cut = false,
                .cwd = null,
            },
        },
    );
    defer testing.allocator.free(timed.text);
    try testing.expectEqualStrings(
        "Exit code 143\nCommand timed out after 2m 0s\nso far",
        timed.text,
    );
    try testing.expect(!timed.keep_output);
    const reply = try f.ws.prepareBash(
        files,
        "{\"command\":\"   \"}",
        .{ .call_id = "toolu_3", .temp_dir = "/tmp", .session = "s1", .random = @splat(3) },
    );
    defer testing.allocator.free(reply.reply.text);
    try testing.expectEqualStrings(
        "command must be nonblank and at most 1048576 bytes",
        reply.reply.text,
    );
}

test "memory: a cut command keeps its task file only when the file exists" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const files = f.memory.files();
    var prepared = try f.ws.prepareBash(
        files,
        "{\"command\":\"seq 1 20000\"}",
        .{ .call_id = "toolu_1", .temp_dir = "/tmp", .session = "local", .random = @splat(1) },
    );
    defer prepared.plan.deinit();
    const plan = &prepared.plan;
    const ran: workspace.ShellOutput = .{
        .stdout = "one\ntwo\n",
        .stderr = "",
        .status = .{ .exited = 0 },
        .timed_out = false,
        .capped = false,
        .stdout_cut = true,
        .stderr_cut = false,
        .cwd = null,
    };
    // The size is the file's, 1536 bytes is 1.5KB.
    try f.memory.put(plan.output, rep(1536, 'x'));
    const kept = try f.ws.finishBash(files, plan, .{ .ran = ran });
    defer testing.allocator.free(kept.text);
    try testing.expectEqualStrings(
        "<persisted-output>\nOutput too large (1.5KB). Full output saved to: " ++
            "/tmp/zeptos/local/tasks/b11111111.output\n\nPreview (first " ++
            "2KB):\none\ntwo\n</persisted-output>",
        kept.text,
    );
    try testing.expect(kept.keep_output and !kept.is_error);
    // A failed cut command shows its output as it is, and the file stays.
    var failed_ran = ran;
    failed_ran.status = .{ .exited = 2 };
    const failed = try f.ws.finishBash(files, plan, .{ .ran = failed_ran });
    defer testing.allocator.free(failed.text);
    try testing.expectEqualStrings("Exit code 2\none\ntwo", failed.text);
    try testing.expect(failed.keep_output and failed.is_error);
    // Without a file nothing is kept, and the cut notice says so.
    const removed = f.memory.entries.fetchOrderedRemove(plan.output).?;
    testing.allocator.free(removed.key);
    testing.allocator.free(removed.value.bytes);
    const lost = try f.ws.finishBash(files, plan, .{ .ran = ran });
    defer testing.allocator.free(lost.text);
    try testing.expectEqualStrings(
        "one\ntwo\n[stdout cut after its first 8 bytes: " ++ workspace.cut_rest ++ "]",
        lost.text,
    );
    try testing.expect(!lost.keep_output);
    // A command stopped at the file cap is an executor error.
    var capped_ran = ran;
    capped_ran.capped = true;
    const capped = try f.ws.finishBash(files, plan, .{ .ran = capped_ran });
    defer testing.allocator.free(capped.text);
    try testing.expectEqualStrings(
        "command executor: Command killed: output file exceeded 5GB",
        capped.text,
    );
    try testing.expect(!capped.keep_output and capped.is_error);
}

test "memory: the child environment drops secrets and normalizes the terminal" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const env = try workspace.childEnvironment(
        arena_state.allocator(),
        &.{ "PATH", "MY_SECRET_TOKEN", "TERM", "api_key" },
        &.{ "/bin", "x", "xterm", "y" },
    );
    try testing.expectEqual(env.names.len, env.values.len);
    try testing.expectEqualStrings("PATH", env.names[0]);
    try testing.expectEqualStrings("TERM", env.names[1]);
    try testing.expectEqualStrings("dumb", env.values[1]);
    for (env.names) |name| try testing.expect(
        !std.mem.eql(u8, name, "MY_SECRET_TOKEN") and !std.mem.eql(u8, name, "api_key"),
    );
    try testing.expectEqualStrings("SHELL", env.names[env.names.len - 1]);
    try testing.expectEqualStrings("/bin/bash", env.values[env.values.len - 1]);
}

/// Tool names for `fuzzTools`, those of each harness, and one no harness has.
const fuzz_names = [_][]const u8{
    "Read",      "Write",      "Edit",       "Bash",       "TaskStop", "read_file",
    "edit_file", "write_file", "glob_files", "grep_files", "shell",    "exec_command",
    "NoTool",
};

/// The keys the tools read, and one that none reads.
const fuzz_keys = [_][]const u8{
    "file_path",         "path",        "old_string",       "new_string",
    "content",           "replace_all", "offset",           "limit",
    "pages",             "pattern",     "command",          "timeout",
    "run_in_background", "description", "task_id",          "shell_id",
    "action",            "cwd",         "cmd",              "workdir",
    "max_output_tokens", "start_line",  "line_count",       "edits",
    "include",           "output_mode", "case_insensitive", "allow_large",
    "literal",           "context",     "max_results",      "other",
};

const fuzz_values = [_][]const u8{
    "\"a.txt\"",                                                                                   "\"sub\"",                                                                                  "\"sub/b.txt\"", "\"new/c.txt\"",
    "\"../../x\"",                                                                                 "\"/w/a.txt\"",                                                                             "\"/\"",         "\"\"",
    "\"a\\u0000b\"",                                                                               "\"bad.txt\"",                                                                              "\"one\"",       "\"\\n\"",
    "\"\\ud83d\\ude00\"",                                                                          "\"**/*.txt\"",                                                                             "\"[a\"",        "\"{a,b\"",
    "\"(\"",                                                                                       "\"run\"",                                                                                  "true",          "false",
    "null",                                                                                        "0",                                                                                        "2",             "-1",
    "1.5",                                                                                         "18446744073709551615",                                                                     "1e400",         "9007199254740993",
    "[]",                                                                                          "{}",                                                                                       "[{}]",          "\"sleep 5; true\"",
    "\"tail -f x &\"",                                                                             "\"1-2\"",                                                                                  "\"content\"",   "\"b12345678\"",
    "[{\"old_string\":\"one\",\"new_string\":\"1\"},{\"old_string\":\"zz\",\"new_string\":\"\"}]", "\"apply_patch <<'EOF'\\n*** Begin Patch\\n*** Delete File: a.txt\\n*** End Patch\\nEOF\"",
};

test "fuzz: a tool call with any input answers in UTF-8, and one that fails changes no file" {
    // Fuzzed with `zig build fuzz --fuzz`. Without it, the corpus runs once: one call of each tool
    // that works, a patch in front of a command, and one input of the wrong shape for each.
    try testing.fuzz({}, fuzzTools, .{ .corpus = &.{
        fuzzEntry(&.{ 3, 0, 1, 0, 0, 1, 2, 0, 0, 4, 10, 2, 3, 0, 0, 2, 10, 3, 11 }),
        fuzzEntry(&.{ 2, 6, 2, 1, 0, 23, 36, 9, 2, 9, 10, 25, 34 }),
        fuzzEntry(&.{ 2, 8, 1, 9, 13, 11, 1, 18, 37 }),
        fuzzEntry(&.{ 2, 7, 2, 1, 3, 4, 12, 5, 3, 1, 9, 6, 22, 7, 25 }),
        fuzzEntry(&.{ 4, 3, 1, 10, 31, 4, 1, 14, 35, 10, 2, 16, 17, 10, 32, 12, 0 }),
        fuzzEntry(&.{ 1, 6, 4, 1, 9, 2, 11, 12, 23, 3, 12 }),
        fuzzEntry(&.{ 4, 0, 1, 0, 28, 1, 1, 4, 22, 2, 1, 2, 20, 3, 1, 10, 29 }),
    } });
}

/// A corpus entry as `fuzzTools` reads it: the count of calls, then the tool, the count of
/// fields, and each field's key and value for each call.
fn fuzzEntry(comptime numbers: []const u8) []const u8 {
    const entry = comptime blk: {
        var bytes: []const u8 = "";
        for (numbers) |n| bytes = bytes ++ std.mem.toBytes(std.mem.nativeToLittle(u64, n));
        break :blk bytes[0..bytes.len].*;
    };
    return &entry;
}

fn fuzzTools(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.memory.max_read = 64;
    try f.memory.put("/w/a.txt", "one\ntwo\r\none\n");
    try f.memory.put("/w/bad.txt", "ok\n\xff\n");
    try f.memory.makeDirectory("/w/sub");
    try f.memory.put("/w/sub/b.txt", "\u{1f600} one");

    const calls = smith.valueRangeAtMost(u8, 0, 4);
    for (0..calls) |_| {
        const name = fuzz_names[smith.valueRangeLessThan(u8, 0, fuzz_names.len)];
        var input: std.ArrayList(u8) = .empty;
        try input.append(arena, '{');
        const fields = smith.valueRangeAtMost(u8, 0, 5);
        for (0..fields) |i| {
            const key = fuzz_keys[smith.valueRangeLessThan(u8, 0, fuzz_keys.len)];
            const value = fuzz_values[smith.valueRangeLessThan(u8, 0, fuzz_values.len)];
            const comma = if (i == 0) "" else ",";
            try input.print(arena, "{s}\"{s}\":{s}", .{ comma, key, value });
        }
        try input.append(arena, '}');

        const before = try snapshot(arena, &f.memory);
        const result = try runTool(arena, &f, name, input.items);
        try testing.expect(std.unicode.utf8ValidateSlice(result.text));
        try testing.expect(result.text.len > 0 or !result.is_error);
        const writes = [_][]const u8{ "Write", "Edit", "write_file", "edit_file", "exec_command" };
        const may_write = for (writes) |tool| {
            if (std.mem.eql(u8, tool, name)) break true;
        } else false;
        if (may_write and !result.is_error) continue;
        try testing.expectEqualStrings(before, try snapshot(arena, &f.memory));
    }
}

/// One call as its harness's host makes it, where a command that would run answers its script.
fn runTool(
    arena: Allocator,
    f: *Fixture,
    name: []const u8,
    input: []const u8,
) !workspace.Workspace.Result {
    const files = f.memory.files();
    if (std.mem.eql(u8, name, "Bash")) {
        const facts: workspace.TaskFacts = .{
            .random = @splat(7),
            .temp_dir = "/tmp",
            .session = "s",
            .call_id = "c",
        };
        var prepared = try f.ws.prepareBash(files, input, facts);
        switch (prepared) {
            .reply => |reply| return keep(arena, reply),
            .retry => return error.TaskKept,
            .plan => |*plan| {
                defer plan.deinit();
                return .{ .text = try arena.dupe(u8, plan.script), .is_error = false };
            },
        }
    }
    if (std.mem.eql(u8, name, "TaskStop")) {
        const stop = try f.ws.prepareTaskStop(files, input);
        // No task runs, so every stop is refused.
        return keep(arena, stop.reply);
    }
    if (std.mem.eql(u8, name, "shell")) {
        return switch (try workspace.generic.prepareShell(testing.allocator, arena, "/w", input)) {
            .reply => |reply| keep(arena, reply),
            .run => |run| .{ .text = try arena.dupe(u8, run.script), .is_error = false },
        };
    }
    if (std.mem.eql(u8, name, "exec_command")) {
        const codex = workspace.codex;
        return switch (try codex.prepare(testing.allocator, arena, files, "/w", name, input)) {
            .reply => |reply| keep(arena, reply),
            .command => |command| .{
                .text = try arena.dupe(u8, command.script),
                .is_error = false,
            },
        };
    }
    if (std.mem.find(u8, name, "_") != null) {
        return keep(arena, try workspace.generic.run(testing.allocator, files, "/w", name, input));
    }
    return keep(arena, try f.ws.run(files, name, input));
}

/// `result` with its text in `arena`.
fn keep(arena: Allocator, result: workspace.Workspace.Result) !workspace.Workspace.Result {
    defer testing.allocator.free(result.text);
    return .{ .text = try arena.dupe(u8, result.text), .is_error = result.is_error };
}

/// Every path and its bytes.
fn snapshot(arena: Allocator, memory: *const Memory) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (memory.entries.keys(), memory.entries.values()) |key, entry| {
        try out.print(arena, "{s}\n{s}\n", .{ key, entry.bytes });
    }
    return out.items;
}
