//! `zeptos`, the command-line host. `zeptos exec PROMPT` runs one turn and streams the reply to stdout.
//!
//! A retried model call prints a retry notice on stderr, and its text goes through a replay:
//! text the failed attempt showed is not printed again when the retry repeats it, and a retry that
//! differs follows a separator line, with a notice on stderr. The engine emits the events and the
//! deltas of every attempt, and how a host shows them is its own choice, so only this printer
//! replays.
//!
//! A session is saved unless `--ephemeral` is given: the engine's journal records go to
//! `<home>/sessions/<id>.journal` (`bindings/zig/host/journal.zig`), where home is `--home` or
//! `$HOME/.zeptos`. `zeptos exec --resume ID PROMPT` opens a saved session, starts again a turn a
//! crash cut off, with its text on stderr after `zeptos: resuming interrupted turn <id>`, and then
//! runs PROMPT. A saved session ends with `zeptos: session <id>` on stderr.
//!
//! `--deadline MS` asks the turn to yield once MS ms passed since `zeptos` started: it stops at the
//! safe point the SDKs' yield stops at (`specs/006-journal` J11), `zeptos: yielded <request id>`
//! goes to stderr, and `zeptos` exits 3. `zeptos exec --resume ID` without a prompt continues the
//! open turn, its text on stdout. The TypeScript `deadline` and the Zig SDK's `deadline_ms` take a
//! time, where `--deadline` takes a span, since a command line starts within its host's time limit.
//! SIGTERM asks for the same yield, as a container platform sends it before its kill. The handler
//! resets, so a second SIGTERM ends `zeptos` at once. A run that cannot yield keeps the default
//! action: an ephemeral run or an agent tree.
//!
//! Design choices:
//! - `--resume` needs an id, `exec` has no `--continue`, and `zeptos` has no `resume` command, since
//!   it has no terminal interface to pick or open a session in.
//! - A resumed session keeps no model of its own, so `--model` is not checked against it.
//! - The retry notice, the separator line, and the differing-reply notice name `zeptos`, as every
//!   other line `zeptos` prints does.
//! - `--harness codex` sends OpenAI Responses requests to `ZEPTOS_OPENAI_BASE_URL`, and it is chosen
//!   without the flag when only `ZEPTOS_OPENAI_BASE_URL` of the two base URLs is set. The endpoint's
//!   models are not listed.
//! - `--harness generic` sends Chat Completions requests to `ZEPTOS_CHAT_BASE_URL`, and it is chosen
//!   without the flag when `ZEPTOS_CHAT_BASE_URL` is the only one of the three base URLs set. It
//!   sends Codex CLI's prompt and tools (`src/core/harness/generic`).
//! - `--harness grok` runs a Grok model on xAI's Responses API, as `--provider xai` with it does.
//!   It is chosen only by name, runs direct calls, and offers no hand or background task.
//! - `--harness gemini` sends Gemini Interactions requests, through `--provider google` unless the
//!   flag names another. The prompt and tool are zeptos's own (`src/core/harness/gemini`).
//! - `--provider NAME` routes `--model` through the provider catalog (`bindings/zig/core/catalog.zig`): it
//!   picks the harness, the endpoint, its auth rule, and the provider's base URL and key
//!   variables, and `--harness` picks the endpoint of that harness's protocol instead. A provider
//!   that zeptos never completed a turn on runs after one line on stderr that says so.
//! - Without an Anthropic key, the Claude login saved in `<home>/claude.json`, the login record
//!   of `bindings/zig/host/login.zig`, authorizes the requests, and the engine sends them as Claude Code's
//!   (`plan`). A 401 refreshes it under the file's lock, shared with every other `zeptos`, and the
//!   request goes once more.
//! - Without an OpenAI key, the codex harness takes the ChatGPT login saved in
//!   `<home>/chatgpt.json`, the login record with its `account_id`, and sends to
//!   `ZEPTOS_CHATGPT_BASE_URL`, by default ChatGPT's Codex endpoint, over HTTPS only.
//! - `zeptos login claude|chatgpt`, `zeptos login status`, and `zeptos logout [claude|chatgpt]` sign in,
//!   show, and sign out the saved logins, and take the aliases `anthropic`, `codex`, and
//!   `openai`. A ChatGPT login shows its account, since the login record keeps no email.
//! - `--max-depth N` runs an agent tree (`bindings/zig/host/tree.zig`), and `exec` ends once no agent
//!   runs, each completion a turn.
//! - `exec` runs Code Mode by default for both harnesses. With `--hand` or `--runner-connect`
//!   its cells run beside `zeptos` and their nested calls on the hand. With `--max-depth` every agent
//!   runs Code Mode, each with cells of its own, and reaches the agent tools from its cells.
//!   With a hand too, those cells run beside `zeptos` and every agent's other calls go to the hand.
//!   `--orchestration direct` serves both harnesses.
//! - `--relative-addressing` offers the agent tools' relative forms (`specs/010-tree/README.md`,
//!   D-7).
//! - The replay applies whether or not stdout is a terminal.
const std = @import("std");
const core = @import("core");
const permit = @import("permit.zig");
const providers = @import("providers.zig");
const serve = @import("serve.zig");
const sandbox = @import("sandbox");
const engine = @import("engine");
const host_mod = @import("host");
const build_options = @import("options");
const Net = host_mod.net.Net;
const trajectory_mod = host_mod.trajectory;
const Trajectory = trajectory_mod.Trajectory;

pub const version = "0.0.0";
// Size and memory choices for the shipped binary, measured on 2026-11-18. No alternate signal
// stack: std reserves it as a 256 KiB thread-local that every thread zeroes at start, so each
// thread cost 256 KB of RSS. A stack overflow still ends with SIGSEGV, without the handler's
// message. The simple panic handler prints the message without its
// operands and traps, which the segfault handler reports before it aborts. std's default handler
// adds 31 KB of formatting and stack trace code, and a stripped build prints no trace.
pub const std_options: std.Options = .{ .signal_stack_size = null };
pub const panic = std.debug.simple_panic;

// A signal handler reaches no state but a global, as std's own handlers in `std.debug` do. Only
// `onTerm` writes it, and the drive loop reads it before each operation.
var term_signal: std.atomic.Value(bool) = .init(false);

fn onTerm(_: std.posix.SIG) callconv(.c) void {
    term_signal.store(true, .monotonic);
}

const usage =
    \\usage: zeptos <command>
    \\
    \\  exec [options] PROMPT   run one turn and print the reply
    \\      -m, --model NAME      model id (default claude-opus-5-5)
    \\      --max-tokens N        output token limit (default 32768)
    \\      --effort LEVEL        reasoning effort: none, minimal, low, medium, high, xhigh,
    \\                            or max (default: the harness's for the model)
    \\      --system TEXT         system prompt
    \\      --output-schema FILE  answer with JSON that follows the JSON Schema in FILE,
    \\                            printed on its own line (not plain or generic)
    \\      --mcp-config FILE     offer the tools of the MCP servers FILE names, as
    \\                            {"mcpServers": {name: {command, args, env} or {type: "http", url}}}
    \\      --json                print events as JSON lines instead of text
    \\      --trajectory FILE     also write the session as a Harbor ATIF trajectory to FILE
    \\      --harness NAME        claude (default), plain, codex (OpenAI Responses, needs -m),
    \\                            generic (Chat Completions, needs -m), grok (xAI
    \\                            Responses, needs -m, on --provider xai), or gemini
    \\                            (Interactions on google, needs -m)
    \\      --provider NAME       run -m on the provider NAME of `zeptos providers`, on its
    \\                            harness for the model unless --harness names one
    \\      --permission-mode M   bypass (default) or ask, which asks on the terminal before
    \\                            each call and denies it without a terminal
    \\      --parallel-tools      run a reply's tool calls together, not only its reads
    \\      --no-rules            do not load AGENTS.md, CLAUDE.md, or skills
    \\      --max-depth N         let the model start agents up to N levels deep with
    \\                            the agent tree tools (default 0)
    \\      --max-agents N        the most agents one tree holds, 1 to 100000 (default 255)
    \\      --max-drives N        the most agent sessions that run at once, not counting
    \\                            those blocked in interrupt_agent (default 64)
    \\      --relative-addressing let agents message "parent" and list agents by relation
    \\                            (needs --max-depth)
    \\      --orchestration MODE  code-mode (default) or direct: how the model calls tools.
    \\                            Direct without code mode's reach: --max-depth and the
    \\                            generic, grok, gemini, and plain harnesses
    \\      -r, --resume ID       resume the saved session ID, then run PROMPT. Without
    \\                            PROMPT, continue the session's open turn
    \\      --salvage             with --resume, keep the records before a corrupt one,
    \\                            copying the journal to SESSION.journal.corrupt first,
    \\                            or to SESSION.journal.corrupt.N after an earlier copy
    \\      --deadline MS         stop the turn at its next safe point once MS ms passed,
    \\                            and exit 3. --resume continues it (needs a saved
    \\                            session and no --max-depth).
    \\                            SIGTERM stops it the same way, and a second ends zeptos
    \\      --ephemeral           keep the session in memory only, saving nothing
    \\      --home DIR            directory for saved sessions (default $HOME/.zeptos)
    \\      --runner-connect URL  run the tool calls on the hand listening at ws://HOST:PORT
    \\                            or wss://HOST (any harness but plain), with its token
    \\                            from --runner-token or ZEPTOS_RUNNER_TOKEN
    \\      --runner-header 'NAME: VALUE'
    \\                            send this header to URL, up to 16 times. With an
    \\                            authorization header, the hand's token travels in
    \\                            x-zeptos-hand-token instead
    \\      --runner-ca FILE      for wss://, trust the PEM certificates in FILE in place of
    \\                            the system's
    \\      --hand COMMAND        run the tool calls on the hand COMMAND starts, which speaks
    \\                            on stdin and stdout, such as 'ssh HOST zeptos hand --stdio'
    \\  send [options] SESSION PROMPT
    \\                          send PROMPT to the saved SESSION: queued for the process that
    \\                          runs it, which prints the answer, or run here when none does
    \\      --steer               steer PROMPT into the running turn instead of queueing it
    \\      --agent N             send PROMPT to agent N of the session's tree instead, as the
    \\                            host, which it reads after its turn or with --steer at once;
    \\                            run here, the session needs --max-depth
    \\      --home DIR            as for exec
    \\  hand --listen IP:PORT    serve tool calls from a brain, such as zeptos exec --runner-connect,
    \\                          on loopback, one brain at a time
    \\  hand --stdio             serve tool calls from the brain on stdin and stdout, such as
    \\                          zeptos exec --hand
    \\      --name NAME           the hand's name (default zeptos)
    \\      --token TOKEN         the bearer a brain sends (or ZEPTOS_RUNNER_TOKEN)
    \\      -C DIR                the workspace the tools run in (default .)
    \\      --pricing FILE        charge for operations by the JSON rules in FILE
    \\  serve --listen IP:PORT   keep the sessions that devices share in <home>/store, and run
    \\                          one that no device runs. Prints {"port":N} once it listens
    \\      --token TOKEN         the bearer token of the devices, or ZEPTOS_SERVE_TOKEN
    \\      --home DIR            as for exec
    \\      -C DIR                the brain's workspace (default the current directory)
    \\      --harness NAME        the brain's harness, claude (default) or codex
    \\      -m, --model MODEL     the brain's model
    \\      --orchestration MODE  as for exec
    \\      --no-rules            as for exec
    \\      --max-connections N   the most connections open at once (default: 1024)
    \\      --no-brain            run no session, so one waits for a device that can
    \\  login claude            sign in to a Claude subscription in the browser and save the
    \\                          login in <home>/claude.json
    \\      --manual              paste the code the page shows instead of a local redirect
    \\      --no-browser          print the URL without opening a browser
    \\      --home DIR            as for exec
    \\  login chatgpt           sign in to ChatGPT in the browser, through a redirect to
    \\                          localhost port 1455 or 1457, and save the login in
    \\                          <home>/chatgpt.json (--no-browser and --home as above)
    \\      --device              show a code to enter at auth.openai.com instead, which
    \\                          needs no local port
    \\  login PROVIDER          save the key of a provider of `zeptos providers`, read from one
    \\                          line of stdin, in <home>/keys/PROVIDER
    \\      --key                 save a key for anthropic or openai, which otherwise sign in
    \\  login status            show which logins and keys are saved
    \\  logout [claude|chatgpt] delete a saved login (default claude), revoking a Claude
    \\                          login's refresh token
    \\  logout PROVIDER         delete a provider's saved key (--key for anthropic or openai)
    \\  providers               list the providers --provider takes, how far zeptos has checked
    \\                          each, and the variable of its key. <home>/providers.json adds
    \\                          more, by id, with the fields of Provider.define
    \\  version                 print the version
    \\
    \\environment:
    \\  ZEPTOS_ANTHROPIC_BASE_URL or ANTHROPIC_BASE_URL  default https://api.anthropic.com
    \\  ZEPTOS_ANTHROPIC_API_KEY or ANTHROPIC_API_KEY    without one, the Claude login in
    \\                                                  <home>/claude.json is used when saved
    \\  ZEPTOS_CLAUDE_AUTHORIZE_URL, ZEPTOS_CLAUDE_TOKEN_URL
    \\                                                  the issuer that signs in and refreshes
    \\                                                  that login, http to a loopback address
    \\  ZEPTOS_OPENAI_BASE_URL or OPENAI_BASE_URL        default https://api.openai.com/v1
    \\  ZEPTOS_OPENAI_API_KEY or OPENAI_API_KEY          without one, the codex harness uses the
    \\                                                  ChatGPT login in <home>/chatgpt.json
    \\  ZEPTOS_CHATGPT_BASE_URL                          default
    \\                                                  https://chatgpt.com/backend-api/codex
    \\  ZEPTOS_CHATGPT_AUTHORIZE_URL, ZEPTOS_CHATGPT_TOKEN_URL, ZEPTOS_CHATGPT_DEVICE_URL
    \\                                                  the issuer that signs in and refreshes
    \\                                                  that login, http to a loopback address
    \\  ZEPTOS_CHAT_BASE_URL or OPENAI_BASE_URL          default https://api.openai.com/v1
    \\  ZEPTOS_CHAT_API_KEY or OPENAI_API_KEY            sent as a bearer token when set
    \\  with --provider NAME: ZEPTOS_<NAME>_BASE_URL and ZEPTOS_<NAME>_API_KEY, then the
    \\  vendor's own, which `zeptos providers` names, then the key `zeptos login NAME` saved
    \\  ZEPTOS_CONNECT_TIMEOUT_MS, ZEPTOS_FIRST_BYTE_TIMEOUT_MS, ZEPTOS_STALL_TIMEOUT_MS
    \\                                                  model call deadlines (default 30000,
    \\                                                  600000, 300000)
    \\  ZEPTOS_ATTEMPT_TIMEOUT_MS                        the deadline of one attempt of a model
    \\                                                  call (default 1800000)
    \\  ZEPTOS_MODEL_CALLS                               the most model calls in a turn
    \\                                                  (default 500)
    \\  ZEPTOS_MCP_CALL_TIMEOUT_MS                       the deadline of an MCP tool call
    \\                                                  (default 900000)
    \\  ZEPTOS_RETRY_SEED                                the retry jitter's seed (default random)
    \\  ZC_<NAME>                                        read as ZEPTOS_<NAME> when that is unset
    \\
;

/// Reads each `ZC_<NAME>` variable as `ZEPTOS_<NAME>` when that one is unset. `zc` was this
/// command's name before 0.0.7, so a setup written for it keeps its keys, URLs, and tokens.
fn legacyEnviron(arena: std.mem.Allocator, env: *std.process.Environ.Map) !void {
    var legacy: std.ArrayList([2][]const u8) = .empty;
    var it = env.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (!std.mem.startsWith(u8, name, "ZC_")) continue;
        const renamed = try std.mem.concat(arena, u8, &.{ "ZEPTOS_", name["ZC_".len..] });
        if (!env.contains(renamed)) try legacy.append(arena, .{ renamed, entry.value_ptr.* });
    }
    for (legacy.items) |entry| try env.put(entry[0], entry[1]);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    try legacyEnviron(arena, init.environ_map);
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &stdout_buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};

    const command = if (args.len >= 2) args[1] else "";
    if (std.mem.eql(u8, command, "--version") or std.mem.eql(u8, command, "version")) {
        try out.print("zeptos {s}\n", .{version});
    } else if (std.mem.eql(u8, command, "exec") or std.mem.eql(u8, command, "send")) {
        var yielded = false;
        const ok = try exec(init, out, args[2..], std.mem.eql(u8, command, "send"), &yielded);
        try out.flush();
        // A yielded turn is open, neither completed nor failed, and `--resume` continues it.
        if (yielded) std.process.exit(3);
        if (!ok) std.process.exit(1);
        // The turn's store is closed, so the idle threads need no wake and no join. A Debug build still
        // frees everything, and reports what leaked.
        std.process.cleanExit(init.io);
    } else if (engine.serves(.codex) and std.mem.eql(u8, command, "hand")) {
        const ok = try serveHand(init, out, args[2..]);
        try out.flush();
        if (!ok) std.process.exit(1);
    } else if (serves_store and std.mem.eql(u8, command, "serve")) {
        const ok = try serveStore(init, out, args[2..]);
        try out.flush();
        if (!ok) std.process.exit(1);
    } else if (std.mem.eql(u8, command, "providers")) {
        const options: Options = .{ .home = if (args.len == 4 and
            std.mem.eql(u8, args[2], "--home")) args[3] else null };
        const ok = providers.list(init, homePath(init, options), out) catch |err| switch (err) {
            // The reader closed the pipe, as `head` does once it has its lines.
            error.WriteFailed => std.process.exit(1),
            else => return err,
        };
        out.flush() catch std.process.exit(1);
        if (!ok) std.process.exit(1);
    } else if (std.mem.eql(u8, command, "login") or std.mem.eql(u8, command, "logout")) {
        const ok = try login(init, out, command, args[2..]);
        try out.flush();
        if (!ok) std.process.exit(1);
    } else {
        try out.writeAll(usage);
        try out.flush();
        if (command.len != 0) std.process.exit(2);
    }
}

