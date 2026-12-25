//! The Claude harness tools `Read`, `Write`, and `Edit`, and everything about `Bash` and
//! `TaskStop` except the processes, over the host filesystem interface in `fs.zig`. This layer does
//! no I/O: the native
//! host (`src/host/workspace.zig`) and JavaScript hosts (through `wasm.zig`) supply the files and
//! run the shell.
//!
//! The tools' definitions are Claude Code 2.1.337's, captured by `zig build capture`. Their
//! behavior and result texts are this module's, and the reviewed goldens under `tests/golden` fix
//! them: Read paging, Edit matching, path resolution, read state, writes, Bash input checks and
//! output caps, schema validation and numeric coercion, the local executor (eval wrapper, cwd
//! marker, timeout text), the rendered Bash result, the `<tool_use_error>` wrapper, the child
//! environment, and exit codes.
//!
//! Bash runs in two halves around the host's process: `prepareBash` checks the input and returns
//! the `Plan` (the script, its working directory, its timeout, its task file), and `finishBash`
//! turns what the process printed into the result. `childEnvironment` computes the command's
//! variables. Every command is a task: the host tees its output into a task file, and a cut
//! command that exited 0 returns `<persisted-output>` naming that file.
//!
//! A host that sets `TaskFacts.background` also serves background tasks, for the direct catalog
//! run headless, where every end arrives as a notice: `run_in_background` starts the command
//! unwrapped in the workspace root and answers with the started text, and a foreground command
//! that reaches its timeout and does not start with `sleep` moves to the background. When a
//! background task ends the host calls `endTask`, appends the exit line to the task file, and
//! sends `taskNotice` to the engine as a `notice`. `busy` says whether a background task has an
//! end left to report. A task that stays quiet with a prompt at the end of its file gets
//! `stallNotice` once. TaskStop runs in two halves too: `prepareTaskStop` answers every call
//! except one that names a running background task, which the host stops before
//! `finishTaskStop` answers. A stopped task gets no notice. Without `TaskFacts.background` Bash
//! refuses `run_in_background` and stops every command at its timeout.
//!
//! Design choices:
//! - Task files are `{temp}/zeptos/{session}/tasks/{id}.output` and cwd markers are
//!   `{temp}/zeptos-{session}-{id}-cwd`, so zeptos writes only in its own temporary
//!   namespace. The model sees the path in `<persisted-output>`, the started text, and a notice.
//! - The cwd marker of a command moved to the background is deleted when its task ends, since
//!   nothing reads it after the move. The model cannot see it.
//! - At most `tasks.max_tasks` tasks are tracked (`tasks.Table`).
//! - At most `max_seen` files keep a read state, and a Write target resolves at most
//!   `max_link_hops` links.
//! - Read state lives in memory, so a host that runs a session with a past sets `resumed`.
//!   A Write over a file without read state then fails until a Read, since the file may hold an
//!   edit that the model never saw. Claude Code 2.1.337 rebuilds the state of whole Reads from its
//!   transcript when it resumes. It forgets what it wrote, so it overwrites an edit of such a file.
//!
//! The expected strings in the tests, here, in `memory_test.zig`, and in the native host, come
//! from the reviewed goldens under `tests/golden`, recorded from zeptos driven by `zeptos-mock`, or from a
//! hand computation written beside them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const assert = std.debug.assert;
pub const fs = @import("fs.zig");
pub const Fs = fs.Fs;
pub const tasks = @import("tasks.zig");
pub const apply_patch = @import("apply_patch.zig");
pub const generic = @import("generic.zig");
pub const codex = @import("codex.zig");
pub const delegate = @import("delegate.zig");
pub const rules = @import("rules.zig");
const media_mod = @import("media.zig");

test {
    _ = @import("memory_test.zig");
    _ = tasks;
    _ = apply_patch;
    _ = generic;
    _ = codex;
}

/// A Read without `limit` refuses a larger file.
const max_read_bytes: u64 = 262_144;
/// The most tokens one Read returns.
const max_read_tokens: u32 = 25_000;
/// The largest notebook file Read parses. Its result holds at most `max_read_bytes`.
const max_notebook_bytes: u32 = 16 << 20;
/// How to read part of a notebook, in Claude Code's words.
const notebook_hint =
    \\Use Bash with jq to read specific portions:
    \\  cat <notebook_path> | jq '.cells[:20]' # First 20 cells
    \\  cat <notebook_path> | jq '.cells[100:120]' # Cells 100-120
    \\  cat <notebook_path> | jq '.cells | length' # Count total cells
    \\  cat <notebook_path> | jq '.cells[] | select(.cell_type=="code") | .source' # All code sources
;
/// The bytes counted as one token.
const bytes_per_token: u32 = 4;
/// `max_read_tokens` times 128 bytes: the most text one Read collects.
/// It also bounds the selected lines of a Read without `limit`, whose file was at most
/// `max_read_bytes` when it was measured.
const max_selected: u64 = max_read_tokens * 128;
/// The longest Bash command.
const max_command_bytes: u32 = 1024 * 1024;
/// The longest Bash description.
const max_description_bytes: u32 = 1024;
/// Each of stdout and stderr keeps at most this many bytes.
const max_stream_bytes: u32 = 30_000;
/// The stream cap of a Bash call from a Code Mode cell.
const nested_stream_bytes: u32 = 128 * 1024;
/// A command that starts by sleeping at least this many whole seconds is a leading sleep
/// (`leadingSleep`).
const blocked_sleep_seconds: u64 = 25;
/// The foreground timeout without `timeout`.
const default_timeout_ms: u64 = 120_000;
/// The longest foreground timeout.
const max_timeout_ms: u64 = 600_000;
/// The status of a command stopped at its timeout: 128 plus SIGTERM's 15.
const timed_out_status: i32 = 143;
/// A Bash error longer than both keeps `error_chars` of its ends (`truncatedError`), in UTF-16
/// code units.
const error_chars: u32 = 10_000;
const error_chars_slack: u32 = 1_024;
/// The files whose read state is remembered. When it
/// is full the oldest entry is forgotten, so a later Edit of that file reports it as unread.
const max_seen: u32 = 4096;
/// The symbolic links followed while resolving a Write target, the Linux `MAXSYMLINKS`.
const max_link_hops: u32 = 40;
/// Pipes are read in chunks of this size.
const read_chunk_bytes: u32 = 64 * 1024;

const file_state = " (file state is current in your context \u{2014} no need to Read it back)";
const stale_note = " (note: the file had been modified on disk since you last read it \u{2014} " ++
    "the edit applied cleanly, but the file contains other changes not in your context. Read it " ++
    "before edits that depend on surrounding content.)";
const modified_since_read = "File has been modified since read, either by the user or by a " ++
    "linter. Read it again before attempting to write it.";
const not_read = "File has not been read yet. Read it first before writing to it.";
const truncated_prefix = "[Truncated: PARTIAL view \u{2014} ";
const allow_large_unavailable = " allow_large is not available where this read runs; read it in " ++
    "parts with offset and limit.";
const fits_with_allow_large = " To read it anyway, up to what still fits in your context, call " ++
    "Read again with allow_large: true \u{2014} only if you genuinely need all of it or the " ++
    "user asked for the whole file.";
const too_large_for_room = " Even with allow_large, this is more than fits in the context you " ++
    "have left this turn (other large reads in the same turn share that room).";
pub const cut_rest = "the rest was not kept, so send the command's output to a file and read it " ++
    "in parts";

/// The extensions Read refuses as binary.
const binary_extensions = [_][]const u8{
    ".bmp",   ".ico",   ".tiff",  ".tif",  ".mp4", ".mov",    ".avi",  ".mkv",  ".webm",  ".wmv",    ".flv",     ".m4v",
    ".mpeg",  ".mpg",   ".mp3",   ".wav",  ".ogg", ".flac",   ".aac",  ".m4a",  ".wma",   ".aiff",   ".opus",    ".zip",
    ".tar",   ".gz",    ".bz2",   ".7z",   ".rar", ".xz",     ".z",    ".tgz",  ".iso",   ".exe",    ".dll",     ".so",
    ".dylib", ".bin",   ".o",     ".a",    ".obj", ".lib",    ".app",  ".msi",  ".deb",   ".rpm",    ".doc",     ".docx",
    ".xls",   ".xlsx",  ".ppt",   ".pptx", ".odt", ".ods",    ".odp",  ".ttf",  ".otf",   ".woff",   ".woff2",   ".eot",
    ".pyc",   ".pyo",   ".class", ".jar",  ".war", ".ear",    ".node", ".wasm", ".rlib",  ".sqlite", ".sqlite3", ".db",
    ".mdb",   ".idx",   ".psd",   ".ai",   ".eps", ".sketch", ".fig",  ".xd",   ".blend", ".3ds",    ".max",     ".swf",
    ".fla",   ".lockb", ".dat",   ".data",
};

/// A variable with one of these `_`-separated parts is not
/// passed to the command.
const sensitive_parts = [_][]const u8{
    "AUTH", "AUTHORIZATION", "COOKIE", "CREDENTIAL", "CREDENTIALS", "KEY", "PASS", "PASSWD", "PASSWORD", "SECRET", "TOKEN",
};

/// The variables every command runs with, over the host's.
const normalized_environment = [_][2][]const u8{
    .{
        "NO_COLOR",
        "1",
    },
    .{ "TERM", "dumb" },
    .{ "LANG", "C.UTF-8" },
    .{ "LC_CTYPE", "C.UTF-8" },
    .{ "LC_ALL", "C.UTF-8" },
    .{ "COLORTERM", "" },
    .{ "PAGER", "cat" },
    .{ "GIT_PAGER", "cat" },
    .{ "GH_PAGER", "cat" },
    .{ "CODEX_CI", "1" },
};

const Tool = enum { Bash, Read, Write, Edit, TaskStop };

const Kind = enum { string, number, integer, boolean };
const Property = struct { name: []const u8, kind: Kind };
const Schema = struct { properties: []const Property, required: []const []const u8 };

/// The `type` and `required` parts of the input schemas in `src/core/harness/claude/tools.json`.
/// Every schema there has `additionalProperties: false`. The test "schemas match tools.json"
/// keeps these tables equal to the file.
fn schema(tool: Tool) Schema {
    return switch (tool) {
        .Bash => .{ .properties = &.{
            .{ .name = "command", .kind = .string },
            .{ .name = "timeout", .kind = .number },
            .{ .name = "description", .kind = .string },
            .{ .name = "run_in_background", .kind = .boolean },
            .{ .name = "dangerouslyDisableSandbox", .kind = .boolean },
        }, .required = &.{"command"} },
        .Read => .{ .properties = &.{
            .{ .name = "file_path", .kind = .string },
            .{ .name = "offset", .kind = .integer },
            .{ .name = "limit", .kind = .integer },
            .{ .name = "pages", .kind = .string },
            .{ .name = "allow_large", .kind = .boolean },
        }, .required = &.{"file_path"} },
        .Write => .{ .properties = &.{
            .{ .name = "file_path", .kind = .string },
            .{ .name = "content", .kind = .string },
        }, .required = &.{ "file_path", "content" } },
        .Edit => .{ .properties = &.{
            .{ .name = "file_path", .kind = .string },
            .{ .name = "old_string", .kind = .string },
            .{ .name = "new_string", .kind = .string },
            .{ .name = "replace_all", .kind = .boolean },
        }, .required = &.{ "file_path", "old_string", "new_string" } },
        .TaskStop => .{ .properties = &.{
            .{ .name = "task_id", .kind = .string },
            .{ .name = "shell_id", .kind = .string },
        }, .required = &.{} },
    };
}

/// zeptos bound: the longest shell working directory carried between Bash calls, Linux
/// `PATH_MAX`. A longer one returns the shell to the workspace.
const max_path_bytes: u32 = 4096;

/// What a file's last Read, Write, or Edit left the model knowing.
const View = union(enum) { part, truncated, whole: u64, current: u64 };
const Seen = struct { modified: i64, view: View };

