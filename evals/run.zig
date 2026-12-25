//! The eval runner: each case gives `zeptos exec` a prompt in a fresh workspace and grades what the
//! agent did (its first tool, its answer, the files it left), the shape Vercel's agent evals use
//! (https://vercel.com/blog/agent-evals): a task, an environment, and graders on the outcome.
//!
//! eval --zeptos PATH --cases FILE [--mock PATH] [--live --model M --trials N [--yes]]
//!      [--harness NAME] [--orchestration MODE] [--agent example]
//!
//! `--agent example` runs a program from `examples/` at `--zeptos PATH` as `PATH -m MODEL PROMPT`.
//! `--harness` passes `--harness NAME` to `zeptos exec`, so one model runs under each harness for an
//! A/B. A live run reaches the provider the environment names, such as `ZEPTOS_CHAT_BASE_URL`.
//! `--orchestration` passes `--orchestration MODE` to `zeptos exec`. With `code-mode`, the mock
//! replays each case's fixture from `fixtures/code/`, where each reply's tool calls are one
//! `exec` cell that makes the same calls.
//! Every agent is graded from the same text output: the answer on stdout and one `· Tool` line
//! per call on stderr.
//! With `--mock`, each case replays its recorded model answers from `zeptos-mock`, so the run costs
//! nothing and checks the whole pipeline: harness, tools, workspace, and graders. A case marked
//! `"expect": "fail"` is a control whose answers are wrong on purpose, so a grader that passes
//! everything fails the run. With `--live`, the cases go to the real provider: the runner prints
//! the token estimate measured from the mock records and stops unless `--yes` is given.
const std = @import("std");

const Grader = struct {
    /// The first tool the agent called.
    first_tool: ?[]const u8 = null,
    /// A substring of the final answer.
    answer_contains: ?[]const u8 = null,
    /// A workspace file and the text it must hold after the run.
    file: ?[]const u8 = null,
    equals: ?[]const u8 = null,
    /// A command run in the workspace after the agent, and the output it must print. This grades
    /// the outcome, so any correct program passes.
    run: ?[]const []const u8 = null,
    stdout: ?[]const u8 = null,
};

const Case = struct {
    id: []const u8,
    prompt: []const u8,
    /// Files to create in the workspace before the run, path to text.
    files: std.json.ArrayHashMap([]const u8) = .{},
    graders: []const Grader,
    /// The recorded model answers for mock runs, relative to the cases file.
    fixture: []const u8,
    /// `fail` for a control case whose answers are wrong on purpose.
    expect: []const u8 = "pass",
};

const Outcome = struct {
    first_tool: ?[]const u8 = null,
    answer: []const u8 = "",
    completed: bool = false,
};

