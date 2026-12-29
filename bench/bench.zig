//! The benchmark harness: binary size, startup, and one turn against `zeptos-mock`, for zeptos
//! and each oracle given, in interleaved rounds so drift on the host hits every subject alike.
//! Reports the median with a 95% bootstrap interval.
//!
//! bench --zeptos PATH --mock PATH --fixture PATH [--wasm PATH] [--workspace-wasm PATH] [--tree-wasm
//! PATH] [--hand-wasm PATH] [--hand-server-wasm PATH] [--inbox-wasm PATH] [--remote-wasm
//! PATH] [--mcp-wasm PATH] [--claude-code-wasm PATH] [--voice-wasm PATH]
//!       [--zeptos-anthropic PATH] [--zeptos-openai PATH] [--zeptos-chat PATH] [--wasm-anthropic PATH]
//!       [--wasm-openai PATH] [--wasm-chat PATH] [--zeptos-gemini PATH] [--wasm-gemini PATH]
//!       [--fx PATH] [--rounds N] [--budgets bench/budgets.zon]
//!       [--long-fixture PATH --long-steps N]
//!
//! The `-anthropic`, `-openai`, `-chat`, and `-gemini` files are builds that link one protocol
//! family, measured for size only.
//!
//! With `--long-fixture`, a long turn runs too: the fixture's first exchange, a tool call, is sent
//! `N - 1` times with a fresh tool use id each time, then its second exchange ends the turn, so
//! one `zeptos exec` makes N model calls and N - 1 tool calls. Its peak RSS shows whether memory grows
//! with steps.
//!
//! With `--tree-agents N`, one `zeptos exec --max-depth 1` run spawns N agents, 64 per root reply,
//! and each agent submits a result and stops (`treeScript`). It runs once, outside the rounds,
//! and reports its wall time, peak RSS, peak RSS per agent, and the model calls of the root and
//! of all sessions, counted from the mock's recorded requests.
//!
//! With `--codex-fixture`, three more rows run one `exec_command` turn on the codex harness:
//! `codex` runs the call in `zeptos` itself, `hand_cold` starts `zeptos hand --stdio` for each turn
//! through `--hand`, and `hand_warm` dials one `zeptos hand --listen` that serves every round. The
//! difference from `codex` is the cost of a hand: its start and catalog, then the call's round
//! trip.
//!
//! With `--resume-turns N`, a `resume` row runs one more turn of a session that already ran N
//! turns, with `zeptos exec --resume`. The session's journal is built once before the rounds, and
//! each round adds a turn to it. The row's time and peak RSS show whether resuming grows with
//! the session's turns.
//!
//! With `--budgets`, the zeptos rows are checked against the file and a breach exits 1.
const std = @import("std");

const Subject = enum { zeptos, fx };
const Kind = enum { startup, turn, long, codex, hand_cold, hand_warm, @"resume" };

const Row = struct {
    subject: Subject,
    kind: Kind,
    argv: []const []const u8,
    env: ?*std.process.Environ.Map,
    wall_us: std.ArrayList(u64) = .empty,
    rss_kb: std.ArrayList(u64) = .empty,
    failures: usize = 0,
};

pub const Budgets = struct {
    zeptos_bytes: u64,
    wasm_bytes: u64,
    workspace_wasm_bytes: u64,
    tree_wasm_bytes: u64,
    hand_wasm_bytes: u64,
    hand_server_wasm_bytes: u64,
    inbox_wasm_bytes: u64,
    remote_wasm_bytes: u64,
    mcp_wasm_bytes: u64,
    claude_code_wasm_bytes: u64,
    voice_wasm_bytes: u64,
    zeptos_anthropic_bytes: u64,
    zeptos_openai_bytes: u64,
    zeptos_chat_bytes: u64,
    wasm_anthropic_bytes: u64,
    wasm_openai_bytes: u64,
    wasm_chat_bytes: u64,
    zeptos_gemini_bytes: u64,
    wasm_gemini_bytes: u64,
    zeptos_startup_rss_kb: u64,
    zeptos_turn_rss_kb: u64,
    zeptos_long_turn_rss_kb: u64,
    zeptos_hand_warm_turn_ms: u64,
    zeptos_resume_turn_ms: u64,
    zeptos_resume_turn_rss_kb: u64,
};

pub fn main(init: std.process.Init) !void {
    // `run` returns before the exit, so its defers stop the mocks and the listening hand.
    if (try run(init)) std.process.exit(1);
}

