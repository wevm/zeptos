//! The workspace tools as a wasm32-freestanding module for JavaScript hosts, built by
//! `zig build workspace-wasm` into `zeptos-workspace.wasm`. The host implements the `env`
//! imports synchronously (Node's `fs.*Sync`) and runs Bash commands itself. `zig build` also
//! writes `zeptos-workspace-counted.wasm`, whose task ids are counted as `zeptos-counted`'s are
//! (`b11111111`, then `b22222222`), for the TypeScript workspace test. The package never ships it.
//!
//! All sizes and pointers are u32 offsets into this module's memory. Strings are UTF-8 byte
//! ranges given as a pointer and a length, never NUL-terminated. A handle is a nonzero u32, and
//! 0 means out of memory or a wrong argument. An empty string may be passed as pointer 0 with
//! length 0.
//!
//! Exports:
//!
//! - `zw_allocate(len) -> ptr`: `len` bytes for the host to write arguments into, 0 when out of
//!   memory. `zw_free(ptr, len)` returns them.
//! - `zw_open(root_ptr, root_len) -> workspace`: a workspace whose relative paths resolve against
//!   the absolute directory `root`. The module copies `root`. `zw_close(workspace)` ends it.
//! - `zw_run(workspace, name_ptr, name_len, input_ptr, input_len, resumed) -> result`: one Read,
//!   Write, or Edit call. `input` is the tool_use input JSON as the model sent it. `resumed` is 1
//!   when the session may have read files before the workspace opened, else 0. Unknown names give
//!   an error result.
//! - `zw_bash_prepare(workspace, input_ptr, input_len, call_id_ptr, call_id_len, temp_ptr,
//!   temp_len, session_ptr, session_len, random, background) -> result`: checks a Bash call.
//!   `call_id` is its tool_use id, `temp` the host's temporary directory, `session` the session
//!   id (`local` without one), and `random` a fresh random u64 whose little endian bytes draw
//!   the task id. `background` is 1 when the host serves background tasks (see below), else 0:
//!   then `run_in_background` is refused and every command is stopped at its timeout. The
//!   result is a final reply, a plan to run, or a retry (`zw_result_kind` is 0, 1, or 2). On a
//!   retry the task id is taken, so the host frees the result and prepares again with a new
//!   `random`. A plan tracks its task until it is freed, which must happen before `zw_close`.
//! - `zw_bash_finish(workspace, plan, stdout_ptr, stdout_len, stderr_ptr, stderr_len, status_kind,
//!   status_value, flags, cwd_ptr, cwd_len) -> result`: the reply for a plan the host ran.
//!   `status_kind` is 0 for an exit (`status_value` is the code), 1 for a signal (`status_value`
//!   is its number), 2 for anything else, and 3 when the host could not run or wait for the
//!   command (`stdout` then holds the reason, which follows "command executor: "), 4 when a
//!   background plan's command started, and 5 when a foreground command reached its timeout and
//!   now runs in the background (the other arguments are then ignored). `flags` is a
//!   bit set: 1 timed out, 2 stdout cut, 4 stderr cut, 8 the marker was read (`cwd` holds its
//!   contents), 16 the task file reached its cap. The plan stays valid and is freed with
//!   `zw_result_free`. After this call the host deletes the task file unless
//!   `zw_result_keep_output` of the reply is 1.
//! - `zw_task_end(workspace, id_ptr, end_kind, end_value) -> result`: records how background
//!   task `id` ended, 9 bytes at `id_ptr` (`zw_result_task_ptr` of its plan). `end_kind` is 0
//!   for an exit with status `end_value` (128 + n for signal n), 1 for an executor failure, 2
//!   for the background limit, 3 for the file cap, and 4 for TaskStop or the end of a turn. The
//!   result's text is the exit line the host appends to the task file. 0 for a task that is not
//!   in the background.
//! - `zw_task_notice(workspace, id_ptr) -> result`: the `<task-notification>` of an ended task,
//!   read from the end of its task file, once. The text is empty when there is none (a stopped
//!   task, or one reported already).
//! - `zw_task_stall(workspace, id_ptr) -> result`: the stall notice when the tail of the task
//!   file ends at an interactive prompt, else an empty text.
//! - `zw_task_stop_prepare(workspace, input_ptr, input_len) -> result`: checks a TaskStop call.
//!   Kind 0 is the final reply. Kind 3 names, in its 9 byte text, a running background task for
//!   the host to stop.
//! - `zw_task_stop_finish(workspace, id_ptr, end_kind, end_value) -> result`: the TaskStop reply.
//!   `end_kind` 4 means the host stopped the task and recorded that with `zw_task_end` and
//!   `zw_task_notice`. Any other kind is the end it found the task had already reached, not
//!   recorded yet, whose notice still follows.
//! - `zw_codex_prepare(workspace, name_ptr, name_len, input_ptr, input_len) -> result`: one call
//!   of the codex harness's catalog (`codex.zig`). Kind 0 is the final reply. Kind 4 is a
//!   command for the host to run as `bash -c <text>` in `cwd`, run to its end with stdout and
//!   stderr on one pipe, in the environment from `zw_bash_environment`.
//! - `zw_codex_finish(command, output_ptr, output_len, code, elapsed_ns, chunk, model_ptr,
//!   model_len, budget) -> result`: the reply for a kind 4 `command` the host ran. `code` is the
//!   exit code, or 128 plus the signal, `elapsed_ns` the u64 wall time, the low 3 bytes of `chunk`
//!   random, `model` the session's model, and `budget` the call's u64 `output_token_budget`. The
//!   command stays valid until `zw_result_free`.
//! - `zw_delegate_prepare(workspace, input_ptr, input_len, temp_ptr, temp_len, session_ptr,
//!   session_len, random) -> result`: one `sh.command` the brain's sandbox delegates
//!   (`delegate.zig`). Kind 0 is the final reply. Kind 4 is a command to run as for
//!   `zw_codex_prepare`, and `zw_result_output_ptr` names the scratch directory the host deletes
//!   once `zw_delegate_finish` returns. `random` names that directory.
//! - `zw_delegate_finish(command, output_ptr, output_len, code) -> result`: the reply for a kind 4
//!   `sh.command` the host ran: the exit code, the output, and the scratch tree's changes.
//! - `zw_codex_budget(model_ptr, model_len) -> u64`: the budget of a call that names none, for
//!   `model`.
//! - `zw_read_room(workspace, room)`: the u64 tokens a Read may return under `allow_large`, a
//!   hand call's `output_token_budget`, or the u64 maximum for none.
//! - `zw_generic_prepare(workspace, name_ptr, name_len, input_ptr, input_len) -> result`: one
//!   call of the generic harness's catalog (`generic.zig`). Kind 0 is the final reply, and kind
//!   4 a `shell` command for the host to run as for `zw_codex_prepare`.
//! - `zw_generic_finish(command, output_ptr, output_len, code, duration_ms) -> result`: the
//!   reply for a kind 4 `shell` command the host ran, with its u64 wall time in milliseconds.
//! - `zw_bash_environment(env_ptr, env_len) -> result`: the environment a command starts with,
//!   from the host's. Both are `NAME=value` entries, each followed by a NUL byte. The result's
//!   text holds the command's entries.
//! - `zw_rules(workspace, harness, home_ptr, home_len, codex_home_ptr, codex_home_len) -> result`:
//!   the user's and the repository's rules and skills for a session in the workspace
//!   (`rules.zig`). `harness` is 0 for claude, 1 for codex, and 2 for generic, `home` the home
//!   directory, and `codex_home` `$CODEX_HOME`, each empty when the host has none. The text is a
//!   JSON object with the `instructions` and `skills` of the engine's `settings`.
//! - Result accessors: `zw_result_text_ptr(result)` and `zw_result_text_len(result)` (the reply
//!   text, or for a plan the script to run as `bash -c <script>`), `zw_result_is_error(result)`,
//!   `zw_result_keep_output(result)`, `zw_result_kind(result)`, `zw_result_cwd_ptr(result)` and
//!   `zw_result_cwd_len(result)` (the directory to run a plan or a command in),
//! `zw_result_timeout_ms(result)`
//!   (when to kill the plan's process group), `zw_result_stream_cap(result)` (the bytes to keep
//!   of each of stdout and stderr), `zw_result_output_ptr(result)` and
//!   `zw_result_output_len(result)` (the task file), `zw_result_marker_ptr(result)` and
//!   `zw_result_marker_len(result)` (the cwd marker file), `zw_result_task_ptr(result)` (the 9
//!   byte task id), `zw_result_background(result)`, `zw_result_kill_on_timeout(result)`, and
//!   `zw_result_limit_ms(result)` (the u64 background limit), `zw_result_output_cap(result)` (the
//! u64
//!   bytes a task file may hold), and `zw_result_output_cap_marker_ptr(result)` and
//!   `zw_result_output_cap_marker_len(result)` (the text written in place of the chunk that
//!   passes it). `zw_result_free(result)` frees a result.
//!
//! A plan runs as `bash -c <script>` in `cwd` with stdin closed, stdout and stderr on separate
//! pipes, in a new process group, with the environment from `zw_bash_environment`. The host keeps
//! the first `stream_cap` bytes of each stream, kills the group at the timeout, and after a
//! command that did not time out reads the marker file, if it exists, into `cwd`, then deletes
//! it. Before the command the host creates the task file's directory with mode 0700 and the
//! file, and appends every chunk of both streams to it in arrival order. In place of the chunk
//! that takes the total past `output_cap` it writes the cap marker, stops writing, kills the
//! group, and sets flag 16. If the file cannot be created the command runs without it.
//!
//! A host that passes `background` 1 also runs background tasks, as `src/host/workspace.zig`
//! does. A plan with `zw_result_background` 1 runs in the workspace root, and the host answers
//! `zw_bash_finish` kind 4 at once. At the timeout a plan with `zw_result_kill_on_timeout` 0 is
//! not killed: the host answers kind 5 and keeps it running. Either way the host keeps the task
//! file, kills the group `zw_result_limit_ms` later (from the start, or from the move), and when
//! the command ends calls `zw_task_end`, appends the exit line, deletes the cwd marker of a moved
//! command, and sends `zw_task_notice` to the engine as a `notice` command. While the file stays
//! quiet for 45,000 ms it asks `zw_task_stall` once. When a turn ends it kills every group still
//! running and records `zw_task_end` kind 4.
//!
//! Imports, module `env`, one per primitive of `fs.zig`. Each gets a path as `(path_ptr,
//! path_len)` and an output buffer as `(out_ptr, out_cap)`, and returns an i32 status:
//!
//! - `n >= 0`: success with an `n` byte answer in the buffer. When `n > out_cap` the answer did
//!   not fit and nothing was written, and the module calls again with a buffer of `n` bytes.
//! - `-1`: the path does not exist (`ENOENT`).
//! - `-2 - n`: failure, with an `n` byte error text in the buffer, at most `out_cap`. The text is
//!   a POSIX code such as `EACCES` (Node's `error.code`), which the module turns into Rust's
//!   `io::Error` display from `fs.errno_texts`, or any other text, which tools show unchanged.
//!   For `zw_fs_write_atomic` the code follows the step, as in `rename: EACCES`.
//!
//! - `zw_fs_real_path(path_ptr, path_len, out_ptr, out_cap)`: the canonical path (`realpathSync`).
//! - `zw_fs_stat(path_ptr, path_len, follow, out_ptr, out_cap)`: `statSync` when `follow` is 1,
//!   `lstatSync` when 0. The answer is 24 bytes, little endian: u32 kind (0 file, 1 directory, 2
//!   symbolic link, 3 other), u32 zero, u64 size, i64 modification time in nanoseconds.
//! - `zw_fs_read_link(path_ptr, path_len, out_ptr, out_cap)`: the link's target (`readlinkSync`).
//! - `zw_fs_read(path_ptr, path_len, offset, max, out_ptr, out_cap)`: up to `max` bytes at the u64
//!   `offset` (`readSync` with a position), where `max <= out_cap`. 0 means the end of the file.
//!   An error text may use all of `out_cap`.
//! - `zw_fs_list(path_ptr, path_len, out_ptr, out_cap)`: the directory's names in its order,
//!   each followed by a NUL byte (`readdirSync`).
//! - `zw_fs_make_path(path_ptr, path_len, out_ptr, out_cap)`: `mkdirSync` with `recursive`.
//!   Answers 0 bytes.
//! - `zw_fs_write_atomic(path_ptr, path_len, data_ptr, data_len, out_ptr, out_cap)`: writes a
//!   temporary file beside the path, syncs it, gives it the existing file's mode, and renames it
//!   over the path. Answers 0 bytes. A failure text starts with the step that failed:
//!   "create temp file: ", "write: ", "sync: ", "permissions: ", or "rename: ".
//! - `zw_fs_remove(path_ptr, path_len, out_ptr, out_cap)`: `unlinkSync`, for the codex
//!   harness's `apply_patch`. Answers 0 bytes.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const workspace = @import("workspace.zig");
const fs = workspace.fs;
const options = @import("options");