/// The state one workspace carries between tool calls: what the model has read, and the shell's
/// working directory. The files themselves are behind the `Fs` each call receives.
pub const Workspace = struct {
    gpa: Allocator,
    root: []const u8, // absolute working directory, relative paths resolve against it; borrowed
    /// Read state by canonical path. Keys are owned by `gpa`. At most `max_seen` entries.
    seen: std.StringArrayHashMapUnmanaged(Seen) = .empty,
    /// The session of the next call may have read files before this workspace opened, so a Write
    /// over a file that `seen` does not hold fails until a Read. The host sets it.
    resumed: bool = false,
    /// The shell's working directory, carried between Bash calls.
    /// Empty means `root`.
    cwd_buffer: [max_path_bytes]u8 = undefined,
    cwd_len: u32 = 0,
    /// The tasks running now. A plan holds a pointer to this table, so the workspace must not
    /// move while a plan is alive.
    tasks: tasks.Table = .{},
    /// The tokens a Read may still return this turn, the call's `output_token_budget`, which
    /// lets `allow_large` raise a Read's limits. Null for none, as the direct tools have no
    /// budget.
    read_room: ?u64 = null,

    pub fn init(gpa: Allocator, root: []const u8) Workspace {
        return .{ .gpa = gpa, .root = root };
    }

    pub fn deinit(self: *Workspace) void {
        for (self.seen.keys()) |key| self.gpa.free(key);
        self.seen.deinit(self.gpa);
        self.tasks.deinit();
        self.* = undefined;
    }

    pub const Result = struct {
        text: []u8, // owned by the caller, free with gpa
        is_error: bool,
        /// For a Bash result: the task file holds output the result cut, so the host keeps it
        /// for the model to read. Otherwise the host deletes it.
        keep_output: bool = false,
    };

    /// Runs one Read, Write, or Edit call on `files`. `input` is the tool_use input JSON object
    /// as bytes. Unknown tool names return an error result, never a Zig error. Bash needs a
    /// process, so it goes through `prepareBash` and `finishBash` instead.
    pub fn run(
        self: *Workspace,
        files: Fs,
        name: []const u8,
        input: []const u8,
    ) error{OutOfMemory}!Result {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        var call: Call = .{ .ws = self, .fs = files, .arena = arena_state.allocator() };
        const reply = try call.dispatch(name, input);
        return .{ .text = try self.gpa.dupe(u8, reply.text), .is_error = reply.is_error };
    }

    /// Checks a Bash call's input and plans the command as a task. Returns `.retry` when
    /// `facts.random` gives the id of a task already tracked, and the host draws again. The plan
    /// is owned by the caller and tracks its task until it is freed.
    pub fn prepareBash(
        self: *Workspace,
        files: Fs,
        input: []const u8,
        facts: TaskFacts,
    ) error{OutOfMemory}!Prepared {
        const id = tasks.taskId(facts.random);
        // A collision draws again.
        if (self.tasks.contains(id)) return .retry;
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        var planned_call = false; // the plan owns the arena from then on
        defer if (!planned_call) arena_state.deinit();
        var call: Call = .{ .ws = self, .fs = files, .arena = arena_state.allocator() };
        const reply: Reply = reply: {
            const value = switch (try call.admit(.Bash, input)) {
                .reply => |reply| break :reply reply,
                .value => |value| value,
            };
            const temp = std.mem.trimEnd(u8, facts.temp_dir, "/");
            // Task files and cwd markers live in zeptos's own temporary namespace (module doc).
            const output = try call.arena.print(
                "{s}/zeptos/{s}/tasks/{s}.output",
                .{ temp, facts.session, &id },
            );
            const marker = try call.arena.print(
                "{s}/zeptos-{s}-{s}-cwd",
                .{ temp, facts.session, &id },
            );
            // A call from a Code Mode cell has an id
            // with `/code-` in it, which the engine gives every nested call.
            const nested = std.mem.find(u8, facts.call_id, "/code-") != null;
            const planned = call.bash(
                value,
                marker,
                facts.background,
                nested,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Bash errors pass through unchanged.
                error.Failed => break :reply call.failed(call.message),
            };
            const call_id = try call.arena.dupe(u8, facts.call_id);
            // The zeptos bound, `tasks.max_tasks`.
            self.tasks.add(id) catch break :reply call.failed(try call.arena.print(
                "command executor: {d} commands are running, the most this host keeps",
                .{tasks.max_tasks},
            ));
            errdefer comptime unreachable;
            planned_call = true;
            return .{ .plan = .{
                .arena = arena_state,
                .table = &self.tasks,
                .task = id,
                .call_id = call_id,
                .script = planned.script,
                .cwd = planned.cwd,
                .timeout_ms = planned.timeout_ms,
                .output = output,
                .marker = marker,
                .description = planned.description,
                .background = planned.background,
                .kill_on_timeout = planned.kill_on_timeout,
                .limit_ms = planned.limit_ms,
                .requested_ms = planned.requested_ms,
                .nested = nested,
                .max_stream_bytes = if (nested) nested_stream_bytes else max_stream_bytes,
            } };
        };
        return .{
            .reply = .{ .text = try self.gpa.dupe(u8, reply.text), .is_error = reply.is_error },
        };
    }

    /// The result of a planned Bash call, from what its process did.
    pub fn finishBash(
        self: *Workspace,
        files: Fs,
        plan: *const Plan,
        outcome: ShellOutcome,
    ) error{OutOfMemory}!Result {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        var call: Call = .{ .ws = self, .fs = files, .arena = arena_state.allocator() };
        const finished: Call.Finished = switch (outcome) {
            .failed => |text| .{
                .reply = call.failed(try call.arena.print("command executor: {s}", .{text})),
            },
            .ran => |output| try call.finish(plan, output),
            .started, .moved => try call.toBackground(plan, outcome == .moved),
        };
        return .{
            .text = try self.gpa.dupe(u8, finished.reply.text),
            .is_error = finished.reply.is_error,
            .keep_output = finished.keep_output,
        };
    }

    /// Records how background task `id` ended and returns the exit line the host appends to its
    /// task file before `taskNotice`, with the cwd marker
    /// to delete for a moved command. The slices live as long as the task. Null for a task that
    /// is not in the background.
    pub fn endTask(self: *Workspace, id: [9]u8, end: tasks.End) error{OutOfMemory}!?Ended {
        const b = self.tasks.background(id) orelse return null;
        assert(b.end == null);
        const line = try tasks.exitLine(b.arena.allocator(), end);
        b.end = end;
        return .{ .exit_line = line, .marker = b.marker };
    }

    /// The `<task-notification>` of an ended background task, reading the end of its task file
    /// through `files`, owned by the caller. It marks the end reported, so it returns the text
    /// once. A stopped task gets none. The memory
    /// group is reported as unreadable.
    pub fn taskNotice(self: *Workspace, files: Fs, id: [9]u8) error{OutOfMemory}!?[]u8 {
        const b = self.tasks.background(id) orelse return null;
        const end = b.end orelse return null;
        if (b.reported) return null;
        b.reported = true;
        if (end == .stopped) return null;
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        var call: Call = .{ .ws = self, .fs = files, .arena = arena_state.allocator() };
        const output: ?tasks.Output = if (b.task.output) |path| try call.fileTail(path) else null;
        const text = try tasks.completion(
            call.arena,
            b.task,
            end,
            try tasks.ending(call.arena, end, .{}, output),
        );
        return try self.gpa.dupe(u8, text);
    }

    /// Checks a TaskStop call. Returns `.stop` for a background task with no recorded end: the
    /// host stops it, or finds it already ended, and answers with `finishTaskStop`. Every other
    /// input gets its reply here.
    pub fn prepareTaskStop(
        self: *Workspace,
        files: Fs,
        input: []const u8,
    ) error{OutOfMemory}!TaskStop {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        var call: Call = .{ .ws = self, .fs = files, .arena = arena_state.allocator() };
        const reply: Reply = switch (try call.admit(.TaskStop, input)) {
            .reply => |reply| reply,
            .value => |value| switch (try call.taskStop(value)) {
                .reply => |reply| reply,
                .stop => |id| return .{ .stop = id },
            },
        };
        return .{
            .reply = .{ .text = try self.gpa.dupe(u8, reply.text), .is_error = reply.is_error },
        };
    }

    /// The answer to a TaskStop of background task `id`, owned by the caller. After `.stopped`
    /// the host has stopped it and recorded `.stopped` with `endTask` and `taskNotice`, which
    /// send no notice. `.ended` means it ended before the stop, with its end not recorded yet,
    /// and its notice still follows.
    pub fn finishTaskStop(
        self: *Workspace,
        id: [9]u8,
        outcome: StopOutcome,
    ) error{OutOfMemory}!Result {
        // `prepareTaskStop` found it, and a background task stays.
        const b = self.tasks.background(id).?;
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const reply: Reply = switch (outcome) {
            .stopped => .{ .text = try tasks.stopped(arena, &id, b.command), .is_error = false },
            .ended => |end| .{ .text = try tasks.notRunning(arena, &id, end), .is_error = true },
        };
        return .{ .text = try self.gpa.dupe(u8, reply.text), .is_error = reply.is_error };
    }

    /// The stall notice of background task `id`, whose task file ends in `tail`, read as
    /// `fileTail` reads it, owned by the caller. The host checks
    /// `tasks.prompting` and sends it once per task. Null for a task that is not in the background.
    pub fn stallNotice(self: *Workspace, id: [9]u8, tail: []const u8) error{OutOfMemory}!?[]u8 {
        const b = self.tasks.background(id) orelse return null;
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        return try self.gpa.dupe(u8, try tasks.stall(arena_state.allocator(), b.task, tail));
    }

    /// The stall notice of background task `id` when the tail of its task file, read through
    /// `files` as `fileTail` reads it, ends at a prompt (`tasks.prompting`),
    /// owned by the caller. Null otherwise. For a host that reads the file through `Fs`, as the
    /// JavaScript hosts do. The native host reads the tail in its pump and calls `stallNotice`.
    pub fn promptNotice(self: *Workspace, files: Fs, id: [9]u8) error{OutOfMemory}!?[]u8 {
        const b = self.tasks.background(id) orelse return null;
        const path = b.task.output orelse return null;
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        var call: Call = .{ .ws = self, .fs = files, .arena = arena_state.allocator() };
        const output = try call.fileTail(path) orelse return null;
        const tail = try tasks.withoutEscapes(call.arena, try lossy(call.arena, output.tail));
        if (!try tasks.prompting(call.arena, tail)) return null;
        return try self.gpa.dupe(u8, try tasks.stall(call.arena, b.task, tail));
    }

    /// Whether a background task runs or has an end not reported yet. The host's hold waits
    /// while it does.
    pub fn busy(self: *const Workspace) bool {
        return self.tasks.busy();
    }

    fn remember(
        self: *Workspace,
        path: []const u8,
        modified: i64,
        view: View,
    ) Allocator.Error!void {
        if (self.seen.getPtr(path)) |entry| {
            entry.* = .{ .modified = modified, .view = view };
            return;
        }
        if (self.seen.count() >= max_seen) {
            self.gpa.free(self.seen.keys()[0]);
            self.seen.orderedRemoveAt(0);
        }
        const key = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(key);
        try self.seen.put(self.gpa, key, .{ .modified = modified, .view = view });
    }
};

/// What the host knows about a Bash call that the input does not say.
pub const TaskFacts = struct {
    /// The tool_use id of the call.
    call_id: []const u8,
    /// The host's temporary directory: `TMPDIR`, else `/tmp`.
    temp_dir: []const u8,
    /// The session id, or `local` without one.
    session: []const u8,
    /// Fresh random bytes for the task id.
    random: [8]u8,
    /// The host serves background tasks: it keeps a moved or `run_in_background` command
    /// running after the call, ends it at `Plan.limit_ms`, reports its end with `endTask` and
    /// `taskNotice`, and stops it when the turn ends.
    background: bool = false,
};

/// A TaskStop call either ends at its checks or needs the host to stop background task `stop`.
pub const TaskStop = union(enum) {
    reply: Workspace.Result,
    stop: [9]u8,
};

/// What the host found when it went to stop a task.
pub const StopOutcome = union(enum) {
    /// It was running and is now stopped.
    stopped,
    /// It had already ended this way.
    ended: tasks.End,
};

/// What the host does when a background task ends, from `endTask`.
pub const Ended = struct {
    /// Appended to the task file.
    exit_line: []const u8,
    /// Deleted, for a command moved to the background.
    marker: ?[]const u8,
};

/// A Bash call either ends at its input checks or needs the host to run a command.
pub const Prepared = union(enum) {
    reply: Workspace.Result,
    plan: Plan,
    /// The task id is taken. Prepare again with new random bytes.
    retry,
};

/// What the host runs for a Bash call: `bash -c <script>` in `cwd`, with stdin closed, stdout
/// and stderr on separate pipes, in its own process group, with the environment from
/// `childEnvironment`. It keeps the first `max_stream_bytes` of each stream and notes whether
/// more came. When `timeout_ms` passes it kills the group. After a command that did not time
/// out it reads `marker` for the new working directory, then deletes it.
///
/// The host also creates the directory of `output` with mode 0700 and the file `output`, and
/// appends every chunk of both streams to it in arrival order, before the stream cap. When the
/// total would pass `output_cap` it writes `output_cap_marker` instead, stops writing, kills the
/// group, and reports `capped`. If the file cannot be created the host runs the command without
/// it. After `finishBash` it deletes `output` unless the result says to keep it.
///
/// With `background` the host starts the command, answers `finishBash(.started)` at once, and
/// keeps it running until it ends or `limit_ms` passes. Without it, at `timeout_ms` the host
/// kills a `kill_on_timeout` command and reports `timed_out`. It moves any other to the
/// background with `finishBash(.moved)`, which then runs at most `limit_ms` more.
pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    /// The workspace's table, which tracks `task` until `deinit`. Borrowed.
    table: *tasks.Table,
    task: [9]u8,
    call_id: []const u8,
    script: []const u8,
    cwd: []const u8,
    timeout_ms: u64,
    /// The task file.
    output: []const u8,
    /// Where the script writes its final working directory.
    marker: []const u8,
    description: ?[]const u8 = null,
    /// `run_in_background`: the script is the command itself and `cwd` the workspace root.
    background: bool = false,
    /// The timeout stops the command. Otherwise a command at its timeout moves to the background.
    kill_on_timeout: bool = true,
    /// The background limit: from the start with `background`, from the move otherwise.
    limit_ms: u64 = tasks.moved_limit_ms,
    /// The `timeout` the call asked for, before clamping.
    requested_ms: u64 = default_timeout_ms,
    max_stream_bytes: u32 = max_stream_bytes,
    /// A call from a Code Mode cell: the command runs unwrapped in the workspace root and the
    /// result is a JSON value (`nestedValue`).
    nested: bool = false,
    output_cap: u64 = tasks.output_cap_bytes,
    output_cap_marker: []const u8 = tasks.output_cap_marker,

    /// Frees the plan and forgets its task unless it went to the background, since a foreground
    /// task has nothing left to report once it ends.
    pub fn deinit(plan: *Plan) void {
        plan.table.removeForeground(plan.task);
        plan.arena.deinit();
        plan.* = undefined;
    }
};

/// How the shell ended.
pub const Status = union(enum) {
    exited: i32,
    signal: u32,
    /// Stopped, or anything else the host cannot name.
    unknown,
};

/// What a planned command did. The bytes are borrowed for the `finishBash` call.
pub const ShellOutput = struct {
    /// The first `Plan.max_stream_bytes` of each stream, as the bytes came.
    stdout: []const u8,
    stderr: []const u8,
    status: Status,
    /// The timeout killed the group. The result then shows the head of the task file.
    timed_out: bool,
    /// The task file reached `Plan.output_cap`, which killed the group.
    capped: bool,
    /// More output came than was kept.
    stdout_cut: bool,
    stderr_cut: bool,
    /// The marker file's contents, or null when the script did not write it.
    cwd: ?[]const u8,
};

pub const ShellOutcome = union(enum) {
    ran: ShellOutput,
    /// A `background` plan's command started.
    started,
    /// A foreground command reached its timeout and keeps running in the background.
    moved,
    /// The host could not run or wait for the command. The text follows "command executor: ".
    failed: []const u8,
};

/// The variables a Bash command starts with.
pub const Environment = struct { names: []const []const u8, values: []const []const u8 };

/// The command's environment: the host's variables with the sensitive
/// ones dropped, the normalized ones applied, and `SHELL` defaulted, in the host's order. The
/// slices are allocated in `arena` and borrow the host's strings.
pub fn childEnvironment(
    arena: Allocator,
    names: []const []const u8,
    values: []const []const u8,
) Allocator.Error!Environment {
    assert(names.len == values.len);
    var map: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    try map.ensureTotalCapacity(arena, names.len + normalized_environment.len + 1);
    for (names, values) |name, value| {
        if (sensitive(name)) continue;
        map.putAssumeCapacity(name, value);
    }
    for (normalized_environment) |pair| map.putAssumeCapacity(pair[0], pair[1]);
    if (!map.contains("SHELL")) map.putAssumeCapacity("SHELL", "/bin/bash");
    return .{ .names = map.keys(), .values = map.values() };
}

/// `Failed` carries the error text in `Call.message`.
const Failure = error{ OutOfMemory, Failed };
const Reply = struct { text: []const u8, is_error: bool };