/// Measures every row and returns whether a row failed or a budget was breached.
fn run(init: std.process.Init) !bool {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    var opt: struct {
        zeptos: ?[]const u8 = null,
        mock: ?[]const u8 = null,
        fixture: ?[]const u8 = null,
        wasm: ?[]const u8 = null,
        workspace_wasm: ?[]const u8 = null,
        tree_wasm: ?[]const u8 = null,
        hand_wasm: ?[]const u8 = null,
        hand_server_wasm: ?[]const u8 = null,
        inbox_wasm: ?[]const u8 = null,
        remote_wasm: ?[]const u8 = null,
        mcp_wasm: ?[]const u8 = null,
        claude_code_wasm: ?[]const u8 = null,
        voice_wasm: ?[]const u8 = null,
        fx: ?[]const u8 = null,
        rounds: usize = 30,
        budgets: ?[]const u8 = null,
        long_fixture: ?[]const u8 = null,
        codex_fixture: ?[]const u8 = null,
        long_steps: usize = 500,
        tree_agents: usize = 0,
        resume_turns: usize = 0,
        family: [family_files.len]?[]const u8 = @splat(null),
    } = .{};
    var i: usize = 1;
    while (i + 1 < args.len) : (i += 2) {
        const name, const value = .{ args[i], args[i + 1] };
        if (for (family_files, 0..) |file, f| {
            if (std.mem.startsWith(u8, name, "--") and std.mem.eql(u8, name[2..], file[0])) break f;
        } else null) |f| {
            opt.family[f] = value;
            continue;
        }
        if (std.mem.eql(
            u8,
            name,
            "--zeptos",
        )) opt.zeptos = value else if (std.mem.eql(
            u8,
            name,
            "--mock",
        )) opt.mock = value else if (std.mem.eql(
            u8,
            name,
            "--fixture",
        )) opt.fixture = value else if (std.mem.eql(
            u8,
            name,
            "--wasm",
        )) opt.wasm = value else if (std.mem.eql(
            u8,
            name,
            "--workspace-wasm",
        )) opt.workspace_wasm = value else if (std.mem.eql(
            u8,
            name,
            "--tree-wasm",
        )) opt.tree_wasm = value else if (std.mem.eql(
            u8,
            name,
            "--hand-wasm",
        )) opt.hand_wasm = value else if (std.mem.eql(
            u8,
            name,
            "--hand-server-wasm",
        )) opt.hand_server_wasm = value else if (std.mem.eql(
            u8,
            name,
            "--inbox-wasm",
        )) opt.inbox_wasm = value else if (std.mem.eql(
            u8,
            name,
            "--remote-wasm",
        )) opt.remote_wasm = value else if (std.mem.eql(
            u8,
            name,
            "--mcp-wasm",
        )) opt.mcp_wasm = value else if (std.mem.eql(
            u8,
            name,
            "--claude-code-wasm",
        )) opt.claude_code_wasm = value else if (std.mem.eql(
            u8,
            name,
            "--voice-wasm",
        )) opt.voice_wasm = value else if (std.mem.eql(
            u8,
            name,
            "--fx",
        )) opt.fx = value else if (std.mem.eql(
            u8,
            name,
            "--rounds",
        )) opt.rounds = try std.fmt.parseInt(
            usize,
            value,
            10,
        ) else if (std.mem.eql(
            u8,
            name,
            "--budgets",
        )) opt.budgets = value else if (std.mem.eql(
            u8,
            name,
            "--long-fixture",
        )) opt.long_fixture = value else if (std.mem.eql(
            u8,
            name,
            "--codex-fixture",
        )) opt.codex_fixture = value else if (std.mem.eql(
            u8,
            name,
            "--long-steps",
        )) opt.long_steps = try std.fmt.parseInt(
            usize,
            value,
            10,
        ) else if (std.mem.eql(u8, name, "--resume-turns")) opt.resume_turns = try std.fmt.parseInt(
            usize,
            value,
            10,
        ) else if (std.mem.eql(u8, name, "--tree-agents")) opt.tree_agents = try std.fmt.parseInt(
            usize,
            value,
            10,
        ) else {
            std.debug.print("bench: unknown option {s}\n", .{name});
            std.process.exit(2);
        }
    }
    const zeptos = opt.zeptos orelse usage();
    const mock_path = opt.mock orelse usage();
    const fixture = opt.fixture orelse usage();

    // One mock in script mode answers every turn of every subject.
    var mock: Mock = try .start(arena, io, mock_path, fixture);
    defer mock.stop(io);
    const base_url = mock.base_url;

    var rows: std.ArrayList(Row) = .empty;
    var zeptos_env = try init.environ_map.clone(arena);
    try zeptos_env.put("ZEPTOS_ANTHROPIC_BASE_URL", base_url);
    try zeptos_env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-bench");
    const zeptos_env_ptr = try arena.create(std.process.Environ.Map);
    zeptos_env_ptr.* = zeptos_env;
    try rows.append(
        arena,
        .{ .subject = .zeptos, .kind = .startup, .argv = &.{ zeptos, "--version" }, .env = null },
    );
    try rows.append(
        arena,
        .{
            .subject = .zeptos,
            .kind = .turn,
            // The rows run in the repository, whose own rules would move each number as they grow.
            .argv = &.{
                zeptos, "exec", "--ephemeral", "--no-rules", "-m", "claude-haiku-5-5", "ping",
            },
            .env = zeptos_env_ptr,
        },
    );
    if (opt.fx) |fx| try rows.append(
        arena,
        .{ .subject = .fx, .kind = .startup, .argv = &.{ fx, "--version" }, .env = null },
    );
    if (opt.resume_turns > 0) try rows.append(
        arena,
        try resumeRow(arena, io, zeptos, zeptos_env_ptr, opt.resume_turns),
    );
    // The long turn has its own mock, since script mode serves its exchanges in a cycle that one
    // run uses up exactly.
    var long_mock: ?Mock = null;
    defer if (long_mock) |*m| m.stop(io);
    if (opt.long_fixture) |path| {
        const script = try longScript(arena, io, path, opt.long_steps);
        long_mock = try .start(arena, io, mock_path, script);
        const env = try arena.create(std.process.Environ.Map);
        env.* = try init.environ_map.clone(arena);
        try env.put("ZEPTOS_ANTHROPIC_BASE_URL", long_mock.?.base_url);
        try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-bench");
        // The fixture's steps are direct Read calls, which Code Mode refuses at the top level.
        try rows.append(
            arena,
            .{
                .subject = .zeptos,
                .kind = .long,
                .argv = &.{
                    zeptos,
                    "exec",
                    "--orchestration",
                    "direct",
                    "--ephemeral",
                    "--no-rules",
                    "-m",
                    "claude-haiku-5-5",
                    "read LICENSE-MIT until told to stop",
                },
                .env = env,
            },
        );
    }

    // The hand rows share one mock, whose script one turn uses up exactly, and one listening hand.
    var codex_mock: ?Mock = null;
    defer if (codex_mock) |*m| m.stop(io);
    var warm_hand: ?std.process.Child = null;
    defer if (warm_hand) |*h| h.kill(io);
    if (opt.codex_fixture) |path| {
        codex_mock = try .start(arena, io, mock_path, path);
        const env = try arena.create(std.process.Environ.Map);
        env.* = try init.environ_map.clone(arena);
        try env.put("ZEPTOS_OPENAI_BASE_URL", codex_mock.?.base_url);
        try env.put("ZEPTOS_OPENAI_API_KEY", "sk-bench");
        try env.put("ZEPTOS_RUNNER_TOKEN", "t");
        const work = "/tmp/zeptos-bench-hand";
        try std.Io.Dir.cwd().createDirPath(io, work);
        warm_hand = try std.process.spawn(
            io,
            .{
                .argv = &.{
                    zeptos,
                    "hand",
                    "--listen",
                    "127.0.0.1:0",
                    "--name",
                    "h1",
                    "--token",
                    "t",
                    "-C",
                    work,
                },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .pipe,
            },
        );
        var buffer: [512]u8 = undefined;
        var reader = warm_hand.?.stderr.?.reader(io, &buffer);
        // `zeptos hand` names its address on its first line: `hand: listening on ADDRESS ...`.
        const line = try reader.interface.takeDelimiterExclusive('\n');
        const marker = "listening on ";
        const from = (std.mem.indexOf(
            u8,
            line,
            marker,
        ) orelse return error.BadHandOutput) + marker.len;
        const end = std.mem.indexOfScalarPos(u8, line, from, ' ') orelse return error.BadHandOutput;
        const url = try arena.print("ws://{s}", .{line[from..end]});
        const cold = try arena.print("{s} hand --stdio --name h1 -C {s}", .{ zeptos, work });
        const exec: []const []const u8 = &.{
            zeptos,
            "exec",
            "--ephemeral",
            "--no-rules",
            "--harness",
            "codex",
            "-m",
            "gpt-6.1-sol",
        };
        try rows.append(
            arena,
            .{
                .subject = .zeptos,
                .kind = .codex,
                .argv = try std.mem.concat(arena, []const u8, &.{ exec, &.{"say hi"} }),
                .env = env,
            },
        );
        try rows.append(
            arena,
            .{
                .subject = .zeptos,
                .kind = .hand_cold,
                .argv = try std.mem.concat(
                    arena,
                    []const u8,
                    &.{ exec, &.{ "--orchestration", "direct", "--hand", cold, "say hi" } },
                ),
                .env = env,
            },
        );
        try rows.append(
            arena,
            .{
                .subject = .zeptos,
                .kind = .hand_warm,
                .argv = try std.mem.concat(
                    arena,
                    []const u8,
                    &.{
                        exec,
                        &.{ "--orchestration", "direct", "--runner-connect", url, "say hi" },
                    },
                ),
                .env = env,
            },
        );
    }

    // Warm the page cache once, then interleave rounds.
    for (rows.items) |*row| _ = try measure(arena, io, row);
    for (0..opt.rounds) |_| for (rows.items) |*row| {
        const sample = try measure(arena, io, row);
        if (sample) |s| {
            try row.wall_us.append(arena, s.wall_us);
            try row.rss_kb.append(arena, s.rss_kb);
        } else row.failures += 1;
    };

    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout.interface;
    try out.print(
        "| Subject | Measure | Median | 95% interval | Peak RSS median | Failures |\n| --- | " ++
            "--- | --- | --- | --- | --- |\n",
        .{},
    );
    var sizes: [2]?u64 = .{ null, null };
    for ([_]struct { Subject, ?[]const u8 }{ .{ .zeptos, zeptos }, .{ .fx, opt.fx } }) |entry| {
        const path = entry[1] orelse continue;
        const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
        sizes[@backingInt(entry[0])] = stat.size;
        try out.print("| {s} | binary bytes | {d} | | | |\n", .{ @tagName(entry[0]), stat.size });
    }
    var wasm_bytes: ?u64 = null;
    if (opt.wasm) |path| {
        wasm_bytes = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
        try out.print("| zeptos | wasm bytes | {d} | | | |\n", .{wasm_bytes.?});
    }
    var workspace_wasm_bytes: ?u64 = null;
    if (opt.workspace_wasm) |path| {
        workspace_wasm_bytes = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
        try out.print("| zeptos | workspace wasm bytes | {d} | | | |\n", .{workspace_wasm_bytes.?});
    }
    var tree_wasm_bytes: ?u64 = null;
    if (opt.tree_wasm) |path| {
        tree_wasm_bytes = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
        try out.print("| zeptos | tree wasm bytes | {d} | | | |\n", .{tree_wasm_bytes.?});
    }
    var hand_wasm_bytes: ?u64 = null;
    if (opt.hand_wasm) |path| {
        hand_wasm_bytes = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
        try out.print("| zeptos | hand wasm bytes | {d} | | | |\n", .{hand_wasm_bytes.?});
    }
    var hand_server_wasm_bytes: ?u64 = null;
    if (opt.hand_server_wasm) |path| {
        hand_server_wasm_bytes = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
        try out.print("| zeptos | hand server wasm bytes | {d} | | | |\n", .{hand_server_wasm_bytes.?});
    }
    var remote_wasm_bytes: ?u64 = null;
    if (opt.remote_wasm) |path| {
        remote_wasm_bytes = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
        try out.print("| zeptos | remote wasm bytes | {d} | | | |\n", .{remote_wasm_bytes.?});
    }
    var inbox_wasm_bytes: ?u64 = null;
    if (opt.inbox_wasm) |path| {
        inbox_wasm_bytes = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
        try out.print("| zeptos | inbox wasm bytes | {d} | | | |\n", .{inbox_wasm_bytes.?});
    }
    var mcp_wasm_bytes: ?u64 = null;
    if (opt.mcp_wasm) |path| {
        mcp_wasm_bytes = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
        try out.print("| zeptos | mcp wasm bytes | {d} | | | |\n", .{mcp_wasm_bytes.?});
    }
    var claude_code_wasm_bytes: ?u64 = null;
    if (opt.claude_code_wasm) |path| {
        claude_code_wasm_bytes = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
        try out.print(
            "| zeptos | claude code wasm bytes | {d} | | | |\n",
            .{claude_code_wasm_bytes.?},
        );
    }
    var voice_wasm_bytes: ?u64 = null;
    if (opt.voice_wasm) |path| {
        voice_wasm_bytes = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
        try out.print("| zeptos | voice wasm bytes | {d} | | | |\n", .{voice_wasm_bytes.?});
    }
    var family_bytes: [family_files.len]?u64 = @splat(null);
    for (family_files, opt.family, &family_bytes) |file, maybe, *bytes| {
        const path = maybe orelse continue;
        bytes.* = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
        try out.print("| zeptos | {s} bytes | {d} | | | |\n", .{ file[1], bytes.*.? });
    }
    var medians: struct { startup_rss: u64 = 0, turn_rss: u64 = 0, long_rss: ?u64 =
        null,
    hand_warm_ms: ?u64 = null, resume_ms: ?u64 = null, resume_rss: ?u64 = null } = .{};
    var prng: std.Random.DefaultPrng = .init(0x7a65_7074_6f);
    for (rows.items) |*row| {
        const wall = try stats(arena, prng.random(), row.wall_us.items);
        const rss = try stats(arena, prng.random(), row.rss_kb.items);
        try out.print("| {s} | {s} wall | {d:.2} ms | {d:.2} to {d:.2} ms | {d} KB | {d} |\n", .{
            @tagName(row.subject), @tagName(row.kind), us(wall.median),
            us(wall.low),          us(wall.high),      rss.median,
            row.failures,
        });
        if (row.subject == .zeptos) switch (row.kind) {
            .startup => medians.startup_rss = rss.median,
            .turn => medians.turn_rss = rss.median,
            .long => medians.long_rss = rss.median,
            .hand_warm => medians.hand_warm_ms = wall.median / 1000,
            .@"resume" => {
                medians.resume_ms = wall.median / 1000;
                medians.resume_rss = rss.median;
            },
            .codex, .hand_cold => {},
        };
    }
    try out.print("\n{d} rounds, interleaved, after one warm-up run each.\n", .{opt.rounds});
    try out.flush();

    var tree_failed = false;
    if (opt.tree_agents > 0) {
        const agents = opt.tree_agents;
        const script = try treeScript(arena, io, agents);
        const record = try arena.print("/tmp/zeptos-bench-tree-{d}-requests", .{agents});
        std.Io.Dir.cwd().deleteTree(io, record) catch {};
        var tree_mock = try Mock.startRecording(arena, io, mock_path, script, record);
        const env = try arena.create(std.process.Environ.Map);
        env.* = try init.environ_map.clone(arena);
        try env.put("ZEPTOS_ANTHROPIC_BASE_URL", tree_mock.base_url);
        try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-bench");
        const count = try arena.print("{d}", .{agents});
        var row: Row = .{
            .subject = .zeptos,
            .kind = .turn,
            .argv = &.{
                zeptos,
                "exec",
                "--ephemeral",
                "--no-rules",
                "-m",
                "claude-haiku-5-5",
                "--max-depth",
                "1",
                "--max-agents",
                count,
                "Start the agents.",
            },
            .env = env,
        };
        const sample = try measure(arena, io, &row);
        tree_mock.stop(io);
        const calls = try countRequests(arena, io, record);
        if (sample) |s| {
            try out.print(
                "\n| Subject | Tree of {d} agents | Value |\n| --- | --- | --- |\n",
                .{agents},
            );
            try out.print(
                "| zeptos | wall | {d:.2} s |\n| zeptos | peak RSS | {d} KB |\n| zeptos | peak RSS per " ++
                    "agent | {d} KB |\n",
                .{ us(s.wall_us) / 1000.0, s.rss_kb, s.rss_kb / agents },
            );
            try out.print(
                "| zeptos | model calls, root | {d} |\n| zeptos | model calls, all sessions | {d} |\n",
                .{ calls.root, calls.all },
            );
        } else tree_failed = true;
        try out.flush();
    }

    var breached = tree_failed;
    if (tree_failed) std.debug.print("bench: the tree of {d} agents failed\n", .{opt.tree_agents});
    for (rows.items) |row| if (row.failures > 0) {
        std.debug.print(
            "bench: {s} {s} failed {d} times\n",
            .{ @tagName(row.subject), @tagName(row.kind), row.failures },
        );
        breached = true;
    };
    if (opt.budgets) |path| {
        const text = try std.Io.Dir.cwd().readFileAllocOptions(
            io,
            path,
            arena,
            // The budgets file keeps each raise's measurement as a comment, past 64 KiB.
            .limited(1 << 18),
            .of(u8),
            0,
        );
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const budgets = std.zon.parse.fromSlice(
            Budgets,
            .{ .gpa = init.gpa, .arena = arena, .source = text, .diagnostics = &diagnostics },
        ) catch {
            diagnostics.log(path);
            return error.InvalidBudgets;
        };
        const checks = [_]struct { []const u8, ?u64, u64 }{
            .{ "zeptos_bytes", sizes[0], budgets.zeptos_bytes },
            .{ "wasm_bytes", wasm_bytes, budgets.wasm_bytes },
            .{ "workspace_wasm_bytes", workspace_wasm_bytes, budgets.workspace_wasm_bytes },
            .{ "tree_wasm_bytes", tree_wasm_bytes, budgets.tree_wasm_bytes },
            .{ "hand_wasm_bytes", hand_wasm_bytes, budgets.hand_wasm_bytes },
            .{ "hand_server_wasm_bytes", hand_server_wasm_bytes, budgets.hand_server_wasm_bytes },
            .{ "inbox_wasm_bytes", inbox_wasm_bytes, budgets.inbox_wasm_bytes },
            .{ "remote_wasm_bytes", remote_wasm_bytes, budgets.remote_wasm_bytes },
            .{ "mcp_wasm_bytes", mcp_wasm_bytes, budgets.mcp_wasm_bytes },
            .{ "claude_code_wasm_bytes", claude_code_wasm_bytes, budgets.claude_code_wasm_bytes },
            .{ "voice_wasm_bytes", voice_wasm_bytes, budgets.voice_wasm_bytes },
            .{ "zeptos_anthropic_bytes", family_bytes[0], budgets.zeptos_anthropic_bytes },
            .{ "zeptos_openai_bytes", family_bytes[1], budgets.zeptos_openai_bytes },
            .{ "zeptos_chat_bytes", family_bytes[2], budgets.zeptos_chat_bytes },
            .{ "wasm_anthropic_bytes", family_bytes[3], budgets.wasm_anthropic_bytes },
            .{ "wasm_openai_bytes", family_bytes[4], budgets.wasm_openai_bytes },
            .{ "wasm_chat_bytes", family_bytes[5], budgets.wasm_chat_bytes },
            .{ "zeptos_gemini_bytes", family_bytes[6], budgets.zeptos_gemini_bytes },
            .{ "wasm_gemini_bytes", family_bytes[7], budgets.wasm_gemini_bytes },
            .{ "zeptos_startup_rss_kb", medians.startup_rss, budgets.zeptos_startup_rss_kb },
            .{ "zeptos_turn_rss_kb", medians.turn_rss, budgets.zeptos_turn_rss_kb },
            .{ "zeptos_long_turn_rss_kb", medians.long_rss, budgets.zeptos_long_turn_rss_kb },
            .{ "zeptos_hand_warm_turn_ms", medians.hand_warm_ms, budgets.zeptos_hand_warm_turn_ms },
            .{ "zeptos_resume_turn_ms", medians.resume_ms, budgets.zeptos_resume_turn_ms },
            .{ "zeptos_resume_turn_rss_kb", medians.resume_rss, budgets.zeptos_resume_turn_rss_kb },
        };
        for (checks) |check| {
            const value = check[1] orelse continue;
            const ok = value <= check[2];
            std.debug.print(
                "budget {s}: {d} of {d} {s}\n",
                .{ check[0], value, check[2], if (ok) "ok" else "BREACHED" },
            );
            if (!ok) breached = true;
        }
    }
    return breached;
}