// A Bash call needs more than 512 KB of heap, so memory grows by 1 MB (src/wasm_heap.zig).
const gpa = @import("wasm_heap").allocator(1 << 20);

// The imports. A wasm build imports them from module `env`, and the Swift binding's static
// library (`src/swift.zig`) links them to its `@_cdecl` functions of the same names.
const import_library: ?[]const u8 = if (@import("builtin").cpu.arch.isWasm()) "env" else null;

const zw_fs_real_path = @extern(
    *const fn ([*]const u8, u32, [*]u8, u32) callconv(.c) i32,
    .{ .name = "zw_fs_real_path", .library_name = import_library },
);

const zw_fs_stat = @extern(
    *const fn ([*]const u8, u32, u32, [*]u8, u32) callconv(.c) i32,
    .{ .name = "zw_fs_stat", .library_name = import_library },
);

const zw_fs_read_link = @extern(
    *const fn ([*]const u8, u32, [*]u8, u32) callconv(.c) i32,
    .{ .name = "zw_fs_read_link", .library_name = import_library },
);

const zw_fs_read = @extern(
    *const fn ([*]const u8, u32, u64, u32, [*]u8, u32) callconv(.c) i32,
    .{ .name = "zw_fs_read", .library_name = import_library },
);

const zw_fs_list = @extern(
    *const fn ([*]const u8, u32, [*]u8, u32) callconv(.c) i32,
    .{ .name = "zw_fs_list", .library_name = import_library },
);