/// The brain of `zeptos serve` runs the claude or codex harness.
const serves_store = engine.serves(.claude) or engine.serves(.codex);

fn serveStore(init: std.process.Init, out: *std.Io.Writer, args: []const []const u8) !bool {
    const options = serve.Options.parse(args, init.environ_map) orelse {
        try out.writeAll(usage);
        return false;
    };
    const home = homePath(init, .{ .home = options.home }) orelse {
        std.debug.print("zeptos: zeptos serve needs --home or HOME\n", .{});
        return false;
    };
    if (@import("builtin").mode == .debug) return serve.run(init, options, home);
    // Each connection and each session has a thread, far more than there are processors.
    var threaded: std.Io.Threaded = undefined;
    var heap: host_mod.heap.Heap = .init(threaded.io());
    threaded = .init(heap.allocator(), .{
        .argv0 = .init(init.minimal.args),
        .environ = init.minimal.environ,
    });
    defer threaded.deinit();
    var own = init;
    own.gpa = heap.allocator();
    own.io = threaded.io();
    return serve.run(own, options, home);
}

const Options = struct {
    model: ?[]const u8 = null,
    max_tokens: ?u32 = null,
    /// `--effort`: the reasoning effort, one of `effort_levels`, null for the harness's default.
    effort: ?[]const u8 = null,
    system: ?[]const u8 = null,
    /// `--output-schema`: the file that holds the structured output's JSON Schema.
    output_schema: ?[]const u8 = null,
    /// `--mcp-config`: the file that names the MCP servers, in Claude Code's shape.
    mcp_config: ?[]const u8 = null,
    json: bool = false,
    trajectory: ?[]const u8 = null,
    harness: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    permission_mode: ?[]const u8 = null,
    parallel_tools: bool = false,
    /// `--no-rules` clears it: the session reads no `AGENTS.md`, `CLAUDE.md`, or skill.
    rules: bool = true,
    max_depth: u8 = 0,
    max_agents: u32 = 255,
    max_drives: u32 = 64,
    relative_addressing: bool = false,
    /// `--orchestration`: `code-mode` or `direct`, null for the engine's default.
    orchestration: ?[]const u8 = null,
    ephemeral: bool = false,
    @"resume": ?[]const u8 = null,
    /// `--salvage`: a resume keeps the journal's records before a corrupt one.
    salvage: bool = false,
    /// `--deadline`: ms after start, once past which the turn yields.
    deadline: ?u32 = null,
    home: ?[]const u8 = null,
    /// `ws://` URL of a hand that listens, and its bearer, from `--runner-connect` and
    /// `--runner-token`.
    runner_connect: ?[]const u8 = null,
    runner_token: ?[]const u8 = null,
    /// `--runner-header` and `--runner-ca`, for a hand behind a proxy.
    runner_headers: [16]std.http.Header = undefined,
    runner_header_count: u32 = 0,
    runner_ca: ?[]const u8 = null,
    /// A command whose process is a hand on the stdio transport.
    hand: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    /// `zeptos send`: the first argument names the session, and another process may run it.
    send: bool = false,
    steer: bool = false,
    /// `zeptos send --agent N`: the prompt goes to agent N of the session's tree, not to the session.
    agent: ?u32 = null,
};

/// The levels `--effort` takes, as the SDKs' `effort` option does.
const effort_levels = [_][]const u8{ "high", "low", "max", "medium", "minimal", "none", "xhigh" };

fn parseOptions(args: []const []const u8, send: bool) error{InvalidArguments}!Options {
    var options: Options = .{ .send = send };
    // The kernel caps argv at ARG_MAX bytes, far fewer than 2^32 arguments.
    var i: u32 = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const value = struct {
            fn of(list: []const []const u8, at: *u32) error{InvalidArguments}![]const u8 {
                std.debug.assert(at.* < list.len);
                at.* += 1;
                if (at.* >= list.len) return error.InvalidArguments;
                return list[at.*];
            }
        }.of;
        if (std.mem.eql(u8, arg, "-m") or std.mem.eql(u8, arg, "--model")) {
            options.model = try value(args, &i);
        } else if (std.mem.eql(u8, arg, "--max-tokens")) {
            options.max_tokens = std.fmt.parseInt(
                u32,
                try value(args, &i),
                10,
            ) catch return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--effort")) {
            const level = try value(args, &i);
            for (effort_levels) |known| {
                if (std.mem.eql(u8, known, level)) break;
            } else return error.InvalidArguments;
            options.effort = level;
        } else if (std.mem.eql(u8, arg, "--system")) {
            options.system = try value(args, &i);
        } else if (std.mem.eql(u8, arg, "--output-schema")) {
            options.output_schema = try value(args, &i);
        } else if (std.mem.eql(u8, arg, "--mcp-config")) {
            options.mcp_config = try value(args, &i);
        } else if (std.mem.eql(u8, arg, "--json")) {
            options.json = true;
        } else if (std.mem.eql(u8, arg, "--trajectory")) {
            options.trajectory = try value(args, &i);
        } else if (std.mem.eql(u8, arg, "--harness")) {
            options.harness = try value(args, &i);
        } else if (std.mem.eql(u8, arg, "--provider")) {
            options.provider = try value(args, &i);
        } else if (std.mem.eql(u8, arg, "--permission-mode")) {
            options.permission_mode = try value(args, &i);
        } else if (std.mem.eql(u8, arg, "--parallel-tools")) {
            options.parallel_tools = true;
        } else if (std.mem.eql(u8, arg, "--no-rules")) {
            options.rules = false;
        } else if (std.mem.eql(u8, arg, "--max-depth")) {
            options.max_depth = std.fmt.parseInt(
                u8,
                try value(args, &i),
                10,
            ) catch return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--max-agents")) {
            options.max_agents = std.fmt.parseInt(
                u32,
                try value(args, &i),
                10,
            ) catch return error.InvalidArguments;
            if (options.max_agents == 0 or
                options.max_agents > 100_000) return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--max-drives")) {
            options.max_drives = std.fmt.parseInt(
                u32,
                try value(args, &i),
                10,
            ) catch return error.InvalidArguments;
            if (options.max_drives == 0) return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--relative-addressing")) {
            options.relative_addressing = true;
        } else if (std.mem.eql(u8, arg, "--orchestration")) {
            const mode = try value(args, &i);
            if (!std.mem.eql(
                u8,
                mode,
                "code-mode",
            ) and !std.mem.eql(u8, mode, "direct")) return error.InvalidArguments;
            options.orchestration = mode;
        } else if (std.mem.eql(u8, arg, "--ephemeral")) {
            options.ephemeral = true;
        } else if (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--resume")) {
            options.@"resume" = try value(args, &i);
        } else if (!send and std.mem.eql(u8, arg, "--salvage")) {
            options.salvage = true;
        } else if (!send and std.mem.eql(u8, arg, "--deadline")) {
            options.deadline = std.fmt.parseInt(
                u32,
                try value(args, &i),
                10,
            ) catch return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--home")) {
            options.home = try value(args, &i);
        } else if (std.mem.eql(u8, arg, "--runner-connect")) {
            options.runner_connect = try value(args, &i);
        } else if (std.mem.eql(u8, arg, "--hand")) {
            options.hand = try value(args, &i);
        } else if (std.mem.eql(u8, arg, "--runner-token")) {
            options.runner_token = try value(args, &i);
        } else if (std.mem.eql(u8, arg, "--runner-header")) {
            const line = try value(args, &i);
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidArguments;
            if (options.runner_header_count == options.runner_headers.len)
                return error.InvalidArguments;
            options.runner_headers[options.runner_header_count] = .{
                .name = line[0..colon],
                .value = std.mem.trim(u8, line[colon + 1 ..], " "),
            };
            options.runner_header_count += 1;
        } else if (std.mem.eql(u8, arg, "--runner-ca")) {
            options.runner_ca = try value(args, &i);
        } else if (std.mem.eql(u8, arg, "--runner-mode")) {
            // Only `replace` is served: the hand runs every tool call, none run locally.
            if (!std.mem.eql(u8, try value(args, &i), "replace")) return error.InvalidArguments;
        } else if (send and std.mem.eql(u8, arg, "--steer")) {
            options.steer = true;
        } else if (send and std.mem.eql(u8, arg, "--agent")) {
            options.agent = std.fmt.parseInt(
                u32,
                try value(args, &i),
                10,
            ) catch return error.InvalidArguments;
        } else if (send and options.@"resume" == null and !std.mem.startsWith(u8, arg, "-")) {
            options.@"resume" = arg;
        } else if (options.prompt == null and !std.mem.startsWith(u8, arg, "-")) {
            options.prompt = arg;
        } else return error.InvalidArguments;
    }
    // Only `exec --resume` has an open turn to continue without a prompt.
    if (options.prompt == null and (send or options.@"resume" == null)) return error.InvalidArguments;
    // A yield leaves the turn open in the journal, and an agent tree holds state outside it.
    if (options.deadline != null and (options.ephemeral or options.max_depth > 0))
        return error.InvalidArguments;
    if (send and (options.@"resume" == null or options.ephemeral)) return error.InvalidArguments;
    // An ephemeral run saves nothing, so there is nothing to resume.
    if (options.ephemeral and options.@"resume" != null) return error.InvalidArguments;
    if (options.salvage and options.@"resume" == null) return error.InvalidArguments;
    return options;
}

