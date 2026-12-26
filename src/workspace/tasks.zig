//! The texts and rules of the Bash tasks: task ids, the started message, the
//! `<task-notification>` of a finished task with its ending, the exit line a task file ends with,
//! interactive prompt detection and the stall notice, the TaskStop texts, and `<persisted-output>`.
//! Every function is
//! pure: the host reads the task file and the memory events and passes in what it read.
//!
//! The texts serve the direct catalog run headless, where every background task ends in a notice.
//! `workspace.sizeText` is shared with Read.
//!
//! Design choices:
//! - `prompting` lowercases ASCII only and counts every non-ASCII character beside a phrase as
//!   alphanumeric, with no Unicode case or classes. The phrases are ASCII, so only a phrase that
//!   touches a non-ASCII character can be judged otherwise.
//! - The tasks one workspace tracks are bounded by `max_tasks`.
//! - The cwd marker of a command moved to the background is deleted when the task ends.
//!
//! The expected strings in the tests come from the reviewed goldens under `tests/golden`, or from
//! a hand computation written beside them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const workspace = @import("workspace.zig");

/// The limit of `run_in_background` without `timeout`.
pub const default_background_timeout_ms: u64 = 600_000;
/// A larger background `timeout` is clamped to this.
pub const max_background_timeout_ms: u64 = 7_200_000;
/// A foreground command moved to the background runs this much longer.
pub const moved_limit_ms: u64 = 600_000;
/// A task file stops growing here and its command is stopped.
pub const output_cap_bytes: u64 = 5 * 1024 * 1024 * 1024;
/// Written in place of the chunk that passes the cap.
pub const output_cap_marker = " [output truncated: exceeded 5GB disk cap] ";
/// The executor error of a command stopped at `output_cap_bytes`.
pub const output_cap_error = "Command killed: output file exceeded 5GB";
/// How often a background task file is checked for growth.
pub const stall_poll_ms: u64 = 5_000;
/// A file quiet this long has its tail checked for a prompt.
pub const stall_silence_ms: u64 = 45_000;
/// The end of a task file read for an ending or a stall.
pub const tail_bytes: u64 = 1024;
/// The UTF-16 units of a persisted preview.
const preview_units: u32 = 2_000;
/// The characters of a task id after its `b`.
const task_id_alphabet = "0123456789abcdefghijklmnopqrstuvwxyz";
/// A shell reports a command ended by signal n as 128 + n.
const shell_signal_status: i32 = 128;
/// The note of a task the background limit stopped.
const deadline_note = "If the work in progress still needs it, start it again with " ++
    "`run_in_background` and a longer `timeout`. If it already had the longest `timeout` " ++
    "allowed, do not restart it. Either way, report that it was stopped.";
/// TaskStop without a task id, an error.
pub const missing_task_id = "<tool_use_error>Missing required parameter: task_id</tool_use_error>";

/// How a task ended. An expired or capped run has no exit code.
pub const End = union(enum) {
    /// The command exited with this status, 128 + n for signal n.
    exited: i32,
    /// The executor failed, so the exit code is unknown.
    failed,
    /// The background limit stopped it.
    expired,
    /// The output file reached `output_cap_bytes`.
    capped,
    /// TaskStop or the turn end stopped it. No notice follows.
    stopped,
};

/// What a notice names about its task.
pub const Task = struct {
    id: []const u8,
    /// The tool_use id of the Bash call.
    call_id: ?[]const u8,
    /// The task file, null when it could not be created.
    output: ?[]const u8,
    /// The description, or else the command after wrapping.
    label: []const u8,
};

/// The oom_kill counts of the memory group, null where unreadable.
pub const Memory = struct {
    /// Read when the task started.
    before: ?u64 = null,
    /// Read when it ended.
    after: ?u64 = null,
};

/// The task file as the host read it when the task ended.
pub const Output = struct {
    /// The file length in bytes, exit line included.
    len: u64,
    /// The last `min(len, tail_bytes)` bytes of the file.
    tail: []const u8,
};

/// The tasks one workspace tracks at once. When
/// the table is full, a new task takes the place of the oldest background task whose end was
/// reported, and with none of those Bash refuses the call.
pub const max_tasks: u32 = 32;

/// A task in the table. A foreground task has no `background` part.
pub const Entry = struct {
    id: [9]u8,
    background: ?*Background = null,
};

/// What a background task's notice needs, allocated in `arena`
/// with the struct itself.
pub const Background = struct {
    arena: std.heap.ArenaAllocator,
    task: Task,
    /// The command after wrapping, which TaskStop names.
    command: []const u8,
    /// The cwd marker of a command moved to the background, deleted when the task ends, since
    /// nothing reads it after the move.
    marker: ?[]const u8,
    end: ?End = null,
    /// The end was reported, as a notice or, for a stopped task, as nothing.
    reported: bool = false,
};

