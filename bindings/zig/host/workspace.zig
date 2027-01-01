//! The native host's Claude harness tools `Bash`, `TaskStop`, `Read`, `Write`, and `Edit`, and
//! the codex catalog (`codexCall`), which the codex, generic, and gemini harnesses share.
//!
//! The tool semantics live in `src/workspace/workspace.blood`, shared with JavaScript hosts. This
//! file supplies what they cannot do themselves: the filesystem interface on `std.Io`, and the
//! Bash process (spawn, capture caps, timeout, process group kill, cwd marker file, the task
//! file every chunk of output goes to, and background tasks).
//!
//! Every Bash command is a job: the thread that calls `run` spawns it and starts two concurrent
//! tasks (`std.Io.concurrent`). The reaper waits for bash and then kills what is left of its
//! process group. The pump reads both pipes, tees each chunk into the task file, keeps the first
//! bytes of each stream, and kills the group at the background limit or the file cap. In the
//! background it also reads the file's tail once the file stays quiet for `stall_silence_ms`,
//! and a prompt there posts a stall and broadcasts `ended`, once per job. When the reaper is
//! done the pump marks the job done and broadcasts `ended`. TaskStop kills a running background
//! job's group and waits for its pump. A job's shared fields are
//! guarded by `mutex`, and only the thread that calls `run`, `begin`, `finish`, `stop`,
//! `nextNotice`, `waitForNotice`, and `reap` touches the pure `tools.Workspace`. A foreground
//! call waits on `ended` until its job is done or its timeout passes. `run` is `begin`, that
//! wait, and `finish`, and a drive loop that runs a batch calls the three itself, so the jobs of
//! several calls run at once while one thread plans and finishes each (`bindings/zig/host/drive.zig`).
//! With `background` set, a job can outlive its call: the drive loop pushes `nextNotice` texts to
//! the engine and waits with `waitForNotice` while a background task is busy.
//!
//! Design choices:
//! - The group of a stopped task gets SIGKILL alone, with no SIGSTOP first.
//! - The pump checks the background limit and a stop request every `tasks.stall_poll_ms` while
//!   no output comes, with no timer, so a command moved to the background can run up to that
//!   much past its limit. The limit is 600,000 ms after a move.
//! - The stall watch counts the quiet from the last chunk the pump read.
//! - A stall the pump found and `nextNotice` has not sent yet is dropped when TaskStop or the
//!   turn end stops its task.
//! - The memory group is not read, so a notice after a SIGKILL status says it cannot be read.
//!
//! The expected strings in the tests come from the reviewed goldens under `tests/golden`,
//! recorded from zeptos driven by `zeptos-mock`, or from a hand computation written beside them.

const std = @import("std");
const Io = std.Io;
const Dir = std.Io.Dir;
const File = std.Io.File;
const Allocator = std.mem.Allocator;
const tools = @import("workspace");
/// The rules and skills a session reads (`Workspace.loadRules`).
pub const rules = tools.rules;
const core = @import("core");
const engine = @import("engine");

/// Whether this build links a harness that offers the codex catalog.
const serves_codex = engine.serves(.codex) or engine.serves(.generic) or
    engine.serves(.gemini);
const spawn = @import("spawn.zig");
const fs = tools.fs;
const tasks = tools.tasks;

/// Pipes are read in chunks of this size.
const read_chunk_bytes: u32 = 64 * 1024;
/// The task ids drawn for one Bash call before it fails. With at most `max_tasks` of 36^8 ids
/// taken, a second draw almost never happens.
const max_task_draws: u32 = 8;

