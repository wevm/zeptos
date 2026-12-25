//! The brain on this machine and its hand in a container, killed mid-call (M7's end-to-end).
//! `zeptos exec --hand` starts `zeptos hand --stdio` in a Debian container with `docker exec -i`, as
//! `evals/harbor/zeptos_external.py` does, and `zeptos-mock` serves
//! `tests/fixtures/zeptos/codex-exec-slow.json`, whose call counts its runs in `runs` and marks its
//! start in `started`. The container runs as this user with the run's directory as its
//! `/work`, so the files and the hand's process are readable and killable from here.
//!
//! - **The hand dies mid-call.** The hand's process is killed with SIGKILL once the call started.
//!   A hand on stdio ends with its pipes, so `zeptos` reads the call's outcome as unknown, sends that
//!   to the model, ends the turn, and exits 0. The call ran once.
//! - **The brain dies mid-call.** `zeptos exec` is killed with SIGKILL once the call started, and
//!   `zeptos exec --resume ID` from a new process attaches a new hand and ends the turn: the model
//!   reads that the host crashed during the call, and the call ran once, though its first hand
//!   kept running it.
//!
//! Usage: container DOCKER ZEPTOS ZEPTOS_MOCK FIXTURES_DIR. It fails, never skips, when Docker cannot
//! run a container.
const std = @import("std");

const image = "debian:stable-slim";

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5) {
        std.debug.print("usage: container DOCKER ZEPTOS ZEPTOS_MOCK FIXTURES_DIR\n", .{});
        std.process.exit(2);
    }
    const cwd = std.Io.Dir.cwd();
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const ctx: Context = .{
        .io = io,
        .arena = arena,
        .environ = init.environ_map,
        .docker = args[1],
        .zeptos = zeptos_buffer[0..try cwd.realPathFile(io, args[2], &zeptos_buffer)],
        .mock = args[3],
        .fixture = try std.fs.path.join(arena, &.{ args[4], "zeptos/codex-exec-slow.json" }),
    };
    var failures: usize = 0;
    inline for (.{
        .{ "the hand dies mid-call", handDies },
        .{ "the brain dies mid-call", brainDies },
    }) |scenario| {
        if (scenario[1](ctx)) |_| {
            std.debug.print("ok   {s}\n", .{scenario[0]});
        } else |err| {
            failures += 1;
            std.debug.print("FAIL {s}: {s}\n", .{ scenario[0], @errorName(err) });
        }
    }
    std.debug.print("container: 2 scenarios, {d} failed\n", .{failures});
    if (failures > 0) std.process.exit(1);
}

const Context = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    environ: *std.process.Environ.Map,
    docker: []const u8,
    zeptos: []const u8,
    mock: []const u8,
    fixture: []const u8,
};