/// The single-family builds: option name and row label, in `Budgets` order.
const family_files = [_]struct { []const u8, []const u8 }{
    .{ "zeptos-anthropic", "binary (anthropic only)" },
    .{ "zeptos-openai", "binary (openai only)" },
    .{ "zeptos-chat", "binary (chat only)" },
    .{ "wasm-anthropic", "wasm (anthropic only)" },
    .{ "wasm-openai", "wasm (openai only)" },
    .{ "wasm-chat", "wasm (chat only)" },
    .{ "zeptos-gemini", "binary (gemini only)" },
    .{ "wasm-gemini", "wasm (gemini only)" },
};

/// A `zeptos-mock script` child and the origin it listens on.
const Mock = struct {
    child: std.process.Child,
    base_url: []const u8,

    fn start(arena: std.mem.Allocator, io: std.Io, path: []const u8, script: []const u8) !Mock {
        var child = try std.process.spawn(
            io,
            .{
                .argv = &.{ path, "script", script },
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
            },
        );
        errdefer child.kill(io);
        var buffer: [64]u8 = undefined;
        var reader = child.stdout.?.reader(io, &buffer);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        const port = std.mem.trimEnd(u8, line["{\"port\":".len..], "}");
        return .{ .child = child, .base_url = try arena.print("http://127.0.0.1:{s}", .{port}) };
    }

    /// A mock that also records each request it answers to `dir`.
    fn startRecording(
        arena: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        script: []const u8,
        dir: []const u8,
    ) !Mock {
        var child = try std.process.spawn(
            io,
            .{
                .argv = &.{ path, "script", script, "--record", dir },
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
            },
        );
        errdefer child.kill(io);
        var buffer: [64]u8 = undefined;
        var reader = child.stdout.?.reader(io, &buffer);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        const port = std.mem.trimEnd(u8, line["{\"port\":".len..], "}");
        return .{ .child = child, .base_url = try arena.print("http://127.0.0.1:{s}", .{port}) };
    }

    /// Closes the mock's stdin, which ends it, and waits.
    fn stop(self: *Mock, io: std.Io) void {
        self.child.stdin.?.close(io);
        self.child.stdin = null;
        _ = self.child.wait(io) catch {};
    }
};