pub const Workspace = struct {
    /// Must be thread-safe, as `std.process.Init.gpa` and `std.testing.allocator` are: a pump
    /// grows its read buffers from it.
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []const u8, // absolute working directory, relative paths resolve against it
    /// The environment Bash commands start from, sanitized (`tools.childEnvironment`). When null the
    /// command inherits this process's environment unchanged. The host sets it to
    /// `std.process.Init.environ_map`.
    environ: ?*const std.process.Environ.Map = null,
    /// The session id, which names the directory of task files. Borrowed.
    session: []const u8 = "local",
    /// Bash serves background tasks (`tools.TaskFacts.background`). The host that sets it
    /// pushes each `nextNotice` to the engine before a tool answer and at a hold, waits with
    /// `waitForNotice` while `busy`, and calls `reap` when a turn ends, as `bindings/zig/host/drive.zig`,
    /// `zeptos`, and the Zig SDK's session do. The workspace must not move while a background task
    /// runs.
    background: bool = false,
    /// How long a background task file stays quiet before its tail is checked for a prompt,
    /// `tasks.stall_silence_ms` by default. Tests shorten it, since 45 s is too long to wait.
    stall_silence_ms: u64 = tasks.stall_silence_ms,
    /// Test seam: the n-th task id is drawn from the bytes `@splat(n)` instead of random ones,
    /// so ids are `b11111111`, `b22222222`, and on, as the golden
    /// `tests/golden/claude-direct-taskstop` records them. Only `zeptos-counted` sets it, which
    /// replay and the TypeScript workspace test run (`build.zig`, `counted_task_ids`).
    counted_task_ids: bool = false,
    draws: u8 = 0,
    /// What `environment` returned last.
    child: ?Child = null,
    /// The calls are the codex catalog (`codexCall`), which the codex, generic, and gemini
    /// harnesses offer, not the Claude harness's.
    codex: bool = false,
    /// The session's model, which sets how `exec_command` output is cut.
    model: []const u8 = "",
    /// Read state, the shell's working directory, and the task table, carried between calls.
    tools: tools.Workspace,
    /// Guards the shared fields of every job. `ended` is broadcast when a job is done or stalls.
    mutex: Io.Mutex = .init,
    ended: Io.Condition = .init,
    /// The running jobs, at most one per task the table tracks. Only the calling thread adds
    /// and removes them.
    jobs: [tasks.max_tasks]?*Job = @splat(null),
    /// Numbers job ends and stalls in order, under `mutex`, so notices go out in that order.
    ends: u64 = 0,
    /// Set by `kick` under `mutex`, and cleared by the `waitAny` it ends.
    kicked: bool = false,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, root: []const u8) Workspace {
        return .{ .gpa = gpa, .io = io, .root = root, .tools = .init(gpa, root) };
    }

    /// Stops every background task, since none may outlive the workspace.
    pub fn deinit(self: *Workspace) void {
        self.reap();
        if (self.child) |*child| child.deinit(self.gpa);
        self.tools.deinit();
        self.* = undefined;
    }

    /// The rules and skills of the user and of `root`, as `harness` sends them, in `arena`. The
    /// home directories come from `environ`, and without it only the project's files are read.
    pub fn loadRules(
        self: *Workspace,
        arena: Allocator,
        harness: rules.Harness,
    ) error{OutOfMemory}!rules.Rules {
        std.debug.assert(std.fs.path.isAbsolute(self.root));
        const home = self.homeOf("HOME");
        std.debug.assert(home.len == 0 or std.fs.path.isAbsolute(home));
        // The files read take more than the texts, so they go before the session starts.
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const found = try rules.load(scratch.allocator(), self.files(), .{
            .root = self.root,
            .home = home,
            .codex_home = self.homeOf("CODEX_HOME"),
            .harness = harness,
        });
        return .{
            .instructions = try arena.dupe(u8, found.instructions),
            .skills = try arena.dupe(u8, found.skills),
        };
    }

    /// The absolute path in the environment's `name`, or empty.
    fn homeOf(self: *const Workspace, name: []const u8) []const u8 {
        const env = self.environ orelse return "";
        const path = env.get(name) orelse return "";
        return if (std.fs.path.isAbsolute(path)) path else "";
    }

    pub const Result = tools.Workspace.Result; // text owned by the caller, free with gpa

    /// Runs one tool call to its end. `input` is the tool_use input JSON object as bytes, and
    /// `call_id` its tool_use id. Unknown tool names return an error result, never a Zig error.
    /// A cancelation counts as the timeout and is passed on.
    pub fn run(
        self: *Workspace,
        name: []const u8,
        input: []const u8,
        call_id: []const u8,
    ) error{OutOfMemory}!Result {
        var running = switch (try self.begin(name, input, call_id)) {
            .done => |result| return result,
            .running => |running| running,
        };
        while (true) {
            const at = self.waitAny((&running)[0..1], null) catch {
                self.io.recancel();
                break;
            };
            if (at != null) break;
        }
        return self.finish(&running);
    }

    /// A foreground Bash command or a codex catalog command that runs, owned by the caller until
    /// `finish` or `stop`.
    pub const Running = struct {
        plan: tools.Plan = undefined,
        job: *Job = undefined,
        /// When the command's timeout passes.
        deadline: Io.Clock.Timestamp,
        /// A codex catalog command, which runs on its own task in place of `plan` and `job`.
        script: ?*Script = null,
    };

    /// A codex catalog command (`codexCall`) that runs on its own task, so a drive loop waits for
    /// it beside other calls and timers, such as a Code Mode cell's yield (`specs/007-cells`). The
    /// task sets `done` and broadcasts `ended` as a Bash job's pump does.
    pub const Script = struct {
        ws: *Workspace,
        arena: std.heap.ArenaAllocator,
        command: tools.codex.Command = undefined,
        started: Io.Clock.Timestamp = undefined,
        ended_at: Io.Clock.Timestamp = undefined,
        task: Io.Future(void) = undefined,
        ran: error{OutOfMemory}!Ran = undefined,
        done: bool = false,
    };

    pub const Begun = union(enum) {
        /// The call's result, text owned by the caller, free with gpa.
        done: Result,
        /// A foreground Bash command started and runs on its own job.
        running: Running,
    };

    /// Starts one tool call, as `run` does, and returns once only its process is left to wait
    /// for. Every tool but a foreground Bash command ends here: the other tools touch only the
    /// filesystem, and a background command answers once it starts. A drive loop starts each
    /// call of a batch this way, so their processes overlap.
    pub fn begin(
        self: *Workspace,
        name: []const u8,
        input: []const u8,
        call_id: []const u8,
    ) error{OutOfMemory}!Begun {
        // A command the brain's sandbox delegates runs alike in every catalog.
        if (std.mem.eql(u8, name, "sh.command")) return .{ .done = try self.delegateCall(input) };
        // A build without the anthropic family serves only the codex catalog, which the codex,
        // generic, and gemini harnesses share.
        if (serves_codex and (self.codex or !engine.serves(.claude))) return self.beginCodex(
            name,
            input,
        );
        if (std.mem.eql(u8, name, "TaskStop")) return .{ .done = try self.taskStop(input) };
        if (!std.mem.eql(u8, name, "Bash")) return .{
            .done = try self.tools.run(self.files(), name, input),
        };
        const io = self.io;
        const temp = if (self.environ) |map| map.get("TMPDIR") orelse "/tmp" else "/tmp";
        var prepared: tools.Prepared = for (0..max_task_draws) |_| {
            var random: [8]u8 = undefined;
            if (self.counted_task_ids) {
                self.draws +%= 1;
                random = @splat(self.draws);
            } else io.random(&random);
            const facts: tools.TaskFacts = .{
                .call_id = call_id,
                .temp_dir = temp,
                .session = self.session,
                .random = random,
                .background = self.background,
            };
            const drawn = try self.tools.prepareBash(self.files(), input, facts);
            if (drawn != .retry) break drawn;
        } else return .{
            .done = .{
                .text = try self.gpa.dupe(
                    u8,
                    "command executor: Bash could not draw a free task ID",
                ),
                .is_error = true,
            },
        };
        const plan = switch (prepared) {
            .reply => |reply| return .{ .done = reply },
            .plan => |*plan| plan,
            .retry => unreachable,
        };
        var owned = true; // until the plan moves into `Running`
        defer if (owned) plan.deinit();
        // Starting a command is no cancelation point: a cancelation that lands here stays pending
        // for the drive loop's next wait, which stops the whole batch. Recanceling a caught
        // `error.Canceled` lost it to the failure path's `deleteFile` and, in Debug on macOS, to
        // std's `SafeAllocator`, whose stack capture takes a cancelable lock and drops its error.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        const output = self.createOutput(plan.output);
        const job = switch (try self.start(plan, output)) {
            .job => |job| job,
            .failed => |text| {
                if (output) |file| file.close(io);
                Dir.cwd().deleteFile(io, plan.output) catch {};
                return .{
                    .done = try self.tools.finishBash(self.files(), plan, .{ .failed = text }),
                };
            },
        };
        if (plan.background) {
            job.background = true;
            return .{ .done = try self.tools.finishBash(self.files(), plan, .started) };
        }
        owned = false;
        return .{ .running = .{
            .plan = plan.*,
            .job = job,
            .deadline = .fromNow(
                io,
                .{ .raw = .fromMilliseconds(@intCast(plan.timeout_ms)), .clock = .awake },
            ),
        } };
    }

    /// `begin` for the codex catalog: a call that runs a command starts it on its own task.
    /// Without concurrency the command runs to its end here.
    fn beginCodex(self: *Workspace, name: []const u8, input: []const u8) error{OutOfMemory}!Begun {
        const script = try self.gpa.create(Script);
        script.* = .{ .ws = self, .arena = .init(self.gpa) };
        var owned = true; // until the script moves into `Running`
        defer if (owned) {
            script.arena.deinit();
            self.gpa.destroy(script);
        };
        script.command = switch (try tools.codex.prepare(
            self.gpa,
            script.arena.allocator(),
            self.files(),
            self.root,
            name,
            input,
        )) {
            .reply => |reply| return .{ .done = reply },
            .command => |command| command,
        };
        const io = self.io;
        script.started = .now(io, .awake);
        script.task = io.concurrent(runScriptTask, .{script}) catch {
            runScriptTask(script);
            owned = false;
            return .{ .done = try self.finishScript(script) };
        };
        owned = false;
        // The command has no timeout of its own, as `codexCall` runs it to its end.
        return .{
            .running = .{
                .script = script,
                .deadline = .fromNow(
                    io,
                    .{ .raw = .fromSeconds(366 * 24 * 3600), .clock = .awake },
                ),
            },
        };
    }

    fn runScriptTask(script: *Script) void {
        const ws = script.ws;
        script.ran = ws.runScript(
            script.arena.allocator(),
            script.command.script,
            script.command.workdir,
        );
        ws.mutex.lockUncancelable(ws.io);
        defer ws.mutex.unlock(ws.io);
        script.ended_at = .now(ws.io, .awake);
        script.done = true;
        ws.ended.broadcast(ws.io);
    }

    /// The result of a script that ended, as `codexCall` words it. Frees the script.
    fn finishScript(self: *Workspace, script: *Script) error{OutOfMemory}!Result {
        defer {
            script.command.deinit();
            script.arena.deinit();
            self.gpa.destroy(script);
        }
        const ran = switch (try script.ran) {
            .ran => |ran| ran,
            .failed => |text| return .{ .text = text, .is_error = true },
        };
        const elapsed_ns: u64 = @intCast(
            @max(0, script.started.durationTo(script.ended_at).raw.toNanoseconds()),
        );
        var chunk: [3]u8 = undefined;
        self.io.random(&chunk);
        return tools.codex.finish(
            self.gpa,
            script.command,
            ran.output,
            ran.code,
            elapsed_ns,
            chunk,
            self.model,
            tools.codex.budget(self.model),
        );
    }

    /// One call of the codex harness's catalog, run to its end, as `tools.codex` plans and
    /// words it, which lists its design choices. `budget` is the call's
    /// `output_token_budget`.
    pub fn codexCall(
        self: *Workspace,
        name: []const u8,
        input: []const u8,
        model: []const u8,
        budget: u64,
    ) error{OutOfMemory}!Result {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const command = switch (try tools.codex.prepare(
            self.gpa,
            arena,
            self.files(),
            self.root,
            name,
            input,
        )) {
            .reply => |reply| return reply,
            .command => |command| command,
        };
        defer command.deinit();
        const io = self.io;
        const started = Io.Clock.awake.now(io);
        const ran = switch (try self.runScript(arena, command.script, command.workdir)) {
            .ran => |ran| ran,
            .failed => |text| return .{ .text = text, .is_error = true },
        };
        const elapsed_ns: u64 = @intCast(
            @max(0, started.durationTo(Io.Clock.awake.now(io)).toNanoseconds()),
        );
        var chunk: [3]u8 = undefined;
        io.random(&chunk);
        return tools.codex.finish(
            self.gpa,
            command,
            ran.output,
            ran.code,
            elapsed_ns,
            chunk,
            model,
            budget,
        );
    }

    const Ran = union(enum) { ran: struct { output: []const u8, code: u32 }, failed: []u8 };

    /// One `sh.command` the brain's sandbox delegates (`tools.delegate`), run to its end over a
    /// scratch tree that holds the sandbox's files. The scratch directory goes once the tree is
    /// read, so the workspace's own files never change.
    fn delegateCall(self: *Workspace, input: []const u8) error{OutOfMemory}!Result {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var random: [8]u8 = undefined;
        self.io.random(&random);
        const temp = if (self.environ) |map| map.get("TMPDIR") orelse "/tmp" else "/tmp";
        const facts: tools.delegate.Facts = .{
            .temp_dir = temp,
            .session = self.session,
            .random = random,
        };
        const command = switch (try tools.delegate.prepare(self.gpa, arena, self.files(), facts, input)) {
            .reply => |reply| return .{ .text = reply.text, .is_error = reply.is_error },
            .command => |command| command,
        };
        defer command.deinit();
        defer Dir.cwd().deleteTree(self.io, command.work) catch {};
        std.debug.assert(command.work.len > 0);
        const ran = switch (try self.runScript(arena, command.script, command.workdir)) {
            .ran => |ran| ran,
            .failed => |text| return .{ .text = text, .is_error = true },
        };
        const result = try tools.delegate.finish(self.gpa, self.files(), command, ran.output, ran.code);
        return .{ .text = result.text, .is_error = result.is_error };
    }

    /// `bash -c script` in `cwd`, run to its end in the workspace's environment, with what it
    /// printed and its exit code, or 128 plus the signal. A spawn failure is its text, owned by
    /// the caller. The command starts from the environment Bash starts from (`environment`),
    /// without the names `tools.childEnvironment` drops. It runs in its own process group, and
    /// once bash exits the group is killed, as a Bash command's is, so a background child cannot
    /// hold the call open. Its output is kept as Codex CLI keeps it, in a `HeadTail`.
    fn runScript(
        self: *Workspace,
        arena: Allocator,
        script: []const u8,
        cwd: []const u8,
    ) error{OutOfMemory}!Ran {
        const io = self.io;
        var child = spawn.plain(io, .{
            .argv = &.{
                "bash",
                "-c",
                try std.mem.concat(arena, u8, &.{ group_guard, script }),
                "bash",
            },
            .cwd = .{ .path = cwd },
            .environ_map = try self.environment(),
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = 0,
        }) catch |err| return .{
            .failed = try self.gpa.print("failed to spawn bash: {s}", .{@errorName(err)}),
        };
        const group = child.id.?;
        const out = child.stdout.?;
        // The pipe stays open past `wait`, so the output a background child wrote is still read.
        child.stdout = null;
        defer out.close(io);
        var reaper = io.concurrent(reapChild, .{ io, &child, group }) catch null;
        var term: ?(std.process.Child.WaitError!std.process.Child.Term) = null;
        // A failed allocation still ends the group and waits for bash and the reaper.
        errdefer if (term == null) {
            killGroup(group);
            const ended = if (reaper) |*task| task.await(io) else reapChild(io, &child, group);
            _ = ended catch {};
        };
        var capture: HeadTail = .{};
        const buffer = try arena.alloc(u8, read_chunk_bytes);
        var canceled = false;
        while (true) {
            const n = out.readStreaming(io, &.{buffer}) catch |err| {
                if (err == error.Canceled) canceled = true;
                if (err != error.EndOfStream) killGroup(group);
                break;
            };
            try capture.push(arena, buffer[0..n]);
        }
        const output = try capture.joined(arena);
        term = if (reaper) |*task| task.await(io) else reapChild(io, &child, group);
        if (canceled) io.recancel();
        std.debug.assert(output.len <= script_capture_bytes + 64);
        return .{ .ran = .{ .output = output, .code = if (term.?) |t| switch (t) {
            .exited => |c| c,
            .signal => |sig| 128 + @as(u32, @backingInt(sig)),
            else => 1,
        } else |_| 1 } };
    }

    /// Ends a `waitAny` of another thread, which returns null, as an agent tree stops a child's
    /// turn while it waits on Bash.
    pub fn kick(self: *Workspace) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.kicked = true;
        self.ended.broadcast(self.io);
    }

    /// Blocks until a command of `running` is done or past its timeout, and returns its index,
    /// or null after a `kick` or once `until` passes. The pumps broadcast `ended`, so one wait
    /// serves every command of a batch.
    pub fn waitAny(
        self: *Workspace,
        running: []const Running,
        until: ?Io.Clock.Timestamp,
    ) Io.Cancelable!?u32 {
        std.debug.assert(running.len > 0);
        // The drive loop runs at most `drive.max_running` calls at once.
        std.debug.assert(running.len <= std.math.maxInt(u32));
        const io = self.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (true) {
            if (self.kicked) {
                self.kicked = false;
                return null;
            }
            var first: u32 = 0;
            for (running, 0..) |r, i| {
                if (if (r.script) |script| script.done else r.job.done) return @intCast(i);
                if (r.deadline.compare(.lt, running[first].deadline)) first = @intCast(i);
            }
            std.debug.assert(first < running.len);
            const now: Io.Clock.Timestamp = .now(io, .awake);
            if (running[first].deadline.compare(.lte, now)) return first;
            if (until) |u| if (u.compare(.lte, now)) return null;
            const deadline = if (until) |u| (if (u.compare(
                .lt,
                running[first].deadline,
            )) u else running[first].deadline) else running[first].deadline;
            self.ended.waitTimeout(
                io,
                &self.mutex,
                .{ .deadline = deadline },
            ) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return error.Canceled,
            };
        }
    }

    /// Ends a command `begin` started and returns its result. A command not done yet is past
    /// its timeout: it moves to the background, or it is killed and reports the timeout.
    pub fn finish(self: *Workspace, running: *Running) error{OutOfMemory}!Result {
        if (running.script) |script| {
            // `waitAny` returns a script only once it is done, since it has no timeout.
            script.task.await(self.io);
            return self.finishScript(script);
        }
        const io = self.io;
        const plan = &running.plan;
        defer plan.deinit();
        const job = running.job;
        self.mutex.lockUncancelable(io);
        const done = job.done;
        self.mutex.unlock(io);
        if (!done) {
            if (!plan.kill_on_timeout) {
                // The command keeps running, now with a background limit.
                self.mutex.lockUncancelable(io);
                job.deadline = .fromNow(
                    io,
                    .{ .raw = .fromMilliseconds(@intCast(plan.limit_ms)), .clock = .awake },
                );
                job.watched = .now(io, .awake);
                self.mutex.unlock(io);
                job.background = true;
                return self.tools.finishBash(self.files(), plan, .moved);
            }
            _ = self.stopJob(job, .timed_out);
            _ = self.awaitJob(job, .none);
        }
        defer self.release(job);
        defer Dir.cwd().deleteFile(io, plan.marker) catch {};
        var keep_output = false;
        defer if (!keep_output) Dir.cwd().deleteFile(io, plan.output) catch {};
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const result = try self.tools.finishBash(
            self.files(),
            plan,
            try self.outcome(arena_state.allocator(), job, plan),
        );
        keep_output = result.keep_output;
        return result;
    }

    /// Ends a command `begin` started without a result: kills its group, waits for it, and
    /// deletes its files. The shell's working directory stays as it was.
    pub fn stop(self: *Workspace, running: *Running) void {
        if (running.script) |script| {
            // The task's cancelation ends its wait for the command.
            script.task.cancel(self.io);
            if (self.finishScript(script)) |result| self.gpa.free(result.text) else |_| {}
            return;
        }
        const io = self.io;
        defer running.plan.deinit();
        _ = self.stopJob(running.job, .stopped);
        _ = self.awaitJob(running.job, .none);
        self.release(running.job);
        Dir.cwd().deleteFile(io, running.plan.marker) catch {};
        Dir.cwd().deleteFile(io, running.plan.output) catch {};
    }

    /// The first notice not reported yet, of a background task that ended or stalled, owned by
    /// the caller, or null when there is none. Ending a task appends its exit line to its task
    /// file and deletes the cwd marker of a moved command first. A stopped task has no notice.
    pub fn nextNotice(self: *Workspace) error{OutOfMemory}!?[]u8 {
        while (self.firstEvent()) |event| switch (event) {
            .stalled => |job| {
                const text = try self.tools.stallNotice(job.id, job.stall_tail.?);
                job.stall_reported = true;
                if (text) |t| return t;
            },
            .ended => |job| if (try self.endJob(job)) |text| return text,
        };
        return null;
    }

    /// Whether a background task runs or its end is not reported yet.
    pub fn busy(self: *const Workspace) bool {
        return self.tools.busy();
    }

    /// Blocks until a background task has ended or stalled with its stall not reported yet, or
    /// `timeout` passes. Returns false at once when no background task runs, and at the timeout.
    pub fn waitForNotice(self: *Workspace, timeout: Io.Timeout) bool {
        const io = self.io;
        const deadline = timeout.toDeadline(io);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (true) {
            var running = false;
            for (self.jobs) |slot| {
                const job = slot orelse continue;
                if (!job.background) continue;
                if (job.done or job.stalled()) return true;
                running = true;
            }
            if (!running) return false;
            if (deadline == .none) {
                self.ended.waitUncancelable(io, &self.mutex);
            } else self.ended.waitTimeout(io, &self.mutex, deadline) catch |err| switch (err) {
                error.Timeout => return false,
                error.Canceled => {
                    io.recancel();
                    return false;
                },
            };
        }
    }

    /// Run when a turn ends: stops every background task
    /// still running. Each task file ends with the killed line, and no notice is sent. A task
    /// that ended unreported is closed the same way, without its notice.
    pub fn reap(self: *Workspace) void {
        for (self.jobs) |slot| {
            const job = slot orelse continue;
            if (job.background) _ = self.stopJob(job, .stopped);
        }
        for (0..self.jobs.len) |i| {
            const job = self.jobs[i] orelse continue;
            if (!job.background) continue;
            _ = self.awaitJob(job, .none);
            const notice = self.endJob(job) catch null;
            if (notice) |text| self.gpa.free(text);
        }
    }

    /// TaskStop: stops a running background task, waits
    /// for it to finish, and answers. Its file ends with the killed line and no notice follows.
    fn taskStop(self: *Workspace, input: []const u8) error{OutOfMemory}!Result {
        const id = switch (try self.tools.prepareTaskStop(self.files(), input)) {
            .reply => |reply| return reply,
            .stop => |id| id,
        };
        // A background task keeps its job until its end is recorded.
        const job = for (self.jobs) |slot| {
            const job = slot orelse continue;
            if (job.background and std.mem.eql(u8, &job.id, &id)) break job;
        } else unreachable;
        if (!self.stopJob(job, .stopped)) return self.tools.finishTaskStop(
            id,
            .{ .ended = jobEnd(job) },
        );
        _ = self.awaitJob(job, .none);
        // An unsent stall goes with the job (module doc).
        if (try self.endJob(job)) |text| self.gpa.free(text);
        return self.tools.finishTaskStop(id, .stopped);
    }

    /// The task file in a directory made with mode 0700,
    /// or null when either cannot be created.
    fn createOutput(self: *Workspace, path: []const u8) ?File {
        const directory = std.fs.path.dirname(path) orelse return null;
        _ = Dir.cwd().createDirPathStatus(self.io, directory, .fromMode(0o700)) catch return null;
        // Readable too, so the pump can read the tail for a stall.
        return Dir.cwd().createFile(self.io, path, .{ .read = true }) catch null;
    }

    fn files(self: *Workspace) fs.Fs {
        return .{ .ctx = self, .vtable = &native_files };
    }

    const Started = union(enum) { job: *Job, failed: []const u8 };

    /// Spawns a planned command and starts its reaper and pump, with cancelation blocked by
    /// `begin`. The job owns `output` once it starts. On failure the caller keeps it.
    fn start(self: *Workspace, plan: *const tools.Plan, output: ?File) error{OutOfMemory}!Started {
        const io = self.io;
        // The table tracks at most `max_tasks` tasks and every job has one, so a slot is free.
        const slot = for (&self.jobs) |*slot| {
            if (slot.* == null) break slot;
        } else unreachable;
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const env = try self.environment();
        const job = try self.gpa.create(Job);
        errdefer self.gpa.destroy(job);
        const stdout_bytes = try self.gpa.alloc(u8, plan.max_stream_bytes);
        errdefer self.gpa.free(stdout_bytes);
        const stderr_bytes = try self.gpa.alloc(u8, plan.max_stream_bytes);
        errdefer self.gpa.free(stderr_bytes);
        const child = spawn.spawn(io, self.gpa, .{
            .argv = &.{
                "bash",
                "-c",
                try std.mem.concat(arena_state.allocator(), u8, &.{ group_guard, plan.script }),
                "bash",
            },
            .cwd = .{ .path = plan.cwd },
            .environ_map = env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        }) catch |err| {
            self.gpa.free(stderr_bytes);
            self.gpa.free(stdout_bytes);
            self.gpa.destroy(job);
            return .{ .failed = osText(err) };
        };
        job.* = .{
            .ws = self,
            .id = plan.task,
            .child = child,
            .group = child.id.?,
            .pipes = .{ child.stdout.?, child.stderr.? },
            .output = output,
            .captures = .{ .{ .bytes = stdout_bytes }, .{ .bytes = stderr_bytes } },
            .tee = .{ .file = output, .cap = plan.output_cap, .marker = plan.output_cap_marker },
            .deadline = if (plan.background) .fromNow(
                io,
                .{ .raw = .fromMilliseconds(@intCast(plan.limit_ms)), .clock = .awake },
            ) else null,
            .watched = if (plan.background) .now(io, .awake) else null,
        };
        // The job owns the pipes, so `wait` on the reaper task does not close them.
        job.child.stdout = null;
        job.child.stderr = null;
        const failed: []const u8 = failed: {
            job.reaper = io.concurrent(reapChild, .{ io, &job.child, job.group }) catch {
                killGroup(job.group);
                job.child.kill(io);
                break :failed "this host cannot wait for a command while it reads the output";
            };
            job.pump = io.concurrent(pump, .{job}) catch {
                killGroup(job.group);
                _ = job.reaper.await(io) catch {};
                break :failed "this host cannot read a command's output while it runs";
            };
            slot.* = job;
            return .{ .job = job };
        };
        for (job.pipes) |pipe| pipe.close(io);
        self.gpa.free(stderr_bytes);
        self.gpa.free(stdout_bytes);
        self.gpa.destroy(job);
        return .{ .failed = failed };
    }

    /// Waits until `job` is done or `timeout` passes, and says whether it is done. A cancelation
    /// counts as the timeout and is passed on.
    fn awaitJob(self: *Workspace, job: *Job, timeout: Io.Timeout) bool {
        const io = self.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!job.done) {
            if (timeout == .none) {
                self.ended.waitUncancelable(io, &self.mutex);
                continue;
            }
            self.ended.waitTimeout(io, &self.mutex, timeout) catch |err| switch (err) {
                error.Timeout => return job.done,
                error.Canceled => {
                    io.recancel();
                    return job.done;
                },
            };
        }
        return true;
    }

    /// Kills the group of a job that is not done yet, records why for its outcome, and says
    /// whether it did.
    fn stopJob(self: *Workspace, job: *Job, why: Job.Stop) bool {
        const io = self.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // After `done` the group is gone and its id may name another group.
        if (job.done) return false;
        job.stop = why;
        killGroup(job.group);
        return true;
    }

    const Event = union(enum) { stalled: *Job, ended: *Job };

    /// The earliest stall or end of a background job not reported yet, if any. A job's stall
    /// comes before its end.
    fn firstEvent(self: *Workspace) ?Event {
        const io = self.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var first: ?Event = null;
        var at: u64 = 0;
        for (self.jobs) |slot| {
            const job = slot orelse continue;
            if (!job.background) continue;
            const event: Event, const sequence = if (job.stalled())
                .{ .{ .stalled = job }, job.stall_sequence }
            else if (job.done)
                .{ .{ .ended = job }, job.sequence }
            else
                continue;
            if (first == null or sequence < at) {
                first = event;
                at = sequence;
            }
        }
        return first;
    }

    /// Reports the end of a done background job to the task table, appends the exit line, and
    /// frees the job. Returns its notice, owned by the caller.
    fn endJob(self: *Workspace, job: *Job) error{OutOfMemory}!?[]u8 {
        defer self.release(job);
        const ended = try self.tools.endTask(job.id, jobEnd(job)) orelse return null;
        // The exit line goes after the last chunk.
        if (job.output) |file| file.writeStreamingAll(self.io, ended.exit_line) catch {};
        if (ended.marker) |marker| Dir.cwd().deleteFile(self.io, marker) catch {};
        return self.tools.taskNotice(self.files(), job.id);
    }

    /// How a done background job ended.
    fn jobEnd(job: *const Job) tasks.End {
        if (job.stop == .stopped) return .stopped;
        if (job.expired) return .expired;
        if (job.tee.capped) return .capped;
        if (job.problem != null or job.out_of_memory) return .failed;
        const term = job.term.? catch return .failed;
        return switch (term) {
            .exited => |code| .{ .exited = code },
            .signal => |sig| .{ .exited = 128 + @as(i32, @intCast(@backingInt(sig))) },
            .stopped, .unknown => .failed,
        };
    }

    /// Waits for the pump of a done job, closes what it held, and frees it.
    fn release(self: *Workspace, job: *Job) void {
        const io = self.io;
        job.pump.await(io);
        for (job.pipes) |pipe| pipe.close(io);
        if (job.output) |file| file.close(io);
        for (job.captures) |capture| self.gpa.free(capture.bytes);
        if (job.stall_tail) |tail| self.gpa.free(tail);
        for (&self.jobs) |*slot| if (slot.* == job) {
            slot.* = null;
        };
        self.gpa.destroy(job);
    }

    /// What a done foreground job did, for `finishBash`.
    fn outcome(
        self: *Workspace,
        arena: Allocator,
        job: *Job,
        plan: *const tools.Plan,
    ) error{OutOfMemory}!tools.ShellOutcome {
        if (job.out_of_memory) return error.OutOfMemory;
        const term = job.term.? catch |err| return .{ .failed = osText(err) };
        if (job.problem) |text| return .{ .failed = text };
        const timed_out = job.stop == .timed_out;
        // The marker is read only after a command that finished, since only it wrote one.
        const cwd: ?[]const u8 = if (timed_out or job.tee.capped) null else Dir.cwd().readFileAlloc(
            self.io,
            plan.marker,
            arena,
            .limited(Dir.max_path_bytes + 1),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        return .{ .ran = .{
            .stdout = job.captures[0].kept(),
            .stderr = job.captures[1].kept(),
            .status = switch (term) {
                .exited => |code| .{ .exited = code },
                .signal => |sig| .{ .signal = @intCast(@backingInt(sig)) },
                .stopped, .unknown => .unknown,
            },
            .timed_out = timed_out,
            .capped = job.tee.capped,
            .stdout_cut = job.captures[0].truncated,
            .stderr_cut = job.captures[1].truncated,
            .cwd = cwd,
        } };
    }

    /// The command's environment from `environ`, or null to inherit this process's. It stays until `environ` changes.
    fn environment(self: *Workspace) Allocator.Error!?*const std.process.Environ.Map {
        const from = self.environ orelse return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.child) |*child| {
            if (child.isOf(from)) return &child.map;
            child.deinit(self.gpa);
            self.child = null;
        }
        self.child = try .init(self.gpa, from);
        return &self.child.?.map;
    }
};

