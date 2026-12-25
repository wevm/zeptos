//! `zig build capture`: records the prompts and tool definitions of Claude Code and Codex CLI
//! from the clients themselves, and writes the files the `claude` and `codex` harnesses embed.
//!
//! Each client is the npm package pinned in `oracle.lock` (rows `claude-code` and `codex`), checked
//! against its sha512 integrity. Each runs headless with a stand-in API key against `zeptos-mock
//! script --lenient --record`, so no capture reaches a model provider or costs anything, and the
//! tool reads the requests the client sent. Codex's permission templates come from openai/codex
//! at the same tag. Both packages are linux-x64 builds, so the tool runs on Linux only.
//!
//! The files it writes are the upstream bytes with these edits, each the harness's own choice:
//! - `codex/tools.json` keeps only `exec_command`, with only the parameters the workspace serves.
//! - `codex/code-tools.json` keeps only the nested tool sections of `exec` that zeptos serves.
//! - Each known model's base prompt drops its `# Plugins and Apps` section, which tells the model
//!   to find plugin and app tools in `ALL_TOOLS` and to read `plugin://` and `app://` tags. zeptos
//!   serves no plugins, apps, or `ALL_TOOLS`.
//! - `claude/compact.md` is Claude Code's summary request text without its final newline, since
//!   the harness writes the closing of that message itself.
//! - `codex/compact-prompt.md` and `codex/summary-prefix.md` come from a `codex exec` run that
//!   compacts in the middle of its turn, the prompt from the summary request and the prefix from
//!   the summary message of the request after it.
//!
//! The MCP captures run each client with two `zeptos-mock mcp` servers that replay the reference MCP
//! server (`tests/fixtures/mcp`). They write the texts the harnesses frame MCP tools with to
//! `claude/mcp.json` and `codex/mcp.json`, and each client's MCP tool definitions and results to
//! `tests/oracle/claude-code/mcp.json` and `tests/oracle/codex/mcp.json`. The oracle files replace
//! the run's own values: the path of Claude Code's image note and Codex's wall times.
//!
//! Every run writes the same bytes for the same pins. A drift check runs this step and then
//! `git diff --exit-code src/core/harness tests/oracle`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;

/// The Claude models the `claude` harness routes, checked for the bypass mode note that makes a
/// model bash-first. Keep in step with `claude_models` in `src/core/harness/claude.zig`.
const claude_models = [_][]const u8{
    "claude-fable-5-1", "claude-fable-5-2",  "claude-haiku-5-5", "claude-mythos-5-2",
    "claude-opus-5-5",  "claude-sonnet-5-5",
};

/// The flags of every Claude Code capture: a print-mode run with no settings, MCP servers,
/// browser, or dynamic system prompt sections, so the request holds only the fixed prompt.
const claude_flags = [_][]const u8{
    "-p",
    "--setting-sources",
    "",
    "--strict-mcp-config",
    "--no-chrome",
    "--exclude-dynamic-system-prompt-sections",
};

/// The tools Claude Code offers by default in print mode, which the harness takes from the
/// default capture.
const claude_default_tools = [_][]const u8{ "Bash", "Monitor", "ScheduleWakeup" };
/// The tools the harness takes from a capture that names them with `--tools`, since a default
/// print-mode request leaves them out.
const claude_named_tools = [_][]const u8{
    "Edit",
    "Read",
    "TaskCreate",
    "TaskGet",
    "TaskList",
    "TaskStop",
    "TaskUpdate",
    "WebFetch",
    "WebSearch",
    "Write",
};

/// The known Codex models whose base prompt the harness sends. Keep in step with `known` in
/// `src/core/harness/codex.zig`.
const codex_models = [_][]const u8{
    "gpt-6.3-astra",
    "gpt-6.2-sol",
    "gpt-6.2-astra",
    "gpt-6-astra",
    "gpt-6.1-sol",
    "gpt-6.1-terra",
    "gpt-6-luna",
    "gpt-daybreak-blue-latest",
};
/// The `exec_command` parameters the workspace serves.
const exec_command_served = [_][]const u8{
    "cmd",
    "workdir",
    "tty",
    "yield_time_ms",
    "max_output_tokens",
};
/// The nested tools of Code Mode's `exec` that zeptos serves.
const code_mode_served = [_][]const u8{ "apply_patch", "exec_command" };

const Pin = struct {
    name: []const u8,
    url: []const u8,
    version: []const u8,
    integrity: []const u8,
};

const Ctx = struct {
    arena: Allocator,
    io: Io,
    mock: []const u8,
    harness: Io.Dir,
    root: []const u8,
    work: []const u8,
    client: *std.http.Client,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        std.debug.print("usage: capture ZEPTOS_MOCK REPO_ROOT CACHE_DIR\n", .{});
        std.process.exit(2);
    }
    const cwd = Io.Dir.cwd();
    var root = try cwd.openDir(io, args[2], .{});
    defer root.close(io);
    const lock = try root.readFileAlloc(io, "oracle.lock", arena, .limited(1 << 16));
    var harness = try root.openDir(io, "src/core/harness", .{});
    defer harness.close(io);
    try cwd.createDirPath(io, args[3]);

    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    const ctx: Ctx = .{
        .arena = arena,
        .io = io,
        .mock = args[1],
        .harness = harness,
        .root = args[2],
        .work = args[3],
        .client = &client,
    };

    const claude_pin = try pin(lock, "claude-code");
    const claude = try std.fs.path.join(
        arena,
        &.{ try fetchPackage(ctx, claude_pin), "package", "claude" },
    );
    try captureClaude(ctx, claude_pin, claude);

    const codex_pin = try pin(lock, "codex");
    const codex = try std.fs.path.join(
        arena,
        &.{
            try fetchPackage(ctx, codex_pin),
            "package",
            "vendor",
            "x86_64-unknown-linux-musl",
            "bin",
            "codex",
        },
    );
    try captureCodex(ctx, codex_pin, codex);
}

/// The `oracle.lock` row `name`: name, tarball URL, version, and npm integrity.
fn pin(lock: []const u8, name: []const u8) !Pin {
    var lines = std.mem.splitScalar(u8, lock, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const first = fields.next() orelse continue;
        if (!std.mem.eql(u8, first, name)) continue;
        return .{
            .name = name,
            .url = fields.next() orelse return error.BadLock,
            .version = fields.next() orelse return error.BadLock,
            .integrity = fields.next() orelse return error.BadLock,
        };
    }
    std.debug.print("oracle.lock has no row {s}\n", .{name});
    return error.BadLock;
}

fn download(ctx: Ctx, url: []const u8) ![]u8 {
    var body: Io.Writer.Allocating = .init(ctx.arena);
    const result = try ctx.client.fetch(
        .{ .location = .{ .url = url }, .response_writer = &body.writer },
    );
    if (result.status != .ok) {
        std.debug.print("GET {s}: {d}\n", .{ url, @backingInt(result.status) });
        return error.Download;
    }
    return body.written();
}