const zw_fs_make_path = @extern(
    *const fn ([*]const u8, u32, [*]u8, u32) callconv(.c) i32,
    .{ .name = "zw_fs_make_path", .library_name = import_library },
);

const zw_fs_remove = @extern(
    *const fn ([*]const u8, u32, [*]u8, u32) callconv(.c) i32,
    .{ .name = "zw_fs_remove", .library_name = import_library },
);

const zw_fs_write_atomic = @extern(
    *const fn ([*]const u8, u32, [*]const u8, u32, [*]u8, u32) callconv(.c) i32,
    .{ .name = "zw_fs_write_atomic", .library_name = import_library },
);

/// The first buffer for an answer or an error text. A longer answer gets a second call.
const first_cap: u32 = 4096;
/// The calls one primitive makes before it gives up on a host whose answer keeps growing.
const max_attempts: u32 = 3;
const stat_bytes: u32 = 24;
comptime {
    // An error text always fits the first buffer of a primitive.
    assert(first_cap >= stat_bytes);
    assert(max_attempts >= 2);
}

const Handle = struct {
    root: []u8,
    tools: workspace.Workspace,
    /// The task id draws so far, which a build with `counted_task_ids` uses in place of `random`.
    draws: u8 = 0,
};

const Result = struct {
    text: []u8,
    is_error: bool,
    keep_output: bool = false,
    plan: ?workspace.Plan = null,
    retry: bool = false,
    /// A TaskStop for the host to carry out: `text` is the task id.
    stop: bool = false,
    /// A codex or generic command for the host to run, its slices in `arena`: `text` is its
    /// script.
    command: ?Command = null,
};

const Command = struct {
    arena: *std.heap.ArenaAllocator,
    codex: workspace.codex.Command,
    /// Set for an `sh.command`, whose scratch directory the host deletes after the finish.
    delegate: ?workspace.delegate.Command = null,
};

/// The imports keep no state on this side, so the context is a placeholder.
var no_context: u8 = 0;
const files: fs.Fs = .{ .ctx = &no_context, .vtable = &.{
    .realPath = realPath,
    .stat = stat,
    .readLink = readLink,
    .read = read,
    .list = list,
    .makePath = makePath,
    .writeAtomic = writeAtomic,
    .remove = remove,
} };

export fn zw_allocate(len: u32) ?[*]u8 {
    const bytes = gpa.alloc(u8, len) catch return null;
    return bytes.ptr;
}