/// The tasks a workspace tracks, oldest first. A foreground task is tracked from its plan until
/// the plan is freed. A background task stays until the table needs its place. A new id is
/// checked against these.
pub const Table = struct {
    entries: [max_tasks]Entry = undefined,
    len: u32 = 0,

    pub fn deinit(table: *Table) void {
        for (table.entries[0..table.len]) |entry| if (entry.background) |b| free(b);
        table.* = undefined;
    }

    pub fn contains(table: *const Table, id: [9]u8) bool {
        return table.index(id) != null;
    }

    /// The background part of task `id`, null for a foreground or unknown task.
    pub fn background(table: *const Table, id: [9]u8) ?*Background {
        const at = table.index(id) orelse return null;
        return table.entries[at].background;
    }

    /// Tracks a new foreground task, in place of the oldest reported background task when the
    /// table is full.
    pub fn add(table: *Table, id: [9]u8) error{Full}!void {
        assert(!table.contains(id));
        if (table.len == max_tasks) {
            const oldest = for (table.entries[0..table.len], 0..) |entry, i| {
                const b = entry.background orelse continue;
                if (b.reported) break i;
            } else return error.Full;
            // The table holds at most `max_tasks` entries.
            table.removeAt(@intCast(oldest));
        }
        assert(table.len < max_tasks);
        table.entries[table.len] = .{ .id = id };
        table.len += 1;
    }

    /// Forgets task `id` if it is still a foreground task.
    pub fn removeForeground(table: *Table, id: [9]u8) void {
        const at = table.index(id) orelse return;
        if (table.entries[at].background == null) table.removeAt(at);
    }

    /// Whether a background task is running or its end is not reported yet.
    pub fn busy(table: *const Table) bool {
        for (table.entries[0..table.len]) |entry| {
            const b = entry.background orelse continue;
            if (!b.reported) return true;
        }
        return false;
    }

    fn index(table: *const Table, id: [9]u8) ?u32 {
        assert(table.len <= max_tasks);
        for (table.entries[0..table.len], 0..) |entry, i| if (std.mem.eql(
            u8,
            &entry.id,
            &id,
        )) return @intCast(i);
        return null;
    }

    fn removeAt(table: *Table, at: u32) void {
        assert(table.len <= max_tasks);
        assert(at < table.len);
        if (table.entries[at].background) |b| free(b);
        @memmove(table.entries[at .. table.len - 1], table.entries[at + 1 .. table.len]);
        table.len -= 1;
    }

    /// The arena holds `b` itself, so it is copied out before it is freed.
    fn free(b: *Background) void {
        var arena = b.arena;
        arena.deinit();
    }
};

/// Joins text parts. The texts here are built with it rather than `print`, since each format
/// string compiles its own formatter into the workspace wasm that JavaScript hosts load.
fn join(arena: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    return std.mem.concat(arena, u8, parts);
}

/// A whole number in decimal, for `join`.
pub fn decimal(arena: Allocator, value: u64) Allocator.Error![]const u8 {
    return arena.print("{d}", .{value});
}

/// A shell status in decimal, for `join`.
fn signed(arena: Allocator, value: i32) Allocator.Error![]const u8 {
    const digits = try decimal(arena, @abs(value));
    return if (value < 0) join(arena, &.{ "-", digits }) else digits;
}

/// A task id: `b` and one alphabet character per random byte.
pub fn taskId(bytes: [8]u8) [9]u8 {
    var id: [9]u8 = undefined;
    id[0] = 'b';
    for (bytes, id[1..]) |byte, *c| c.* = task_id_alphabet[byte % task_id_alphabet.len];
    return id;
}

pub const Start = struct {
    id: []const u8,
    output: ?[]const u8,
    /// The foreground `timeout` of a command moved to the background, null for `run_in_background`.
    moved_after_ms: ?u64 = null,
    /// The `timeout` a `run_in_background` call asked for, before clamping.
    requested_ms: ?u64 = null,
};

/// The answer of a call that started a background task or moved one there, plus the over-maximum
/// sentence for `run_in_background`.
pub fn started(arena: Allocator, start: Start) Allocator.Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    const written = if (start.output) |path| try join(
        arena,
        &.{ " Output is being written to: ", path, "." },
    ) else "";
    if (start.moved_after_ms) |timeout_ms| {
        // The seconds round half away from zero, at least 1. For whole milliseconds that is
        // adding 500 before dividing, with no float code in the workspace wasm.
        const seconds: u64 = @max(1, (timeout_ms + 500) / 1000);
        try text.appendSlice(
            arena,
            try join(
                arena,
                &.{
                    "Command did not complete within its ",
                    try decimal(arena, seconds),
                    "s timeout and was moved to the background (ID: ",
                    start.id,
                    ").",
                    written,
                },
            ),
        );
    } else {
        try text.appendSlice(
            arena,
            try join(
                arena,
                &.{ "Command running in background with ID: ", start.id, ".", written },
            ),
        );
    }
    try text.appendSlice(arena, " You will be notified when it completes.");
    if (start.moved_after_ms != null)
        try text.appendSlice(
            arena,
            try join(
                arena,
                &.{
                    " If it is still running after ",
                    try wholeDuration(arena, moved_limit_ms),
                    " in the background, it will be stopped and you will be notified.",
                },
            ),
        );
    if (start.output != null) try text.appendSlice(
        arena,
        " To check interim output, use Read on that file path.",
    );
    if (start.requested_ms) |requested| if (requested > max_background_timeout_ms)
        try text.appendSlice(
            arena,
            try join(
                arena,
                &.{
                    " The call asked for a timeout of ",
                    try decimal(arena, requested),
                    " ms, more than the maximum of ",
                    std.fmt.comptimePrint("{d}", .{max_background_timeout_ms}),
                    " ms, so the command had the maximum.",
                },
            ),
        );
    return text.items;
}

/// A `<task-notification>`. A tag with no value is left out.
pub fn notification(
    arena: Allocator,
    task: Task,
    state: ?[]const u8,
    summary: []const u8,
    body: []const u8,
    trailing: []const u8,
) Allocator.Error![]const u8 {
    var label = try std.mem.replaceOwned(u8, arena, task.label, "&", "&amp;");
    label = try std.mem.replaceOwned(u8, arena, label, "<", "&lt;");
    label = try std.mem.replaceOwned(u8, arena, label, ">", "&gt;");
    const full_summary = try join(arena, &.{ "Background command \"", label, "\" ", summary });
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "<task-notification>");
    const tags = [_]struct { []const u8, ?[]const u8 }{
        .{ "task-id", task.id },
        .{ "tool-use-id", task.call_id },
        .{ "output-file", task.output },
        .{ "status", state },
        .{ "summary", full_summary },
    };
    for (tags) |tag| {
        const value = tag[1] orelse continue;
        if (value.len == 0) continue;
        try text.appendSlice(
            arena,
            try join(arena, &.{ "\n<", tag[0], ">", value, "</", tag[0], ">" }),
        );
    }
    try text.appendSlice(arena, body);
    try text.appendSlice(arena, "\n</task-notification>");
    try text.appendSlice(arena, trailing);
    return text.items;
}