/// The structured output of a `run.completed` event, which the engine writes after its usage, the
/// payload's last member.
fn rawOutput(event: []const u8) ?[]const u8 {
    const tokens = std.mem.indexOf(u8, event, "\"output_tokens\":") orelse return null;
    const end = std.mem.indexOfScalarPos(u8, event, tokens, '}') orelse return null;
    const key = ",\"output\":";
    if (!std.mem.startsWith(
        u8,
        event[end + 1 ..],
        key,
    ) or !std.mem.endsWith(u8, event, "}}")) return null;
    // The key ends in a colon, so the closing braces cannot overlap it.
    std.debug.assert(end + 1 + key.len <= event.len - 2);
    std.debug.assert(event[end] == '}');
    return event[end + 1 + key.len .. event.len - 2];
}

/// The host side of one run: queues the engine's operations and renders its events.
const Host = struct {
    gpa: std.mem.Allocator,
    out: *std.Io.Writer,
    json: bool,
    io: std.Io,
    /// With `--trajectory`, the session's events folded into ATIF steps.
    trajectory: ?*Trajectory = null,
    /// Agent N's trajectory at index N - 1, since the tree numbers agents from 1 in order. Agent
    /// threads fold into them under `out_mutex`.
    agent_trajectories: std.ArrayList(?*Trajectory) = .empty,
    /// With `json`, the agents' threads write their events to `out` too, one line at a time.
    out_mutex: std.Io.Mutex = .init,
    queue: host_mod.drive.Queue,
    failed: ?[]u8 = null,
    completed: bool = false,
    /// Text mode prints a run's structured output on its own line. The codex and grok
    /// harnesses' output is their reply, which already showed.
    print_output: bool = false,
    wrote_text: bool = false,
    /// An assistant message with text ended, so the next text starts a new line. Each assistant
    /// message prints on its own line.
    message_ended: bool = false,
    parse_buffer: []u8,
    /// The model call whose text stdout showed last, and the text its current attempt wrote.
    call: ?u32 = null,
    written: std.ArrayList(u8) = .empty,
    /// After a retry of `call`: the text the failed attempts showed, and how much of it the
    /// retry has repeated so far.
    shown: std.ArrayList(u8) = .empty,
    replaying: bool = false,
    matched: u32 = 0,

    fn sink(self: *Host) engine.Sink {
        return .{ .ctx = self, .op = onOp, .emit = onEmit };
    }

    fn onOp(ctx: ?*anyopaque, header: *const engine.OpHeader, payload: []const u8) void {
        const self: *Host = @ptrCast(@alignCast(ctx.?));
        self.queue.push(header, payload) catch @panic("out of memory");
    }

    /// With `--json`, an agent's event goes out as the agent's engine publishes it, with the
    /// agent's id first, `{"agent":N,...}`. A line without `agent` is the session's own.
    fn onChildEvent(
        ctx: ?*anyopaque,
        agent: u32,
        _: *const [32]u8,
        _: *u32,
        event: []const u8,
    ) bool {
        const self: *Host = @ptrCast(@alignCast(ctx.?));
        // An agent's engine in this process writes each event as one JSON object.
        std.debug.assert(event.len > 1);
        std.debug.assert(event[0] == '{');
        self.out_mutex.lockUncancelable(self.io);
        defer self.out_mutex.unlock(self.io);
        if (self.json) {
            self.out.print("{{\"agent\":{d},{s}\n", .{ agent, event[1..] }) catch {};
            self.out.flush() catch {};
        }
        if (self.trajectory != null) self.foldAgent(
            agent,
            event,
        ) catch |err| std.debug.print(
            "zeptos: cannot fold agent {d}'s event into the trajectory: {s}\n",
            .{ agent, @errorName(err) },
        );
        return true;
    }

    /// Folds an agent's event into its own trajectory, which the root's file embeds.
    fn foldAgent(self: *Host, agent: u32, event: []const u8) !void {
        if (agent == 0) return;
        while (self.agent_trajectories.items.len < agent) try self.agent_trajectories.append(
            self.gpa,
            null,
        );
        std.debug.assert(self.agent_trajectories.items.len >= agent);
        const slot = &self.agent_trajectories.items[agent - 1];
        if (slot.* == null) {
            const t = try self.gpa.create(Trajectory);
            t.* = .init(self.gpa);
            slot.* = t;
        }
        std.debug.assert(slot.* != null);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        try slot.*.?.add(try parseEvent(scratch.allocator(), event));
    }

    fn onEmit(ctx: ?*anyopaque, event: []const u8) void {
        const self: *Host = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(event.len > 0);
        if (comptime engine.serves(.claude) or engine.serves(
            .codex,
        )) if (self.queue.agent) |agent| agent.event(event);
        self.render(
            event,
        ) catch |err| std.debug.print("zeptos: cannot render an event: {s}\n", .{@errorName(err)});
    }

    fn render(self: *Host, event: []const u8) !void {
        // Each line goes out as the engine emits it, so a reader sees the turn as it runs.
        if (self.json) {
            self.out_mutex.lockUncancelable(self.io);
            defer self.out_mutex.unlock(self.io);
            try self.out.writeAll(event);
            try self.out.writeByte('\n');
            try self.out.flush();
        }
        // `core.json.String` and `Uint` fields keep std.json's f128 parser out of the binary.
        const String = core.json.String;
        const Uint = core.json.Uint;
        var fba: std.heap.FixedBufferAllocator = .init(self.parse_buffer);
        // `error` is an object in `run.failed` and a string in `model.attempt.retrying`, so the
        // type decides how the payload reads.
        const kind = eventType(event) orelse
            (try core.json.parse(struct { type: String }, fba.allocator(), event)).type.value;
        if (std.mem.eql(u8, kind, "model.attempt.retrying")) {
            if (self.json) return;
            const Retrying = struct { payload: struct { model_call_index: Uint(
                u32,
            ), attempt: Uint(
                u32,
            ), next_attempt: Uint(
                u32,
            ), max_attempts: Uint(u32), delay_ns: Uint(u64), @"error": String } };
            const p = (try core.json.parse(Retrying, fba.allocator(), event)).payload;
            // A request that never left the machine is no attempt, so its number goes again.
            if (p.next_attempt.value == p.attempt.value) return self.replayAfter(
                p.model_call_index.value,
                "no network, retrying",
                p.delay_ns.value,
                p.@"error".value,
            );
            var failed: [64]u8 = undefined;
            return self.replayAfter(
                p.model_call_index.value,
                try std.fmt.bufPrint(
                    &failed,
                    "model request failed (attempt {d} of {d}), retrying",
                    .{ p.attempt.value, p.max_attempts.value },
                ),
                p.delay_ns.value,
                p.@"error".value,
            );
        }
        // Without a trajectory a delta needs only its text and call, and a message nothing, so a
        // reply's text is decoded once, not again for the fields nothing reads.
        if (self.trajectory == null) {
            if (std.mem.eql(u8, kind, "assistant.delta")) {
                if (plainDelta(event)) |d| return self.delta(d.text, .{ .value = d.call });
                const Delta = struct {
                    payload: struct { text: ?String = null, model_call_index: ?Uint(u32) = null },
                };
                const p = (try core.json.parse(Delta, fba.allocator(), event)).payload;
                return self.delta(stringValue(p.text) orelse "", p.model_call_index);
            }
            if (std.mem.eql(u8, kind, "assistant.message")) return self.messageEnded();
        }
        const parsed = try parseEvent(fba.allocator(), event);
        if (self.trajectory) |t| try t.add(parsed);
        if (std.mem.eql(u8, parsed.type.value, "assistant.delta")) {
            const text = stringValue(parsed.payload.text) orelse "";
            try self.delta(text, parsed.payload.model_call_index);
        } else if (std.mem.eql(u8, parsed.type.value, "assistant.message")) {
            try self.messageEnded();
        } else if (std.mem.eql(u8, parsed.type.value, "tool.call")) {
            // Each call prints `· <Tool>`. It goes to stderr so stdout stays the answer.
            if (!self.json) std.debug.print(
                "· {s}\n",
                .{stringValue(parsed.payload.tool) orelse "tool"},
            );
        } else if (std.mem.eql(u8, parsed.type.value, "run.completed")) {
            self.completed = true;
            if (!self.json and self.print_output) if (rawOutput(event)) |output| {
                if (self.message_ended) try self.out.writeByte('\n');
                try self.out.writeAll(output);
                self.wrote_text = true;
                self.message_ended = false;
            };
        } else if (std.mem.eql(u8, parsed.type.value, "run.failed")) {
            const message = if (parsed.payload.@"error") |e| e.message.value else "failed";
            self.failed = try self.gpa.dupe(u8, message);
        }
    }

    /// Prints a delta's text unless the output is JSON lines.
    fn delta(self: *Host, text: []const u8, index: ?core.json.Uint(u32)) !void {
        if (text.len == 0) return;
        if (!self.json) {
            const call = if (index) |i| i.value else 0;
            if (self.call != call) {
                try self.settle();
                self.call = call;
                self.written.clearRetainingCapacity();
            }
            if (self.message_ended) try self.out.writeByte('\n');
            try self.emitText(text);
            try self.out.flush();
        }
        self.message_ended = false;
        self.wrote_text = true;
        std.debug.assert(self.wrote_text);
    }

    fn messageEnded(self: *Host) !void {
        if (!self.json) try self.settle();
        self.message_ended = self.wrote_text;
        std.debug.assert(self.message_ended == self.wrote_text);
    }

    /// Prints the notice, and when the call's text already showed, starts a replay of the next
    /// attempt against it.
    fn replayAfter(
        self: *Host,
        call: u32,
        notice: []const u8,
        delay_ns: u64,
        message: []const u8,
    ) !void {
        try self.out.flush();
        // The notice, with trailing spaces and colons cut.
        const tenths = delayTenths(delay_ns);
        const line = try self.gpa.print(
            "{s} in {d}.{d}s: {s}",
            .{ notice, tenths / 10, tenths % 10, message },
        );
        defer self.gpa.free(line);
        std.debug.print("zeptos: {s}\n", .{std.mem.trimEnd(u8, line, " :")});
        if (self.call != call) return;
        if (!self.replaying) std.mem.swap(std.ArrayList(u8), &self.shown, &self.written);
        self.written.clearRetainingCapacity();
        self.replaying = self.shown.items.len > 0;
        self.matched = 0;
        std.debug.assert(self.written.items.len == 0);
        if (self.replaying) std.debug.assert(self.shown.items.len > 0);
    }

    /// Writes text, or during a replay compares it with what showed and
    /// writes only what passes it.
    fn emitText(self: *Host, bytes: []const u8) !void {
        std.debug.assert(bytes.len > 0);
        std.debug.assert(self.matched <= self.shown.items.len);
        try self.written.appendSlice(self.gpa, bytes);
        if (!self.replaying) return self.out.writeAll(bytes);
        const rest = self.shown.items[self.matched..];
        const same = std.mem.indexOfDiff(u8, rest, bytes) orelse bytes.len;
        if (same == bytes.len) {
            // A replay compares one attempt's text, which `Limits.reply_bytes`, a `u32`, bounds.
            self.matched += @intCast(same);
            std.debug.assert(self.matched <= self.shown.items.len);
        } else if (same == rest.len) {
            self.replaying = false;
            try self.out.writeAll(bytes[same..]);
        } else try self.diverge();
    }

    /// A reply that ends inside what showed differs from it.
    fn settle(self: *Host) !void {
        if (self.replaying and self.matched < self.shown.items.len) return self.diverge();
        if (self.replaying) std.debug.assert(self.matched == self.shown.items.len);
        self.replaying = false;
    }

    /// Ends a replay that differs: a separator line, the retried reply in full, and a notice.
    fn diverge(self: *Host) !void {
        self.replaying = false;
        if (!std.mem.endsWith(u8, self.shown.items, "\n")) try self.out.writeByte('\n');
        try self.out.writeAll("--- zeptos: retried reply; the partial reply above is discarded ---\n");
        try self.out.writeAll(self.written.items);
        try self.out.flush();
        std.debug.print(
            "zeptos: the retried reply differs from the partial reply above, so it follows a " ++
                "separator line in full\n",
            .{},
        );
    }
};