/// The environment that commands start from, kept between calls.
const Child = struct {
    map: std.process.Environ.Map,
    /// The host's variables that `map` was made from, each as `NAME=value` and a zero byte.
    from: []const u8,

    fn init(gpa: Allocator, from: *const std.process.Environ.Map) Allocator.Error!Child {
        var block: std.ArrayList(u8) = .empty;
        errdefer block.deinit(gpa);
        for (from.keys(), from.values()) |name, value| {
            for ([_][]const u8{ name, "=", value, "\x00" }) |part| try block.appendSlice(gpa, part);
        }
        const text = try block.toOwnedSlice(gpa);
        errdefer gpa.free(text);
        return .{ .map = try tools.childEnvironment(gpa, text), .from = text };
    }

    fn deinit(child: *Child, gpa: Allocator) void {
        child.map.deinit();
        gpa.free(child.from);
        child.* = undefined;
    }

    /// Whether `from` still holds the variables that the map was made from.
    fn isOf(child: *const Child, from: *const std.process.Environ.Map) bool {
        var rest = child.from;
        for (from.keys(), from.values()) |name, value| {
            for ([_][]const u8{ name, "=", value, "\x00" }) |part| {
                if (!std.mem.startsWith(u8, rest, part)) return false;
                rest = rest[part.len..];
            }
        }
        return rest.len == 0;
    }
};

/// One Bash command's process and output. The pump writes `captures`, `tee`, `expired`,
/// `problem`, `out_of_memory`, and `term` before it sets `done`, and the calling thread reads
/// them only after. The fields marked shared are guarded by `Workspace.mutex`.
const Job = struct {
    ws: *Workspace,
    id: [9]u8,
    child: std.process.Child,
    group: std.process.Child.Id,
    pipes: [2]File,
    output: ?File,
    captures: [2]Capture,
    tee: Tee,
    reaper: Io.Future(std.process.Child.WaitError!std.process.Child.Term) = undefined,
    pump: Io.Future(void) = undefined,
    /// Shared: the background limit.
    deadline: ?Io.Clock.Timestamp = null,
    /// Shared: why the calling thread killed the group.
    stop: Stop = .none,
    /// Shared: the pump is finished and the group is gone.
    done: bool = false,
    /// Shared: the order this job ended in, from `Workspace.ends`.
    sequence: u64 = 0,
    /// Shared: when the command went to the background, where its stall watch starts. Null while
    /// it runs in the foreground.
    watched: ?Io.Clock.Timestamp = null,
    /// Shared: the tail of the task file when the pump found it stalled at a prompt, owned by
    /// `gpa`, with the order of that stall in `stall_sequence`.
    stall_tail: ?[]u8 = null,
    stall_sequence: u64 = 0,
    /// The calling thread's own: the stall notice was sent.
    stall_reported: bool = false,
    expired: bool = false,
    problem: ?[]const u8 = null,
    out_of_memory: bool = false,
    term: ?(std.process.Child.WaitError!std.process.Child.Term) = null,
    /// The calling thread's own: the call returned and left the command running.
    background: bool = false,

    const Stop = enum { none, timed_out, stopped };

    /// Under `Workspace.mutex`: the pump found a stall that the calling thread has not reported.
    fn stalled(job: *const Job) bool {
        return job.stall_tail != null and !job.stall_reported;
    }

    /// When the pump wakes next to check the limit, a stop, and a stall, or null to stop
    /// reading now.
    fn nextWake(job: *Job, stall: *Stall) ?Io.Timeout {
        const io = job.ws.io;
        job.ws.mutex.lockUncancelable(io);
        defer job.ws.mutex.unlock(io);
        if (job.stop != .none) return null;
        const now: Io.Clock.Timestamp = .now(io, .awake);
        if (!stall.sent and stall.quiet_since == null) stall.quiet_since = job.watched;
        var wake = now.addDuration(
            .{ .raw = .fromMilliseconds(@intCast(tasks.stall_poll_ms)), .clock = .awake },
        );
        if (job.deadline) |limit| {
            // The background limit stops the command.
            if (limit.compare(.lte, now)) {
                job.expired = true;
                return null;
            }
            if (limit.compare(.lt, wake)) wake = limit;
        }
        if (stall.due(job.ws.stall_silence_ms)) |due| if (due.compare(.lt, wake)) {
            wake = due;
        };
        return .{ .deadline = wake };
    }
};