/// The notice of a task that ended, with `ending` already computed. A stopped task gets no
/// notice.
pub fn completion(
    arena: Allocator,
    task: Task,
    end: End,
    ending_text: []const u8,
) Allocator.Error![]const u8 {
    assert(end != .stopped);
    return switch (end) {
        .expired => notification(
            arena,
            task,
            "killed",
            "was stopped after reaching its background time limit",
            "\n<note>" ++ deadline_note ++ "</note>",
            ending_text,
        ),
        .capped => notification(arena, task, "killed", "was stopped", "", ending_text),
        .exited => |code| if (code == 0)
            notification(arena, task, "completed", "completed (exit code 0)", "", ending_text)
        else if (signalName(code)) |signal|
            notification(
                arena,
                task,
                "failed",
                try join(
                    arena,
                    &.{
                        "failed with exit code ",
                        try signed(arena, code),
                        ", a shell's status for a command that ",
                        signal,
                        " ended",
                    },
                ),
                "",
                ending_text,
            )
        else
            notification(
                arena,
                task,
                "failed",
                try join(arena, &.{ "failed with exit code ", try signed(arena, code) }),
                "",
                ending_text,
            ),
        .failed => notification(arena, task, "failed", "failed", "", ending_text),
        .stopped => unreachable,
    };
}

/// The notice of a background task whose file stayed quiet for
/// `stall_silence_ms` and whose `tail` ends in a prompt (`prompting`). It has no `<status>` tag,
/// and the task's completion notice still follows.
pub fn stall(arena: Allocator, task: Task, tail: []const u8) Allocator.Error![]const u8 {
    const trailing = try join(
        arena,
        &.{
            "\nLast output:\n",
            workspace.rustTrimEnd(tail),
            "\n\nThe command is likely blocked on an interactive prompt. Stop this task and " ++
                "re-run with piped input (e.g., `echo y | command`) or a non-interactive flag " ++
                "if one exists.",
        },
    );
    return notification(
        arena,
        task,
        null,
        "appears to be waiting for interactive input",
        "",
        trailing,
    );
}

/// The exit line a task file ends with.
pub fn exitLine(arena: Allocator, end: End) Allocator.Error![]const u8 {
    return switch (end) {
        .exited => |code| join(arena, &.{ "\n[exited with code ", try signed(arena, code), "]\n" }),
        .failed => "\n[exited with code unknown]\n",
        .expired, .capped, .stopped => "\n[killed]\n",
    };
}

/// A task's status, with null for a task still running.
pub fn status(end: ?End) []const u8 {
    const e = end orelse return "running";
    return switch (e) {
        .expired, .capped, .stopped => "killed",
        .exited => |code| if (code == 0) "completed" else "failed",
        .failed => "failed",
    };
}

/// The signal a shell status of 128 + n names.
pub fn signalName(code: i32) ?[]const u8 {
    if (code < shell_signal_status) return null;
    return switch (code - shell_signal_status) {
        1 => "SIGHUP",
        2 => "SIGINT",
        3 => "SIGQUIT",
        4 => "SIGILL",
        6 => "SIGABRT",
        8 => "SIGFPE",
        9 => "SIGKILL",
        11 => "SIGSEGV",
        13 => "SIGPIPE",
        14 => "SIGALRM",
        15 => "SIGTERM",
        else => null,
    };
}

/// The ending of a notice: the memory note, then the end of the output file. `output`
/// is null when the task has no file or the host could not read it.
pub fn ending(
    arena: Allocator,
    end: End,
    memory: Memory,
    output: ?Output,
) Allocator.Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    const sigkill = switch (end) {
        .exited => |code| if (signalName(code)) |name| std.mem.eql(u8, name, "SIGKILL") else false,
        else => false,
    };
    const kills = if (memory.before) |before| if (memory.after) |after| if (after > before) .{
        before,
        after,
    } else null else null else null;
    if (kills) |k| {
        // The memory group's kill count grew while the command ran.
        try text.appendSlice(
            arena,
            try join(
                arena,
                &.{
                    "\nThe kernel killed ",
                    try decimal(arena, k[1] - k[0]),
                    " process(es) in this machine's memory group for lack of memory while the " ++
                        "command ran: oom_kill in memory.events went from ",
                    try decimal(arena, k[0]),
                    " to ",
                    try decimal(arena, k[1]),
                    ".",
                },
            ),
        );
    } else if (sigkill and memory.before == null) {
        // A SIGKILL with unreadable memory events may be the kernel's.
        try text.appendSlice(
            arena,
            "\nThe kernel also sends SIGKILL to a process when memory runs out; this machine's " ++
                "memory events cannot be read, so whether that happened here is a guess.",
        );
    }
    const file = output orelse return text.items;
    assert(file.tail.len == @min(file.len, tail_bytes));
    // The tail without escapes, and without the exit line.
    var tail = try withoutEscapes(arena, try workspace.lossy(arena, file.tail));
    const closing = try exitLine(arena, end);
    var size = file.len;
    if (std.mem.endsWith(u8, tail, closing)) {
        tail = tail[0 .. tail.len - closing.len];
        size = file.len -| closing.len;
    }
    // The cut is measured on the whole file, exit line included.
    const cut = file.len > tail_bytes;
    const lines = if (cut) if (std.mem.findScalar(
        u8,
        tail,
        '\n',
    )) |at| tail[at + 1 ..] else tail else tail;
    if (workspace.rustTrim(lines).len == 0) {
        try text.appendSlice(arena, "\nThe command printed nothing.");
    } else if (cut) {
        try text.appendSlice(
            arena,
            try join(
                arena,
                &.{
                    "\nLast output (the end of ",
                    try decimal(arena, size),
                    " bytes, all in the output file):\n",
                    workspace.rustTrimEnd(lines),
                },
            ),
        );
    } else {
        try text.appendSlice(
            arena,
            try join(arena, &.{ "\nOutput:\n", workspace.rustTrimEnd(lines) }),
        );
    }
    return text.items;
}