/// Downloads and unpacks the pinned tarball once into the cache, after checking its integrity.
/// Returns the directory it was unpacked into.
fn fetchPackage(ctx: Ctx, p: Pin) ![]const u8 {
    const dir = try std.fs.path.join(
        ctx.arena,
        &.{ ctx.work, try ctx.arena.print("{s}-{s}", .{ p.name, p.version }) },
    );
    const cwd = Io.Dir.cwd();
    const done = try std.fs.path.join(ctx.arena, &.{ dir, ".integrity" });
    if (cwd.readFileAlloc(ctx.io, done, ctx.arena, .limited(256))) |seen| {
        if (std.mem.eql(u8, seen, p.integrity)) return dir;
    } else |_| {}

    std.debug.print("fetching {s}\n", .{p.url});
    const bytes = try download(ctx, p.url);
    var digest: [64]u8 = undefined;
    std.crypto.hash.sha2.Sha512.hash(bytes, &digest, .{});
    var encoded: [std.base64.standard.Encoder.calcSize(64)]u8 = undefined;
    const integrity = try ctx.arena.print(
        "sha512-{s}",
        .{std.base64.standard.Encoder.encode(&encoded, &digest)},
    );
    if (!std.mem.eql(u8, integrity, p.integrity)) {
        std.debug.print(
            "{s}: integrity {s}, oracle.lock pins {s}\n",
            .{ p.url, integrity, p.integrity },
        );
        return error.Integrity;
    }

    cwd.deleteTree(ctx.io, dir) catch {};
    try cwd.createDirPath(ctx.io, dir);
    var out = try cwd.openDir(ctx.io, dir, .{});
    defer out.close(ctx.io);
    var input: Io.Reader = .fixed(bytes);
    const window = try ctx.arena.alloc(u8, std.compress.flate.max_window_len);
    var gunzip: std.compress.flate.Decompress = .init(&input, .gzip, window);
    try std.tar.extract(ctx.io, out, &gunzip.reader, .{});
    try cwd.writeFile(ctx.io, .{ .sub_path = done, .data = p.integrity });
    return dir;
}

const Run = struct {
    argv: []const []const u8,
    env: []const [2][]const u8 = &.{},
    /// Hook answers by event, as JSON, for a run over Claude Code's stream-json control protocol
    /// (`driveControl`). Empty for a plain run.
    control: []const u8 = "",
    /// The prompt a control run sends.
    prompt: []const u8 = "",
};

/// Runs each client command in turn in one fresh home and workspace, against one `zeptos-mock`, and
/// returns the parsed bodies of the POST requests they sent, in arrival order.
fn capture(
    ctx: Ctx,
    fixture: []const u8,
    base_env: []const u8,
    base_path: []const u8,
    runs: []const Run,
) ![]Value {
    const cwd = Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    ctx.io.random(&nonce);
    const base = try std.fs.path.join(
        ctx.arena,
        &.{ ctx.work, try ctx.arena.print("run-{x}", .{nonce}) },
    );
    const home = try std.fs.path.join(ctx.arena, &.{ base, "home" });
    const ws = try std.fs.path.join(ctx.arena, &.{ base, "ws" });
    const rec = try std.fs.path.join(ctx.arena, &.{ base, "rec" });
    for ([_][]const u8{ home, ws, rec }) |dir| try cwd.createDirPath(ctx.io, dir);
    defer cwd.deleteTree(ctx.io, base) catch {};

    var mock = try std.process.spawn(
        ctx.io,
        .{
            .argv = &.{ ctx.mock, "script", fixture, "--lenient", "--record", rec },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        },
    );
    var buffer: [64]u8 = undefined;
    var reader = mock.stdout.?.reader(ctx.io, &buffer);
    const line = try reader.interface.takeDelimiterExclusive('\n');
    const port = std.mem.trimEnd(u8, line["{\"port\":".len..], "}");

    for (runs) |run| {
        // A fixed environment, so a capture does not depend on the machine that runs it.
        var env: std.process.Environ.Map = .init(ctx.arena);
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("HOME", home);
        try env.put("CODEX_HOME", home);
        try env.put("TZ", "Etc/UTC");
        try env.put(base_env, try ctx.arena.print("http://127.0.0.1:{s}{s}", .{ port, base_path }));
        for (run.env) |pair| try env.put(pair[0], pair[1]);
        // Codex takes its base URL from a configuration argument, not the environment.
        const argv = try ctx.arena.alloc([]const u8, run.argv.len);
        for (run.argv, argv) |arg, *out| out.* = try std.mem.replaceOwned(
            u8,
            ctx.arena,
            arg,
            "{base}",
            env.get(base_env).?,
        );
        const control = run.control.len > 0;
        var child = try std.process.spawn(
            ctx.io,
            .{
                .argv = argv,
                .cwd = .{ .path = ws },
                .environ_map = &env,
                .stdin = if (control) .pipe else .ignore,
                .stdout = if (control) .pipe else .ignore,
                .stderr = .ignore,
            },
        );
        if (control) try driveControl(ctx, &child, run);
        _ = try child.wait(ctx.io);
    }
    mock.stdin.?.close(ctx.io);
    mock.stdin = null;
    _ = try mock.wait(ctx.io);

    var bodies: std.ArrayList(Value) = .empty;
    var n: usize = 0;
    while (true) : (n += 1) {
        const path = try std.fs.path.join(
            ctx.arena,
            &.{ rec, try ctx.arena.print("req-{d}.json", .{n}) },
        );
        const text = cwd.readFileAlloc(
            ctx.io,
            path,
            ctx.arena,
            .limited(64 << 20),
        ) catch |err| switch (err) {
            error.FileNotFound => break,
            else => return err,
        };
        const record = try std.json.parseFromSliceLeaky(Value, ctx.arena, text, .{});
        if (!std.mem.eql(u8, record.object.get("method").?.string, "POST")) continue;
        const body = record.object.get("body") orelse continue;
        try bodies.append(ctx.arena, switch (body) {
            .string => |s| try std.json.parseFromSliceLeaky(Value, ctx.arena, s, .{}),
            else => body,
        });
    }
    if (bodies.items.len == 0) {
        std.debug.print("{s}: the client sent no request\n", .{runs[0].argv[0]});
        return error.NoRequest;
    }
    return bodies.items;
}

fn get(value: Value, key: []const u8) Value {
    return value.object.get(key) orelse {
        std.debug.print("captured request lacks {s}\n", .{key});
        @panic("capture shape");
    };
}

fn tool(tools: Value, name: []const u8) !Value {
    for (tools.array.items) |t| if (std.mem.eql(u8, get(t, "name").string, name)) return t;
    std.debug.print("captured request lacks tool {s}\n", .{name});
    return error.CaptureShape;
}

/// Writes `value` as indented JSON with a final newline.
fn writeJson(ctx: Ctx, path: []const u8, value: anytype) !void {
    var out: Io.Writer.Allocating = .init(ctx.arena);
    try std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    try ctx.harness.writeFile(ctx.io, .{ .sub_path = path, .data = out.written() });
}

/// Writes `value` as compact JSON with no final newline, for a file the harness sends as is.
fn writeWire(ctx: Ctx, path: []const u8, value: anytype) !void {
    var out: Io.Writer.Allocating = .init(ctx.arena);
    try std.json.Stringify.value(value, .{}, &out.writer);
    try ctx.harness.writeFile(ctx.io, .{ .sub_path = path, .data = out.written() });
}

fn writeText(ctx: Ctx, path: []const u8, text: []const u8) !void {
    try ctx.harness.writeFile(ctx.io, .{ .sub_path = path, .data = text });
}

fn sha256(ctx: Ctx, bytes: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return ctx.arena.print("{x}", .{&digest});
}