/// Writes the long turn's script to `/tmp`: the fixture's first exchange `steps - 1` times, its
/// tool use id `toolu_long_0000` numbered by step, then its second exchange. Returns the path,
/// allocated in `out`. The work happens in its own arena, which is unmapped before return: a
/// forked child keeps its parent's peak RSS through `exec`, so a larger bench would inflate every
/// RSS row.
fn longScript(out: std.mem.Allocator, io: std.Io, fixture: []const u8, steps: usize) ![]const u8 {
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const text = try std.Io.Dir.cwd().readFileAlloc(io, fixture, arena, .limited(1 << 20));
    const exchanges = try std.json.parseFromSliceLeaky([]std.json.Value, arena, text, .{});
    if (exchanges.len != 2 or steps < 1 or steps > 9999) return error.InvalidLongFixture;
    const step = try std.json.Stringify.valueAlloc(arena, exchanges[0], .{});
    if (std.mem.count(u8, step, "toolu_long_0000") != 1) return error.InvalidLongFixture;
    var script: std.Io.Writer.Allocating = .init(arena);
    const w = &script.writer;
    try w.writeByte('[');
    for (0..steps - 1) |n| {
        var id: [15]u8 = undefined;
        _ = try std.fmt.bufPrint(&id, "toolu_long_{d:0>4}", .{n});
        const copy = try std.mem.replaceOwned(u8, arena, step, "toolu_long_0000", &id);
        try w.print("{s},", .{copy});
    }
    try std.json.Stringify.value(exchanges[1], .{}, w);
    try w.writeByte(']');
    const path = try out.print("/tmp/zeptos-bench-long-turn-{d}.json", .{steps});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = script.written() });
    return path;
}