/// A pump's stall watch. The pump sees each chunk as it arrives and wakes when the quiet reaches
/// the threshold, so the quiet counts from the last chunk, not from a poll of the file size.
const Stall = struct {
    /// When the quiet started: the watch began, the file last grew, or a tail without a prompt
    /// was read. Null before the command goes to the background.
    quiet_since: ?Io.Clock.Timestamp = null,
    /// The notice was posted, which ends the watch.
    sent: bool = false,

    /// When the quiet reaches `silence_ms`, or null when nothing is watched.
    fn due(stall: *const Stall, silence_ms: u64) ?Io.Clock.Timestamp {
        if (stall.sent) return null;
        const since = stall.quiet_since orelse return null;
        return since.addDuration(
            .{ .raw = .fromMilliseconds(@intCast(silence_ms)), .clock = .awake },
        );
    }
};

/// A job's pump, run concurrently: reads both pipes until they end, the limit passes, the file
/// cap is reached, or the calling thread stops the job, then waits for the reaper and marks the
/// job done. In the background it also watches for a stall.
fn pump(job: *Job) void {
    const ws = job.ws;
    const io = ws.io;
    var streams: File.MultiReader.Buffer(2) = undefined;
    var multi: File.MultiReader = undefined;
    multi.init(ws.gpa, io, streams.toStreams(), &job.pipes);
    defer multi.deinit();
    var kill = false;
    var stall: Stall = .{};
    fill: while (true) {
        const wake = job.nextWake(&stall) orelse {
            kill = true;
            break;
        };
        multi.fill(read_chunk_bytes, wake) catch |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => {
                checkStall(job, &stall);
                continue;
            },
            error.Canceled, error.ConcurrencyUnavailable => {
                job.problem = @errorName(err);
                kill = true;
                break;
            },
        };
        for (&job.captures, 0..) |*capture, i| {
            const r = multi.reader(i);
            // The file grew, so the quiet starts again.
            if (r.buffered().len != 0 and stall.quiet_since != null) stall.quiet_since = .now(
                io,
                .awake,
            );
            // Each chunk goes to the file before the capture caps it.
            job.tee.write(io, r.buffered());
            capture.keep(r.buffered());
            r.tossBuffered();
            if (job.tee.capped) {
                kill = true;
                break :fill;
            }
        }
    }
    if (!kill) multi.checkAnyError() catch |err| switch (err) {
        error.OutOfMemory => {
            job.out_of_memory = true;
            kill = true;
        },
        else => {
            job.problem = osText(err);
            kill = true;
        },
    };
    if (kill) killGroup(job.group);
    const term = job.reaper.await(io);
    ws.mutex.lockUncancelable(io);
    defer ws.mutex.unlock(io);
    job.term = term;
    job.sequence = ws.ends;
    ws.ends += 1;
    job.done = true;
    ws.ended.broadcast(io);
}

/// Once the task file has been quiet for `Workspace.stall_silence_ms`,
/// reads its tail. A prompt at the end posts the stall, once. Anything else restarts the quiet.
fn checkStall(job: *Job, stall: *Stall) void {
    const ws = job.ws;
    const io = ws.io;
    const due = stall.due(ws.stall_silence_ms) orelse return;
    const now: Io.Clock.Timestamp = .now(io, .awake);
    if (due.compare(.gt, now)) return;
    stall.quiet_since = now;
    var arena_state: std.heap.ArenaAllocator = .init(ws.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tail = stallTail(job, arena) orelse return;
    if (!(tasks.prompting(arena, tail) catch return)) return;
    const owned = ws.gpa.dupe(u8, tail) catch return;
    stall.sent = true;
    ws.mutex.lockUncancelable(io);
    defer ws.mutex.unlock(io);
    job.stall_tail = owned;
    job.stall_sequence = ws.ends;
    ws.ends += 1;
    ws.ended.broadcast(io);
}

/// The last `tasks.tail_bytes` of the task file, lossy, with escapes removed, or null when it
/// cannot be read. Only a task with a file is watched.
fn stallTail(job: *Job, arena: Allocator) ?[]const u8 {
    const io = job.ws.io;
    const file = job.output orelse return null;
    const size = file.length(io) catch return null;
    comptime std.debug.assert(tasks.tail_bytes <= std.math.maxInt(u32));
    const want: u32 = @intCast(@min(size, tasks.tail_bytes));
    // In `arena`, since `lossy` may return the bytes it was given.
    const buffer = arena.alloc(u8, want) catch return null;
    var len: u32 = 0;
    while (len < want) {
        const n = file.readPositional(io, &.{buffer[len..]}, size - want + len) catch return null;
        if (n == 0) break;
        // A read returns at most the bytes left in `buffer`.
        std.debug.assert(n <= want - len);
        len += @intCast(n);
    }
    std.debug.assert(len <= want);
    const text = tools.lossy(arena, buffer[0..len]) catch return null;
    return tasks.withoutEscapes(arena, text) catch null;
}

/// Keeps the first `Plan.max_stream_bytes` of a stream and notes the rest.
const Capture = struct {
    bytes: []u8,
    /// The bytes kept, at most `bytes.len`, which `Plan.max_stream_bytes` sizes far below 2^32.
    len: u32 = 0,
    truncated: bool = false,

    fn keep(capture: *Capture, chunk: []const u8) void {
        std.debug.assert(capture.len <= capture.bytes.len);
        const n = @min(chunk.len, capture.bytes.len - capture.len);
        @memcpy(capture.bytes[capture.len..][0..n], chunk[0..n]);
        capture.len += @intCast(n);
        std.debug.assert(capture.len <= capture.bytes.len);
        capture.truncated = capture.truncated or n < chunk.len;
    }

    fn kept(capture: *const Capture) []const u8 {
        return capture.bytes[0..capture.len];
    }
};

/// The output a codex catalog command keeps: Codex CLI's `UNIFIED_EXEC_OUTPUT_MAX_BYTES`
/// (`core/src/unified_exec/mod.rs` at rust-v0.169.1).
const script_capture_bytes: u32 = 1 << 20;

/// Codex CLI's `HeadTailBuffer` (`utils/head-tail-buffer/src/lib.rs` at rust-v0.169.1): the
/// first half of `script_capture_bytes`, the newest half, and the count of bytes dropped between
/// them. `joined` puts Codex's omission marker between the halves. The tail ring is allocated
/// only once the head is full, so a short command keeps only what it printed.
const HeadTail = struct {
    head: std.ArrayList(u8) = .empty,
    tail: []u8 = &.{},
    start: u32 = 0,
    len: u32 = 0,
    omitted: u64 = 0,

    const half = script_capture_bytes / 2;

    fn push(ht: *HeadTail, arena: Allocator, chunk: []const u8) error{OutOfMemory}!void {
        const fits = @min(chunk.len, half - ht.head.items.len);
        try ht.head.appendSlice(arena, chunk[0..fits]);
        var rest = chunk[fits..];
        if (rest.len == 0) return;
        if (ht.tail.len == 0) ht.tail = try arena.alloc(u8, half);
        // Old tail bytes go first, then the oldest of `rest` when it alone overfills the tail.
        const excess = (ht.len + rest.len) -| half;
        ht.omitted += excess;
        if (excess >= ht.len) {
            rest = rest[excess - ht.len ..];
            ht.start = 0;
            ht.len = 0;
        } else {
            ht.start = @intCast((ht.start + excess) % half);
            ht.len -= @intCast(excess);
        }
        std.debug.assert(ht.len + rest.len <= half);
        const at = (ht.start + ht.len) % half;
        const first = @min(rest.len, half - at);
        @memcpy(ht.tail[at..][0..first], rest[0..first]);
        @memcpy(ht.tail[0 .. rest.len - first], rest[first..]);
        ht.len += @intCast(rest.len);
        std.debug.assert(ht.head.items.len == half);
    }

    fn joined(ht: *const HeadTail, arena: Allocator) error{OutOfMemory}![]u8 {
        std.debug.assert(ht.len <= half);
        if (ht.omitted != 0) std.debug.assert(ht.len == half);
        const first = @min(ht.len, half - ht.start);
        const marker = if (ht.omitted == 0) "" else try arena.print(
            "\n... {d} bytes omitted ...\n",
            .{ht.omitted},
        );
        return std.mem.concat(
            arena,
            u8,
            &.{
                ht.head.items,
                marker,
                ht.tail[ht.start..][0..first],
                ht.tail[0 .. ht.len - first],
            },
        );
    }
};

/// The writer of a task file: appends each chunk, and in place of the
/// chunk that takes the total past `cap` writes `marker` and stops. A failed write stops it too.
const Tee = struct {
    file: ?File,
    cap: u64,
    marker: []const u8,
    total: u64 = 0,
    capped: bool = false,

    fn write(tee: *Tee, io: Io, chunk: []const u8) void {
        const file = tee.file orelse return;
        if (chunk.len == 0) return;
        tee.total +|= chunk.len;
        const over = tee.total > tee.cap;
        file.writeStreamingAll(io, if (over) tee.marker else chunk) catch {
            tee.file = null;
            return;
        };
        if (over) {
            tee.capped = true;
            tee.file = null;
        }
    }
};

/// Waits for bash, then ends what is left of its process group. That closes the pipes, so the
/// reader sees the end of both streams.
fn reapChild(
    io: Io,
    child: *std.process.Child,
    group: std.process.Child.Id,
) std.process.Child.WaitError!std.process.Child.Term {
    const term = child.wait(io);
    killGroup(group);
    return term;
}

/// The text every command starts with, before the command itself, with a pipe this process
/// holds as stdin. It starts a sentinel in the command's process group that reads the pipe, then
/// moves the shell's stdin to `/dev/null` and runs the command in the same bash. The pipe ends
/// when this process does, by any signal, and the sentinel then kills the group, so a call a
/// crash cut off stops with it instead of running on beside the resumed session. `wait` closes
/// the pipe once bash exits too, as `killGroup` ends the group. Without a pipe or a socket on
/// stdin, such as Node's socketpair, no sentinel starts.
///
/// The sentinel starts from a subshell, so it is no job of the command's shell: `wait` does not
/// wait for it and `$!` stays empty. The text ends its first line without a newline, so the
/// command's line numbers and error texts are those of `bash -c` with the command alone. Each
/// command starts one bash, which costs about 2.4 ms of CPU per call. The TypeScript workspace
/// starts commands with the same text (`groupGuard` in `bindings/ts/src/internal/Workspace.ts`).
const group_guard = "if [ -p /dev/stdin ] || [ -S /dev/stdin ]; then " ++
    "( { read -r _; kill -KILL 0; } 0<&0 >/dev/null 2>&1 & ); fi; exec </dev/null; ";

fn killGroup(group: std.process.Child.Id) void {
    std.posix.kill(-group, .KILL) catch {};
}

// The filesystem interface on `std.Io`. Every path is absolute or relative to this process's
// working directory, as the original port's `Dir.cwd()` calls were.

const native_files: fs.Fs.VTable = .{
    .realPath = realPath,
    .stat = stat,
    .readLink = readLink,
    .read = read,
    .list = list,
    .makePath = makePath,
    .writeAtomic = writeAtomic,
    .remove = remove,
};

fn ioOf(ctx: *anyopaque) Io {
    const self: *Workspace = @ptrCast(@alignCast(ctx));
    return self.io;
}

fn realPath(
    ctx: *anyopaque,
    arena: Allocator,
    path: []const u8,
) fs.Fs.Error!fs.Outcome([]const u8) {
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const n = Dir.cwd().realPathFile(ioOf(ctx), path, &buffer) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        else => return .{ .failed = osText(err) },
    };
    return .{ .ok = try arena.dupe(u8, buffer[0..n]) };
}

fn stat(
    ctx: *anyopaque,
    arena: Allocator,
    path: []const u8,
    follow_links: bool,
) fs.Fs.Error!fs.Outcome(fs.Stat) {
    _ = arena;
    const info = Dir.cwd().statFile(
        ioOf(ctx),
        path,
        .{ .follow_symlinks = follow_links },
    ) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        else => return .{ .failed = osText(err) },
    };
    return .{ .ok = .{
        .kind = switch (info.kind) {
            .file => .file,
            .directory => .directory,
            .sym_link => .sym_link,
            else => .other,
        },
        .size = info.size,
        .mtime_ns = std.math.lossyCast(i64, info.mtime.toNanoseconds()),
    } };
}

fn readLink(
    ctx: *anyopaque,
    arena: Allocator,
    path: []const u8,
) fs.Fs.Error!fs.Outcome([]const u8) {
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const n = Dir.cwd().readLink(ioOf(ctx), path, &buffer) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        else => return .{ .failed = osText(err) },
    };
    return .{ .ok = try arena.dupe(u8, buffer[0..n]) };
}