const Agent = enum { zeptos, example };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    var opt: struct {
        zeptos: ?[]const u8 = null,
        cases: ?[]const u8 = null,
        mock: ?[]const u8 = null,
        live: bool = false,
        yes: bool = false,
        model: []const u8 = "claude-opus-5-5",
        trials: usize = 1,
        agent: Agent = .zeptos,
        harness: ?[]const u8 = null,
        orchestration: ?[]const u8 = null,
    } = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const name = args[i];
        if (std.mem.eql(u8, name, "--live")) {
            opt.live = true;
            continue;
        }
        if (std.mem.eql(u8, name, "--yes")) {
            opt.yes = true;
            continue;
        }
        i += 1;
        if (i >= args.len) return usage();
        const value = args[i];
        if (std.mem.eql(
            u8,
            name,
            "--zeptos",
        )) opt.zeptos = value else if (std.mem.eql(
            u8,
            name,
            "--cases",
        )) opt.cases = value else if (std.mem.eql(
            u8,
            name,
            "--mock",
        )) opt.mock = value else if (std.mem.eql(
            u8,
            name,
            "--model",
        )) opt.model = value else if (std.mem.eql(
            u8,
            name,
            "--trials",
        )) opt.trials = try std.fmt.parseInt(
            usize,
            value,
            10,
        ) else if (std.mem.eql(u8, name, "--agent")) opt.agent = std.meta.stringToEnum(
            Agent,
            value,
        ) orelse return usage() else if (std.mem.eql(
            u8,
            name,
            "--harness",
        )) opt.harness = value else if (std.mem.eql(
            u8,
            name,
            "--orchestration",
        )) opt.orchestration = value else return usage();
    }
    // Each case runs in its own directory, so the zeptos path must not be relative.
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos = zeptos_buffer[0..try std.Io.Dir.cwd().realPathFile(
        io,
        opt.zeptos orelse return usage(),
        &zeptos_buffer,
    )];
    const cases_path = opt.cases orelse return usage();
    if (opt.live == (opt.mock != null)) return usage();
    if (opt.harness != null and opt.agent != .zeptos) return usage();

    const cwd = std.Io.Dir.cwd();
    const cases_dir = std.fs.path.dirname(cases_path) orelse ".";
    const source = try cwd.readFileAlloc(io, cases_path, arena, .limited(1 << 20));
    const cases = try std.json.parseFromSliceLeaky([]const Case, arena, source, .{});

    if (opt.live) {
        // Estimate from the recorded fixtures: every exchange is one model call.
        var calls: usize = 0;
        for (cases) |c| {
            if (!std.mem.eql(u8, c.expect, "pass")) continue;
            const fixture = try cwd.readFileAlloc(
                io,
                try std.fs.path.join(arena, &.{ cases_dir, c.fixture }),
                arena,
                .limited(16 << 20),
            );
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, fixture, .{});
            calls += parsed.array.items.len;
        }
        // The claude harness body is about 13.7 KB of fixed prompt and tools, about 3,500 tokens.
        const tokens = calls * opt.trials * 3_500;
        var live_cases: usize = 0;
        for (cases) |c| live_cases += @intFromBool(std.mem.eql(u8, c.expect, "pass"));
        std.debug.print(
            "eval --live: {d} cases x {d} trials, about {d} model calls and {d} input tokens on " ++
                "{s}\n",
            .{ live_cases, opt.trials, calls * opt.trials, tokens, opt.model },
        );
        if (!opt.yes) {
            std.debug.print("eval --live: stopped before any paid call, pass --yes to run\n", .{});
            std.process.exit(3);
        }
    }

    // The report goes to stderr, which `zig build` prints when a mock run ends, as it runs beside
    // the other checks with stdout dropped.
    var report_buffer: [4096]u8 = undefined;
    var report = std.Io.File.stderr().writerStreaming(io, &report_buffer);
    const out = &report.interface;
    const name = if (opt.agent == .example) std.fs.path.basename(zeptos) else @tagName(opt.agent);
    try out.print(
        "{s}{s}{s} on {s}\n\n| Case | Expect | Passed | First tool per trial | Graders that " ++
            "failed |\n| --- | --- | --- | --- | --- |\n",
        .{
            name,
            if (opt.orchestration != null) " in " else "",
            opt.orchestration orelse "",
            if (opt.live) opt.model else "zeptos-mock",
        },
    );
    var wrong: usize = 0;
    var passed_cases: usize = 0;
    var real_cases: usize = 0;
    for (cases) |c| {
        // A control's wrong answers exist only in its fixture, so a live model cannot replay them.
        if (opt.live and !std.mem.eql(u8, c.expect, "pass")) continue;
        const trials = if (opt.live) opt.trials else 1;
        var passes: usize = 0;
        var notes: std.ArrayList(u8) = .empty;
        var tools: std.ArrayList(u8) = .empty;
        for (0..trials) |_| {
            if (try runCase(
                arena,
                io,
                init.environ_map,
                opt.agent,
                opt.harness,
                opt.orchestration,
                zeptos,
                opt.mock,
                opt.model,
                cases_dir,
                c,
                &notes,
                &tools,
            )) passes += 1;
        }
        const want_pass = std.mem.eql(u8, c.expect, "pass");
        // A real case passes when every trial passed. A control must fail every trial.
        const as_expected = if (want_pass) passes == trials else passes == 0;
        if (!as_expected) wrong += 1;
        if (want_pass) {
            real_cases += 1;
            if (passes == trials) passed_cases += 1;
        }
        try out.print(
            "| {s} | {s} | {d}/{d} | {s} | {s} |\n",
            .{ c.id, c.expect, passes, trials, tools.items, notes.items },
        );
    }
    const controls = if (opt.live) 0 else cases.len - real_cases;
    try out.print(
        "\n{d}/{d} cases passed, {d} controls failed as planted, {d} unexpected\n",
        .{ passed_cases, real_cases, controls, wrong },
    );
    try out.flush();
    if (wrong != 0) std.process.exit(1);
}

fn usage() void {
    std.debug.print(
        "usage: eval --zeptos PATH --cases FILE (--mock PATH | --live [--model M] [--trials N] " ++
            "[--yes]) [--harness NAME] [--orchestration MODE] [--agent example]\n",
        .{},
    );
    std.process.exit(2);
}