export fn zw_free(ptr: ?[*]u8, len: u32) void {
    const p = ptr orelse return;
    gpa.free(p[0..len]);
}

export fn zw_open(root_ptr: ?[*]const u8, root_len: u32) ?*Handle {
    const root = bytesOf(root_ptr, root_len) orelse return null;
    if (root.len == 0 or root[0] != '/') return null;
    const handle = gpa.create(Handle) catch return null;
    const copy = gpa.dupe(u8, root) catch {
        gpa.destroy(handle);
        return null;
    };
    handle.* = .{ .root = copy, .tools = .init(gpa, copy) };
    assert(handle.root.len == root.len);
    assert(handle.root[0] == '/');
    return handle;
}

export fn zw_close(handle: ?*Handle) void {
    const h = handle orelse return;
    h.tools.deinit();
    gpa.free(h.root);
    gpa.destroy(h);
}

export fn zw_run(
    handle: ?*Handle,
    name_ptr: ?[*]const u8,
    name_len: u32,
    input_ptr: ?[*]const u8,
    input_len: u32,
    resumed: u32,
) ?*Result {
    const h = handle orelse return null;
    const name = bytesOf(name_ptr, name_len) orelse return null;
    const input = bytesOf(input_ptr, input_len) orelse return null;
    h.tools.resumed = resumed != 0;
    const reply = h.tools.run(files, name, input) catch return null;
    return resultOf(reply.text, reply.is_error, null);
}

export fn zw_codex_prepare(
    handle: ?*Handle,
    name_ptr: ?[*]const u8,
    name_len: u32,
    input_ptr: ?[*]const u8,
    input_len: u32,
) ?*Result {
    const h = handle orelse return null;
    const name = bytesOf(name_ptr, name_len) orelse return null;
    const input = bytesOf(input_ptr, input_len) orelse return null;
    const arena = gpa.create(std.heap.ArenaAllocator) catch return null;
    arena.* = .init(gpa);
    const prepared = workspace.codex.prepare(
        gpa,
        arena.allocator(),
        files,
        h.root,
        name,
        input,
    ) catch {
        arena.deinit();
        gpa.destroy(arena);
        return null;
    };
    return commandOf(arena, switch (prepared) {
        .reply => |reply| .{ .reply = reply },
        .command => |command| .{ .command = command },
    });
}

export fn zw_codex_finish(
    command: ?*const Result,
    output_ptr: ?[*]const u8,
    output_len: u32,
    code: u32,
    elapsed_ns: u64,
    chunk: u32,
    model_ptr: ?[*]const u8,
    model_len: u32,
    budget: u64,
) ?*Result {
    const c = (command orelse return null).command orelse return null;
    const output = bytesOf(output_ptr, output_len) orelse return null;
    const model = bytesOf(model_ptr, model_len) orelse return null;
    const bytes = std.mem.toBytes(std.mem.nativeToLittle(u32, chunk));
    const reply = workspace.codex.finish(
        gpa,
        c.codex,
        output,
        code,
        elapsed_ns,
        bytes[0..3].*,
        model,
        budget,
    ) catch return null;
    return resultOf(reply.text, reply.is_error, null);
}

export fn zw_delegate_prepare(
    handle: ?*Handle,
    input_ptr: ?[*]const u8,
    input_len: u32,
    temp_ptr: ?[*]const u8,
    temp_len: u32,
    session_ptr: ?[*]const u8,
    session_len: u32,
    random: u64,
) ?*Result {
    _ = handle orelse return null;
    const input = bytesOf(input_ptr, input_len) orelse return null;
    const temp = bytesOf(temp_ptr, temp_len) orelse return null;
    const session = bytesOf(session_ptr, session_len) orelse return null;
    if (temp.len == 0) return null;
    const arena = gpa.create(std.heap.ArenaAllocator) catch return null;
    arena.* = .init(gpa);
    const facts: workspace.delegate.Facts = .{
        .temp_dir = temp,
        .session = session,
        .random = std.mem.toBytes(std.mem.nativeToLittle(u64, random)),
    };
    const prepared = workspace.delegate.prepare(gpa, arena.allocator(), files, facts, input) catch {
        arena.deinit();
        gpa.destroy(arena);
        return null;
    };
    const command = switch (prepared) {
        .reply => |reply| return commandOf(arena, .{ .reply = .{ .text = reply.text, .is_error = reply.is_error } }),
        .command => |command| command,
    };
    const result = commandOf(arena, .{ .command = .{
        .script = command.script,
        .workdir = command.workdir,
        .summary = "",
        .max_output_tokens = 0,
    } }) orelse return null;
    result.command.?.delegate = command;
    return result;
}

export fn zw_delegate_finish(
    command: ?*const Result,
    output_ptr: ?[*]const u8,
    output_len: u32,
    code: u32,
) ?*Result {
    const c = (command orelse return null).command orelse return null;
    const d = c.delegate orelse return null;
    const output = bytesOf(output_ptr, output_len) orelse return null;
    const reply = workspace.delegate.finish(gpa, files, d, output, code) catch return null;
    return resultOf(reply.text, reply.is_error, null);
}

export fn zw_codex_budget(model_ptr: ?[*]const u8, model_len: u32) u64 {
    return workspace.codex.budget(bytesOf(model_ptr, model_len) orelse return 0);
}

export fn zw_read_room(handle: ?*Handle, room: u64) void {
    (handle orelse return).tools.read_room = if (room == std.math.maxInt(u64)) null else room;
}

