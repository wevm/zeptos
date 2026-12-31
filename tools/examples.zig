//! Runs each program in `examples/` as a user runs it, against `zeptos-mock` replaying a recorded
//! exchange, and checks what it prints, how it exits, and that the mock refused no request. Each
//! example reads its provider's base URL from `ZEPTOS_<PROVIDER>_BASE_URL`, which points at the mock.
//! A run happens in an empty directory of its own, with `TMPDIR` inside it, so workspace examples
//! leave nothing behind. `PATH` starts with the directory of the `zeptos` this build made, so an
//! example that starts `zeptos hand --stdio` runs it.
//!
//! examples ZEPTOS_MOCK ZEPTOS_SIM ZEPTOS FIXTURES_DIR (NAME PATH)...
const std = @import("std");

const Case = struct {
    example: []const u8,
    args: []const []const u8 = &.{},
    fixture: []const u8,
    /// `replay` answers in file order, `script` routes by request body (`tools/mock/README.md`).
    mode: []const u8 = "replay",
    /// The server is `zeptos-sim`, the same mock with its queue at `/zeptos-sim/queue`, for examples that
    /// script a fault into a run.
    zeptos_sim: bool = false,
    /// The variable that names the mock's origin, and the path after it.
    base_env: []const u8 = "ZEPTOS_ANTHROPIC_BASE_URL",
    base_path: []const u8 = "",
    /// The mock also stands in for OpenAI, at `ZEPTOS_OPENAI_BASE_URL`, after `base_env`'s provider.
    openai: bool = false,
    /// The mock also stands in for the Gemini API, at `ZEPTOS_GEMINI_BASE_URL` with its `/v1beta`.
    gemini: bool = false,
    /// A saved Claude login: written as `claude.json` in a home directory whose path goes first
    /// among the arguments.
    login: ?[]const u8 = null,
    /// A recording in `tests/fixtures/claude-code` that the mock replays as the `claude` program,
    /// named by `ZEPTOS_CLAUDE_CODE`.
    claude: ?[]const u8 = null,
    /// A `zeptos hand` listens beside the example, and its URL takes the place of `{hand}` among
    /// the arguments.
    hand: bool = false,
    stdout: []const u8,
};