/// One tool call. Everything it allocates lives in `arena` and is freed when the call returns.
const Call = struct {
    ws: *Workspace,
    fs: Fs,
    arena: Allocator,
    message: []const u8 = "",

    fn fail(c: *Call, comptime fmt: []const u8, args: anytype) Failure {
        c.message = try c.arena.print(fmt, args);
        return error.Failed;
    }

    fn failed(c: *Call, text: []const u8) Reply {
        _ = c;
        return .{ .text = text, .is_error = true };
    }

    fn dispatch(c: *Call, name: []const u8, input: []const u8) error{OutOfMemory}!Reply {
        const tool = std.meta.stringToEnum(Tool, name) orelse
            return c.failed(try unavailable(c.arena, name));
        if (tool == .Bash) return c.failed(
            "Bash needs the host's shell: call prepareBash, run the plan, then call finishBash.",
        );
        const value = switch (try c.admit(tool, input)) {
            .reply => |reply| return reply,
            .value => |value| value,
        };
        if (tool == .TaskStop) return switch (try c.taskStop(value)) {
            .reply => |reply| reply,
            // Only a host that runs background tasks has one to stop.
            .stop => c.failed(
                "TaskStop needs the host's processes: call prepareTaskStop, stop the task, then " ++
                    "call finishTaskStop.",
            ),
        };
        const result = switch (tool) {
            .Bash, .TaskStop => unreachable, // handled above
            .Read => c.read(value),
            .Write => c.write(value),
            .Edit => c.edit(value),
        };
        return result catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A file tool error goes back wrapped in `<tool_use_error>`.
            error.Failed => c.failed(
                try c.arena.print("<tool_use_error>{s}</tool_use_error>", .{c.message}),
            ),
        };
    }

    const Admitted = union(enum) { reply: Reply, value: json.Value };

    /// The input must parse and match the tool's schema.
    fn admit(c: *Call, tool: Tool, input: []const u8) error{OutOfMemory}!Admitted {
        var value = json.parseFromSliceLeaky(json.Value, c.arena, input, .{
            .duplicate_field_behavior = .use_last,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .reply = c.failed(try unparsed(c.arena, @tagName(tool), input)) },
        };
        if (try validate(c.arena, tool, &value)) |issues| {
            return .{
                .reply = c.failed(
                    try c.arena.print(
                        "<tool_use_error>InputValidationError: {s}</tool_use_error>",
                        .{issues},
                    ),
                ),
            };
        }
        return .{ .value = value };
    }

    fn field(c: *Call, fields: json.ObjectMap, key: []const u8) Failure![]const u8 {
        if (fields.get(key)) |value| if (value == .string) return value.string;
        return c.fail("missing or invalid {s}", .{key});
    }

    fn checkKeys(
        c: *Call,
        tool: Tool,
        value: json.Value,
        comptime not_object: []const u8,
    ) Failure!json.ObjectMap {
        const fields = switch (value) {
            .object => |object| object,
            else => return c.fail(not_object, .{}),
        };
        const allowed: []const []const u8 = switch (tool) {
            .Read => &.{ "file_path", "offset", "limit", "pages", "allow_large" },
            .Write => &.{ "file_path", "content" },
            .Edit => &.{ "file_path", "old_string", "new_string", "replace_all" },
            .Bash => &.{
                "command",
                "description",
                "timeout",
                "run_in_background",
                "dangerouslyDisableSandbox",
            },
            .TaskStop => &.{ "task_id", "shell_id" },
        };
        for (fields.keys()) |key| {
            if (!oneOf(key, allowed)) return switch (tool) {
                .Bash => c.fail("unsupported Bash option: {s}", .{key}),
                .TaskStop => c.fail("unsupported task option: {s}", .{key}),
                else => c.fail("unsupported {t} option: {s}", .{ tool, key }),
            };
        }
        return fields;
    }

    // Paths.

    /// The canonical working directory: the root, canonicalized.
    fn base(c: *Call) Allocator.Error![]const u8 {
        return (try c.canonical(c.ws.root)).found orelse c.ws.root;
    }

    fn resolve(c: *Call, text: []const u8) Failure![]const u8 {
        if (text.len == 0) return c.fail("file path is empty", .{});
        return join(c.arena, try c.base(), text);
    }

    const Canonical = struct {
        found: ?[]const u8 = null,
        missing: bool = false,
        err: ?[]const u8 = null,
    };

    /// The canonical path: every link resolved, or why it cannot be.
    fn canonical(c: *Call, path: []const u8) Allocator.Error!Canonical {
        return switch (try c.fs.realPath(c.arena, path)) {
            .ok => |real| .{ .found = real },
            .not_found => .{ .missing = true },
            .failed => |text| .{ .err = text },
        };
    }

    fn statOf(c: *Call, path: []const u8) Allocator.Error!?fs.Stat {
        return switch (try c.fs.stat(c.arena, path, true)) {
            .ok => |stat| stat,
            .not_found, .failed => null,
        };
    }

    fn kindOf(c: *Call, path: []const u8) Allocator.Error!?fs.Kind {
        return if (try c.statOf(path)) |stat| stat.kind else null;
    }

    fn modified(c: *Call, path: []const u8) Allocator.Error!?i64 {
        return if (try c.statOf(path)) |stat| stat.mtime_ns else null;
    }

    fn isSymlink(c: *Call, path: []const u8) Allocator.Error!bool {
        return switch (try c.fs.stat(c.arena, path, false)) {
            .ok => |stat| stat.kind == .sym_link,
            .not_found, .failed => false,
        };
    }

    /// The canonical path of an existing regular file.
    fn file(c: *Call, text: []const u8) Failure![]const u8 {
        const found = try c.canonical(try c.resolve(text));
        const real = found.found orelse return c.fail(
            "path: {s}",
            .{found.err orelse fs.not_found_text},
        );
        if (try c.kindOf(real) != .file) return c.fail("path is not a regular file", .{});
        return real;
    }

    /// The error for a file that does not exist, with a hint when one is near.
    fn missing(c: *Call, path: []const u8) Allocator.Error![]const u8 {
        const where = try c.base();
        const text = try c.arena.print(
            "File does not exist. Note: your current working directory is {s}.",
            .{where},
        );
        const suggestion = (try c.beside(path)) orelse (try c.similar(path)) orelse return text;
        return c.arena.print("{s} Did you mean {s}?", .{ text, suggestion });
    }

    /// The same relative path under the working directory.
    fn beside(c: *Call, path: []const u8) Allocator.Error!?[]const u8 {
        const where = try c.base();
        const parent_of_base = parent(where) orelse return null;
        var full = path;
        if (parent(path)) |directory| if (fileName(path)) |name| {
            if ((try c.canonical(directory)).found) |real| full = try join(c.arena, real, name);
        };
        const rest = stripPrefix(full, parent_of_base) orelse return null;
        if (rest.len == 0 or stripPrefix(full, where) != null) return null;
        const candidate = try join(c.arena, where, rest);
        if (try c.statOf(candidate) == null) return null;
        return candidate;
    }

    /// A sibling with the same stem and another extension.
    fn similar(c: *Call, path: []const u8) Allocator.Error!?[]const u8 {
        const name = fileName(path) orelse return null;
        const wanted = stem(name);
        const directory = parent(path) orelse return null;
        const names = switch (try c.fs.list(c.arena, directory)) {
            .ok => |names| names,
            .not_found, .failed => return null,
        };
        for (names) |entry| {
            if (std.mem.eql(u8, entry, name)) continue;
            if (!std.mem.eql(u8, stem(entry), wanted)) continue;
            if (extension(entry)) |ext| if (!plainExtension(ext)) continue;
            return entry;
        }
        return null;
    }

    // Read.

    fn read(c: *Call, value: json.Value) Failure!Reply {
        const fields = try c.checkKeys(.Read, value, "Read input must be an object");
        if (fields.get("allow_large")) |v| if (v != .bool) return c.fail(
            "allow_large must be a boolean",
            .{},
        );
        const file_path = try c.field(fields, "file_path");
        if (try binary(c.arena, file_path)) |ext| return c.fail(
            "This tool cannot read binary files. The file appears to be a binary {s} file. Use " ++
                "a skill for this file type if one is available, or a shell command or script " ++
                "that can read the format.",
            .{ext},
        );
        const path = try c.resolve(file_path);
        const found = try c.canonical(path);
        if (found.missing) return c.failed(try c.missing(path));
        if (found.found) |real| if (try c.kindOf(real) == .directory)
            return c.failed(
                try c.arena.print("EISDIR: illegal operation on a directory, read '{s}'", .{path}),
            );
        const real = try c.file(file_path);
        const reply = c.media(real, fields) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => return c.failed(c.message),
        };
        return reply orelse c.readText(fields, file_path, real) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => return c.failed(c.message),
        };
    }

    /// The result for an image, a PDF, or a notebook, or null for a text file. A name decides, and
    /// the first bytes of a file whose name says nothing.
    fn media(c: *Call, real: []const u8, fields: json.ObjectMap) Failure!?Reply {
        var prefix: [16]u8 = undefined;
        const got = try c.fs.read(c.arena, real, 0, &prefix);
        const head = switch (got) {
            .ok => |n| prefix[0..n],
            .not_found, .failed => return c.fail("read: {s}", .{fs.problem(got)}),
        };
        const ext = try std.ascii.allocLowerString(
            c.arena,
            extension(fileName(real) orelse "") orelse "",
        );
        if (std.mem.eql(u8, ext, "ipynb")) return try c.notebook(real);
        if (std.mem.eql(u8, ext, "pdf") or std.mem.startsWith(u8, head, "%PDF-"))
            return try c.pdf(real, fields);
        const named = oneOf(ext, &.{ "png", "jpg", "jpeg", "gif", "webp" });
        if (!named and media_mod.kindOf(head) == null) return null;
        return try c.image(real, head);
    }

    fn image(c: *Call, real: []const u8, head: []const u8) Failure!Reply {
        if (head.len == 0) return c.fail("Image file is empty: {s}", .{real});
        const kind = media_mod.kindOf(head) orelse return c.fail(
            "File has an image extension but its content is not a valid PNG/JPEG/GIF/WebP. " ++
                "Detected: {s}. This usually means a download saved an error/login page instead " ++
                "of the image. Use `file \"{s}\"` to confirm, or read it as text with Bash " ++
                "(e.g. `head -c 500`).",
            .{ try media_mod.detected(c.arena, try c.bytesOf(real, 64)), real },
        );
        // Every header but a JPEG's with long metadata lies in the first bytes.
        const bytes = try c.bytesOf(real, media_mod.max_image_bytes + 1);
        const size = media_mod.sizeOf(kind, bytes) orelse return c.fail(
            "Unable to resize image \u{2014} image processing is unavailable and dimensions could " ++
                "not be read from the file header. Please convert the image to PNG, JPEG, GIF, " ++
                "or WebP.",
            .{},
        );
        const side = @max(size.width, size.height);
        if (side > media_mod.max_side or bytes.len > media_mod.max_image_bytes) return c.fail(
            "The image is {d}x{d} pixels{s}, and a read returns at most {d} pixels a side and {s}. " ++
                "Make a smaller copy with Bash and read that, for example with `magick IN " ++
                "-resize {d}x{d} OUT.jpg` or, on macOS, `sips -s format jpeg -Z {d} IN --out " ++
                "OUT.jpg`.",
            .{
                size.width,
                size.height,
                if (bytes.len > media_mod.max_image_bytes) " and too large a file" else "",
                media_mod.max_side,
                try sizeText(c.arena, media_mod.max_image_bytes),
                media_mod.max_side,
                media_mod.max_side,
                media_mod.max_side,
            },
        );
        var items: media_mod.Items = .{ .arena = c.arena };
        try items.image(kind, bytes);
        return .{ .text = try items.finish(), .is_error = false };
    }

    fn pdf(c: *Call, real: []const u8, fields: json.ObjectMap) Failure!Reply {
        const bytes = try c.bytesOf(real, media_mod.max_pdf_bytes + 1);
        if (bytes.len == 0) return c.fail("PDF file is empty: {s}", .{real});
        if (!std.mem.startsWith(u8, bytes, "%PDF-")) return c.fail(
            "File is not a valid PDF (missing %PDF- header): {s}",
            .{real},
        );
        const text_hint = "Use Bash to read parts of it as text, for example with `pdftotext -f 1 " ++
            "-l 5 FILE -`.";
        if (fields.get("pages") != null) return c.fail(
            "zeptos reads a PDF whole and takes no pages. Leave out pages for a PDF of at most " ++
                "{d} pages. " ++ text_hint,
            .{media_mod.max_pages},
        );
        const pages = media_mod.pagesOf(bytes);
        if (pages) |n| if (n > media_mod.max_pages) return c.fail(
            "The PDF has {d} pages, more than the {d} a read returns. " ++ text_hint,
            .{ n, media_mod.max_pages },
        );
        const most = if (pages == null) media_mod.max_uncounted_bytes else media_mod.max_pdf_bytes;
        if (bytes.len > most) return c.fail(
            "The PDF is larger than the {s} a read returns{s}. " ++ text_hint,
            .{
                try sizeText(c.arena, most),
                if (pages == null) " when it does not name its page count" else "",
            },
        );
        var items: media_mod.Items = .{ .arena = c.arena };
        try items.text(try c.arena.print(
            "PDF file read: {s} ({s})",
            .{ real, try sizeText(c.arena, bytes.len) },
        ));
        try items.pdf(bytes);
        return .{ .text = try items.finish(), .is_error = false };
    }

    fn notebook(c: *Call, real: []const u8) Failure!Reply {
        const modified_ns = try c.modified(real) orelse 0;
        const bytes = try c.bytesOf(real, max_notebook_bytes + 1);
        if (bytes.len > max_notebook_bytes) return c.fail(
            "Notebook file is larger than {s}. " ++ notebook_hint,
            .{try sizeText(c.arena, max_notebook_bytes)},
        );
        // The result leaves out the JSON around the cells, so an Edit still names the file unread.
        const view: View = .{ .whole = digest(bytes) };
        var items = switch (try media_mod.notebook(c.arena, bytes)) {
            .failed => |text| return c.fail("{s}", .{text}),
            .items => |items| items orelse {
                try c.ws.remember(real, modified_ns, view);
                return .{ .text = "(Read completed with no output)", .is_error = false };
            },
        };
        const text = try items.finish();
        if (text.len > max_read_bytes) return c.fail(
            "Notebook content ({s}) exceeds maximum allowed size ({s}). " ++ notebook_hint,
            .{ try sizeText(c.arena, text.len), try sizeText(c.arena, max_read_bytes) },
        );
        const tokens = (text.len + bytes_per_token - 1) / bytes_per_token;
        if (tokens > max_read_tokens) return c.fail(
            "File content ({d} tokens) exceeds maximum allowed tokens ({d}). " ++ notebook_hint,
            .{ tokens, max_read_tokens },
        );
        try c.ws.remember(real, modified_ns, view);
        return .{ .text = text, .is_error = false };
    }

    /// The first `most` bytes of a file.
    fn bytesOf(c: *Call, real: []const u8, most: u32) Failure![]const u8 {
        assert(most > 0);
        const size = (try c.statOf(real) orelse
            return c.fail("read: {s}", .{fs.not_found_text})).size;
        const buffer = try c.arena.alloc(u8, @intCast(@min(size, most)));
        var len: u32 = 0;
        // Each read returns a byte or ends the loop.
        while (len < buffer.len) {
            const got = try c.fs.read(c.arena, real, len, buffer[len..]);
            const count = switch (got) {
                .ok => |n| n,
                .not_found, .failed => return c.fail("read: {s}", .{fs.problem(got)}),
            };
            if (count == 0) break;
            len += count;
        }
        assert(len <= most);
        return buffer[0..len];
    }

    /// A read's byte and token caps, the defaults unless a room raises them.
    const Limits = struct { bytes: u64 = max_read_bytes, tokens: u64 = max_read_tokens };

    fn readText(
        c: *Call,
        fields: json.ObjectMap,
        file_path: []const u8,
        real: []const u8,
    ) Failure!Reply {
        if (fields.get("pages") != null) return c.fail(
            "pages is only applicable to PDF files",
            .{},
        );
        const stat_outcome = try c.fs.stat(c.arena, real, true);
        const stat = switch (stat_outcome) {
            .ok => |stat| stat,
            .not_found, .failed => return c.fail("read: {s}", .{fs.problem(stat_outcome)}),
        };
        const size = stat.size;
        const offset: u64 = if (fields.get("offset")) |v|
            @intCast(@max(asI64(v) orelse return c.fail("invalid offset", .{}), 0))
        else
            1;
        const limit: ?u64 = if (fields.get("limit")) |v| blk: {
            const n = asU64(v) orelse return c.fail("invalid limit", .{});
            break :blk if (n > 0) n else null;
        } else null;
        const opted = if (fields.get("allow_large")) |v| v == .bool and v.bool else false;
        // A room above the default token cap raises both limits for a read that opts in, and the
        // hint names whether opting in would fit. A line past the selected-bytes bound is cut at
        // the bound as it is read, so its hint compares the bytes read to there, which keeps the
        // read bounded.
        const room = c.ws.read_room;
        const raised: ?Limits = if (room) |r| if (r > max_read_tokens) .{
            .bytes = @max(r *| (bytes_per_token * 3), max_read_bytes),
            .tokens = r,
        } else null else null;
        const limits: Limits = if (opted) raised orelse .{} else .{};
        const Hint = struct {
            room: ?u64,
            raised: ?Limits,
            opted: bool,
            fn of(h: @This(), bytes: ?u64, tokens: ?u64) []const u8 {
                if (h.room == null) return if (h.opted) allow_large_unavailable else "";
                const r = if (h.opted) return too_large_for_room else h.raised orelse
                    return too_large_for_room;
                if ((bytes == null or bytes.? <= r.bytes) and (tokens == null or
                    tokens.? <= r.tokens)) return fits_with_allow_large;
                return too_large_for_room;
            }
        };
        const hint: Hint = .{ .room = room, .raised = raised, .opted = opted };
        if (limit == null and size > limits.bytes) return c.fail(
            "File content ({s}) exceeds maximum allowed size ({s}). Use offset and limit " ++
                "parameters to read specific portions of the file, or search for specific " ++
                "content instead of reading the whole file.{s}",
            .{
                try sizeText(c.arena, size),
                try sizeText(c.arena, limits.bytes),
                hint.of(size, null),
            },
        );
        const most = @max(max_selected, if (opted) if (raised) |r| r.bytes else 0 else 0);
        const start = offset -| 1;
        const end: ?u64 = if (limit) |n| start +| n else null;

        var r: LineReader = .{
            .c = c,
            .path = real,
            .buffer = try c.arena.alloc(u8, read_chunk_bytes),
        };

        // The selected lines joined with "\n", and where each one starts.
        var content: std.ArrayList(u8) = .empty;
        var starts: std.ArrayList(u64) = .empty;
        var line: std.ArrayList(u8) = .empty;
        var total: u64 = 0;
        var newline_ended = false;
        const over_range = "The requested line range contains over {s} of text, more than a " ++
            "read can return. Use a smaller limit \u{2014} or, if a single line is this large, " ++
            "no limit will fit it: search for specific content instead.{s}";
        while (true) {
            const selected = total >= start and (end == null or total < end.?);
            line.clearRetainingCapacity();
            // Room for the rest of `most`, plus the separator, a CR, and a BOM.
            const next = (if (selected) r.next(
                &line,
                most - content.items.len + 5,
            ) else r.next(null, 0)) catch |err| switch (err) {
                error.TooLong => return c.fail(
                    over_range,
                    .{
                        try sizeText(c.arena, most),
                        hint.of(content.items.len + line.items.len, null),
                    },
                ),
                error.OutOfMemory, error.Failed => |e| return e,
            };
            if (!next.delimited and next.len == 0) break;
            newline_ended = next.delimited;
            if (selected) try c.keepLine(&content, &starts, line.items, next.delimited, total == 0);
            if (limit != null and content.items.len > most)
                return c.fail(
                    over_range,
                    .{ try sizeText(c.arena, most), hint.of(content.items.len, null) },
                );
            total += 1;
        }
        // A file that ends with a newline reads with one empty line after it.
        if (newline_ended) {
            if (total >= start and (end == null or total < end.?)) try c.keepLine(
                &content,
                &starts,
                "",
                false,
                false,
            );
            total += 1;
        }

        const lines = Lines{ .content = content.items, .starts = starts.items };
        const first = @max(offset, 1);
        const whole = start == 0 and (end == null or end.? >= total);
        const tokens = std.math.divCeil(
            u64,
            content.items.len,
            bytes_per_token,
        ) catch unreachable;
        assert(tokens * bytes_per_token >= content.items.len);
        var banner: ?[]const u8 = null;
        var shown: u64 = lines.len();
        var text: []const u8 = content.items;
        if (tokens > limits.tokens) {
            if (offset > 1 or limit != null) return c.fail(
                "File content ({d} tokens) exceeds maximum allowed tokens ({d}). Use offset and " ++
                    "limit parameters to read specific portions of the file, or search for " ++
                    "specific content instead of reading the whole file.{s}",
                .{ tokens, limits.tokens, hint.of(null, tokens) },
            );
            const reason = if (opted and limits.tokens > max_read_tokens)
                try c.arena.print("allow_large had room for {d} tokens this turn", .{limits.tokens})
            else
                try c.arena.print("cap {d}", .{max_read_tokens});
            const page_hint = hint.of(null, tokens);
            const cap: f64 = @floatFromInt(max_read_tokens);
            const tokens_f: f64 = @floatFromInt(@max(tokens, 1));
            const per_token = @max(@as(f64, @floatFromInt(text.len)) / tokens_f, 0.5);
            const line_count: f64 = @floatFromInt(lines.len());
            var count = std.math.clamp(
                floorToU64(line_count * cap / tokens_f * 0.85),
                1,
                @max(lines.len(), 1),
            );
            var page = lines.prefix(@min(count, lines.len()));
            for (0..6) |_| {
                if (estimate(page, per_token) <= cap or count <= 1) break;
                count = @max(floorToU64(@as(f64, @floatFromInt(count)) * 0.7), 1);
                page = lines.prefix(count);
            }
            if (estimate(page, per_token) > cap or rustTrim(page).len == 0) {
                var chars = @max(floorToU64(cap * per_token * 0.85), 1);
                for (0..6) |_| {
                    page = floorCharPrefix(text, chars);
                    if (estimate(page, per_token) <= cap) break;
                    chars = @max(floorToU64(@as(f64, @floatFromInt(chars)) * 0.7), 1);
                }
                banner = try c.arena.print(
                    "{s}{s}: showing the first {d} of {d} characters ({d} tokens, {s}); this " ++
                        "file has very long lines and cannot be paginated by line. Use Grep to " ++
                        "find a specific section, or Read with offset/limit to page through " ++
                        "it.{s} Do NOT answer from this excerpt alone if the answer may be " ++
                        "elsewhere in the file.]",
                    .{
                        truncated_prefix,
                        file_path,
                        codepoints(page),
                        codepoints(text),
                        tokens,
                        reason,
                        page_hint,
                    },
                );
                shown = std.mem.countScalar(u8, page, '\n') + 1;
            } else {
                shown = count;
                if (count < total) banner = try c.arena.print(
                    "{s}{s}: showing lines 1-{d} of {d} total ({d} tokens, {s}). Call Read with " ++
                        "offset={d} limit={d} for the next page, or Grep to find a specific " ++
                        "section.{s} Do NOT answer from this page alone if the answer may be " ++
                        "further in the file.]",
                    .{
                        truncated_prefix,
                        file_path,
                        count,
                        total,
                        tokens,
                        reason,
                        count + 1,
                        count,
                        page_hint,
                    },
                );
            }
            text = page;
        }

        var out: std.ArrayList(u8) = .empty;
        if (text.len != 0 or (shown >= 1 and total > 1)) {
            var it = std.mem.splitScalar(u8, text, '\n');
            var index: u64 = 0;
            while (it.next()) |part| : (index += 1) {
                if (index != 0) try out.append(c.arena, '\n');
                try out.print(c.arena, "{d}\t{s}", .{ first + index, part });
            }
        } else if (shown >= 1 or total == 0) {
            try out.appendSlice(
                c.arena,
                "<system-reminder>Warning: the file exists but the contents are " ++
                    "empty.</system-reminder>",
            );
        } else {
            try out.print(
                c.arena,
                "<system-reminder>Warning: the file exists but is shorter than the provided " ++
                    "offset ({d}). The file has {d} lines.</system-reminder>",
                .{ first, total },
            );
        }
        if (banner) |b| try out.print(c.arena, "\n<system-reminder>{s}</system-reminder>", .{b});

        const paged = (if (fields.get("limit")) |v| (asU64(v) orelse 0) > 0 else false) or
            (if (fields.get("offset")) |v| (asI64(v) orelse 0) > 1 else false);
        const view: View = if (whole and banner == null)
            .{ .current = try c.digestFile(real) }
        else if (paged) .part else .truncated;
        try c.ws.remember(real, stat.mtime_ns, view);
        return .{ .text = out.items, .is_error = false };
    }

    /// Appends one line without its `\n` or `\r\n`, with the BOM rule of a first line.
    fn keepLine(
        c: *Call,
        content: *std.ArrayList(u8),
        starts: *std.ArrayList(u64),
        raw: []const u8,
        delimited: bool,
        first_line: bool,
    ) Failure!void {
        var text = raw;
        if (delimited and std.mem.endsWith(u8, text, "\r")) text = text[0 .. text.len - 1];
        if (first_line and std.mem.startsWith(u8, text, "\u{feff}")) text = text[3..];
        if (!std.unicode.utf8ValidateSlice(text)) return c.fail(
            "read: stream did not contain valid UTF-8",
            .{},
        );
        if (starts.items.len != 0) try content.append(c.arena, '\n');
        try starts.append(c.arena, content.items.len);
        try content.appendSlice(c.arena, text);
    }

    /// One chunk of a file at `offset`, or a "read: " failure.
    fn readAt(c: *Call, path: []const u8, offset: u64, buffer: []u8) Failure!u64 {
        const got = try c.fs.read(c.arena, path, offset, buffer);
        return switch (got) {
            .ok => |n| n,
            .not_found, .failed => c.fail("read: {s}", .{fs.problem(got)}),
        };
    }

    fn digestFile(c: *Call, path: []const u8) Failure!u64 {
        const buffer = try c.arena.alloc(u8, read_chunk_bytes);
        var hasher: std.hash.Wyhash = .init(0);
        var offset: u64 = 0;
        while (true) {
            const n = try c.readAt(path, offset, buffer);
            if (n == 0) break;
            // `Fs.read` returns at most `buffer.len` bytes.
            hasher.update(buffer[0..@intCast(n)]);
            offset += n;
        }
        return hasher.final();
    }

    fn readAll(c: *Call, path: []const u8) Failure![]const u8 {
        var bytes: std.ArrayList(u8) = .empty;
        while (true) {
            try bytes.ensureUnusedCapacity(c.arena, read_chunk_bytes);
            const n = try c.readAt(path, bytes.items.len, bytes.unusedCapacitySlice());
            if (n == 0) break;
            // `Fs.read` returns at most the unused capacity it was given.
            bytes.items.len += @intCast(n);
            assert(bytes.items.len <= bytes.capacity);
        }
        if (!std.unicode.utf8ValidateSlice(bytes.items)) return c.fail(
            "read: stream did not contain valid UTF-8",
            .{},
        );
        return bytes.items;
    }

    // Write and Edit.

    fn write(c: *Call, value: json.Value) Failure!Reply {
        const fields = try c.checkKeys(.Write, value, "workspace input must be an object");
        const content = try c.field(fields, "content");
        const file_path = try c.field(fields, "file_path");
        const refusal = try c.link(file_path);
        if (refusal) |text| if (try c.kindOf(try c.resolve(file_path)) == null) return c.failed(
            text,
        );
        const path = try c.writeTarget(file_path);
        const existed = try c.kindOf(path) != null;
        const seen = c.ws.seen.get(path);
        if (existed) if (seen) |s| {
            if (s.view == .truncated) return c.fail(not_read, .{});
            if (try c.modified(path)) |now| if (now > s.modified) {
                const current = try c.digestFile(path);
                if (!knows(s.view, current)) return c.fail(modified_since_read, .{});
            };
        } else if (c.ws.resumed) return c.fail(not_read, .{});
        if (refusal) |text| return c.failed(text);
        try c.atomicWrite(path, content);
        try c.see(path, .{ .current = digest(content) });
        return .{ .text = if (existed)
            try c.arena.print(
                "The file {s} has been updated successfully.{s}",
                .{ file_path, file_state },
            )
        else
            try c.arena.print(
                "File created successfully at: {s}{s}",
                .{ file_path, file_state },
            ), .is_error = false };
    }

    fn edit(c: *Call, value: json.Value) Failure!Reply {
        const fields = try c.checkKeys(.Edit, value, "workspace input must be an object");
        const file_path = try c.field(fields, "file_path");
        const change: Edit = .{
            .old = try c.field(fields, "old_string"),
            .new = try c.field(fields, "new_string"),
            .replace_all = if (fields.get("replace_all")) |v|
                (if (v == .bool) v.bool else return c.fail("invalid replace_all", .{}))
            else
                false,
        };
        const target = try c.resolve(file_path);
        const found = try c.canonical(target);
        if (found.missing) {
            if (!change.creates()) return c.fail("{s}", .{try c.missing(target)});
            const updated = try change.apply(c, "");
            if (try c.link(file_path)) |text| return c.failed(text);
            const path = try c.writeTarget(file_path);
            try c.atomicWrite(path, updated);
            try c.see(path, .{ .current = digest(updated) });
            return .{
                .text = try edited(c.arena, file_path, change.replace_all, .current),
                .is_error = false,
            };
        }
        if (found.found) |real| if (try c.kindOf(real) == .directory)
            return c.fail(
                "Error calling tool (Edit): EISDIR: illegal operation on a directory, read",
                .{},
            );
        const existing = try c.file(file_path);
        const content = try c.readAll(existing);
        const current = digest(content);
        const seen = c.ws.seen.get(existing);
        const stale = if (seen) |s| (if (try c.modified(
            existing,
        )) |now| now > s.modified else false) and !knows(s.view, current) else false;
        // Claude Code edits a file's text with each `\r\n` read as `\n`, as Read shows it, and
        // writes every line ending back as `\r\n` when those were the most.
        const crlf = crlfMost(content);
        const lf = try lfOnly(c.arena, content);
        const applied = change.apply(c, lf) catch |err| switch (err) {
            error.Failed => if (stale and change.changes() and !change.creates())
                return c.fail(modified_since_read, .{})
            else
                return error.Failed,
            error.OutOfMemory => return error.OutOfMemory,
        };
        const updated = if (crlf) try crlfAll(c.arena, applied) else applied;
        const known: Known = if (stale) .stale else if (seen) |s| switch (s.view) {
            .current => |k| if (k == current) .current else .unread,
            else => .unread,
        } else .unread;
        if (try c.link(file_path)) |text| return c.failed(text);
        const path = try c.writeTarget(file_path);
        if (!std.mem.eql(u8, try c.readAll(path), content)) return c.fail(
            "file changed during edit",
            .{},
        );
        try c.atomicWrite(path, updated);
        const hash = digest(updated);
        try c.see(path, if (seen != null and seen.?.view == .truncated)
            .truncated
        else if (known == .current) .{ .current = hash } else .{ .whole = hash });
        return .{
            .text = try edited(c.arena, file_path, change.replace_all, known),
            .is_error = false,
        };
    }

    /// Records the file's modification time after a write.
    fn see(c: *Call, path: []const u8, view: View) Allocator.Error!void {
        const now = (try c.modified(path)) orelse return;
        try c.ws.remember(path, now, view);
    }

    /// The path a write lands on, creating parents.
    fn writeTarget(c: *Call, text: []const u8) Failure![]const u8 {
        var path = try c.resolve(text);
        for (0..max_link_hops) |_| {
            const found = try c.canonical(path);
            if (found.found) |real| {
                const kind = try c.kindOf(real);
                if (kind == .directory) return c.fail(
                    "{s} is a directory, not a file. To create a file inside it, include the " ++
                        "file name in file_path.",
                    .{text},
                );
                if (kind != .file) return c.fail(
                    "{s} exists but is not a regular file (a device, FIFO or socket). Write " ++
                        "only creates or overwrites regular files.",
                    .{text},
                );
                return real;
            }
            if (!found.missing) return c.fail("path: {s}", .{found.err.?});
            switch (try c.fs.stat(c.arena, path, false)) {
                .ok => |stat| if (stat.kind == .sym_link) {
                    const target = try c.fs.readLink(c.arena, path);
                    const link_text = switch (target) {
                        .ok => |bytes| bytes,
                        .not_found, .failed => return c.fail(
                            "read link: {s}",
                            .{fs.problem(target)},
                        ),
                    };
                    path = try join(
                        c.arena,
                        parent(path) orelse return c.fail("file has no parent", .{}),
                        link_text,
                    );
                    continue;
                },
                .not_found => {},
                .failed => |problem| return c.fail("check target: {s}", .{problem}),
            }
            const directory = parent(path) orelse return c.fail("file has no parent", .{});
            const made = try c.fs.makePath(c.arena, directory);
            if (made != .ok) return c.fail("create directory: {s}", .{fs.problem(made)});
            const real_parent = try c.canonical(directory);
            const resolved = real_parent.found orelse return c.fail(
                "parent: {s}",
                .{real_parent.err orelse fs.not_found_text},
            );
            return join(
                c.arena,
                resolved,
                fileName(path) orelse return c.fail("file has no name", .{}),
            );
        }
        return c.fail("path: {s}", .{fs.link_loop_text});
    }

    /// The refusal for a file path that is a symbolic link.
    fn link(c: *Call, text: []const u8) Failure!?[]const u8 {
        const path = try lexical(c.arena, try c.resolve(text));
        if (!try c.isSymlink(path)) return null;
        const end = (try c.landing(path)) orelse return null;
        return try c.arena.print(
            "Refusing to write {s}: it is a symbolic link. Write to the link's target path " ++
                "instead: {s}.",
            .{ path, end },
        );
    }

    /// Where a chain of links ends, even when it ends nowhere.
    fn landing(c: *Call, link_path: []const u8) Allocator.Error!?[]const u8 {
        var path = link_path;
        for (0..max_link_hops) |_| {
            const found = try c.canonical(path);
            if (found.found) |real| return real;
            if (!found.missing) return null;
            const target = switch (try c.fs.readLink(c.arena, path)) {
                .ok => |bytes| bytes,
                .not_found, .failed => return try lexical(c.arena, path),
            };
            const real_parent = (try c.canonical(
                parent(path) orelse return null,
            )).found orelse return null;
            path = try join(c.arena, real_parent, target);
        }
        return null;
    }

    /// An atomic write, which the host performs: a temporary file in the same
    /// directory, synced, then renamed over the target. An existing file keeps its permissions.
    fn atomicWrite(c: *Call, path: []const u8, content: []const u8) Failure!void {
        _ = parent(path) orelse return c.fail("file has no parent", .{});
        _ = fileName(path) orelse return c.fail("file has no name", .{});
        switch (try c.fs.writeAtomic(c.arena, path, content)) {
            .ok => {},
            .not_found => return c.fail("create temp file: {s}", .{fs.not_found_text}),
            .failed => |problem| return c.fail("{s}", .{problem}),
        }
    }

    // Bash.

    const Planned = struct {
        script: []const u8,
        cwd: []const u8,
        timeout_ms: u64,
        description: ?[]const u8,
        background: bool,
        kill_on_timeout: bool,
        limit_ms: u64,
        requested_ms: u64,
    };

    fn bash(
        c: *Call,
        value: json.Value,
        marker: []const u8,
        serves_background: bool,
        nested: bool,
    ) Failure!Planned {
        const fields = try c.checkKeys(.Bash, value, "Bash input must be an object");
        if (fields.get("dangerouslyDisableSandbox")) |v| {
            if (v != .bool) return c.fail("invalid dangerouslyDisableSandbox", .{});
            if (v.bool) return c.fail("this host does not authorize disabling the sandbox", .{});
        }
        const background = if (fields.get("run_in_background")) |v|
            (if (v == .bool) v.bool else return c.fail("invalid run_in_background", .{}))
        else
            false;
        const command = if (fields.get(
            "command",
        )) |v| (if (v == .string) v.string else null) else null;
        const text = command orelse return c.fail("missing or invalid command", .{});
        if (rustTrim(text).len == 0 or text.len > max_command_bytes)
            return c.fail("command must be nonblank and at most {d} bytes", .{max_command_bytes});
        // A nested call may not wait with a leading sleep.
        if (!background and nested) if (try leadingSleep(c.arena, text)) |sleep|
            return c.fail(
                "Blocked: {s}. To wait for a command you started, use run_in_background: true. " ++
                    "Do not chain shorter sleeps to work around this block.",
                .{sleep},
            );
        const description: ?[]const u8 = if (fields.get("description")) |v| description: {
            if (v != .string) return c.fail("invalid description", .{});
            if (v.string.len > max_description_bytes) return c.fail(
                "description exceeds {d} bytes",
                .{max_description_bytes},
            );
            break :description v.string;
        } else null;
        // A background command has its own default and maximum.
        const serves = background and serves_background;
        // A nested call waits the foreground maximum by default.
        const default: u64 =
            if (serves) tasks.default_background_timeout_ms else if (nested) max_timeout_ms else default_timeout_ms;
        const maximum: u64 = if (serves) tasks.max_background_timeout_ms else max_timeout_ms;
        const requested: u64 = if (fields.get("timeout")) |v| asU64(
            v,
        ) orelse return c.fail("invalid timeout", .{}) else default;
        if (requested == 0) return c.fail("timeout must be at least 1 millisecond", .{});
        const timeout_ms = @min(requested, maximum);
        // An executor without background commands refuses them, with the prefix of every
        // executor error.
        if (background and !serves_background) return c.fail(
            "command executor: this executor does not support background commands",
            .{},
        );
        if (background) {
            // A background command runs unwrapped in the workspace root.
            return .{
                .script = text,
                .cwd = c.ws.root,
                .timeout_ms = timeout_ms,
                .description = description,
                .background = true,
                .kill_on_timeout = false,
                .limit_ms = timeout_ms,
                .requested_ms = requested,
            };
        }

        if (nested) {
            // A nested call runs unwrapped in the
            // workspace root, keeps no working directory, and moves to the background at its
            // timeout even when it starts with `sleep`.
            return .{
                .script = text,
                .cwd = c.ws.root,
                .timeout_ms = timeout_ms,
                .description = description,
                .background = false,
                .kill_on_timeout = !serves_background,
                .limit_ms = tasks.moved_limit_ms,
                .requested_ms = requested,
            };
        }
        var cwd: []const u8 = c.ws.cwd_buffer[0..c.ws.cwd_len];
        if (cwd.len == 0 or try c.kindOf(cwd) != .directory) {
            c.ws.cwd_len = 0;
            cwd = c.ws.root;
        }
        // The eval wrapper reads no stdin, merges stderr into stdout, and writes the shell's
        // directory to the marker when the command succeeds.
        const script = try c.arena.print(
            "eval {s} < /dev/null 2>&1 && pwd -P >| {s}",
            .{ try quoted(c.arena, text), try quoted(c.arena, marker) },
        );
        return .{
            .script = script,
            .cwd = try c.arena.dupe(u8, cwd),
            .timeout_ms = timeout_ms,
            .description = description,
            .background = false,
            // A host without background tasks stops every command at its timeout.
            .kill_on_timeout = !serves_background or startsWithSleep(text),
            .limit_ms = tasks.moved_limit_ms,
            .requested_ms = requested,
        };
    }

    /// A planned command now runs in the background: track it for its notice and return the
    /// started text. The label is the description or the script, which for a moved command is
    /// the whole eval wrapper.
    fn toBackground(c: *Call, plan: *const Plan, after_timeout: bool) Allocator.Error!Finished {
        const has_file = try c.statOf(plan.output) != null;
        const text = try tasks.started(c.arena, .{
            .id = &plan.task,
            .output = if (has_file) plan.output else null,
            .moved_after_ms = if (after_timeout) plan.timeout_ms else null,
            .requested_ms = if (after_timeout) null else plan.requested_ms,
        });
        const entry = for (c.ws.tasks.entries[0..c.ws.tasks.len]) |*entry| {
            if (std.mem.eql(u8, &entry.id, &plan.task)) break entry;
        } else unreachable; // the plan tracks its task
        assert(entry.background == null);
        var arena_state: std.heap.ArenaAllocator = .init(c.ws.gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const b = try arena.create(tasks.Background);
        const id = try arena.dupe(u8, &plan.task);
        b.* = .{
            .arena = undefined,
            .task = .{
                .id = id,
                .call_id = try arena.dupe(u8, plan.call_id),
                .output = if (has_file) try arena.dupe(u8, plan.output) else null,
                .label = try arena.dupe(u8, plan.description orelse plan.script),
            },
            .command = try arena.dupe(u8, plan.script),
            .marker = if (after_timeout) try arena.dupe(u8, plan.marker) else null,
        };
        const reply: Reply = if (plan.nested) try nestedStarted(
            c.arena,
            plan,
            text,
            has_file,
        ) else .{ .text = text, .is_error = false };
        errdefer comptime unreachable;
        b.arena = arena_state;
        entry.background = b;
        return .{ .reply = reply, .keep_output = true };
    }

    /// The JSON value of a nested call now in the background. The started text says the end is
    /// notified, since zeptos reports it as a notice.
    fn nestedStarted(
        arena: Allocator,
        plan: *const Plan,
        started: []const u8,
        has_file: bool,
    ) Allocator.Error!Reply {
        const message = if (try reducedTimeout(arena, plan)) |reduced| try std.mem.concat(
            arena,
            u8,
            &.{ started, " ", reduced },
        ) else started;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "{\"stdout\":");
        try tasks.jsonString(arena, &out, try std.mem.concat(arena, u8, &.{ message, "\n" }));
        try out.appendSlice(
            arena,
            ",\"stderr\":\"\",\"exit_code\":null,\"interrupted\":false,\"truncated\":false,\"bac" ++
                "kground\":true,\"status\":\"running\",\"task_id\":",
        );
        try tasks.jsonString(arena, &out, &plan.task);
        try out.appendSlice(arena, ",\"output_file\":");
        if (has_file) try tasks.jsonString(
            arena,
            &out,
            plan.output,
        ) else try out.appendSlice(arena, "null");
        try out.appendSlice(arena, ",\"output_bytes\":null,\"message\":");
        try tasks.jsonString(arena, &out, message);
        try out.append(arena, '}');
        return .{ .text = out.items, .is_error = false };
    }

    const Finished = struct { reply: Reply, keep_output: bool = false };

    const Stopping = union(enum) { reply: Reply, stop: [9]u8 };

    /// A TaskStop call up to the stop: the id is `task_id` unless that is null, else `shell_id`.
    /// A task is found only in the background, since a foreground task runs only during its own
    /// call. An unknown id answers `No task found`, since TaskStop stops no agents.
    fn taskStop(c: *Call, value: json.Value) Allocator.Error!Stopping {
        const fields = c.checkKeys(
            .TaskStop,
            value,
            "task input must be an object",
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => return .{ .reply = c.failed(c.message) },
        };
        const chosen = if (fields.get(
            "task_id",
        )) |v| (if (v == .null) fields.get("shell_id") else v) else fields.get("shell_id");
        const id = if (chosen) |v| (if (v == .string) v.string else null) else null;
        const text = id orelse return .{ .reply = c.failed(tasks.missing_task_id) };
        const key: ?[9]u8 = if (text.len == 9) text[0..9].* else null;
        const b = (if (key) |k| c.ws.tasks.background(k) else null) orelse
            return .{ .reply = c.failed(try tasks.noTask(c.arena, text)) };
        if (b.end) |end| return .{ .reply = c.failed(try tasks.notRunning(c.arena, text, end)) };
        return .{ .stop = key.? };
    }

    fn finish(c: *Call, plan: *const Plan, output: ShellOutput) Allocator.Error!Finished {
        // The output cap is an executor error.
        if (output.capped) return .{
            .reply = c.failed("command executor: " ++ tasks.output_cap_error),
        };
        if (output.timed_out) {
            // The timeout of a command that starts with `sleep`: `Command timed out after` and
            // the duration, then the first `max_stream_bytes` bytes of the task file. A host
            // without background tasks stops every
            // timed out command this way.
            const message = try c.arena.print(
                "Command timed out after {s}",
                .{try timedOutAfter(c.arena, plan.timeout_ms)},
            );
            const kept = try lossy(c.arena, try c.fileHead(plan.output, plan.max_stream_bytes));
            const stdout = if (kept.len == 0) message else try c.arena.print(
                "{s}\n{s}",
                .{ message, kept },
            );
            if (plan.nested) return .{
                .reply = try nestedValue(
                    c.arena,
                    plan,
                    .{
                        .stdout = stdout,
                        .stderr = "",
                        .exit_code = timed_out_status,
                        .truncated = false,
                    },
                    null,
                ),
            };
            return .{ .reply = try render(c.arena, timed_out_status, stdout, "") };
        }
        var result: ShellResult = .{
            .stdout = try lossy(c.arena, output.stdout),
            .stderr = try lossy(c.arena, output.stderr),
            .exit_code = exitCode(output.status),
            .truncated = output.stdout_cut or output.stderr_cut,
        };
        try c.moved(output.cwd, &result);
        // A cut command keeps its task file when the file can be measured. A command that
        // exited 0 then shows as `persisted`, and a failed one as it is, with no cut notice.
        if (result.truncated) if (try c.statOf(plan.output)) |task_file| {
            // A nested call shows no `persisted` preview.
            if (plan.nested) return .{
                .reply = try nestedValue(
                    c.arena,
                    plan,
                    result,
                    .{ .file = plan.output, .bytes = task_file.size },
                ),
                .keep_output = true,
            };
            const stdout = if (result.exit_code == 0) try tasks.persisted(
                c.arena,
                result.stdout,
                plan.output,
                task_file.size,
            ) else result.stdout;
            return .{
                .reply = try render(c.arena, result.exit_code, stdout, result.stderr),
                .keep_output = true,
            };
        };
        if (plan.nested) return .{ .reply = try nestedValue(c.arena, plan, result, null) };
        const bounded = try boundedOutput(c.arena, result, max_stream_bytes, null);
        return .{ .reply = try render(c.arena, result.exit_code, bounded.stdout, bounded.stderr) };
    }

    /// The file's length and its last `tasks.tail_bytes`, or null
    /// when it cannot be read.
    fn fileTail(c: *Call, path: []const u8) Allocator.Error!?tasks.Output {
        const stat = try c.statOf(path) orelse return null;
        comptime assert(tasks.tail_bytes <= std.math.maxInt(u32));
        const want: u32 = @intCast(@min(stat.size, tasks.tail_bytes));
        const bytes = try c.arena.alloc(u8, want);
        var len: u32 = 0;
        while (len < want) {
            const n = switch (try c.fs.read(c.arena, path, stat.size - want + len, bytes[len..])) {
                .ok => |n| n,
                .not_found, .failed => return null,
            };
            if (n == 0) return null;
            // `Fs.read` returns at most the `want - len` bytes asked for.
            len += @intCast(n);
        }
        assert(len == want);
        return .{ .len = stat.size, .tail = bytes };
    }

    /// The first `limit` bytes of a file, or nothing when it
    /// cannot be read.
    fn fileHead(c: *Call, path: []const u8, limit: u32) Allocator.Error![]const u8 {
        const bytes = try c.arena.alloc(u8, limit);
        var len: u32 = 0;
        while (len < limit) {
            const n = switch (try c.fs.read(c.arena, path, len, bytes[len..])) {
                .ok => |n| n,
                .not_found, .failed => return "",
            };
            if (n == 0) break;
            // `Fs.read` returns at most the `limit - len` bytes asked for.
            len += @intCast(n);
        }
        assert(len <= limit);
        return bytes[0..len];
    }

    /// Carries a `cd` to the next call when it stays in the
    /// workspace, otherwise returns to the workspace and says so.
    fn moved(c: *Call, marker_text: ?[]const u8, result: *ShellResult) Allocator.Error!void {
        const text = marker_text orelse return;
        const now = std.mem.trimEnd(u8, text, "\n");
        const root = (try c.canonical(c.ws.root)).found orelse c.ws.root;
        if (pathStartsWith(now, root) and now.len <= c.ws.cwd_buffer.len) {
            @memcpy(c.ws.cwd_buffer[0..now.len], now);
            comptime assert(max_path_bytes <= std.math.maxInt(u32));
            c.ws.cwd_len = @intCast(now.len);
            return;
        }
        c.ws.cwd_len = 0;
        const separator: []const u8 = if (result.stderr.len != 0 and !std.mem.endsWith(
            u8,
            result.stderr,
            "\n",
        )) "\n" else "";
        result.stderr = try c.arena.print(
            "{s}{s}Shell cwd was reset to {s}",
            .{ result.stderr, separator, c.ws.root },
        );
    }
};

