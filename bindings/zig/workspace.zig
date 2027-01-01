//! The workspace tools behind the C library's `zw_*`, with the names `bindings/zig/host`, `bindings/zig/sdk` and `bindings/zig/cli`
//! use of `src/workspace`. The comment of `src/workspace` states the contract of each symbol, and
//! `src/capi/workspace.h` that of `zw_open_on`, `zw_set_context` and the host's functions.
//!
//! Each call passes the library a `Host` on its own stack, which holds the `Fs` of that call. So the
//! workspaces of several sessions share nothing, and one thread at a time uses each.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const fs = @import("workspace/fs.zig");
const Fs = fs.Fs;

const OutOfMemory = error{OutOfMemory};

// The library.

const Handle = opaque {};
const Answer = opaque {};

extern fn zw_open_on(root: [*]const u8, len: u32, files: *const Files) ?*Handle;
extern fn zw_close(w: ?*Handle) void;
extern fn zw_set_context(w: *Handle, ctx: ?*anyopaque) void;
extern fn zw_read_room(w: *Handle, room: u64) void;
extern fn zw_run(w: *Handle, name: [*]const u8, name_len: u32, input: [*]const u8, input_len: u32, resumed: u32) ?*Answer;
extern fn zw_bash_prepare(w: *Handle, input: [*]const u8, input_len: u32, call: [*]const u8, call_len: u32, temp: [*]const u8, temp_len: u32, session: [*]const u8, session_len: u32, random: u64, background: u32) ?*Answer;
extern fn zw_bash_finish(w: *Handle, plan: *const Answer, out: ?[*]const u8, out_len: u32, err: ?[*]const u8, err_len: u32, kind: u32, value: i32, flags: u32, cwd: ?[*]const u8, cwd_len: u32) ?*Answer;
extern fn zw_busy(w: *const Handle) u32;
extern fn zw_task_end(w: *Handle, id: *const [9]u8, kind: u32, value: i32) ?*Answer;
extern fn zw_task_notice(w: *Handle, id: *const [9]u8) ?*Answer;
extern fn zw_task_stalled(w: *Handle, id: *const [9]u8, tail: [*]const u8, tail_len: u32) ?*Answer;
extern fn zw_task_stop_prepare(w: *Handle, input: [*]const u8, input_len: u32) ?*Answer;
extern fn zw_task_stop_finish(w: *Handle, id: *const [9]u8, kind: u32, value: i32) ?*Answer;
extern fn zw_codex_prepare(w: *Handle, name: [*]const u8, name_len: u32, input: [*]const u8, input_len: u32) ?*Answer;
extern fn zw_codex_finish(command: *const Answer, output: [*]const u8, output_len: u32, code: u32, elapsed_ns: u64, chunk: u32, model: [*]const u8, model_len: u32, budget: u64) ?*Answer;
extern fn zw_codex_budget(model: [*]const u8, len: u32) u64;
extern fn zw_delegate_prepare(w: *Handle, input: [*]const u8, input_len: u32, temp: [*]const u8, temp_len: u32, session: [*]const u8, session_len: u32, random: u64) ?*Answer;
extern fn zw_delegate_finish(command: *const Answer, output: [*]const u8, output_len: u32, code: u32) ?*Answer;
extern fn zw_bash_environment(block: [*]const u8, len: u32) ?*Answer;
extern fn zw_rules(w: *Handle, harness: u32, home: [*]const u8, home_len: u32, codex_home: [*]const u8, codex_home_len: u32) ?*Answer;
extern fn zw_lossy(bytes: [*]const u8, len: u32) ?*Answer;
extern fn zw_without_escapes(text: [*]const u8, len: u32) ?*Answer;
extern fn zw_is_prompt(text: [*]const u8, len: u32) u32;
extern fn zw_result_text_ptr(r: *const Answer) [*]const u8;
extern fn zw_result_text_len(r: *const Answer) u32;
extern fn zw_result_is_error(r: *const Answer) u32;
extern fn zw_result_keep_output(r: *const Answer) u32;
extern fn zw_result_kind(r: *const Answer) u32;
extern fn zw_result_cwd_ptr(r: *const Answer) [*]const u8;
extern fn zw_result_cwd_len(r: *const Answer) u32;
extern fn zw_result_output_ptr(r: *const Answer) [*]const u8;
extern fn zw_result_output_len(r: *const Answer) u32;
extern fn zw_result_marker_ptr(r: *const Answer) [*]const u8;
extern fn zw_result_marker_len(r: *const Answer) u32;
extern fn zw_result_task_ptr(r: *const Answer) *const [9]u8;
extern fn zw_result_timeout_ms(r: *const Answer) u64;
extern fn zw_result_stream_cap(r: *const Answer) u32;
extern fn zw_result_background(r: *const Answer) u32;
extern fn zw_result_kill_on_timeout(r: *const Answer) u32;
extern fn zw_result_limit_ms(r: *const Answer) u64;
extern fn zw_result_output_cap(r: *const Answer) u64;
extern fn zw_result_output_cap_marker_ptr(r: *const Answer) [*]const u8;
extern fn zw_result_output_cap_marker_len(r: *const Answer) u32;
extern fn zw_result_free(r: ?*Answer) void;