fn read(
    ctx: *anyopaque,
    arena: Allocator,
    path: []const u8,
    offset: u64,
    buffer: []u8,
) fs.Fs.Error!fs.Outcome(u32) {
    _ = arena;
    // The workspace reads through buffers it sizes from `u32` limits.
    std.debug.assert(buffer.len <= std.math.maxInt(u32));
    const io = ioOf(ctx);
    const opened = Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        else => return .{ .failed = osText(err) },
    };
    defer opened.close(io);
    const n = opened.readPositional(
        io,
        &.{buffer},
        offset,
    ) catch |err| return .{ .failed = osText(err) };
    std.debug.assert(n <= buffer.len);
    return .{ .ok = @intCast(n) };
}

fn list(
    ctx: *anyopaque,
    arena: Allocator,
    path: []const u8,
) fs.Fs.Error!fs.Outcome([]const []const u8) {
    const io = ioOf(ctx);
    var dir = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        else => return .{ .failed = osText(err) },
    };
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |err| return .{ .failed = osText(err) }) |entry| {
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    return .{ .ok = names.items };
}

fn makePath(ctx: *anyopaque, arena: Allocator, path: []const u8) fs.Fs.Error!fs.Outcome(void) {
    _ = arena;
    Dir.cwd().createDirPath(ioOf(ctx), path) catch |err| return .{ .failed = osText(err) };
    return .ok;
}

/// An atomic write: a temporary file in the same directory, synced, then
/// renamed over the target. An existing file keeps its permissions.
fn writeAtomic(
    ctx: *anyopaque,
    arena: Allocator,
    path: []const u8,
    content: []const u8,
) fs.Fs.Error!fs.Outcome(void) {
    const io = ioOf(ctx);
    const directory = std.fs.path.dirname(
        path,
    ) orelse return .{ .failed = "create temp file: file has no parent" };
    const name = std.fs.path.basename(path);
    const existing: ?File.Permissions = if (Dir.cwd().statFile(
        io,
        path,
        .{},
    )) |info| info.permissions else |_| null;
    var dir = Dir.cwd().openDir(
        io,
        directory,
        .{},
    ) catch |err| return failedStep(arena, "create temp file", err);
    defer dir.close(io);
    var atomic = dir.createFileAtomic(io, name, .{
        .permissions = existing orelse .default_file,
        .replace = true,
    }) catch |err| return failedStep(arena, "create temp file", err);
    defer atomic.deinit(io);
    atomic.file.writeStreamingAll(io, content) catch |err| return failedStep(arena, "write", err);
    atomic.file.sync(io) catch |err| return failedStep(arena, "sync", err);
    if (existing) |permissions| atomic.file.setPermissions(
        io,
        permissions,
    ) catch |err| return failedStep(arena, "permissions", err);
    atomic.replace(io) catch |err| return failedStep(arena, "rename", err);
    return .ok;
}

/// Rust `fs::remove_file`: `unlink(2)`.
fn remove(ctx: *anyopaque, _: Allocator, path: []const u8) fs.Fs.Error!fs.Outcome(void) {
    Dir.cwd().deleteFile(ioOf(ctx), path) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        else => return .{ .failed = osText(err) },
    };
    return .ok;
}

fn failedStep(arena: Allocator, step: []const u8, err: anytype) fs.Fs.Error!fs.Outcome(void) {
    return .{ .failed = try arena.print("{s}: {s}", .{ step, osText(err) }) };
}

/// Rust `io::Error` display texts for the errors these tools report.
fn osText(err: anytype) []const u8 {
    // Zig's error names for the POSIX codes whose texts `fs.errno_texts` holds.
    const codes = [_][2][]const u8{
        .{
            "FileNotFound",
            "ENOENT",
        },
        .{ "AccessDenied", "EACCES" },
        .{ "PermissionDenied", "EPERM" },
        .{
            "NotDir",
            "ENOTDIR",
        },
        .{ "IsDir", "EISDIR" },
        .{ "SymLinkLoop", "ELOOP" },
        .{
            "NameTooLong",
            "ENAMETOOLONG",
        },
        .{ "NoSpaceLeft", "ENOSPC" },
        .{ "ReadOnlyFileSystem", "EROFS" },
        .{
            "PathAlreadyExists",
            "EEXIST",
        },
        .{ "FileBusy", "ETXTBSY" },
        .{ "DiskQuota", "EDQUOT" },
        .{
            "InputOutput",
            "EIO",
        },
        .{ "SystemResources", "ENOMEM" },
        .{ "ProcessFdQuotaExceeded", "EMFILE" },
    };
    const name = @errorName(err);
    for (codes) |entry| if (std.mem.eql(u8, entry[0], name)) return fs.errnoText(entry[1]).?;
    return name;
}

// Tests. Every expected string comes from a reviewed golden under `tests/golden` or a hand
// computation written beside it.

const testing = std.testing;

fn rep(comptime n: u32, comptime byte: u8) *const [n]u8 {
    const repeated: [n]u8 = comptime @splat(byte);
    return &repeated;
}

const Fixture = struct {
    dir: []const u8,
    /// `TMPDIR` for the commands, beside `dir`, so task files stay out of the workspace.
    temp: []const u8,
    ws: Workspace,
    env: std.process.Environ.Map,

    fn init(fixture: *Fixture) !void {
        var token: [8]u8 = undefined;
        testing.io.random(&token);
        const made = try testing.allocator.print("/tmp/zeptos-workspace-{x}", .{&token});
        defer testing.allocator.free(made);
        try Dir.cwd().createDirPath(testing.io, made);
        // The workspace reports resolved paths, and /tmp is a link to /private/tmp on macOS.
        var real: [std.fs.max_path_bytes]u8 = undefined;
        const dir = try testing.allocator.dupe(
            u8,
            real[0..try Dir.cwd().realPathFile(testing.io, made, &real)],
        );
        errdefer testing.allocator.free(dir);
        const temp = try testing.allocator.print("{s}-tmp", .{dir});
        errdefer testing.allocator.free(temp);
        fixture.* = .{
            .dir = dir,
            .temp = temp,
            .ws = .init(testing.allocator, testing.io, dir),
            .env = try testing.environ.createMap(testing.allocator),
        };
        try fixture.env.put("MY_SECRET_TOKEN", "abcdefghijk");
        try fixture.env.put("TMPDIR", temp);
        fixture.ws.environ = &fixture.env;
    }

    fn deinit(fixture: *Fixture) void {
        fixture.ws.deinit();
        fixture.env.deinit();
        Dir.cwd().deleteTree(testing.io, fixture.dir) catch {};
        Dir.cwd().deleteTree(testing.io, fixture.temp) catch {};
        testing.allocator.free(fixture.dir);
        testing.allocator.free(fixture.temp);
    }

    /// The task files left in the session's task directory, by name, sorted, in `arena`.
    fn taskFiles(fixture: *Fixture, arena: Allocator) ![]const []const u8 {
        const path = try arena.print("{s}/zeptos/local/tasks", .{fixture.temp});
        var dir = Dir.cwd().openDir(
            testing.io,
            path,
            .{ .iterate = true },
        ) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        defer dir.close(testing.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(testing.io)) |entry| try names.append(
            arena,
            try arena.dupe(u8, entry.name),
        );
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        return names.items;
    }

    fn expect(
        fixture: *Fixture,
        name: []const u8,
        input: []const u8,
        text: []const u8,
        is_error: bool,
    ) !void {
        const result = try fixture.ws.run(name, input, "toolu_test");
        defer testing.allocator.free(result.text);
        try testing.expectEqualStrings(text, result.text);
        try testing.expectEqual(is_error, result.is_error);
    }

    fn put(fixture: *Fixture, name: []const u8, bytes: []const u8) !void {
        const path = try testing.allocator.print("{s}/{s}", .{ fixture.dir, name });
        defer testing.allocator.free(path);
        try Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = bytes });
    }

    fn print(fixture: *Fixture, comptime fmt: []const u8) ![]u8 {
        return std.mem.replaceOwned(u8, testing.allocator, fmt, "<dir>", fixture.dir);
    }
};

test "Read numbers lines and pages with offset and limit" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\ntwo\nthree\n");
    // Each line is its number, a tab, and the line, and a trailing newline reads as one more
    // empty line.
    try f.expect("Read", "{\"file_path\":\"a.txt\"}", "1\tone\n2\ttwo\n3\tthree\n4\t", false);
    try f.expect("Read", "{\"file_path\":\"a.txt\",\"offset\":2,\"limit\":1}", "2\ttwo", false);
    try f.expect(
        "Read",
        "{\"file_path\":\"a.txt\",\"offset\":0,\"limit\":2}",
        "1\tone\n2\ttwo",
        false,
    );
    // Numeric strings are coerced for integer parameters.
    try f.expect(
        "Read",
        "{\"file_path\":\"a.txt\",\"offset\":\"2\",\"limit\":\"1\"}",
        "2\ttwo",
        false,
    );
    // An offset past the end warns with the line count.
    try f.expect(
        "Read",
        "{\"file_path\":\"a.txt\",\"offset\":10}",
        "<system-reminder>Warning: the file exists but is shorter than the provided offset " ++
            "(10). The file has 4 lines.</system-reminder>",
        false,
    );
    try f.put("empty.txt", "");
    // An empty file warns.
    try f.expect(
        "Read",
        "{\"file_path\":\"empty.txt\"}",
        "<system-reminder>Warning: the file exists but the contents are empty.</system-reminder>",
        false,
    );
    // A CR before LF is dropped, and so is a leading BOM.
    try f.put("crlf.txt", "r1\r\nr2\r\n");
    try f.expect("Read", "{\"file_path\":\"crlf.txt\"}", "1\tr1\n2\tr2\n3\t", false);
    try f.put("bom.txt", "\xef\xbb\xbfhi\n");
    try f.expect("Read", "{\"file_path\":\"bom.txt\"}", "1\thi\n2\t", false);
    // Invalid UTF-8 fails with the read error.
    try f.put("bad.txt", "ok\n\xff\n");
    try f.expect(
        "Read",
        "{\"file_path\":\"bad.txt\"}",
        "read: stream did not contain valid UTF-8",
        true,
    );
    // `pages` on a text file is an error, returned unwrapped.
    try f.expect(
        "Read",
        "{\"file_path\":\"a.txt\",\"pages\":\"1\"}",
        "pages is only applicable to PDF files",
        true,
    );
}

test "Read of a missing file, a directory, and a binary extension" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // A missing file names the working directory.
    const missing = try f.print(
        "File does not exist. Note: your current working directory is <dir>.",
    );
    defer testing.allocator.free(missing);
    try f.expect("Read", "{\"file_path\":\"missing.txt\"}", missing, true);
    try f.put("a.txt", "x");
    // A sibling with the same stem is offered.
    const similar = try f.print(
        "File does not exist. Note: your current working directory is <dir>. Did you mean a.txt?",
    );
    defer testing.allocator.free(similar);
    try f.expect("Read", "{\"file_path\":\"a.md\"}", similar, true);
    try f.expect("Bash", "{\"command\":\"mkdir sub\"}", "(Bash completed with no output)", false);
    // A directory reads as EISDIR.
    const eisdir = try f.print("EISDIR: illegal operation on a directory, read '<dir>/sub'");
    defer testing.allocator.free(eisdir);
    try f.expect("Read", "{\"file_path\":\"sub\"}", eisdir, true);
    // A binary extension is refused, wrapped in `<tool_use_error>`.
    try f.expect(
        "Read",
        "{\"file_path\":\"bin.zip\"}",
        "<tool_use_error>This tool cannot read binary files. The file appears to be a binary " ++
            ".zip file. Use a skill for this file type if one is available, or a shell command " ++
            "or script that can read the format.</tool_use_error>",
        true,
    );
}

test "Read pages a large file and refuses a file over 256KB" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(testing.allocator);
    for (0..3000) |i| try big.print(testing.allocator, "L{d:0>4} {s}\n", .{ i, rep(54, 'x') });
    try f.put("big.txt", big.items);
    const result = try f.ws.run("Read", "{\"file_path\":\"big.txt\"}", "toolu_test");
    defer testing.allocator.free(result.text);
    // A Read past the token cap shows the lines that fit and a truncation note.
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
    // With an offset, a Read past the token cap is refused.
    try f.expect(
        "Read",
        "{\"file_path\":\"big.txt\",\"offset\":5}",
        "File content (45689 tokens) exceeds maximum allowed tokens (25000). Use offset and " ++
            "limit parameters to read specific portions of the file, or search for specific " ++
            "content instead of reading the whole file.",
        true,
    );
    try f.put("long.txt", rep(150_000, 'a'));
    const long = try f.ws.run("Read", "{\"file_path\":\"long.txt\"}", "toolu_test");
    defer testing.allocator.free(long.text);
    // A file of very long lines shows the characters that fit.
    try testing.expect(
        std.mem.endsWith(
            u8,
            long.text,
            "a\n<system-reminder>[Truncated: PARTIAL view \u{2014} long.txt: showing the first " ++
                "85000 of 150000 characters (37500 tokens, cap 25000); this file has very long " ++
                "lines and cannot be paginated by line. Use Grep to find a specific section, or " ++
                "Read with offset/limit to page through it. Do NOT answer from this excerpt " ++
                "alone if the answer may be elsewhere in the file.]</system-reminder>",
        ),
    );
    try testing.expectEqual(85_377, long.text.len);
    var huge: std.ArrayList(u8) = .empty;
    defer huge.deinit(testing.allocator);
    for (0..3000) |_| try huge.appendSlice(testing.allocator, rep(99, 'y') ++ "\n");
    try f.put("huge.txt", huge.items);
    // A file past the byte cap is refused without `limit`.
    try f.expect(
        "Read",
        "{\"file_path\":\"huge.txt\"}",
        "File content (293KB) exceeds maximum allowed size (256KB). Use offset and limit " ++
            "parameters to read specific portions of the file, or search for specific content " ++
            "instead of reading the whole file.",
        true,
    );
    try f.expect(
        "Read",
        "{\"file_path\":\"huge.txt\",\"offset\":2,\"limit\":1}",
        "2\t" ++ rep(99, 'y'),
        false,
    );
    // Megabytes with one decimal.
    const mega = try testing.allocator.alloc(u8, 1_572_864);
    defer testing.allocator.free(mega);
    @memset(mega, 'z');
    try f.put("mega.txt", mega);
    try f.expect(
        "Read",
        "{\"file_path\":\"mega.txt\"}",
        "File content (1.5MB) exceeds maximum allowed size (256KB). Use offset and limit " ++
            "parameters to read specific portions of the file, or search for specific content " ++
            "instead of reading the whole file.",
        true,
    );
}