/// Reads a file through `Fs.read` in `read_chunk_bytes` chunks, one line at a time, as Read did
/// with a `std.Io.Reader` over the open file.
const LineReader = struct {
    c: *Call,
    path: []const u8,
    buffer: []u8,
    /// The unread bytes, `buffer[start..end]`, within one chunk of `read_chunk_bytes`.
    start: u32 = 0,
    end: u32 = 0,
    offset: u64 = 0,
    eof: bool = false,

    const Line = struct { len: u64, delimited: bool };

    /// Moves past the next line and its newline. With `keep`, appends the line to it and fails
    /// once the line reaches `room` bytes, as `Reader.streamDelimiterLimit` does. Without it,
    /// discards the line whatever its length.
    fn next(
        r: *LineReader,
        keep: ?*std.ArrayList(u8),
        room: u64,
    ) (Failure || error{TooLong})!Line {
        assert(r.buffer.len <= read_chunk_bytes);
        var len: u64 = 0;
        while (true) {
            if (r.start == r.end and !try r.fill()) return .{ .len = len, .delimited = false };
            const available = r.buffer[r.start..r.end];
            const newline = std.mem.findScalar(u8, available, '\n');
            const take = newline orelse available.len;
            if (keep) |out| {
                if (len + take >= room) return error.TooLong;
                try out.appendSlice(r.c.arena, available[0..take]);
            }
            len += take;
            // `take` is at most the `end - start` bytes left in the chunk.
            r.start += @intCast(take);
            assert(r.start <= r.end);
            if (newline != null) {
                r.start += 1;
                return .{ .len = len, .delimited = true };
            }
        }
    }

    /// Reads the next chunk. False at the end of the file.
    fn fill(r: *LineReader) Failure!bool {
        if (r.eof) return false;
        const n = try r.c.readAt(r.path, r.offset, r.buffer);
        // `Fs.read` returns at most `buffer.len` bytes, one chunk of `read_chunk_bytes`.
        assert(n <= r.buffer.len);
        r.start = 0;
        r.end = @intCast(n);
        r.offset += n;
        r.eof = n == 0;
        return n != 0;
    }
};