const cases = [_]Case{
    .{
        .example = "attachments",
        .fixture = "anthropic/hello.json",
        .stdout = "attached image/png 6b7fa434f92a\nHello from zeptos.\n",
    },
    .{
        .example = "basic",
        .args = &.{"ping"},
        .fixture = "anthropic/hello.json",
        .stdout = "Hello from zeptos.\n",
    },
    .{
        .example = "ping",
        .fixture = "anthropic/hello.json",
        .base_env = "ANTHROPIC_BASE_URL",
        .stdout = "Hello from zeptos.",
    },
    .{
        .example = "providers",
        .args = &.{ "anthropic", "claude-opus-5-5", "ping" },
        .fixture = "anthropic/hello.json",
        .stdout = "Hello from zeptos.\n",
    },
    .{
        .example = "providers",
        .args = &.{ "plain", "claude-opus-5-5", "ping" },
        .fixture = "anthropic/hello.json",
        .stdout = "Hello from zeptos.\n",
    },
    .{
        .example = "providers",
        .args = &.{ "gateway", "claude-opus-5-5", "ping" },
        .fixture = "anthropic/hello.json",
        .base_env = "ZEPTOS_GATEWAY_BASE_URL",
        .stdout = "Hello from zeptos.\n",
    },
    .{
        .example = "providers",
        .args = &.{ "openai", "custom-gpt", "ping" },
        .fixture = "zeptos/codex-ping.json",
        .base_env = "ZEPTOS_OPENAI_BASE_URL",
        .stdout = "pong\n",
    },
    .{
        .example = "providers",
        .args = &.{ "openai", "gpt-6.1-sol", "ping" },
        .fixture = "zeptos/codex-ping.json",
        .base_env = "ZEPTOS_OPENAI_BASE_URL",
        .stdout = "pong\n",
    },
    .{
        .example = "providers",
        .args = &.{ "compatible", "custom-model", "ping" },
        .fixture = "zeptos/generic-ping.json",
        .base_env = "ZEPTOS_COMPATIBLE_BASE_URL",
        .base_path = "/v1",
        .stdout = "pong\n",
    },
    .{
        .example = "providers",
        .args = &.{ "ollama", "qwen2.5:0.5b", "ping" },
        .fixture = "ollama/ping.json",
        .base_env = "ZEPTOS_OLLAMA_BASE_URL",
        .base_path = "/v1",
        .stdout = "pong\n",
    },
    .{
        .example = "vendors",
        .args = &.{ "groq", "openai/gpt-oss-120b", "ping" },
        .fixture = "zeptos/generic-ping.json",
        .base_env = "ZEPTOS_GROQ_BASE_URL",
        .base_path = "/openai/v1",
        .stdout = "pong\n",
    },
    .{
        .example = "vendors",
        .args = &.{ "acme", "acme-large", "ping" },
        .fixture = "zeptos/generic-ping.json",
        .base_env = "ZEPTOS_ACME_BASE_URL",
        .base_path = "/v1",
        .stdout = "pong\n",
    },
    .{
        .example = "providers",
        .args = &.{ "xai", "grok-4.7", "ping" },
        .fixture = "zeptos/grok-ping.json",
        .base_env = "ZEPTOS_XAI_BASE_URL",
        .base_path = "/v1",
        .stdout = "pong\n",
    },
    .{
        .example = "providers",
        .args = &.{ "google", "gemini-3.8-flash", "ping" },
        .fixture = "zeptos/gemini-ping.json",
        .base_env = "ZEPTOS_GOOGLE_BASE_URL",
        .base_path = "/v1beta",
        .stdout = "pong\n",
    },
    .{
        .example = "transport",
        .args = &.{"ping"},
        .fixture = "anthropic/hello.json",
        .stdout = "transport: POST /v1/messages\nHello from zeptos.\n",
    },
    .{
        .example = "claude_code",
        .args = &.{"ping"},
        .fixture = "anthropic/hello.json",
        .claude = "claude-code/example.jsonl",
        .stdout = "Hello from zeptos.\n",
    },
    .{
        .example = "tools",
        .fixture = "anthropic/tool.json",
        .stdout = "weather: Sunny, 21 °C\nIt is sunny in Paris.\n",
    },
    .{
        .example = "hooks",
        .fixture = "anthropic/tool.json",
        .stdout = "tool.call: weather {\"city\":\"Paris\"}\n" ++
            "weather: Sunny, 21 °C, checked by a hook\nIt is sunny in Paris.\n",
    },
    .{
        .example = "mcp",
        .args = &.{ "Echo hi", "{mock}", "mcp", "{fixtures}/mcp/everything-stdio.json" },
        .fixture = "zeptos/mcp-echo.json",
        .stdout = "mcp__everything__echo: [{\"type\":\"text\",\"text\":\"Echo: hi\"}]\nDone.\n",
    },
    .{
        .example = "plugin",
        .fixture = "anthropic/tool.json",
        .stdout = "weather: Sunny, 21 °C\nnotes counted 1 call\nIt is sunny in Paris.\n",
    },
    .{
        .example = "stream",
        .fixture = "anthropic/tool.json",
        .stdout = "input: {\"city\": \ninput: \"Paris\"}\ntext: It is sunny in Paris.\nlogged: 6\n",
    },
    .{
        .example = "event_times",
        .fixture = "anthropic/hello.json",
        .stdout = "answered in under 1 s\n",
    },
    .{
        .example = "background",
        .fixture = "zeptos/bash-background-round.json",
        .stdout = "Bash completed\nBash completed\nDone.\n",
    },
    .{
        .example = "parallel",
        .fixture = "zeptos/bash-parallel.json",
        .stdout = "one\ntwo\nDone.\ntogether: true\n",
    },
    .{
        .example = "cost",
        .fixture = "anthropic/hello.json",
        .stdout = "Hello from zeptos.\n$0.000216\n",
    },
    .{
        .example = "retries",
        .fixture = "anthropic/server-error.json",
        .stdout = "http_server: attempt 2 of 11 in 585 ms\nHello from zeptos.\n",
    },
    .{
        .example = "queue",
        .args = &.{"follow"},
        .fixture = "zeptos/claude-cell-queue-follow.json",
        .stdout = "second: queued\nfirst: First done.\nsecond: Second done.\nsecond: completed\n",
    },
    .{
        .example = "queue",
        .args = &.{"steer"},
        .fixture = "zeptos/claude-cell-queue-steer.json",
        .stdout = "second: queued\nsecond steered into first\nfirst: Done.\nsecond: cancelled, " ++
            "steered\n",
    },
    .{
        .example = "resume",
        .fixture = "zeptos/crash-sleep.json",
        .stdout = "stopped during job\nBash failed: The host crashed while this tool call ran, " ++
            "so its outcome is unknown. Check what it did before you run it again.\njob " ++
            "completed: Done.\n",
    },
    .{
        .example = "yield",
        .fixture = "zeptos/cell-bash-slow.json",
        .stdout = "yielded with job running\njob completed: Done.\n",
    },
    .{
        .example = "sqlite",
        .fixture = "anthropic/two-turns.json",
        .stdout = "Hello from zeptos.\nHello again.\n",
    },
    .{
        .example = "trajectory",
        .fixture = "zeptos/bash-parallel.json",
        .stdout = "{\"schema_version\":\"ATIF-v1.8\",\"session_id\":\"main\",\"agent\":{\"name\"" ++
            ":\"zeptos\",\"version\":\"1.0.0\",\"model_name\":\"claude-opus-5-5\"},\"steps\":" ++
            "[{\"step_id\":1,\"source\":\"user\",\"message\":\"Run both " ++
            "checks\"},{\"step_id\":2,\"source\":\"agent\",\"model_name\":\"claude-opus-5-5\",\"" ++
            "message\":\"\",\"tool_calls\":[{\"tool_call_id\":\"toolu_01One\",\"function_name\":" ++
            "\"Bash\",\"arguments\":{\"command\":\"sleep 0.5; echo " ++
            "one\",\"description\":\"Sleep " ++
            "one\"}},{\"tool_call_id\":\"toolu_02Two\",\"function_name\":\"Bash\",\"arguments\":" ++
            "{\"command\":\"sleep 0.5; echo two\",\"description\":\"Sleep " ++
            "two\"}}],\"observation\":{\"results\":[{\"source_call_id\":\"toolu_01One\",\"conten" ++
            "t\":\"one\",\"extra\":{\"status\":\"completed\"}},{\"source_call_id\":\"toolu_02Two" ++
            "\",\"content\":\"two\",\"extra\":{\"status\":\"completed\"}}]}},{\"step_id\":3,\"so" ++
            "urce\":\"agent\",\"model_name\":\"claude-opus-5-5\",\"message\":\"Done.\"}],\"final" ++
            "_metrics\":{\"total_prompt_tokens\":60,\"total_completion_tokens\":43,\"total_steps" ++
            "\":3}}\n",
    },
    .{
        .example = "effort",
        .fixture = "anthropic/hello.json",
        .stdout = "Hello from zeptos.\n",
    },
    .{
        .example = "rules",
        .fixture = "anthropic/hello.json",
        .stdout = "Hello from zeptos.\n",
    },
    .{
        .example = "structured_output",
        .fixture = "anthropic/structured-output.json",
        .stdout = "{\"city\":\"Paris\",\"population\":2100000}\n",
    },
    .{
        .example = "compact",
        .fixture = "anthropic/compact.json",
        .stdout = "while running: busy\nHello from zeptos.\nafter: compacted\n",
    },
    .{
        .example = "switch",
        .args = &.{"claude-sonnet-5-5"},
        .fixture = "zeptos/claude-cell-queue-follow.json",
        .stdout = "first: claude-opus-5-5: First done.\nsecond: claude-sonnet-5-5: Second done.\n",
    },
    .{
        .example = "agents",
        .fixture = "zeptos/claude-cell-agents.json",
        .mode = "script",
        .stdout = "Waiting.\nDone.\nagent 1 (background, depth 1): completed\n",
    },
    .{
        .example = "plan",
        .args = &.{"ping"},
        .fixture = "anthropic/hello.json",
        .login = "{\"version\":1,\"access_token\":\"access-1\",\"refresh_token\":\"refresh-1\"," ++
            "\"expires_at_ms\":9999999999999,\"account_id\":null}",
        .stdout = "Hello from zeptos.\n",
    },
    .{
        .example = "drives",
        .fixture = "zeptos/cell-agents-drives-bound.json",
        .mode = "script",
        .stdout = "Waiting.\nGot A.\nSerial.\n",
    },
    .{
        .example = "messages",
        .fixture = "zeptos/messages.json",
        .mode = "script",
        .stdout = "Hello from zeptos.\nfirst request: agent-task\nagent 1: Private goodbye.\n" ++
            "denied: no request\nreceiver: Notice received.\n",
    },
    .{
        .example = "labels",
        .fixture = "zeptos/cell-agents-labels.json",
        .mode = "script",
        .stdout = "agent 1: helper\nagent 2: no label\n",
    },
    .{
        .example = "lead_providers",
        .fixture = "zeptos/lead-providers.json",
        .mode = "script",
        .openai = true,
        .stdout = "GPT says hello.\nagent 1: gpt-6.1-sol from openai on codex\n",
    },
    .{
        .example = "mixed_agents",
        .fixture = "zeptos/mixed-agents.json",
        .mode = "script",
        .openai = true,
        .stdout = "The GPT agent says hello.\nagent 1: gpt-6.1-sol from openai on codex\n",
    },
    .{
        .example = "inbox",
        .fixture = "anthropic/hello.json",
        .stdout = "unowned\nHello from zeptos.\n",
    },
    .{
        .example = "shared",
        .fixture = "anthropic/hello.json",
        .stdout = "phone: pending, 1 unconfirmed\nlaptop: ana: ping\n" ++
            "laptop: Hello from zeptos.\nphone: 0 unconfirmed\n",
    },
    .{
        .example = "shared_files",
        .fixture = "anthropic/hello.json",
        .stdout = "70 bytes\nHello from zeptos.\n",
    },
    .{
        .example = "mount",
        .fixture = "anthropic/hello.json",
        .stdout = "ana: ping\nHello from zeptos.\n{\"turns\":1}\n",
    },
    .{
        .example = "shared_agents",
        .fixture = "zeptos/agents-host-message.json",
        .mode = "script",
        .stdout = "claude-sonnet-5-5: Waiting.\nagent 1: Said bye.\n",
    },
    .{
        .example = "stop",
        .fixture = "zeptos/interrupted-claude.json",
        .stdout = "first: cancelled\nsecond: Hello from zeptos.\n",
    },
    .{
        .example = "take_back",
        // Nothing listens on port 9, so the device stays offline.
        .args = &.{"http://127.0.0.1:9"},
        .fixture = "anthropic/hello.json",
        .stdout = "pending, 1 unsent\ncancelled, 0 unsent\n",
    },
    .{
        .example = "voice",
        .fixture = "zeptos/voice-hello.json",
        .openai = true,
        .stdout = "delegated: ping\nspoken under item_1: Hello from zeptos.\nended: " ++
            "close_requested\n",
    },
    .{
        .example = "voice_gemini",
        .fixture = "zeptos/voice-gemini.json",
        .gemini = true,
        .stdout = "token: auth_tokens/fixture\ndelegated: ping\nspoken under call_1: Hello from " ++
            "zeptos.\nended: client_closed\n",
    },
    .{
        .example = "code_mode",
        .fixture = "zeptos/codex-cell-tool.json",
        .mode = "script",
        .base_env = "ZEPTOS_OPENAI_BASE_URL",
        .stdout = "weather Paris\nweather completed\nexec_command completed\nexec completed\nDone.\n",
    },
    .{
        .example = "sandbox",
        .fixture = "zeptos/codex-cell-sandbox.json",
        .base_env = "ZEPTOS_OPENAI_BASE_URL",
        .stdout = "sh.command completed\nexec completed\nDone.\n",
    },
    .{
        .example = "custom_agent",
        .fixture = "zeptos/codex-cell-music.json",
        .mode = "script",
        .base_env = "ZEPTOS_OPENAI_BASE_URL",
        .stdout = "set_tempo 124\nset_tempo completed\nexec completed\nDone.\nvoice: You talk to a player about " ++
            "their song. Delegate every change to the song.\n",
    },
    .{
        .example = "music",
        .fixture = "zeptos/codex-cell-actions.json",
        .mode = "script",
        .base_env = "ZEPTOS_OPENAI_BASE_URL",
        .stdout = "track jack kick\nsidechain jack/kick 0.7\nDone.\n",
    },
    .{
        .example = "sandbox_files",
        .fixture = "zeptos/codex-cell-files.json",
        .mode = "script",
        .base_env = "ZEPTOS_OPENAI_BASE_URL",
        .stdout = "exec completed\nDone.\n",
    },
    .{
        .example = "image",
        .fixture = "zeptos/codex-cell-image.json",
        .mode = "script",
        .base_env = "ZEPTOS_OPENAI_BASE_URL",
        .stdout = "track jack kick\nDone.\n",
    },
    .{
        .example = "hand",
        .fixture = "zeptos/codex-cell-tool.json",
        .mode = "script",
        .base_env = "ZEPTOS_OPENAI_BASE_URL",
        .stdout = "weather Paris\nweather completed\nexec_command completed\nexec completed\nDone.\n",
    },
    .{
        .example = "hand",
        .args = &.{"--switch"},
        .fixture = "zeptos/hand-turns.json",
        .base_env = "ZEPTOS_OPENAI_BASE_URL",
        .stdout = "cloud:\nvisit\nvisit\nlocal:\nvisit\n",
    },
    .{
        .example = "hand",
        .args = &.{ "--url", "{hand}", "say hi" },
        .fixture = "zeptos/codex-exec-echo.json",
        .base_env = "ZEPTOS_OPENAI_BASE_URL",
        .hand = true,
        .stdout = "Done.\n",
    },
    .{
        .example = "hand",
        .args = &.{"--agents"},
        .fixture = "zeptos/cell-agents-drives-bound.json",
        .mode = "script",
        .stdout = "agent 1: 1\nagent 2: 1\nroot: 0\n",
    },
    .{
        .example = "run_on_hand",
        .args = &.{ "Run the tests", ".", "zeptos hand --stdio -C cloud" },
        .fixture = "zeptos/hand-offload-example.json",
        .base_env = "ZEPTOS_OPENAI_BASE_URL",
        .stdout = "exec_command completed\nrun_on_hand completed\nAll 120 tests pass.\n",
    },
    .{
        .example = "local",
        .fixture = "anthropic/hello.json",
        .zeptos_sim = true,
        .base_env = "ZEPTOS_SIM_URL",
        .stdout = "http_rate_limit: attempt 2 of 10\nHello from zeptos.\n",
    },
    .{
        .example = "relatives",
        .fixture = "zeptos/cell-agents-relative.json",
        .mode = "script",
        .stdout = "Waiting.\nHeard.\nagent 0 to agent 2: up 2 down 0\nagent 1 to agent 2: up 1 " ++
            "down 0\nagent 2 to agent 2: up 0 down 0\n",
    },
};