export fn zw_generic_prepare(
    handle: ?*Handle,
    name_ptr: ?[*]const u8,
    name_len: u32,
    input_ptr: ?[*]const u8,
    input_len: u32,
) ?*Result {
    const h = handle orelse return null;
    const name = bytesOf(name_ptr, name_len) orelse return null;
    const input = bytesOf(input_ptr, input_len) orelse return null;
    if (!std.mem.eql(u8, name, "shell")) {
        const reply = workspace.generic.run(gpa, files, h.root, name, input) catch return null;
        return resultOf(reply.text, reply.is_error, null);
    }
    const arena = gpa.create(std.heap.ArenaAllocator) catch return null;
    arena.* = .init(gpa);
    const prepared = workspace.generic.prepareShell(gpa, arena.allocator(), h.root, input) catch {
        arena.deinit();
        gpa.destroy(arena);
        return null;
    };
    return commandOf(arena, switch (prepared) {
        .reply => |reply| .{ .reply = reply },
        .run => |shell| .{
            .command = .{
                .script = shell.script,
                .workdir = shell.cwd,
                .summary = "",
                .max_output_tokens = 0,
            },
        },
    });
}

export fn zw_generic_finish(
    command: ?*const Result,
    output_ptr: ?[*]const u8,
    output_len: u32,
    code: u32,
    duration_ms: u64,
) ?*Result {
    _ = (command orelse return null).command orelse return null;
    const output = bytesOf(output_ptr, output_len) orelse return null;
    const reply = workspace.generic.finishShell(gpa, output, code, duration_ms) catch return null;
    return resultOf(reply.text, reply.is_error, null);
}

/// A reply, which frees `arena`, or a command, which keeps it until `zw_result_free`.
fn commandOf(
    arena: *std.heap.ArenaAllocator,
    prepared: union(enum) { reply: workspace.Workspace.Result, command: workspace.codex.Command },
) ?*Result {
    switch (prepared) {
        .reply => |reply| {
            arena.deinit();
            gpa.destroy(arena);
            return resultOf(reply.text, reply.is_error, null);
        },
        .command => |command| {
            assert(command.script.len != 0);
            const text = gpa.dupe(u8, command.script) catch null;
            const r = if (text) |t| resultOf(t, false, null) else null;
            const result = r orelse {
                arena.deinit();
                gpa.destroy(arena);
                return null;
            };
            assert(result.plan == null);
            result.command = .{ .arena = arena, .codex = command };
            return result;
        },
    }
}

export fn zw_bash_prepare(
    handle: ?*Handle,
    input_ptr: ?[*]const u8,
    input_len: u32,
    call_id_ptr: ?[*]const u8,
    call_id_len: u32,
    temp_ptr: ?[*]const u8,
    temp_len: u32,
    session_ptr: ?[*]const u8,
    session_len: u32,
    random: u64,
    background: u32,
) ?*Result {
    const h = handle orelse return null;
    const input = bytesOf(input_ptr, input_len) orelse return null;
    const facts: workspace.TaskFacts = .{
        .call_id = bytesOf(call_id_ptr, call_id_len) orelse return null,
        .temp_dir = bytesOf(temp_ptr, temp_len) orelse return null,
        .session = bytesOf(session_ptr, session_len) orelse return null,
        .random = if (options.counted_task_ids) counted: {
            h.draws +%= 1;
            break :counted @splat(h.draws);
        } else std.mem.toBytes(std.mem.nativeToLittle(u64, random)),
        .background = background == 1,
    };
    return switch (h.tools.prepareBash(files, input, facts) catch return null) {
        .reply => |reply| resultOf(reply.text, reply.is_error, null),
        .plan => |plan| resultOf(gpa.alloc(u8, 0) catch return null, false, plan),
        .retry => retry: {
            const r = resultOf(gpa.alloc(u8, 0) catch return null, false, null) orelse return null;
            r.retry = true;
            break :retry r;
        },
    };
}

export fn zw_bash_finish(
    handle: ?*Handle,
    plan: ?*Result,
    stdout_ptr: ?[*]const u8,
    stdout_len: u32,
    stderr_ptr: ?[*]const u8,
    stderr_len: u32,
    status_kind: u32,
    status_value: i32,
    flags: u32,
    cwd_ptr: ?[*]const u8,
    cwd_len: u32,
) ?*Result {
    const h = handle orelse return null;
    const p = if (plan) |r| if (r.plan) |*planned| planned else return null else return null;
    const stdout = bytesOf(stdout_ptr, stdout_len) orelse return null;
    const stderr = bytesOf(stderr_ptr, stderr_len) orelse return null;
    const cwd = bytesOf(cwd_ptr, cwd_len) orelse return null;
    const outcome: workspace.ShellOutcome = switch (status_kind) {
        0, 1, 2 => .{ .ran = .{
            .stdout = stdout,
            .stderr = stderr,
            .status = switch (status_kind) {
                0 => .{ .exited = status_value },
                1 => .{ .signal = std.math.lossyCast(u32, status_value) },
                else => .unknown,
            },
            .timed_out = flags & 1 != 0,
            .capped = flags & 16 != 0,
            .stdout_cut = flags & 2 != 0,
            .stderr_cut = flags & 4 != 0,
            .cwd = if (flags & 8 != 0) cwd else null,
        } },
        3 => .{ .failed = stdout },
        4 => .started,
        5 => .moved,
        else => return null,
    };
    const reply = h.tools.finishBash(files, p, outcome) catch return null;
    const r = resultOf(reply.text, reply.is_error, null) orelse return null;
    r.keep_output = reply.keep_output;
    return r;
}