fn claudeRun(
    ctx: Ctx,
    bin: []const u8,
    model: []const u8,
    extra: []const []const u8,
    prompt: []const u8,
) !Run {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(ctx.arena, bin);
    try argv.appendSlice(ctx.arena, &claude_flags);
    try argv.appendSlice(ctx.arena, &.{ "--model", model });
    try argv.appendSlice(ctx.arena, extra);
    try argv.appendSlice(ctx.arena, &.{ "--", prompt });
    return .{
        .argv = argv.items,
        .env = &.{
            .{ "ANTHROPIC_API_KEY", "sk-ant-capture" },
            // Without these, Claude Code fetches feature gates and the prompt differs between runs.
            .{ "DISABLE_TELEMETRY", "1" },
            .{ "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1" },
            // Keeps every tool's definition in the request instead of behind tool search.
            .{ "ENABLE_TOOL_SEARCH", "false" },
        },
    };
}

fn claudeCapture(ctx: Ctx, runs: []const Run) ![]Value {
    const fixture = try std.fs.path.join(
        ctx.arena,
        &.{ ctx.root, "tests", "fixtures", "anthropic", "hello.json" },
    );
    return capture(ctx, fixture, "ANTHROPIC_BASE_URL", "", runs);
}

/// Every text block of every message in a request, in order.
fn messageTexts(ctx: Ctx, body: Value) ![]const []const u8 {
    var texts: std.ArrayList([]const u8) = .empty;
    for (get(body, "messages").array.items) |message| switch (get(message, "content")) {
        .string => |s| try texts.append(ctx.arena, s),
        .array => |blocks| for (blocks.items) |block| if (block.object.get(
            "text",
        )) |t| try texts.append(ctx.arena, t.string),
        else => {},
    };
    return texts.items;
}

fn captureClaude(ctx: Ctx, p: Pin, bin: []const u8) !void {
    const persistless = [_][]const u8{ "--no-session-persistence", "--disable-slash-commands" };
    const default = (try claudeCapture(
        ctx,
        &.{try claudeRun(ctx, bin, "claude-opus-5-5", &persistless, "ping")},
    ))[0];
    var named_flags: std.ArrayList([]const u8) = .empty;
    try named_flags.appendSlice(ctx.arena, &persistless);
    try named_flags.appendSlice(
        ctx.arena,
        &.{ "--tools", try std.mem.join(ctx.arena, ",", &claude_named_tools) },
    );
    const named = (try claudeCapture(
        ctx,
        &.{try claudeRun(ctx, bin, "claude-opus-5-5", named_flags.items, "ping")},
    ))[0];

    // The system blocks after the billing header, which the harness writes per request.
    const system = get(default, "system").array.items;
    if (!std.mem.startsWith(
        u8,
        get(system[0], "text").string,
        "x-anthropic-billing-header:",
    )) return error.CaptureShape;
    try writeJson(ctx, "claude/claude-code-system.json", system[1..]);

    var tools: std.ArrayList(Value) = .empty;
    for (claude_default_tools) |name| try tools.append(
        ctx.arena,
        try tool(get(default, "tools"), name),
    );
    for (claude_named_tools) |name| try tools.append(
        ctx.arena,
        try tool(get(named, "tools"), name),
    );
    std.mem.sort(Value, tools.items, {}, struct {
        fn less(_: void, a: Value, b: Value) bool {
            return std.mem.lessThan(u8, get(a, "name").string, get(b, "name").string);
        }
    }.less);
    try writeJson(ctx, "claude/tools.json", tools.items);

    // Bypass permissions mode adds a Bash steer for some models and drops one Bash line for them.
    const bypass = "While bypass permissions mode is active:\n\n";
    const Steer = struct { model: []const u8, steer: []const u8 };
    var steers: std.ArrayList(Steer) = .empty;
    var dedicated: ?[]const u8 = null;
    const default_bash = get(try tool(get(default, "tools"), "Bash"), "description").string;
    for (claude_models) |model| {
        const body = (try claudeCapture(
            ctx,
            &.{
                try claudeRun(
                    ctx,
                    bin,
                    model,
                    &(persistless ++ [_][]const u8{"--dangerously-skip-permissions"}),
                    "ping",
                ),
            },
        ))[0];
        const steer = for (try messageTexts(ctx, body)) |text| {
            const at = std.mem.indexOf(u8, text, bypass) orelse continue;
            const rest = text[at + bypass.len ..];
            break rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
        } else continue;
        try steers.append(ctx.arena, .{ .model = model, .steer = steer });
        // The line the default Bash description has and this model's lacks.
        const bash = get(try tool(get(body, "tools"), "Bash"), "description").string;
        var lines = std.mem.splitScalar(u8, default_bash, '\n');
        while (lines.next()) |l| if (l.len > 0 and std.mem.indexOf(u8, bash, l) == null) {
            const line = l;
            if (dedicated) |seen| if (!std.mem.eql(u8, seen, line)) return error.CaptureShape;
            dedicated = line;
        };
    }
    try writeJson(
        ctx,
        "claude/bash-first.json",
        .{
            .bypass = bypass,
            .dedicated_tools = dedicated orelse return error.CaptureShape,
            .models = steers.items,
        },
    );

    // A summary request: a print-mode session, then `/compact` on it.
    const compact_bodies = try claudeCapture(ctx, &.{
        try claudeRun(ctx, bin, "claude-opus-5-5", &.{}, "ping"),
        try claudeRun(ctx, bin, "claude-opus-5-5", &.{"--continue"}, "/compact"),
    });
    // The first summary request. The mock's reply is no summary, so Claude Code asks again with
    // an added paragraph, which the harness does not send.
    const summary = for (compact_bodies) |body| {
        const texts = try messageTexts(ctx, body);
        const last = texts[texts.len - 1];
        if (std.mem.startsWith(u8, last, "CRITICAL: Respond with TEXT ONLY.")) break last;
    } else return error.CaptureShape;
    try writeText(ctx, "claude/compact.md", std.mem.trimEnd(u8, summary, "\n"));

    try captureStructuredOutput(ctx, bin);
    try captureMcpClaude(ctx, bin);
    try captureHooks(ctx, bin);
    try writeProvenance(
        ctx,
        "claude/upstream.json",
        p,
        bin,
        &.{
            "claude-code-system.json",
            "tools.json",
            "bash-first.json",
            "compact.md",
            "structured-output.json",
            "mcp.json",
            "hooks.json",
        },
        "claude",
    );
}