/// What `zw_result_kind` says a result is.
const Kind = enum(u32) { reply = 0, plan = 1, retry = 2, stop = 3, command = 4 };

fn kindOf(answer: *const Answer) Kind {
    return @fromBackingInt(zw_result_kind(answer));
}

fn textOf(answer: *const Answer) []const u8 {
    return zw_result_text_ptr(answer)[0..zw_result_text_len(answer)];
}

/// A text or an input is far below 4 GiB, since the limits of the engine and of the host bound each.
fn size(bytes: []const u8) u32 {
    return @intCast(bytes.len);
}

/// The reply in `answer`, its text owned by the caller. Frees `answer`.
fn replyOf(gpa: Allocator, answer: *Answer) OutOfMemory!Workspace.Result {
    defer zw_result_free(answer);
    return .{
        .text = try gpa.dupe(u8, textOf(answer)),
        .is_error = zw_result_is_error(answer) != 0,
        .keep_output = zw_result_keep_output(answer) != 0,
    };
}

/// The text of `answer` in `gpa`, or null for an empty one. Frees `answer`.
fn noticeOf(gpa: Allocator, answer: *Answer) OutOfMemory!?[]u8 {
    defer zw_result_free(answer);
    const text = textOf(answer);
    return if (text.len == 0) null else try gpa.dupe(u8, text);
}

// The host's files.

/// The functions of `zw_files`. Each answers the length of its answer, -1 for a path that does not exist,
/// and -2 - n for a failure whose text takes n bytes.
const Files = extern struct {
    real_path: *const fn (?*anyopaque, [*]const u8, u32, [*]u8, u32) callconv(.c) i32,
    stat: *const fn (?*anyopaque, [*]const u8, u32, u32, [*]u8, u32) callconv(.c) i32,
    read_link: *const fn (?*anyopaque, [*]const u8, u32, [*]u8, u32) callconv(.c) i32,
    read: *const fn (?*anyopaque, [*]const u8, u32, u64, u32, [*]u8, u32) callconv(.c) i32,
    list: *const fn (?*anyopaque, [*]const u8, u32, [*]u8, u32) callconv(.c) i32,
    make_path: *const fn (?*anyopaque, [*]const u8, u32, [*]u8, u32) callconv(.c) i32,
    write_atomic: *const fn (?*anyopaque, [*]const u8, u32, [*]const u8, u32, [*]u8, u32) callconv(.c) i32,
    remove: *const fn (?*anyopaque, [*]const u8, u32, [*]u8, u32) callconv(.c) i32,
};