export fn zw_task_end(
    handle: ?*Handle,
    id_ptr: ?[*]const u8,
    end_kind: u32,
    end_value: i32,
) ?*Result {
    const h = handle orelse return null;
    const id = idOf(id_ptr) orelse return null;
    const ended = (h.tools.endTask(
        id,
        endOf(end_kind, end_value) orelse return null,
    ) catch return null) orelse return null;
    return resultOf(gpa.dupe(u8, ended.exit_line) catch return null, false, null);
}

export fn zw_task_notice(handle: ?*Handle, id_ptr: ?[*]const u8) ?*Result {
    const h = handle orelse return null;
    const id = idOf(id_ptr) orelse return null;
    const text = h.tools.taskNotice(files, id) catch return null;
    return resultOf(text orelse gpa.alloc(u8, 0) catch return null, false, null);
}

export fn zw_task_stall(handle: ?*Handle, id_ptr: ?[*]const u8) ?*Result {
    const h = handle orelse return null;
    const id = idOf(id_ptr) orelse return null;
    const text = h.tools.promptNotice(files, id) catch return null;
    return resultOf(text orelse gpa.alloc(u8, 0) catch return null, false, null);
}

export fn zw_task_stop_prepare(
    handle: ?*Handle,
    input_ptr: ?[*]const u8,
    input_len: u32,
) ?*Result {
    const h = handle orelse return null;
    const input = bytesOf(input_ptr, input_len) orelse return null;
    return switch (h.tools.prepareTaskStop(files, input) catch return null) {
        .reply => |reply| resultOf(reply.text, reply.is_error, null),
        .stop => |id| stop: {
            const r = resultOf(gpa.dupe(u8, &id) catch return null, false, null) orelse return null;
            r.stop = true;
            break :stop r;
        },
    };
}

export fn zw_task_stop_finish(
    handle: ?*Handle,
    id_ptr: ?[*]const u8,
    end_kind: u32,
    end_value: i32,
) ?*Result {
    const h = handle orelse return null;
    const id = idOf(id_ptr) orelse return null;
    const end = endOf(end_kind, end_value) orelse return null;
    // `prepareTaskStop` named the task, so it is in the background (`finishTaskStop`).
    if (h.tools.tasks.background(id) == null) return null;
    const reply = h.tools.finishTaskStop(
        id,
        if (end == .stopped) .stopped else .{ .ended = end },
    ) catch return null;
    return resultOf(reply.text, reply.is_error, null);
}

/// The `zw_task_end` kinds.
fn endOf(kind: u32, value: i32) ?workspace.tasks.End {
    return switch (kind) {
        0 => .{ .exited = value },
        1 => .failed,
        2 => .expired,
        3 => .capped,
        4 => .stopped,
        else => null,
    };
}

/// A task id from the host, 9 bytes.
fn idOf(ptr: ?[*]const u8) ?[9]u8 {
    const p = ptr orelse return null;
    return p[0..9].*;
}

export fn zw_rules(
    handle: ?*Handle,
    harness: u32,
    home_ptr: ?[*]const u8,
    home_len: u32,
    codex_home_ptr: ?[*]const u8,
    codex_home_len: u32,
) ?*Result {
    const h = handle orelse return null;
    const home = bytesOf(home_ptr, home_len) orelse return null;
    const codex_home = bytesOf(codex_home_ptr, codex_home_len) orelse return null;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const found = workspace.rules.load(arena, files, .{
        .root = h.root,
        .home = if (std.mem.startsWith(u8, home, "/")) home else "",
        .codex_home = if (std.mem.startsWith(u8, codex_home, "/")) codex_home else "",
        .harness = std.enums.fromInt(workspace.rules.Harness, harness) orelse return null,
    }) catch return null;
    const text = std.json.Stringify.valueAlloc(gpa, found, .{}) catch return null;
    return resultOf(text, false, null);
}

export fn zw_bash_environment(env_ptr: ?[*]const u8, env_len: u32) ?*Result {
    const block = bytesOf(env_ptr, env_len) orelse return null;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const text = environment(arena_state.allocator(), block) catch return null;
    return resultOf(text, false, null);
}

fn environment(arena: Allocator, block: []const u8) Allocator.Error![]u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var values: std.ArrayList([]const u8) = .empty;
    var entries = std.mem.splitScalar(u8, block, 0);
    while (entries.next()) |entry| {
        if (entry.len == 0) continue;
        const equals = std.mem.findScalar(u8, entry, '=') orelse entry.len;
        try names.append(arena, entry[0..equals]);
        try values.append(arena, if (equals < entry.len) entry[equals + 1 ..] else "");
    }
    assert(names.items.len == values.items.len);
    const env = try workspace.childEnvironment(arena, names.items, values.items);
    assert(env.names.len == env.values.len);
    var out: std.ArrayList(u8) = .empty;
    for (env.names, env.values) |name, value| try out.print(arena, "{s}={s}\x00", .{ name, value });
    return gpa.dupe(u8, out.items);
}

export fn zw_result_text_ptr(result: ?*const Result) ?[*]const u8 {
    const r = result orelse return null;
    return if (r.plan) |plan| plan.script.ptr else r.text.ptr;
}

export fn zw_result_text_len(result: ?*const Result) u32 {
    const r = result orelse return 0;
    return if (r.plan) |plan| @intCast(plan.script.len) else @intCast(r.text.len);
}

export fn zw_result_is_error(result: ?*const Result) u32 {
    const r = result orelse return 0;
    return @intFromBool(r.is_error);
}

export fn zw_result_keep_output(result: ?*const Result) u32 {
    const r = result orelse return 0;
    return @intFromBool(r.keep_output);
}

export fn zw_result_kind(result: ?*const Result) u32 {
    const r = result orelse return 0;
    // A result is one kind: a retry, a stop, a command, a plan, or a reply.
    if (r.retry) assert(!r.stop);
    if (r.stop) assert(r.command == null);
    if (r.command != null) assert(r.plan == null);
    if (r.retry) return 2;
    if (r.stop) return 3;
    if (r.command != null) return 4;
    return @intFromBool(r.plan != null);
}