/// Speaks Claude Code's stream-json control protocol with `child`, as its Agent SDK does: it
/// registers one callback hook per event of `run.control`, sends `run.prompt`, answers each hook
/// callback with that event's answers in turn, the last for every later call, and closes stdin at
/// the result, which ends the client.
fn driveControl(ctx: Ctx, child: *std.process.Child, run: Run) !void {
    const answers = try std.json.parseFromSliceLeaky(
        std.json.ArrayHashMap([]const Value),
        ctx.arena,
        run.control,
        .{},
    );
    var out_buffer: [4096]u8 = undefined;
    var stdin = child.stdin.?.writerStreaming(ctx.io, &out_buffer);
    const w = &stdin.interface;
    try w.writeAll(
        "{\"type\":\"control_request\",\"request_id\":\"init\",\"request\":{\"subtype\":\"initia" ++
            "lize\",\"hooks\":{",
    );
    for (answers.map.keys(), 0..) |event, i| try w.print(
        "{s}\"{s}\":[{{\"matcher\":null,\"hookCallbackIds\":[\"{s}\"]}}]",
        .{ if (i == 0) "" else ",", event, event },
    );
    try w.writeAll("}}}\n");
    try w.flush();
    var calls = try ctx.arena.alloc(usize, answers.map.count());
    @memset(calls, 0);
    const Message = struct {
        type: []const u8,
        request_id: ?[]const u8 = null,
        request: ?struct { subtype: []const u8, callback_id: ?[]const u8 = null } = null,
        response: ?struct { request_id: ?[]const u8 = null } = null,
    };
    var in_buffer: [1 << 20]u8 = undefined;
    var stdout = child.stdout.?.readerStreaming(ctx.io, &in_buffer);
    while (try stdout.interface.takeDelimiter('\n')) |line| {
        const m = try std.json.parseFromSliceLeaky(
            Message,
            ctx.arena,
            line,
            .{ .ignore_unknown_fields = true },
        );
        if (std.mem.eql(u8, m.type, "control_response")) {
            const id = if (m.response) |r| r.request_id orelse "" else "";
            if (!std.mem.eql(u8, id, "init")) continue;
            try w.writeAll("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":");
            try std.json.Stringify.value(run.prompt, .{}, w);
            try w.writeAll("},\"parent_tool_use_id\":null,\"session_id\":\"\"}\n");
        } else if (std.mem.eql(u8, m.type, "control_request")) {
            const request = m.request orelse return error.CaptureShape;
            // Every other request, such as a permission, is answered with an empty success.
            var answer: Value = .{ .object = .empty };
            if (std.mem.eql(u8, request.subtype, "hook_callback")) {
                const event = request.callback_id orelse return error.CaptureShape;
                const index = answers.map.getIndex(event) orelse return error.CaptureShape;
                const list = answers.map.values()[index];
                answer = list[@min(calls[index], list.len - 1)];
                calls[index] += 1;
            }
            try w.writeAll(
                "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_" ++
                    "id\":",
            );
            try std.json.Stringify.value(m.request_id orelse "", .{}, w);
            try w.writeAll(",\"response\":");
            try std.json.Stringify.value(answer, .{}, w);
            try w.writeAll("}}\n");
        } else if (std.mem.eql(u8, m.type, "result")) break;
        try w.flush();
    }
    child.stdin.?.close(ctx.io);
    child.stdin = null;
}

/// The answers of the hook capture's first run: context before a Bash call, a block and context
/// after it, and a Stop block once. Each value names the text it stands for.
const hook_answers =
    \\{"PreToolUse":[{"hookSpecificOutput":
    \\  {"hookEventName":"PreToolUse","additionalContext":"CTX-PRE"}}],
    \\"PostToolUse":[{"decision":"block","reason":"POST-BLOCK","hookSpecificOutput":
    \\  {"hookEventName":"PostToolUse","additionalContext":"CTX-POST"}}],
    \\"Stop":[{"decision":"block","reason":"STOP-REASON"},{}]}
;
/// The answers of the second run: a PreToolUse deny.
const hook_deny_answers =
    \\{"PreToolUse":[{"hookSpecificOutput":{"hookEventName":"PreToolUse",
    \\  "permissionDecision":"deny","permissionDecisionReason":"DENY-REASON"}}]}
;

/// The POST bodies of one Claude Code run over its control protocol against `bash-echo.json`,
/// whose hooks answer with `answers`.
fn controlCapture(ctx: Ctx, bin: []const u8, answers: []const u8) ![]Value {
    const fixture = try std.fs.path.join(
        ctx.arena,
        &.{ ctx.root, "tests", "fixtures", "zeptos", "bash-echo.json" },
    );
    var run = try claudeRun(
        ctx,
        bin,
        "claude-opus-5-5",
        &.{
            "--permission-mode",
            "bypassPermissions",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
            "--verbose",
        },
        "",
    );
    // A control run takes its prompt over stdin, so the argument list ends at the flags.
    run.argv = run.argv[0 .. run.argv.len - 2];
    run.prompt = "Say hi with Bash";
    run.control = answers;
    return capture(ctx, fixture, "ANTHROPIC_BASE_URL", "", &.{run});
}

/// Claude Code's hook texts, from two runs over its control protocol against `bash-echo.json`.
/// The first run's round system message holds the context and block texts and their separator,
/// and its Stop block adds the feedback message and the Stop label. The second run's denied Bash
/// result holds the deny text. Each placeholder replaces the answer value that stands for it.
fn captureHooks(ctx: Ctx, bin: []const u8) !void {
    const bodies = try controlCapture(ctx, bin, hook_answers);
    if (bodies.len < 3) return error.CaptureShape;
    const denied_bodies = try controlCapture(ctx, bin, hook_deny_answers);
    if (denied_bodies.len < 2) return error.CaptureShape;

    const round = for (try messageTexts(ctx, bodies[1])) |text| {
        if (std.mem.startsWith(u8, text, "PreToolUse:Bash")) break text;
    } else return error.CaptureShape;
    const pre_end = std.mem.indexOf(u8, round, "CTX-PRE").? + "CTX-PRE".len;
    const post_at = std.mem.indexOf(u8, round, "PostToolUse:Bash") orelse return error.CaptureShape;
    const block_end = (std.mem.indexOf(
        u8,
        round,
        "POST-BLOCK",
    ) orelse return error.CaptureShape) + "POST-BLOCK".len;
    const texts = try messageTexts(ctx, bodies[2]);
    const feedback = for (texts) |text| {
        if (std.mem.indexOf(u8, text, "Stop hook feedback") != null) break text;
    } else return error.CaptureShape;
    const stop = for (texts) |text| {
        if (std.mem.startsWith(u8, text, "Stop:")) break text;
    } else return error.CaptureShape;
    const denied = toolResult(denied_bodies[1], null) orelse return error.CaptureShape;
    try writeJson(ctx, "claude/hooks.json", .{
        .context = try template(
            ctx,
            round[0..pre_end],
            &.{ .{ "PreToolUse:Bash", "{label}" }, .{ "CTX-PRE", "{context}" } },
        ),
        .blocking = try template(
            ctx,
            round[post_at..block_end],
            &.{ .{ "PostToolUse:Bash", "{label}" }, .{ "POST-BLOCK", "{reason}" } },
        ),
        .denied = try template(
            ctx,
            denied,
            &.{ .{ "PreToolUse:Bash", "{label}" }, .{ "DENY-REASON", "{reason}" } },
        ),
        .stop_label = stop[0 .. std.mem.indexOf(
            u8,
            stop,
            " hook ",
        ) orelse return error.CaptureShape],
        .feedback = try template(ctx, feedback, &.{.{ "STOP-REASON", "{reason}" }}),
        .separator = round[pre_end..post_at],
    });
}

/// The schema the structured output capture asks for, which the fixture's calls answer.
const structured_schema = "{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\"}," ++
    "\"population\":{\"type\":\"integer\"}},\"required\":[\"city\",\"population\"],\"additionalP" ++
    "roperties\":false}";

/// Runs `--json-schema` against `structured-output.json`, which replies with text, then an
/// invalid `StructuredOutput` call, then a valid one, and a `--continue` turn after it. The
/// second request carries the enforcement message, the third the invalid call's error, and the
/// fourth the valid call's result.
fn captureStructuredOutput(ctx: Ctx, bin: []const u8) !void {
    const fixture = try std.fs.path.join(
        ctx.arena,
        &.{ ctx.root, "tests", "fixtures", "anthropic", "structured-output.json" },
    );
    const flags = [_][]const u8{ "--json-schema", structured_schema };
    const bodies = try capture(ctx, fixture, "ANTHROPIC_BASE_URL", "", &.{
        try claudeRun(ctx, bin, "claude-opus-5-5", &flags, "Capital of France?"),
        try claudeRun(
            ctx,
            bin,
            "claude-opus-5-5",
            &(flags ++ [_][]const u8{"--continue"}),
            "again",
        ),
    });
    if (bodies.len < 4) return error.CaptureShape;
    const declared = try tool(get(bodies[0], "tools"), "StructuredOutput");
    const texts = try messageTexts(ctx, bodies[1]);
    const enforce = texts[texts.len - 1];
    const mismatch = toolResult(bodies[2], null) orelse return error.CaptureShape;
    const at = std.mem.indexOf(u8, mismatch, "/population:") orelse return error.CaptureShape;
    // The resumed transcript holds the valid call's result as its own user message.
    const accepted = toolResult(bodies[3], "toolu_01Good") orelse return error.CaptureShape;
    try writeJson(ctx, "claude/structured-output.json", .{
        .description = get(declared, "description").string,
        .enforce = enforce,
        .mismatch = mismatch[0..at],
        .accepted = accepted,
    });
}

/// The text of the last `tool_result` block in a request, or of the one answering `id`.
fn toolResult(request: Value, id: ?[]const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (get(request, "messages").array.items) |message| switch (get(message, "content")) {
        .array => |blocks| for (blocks.items) |block| {
            const t = block.object.get("type") orelse continue;
            if (!std.mem.eql(u8, t.string, "tool_result")) continue;
            if (id) |want| if (!std.mem.eql(u8, get(block, "tool_use_id").string, want)) continue;
            found = get(block, "content").string;
        },
        else => {},
    };
    return found;
}

fn codexRun(ctx: Ctx, bin: []const u8, model: []const u8, extra: []const []const u8) !Run {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(
        ctx.arena,
        &.{
            bin,
            "exec",
            "--skip-git-repo-check",
            "-s",
            "danger-full-access",
            "-m",
            model,
            "-c",
            "model_provider=capture",
        },
    );
    try argv.appendSlice(
        ctx.arena,
        &.{
            "-c",
            "model_providers.capture={name=\"capture\",base_url=\"{base}\",wire_api=\"responses" ++
                "\",env_key=\"OPENAI_API_KEY\",request_max_retries=0,stream_max_retries=0}",
        },
    );
    try argv.appendSlice(ctx.arena, extra);
    try argv.append(ctx.arena, "ping");
    return .{ .argv = argv.items, .env = &.{.{ "OPENAI_API_KEY", "sk-capture" }} };
}

fn codexCapture(ctx: Ctx, bin: []const u8, model: []const u8, extra: []const []const u8) !Value {
    const fixture = try std.fs.path.join(
        ctx.arena,
        &.{ ctx.root, "tests", "fixtures", "openai", "hello.json" },
    );
    const bodies = try capture(
        ctx,
        fixture,
        "ZEPTOS_CAPTURE_BASE_URL",
        "/v1",
        &.{try codexRun(ctx, bin, model, extra)},
    );
    return bodies[0];
}

/// The summary `tests/fixtures/zeptos/capture-codex-compact.json` answers Codex's compaction with.
const capture_summary = "The user asked to print hi, and the assistant ran echo hi, which " ++
    "printed hi.";

/// The text of the last input item of a Responses body.
fn lastInputText(body: Value) []const u8 {
    const items = get(body, "input").array.items;
    return get(get(items[items.len - 1], "content").array.items[0], "text").string;
}

fn developerTexts(ctx: Ctx, body: Value) ![]const []const u8 {
    var texts: std.ArrayList([]const u8) = .empty;
    for (get(body, "input").array.items) |item| {
        const role = item.object.get("role") orelse continue;
        if (!std.mem.eql(u8, role.string, "developer")) continue;
        const content = item.object.get("content") orelse continue;
        for (content.array.items) |block| if (block.object.get("text")) |t| try texts.append(
            ctx.arena,
            t.string,
        );
    }
    return texts.items;
}

fn captureCodex(ctx: Ctx, p: Pin, bin: []const u8) !void {
    var files: std.ArrayList([]const u8) = .empty;

    // A model Codex does not know: the default base prompt and the direct catalog.
    const custom = try codexCapture(ctx, bin, "zc-capture-model", &.{});
    try writeText(ctx, "codex/codex-unknown-model.md", (try developerTexts(ctx, custom))[0]);
    try files.append(ctx.arena, "codex-unknown-model.md");
    // The workspace serves `exec_command` alone of Codex's direct tools, and only some of its
    // parameters.
    var exec_command = try tool(get(custom, "tools"), "exec_command");
    var parameters = get(exec_command, "parameters");
    const properties = get(parameters, "properties").object;
    var served_properties: std.json.ObjectMap = .empty;
    for (properties.keys(), properties.values()) |key, value| {
        for (exec_command_served) |served| if (std.mem.eql(
            u8,
            key,
            served,
        )) try served_properties.put(ctx.arena, key, value);
    }
    // Replacing an existing key's value writes through to the request's own map.
    try parameters.object.put(ctx.arena, "properties", .{ .object = served_properties });
    try exec_command.object.put(ctx.arena, "parameters", parameters);
    try writeWire(ctx, "codex/tools.json", &[_]Value{exec_command});
    try files.append(ctx.arena, "tools.json");

    // Each known model: its base prompt, its reasoning settings, and the Code Mode catalog.
    const Model = struct {
        model: []const u8,
        file: []const u8,
        effort: ?[]const u8,
        summary: ?[]const u8,
    };
    var models: std.ArrayList(Model) = .empty;
    var prompts: std.ArrayList([2][]const u8) = .empty; // text, file
    var code_tools: ?Value = null;
    var apply_patch_description: ?[]const u8 = null;
    for (codex_models) |model| {
        const body = try codexCapture(ctx, bin, model, &.{});
        const base = try withoutSection(
            ctx,
            (try developerTexts(ctx, body))[0],
            "# Plugins and Apps",
        );
        const file = for (prompts.items) |seen| {
            if (std.mem.eql(u8, seen[0], base)) break seen[1];
        } else blk: {
            const file = try ctx.arena.print("known-{s}.md", .{model});
            try writeText(ctx, try ctx.arena.print("codex/{s}", .{file}), base);
            try files.append(ctx.arena, file);
            try prompts.append(ctx.arena, .{ base, file });
            break :blk file;
        };
        const reasoning = body.object.get("reasoning");
        const field = struct {
            fn f(r: ?Value, key: []const u8) ?[]const u8 {
                const v = (r orelse return null).object.get(key) orelse return null;
                return if (v == .string) v.string else null;
            }
        }.f;
        try models.append(
            ctx.arena,
            .{
                .model = model,
                .file = file,
                .effort = field(reasoning, "effort"),
                .summary = field(reasoning, "summary"),
            },
        );

        if (code_tools == null) {
            const namespace = get(get(body, "input").array.items[0], "tools").array.items[0];
            var kept: std.ArrayList(Value) = .empty;
            for ([_][]const u8{ "exec", "wait" }) |name| {
                var t = try tool(get(namespace, "tools"), name);
                if (std.mem.eql(u8, name, "exec")) {
                    const description = get(t, "description").string;
                    apply_patch_description = try nestedSection(description, "apply_patch");
                    try t.object.put(
                        ctx.arena,
                        "description",
                        .{ .string = try keepSections(ctx, description) },
                    );
                }
                try kept.append(ctx.arena, t);
            }
            code_tools = .{ .array = .fromOwnedSlice(ctx.arena, kept.items) };
        }
    }
    try writeWire(ctx, "codex/code-tools.json", code_tools.?);
    try files.append(ctx.arena, "code-tools.json");

    // The freeform `apply_patch` of a known model's direct catalog: Codex's description and its
    // grammar file.
    const lark = try download(
        ctx,
        try ctx.arena.print(
            "https://raw.githubusercontent.com/openai/codex/{s}/codex-rs/core/assets/tools/apply" ++
                "_patch.lark",
            .{p.version},
        ),
    );
    try writeWire(ctx, "codex/apply-patch.json", .{
        .type = "custom",
        .name = "apply_patch",
        .description = apply_patch_description.?,
        .format = .{ .type = "grammar", .syntax = "lark", .definition = lark },
    });
    try files.append(ctx.arena, "apply-patch.json");

    // The permission texts, from the same tag.
    for ([_][2][]const u8{
        .{
            "danger_full_access.md",
            "codex-rs/prompts/templates/permissions/sandbox_mode/danger_full_access.md",
        },
        .{ "never.md", "codex-rs/prompts/templates/permissions/approval_policy/never.md" },
    }) |entry| {
        const text = try download(
            ctx,
            try ctx.arena.print(
                "https://raw.githubusercontent.com/openai/codex/{s}/{s}",
                .{ p.version, entry[1] },
            ),
        );
        try writeText(ctx, try ctx.arena.print("codex/{s}", .{entry[0]}), text);
        try files.append(ctx.arena, entry[0]);
    }

    // The local summary of a compaction: the prompt Codex appends to the conversation, and the
    // prefix of the summary message the next request carries. The script's first reply reports
    // 50,000 input tokens and calls a tool, past the 10,000 token limit set here, so Codex compacts
    // in the middle of the turn, and the second reply is the summary.
    const compact_fixture = try std.fs.path.join(
        ctx.arena,
        &.{ ctx.root, "tests", "fixtures", "zeptos", "capture-codex-compact.json" },
    );
    const compact_run = try codexRun(
        ctx,
        bin,
        "zc-capture-model",
        &.{ "-c", "model_context_window=200000", "-c", "model_auto_compact_token_limit=10000" },
    );
    const compacted = try capture(
        ctx,
        compact_fixture,
        "ZEPTOS_CAPTURE_BASE_URL",
        "/v1",
        &.{compact_run},
    );
    if (compacted.len < 3) return error.NoCompaction;
    try writeText(ctx, "codex/compact-prompt.md", lastInputText(compacted[1]));
    try files.append(ctx.arena, "compact-prompt.md");
    const summary_message = lastInputText(compacted[2]);
    const summary_at = std.mem.indexOf(
        u8,
        summary_message,
        "\n" ++ capture_summary,
    ) orelse return error.NoCompaction;
    try writeText(ctx, "codex/summary-prefix.md", summary_message[0..summary_at]);
    try files.append(ctx.arena, "summary-prefix.md");

    try writeJson(ctx, "codex/models.json", models.items);
    try files.append(ctx.arena, "models.json");
    try captureMcpCodex(ctx, bin);
    try files.append(ctx.arena, "mcp.json");
    try writeProvenance(ctx, "codex/upstream.json", p, bin, files.items, "codex");
}

/// The text of the nested tool section `### `name`` of Code Mode's `exec` description, up to its
/// first blank line: the tool's own description.
fn nestedSection(description: []const u8, name: []const u8) ![]const u8 {
    var heading_buffer: [64]u8 = undefined;
    const heading = try std.fmt.bufPrint(&heading_buffer, "### `{s}`\n", .{name});
    const at = std.mem.indexOf(u8, description, heading) orelse return error.CaptureShape;
    const rest = description[at + heading.len ..];
    return rest[0 .. std.mem.indexOf(u8, rest, "\n") orelse rest.len];
}

/// `text` without the top-level section that `heading` opens, which runs to the next `# `
/// heading or to the end. A text without the section is returned whole.
fn withoutSection(ctx: Ctx, text: []const u8, heading: []const u8) ![]const u8 {
    const marker = try ctx.arena.print("\n{s}\n", .{heading});
    const at = std.mem.indexOf(u8, text, marker) orelse return text;
    const next = std.mem.indexOfPos(
        u8,
        text,
        at + marker.len,
        "\n# ",
    ) orelse return std.mem.trimEnd(u8, text[0..at], "\n");
    return std.mem.concat(ctx.arena, u8, &.{ text[0..at], text[next..] });
}

/// `exec`'s description with only the nested tool sections zeptos serves. Each section starts at a
/// `### ` heading and runs to the next `### ` or `## ` heading or to the end. A `## ` heading opens
/// a namespace of tools zeptos does not serve, so it and its sections go.
fn keepSections(ctx: Ctx, description: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at = std.mem.indexOf(u8, description, "\n### `") orelse return error.CaptureShape;
    try out.appendSlice(ctx.arena, description[0 .. at + 1]);
    while (at < description.len) {
        const start = at + 1;
        const next = nextHeading(description, start);
        const section = description[start..@min(next + 1, description.len)];
        at = next;
        if (!std.mem.startsWith(u8, section, "### `")) continue;
        const name_end = std.mem.indexOfScalarPos(
            u8,
            section,
            5,
            '`',
        ) orelse return error.CaptureShape;
        const name = section[5..name_end];
        for (code_mode_served) |served| if (std.mem.eql(u8, name, served)) try out.appendSlice(
            ctx.arena,
            section,
        );
    }
    return std.mem.trimEnd(u8, out.items, "\n");
}

/// The newline before the next `### ` or `## ` heading after `from`, or the end.
fn nextHeading(text: []const u8, from: usize) usize {
    const tool_at = std.mem.indexOfPos(u8, text, from, "\n### `") orelse text.len;
    const namespace = std.mem.indexOfPos(u8, text, from, "\n## ") orelse text.len;
    return @min(tool_at, namespace);
}

fn writeProvenance(
    ctx: Ctx,
    path: []const u8,
    p: Pin,
    bin: []const u8,
    files: []const []const u8,
    dir: []const u8,
) !void {
    const executable = try Io.Dir.cwd().readFileAlloc(ctx.io, bin, ctx.arena, .limited(1 << 30));
    const File = struct { file: []const u8, sha256: []const u8 };
    var entries: std.ArrayList(File) = .empty;
    for (files) |file| {
        const bytes = try ctx.harness.readFileAlloc(
            ctx.io,
            try std.fs.path.join(ctx.arena, &.{ dir, file }),
            ctx.arena,
            .limited(16 << 20),
        );
        try entries.append(ctx.arena, .{ .file = file, .sha256 = try sha256(ctx, bytes) });
    }
    try writeJson(ctx, path, .{
        .tarball = p.url,
        .version = p.version,
        .integrity = p.integrity,
        .executable_sha256 = try sha256(ctx, executable),
        .command = "zig build capture",
        .files = entries.items,
    });
}

/// The two MCP servers of the MCP captures, both `zeptos-mock mcp`: `alpha` replays the modern
/// reference server and `beta` the legacy one. Each client's configuration names `beta` first,
/// so the capture shows the order the client gives them.
const McpServers = struct {
    /// The absolute path of `zeptos-mock`, since each client runs in its own working directory.
    mock: []const u8,
    alpha: []const u8,
    beta: []const u8,
    /// The instructions each server's discovery or `initialize` returned.
    alpha_instructions: []const u8,
    beta_instructions: []const u8,
};

fn mcpServers(ctx: Ctx) !McpServers {
    const cwd = Io.Dir.cwd();
    const alpha = try cwd.realPathFileAlloc(
        ctx.io,
        try std.fs.path.join(
            ctx.arena,
            &.{ ctx.root, "tests", "fixtures", "mcp", "everything-stdio.json" },
        ),
        ctx.arena,
    );
    const beta = try cwd.realPathFileAlloc(
        ctx.io,
        try std.fs.path.join(
            ctx.arena,
            &.{ ctx.root, "tests", "fixtures", "mcp", "legacy-stdio.json" },
        ),
        ctx.arena,
    );
    return .{
        .mock = try cwd.realPathFileAlloc(ctx.io, ctx.mock, ctx.arena),
        .alpha = alpha,
        .beta = beta,
        .alpha_instructions = try mcpInstructions(ctx, alpha),
        .beta_instructions = try mcpInstructions(ctx, beta),
    };
}

/// The instructions of the first opening exchange that succeeded in an MCP fixture.
fn mcpInstructions(ctx: Ctx, path: []const u8) ![]const u8 {
    const text = try Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(64 << 20));
    const fixture = try std.json.parseFromSliceLeaky(Value, ctx.arena, text, .{});
    for (get(fixture, "exchanges").array.items) |exchange| {
        const response = exchange.object.get("response") orelse continue;
        if (response != .object) continue;
        const result = response.object.get("result") orelse continue;
        const instructions = result.object.get("instructions") orelse continue;
        return instructions.string;
    }
    return error.CaptureShape;
}