/// The marker of an agent's task prompt, which no root request holds.
const task_marker = "Delegated task:";

/// Writes the tree's script to `/tmp` and returns its path, allocated in `out`. The root's
/// replies spawn the agents 64 at a time, each routed by the last tool use id of the reply
/// before, then it says `Waiting.` and answers each later turn `Noted.`. An agent's first request
/// submits a result and its second ends its turn. The repeated exchanges answer every agent
/// alike (`zeptos-mock` README, script mode).
fn treeScript(out: std.mem.Allocator, io: std.Io, agents: usize) ![]const u8 {
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const per_reply = 64;
    const replies = (agents + per_reply - 1) / per_reply;
    var script: std.Io.Writer.Allocating = .init(arena);
    const w = &script.writer;
    try w.writeByte('[');
    for (0..replies) |r| {
        var events: std.Io.Writer.Allocating = .init(arena);
        try sseStart(&events.writer, r + 1);
        const count = @min(per_reply, agents - r * per_reply);
        for (0..count) |j| {
            const id = try arena.print("toolu_t{d:0>4}_{d:0>2}", .{ r, j });
            try sseTool(
                &events.writer,
                j,
                id,
                "spawn_agent",
                "{\"prompt\":\"Say hello.\"}",
            );
        }
        try sseEnd(&events.writer, "tool_use");
        const when: ?[]const u8 = if (r == 0) null else try arena.print(
            "toolu_t{d:0>4}_",
            .{r - 1},
        );
        const unless = if (r == 0) task_marker else try arena.print("toolu_t{d:0>4}_", .{r});
        try writeExchange(w, events.written(), when, unless, false);
        try w.writeByte(',');
    }
    const last = try arena.print("toolu_t{d:0>4}_", .{replies - 1});
    try writeExchange(w, try sseText(arena, replies + 1, "Waiting."), last, "Waiting.", false);
    try w.writeByte(',');
    try writeExchange(w, try sseText(arena, replies + 2, "Noted."), "Waiting.", null, true);
    try w.writeByte(',');
    var submit: std.Io.Writer.Allocating = .init(arena);
    try sseStart(&submit.writer, replies + 3);
    try sseTool(&submit.writer, 0, "toolu_submit", "submit_result", "{\"output\":\"hello\"}");
    try sseEnd(&submit.writer, "tool_use");
    try writeExchange(w, submit.written(), task_marker, "toolu_submit", true);
    try w.writeByte(',');
    try writeExchange(w, try sseText(arena, replies + 4, "Submitted."), "toolu_submit", null, true);
    try w.writeByte(']');
    const path = try out.print("/tmp/zeptos-bench-tree-{d}.json", .{agents});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = script.written() });
    return path;
}