/// The example that needs a Postgres server, which `bindings/ts/src/Store.test.ts` runs instead.
const on_postgres = "server";

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 5 or args.len % 2 == 0) {
        std.debug.print(
            "usage: examples ZEPTOS_MOCK ZEPTOS_SIM ZEPTOS FIXTURES_DIR (NAME PATH)...\n",
            .{},
        );
        std.process.exit(2);
    }
    const mock_path, const zeptos_sim_path, const zeptos_path, const fixtures = .{
        args[1],
        args[2],
        args[3],
        args[4],
    };
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_dir = std.fs.path.dirname(
        zeptos_buffer[0..try std.Io.Dir.cwd().realPathFile(io, zeptos_path, &zeptos_buffer)],
    ).?;
    var programs: std.StringHashMapUnmanaged([]const u8) = .empty;
    var i: usize = 5;
    while (i < args.len) : (i += 2) try programs.put(arena, args[i], args[i + 1]);

    var failures: usize = 0;
    var ran: std.StringHashMapUnmanaged(void) = .empty;
    for (cases) |case| {
        const program = programs.get(case.example) orelse {
            std.debug.print("FAIL {s}: not built\n", .{case.example});
            failures += 1;
            continue;
        };
        try ran.put(arena, case.example, {});
        const ok = run(
            arena,
            io,
            init.environ_map,
            if (case.zeptos_sim) zeptos_sim_path else mock_path,
            zeptos_dir,
            fixtures,
            program,
            case,
        ) catch |err| blk: {
            std.debug.print("  {s}\n", .{@errorName(err)});
            break :blk false;
        };
        std.debug.print(
            "{s} {s} {s}\n",
            .{ if (ok) "ok  " else "FAIL", case.example, case.fixture },
        );
        if (!ok) failures += 1;
    }
    // An example without a case would rot unseen.
    var names = programs.keyIterator();
    while (names.next()) |name| if (!ran.contains(name.*) and
        !std.mem.eql(u8, name.*, on_postgres))
    {
        std.debug.print("FAIL {s}: no case runs it\n", .{name.*});
        failures += 1;
    };
    std.debug.print("examples: {d} runs, {d} failed\n", .{ cases.len, failures });
    if (failures > 0) std.process.exit(1);
}