/// One parse of an event line for both the session's and the agents' events, since each call
/// site of a typed parse adds its own code.
/// An event's `type`, read without a parse, or null. The engine writes `protocol_version`,
/// `request_id`, and `seq` before it (`src/core/events`), and a JSON string holds `"` only
/// escaped, so no string's bytes hold `"type":"` and the first one is the envelope's key.
fn eventType(event: []const u8) ?[]const u8 {
    const key = "\"type\":\"";
    const at = std.mem.indexOf(u8, event, key) orelse return null;
    const start = at + key.len;
    const end = std.mem.indexOfScalarPos(u8, event, start, '"') orelse return null;
    std.debug.assert(end >= start);
    return event[start..end];
}

/// An `assistant.delta` whose text holds no escape, read in place. The engine writes the call
/// index before the text and the text last (`emitText` in `src/engine`), and an escaped text
/// holds no bare quote, so the first `"text":"` after the index is the key. Any other shape
/// returns null, and the event goes through the JSON parser.
fn plainDelta(event: []const u8) ?struct { text: []const u8, call: u32 } {
    const index_key = "\"model_call_index\":";
    const text_key = "\"text\":\"";
    const tail = "\"}}";
    const at = std.mem.indexOf(u8, event, index_key) orelse return null;
    const digits = at + index_key.len;
    var end = digits;
    while (end < event.len and end - digits < 10 and std.ascii.isDigit(event[end])) end += 1;
    const call = std.fmt.parseInt(u32, event[digits..end], 10) catch return null;
    const key = std.mem.indexOfPos(u8, event, end, text_key) orelse return null;
    const start = key + text_key.len;
    if (!std.mem.endsWith(u8, event, tail) or event.len - tail.len < start) return null;
    const text = event[start .. event.len - tail.len];
    if (std.mem.indexOfScalar(u8, text, '\\') != null) return null;
    std.debug.assert(start <= event.len - tail.len);
    return .{ .text = text, .call = call };
}

noinline fn parseEvent(
    gpa: std.mem.Allocator,
    event: []const u8,
) core.json.ParseError!trajectory_mod.Event {
    return core.json.parse(trajectory_mod.Event, gpa, event);
}

/// A retry's delay in tenths of a second, as a one-decimal print of the delay in seconds as f64:
/// the f64 rounded by its exact value, a tie to the even digit. `@mulAdd` keeps the
/// exact sign of `seconds * 10 - x`, which a rounded product could lose.
fn delayTenths(delay_ns: u64) u64 {
    const seconds = @as(
        f64,
        @floatFromInt(delay_ns / std.time.ns_per_s),
    ) + @as(f64, @floatFromInt(delay_ns % std.time.ns_per_s)) / std.time.ns_per_s;
    var k = @floor(seconds * 10);
    while (@mulAdd(f64, seconds, 10, -k) < 0) k -= 1;
    while (@mulAdd(f64, seconds, 10, -(k + 1)) >= 0) k += 1;
    std.debug.assert(k >= 0);
    std.debug.assert(@mulAdd(f64, seconds, 10, -k) >= 0);
    const half = @mulAdd(f64, seconds, 10, -(k + 0.5));
    const up = half > 0 or (half == 0 and @mod(k, 2) == 1);
    return @intFromFloat(if (up) k + 1 else k);
}

/// The text of an optional string field.
fn stringValue(field: ?core.json.String) ?[]const u8 {
    return if (field) |f| f.value else null;
}

/// What a session allocates from. Blood allocates from the system's heap, and a second heap takes
/// 64 KB more on a Mac.
fn sessionAllocator(init: std.process.Init) std.mem.Allocator {
    const builtin = @import("builtin");
    if (builtin.mode == .debug) return init.gpa;
    return if (builtin.os.tag == .macos) std.heap.c_allocator else std.heap.smp_allocator;
}