const ShellResult = struct {
    stdout: []const u8,
    stderr: []const u8,
    exit_code: i32,
    truncated: bool,
};

/// The exit status, or 128 plus the signal.
fn exitCode(status: Status) i32 {
    return switch (status) {
        .exited => |code| code,
        .signal => |sig| 128 +| @as(i32, @intCast(@min(sig, std.math.maxInt(i32)))),
        .unknown => 1,
    };
}

/// The first word before the first `&`, `|`, `;`, or newline is `sleep`. Words split at ASCII
/// whitespace only.
fn startsWithSleep(command: []const u8) bool {
    const first = command[0 .. std.mem.findAny(u8, command, "&|;\n") orelse command.len];
    var words = std.mem.tokenizeAny(u8, first, " \t\n\r\x0b\x0c");
    const word = words.next() orelse return false;
    return std.mem.eql(u8, word, "sleep");
}

/// The text in single quotes, each quote in it written `'\''`.
fn quoted(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const size = std.mem.replacementSize(u8, text, "'", "'\\''");
    const out = try arena.alloc(u8, size + 2);
    out[0] = '\'';
    _ = std.mem.replace(u8, text, "'", "'\\''", out[1 .. size + 1]);
    out[size + 1] = '\'';
    return out;
}

/// A timeout as the timed out text names it.
fn timedOutAfter(arena: Allocator, milliseconds: u64) Allocator.Error![]const u8 {
    if (milliseconds < 60_000) return arena.print("{d}s", .{milliseconds / 1000});
    const minutes = milliseconds / 60_000;
    const seconds = (milliseconds % 60_000 + 500) / 1000;
    if (seconds == 60) return arena.print("{d}m 0s", .{minutes + 1});
    return arena.print("{d}m {d}s", .{ minutes, seconds });
}