/// `text` with each value replaced by its placeholder, each value found exactly once.
fn template(ctx: Ctx, text: []const u8, pairs: []const [2][]const u8) ![]const u8 {
    var out = text;
    for (pairs) |pair| {
        if (std.mem.count(u8, out, pair[0]) != 1) {
            std.debug.print("expected one {s} in {s}\n", .{ pair[0], out });
            return error.CaptureShape;
        }
        out = try std.mem.replaceOwned(u8, ctx.arena, out, pair[0], pair[1]);
    }
    return out;
}

/// The content of the `tool_result` block that answers `id`, as a string or an array of blocks.
fn toolResultValue(request: Value, id: []const u8) !Value {
    const last = get(request, "messages").array.items;
    for (get(last[last.len - 1], "content").array.items) |block| {
        const t = block.object.get("type") orelse continue;
        if (!std.mem.eql(u8, t.string, "tool_result")) continue;
        if (std.mem.eql(u8, get(block, "tool_use_id").string, id)) return get(block, "content");
    }
    return error.CaptureShape;
}

/// The first text block of a result that starts with `prefix`.
fn blockText(content: Value, prefix: []const u8) ![]const u8 {
    for (content.array.items) |block| if (block.object.get("text")) |t| {
        if (std.mem.startsWith(u8, t.string, prefix)) return t.string;
    };
    return error.CaptureShape;
}