/// The files of one call.
const Host = struct {
    files: Fs,
    /// Holds one answer at a time.
    arena: std.heap.ArenaAllocator,
    /// An answer that did not fit. The library asks the same question again at once, with room for it.
    waiting: ?[]const u8 = null,
    /// An `Fs` function ran out of memory, which fails the whole call.
    out_of_memory: bool = false,

    const functions: Files = .{
        .real_path = realPath,
        .stat = stat,
        .read_link = readLink,
        .read = read,
        .list = list,
        .make_path = makePath,
        .write_atomic = writeAtomic,
        .remove = remove,
    };

    fn init(gpa: Allocator, files: Fs) Host {
        return .{ .files = files, .arena = .init(gpa) };
    }

    /// The answer of the call that `host` served.
    fn take(host: *Host, answer: ?*Answer) OutOfMemory!*Answer {
        host.arena.deinit();
        if (!host.out_of_memory) return answer orelse error.OutOfMemory;
        zw_result_free(answer);
        return error.OutOfMemory;
    }

    fn start(host: *Host) Allocator {
        _ = host.arena.reset(.retain_capacity);
        return host.arena.allocator();
    }

    fn fail(out: []u8, text: []const u8) i32 {
        const n = @min(text.len, out.len);
        @memcpy(out[0..n], text[0..n]);
        return -2 - @as(i32, @intCast(n));
    }

    fn give(host: *Host, out: []u8, bytes: []const u8) i32 {
        const len: i32 = std.math.cast(i32, bytes.len) orelse return fail(out, "the answer is too long");
        if (bytes.len > out.len) {
            host.waiting = bytes;
            return len;
        }
        @memcpy(out[0..bytes.len], bytes);
        return len;
    }

    /// Answers with the bytes that waited for more room, if any did.
    fn again(host: *Host, out: []u8) ?i32 {
        const bytes = host.waiting orelse return null;
        host.waiting = null;
        return host.give(out, bytes);
    }

    fn exhausted(host: *Host, out: []u8) i32 {
        host.out_of_memory = true;
        return fail(out, fs.errnoText("ENOMEM").?);
    }

    fn answerBytes(host: *Host, outcome: Fs.Error!fs.Outcome([]const u8), out: []u8) i32 {
        return switch (outcome catch return host.exhausted(out)) {
            .ok => |bytes| host.give(out, bytes),
            .not_found => -1,
            .failed => |text| fail(out, text),
        };
    }

    fn answerDone(host: *Host, outcome: Fs.Error!fs.Outcome(void), out: []u8) i32 {
        return switch (outcome catch return host.exhausted(out)) {
            .ok => 0,
            .not_found => -1,
            .failed => |text| fail(out, text),
        };
    }

    fn of(ctx: ?*anyopaque) *Host {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn realPath(ctx: ?*anyopaque, path: [*]const u8, len: u32, out: [*]u8, cap: u32) callconv(.c) i32 {
        const host = of(ctx);
        if (host.again(out[0..cap])) |n| return n;
        return host.answerBytes(host.files.realPath(host.start(), path[0..len]), out[0..cap]);
    }

    fn stat(ctx: ?*anyopaque, path: [*]const u8, len: u32, follow: u32, out: [*]u8, cap: u32) callconv(.c) i32 {
        const host = of(ctx);
        const found = host.files.stat(host.start(), path[0..len], follow == 1) catch return host.exhausted(out[0..cap]);
        const info = switch (found) {
            .ok => |info| info,
            .not_found => return -1,
            .failed => |text| return fail(out[0..cap], text),
        };
        var bytes: [24]u8 = @splat(0);
        std.mem.writeInt(u32, bytes[0..4], @backingInt(info.kind), .little);
        std.mem.writeInt(u64, bytes[8..16], info.size, .little);
        std.mem.writeInt(i64, bytes[16..24], info.mtime_ns, .little);
        return host.give(out[0..cap], &bytes);
    }

    fn readLink(ctx: ?*anyopaque, path: [*]const u8, len: u32, out: [*]u8, cap: u32) callconv(.c) i32 {
        const host = of(ctx);
        if (host.again(out[0..cap])) |n| return n;
        return host.answerBytes(host.files.readLink(host.start(), path[0..len]), out[0..cap]);
    }

    fn read(ctx: ?*anyopaque, path: [*]const u8, len: u32, offset: u64, max: u32, out: [*]u8, cap: u32) callconv(.c) i32 {
        const host = of(ctx);
        assert(max <= cap);
        const got = host.files.read(host.start(), path[0..len], offset, out[0..max]) catch return host.exhausted(out[0..cap]);
        return switch (got) {
            .ok => |n| @intCast(n),
            .not_found => -1,
            .failed => |text| fail(out[0..cap], text),
        };
    }

    fn list(ctx: ?*anyopaque, path: [*]const u8, len: u32, out: [*]u8, cap: u32) callconv(.c) i32 {
        const host = of(ctx);
        if (host.again(out[0..cap])) |n| return n;
        const arena = host.start();
        const names = switch (host.files.list(arena, path[0..len]) catch return host.exhausted(out[0..cap])) {
            .ok => |names| names,
            .not_found => return -1,
            .failed => |text| return fail(out[0..cap], text),
        };
        var total: usize = 0;
        for (names) |name| total += name.len + 1;
        var all = std.ArrayList(u8).initCapacity(arena, total) catch return host.exhausted(out[0..cap]);
        for (names) |name| {
            all.appendSliceAssumeCapacity(name);
            all.appendAssumeCapacity(0);
        }
        return host.give(out[0..cap], all.items);
    }

    fn makePath(ctx: ?*anyopaque, path: [*]const u8, len: u32, out: [*]u8, cap: u32) callconv(.c) i32 {
        const host = of(ctx);
        return host.answerDone(host.files.makePath(host.start(), path[0..len]), out[0..cap]);
    }

    fn writeAtomic(ctx: ?*anyopaque, path: [*]const u8, len: u32, data: [*]const u8, data_len: u32, out: [*]u8, cap: u32) callconv(.c) i32 {
        const host = of(ctx);
        return host.answerDone(host.files.writeAtomic(host.start(), path[0..len], data[0..data_len]), out[0..cap]);
    }

    fn remove(ctx: ?*anyopaque, path: [*]const u8, len: u32, out: [*]u8, cap: u32) callconv(.c) i32 {
        const host = of(ctx);
        return host.answerDone(host.files.remove(host.start(), path[0..len]), out[0..cap]);
    }
};

// What the host uses.

/// The state one workspace carries between tool calls: what the model has read, the shell's working
/// directory, and its tasks.
pub const Workspace = struct {
    gpa: Allocator,
    root: []const u8, // absolute, borrowed
    /// Opens with the first call, since `init` cannot fail.
    handle: ?*Handle = null,
    /// The session of the next call may have read files before this workspace opened.
    resumed: bool = false,
    /// The tokens a Read may still return this turn, or null for no budget.
    read_room: ?u64 = null,
    /// The cwd markers of the commands that moved to the background, until each ends.
    moved: std.AutoArrayHashMapUnmanaged([9]u8, []u8) = .empty,
    /// The exit line and the marker that `endTask` returned last.
    ended: ?*Answer = null,
    marker: ?[]u8 = null,

    pub const Result = struct {
        text: []u8, // owned by the caller, free with gpa
        is_error: bool,
        /// For a Bash result: the host keeps the task file, which holds output the result cut.
        keep_output: bool = false,
    };

    pub fn init(gpa: Allocator, root: []const u8) Workspace {
        return .{ .gpa = gpa, .root = root };
    }

    pub fn deinit(self: *Workspace) void {
        for (self.moved.values()) |marker| self.gpa.free(marker);
        self.moved.deinit(self.gpa);
        if (self.marker) |marker| self.gpa.free(marker);
        zw_result_free(self.ended);
        zw_close(self.handle);
        self.* = undefined;
    }

    fn open(self: *Workspace) OutOfMemory!*Handle {
        if (self.handle == null) self.handle = zw_open_on(self.root.ptr, size(self.root), &Host.functions);
        return self.handle orelse error.OutOfMemory;
    }

    /// Runs one Read, Write, or Edit call. An unknown name returns an error result.
    pub fn run(self: *Workspace, files: Fs, name: []const u8, input: []const u8) OutOfMemory!Result {
        const w = try self.open();
        zw_read_room(w, self.read_room orelse std.math.maxInt(u64));
        var host: Host = .init(self.gpa, files);
        zw_set_context(w, &host);
        const answer = zw_run(w, name.ptr, size(name), input.ptr, size(input), @intFromBool(self.resumed));
        return replyOf(self.gpa, try host.take(answer));
    }

    /// Checks a Bash call and plans its command, which the caller frees.
    pub fn prepareBash(self: *Workspace, files: Fs, input: []const u8, facts: TaskFacts) OutOfMemory!Prepared {
        const w = try self.open();
        var host: Host = .init(self.gpa, files);
        zw_set_context(w, &host);
        const answer = try host.take(zw_bash_prepare(
            w,
            input.ptr,
            size(input),
            facts.call_id.ptr,
            size(facts.call_id),
            facts.temp_dir.ptr,
            size(facts.temp_dir),
            facts.session.ptr,
            size(facts.session),
            std.mem.readInt(u64, &facts.random, .little),
            @intFromBool(facts.background),
        ));
        switch (kindOf(answer)) {
            .reply => return .{ .reply = try replyOf(self.gpa, answer) },
            .plan => return .{ .plan = .of(answer) },
            .retry => {
                zw_result_free(answer);
                return .retry;
            },
            .stop, .command => unreachable,
        }
    }

    /// The result of a planned Bash call, from what its process did.
    pub fn finishBash(self: *Workspace, files: Fs, plan: *const Plan, outcome: ShellOutcome) OutOfMemory!Result {
        const w = try self.open();
        const marker: ?[]u8 = if (outcome == .moved) try self.gpa.dupe(u8, plan.marker) else null;
        errdefer if (marker) |m| self.gpa.free(m);
        if (marker != null) try self.moved.ensureUnusedCapacity(self.gpa, 1);
        var host: Host = .init(self.gpa, files);
        zw_set_context(w, &host);
        const result = try replyOf(self.gpa, try host.take(switch (outcome) {
            .ran => |ran| finished: {
                const kind: u32, const value: i32 = switch (ran.status) {
                    .exited => |code| .{ 0, code },
                    .signal => |signal| .{ 1, @intCast(signal) },
                    .unknown => .{ 2, 0 },
                };
                const flags = @as(u32, @intFromBool(ran.timed_out)) |
                    @as(u32, @intFromBool(ran.stdout_cut)) << 1 |
                    @as(u32, @intFromBool(ran.stderr_cut)) << 2 |
                    @as(u32, @intFromBool(ran.cwd != null)) << 3 |
                    @as(u32, @intFromBool(ran.capped)) << 4;
                const cwd = ran.cwd orelse "";
                break :finished zw_bash_finish(w, plan.answer, ran.stdout.ptr, size(ran.stdout), ran.stderr.ptr, size(ran.stderr), kind, value, flags, cwd.ptr, size(cwd));
            },
            .failed => |text| zw_bash_finish(w, plan.answer, text.ptr, size(text), null, 0, 3, 0, 0, null, 0),
            .started => zw_bash_finish(w, plan.answer, null, 0, null, 0, 4, 0, 0, null, 0),
            .moved => zw_bash_finish(w, plan.answer, null, 0, null, 0, 5, 0, 0, null, 0),
        }));
        if (marker) |m| self.moved.putAssumeCapacityNoClobber(plan.task, m);
        return result;
    }

    /// Records how background task `id` ended, and returns what the host appends and deletes. The slices
    /// live until the next call. Null for a task that is not in the background.
    pub fn endTask(self: *Workspace, id: [9]u8, end: tasks.End) OutOfMemory!?Ended {
        const kind, const value = end.code();
        const answer = zw_task_end(try self.open(), &id, kind, value) orelse return null;
        zw_result_free(self.ended);
        self.ended = answer;
        if (self.marker) |marker| self.gpa.free(marker);
        self.marker = if (self.moved.fetchOrderedRemove(id)) |entry| entry.value else null;
        return .{ .exit_line = textOf(answer), .marker = self.marker };
    }

    /// The notice of an ended background task, once, owned by the caller. A stopped task has none.
    pub fn taskNotice(self: *Workspace, files: Fs, id: [9]u8) OutOfMemory!?[]u8 {
        const w = try self.open();
        var host: Host = .init(self.gpa, files);
        zw_set_context(w, &host);
        return noticeOf(self.gpa, try host.take(zw_task_notice(w, &id)));
    }

    /// Checks a TaskStop call.
    pub fn prepareTaskStop(self: *Workspace, _: Fs, input: []const u8) OutOfMemory!TaskStop {
        const answer = zw_task_stop_prepare(try self.open(), input.ptr, size(input)) orelse return error.OutOfMemory;
        if (kindOf(answer) == .reply) return .{ .reply = try replyOf(self.gpa, answer) };
        defer zw_result_free(answer);
        assert(kindOf(answer) == .stop);
        return .{ .stop = textOf(answer)[0..9].* };
    }

    /// The answer to a TaskStop of background task `id`, owned by the caller.
    pub fn finishTaskStop(self: *Workspace, id: [9]u8, outcome: StopOutcome) OutOfMemory!Result {
        const end: tasks.End = switch (outcome) {
            .stopped => .stopped,
            .ended => |end| end,
        };
        const kind, const value = end.code();
        const answer = zw_task_stop_finish(try self.open(), &id, kind, value) orelse return error.OutOfMemory;
        return replyOf(self.gpa, answer);
    }

    /// The stall notice of background task `id`, whose task file ends at the prompt `tail`, owned by the
    /// caller. Null for a task that is not in the background.
    pub fn stallNotice(self: *Workspace, id: [9]u8, tail: []const u8) OutOfMemory!?[]u8 {
        const answer = zw_task_stalled(try self.open(), &id, tail.ptr, size(tail)) orelse return error.OutOfMemory;
        return noticeOf(self.gpa, answer);
    }

    /// Whether a background task runs or has an end not reported yet.
    pub fn busy(self: *const Workspace) bool {
        return zw_busy(self.handle orelse return false) != 0;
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
    /// The host serves background tasks.
    background: bool = false,
};

/// A TaskStop call either ends at its checks or needs the host to stop background task `stop`.
pub const TaskStop = union(enum) { reply: Workspace.Result, stop: [9]u8 };

/// What the host found when it went to stop a task.
pub const StopOutcome = union(enum) { stopped, ended: tasks.End };

/// What the host does when a background task ends.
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

/// A command for the host to run, as `zw_bash_prepare` returned it. The slices live until `deinit`.
pub const Plan = struct {
    answer: *Answer,
    task: [9]u8,
    script: []const u8,
    cwd: []const u8,
    timeout_ms: u64,
    /// The task file.
    output: []const u8,
    /// Where the script writes its final working directory.
    marker: []const u8,
    background: bool,
    /// The timeout stops the command. Otherwise it moves to the background then.
    kill_on_timeout: bool,
    limit_ms: u64,
    max_stream_bytes: u32,
    output_cap: u64,
    output_cap_marker: []const u8,

    fn of(answer: *Answer) Plan {
        return .{
            .answer = answer,
            .task = zw_result_task_ptr(answer).*,
            .script = textOf(answer),
            .cwd = zw_result_cwd_ptr(answer)[0..zw_result_cwd_len(answer)],
            .timeout_ms = zw_result_timeout_ms(answer),
            .output = zw_result_output_ptr(answer)[0..zw_result_output_len(answer)],
            .marker = zw_result_marker_ptr(answer)[0..zw_result_marker_len(answer)],
            .background = zw_result_background(answer) != 0,
            .kill_on_timeout = zw_result_kill_on_timeout(answer) != 0,
            .limit_ms = zw_result_limit_ms(answer),
            .max_stream_bytes = zw_result_stream_cap(answer),
            .output_cap = zw_result_output_cap(answer),
            .output_cap_marker = zw_result_output_cap_marker_ptr(answer)[0..zw_result_output_cap_marker_len(answer)],
        };
    }

    /// Frees the plan, and forgets its task unless it runs in the background.
    pub fn deinit(plan: *Plan) void {
        zw_result_free(plan.answer);
        plan.* = undefined;
    }
};

pub const Status = union(enum) { exited: i32, signal: u32, unknown };

/// What a planned command did. The bytes are borrowed for the `finishBash` call.
pub const ShellOutput = struct {
    stdout: []const u8,
    stderr: []const u8,
    status: Status,
    timed_out: bool,
    capped: bool,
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
    /// The host could not run or wait for the command.
    failed: []const u8,
};

/// The variables a command starts with.
pub const Environment = struct { names: []const []const u8, values: []const []const u8 };

/// The command's environment, in `arena`, from the host's.
pub fn childEnvironment(arena: Allocator, names: []const []const u8, values: []const []const u8) OutOfMemory!Environment {
    var block: std.ArrayList(u8) = .empty;
    for (names, values) |name, value| {
        try block.ensureUnusedCapacity(arena, name.len + value.len + 2);
        block.appendSliceAssumeCapacity(name);
        block.appendAssumeCapacity('=');
        block.appendSliceAssumeCapacity(value);
        block.appendAssumeCapacity(0);
    }
    const answer = zw_bash_environment(block.items.ptr, size(block.items)) orelse return error.OutOfMemory;
    defer zw_result_free(answer);
    var child_names: std.ArrayList([]const u8) = .empty;
    var child_values: std.ArrayList([]const u8) = .empty;
    var entries = std.mem.splitScalar(u8, try arena.dupe(u8, textOf(answer)), 0);
    while (entries.next()) |entry| {
        const at = std.mem.findScalar(u8, entry, '=') orelse continue;
        try child_names.append(arena, entry[0..at]);
        try child_values.append(arena, entry[at + 1 ..]);
    }
    return .{ .names = child_names.items, .values = child_values.items };
}

/// `answer`'s text in `arena`.
fn kept(arena: Allocator, answer: ?*Answer) OutOfMemory![]const u8 {
    const got = answer orelse return error.OutOfMemory;
    defer zw_result_free(got);
    return arena.dupe(u8, textOf(got));
}

/// `bytes` as UTF-8, with U+FFFD for what is not.
pub fn lossy(arena: Allocator, bytes: []const u8) OutOfMemory![]const u8 {
    return kept(arena, zw_lossy(bytes.ptr, size(bytes)));
}

pub const tasks = struct {
    /// How often a host checks a quiet background command.
    pub const stall_poll_ms: u64 = 5_000;
    /// How long a task file stays quiet before the host checks its tail for a prompt.
    pub const stall_silence_ms: u64 = 45_000;
    /// The end of a task file that a notice shows.
    pub const tail_bytes: u64 = 1024;
    /// The tasks one workspace tracks at once.
    pub const max_tasks: u32 = 32;

    /// How a task ended.
    pub const End = union(enum) {
        /// The command exited with this status, 128 + n for signal n.
        exited: i32,
        /// The executor failed, so the exit code is unknown.
        failed,
        /// The background limit stopped it.
        expired,
        /// The task file reached its cap.
        capped,
        /// TaskStop or the turn end stopped it.
        stopped,

        fn code(end: End) struct { u32, i32 } {
            return switch (end) {
                .exited => |value| .{ 0, value },
                .failed => .{ 1, 0 },
                .expired => .{ 2, 0 },
                .capped => .{ 3, 0 },
                .stopped => .{ 4, 0 },
            };
        }
    };

    /// `text` without its terminal escapes.
    pub fn withoutEscapes(arena: Allocator, text: []const u8) OutOfMemory![]const u8 {
        return kept(arena, zw_without_escapes(text.ptr, size(text)));
    }

    /// Whether `tail`, the end of a quiet task file, is a prompt that waits for an answer.
    pub fn prompting(_: Allocator, tail: []const u8) OutOfMemory!bool {
        return zw_is_prompt(tail.ptr, size(tail)) != 0;
    }
};

pub const rules = struct {
    pub const Harness = enum(u32) { claude = 0, codex = 1, generic = 2 };

    pub const Options = struct {
        /// The working directory, absolute and resolved.
        root: []const u8,
        /// The user's home directory, or empty to read only the project's files.
        home: []const u8 = "",
        /// `$CODEX_HOME`, or empty for `~/.codex`.
        codex_home: []const u8 = "",
        harness: Harness,
    };

    /// The two texts, empty when there is nothing to say. Both live in the caller's arena.
    pub const Rules = struct { instructions: []const u8 = "", skills: []const u8 = "" };

    /// Reads the rules and skills for a session in `options.root`.
    pub fn load(arena: Allocator, files: Fs, options: Options) OutOfMemory!Rules {
        const w = zw_open_on(options.root.ptr, size(options.root), &Host.functions) orelse return error.OutOfMemory;
        defer zw_close(w);
        var host: Host = .init(arena, files);
        zw_set_context(w, &host);
        const text = try kept(arena, try host.take(zw_rules(
            w,
            @backingInt(options.harness),
            options.home.ptr,
            size(options.home),
            options.codex_home.ptr,
            size(options.codex_home),
        )));
        // The list of skills quotes paths, whose bytes need not be UTF-8.
        const valid = if (std.unicode.utf8ValidateSlice(text)) text else try lossy(arena, text);
        return std.json.parseFromSliceLeaky(Rules, arena, valid, .{}) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            // The library wrote the object.
            else => unreachable,
        };
    }
};

pub const codex = struct {
    pub const Result = Workspace.Result;

    /// A command for the host to run with `bash -c script` in `workdir`. The slices live until `deinit`.
    pub const Command = struct {
        answer: *Answer,
        script: []const u8,
        workdir: []const u8,

        pub fn deinit(command: Command) void {
            zw_result_free(command.answer);
        }
    };

    pub const Prepared = union(enum) {
        /// The call's result, text owned by the caller, free with gpa.
        reply: Result,
        /// A command to run, which the caller frees.
        command: Command,
    };

    /// Plans one call of the catalog in `root`, an absolute path.
    pub fn prepare(
        gpa: Allocator,
        _: Allocator,
        files: Fs,
        root: []const u8,
        name: []const u8,
        input: []const u8,
    ) OutOfMemory!codex.Prepared {
        const w = zw_open_on(root.ptr, size(root), &Host.functions) orelse return error.OutOfMemory;
        defer zw_close(w);
        var host: Host = .init(gpa, files);
        zw_set_context(w, &host);
        const answer = try host.take(zw_codex_prepare(w, name.ptr, size(name), input.ptr, size(input)));
        if (kindOf(answer) == .reply) return .{ .reply = try replyOf(gpa, answer) };
        assert(kindOf(answer) == .command);
        return .{ .command = .{
            .answer = answer,
            .script = textOf(answer),
            .workdir = zw_result_cwd_ptr(answer)[0..zw_result_cwd_len(answer)],
        } };
    }

    /// The result of a command the host ran. `code` is the exit code, or 128 plus the signal.
    pub fn finish(
        gpa: Allocator,
        command: Command,
        output: []const u8,
        code: u32,
        elapsed_ns: u64,
        chunk: [3]u8,
        model: []const u8,
        token_budget: u64,
    ) OutOfMemory!Result {
        const answer = zw_codex_finish(
            command.answer,
            output.ptr,
            size(output),
            code,
            elapsed_ns,
            std.mem.readInt(u24, &chunk, .little),
            model.ptr,
            size(model),
            token_budget,
        ) orelse return error.OutOfMemory;
        return replyOf(gpa, answer);
    }

    /// The call's `output_token_budget` when the host has none.
    pub fn budget(model: []const u8) u64 {
        return zw_codex_budget(model.ptr, size(model));
    }
};

pub const delegate = struct {
    /// The host's temporary directory, the session, and 8 random bytes that name the scratch directory.
    pub const Facts = struct {
        temp_dir: []const u8,
        session: []const u8,
        random: [8]u8,
    };

    /// A command for the host to run as `bash -c script` in `workdir`. `work` is the directory to delete
    /// once `finish` returns. The slices live until `deinit`.
    pub const Command = struct {
        /// The command belongs to a workspace, which stays open for `finish`.
        handle: *Handle,
        answer: *Answer,
        script: []const u8,
        workdir: []const u8,
        work: []const u8,

        pub fn deinit(command: Command) void {
            zw_result_free(command.answer);
            zw_close(command.handle);
        }
    };

    /// A reply, its text owned by the caller and freed with gpa.
    pub const Result = Workspace.Result;

    pub const Prepared = union(enum) { reply: delegate.Result, command: delegate.Command };

    /// Plans one `sh.command` call: writes the base into a scratch tree and returns the script.
    pub fn prepare(gpa: Allocator, _: Allocator, files: Fs, facts: Facts, input: []const u8) OutOfMemory!delegate.Prepared {
        assert(facts.temp_dir.len > 0);
        // A delegated command names every path itself, so the root decides nothing.
        const w = zw_open_on("/", 1, &Host.functions) orelse return error.OutOfMemory;
        var open = true;
        defer if (open) zw_close(w);
        var host: Host = .init(gpa, files);
        zw_set_context(w, &host);
        const answer = try host.take(zw_delegate_prepare(
            w,
            input.ptr,
            size(input),
            facts.temp_dir.ptr,
            size(facts.temp_dir),
            facts.session.ptr,
            size(facts.session),
            std.mem.readInt(u64, &facts.random, .little),
        ));
        if (kindOf(answer) == .reply) return .{ .reply = try replyOf(gpa, answer) };
        assert(kindOf(answer) == .command);
        open = false;
        return .{ .command = .{
            .handle = w,
            .answer = answer,
            .script = textOf(answer),
            .workdir = zw_result_cwd_ptr(answer)[0..zw_result_cwd_len(answer)],
            .work = zw_result_output_ptr(answer)[0..zw_result_output_len(answer)],
        } };
    }

    /// The reply for a command the host ran, with `output` its stdout and stderr.
    pub fn finish(gpa: Allocator, files: Fs, command: delegate.Command, output: []const u8, code: u32) OutOfMemory!delegate.Result {
        var host: Host = .init(gpa, files);
        zw_set_context(command.handle, &host);
        const answer = zw_delegate_finish(command.answer, output.ptr, size(output), code);
        return replyOf(gpa, try host.take(answer));
    }
};