/// The task file a cut command keeps: its path and size.
const Kept = struct { file: []const u8, bytes: u64 };

const Bounded = struct { stdout: []const u8, stderr: []const u8, truncated: bool };

/// Each stream cut to `limit` bytes at a character boundary, with a notice where it was cut.
fn boundedOutput(
    arena: Allocator,
    result: ShellResult,
    limit: u32,
    kept: ?Kept,
) Allocator.Error!Bounded {
    const stdout = floorCharPrefix(result.stdout, limit);
    const stderr = floorCharPrefix(result.stderr, limit);
    assert(stdout.len <= limit);
    assert(stderr.len <= limit);
    var stdout_cut = stdout.len < result.stdout.len;
    var stderr_cut = stderr.len < result.stderr.len;
    const truncated = result.truncated or stdout_cut or stderr_cut;
    stderr_cut = stderr_cut or (result.truncated and stderr.len >= limit);
    stdout_cut = stdout_cut or (truncated and (!stderr_cut or stdout.len >= limit));
    return .{
        .stdout = try cutNotice(arena, "stdout", stdout, stdout_cut, kept),
        .stderr = try cutNotice(arena, "stderr", stderr, stderr_cut, kept),
        .truncated = truncated,
    };
}

fn cutNotice(
    arena: Allocator,
    stream: []const u8,
    text: []const u8,
    cut: bool,
    kept: ?Kept,
) Allocator.Error![]const u8 {
    if (!cut) return text;
    const line: []const u8 = if (text.len == 0 or std.mem.endsWith(u8, text, "\n")) "" else "\n";
    const rest = if (kept) |k| try std.mem.concat(
        arena,
        u8,
        &.{
            "the command printed ",
            try tasks.decimal(arena, k.bytes),
            " bytes in all, stdout and stderr together, and ",
            k.file,
            " holds them",
        },
    ) else cut_rest;
    return arena.print(
        "{s}{s}[{s} cut after its first {d} bytes: {s}]\n",
        .{ text, line, stream, text.len, rest },
    );
}

/// The JSON value of a nested call that completed, its fields in this order.
fn nestedValue(
    arena: Allocator,
    plan: *const Plan,
    result: ShellResult,
    kept: ?Kept,
) Allocator.Error!Reply {
    const bounded = try boundedOutput(arena, result, plan.max_stream_bytes, kept);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"stdout\":");
    try tasks.jsonString(arena, &out, bounded.stdout);
    try out.appendSlice(arena, ",\"stderr\":");
    try tasks.jsonString(arena, &out, bounded.stderr);
    try out.appendSlice(arena, ",\"exit_code\":");
    if (result.exit_code < 0) try out.append(arena, '-');
    try out.appendSlice(arena, try tasks.decimal(arena, @abs(result.exit_code)));
    try out.appendSlice(
        arena,
        if (bounded.truncated) ",\"interrupted\":false,\"truncated\":true" else ",\"interrupted\":false,\"truncated\":false",
    );
    try out.appendSlice(
        arena,
        ",\"background\":false,\"status\":\"completed\",\"task_id\":null,\"output_file\":",
    );
    if (kept) |k| try tasks.jsonString(arena, &out, k.file) else try out.appendSlice(arena, "null");
    try out.appendSlice(arena, ",\"output_bytes\":");
    try out.appendSlice(arena, if (kept) |k| try tasks.decimal(arena, k.bytes) else "null");
    try out.appendSlice(arena, ",\"message\":");
    if (try reducedTimeout(arena, plan)) |message| try tasks.jsonString(
        arena,
        &out,
        message,
    ) else try out.appendSlice(arena, "null");
    try out.append(arena, '}');
    // A nested call's value is not an error, whatever the exit code, since the cell reads it.
    return .{ .text = out.items, .is_error = false };
}

/// The sentence for a foreground nested call that asked for more than the maximum.
fn reducedTimeout(arena: Allocator, plan: *const Plan) Allocator.Error!?[]const u8 {
    if (plan.background or plan.requested_ms <= max_timeout_ms) return null;
    return try std.mem.concat(
        arena,
        u8,
        &.{
            "The call asked for a timeout of ",
            try tasks.decimal(arena, plan.requested_ms),
            " ms, more than the maximum of ",
            std.fmt.comptimePrint("{d}", .{max_timeout_ms}),
            " ms, so the command had the maximum.",
        },
    );
}

/// A command that starts by sleeping at least 25 seconds, as the text of the block. The number
/// prints without leading zeros in its whole part or trailing zeros in its fraction, from the
/// digits, since the workspace wasm links no float code.
fn leadingSleep(arena: Allocator, input: []const u8) Allocator.Error!?[]const u8 {
    const command = rustTrim(input);
    const end = std.mem.findAny(u8, command, "&|;\n") orelse command.len;
    if (std.mem.startsWith(
        u8,
        command[end..],
        "&",
    ) and !std.mem.startsWith(u8, command[end..], "&&")) return null;
    const head = rustTrim(command[0..end]);
    if (!std.mem.startsWith(u8, head, "sleep")) return null;
    const after = head["sleep".len..];
    if (after.len == 0 or rustTrimStart(after).len == after.len) return null;
    const seconds = rustTrim(after);
    const dot = std.mem.findScalar(u8, seconds, '.');
    const whole = seconds[0 .. dot orelse seconds.len];
    const fraction = if (dot) |at| seconds[at + 1 ..] else "";
    if (whole.len == 0) return null;
    for (whole) |b| if (!std.ascii.isDigit(b)) return null;
    for (fraction) |b| if (!std.ascii.isDigit(b)) return null;
    const digits = std.mem.trimStart(u8, whole, "0");
    const shown_whole = if (digits.len == 0) "0" else digits;
    // Fewer than three digits, so at most 99.
    if (digits.len < 3 and
        (if (digits.len == 2) (digits[0] - '0') * 10 + (digits[1] - '0') else if (digits.len == 1) digits[0] - '0' else 0) < blocked_sleep_seconds) return null;
    const shown_fraction = std.mem.trimEnd(u8, fraction, "0");
    const dot_part: []const u8 = if (shown_fraction.len == 0) "" else ".";
    const rest = rustTrim(std.mem.trimStart(u8, command[end..], "&|;\n \t"));
    if (rest.len == 0) return try std.mem.concat(
        arena,
        u8,
        &.{ "standalone sleep ", shown_whole, dot_part, shown_fraction },
    );
    return try std.mem.concat(
        arena,
        u8,
        &.{ "sleep ", shown_whole, dot_part, shown_fraction, " followed by: ", rest },
    );
}