/// The result block of `tool` in an MCP fixture's modern era whose type is `kind`.
fn fixtureBlock(ctx: Ctx, path: []const u8, tool_name: []const u8, kind: []const u8) !Value {
    const text = try Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(64 << 20));
    const fixture = try std.json.parseFromSliceLeaky(Value, ctx.arena, text, .{});
    for (get(fixture, "exchanges").array.items) |exchange| {
        const params = get(exchange, "request").object.get("params") orelse continue;
        const name = params.object.get("name") orelse continue;
        if (!std.mem.eql(u8, name.string, tool_name)) continue;
        for (get(get(get(exchange, "response"), "result"), "content").array.items) |block| {
            if (std.mem.eql(u8, get(block, "type").string, kind)) return block;
        }
    }
    return error.CaptureShape;
}

/// Writes `value` as indented JSON under `tests/oracle`, for checks that compare zeptos with the
/// client's own framing.
fn writeOracle(ctx: Ctx, path: []const u8, value: anytype) !void {
    var out: Io.Writer.Allocating = .init(ctx.arena);
    try std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    const full = try std.fs.path.join(ctx.arena, &.{ ctx.root, "tests", "oracle", path });
    try Io.Dir.cwd().createDirPath(ctx.io, std.fs.path.dirname(full).?);
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = full, .data = out.written() });
}