/// Runs `zeptos exec` or `zeptos send`, and returns whether it completed. Sets `yielded` when the turn
/// stopped at `--deadline`, which is neither.
fn exec(
    init: std.process.Init,
    out: *std.Io.Writer,
    args: []const []const u8,
    send: bool,
    yielded: *bool,
) !bool {
    const gpa = sessionAllocator(init);
    // The deadline counts from the start, before any setup.
    const started_ms = std.Io.Timestamp.now(init.io, .real).toMilliseconds();
    const options = parseOptions(args, send) catch {
        try out.writeAll(usage);
        return false;
    };
    const env = init.environ_map;
    const named_grok = if (options.harness) |h| std.mem.eql(u8, h, "grok") else false;
    if (named_grok and options.model == null) {
        std.debug.print("zeptos: the grok harness needs --model\n", .{});
        return false;
    }
    // The gemini harness has one vendor, so without `--provider` it runs on the catalog's google.
    const asks_gemini = if (options.harness) |h|
        std.mem.eql(u8, h, "gemini")
    else
        !engine.serves(.claude) and !engine.serves(.codex) and !engine.serves(.generic);
    // Only xAI's definition has an endpoint for the grok harness.
    const provider_id: ?[]const u8 = options.provider orelse if (named_grok)
        "xai"
    else if (asks_gemini and options.model != null) "google" else null;
    const routed = if (provider_id) |id| (try providers.route(init, homePath(init, options), id, .{
        .harness = if (asks_gemini) "gemini" else options.harness,
        .model = options.model,
    }) orelse return false) else null;
    const harness: ?[]const u8 = if (routed) |r| r.harness else options.harness orelse
        if (engine.serves(
            .generic,
        ) and env.get(
            "ZEPTOS_CHAT_BASE_URL",
        ) != null and env.get(
            "ZEPTOS_OPENAI_BASE_URL",
        ) == null and env.get("ZEPTOS_ANTHROPIC_BASE_URL") == null)
            "generic"
        else if (engine.serves(
            .codex,
        ) and env.get(
            "ZEPTOS_OPENAI_BASE_URL",
        ) != null and env.get("ZEPTOS_ANTHROPIC_BASE_URL") == null) "codex" else null;
    // A build that links one protocol family (`-Dfamilies`) serves only that family's harnesses.
    if (harness) |h| if (std.meta.stringToEnum(engine.Harness, h)) |named| switch (named) {
        inline else => |n| if (!engine.serves(n)) {
            std.debug.print("zeptos: this build does not link the {s} harness\n", .{h});
            return false;
        },
    };
    // Without `--harness`, a build without the anthropic family runs codex, else generic, else
    // gemini, whichever it links first.
    const codex = if (harness) |h| std.mem.eql(
        u8,
        h,
        "codex",
    ) else !engine.serves(.claude) and engine.serves(.codex);
    const generic = if (harness) |h| std.mem.eql(
        u8,
        h,
        "generic",
    ) else !engine.serves(.claude) and !engine.serves(.codex) and engine.serves(.generic);
    const grok = if (harness) |h| std.mem.eql(u8, h, "grok") else false;
    const gemini = if (harness) |h| std.mem.eql(u8, h, "gemini") else asks_gemini;
    const plain = if (harness) |h| std.mem.eql(u8, h, "plain") else false;
    // The flag changes only the agent tools, so it means nothing without a tree.
    if (options.relative_addressing and options.max_depth == 0) {
        std.debug.print("zeptos: --relative-addressing needs --max-depth\n", .{});
        return false;
    }
    // The plain harness has no tools for a hand to run.
    if (options.runner_connect != null or options.hand != null) {
        const flag = if (options.hand != null) "--hand" else "--runner-connect";
        // The hand's frames live beside the codex family, so a build without it has no hand.
        if (comptime !engine.serves(.codex)) {
            std.debug.print("zeptos: this build does not link the hand for {s}\n", .{flag});
            return false;
        }
        if (plain) {
            std.debug.print("zeptos: {s} needs a harness with tools, not plain\n", .{flag});
            return false;
        }
    }
    if (options.output_schema != null and (generic or gemini or plain)) {
        std.debug.print("zeptos: --output-schema needs the claude, codex, or grok harness\n", .{});
        return false;
    }
    // Code Mode is the default for both harnesses, agent trees included. zeptos runs direct calls on
    // the generic, grok, gemini, and plain harnesses, which have no Code Mode.
    // The brain runs the cell and sends the hand only its workspace calls.
    const orchestration: ?[]const u8 = options.orchestration orelse
        if (generic or grok or gemini or plain) null else "code-mode";
    if (grok and orchestration != null and std.mem.eql(u8, orchestration.?, "code-mode")) {
        std.debug.print("zeptos: the grok harness has no code mode\n", .{});
        return false;
    }
    if ((codex or generic or gemini) and options.model == null) {
        std.debug.print(
            "zeptos: the {s} harness needs --model\n",
            .{if (codex) "codex" else if (gemini) "gemini" else "generic"},
        );
        return false;
    }
    const provider: host_mod.net.Provider = if (routed) |r| r.provider else if (generic) .{
        .base_url = env.get(
            "ZEPTOS_CHAT_BASE_URL",
        ) orelse env.get("OPENAI_BASE_URL") orelse "https://api.openai.com/v1",
        .api_key = env.get("ZEPTOS_CHAT_API_KEY") orelse env.get("OPENAI_API_KEY") orelse "",
        .bearer = true,
    } else if (codex) .{
        .base_url = env.get(
            "ZEPTOS_OPENAI_BASE_URL",
        ) orelse env.get("OPENAI_BASE_URL") orelse "https://api.openai.com/v1",
        .api_key = env.get("ZEPTOS_OPENAI_API_KEY") orelse env.get("OPENAI_API_KEY") orelse "",
        .bearer = true,
    } else .{
        .base_url = env.get(
            "ZEPTOS_ANTHROPIC_BASE_URL",
        ) orelse env.get("ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY") orelse env.get("ANTHROPIC_API_KEY") orelse "",
    };
    // The Claude login in `<home>`, or on the codex harness the ChatGPT login, and the issuer
    // that refreshes it.
    var login_source: ?host_mod.login.Source = null;
    if (routed == null and !generic and provider.api_key.len == 0) if (homePath(
        init,
        options,
    )) |home| {
        login_source = if (engine.serves(.codex) and codex)
            .{
                .home = home,
                .name = "chatgpt.json",
                .issuer = chatgptIssuer(env) orelse return false,
            }
        else
            .{
                .home = home,
                .name = "claude.json",
                .issuer = claudeIssuer(env) orelse return false,
            };
    };

    var host: Host = .{
        .gpa = gpa,
        .out = out,
        .json = options.json,
        .io = init.io,
        .queue = .{ .gpa = gpa },
        .parse_buffer = try gpa.alloc(u8, 256 << 10),
    };
    defer {
        gpa.free(host.parse_buffer);
        host.written.deinit(gpa);
        host.shown.deinit(gpa);
        host.queue.deinit();
        if (host.failed) |f| gpa.free(f);
    }
    var trajectory: Trajectory = .init(gpa);
    defer {
        trajectory.deinit();
        for (host.agent_trajectories.items) |slot| if (slot) |t| {
            t.deinit();
            gpa.destroy(t);
        };
        host.agent_trajectories.deinit(gpa);
    }
    if (options.trajectory != null) host.trajectory = &trajectory;
    var net: Net = .init(gpa, init.io, provider);
    defer net.deinit();
    // A throttled answer to one agent holds the others' requests too.
    var limiter: host_mod.net.Limiter = .{};
    if (options.max_depth > 0) net.limiter = &limiter;
    // Without an API key, a saved login authorizes the requests. The engine shapes a Claude login's
    // as Claude Code's, and
    // a ChatGPT login's go to ChatGPT's Codex endpoint with the body an API key sends.
    const signed_in = if (login_source) |source| net.useLogin(source) catch |err| switch (err) {
        error.NoHome => false,
        else => {
            std.debug.print(
                "zeptos: {s}/{s} is not a login this zeptos reads\n",
                .{ source.home, source.name },
            );
            return false;
        },
    } else false;
    if (!signed_in) login_source = null;
    const plan = signed_in and !codex;
    if (engine.serves(.codex) and signed_in and codex) net.provider.base_url = env.get(
        "ZEPTOS_CHATGPT_BASE_URL",
    ) orelse "https://chatgpt.com/backend-api/codex";
    inline for (.{
        .{ "ZEPTOS_CONNECT_TIMEOUT_MS", "connect_ms" },
        .{ "ZEPTOS_FIRST_BYTE_TIMEOUT_MS", "first_byte_ms" },
        .{ "ZEPTOS_STALL_TIMEOUT_MS", "stall_ms" },
        .{ "ZEPTOS_ATTEMPT_TIMEOUT_MS", "attempt_ms" },
    }) |entry| {
        if (env.get(entry[0])) |text| @field(
            net.deadlines,
            entry[1],
        ) = std.fmt.parseUnsigned(u64, text, 10) catch {
            std.debug.print("zeptos: {s} must be a number of milliseconds\n", .{entry[0]});
            return false;
        };
    }
    const facts = try host_mod.environment.gather(init.arena.allocator(), init.io, env);
    var workspace: host_mod.workspace.Workspace = .init(gpa, init.io, facts.workdir);
    defer workspace.deinit();
    workspace.tools.resumed = options.@"resume" != null;
    // The workspace builds its sanitized child environment from ours.
    workspace.environ = init.environ_map;
    // The drive loop pushes background notices, holds the turn for them, and the turn end reaps.
    // The grok harness has no background tasks, so its commands run to their end.
    workspace.background = !grok;
    // Only the `zeptos` that replay builds counts its task ids.
    workspace.counted_task_ids = build_options.counted_task_ids;
    // The generic and gemini harnesses offer the codex catalog too.
    workspace.codex = codex or generic or gemini;
    if (workspace.codex) workspace.model = options.model.?;
    // A session id per run, or the id of the session resumed.
    var id_bytes: [16]u8 = undefined;
    init.io.random(&id_bytes);
    const fresh_id = std.fmt.bytesToHex(id_bytes, .lower);
    const session_id: []const u8 = options.@"resume" orelse &fresh_id;
    workspace.session = session_id;

    // `openJournal` reads the entries with `init.gpa`, which they go back to. A release build's
    // `gpa` is another allocator.
    var entries: std.ArrayList([]u8) = .empty;
    defer {
        for (entries.items) |entry| init.gpa.free(entry);
        entries.deinit(init.gpa);
    }
    // The prompt's request id: `exec` for a new session, and one of its own otherwise, since a
    // resumed session already knows `exec`.
    var id_buffer: [16]u8 = undefined;
    const request_id = if (options.@"resume" == null) "exec" else id: {
        var bytes: [4]u8 = undefined;
        init.io.random(&bytes);
        break :id std.fmt.bufPrint(
            &id_buffer,
            "{s}-{x}",
            .{ if (options.send) "send" else "exec", &bytes },
        ) catch unreachable;
    };
    var sessions: ?std.Io.Dir = if (options.ephemeral) null else (openSessions(
        init,
        options,
        session_id,
    ) orelse return false);
    defer if (sessions) |*d| d.close(init.io);
    // A session to resume must exist before its inbox does.
    if (sessions) |d| if (options.@"resume") |id| {
        const name = try init.arena.allocator().print("{s}.journal", .{id});
        _ = d.statFile(init.io, name, .{}) catch {
            std.debug.print("zeptos: no saved session {s}\n", .{id});
            return false;
        };
    };
    // `specs/008-inbox`: one process at a time runs a saved session, and others send it commands.
    var inbox: ?host_mod.inbox.Inbox = if (sessions) |d| host_mod.inbox.Inbox.open(
        gpa,
        init.io,
        d,
        session_id,
    ) catch {
        std.debug.print("zeptos: cannot open the inbox of session {s}\n", .{session_id});
        return false;
    } else null;
    defer if (inbox) |*ib| ib.close();
    if (inbox) |*ib| {
        var command: std.Io.Writer.Allocating = .init(gpa);
        defer command.deinit();
        if (options.agent) |agent|
            try std.json.Stringify.value(
                .{
                    .type = "agent",
                    .agent = agent,
                    .text = options.prompt orelse "",
                    .steer = options.steer,
                },
                .{},
                &command.writer,
            )
        else
            try std.json.Stringify.value(
                .{
                    .type = "send",
                    .request_id = request_id,
                    .text = options.prompt orelse "",
                    .steer = options.steer,
                },
                .{},
                &command.writer,
            );
        if (try awaitLease(
            init,
            out,
            ib,
            options,
            session_id,
            command.written(),
        )) |answered| return answered;
        host.queue.inbox = ib;
    }
    var journal: ?host_mod.journal.Journal = if (sessions) |d| (openJournal(
        init,
        d,
        options,
        session_id,
        &entries,
    ) orelse return false) else null;
    defer if (journal) |*j| j.deinit();

    // L4: `ZEPTOS_MODEL_CALLS` caps a turn's model calls.
    const model_calls: u32 = if (env.get("ZEPTOS_MODEL_CALLS")) |text|
        std.fmt.parseUnsigned(u32, text, 10) catch 0
    else
        (engine.Limits{}).model_calls;
    if (model_calls == 0) {
        std.debug.print("zeptos: ZEPTOS_MODEL_CALLS must be a number from 1\n", .{});
        return false;
    }
    const mcp_call_ms: u32 = if (env.get("ZEPTOS_MCP_CALL_TIMEOUT_MS")) |text|
        std.fmt.parseUnsigned(u32, text, 10) catch {
            std.debug.print("zeptos: ZEPTOS_MCP_CALL_TIMEOUT_MS must be a number of milliseconds\n", .{});
            return false;
        }
    else
        host_mod.mcp.default_call_ms;
    const e = try engine.Engine.open(gpa, .{ .model_calls = model_calls }, host.sink());
    defer e.close();

    // The hand answers with its catalog before the session's first request, which names it.
    const hand: ?*host_mod.hand.Hand = if (comptime !engine.serves(
        .codex,
    )) null else if (options.runner_connect) |url| host_mod.hand.Hand.dial(
        gpa,
        init.io,
        .{
            .url = url,
            .token = options.runner_token orelse env.get("ZEPTOS_RUNNER_TOKEN") orelse "",
            .headers = options.runner_headers[0..options.runner_header_count],
            .ca_file = options.runner_ca,
        },
        host_mod.hand.handshake_ms,
    ) catch |err| {
        std.debug.print("zeptos: cannot attach the hand at {s}: {s}\n", .{ url, @errorName(err) });
        return false;
    } else if (options.hand) |command| host_mod.hand.Hand.spawn(
        gpa,
        init.io,
        command,
        env,
        host_mod.hand.handshake_ms,
    ) catch |err| {
        std.debug.print("zeptos: cannot attach the hand {s}: {s}\n", .{ command, @errorName(err) });
        return false;
    } else null;
    defer if (hand) |h| h.close();
    // Code Mode cells run in a Zembed sandbox in process, built at the first cell.
    var cells: host_mod.cell.Cells = .{ .gpa = gpa, .io = init.io, .runtime = sandbox.default };
    defer if (comptime engine.serves(.codex) or engine.serves(.claude)) cells.deinit();
    if (comptime engine.serves(.codex) or engine.serves(.claude)) host.queue.cells = &cells;
    var host_context: [36]u8 = undefined;
    if (hand) |h| {
        var bytes: [16]u8 = undefined;
        init.io.random(&bytes);
        const hex = std.fmt.bytesToHex(bytes, .lower);
        _ = std.fmt.bufPrint(
            &host_context,
            "{s}-{s}-{s}-{s}-{s}",
            .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] },
        ) catch unreachable;
        const hand_harness: []const u8 = if (codex) "codex" else if (generic) "generic" else if (gemini)
            "gemini"
        else if (grok) "grok" else "claude";
        const model = options.model orelse engine.default_model;
        host.queue.hand = h;
        host.queue.hand_context = .{
            .model = model,
            .session_id = session_id,
            .host_context = &host_context,
            .harness = hand_harness,
            .fresh = options.@"resume" == null,
        };
    }

    // The MCP servers start before the first request, and their tools join every session's.
    const mcp: ?*host_mod.mcp.Mcp = if (options.mcp_config) |path| connect: {
        // Only the claude and codex harnesses call MCP tools, so a chat-only build links no client.
        if (comptime !engine.serves_mcp) {
            std.debug.print(
                "zeptos: --mcp-config needs the claude or codex harness, which this build does not " ++
                    "link\n",
                .{},
            );
            return false;
        } else {
            const a = init.arena.allocator();
            const bytes = std.Io.Dir.cwd().readFileAlloc(
                init.io,
                path,
                a,
                .limited(1 << 20),
            ) catch |err| {
                std.debug.print("zeptos: cannot read {s}: {s}\n", .{ path, @errorName(err) });
                return false;
            };
            const servers = host_mod.mcp.parseConfig(a, bytes) catch {
                std.debug.print("zeptos: {s} is not an MCP config zeptos can read\n", .{path});
                return false;
            };
            break :connect host_mod.mcp.Mcp.connect(
                gpa,
                init.io,
                servers,
                .{ .environ = env, .call_ms = mcp_call_ms },
            ) catch |err| {
                std.debug.print(
                    "zeptos: cannot open the MCP servers of {s}: {s}\n",
                    .{ path, @errorName(err) },
                );
                return false;
            };
        }
    } else null;
    defer if (comptime engine.serves_mcp) if (mcp) |m| m.deinit();
    host.queue.mcp = mcp;
    const asks = std.mem.eql(u8, options.permission_mode orelse "bypass", "ask");
    var terminal: ?permit.Terminal = if (asks) .open(init.io) else null;
    defer if (terminal) |*t| t.close();
    if (terminal) |*t| host.queue.permit = t.permit();

    // Commands are JSON, the same bytes a wasm or C host sends. The settings an agent's session
    // shares are written once, without the closing brace, and each session adds its own id.
    var shared: std.Io.Writer.Allocating = .init(gpa);
    defer shared.deinit();
    // R3: the retry jitter's seed comes from entropy, unless `ZEPTOS_RETRY_SEED` fixes it.
    const retry_seed: u32 = if (env.get("ZEPTOS_RETRY_SEED")) |text|
        std.fmt.parseUnsigned(u32, text, 10) catch {
            std.debug.print("zeptos: ZEPTOS_RETRY_SEED must be a number\n", .{});
            return false;
        }
    else seed: {
        var bytes: [4]u8 = undefined;
        init.io.random(&bytes);
        break :seed std.mem.readInt(u32, &bytes, .little);
    };
    // A hand's workspace may be on another machine, where these files are not.
    const rules_harness: ?host_mod.workspace.rules.Harness =
        if (codex) .codex else if (generic or grok or gemini) .generic else if (plain) null else .claude;
    const rules: host_mod.workspace.rules.Rules = if (rules_harness != null and options.rules and
        hand == null) try workspace.loadRules(init.arena.allocator(), rules_harness.?) else .{};
    try std.json.Stringify.value(.{
        .type = "settings",
        .harness = harness,
        .model = options.model,
        .provider = try init.arena.allocator().print(
            "{s} {s}",
            .{ provider_id orelse "", provider.base_url },
        ),
        .max_tokens = options.max_tokens,
        .retry_seed = retry_seed,
        .effort = options.effort,
        .system = options.system,
        .permission_mode = options.permission_mode,
        .parallel_tools = options.parallel_tools,
        .max_depth = if (options.max_depth > 0) options.max_depth else null,
        .relative_addressing = if (options.relative_addressing) true else null,
        .orchestration = orchestration,
        // The model works in the hand's workspace, so the environment names that directory.
        .workdir = if (hand) |h| h.workspace orelse facts.workdir else facts.workdir,
        .hand_name = if (hand) |h| h.name else null,
        .hand_workspace = if (hand) |h| h.workspace else null,
        .hand_tools = if (hand) |h| h.tools else null,
        .is_git = facts.is_git,
        .platform = facts.platform,
        .arch = switch (@import("builtin").cpu.arch) {
            .x86_64 => "x64",
            .aarch64 => "arm64",
            else => |a| @tagName(a),
        },
        .plan = if (plan) true else null,
        .shell = facts.shell,
        .os_version = facts.os_version,
        .date = facts.date,
        .timezone = facts.timezone,
        .instructions = if (rules.instructions.len > 0) rules.instructions else null,
        .skills = if (rules.skills.len > 0) rules.skills else null,
    }, .{ .emit_null_optional_fields = false }, &shared.writer);
    shared.writer.undo(1);
    if (comptime engine.serves_mcp) if (mcp) |m| if (m.connections.len > 0) {
        try host_mod.mcp.writeSettings(m, &shared.writer);
    };
    // Only the root session answers with the structured output. An agent answers with
    // `submit_result`.
    const output_schema: []const u8 =
        if (options.output_schema) |path| std.Io.Dir.cwd().readFileAlloc(
            init.io,
            path,
            init.arena.allocator(),
            .limited(1 << 20),
        ) catch |err| {
            std.debug.print("zeptos: cannot read {s}: {s}\n", .{ path, @errorName(err) });
            return false;
        } else "";
    host.print_output = output_schema.len > 0 and !codex and !grok;
    const settings = try init.arena.allocator().print(
        "{s},\"session_id\":\"{s}\",\"journal\":{}{s}{s}}}",
        .{
            shared.written(),
            session_id,
            journal != null,
            if (output_schema.len > 0) ",\"output_schema\":" else "",
            output_schema,
        },
    );
    // Each agent takes the window and the price of its own model.
    const models: providers.Models = .{
        .definition = if (routed) |r| r.definition else if (codex)
            &core.catalog.providers.openai
        else
            &core.catalog.providers.anthropic,
        .windows = routed != null,
        .prices = !signed_in and (routed != null or !generic),
    };
    const known = providers.Models.of(&models, options.model orelse engine.default_model);
    if (known.window > 0) try e.command(try init.arena.allocator().print(
        "{{\"type\":\"settings\",\"context_window_tokens\":{d}}}",
        .{known.window},
    ));
    if (known.price.len > 0) try e.command(try init.arena.allocator().print(
        "{{\"type\":\"settings\",\"price\":{f}}}",
        .{std.json.fmt(known.price, .{})},
    ));
    e.command(settings) catch |err| {
        if (err != error.InvalidCommand or output_schema.len == 0) return err;
        std.debug.print("zeptos: {s} is not a JSON Schema zeptos can apply\n", .{options.output_schema.?});
        return false;
    };
    if (options.deadline) |ms| host.queue.deadline_ms = started_ms + ms;
    // SIGTERM yields only where a yield can stop the turn, and ends `zeptos` otherwise.
    if (journal != null and options.max_depth == 0) {
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = onTerm },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESETHAND | std.posix.SA.RESTART,
        };
        std.posix.sigaction(.TERM, &action, null);
        host.queue.yield_signal = &term_signal;
    }
    // `specs/010-tree`: the model starts agents, each a session of its own beside this one. A saved
    // session keeps the tree's log beside its journal.
    var tree_rows: std.ArrayList([]u8) = .empty;
    defer {
        for (tree_rows.items) |row| gpa.free(row);
        tree_rows.deinit(gpa);
    }
    var tree_log: ?host_mod.journal.Journal = if (sessions != null and options.max_depth > 0) log: {
        const name = try init.arena.allocator().print("{s}.tree", .{session_id});
        break :log host_mod.journal.Journal.open(
            gpa,
            init.io,
            sessions.?,
            name,
            .create,
            &tree_rows,
        ) catch |err| {
            std.debug.print(
                "zeptos: cannot open the agent tree log of {s}: {s}\n",
                .{ session_id, @errorName(err) },
            );
            return false;
        };
    } else null;
    defer if (tree_log) |*l| l.deinit();
    const agents: ?*host_mod.tree.Tree = if (options.max_depth > 0) try host_mod.tree.Tree.create(gpa, init.io, .{
        .profile = .{
            // The root's provider after a ChatGPT login moved it to the ChatGPT backend.
            .provider = net.provider,
            .login = login_source,
            .limiter = &limiter,
            .harness = if (codex) .codex else if (grok) .grok else if (generic) .generic else if (gemini) .gemini else if (plain) .plain else .claude,
            .settings = shared.written(),
            .models = .{ .ctx = &models, .of = providers.Models.of },
        },
        .deadlines = net.deadlines,
        .workdir = facts.workdir,
        .environ = init.environ_map,
        .counted_task_ids = build_options.counted_task_ids,
        .max_depth = options.max_depth,
        .max_nodes = options.max_agents + 1,
        .max_drives = options.max_drives,
        .relative_addressing = options.relative_addressing,
        // Each child runs cells of its own, in a sandbox of its own, as the root does. A build
        // without Code Mode leaves the sandbox out, 12.6 MB of the binary.
        .cells = if (comptime !engine.serves(.codex) and !engine.serves(.claude))
            null
        else if (orchestration != null and std.mem.eql(
            u8,
            orchestration.?,
            "code-mode",
        )) .{ .runtime = sandbox.default } else null,
        .max_engines = if (build_options.park_agents) 0 else 64,
        .sessions = sessions,
        .log = if (tree_log) |*l| l else null,
        .permit = host.queue.permit,
        .events = if (options.json or options.trajectory != null) .{
            .ctx = &host,
            .call = Host.onChildEvent,
        } else null,
        .hand = if (hand) |h| .{ .hand = h, .context = &host.queue.hand_context } else null,
    }) else null;
    defer if (agents) |t| t.destroy();
    if (agents) |t| {
        host.queue.agent = t.root();
        t.watchRoot(&workspace);
        if (inbox) |*ib| ib.agents = t;
        // A resumed tree keeps its ids and results, and each open child resumes from its journal.
        if (tree_rows.items.len > 0) {
            t.restore(@ptrCast(tree_rows.items), @ptrCast(entries.items)) catch |err| {
                std.debug.print(
                    "zeptos: the saved agent tree of {s} cannot resume: {s}\n",
                    .{ session_id, @errorName(err) },
                );
                return false;
            };
            t.resumeChildren();
        }
    }
    var ok = run(
        init,
        &host,
        e,
        &net,
        &workspace,
        if (journal) |*j| j else null,
        if (inbox) |*ib| ib else null,
        options,
        entries.items,
        request_id,
    ) catch |err| switch (err) {
        // The engine refused the saved records, so it serves nothing, and the lease ends with
        // the process. A message queued for the session waits for an owner that can resume it.
        error.ResumeRefused => return false,
        else => |other| return other,
    };
    // A yield stopped the engine with every record stored, so nothing more runs here, and a
    // message still queued in the inbox runs in the process that takes the lease next.
    yielded.* = e.yielded;
    // The run ends once no agent runs: each completion that arrives meanwhile is a turn.
    if (agents) |t| while (t.awaitRoot()) {
        ok = try finishTurn(
            &host,
            e,
            &net,
            &workspace,
            if (journal) |*j| j else null,
            options,
        ) and ok;
    };
    // X4: the lease goes only once no message waits, so one queued meanwhile still runs here.
    if (inbox) |*ib| while (!e.stopped and !(ib.release() catch true)) {
        _ = try finishTurn(&host, e, &net, &workspace, if (journal) |*j| j else null, options);
    };
    if (options.trajectory) |path| {
        var file: std.Io.Writer.Allocating = .init(gpa);
        defer file.deinit();
        try trajectory.write(&file.writer, session_id, version, host.agent_trajectories.items);
        std.Io.Dir.cwd().writeFile(
            init.io,
            .{ .sub_path = path, .data = file.written() },
        ) catch |err| {
            std.debug.print(
                "zeptos: cannot write the trajectory to {s}: {s}\n",
                .{ path, @errorName(err) },
            );
            return false;
        };
    }
    // The last line names the session, which `--resume` takes.
    if (journal != null) {
        try out.flush();
        std.debug.print("zeptos: session {s}\n", .{session_id});
    }
    return ok;
}