/// The result of a direct call: the exit line, then stdout, then stderr.
fn render(
    arena: Allocator,
    code: i32,
    stdout: []const u8,
    stderr: []const u8,
) Allocator.Error!Reply {
    var text: std.ArrayList(u8) = .empty;
    const exit_line = if (code != 0) try arena.print("Exit code {d}", .{code}) else "";
    for ([_][]const u8{
        exit_line,
        try withoutEmptyLines(arena, stdout),
        try withoutEmptyLines(arena, stderr),
    }) |part| {
        if (part.len == 0) continue;
        if (text.items.len != 0) try text.append(arena, '\n');
        try text.appendSlice(arena, part);
    }
    if (code == 0) return .{
        .text = if (text.items.len == 0) "(Bash completed with no output)" else text.items,
        .is_error = false,
    };
    return .{ .text = try truncatedError(arena, text.items), .is_error = true };
}

/// Drops leading blank lines and trailing whitespace.
fn withoutEmptyLines(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    _ = arena;
    var rest = text;
    while (true) {
        const end = std.mem.findScalar(u8, rest, '\n') orelse break;
        if (rustTrim(rest[0..end]).len != 0) break;
        rest = rest[end + 1 ..];
    }
    if (rustTrim(rest).len == 0) return "";
    return rustTrimEnd(rest);
}

/// Keeps the first and last 5000 UTF-16 units of a long error.
fn truncatedError(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const units = utf16Len(text);
    if (units <= error_chars + error_chars_slack) return text;
    var head: []const u8 = text[0..0];
    var head_units: u32 = 0;
    var it: std.unicode.Utf8Iterator = .{ .bytes = text, .i = 0 };
    while (it.nextCodepointSlice()) |slice| {
        const w = utf16Width(slice);
        if (head_units + w > error_chars / 2) break;
        head = text[0..it.i];
        head_units += w;
    }
    const head_end = head.len;
    var tail_start = text.len;
    var tail_units: u32 = 0;
    while (tail_start > 0) {
        var at = tail_start - 1;
        while (at > 0 and text[at] & 0xC0 == 0x80) at -= 1;
        const w = utf16Width(text[at..tail_start]);
        if (tail_units + w > error_chars - error_chars / 2 or at < head_end) break;
        tail_start = at;
        tail_units += w;
    }
    assert(head_end <= tail_start);
    assert(head_units + tail_units < units);
    return arena.print("{s}\n\n... [{d} characters truncated] ...\n\n{s}", .{
        text[0..head_end], units - head_units - tail_units, text[tail_start..],
    });
}

/// One Edit call's input.
const Edit = struct {
    old: []const u8,
    new: []const u8,
    replace_all: bool,

    fn creates(e: Edit) bool {
        return e.old.len == 0;
    }

    fn changes(e: Edit) bool {
        return !std.mem.eql(u8, e.old, e.new);
    }

    fn apply(e: Edit, c: *Call, content: []const u8) Failure![]const u8 {
        if (e.creates()) {
            if (rustTrim(content).len != 0) return c.fail(
                "Cannot create new file - file already exists.",
                .{},
            );
            return e.new;
        }
        if (!e.changes()) return c.fail(
            "No changes to make: old_string and new_string are exactly the same.",
            .{},
        );
        // Claude Code matches curly quotes in the file as straight ones when the exact text is
        // absent, and gives the replacement the file's curly quotes.
        const old = if (std.mem.find(u8, content, e.old) == null) quotedMatch(
            content,
            e.old,
        ) orelse e.old else e.old;
        const new = if (old.ptr == e.old.ptr) e.new else try curlQuotes(c.arena, e.new, old);
        const count = std.mem.count(u8, content, old);
        if (count == 0) return c.fail(
            "String to replace not found in file.\nString: {s}",
            .{e.old},
        );
        if (count != 1 and !e.replace_all) return c.fail(
            "Found {d} matches of the string to replace, but replace_all is false. To replace " ++
                "all occurrences, set replace_all to true. To replace only one occurrence, " ++
                "please provide more context to uniquely identify the instance.\nString: {s}",
            .{ count, e.old },
        );
        if (e.replace_all) {
            const out = try c.arena.alloc(u8, std.mem.replacementSize(u8, content, old, new));
            _ = std.mem.replace(u8, content, old, new, out);
            return out;
        }
        const at = std.mem.find(u8, content, old).?;
        return c.arena.print("{s}{s}{s}", .{ content[0..at], new, content[at + old.len ..] });
    }
};

/// Whether `\r\n` ends more of `content`'s lines than a bare `\n`, Claude Code's test for a
/// file it writes back with `\r\n`.
fn crlfMost(content: []const u8) bool {
    var crlf: u64 = 0;
    var lf: u64 = 0;
    for (content, 0..) |byte, i| if (byte == '\n') {
        if (i > 0 and content[i - 1] == '\r') crlf += 1 else lf += 1;
    };
    assert(crlf + lf == std.mem.count(u8, content, "\n"));
    return crlf > lf;
}

/// `text` with each `\r\n` as `\n`. Returns `text` itself when it holds none.
fn lfOnly(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const pairs = std.mem.count(u8, text, "\r\n");
    if (pairs == 0) return text;
    const out = try arena.alloc(u8, text.len - pairs);
    assert(std.mem.replace(u8, text, "\r\n", "\n", out) == pairs);
    assert(out.len == text.len - pairs);
    return out;
}

/// `text` with every line ending as `\r\n`, a `\r\n` already there kept as one.
fn crlfAll(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const lf = try lfOnly(arena, text);
    const lines = std.mem.count(u8, lf, "\n");
    const out = try arena.alloc(u8, lf.len + lines);
    assert(std.mem.replace(u8, lf, "\n", "\r\n", out) == lines);
    assert(std.mem.count(u8, out, "\r\n") >= lines);
    return out;
}

/// The curly quotes Claude Code reads as straight ones when it matches an Edit, each three bytes.
const curly = struct {
    const open_single = "\u{2018}";
    const close_single = "\u{2019}";
    const open_double = "\u{201C}";
    const close_double = "\u{201D}";
};

/// The byte at `text[i]` with a curly quote read as its straight one, and how many bytes it took.
fn straightAt(rest: []const u8) struct { byte: u8, len: u8 } {
    assert(rest.len != 0);
    if (std.mem.startsWith(
        u8,
        rest,
        curly.open_single,
    ) or std.mem.startsWith(u8, rest, curly.close_single)) return .{ .byte = '\'', .len = 3 };
    if (std.mem.startsWith(
        u8,
        rest,
        curly.open_double,
    ) or std.mem.startsWith(u8, rest, curly.close_double)) return .{ .byte = '"', .len = 3 };
    return .{ .byte = rest[0], .len = 1 };
}

/// The first text of `content` that reads as `old` with every curly quote on both sides read as
/// straight, as a slice of `content`, or null when none does.
fn quotedMatch(content: []const u8, old: []const u8) ?[]const u8 {
    if (old.len == 0) return null;
    for (0..content.len) |start| {
        var want_rest = old;
        var got_rest = content[start..];
        while (want_rest.len != 0 and got_rest.len != 0) {
            const want = straightAt(want_rest);
            const got = straightAt(got_rest);
            if (want.byte != got.byte) break;
            want_rest = want_rest[want.len..];
            got_rest = got_rest[got.len..];
        }
        if (want_rest.len == 0) {
            const at = content.len - got_rest.len;
            assert(at > start);
            return content[start..at];
        }
    }
    return null;
}

/// `new` with the curly quotes of `found`, the file text an Edit matched with quotes read
/// straight: a straight double quote turns curly when `found` holds a curly double quote, and a
/// straight single quote when it holds a curly single one. A quote opens at the start or after
/// whitespace, an opening bracket, or a dash, and closes elsewhere. A single quote between two
/// letters is an apostrophe and closes. Claude Code tests a letter with `\p{L}`. Zig's std has
/// no Unicode categories, so `isLetter` takes ASCII, Latin, Greek, and Cyrillic letters.
fn curlQuotes(arena: Allocator, new: []const u8, found: []const u8) Allocator.Error![]const u8 {
    const double = std.mem.find(
        u8,
        found,
        curly.open_double,
    ) != null or std.mem.find(u8, found, curly.close_double) != null;
    const single = std.mem.find(
        u8,
        found,
        curly.open_single,
    ) != null or std.mem.find(u8, found, curly.close_single) != null;
    if (!double) assert(single);
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, new.len);
    var before: ?u21 = null;
    var it = (std.unicode.Utf8View.init(new) catch return new).iterator();
    while (it.nextCodepointSlice()) |slice| {
        const point = std.unicode.utf8Decode(slice) catch unreachable;
        const opens = before == null or switch (before.?) {
            ' ', '\t', '\n', '\r', '(', '[', '{', 0x2014, 0x2013 => true,
            else => false,
        };
        if (point == '"' and double) {
            try out.appendSlice(arena, if (opens) curly.open_double else curly.close_double);
        } else if (point == '\'' and single) {
            const after = if (it.peek(1).len > 0) std.unicode.utf8Decode(
                it.peek(1),
            ) catch null else null;
            const apostrophe = before != null and isLetter(
                before.?,
            ) and after != null and isLetter(after.?);
            try out.appendSlice(
                arena,
                if (opens and !apostrophe) curly.open_single else curly.close_single,
            );
        } else try out.appendSlice(arena, slice);
        before = point;
    }
    assert(out.items.len >= new.len);
    return out.items;
}

/// Whether `point` is an ASCII, Latin-1, Latin Extended, Greek, or Cyrillic letter.
fn isLetter(point: u21) bool {
    return switch (point) {
        'a'...'z', 'A'...'Z', 0xAA, 0xB5, 0xBA => true,
        0xC0...0x24F => point != 0xD7 and point != 0xF7,
        0x370...0x3FF => point != 0x37E and point != 0x387,
        0x400...0x481, 0x48A...0x52F => true,
        else => false,
    };
}

const Known = enum { current, unread, stale };

/// The answer of an Edit that applied.
fn edited(
    arena: Allocator,
    shown: []const u8,
    replace_all: bool,
    known: Known,
) Allocator.Error![]const u8 {
    const note = switch (known) {
        .current => file_state,
        .unread => "",
        .stale => stale_note,
    };
    if (replace_all) return arena.print(
        "The file {s} has been updated. All occurrences were successfully replaced.{s}",
        .{ shown, note },
    );
    return arena.print("The file {s} has been updated successfully.{s}", .{ shown, note });
}

fn knows(view: View, current: u64) bool {
    return switch (view) {
        .whole, .current => |known| known == current,
        .part, .truncated => false,
    };
}

fn digest(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0, bytes);
}

/// The selected lines of a Read.
const Lines = struct {
    content: []const u8,
    /// Where each line starts in `content`, ascending.
    starts: []const u64,

    fn len(l: Lines) u64 {
        return l.starts.len;
    }

    /// The first `count` lines joined with "\n".
    fn prefix(l: Lines, count: u64) []const u8 {
        if (count == 0) return "";
        if (count >= l.starts.len) return l.content;
        // A later line starts after a separator, so the end is inside `content`.
        const end = l.starts[@intCast(count)] - 1;
        assert(end < l.content.len);
        return l.content[0..@intCast(end)];
    }
};

fn estimate(text: []const u8, per_token: f64) f64 {
    return @as(f64, @floatFromInt(text.len)) / per_token;
}

fn floorToU64(x: f64) u64 {
    if (!(x > 0)) return 0;
    return std.math.lossyCast(u64, @floor(x));
}

/// A size in bytes, KB, MB, or GB, with one decimal where it is not whole.
pub fn sizeText(arena: Allocator, bytes: u64) Allocator.Error![]const u8 {
    if (bytes < 1 << 10) return arena.print("{d} bytes", .{bytes});
    if (bytes < 1 << 20) return trimmed(arena, bytes, 1 << 10, "KB");
    if (bytes < 1 << 30) return trimmed(arena, bytes, 1 << 20, "MB");
    return trimmed(arena, bytes, 1 << 30, "GB");
}

/// `bytes / unit` to one decimal with a trailing `.0` dropped. The quotient of a division by a
/// power of two is exact, and it rounds to one decimal with a tie going to the even digit (1,280
/// bytes is `1.2KB`). Integers keep float formatting, about 13 KB, out of zeptos and the workspace
/// wasm.
fn trimmed(arena: Allocator, bytes: u64, unit: u64, suffix: []const u8) Allocator.Error![]const u8 {
    const scaled = @as(u128, bytes) * 10;
    var tenths = scaled / unit;
    const rest = scaled % unit;
    if (rest * 2 > unit or (rest * 2 == unit and tenths % 2 == 1)) tenths += 1;
    if (tenths % 10 == 0) return arena.print("{d}{s}", .{ tenths / 10, suffix });
    return arena.print("{d}.{d}{s}", .{ tenths / 10, tenths % 10, suffix });
}

/// The lowercased extension when it names a binary format.
fn binary(arena: Allocator, file_path: []const u8) Allocator.Error!?[]const u8 {
    const dot = std.mem.findScalarLast(u8, file_path, '.') orelse return null;
    const ext = try std.ascii.allocLowerString(arena, file_path[dot..]);
    return if (oneOf(ext, &binary_extensions)) ext else null;
}