/// Runs Claude Code with both MCP servers against `zeptos/mcp-claude.json`, whose first reply calls
/// ten MCP tools. Writes the texts the harness frames MCP with to `claude/mcp.json`, and the tool
/// definitions and results Claude Code sent to `tests/oracle/claude-code/mcp.json`, with the path
/// of the image note Claude Code adds after an image replaced by `<path>`.
fn captureMcpClaude(ctx: Ctx, bin: []const u8) !void {
    const servers = try mcpServers(ctx);
    const config = try ctx.arena.print(
        "{{\"mcpServers\":{{\"beta\":{{\"command\":\"{s}\",\"args\":[\"mcp\",\"{s}\"]}}," ++
            "\"alpha\":{{\"command\":\"{s}\",\"args\":[\"mcp\",\"{s}\"]}}}}}}",
        .{ servers.mock, servers.beta, servers.mock, servers.alpha },
    );
    const fixture = try std.fs.path.join(
        ctx.arena,
        &.{ ctx.root, "tests", "fixtures", "zeptos", "mcp-claude.json" },
    );
    const flags = [_][]const u8{
        "--mcp-config",
        config,
        "--dangerously-skip-permissions",
        "--no-session-persistence",
    };
    const bodies = try capture(
        ctx,
        fixture,
        "ANTHROPIC_BASE_URL",
        "",
        &.{try claudeRun(ctx, bin, "claude-opus-5-5", &flags, "ping")},
    );
    if (bodies.len < 2) return error.CaptureShape;

    // The server instructions section of the environment message, sorted by server name.
    const heading_start = "# MCP Server Instructions\n\n";
    const environment = for (try messageTexts(ctx, bodies[0])) |text| {
        if (std.mem.indexOf(u8, text, heading_start) != null) break text;
    } else return error.CaptureShape;
    const at = std.mem.indexOf(u8, environment, heading_start).?;
    const first = std.mem.indexOfPos(
        u8,
        environment,
        at,
        "## alpha\n",
    ) orelse return error.CaptureShape;
    const heading = environment[at..first];
    const join = "\n\n";
    const section = try std.mem.concat(
        ctx.arena,
        u8,
        &.{
            heading,
            "## alpha\n",
            servers.alpha_instructions,
            join,
            "## beta\n",
            servers.beta_instructions,
            join,
        },
    );
    if (std.mem.indexOf(u8, environment, section) == null) return error.CaptureShape;

    const link = try fixtureBlock(ctx, servers.alpha, "get-resource-links", "resource_link");
    const linked = try blockText(try toolResultValue(bodies[1], "toolu_06Mcp"), "[Resource link: ");
    const embedded = try fixtureBlock(ctx, servers.alpha, "get-resource-reference", "resource");
    const resource = get(embedded, "resource");
    const quoted = try blockText(try toolResultValue(bodies[1], "toolu_07Mcp"), "[Resource from ");
    const missing = try toolResultValue(bodies[1], "toolu_08Mcp");
    try writeJson(ctx, "claude/mcp.json", .{
        .heading = heading,
        .server = "## {server}\n",
        .join = join,
        .resource_link = try template(ctx, linked, &.{
            .{ get(link, "name").string, "{name}" },
            .{ get(link, "uri").string, "{uri}" },
            .{ get(link, "description").string, "{description}" },
        }),
        .resource = try template(ctx, quoted, &.{
            .{ get(resource, "text").string, "{text}" },
            .{ get(resource, "uri").string, "{uri}" },
            .{ "alpha", "{server}" },
        }),
        .no_tool = try template(ctx, missing.string, &.{.{ "mcp__alpha__no-such-tool", "{name}" }}),
    });

    var tools: std.ArrayList(Value) = .empty;
    for (get(bodies[0], "tools").array.items) |t| {
        if (std.mem.startsWith(u8, get(t, "name").string, "mcp__")) try tools.append(ctx.arena, t);
    }
    const Result = struct { id: []const u8, is_error: bool, content: Value };
    var results: std.ArrayList(Result) = .empty;
    for (0..10) |i| {
        const id = try ctx.arena.print("toolu_0{d}Mcp", .{i});
        const content = try toolResultValue(bodies[1], id);
        if (content == .array) for (content.array.items) |*block| if (block.object.getPtr(
            "text",
        )) |t| {
            if (std.mem.startsWith(u8, t.string, "[Image: source: ")) t.* = .{
                .string = "[Image: source: <path>]",
            };
        };
        const messages = get(bodies[1], "messages").array.items;
        const is_error = for (get(messages[messages.len - 1], "content").array.items) |block| {
            const use = block.object.get("tool_use_id") orelse continue;
            if (!std.mem.eql(u8, use.string, id)) continue;
            const flag = block.object.get("is_error") orelse break false;
            break flag == .bool and flag.bool;
        } else false;
        try results.append(ctx.arena, .{ .id = id, .is_error = is_error, .content = content });
    }
    try writeOracle(
        ctx,
        "claude-code/mcp.json",
        .{ .tools = tools.items, .results = results.items },
    );
}