/// Takes the session's lease, or for `zeptos send` queues the prompt for the process that holds it.
/// Returns null once this process holds the lease and runs the prompt itself. Otherwise prints
/// the owner's answer, or why it cannot, and returns whether the command was accepted.
fn awaitLease(
    init: std.process.Init,
    out: *std.Io.Writer,
    inbox: *host_mod.inbox.Inbox,
    options: Options,
    session_id: []const u8,
    command: []const u8,
) !?bool {
    const failed = struct {
        fn print(id: []const u8) bool {
            std.debug.print("zeptos: cannot use the inbox of session {s}\n", .{id});
            return false;
        }
    }.print;
    if ((inbox.tryLease() catch return failed(session_id)) == .own) return null;
    if (!options.send) {
        std.debug.print(
            "zeptos: session {s} runs in another process, so send to it with zeptos send\n",
            .{session_id},
        );
        return false;
    }
    // An owner that hears of the row answers within a few milliseconds.
    var wait_ms: u32 = 1;
    var queued = false;
    while (true) {
        if (!queued) {
            const plan = inbox.queue(command) catch |err| {
                if (err != error.TooLarge) return failed(session_id);
                std.debug.print("zeptos: the prompt is longer than the inbox's 16 MiB\n", .{});
                return false;
            };
            if (plan != .enqueue) {
                try out.writeAll("inbox-full\n");
                return false;
            }
            queued = true;
        }
        if (inbox.poll() catch return failed(session_id)) |answer| {
            defer init.gpa.free(answer);
            try out.print("{s}\n", .{answer});
            const accepted = [_][]const u8{ "queued", "steered", "existing", "sent" };
            for (accepted) |word| if (std.mem.eql(u8, answer, word)) return true;
            return false;
        }
        // X5: the owner may have stopped, so the lease is tried again between polls.
        switch (inbox.tryLease() catch return failed(session_id)) {
            .withdraw, .lost => return null,
            // X6: the prompt keeps its request id, so the new owner admits it at most once.
            else => queued = !inbox.stranded(),
        }
        try std.Io.sleep(init.io, .fromMilliseconds(wait_ms), .awake);
        wait_ms = @min(wait_ms * 2, 100);
    }
}

/// `--home`, else `$HOME/.zeptos`, or null without either.
/// Claude Code's issuer, with the endpoints `ZEPTOS_CLAUDE_AUTHORIZE_URL` and
/// `ZEPTOS_CLAUDE_TOKEN_URL` name, or null after printing why one is refused.
fn claudeIssuer(env: *const std.process.Environ.Map) ?host_mod.login.Issuer {
    var issuer = host_mod.login.claude;
    inline for (.{
        .{ "ZEPTOS_CLAUDE_AUTHORIZE_URL", "authorize_url" },
        .{ "ZEPTOS_CLAUDE_TOKEN_URL", "token_url" },
    }) |entry| if (env.get(entry[0])) |url| {
        if (!host_mod.login.isLoopbackHttp(url)) {
            std.debug.print(
                "zeptos: {s} must be http to a loopback address with a port\n",
                .{entry[0]},
            );
            return null;
        }
        @field(issuer, entry[1]) = url;
    };
    std.debug.assert(issuer.authorize_url.len > 0);
    std.debug.assert(issuer.token_url.len > 0);
    return issuer;
}