export fn zw_result_cwd_ptr(result: ?*const Result) ?[*]const u8 {
    const r = result orelse return null;
    if (r.command) |command| return command.codex.workdir.ptr;
    return if (r.plan) |plan| plan.cwd.ptr else null;
}

export fn zw_result_cwd_len(result: ?*const Result) u32 {
    const r = result orelse return 0;
    if (r.command) |command| return @intCast(command.codex.workdir.len);
    return if (r.plan) |plan| @intCast(plan.cwd.len) else 0;
}

export fn zw_result_timeout_ms(result: ?*const Result) u64 {
    const r = result orelse return 0;
    return if (r.plan) |plan| plan.timeout_ms else 0;
}

export fn zw_result_stream_cap(result: ?*const Result) u32 {
    const r = result orelse return 0;
    return if (r.plan) |plan| plan.max_stream_bytes else 0;
}

export fn zw_result_output_ptr(result: ?*const Result) ?[*]const u8 {
    const r = result orelse return null;
    if (r.command) |command| if (command.delegate) |d| return d.work.ptr;
    return if (r.plan) |plan| plan.output.ptr else null;
}

export fn zw_result_output_len(result: ?*const Result) u32 {
    const r = result orelse return 0;
    if (r.command) |command| if (command.delegate) |d| return @intCast(d.work.len);
    return if (r.plan) |plan| @intCast(plan.output.len) else 0;
}

export fn zw_result_marker_ptr(result: ?*const Result) ?[*]const u8 {
    const r = result orelse return null;
    return if (r.plan) |plan| plan.marker.ptr else null;
}

export fn zw_result_marker_len(result: ?*const Result) u32 {
    const r = result orelse return 0;
    return if (r.plan) |plan| @intCast(plan.marker.len) else 0;
}

export fn zw_result_task_ptr(result: ?*const Result) ?[*]const u8 {
    const r = result orelse return null;
    return if (r.plan) |*plan| &plan.task else null;
}

export fn zw_result_background(result: ?*const Result) u32 {
    const r = result orelse return 0;
    return if (r.plan) |plan| @intFromBool(plan.background) else 0;
}

export fn zw_result_kill_on_timeout(result: ?*const Result) u32 {
    const r = result orelse return 0;
    return if (r.plan) |plan| @intFromBool(plan.kill_on_timeout) else 0;
}

export fn zw_result_limit_ms(result: ?*const Result) u64 {
    const r = result orelse return 0;
    return if (r.plan) |plan| plan.limit_ms else 0;
}

export fn zw_result_output_cap(result: ?*const Result) u64 {
    const r = result orelse return 0;
    return if (r.plan) |plan| plan.output_cap else 0;
}

export fn zw_result_output_cap_marker_ptr(result: ?*const Result) ?[*]const u8 {
    const r = result orelse return null;
    return if (r.plan) |plan| plan.output_cap_marker.ptr else null;
}

export fn zw_result_output_cap_marker_len(result: ?*const Result) u32 {
    const r = result orelse return 0;
    return if (r.plan) |plan| @intCast(plan.output_cap_marker.len) else 0;
}

export fn zw_result_free(result: ?*Result) void {
    const r = result orelse return;
    if (r.plan) |*plan| plan.deinit();
    if (r.command) |command| {
        command.arena.deinit();
        gpa.destroy(command.arena);
    }
    gpa.free(r.text);
    gpa.destroy(r);
}

/// Takes ownership of `text`, which `gpa` allocated, and of `plan`.
fn resultOf(text: []u8, is_error: bool, plan: ?workspace.Plan) ?*Result {
    const r = gpa.create(Result) catch {
        gpa.free(text);
        if (plan) |p| {
            var owned = p;
            owned.deinit();
        }
        return null;
    };
    r.* = .{ .text = text, .is_error = is_error, .plan = plan };
    // A plan is a command to run, never a failed reply.
    if (plan != null) assert(!is_error);
    assert(r.text.ptr == text.ptr);
    return r;
}

/// A byte range from the host. A null pointer is the empty string only when the length is 0.
fn bytesOf(ptr: ?[*]const u8, len: u32) ?[]const u8 {
    const bytes = if (ptr) |p| p[0..len] else if (len == 0) "" else return null;
    assert(bytes.len == len);
    return bytes;
}

// The filesystem interface on the imports.

/// Calls an import that answers bytes, growing the buffer when the answer does not fit.
fn answer(
    arena: Allocator,
    context: PathCall,
    comptime call: fn (PathCall, []u8) i32,
) fs.Fs.Error!fs.Outcome([]u8) {
    var cap = first_cap;
    for (0..max_attempts) |_| {
        // The buffer only grows, so an error text always has `first_cap` bytes of room.
        assert(cap >= first_cap);
        const out = try arena.alloc(u8, cap);
        const status = call(context, out);
        if (status == -1) return .not_found;
        if (status < -1) {
            const n: u32 = @intCast(-(@as(i64, status) + 2));
            return .{ .failed = try fs.describe(arena, out[0..@min(n, cap)]) };
        }
        const n: u32 = @intCast(status);
        if (n <= cap) return .{ .ok = out[0..n] };
        cap = n;
    }
    return .{ .failed = "the host's answer kept growing" };
}

const PathCall = struct {
    path: []const u8,
    follow: u32 = 0,
    data: []const u8 = "",
    offset: u64 = 0,
};

fn realPathCall(c: PathCall, out: []u8) i32 {
    return zw_fs_real_path(c.path.ptr, @intCast(c.path.len), out.ptr, @intCast(out.len));
}