test "Write then Read, and Write over an existing file" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // A new file.
    try f.expect(
        "Write",
        "{\"file_path\":\"a.txt\",\"content\":\"one\\ntwo\\nthree\\n\"}",
        "File created successfully at: a.txt (file state is current in your context \u{2014} no " ++
            "need to Read it back)",
        false,
    );
    try f.expect("Read", "{\"file_path\":\"a.txt\"}", "1\tone\n2\ttwo\n3\tthree\n4\t", false);
    // An existing file.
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
    try f.expect("Bash", "{\"command\":\"mkdir sub\"}", "(Bash completed with no output)", false);
    // A directory target is refused.
    try f.expect(
        "Write",
        "{\"file_path\":\"sub\",\"content\":\"x\"}",
        "<tool_use_error>sub is a directory, not a file. To create a file inside it, include " ++
            "the file name in file_path.</tool_use_error>",
        true,
    );
    try f.put("target.txt", "t\n");
    try f.expect(
        "Bash",
        "{\"command\":\"ln -s target.txt link.txt\"}",
        "(Bash completed with no output)",
        false,
    );
    // A symbolic link target is refused with the link's target.
    const refusal = try f.print(
        "Refusing to write <dir>/link.txt: it is a symbolic link. Write to the link's target " ++
            "path instead: <dir>/target.txt.",
    );
    defer testing.allocator.free(refusal);
    try f.expect("Write", "{\"file_path\":\"link.txt\",\"content\":\"z\"}", refusal, true);
    // `.` and `..` resolve before the link check.
    try f.expect("Write", "{\"file_path\":\"sub/./../link.txt\",\"content\":\"z\"}", refusal, true);
}

test "Edit replaces one match and reports what the model knows" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\ntwo\nthree\n");
    try f.expect("Read", "{\"file_path\":\"a.txt\"}", "1\tone\n2\ttwo\n3\tthree\n4\t", false);
    // An Edit after a whole Read notes that the file state is current.
    try f.expect(
        "Edit",
        "{\"file_path\":\"a.txt\",\"old_string\":\"two\",\"new_string\":\"TWO\"}",
        "The file a.txt has been updated successfully. (file state is current in your context " ++
            "\u{2014} no need to Read it back)",
        false,
    );
    try f.expect("Read", "{\"file_path\":\"a.txt\",\"offset\":2,\"limit\":1}", "2\tTWO", false);
    // After a partial Read the note is empty (Known::Unread).
    try f.expect(
        "Edit",
        "{\"file_path\":\"a.txt\",\"old_string\":\"one\",\"new_string\":\"ONE\"}",
        "The file a.txt has been updated successfully.",
        false,
    );
    try f.expect("Read", "{\"file_path\":\"a.txt\"}", "1\tONE\n2\tTWO\n3\tthree\n4\t", false);
    // An empty old_string creates a file.
    try f.expect(
        "Edit",
        "{\"file_path\":\"c.txt\",\"old_string\":\"\",\"new_string\":\"created\"}",
        "The file c.txt has been updated successfully. (file state is current in your context " ++
            "\u{2014} no need to Read it back)",
        false,
    );
    // Not over an existing one.
    try f.expect(
        "Edit",
        "{\"file_path\":\"c.txt\",\"old_string\":\"\",\"new_string\":\"again\"}",
        "<tool_use_error>Cannot create new file - file already exists.</tool_use_error>",
        true,
    );
    // An Edit that changes nothing is refused.
    try f.expect(
        "Edit",
        "{\"file_path\":\"c.txt\",\"old_string\":\"created\",\"new_string\":\"created\"}",
        "<tool_use_error>No changes to make: old_string and new_string are exactly the " ++
            "same.</tool_use_error>",
        true,
    );
    // A missing file, wrapped in `<tool_use_error>`.
    const missing = try f.print(
        "<tool_use_error>File does not exist. Note: your current working directory is " ++
            "<dir>.</tool_use_error>",
    );
    defer testing.allocator.free(missing);
    try f.expect(
        "Edit",
        "{\"file_path\":\"nope.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}",
        missing,
        true,
    );
}

test "Edit with old_string not found" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    // An old_string the file lacks.
    try f.expect(
        "Edit",
        "{\"file_path\":\"a.txt\",\"old_string\":\"zzz\",\"new_string\":\"y\"}",
        "<tool_use_error>String to replace not found in file.\nString: zzz</tool_use_error>",
        true,
    );
}

test "Edit with several matches needs replace_all" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.expect(
        "Write",
        "{\"file_path\":\"b.txt\",\"content\":\"x x x\"}",
        "File created successfully at: b.txt (file state is current in your context \u{2014} no " ++
            "need to Read it back)",
        false,
    );
    // Several matches without replace_all.
    try f.expect(
        "Edit",
        "{\"file_path\":\"b.txt\",\"old_string\":\"x\",\"new_string\":\"y\"}",
        "<tool_use_error>Found 3 matches of the string to replace, but replace_all is false. To " ++
            "replace all occurrences, set replace_all to true. To replace only one occurrence, " ++
            "please provide more context to uniquely identify the instance.\nString: " ++
            "x</tool_use_error>",
        true,
    );
    try f.expect("Read", "{\"file_path\":\"b.txt\"}", "1\tx x x", false);
    // `replace_all` replaces every match.
    try f.expect(
        "Edit",
        "{\"file_path\":\"b.txt\",\"old_string\":\"x\",\"new_string\":\"y\",\"replace_all\":true}",
        "The file b.txt has been updated. All occurrences were successfully replaced. (file " ++
            "state is current in your context \u{2014} no need to Read it back)",
        false,
    );
    try f.expect("Read", "{\"file_path\":\"b.txt\"}", "1\ty y y", false);
    try f.put("c.txt", "ab ab");
    try f.expect(
        "Edit",
        "{\"file_path\":\"c.txt\",\"old_string\":\"ab \",\"new_string\":\"\"}",
        "The file c.txt has been updated successfully.",
        false,
    );
    try f.expect("Read", "{\"file_path\":\"c.txt\"}", "1\tab", false);
}

test "Bash success, nonzero exit, and the shell's working directory" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Stdout without leading blank lines and trailing whitespace.
    try f.expect("Bash", "{\"command\":\"echo hello\"}", "hello", false);
    // A success with no output says so.
    try f.expect("Bash", "{\"command\":\"true\"}", "(Bash completed with no output)", false);
    // A failure starts with its exit code, and the eval wrapper sends stderr into stdout.
    try f.expect("Bash", "{\"command\":\"echo oops >&2; exit 3\"}", "Exit code 3\noops", true);
    try f.expect(
        "Bash",
        "{\"command\":\"echo out; echo err >&2; exit 1\"}",
        "Exit code 1\nout\nerr",
        true,
    );
    try f.expect(
        "Bash",
        "{\"command\":\"printf 'a\\\\n\\\\n  \\\\nb\\\\n\\\\n'; printf 'e\\\\n' >&2\"}",
        "a\n\n  \nb\n\ne",
        false,
    );
    // 128 plus the signal.
    try f.expect("Bash", "{\"command\":\"kill -9 $$\"}", "Exit code 137", true);
    // String::from_utf8_lossy.
    try f.expect(
        "Bash",
        "{\"command\":\"printf '\\\\377\\\\376ok'\"}",
        "\u{fffd}\u{fffd}ok",
        false,
    );
    // A cut three-byte sequence is one U+FFFD, and so is a cut four-byte sequence at the end.
    try f.expect(
        "Bash",
        "{\"command\":\"printf 'a\\\\342\\\\202b\\\\360'\"}",
        "a\u{fffd}b\u{fffd}",
        false,
    );
    // The normalized variables apply, and a sensitive one is dropped.
    try f.expect(
        "Bash",
        "{\"command\":\"echo $TERM $NO_COLOR $PAGER; echo ${MY_SECRET_TOKEN:-unset}\"}",
        "dumb 1 cat\nunset",
        false,
    );
    // A cd inside the workspace carries to the next call.
    const sub = try f.print("<dir>/sub");
    defer testing.allocator.free(sub);
    try f.expect("Bash", "{\"command\":\"mkdir -p sub && cd sub && pwd\"}", sub, false);
    try f.expect("Bash", "{\"command\":\"pwd\"}", sub, false);
    // A cd out of the workspace resets the shell and says so.
    const reset = try f.print("Shell cwd was reset to <dir>");
    defer testing.allocator.free(reset);
    try f.expect("Bash", "{\"command\":\"cd /\"}", reset, false);
    try f.expect("Bash", "{\"command\":\"pwd\"}", f.dir, false);
}

test "Bash timeout and input errors" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // A command whose first word is `sleep` is stopped at its timeout even where commands move
    // to the background, with the timed out text and status 143.
    f.ws.background = true;
    try f.expect(
        "Bash",
        "{\"command\":\"sleep 5\",\"timeout\":1000}",
        "Exit code 143\nCommand timed out after 1s",
        true,
    );
    // A host without background tasks stops every timed out command that way, and shows the
    // head of its task file, which it then deletes.
    f.ws.background = false;
    try f.expect(
        "Bash",
        "{\"command\":\"echo start; sleep 5\",\"timeout\":1000}",
        "Exit code 143\nCommand timed out after 1s\nstart",
        true,
    );
    // Such an executor refuses `run_in_background`.
    try f.expect(
        "Bash",
        "{\"command\":\"echo x\",\"run_in_background\":true}",
        "command executor: this executor does not support background commands",
        true,
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqual(0, (try f.taskFiles(arena_state.allocator())).len);
    // A blank command.
    try f.expect(
        "Bash",
        "{\"command\":\"   \"}",
        "command must be nonblank and at most 1048576 bytes",
        true,
    );
    // A float timeout is floored, as Claude Code's JavaScript reads the same number.
    try f.expect("Bash", "{\"command\":\"echo x\",\"timeout\":1000.0}", "x", false);
    try f.expect(
        "Bash",
        "{\"command\":\"echo hi\",\"timeout\":\"5000\",\"description\":\"x\"}",
        "hi",
        false,
    );
    // A zero timeout.
    try f.expect(
        "Bash",
        "{\"command\":\"echo x\",\"timeout\":0}",
        "timeout must be at least 1 millisecond",
        true,
    );
    // The parameter type issue inside InputValidationError.
    try f.expect(
        "Bash",
        "{\"command\":\"echo x\",\"run_in_background\":\"yes\"}",
        "<tool_use_error>InputValidationError: Bash failed due to the following issue:\nThe " ++
            "parameter `run_in_background` type is expected as `boolean` but provided as " ++
            "`string`</tool_use_error>",
        true,
    );
    try f.expect(
        "Read",
        "{\"file_path\":\"a.txt\",\"bogus\":1}",
        "<tool_use_error>InputValidationError: Read failed due to the following issue:\nAn " ++
            "unexpected parameter `bogus` was provided</tool_use_error>",
        true,
    );
    try f.expect(
        "Read",
        "{}",
        "<tool_use_error>InputValidationError: Read failed due to the following issue:\nThe " ++
            "required parameter `file_path` is missing</tool_use_error>",
        true,
    );
    // The text for input that could not be parsed as JSON.
    try f.expect(
        "Bash",
        "{\"command\": \"echo",
        "<tool_use_error>InputValidationError: Bash was called with input that could not be " ++
            "parsed as JSON.\nYou sent (first 17 of 17 bytes): {\"command\": \"echo\nCommon " ++
            "causes: unescaped backslashes in file paths (use / or \\\\), unescaped control " ++
            "characters, or truncated output. Retry with valid JSON.</tool_use_error>",
        true,
    );
    // A tool the workspace lacks.
    try f.expect(
        "Grep",
        "{\"pattern\":\"x\"}",
        "<tool_use_error>Error: No such tool available: Grep. Grep is not available in this " ++
            "session \u{2014} search file contents with `grep` via the Bash tool " ++
            "instead.</tool_use_error>",
        true,
    );
    try f.expect(
        "bash",
        "{\"command\":\"x\"}",
        "<tool_use_error>Error: No such tool available: bash. Tool names are case-sensitive: " ++
            "call Bash instead.</tool_use_error>",
        true,
    );
}