/// Codex CLI's ChatGPT issuer, with the endpoints `ZEPTOS_CHATGPT_AUTHORIZE_URL` and
/// `ZEPTOS_CHATGPT_TOKEN_URL` name, or null after printing why one is refused.
fn chatgptIssuer(env: *const std.process.Environ.Map) ?host_mod.login.Issuer {
    var issuer = host_mod.login.chatgpt;
    inline for (.{
        .{ "ZEPTOS_CHATGPT_AUTHORIZE_URL", "authorize_url" },
        .{ "ZEPTOS_CHATGPT_TOKEN_URL", "token_url" },
        .{ "ZEPTOS_CHATGPT_DEVICE_URL", "device_url" },
    }) |entry| if (env.get(entry[0])) |url| {
        if (!host_mod.login.isLoopbackHttp(url)) {
            std.debug.print(
                "zeptos: {s} must be http to a loopback address with a port\n",
                .{entry[0]},
            );
            return null;
        }
        @field(issuer, entry[1]) = url;
    };
    std.debug.assert(issuer.authorize_url.len > 0);
    std.debug.assert(issuer.token_url.len > 0);
    return issuer;
}

/// `zeptos hand --listen IP:PORT --name NAME [--token TOKEN] [-C DIR] [--pricing FILE]`: serves brains
/// one at a
/// time until the process ends. False on a refused option, after printing why.
fn serveHand(init: std.process.Init, out: *std.Io.Writer, args: []const []const u8) !bool {
    const gpa = sessionAllocator(init);
    var listen: ?[]const u8 = null;
    var name: []const u8 = "zeptos";
    var token: ?[]const u8 = init.environ_map.get("ZEPTOS_RUNNER_TOKEN");
    var dir: []const u8 = ".";
    var stdio = false;
    var pricing_path: ?[]const u8 = null;
    var i: u32 = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--stdio")) {
            stdio = true;
            continue;
        }
        if (i + 1 >= args.len) {
            try out.writeAll(usage);
            return false;
        }
        i += 1;
        if (std.mem.eql(
            u8,
            arg,
            "--listen",
        )) listen = args[i] else if (std.mem.eql(
            u8,
            arg,
            "--name",
        )) name = args[i] else if (std.mem.eql(
            u8,
            arg,
            "--token",
        )) token = args[i] else if (std.mem.eql(
            u8,
            arg,
            "-C",
        )) dir = args[i] else if (std.mem.eql(u8, arg, "--pricing")) pricing_path = args[i] else {
            try out.writeAll(usage);
            return false;
        }
    }
    if (stdio == (listen != null)) {
        try out.writeAll(usage);
        return false;
    }
    const facts = try host_mod.environment.gatherIn(
        init.arena.allocator(),
        init.io,
        init.environ_map,
        dir,
    );
    var workspace: host_mod.workspace.Workspace = .init(gpa, init.io, facts.workdir);
    defer workspace.deinit();
    workspace.environ = init.environ_map;
    workspace.session = name;
    // A background Bash task's notice reaches the brain with its next call or a `Notices`.
    workspace.background = true;
    var id_bytes: [16]u8 = undefined;
    init.io.random(&id_bytes);
    const runtime_id = std.fmt.bytesToHex(id_bytes, .lower);
    var stderr_buffer: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &stderr_buffer);
    var options: host_mod.hand_server.Options = .{
        .name = name,
        .token = token orelse "",
        .workspace = facts.workdir,
        .platform = facts.platform,
        .os_version = facts.os_version,
        .shell = facts.shell,
        .is_git = facts.is_git,
        .runtime_id = &runtime_id,
    };
    // The brain's Code Mode cells run here, in a Zembed sandbox in process.
    var cells: host_mod.cell.Cells = .{ .gpa = gpa, .io = init.io, .runtime = sandbox.default };
    defer if (comptime engine.serves(.codex) or engine.serves(.claude)) cells.deinit();
    if (comptime engine.serves(.codex) or engine.serves(.claude)) options.cells = &cells;
    if (pricing_path) |path| {
        const arena = init.arena.allocator();
        const text = std.Io.Dir.cwd().readFileAlloc(
            init.io,
            path,
            arena,
            .limited(1 << 20),
        ) catch |err| {
            std.debug.print("zeptos: cannot read {s}: {s}\n", .{ path, @errorName(err) });
            return false;
        };
        options.pricing = switch (try host_mod.pricing.Pricing.parse(arena, text)) {
            .ok => |p| p,
            .err => |message| {
                std.debug.print("zeptos: {s}\n", .{message});
                return false;
            },
        };
    }
    // `stdout` carries the frames, so the hand's notes go to stderr.
    if (stdio) {
        host_mod.hand_server.serveStdio(
            gpa,
            init.io,
            options,
            &workspace,
            &stderr.interface,
        ) catch {};
        return true;
    }
    const at = listen.?;
    if (options.token.len == 0) {
        std.debug.print("zeptos: zeptos hand needs --token or ZEPTOS_RUNNER_TOKEN\n", .{});
        return false;
    }
    options.token = token.?;
    const colon = std.mem.lastIndexOfScalar(u8, at, ':') orelse return refuse(at);
    const port = std.fmt.parseInt(u16, at[colon + 1 ..], 10) catch return refuse(at);
    const address = std.Io.net.IpAddress.parse(
        std.mem.trim(u8, at[0..colon], "[]"),
        port,
    ) catch return refuse(at);
    // A plaintext listener is loopback only, and a TLS proxy serves the rest.
    const loopback = switch (address) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| std.mem.eql(u8, &a.bytes, &(@as([15]u8, @splat(0)) ++ [_]u8{1})),
    };
    if (!loopback) {
        std.debug.print(
            "zeptos: plaintext runner listeners require loopback; use a TLS proxy for remote access\n",
            .{},
        );
        return false;
    }
    var listener = address.listen(init.io, .{ .reuse_address = true }) catch |err| {
        std.debug.print("zeptos: cannot listen on {s}: {s}\n", .{ at, @errorName(err) });
        return false;
    };
    defer listener.deinit(init.io);
    // The port the listener bound, so `--listen 127.0.0.1:0` names a free one.
    stderr.interface.print(
        "hand: {s} listening on {s}:{d} for {s}\n",
        .{
            name,
            std.mem.trim(u8, at[0..colon], "[]"),
            listener.socket.address.getPort(),
            facts.workdir,
        },
    ) catch {};
    stderr.interface.flush() catch {};
    host_mod.hand_server.serve(
        gpa,
        init.io,
        &listener,
        options,
        &workspace,
        &stderr.interface,
    ) catch {};
    return true;
}

fn refuse(at: []const u8) bool {
    std.debug.print("zeptos: {s} is not an IP address and port\n", .{at});
    return false;
}

/// `zeptos login claude|chatgpt|status` and `zeptos logout [claude|chatgpt]`. False on failure, after
/// printing why.
fn login(
    init: std.process.Init,
    out: *std.Io.Writer,
    command: []const u8,
    args: []const []const u8,
) !bool {
    var options: Options = .{};
    var manual = false;
    var device = false;
    var browser = true;
    var key = false;
    var target: ?[]const u8 = null;
    var i: u32 = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--home") and i + 1 < args.len) {
            i += 1;
            options.home = args[i];
        } else if (std.mem.eql(u8, arg, "--manual")) {
            manual = true;
        } else if (std.mem.eql(u8, arg, "--device")) {
            device = true;
        } else if (std.mem.eql(u8, arg, "--no-browser")) {
            browser = false;
        } else if (std.mem.eql(u8, arg, "--key")) {
            key = true;
        } else if (target == null and arg.len != 0 and arg[0] != '-') {
            target = arg;
        } else {
            std.debug.print("zeptos: unknown {s} argument {s}\n", .{ command, arg });
            return false;
        }
    }
    const logout = std.mem.eql(u8, command, "logout");
    const what = target orelse if (logout) "claude" else "";
    const status = !logout and std.mem.eql(u8, what, "status");
    if (key and (target == null or status)) {
        std.debug.print("zeptos: --key needs a provider that zeptos providers lists\n", .{});
        return false;
    }
    // Each login takes its provider's name and its harness's as aliases. With `--key` a name is
    // always a provider's, whose key it saves or deletes.
    const kind: ?Login = if (status) null else if (!key and oneOf(
        what,
        &.{ "claude", "anthropic" },
    )) .claude else if (!key and oneOf(what, &.{ "chatgpt", "codex", "openai" })) .chatgpt else {
        const home = homePath(init, options) orelse {
            std.debug.print("zeptos: HOME is not set, so pass --home DIR\n", .{});
            return false;
        };
        if (manual or device or !browser) {
            std.debug.print("zeptos: a provider's key takes no sign-in option\n", .{});
            return false;
        }
        return if (logout)
            providers.forgetKey(init, home, what, out)
        else
            providers.saveKey(init, home, what, out);
    };
    const home = homePath(init, options) orelse {
        std.debug.print("zeptos: HOME is not set, so pass --home DIR\n", .{});
        return false;
    };
    if (status) {
        var any = false;
        inline for (.{ Login.claude, Login.chatgpt }) |k| if (comptime k.linked()) {
            any = true;
            if (!try showLogin(init, out, home, k)) return false;
        };
        if (!any) std.debug.print("zeptos: this build links no harness that signs in\n", .{});
        try providers.listKeys(init, home, out);
        return true;
    }
    const k = kind.?;
    if (!k.linkedAtRuntime()) {
        std.debug.print(
            "zeptos: this build does not link the {s} harness\n",
            .{if (k == .claude) "claude" else "codex"},
        );
        return false;
    }
    if (device and k != .chatgpt) {
        std.debug.print("zeptos: only login chatgpt takes --device\n", .{});
        return false;
    }
    if (manual and k == .chatgpt) {
        std.debug.print(
            "zeptos: login chatgpt takes no --manual, since the ChatGPT sign-in has no pasted code\n",
            .{},
        );
        return false;
    }
    const source: host_mod.login.Source = .{
        .home = home,
        .name = k.file(),
        .issuer = (if (k == .claude) claudeIssuer(
            init.environ_map,
        ) else chatgptIssuer(init.environ_map)) orelse return false,
    };
    const gpa = init.gpa;
    var client: std.http.Client = .{
        .allocator = gpa,
        .io = host_mod.dialer.over(init.io),
    };
    defer client.deinit();
    if (logout) {
        const existed = host_mod.login.signOut(gpa, init.io, &client, source) catch |err| {
            std.debug.print("zeptos: logout {s}: {s}\n", .{ k.word(), @errorName(err) });
            return false;
        };
        try out.print(
            "{s} {s}\n",
            .{ if (existed) "signed out of" else "not signed in to", k.name() },
        );
        return true;
    }
    var stdin_buffer: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(init.io, &stdin_buffer);
    const signed_in = if (device)
        signInDevice(init, out, &client, source)
    else
        host_mod.login.signIn(
            gpa,
            init.io,
            &client,
            source,
            .{ .manual = manual, .browser = browser, .out = out, .input = &stdin.interface },
        );
    signed_in catch |err| {
        try out.flush();
        std.debug.print("zeptos: login {s}: {s}\n", .{
            k.word(),
            switch (err) {
                error.InvalidCallback => "the answer carried no code for this sign-in",
                error.Refused => "the issuer refused the code",
                error.IssuerUnreachable => "the issuer could not be reached or sent no login",
                error.Host => "could not listen, read entropy, or open the home directory",
                error.CallbackUnavailable => "could not listen for the OAuth callback on " ++
                    "localhost ports 1455 or 1457",
                error.LockTimeout => "another zeptos held the login's lock for 30 s",
                error.OutOfMemory => "out of memory",
            },
        });
        return false;
    };
    if (k == .claude) {
        try out.writeAll("signed in to Claude\n");
        return true;
    }
    // The account the login record keeps, since it keeps no email.
    const dir = std.Io.Dir.cwd().openDir(init.io, home, .{}) catch return false;
    defer dir.close(init.io);
    const record = (host_mod.login.load(
        init.arena.allocator(),
        init.io,
        dir,
        source.name,
    ) catch null) orelse return false;
    try out.print("signed in to ChatGPT as {s}\n", .{record.account_id});
    return true;
}