/// One run's directory, container, and `zeptos-mock`, removed by `deinit`.
const Run = struct {
    ctx: Context,
    base: []const u8,
    work: []const u8,
    home: []const u8,
    record: []const u8,
    name: []const u8,
    mock: std.process.Child,
    env: std.process.Environ.Map,

    fn init(ctx: Context) !Run {
        const io = ctx.io;
        const arena = ctx.arena;
        var nonce: [8]u8 = undefined;
        io.random(&nonce);
        const base = try arena.print("/tmp/zeptos-container-{x}", .{nonce});
        const work = try std.fs.path.join(arena, &.{ base, "work" });
        const home = try std.fs.path.join(arena, &.{ base, "home" });
        const record = try std.fs.path.join(arena, &.{ base, "record" });
        for ([_][]const u8{ work, home, record }) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
        const name = try arena.print("zeptos-container-{x}", .{nonce});
        const uid = try arena.print("{s}:{s}", .{ try idOf(ctx, "-u"), try idOf(ctx, "-g") });
        try docker(
            ctx,
            &.{
                "run",
                "-d",
                "--rm",
                "--name",
                name,
                "--user",
                uid,
                "-v",
                try arena.print("{s}:/zeptos:ro", .{ctx.zeptos}),
                "-v",
                try arena.print("{s}:/work", .{work}),
                "-w",
                "/work",
                "--entrypoint",
                "sleep",
                image,
                "infinity",
            },
        );
        errdefer docker(ctx, &.{ "rm", "-f", name }) catch {};

        var mock = try std.process.spawn(
            io,
            .{
                .argv = &.{ ctx.mock, "script", ctx.fixture, "--record", record },
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .inherit,
            },
        );
        errdefer mock.kill(io);
        var buffer: [64]u8 = undefined;
        var reader = mock.stdout.?.reader(io, &buffer);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        const port = std.mem.trimEnd(u8, line["{\"port\":".len..], "}");
        var env = try ctx.environ.clone(arena);
        try env.put("ZEPTOS_OPENAI_BASE_URL", try arena.print("http://127.0.0.1:{s}", .{port}));
        try env.put("ZEPTOS_OPENAI_API_KEY", "sk-container");
        return .{
            .ctx = ctx,
            .base = base,
            .work = work,
            .home = home,
            .record = record,
            .name = name,
            .mock = mock,
            .env = env,
        };
    }

    fn deinit(self: *Run) void {
        const io = self.ctx.io;
        self.mock.stdin.?.close(io);
        self.mock.stdin = null;
        _ = self.mock.wait(io) catch {};
        docker(self.ctx, &.{ "rm", "-f", self.name }) catch {};
        std.Io.Dir.cwd().deleteTree(io, self.base) catch {};
    }

    /// The `--hand` command that starts a hand on stdio in the container.
    fn handCommand(self: *const Run) ![]const u8 {
        return self.ctx.arena.print(
            "{s} exec -i -w /work {s} /zeptos hand --stdio",
            .{ self.ctx.docker, self.name },
        );
    }

    /// `zeptos exec` with `args` in the run's directory, its output piped.
    fn exec(self: *Run, args: []const []const u8) !std.process.Child {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(
            self.ctx.arena,
            &.{
                self.ctx.zeptos,
                "exec",
                "--home",
                self.home,
                "--harness",
                "codex",
                "-m",
                "custom-gpt",
                "--orchestration",
                "direct",
                "--hand",
                try self.handCommand(),
            },
        );
        try argv.appendSlice(self.ctx.arena, args);
        return std.process.spawn(
            self.ctx.io,
            .{
                .argv = argv.items,
                .cwd = .{ .path = self.work },
                .environ_map = &self.env,
                .stdin = .ignore,
                .stdout = .pipe,
                .stderr = .pipe,
            },
        );
    }

    /// Waits up to 60 s for the call to mark its start.
    fn started(self: *const Run) !void {
        const io = self.ctx.io;
        const path = try std.fs.path.join(self.ctx.arena, &.{ self.work, "started" });
        for (0..600) |_| {
            if (std.Io.Dir.cwd().access(io, path, .{})) |_| return else |_| {}
            try io.sleep(.fromMilliseconds(100), .awake);
        }
        return error.CallNeverStarted;
    }

    /// The host pid of the container's hand, from `docker top`.
    fn handPid(self: *const Run) !std.posix.pid_t {
        const result = try std.process.run(
            self.ctx.arena,
            self.ctx.io,
            .{ .argv = &.{ self.ctx.docker, "top", self.name, "-eo", "pid,args" } },
        );
        var lines = std.mem.splitScalar(u8, result.stdout, '\n');
        while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, "hand --stdio") == null) continue;
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            return std.fmt.parseInt(std.posix.pid_t, fields.next() orelse continue, 10);
        }
        return error.NoHand;
    }

    /// Requires the call to have run exactly once.
    fn ranOnce(self: *const Run) !void {
        const runs = try std.Io.Dir.cwd().readFileAlloc(
            self.ctx.io,
            try std.fs.path.join(self.ctx.arena, &.{ self.work, "runs" }),
            self.ctx.arena,
            .limited(1024),
        );
        if (!std.mem.eql(u8, runs, "run\n")) {
            std.debug.print("  runs: {s}\n", .{runs});
            return error.RanTwice;
        }
    }

    /// Requires recorded request `n` to hold `text`.
    fn sent(self: *const Run, n: usize, text: []const u8) !void {
        const body = std.Io.Dir.cwd().readFileAlloc(
            self.ctx.io,
            try self.ctx.arena.print("{s}/req-{d}.json", .{ self.record, n }),
            self.ctx.arena,
            .limited(16 << 20),
        ) catch return error.RequestMissing;
        if (std.mem.indexOf(u8, body, text) == null) {
            const at = std.mem.indexOf(u8, body, "function_call_output") orelse 0;
            std.debug.print(
                "  req-{d}.json lacks {s}: {s}\n",
                .{ n, text, body[at..@min(body.len, at + 300)] },
            );
            return error.RequestLacksText;
        }
    }
};