/// Missing and unexpected parameters, then type checks with numeric
/// strings coerced to numbers. Returns the issue text, or null when the input passes.
fn validate(arena: Allocator, tool: Tool, value: *json.Value) Allocator.Error!?[]const u8 {
    const fields = switch (value.*) {
        .object => |*object| object,
        else => return null,
    };
    const s = schema(tool);
    var issues: std.ArrayList([]const u8) = .empty;
    for (s.required) |key| if (!fields.contains(key))
        try issues.append(
            arena,
            try arena.print("The required parameter `{s}` is missing", .{key}),
        );
    for (fields.keys()) |key| {
        const known = for (s.properties) |p| {
            if (std.mem.eql(u8, p.name, key)) break true;
        } else false;
        if (!known) try issues.append(
            arena,
            try arena.print("An unexpected parameter `{s}` was provided", .{key}),
        );
    }
    for (s.properties) |p| {
        const v = fields.getPtr(p.name) orelse continue;
        if ((p.kind == .number or p.kind == .integer) and v.* == .string) {
            if (numeric(v.string)) |number| v.* = number;
        }
        const is_number = v.* == .integer or v.* == .float or v.* == .number_string;
        const expected: ?[]const u8 = switch (p.kind) {
            .string => if (v.* == .string) null else "string",
            .boolean => if (v.* == .bool) null else "boolean",
            .number => if (is_number) null else "number",
            .integer => if (!is_number) "number" else if (v.* == .float and @floor(
                v.float,
            ) != v.float) "int" else null,
        };
        if (expected) |e| try issues.append(arena, try arena.print(
            "The parameter `{s}` type is expected as `{s}` but provided as `{s}`",
            .{ p.name, e, provided(v.*) },
        ));
    }
    if (issues.items.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.print(
        arena,
        "{t} failed due to the following {s}:",
        .{ tool, if (issues.items.len > 1) "issues" else "issue" },
    );
    for (issues.items) |issue| try out.print(arena, "\n{s}", .{issue});
    return out.items;
}

/// A numeric string as a JSON number, or null when it is not one.
fn numeric(text: []const u8) ?json.Value {
    const t = rustTrim(text);
    if (t.len == 0) return null;
    for (t) |ch| if (std.mem.findScalar(u8, "0123456789+-.eE", ch) == null) return null;
    const number = std.fmt.parseFloat(f64, t) catch return null;
    if (!std.math.isFinite(number)) return null;
    if (@floor(number) == number) {
        if (std.fmt.parseInt(i64, t, 10)) |whole| return .{ .integer = whole } else |_| {}
    }
    return .{ .float = number };
}

fn provided(value: json.Value) []const u8 {
    return switch (value) {
        .null => "null",
        .bool => "boolean",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

/// `value` as a non-negative whole number, or null. A float is floored, as Claude Code's
/// JavaScript reads a `number` it passes to a timer or a slice, so `30000.0` and `4999.5` are
/// timeouts. The schema check refuses a fraction for an `integer` property first.
fn asU64(value: json.Value) ?u64 {
    return switch (value) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        .float => |f| if (std.math.isFinite(f) and f >= 0 and f < 0x1p64) @intFromFloat(
            @floor(f),
        ) else null,
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        else => null,
    };
}

/// `value` as a whole number, or null, with a float floored as `asU64` does.
fn asI64(value: json.Value) ?i64 {
    return switch (value) {
        .integer => |n| n,
        .float => |f| if (std.math.isFinite(f) and f >= -0x1p63 and f < 0x1p63) @intFromFloat(
            @floor(f),
        ) else null,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

/// The text for input that is not JSON.
fn unparsed(arena: Allocator, name: []const u8, raw: []const u8) Allocator.Error![]const u8 {
    // The shown prefix holds at most 200 UTF-16 units or bytes.
    var units: u32 = 0;
    var shown: []const u8 = raw[0..0];
    if (std.unicode.utf8ValidateSlice(raw)) {
        var it: std.unicode.Utf8Iterator = .{ .bytes = raw, .i = 0 };
        while (it.nextCodepointSlice()) |slice| {
            const w = utf16Width(slice);
            if (units + w > 200) break;
            units += w;
            shown = raw[0..it.i];
        }
    } else {
        shown = raw[0..@min(raw.len, 200)];
        units = @intCast(shown.len);
    }
    assert(units <= 200);
    assert(shown.len <= raw.len);
    return arena.print(
        "<tool_use_error>InputValidationError: {s} was called with input that could not be " ++
            "parsed as JSON.\nYou sent (first {d} of {d} bytes): {s}\nCommon causes: unescaped " ++
            "backslashes in file paths (use / or \\\\), unescaped control characters, or " ++
            "truncated output. Retry with valid JSON.</tool_use_error>",
        .{ name, units, raw.len, shown },
    );
}

/// The text for a tool the workspace lacks, with its four tools as the offered ones.
fn unavailable(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const hint = if (std.mem.eql(u8, name, "Grep"))
        ". Grep is not available in this session \u{2014} search file contents with `grep` via " ++
            "the Bash tool instead."
    else if (std.mem.eql(u8, name, "Glob"))
        ". Glob is not available in this session \u{2014} find files with `find` via the Bash " ++
            "tool instead."
    else for (@typeInfo(Tool).@"enum".field_names) |offered| {
        if (std.ascii.eqlIgnoreCase(offered, name))
            break try arena.print(". Tool names are case-sensitive: call {s} instead.", .{offered});
    } else "";
    return arena.print(
        "<tool_use_error>Error: No such tool available: {s}{s}</tool_use_error>",
        .{ name, hint },
    );
}

fn sensitive(name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '_');
    while (parts.next()) |part| {
        for (sensitive_parts) |s| if (std.ascii.eqlIgnoreCase(part, s)) return true;
    }
    return false;
}

fn oneOf(text: []const u8, options: []const []const u8) bool {
    for (options) |option| if (std.mem.eql(u8, text, option)) return true;
    return false;
}

// Paths. Rust `Path` operations on POSIX paths.

fn join(arena: Allocator, base: []const u8, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.startsWith(u8, text, "/")) return text;
    if (base.len == 0 or std.mem.endsWith(u8, base, "/")) return std.mem.concat(
        arena,
        u8,
        &.{ base, text },
    );
    return std.mem.concat(arena, u8, &.{ base, "/", text });
}

fn trimSlashes(path: []const u8) []const u8 {
    var p = path;
    while (p.len > 1 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    return p;
}

/// Rust `Path::parent`.
fn parent(path: []const u8) ?[]const u8 {
    const p = trimSlashes(path);
    if (p.len == 0 or std.mem.eql(u8, p, "/")) return null;
    const slash = std.mem.findScalarLast(u8, p, '/') orelse return "";
    return if (slash == 0) "/" else trimSlashes(p[0..slash]);
}

/// Rust `Path::file_name`.
fn fileName(path: []const u8) ?[]const u8 {
    const p = trimSlashes(path);
    if (p.len == 0 or std.mem.eql(u8, p, "/")) return null;
    const name = if (std.mem.findScalarLast(u8, p, '/')) |slash| p[slash + 1 ..] else p;
    return if (std.mem.eql(u8, name, "..")) null else name;
}

/// Rust `Path::extension` of a file name.
fn extension(name: []const u8) ?[]const u8 {
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return null;
    if (dot == 0) return null;
    return name[dot + 1 ..];
}

/// Rust `Path::file_stem` of a file name.
fn stem(name: []const u8) []const u8 {
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return name;
    if (dot == 0) return name;
    return name[0..dot];
}

/// An extension `similar` may offer: 1 to 32 alphanumeric or `_+~#-` characters.
fn plainExtension(ext: []const u8) bool {
    const count = std.unicode.utf8CountCodepoints(ext) catch return false;
    if (count < 1 or count > 32) return false;
    for (ext) |ch| {
        if (ch >= 0x80) continue; // Rust `char::is_alphanumeric` accepts letters beyond ASCII.
        if (!std.ascii.isAlphanumeric(
            ch,
        ) and std.mem.findScalar(u8, "_+~#-", ch) == null) return false;
    }
    return true;
}

/// Rust `Path::starts_with`, by whole components.
fn pathStartsWith(path: []const u8, prefix: []const u8) bool {
    const b = trimSlashes(prefix);
    if (std.mem.eql(u8, b, "/")) return std.mem.startsWith(u8, path, "/");
    if (!std.mem.startsWith(u8, path, b)) return false;
    return path.len == b.len or path[b.len] == '/';
}

/// Rust `Path::strip_prefix`.
fn stripPrefix(path: []const u8, prefix: []const u8) ?[]const u8 {
    if (!pathStartsWith(path, prefix)) return null;
    const b = trimSlashes(prefix);
    const rest = if (std.mem.eql(u8, b, "/")) path[1..] else path[b.len..];
    return std.mem.trimStart(u8, rest, "/");
}

/// Drops `.` and resolve `..` without touching the disk.
fn lexical(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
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
    const joined = try std.mem.join(arena, "/", parts.items);
    return if (std.mem.startsWith(u8, path, "/")) std.mem.concat(
        arena,
        u8,
        &.{ "/", joined },
    ) else joined;
}

// Text. Rust `str` operations.

/// Rust `char::is_whitespace`.
fn isWhitespace(cp: u21) bool {
    return switch (cp) {
        0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

/// Rust `str::trim_end` for valid UTF-8.
pub fn rustTrimEnd(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0) {
        var at = end - 1;
        while (at > 0 and text[at] & 0xC0 == 0x80) at -= 1;
        const cp = std.unicode.utf8Decode(text[at..end]) catch break;
        if (!isWhitespace(cp)) break;
        end = at;
    }
    return text[0..end];
}

/// Rust `str::trim_start` for valid UTF-8.
pub fn rustTrimStart(text: []const u8) []const u8 {
    var it: std.unicode.Utf8Iterator = .{ .bytes = text, .i = 0 };
    const start = while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch break it.i - slice.len;
        if (!isWhitespace(cp)) break it.i - slice.len;
    } else it.i;
    assert(start <= text.len);
    return text[start..];
}

/// Rust `str::trim` for valid UTF-8.
pub fn rustTrim(text: []const u8) []const u8 {
    return rustTrimEnd(rustTrimStart(text));
}

/// `text` up to Rust's `str::floor_char_boundary(index)`.
fn floorCharPrefix(text: []const u8, index: u64) []const u8 {
    if (index >= text.len) return text;
    // `index` is below `text.len`, so it fits the slice's index type.
    var prefix = text[0..@intCast(index)];
    while (prefix.len > 0 and text[prefix.len] & 0xC0 == 0x80) prefix = prefix[0 .. prefix.len - 1];
    assert(prefix.len <= index);
    return prefix;
}

fn codepoints(text: []const u8) u64 {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

pub fn utf16Width(codepoint_slice: []const u8) u32 {
    assert(codepoint_slice.len != 0);
    assert(codepoint_slice.len <= 4);
    return if (codepoint_slice.len == 4) 2 else 1;
}

pub fn utf16Len(text: []const u8) u64 {
    var units: u64 = 0;
    var it: std.unicode.Utf8Iterator = .{ .bytes = text, .i = 0 };
    while (it.nextCodepointSlice()) |slice| units += utf16Width(slice);
    // Each UTF-16 unit takes at least two bytes of UTF-8, or one for ASCII.
    assert(units <= text.len);
    return units;
}

/// Rust `String::from_utf8_lossy`: each maximal invalid subsequence becomes one U+FFFD.
pub fn lossy(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var out: std.ArrayList(u8) = .empty;
    var rest = bytes;
    while (rest.len != 0) {
        const b = rest[0];
        if (b < 0x80) {
            try out.append(arena, b);
            rest = rest[1..];
            continue;
        }
        const width: u8 = switch (b) {
            0xC2...0xDF => 2,
            0xE0...0xEF => 3,
            0xF0...0xF4 => 4,
            else => 1,
        };
        // The continuation bytes that keep the sequence valid so far.
        var good: u8 = 0;
        while (good + 1 < width and 1 + good < rest.len) : (good += 1) {
            const next = rest[1 + good];
            const low: u8, const high: u8 = if (good == 0) switch (b) {
                0xE0 => .{ 0xA0, 0xBF },
                0xED => .{ 0x80, 0x9F },
                0xF0 => .{ 0x90, 0xBF },
                0xF4 => .{ 0x80, 0x8F },
                else => .{ 0x80, 0xBF },
            } else .{ 0x80, 0xBF };
            if (next < low or next > high) break;
        }
        assert(good < width);
        if (width > 1 and good == width - 1) {
            try out.appendSlice(arena, rest[0..width]);
        } else {
            try out.appendSlice(arena, "\u{fffd}");
        }
        rest = rest[1 + good ..];
    }
    // Only an invalid sequence reaches here, and it becomes at least one U+FFFD.
    assert(out.items.len != 0);
    return out.items;
}

// Tests. Every expected string comes from a reviewed golden under `tests/golden` or a hand
// computation written beside it.

const testing = std.testing;

test "schemas match tools.json" {
    const io = testing.io;
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        io,
        "src/core/harness/claude/tools.json",
        testing.allocator,
        .limited(1 << 20),
    ) catch
        return error.SkipZigTest; // run from the repository root
    defer testing.allocator.free(bytes);
    const parsed = try json.parseFromSlice(json.Value, testing.allocator, bytes, .{});
    defer parsed.deinit();
    for (std.enums.values(Tool)) |tool| {
        const definition = for (parsed.value.array.items) |item| {
            if (std.mem.eql(
                u8,
                item.object.get("name").?.string,
                @tagName(tool),
            )) break item.object;
        } else return error.ToolMissing;
        const input_schema = definition.get("input_schema").?.object;
        try testing.expectEqual(false, input_schema.get("additionalProperties").?.bool);
        const properties = input_schema.get("properties").?.object;
        const s = schema(tool);
        try testing.expectEqual(properties.count(), s.properties.len);
        for (properties.keys(), properties.values(), s.properties) |name, property, mine| {
            try testing.expectEqualStrings(name, mine.name);
            try testing.expectEqualStrings(
                property.object.get("type").?.string,
                @tagName(mine.kind),
            );
        }
        // TaskStop's schema has no `required` key.
        const required = if (input_schema.get("required")) |r| r.array.items else &.{};
        try testing.expectEqual(required.len, s.required.len);
        for (required, s.required) |r, mine| try testing.expectEqualStrings(r.string, mine);
    }
}

test "sizeText rounds to one decimal, an exact tie going to the even digit" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Hand computed: 1,280 / 1,024 is 1.25, a tie, so 1.2, and 1,792 / 1,024 is 1.75, so 1.8.
    const cases = [_]struct { u64, []const u8 }{
        .{ 1023, "1023 bytes" }, .{ 1024, "1KB" },    .{ 1075, "1KB" },       .{ 1280, "1.2KB" },
        .{
            1792,
            "1.8KB",
        },
        .{ 1048575, "1024KB" },  .{ 1048576, "1MB" }, .{ 5368709120, "5GB" },
    };
    for (cases) |c| try testing.expectEqualStrings(c[1], try sizeText(arena, c[0]));
}