/// `zeptos login chatgpt --device`: prints Codex CLI's device code steps and waits for the user to
/// enter the code, as `codex login --device-auth` does.
fn signInDevice(
    init: std.process.Init,
    out: *std.Io.Writer,
    client: *std.http.Client,
    source: host_mod.login.Source,
) host_mod.login.SignInError!void {
    const arena = init.arena.allocator();
    const code = try host_mod.login.requestDeviceCode(arena, client, source.issuer);
    out.print(
        "open {s} and enter the code {s}, which expires in 15 minutes\n",
        .{ code.verification_url, code.user_code },
    ) catch {};
    out.flush() catch {};
    return host_mod.login.finishDeviceCode(init.gpa, init.io, client, source, code);
}

/// A saved subscription login and the harness it authorizes.
const Login = enum {
    claude,
    chatgpt,

    fn linked(comptime k: Login) bool {
        return engine.serves(if (k == .claude) .claude else .codex);
    }

    fn linkedAtRuntime(k: Login) bool {
        return switch (k) {
            inline else => |c| comptime c.linked(),
        };
    }

    fn file(k: Login) []const u8 {
        return if (k == .claude) "claude.json" else "chatgpt.json";
    }

    fn name(k: Login) []const u8 {
        return if (k == .claude) "Claude" else "ChatGPT";
    }

    fn word(k: Login) []const u8 {
        return @tagName(k);
    }
};

fn oneOf(text: []const u8, words: []const []const u8) bool {
    for (words) |w| if (std.mem.eql(u8, text, w)) return true;
    return false;
}

/// Prints one line on the login `k` saved in `home`. False when its file is not a login.
fn showLogin(init: std.process.Init, out: *std.Io.Writer, home: []const u8, k: Login) !bool {
    const dir = std.Io.Dir.cwd().openDir(init.io, home, .{}) catch null;
    defer if (dir) |d| d.close(init.io);
    const record = if (dir) |d| host_mod.login.load(
        init.arena.allocator(),
        init.io,
        d,
        k.file(),
    ) catch {
        std.debug.print("zeptos: {s}/{s} is not a login this zeptos reads\n", .{ home, k.file() });
        return false;
    } else null;
    const r = record orelse {
        try out.print("not signed in to {s}\n", .{k.name()});
        return true;
    };
    try out.print("signed in to {s}", .{k.name()});
    if (r.account_id.len > 0) try out.print(" as {s}", .{r.account_id});
    const left = r.expires_at_ms - std.Io.Clock.real.now(init.io).toMilliseconds();
    if (left > 0)
        try out.print(
            ", the access token expires in {d} min\n",
            .{@divTrunc(left, std.time.ms_per_min)},
        )
    else
        try out.writeAll(", the next request refreshes the expired access token\n");
    return true;
}

fn homePath(init: std.process.Init, options: Options) ?[]const u8 {
    return options.home orelse if (init.environ_map.get("HOME")) |h| std.fs.path.join(
        init.arena.allocator(),
        &.{ h, ".zeptos" },
    ) catch null else null;
}

/// Opens `<home>/sessions`, creating it, or prints why it cannot and returns null.
fn openSessions(init: std.process.Init, options: Options, session_id: []const u8) ?std.Io.Dir {
    const arena = init.arena.allocator();
    // The id names a file, so it may not name another directory.
    for (session_id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') {
        std.debug.print("zeptos: {s} is not a session id\n", .{session_id});
        return null;
    };
    const home = homePath(init, options) orelse {
        std.debug.print("zeptos: HOME is not set, so pass --home DIR or --ephemeral\n", .{});
        return null;
    };
    const path = std.fs.path.join(arena, &.{ home, "sessions" }) catch return null;
    const cwd = std.Io.Dir.cwd();
    host_mod.journal.makePath(init.io, path) catch {
        std.debug.print("zeptos: cannot create {s}\n", .{path});
        return null;
    };
    return cwd.openDir(init.io, path, .{}) catch {
        std.debug.print("zeptos: cannot open {s}\n", .{path});
        return null;
    };
}

/// Opens the session's journal in `dir`, or prints why it cannot and returns null.
fn openJournal(
    init: std.process.Init,
    dir: std.Io.Dir,
    options: Options,
    session_id: []const u8,
    entries: *std.ArrayList([]u8),
) ?host_mod.journal.Journal {
    const arena = init.arena.allocator();
    const name = arena.print("{s}.journal", .{session_id}) catch return null;
    var journal = host_mod.journal.Journal.open(
        init.gpa,
        init.io,
        dir,
        name,
        if (options.@"resume" == null) .create else if (options.salvage) .salvage else .open,
        entries,
    ) catch |err| {
        switch (err) {
            error.FileNotFound => std.debug.print("zeptos: no saved session {s}\n", .{session_id}),
            error.Corrupt => std.debug.print(
                "zeptos: the saved session {s} is corrupt, and --salvage keeps its records " ++
                    "before the damage\n",
                .{session_id},
            ),
            error.TooLarge => std.debug.print(
                "zeptos: the saved session {s} is larger than {d} MiB\n",
                .{ session_id, host_mod.journal.max_bytes >> 20 },
            ),
            error.Unsupported => std.debug.print(
                "zeptos: the saved session {s} has a journal format this zeptos does not read\n",
                .{session_id},
            ),
            error.OutOfMemory, error.Unavailable, error.Canceled => std.debug.print(
                "zeptos: cannot read the saved session {s}\n",
                .{session_id},
            ),
        }
        return null;
    };
    journal.checkpoints = true;
    return journal;
}

/// Resumes the saved session from `entries`, running a turn a crash cut off with its text on
/// stderr, then runs the prompt. Returns whether both completed.
fn run(
    init: std.process.Init,
    host: *Host,
    e: *engine.Engine,
    net: *Net,
    workspace: *host_mod.workspace.Workspace,
    journal: ?*host_mod.journal.Journal,
    inbox: ?*host_mod.inbox.Inbox,
    options: Options,
    entries: []const []u8,
    request_id: []const u8,
) !bool {
    const gpa = init.gpa;
    if (entries.len > 0) {
        var command: std.Io.Writer.Allocating = .init(gpa);
        defer command.deinit();
        try host_mod.journal.writeResume(&command.writer, entries);
        e.command(command.written()) catch |err| {
            if (err == error.Conflict) std.debug.print(
                "zeptos: the saved session {s} ran on another harness, which --harness names\n",
                .{workspace.session},
            ) else std.debug.print(
                "zeptos: the saved session {s} cannot resume: {s}\n",
                .{ workspace.session, @errorName(err) },
            );
            return error.ResumeRefused;
        };
        // Without a prompt the open turn is the run, and its text goes to stdout.
        if (options.prompt == null and e.phase != .idle) {
            // The open turn has a record, so the inbox reads this process's own request as known.
            if (inbox) |ib| ib.ownServed(true);
            return finishTurn(host, e, net, workspace, journal, options);
        }
        // A turn a crash cut off runs first, and its text goes to stderr.
        if (e.phase != .idle) {
            std.debug.print("zeptos: resuming interrupted turn {s}\n", .{e.request_id});
            var stderr_buffer: [4096]u8 = undefined;
            var stderr = std.Io.File.stderr().writerStreaming(init.io, &stderr_buffer);
            const out = host.out;
            host.out = &stderr.interface;
            defer host.out = out;
            if (!try finishTurn(host, e, net, workspace, journal, options)) {
                // The prompt does not run after a failed turn, so the own request counts as
                // served, and the lease goes once no message waits (X4).
                if (inbox) |ib| ib.ownServed(false);
                return false;
            }
        }
    }
    if (options.prompt == null) {
        std.debug.print("zeptos: session {s} has no open turn\n", .{workspace.session});
        if (inbox) |ib| ib.ownServed(true);
        return true;
    }
    std.debug.assert(e.phase == .idle);
    if (options.agent) |agent| {
        if (inbox) |ib| ib.ownServed(false);
        // The run goes on while the agent's turn runs, a conversation whose result stays with it.
        const t = (host.queue.agent orelse {
            try host.out.writeAll("unknown-agent\n");
            return false;
        }).tree;
        const refusal = try t.message(agent, options.prompt.?, options.steer) orelse {
            try host.out.writeAll("sent\n");
            return true;
        };
        try host.out.writeAll(switch (refusal) {
            .unknown, .self => "unknown-agent\n",
            .closing => "closing\n",
            .unread_full => "unread-full\n",
            else => "refused\n",
        });
        return false;
    }
    // X6: a request a lost message already admitted is not sent again.
    std.debug.assert(request_id.len > 0);
    const known = e.knows(request_id);
    if (inbox) |ib| ib.ownServed(known);
    if (known) {
        try host.out.writeAll("existing\n");
        return true;
    }
    var send: std.Io.Writer.Allocating = .init(gpa);
    defer send.deinit();
    try std.json.Stringify.value(
        .{ .type = "send", .request_id = request_id, .text = options.prompt.? },
        .{},
        &send.writer,
    );
    try e.command(send.written());
    return finishTurn(host, e, net, workspace, journal, options);
}

/// Drives the engine until it waits for nothing and prints how the turn ended.
fn finishTurn(
    host: *Host,
    e: *engine.Engine,
    net: *Net,
    workspace: *host_mod.workspace.Workspace,
    journal: ?*host_mod.journal.Journal,
    options: Options,
) !bool {
    defer {
        host.completed = false;
        host.wrote_text = false;
        host.message_ended = false;
        host.call = null;
    }
    try host.queue.drain(e, net, workspace, journal);
    // A yield stopped the engine at a safe point with its turn open, and `--resume` continues it.
    if (e.yielded) {
        try host.out.flush();
        std.debug.print("zeptos: yielded {s}\n", .{e.request_id});
        return false;
    }
    // A failed store stopped the engine with its turn open, and `--resume` ends the turn.
    if (e.stopped) {
        std.debug.print("zeptos: {s}\n", .{e.broken.?});
        return false;
    }
    // Each turn ends on its hand with `CancelTurn`, so the hand counts the next turn.
    if (comptime engine.serves(.codex)) if (host.queue.hand) |h| {
        try h.endTurn(host.queue.hand_context.session_id);
        // The tree's children read the turn from their threads when they open.
        @atomicStore(
            u32,
            &host.queue.hand_context.turn,
            host.queue.hand_context.turn + 1,
            .monotonic,
        );
    };
    // When the turn ends, completed, failed, or cancelled, background
    // tasks still running are stopped without a notice.
    workspace.reap();
    // A replay still open at the end differs from what showed.
    if (!options.json) try host.settle();
    if (!options.json) std.debug.assert(!host.replaying);
    if (host.wrote_text and !options.json) try host.out.writeByte('\n');
    try host.out.flush();
    if (host.failed) |message| {
        std.debug.print("zeptos: {s}\n", .{message});
        return false;
    }
    return host.completed;
}

test "options parse in any order and a missing prompt is refused" {
    const options = try parseOptions(
        &.{ "--json", "hello", "-m", "claude-haiku-5-5", "--max-tokens", "64" },
        false,
    );
    try std.testing.expectEqualStrings("hello", options.prompt.?);
    try std.testing.expectEqualStrings("claude-haiku-5-5", options.model.?);
    try std.testing.expectEqual(@as(u32, 64), options.max_tokens.?);
    try std.testing.expect(options.json);
    try std.testing.expectError(error.InvalidArguments, parseOptions(&.{"-m"}, false));
    try std.testing.expectError(error.InvalidArguments, parseOptions(&.{ "a", "b" }, false));
}

test "a retry's delay prints as Rust's {:.1} of its seconds" {
    // Expected texts from rustc 1.x `format!("{:.1}", Duration::from_millis(ms).as_secs_f64())`:
    // 0.25 is an exact tie and goes to the even digit, 0.35 and 0.15 are just below their tie
    // as f64, and 0.45 and 0.05 just above.
    const cases = [_][2]u64{
        .{ 585, 6 },
        .{ 1171, 12 },
        .{ 1200, 12 },
        .{ 250, 2 },
        .{ 350, 3 },
        .{ 450, 5 },
        .{ 50, 1 },
        .{ 150, 1 },
        .{ 0, 0 },
        .{ 600_000, 6000 },
    };
    for (cases) |case| try std.testing.expectEqual(
        case[1],
        delayTenths(case[0] * std.time.ns_per_ms),
    );
}