/// This user's id or group, from `id`, which names them on every POSIX host.
fn idOf(ctx: Context, flag: []const u8) ![]const u8 {
    const result = try std.process.run(ctx.arena, ctx.io, .{ .argv = &.{ "id", flag } });
    return std.mem.trimEnd(u8, result.stdout, "\n");
}

fn docker(ctx: Context, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(ctx.arena, ctx.docker);
    try argv.appendSlice(ctx.arena, args);
    const result = try std.process.run(ctx.arena, ctx.io, .{ .argv = argv.items });
    if (!result.term.success()) {
        std.debug.print("  docker {s}: {s}\n", .{ args[0], result.stderr });
        return error.DockerFailed;
    }
}

/// Reads a child's piped output to its end and waits for it.
fn finish(
    io: std.Io,
    arena: std.mem.Allocator,
    child: *std.process.Child,
) !struct { term: std.process.Child.Term, stdout: []const u8, stderr: []const u8 } {
    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out = child.stdout.?.reader(io, &out_buf);
    var err = child.stderr.?.reader(io, &err_buf);
    const stdout = try out.interface.allocRemaining(arena, .limited(1 << 20));
    const stderr = try err.interface.allocRemaining(arena, .limited(1 << 20));
    return .{ .term = try child.wait(io), .stdout = stdout, .stderr = stderr };
}

fn handDies(ctx: Context) !void {
    var run = try Run.init(ctx);
    defer run.deinit();
    var child = try run.exec(&.{ "--ephemeral", "go" });
    errdefer child.kill(ctx.io);
    try run.started();
    try std.posix.kill(try run.handPid(), .KILL);
    const done = try finish(ctx.io, ctx.arena, &child);
    if (!done.term.success() or !std.mem.eql(u8, done.stdout, "Done.\n")) {
        std.debug.print("  zeptos exec ({any}): {s}{s}\n", .{ done.term, done.stdout, done.stderr });
        return error.ExecFailed;
    }
    try run.sent(1, "its outcome is unknown");
    try run.ranOnce();
}

fn brainDies(ctx: Context) !void {
    var run = try Run.init(ctx);
    defer run.deinit();
    var child = try run.exec(&.{"go"});
    try run.started();
    try std.posix.kill(child.id.?, .KILL);
    _ = try child.wait(ctx.io);

    // The session's journal names it.
    var sessions = try std.Io.Dir.cwd().openDir(
        ctx.io,
        try std.fs.path.join(ctx.arena, &.{ run.home, "sessions" }),
        .{ .iterate = true },
    );
    defer sessions.close(ctx.io);
    var it = sessions.iterate();
    const name = while (try it.next(ctx.io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".journal")) break try ctx.arena.dupe(u8, entry.name);
    } else return error.NoJournal;
    const id = name[0 .. name.len - ".journal".len];

    var resumed = try run.exec(&.{ "-r", id, "next" });
    errdefer resumed.kill(ctx.io);
    const done = try finish(ctx.io, ctx.arena, &resumed);
    if (!done.term.success() or std.mem.indexOf(u8, done.stdout, "Done.") == null) {
        std.debug.print(
            "  zeptos exec --resume ({any}): {s}{s}\n",
            .{ done.term, done.stdout, done.stderr },
        );
        return error.ResumeFailed;
    }
    try run.sent(1, "The host crashed while this tool call ran, so its outcome is unknown.");
    // The first hand still runs the cut call to its end, 30 s after it started. Once no hand is
    // left, the call must have run once.
    for (0..900) |_| {
        _ = run.handPid() catch break;
        try ctx.io.sleep(.fromMilliseconds(100), .awake);
    } else return error.HandNeverEnded;
    try run.ranOnce();
}