/// Drops each ESC, and with `[` after it the CSI sequence through its final byte in `@`..`~`. The
/// final byte is ASCII and every byte of a multi-byte character is not, so walking bytes matches
/// a walk over characters.
pub fn withoutEscapes(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, text, 0x1b) == null) return text;
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var rest = text;
    while (rest.len != 0) {
        const c = rest[0];
        rest = rest[1..];
        if (c != 0x1b) {
            out.appendAssumeCapacity(c);
            continue;
        }
        if (rest.len != 0 and rest[0] == '[') {
            rest = rest[1..];
            while (rest.len != 0) {
                const b = rest[0];
                rest = rest[1..];
                if (b >= '@' and b <= '~') break;
            }
        }
    }
    // At least the one ESC found above is dropped.
    assert(out.items.len < text.len);
    return out.items;
}

/// Whether the last line of a task file's tail looks like an
/// interactive question.
pub fn prompting(arena: Allocator, tail: []const u8) Allocator.Error!bool {
    const trimmed = workspace.rustTrimEnd(tail);
    const last = if (std.mem.findScalarLast(
        u8,
        trimmed,
        '\n',
    )) |at| trimmed[at + 1 ..] else trimmed;
    const line = try std.ascii.allocLowerString(arena, last);
    const phrases = [_][]const u8{ "do you", "would you", "shall i", "are you sure", "ready to" };
    assert(line.len == last.len);
    if (std.mem.endsWith(u8, std.mem.trimEnd(u8, line, " "), "?")) for (phrases) |phrase| {
        for (0..line.len) |at| {
            if (!std.mem.startsWith(u8, line[at..], phrase)) continue;
            const before = at > 0 and alphanumeric(line[at - 1]);
            const after = at + phrase.len < line.len and alphanumeric(line[at + phrase.len]);
            if (!before and !after) return true;
        }
    };
    const patterns = [_][]const u8{
        "(y/n)",
        "[y/n]",
        "(yes/no)",
        "press any key",
        "press enter",
        "continue?",
        "overwrite?",
    };
    for (patterns) |pattern| if (std.mem.find(u8, line, pattern) != null) return true;
    return false;
}

/// Whether a byte is alphanumeric. A non-ASCII byte counts as alphanumeric (module doc).
fn alphanumeric(byte: u8) bool {
    return byte >= 0x80 or std.ascii.isAlphanumeric(byte);
}

/// A whole duration in hours and minutes, such as `10m`, `2h`, or `1h 30m`.
pub fn wholeDuration(arena: Allocator, milliseconds: u64) Allocator.Error![]const u8 {
    const minutes = milliseconds / 60_000;
    const hours = minutes / 60;
    const rest = minutes % 60;
    if (hours == 0) return join(arena, &.{ try decimal(arena, rest), "m" });
    if (rest == 0) return join(arena, &.{ try decimal(arena, hours), "h" });
    return join(arena, &.{ try decimal(arena, hours), "h ", try decimal(arena, rest), "m" });
}

/// What a foreground command that exited 0 returns when its output
/// passed the stream cap. `output` is the kept stdout and `bytes` the task file's size.
pub fn persisted(
    arena: Allocator,
    output: []const u8,
    file: []const u8,
    bytes: u64,
) Allocator.Error![]const u8 {
    // Leading blank lines go, and the first content line keeps its indentation.
    const content = output.len - workspace.rustTrimStart(output).len;
    const start = if (std.mem.findScalarLast(u8, output[0..content], '\n')) |at| at + 1 else 0;
    const text = workspace.rustTrimEnd(output[start..]);
    // The count stops one character past `preview_units`, so it stays far below 2^32.
    var units: u32 = 0;
    var it: std.unicode.Utf8Iterator = .{ .bytes = text, .i = 0 };
    const crossing = while (it.nextCodepointSlice()) |slice| {
        units += workspace.utf16Width(slice);
        if (units > preview_units) break it.i - slice.len;
    } else null;
    if (crossing) |cross| assert(cross < text.len);
    assert(units <= preview_units + 2);
    const preview = if (crossing) |cross| blk: {
        // Back off to the last line end, unless that leaves half the preview or less.
        const end = if (std.mem.findScalarLast(u8, text[0..cross], '\n')) |line|
            if (workspace.utf16Len(text[0..line]) > preview_units / 2) line else cross
        else
            cross;
        break :blk try arena.print("{s}\n...\n", .{text[0..end]});
    } else try arena.print("{s}\n", .{text});
    return arena.print(
        "<persisted-output>\nOutput too large ({s}). Full output saved to: {s}\n\nPreview " ++
            "(first {s}):\n{s}</persisted-output>",
        .{
            try workspace.sizeText(arena, bytes),
            file,
            try workspace.sizeText(arena, preview_units),
            preview,
        },
    );
}

/// TaskStop's answer after stopping a task, compact JSON in this key order. The strings are
/// escaped by hand (`jsonString`), since `std.json.Stringify` adds about 1.7 KB to the workspace
/// wasm for this one text.
pub fn stopped(arena: Allocator, id: []const u8, command: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"message\":");
    try jsonString(
        arena,
        &out,
        try join(arena, &.{ "Successfully stopped task: ", id, " (", command, ")" }),
    );
    try out.appendSlice(arena, ",\"task_id\":");
    try jsonString(arena, &out, id);
    try out.appendSlice(arena, ",\"task_type\":\"local_bash\",\"command\":");
    try jsonString(arena, &out, command);
    try out.append(arena, '}');
    return out.items;
}