/// Runs one trial in a fresh workspace and grades it. `tools` gets the trial's first tool, and
/// `notes` gets each failed grader.
fn runCase(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    agent: Agent,
    harness: ?[]const u8,
    orchestration: ?[]const u8,
    zeptos: []const u8,
    mock: ?[]const u8,
    model: []const u8,
    cases_dir: []const u8,
    c: Case,
    notes: *std.ArrayList(u8),
    tools: *std.ArrayList(u8),
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const work = try arena.print("/tmp/zeptos-eval-{s}-{x}", .{ c.id, nonce });
    try cwd.createDirPath(io, work);
    defer cwd.deleteTree(io, work) catch {};
    var files = c.files.map.iterator();
    while (files.next()) |entry| {
        const path = try std.fs.path.join(arena, &.{ work, entry.key_ptr.* });
        if (std.fs.path.dirname(path)) |d| try cwd.createDirPath(io, d);
        try cwd.writeFile(io, .{ .sub_path = path, .data = entry.value_ptr.* });
    }

    var env = try environ.clone(arena);
    var mock_child: ?std.process.Child = null;
    defer if (mock_child) |*m| {
        m.stdin.?.close(io);
        m.stdin = null;
        _ = m.wait(io) catch {};
    };
    if (mock) |mock_path| {
        const code_mode = if (orchestration) |o| std.mem.eql(u8, o, "code-mode") else false;
        const fixture = if (code_mode)
            try std.fs.path.join(
                arena,
                &.{
                    cases_dir,
                    std.fs.path.dirname(c.fixture) orelse ".",
                    "code",
                    std.fs.path.basename(c.fixture),
                },
            )
        else
            try std.fs.path.join(arena, &.{ cases_dir, c.fixture });
        mock_child = try std.process.spawn(
            io,
            .{
                .argv = &.{ mock_path, "replay", fixture },
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
            },
        );
        var port_buffer: [64]u8 = undefined;
        var port_reader = mock_child.?.stdout.?.reader(io, &port_buffer);
        const line = try port_reader.interface.takeDelimiterExclusive('\n');
        const port = std.mem.trimEnd(u8, line["{\"port\":".len..], "}");
        try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{s}", .{port}));
        try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-eval");
    }
    const argv: []const []const u8 = switch (agent) {
        .zeptos => zeptos: {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(arena, &.{ zeptos, "exec", "--ephemeral" });
            if (harness) |h| try argv.appendSlice(arena, &.{ "--harness", h });
            if (orchestration) |o| try argv.appendSlice(arena, &.{ "--orchestration", o });
            try argv.appendSlice(arena, &.{ "-m", model, c.prompt });
            break :zeptos argv.items;
        },
        .example => &.{ zeptos, "-m", model, c.prompt },
    };
    const result = try std.process.run(arena, io, .{
        .argv = argv,
        .cwd = .{ .path = work },
        .environ_map = &env,
        .stdout_limit = .limited(16 << 20),
        .stderr_limit = .limited(16 << 20),
    });
    const outcome = parseText(result.stdout, result.stderr, result.term.success());
    if (tools.items.len != 0) try tools.appendSlice(arena, ", ");
    try tools.appendSlice(arena, outcome.first_tool orelse "none");

    var all = outcome.completed;
    if (!outcome.completed) try notes.print(
        arena,
        "exit ({s}) ",
        .{std.mem.trim(u8, result.stderr[0..@min(result.stderr.len, 120)], " \n")},
    );
    for (c.graders) |g| {
        const ok, const word = if (g.first_tool) |want|
            .{
                outcome.first_tool != null and std.mem.eql(u8, outcome.first_tool.?, want),
                "first_tool",
            }
        else if (g.answer_contains) |want|
            .{ std.mem.indexOf(u8, outcome.answer, want) != null, "answer" }
        else if (g.file) |path| blk: {
            const text = cwd.readFileAlloc(
                io,
                try std.fs.path.join(arena, &.{ work, path }),
                arena,
                .limited(16 << 20),
            ) catch "";
            break :blk .{ std.mem.eql(u8, text, g.equals orelse ""), "file" };
        } else if (g.run) |command| blk: {
            const ran = try std.process.run(
                arena,
                io,
                .{ .argv = command, .cwd = .{ .path = work } },
            );
            break :blk .{
                ran.term.success() and std.mem.eql(u8, ran.stdout, g.stdout orelse ""),
                "run",
            };
        } else .{ false, "empty grader" };
        all = all and ok;
        if (!ok) try notes.print(arena, "{s} ", .{word});
    }
    return all;
}

/// Reads `exec`'s text output, the same for every agent: the answer is stdout, and each tool call
/// is a `· Tool` line on stderr.
fn parseText(stdout: []const u8, stderr: []const u8, success: bool) Outcome {
    var outcome: Outcome = .{ .answer = stdout, .completed = success };
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        const prefix = "\u{b7} ";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const rest = line[prefix.len..];
        // Detail may follow the tool name.
        outcome.first_tool = rest[0 .. std.mem.indexOfAny(u8, rest, " (") orelse rest.len];
        break;
    }
    return outcome;
}