/// `text` with the number after each `Wall time: ` or `Wall time ` replaced by `<seconds>`, since
/// it is the client's own clock.
fn withoutWallTime(ctx: Ctx, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.indexOf(u8, rest, "Wall time")) |at| {
        var end = at + "Wall time".len;
        if (end < rest.len and rest[end] == ':') end += 1;
        if (end < rest.len and rest[end] == ' ') end += 1;
        try out.appendSlice(ctx.arena, rest[0..end]);
        var digits = end;
        while (digits < rest.len and (std.ascii.isDigit(
            rest[digits],
        ) or rest[digits] == '.')) digits += 1;
        if (digits > end) try out.appendSlice(ctx.arena, "<seconds>");
        rest = rest[digits..];
    }
    try out.appendSlice(ctx.arena, rest);
    return out.items;
}

/// A Responses tool output, a string or an array of input items, with its wall times replaced.
fn outputWithoutWallTime(ctx: Ctx, output: Value) !Value {
    switch (output) {
        .string => |s| return .{ .string = try withoutWallTime(ctx, s) },
        .array => |items| for (items.items) |*item| if (item.object.getPtr("text")) |t| {
            t.* = .{ .string = try withoutWallTime(ctx, t.string) };
        },
        else => return error.CaptureShape,
    }
    return output;
}

/// The outputs of a request's `type` items, in order.
fn outputs(ctx: Ctx, body: Value, kind: []const u8) ![]Value {
    var list: std.ArrayList(Value) = .empty;
    for (get(body, "input").array.items) |item| {
        const t = item.object.get("type") orelse continue;
        if (!std.mem.eql(u8, t.string, kind)) continue;
        try list.append(ctx.arena, try outputWithoutWallTime(ctx, get(item, "output")));
    }
    return list.items;
}

/// Runs Codex CLI with both MCP servers: an unknown model against `zeptos/mcp-codex.json`, whose
/// first reply calls ten MCP tools directly, and `gpt-6.1-sol` against `zeptos/mcp-codex-cell.json`,
/// whose Code Mode cell reads `ALL_TOOLS` and calls the same tools. Writes the texts the harness
/// frames MCP with to `codex/mcp.json`, and the namespace tools and outputs Codex sent to
/// `tests/oracle/codex/mcp.json`, with wall times replaced by `<seconds>`.
fn captureMcpCodex(ctx: Ctx, bin: []const u8) !void {
    const servers = try mcpServers(ctx);
    const flags = [_][]const u8{
        "-c",
        try ctx.arena.print(
            "mcp_servers.beta={{command=\"{s}\",args=[\"mcp\",\"{s}\"]}}",
            .{ servers.mock, servers.beta },
        ),
        "-c",
        try ctx.arena.print(
            "mcp_servers.alpha={{command=\"{s}\",args=[\"mcp\",\"{s}\"]}}",
            .{ servers.mock, servers.alpha },
        ),
    };
    const direct_fixture = try std.fs.path.join(
        ctx.arena,
        &.{ ctx.root, "tests", "fixtures", "zeptos", "mcp-codex.json" },
    );
    const direct = try capture(
        ctx,
        direct_fixture,
        "ZEPTOS_CAPTURE_BASE_URL",
        "/v1",
        &.{try codexRun(ctx, bin, "zc-capture-model", &flags)},
    );
    const cell_fixture = try std.fs.path.join(
        ctx.arena,
        &.{ ctx.root, "tests", "fixtures", "zeptos", "mcp-codex-cell.json" },
    );
    const cell = try capture(
        ctx,
        cell_fixture,
        "ZEPTOS_CAPTURE_BASE_URL",
        "/v1",
        &.{try codexRun(ctx, bin, "gpt-6.1-sol", &flags)},
    );
    if (direct.len < 2 or cell.len < 2) return error.CaptureShape;

    var namespaces: std.ArrayList(Value) = .empty;
    for (get(direct[0], "tools").array.items) |t| {
        const kind = t.object.get("type") orelse continue;
        if (!std.mem.eql(u8, kind.string, "namespace")) continue;
        if (std.mem.startsWith(u8, get(t, "name").string, "mcp__")) try namespaces.append(
            ctx.arena,
            t,
        );
    }
    if (namespaces.items.len != 2) return error.CaptureShape;
    const alpha = for (namespaces.items) |n| {
        if (std.mem.eql(u8, get(n, "name").string, "mcp__alpha")) break n;
    } else return error.CaptureShape;
    const instructions = std.mem.trim(u8, servers.alpha_instructions, " \n");
    if (!std.mem.eql(u8, get(alpha, "description").string, instructions)) return error.CaptureShape;

    const direct_outputs = try outputs(ctx, direct[1], "function_call_output");
    const cell_outputs = try outputs(ctx, cell[1], "custom_tool_call_output");
    if (direct_outputs.len != 10 or cell_outputs.len != 1) return error.CaptureShape;
    const echoed = get(direct_outputs[0].array.items[0], "text").string;
    // The cell's second text item holds the `ALL_TOOLS` entries of both servers' `echo`.
    const listed = get(cell_outputs[0].array.items[1], "text").string;
    const entries = try std.json.parseFromSliceLeaky(Value, ctx.arena, listed, .{});
    const entry = get(entries.array.items[0], "description").string;
    const declaration = std.mem.indexOf(
        u8,
        entry,
        "exec tool declaration:",
    ) orelse return error.CaptureShape;
    try writeJson(ctx, "codex/mcp.json", .{
        .output = try template(ctx, echoed, &.{.{ "<seconds>", "{seconds}" }}),
        .unsupported_call = try template(ctx, direct_outputs[8].string, &.{
            .{ "mcp__alpha", "{namespace}" },
            .{ "no_such_tool", "{name}" },
        }),
        .all_tools = try template(ctx, entry, &.{
            .{ entry[declaration..], "{declaration}" },
            .{ "Echoes back the input string", "{description}" },
            .{ instructions, "{instructions}" },
        }),
    });
    try writeOracle(ctx, "codex/mcp.json", .{
        .namespaces = namespaces.items,
        .direct = direct_outputs,
        .cell = cell_outputs[0],
    });
}