/// A JSON string escape: the quote, the backslash, and the control
/// characters, with the short forms where JSON has one and `\u00xx` otherwise. Everything else,
/// DEL and non-ASCII included, goes out as it is.
pub fn jsonString(
    arena: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
) Allocator.Error!void {
    try out.append(arena, '"');
    for (text) |c| {
        const short: ?u8 = switch (c) {
            '"', '\\' => c,
            '\n' => 'n',
            '\r' => 'r',
            '\t' => 't',
            0x08 => 'b',
            0x0c => 'f',
            else => null,
        };
        if (short) |e| {
            try out.appendSlice(arena, &.{ '\\', e });
        } else if (c < 0x20) {
            try out.appendSlice(
                arena,
                &.{ '\\', 'u', '0', '0', "01"[c >> 4], "0123456789abcdef"[c & 15] },
            );
        } else try out.append(arena, c);
    }
    try out.append(arena, '"');
}

/// TaskStop on a task that is not running, an error.
pub fn notRunning(arena: Allocator, id: []const u8, end: End) Allocator.Error![]const u8 {
    return join(arena, &.{ "Task ", id, " is not running (status: ", status(end), ")" });
}

/// TaskStop on an id no task has, an error.
pub fn noTask(arena: Allocator, id: []const u8) Allocator.Error![]const u8 {
    return join(arena, &.{ "<tool_use_error>No task found with ID: ", id, "</tool_use_error>" });
}

const testing = std.testing;

/// The notice in a golden request: the text holding `needle`, from `<task-notification>` to its
/// end, with the `<system-reminder>` close of a held notice removed. The preamble before it
/// belongs to the harness.
fn goldenNotice(
    arena: Allocator,
    case: []const u8,
    request: []const u8,
    needle: []const u8,
) ![]const u8 {
    const text = try goldenText(arena, case, request, needle);
    const from = std.mem.find(u8, text, "<task-notification>").?;
    const notice = text[from..];
    return if (std.mem.endsWith(
        u8,
        notice,
        "\n</system-reminder>",
    )) notice[0 .. notice.len - "\n</system-reminder>".len] else notice;
}

/// The one text block or tool result string in a golden request that contains `needle`.
fn goldenText(
    arena: Allocator,
    case: []const u8,
    request: []const u8,
    needle: []const u8,
) ![]const u8 {
    const path = try arena.print("tests/golden/{s}/{s}.json", .{ case, request });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1 << 20));
    const golden = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    var found: ?[]const u8 = null;
    for (golden.object.get("body").?.object.get("messages").?.array.items) |message| {
        const content = message.object.get("content").?;
        if (content != .array) continue;
        for (content.array.items) |block| {
            const value = block.object.get(
                "text",
            ) orelse block.object.get("content") orelse continue;
            if (value != .string or std.mem.find(u8, value.string, needle) == null) continue;
            if (found != null) return error.NeedleNotUnique;
            found = value.string;
        }
    }
    return found orelse error.NeedleMissing;
}

/// The bytes a task file holds: `body` and then the exit line of `end`.
fn taskFile(arena: Allocator, body: []const u8, end: End) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ body, try exitLine(arena, end) });
}

/// What the host passes `ending` for a file with these bytes.
fn read(file: []const u8) Output {
    return .{ .len = file.len, .tail = file[file.len - @min(file.len, tail_bytes) ..] };
}

test "taskId maps each byte to the alphabet modulo 36" {
    // Each byte picks `task_id_alphabet[byte % 36]`. 255 % 36 = 3, 100 % 36 = 28, 200 % 36 = 20.
    try testing.expectEqualStrings("b01z013sk", &taskId(.{ 0, 1, 35, 36, 37, 255, 100, 200 }));
    // `claude-direct-taskstop`: `zeptos-counted` draws all ones, then all twos, for these ids.
    try testing.expectEqualStrings("b11111111", &taskId(@splat(1)));
    try testing.expectEqualStrings("b22222222", &taskId(@splat(2)));
}

test "started texts match the goldens" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // `claude-direct-bash-moved` req-1.
    try testing.expectEqualStrings(
        "Command did not complete within its 1s timeout and was moved to the background (ID: " ++
            "<task>). Output is being written to: <tasks>/<task>.output. You will be notified " ++
            "when it completes. If it is still running after 10m in the background, it will be " ++
            "stopped and you will be notified. To check interim output, use Read on that file " ++
            "path.",
        try started(
            arena,
            .{ .id = "<task>", .output = "<tasks>/<task>.output", .moved_after_ms = 1000 },
        ),
    );
    // `claude-direct-bash-background` req-1.
    try testing.expectEqualStrings(
        "Command running in background with ID: <task>. Output is being written to: " ++
            "<tasks>/<task>.output. You will be notified when it completes. To check interim " ++
            "output, use Read on that file path.",
        try started(arena, .{ .id = "<task>", .output = "<tasks>/<task>.output" }),
    );
    // `claude-direct-bash-limit` req-1: a `timeout` of 2000 ms is under the maximum, so no
    // sentence.
    try testing.expectEqualStrings(
        "Command running in background with ID: <task-2>. Output is being written to: " ++
            "<tasks>/<task-2>.output. You will be notified when it completes. To check interim " ++
            "output, use Read on that file path.",
        try started(
            arena,
            .{ .id = "<task-2>", .output = "<tasks>/<task-2>.output", .requested_ms = 2000 },
        ),
    );
    // `claude-direct-taskstop` req-1.
    try testing.expectEqualStrings(
        "Command running in background with ID: b11111111. Output is being written to: " ++
            "<tasks>/b11111111.output. You will be notified when it completes. To check interim " ++
            "output, use Read on that file path. The call asked for a timeout of 9000000 ms, " ++
            "more than the maximum of 7200000 ms, so the command had the maximum.",
        try started(
            arena,
            .{ .id = "b11111111", .output = "<tasks>/b11111111.output", .requested_ms = 9_000_000 },
        ),
    );
    // The seconds round and print at least 1. The over-maximum sentence comes only above the
    // maximum. Without a file, the output path and the Read hint are left out.
    try testing.expectEqualStrings(
        "Command did not complete within its 3s timeout and was moved to the background (ID: " ++
            "bx). You will be notified when it completes. If it is still running after 10m in " ++
            "the background, it will be stopped and you will be notified.",
        try started(arena, .{ .id = "bx", .output = null, .moved_after_ms = 2500 }),
    );
    try testing.expectEqualStrings(
        "Command did not complete within its 1s timeout and was moved to the background (ID: " ++
            "bx). You will be notified when it completes. If it is still running after 10m in " ++
            "the background, it will be stopped and you will be notified.",
        try started(arena, .{ .id = "bx", .output = null, .moved_after_ms = 1 }),
    );
    try testing.expectEqualStrings(
        "Command running in background with ID: bx. You will be notified when it completes.",
        try started(
            arena,
            .{ .id = "bx", .output = null, .requested_ms = max_background_timeout_ms },
        ),
    );
}