fn writeExchange(
    w: *std.Io.Writer,
    body: []const u8,
    when: ?[]const u8,
    unless: ?[]const u8,
    repeat: bool,
) !void {
    var s: std.json.Stringify = .{ .writer = w };
    try s.beginObject();
    if (when) |text| {
        try s.objectField("when");
        try s.write(text);
    }
    if (unless) |text| {
        try s.objectField("unless");
        try s.write(text);
    }
    if (repeat) {
        try s.objectField("repeat");
        try s.write(true);
    }
    try s.objectField("request");
    try s.write(.{ .method = "POST", .path = "/v1/messages" });
    try s.objectField("response");
    try s.write(
        .{
            .status = 200,
            .headers = .{ .@"content-type" = "text/event-stream; charset=utf-8" },
            .body = body,
        },
    );
    try s.endObject();
}

fn sseEvent(w: *std.Io.Writer, name: []const u8, data: anytype) !void {
    try w.print("event: {s}\ndata: ", .{name});
    try std.json.Stringify.value(data, .{}, w);
    try w.writeAll("\n\n");
}

fn sseStart(w: *std.Io.Writer, n: usize) !void {
    var id: [24]u8 = undefined;
    const message = .{
        .id = try std.fmt.bufPrint(&id, "msg_bench{d}", .{n}),
        .type = "message",
        .role = "assistant",
        .model = "claude-haiku-5-5",
        .content = &[_]u8{},
        .stop_reason = null,
        .stop_sequence = null,
        .usage = .{ .input_tokens = 30, .output_tokens = 1 },
    };
    try sseEvent(w, "message_start", .{ .type = "message_start", .message = message });
}