test "Bash output over 30000 bytes is kept in its task file" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try f.ws.run(
        "Bash",
        "{\"command\":\"head -c 40000 /dev/zero | tr '\\\\0' 'a'\"}",
        "toolu_test",
    );
    defer testing.allocator.free(result.text);
    // A cut command keeps its file and shows `persisted`:
    // 40000 bytes are 39.1KB, and the one 30000-byte line is cut at 2000 UTF-16 units with no
    // line end to back off to.
    const kept = try f.taskFiles(arena);
    try testing.expectEqual(1, kept.len);
    const path = try arena.print("{s}/zeptos/local/tasks/{s}", .{ f.temp, kept[0] });
    try testing.expectEqualStrings(
        rep(40_000, 'a'),
        try Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1 << 20)),
    );
    try testing.expectEqualStrings(
        "<persisted-output>\nOutput too large (39.1KB). Full output saved to: " ++
            "<tasks>/<task>.output\n\nPreview (first 2KB):\n" ++ rep(
            2000,
            'a',
        ) ++ "\n...\n</persisted-output>",
        try std.mem.replaceOwned(
            u8,
            arena,
            result.text,
            try arena.print("{s}/zeptos/local/tasks/{s}", .{ f.temp, kept[0][0..9] }),
            "<tasks>/<task>",
        ),
    );
    try testing.expect(!result.is_error);
    // A cut command that failed shows its output as it is, with a long error cut in the middle.
    const failed = try f.ws.run(
        "Bash",
        "{\"command\":\"head -c 40000 /dev/zero | tr '\\\\0' 'a'; exit 2\"}",
        "toolu_test",
    );
    defer testing.allocator.free(failed.text);
    try testing.expectEqualStrings(
        "Exit code 2\n" ++ rep(
            4988,
            'a',
        ) ++ "\n\n... [20012 characters truncated] ...\n\n" ++ rep(5000, 'a'),
        failed.text,
    );
    try testing.expect(failed.is_error);
    // That file stays too, and the file of a command that was not cut is deleted.
    try testing.expectEqual(2, (try f.taskFiles(arena)).len);
    try f.expect("Bash", "{\"command\":\"echo hi\"}", "hi", false);
    try testing.expectEqual(2, (try f.taskFiles(arena)).len);
}

/// The text block or tool result string in a golden request under `tests/golden` that
/// contains `needle`, cut from `from` when given and without the `<system-reminder>` close of a
/// held notice, with each placeholder pair replaced in order.
fn golden(
    arena: Allocator,
    case: []const u8,
    request: []const u8,
    needle: []const u8,
    from: ?[]const u8,
    replacements: []const [2][]const u8,
) ![]const u8 {
    const path = try arena.print("tests/golden/{s}/{s}.json", .{ case, request });
    const bytes = try Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1 << 20));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    var found: ?[]const u8 = null;
    for (parsed.object.get("body").?.object.get("messages").?.array.items) |message| {
        const content = message.object.get("content").?;
        if (content != .array) continue;
        for (content.array.items) |block| {
            const value = block.object.get(
                "text",
            ) orelse block.object.get("content") orelse continue;
            if (value != .string or std.mem.indexOf(u8, value.string, needle) == null) continue;
            if (found != null) return error.NeedleNotUnique;
            found = value.string;
        }
    }
    var text = found orelse return error.NeedleMissing;
    if (from) |start| text = text[std.mem.indexOf(u8, text, start).?..];
    const close = "\n</system-reminder>";
    if (std.mem.endsWith(u8, text, close)) text = text[0 .. text.len - close.len];
    for (replacements) |pair| text = try std.mem.replaceOwned(u8, arena, text, pair[0], pair[1]);
    return text;
}

/// Runs a Bash call on `ws` and returns its result text in `arena`, checking it is no error.
fn runBash(ws: *Workspace, arena: Allocator, input: []const u8, call_id: []const u8) ![]const u8 {
    const result = try ws.run("Bash", input, call_id);
    defer testing.allocator.free(result.text);
    try testing.expect(!result.is_error);
    return arena.dupe(u8, result.text);
}

/// The id in a started text, `... (ID: <id>)` or `... with ID: <id>.`.
fn startedId(text: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, text, "ID: ").? + "ID: ".len;
    return text[at..][0..9];
}

test "a background Bash command reports its end once, with its exit line in its task file" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ws.background = true;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tasks_dir = try arena.print("{s}/zeptos/local/tasks", .{f.temp});
    // The golden's model call: claude-direct-bash-background, its first tool_use.
    const started = try runBash(
        &f.ws,
        arena,
        "{\"command\":\"sleep 1; echo bg; exit 3\",\"description\":\"Wait <then> " ++
            "fail\",\"run_in_background\":true}",
        "toolu_01Bg",
    );
    const id = startedId(started);
    const replacements: []const [2][]const u8 = &.{ .{ "<tasks>", tasks_dir }, .{ "<task>", id } };
    // The started text, as the golden's req-1 holds it.
    try testing.expectEqualStrings(
        try golden(
            arena,
            "claude-direct-bash-background",
            "req-1",
            "Command running",
            null,
            replacements,
        ),
        started,
    );
    try testing.expect(f.ws.busy());
    try testing.expectEqual(null, try f.ws.nextNotice());
    try testing.expect(f.ws.waitForNotice(.none));
    const notice = (try f.ws.nextNotice()).?;
    defer testing.allocator.free(notice);
    // The notice, as the golden's req-2 holds it after its preamble.
    try testing.expectEqualStrings(
        try golden(
            arena,
            "claude-direct-bash-background",
            "req-2",
            "<task-notification>",
            "<task-notification>",
            replacements,
        ),
        notice,
    );
    try testing.expect(!f.ws.busy());
    try testing.expectEqual(null, try f.ws.nextNotice());
    // The task file ends with the exit line: `bg\n\n[exited with code 3]\n`.
    const file = try arena.print("{s}/{s}.output", .{ tasks_dir, id });
    try testing.expectEqualStrings(
        "bg\n\n[exited with code 3]\n",
        try Dir.cwd().readFileAlloc(testing.io, file, arena, .limited(1 << 10)),
    );
}

test "a background limit stops its command with a notice, and the turn end reaps without one" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ws.background = true;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tasks_dir = try arena.print("{s}/zeptos/local/tasks", .{f.temp});
    // `claude-direct-bash-limit`'s second command with a 300 ms limit for its 2000 ms: the notice
    // names no limit, and the output is all printed before either.
    const limited = try runBash(
        &f.ws,
        arena,
        "{\"command\":\"for i in $(seq 400); do echo line$i; done; sleep " ++
            "5\",\"run_in_background\":true,\"timeout\":300}",
        "toolu_02Lim",
    );
    const reaped = try runBash(
        &f.ws,
        arena,
        "{\"command\":\"echo hi; sleep 30\",\"run_in_background\":true}",
        "toolu_03Reap",
    );
    const limited_id = startedId(limited);
    const reaped_id = startedId(reaped);
    try testing.expect(f.ws.waitForNotice(.none));
    const notice = (try f.ws.nextNotice()).?;
    defer testing.allocator.free(notice);
    // The limit's notice, as the golden's req-3 holds it.
    try testing.expectEqualStrings(
        try golden(
            arena,
            "claude-direct-bash-limit",
            "req-3",
            "background time limit",
            "<task-notification>",
            &.{ .{ "<tasks>", tasks_dir }, .{ "<task-2>", limited_id } },
        ),
        notice,
    );
    try testing.expect(f.ws.busy());
    // The turn end reaps: the file ends with the killed line and no notice follows.
    f.ws.reap();
    try testing.expect(!f.ws.busy());
    try testing.expectEqual(null, try f.ws.nextNotice());
    try testing.expect(!f.ws.waitForNotice(.none));
    const file = try arena.print("{s}/{s}.output", .{ tasks_dir, reaped_id });
    try testing.expectEqualStrings(
        "hi\n\n[killed]\n",
        try Dir.cwd().readFileAlloc(testing.io, file, arena, .limited(1 << 10)),
    );
}

test "a foreground Bash command past its timeout moves to the background" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ws.background = true;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tasks_dir = try arena.print("{s}/zeptos/local/tasks", .{f.temp});
    // `claude-direct-bash-moved`'s model call.
    const moved = try runBash(
        &f.ws,
        arena,
        "{\"command\":\"echo start; sleep 5; echo end\",\"timeout\":1000}",
        "toolu_01Move",
    );
    const id = startedId(moved);
    const marker = try arena.print("{s}/zeptos-local-{s}-cwd", .{ f.temp, id });
    const replacements: []const [2][]const u8 = &.{
        .{ "<marker>", marker },
        .{ "<tasks>", tasks_dir },
        .{ "<task>", id },
    };
    // The started text after a move, as the golden's req-1 holds it.
    try testing.expectEqualStrings(
        try golden(
            arena,
            "claude-direct-bash-moved",
            "req-1",
            "moved to the background",
            null,
            replacements,
        ),
        moved,
    );
    try testing.expect(f.ws.waitForNotice(.none));
    const notice = (try f.ws.nextNotice()).?;
    defer testing.allocator.free(notice);
    // The label is the wrapped command, as the golden's req-2 holds it.
    try testing.expectEqualStrings(
        try golden(
            arena,
            "claude-direct-bash-moved",
            "req-2",
            "<task-notification>",
            "<task-notification>",
            replacements,
        ),
        notice,
    );
    // The marker the finished command wrote is deleted (module doc of `tools`).
    try testing.expectError(error.FileNotFound, Dir.cwd().statFile(testing.io, marker, .{}));
}

test "a Bash call from a Code Mode cell runs unwrapped in the workspace root and returns a JSON value" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { input: []const u8, text: []const u8, is_error: bool };
    // A direct call moves the shell, which a nested call neither follows nor moves.
    try f.expect(
        "Bash",
        "{\"command\":\"mkdir -p sub && cd sub\"}",
        "(Bash completed with no output)",
        false,
    );
    const cases = [_]Case{
        // As claude-code-cell's req-1 holds it: stderr apart from stdout, and not an error for
        // a nonzero exit.
        .{
            .input = "{\"command\":\"echo oops >&2; exit 3\"}",
            .text = "{\"stdout\":\"\",\"stderr\":\"oops\\n\",\"exit_code\":3,\"interrupted\":fal" ++
                "se,\"truncated\":false,\"background\":false,\"status\":\"completed\",\"task_id" ++
                "\":null,\"output_file\":null,\"output_bytes\":null,\"message\":null}",
            .is_error = false,
        },
        .{
            .input = "{\"command\":\"pwd; cd /\"}",
            .text = try arena.print(
                "{{\"stdout\":\"{s}\\n\",\"stderr\":\"\",\"exit_code\":0,\"interrupted\":false," ++
                    "\"truncated\":false,\"background\":false,\"status\":\"completed\",\"task_id" ++
                    "\":null,\"output_file\":null,\"output_bytes\":null,\"message\":null}}",
                .{f.dir},
            ),
            .is_error = false,
        },
        // The foreground maximum, said in `message`.
        .{
            .input = "{\"command\":\"echo hi\",\"timeout\":700000}",
            .text = "{\"stdout\":\"hi\\n\",\"stderr\":\"\",\"exit_code\":0,\"interrupted\":false" ++
                ",\"truncated\":false,\"background\":false,\"status\":\"completed\",\"task_id\":" ++
                "null,\"output_file\":null,\"output_bytes\":null,\"message\":\"The call asked " ++
                "for a timeout of 700000 ms, more than the maximum of 600000 ms, so the command " ++
                "had the maximum.\"}",
            .is_error = false,
        },
        // A leading sleep of 25 seconds or more, the number without extra zeros.
        .{
            .input = "{\"command\":\" sleep 030.50 ;; echo hi\"}",
            .text = "Blocked: sleep 30.5 followed by: echo hi. To wait for a command you " ++
                "started, use run_in_background: true. Do not chain shorter sleeps to work " ++
                "around this block.",
            .is_error = true,
        },
        .{
            .input = "{\"command\":\"sleep 25\"}",
            .text = "Blocked: standalone sleep 25. To wait for a command you started, use " ++
                "run_in_background: true. Do not chain shorter sleeps to work around this block.",
            .is_error = true,
        },
        // Under 25 seconds it runs, and a host without background tasks stops it at its timeout
        // with the result in the same JSON.
        .{
            .input = "{\"command\":\"sleep 24.9\",\"timeout\":100}",
            .text = "{\"stdout\":\"Command timed out after " ++
                "0s\",\"stderr\":\"\",\"exit_code\":143,\"interrupted\":false,\"truncated\":fals" ++
                "e,\"background\":false,\"status\":\"completed\",\"task_id\":null,\"output_file" ++
                "\":null,\"output_bytes\":null,\"message\":null}",
            .is_error = false,
        },
    };
    for (cases) |case| {
        const result = try f.ws.run("Bash", case.input, "toolu_01Cell/code-1");
        defer testing.allocator.free(result.text);
        try testing.expectEqualStrings(case.text, result.text);
        try testing.expectEqual(case.is_error, result.is_error);
    }
    // A direct call still runs where the direct shell moved.
    const sub = try f.print("<dir>/sub");
    defer testing.allocator.free(sub);
    try f.expect("Bash", "{\"command\":\"pwd\"}", sub, false);
    // At its timeout a nested call moves to the background even when it starts with `sleep`,
    // with the started text in its JSON.
    f.ws.background = true;
    const tasks_dir = try arena.print("{s}/zeptos/local/tasks", .{f.temp});
    const moved = try runBash(
        &f.ws,
        arena,
        "{\"command\":\"sleep 5; echo end\",\"timeout\":1000}",
        "toolu_01Cell/code-2",
    );
    const id = startedId(moved);
    const replacements: []const [2][]const u8 = &.{ .{ "<tasks>", tasks_dir }, .{ "<task>", id } };
    const started = try golden(
        arena,
        "claude-direct-bash-moved",
        "req-1",
        "moved to the background",
        null,
        replacements,
    );
    var expected: std.ArrayList(u8) = .empty;
    try expected.appendSlice(arena, "{\"stdout\":");
    try expected.appendSlice(
        arena,
        try std.json.Stringify.valueAlloc(arena, try arena.print("{s}\n", .{started}), .{}),
    );
    try expected.print(
        arena,
        ",\"stderr\":\"\",\"exit_code\":null,\"interrupted\":false,\"truncated\":false,\"backgro" ++
            "und\":true,\"status\":\"running\",\"task_id\":\"{s}\",\"output_file\":\"{s}/{s}.out" ++
            "put\",\"output_bytes\":null,\"message\":",
        .{ id, tasks_dir, id },
    );
    try expected.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, started, .{}));
    try expected.append(arena, '}');
    try testing.expectEqualStrings(expected.items, moved);
    try testing.expect(f.ws.waitForNotice(.none));
    const notice = (try f.ws.nextNotice()).?;
    testing.allocator.free(notice);
}