test "completion notices match the goldens" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `claude-direct-bash-background` req-2: the label is escaped, and the file ends `bg`.
    const round: Task = .{
        .id = "<task>",
        .call_id = "toolu_01Bg",
        .output = "<tasks>/<task>.output",
        .label = "Wait <then> fail",
    };
    const round_end: End = .{ .exited = 3 };
    const round_file = try taskFile(arena, "bg\n", round_end);
    try testing.expectEqualStrings(
        try goldenNotice(arena, "claude-direct-bash-background", "req-2", "<task-notification>"),
        try completion(
            arena,
            round,
            round_end,
            try ending(arena, round_end, .{}, read(round_file)),
        ),
    );

    // `claude-direct-bash-moved` req-3: the label is the wrapped command. The golden replaced the
    // marker path after the label was escaped, so the same replacement follows here.
    const moved: Task = .{
        .id = "<task>",
        .call_id = "toolu_01Move",
        .output = "<tasks>/<task>.output",
        .label = "eval 'echo start; sleep 5; echo end' < /dev/null 2>&1 && pwd -P >| '/m/cwd'",
    };
    const moved_file = try taskFile(arena, "start\nend\n", .{ .exited = 0 });
    try testing.expectEqualStrings(
        try goldenNotice(arena, "claude-direct-bash-moved", "req-2", "<task-notification>"),
        try std.mem.replaceOwned(
            u8,
            arena,
            try completion(
                arena,
                moved,
                .{ .exited = 0 },
                try ending(arena, .{ .exited = 0 }, .{}, read(moved_file)),
            ),
            "/m/cwd",
            "<marker>",
        ),
    );

    // `claude-direct-bash-limit` req-3: SIGTERM's shell status names the signal.
    const signal: Task = .{
        .id = "<task-1>",
        .call_id = "toolu_01Sig",
        .output = "<tasks>/<task-1>.output",
        .label = "echo bye; kill -TERM $$",
    };
    const signal_file = try taskFile(arena, "bye\n", .{ .exited = 143 });
    try testing.expectEqualStrings(
        try goldenNotice(arena, "claude-direct-bash-limit", "req-3", "<task-id><task-1>"),
        try completion(
            arena,
            signal,
            .{ .exited = 143 },
            try ending(arena, .{ .exited = 143 }, .{}, read(signal_file)),
        ),
    );

    // `claude-direct-bash-limit` req-3: the limit stopped `line1` to `line400`, 3092 bytes, and the
    // tail drops its partial first line.
    const limit: Task = .{
        .id = "<task-2>",
        .call_id = "toolu_02Lim",
        .output = "<tasks>/<task-2>.output",
        .label = "for i in $(seq 400); do echo line$i; done; sleep 5",
    };
    var lines: std.ArrayList(u8) = .empty;
    for (1..401) |i| try lines.print(arena, "line{d}\n", .{i});
    try testing.expectEqual(3092, lines.items.len);
    const limit_file = try taskFile(arena, lines.items, .expired);
    try testing.expectEqualStrings(
        try goldenNotice(arena, "claude-direct-bash-limit", "req-3", "<task-id><task-2>"),
        try completion(arena, limit, .expired, try ending(arena, .expired, .{}, read(limit_file))),
    );

    // `claude-direct-taskstop` req-4: an empty file.
    const quiet: Task = .{
        .id = "b22222222",
        .call_id = "toolu_06Bg",
        .output = "<tasks>/b22222222.output",
        .label = "sleep 4",
    };
    const quiet_file = try taskFile(arena, "", .{ .exited = 0 });
    try testing.expectEqualStrings(
        try goldenNotice(arena, "claude-direct-taskstop", "req-4", "<task-notification>"),
        try completion(
            arena,
            quiet,
            .{ .exited = 0 },
            try ending(arena, .{ .exited = 0 }, .{}, read(quiet_file)),
        ),
    );
}