fn sseTool(
    w: *std.Io.Writer,
    index: usize,
    id: []const u8,
    name: []const u8,
    input: []const u8,
) !void {
    try sseEvent(
        w,
        "content_block_start",
        .{
            .type = "content_block_start",
            .index = index,
            .content_block = .{ .type = "tool_use", .id = id, .name = name, .input = .{} },
        },
    );
    try sseEvent(
        w,
        "content_block_delta",
        .{
            .type = "content_block_delta",
            .index = index,
            .delta = .{ .type = "input_json_delta", .partial_json = input },
        },
    );
    try sseEvent(w, "content_block_stop", .{ .type = "content_block_stop", .index = index });
}

fn sseEnd(w: *std.Io.Writer, reason: []const u8) !void {
    try sseEvent(
        w,
        "message_delta",
        .{
            .type = "message_delta",
            .delta = .{ .stop_reason = reason, .stop_sequence = null },
            .usage = .{ .output_tokens = 20 },
        },
    );
    try sseEvent(w, "message_stop", .{ .type = "message_stop" });
}

fn sseText(arena: std.mem.Allocator, n: usize, text: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try sseStart(w, n);
    try sseEvent(
        w,
        "content_block_start",
        .{
            .type = "content_block_start",
            .index = 0,
            .content_block = .{ .type = "text", .text = "" },
        },
    );
    try sseEvent(
        w,
        "content_block_delta",
        .{
            .type = "content_block_delta",
            .index = 0,
            .delta = .{ .type = "text_delta", .text = text },
        },
    );
    try sseEvent(w, "content_block_stop", .{ .type = "content_block_stop", .index = 0 });
    try sseEnd(w, "end_turn");
    return out.written();
}

const Calls = struct { root: usize = 0, all: usize = 0 };