fn statCall(c: PathCall, out: []u8) i32 {
    return zw_fs_stat(c.path.ptr, @intCast(c.path.len), c.follow, out.ptr, @intCast(out.len));
}

fn readLinkCall(c: PathCall, out: []u8) i32 {
    return zw_fs_read_link(c.path.ptr, @intCast(c.path.len), out.ptr, @intCast(out.len));
}

fn listCall(c: PathCall, out: []u8) i32 {
    return zw_fs_list(c.path.ptr, @intCast(c.path.len), out.ptr, @intCast(out.len));
}

fn makePathCall(c: PathCall, out: []u8) i32 {
    return zw_fs_make_path(c.path.ptr, @intCast(c.path.len), out.ptr, @intCast(out.len));
}

fn writeAtomicCall(c: PathCall, out: []u8) i32 {
    return zw_fs_write_atomic(c.path.ptr, @intCast(c.path.len), c.data.ptr, @intCast(c.data.len), out.ptr, @intCast(out.len));
}

fn realPath(_: *anyopaque, arena: Allocator, path: []const u8) fs.Fs.Error!fs.Outcome([]const u8) {
    return switch (try answer(arena, PathCall{ .path = path }, realPathCall)) {
        .ok => |bytes| .{ .ok = bytes },
        .not_found => .not_found,
        .failed => |text| .{ .failed = text },
    };
}

fn stat(
    _: *anyopaque,
    arena: Allocator,
    path: []const u8,
    follow_links: bool,
) fs.Fs.Error!fs.Outcome(fs.Stat) {
    const got = try answer(
        arena,
        PathCall{ .path = path, .follow = @intFromBool(follow_links) },
        statCall,
    );
    const bytes = switch (got) {
        .ok => |bytes| bytes,
        .not_found => return .not_found,
        .failed => |text| return .{ .failed = text },
    };
    if (bytes.len != stat_bytes) return .{ .failed = "the host's stat answer is not 24 bytes" };
    const kind = std.mem.readInt(u32, bytes[0..4], .little);
    return .{ .ok = .{
        .kind = if (kind <= 3) @fromBackingInt(kind) else .other,
        .size = std.mem.readInt(u64, bytes[8..16], .little),
        .mtime_ns = std.mem.readInt(i64, bytes[16..24], .little),
    } };
}

fn readLink(_: *anyopaque, arena: Allocator, path: []const u8) fs.Fs.Error!fs.Outcome([]const u8) {
    return switch (try answer(arena, PathCall{ .path = path }, readLinkCall)) {
        .ok => |bytes| .{ .ok = bytes },
        .not_found => .not_found,
        .failed => |text| .{ .failed = text },
    };
}

fn read(
    _: *anyopaque,
    arena: Allocator,
    path: []const u8,
    offset: u64,
    buffer: []u8,
) fs.Fs.Error!fs.Outcome(u32) {
    // A short buffer still has room for an error text.
    const out = if (buffer.len >= first_cap) buffer else try arena.alloc(u8, first_cap);
    const cap: u32 = @intCast(buffer.len);
    assert(out.len >= cap);
    assert(out.len >= first_cap);
    const status = zw_fs_read(path.ptr, @intCast(path.len), offset, cap, out.ptr, @intCast(out.len));
    if (status == -1) return .not_found;
    if (status < -1) {
        const n: u32 = @intCast(-(@as(i64, status) + 2));
        return .{ .failed = try fs.describe(arena, try arena.dupe(u8, out[0..@min(n, out.len)])) };
    }
    const n: u32 = @intCast(status);
    if (n > cap) return .{ .failed = "the host read more than it was asked for" };
    if (out.ptr != buffer.ptr) @memcpy(buffer[0..n], out[0..n]);
    // A buffer of `first_cap` or more is read in place.
    if (cap >= first_cap) assert(out.ptr == buffer.ptr);
    return .{ .ok = n };
}

fn list(
    _: *anyopaque,
    arena: Allocator,
    path: []const u8,
) fs.Fs.Error!fs.Outcome([]const []const u8) {
    const bytes = switch (try answer(arena, PathCall{ .path = path }, listCall)) {
        .ok => |bytes| bytes,
        .not_found => return .not_found,
        .failed => |text| return .{ .failed = text },
    };
    var names: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, bytes, 0);
    while (it.next()) |name| if (name.len != 0) try names.append(arena, name);
    return .{ .ok = names.items };
}

fn makePath(_: *anyopaque, arena: Allocator, path: []const u8) fs.Fs.Error!fs.Outcome(void) {
    return switch (try answer(arena, PathCall{ .path = path }, makePathCall)) {
        .ok => .ok,
        .not_found => .not_found,
        .failed => |text| .{ .failed = text },
    };
}

fn removeCall(c: PathCall, out: []u8) i32 {
    return zw_fs_remove(c.path.ptr, @intCast(c.path.len), out.ptr, @intCast(out.len));
}

fn remove(_: *anyopaque, arena: Allocator, path: []const u8) fs.Fs.Error!fs.Outcome(void) {
    return switch (try answer(arena, PathCall{ .path = path }, removeCall)) {
        .ok => .ok,
        .not_found => .not_found,
        .failed => |text| .{ .failed = text },
    };
}

fn writeAtomic(
    _: *anyopaque,
    arena: Allocator,
    path: []const u8,
    bytes: []const u8,
) fs.Fs.Error!fs.Outcome(void) {
    return switch (try answer(arena, PathCall{ .path = path, .data = bytes }, writeAtomicCall)) {
        .ok => .ok,
        .not_found => .not_found,
        .failed => |text| .{ .failed = text },
    };
}