test "completion notices for each ending" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const task: Task = .{ .id = "b1", .call_id = null, .output = null, .label = "yes" };

    // Capped, with no file read and no call id tag.
    try testing.expectEqualStrings(
        "<task-notification>\n<task-id>b1</task-id>\n<status>killed</status>\n<summary>Backgroun" ++
            "d command \"yes\" was stopped</summary>\n</task-notification>",
        try completion(arena, task, .capped, try ending(arena, .capped, .{}, null)),
    );
    // An executor error.
    try testing.expectEqualStrings(
        "<task-notification>\n<task-id>b1</task-id>\n<status>failed</status>\n<summary>Backgroun" ++
            "d command \"yes\" failed</summary>\n</task-notification>",
        try completion(arena, task, .failed, ""),
    );
    // 128 + 5 names no signal in `signalName`.
    try testing.expectEqualStrings(
        "<task-notification>\n<task-id>b1</task-id>\n<status>failed</status>\n<summary>Backgroun" ++
            "d command \"yes\" failed with exit code 133</summary>\n</task-notification>",
        try completion(arena, task, .{ .exited = 133 }, ""),
    );

    // SIGKILL with unreadable memory events.
    const guess = "\nThe kernel also sends SIGKILL to a process when memory runs out; this " ++
        "machine's memory events cannot be read, so whether that happened here is a guess.";
    try testing.expectEqualStrings(guess, try ending(arena, .{ .exited = 137 }, .{}, null));
    // Readable events that did not grow say nothing, and neither does another signal.
    try testing.expectEqualStrings(
        "",
        try ending(arena, .{ .exited = 137 }, .{ .before = 2, .after = 2 }, null),
    );
    try testing.expectEqualStrings("", try ending(arena, .{ .exited = 143 }, .{}, null));
    // The count grew.
    try testing.expectEqualStrings(
        "\nThe kernel killed 2 process(es) in this machine's memory group for lack of memory " ++
            "while the command ran: oom_kill in memory.events went from 1 to 3.",
        try ending(arena, .{ .exited = 137 }, .{ .before = 1, .after = 3 }, null),
    );

    // The cut is measured on the file length, exit line included. 1020
    // bytes of output and the 22-byte exit line make 1042 bytes, so the tail starts 18 bytes in,
    // inside the first line, and that partial line is dropped.
    var output: std.ArrayList(u8) = .empty;
    try output.appendNTimes(arena, 'a', 29);
    try output.append(arena, '\n');
    for (0..99) |_| try output.appendSlice(arena, "bbbbbbbbb\n");
    try testing.expectEqual(1020, output.items.len);
    const file = try taskFile(arena, output.items, .{ .exited = 0 });
    try testing.expectEqual(1042, file.len);
    const ended = try ending(arena, .{ .exited = 0 }, .{}, read(file));
    try testing.expect(
        std.mem.startsWith(
            u8,
            ended,
            "\nLast output (the end of 1020 bytes, all in the output file):\nbbbbbbbbb\n",
        ),
    );
    try testing.expectEqual(
        ("\nLast output (the end of 1020 bytes, all in the output file):\n".len + 99 * 10 - 1),
        ended.len,
    );

    // A file of 1024 bytes is whole. Escapes are removed and the exit line is stripped.
    var small: std.ArrayList(u8) = .empty;
    try small.appendSlice(arena, "\x1b[1;31mred\x1b[0m \x1bplain\n");
    try small.appendNTimes(arena, 'c', 1024 - small.items.len - "\n[exited with code 0]\n".len);
    const small_file = try taskFile(arena, small.items, .{ .exited = 0 });
    try testing.expectEqual(1024, small_file.len);
    try testing.expectEqualStrings(
        try std.mem.concat(
            arena,
            u8,
            &.{ "\nOutput:\nred plain\n", small.items["\x1b[1;31mred\x1b[0m \x1bplain\n".len..] },
        ),
        try ending(arena, .{ .exited = 0 }, .{}, read(small_file)),
    );

    // Whitespace alone counts as nothing.
    const blank = try taskFile(arena, " \n\t\n", .failed);
    try testing.expectEqualStrings(
        "\nThe command printed nothing.",
        try ending(arena, .failed, .{}, read(blank)),
    );
}

test "the stall notice" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A notification with no state leaves out `<status>`, and the trailing
    // text shows the tail trimmed at the end.
    const task: Task = .{
        .id = "b1",
        .call_id = "toolu_1",
        .output = "/t/b1.output",
        .label = "./install.sh",
    };
    try testing.expectEqualStrings(
        "<task-notification>\n<task-id>b1</task-id>\n<tool-use-id>toolu_1</tool-use-id>\n<output" ++
            "-file>/t/b1.output</output-file>\n<summary>Background command \"./install.sh\" " ++
            "appears to be waiting for interactive input</summary>\n</task-notification>\nLast " ++
            "output:\nInstalling...\nDo you want to continue?\n\nThe command is likely blocked " ++
            "on an interactive prompt. Stop this task and re-run with piped input (e.g., `echo " ++
            "y | command`) or a non-interactive flag if one exists.",
        try stall(arena, task, "Installing...\nDo you want to continue? "),
    );
}

test "exit lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // An exit code, an unknown one, and every kind of stop.
    try testing.expectEqualStrings(
        "\n[exited with code 3]\n",
        try exitLine(arena, .{ .exited = 3 }),
    );
    try testing.expectEqualStrings("\n[exited with code unknown]\n", try exitLine(arena, .failed));
    try testing.expectEqualStrings("\n[killed]\n", try exitLine(arena, .expired));
    try testing.expectEqualStrings("\n[killed]\n", try exitLine(arena, .capped));
    try testing.expectEqualStrings("\n[killed]\n", try exitLine(arena, .stopped));
}

test "prompting reads the last line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A phrase with no alphanumeric neighbor on a line ending in `?`.
    try testing.expect(try prompting(arena, "Installing...\nDo you want to continue? \n"));
    try testing.expect(!try prompting(arena, "doyou?"));
    try testing.expect(!try prompting(arena, "Are you ready"));
    try testing.expect(!try prompting(arena, "Shall I?\nworking"));
    try testing.expect(try prompting(arena, "(shall i)?"));
    // Patterns anywhere on the lowercased line, with or without `?`.
    try testing.expect(try prompting(arena, "x [Y/n]"));
    try testing.expect(try prompting(arena, "Overwrite? (y/n)"));
    try testing.expect(try prompting(arena, "Press ENTER to go on"));
    try testing.expect(!try prompting(arena, "press enter\n\nDone"));
    // The second match of a phrase counts when the first touches a letter.
    try testing.expect(try prompting(arena, "redo you, do you?"));
}