/// Counts the requests `zeptos-mock --record` wrote to `dir`, and those without an agent's task.
fn countRequests(arena: std.mem.Allocator, io: std.Io, dir_path: []const u8) !Calls {
    var calls: Calls = .{};
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const bytes = try dir.readFileAlloc(io, entry.name, arena, .limited(64 << 20));
        defer arena.free(bytes);
        calls.all += 1;
        if (std.mem.find(u8, bytes, task_marker) == null) calls.root += 1;
    }
    return calls;
}

fn usage() noreturn {
    std.debug.print(
        "usage: bench --zeptos PATH --mock PATH --fixture PATH [--wasm PATH] [--workspace-wasm " ++
            "PATH] [--tree-wasm PATH] [--hand-wasm PATH] [--hand-server-wasm PATH] " ++
            "[--inbox-wasm PATH] [--remote-wasm PATH] [--mcp-wasm PATH] " ++
            "[--claude-code-wasm PATH] [--voice-wasm PATH] " ++
            "[--zeptos-anthropic PATH] [--zeptos-openai PATH] [--zeptos-chat PATH] [--wasm-anthropic PATH] " ++
            "[--wasm-openai PATH] [--wasm-chat PATH] [--zeptos-gemini PATH] [--wasm-gemini PATH] " ++
            "[--fx PATH] [--rounds N] [--budgets FILE] " ++
            "[--long-fixture PATH --long-steps N] [--codex-fixture PATH] [--tree-agents N]\n",
        .{},
    );
    std.process.exit(2);
}

fn us(value: u64) f64 {
    return @as(f64, @floatFromInt(value)) / 1000.0;
}

const Sample = struct { wall_us: u64, rss_kb: u64 };

/// Builds a session of `turns` turns in its own home, one `zeptos exec` each, and returns the row
/// that resumes it for one more.
fn resumeRow(
    arena: std.mem.Allocator,
    io: std.Io,
    zeptos: []const u8,
    env: *std.process.Environ.Map,
    turns: usize,
) !Row {
    std.debug.assert(turns > 0);
    const home = "/tmp/zeptos-bench-resume";
    std.Io.Dir.cwd().deleteTree(io, home) catch {};
    try std.Io.Dir.cwd().createDirPath(io, home);
    const exec: []const []const u8 = &.{
        zeptos, "exec", "--home", home, "--no-rules", "-m", "claude-haiku-5-5",
    };
    // `zeptos exec` names a new session on stderr: `zeptos: session ID`. The runs read into fixed
    // buffers, since a forked child reports its parent's peak RSS as its own.
    var first = try std.process.spawn(io, .{
        .argv = try std.mem.concat(arena, []const u8, &.{ exec, &.{"ping"} }),
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    var buffer: [256]u8 = undefined;
    var reader = first.stderr.?.reader(io, &buffer);
    const line = try reader.interface.takeDelimiterExclusive('\n');
    const prefix = "zeptos: session ";
    if (!std.mem.startsWith(u8, line, prefix)) return error.NoSession;
    const id = try arena.dupe(u8, line[prefix.len..]);
    if (!(try first.wait(io)).success()) return error.NoSession;
    const again = try std.mem.concat(arena, []const u8, &.{ exec, &.{ "--resume", id, "ping" } });
    for (1..turns) |_| {
        var child = try std.process.spawn(io, .{
            .argv = again,
            .environ_map = env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        if (!(try child.wait(io)).success()) return error.ResumeFailed;
    }
    return .{ .subject = .zeptos, .kind = .@"resume", .argv = again, .env = env };
}

/// Runs the row's command once. Null when it exits unsuccessfully.
fn measure(arena: std.mem.Allocator, io: std.Io, row: *Row) !?Sample {
    const start = std.Io.Timestamp.now(io, .awake);
    var child = try std.process.spawn(io, .{
        .argv = row.argv,
        .environ_map = row.env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .request_resource_usage_statistics = true,
    });
    const term = try child.wait(io);
    const elapsed = start.untilNow(io, .awake);
    _ = arena;
    if (!term.success()) return null;
    const rss_bytes = child.resource_usage_statistics.getMaxRss() orelse 0;
    return .{
        .wall_us = @intCast(@divTrunc(elapsed.toNanoseconds(), 1000)),
        .rss_kb = rss_bytes / 1024,
    };
}

const Stats = struct { median: u64, low: u64, high: u64 };

/// The median and a 95% percentile-bootstrap interval for it, from 1,000 resamples with a fixed
/// seed so a rerun on the same samples prints the same interval.
fn stats(arena: std.mem.Allocator, random: std.Random, samples: []const u64) !Stats {
    if (samples.len == 0) return .{ .median = 0, .low = 0, .high = 0 };
    const sorted = try arena.dupe(u64, samples);
    std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
    const medians = try arena.alloc(u64, 1000);
    const resample = try arena.alloc(u64, samples.len);
    for (medians) |*m| {
        for (resample) |*r| r.* = samples[random.uintLessThan(usize, samples.len)];
        std.mem.sort(u64, resample, {}, std.sort.asc(u64));
        m.* = resample[resample.len / 2];
    }
    std.mem.sort(u64, medians, {}, std.sort.asc(u64));
    return .{ .median = sorted[sorted.len / 2], .low = medians[25], .high = medians[974] };
}