fn run(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_dir: []const u8,
    fixtures: []const u8,
    program: []const u8,
    case: Case,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-example-{x}", .{nonce});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const temp = try std.fs.path.join(arena, &.{ base, "tmp" });
    try cwd.createDirPath(io, work);
    try cwd.createDirPath(io, temp);
    defer cwd.deleteTree(io, base) catch {};

    const fixture = try std.fs.path.join(arena, &.{ fixtures, case.fixture });
    var mock = try std.process.spawn(
        io,
        .{
            .argv = &.{ mock_path, case.mode, fixture },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        },
    );
    var buffer: [64]u8 = undefined;
    var reader = mock.stdout.?.reader(io, &buffer);
    const line = try reader.interface.takeDelimiterExclusive('\n');
    const port = std.mem.trimEnd(u8, line["{\"port\":".len..], "}");

    var env = try environ.clone(arena);
    // No real key reaches the mock, and each example's key variable holds a stand-in.
    try env.put("ANTHROPIC_API_KEY", "sk-example");
    try env.put("OPENAI_API_KEY", "sk-example");
    try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-example");
    try env.put("ZEPTOS_OPENAI_API_KEY", "sk-example");
    try env.put("GEMINI_API_KEY", "gemini-example");
    try env.put("ZEPTOS_GEMINI_API_KEY", "gemini-example");
    try env.put("ZEPTOS_GOOGLE_API_KEY", "gemini-example");
    try env.put(
        case.base_env,
        try arena.print("http://127.0.0.1:{s}{s}", .{ port, case.base_path }),
    );
    if (case.openai) try env.put(
        "ZEPTOS_OPENAI_BASE_URL",
        try arena.print("http://127.0.0.1:{s}", .{port}),
    );
    if (case.gemini) try env.put(
        "ZEPTOS_GEMINI_BASE_URL",
        try arena.print("http://127.0.0.1:{s}/v1beta", .{port}),
    );
    // Seed 0 pins each retry's jitter, so a printed wait holds.
    try env.put("ZEPTOS_RETRY_SEED", "0");
    try env.put("TMPDIR", temp);
    try env.put(
        "PATH",
        try arena.print("{s}:{s}", .{ zeptos_dir, environ.get("PATH") orelse "/usr/bin:/bin" }),
    );
    if (case.claude) |recording| {
        var recording_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const at = try std.fs.path.join(arena, &.{ fixtures, recording });
        try env.put("ZEPTOS_MOCK_CLAUDE", try arena.dupe(
            u8,
            recording_buffer[0..try cwd.realPathFile(io, at, &recording_buffer)],
        ));
        var claude_buffer: [std.fs.max_path_bytes]u8 = undefined;
        try env.put("ZEPTOS_CLAUDE_CODE", try arena.dupe(
            u8,
            claude_buffer[0..try cwd.realPathFile(io, mock_path, &claude_buffer)],
        ));
    }
    var argv: std.ArrayList([]const u8) = .empty;
    var program_buffer: [std.fs.max_path_bytes]u8 = undefined;
    try argv.append(arena, program_buffer[0..try cwd.realPathFile(io, program, &program_buffer)]);
    if (case.login) |login| {
        const home = try std.fs.path.join(arena, &.{ base, "home" });
        try cwd.createDirPath(io, home);
        try cwd.writeFile(
            io,
            .{ .sub_path = try std.fs.path.join(arena, &.{ home, "claude.json" }), .data = login },
        );
        try argv.append(arena, home);
    }
    // An argument names the mock as `{mock}` and a fixture as `{fixtures}/...`, such as the
    // command of an MCP server the example starts.
    var mock_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const mock_abs = mock_buffer[0..try cwd.realPathFile(io, mock_path, &mock_buffer)];
    var fixtures_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const fixtures_abs = fixtures_buffer[0..try cwd.realPathFile(io, fixtures, &fixtures_buffer)];
    var hand: ?std.process.Child = null;
    defer if (hand) |*h| h.kill(io);
    var hand_url: []const u8 = "";
    if (case.hand) {
        const zeptos = try std.fs.path.join(arena, &.{ zeptos_dir, "zeptos" });
        hand = try std.process.spawn(io, .{
            .argv = &.{ zeptos, "hand", "--listen", "127.0.0.1:0", "--token", "fixture", "-C", work },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .pipe,
        });
        var hand_buffer: [256]u8 = undefined;
        var hand_reader = hand.?.stderr.?.reader(io, &hand_buffer);
        const said = try hand_reader.interface.takeDelimiterExclusive('\n');
        const on = "listening on ";
        const at = std.mem.indexOf(u8, said, on) orelse return error.HandNotListening;
        const address = std.mem.sliceTo(said[at + on.len ..], ' ');
        hand_url = try arena.print("ws://{s}", .{address});
        try env.put("HAND_TOKEN", "fixture");
        try env.put("SANDBOX_TOKEN", "org");
    }
    for (case.args) |arg| {
        const with_hand = try std.mem.replaceOwned(u8, arena, arg, "{hand}", hand_url);
        const with_mock = try std.mem.replaceOwned(u8, arena, with_hand, "{mock}", mock_abs);
        try argv.append(
            arena,
            try std.mem.replaceOwned(u8, arena, with_mock, "{fixtures}", fixtures_abs),
        );
    }
    const result = try std.process.run(
        arena,
        io,
        .{ .argv = argv.items, .cwd = .{ .path = work }, .environ_map = &env },
    );

    mock.stdin.?.close(io);
    mock.stdin = null;
    var log_buffer: [4096]u8 = undefined;
    var log_reader = mock.stderr.?.reader(io, &log_buffer);
    const log = try log_reader.interface.allocRemaining(arena, .limited(1 << 20));
    _ = try mock.wait(io);

    const exited = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    // `zeptos-mock` and zeptos-sim log each refused request as `<name>: request <n>: <reason>`.
    const refused = std.mem.indexOf(u8, log, ": request ") != null;
    if (exited and !refused and std.mem.eql(u8, result.stdout, case.stdout)) return true;
    std.debug.print(
        "  {s} {s} ({any})\n  stdout:\n{s}\n  stderr:\n{s}\n  mock:\n{s}\n",
        .{ case.example, case.fixture, result.term, result.stdout, result.stderr, log },
    );
    return false;
}