test "wholeDuration" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Minutes, whole hours, both, and a remainder under a minute dropped.
    try testing.expectEqualStrings("10m", try wholeDuration(arena, moved_limit_ms));
    try testing.expectEqualStrings("2h", try wholeDuration(arena, max_background_timeout_ms));
    try testing.expectEqualStrings("1h 30m", try wholeDuration(arena, 5_400_000));
    try testing.expectEqualStrings("0m", try wholeDuration(arena, 59_999));
}

test "persisted matches the golden and cuts at 2000 UTF-16 units" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `claude-direct-bash-persisted` req-1: `seq 1 20000` prints 108,894 bytes, and stdout keeps
    // the first 30,000.
    var seq: std.ArrayList(u8) = .empty;
    for (1..20001) |i| try seq.print(arena, "{d}\n", .{i});
    try testing.expectEqual(108_894, seq.items.len);
    try testing.expectEqualStrings(
        try goldenText(arena, "claude-direct-bash-persisted", "req-1", "<persisted-output>"),
        try persisted(arena, seq.items[0..30_000], "<tasks>/<task>.output", seq.items.len),
    );

    // The preview cuts at the character that passes 2000 units. A non-BMP
    // character is 2 units, so 1000 of them are exactly 2000 and stay whole.
    const face = "\u{1F600}";
    const head = "<persisted-output>\nOutput too large (1MB). Full output saved to: " ++
        "f\n\nPreview (first 2KB):\n";
    const tail = "</persisted-output>";
    var faces: std.ArrayList(u8) = .empty;
    for (0..1000) |_| try faces.appendSlice(arena, face);
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ head, faces.items, "\n", tail }),
        try persisted(arena, faces.items, "f", 1 << 20),
    );
    // 1999 units: 999 faces and one ASCII byte.
    const odd = try std.mem.concat(arena, u8, &.{ faces.items[0 .. 999 * face.len], "x" });
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ head, odd, "\n", tail }),
        try persisted(arena, odd, "f", 1 << 20),
    );
    // 2001 units: the `y` passes 2000 and is cut off, with no line end to back off to.
    const over = try std.mem.concat(arena, u8, &.{ faces.items, "y" });
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ head, faces.items, "\n...\n", tail }),
        try persisted(arena, over, "f", 1 << 20),
    );

    // Back off to a line end only past half the preview. A line end at unit 900
    // is too early, so the cut stays at the crossing character.
    var early: std.ArrayList(u8) = .empty;
    try early.appendNTimes(arena, 'a', 900);
    try early.append(arena, '\n');
    try early.appendNTimes(arena, 'b', 1500);
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ head, early.items[0..2000], "\n...\n", tail }),
        try persisted(arena, early.items, "f", 1 << 20),
    );

    // Leading blank lines go, the first line keeps its indentation, and the end
    // is trimmed.
    try testing.expectEqualStrings(
        "<persisted-output>\nOutput too large (100 bytes). Full output saved to: f\n\nPreview " ++
            "(first 2KB):\n  indented\nnext\n</persisted-output>",
        try persisted(arena, "\n \n  indented\nnext \n\n", "f", 100),
    );
}

test "TaskStop texts match the golden" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // `claude-direct-taskstop` req-2 and req-3.
    try testing.expectEqualStrings(
        "{\"message\":\"Successfully stopped task: b11111111 (sleep " ++
            "20)\",\"task_id\":\"b11111111\",\"task_type\":\"local_bash\",\"command\":\"sleep " ++
            "20\"}",
        try stopped(arena, "b11111111", "sleep 20"),
    );
    try testing.expectEqualStrings(
        "Task b11111111 is not running (status: killed)",
        try notRunning(arena, "b11111111", .stopped),
    );
    try testing.expectEqualStrings(
        "<tool_use_error>No task found with ID: bnotthere</tool_use_error>",
        try noTask(arena, "bnotthere"),
    );
    try testing.expectEqualStrings(
        missing_task_id,
        try goldenText(arena, "claude-direct-taskstop", "req-3", "Missing required parameter"),
    );
    // The status of the other ends.
    try testing.expectEqualStrings(
        "Task b1 is not running (status: completed)",
        try notRunning(arena, "b1", .{ .exited = 0 }),
    );
    try testing.expectEqualStrings(
        "Task b1 is not running (status: failed)",
        try notRunning(arena, "b1", .failed),
    );
    try testing.expectEqualStrings("running", status(null));
    // A quote in the command is escaped.
    try testing.expectEqualStrings(
        "{\"message\":\"Successfully stopped task: b1 (echo " ++
            "\\\"x\\\")\",\"task_id\":\"b1\",\"task_type\":\"local_bash\",\"command\":\"echo " ++
            "\\\"x\\\"\"}",
        try stopped(arena, "b1", "echo \"x\""),
    );
    // Short forms for \n, \t, and \\, `\u00xx` in lowercase hex
    // for other control characters, and DEL and non-ASCII unescaped.
    const escaped = "a\\\\b\\n\\t\\u001b[0m\\u0001\x7f\u{e9}";
    try testing.expectEqualStrings(
        "{\"message\":\"Successfully stopped task: b1 (" ++ escaped ++ ")\",\"task_id\":\"b1\"," ++
            "\"task_type\":\"local_bash\",\"command\":\"" ++ escaped ++ "\"}",
        try stopped(arena, "b1", "a\\b\n\t\x1b[0m\x01\x7f\u{e9}"),
    );
}