test "TaskStop stops a running background task by task_id or shell_id with no notice" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ws.background = true;
    // The golden's ids: b11111111, then b22222222.
    f.ws.counted_task_ids = true;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tasks_dir = try arena.print("{s}/zeptos/local/tasks", .{f.temp});
    const replacements: []const [2][]const u8 = &.{.{ "<tasks>", tasks_dir }};
    // `claude-direct-taskstop` req-1: `run_in_background` with a timeout over the maximum.
    const started = try runBash(
        &f.ws,
        arena,
        "{\"command\": \"sleep 20\", \"run_in_background\": true, \"timeout\": 9000000}",
        "toolu_01Bg",
    );
    try testing.expectEqualStrings(
        try golden(arena, "claude-direct-taskstop", "req-1", "Command running", null, replacements),
        started,
    );
    // The stop's answer, as the golden's req-2 holds it, with no `is_error`.
    try f.expect(
        "TaskStop",
        "{\"task_id\": \"b11111111\"}",
        try golden(arena, "claude-direct-taskstop", "req-2", "Successfully stopped", null, &.{}),
        false,
    );
    // The stop waited for the task to finish: the file ends with the killed line, and the task
    // has nothing left to report.
    try testing.expectEqualStrings(
        "\n[killed]\n",
        try Dir.cwd().readFileAlloc(
            testing.io,
            try arena.print("{s}/b11111111.output", .{tasks_dir}),
            arena,
            .limited(1 << 10),
        ),
    );
    try testing.expect(!f.ws.busy());
    try testing.expectEqual(null, try f.ws.nextNotice());
    // The answers to the three calls of the golden's req-3, each an error.
    try f.expect(
        "TaskStop",
        "{\"shell_id\": \"b11111111\"}",
        try golden(arena, "claude-direct-taskstop", "req-3", "is not running", null, &.{}),
        true,
    );
    try f.expect(
        "TaskStop",
        "{\"task_id\": \"bnotthere\"}",
        try golden(arena, "claude-direct-taskstop", "req-3", "No task found", null, &.{}),
        true,
    );
    try f.expect(
        "TaskStop",
        "{}",
        try golden(
            arena,
            "claude-direct-taskstop",
            "req-3",
            "Missing required parameter",
            null,
            &.{},
        ),
        true,
    );
    // An input that is not an object, and a wrong type.
    try f.expect("TaskStop", "[]", "task input must be an object", true);
    try f.expect(
        "TaskStop",
        "{\"task_id\": 7}",
        "<tool_use_error>InputValidationError: TaskStop failed due to the following issue:\nThe " ++
            "parameter `task_id` type is expected as `string` but provided as " ++
            "`number`</tool_use_error>",
        true,
    );
    // A task that ended before the stop is not running, and its notice still follows, as the
    // golden's req-4 holds it.
    _ = try runBash(
        &f.ws,
        arena,
        "{\"command\": \"sleep 4\", \"run_in_background\": true}",
        "toolu_06Bg",
    );
    try testing.expect(f.ws.waitForNotice(.none));
    try f.expect(
        "TaskStop",
        "{\"task_id\": \"b22222222\"}",
        "Task b22222222 is not running (status: completed)",
        true,
    );
    const notice = (try f.ws.nextNotice()).?;
    defer testing.allocator.free(notice);
    try testing.expectEqualStrings(
        try golden(
            arena,
            "claude-direct-taskstop",
            "req-4",
            "<task-notification>",
            "<task-notification>",
            replacements,
        ),
        notice,
    );
    try testing.expect(!f.ws.busy());
}

test "a background task quiet at a prompt gets one stall notice, and other quiet output none" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ws.background = true;
    // 45 s is too long for a test, and the threshold is the only clock the watch reads.
    f.ws.stall_silence_ms = 300;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tasks_dir = try arena.print("{s}/zeptos/local/tasks", .{f.temp});

    // What `read -p` prints at a terminal: a question with no line end, then a wait.
    const asking = startedId(
        try runBash(
            &f.ws,
            arena,
            "{\"command\":\"printf 'Installing...\\\\nDo you want to continue? '; sleep " ++
                "2\",\"description\":\"install\",\"run_in_background\":true}",
            "toolu_ask",
        ),
    );
    try testing.expect(f.ws.waitForNotice(.none));
    const stalled = (try f.ws.nextNotice()).?;
    defer testing.allocator.free(stalled);
    // No `<status>` tag, and the tail trimmed at the end.
    try testing.expectEqualStrings(
        try std.mem.replaceOwned(
            u8,
            arena,
            try std.mem.replaceOwned(
                u8,
                arena,
                "<task-notification>\n<task-id><task></task-id>\n<tool-use-id>toolu_ask</tool-us" ++
                    "e-id>\n<output-file><tasks>/<task>.output</output-file>\n<summary>Backgroun" ++
                    "d command \"install\" appears to be waiting for interactive " ++
                    "input</summary>\n</task-notification>\nLast output:\nInstalling...\nDo you " ++
                    "want to continue?\n\nThe command is likely blocked on an interactive " ++
                    "prompt. Stop this task and re-run with piped input (e.g., `echo y | " ++
                    "command`) or a non-interactive flag if one exists.",
                "<tasks>",
                tasks_dir,
            ),
            "<task>",
            asking,
        ),
        stalled,
    );
    // The task stays busy, and its next notice is its completion, not a second stall.
    try testing.expect(f.ws.busy());
    try testing.expect(f.ws.waitForNotice(.none));
    const asked = (try f.ws.nextNotice()).?;
    defer testing.allocator.free(asked);
    try testing.expect(std.mem.indexOf(u8, asked, "<status>completed</status>") != null);
    try testing.expect(
        std.mem.endsWith(
            u8,
            asked,
            "</task-notification>\nOutput:\nInstalling...\nDo you want to continue?",
        ),
    );
    try testing.expect(!f.ws.busy());

    // Output that stays quiet without a prompt reports only its end.
    _ = try runBash(
        &f.ws,
        arena,
        "{\"command\":\"printf 'working'; sleep 1\",\"run_in_background\":true}",
        "toolu_quiet",
    );
    try testing.expect(f.ws.waitForNotice(.none));
    const quiet = (try f.ws.nextNotice()).?;
    defer testing.allocator.free(quiet);
    try testing.expect(std.mem.indexOf(u8, quiet, "<status>completed</status>") != null);
    try testing.expect(std.mem.endsWith(u8, quiet, "</task-notification>\nOutput:\nworking"));
    try testing.expectEqual(null, try f.ws.nextNotice());
}

test "the codex harness cuts exec_command output by bytes for a model it does not know" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ws.codex = true;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input = "{\"cmd\":\"head -c 10001 /dev/zero | tr '\\\\0' 'z'\"}";
    // Output after the four header lines.
    const Output = struct {
        fn of(text: []const u8) []const u8 {
            return text[std.mem.indexOf(u8, text, "\nOutput:\n").? + 9 ..];
        }
    };
    // A model the harness knows has no budget, so 10,001 bytes fit the 10,000-token default.
    f.ws.model = "gpt-6.1-sol";
    const whole = try f.ws.run("exec_command", input, "call_1");
    defer testing.allocator.free(whole.text);
    try testing.expectEqualStrings(rep(10_001, 'z'), Output.of(whole.text));
    // Another gets 2,500 tokens, 10,000 bytes, so one byte is cut from the middle and counted
    // as a character (`tool_output_token_budget`, `output_limit`).
    f.ws.model = "llama3.2";
    const cut = try f.ws.run("exec_command", input, "call_2");
    defer testing.allocator.free(cut.text);
    try testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{
        "Warning: truncated output (original token count: 2501)\nTotal output lines: 1\n\n",
        rep(5_000, 'z'),
        "\u{2026}1 chars truncated\u{2026}",
        rep(5_000, 'z'),
    }), Output.of(cut.text));
    try testing.expect(std.mem.indexOf(u8, cut.text, "\nOriginal token count: 2501\n") != null);
}

test "an exec_command heredoc replaces a file in place and refuses a body Bash would expand" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ws.codex = true;
    f.ws.model = "gpt-6.1-sol";
    const setup = try f.ws.run(
        "exec_command",
        "{\"cmd\":\"printf old > run.sh && chmod 755 run.sh\"}",
        "call_1",
    );
    defer testing.allocator.free(setup.text);
    // A Delete File then an Add File of one file is a single write, so the file keeps its mode.
    const patch = "{\"cmd\":\"apply_patch <<'PATCH'\\n*** Begin Patch\\n*** Delete File: " ++
        "run.sh\\n*** Add File: ./run.sh\\n+new\\n*** End Patch\\nPATCH\\nls -l run.sh | cut " ++
        "-c1-10; cat run.sh\"}";
    const replaced = try f.ws.run("exec_command", patch, "call_2");
    defer testing.allocator.free(replaced.text);
    try testing.expect(!replaced.is_error);
    try testing.expect(
        std.mem.endsWith(
            u8,
            replaced.text,
            "\nOutput:\nSuccess. Updated the following files:\nM run.sh\n-rwxr-xr-x\nnew\n",
        ),
    );
    // An unquoted delimiter with `$` in the body is refused before the patch or the rest runs.
    const expands = "{\"cmd\":\"apply_patch <<PATCH\\n*** Begin Patch\\n*** Add File: " ++
        "made.txt\\n+$HOME\\n*** End Patch\\nPATCH\\ntouch ran\"}";
    const refused = try f.ws.run("exec_command", expands, "call_3");
    defer testing.allocator.free(refused.text);
    try testing.expect(refused.is_error);
    try testing.expectEqualStrings(
        "apply_patch heredoc may require shell expansion; quote the delimiter or use the " ++
            "apply_patch tool with the intended literal patch",
        refused.text,
    );
    const left = try f.ws.run("exec_command", "{\"cmd\":\"ls\"}", "call_4");
    defer testing.allocator.free(left.text);
    try testing.expect(std.mem.endsWith(u8, left.text, "\nOutput:\nrun.sh\n"));
}

test "apply_patch takes the patch as a string or as an object whose one key is input" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ws.codex = true;
    f.ws.model = "gpt-6.1-sol";
    // A string, and an object of `input` alone.
    const forms = [_][2][]const u8{
        .{
            "\"*** Begin Patch\\n*** Add File: a.txt\\n+a\\n*** End Patch\"",
            "Success. Updated the following files:\nA a.txt\n",
        },
        .{
            "{\"input\":\"*** Begin Patch\\n*** Add File: b.txt\\n+b\\n*** End Patch\"}",
            "Success. Updated the following files:\nA b.txt\n",
        },
    };
    for (forms) |form| {
        const done = try f.ws.run("apply_patch", form[0], "call_1");
        defer testing.allocator.free(done.text);
        try testing.expect(!done.is_error);
        try testing.expectEqualStrings(form[1], done.text);
    }
    // `patch`, which only a function apply_patch reads, `input` beside another key, an `input`
    // that is not a string, and an array are refused, and none writes a file.
    for ([_][]const u8{
        "{\"patch\":\"*** Begin Patch\\n*** Add File: c.txt\\n+c\\n*** End Patch\"}",
        "{\"input\":\"*** Begin Patch\\n*** Add File: c.txt\\n+c\\n*** End Patch\",\"other\":1}",
        "{\"input\":3}",
        "[\"*** Begin Patch\\n*** Add File: c.txt\\n+c\\n*** End Patch\"]",
    }) |input| {
        const refused = try f.ws.run("apply_patch", input, "call_2");
        defer testing.allocator.free(refused.text);
        try testing.expect(refused.is_error);
        try testing.expectEqualStrings(
            "nested freeform tool apply_patch requires a string argument or { input }",
            refused.text,
        );
    }
    const left = try f.ws.run("exec_command", "{\"cmd\":\"cat a.txt b.txt; ls\"}", "call_3");
    defer testing.allocator.free(left.text);
    try testing.expect(std.mem.endsWith(u8, left.text, "\nOutput:\na\nb\na.txt\nb.txt\n"));
}
