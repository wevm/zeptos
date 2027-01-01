//! Replays every case in `cases.json` against `zeptos-mock` through the native engine and shell,
//! then checks `zeptos exec` end to end. Usage: replay ZEPTOS_MOCK ZEPTOS ZEPTOS_COUNTED FIXTURES_DIR CASES_JSON,
//! where ZEPTOS_COUNTED is a `zeptos` built with counted task ids that parks every idle agent (`build.zig`,
//! `zeptosWith`).
//!
//! The golden cases compare the requests zeptos sends with the ones recorded in `tests/golden/<case>`
//! after canonicalization (`canonical`, `canonicalCodex`). The goldens are zeptos's own requests,
//! recorded by this program with `ZEPTOS_REPLAY_UPDATE=1`, and a change to one is reviewed like code.
//! The prompts and tools inside them are Claude Code's and Codex CLI's, which `zig build capture`
//! records from the clients themselves, and the generic harness sends Codex CLI's.
const std = @import("std");
const core = @import("core");
const engine = @import("engine");
const host = @import("host");
const serve = @import("serve.zig");

const Case = struct {
    fixture: []const u8,
    note: ?[]const u8 = null,
    turns: []const struct {
        status: []const u8,
        text: ?[]const u8 = null,
        @"error": ?[]const u8 = null,
    },
};

const prompts = [_][]const u8{ "ping", "again", "and once more" };

/// Set by `ZEPTOS_REPLAY_UPDATE=1`: each golden comparison first writes zeptos's side as the golden, so
/// the run records the goldens it then checks.
var update = false;

/// `tests/golden/<name>`, beside the fixtures directory.
fn goldenPath(arena: std.mem.Allocator, fixtures: []const u8, name: []const u8) ![]const u8 {
    return std.fs.path.join(arena, &.{ std.fs.path.dirname(fixtures).?, "golden", name });
}

/// The headers whose values name the session or the turn, which a golden holds as `<session>`.
const session_headers = [_][]const u8{
    "x-claude-code-session-id",
    "session-id",
    "thread-id",
    "x-client-request-id",
    "x-codex-turn-metadata",
};

/// Writes the golden `golden` from zeptos's record `record`: its method, its path, its headers but
/// `host` and `content-length`, `body` (canonical JSON text) as the body, and `raw` when set.
fn writeGolden(
    arena: std.mem.Allocator,
    io: std.Io,
    record: []const u8,
    golden: []const u8,
    body: []const u8,
    raw: ?[]const u8,
) !void {
    const cwd = std.Io.Dir.cwd();
    const Record = struct {
        method: []const u8,
        path: []const u8,
        headers: std.json.ArrayHashMap([]const u8),
    };
    var rec = try std.json.parseFromSliceLeaky(
        Record,
        arena,
        try cwd.readFileAlloc(io, record, arena, .limited(16 << 20)),
        .{ .ignore_unknown_fields = true },
    );
    _ = rec.headers.map.orderedRemove("host");
    _ = rec.headers.map.orderedRemove("content-length");
    for (session_headers) |name| if (rec.headers.map.getPtr(name)) |v| {
        v.* = "<session>";
    };
    try writeGoldenValue(
        arena,
        io,
        golden,
        .{
            .method = rec.method,
            .path = rec.path,
            .headers = rec.headers,
            .body = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}),
            .raw = raw,
        },
    );
}

/// Whether zeptos's record `record` sends every header of the golden `golden` with its value, such as
/// the codex harness's exclusions and lite marker. The host's transport owns `connection`,
/// `accept-encoding`, and `user-agent`, and the golden names each session header `<session>`.
fn sameHead(arena: std.mem.Allocator, io: std.Io, record: []const u8, golden: []const u8) !bool {
    const cwd = std.Io.Dir.cwd();
    const Head = struct { headers: std.json.ArrayHashMap([]const u8) };
    const ours = try std.json.parseFromSliceLeaky(
        Head,
        arena,
        try cwd.readFileAlloc(io, record, arena, .limited(16 << 20)),
        .{ .ignore_unknown_fields = true },
    );
    const theirs = try std.json.parseFromSliceLeaky(
        Head,
        arena,
        try cwd.readFileAlloc(io, golden, arena, .limited(16 << 20)),
        .{ .ignore_unknown_fields = true },
    );
    var same = true;
    var it = theirs.headers.map.iterator();
    next: while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        for ([_][]const u8{
            "connection",
            "accept-encoding",
            "user-agent",
        } ++ session_headers) |skip| if (std.mem.eql(u8, name, skip)) continue :next;
        const got = ours.headers.map.get(name) orelse "";
        if (!std.mem.eql(u8, got, entry.value_ptr.*)) {
            std.debug.print(
                "  {s}: zeptos sends {s} {s}, the golden {s}\n",
                .{ std.fs.path.basename(record), name, got, entry.value_ptr.* },
            );
            same = false;
        }
    }
    return same;
}

fn writeGoldenValue(
    arena: std.mem.Allocator,
    io: std.Io,
    golden: []const u8,
    value: anytype,
) !void {
    const cwd = std.Io.Dir.cwd();
    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(
        value,
        .{ .whitespace = .indent_1, .emit_null_optional_fields = false },
        &out.writer,
    );
    try out.writer.writeByte('\n');
    try cwd.createDirPath(io, std.fs.path.dirname(golden).?);
    try cwd.writeFile(io, .{ .sub_path = golden, .data = out.written() });
}

/// Records the outcome of each request from its terminal event.
const Recorder = struct {
    gpa: std.mem.Allocator,
    queue: host.drive.Queue,
    status: []const u8 = "",
    detail: std.ArrayList(u8) = .empty,
    violations: usize = 0,

    fn sink(self: *Recorder) engine.Sink {
        return .{ .ctx = self, .op = onOp, .emit = onEmit };
    }
    fn onOp(ctx: ?*anyopaque, header: *const engine.OpHeader, payload: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx.?));
        self.queue.push(header, payload) catch @panic("out of memory");
    }
    fn onEmit(ctx: ?*anyopaque, event: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx.?));
        // `model.attempt.retrying` and `model.compaction.failed` write `error` as a string, and no
        // outcome depends on them.
        const head = std.json.parseFromSlice(
            struct { type: []const u8 },
            self.gpa,
            event,
            .{ .ignore_unknown_fields = true },
        ) catch @panic("engine emitted invalid JSON");
        defer head.deinit();
        if (std.mem.eql(
            u8,
            head.value.type,
            "model.attempt.retrying",
        ) or std.mem.eql(u8, head.value.type, "model.compaction.failed")) return;
        const Event = struct {
            type: []const u8,
            payload: struct {
                text: ?[]const u8 = null,
                status: ?[]const u8 = null,
                @"error": ?struct { message: []const u8 } = null,
            },
        };
        const parsed = std.json.parseFromSlice(
            Event,
            self.gpa,
            event,
            .{ .ignore_unknown_fields = true },
        ) catch @panic("engine emitted invalid JSON");
        defer parsed.deinit();
        const p = parsed.value.payload;
        if (std.mem.eql(u8, parsed.value.type, "assistant.message")) {
            self.detail.appendSlice(self.gpa, p.text.?) catch @panic("out of memory");
        } else if (std.mem.eql(u8, parsed.value.type, "run.completed")) {
            self.status = "completed";
        } else if (std.mem.eql(u8, parsed.value.type, "run.failed")) {
            self.status = if (std.mem.eql(u8, p.status.?, "cancelled")) "cancelled" else "failed";
            self.detail.clearRetainingCapacity();
            self.detail.appendSlice(self.gpa, p.@"error".?.message) catch @panic("out of memory");
        }
    }
};

const Mock = struct {
    child: std.process.Child,
    port: u16,

    fn start(io: std.Io, mock: []const u8, fixture: []const u8) !Mock {
        return startArgs(io, &.{ mock, "replay", fixture });
    }

    fn startArgs(io: std.Io, argv: []const []const u8) !Mock {
        var child = try std.process.spawn(
            io,
            .{ .argv = argv, .stdin = .pipe, .stdout = .pipe, .stderr = .inherit },
        );
        errdefer child.kill(io);
        var buffer: [64]u8 = undefined;
        var reader = child.stdout.?.reader(io, &buffer);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        const prefix = "{\"port\":";
        if (!std.mem.startsWith(u8, line, prefix)) return error.BadMockOutput;
        const port = try std.fmt.parseInt(u16, std.mem.trimEnd(u8, line[prefix.len..], "}"), 10);
        return .{ .child = child, .port = port };
    }

    fn stop(self: *Mock, io: std.Io) void {
        self.child.stdin.?.close(io);
        self.child.stdin = null;
        _ = self.child.wait(io) catch {};
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 6) {
        std.debug.print(
            "usage: replay ZEPTOS_MOCK ZEPTOS ZEPTOS_COUNTED FIXTURES_DIR CASES_JSON\n",
            .{},
        );
        std.process.exit(2);
    }
    const mock_path, const zeptos_path, const zeptos_counted, const fixtures, const cases_path = .{
        args[1],
        args[2],
        args[3],
        args[4],
        args[5],
    };
    // Each `zeptos` jitters its retries with seed 0, so a recorded wait and its stderr line hold.
    try init.environ_map.put("ZEPTOS_RETRY_SEED", "0");
    const cases_text = try std.Io.Dir.cwd().readFileAlloc(io, cases_path, arena, .limited(1 << 20));
    const cases = try std.json.parseFromSliceLeaky([]const Case, arena, cases_text, .{});
    update = init.environ_map.get("ZEPTOS_REPLAY_UPDATE") != null;

    var failures: usize = 0;
    var turns: usize = 0;
    // `ZEPTOS_REPLAY_PART=0` runs every case before the agent trees, and `1` the agent trees, the
    // providers, and the refusals, so `zig build` runs the two halves beside each other. Part 1
    // has a `TMPDIR` of its own, as both halves run a `zeptos` with counted task ids.
    const part: ?u1 = if (init.environ_map.get("ZEPTOS_REPLAY_PART")) |v| try std.fmt.parseInt(
        u1,
        v,
        10,
    ) else null;
    if (init.environ_map.get("TMPDIR")) |temp| try std.Io.Dir.cwd().createDirPath(io, temp);
    if (part != 1) {
        for (cases) |case| {
            const fixture = try std.fs.path.join(arena, &.{ fixtures, case.fixture });
            var mock = try Mock.start(io, mock_path, fixture);
            defer mock.stop(io);
            const base_url = try arena.print("http://127.0.0.1:{d}", .{mock.port});

            var recorder: Recorder = .{ .gpa = gpa, .queue = .{ .gpa = gpa } };
            defer recorder.queue.deinit();
            defer recorder.detail.deinit(gpa);
            var net: host.net.Net = .init(
                gpa,
                io,
                .{ .base_url = base_url, .api_key = "sk-replay" },
            );
            defer net.deinit();
            const e = try engine.Engine.open(gpa, .{}, recorder.sink());
            defer e.close();
            try e.command(
                "{\"type\":\"settings\",\"model\":\"claude-opus-5-5\",\"max_tokens\":1024}",
            );

            for (case.turns, 0..) |want, i| {
                turns += 1;
                recorder.status = "";
                recorder.detail.clearRetainingCapacity();
                var command: std.Io.Writer.Allocating = .init(gpa);
                defer command.deinit();
                try std.json.Stringify.value(
                    .{
                        .type = "send",
                        .request_id = try arena.print("r{d}", .{i}),
                        .text = prompts[i],
                    },
                    .{},
                    &command.writer,
                );
                try e.command(command.written());
                try recorder.queue.drain(e, &net, null, null);
                const ok = std.mem.eql(u8, recorder.status, want.status) and
                    (if (want.text) |t| std.mem.eql(u8, recorder.detail.items, t) else true) and
                    (if (want.@"error") |t| std.mem.indexOf(
                        u8,
                        recorder.detail.items,
                        t,
                    ) != null else true);
                std.debug.print(
                    "{s} {s} turn {d}: {s} {s}\n",
                    .{
                        if (ok) "ok  " else "FAIL",
                        case.fixture,
                        i + 1,
                        recorder.status,
                        recorder.detail.items,
                    },
                );
                if (!ok) failures += 1;
            }
        }

        // End to end through the built CLI.
        {
            const fixture = try std.fs.path.join(arena, &.{ fixtures, "anthropic/hello.json" });
            var mock = try Mock.start(io, mock_path, fixture);
            defer mock.stop(io);
            var env = try init.environ_map.clone(arena);
            try env.put(
                "ZEPTOS_ANTHROPIC_BASE_URL",
                try arena.print("http://127.0.0.1:{d}", .{mock.port}),
            );
            try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
            const result = try std.process.run(
                arena,
                io,
                .{
                    .argv = &.{
                        zeptos_path,
                        "exec",
                        "--orchestration",
                        "direct",
                        "--ephemeral",
                        "ping",
                    },
                    .environ_map = &env,
                },
            );
            const ok = result.term.success() and std.mem.eql(
                u8,
                result.stdout,
                "Hello from zeptos.\n",
            );
            std.debug.print(
                "{s} zeptos exec ping: {s}",
                .{ if (ok) "ok  " else "FAIL", result.stdout },
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        // A saved session resumed with another `-m` sends its next request to that model, with the
        // first turn in history.
        {
            var nonce: [8]u8 = undefined;
            io.random(&nonce);
            const base = try arena.print("/tmp/zeptos-replay-switch-{x}", .{&nonce});
            const home = try std.fs.path.join(arena, &.{ base, "home" });
            const record = try std.fs.path.join(arena, &.{ base, "record" });
            for ([_][]const u8{ home, record }) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
            defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
            var mock = try Mock.startArgs(
                io,
                &.{
                    mock_path,
                    "replay",
                    try std.fs.path.join(arena, &.{ fixtures, "anthropic/two-turns.json" }),
                    "--record",
                    record,
                },
            );
            defer mock.stop(io);
            var env = try init.environ_map.clone(arena);
            try env.put(
                "ZEPTOS_ANTHROPIC_BASE_URL",
                try arena.print("http://127.0.0.1:{d}", .{mock.port}),
            );
            try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
            const first = try std.process.run(
                arena,
                io,
                .{
                    .argv = &.{
                        zeptos_path,
                        "exec",
                        "--orchestration",
                        "direct",
                        "--home",
                        home,
                        "-m",
                        "claude-opus-5-5",
                        "ping",
                    },
                    .environ_map = &env,
                },
            );
            const marker = "zeptos: session ";
            const at = std.mem.lastIndexOf(u8, first.stderr, marker);
            const second = if (at) |i| try std.process.run(
                arena,
                io,
                .{
                    .argv = &.{
                        zeptos_path,
                        "exec",
                        "--orchestration",
                        "direct",
                        "--home",
                        home,
                        "-m",
                        "claude-sonnet-5-5",
                        "--resume",
                        std.mem.trimEnd(u8, first.stderr[i + marker.len ..], "\n"),
                        "again",
                    },
                    .environ_map = &env,
                },
            ) else null;
            const Body = struct { model: []const u8, messages: []const std.json.Value };
            const models: [2][]const u8 = .{ "claude-opus-5-5", "claude-sonnet-5-5" };
            var ok = first.term.success() and std.mem.eql(
                u8,
                first.stdout,
                "Hello from zeptos.\n",
            ) and second != null and second.?.term.success() and std.mem.eql(
                u8,
                second.?.stdout,
                "Hello again.\n",
            );
            for (models, 0..) |want, i| if (ok) {
                const body = try std.json.parseFromSliceLeaky(
                    Body,
                    arena,
                    try bodyOf(arena, io, try arena.print("{s}/req-{d}.json", .{ record, i })),
                    .{ .ignore_unknown_fields = true },
                );
                // Each prompt is a user and an environment message, with a reply between them. The
                // second environment message names the new model.
                const last = try std.json.Stringify.valueAlloc(
                    arena,
                    body.messages[body.messages.len -| 1],
                    .{},
                );
                const named = try arena.print("You are powered by the model {s}.", .{want});
                ok = std.mem.eql(u8, body.model, want) and body.messages.len == 2 + 3 * i and
                    std.mem.indexOf(u8, last, named) != null;
            };
            std.debug.print(
                "{s} zeptos exec --resume with another -m sends that model and names it\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 2;
        }

        // A saved session resumed in another directory tells the model where it now works.
        for ([_]bool{ false, true }) |codex_model| {
            const ok = try resumeMoved(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
                codex_model,
            );
            std.debug.print(
                "{s} zeptos exec --resume in another directory names it ({s})\n",
                .{ if (ok) "ok  " else "FAIL", if (codex_model) "codex" else "claude" },
            );
            if (!ok) failures += 1;
            turns += 3;
        }

        // A saved session does not overwrite an edit that the user made before the resume.
        {
            const ok = try resumeEdited(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
            );
            std.debug.print(
                "{s} zeptos exec --resume keeps an edit that the model did not read\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 5;
        }

        // Two runs that share one stdout file, as `(zeptos ...; zeptos ...) > log` does, both land in it:
        // stdout writes at the file's offset, not from 0.
        {
            var tag: [4]u8 = undefined;
            io.random(&tag);
            const path = try arena.print("/tmp/zeptos-replay-stdout-{x}", .{&tag});
            const file = try std.Io.Dir.cwd().createFile(io, path, .{ .read = true });
            defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
            for (0..2) |_| {
                var child = try std.process.spawn(
                    io,
                    .{
                        .argv = &.{ zeptos_path, "version" },
                        .stdout = .{ .file = file },
                        .stderr = .ignore,
                        .stdin = .ignore,
                    },
                );
                _ = try child.wait(io);
            }
            file.close(io);
            const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4096));
            const ok = std.mem.count(u8, text, "zeptos ") == 2;
            std.debug.print(
                "{s} two zeptos runs share one stdout file: {d} lines\n",
                .{ if (ok) "ok  " else "FAIL", std.mem.count(u8, text, "\n") },
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        // zeptos exec against its recorded requests.
        for (golden_cases) |case| {
            const ok = try matchesOracle(
                arena,
                io,
                init.environ_map,
                mock_path,
                if (case.counted) zeptos_counted else zeptos_path,
                fixtures,
                case,
            );
            std.debug.print(
                "{s} zeptos exec sends the requests in tests/golden/{s}\n",
                .{ if (ok) "ok  " else "FAIL", case.golden },
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        // zeptos exec with the codex harness against its recorded Responses requests, and the grok
        // harness against its own.
        for (codex_cases) |case| {
            const ok = try matchesCodex(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
                case,
            );
            std.debug.print(
                "{s} zeptos exec sends the requests in tests/golden/{s}{s}\n",
                .{
                    if (ok) "ok  " else "FAIL",
                    case.golden,
                    if (case.stdio) ", over stdio" else "",
                },
            );
            if (!ok) failures += 1;
            turns += @as(usize, 1) + @intFromBool(case.again != null);
        }

        // zeptos exec with the generic harness against its recorded Chat Completions requests.
        for (generic_cases) |case| {
            const ok = try matchesGeneric(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
                case,
            );
            std.debug.print(
                "{s} zeptos exec matches the generic golden {s}\n",
                .{ if (ok) "ok  " else "FAIL", case.golden },
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        // The native engine against its recorded requests when a second prompt arrives during a
        // tool round, queued or steered.
        for (session_cases) |case| {
            const ok = try matchesSession(
                arena,
                gpa,
                io,
                init.environ_map,
                mock_path,
                fixtures,
                case,
            );
            std.debug.print(
                "{s} the engine sends the requests in tests/golden/{s}\n",
                .{ if (ok) "ok  " else "FAIL", case.golden },
            );
            if (!ok) failures += 1;
            turns += 2;
        }

        // zeptos killed during a tool call and resumed, against its recorded crash and resume.
        {
            const ok = try matchesCrash(arena, io, init.environ_map, mock_path, zeptos_path, fixtures);
            std.debug.print(
                "{s} zeptos killed during a tool call resumes as " ++
                    "tests/golden/claude-direct-crash-resume records\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 2;
        }

        // zeptos exec --deadline yields before the second model call, and --resume continues it.
        {
            for ([_]bool{ false, true }) |term| {
                const ok = try matchesYield(term, arena, io, init.environ_map, mock_path, zeptos_path, fixtures);
                std.debug.print(
                    "{s} zeptos exec yields at {s}, and --resume sends the next request once as " ++
                        "tests/golden/claude-direct-yield-resume records\n",
                    .{ if (ok) "ok  " else "FAIL", if (term) "SIGTERM" else "--deadline" },
                );
                if (!ok) failures += 1;
                turns += 2;
            }
        }

        // zeptos exec --resume exits when the saved session cannot resume or its turn fails.
        {
            const ok = try resumeFails(arena, io, init.environ_map, mock_path, zeptos_path, fixtures);
            std.debug.print(
                "{s} zeptos exec --resume exits 1 after a refused resume and after a failed turn, " ++
                    "and --salvage resumes a corrupt journal's first records\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 2;
        }

        // zeptos exec --json writes each event as the engine emits it.
        {
            const ok = try jsonStreams(arena, io, init.environ_map, mock_path, zeptos_path, fixtures);
            std.debug.print(
                "{s} zeptos exec --json writes each event line while the turn runs\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        // `zeptos exec --trajectory` writes the session as a Harbor ATIF trajectory.
        {
            const ok = try trajectories(arena, io, init.environ_map, mock_path, zeptos_path, fixtures);
            std.debug.print(
                "{s} zeptos exec --trajectory writes one agent step per model reply, compactions, " ++
                    "the summed usage, and each agent of the tree\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 3;
        }

        // A three-level tree killed with SIGKILL and resumed delivers each completion once.
        {
            const ok = try treeSurvivesKill(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
            );
            std.debug.print(
                "{s} zeptos killed while a three-level tree runs resumes it with each completion " ++
                    "delivered once\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 2;
        }

        // `zeptos exec --json` prints each agent's events as its engine publishes them, after the
        // agent's
        // id, beside the session's own, whose `spawn_agent` call is one of them.
        {
            const ok = try jsonAgentEvents(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
            );
            std.debug.print(
                "{s} zeptos exec --json prints the agent's events with its id and the root's " ++
                    "spawn_agent call\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        // `--max-drives 1` runs one agent at a time in arrival order, where the default runs both.
        {
            const ok = try maxDrives(arena, io, init.environ_map, mock_path, zeptos_path, fixtures);
            std.debug.print(
                "{s} zeptos exec --max-drives 1 runs the second agent after the first\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 2;
        }

        // `--hand` with `--max-depth`: the cells run beside zeptos, which serves the agent tools, and
        // every agent's Bash runs on the hand, one at a time.
        {
            const ok = try handTree(arena, io, init.environ_map, mock_path, zeptos_path, fixtures);
            std.debug.print(
                "{s} zeptos exec --hand --max-depth runs the cells here and every agent's calls on " ++
                    "the hand\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        // `zeptos send --agent 1` runs a saved tree's session itself and gives agent 1 the host's
        // prompt,
        // whose result starts the root's next turn, and an unknown agent is refused.
        {
            const ok = try sendToAgent(arena, io, init.environ_map, mock_path, zeptos_path, fixtures);
            std.debug.print(
                "{s} zeptos send --agent gives one agent the prompt and its result reaches the root\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 2;
        }

        // `zeptos hand --listen` answers each frame a recorded tools-only hand received as that hand
        // answered it: selected tools, job notices, the frame limit, output cuts, Read room, reply
        // forms, written paths, and pricing with `--pricing`.
        {
            const ok = try handProbes(arena, io, init.environ_map, zeptos_path);
            std.debug.print(
                "{s} zeptos hand answers the recorded tools-only hand's frames as it did\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
        }

        // Two fragments that leave no room for the header of a third kept the hand reading forever.
        {
            const ok = if (handFragments(arena, io, init.environ_map, zeptos_path)) |_| true else |err| blk: {
                std.debug.print("  fragments: {t}\n", .{err});
                break :blk false;
            };
            std.debug.print(
                "{s} zeptos hand closes a connection whose fragments fill its buffer\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
        }

        // `zeptos serve` refuses what it cannot serve, answers a prompt sent over HTTP, keeps its
        // rows through a crash that cut its last write, and ends a turn that killed it six times.
        {
            var crashing = try Mock.start(
                io,
                mock_path,
                try std.fs.path.join(arena, &.{ fixtures, "zeptos/crash-loop.json" }),
            );
            defer crashing.stop(io);
            var mock = try Mock.start(
                io,
                mock_path,
                try std.fs.path.join(arena, &.{ fixtures, "anthropic/hello.json" }),
            );
            defer mock.stop(io);
            const url = try arena.print("http://127.0.0.1:{d}", .{mock.port});
            const crashes = try std.fs.path.join(arena, &.{ fixtures, "zeptos/serve-crash.json" });
            var storm = try Mock.startArgs(io, &.{ mock_path, "script", crashes });
            defer storm.stop(io);
            var grok = try Mock.startArgs(io, &.{
                mock_path,
                "script",
                try std.fs.path.join(arena, &.{ fixtures, "zeptos/grok-ping.json" }),
            });
            defer grok.stop(io);
            const storm_url = try arena.print("http://127.0.0.1:{d}", .{storm.port});
            const ok = try serve.check(arena, .{
                .io = io,
                .environ = init.environ_map,
                .paths = .{
                    .crashing = try arena.print("http://127.0.0.1:{d}", .{crashing.port}),
                    .grok = try arena.print("http://127.0.0.1:{d}/v1", .{grok.port}),
                    .provider = url,
                    .storm = storm_url,
                    .zeptos = zeptos_path,
                },
            });
            std.debug.print(
                "{s} zeptos serve answers a prompt and keeps its store through a crash\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        // `zeptos send --steer` during the turn's Bash call reaches the model call right after the
        // call's
        // result, as a steer sent with `send` does.
        {
            const ok = try sendSteer(arena, io, init.environ_map, mock_path, zeptos_path, fixtures);
            std.debug.print(
                "{s} zeptos send --steer during a Bash call reaches the next model call\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        // `--permission-mode ask` asks on the terminal, and only a line typed after the question
        // answers it. `a` allows the tool for the rest of the run.
        for ([_][]const []const u8{ &.{ "n", "y" }, &.{"a"} }) |answers| {
            const ok = try asksOnTerminal(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
                answers,
            );
            std.debug.print(
                "{s} zeptos exec --permission-mode ask answered {s} on a terminal\n",
                .{ if (ok) "ok  " else "FAIL", try std.mem.join(arena, ", ", answers) },
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        // An interrupt from the agent that started another ends the other's question.
        {
            const ok = try interruptsQuestion(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
            );
            std.debug.print(
                "{s} zeptos exec --permission-mode ask drops an interrupted agent's question\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        // A model that sends no response head, or stalls after its first word, holds up neither a
        // prompt nor a cancel that another process sends.
        for ([_]Silence{ .head, .stall }) |silence| {
            const ok = try sendSilent(
                arena,
                io,
                init.environ_map,
                .{ .mock = mock_path, .zeptos = zeptos_path, .fixtures = fixtures },
                silence,
            );
            std.debug.print(
                "{s} zeptos exec serves its inbox while the model is silent ({t})\n",
                .{ if (ok) "ok  " else "FAIL", silence },
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        // Four zeptos processes share one Claude login through one refresh, a login another process
        // rotated mid-turn is adopted after the 401 unless it is past its deadline, and a second
        // 401
        // ends the request (specs/013-login, G1 to G5).
        {
            const shared = try loginSharedRefresh(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
            );
            std.debug.print(
                "{s} four zeptos processes share one login through one refresh\n",
                .{if (shared) "ok  " else "FAIL"},
            );
            const adopted = try loginAdoptedMidTurn(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
                false,
            );
            std.debug.print(
                "{s} zeptos adopts a login rotated during its turn after one 401\n",
                .{if (adopted) "ok  " else "FAIL"},
            );
            const expired = try loginAdoptedMidTurn(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
                true,
            );
            std.debug.print(
                "{s} zeptos redeems a login rotated during its turn past its deadline after one 401\n",
                .{if (expired) "ok  " else "FAIL"},
            );
            const refused = try loginRefusedTwice(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
            );
            std.debug.print(
                "{s} zeptos fails a request whose one resend after a refresh is refused too\n",
                .{if (refused) "ok  " else "FAIL"},
            );
            if (!shared) failures += 1;
            if (!adopted) failures += 1;
            if (!expired) failures += 1;
            const kept = try loginIssuerDown(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
            );
            std.debug.print(
                "{s} zeptos keeps a login whose refresh cannot reach the issuer\n",
                .{if (kept) "ok  " else "FAIL"},
            );
            if (!refused) failures += 1;
            if (!kept) failures += 1;
            turns += 8;
        }

        // A 401 on a ChatGPT login redeems the refresh token, keeps the account, and resends.
        {
            const ok = try loginChatGptRefresh(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
            );
            std.debug.print(
                "{s} zeptos refreshes a ChatGPT login after a 401 and keeps its account\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        // zeptos login claude signs in through the loopback redirect and through a pasted code, the
        // login it saves runs a turn, zeptos logout revokes it, and a redirect with another state saves
        // nothing.
        {
            const ok = try loginSignIn(arena, io, init.environ_map, mock_path, zeptos_path, fixtures);
            std.debug.print(
                "{s} zeptos login claude signs in by redirect and by pasted code, and zeptos logout " ++
                    "revokes\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        // zeptos login chatgpt sends Codex CLI's authorization URL and code exchange, the login it
        // saves
        // runs a turn on the ChatGPT lane, and zeptos logout chatgpt deletes it.
        {
            const ok = try loginChatGptSignIn(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
            );
            std.debug.print(
                "{s} zeptos login chatgpt signs in with Codex CLI's URL and exchange, and zeptos logout " ++
                    "chatgpt deletes\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 1;
        }
        // zeptos login chatgpt --device sends Codex CLI's device code requests, waits out one
        // pending poll, and saves a login that runs a turn on the ChatGPT lane.
        {
            const ok = try loginChatGptDevice(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
            );
            std.debug.print(
                "{s} zeptos login chatgpt --device signs in with Codex CLI's device code requests\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 1;
        }
    }

    if (part != 0) {
        // zeptos exec with an agent tree against its recorded requests, session by session, and the
        // `zeptos` that parks every idle agent against the first run's requests.
        for (agent_cases) |case| {
            const ok = try matchesAgents(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                zeptos_counted,
                fixtures,
                case,
            );
            const flags = try std.mem.join(arena, " ", case.flags);
            std.debug.print(
                "{s} zeptos exec --max-depth 2{s}{s}, with and without parked agents, sends the " ++
                    "recorded requests of {s}\n",
                .{
                    if (ok) "ok  " else "FAIL",
                    if (flags.len > 0) " " else "",
                    flags,
                    case.golden orelse case.fixture,
                },
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        for (provider_cases) |case| {
            const ok = try matchesProvider(
                arena,
                io,
                init.environ_map,
                mock_path,
                zeptos_path,
                fixtures,
                case,
            );
            std.debug.print(
                "{s} zeptos exec{s}{s} replays {s}\n",
                .{
                    if (ok) "ok  " else "FAIL",
                    if (case.provider != null) " --provider " else "",
                    case.provider orelse "",
                    case.fixture,
                },
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        for (route_cases) |case| {
            const ok = try routes(arena, io, mock_path, zeptos_path, fixtures, case);
            std.debug.print(
                "{s} zeptos exec --provider {s} -m {s} sends {s}\n",
                .{ if (ok) "ok  " else "FAIL", case.provider, case.model, case.path },
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        {
            const ok = try providerKeys(arena, io, mock_path, zeptos_path, fixtures);
            std.debug.print(
                "{s} zeptos login groq saves the key a turn sends, and providers.json adds acme\n",
                .{if (ok) "ok  " else "FAIL"},
            );
            if (!ok) failures += 1;
            turns += 1;
        }

        // Arguments and settings zeptos refuses before it sends anything: the message on stderr, what
        // it
        // prints on stdout, and the exit code.
        for (refusals, 0..) |case, index| {
            const ok = try refuses(arena, io, zeptos_path, case, index);
            std.debug.print(
                "{s} zeptos {s} is refused\n",
                .{ if (ok) "ok  " else "FAIL", try std.mem.join(arena, " ", case.argv) },
            );
            if (!ok) failures += 1;
        }
    }

    if (part) |half| std.debug.print(
        "replay part {d}: {d} turns, {d} failed\n",
        .{ half, turns, failures },
    ) else std.debug.print(
        "replay: {d} cases, {d} turns, {d} failed\n",
        .{
            cases.len + 4 + golden_cases.len + codex_cases.len + generic_cases.len + session_cases.len + provider_cases.len + route_cases.len + agent_cases.len + refusals.len,
            turns,
            failures,
        },
    );
    if (failures != 0) std.process.exit(1);
}

/// A recorded `zeptos exec` run that zeptos must reproduce: the golden under `tests/golden`, the script
/// fixture it runs against, the prompt, the requests compared, and what zeptos prints. `numbered`
/// names task ids `<task-N>` by first appearance, not `<task>`. `counted` runs the `zeptos` with
/// counted task ids, which are the same in every run, and they stay. `stderr`, when set, is zeptos's
/// whole stderr, and `exit` its exit code. `wait_ms` is the least time between the heads of the
/// first two requests, the wait `src/core/retry` plans, cut to whole milliseconds.
const OracleCase = struct {
    golden: []const u8,
    fixture: []const u8,
    prompt: []const u8,
    requests: []const []const u8,
    stdout: []const u8 = "Done.\n",
    stderr: ?[]const u8 = null,
    exit: u8 = 0,
    wait_ms: ?u64 = null,
    numbered: bool = false,
    counted: bool = false,
    /// zeptos runs with a saved Claude login and no key, on the Claude subscription, so each body is
    /// compared byte for byte (`planRaw`), and the request line and Claude Code's headers too,
    /// except `accept-encoding` and `connection`, which zeptos's host leaves to its transport
    /// (`src/engine`, `writePlanHead`).
    plan: bool = false,
    model: []const u8 = "custom-claude",
    /// Arguments after the model, such as `--orchestration`.
    args: []const []const u8 = &.{},
    /// The `anthropic-beta` header is compared too.
    beta: bool = false,
    /// Files below the run's directory, which is then the user's home directory too.
    files: []const [2][]const u8 = &.{},
    /// Symlinks to make after the files, each a path and its target.
    links: []const [2][]const u8 = &.{},
    /// The directory below it that zeptos starts in.
    start: []const u8 = "",
    /// zeptos's environment beyond the case's own.
    env: []const [2][]const u8 = &.{},
    /// zeptos runs with `--mcp-config` naming two `zeptos-mock mcp` servers (`McpServers`).
    mcp: McpTransport = .none,
};

/// The retry cases' stderr lines.
const retry_line = "zeptos: model request failed (attempt 1 of ";
const differs_line = "zeptos: the retried reply differs from the partial reply above, so it follows " ++
    "a separator line in full\n";
const separated = "Partial reply\n--- zeptos: retried reply; the partial reply above is discarded " ++
    "---\nDone.\n";

const golden_cases = [_]OracleCase{
    // Code Mode, zeptos's default: `exec` and `wait`, for a custom model and for three known models,
    // each with its output limit, effort, and betas.
    .{
        .golden = "claude-code-ping",
        .fixture = "anthropic/hello.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "Hello from zeptos.\n",
        .beta = true,
    },
    // The rules of the user, then of each directory down to the one zeptos starts in, and the
    // skills of the repository and the user. The user's file is read once, though the home
    // directory is above the repository too, and it does not stand in for a project's `CLAUDE.md`.
    // A project's import follows a symlink only to a file in the directory zeptos starts in.
    .{
        .golden = "claude-code-rules",
        .fixture = "anthropic/hello.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "Hello from zeptos.\n",
        .files = &.{
            .{ ".claude/CLAUDE.md", "Answer in English.\n" },
            .{ ".claude/skills/notes/SKILL.md", "# Take notes\n" },
            .{ "repo/.git/HEAD", "ref: refs/heads/main\n" },
            .{ "repo/AGENTS.md", "Run `make check`.\n" },
            .{
                "repo/.agents/skills/deploy/SKILL.md",
                "---\nname: deploy\ndescription: Deploy the site\n---\nRun `make deploy`.\n",
            },
            .{ "repo/app/AGENTS.md", "Use tabs. @secret.md @style.md\n" },
            .{ "repo/app/docs/style.md", "Wrap at 100 columns.\n" },
            .{ "secret.md", "Not imported.\n" },
        },
        .links = &.{
            .{ "repo/app/secret.md", "../../secret.md" },
            .{ "repo/app/style.md", "docs/style.md" },
        },
        .start = "repo/app",
    },
    // `--no-rules` sends the request of a directory without them.
    .{
        .golden = "claude-code-ping",
        .fixture = "anthropic/hello.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "Hello from zeptos.\n",
        .args = &.{"--no-rules"},
        .files = &.{
            .{ "CLAUDE.md", "Use tabs.\n" },
            .{ ".claude/skills/notes/SKILL.md", "# Take notes\n" },
        },
    },
    .{
        .golden = "claude-code-haiku",
        .fixture = "anthropic/hello.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "Hello from zeptos.\n",
        .model = "claude-haiku-5-5",
        .beta = true,
    },
    .{
        .golden = "claude-code-opus",
        .fixture = "anthropic/hello.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "Hello from zeptos.\n",
        .model = "claude-opus-5-5",
        .beta = true,
    },
    // `--effort` replaces the model's default effort, medium for Opus 5.5.
    .{
        .golden = "claude-code-effort",
        .fixture = "anthropic/hello.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "Hello from zeptos.\n",
        .model = "claude-opus-5-5",
        .args = &.{ "--effort", "high" },
        .beta = true,
    },
    // `--output-schema` offers StructuredOutput beside `exec` and `wait`. A reply without it gets
    // the enforcement message, an invalid call the schema's errors, and the valid call's input
    // prints on its own line.
    // `--mcp-config` starts two MCP servers and offers their tools, and each call's result
    // reaches the model as Claude Code frames it (`tests/oracle/claude-code/mcp.json`).
    .{
        .golden = "mcp-claude",
        .fixture = "zeptos/mcp-claude.json",
        .prompt = "ping",
        .requests = &.{ "req-0.json", "req-1.json" },
        .model = "claude-opus-5-5",
        .mcp = .stdio,
    },
    // The same servers over Streamable HTTP send the same requests.
    .{
        .golden = "mcp-claude",
        .fixture = "zeptos/mcp-claude.json",
        .prompt = "ping",
        .requests = &.{ "req-0.json", "req-1.json" },
        .model = "claude-opus-5-5",
        .mcp = .http,
    },
    // A call past its deadline is answered as an error, and zeptos's exit ends the server.
    .{
        .golden = "mcp-deadline",
        .fixture = "zeptos/mcp-deadline.json",
        .prompt = "ping",
        .requests = &.{ "req-0.json", "req-1.json" },
        .model = "claude-opus-5-5",
        .env = &.{.{ "ZEPTOS_MCP_CALL_TIMEOUT_MS", "1000" }},
        .mcp = .silent,
    },
    .{
        .golden = "claude-code-structured-output",
        .fixture = "anthropic/structured-output.json",
        .prompt = "Capital of France?",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json" },
        .stdout = "The capital of France is Paris.\n{\"city\":\"Paris\",\"population\":2100000}\n",
        .model = "claude-opus-5-5",
        .args = &.{ "--output-schema", "{fixtures}/schemas/structured-output.json" },
    },
    // A cell that runs Bash, Write, Edit, and Read, and a failing command, then a top-level
    // Bash call, which Code Mode refuses. Then a cell that yields while Bash runs, a wait that
    // ends it, a cell that never ends, a wait that terminates it, and a wait for no cell.
    .{
        .golden = "claude-code-cell",
        .fixture = "zeptos/claude-cell.json",
        .prompt = "run it",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json" },
        .model = "custom-claude",
    },
    .{
        .golden = "claude-code-wait",
        .fixture = "zeptos/claude-cell-wait.json",
        .prompt = "run it",
        .requests = &.{
            "req-0.json",
            "req-1.json",
            "req-2.json",
            "req-3.json",
            "req-4.json",
            "req-5.json",
        },
        .model = "custom-claude",
    },
    .{
        .golden = "claude-code-sonnet",
        .fixture = "anthropic/hello.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "Hello from zeptos.\n",
        .model = "claude-sonnet-5-5",
        .beta = true,
    },
    // A Bash `echo hi` turn.
    .{
        .golden = "claude-direct-bash",
        .fixture = "zeptos/bash-echo.json",
        .prompt = "say hi",
        .requests = &.{ "req-0.json", "req-1.json" },
    },
    // `seq 1 20000`, whose output passes the stream cap, returns `<persisted-output>`.
    .{
        .golden = "claude-direct-bash-persisted",
        .fixture = "zeptos/bash-persisted.json",
        .prompt = "go",
        .requests = &.{ "req-0.json", "req-1.json" },
    },
    // A `run_in_background` command ends during a foreground one, so its notice follows the
    // round's results as a system message.
    .{
        .golden = "claude-direct-bash-background",
        .fixture = "zeptos/bash-background-round.json",
        .prompt = "go",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json" },
    },
    // A foreground command passes its timeout, moves to the background, and its notice answers
    // the hold of the reply `Waiting.`.
    .{
        .golden = "claude-direct-bash-moved",
        .fixture = "zeptos/bash-moved.json",
        .prompt = "go",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json" },
        .stdout = "Waiting.\nDone.\n",
    },
    // TaskStop of a running task, of a stopped one by `shell_id`, of an unknown id, and with no
    // id, then a background task whose notice answers the hold.
    .{
        .golden = "claude-direct-taskstop",
        .fixture = "zeptos/task-stop.json",
        .prompt = "go",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json", "req-3.json", "req-4.json" },
        .stdout = "Waiting.\nDone.\n",
        .counted = true,
    },
    // Model calls that fail and are sent again after the planned wait (`specs/003-retry`).
    .{
        .golden = "claude-direct-retry-500",
        .fixture = "zeptos/retry-500.json",
        .prompt = "go",
        .requests = &.{ "req-0.json", "req-1.json" },
        .wait_ms = 585,
        .stderr = retry_line ++ "11), retrying in 0.6s: Messages HTTP 500: " ++
            "{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"Internal " ++
            "server error\"},\"request_id\":\"req_zc\"}\n",
    },
    .{
        .golden = "claude-direct-retry-429",
        .fixture = "zeptos/retry-429.json",
        .prompt = "go",
        .requests = &.{ "req-0.json", "req-1.json" },
        // 1200 ms jittered by 117% at seed 0.
        .wait_ms = 1404,
        .stderr = retry_line ++ "10), retrying in 1.4s: Messages HTTP 429: " ++
            "{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"Number " ++
            "of request tokens has exceeded your per-minute rate " ++
            "limit.\"},\"request_id\":\"req_zc\"}\n",
    },
    .{
        .golden = "claude-direct-retry-529",
        .fixture = "zeptos/retry-529.json",
        .prompt = "go",
        .requests = &.{ "req-0.json", "req-1.json" },
        .wait_ms = 1370,
        .stderr = retry_line ++ "10), retrying in 1.4s: Messages HTTP 529: " ++
            "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overload" ++
            "ed\"},\"request_id\":\"req_zc\"}\n",
    },
    .{
        .golden = "claude-direct-retry-400",
        .fixture = "zeptos/retry-400.json",
        .prompt = "go",
        .requests = &.{"req-0.json"},
        .stdout = "",
        .exit = 1,
        .stderr = "zeptos: Messages HTTP 400: " ++
            "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"mes" ++
            "sages: at least one message is required\"},\"request_id\":\"req_zc\"}\n",
    },
    // A tool round's reply passes 167,000 of custom-claude's 200,000 tokens, so the next round
    // compacts first, by the `compact.md` prompt, and keeps the round after the summary.
    .{
        .golden = "claude-direct-compact",
        .fixture = "zeptos/compact-auto.json",
        .prompt = "go",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json" },
    },
    // The retry repeats the partial text, so only the rest prints.
    .{
        .golden = "claude-direct-retry-overloaded",
        .fixture = "zeptos/retry-overloaded.json",
        .prompt = "go",
        .requests = &.{ "req-0.json", "req-1.json" },
        .wait_ms = 585,
        .stdout = "Partial reply again.\n",
        .stderr = retry_line ++ "10), retrying in 0.6s: Messages stream error overloaded_error: " ++
            "Overloaded\n",
    },
    // The retry differs from the partial text. zeptos's host names the cut chunk.
    .{
        .golden = "claude-direct-retry-cut",
        .fixture = "zeptos/retry-cut.json",
        .prompt = "go",
        .requests = &.{ "req-0.json", "req-1.json" },
        .wait_ms = 585,
        .stdout = separated,
        .stderr = retry_line ++
            "11), retrying in 0.6s: Messages transport: HttpChunkTruncated\n" ++ differs_line,
    },
    // A Bash `echo hi` turn on a Claude subscription.
    .{
        .golden = "claude-subscription-bash",
        .fixture = "zeptos/bash-echo.json",
        .prompt = "say hi",
        .requests = &.{ "req-0.json", "req-1.json" },
        .plan = true,
    },
    .{
        .golden = "claude-direct-retry-incomplete",
        .fixture = "zeptos/retry-incomplete.json",
        .prompt = "go",
        .requests = &.{ "req-0.json", "req-1.json" },
        .wait_ms = 585,
        .stdout = separated,
        .stderr = retry_line ++ "11), retrying in 0.6s: Messages stream ended before " ++
            "message_stop\n" ++ differs_line,
    },
};

/// A recorded `zeptos exec --max-depth 2 ping` run with up to three sessions that zeptos must reproduce.
/// Each session's requests are compared in order with those of the golden's session that has the
/// same first request, since sessions run at once and their global order is not fixed. `stdout`
/// is what zeptos prints. A case without a golden checks zeptos alone, through what it prints. With
/// `again`, the first run saves the session and a second run resumes it with the prompt `again`
/// on its own fixture, and the golden holds each run's requests under `run1` and `run2`.
const AgentCase = struct {
    golden: ?[]const u8,
    fixture: []const u8,
    stdout: []const u8,
    again: ?struct { fixture: []const u8, stdout: []const u8 } = null,
    /// More `zeptos exec` flags, before the prompt, for a case without `again`.
    flags: []const []const u8 = &.{},
    /// Whether some request of the first run holds `text`, for a case without `again`.
    sends: ?struct { text: []const u8, expect: bool } = null,
    /// The codex harness runs on `custom-gpt`, the grok harness on `grok-4.7`, the generic harness
    /// on `custom-chat`, and the gemini harness on `gemini-3.8-flash`, in place of the claude
    /// harness on `custom-claude`, for a case without `again`. The plain harness keeps that model.
    /// The first two name the session in `prompt_cache_key`.
    harness: AgentHarness = .claude,
};

const AgentHarness = enum { claude, codex, grok, generic, gemini, plain };

/// The `agent_id` form that only relative addressing offers (`src/core/harness/claude`).
const parent_schema = "{\"type\":\"string\",\"enum\":[\"parent\"]}";

const agent_cases = [_]AgentCase{
    // The child submits, and its completion is the root's next turn.
    .{
        .golden = "claude-direct-agents-spawn",
        .fixture = "zeptos/agents-spawn.json",
        .stdout = "Waiting.\nDone.\n",
    },
    // The root ends its turn, and the child's completion, after its 1 s sleep, starts the next.
    .{
        .golden = "claude-direct-agents-wait",
        .fixture = "zeptos/agents-wait.json",
        .stdout = "Waiting.\nWaited.\n",
    },
    // The child answers without submitting and fails.
    .{
        .golden = "claude-direct-agents-fail",
        .fixture = "zeptos/agents-fail.json",
        .stdout = "Waiting.\nDone.\n",
    },
    // A spawn with a budget is refused, since the host meters no spending.
    .{
        .golden = "claude-direct-agents-budget",
        .fixture = "zeptos/agents-budget.json",
        .stdout = "Refused.\n",
    },
    // A list while it runs, a submission the schema refuses, and a list from the completion.
    .{
        .golden = "claude-direct-agents-list",
        .fixture = "zeptos/agents-list.json",
        .stdout = "Waiting.\nListed.\n",
    },
    // A deferred message queues behind the child's turn and starts its second revision, whose
    // completion steers into the root's turn on the first.
    .{
        .golden = "claude-direct-agents-message",
        .fixture = "zeptos/agents-message.json",
        .stdout = "Sent.\nDone.\n",
    },
    // A close stops the child during its Bash call, with no completion.
    .{
        .golden = "claude-direct-agents-close",
        .fixture = "zeptos/agents-close.json",
        .stdout = "Stopped.\n",
    },
    // An interrupt stops the child's turn. Its completion steers into the model call with the
    // interrupt's answer.
    .{
        .golden = "claude-direct-agents-interrupt",
        .fixture = "zeptos/agents-interrupt.json",
        .stdout = "Done.\n",
    },
    // One child messages its sibling, whose next turn reads it with the follow-up reminder. The
    // sibling's second completion steers into the root's turn on its first.
    .{
        .golden = "claude-direct-agents-siblings",
        .fixture = "zeptos/agents-siblings.json",
        .stdout = "Waiting.\nGot one.\nDone.\n",
    },
    // A resumed session keeps its agent's id, result, and usage, and the next agent takes the
    // next id.
    .{
        .golden = "claude-direct-agents-restart",
        .fixture = "zeptos/agents-wait.json",
        .stdout = "Waiting.\nWaited.\n",
        .again = .{
            .fixture = "zeptos/agents-restart.json",
            .stdout = "Waiting again.\nWaited again.\n",
        },
    },
    // A completion the root read as a prompt before the restart is not routed again: its key is
    // in the root's journal (E3).
    .{
        .golden = null,
        .fixture = "zeptos/agents-spawn.json",
        .stdout = "Waiting.\nDone.\n",
        .again = .{
            .fixture = "zeptos/agents-restart.json",
            .stdout = "Waiting again.\nWaited again.\n",
        },
    },
    // The codex harness's root spawns a codex child, which submits, and its completion is the
    // root's next turn, as in `claude-direct-agents-spawn`.
    .{
        .golden = "codex-direct-agents-spawn",
        .fixture = "zeptos/codex-agents-spawn.json",
        .stdout = "Waiting.\nDone.\n",
        .harness = .codex,
    },
    // The grok harness's root interrupts its child's command. The `grok-agents-interrupt`
    // scenario holds the requests.
    .{
        .golden = null,
        .fixture = "zeptos/grok-agents-interrupt.json",
        .stdout = "Done.\n",
        .harness = .grok,
    },
    // The same flow over Chat Completions (`generic-agents-interrupt`).
    .{
        .golden = null,
        .fixture = "zeptos/generic-agents-interrupt.json",
        .stdout = "Done.\n",
        .harness = .generic,
    },
    // The root's 429 holds the child's next request too (`agents-throttled`). A child that did not
    // wait would make the root answer `Early.`.
    .{
        .golden = null,
        .fixture = "zeptos/agents-throttled.json",
        .stdout = "Held.\nDone.\n",
        .harness = .generic,
    },
    // The same flow over Interactions (`gemini-agents-interrupt`).
    .{
        .golden = null,
        .fixture = "zeptos/gemini-agents-interrupt.json",
        .stdout = "Done.\n",
        .harness = .gemini,
    },
    // The plain harness's root interrupts its child's reply (`plain-agents-interrupt`).
    .{
        .golden = null,
        .fixture = "zeptos/plain-agents-interrupt.json",
        .stdout = "Done.\n",
        .harness = .plain,
    },
    // A close of the child stops its own child first, and both list as closed.
    .{
        .golden = "claude-direct-agents-subtree",
        .fixture = "zeptos/agents-subtree.json",
        .stdout = "Closed.\n",
    },
    // The root calls submit_result and is refused.
    .{
        .golden = "claude-direct-agents-root-submit",
        .fixture = "zeptos/agents-root-submit.json",
        .stdout = "Done.\n",
    },
    // D-3: the child's own child completes into the child as a turn, the
    // child submits from it, and the root reads that second revision. `Done again.` answers
    // only a root request that holds `lead done`, which the child submits only from a request
    // that holds its child's completion.
    .{
        .golden = null,
        .fixture = "zeptos/agents-nested.json",
        .stdout = "Waiting.\nDone.\nDone again.\n",
    },
    // D-7: with `--relative-addressing`, the worker's send to "parent"
    // returns `to_agent_id` 1, so it submits `parent heard`, the lead submits that from the
    // completion that steers into its turn,
    // and only that result is answered `Heard.`. Without the flag, "parent" is no agent id, the
    // worker submits `parent silent`, and the root answers `Done.`.
    // The scripted worker sends "parent" whatever its tools say, so each case also checks that
    // the settings carried the flag to the harness.
    .{
        .golden = null,
        .fixture = "zeptos/agents-relative.json",
        .stdout = "Waiting.\nHeard.\n",
        .flags = &.{"--relative-addressing"},
        .sends = .{ .text = parent_schema, .expect = true },
    },
    .{
        .golden = null,
        .fixture = "zeptos/agents-relative.json",
        .stdout = "Waiting.\nDone.\n",
        .sends = .{ .text = parent_schema, .expect = false },
    },
    // D-2: the greeter messages agent 0, the root, which reads it as a turn of its own and
    // answers `Heard.`, then reads the greeter's completion. A root that refused the message, or
    // never ran a turn on it, would print no `Heard.`.
    .{
        .golden = "claude-direct-agents-root-message",
        .fixture = "zeptos/agents-root-message.json",
        .stdout = "Waiting.\nHeard.\nDone.\n",
    },
};

/// Runs an agent case and compares each session's requests with the golden's (see `AgentCase`),
/// as canonical JSON (`canonical`). A case without `again` also runs `parked_path`, a `zeptos` that
/// closes each idle agent's engine and resumes it from its records, which must send the same
/// requests as `zeptos_path`.
fn matchesAgents(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    parked_path: []const u8,
    fixtures: []const u8,
    case: AgentCase,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-agents-{x}", .{nonce});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    for ([_][]const u8{ work, home }) |dir| try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, base) catch {};
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];
    var real_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buffer[0..try cwd.realPathFile(io, work, &real_buffer)];
    const oracle: ?[]const u8 = if (case.golden) |golden| try goldenPath(
        arena,
        fixtures,
        golden,
    ) else null;

    // A single run is ephemeral, and a case that resumes saves the session.
    std.debug.assert(case.again == null or case.flags.len == 0);
    std.debug.assert(case.again == null or case.harness == .claude);
    const responses = case.harness != .claude;
    const ephemeral: []const []const u8 = if (responses) &.{
        "exec",
        "--orchestration",
        "direct",
        "--ephemeral",
        "--harness",
        @tagName(case.harness),
        "-m",
        switch (case.harness) {
            .claude => unreachable,
            .codex => "custom-gpt",
            .grok => "grok-4.7",
            .generic => "custom-chat",
            .gemini => "gemini-3.8-flash",
            .plain => "custom-claude",
        },
        "--max-depth",
        "2",
    } else &.{
        "exec",
        "--orchestration",
        "direct",
        "--ephemeral",
        "-m",
        "custom-claude",
        "--max-depth",
        "2",
    };
    const first = try agentRun(arena, io, environ, mock_path, fixtures, case.harness, case.fixture, try std.fs.path.join(arena, &.{ base, "record" }), if (case.again == null)
        try std.mem.concat(arena, []const u8, &.{ &.{zeptos_abs}, ephemeral, case.flags, &.{"ping"} })
    else
        &.{
            zeptos_abs,
            "exec",
            "--orchestration",
            "direct",
            "--home",
            home,
            "-m",
            "custom-claude",
            "--max-depth",
            "2",
            "ping",
        }, work, case.stdout) orelse return false;
    const again = case.again orelse {
        // The parked run needs the same empty workspace. A stale marker can release a child early.
        try cwd.deleteTree(io, work);
        try cwd.createDirPath(io, work);
        var parked_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const parked_abs = parked_buffer[0..try cwd.realPathFile(io, parked_path, &parked_buffer)];
        const parked = try agentRun(
            arena,
            io,
            environ,
            mock_path,
            fixtures,
            case.harness,
            case.fixture,
            try std.fs.path.join(arena, &.{ base, "record-parked" }),
            try std.mem.concat(
                arena,
                []const u8,
                &.{ &.{parked_abs}, ephemeral, case.flags, &.{"ping"} },
            ),
            work,
            case.stdout,
        ) orelse return false;
        if (case.sends) |sends| {
            var n: usize = 0;
            const held = while (true) : (n += 1) {
                const path = try std.fs.path.join(
                    arena,
                    &.{ first.record, try arena.print("req-{d}.json", .{n}) },
                );
                const body = bodyOf(arena, io, path) catch |err| switch (err) {
                    error.FileNotFound => break false,
                    else => return err,
                };
                if (std.mem.indexOf(u8, body, sends.text) != null) break true;
            };
            if (held != sends.expect) {
                std.debug.print(
                    "  zeptos's requests {s} {s}\n",
                    .{ if (held) "hold" else "lack", sends.text },
                );
                return false;
            }
        }
        const resident = try sessionsOf(arena, io, first.record, &.{ real, work }, responses);
        if (!try sameAs(
            arena,
            io,
            resident,
            parked.record,
            &.{ real, work },
            "zeptos with resident agents",
            responses,
        )) return false;
        const dir = oracle orelse return true;
        return sameSessions(arena, io, dir, first.record, &.{ real, work }, responses);
    };
    const marker = "zeptos: session ";
    const at = std.mem.lastIndexOf(u8, first.stderr, marker) orelse return false;
    const id = std.mem.trimEnd(u8, first.stderr[at + marker.len ..], "\n");
    const second = try agentRun(
        arena,
        io,
        environ,
        mock_path,
        fixtures,
        .claude,
        again.fixture,
        try std.fs.path.join(arena, &.{ base, "record2" }),
        &.{
            zeptos_abs,
            "exec",
            "--orchestration",
            "direct",
            "--home",
            home,
            "-m",
            "custom-claude",
            "--max-depth",
            "2",
            "--resume",
            id,
            "again",
        },
        work,
        again.stdout,
    ) orelse return false;
    const dir = oracle orelse return true;
    const one = try sameSessions(
        arena,
        io,
        try std.fs.path.join(arena, &.{ dir, "run1" }),
        first.record,
        &.{ real, work },
        false,
    );
    const two = try sameSessions(
        arena,
        io,
        try std.fs.path.join(arena, &.{ dir, "run2" }),
        second.record,
        &.{ real, work },
        false,
    );
    return one and two;
}

/// Runs `argv` in `work` against `fixture`, recording into `record`. Returns the record
/// directory and stderr, or null after printing why the run did not exit 0 with `stdout`.
fn agentRun(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    fixtures: []const u8,
    harness: AgentHarness,
    fixture: []const u8,
    record: []const u8,
    argv: []const []const u8,
    work: []const u8,
    stdout: []const u8,
) !?struct { record: []const u8, stderr: []const u8 } {
    try std.Io.Dir.cwd().createDirPath(io, record);
    var mock = try Mock.startArgs(
        io,
        &.{
            mock_path,
            "script",
            try std.fs.path.join(arena, &.{ fixtures, fixture }),
            "--record",
            record,
        },
    );
    defer mock.stop(io);
    var env = try environ.clone(arena);
    const url = try arena.print("http://127.0.0.1:{d}", .{mock.port});
    const names: [2][]const u8 = switch (harness) {
        .claude, .plain => .{ "ZEPTOS_ANTHROPIC_BASE_URL", "ZEPTOS_ANTHROPIC_API_KEY" },
        .codex => .{ "ZEPTOS_OPENAI_BASE_URL", "ZEPTOS_OPENAI_API_KEY" },
        .grok => .{ "ZEPTOS_XAI_BASE_URL", "ZEPTOS_XAI_API_KEY" },
        .generic => .{ "ZEPTOS_CHAT_BASE_URL", "ZEPTOS_CHAT_API_KEY" },
        .gemini => .{ "ZEPTOS_GOOGLE_BASE_URL", "ZEPTOS_GOOGLE_API_KEY" },
    };
    try env.put(names[0], if (harness == .gemini) try arena.print("{s}/v1beta", .{url}) else url);
    try env.put(names[1], "sk-replay");
    const result = try std.process.run(
        arena,
        io,
        .{ .argv = argv, .cwd = .{ .path = work }, .environ_map = &env },
    );
    if (!result.term.success() or !std.mem.eql(u8, result.stdout, stdout)) {
        std.debug.print(
            "  zeptos exec ({any}): {s}{s}\n",
            .{ result.term, result.stdout, result.stderr },
        );
        return null;
    }
    return .{ .record = record, .stderr = result.stderr };
}

/// Compares each of the golden's sessions in `golden` with zeptos's in `record`, request by request.
/// With `update`, zeptos's sessions are first written as the golden, one session after another, each
/// request's `metadata.user_id`, or on the codex harness its `prompt_cache_key`, naming its
/// session `s<K>` by sorted order.
fn sameSessions(
    arena: std.mem.Allocator,
    io: std.Io,
    golden: []const u8,
    record: []const u8,
    workdirs: []const []const u8,
    codex: bool,
) !bool {
    if (update) {
        const ours = try sessionsOf(arena, io, record, workdirs, codex);
        std.Io.Dir.cwd().deleteTree(io, golden) catch {};
        var n: usize = 0;
        for (ours, 0..) |session, k| for (session) |text| {
            var body = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
            const name = try arena.print("s{d}", .{k});
            if (codex) try body.object.put(arena, "prompt_cache_key", .{ .string = name }) else {
                const user = try std.json.Stringify.valueAlloc(arena, .{ .session_id = name }, .{});
                try body.object.getPtr("metadata").?.object.put(
                    arena,
                    "user_id",
                    .{ .string = user },
                );
            }
            try writeGoldenValue(
                arena,
                io,
                try std.fs.path.join(arena, &.{ golden, try arena.print("req-{d}.json", .{n}) }),
                .{
                    .method = "POST",
                    .path = if (codex) "/v1/responses" else "/v1/messages",
                    .body = body,
                },
            );
            n += 1;
        };
    }
    return sameAs(
        arena,
        io,
        try sessionsOf(arena, io, golden, &.{}, codex),
        record,
        workdirs,
        "the golden",
        codex,
    );
}

/// Compares `theirs`, the sessions of the run named `who`, with zeptos's in `record`.
fn sameAs(
    arena: std.mem.Allocator,
    io: std.Io,
    theirs: []const []const []const u8,
    record: []const u8,
    workdirs: []const []const u8,
    who: []const u8,
    codex: bool,
) !bool {
    const ours = try sessionsOf(arena, io, record, workdirs, codex);
    if (theirs.len != ours.len) {
        std.debug.print("  {s} ran {d} sessions, zeptos {d}\n", .{ who, theirs.len, ours.len });
        return false;
    }
    var same = true;
    for (theirs, 0..) |golden, k| for (golden, 0..) |want, i| {
        // A session pairs with zeptos's that sent the same first request.
        const zeptos = for (ours) |o| {
            if (std.mem.eql(u8, o[0], golden[0])) break o;
        } else {
            std.debug.print(
                "  {s}'s session {d} starts with a request zeptos never sent: {s}\n",
                .{ who, k, golden[0][0..@min(golden[0].len, 160)] },
            );
            same = false;
            break;
        };
        if (i >= zeptos.len) {
            std.debug.print(
                "  session {d} sends {d} requests, {s} sent {d}\n",
                .{ k, zeptos.len, who, golden.len },
            );
            same = false;
            break;
        }
        if (std.mem.eql(u8, want, zeptos[i])) continue;
        same = false;
        const at = std.mem.indexOfDiff(u8, zeptos[i], want) orelse 0;
        const from = at -| 80;
        std.debug.print(
            "  session {d} request {d} differs at byte {d}:\n  zeptos: {s}\n  {s}: {s}\n",
            .{
                k,
                i,
                at,
                zeptos[i][from..@min(zeptos[i].len, at + 80)],
                who,
                want[from..@min(want.len, at + 80)],
            },
        );
    };
    return same;
}

/// The canonical requests in `dir`, grouped by session and sorted by each one's first request.
/// A codex request names its session in `prompt_cache_key`, which a golden holds as `s<K>` and
/// the canonical form as `<session>`.
fn sessionsOf(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    workdirs: []const []const u8,
    codex: bool,
) ![]const []const []const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    var groups: std.ArrayList(std.ArrayList([]const u8)) = .empty;
    var n: usize = 0;
    while (true) : (n += 1) {
        const path = try std.fs.path.join(arena, &.{ dir, try arena.print("req-{d}.json", .{n}) });
        const body = bodyOf(arena, io, path) catch |err| switch (err) {
            error.FileNotFound => break,
            else => return err,
        };
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        // A Chat Completions or Interactions request names no session, so the delegated task tells
        // a child's.
        const session = if (codex) if (value.object.get("prompt_cache_key")) |k|
            k.string
        else if (std.mem.indexOf(u8, body, "Delegated task:") != null) "child" else "root" else (try std.json.parseFromSliceLeaky(
            struct { session_id: []const u8 },
            arena,
            value.object.get("metadata").?.object.get("user_id").?.string,
            .{ .ignore_unknown_fields = true },
        )).session_id;
        var tasks: Tasks = .{ .numbered = false, .counted = false };
        const text = if (codex) codex: {
            var named = try std.json.parseFromSliceLeaky(
                std.json.Value,
                arena,
                try canonicalCodex(arena, body, workdirs),
                .{},
            );
            try named.object.put(arena, "prompt_cache_key", .{ .string = "<session>" });
            break :codex try std.json.Stringify.valueAlloc(arena, named, .{});
        } else try canonical(arena, body, workdirs, null, &tasks);
        const at = for (ids.items, 0..) |id, i| {
            if (std.mem.eql(u8, id, session)) break i;
        } else blk: {
            try ids.append(arena, session);
            try groups.append(arena, .empty);
            break :blk ids.items.len - 1;
        };
        try groups.items[at].append(arena, text);
    }
    const out = try arena.alloc([]const []const u8, groups.items.len);
    for (out, groups.items) |*o, g| o.* = g.items;
    // Sessions start in no fixed order, so they pair by their first request, which holds the
    // prompt or the delegated task.
    std.mem.sort([]const []const u8, out, {}, struct {
        fn less(_: void, a: []const []const u8, b: []const []const u8) bool {
            if (a.len == 0 or b.len == 0) return a.len < b.len;
            return std.mem.lessThan(u8, a[0], b[0]);
        }
    }.less);
    return out;
}

/// Runs `zeptos exec` with the case's prompt in a fresh directory, with a fresh `TMPDIR`, against
/// the case's fixture, and compares the requests it sends with the golden's as canonical JSON (see
/// `canonical`).
fn matchesOracle(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
    case: OracleCase,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-oracle-{x}", .{nonce});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    const temp = try std.fs.path.join(arena, &.{ base, "tmp" });
    try cwd.createDirPath(io, work);
    try cwd.createDirPath(io, record);
    try cwd.createDirPath(io, temp);
    defer cwd.deleteTree(io, base) catch {};

    const fixture = try std.fs.path.join(arena, &.{ fixtures, case.fixture });
    var mock = try Mock.startArgs(io, &.{ mock_path, "script", fixture, "--record", record });
    defer mock.stop(io);
    var env = try environ.clone(arena);
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
    try env.put("TMPDIR", temp);
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    try cwd.createDirPath(io, home);
    for (case.files) |file| {
        const path = try std.fs.path.join(arena, &.{ work, file[0] });
        try cwd.createDirPath(io, std.fs.path.dirname(path).?);
        try cwd.writeFile(io, .{ .sub_path = path, .data = file[1] });
        try env.put("HOME", work);
    }
    for (case.links) |link| {
        const path = try std.fs.path.join(arena, &.{ work, link[0] });
        try cwd.symLink(io, link[1], path, .{});
    }
    const start = try std.fs.path.join(arena, &.{ work, case.start });
    if (case.plan) {
        _ = env.swapRemove("ZEPTOS_ANTHROPIC_API_KEY");
        _ = env.swapRemove("ANTHROPIC_API_KEY");
        // A login record in the format `bindings/zig/host/login.zig` reads.
        try cwd.writeFile(
            io,
            .{
                .sub_path = try std.fs.path.join(arena, &.{ home, "claude.json" }),
                .data = "{\"version\":1,\"access_token\":\"tok-replay\",\"refresh_token\":\"refr" ++
                    "esh-replay\",\"expires_at_ms\":4102444800000}",
            },
        );
    } else try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
    for (case.env) |v| try env.put(v[0], v[1]);
    // The run starts in another directory, so a relative zeptos path must be resolved first.
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];
    // A `claude-code-` golden runs zeptos's default, Code Mode, and the others pass direct calls.
    const mode: []const []const u8 = if (std.mem.startsWith(
        u8,
        case.golden,
        "claude-code-",
    )) &.{} else &.{ "--orchestration", "direct" };
    // An argument names a fixture file as `{fixtures}/...`, resolved for the run's directory.
    var fixtures_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const fixtures_abs = fixtures_buffer[0..try cwd.realPathFile(io, fixtures, &fixtures_buffer)];
    const args = try arena.alloc([]const u8, case.args.len);
    for (case.args, args) |arg, *out| out.* = try std.mem.replaceOwned(
        u8,
        arena,
        arg,
        "{fixtures}",
        fixtures_abs,
    );
    const plain = try std.mem.concat(
        arena,
        []const u8,
        &.{
            &.{ zeptos_abs, "exec" },
            mode,
            &.{ "--ephemeral", "--home", home, "-m", case.model },
            args,
            &.{case.prompt},
        },
    );
    var servers: McpServers = try .start(io, case.mcp, mock_path, fixtures, arena);
    defer servers.stop(io);
    const argv = if (case.mcp != .none) try servers.args(
        arena,
        io,
        case.mcp,
        plain,
        base,
        mock_path,
        fixtures,
    ) else plain;
    const result = try std.process.run(
        arena,
        io,
        .{ .argv = argv, .cwd = .{ .path = start }, .environ_map = &env },
    );
    const exited = switch (result.term) {
        .exited => |code| code == case.exit,
        else => false,
    };
    const stderr_ok = if (case.stderr) |want| std.mem.eql(u8, result.stderr, want) else true;
    if (!exited or !stderr_ok or !std.mem.eql(u8, result.stdout, case.stdout)) {
        std.debug.print(
            "  zeptos exec ({any}): {s}{s}\n",
            .{ result.term, result.stdout, result.stderr },
        );
        return false;
    }
    if (case.wait_ms) |least| {
        const gap = try msOf(
            arena,
            io,
            try std.fs.path.join(arena, &.{ record, "req-1.json" }),
        ) - try msOf(arena, io, try std.fs.path.join(arena, &.{ record, "req-0.json" }));
        if (gap < least) {
            std.debug.print(
                "  zeptos exec waited {d} ms between attempts, the planned wait is {d} ms\n",
                .{ gap, least },
            );
            return false;
        }
    }
    // The shell may see the directory through a symbolic link, as macOS does for /tmp.
    var real_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buffer[0..try cwd.realPathFile(io, work, &real_buffer)];

    const golden = try goldenPath(arena, fixtures, case.golden);
    var same = true;
    var tasks: Tasks = .{ .numbered = case.numbered, .counted = case.counted };
    for (case.requests) |name| {
        const ours_path = try std.fs.path.join(arena, &.{ record, name });
        const golden_file = try std.fs.path.join(arena, &.{ golden, name });
        const ours = try canonical(
            arena,
            try bodyOf(arena, io, ours_path),
            &.{ real, work },
            temp,
            &tasks,
        );
        if (update) try writeGolden(
            arena,
            io,
            ours_path,
            golden_file,
            ours,
            if (case.plan) try planRaw(
                arena,
                try bodyOf(arena, io, ours_path),
                &.{ real, work },
            ) else null,
        );
        const theirs = try canonical(arena, try bodyOf(arena, io, golden_file), &.{}, null, &tasks);
        if (!std.mem.eql(u8, ours, theirs)) {
            same = false;
            const at = std.mem.indexOfDiff(u8, ours, theirs) orelse 0;
            const from = at -| 80;
            std.debug.print(
                "  {s} differs at byte {d}:\n  zeptos:     {s}\n  golden: {s}\n",
                .{
                    name,
                    at,
                    ours[from..@min(ours.len, at + 80)],
                    theirs[from..@min(theirs.len, at + 80)],
                },
            );
        }
        if (case.beta) {
            const Request = struct { headers: struct { @"anthropic-beta": []const u8 } };
            const ours_head = try std.json.parseFromSliceLeaky(
                Request,
                arena,
                try cwd.readFileAlloc(io, ours_path, arena, .limited(16 << 20)),
                .{ .ignore_unknown_fields = true },
            );
            const theirs_head = try std.json.parseFromSliceLeaky(
                Request,
                arena,
                try cwd.readFileAlloc(io, golden_file, arena, .limited(16 << 20)),
                .{ .ignore_unknown_fields = true },
            );
            if (!std.mem.eql(
                u8,
                ours_head.headers.@"anthropic-beta",
                theirs_head.headers.@"anthropic-beta",
            )) {
                std.debug.print(
                    "  {s}: anthropic-beta zeptos {s}, golden {s}\n",
                    .{
                        name,
                        ours_head.headers.@"anthropic-beta",
                        theirs_head.headers.@"anthropic-beta",
                    },
                );
                same = false;
            }
        }
        if (case.plan and !try matchesPlan(arena, io, ours_path, golden_file, &.{ real, work })) {
            std.debug.print("  {s}: the subscription request differs from the golden\n", .{name});
            same = false;
        }
    }
    const extra = try arena.print("{s}/req-{d}.json", .{ record, case.requests.len });
    if (cwd.access(io, extra, .{})) |_| {
        std.debug.print("  zeptos sent more requests than the golden's {d}\n", .{case.requests.len});
        same = false;
    } else |_| {}
    return same;
}

/// Compares a subscription request's line, headers, and raw body with the golden's.
fn matchesPlan(
    arena: std.mem.Allocator,
    io: std.Io,
    ours_path: []const u8,
    theirs_path: []const u8,
    workdirs: []const []const u8,
) !bool {
    const Request = struct {
        path: []const u8,
        headers: std.json.ArrayHashMap([]const u8),
        body: []const u8,
    };
    const Golden = struct {
        path: []const u8,
        headers: std.json.ArrayHashMap([]const u8),
        raw: []const u8,
    };
    const cwd = std.Io.Dir.cwd();
    const ours = try std.json.parseFromSliceLeaky(
        Request,
        arena,
        try cwd.readFileAlloc(io, ours_path, arena, .limited(16 << 20)),
        .{ .ignore_unknown_fields = true },
    );
    const theirs = try std.json.parseFromSliceLeaky(
        Golden,
        arena,
        try cwd.readFileAlloc(io, theirs_path, arena, .limited(16 << 20)),
        .{ .ignore_unknown_fields = true },
    );
    var same = std.mem.eql(u8, ours.path, theirs.path);
    if (!same) std.debug.print("  path: zeptos {s}, golden {s}\n", .{ ours.path, theirs.path });
    if (!std.mem.eql(u8, ours.headers.map.get("authorization") orelse "", "<redacted>")) {
        std.debug.print("  no authorization header\n", .{});
        same = false;
    }
    const session = blk: {
        const Body = struct { metadata: struct { user_id: []const u8 } };
        const parsed = try std.json.parseFromSliceLeaky(
            Body,
            arena,
            ours.body,
            .{ .ignore_unknown_fields = true },
        );
        break :blk (try std.json.parseFromSliceLeaky(
            struct { session_id: []const u8 },
            arena,
            parsed.metadata.user_id,
            .{ .ignore_unknown_fields = true },
        )).session_id;
    };
    var it = theirs.headers.map.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (std.mem.eql(
            u8,
            name,
            "accept-encoding",
        ) or std.mem.eql(u8, name, "connection")) continue;
        const got = ours.headers.map.get(name) orelse "";
        // The OS and architecture are machine facts: the golden holds the machine it was recorded
        // on, so on another machine the expectation is what Claude Code names that machine.
        const builtin = @import("builtin");
        const want = if (std.mem.eql(
            u8,
            name,
            "x-claude-code-session-id",
        )) session else if (std.mem.eql(u8, name, "x-stainless-os")) switch (builtin.os.tag) {
            .macos => "MacOS",
            .linux => "Linux",
            else => entry.value_ptr.*,
        } else if (std.mem.eql(u8, name, "x-stainless-arch")) switch (builtin.cpu.arch) {
            .aarch64 => "arm64",
            .x86_64 => "x64",
            else => entry.value_ptr.*,
        } else entry.value_ptr.*;
        if (!std.mem.eql(u8, got, want)) {
            std.debug.print("  header {s}: zeptos {s}, golden {s}\n", .{ name, got, want });
            same = false;
        }
    }
    const mine = planRaw(arena, ours.body, workdirs) catch |err| {
        std.debug.print("  zeptos's body: {s}\n", .{@errorName(err)});
        return false;
    };
    const golden = theirs.raw;
    if (!std.mem.eql(u8, mine, golden)) {
        const at = std.mem.indexOfDiff(u8, mine, golden) orelse 0;
        const from = at -| 80;
        std.debug.print(
            "  raw body differs at byte {d}:\n  zeptos:     {s}\n  golden: {s}\n",
            .{ at, mine[from..@min(mine.len, at + 80)], golden[from..@min(golden.len, at + 80)] },
        );
        same = false;
    }
    return same;
}

/// A recorded `zeptos exec` run with the codex harness that zeptos must reproduce request for request,
/// printing `stdout`. `file` is written into the working directory first. With `again`, a second
/// run resumes the session with that prompt and prints `again_stdout`.
/// How a case reaches its MCP servers, if it has any.
const McpTransport = enum {
    none,
    stdio,
    http,
    /// One stdio server, `silent`, that answers no call and ends for neither the end of its stdin
    /// nor SIGTERM.
    silent,
};

/// The two `zeptos-mock mcp` servers of an MCP case, on the reference server's recordings: `alpha`
/// on the modern one and `beta` on the legacy one. Over HTTP each listens on its own port.
const McpServers = struct {
    http: [2]?Mock = .{ null, null },

    /// What the config's `headers` must bring to both HTTP servers.
    const authorization = "Bearer replay-key";

    fn start(
        io: std.Io,
        transport: McpTransport,
        mock_path: []const u8,
        fixtures: []const u8,
        arena: std.mem.Allocator,
    ) !McpServers {
        var servers: McpServers = .{};
        if (transport != .http) return servers;
        for ([_][]const u8{
            "everything-http.json",
            "legacy-http.json",
        }, &servers.http) |name, *slot| {
            slot.* = try Mock.startArgs(
                io,
                &.{
                    mock_path,
                    "mcp",
                    try std.fs.path.join(arena, &.{ fixtures, "mcp", name }),
                    "--authorization",
                    authorization,
                },
            );
        }
        std.debug.assert(servers.http[1] != null);
        return servers;
    }

    fn stop(self: *McpServers, io: std.Io) void {
        for (&self.http) |*slot| if (slot.*) |*m| m.stop(io);
    }

    /// `argv` with `--mcp-config` before its last argument, the prompt, naming a config in
    /// `base`. The config names `beta` before `alpha`, so a host must sort them.
    fn args(
        self: *const McpServers,
        arena: std.mem.Allocator,
        io: std.Io,
        transport: McpTransport,
        argv: []const []const u8,
        base: []const u8,
        mock_path: []const u8,
        fixtures: []const u8,
    ) ![]const []const u8 {
        std.debug.assert(argv.len >= 2);
        const cwd = std.Io.Dir.cwd();
        var mock_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const mock = mock_buffer[0..try cwd.realPathFile(io, mock_path, &mock_buffer)];
        var fixtures_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const dir = fixtures_buffer[0..try cwd.realPathFile(io, fixtures, &fixtures_buffer)];
        const config = try std.fs.path.join(arena, &.{ base, "mcp.json" });
        const text = if (transport == .silent) try std.json.Stringify.valueAlloc(arena, .{
            .mcpServers = .{
                // The server finds its fixture only through the config's `env`.
                .silent = .{
                    .command = "sh",
                    .args = .{
                        "-c",
                        "trap '' TERM; \"$0\" mcp \"${FIXTURE:?}\"; while :; do sleep 1; done",
                        mock,
                    },
                    .env = .{
                        .FIXTURE = try std.fs.path.join(arena, &.{ dir, "mcp", "silent-stdio.json" }),
                    },
                },
            },
        }, .{}) else if (self.http[0]) |alpha| try std.json.Stringify.valueAlloc(arena, .{ .mcpServers = .{
            .beta = .{
                .type = "http",
                .url = try arena.print("http://127.0.0.1:{d}/mcp", .{self.http[1].?.port}),
                .headers = .{ .Authorization = authorization },
            },
            .alpha = .{
                .type = "http",
                .url = try arena.print("http://127.0.0.1:{d}/mcp", .{alpha.port}),
                .headers = .{ .Authorization = authorization },
            },
        } }, .{}) else try std.json.Stringify.valueAlloc(arena, .{ .mcpServers = .{
            .beta = .{
                .command = mock,
                .args = .{
                    "mcp",
                    try std.fs.path.join(arena, &.{ dir, "mcp", "legacy-stdio.json" }),
                },
            },
            .alpha = .{
                .command = mock,
                .args = .{
                    "mcp",
                    try std.fs.path.join(arena, &.{ dir, "mcp", "everything-stdio.json" }),
                },
            },
        } }, .{});
        try cwd.writeFile(io, .{ .sub_path = config, .data = text });
        const out = try std.mem.concat(
            arena,
            []const u8,
            &.{ argv[0 .. argv.len - 1], &.{ "--mcp-config", config }, argv[argv.len - 1 ..] },
        );
        std.debug.assert(out.len == argv.len + 2);
        return out;
    }
};

const CodexCase = struct {
    golden: []const u8,
    fixture: []const u8,
    prompt: []const u8,
    requests: []const []const u8,
    stdout: []const u8 = "Done.\n",
    file: ?struct { name: []const u8, bytes: []const u8 } = null,
    /// What `file` must hold after the run, when set.
    after: ?[]const u8 = null,
    again: ?[]const u8 = null,
    again_stdout: []const u8 = "",
    model: []const u8 = "custom-gpt",
    /// zeptos runs with `--harness gemini` and the mock at `ZEPTOS_GOOGLE_BASE_URL`.
    gemini: bool = false,
    /// zeptos runs with no key and a saved ChatGPT login, `acct-1`, so the request's path and its
    /// `content-encoding` and `chatgpt-account-id` are compared too.
    chatgpt: bool = false,
    /// zeptos runs its tool calls on `zeptos hand`, named `h1`, through `--runner-connect`, and the
    /// hand's workspace is the one named `<workdir>`.
    hand: bool = false,
    /// With `hand`: zeptos starts `zeptos hand --stdio` through `--hand` instead of dialing a listener.
    stdio: bool = false,
    /// zeptos runs with `--orchestration code-mode`.
    code_mode: bool = false,
    /// The golden of a case whose tool results this case's requests must carry too, in order.
    same_outputs: ?[]const u8 = null,
    /// zeptos runs with `--mcp-config` naming two `zeptos-mock mcp` servers (`McpServers`).
    mcp: McpTransport = .none,
    /// zeptos runs `--harness grok` with an xAI key and base URL instead of OpenAI's, and no
    /// `--orchestration`, since direct calls are that harness's default.
    grok: bool = false,
    /// With `grok`: the fixture zeptos reads as `--output-schema`.
    schema: ?[]const u8 = null,
};

const codex_cases = [_]CodexCase{
    // The scripts are written from xAI's documentation, so these record zeptos's requests alone.
    .{
        .golden = "grok-tools",
        .fixture = "zeptos/grok-tools.json",
        .prompt = "fix it",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json", "req-3.json" },
        .file = .{ .name = "notes.txt", .bytes = "old line\n" },
        .after = "new line\n",
        .model = "grok-4.7",
        .grok = true,
    },
    // The same tools on a stdio hand, whose results the model reads as it reads a local workspace's.
    .{
        .golden = "grok-hand-tools",
        .fixture = "zeptos/grok-tools.json",
        .prompt = "fix it",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json", "req-3.json" },
        .file = .{ .name = "notes.txt", .bytes = "old line\n" },
        .after = "new line\n",
        .model = "grok-4.7",
        .grok = true,
        .hand = true,
        .stdio = true,
    },
    // The final message is the output, so stdout holds it once.
    .{
        .golden = "grok-structured-output",
        .fixture = "zeptos/grok-structured-output.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "{\"city\": \"Paris\", \"population\": 2102650}\n",
        .model = "grok-4.7",
        .grok = true,
        .schema = "schemas/structured-output.json",
    },
    // The gemini harness through `zeptos`: its key header, its prompt, and a tool round that sends
    // each signature back, then a resumed prompt.
    .{
        .golden = "gemini-tools",
        .fixture = "zeptos/gemini-resume.json",
        .prompt = "say hi",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json" },
        .again = "again",
        .again_stdout = "Hello again.\n",
        .model = "gemini-3.8-flash",
        .gemini = true,
    },
    .{
        .golden = "codex-direct-ping",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
    },
    // The same servers through the codex harness: one namespace tool per server, and in Code Mode
    // the cell finds the tools in `ALL_TOOLS` (`tests/oracle/codex/mcp.json`).
    .{
        .golden = "mcp-codex",
        .fixture = "zeptos/mcp-codex.json",
        .prompt = "ping",
        .requests = &.{ "req-0.json", "req-1.json" },
        .mcp = .stdio,
    },
    .{
        .golden = "mcp-codex-cell",
        .fixture = "zeptos/mcp-codex-cell.json",
        .prompt = "ping",
        .requests = &.{ "req-0.json", "req-1.json" },
        .code_mode = true,
        .mcp = .stdio,
    },
    .{
        .golden = "codex-direct-exec",
        .fixture = "zeptos/codex-exec-echo.json",
        .prompt = "say hi",
        .requests = &.{ "req-0.json", "req-1.json" },
    },
    // `zeptos exec --runner-connect` driving `zeptos hand`.
    .{
        .golden = "codex-hand-exec",
        .fixture = "zeptos/codex-exec-echo.json",
        .prompt = "say hi",
        .requests = &.{ "req-0.json", "req-1.json" },
        .hand = true,
    },
    // The same over the stdio transport, which sends the same requests as the socket.
    .{
        .golden = "codex-hand-exec",
        .fixture = "zeptos/codex-exec-echo.json",
        .prompt = "say hi",
        .requests = &.{ "req-0.json", "req-1.json" },
        .hand = true,
        .stdio = true,
    },
    // A command that prints the provider key and the runner token prints neither, directly or on
    // a stdio hand, which inherits zeptos's environment.
    .{
        .golden = "codex-direct-env",
        .fixture = "zeptos/codex-exec-env.json",
        .prompt = "say hi",
        .requests = &.{ "req-0.json", "req-1.json" },
    },
    .{
        .golden = "codex-hand-env",
        .fixture = "zeptos/codex-exec-env.json",
        .prompt = "say hi",
        .requests = &.{ "req-0.json", "req-1.json" },
        .hand = true,
        .stdio = true,
    },
    .{
        .golden = "codex-direct-apply-patch",
        .fixture = "zeptos/codex-apply-patch.json",
        .prompt = "fix notes",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json" },
        .file = .{ .name = "notes.txt", .bytes = "old line\n" },
    },
    .{
        .golden = "codex-direct-errors",
        .fixture = "zeptos/codex-errors.json",
        .prompt = "go",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json", "req-3.json" },
    },
    .{
        .golden = "codex-direct-two-turns",
        .fixture = "zeptos/codex-two-turns.json",
        .prompt = "ping",
        .requests = &.{ "req-0.json", "req-1.json" },
        .stdout = "pong\n",
        .again = "again",
        .again_stdout = "Hello again.\n",
    },
    // Known models take Codex's Responses lite shape, each with its own prompt.
    .{
        .golden = "codex-known-ping",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "gpt-6.1-sol",
    },
    .{
        .golden = "codex-known-sol62",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "gpt-6.2-sol",
    },
    .{
        .golden = "codex-known-astra62",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "astra",
    },
    .{
        .golden = "codex-known-terra",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "gpt-6.1-terra",
    },
    .{
        .golden = "codex-known-luna",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "gpt-6-luna",
    },
    .{
        .golden = "codex-known-astra",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "gpt-6-astra",
    },
    .{
        .golden = "codex-known-glm",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "glm-5.3",
    },
    .{
        .golden = "codex-known-kimi",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "kimi-k3",
    },
    .{
        .golden = "codex-known-mimo",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "mimo-v2.6-pro",
    },
    .{
        .golden = "codex-known-daybreak",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "gpt-daybreak-blue-latest",
    },
    .{
        .golden = "codex-known-exec",
        .fixture = "zeptos/codex-exec-echo.json",
        .prompt = "say hi",
        .requests = &.{ "req-0.json", "req-1.json" },
        .model = "gpt-6.1-sol",
    },
    // The ChatGPT lane sends the API key's body to ChatGPT's Codex endpoint as zstd.
    .{
        .golden = "codex-chatgpt-ping",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "gpt-6.1-sol",
        .chatgpt = true,
    },
    .{
        .golden = "codex-known-apply-patch",
        .fixture = "zeptos/codex-known-apply-patch.json",
        .prompt = "fix notes",
        .requests = &.{ "req-0.json", "req-1.json" },
        .file = .{ .name = "notes.txt", .bytes = "old line\n" },
        .after = "new line\n",
        .model = "gpt-6.1-sol",
    },
    // Code Mode, with `exec` and `wait` for every model.
    .{
        .golden = "codex-code-cell",
        .fixture = "zeptos/codex-cell.json",
        .prompt = "say hi",
        .requests = &.{ "req-0.json", "req-1.json" },
        .model = "custom-gpt",
        .code_mode = true,
    },
    .{
        .golden = "codex-code-wait",
        .fixture = "zeptos/codex-cell-wait.json",
        .prompt = "say hi",
        .requests = &.{
            "req-0.json",
            "req-1.json",
            "req-2.json",
            "req-3.json",
            "req-4.json",
            "req-5.json",
        },
        .model = "custom-gpt",
        .code_mode = true,
    },
    // A cell whose report passes the sandbox's 16 MiB report cap fails, and the next cell runs and
    // returns its output.
    .{
        .golden = "codex-code-oversize",
        .fixture = "zeptos/codex-cell-oversize.json",
        .prompt = "say hi",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json" },
        .model = "custom-gpt",
        .code_mode = true,
    },
    // Cells on `zeptos hand`: the hand runs each cell and its nested calls, and every `exec` and
    // `wait` result equals the one of the same case with cells beside zeptos (`same_outputs`).
    .{
        .golden = "codex-hand-code-cell",
        .fixture = "zeptos/codex-cell.json",
        .prompt = "say hi",
        .requests = &.{ "req-0.json", "req-1.json" },
        .model = "custom-gpt",
        .code_mode = true,
        .hand = true,
        .same_outputs = "codex-code-cell",
    },
    .{
        .golden = "codex-hand-code-wait",
        .fixture = "zeptos/codex-cell-wait.json",
        .prompt = "say hi",
        .requests = &.{
            "req-0.json",
            "req-1.json",
            "req-2.json",
            "req-3.json",
            "req-4.json",
            "req-5.json",
        },
        .model = "custom-gpt",
        .code_mode = true,
        .hand = true,
        .stdio = true,
        .same_outputs = "codex-code-wait",
    },
    .{
        .golden = "codex-code-ping",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "custom-gpt",
        .code_mode = true,
    },
    .{
        .golden = "codex-code-sol",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "gpt-6.1-sol",
        .code_mode = true,
    },
    .{
        .golden = "codex-code-sol62",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "gpt-6.2-sol",
        .code_mode = true,
    },
    .{
        .golden = "codex-code-astra62",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "astra",
        .code_mode = true,
    },
    .{
        .golden = "codex-code-terra",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "gpt-6.1-terra",
        .code_mode = true,
    },
    .{
        .golden = "codex-code-luna",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "gpt-6-luna",
        .code_mode = true,
    },
    .{
        .golden = "codex-code-astra",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "gpt-6-astra",
        .code_mode = true,
    },
    .{
        .golden = "codex-code-glm",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "glm-5.3",
        .code_mode = true,
    },
    .{
        .golden = "codex-code-kimi",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "kimi-k3",
        .code_mode = true,
    },
    .{
        .golden = "codex-code-mimo",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "mimo-v2.6-pro",
        .code_mode = true,
    },
    .{
        .golden = "codex-code-daybreak",
        .fixture = "zeptos/codex-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
        .model = "gpt-daybreak-blue-latest",
        .code_mode = true,
    },
    .{
        .golden = "codex-known-two-turns",
        .fixture = "zeptos/codex-two-turns.json",
        .prompt = "ping",
        .requests = &.{ "req-0.json", "req-1.json" },
        .stdout = "pong\n",
        .again = "again",
        .again_stdout = "Hello again.\n",
        .model = "gpt-6.1-sol",
    },
};

/// Runs a codex case in a fresh directory and compares each request with the golden's after
/// `canonicalCodex`.
fn matchesCodex(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
    case: CodexCase,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-codex-{x}", .{nonce});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    const hand_work = try std.fs.path.join(arena, &.{ base, "hand" });
    for ([_][]const u8{ work, record, home, hand_work }) |dir| try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, base) catch {};
    const tool_dir = if (case.hand) hand_work else work;
    if (case.file) |file| try cwd.writeFile(
        io,
        .{ .sub_path = try std.fs.path.join(arena, &.{ tool_dir, file.name }), .data = file.bytes },
    );

    const fixture = try std.fs.path.join(arena, &.{ fixtures, case.fixture });
    var mock = try Mock.startArgs(io, &.{ mock_path, "script", fixture, "--record", record });
    defer mock.stop(io);
    var env = try environ.clone(arena);
    // Only the OpenAI base URL is set, so zeptos picks the codex harness for an unknown model.
    _ = env.swapRemove("ZEPTOS_ANTHROPIC_BASE_URL");
    try env.put("ZEPTOS_OPENAI_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
    try env.put("ZEPTOS_OPENAI_API_KEY", "sk-replay");
    if (case.grok) {
        _ = env.swapRemove("ZEPTOS_OPENAI_BASE_URL");
        _ = env.swapRemove("ZEPTOS_OPENAI_API_KEY");
        try env.put("ZEPTOS_XAI_BASE_URL", try arena.print("http://127.0.0.1:{d}/v1", .{mock.port}));
        try env.put("ZEPTOS_XAI_API_KEY", "xai-replay");
    }
    if (case.gemini) {
        const google_url = try arena.print("http://127.0.0.1:{d}/v1beta", .{mock.port});
        try env.put("ZEPTOS_GOOGLE_BASE_URL", google_url);
        try env.put("ZEPTOS_GOOGLE_API_KEY", "goog-replay");
    }
    if (case.chatgpt) {
        _ = env.swapRemove("ZEPTOS_OPENAI_API_KEY");
        _ = env.swapRemove("OPENAI_API_KEY");
        try env.put(
            "ZEPTOS_CHATGPT_BASE_URL",
            try arena.print("http://127.0.0.1:{d}/backend-api/codex", .{mock.port}),
        );
        try cwd.writeFile(
            io,
            .{
                .sub_path = try std.fs.path.join(arena, &.{ home, "chatgpt.json" }),
                .data = "{\"version\":1,\"access_token\":\"access-1\",\"refresh_token\":\"refres" ++
                    "h-1\",\"expires_at_ms\":4102444800000,\"account_id\":\"acct-1\"}",
            },
        );
    }
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];

    // A single turn runs with `--ephemeral`, and a resumed one saves the session.
    var hand: ?std.process.Child = null;
    defer if (hand) |*h| h.kill(io);
    var runner: []const u8 = "";
    if (case.hand and case.stdio) {
        // `tee` keeps every frame the brain sends, for the credential check below (H1).
        runner = try arena.print(
            "tee {s}/frames | {s} hand --stdio --name h1 -C {s}",
            .{ base, zeptos_abs, hand_work },
        );
    } else if (case.hand) {
        hand = try std.process.spawn(
            io,
            .{
                .argv = &.{
                    zeptos_abs,
                    "hand",
                    "--listen",
                    "127.0.0.1:0",
                    "--name",
                    "h1",
                    "--token",
                    "t",
                    "-C",
                    hand_work,
                },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .pipe,
            },
        );
        var buffer: [512]u8 = undefined;
        var reader = hand.?.stderr.?.reader(io, &buffer);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        const marker = "listening on ";
        const from = (std.mem.indexOf(
            u8,
            line,
            marker,
        ) orelse return error.BadHandOutput) + marker.len;
        const end = std.mem.indexOfScalarPos(u8, line, from, ' ') orelse return error.BadHandOutput;
        runner = try arena.print("ws://{s}", .{line[from..end]});
        try env.put("ZEPTOS_RUNNER_TOKEN", "t");
    }
    const first: []const []const u8 = if (case.schema) |schema|
        &.{
            zeptos_abs,
            "exec",
            "--harness",
            "grok",
            "--ephemeral",
            "-m",
            case.model,
            "--output-schema",
            try cwd.realPathFileAlloc(
                io,
                try std.fs.path.join(arena, &.{ fixtures, schema }),
                arena,
            ),
            case.prompt,
        }
    else if (case.grok and case.hand)
        &.{
            zeptos_abs,
            "exec",
            "--harness",
            "grok",
            "--ephemeral",
            "-m",
            case.model,
            if (case.stdio) "--hand" else "--runner-connect",
            runner,
            case.prompt,
        }
    else if (case.grok)
        &.{ zeptos_abs, "exec", "--harness", "grok", "--ephemeral", "-m", case.model, case.prompt }
    else if (case.hand and case.code_mode)
        &.{
            zeptos_abs,
            "exec",
            "--ephemeral",
            "-m",
            case.model,
            if (case.stdio) "--hand" else "--runner-connect",
            runner,
            case.prompt,
        }
    else if (case.hand)
        &.{
            zeptos_abs,
            "exec",
            "--orchestration",
            "direct",
            "--ephemeral",
            "-m",
            case.model,
            if (case.stdio) "--hand" else "--runner-connect",
            runner,
            case.prompt,
        }
    else if (case.chatgpt)
        &.{
            zeptos_abs,
            "exec",
            "--orchestration",
            "direct",
            "--ephemeral",
            "--home",
            home,
            "-m",
            case.model,
            case.prompt,
        }
    else if (case.code_mode)
        // zeptos's default.
        &.{ zeptos_abs, "exec", "--ephemeral", "-m", case.model, case.prompt }
    else if (case.again == null)
        &.{
            zeptos_abs,
            "exec",
            "--orchestration",
            "direct",
            "--ephemeral",
            "-m",
            case.model,
            case.prompt,
        }
    else
        &.{
            zeptos_abs,
            "exec",
            "--orchestration",
            "direct",
            "--home",
            home,
            "-m",
            case.model,
            case.prompt,
        };
    var servers: McpServers = try .start(io, case.mcp, mock_path, fixtures, arena);
    defer servers.stop(io);
    const harness: []const []const u8 = if (case.gemini) &.{ "--harness", "gemini" } else &.{};
    const named = try std.mem.concat(arena, []const u8, &.{ first[0..2], harness, first[2..] });
    const argv = if (case.mcp != .none) try servers.args(
        arena,
        io,
        case.mcp,
        named,
        base,
        mock_path,
        fixtures,
    ) else named;
    const result = try std.process.run(
        arena,
        io,
        .{ .argv = argv, .cwd = .{ .path = work }, .environ_map = &env },
    );
    if (!result.term.success() or !std.mem.eql(u8, result.stdout, case.stdout)) {
        std.debug.print(
            "  zeptos exec ({any}): {s}{s}\n",
            .{ result.term, result.stdout, result.stderr },
        );
        return false;
    }
    if (case.hand and case.stdio) {
        // H1: no frame to a hand carries a credential, neither the key nor an authorization
        // field (specs/011-hands).
        const frames = try cwd.readFileAlloc(
            io,
            try std.fs.path.join(arena, &.{ base, "frames" }),
            arena,
            .limited(16 << 20),
        );
        for ([_][]const u8{
            "sk-replay",
            "xai-replay",
            "authorization",
            "Bearer",
        }) |secret| if (frames.len == 0 or std.mem.indexOf(u8, frames, secret) != null) {
            std.debug.print(
                "  the frames to the hand hold {s}: {s}\n",
                .{ if (frames.len == 0) "nothing" else secret, frames[0..@min(frames.len, 400)] },
            );
            return false;
        };
    }
    if (case.again) |again| {
        const marker = "zeptos: session ";
        const at = std.mem.lastIndexOf(u8, result.stderr, marker) orelse return false;
        const id = std.mem.trimEnd(u8, result.stderr[at + marker.len ..], "\n");
        const second = try std.process.run(
            arena,
            io,
            .{
                .argv = try std.mem.concat(arena, []const u8, &.{ &.{ zeptos_abs, "exec" }, harness, &.{
                    "--orchestration",
                    "direct",
                    "--home",
                    home,
                    "-m",
                    case.model,
                    "--resume",
                    id,
                    again,
                } }),
                .cwd = .{ .path = work },
                .environ_map = &env,
            },
        );
        if (!second.term.success() or !std.mem.eql(u8, second.stdout, case.again_stdout)) {
            std.debug.print(
                "  zeptos exec --resume ({any}): {s}{s}\n",
                .{ second.term, second.stdout, second.stderr },
            );
            return false;
        }
    }

    var real_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buffer[0..try cwd.realPathFile(
        io,
        tool_dir,
        &real_buffer,
    )];
    const golden = try goldenPath(arena, fixtures, case.golden);
    if (case.after) |want| {
        const got = try cwd.readFileAlloc(
            io,
            try std.fs.path.join(arena, &.{ tool_dir, case.file.?.name }),
            arena,
            .limited(1 << 20),
        );
        if (!std.mem.eql(u8, got, want)) {
            std.debug.print("  {s} holds {s}\n", .{ case.file.?.name, got });
            return false;
        }
    }
    var same = true;
    for (case.requests) |name| {
        const ours_path = try std.fs.path.join(arena, &.{ record, name });
        const golden_file = try std.fs.path.join(arena, &.{ golden, name });
        const ours = try canonicalCodex(
            arena,
            try bodyOf(arena, io, ours_path),
            &.{ real, tool_dir },
        );
        if (update) try writeGolden(arena, io, ours_path, golden_file, ours, null);
        const theirs = try canonicalCodex(arena, try bodyOf(arena, io, golden_file), &.{});
        if (!std.mem.eql(u8, ours, theirs)) {
            same = false;
            const at = std.mem.indexOfDiff(u8, ours, theirs) orelse 0;
            const from = at -| 80;
            std.debug.print(
                "  {s} differs at byte {d}:\n  zeptos:     {s}\n  golden: {s}\n",
                .{
                    name,
                    at,
                    ours[from..@min(ours.len, at + 80)],
                    theirs[from..@min(theirs.len, at + 80)],
                },
            );
        }
        if (!try sameHead(arena, io, ours_path, golden_file)) same = false;
    }
    if (case.chatgpt) for (case.requests) |name| {
        const Head = struct { path: []const u8, headers: std.json.ArrayHashMap([]const u8) };
        const ours = try std.json.parseFromSliceLeaky(
            Head,
            arena,
            try cwd.readFileAlloc(
                io,
                try std.fs.path.join(arena, &.{ record, name }),
                arena,
                .limited(16 << 20),
            ),
            .{ .ignore_unknown_fields = true },
        );
        const theirs = try std.json.parseFromSliceLeaky(
            Head,
            arena,
            try cwd.readFileAlloc(
                io,
                try std.fs.path.join(arena, &.{ golden, name }),
                arena,
                .limited(16 << 20),
            ),
            .{ .ignore_unknown_fields = true },
        );
        if (!std.mem.eql(u8, ours.path, theirs.path)) {
            std.debug.print(
                "  {s}: zeptos posts {s}, the golden {s}\n",
                .{ name, ours.path, theirs.path },
            );
            same = false;
        }
        for ([_][]const u8{ "content-encoding", "chatgpt-account-id" }) |header| {
            const got = ours.headers.map.get(header) orelse "";
            const want = theirs.headers.map.get(header).?;
            if (!std.mem.eql(u8, got, want)) {
                std.debug.print(
                    "  {s}: zeptos sends {s} {s}, the golden {s}\n",
                    .{ name, header, got, want },
                );
                same = false;
            }
        }
        if (!std.mem.eql(u8, ours.headers.map.get("authorization") orelse "", "<redacted>")) {
            std.debug.print("  {s}: no authorization header\n", .{name});
            same = false;
        }
    };
    // The same tool results, in the same order, as the case it names, whose cells ran elsewhere.
    if (case.same_outputs) |other| for (case.requests) |name| {
        const mine = try toolOutputs(
            arena,
            try canonicalCodex(
                arena,
                try bodyOf(arena, io, try std.fs.path.join(arena, &.{ golden, name })),
                &.{},
            ),
        );
        const theirs = try toolOutputs(
            arena,
            try canonicalCodex(
                arena,
                try bodyOf(
                    arena,
                    io,
                    try std.fs.path.join(arena, &.{ try goldenPath(arena, fixtures, other), name }),
                ),
                &.{},
            ),
        );
        if (!std.mem.eql(u8, mine, theirs)) {
            std.debug.print(
                "  {s}: the tool results differ from tests/golden/{s}:\n  here:  {s}\n  there: " ++
                    "{s}\n",
                .{ name, other, mine, theirs },
            );
            same = false;
        }
    };
    const extra = try arena.print("{s}/req-{d}.json", .{ record, case.requests.len });
    if (cwd.access(io, extra, .{})) |_| {
        std.debug.print("  zeptos sent more requests than the golden's {d}\n", .{case.requests.len});
        same = false;
    } else |_| {}
    return same;
}

/// The `output` of every tool result item in a canonical Responses body, in order, as JSON.
fn toolOutputs(arena: std.mem.Allocator, body: []const u8) ![]const u8 {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    var outputs: std.json.Array = .init(arena);
    for (value.object.get("input").?.array.items) |item| {
        const kind = item.object.get("type") orelse continue;
        if (kind != .string) continue;
        if (!std.mem.eql(
            u8,
            kind.string,
            "custom_tool_call_output",
        ) and !std.mem.eql(u8, kind.string, "function_call_output")) continue;
        try outputs.append(item.object.get("output").?);
    }
    return std.json.Stringify.valueAlloc(arena, std.json.Value{ .array = outputs }, .{});
}

/// A machine fact or a random value in a request body, from after `open` to `close`, which a
/// comparison names `name`.
const Span = struct { open: []const u8, close: []const u8, name: []const u8 };

/// `text` with each span's value named. A value that holds a quote crosses a JSON string, so it
/// stays, as apply_patch's own `Wall time: 0.0000` does where no process follows.
fn nameSpans(arena: std.mem.Allocator, body: []const u8, spans: []const Span) ![]const u8 {
    var text = body;
    for (spans) |span| {
        var out: std.ArrayList(u8) = .empty;
        var rest = text;
        while (std.mem.indexOf(u8, rest, span.open)) |at| {
            const start = at + span.open.len;
            const end = std.mem.indexOfPos(u8, rest, start, span.close) orelse break;
            if (std.mem.indexOfScalar(u8, rest[start..end], '"') != null) {
                try out.appendSlice(arena, rest[0..start]);
                rest = rest[start..];
                continue;
            }
            try out.appendSlice(arena, rest[0..start]);
            try out.appendSlice(arena, span.name);
            rest = rest[end..];
        }
        try out.appendSlice(arena, rest);
        text = out.items;
    }
    return text;
}

/// A Responses body in zeptos's key order, as std.json reads and writes it, with machine facts and
/// ids named:
/// - the working directory becomes `<workdir>`, and the session, read from `client_metadata`
///   or on the grok harness from `prompt_cache_key`, `<session>`. Both are machine facts or random;
/// - `<current_date>` and `<timezone>` of the environment context become `<date>` and `<tz>`, and so
///   do the grok harness's `Date:` and `Time zone:` lines;
/// - each `Chunk ID:` and the `Wall time:` of a command that ran become `<chunk>` and `<wall>`,
///   since the chunk id is random and the wall time measured, and so does the `Wall time` of a
///   Code Mode `exec` output's header, which times the cell, and of an MCP call's output, which
///   times the call, and how long a nested call still
///   running at a yield has run, `<ran>`;
/// - every `msg_`, `fco_`, `ctco_`, and `at_` item id becomes `<id-N>` by first appearance.
///   Server ids stay.
fn canonicalCodex(
    arena: std.mem.Allocator,
    body: []const u8,
    workdirs: []const []const u8,
) ![]const u8 {
    var text = try spawnSessions(arena, body);
    for (workdirs) |dir| text = try std.mem.replaceOwned(u8, arena, text, dir, "<workdir>");
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const session = if (value.object.get("client_metadata")) |m| m.object.get(
        "session_id",
    ).?.string else if (value.object.get("prompt_cache_key")) |k| k.string else "<session>";
    text = try std.json.Stringify.valueAlloc(arena, value, .{});
    text = try std.mem.replaceOwned(u8, arena, text, session, "<session>");
    const spans = [_]Span{
        .{ .open = "<current_date>", .close = "</current_date>", .name = "<date>" },
        .{ .open = "<timezone>", .close = "</timezone>", .name = "<tz>" },
        // The grok harness's environment.
        .{ .open = "\\nDate: ", .close = "\\n", .name = "<date>" },
        .{ .open = "\\nTime zone: ", .close = "\\n", .name = "<tz>" },
        // The gemini harness's lines about the machine.
        .{ .open = "- Shell: ", .close = "\\n", .name = "<shell>" },
        .{ .open = "- Date: ", .close = "\\n", .name = "<date>" },
        .{ .open = "- Time zone: ", .close = "\\n", .name = "<tz>" },
        .{ .open = "Chunk ID: ", .close = "\\n", .name = "<chunk>" },
        .{ .open = "Wall time: ", .close = " seconds\\nProcess exited", .name = "<wall>" },
        // An MCP call's output header, which times the call.
        .{ .open = "Wall time: ", .close = " seconds\\nOutput:", .name = "<wall>" },
        // A Code Mode `exec` output's header.
        .{ .open = "\\nWall time ", .close = " seconds\\nOutput:", .name = "<wall>" },
        // A nested call still running at a Code Mode yield.
        .{ .open = ", running for ", .close = " s", .name = "<ran>" },
    };
    text = try nameSpans(arena, text, &spans);
    // Item ids by first appearance.
    var out: std.ArrayList(u8) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    var rest = text;
    const key = "\"id\":\"";
    while (std.mem.indexOf(u8, rest, key)) |at| {
        const start = at + key.len;
        try out.appendSlice(arena, rest[0..start]);
        rest = rest[start..];
        const named = for ([_][]const u8{ "msg_", "fco_", "ctco_", "at_" }) |prefix| {
            if (std.mem.startsWith(u8, rest, prefix)) break true;
        } else false;
        if (!named) continue;
        const end = std.mem.indexOfScalar(u8, rest, '"').?;
        const id = rest[0..end];
        const n = for (seen.items, 0..) |known, k| {
            if (std.mem.eql(u8, known, id)) break k;
        } else blk: {
            try seen.append(arena, id);
            break :blk seen.items.len - 1;
        };
        try out.print(arena, "<id-{d}>", .{n});
        rest = rest[end..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

/// A scripted `zeptos exec -m custom-chat` run with the generic harness over Chat Completions, whose
/// requests must equal the golden `tests/golden/<golden>`, with the same stdout and exit code.
const GenericCase = struct {
    golden: []const u8,
    fixture: []const u8,
    prompt: []const u8,
    requests: []const []const u8,
    stdout: []const u8 = "Done.\n",
    exit: u8 = 0,
};

const generic_cases = [_]GenericCase{
    .{
        .golden = "generic-ping",
        .fixture = "zeptos/generic-ping.json",
        .prompt = "ping",
        .requests = &.{"req-0.json"},
        .stdout = "pong\n",
    },
    .{
        .golden = "generic-tools",
        .fixture = "zeptos/generic-tools.json",
        .prompt = "do it",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json", "req-3.json" },
    },
    .{
        .golden = "generic-tool-edges",
        .fixture = "zeptos/generic-tool-edges.json",
        .prompt = "do it",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json", "req-3.json" },
    },
    // A 500 and a 429 are sent again, and an error chunk after `Partial` ends the turn.
    .{
        .golden = "generic-errors",
        .fixture = "zeptos/generic-errors.json",
        .prompt = "ping",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json" },
        .stdout = "Partial\n",
        .exit = 1,
    },
};

/// An exchange recorded from a real provider with `zeptos exec` and the generic harness, which `zeptos
/// exec` must replay with the same requests and stdout. `workdir` is the directory the recording
/// ran in, and `files` what it held. `tests/fixtures/README.md` lists how each was recorded.
/// `provider`, when set, runs `zeptos exec --provider` with the mock at that provider's base URL
/// variable instead of `ZEPTOS_CHAT_BASE_URL`, so the catalog routes the model. Its requests must
/// carry no key though `ZEPTOS_<NAME>_API_KEY` is set, since the providers recorded so far take none.
const ProviderCase = struct {
    fixture: []const u8,
    model: []const u8,
    prompt: []const u8,
    workdir: []const u8,
    files: []const [2][]const u8 = &.{},
    stdout: []const u8,
    provider: ?[]const u8 = null,
};

const provider_cases = [_]ProviderCase{
    .{
        .fixture = "ollama/ping.json",
        .model = "qwen2.5:0.5b",
        .prompt = "Reply with the single word pong.",
        .workdir = "/tmp/ollrec",
        .stdout = "pong\n",
    },
    .{
        .fixture = "ollama/tools.json",
        .model = "qwen2.5:0.5b",
        .prompt = "Use the exec_command tool to print notes.txt, then tell me its second line.",
        .workdir = "/tmp/ollrec",
        .files = &.{.{ "notes.txt", "one\ntwo\nthree\n" }},
        .stdout = "The second line of the notes.txt file is \"two\".\n",
    },
    // The catalog's ollama entry: generic over Chat Completions at `ZEPTOS_OLLAMA_BASE_URL`, no key.
    .{
        .fixture = "ollama/ping.json",
        .model = "qwen2.5:0.5b",
        .prompt = "Reply with the single word pong.",
        .workdir = "/tmp/ollrec",
        .stdout = "pong\n",
        .provider = "ollama",
    },
};

/// A `zeptos exec --provider` run that the catalog routes to the mock: the path its request takes, the
/// header its key travels in, and the line on stderr that says how far zeptos checked the provider.
const RouteCase = struct {
    provider: []const u8,
    model: []const u8,
    harness: ?[]const u8 = null,
    fixture: []const u8,
    /// The variable that names the mock, and what follows the mock's origin in it.
    base_url: [2][]const u8,
    /// The variable that holds the key.
    key: []const u8,
    path: []const u8,
    header: []const u8,
    stdout: []const u8 = "pong\n",
    stderr: []const u8,
};

const route_cases = [_]RouteCase{
    .{
        .provider = "groq",
        .model = "openai/gpt-oss-120b",
        .fixture = "zeptos/generic-ping.json",
        .base_url = .{ "ZEPTOS_GROQ_BASE_URL", "/openai/v1" },
        .key = "GROQ_API_KEY",
        .path = "/openai/v1/chat/completions",
        .header = "authorization",
        .stderr = "zeptos: groq is checked against recorded replies, not a live turn\n",
    },
    // Messages moves with the base URL of Chat Completions, and takes the key in its own header.
    .{
        .provider = "minimax",
        .model = "MiniMax-M4",
        .harness = "claude",
        .fixture = "anthropic/hello.json",
        .base_url = .{ "ZEPTOS_MINIMAX_BASE_URL", "/v1" },
        .key = "ZEPTOS_MINIMAX_API_KEY",
        .path = "/anthropic/v1/messages",
        .header = "x-api-key",
        .stdout = "Hello from zeptos.\n",
        .stderr = "zeptos: minimax is checked against recorded replies, not a live turn\n",
    },
    // DeepSeek's models stay on Chat Completions, and a caller names Codex CLI's harness.
    .{
        .provider = "deepseek",
        .model = "deepseek-flash",
        .fixture = "zeptos/generic-ping.json",
        .base_url = .{ "ZEPTOS_DEEPSEEK_BASE_URL", "" },
        .key = "DEEPSEEK_API_KEY",
        .path = "/chat/completions",
        .header = "authorization",
        .stderr = "zeptos: nobody has checked deepseek with zeptos yet\n",
    },
    // The mock refuses the custom `exec` that DeepSeek does.
    .{
        .provider = "deepseek",
        .model = "deepseek-flash",
        .harness = "codex",
        .fixture = "zeptos/codex-ping.json",
        .base_url = .{ "ZEPTOS_DEEPSEEK_BASE_URL", "" },
        .key = "DEEPSEEK_API_KEY",
        .path = "/responses",
        .header = "authorization",
        .stderr = "zeptos: nobody has checked deepseek with zeptos yet\n",
    },
    // Interactions leaves the `/openai` of Chat Completions, takes the key in a header of its own,
    // and has no recording.
    .{
        .provider = "google",
        .model = "gemini-3.8-flash",
        .harness = "gemini",
        .fixture = "zeptos/gemini-ping.json",
        .base_url = .{ "ZEPTOS_GOOGLE_BASE_URL", "/v1beta/openai" },
        .key = "GEMINI_API_KEY",
        .path = "/v1beta/interactions",
        .header = "x-goog-api-key",
        .stderr = "zeptos: nobody has checked google with the gemini harness yet\n",
    },
    // The catalog's URL names the variable, and the model runs on Responses.
    .{
        .provider = "neon",
        .model = "gpt-5",
        .fixture = "zeptos/codex-ping.json",
        .base_url = .{ "NEON_AI_GATEWAY_BASE_URL", "" },
        .key = "NEON_AI_GATEWAY_TOKEN",
        .path = "/openai/v1/responses",
        .header = "authorization",
        .stderr = "zeptos: nobody has checked neon with zeptos yet\n",
    },
};

fn routes(
    arena: std.mem.Allocator,
    io: std.Io,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
    case: RouteCase,
) !bool {
    const cwd = std.Io.Dir.cwd();
    const base = try arena.print("/tmp/zeptos-replay-route-{s}", .{case.provider});
    cwd.deleteTree(io, base) catch {};
    try cwd.createDirPath(io, base);
    defer cwd.deleteTree(io, base) catch {};
    const fixture = try std.fs.path.join(arena, &.{ fixtures, case.fixture });
    var mock = try Mock.startArgs(io, &.{ mock_path, "replay", fixture, "--record", base });
    defer mock.stop(io);
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", base);
    try env.put(
        case.base_url[0],
        try arena.print("http://127.0.0.1:{d}{s}", .{ mock.port, case.base_url[1] }),
    );
    try env.put(case.key, "key");
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        zeptos_path, "exec", "--ephemeral", "--provider", case.provider, "-m", case.model,
    });
    if (case.harness) |name| try argv.appendSlice(arena, &.{ "--harness", name });
    try argv.append(arena, "ping");
    const result = try std.process.run(arena, io, .{ .argv = argv.items, .environ_map = &env });

    const Head = struct { path: []const u8, headers: std.json.Value };
    const sent = std.json.parseFromSliceLeaky(
        Head,
        arena,
        cwd.readFileAlloc(io, try arena.print("{s}/req-0.json", .{base}), arena, .limited(16 << 20)) catch "{}",
        .{ .ignore_unknown_fields = true },
    ) catch Head{ .path = "", .headers = .{ .object = .empty } };
    // The key travels in one header, never in two. Only OpenAI's backend takes the
    // lite shape.
    var keys: u32 = 0;
    for ([_][]const u8{ "authorization", "x-api-key", "x-goog-api-key" }) |name| {
        if (sent.headers.object.get(name) != null) keys += 1;
    }
    if (result.term.success() and std.mem.eql(u8, result.stdout, case.stdout) and
        std.mem.eql(u8, result.stderr, case.stderr) and std.mem.eql(u8, sent.path, case.path) and
        sent.headers.object.get(case.header) != null and keys == 1 and
        sent.headers.object.get("x-openai-internal-codex-responses-lite") == null)
        return true;
    std.debug.print(
        "  zeptos ({any}) sent {s}: stdout {s}\n  stderr {s}\n",
        .{ result.term, sent.path, result.stdout, result.stderr },
    );
    return false;
}

/// `zeptos login groq` saves the key a turn sends, which `login status` names and `logout` deletes,
/// and `providers.json` adds a provider whose Messages model a turn runs on.
fn providerKeys(
    arena: std.mem.Allocator,
    io: std.Io,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    const base = "/tmp/zeptos-replay-keys";
    cwd.deleteTree(io, base) catch {};
    try cwd.createDirPath(io, base ++ "/record");
    defer cwd.deleteTree(io, base) catch {};
    const fixture = try std.fs.path.join(arena, &.{ fixtures, "zeptos/generic-ping.json" });
    var mock = try Mock.startArgs(
        io,
        &.{ mock_path, "script", fixture, "--record", base ++ "/record" },
    );
    defer mock.stop(io);
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", base);
    try env.put("ZEPTOS", zeptos_path);
    try env.put(
        "ZEPTOS_GROQ_BASE_URL",
        try arena.print("http://127.0.0.1:{d}/openai/v1", .{mock.port}),
    );
    try cwd.createDirPath(io, base ++ "/.zeptos");
    try cwd.writeFile(io, .{
        .sub_path = base ++ "/.zeptos/providers.json",
        .data = try arena.print(
            \\{{"acme":{{"baseUrl":"http://127.0.0.1:{d}/v1","keyEnv":["ACME_KEY"],
            \\"models":{{"acme-large":{{"contextWindow":200000}}}}}}}}
        , .{mock.port}),
    });
    const Step = struct { command: []const u8, stdout: []const u8, stderr: []const u8 = "" };
    const saved = "saved the key of Groq in " ++ base ++ "/.zeptos/keys/groq\n";
    const checked = "zeptos: groq is checked against recorded replies, not a live turn\n";
    const out = "not signed in to Claude\nnot signed in to ChatGPT\n";
    const groq = "$ZEPTOS exec --ephemeral --provider groq -m openai/gpt-oss-120b ping";
    for ([_]Step{
        .{ .command = "printf ' key-1 \\nkey-2\\n' | $ZEPTOS login groq", .stdout = saved },
        .{ .command = "cat $HOME/.zeptos/keys/groq", .stdout = "key-1" },
        .{ .command = "ls -l $HOME/.zeptos/keys | grep -c '^-rw-------'", .stdout = "1\n" },
        .{ .command = "$ZEPTOS login status", .stdout = out ++ "a saved key of Groq\n" },
        .{ .command = groq, .stdout = "pong\n", .stderr = checked },
        // Groq's saved key goes to no other provider.
        .{
            .command = "$ZEPTOS exec --ephemeral --provider acme -m acme-large ping",
            .stdout = "pong\n",
        },
        .{ .command = "$ZEPTOS logout groq", .stdout = "deleted the key of groq\n" },
        .{ .command = groq, .stdout = "pong\n", .stderr = checked },
        .{
            .command = "ACME_KEY=k $ZEPTOS exec --ephemeral --provider acme -m acme-large ping",
            .stdout = "pong\n",
        },
        .{
            .command = "$ZEPTOS providers | head -1 | cut -d' ' -f1",
            .stdout = "acme\n",
        },
        .{
            .command = "printf '\\n' | $ZEPTOS login groq; echo $?",
            .stdout = "1\n",
            .stderr = "zeptos: login groq reads one line of stdin, the key\n",
        },
        // The user's own `groq` takes the place of the list's.
        .{
            .command = "echo '{\"groq\":{\"baseUrl\":\"http://x\"}}' >$HOME/.zeptos/providers.json; " ++
                "$ZEPTOS providers | grep '^groq ' | tr -s ' '",
            .stdout = "groq own ZEPTOS_GROQ_API_KEY groq\n",
        },
        // A string holds a model on each line, as `Provider.define` takes it.
        .{
            .command = "printf '%s' '{\"lines\":{\"baseUrl\":\"http://x\",\"models\":\"\\nm 9 chat\\n" ++
                "n 200000 messages\\n\"}}' >$HOME/.zeptos/providers.json; " ++
                "$ZEPTOS exec --provider lines -m n ping; echo $?",
            .stdout = "1\n",
            .stderr = "zeptos: lines has no endpoint for anthropic-messages, the protocol of n\n",
        },
        .{
            .command = "echo '{\"lines\":{\"baseUrl\":\"http://x\",\"models\":\"m many\"}}' " ++
                ">$HOME/.zeptos/providers.json; $ZEPTOS providers; echo $?; " ++
                "rm $HOME/.zeptos/providers.json",
            .stdout = "1\n",
            .stderr = "zeptos: " ++ base ++ "/.zeptos/providers.json names no provider zeptos can " ++
                "reach in lines\n",
        },
        // `openai` signs in to ChatGPT without `--key`.
        .{
            .command = "echo key-3 | $ZEPTOS login openai --key && cat $HOME/.zeptos/keys/openai",
            .stdout = "saved the key of OpenAI in " ++ base ++ "/.zeptos/keys/openai\nkey-3",
        },
        .{
            .command = "$ZEPTOS logout --key openai && ls $HOME/.zeptos/keys",
            .stdout = "deleted the key of openai\n",
        },
        .{
            .command = "$ZEPTOS login --key; echo $?",
            .stdout = "1\n",
            .stderr = "zeptos: --key needs a provider that zeptos providers lists\n",
        },
        // Eight saves at once leave one of the keys whole, and nothing beside it.
        .{
            .command = "for i in 1 2 3 4 5 6 7 8; do printf \"%0$((i * 900))d\" $i | " ++
                "$ZEPTOS login groq >/dev/null & done; wait; ls $HOME/.zeptos/keys; " ++
                "expr $(wc -c <$HOME/.zeptos/keys/groq) % 900; " ++
                "tail -c 2 $HOME/.zeptos/keys/groq | head -c 1",
            .stdout = "groq\n0\n0",
        },
        .{
            .command = "$ZEPTOS login ollama; echo $?",
            .stdout = "1\n",
            .stderr = "zeptos: ollama takes no key\n",
        },
        .{
            .command = "echo '{\"acme\":{\"baseUrl\":\"http://x\",\"models\":{\"m\":{\"protocol\":" ++
                "\"anthropic-messages\"}}}}' >$HOME/.zeptos/providers.json; " ++
                "$ZEPTOS exec --provider acme -m m ping; echo $?",
            .stdout = "1\n",
            .stderr = "zeptos: acme has no endpoint for anthropic-messages, the protocol of m\n",
        },
        .{
            .command = "echo '{\"a/b\":{\"baseUrl\":\"http://x\"}}' >$HOME/.zeptos/providers.json; " ++
                "$ZEPTOS providers; echo $?",
            .stdout = "1\n",
            .stderr = "zeptos: " ++ base ++ "/.zeptos/providers.json names no provider zeptos can " ++
                "reach in a/b\n",
        },
    }) |step| {
        const result = try std.process.run(
            arena,
            io,
            .{ .argv = &.{ "/bin/sh", "-c", step.command }, .environ_map = &env },
        );
        if (result.term.success() and std.mem.eql(u8, result.stdout, step.stdout) and
            std.mem.eql(u8, result.stderr, step.stderr)) continue;
        std.debug.print(
            "  {s}\n  {any}\n  stdout {s}\n  stderr {s}\n",
            .{ step.command, result.term, result.stdout, result.stderr },
        );
        return false;
    }
    // The saved key went to Groq alone, none did once it was deleted, and acme's own did.
    const Head = struct { path: []const u8, headers: std.json.Value };
    for (
        [_][]const u8{
            "/openai/v1/chat/completions",
            "/v1/chat/completions",
            "/openai/v1/chat/completions",
            "/v1/chat/completions",
        },
        [_]bool{ true, false, false, true },
        0..,
    ) |path, key, i| {
        const text = try cwd.readFileAlloc(
            io,
            try arena.print(base ++ "/record/req-{d}.json", .{i}),
            arena,
            .limited(16 << 20),
        );
        const sent = try std.json.parseFromSliceLeaky(
            Head,
            arena,
            text,
            .{ .ignore_unknown_fields = true },
        );
        const carried = sent.headers.object.get("authorization") != null;
        if (std.mem.eql(u8, sent.path, path) and carried == key) continue;
        std.debug.print("  request {d} went to {s} with a key: {}\n", .{ i, sent.path, carried });
        return false;
    }
    return true;
}

/// Replays a provider case and compares each request body with the recorded one after
/// `canonicalGeneric`, which names the workdir, the date, and the machine.
fn matchesProvider(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
    case: ProviderCase,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-provider-{x}", .{nonce});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    for ([_][]const u8{ work, record }) |dir| try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, base) catch {};
    for (case.files) |file| try cwd.writeFile(
        io,
        .{ .sub_path = try std.fs.path.join(arena, &.{ work, file[0] }), .data = file[1] },
    );

    const fixture = try std.fs.path.join(arena, &.{ fixtures, case.fixture });
    var mock = try Mock.startArgs(io, &.{ mock_path, "replay", fixture, "--record", record });
    defer mock.stop(io);
    var env = try environ.clone(arena);
    _ = env.swapRemove("ZEPTOS_ANTHROPIC_BASE_URL");
    _ = env.swapRemove("ZEPTOS_OPENAI_BASE_URL");
    _ = env.swapRemove("ZEPTOS_CHAT_API_KEY");
    _ = env.swapRemove("ZEPTOS_CHAT_BASE_URL");
    const base_url = try arena.print("http://127.0.0.1:{d}/v1", .{mock.port});
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];
    const argv: []const []const u8 = if (case.provider) |id| argv: {
        // A key in the environment must not reach a provider whose auth rule is none.
        try env.put(
            try std.ascii.allocUpperString(arena, try arena.print("ZEPTOS_{s}_BASE_URL", .{id})),
            base_url,
        );
        try env.put(
            try std.ascii.allocUpperString(arena, try arena.print("ZEPTOS_{s}_API_KEY", .{id})),
            "sk-unused",
        );
        break :argv &.{
            zeptos_abs,
            "exec",
            "--orchestration",
            "direct",
            "--ephemeral",
            "--provider",
            id,
            "-m",
            case.model,
            case.prompt,
        };
    } else argv: {
        try env.put("ZEPTOS_CHAT_BASE_URL", base_url);
        break :argv &.{
            zeptos_abs,
            "exec",
            "--orchestration",
            "direct",
            "--ephemeral",
            "-m",
            case.model,
            case.prompt,
        };
    };
    const result = try std.process.run(
        arena,
        io,
        .{ .argv = argv, .cwd = .{ .path = work }, .environ_map = &env },
    );
    const code: u8 = switch (result.term) {
        .exited => |c| c,
        else => 255,
    };
    if (code != 0 or !std.mem.eql(u8, result.stdout, case.stdout)) {
        std.debug.print(
            "  zeptos exec ({any}): {s}{s}\n",
            .{ result.term, result.stdout, result.stderr },
        );
        return false;
    }

    var real_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buffer[0..try cwd.realPathFile(io, work, &real_buffer)];
    const Recorded = struct { request: struct { body: std.json.Value } };
    const recorded = try std.json.parseFromSliceLeaky(
        []const Recorded,
        arena,
        try cwd.readFileAlloc(io, fixture, arena, .limited(16 << 20)),
        .{ .ignore_unknown_fields = true },
    );
    var same = true;
    for (recorded, 0..) |exchange, i| {
        const ours_path = try arena.print("{s}/req-{d}.json", .{ record, i });
        const ours = try canonicalGeneric(
            arena,
            try bodyOf(arena, io, ours_path),
            &.{ real, work },
        );
        const theirs = try canonicalGeneric(
            arena,
            try std.json.Stringify.valueAlloc(arena, exchange.request.body, .{}),
            &.{case.workdir},
        );
        if (!std.mem.eql(u8, ours, theirs)) {
            same = false;
            const at = std.mem.indexOfDiff(u8, ours, theirs) orelse 0;
            const from = at -| 80;
            std.debug.print(
                "  req-{d} differs at byte {d}:\n  zeptos:       {s}\n  recorded: {s}\n",
                .{
                    i,
                    at,
                    ours[from..@min(ours.len, at + 80)],
                    theirs[from..@min(theirs.len, at + 80)],
                },
            );
        }
        if (case.provider != null) {
            const Head = struct { headers: std.json.Value };
            const sent = try std.json.parseFromSliceLeaky(
                Head,
                arena,
                try cwd.readFileAlloc(io, ours_path, arena, .limited(16 << 20)),
                .{ .ignore_unknown_fields = true },
            );
            for ([_][]const u8{
                "authorization",
                "x-api-key",
            }) |name| if (sent.headers.object.get(name) != null) {
                same = false;
                std.debug.print(
                    "  req-{d} sent {s}, where the provider takes no key\n",
                    .{ i, name },
                );
            };
        }
    }
    return same;
}

/// Runs a generic case in a fresh directory and compares each request's path, `content-type`,
/// `accept`, and body with its golden's after `canonicalGeneric`.
fn matchesGeneric(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
    case: GenericCase,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-generic-{x}", .{nonce});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    for ([_][]const u8{ work, record }) |dir| try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, base) catch {};

    const fixture = try std.fs.path.join(arena, &.{ fixtures, case.fixture });
    var mock = try Mock.startArgs(io, &.{ mock_path, "script", fixture, "--record", record });
    defer mock.stop(io);
    var env = try environ.clone(arena);
    // Only the Chat Completions base URL is set, so zeptos picks the generic harness.
    _ = env.swapRemove("ZEPTOS_ANTHROPIC_BASE_URL");
    _ = env.swapRemove("ZEPTOS_OPENAI_BASE_URL");
    try env.put("ZEPTOS_CHAT_BASE_URL", try arena.print("http://127.0.0.1:{d}/v1", .{mock.port}));
    try env.put("ZEPTOS_CHAT_API_KEY", "test-key");
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];
    const result = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{
                zeptos_abs,
                "exec",
                "--orchestration",
                "direct",
                "--ephemeral",
                "-m",
                "custom-chat",
                case.prompt,
            },
            .cwd = .{ .path = work },
            .environ_map = &env,
        },
    );
    const code: u8 = switch (result.term) {
        .exited => |c| c,
        else => 255,
    };
    if (code != case.exit or !std.mem.eql(u8, result.stdout, case.stdout)) {
        std.debug.print(
            "  zeptos exec ({any}): {s}{s}\n",
            .{ result.term, result.stdout, result.stderr },
        );
        return false;
    }

    var real_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buffer[0..try cwd.realPathFile(io, work, &real_buffer)];
    const golden = try goldenPath(arena, fixtures, case.golden);
    if (update) try cwd.createDirPath(io, golden);
    var same = true;
    for (case.requests) |name| {
        const ours_path = try std.fs.path.join(arena, &.{ record, name });
        const theirs_path = try std.fs.path.join(arena, &.{ golden, name });
        if (update) try writeGolden(
            arena,
            io,
            ours_path,
            theirs_path,
            try canonicalGeneric(arena, try bodyOf(arena, io, ours_path), &.{ real, work }),
            null,
        );
        const Head = struct {
            path: []const u8,
            headers: struct { @"content-type": []const u8, accept: []const u8 },
        };
        const heads = [2]Head{
            try std.json.parseFromSliceLeaky(
                Head,
                arena,
                try cwd.readFileAlloc(io, ours_path, arena, .limited(16 << 20)),
                .{ .ignore_unknown_fields = true },
            ),
            try std.json.parseFromSliceLeaky(
                Head,
                arena,
                try cwd.readFileAlloc(io, theirs_path, arena, .limited(16 << 20)),
                .{ .ignore_unknown_fields = true },
            ),
        };
        if (!std.mem.eql(
            u8,
            heads[0].path,
            heads[1].path,
        ) or !std.mem.eql(
            u8,
            heads[0].headers.@"content-type",
            heads[1].headers.@"content-type",
        ) or !std.mem.eql(u8, heads[0].headers.accept, heads[1].headers.accept)) {
            std.debug.print(
                "  {s}: zeptos posts {s} ({s}, {s}), the golden {s} ({s}, {s})\n",
                .{
                    name,
                    heads[0].path,
                    heads[0].headers.@"content-type",
                    heads[0].headers.accept,
                    heads[1].path,
                    heads[1].headers.@"content-type",
                    heads[1].headers.accept,
                },
            );
            same = false;
        }
        const ours = try canonicalGeneric(
            arena,
            try bodyOf(arena, io, ours_path),
            &.{ real, work },
        );
        const theirs = try canonicalGeneric(arena, try bodyOf(arena, io, theirs_path), &.{});
        if (!std.mem.eql(u8, ours, theirs)) {
            same = false;
            const at = std.mem.indexOfDiff(u8, ours, theirs) orelse 0;
            const from = at -| 80;
            std.debug.print(
                "  {s} differs at byte {d}:\n  zeptos: {s}\n  golden: {s}\n",
                .{
                    name,
                    at,
                    ours[from..@min(ours.len, at + 80)],
                    theirs[from..@min(theirs.len, at + 80)],
                },
            );
        }
    }
    const extra = try arena.print("{s}/req-{d}.json", .{ record, case.requests.len });
    if (cwd.access(io, extra, .{})) |_| {
        std.debug.print("  zeptos sent more requests than the golden's {d}\n", .{case.requests.len});
        same = false;
    } else |_| {}
    return same;
}

/// A Chat Completions body in zeptos's key order, as std.json reads and writes it, with machine facts
/// named, as for the codex harness (`canonicalCodex`):
/// - the working directory becomes `<workdir>`;
/// - `<shell>`, `<current_date>`, and `<timezone>` of the environment context become `<sh>`,
///   `<date>`, and `<tz>`: they belong to the machine and the day;
/// - each `Chunk ID:` and the `Wall time:` of a command that ran become `<chunk>` and `<wall>`,
///   since the chunk id is random and the wall time measured.
fn canonicalGeneric(
    arena: std.mem.Allocator,
    body: []const u8,
    workdirs: []const []const u8,
) ![]const u8 {
    var text = try spawnSessions(arena, body);
    for (workdirs) |dir| text = try std.mem.replaceOwned(u8, arena, text, dir, "<workdir>");
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    text = try std.json.Stringify.valueAlloc(arena, value, .{});
    const spans = [_]Span{
        .{ .open = "<shell>", .close = "</shell>", .name = "<sh>" },
        .{ .open = "<current_date>", .close = "</current_date>", .name = "<date>" },
        .{ .open = "<timezone>", .close = "</timezone>", .name = "<tz>" },
        .{ .open = "Chunk ID: ", .close = "\\n", .name = "<chunk>" },
        .{ .open = "Wall time: ", .close = " seconds\\nProcess exited", .name = "<wall>" },
    };
    return nameSpans(arena, text, &spans);
}

/// A session that takes a second prompt during a run: `first`, then `second` sent while the first
/// turn runs, queued for after the turn or, with `steer`, read at the next model call. The
/// requests compared are `requests`, and zeptos must send no more.
const SessionCase = struct {
    golden: []const u8,
    fixture: []const u8,
    first: []const u8,
    second: []const u8,
    steer: bool,
    /// The second prompt goes out when the first tool operation comes up, or with `fetch` when
    /// the first model request does, so it waits for the first turn.
    at: enum { tool, fetch } = .tool,
    requests: []const []const u8,
    model: []const u8 = "custom-claude",
    /// The first turn is cancelled when its first tool operation comes up, before the tool runs,
    /// and `second` goes out once that turn ended `cancelled`.
    cancel: bool = false,
};

const session_cases = [_]SessionCase{
    .{
        .golden = "claude-tui-queued",
        .fixture = "zeptos/queue-follow.json",
        .first = "first prompt",
        .second = "second prompt",
        .steer = false,
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json" },
    },
    .{
        .golden = "claude-tui-steer",
        .fixture = "zeptos/queue-steer.json",
        .first = "first prompt",
        .second = "steer prompt",
        .steer = true,
        .requests = &.{ "req-0.json", "req-1.json" },
    },
    // A steer sent during a tool round past 167,000 tokens is read at the boundary that compacts,
    // and goes out after the kept round.
    .{
        .golden = "claude-tui-compact-steer",
        .fixture = "zeptos/compact-steer.json",
        .first = "first prompt",
        .second = "steer prompt",
        .steer = true,
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json" },
    },
    // claude-opus-5-5 past 967,000 tokens: the API summarizes, and its `compaction` block leads the
    // next request with the resume text.
    .{
        .golden = "claude-server-compact-turn",
        .fixture = "zeptos/compact-turn-server.json",
        .first = "go",
        .second = "next",
        .steer = false,
        .at = .fetch,
        .model = "claude-opus-5-5",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json" },
    },
    // The API refuses the summary request, so `compact.md` asks for one, and the session asks it
    // so from then on.
    .{
        .golden = "claude-server-compact-refused",
        .fixture = "zeptos/compact-turn-refused.json",
        .first = "go",
        .second = "next",
        .steer = false,
        .at = .fetch,
        .model = "claude-opus-5-5",
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json", "req-3.json" },
    },
    // A first turn past 167,000 tokens, then a second prompt, which compacts before its first call
    // and keeps nothing but itself after the summary.
    .{
        .golden = "claude-direct-compact-turn",
        .fixture = "zeptos/compact-turn.json",
        .first = "go",
        .second = "next",
        .steer = false,
        .at = .fetch,
        .requests = &.{ "req-0.json", "req-1.json", "req-2.json" },
    },
    // A turn cancelled before its Bash call runs: the next prompt's request carries the call
    // with the interrupted result, then the prompt.
    .{
        .golden = "claude-tui-cancel",
        .fixture = "zeptos/queue-steer.json",
        .first = "first prompt",
        .second = "next prompt",
        .steer = false,
        .cancel = true,
        .requests = &.{ "req-0.json", "req-1.json" },
    },
};

/// Drives the native engine and shell as `zeptos exec` sets them up, and sends the case's second
/// prompt when the first tool operation comes up, before it runs. The loop is
/// `host.drive.Queue.drain` with that one step added.
fn matchesSession(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    fixtures: []const u8,
    case: SessionCase,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-session-{x}", .{nonce});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    try cwd.createDirPath(io, work);
    try cwd.createDirPath(io, record);
    defer cwd.deleteTree(io, base) catch {};

    const fixture = try std.fs.path.join(arena, &.{ fixtures, case.fixture });
    var mock = try Mock.startArgs(io, &.{ mock_path, "script", fixture, "--record", record });
    defer mock.stop(io);
    var net: host.net.Net = .init(
        gpa,
        io,
        .{
            .base_url = try arena.print("http://127.0.0.1:{d}", .{mock.port}),
            .api_key = "sk-replay",
        },
    );
    defer net.deinit();
    const facts = try host.environment.gatherIn(arena, io, environ, work);
    var workspace: host.workspace.Workspace = .init(gpa, io, facts.workdir);
    defer workspace.deinit();
    workspace.environ = environ;
    workspace.session = "replay";

    var recorder: Recorder = .{ .gpa = gpa, .queue = .{ .gpa = gpa } };
    defer recorder.queue.deinit();
    defer recorder.detail.deinit(gpa);
    const e = try engine.Engine.open(gpa, .{}, recorder.sink());
    defer e.close();
    var command: std.Io.Writer.Allocating = .init(gpa);
    defer command.deinit();
    try std.json.Stringify.value(
        .{
            .type = "settings",
            .model = case.model,
            .session_id = "replay",
            .workdir = facts.workdir,
            .is_git = facts.is_git,
            .platform = facts.platform,
            .shell = facts.shell,
            .os_version = facts.os_version,
            .date = facts.date,
        },
        .{},
        &command.writer,
    );
    try e.command(command.written());
    command.clearRetainingCapacity();
    try std.json.Stringify.value(
        .{ .type = "send", .request_id = "r1", .text = case.first },
        .{},
        &command.writer,
    );
    try e.command(command.written());

    const queue = &recorder.queue;
    var sent_second = false;
    var cancelled: u64 = 0;
    while (true) {
        _ = e.poll();
        if (queue.head == queue.items.items.len) {
            if (!case.cancel or sent_second or cancelled == 0) break;
            if (!std.mem.eql(u8, recorder.status, "cancelled")) {
                std.debug.print("  the cancelled turn ended {s}\n", .{recorder.status});
                return false;
            }
            sent_second = true;
            command.clearRetainingCapacity();
            try std.json.Stringify.value(
                .{ .type = "send", .request_id = "r2", .text = case.second },
                .{},
                &command.writer,
            );
            try e.command(command.written());
            continue;
        }
        const op = queue.items.items[queue.head];
        if (case.cancel and cancelled == 0 and op.header.kind == .tool) {
            cancelled = op.header.id;
            command.clearRetainingCapacity();
            try std.json.Stringify.value(
                .{ .type = "cancel", .request_id = "r1" },
                .{},
                &command.writer,
            );
            try e.command(command.written());
        } else if (!case.cancel and !sent_second and op.header.kind == @as(
            engine.OpKind,
            if (case.at == .tool) .tool else .fetch,
        )) {
            sent_second = true;
            command.clearRetainingCapacity();
            try std.json.Stringify.value(
                .{ .type = "send", .request_id = "r2", .text = case.second, .steer = case.steer },
                .{},
                &command.writer,
            );
            try e.command(command.written());
        }
        queue.head += 1;
        defer op.free(gpa);
        switch (op.header.kind) {
            .fetch, .read, .close => {
                op.check();
                try net.perform(e, op.header, op.payload);
            },
            // The cancelled call never runs, and its cancel names an operation that never started.
            .tool => if (op.header.id != cancelled) try host.drive.runTool(
                e,
                op.header.id,
                op.payload,
                &workspace,
            ),
            .cancel => if (!case.cancel or
                op.header.stream != cancelled) return error.UnexpectedOperation,
            .hold => try e.complete(op.header.id, 0, ""),
            .permit, .wait, .store, .cell, .hook, .select_hand => return error.UnexpectedOperation,
        }
    }
    if (!sent_second or !std.mem.eql(u8, recorder.status, "completed")) {
        std.debug.print(
            "  second prompt sent: {}, last run: {s} {s}\n",
            .{ sent_second, recorder.status, recorder.detail.items },
        );
        return false;
    }

    var real_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buffer[0..try cwd.realPathFile(io, work, &real_buffer)];
    const golden = try goldenPath(arena, fixtures, case.golden);
    var same = true;
    var tasks: Tasks = .{ .numbered = false, .counted = false };
    for (case.requests) |name| {
        const ours_path = try std.fs.path.join(arena, &.{ record, name });
        cwd.access(io, ours_path, .{}) catch {
            std.debug.print("  zeptos sent no {s}\n", .{name});
            return false;
        };
        const golden_file = try std.fs.path.join(arena, &.{ golden, name });
        const ours = try canonical(
            arena,
            try bodyOf(arena, io, ours_path),
            &.{ real, work },
            null,
            &tasks,
        );
        if (update) try writeGolden(arena, io, ours_path, golden_file, ours, null);
        const theirs = try canonical(arena, try bodyOf(arena, io, golden_file), &.{}, null, &tasks);
        if (!std.mem.eql(u8, ours, theirs)) {
            same = false;
            const at = std.mem.indexOfDiff(u8, ours, theirs) orelse 0;
            const from = at -| 80;
            std.debug.print(
                "  {s} differs at byte {d}:\n  zeptos:     {s}\n  golden: {s}\n",
                .{
                    name,
                    at,
                    ours[from..@min(ours.len, at + 80)],
                    theirs[from..@min(theirs.len, at + 80)],
                },
            );
        }
    }
    var last: usize = 0;
    for (case.requests) |name| last = @max(
        last,
        try std.fmt.parseInt(usize, name["req-".len .. name.len - ".json".len], 10),
    );
    const extra = try arena.print("{s}/req-{d}.json", .{ record, last + 1 });
    if (cwd.access(io, extra, .{})) |_| {
        std.debug.print("  zeptos sent more requests than {d}\n", .{last + 1});
        same = false;
    } else |_| {}
    return same;
}

/// Runs `zeptos exec go` against `crash-pid.json`, kills it with SIGKILL once it prints the Bash
/// call, which goes out only after its intent is synced, and once the command wrote its pid. The
/// command's process must end within 2 s of zeptos, as its group's sentinel kills it. Then it runs
/// `zeptos exec --resume ID next`. zeptos's three requests must equal
/// `tests/golden/claude-direct-crash-resume` after `canonical`.
fn matchesCrash(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-crash-{x}", .{nonce});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    const temp = try std.fs.path.join(arena, &.{ base, "tmp" });
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    for ([_][]const u8{ work, record, temp, home }) |dir| try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, base) catch {};

    const fixture = try std.fs.path.join(arena, &.{ fixtures, "zeptos/crash-pid.json" });
    var mock = try Mock.startArgs(io, &.{ mock_path, "script", fixture, "--record", record });
    defer mock.stop(io);
    var env = try environ.clone(arena);
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
    try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
    try env.put("TMPDIR", temp);
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];

    {
        var child = try std.process.spawn(
            io,
            .{
                .argv = &.{
                    zeptos_abs,
                    "exec",
                    "--orchestration",
                    "direct",
                    "--home",
                    home,
                    "-m",
                    "custom-claude",
                    "go",
                },
                .cwd = .{ .path = work },
                .environ_map = &env,
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .pipe,
            },
        );
        var buffer: [256]u8 = undefined;
        var reader = child.stderr.?.reader(io, &buffer);
        // The wait ends at the line or at the end of stderr, when zeptos exits.
        const line = reader.interface.takeDelimiterExclusive('\n') catch "";
        const pid = try commandPid(arena, io, work);
        try std.posix.kill(child.id.?, .KILL);
        _ = try child.wait(io);
        if (!std.mem.eql(u8, line, "· Bash")) {
            std.debug.print("  zeptos printed {s} before the Bash call\n", .{line});
            return false;
        }
        const pid_ = pid orelse {
            std.debug.print("  the Bash command wrote no pid within 5 s\n", .{});
            return false;
        };
        if (!try ends(io, pid_, 2000)) {
            std.debug.print("  the cut Bash command {d} outlived zeptos by 2 s\n", .{pid_});
            std.posix.kill(-pid_, .KILL) catch {};
            return false;
        }
    }
    var sessions = try cwd.openDir(
        io,
        try std.fs.path.join(arena, &.{ home, "sessions" }),
        .{ .iterate = true },
    );
    defer sessions.close(io);
    // The session's journal, beside its lease file and inbox.
    var it = sessions.iterate();
    const name = while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".journal")) break entry.name;
    } else return error.NoJournal;
    const id = try arena.dupe(u8, name[0 .. name.len - ".journal".len]);

    const result = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{
                zeptos_abs,
                "exec",
                "--orchestration",
                "direct",
                "--home",
                home,
                "-m",
                "custom-claude",
                "-r",
                id,
                "next",
            },
            .cwd = .{ .path = work },
            .environ_map = &env,
        },
    );
    const stderr = try arena.print(
        "zeptos: resuming interrupted turn exec\nDone.\nzeptos: session {s}\n",
        .{id},
    );
    if (!result.term.success() or !std.mem.eql(
        u8,
        result.stdout,
        "Done.\n",
    ) or !std.mem.eql(u8, result.stderr, stderr)) {
        std.debug.print(
            "  zeptos exec --resume ({any}): {s}{s}\n",
            .{ result.term, result.stdout, result.stderr },
        );
        return false;
    }

    var real_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buffer[0..try cwd.realPathFile(io, work, &real_buffer)];
    const golden = try goldenPath(arena, fixtures, "claude-direct-crash-resume");
    var same = true;
    var tasks: Tasks = .{ .numbered = false, .counted = false };
    for ([_][]const u8{ "req-0.json", "req-1.json", "req-2.json" }) |req| {
        const ours_path = try std.fs.path.join(arena, &.{ record, req });
        const golden_file = try std.fs.path.join(arena, &.{ golden, req });
        const ours = try canonical(
            arena,
            try bodyOf(arena, io, ours_path),
            &.{ real, work },
            temp,
            &tasks,
        );
        if (update) try writeGolden(arena, io, ours_path, golden_file, ours, null);
        const theirs = try canonical(arena, try bodyOf(arena, io, golden_file), &.{}, null, &tasks);
        if (!std.mem.eql(u8, ours, theirs)) {
            same = false;
            const at = std.mem.indexOfDiff(u8, ours, theirs) orelse 0;
            const from = at -| 80;
            std.debug.print(
                "  {s} differs at byte {d}:\n  zeptos:     {s}\n  golden: {s}\n",
                .{
                    req,
                    at,
                    ours[from..@min(ours.len, at + 80)],
                    theirs[from..@min(theirs.len, at + 80)],
                },
            );
        }
    }
    if (cwd.access(io, try std.fs.path.join(arena, &.{ record, "req-3.json" }), .{})) |_| {
        std.debug.print("  zeptos sent more than 3 requests\n", .{});
        same = false;
    } else |_| {}
    return same;
}

/// Runs `zeptos exec --deadline 200 go` on `bash-parallel.json`, whose first reply runs two
/// `sleep 0.5` Bash calls, so the deadline passes before the second model call. zeptos must print
/// `zeptos: yielded exec`, exit 3, and have sent one request. `zeptos exec --resume ID` without a prompt
/// must then send the second request once, print `Done.`, and exit 0. The two requests must equal
/// `tests/golden/claude-direct-yield-resume`, and the resumed one must equal the second request
/// of a run with no deadline, so the model never reads that the turn stopped. With `term`, the
/// first run has no deadline and takes SIGTERM 200 ms after its first request arrives instead.
fn matchesYield(
    term: bool,
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-yield-{x}", .{nonce});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    const plain = try std.fs.path.join(arena, &.{ base, "plain" });
    const temp = try std.fs.path.join(arena, &.{ base, "tmp" });
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    for ([_][]const u8{ work, record, plain, temp, home }) |dir| try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, base) catch {};
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];
    const fixture = try std.fs.path.join(arena, &.{ fixtures, "zeptos/bash-parallel.json" });
    const flags = [_][]const u8{
        zeptos_abs, "exec", "--orchestration", "direct", "--home", home, "-m", "custom-claude",
    };

    // The plain run: the same turn with no deadline, ephemeral so it leaves no session.
    {
        var mock = try Mock.startArgs(io, &.{ mock_path, "replay", fixture, "--record", plain });
        defer mock.stop(io);
        var env = try environ.clone(arena);
        try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
        try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
        try env.put("TMPDIR", temp);
        const result = try std.process.run(arena, io, .{
            .argv = &(flags ++ [_][]const u8{ "--ephemeral", "go" }),
            .cwd = .{ .path = work },
            .environ_map = &env,
        });
        if (!result.term.success() or !std.mem.eql(u8, result.stdout, "Done.\n")) {
            std.debug.print("  zeptos exec ({any}): {s}{s}\n", .{ result.term, result.stdout, result.stderr });
            return false;
        }
    }

    var mock = try Mock.startArgs(io, &.{ mock_path, "replay", fixture, "--record", record });
    defer mock.stop(io);
    var env = try environ.clone(arena);
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
    try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
    try env.put("TMPDIR", temp);
    const First = struct { term: std.process.Child.Term, stdout: []const u8, stderr: []const u8 };
    const first: First = if (!term) first: {
        const run = try std.process.run(arena, io, .{
            .argv = &(flags ++ [_][]const u8{ "--deadline", "200", "go" }),
            .cwd = .{ .path = work },
            .environ_map = &env,
        });
        break :first .{ .term = run.term, .stdout = run.stdout, .stderr = run.stderr };
    } else first: {
        var child = try std.process.spawn(io, .{
            .argv = &(flags ++ [_][]const u8{"go"}),
            .cwd = .{ .path = work },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        // The first request is recorded as it arrives. Its reply starts the two `sleep 0.5`
        // calls, so 200 ms later they run. The wait for the request is bounded at 20 s.
        const request = try std.fs.path.join(arena, &.{ record, "req-0.json" });
        var waited: u32 = 0;
        while (waited < 400) : (waited += 1) {
            if (cwd.access(io, request, .{})) |_| break else |_| {}
            try io.sleep(.fromMilliseconds(50), .awake);
        }
        try io.sleep(.fromMilliseconds(200), .awake);
        try std.posix.kill(child.id.?, .TERM);
        var out_buffer: [256]u8 = undefined;
        var err_buffer: [256]u8 = undefined;
        var out = child.stdout.?.reader(io, &out_buffer);
        var err = child.stderr.?.reader(io, &err_buffer);
        const stdout = try out.interface.allocRemaining(arena, .limited(1 << 16));
        const stderr = try err.interface.allocRemaining(arena, .limited(1 << 16));
        break :first .{ .term = try child.wait(io), .stdout = stdout, .stderr = stderr };
    };
    const how = if (term) "SIGTERM" else "--deadline";
    const prefix = "· Bash\n· Bash\nzeptos: yielded exec\nzeptos: session ";
    const yielded = switch (first.term) {
        .exited => |code| code == 3,
        else => false,
    };
    if (!yielded or first.stdout.len != 0 or !std.mem.startsWith(u8, first.stderr, prefix)) {
        std.debug.print("  zeptos exec, {s} ({any}): {s}{s}\n", .{ how, first.term, first.stdout, first.stderr });
        return false;
    }
    const id = std.mem.trimEnd(u8, first.stderr[prefix.len..], "\n");
    const second = try arena.print("{s}/req-1.json", .{record});
    if (cwd.access(io, second, .{})) |_| {
        std.debug.print("  zeptos sent the second model call before it yielded\n", .{});
        return false;
    } else |_| {}

    const resumed = try std.process.run(arena, io, .{
        .argv = &(flags ++ [_][]const u8{ "--resume", id }),
        .cwd = .{ .path = work },
        .environ_map = &env,
    });
    const stderr = try arena.print("zeptos: session {s}\n", .{id});
    if (!resumed.term.success() or !std.mem.eql(u8, resumed.stdout, "Done.\n") or
        !std.mem.eql(u8, resumed.stderr, stderr))
    {
        std.debug.print("  zeptos exec --resume ({any}): {s}{s}\n", .{ resumed.term, resumed.stdout, resumed.stderr });
        return false;
    }

    var real_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buffer[0..try cwd.realPathFile(io, work, &real_buffer)];
    const golden = try goldenPath(arena, fixtures, "claude-direct-yield-resume");
    var same = true;
    var tasks: Tasks = .{ .numbered = false, .counted = false };
    for ([_][]const u8{ "req-0.json", "req-1.json" }) |req| {
        const ours_path = try std.fs.path.join(arena, &.{ record, req });
        const golden_file = try std.fs.path.join(arena, &.{ golden, req });
        const ours = try canonical(arena, try bodyOf(arena, io, ours_path), &.{ real, work }, temp, &tasks);
        if (update) try writeGolden(arena, io, ours_path, golden_file, ours, null);
        const theirs = try canonical(arena, try bodyOf(arena, io, golden_file), &.{}, null, &tasks);
        const unstopped = try canonical(
            arena,
            try bodyOf(arena, io, try std.fs.path.join(arena, &.{ plain, req })),
            &.{ real, work },
            temp,
            &tasks,
        );
        for ([_][]const u8{ theirs, unstopped }, [_][]const u8{ "golden", "plain run" }) |other, what| {
            if (std.mem.eql(u8, ours, other)) continue;
            same = false;
            const at = std.mem.indexOfDiff(u8, ours, other) orelse 0;
            const from = at -| 80;
            std.debug.print(
                "  {s} differs from the {s} at byte {d}:\n  zeptos:    {s}\n  other: {s}\n",
                .{ req, what, at, ours[from..@min(ours.len, at + 80)], other[from..@min(other.len, at + 80)] },
            );
        }
    }
    if (cwd.access(io, try std.fs.path.join(arena, &.{ record, "req-2.json" }), .{})) |_| {
        std.debug.print("  zeptos sent more than 2 requests\n", .{});
        same = false;
    } else |_| {}
    return same;
}

/// Runs `zeptos exec` in a directory, then `--resume` in the same directory and in another. Only the
/// third request may hold a second environment message, which names the other directory. Its name
/// holds a quote and an ampersand, which JSON and Codex's XML escape.
fn resumeMoved(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
    codex: bool,
) !bool {
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const made = try arena.print("/tmp/zeptos-resume-moved-{x}", .{&nonce});
    try std.Io.Dir.cwd().createDirPath(io, made);
    defer std.Io.Dir.cwd().deleteTree(io, made) catch {};
    const base = try std.Io.Dir.cwd().realPathFileAlloc(io, made, arena);
    const dirs = [_][]const u8{ "home", "record", "a\"&b", "a\"&c" };
    for (dirs) |dir|
        try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ base, dir }));
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    const hello = if (codex) "openai/https.json" else "anthropic/hello.json";
    const fixture = try std.fs.path.join(arena, &.{ fixtures, hello });
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(io, zeptos_path, arena);
    const flags = [_][]const u8{
        binary,
        "exec",
        "--orchestration",
        "direct",
        "--home",
        try std.fs.path.join(arena, &.{ base, "home" }),
        "-m",
        if (codex) "gpt-5.5" else "claude-opus-5-5",
    };
    var id: []const u8 = "";
    for ([_][]const u8{ dirs[2], dirs[2], dirs[3] }, 0..) |dir, i| {
        var mock = try Mock.startArgs(io, &.{ mock_path, "replay", fixture, "--record", record });
        defer mock.stop(io);
        var env = try environ.clone(arena);
        const url = try arena.print("http://127.0.0.1:{d}", .{mock.port});
        try env.put(if (codex) "ZEPTOS_OPENAI_BASE_URL" else "ZEPTOS_ANTHROPIC_BASE_URL", url);
        const key = if (codex) "ZEPTOS_OPENAI_API_KEY" else "ZEPTOS_ANTHROPIC_API_KEY";
        try env.put(key, "sk-replay");
        const resumed = flags ++ [_][]const u8{ "--resume", id, "again" };
        const done = try std.process.run(arena, io, .{
            .argv = if (i == 0) &(flags ++ [_][]const u8{"ping"}) else &resumed,
            .cwd = .{ .path = try std.fs.path.join(arena, &.{ base, dir }) },
            .environ_map = &env,
        });
        const marker = "zeptos: session ";
        const at = std.mem.lastIndexOf(u8, done.stderr, marker);
        if (!done.term.success() or at == null) {
            std.debug.print("  zeptos exec ({any}): {s}\n", .{ done.term, done.stderr });
            return false;
        }
        id = std.mem.trimEnd(u8, done.stderr[at.? + marker.len ..], "\n");
        const body = try bodyOf(arena, io, try arena.print("{s}/req-0.json", .{record}));
        // How each harness writes the two directories, inside a JSON string.
        const line: [2][]const u8 = if (codex)
            .{ "<cwd>", "/a&quot;&amp;" }
        else
            .{ "directory: ", "/a\\\"&" };
        const start = try std.mem.concat(arena, u8, &.{ line[0], base, line[1] });
        const here = std.mem.count(u8, body, try arena.print("{s}b", .{start}));
        const moved = std.mem.count(u8, body, try arena.print("{s}c", .{start}));
        if (here == 1 and moved == @intFromBool(i == 2)) continue;
        std.debug.print("  request {d} names {d} and {d}\n", .{ i, here, moved });
        return false;
    }
    return true;
}

/// A saved session shows a file, the user edits it, and `zeptos exec --resume` overwrites it. The
/// Write must fail until the model read the edit.
fn resumeEdited(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const made = try arena.print("/tmp/zeptos-resume-edited-{x}", .{&nonce});
    try std.Io.Dir.cwd().createDirPath(io, made);
    defer std.Io.Dir.cwd().deleteTree(io, made) catch {};
    const base = try std.Io.Dir.cwd().realPathFileAlloc(io, made, arena);
    for ([_][]const u8{ "home", "record", "work" }) |dir|
        try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ base, dir }));
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const file = try std.fs.path.join(arena, &.{ work, "a.txt" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    const fixture = try std.fs.path.join(arena, &.{ fixtures, "zeptos/write-after-restart.json" });
    const flags = [_][]const u8{
        try std.Io.Dir.cwd().realPathFileAlloc(io, zeptos_path, arena),
        "exec",
        "--orchestration",
        "direct",
        "--home",
        try std.fs.path.join(arena, &.{ base, "home" }),
        "-m",
        "claude-opus-5-5",
    };
    var mock = try Mock.startArgs(io, &.{ mock_path, "script", fixture, "--record", record });
    defer mock.stop(io);
    var env = try environ.clone(arena);
    try env.put(
        "ZEPTOS_ANTHROPIC_BASE_URL",
        try arena.print("http://127.0.0.1:{d}", .{mock.port}),
    );
    try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
    var id: []const u8 = "";
    for ([_][]const u8{ "one\n", "edited by the user\n" }, 0..) |text, i| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = text });
        const resumed = flags ++ [_][]const u8{ "--resume", id, "Overwrite it." };
        const done = try std.process.run(arena, io, .{
            .argv = if (i == 0) &(flags ++ [_][]const u8{"Show a.txt."}) else &resumed,
            .cwd = .{ .path = work },
            .environ_map = &env,
        });
        const marker = "zeptos: session ";
        const at = std.mem.lastIndexOf(u8, done.stderr, marker);
        if (!done.term.success() or at == null) {
            std.debug.print("  zeptos exec ({any}): {s}\n", .{ done.term, done.stderr });
            return false;
        }
        id = std.mem.trimEnd(u8, done.stderr[at.? + marker.len ..], "\n");
    }
    const body = try bodyOf(arena, io, try arena.print("{s}/req-5.json", .{record}));
    const refused = std.mem.count(u8, body, "File has not been read yet.");
    const read = std.mem.count(u8, body, "1\\tedited by the user");
    if (refused == 1 and read == 1) return true;
    std.debug.print("  {d} refusals and {d} reads of the edit\n", .{ refused, read });
    return false;
}

/// Runs `zeptos exec ping` against `hello.json` twice, then breaks each saved session. The first gets
/// one more frame whose CRC holds but whose record the engine refuses. The second keeps only its
/// first frame, the model call's intent, so its turn is open with no reply. The third has a bit
/// flipped in its second frame, which `open` refuses and `--salvage` cuts to the first frame.
/// `zeptos exec --resume ID again` against `invalid.json`, which answers 400, must then exit 1 within
/// 10 s: the first after `cannot resume: Corrupt`, the others after the resumed turn fails. Each
/// used to keep the inbox lease and spin at full CPU.
fn resumeFails(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-resume-fails-{x}", .{nonce});
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    try cwd.createDirPath(io, home);
    defer cwd.deleteTree(io, base) catch {};
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];
    var env = try environ.clone(arena);
    try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
    const flags = [_][]const u8{ zeptos_abs, "exec", "--home", home, "-m", "custom-claude" };

    const hello = try std.fs.path.join(arena, &.{ fixtures, "anthropic/hello.json" });
    const invalid = try std.fs.path.join(arena, &.{ fixtures, "anthropic/invalid.json" });
    const url = "ZEPTOS_ANTHROPIC_BASE_URL";
    var ok = true;
    const Tear = enum { refused, cut, salvaged };
    for ([_]Tear{ .refused, .cut, .salvaged }) |case| {
        var mock = try Mock.startArgs(io, &.{ mock_path, "replay", hello });
        try env.put(url, try arena.print("http://127.0.0.1:{d}", .{mock.port}));
        const first = try boundedRun(arena, io, &env, &(flags ++ [_][]const u8{"ping"}));
        mock.stop(io);
        const prefix = "zeptos: session ";
        if (!first.term.success() or !std.mem.startsWith(u8, first.stderr, prefix)) {
            std.debug.print("  zeptos exec ping ({any}): {s}\n", .{ first.term, first.stderr });
            return false;
        }
        const id = std.mem.trimEnd(u8, first.stderr[prefix.len..], "\n");
        const path = try arena.print("{s}/sessions/{s}.journal", .{ home, id });
        const bytes = try cwd.readFileAlloc(io, path, arena, .limited(1 << 20));
        // The journal's header, then a frame per append: its first holds the turn's first
        // intent. The added frame holds one entry, `garbage`, after its length.
        const first_len = std.mem.readInt(u32, bytes[8..12], .little);
        const first_end = 8 + 12 + first_len;
        const extra = "\x07\x00\x00\x00garbage";
        var head: [12]u8 = undefined;
        std.mem.writeInt(u32, head[0..4], extra.len, .little);
        std.mem.writeInt(u32, head[4..8], std.hash.Crc32.hash(extra), .little);
        std.mem.writeInt(u32, head[8..12], std.hash.Crc32.hash(head[0..8]), .little);
        const data = switch (case) {
            // The next frame takes the place of the journal's 12-byte seal.
            .refused => try std.mem.concat(arena, u8, &.{ bytes[0 .. bytes.len - 12], &head, extra }),
            .cut => bytes[0..first_end],
            // A flipped bit in the second frame, which valid frames follow.
            .salvaged => flipped: {
                bytes[first_end + 12] ^= 1;
                break :flipped bytes;
            },
        };
        try cwd.writeFile(io, .{ .sub_path = path, .data = data });

        var failing = try Mock.startArgs(io, &.{ mock_path, "replay", invalid });
        defer failing.stop(io);
        try env.put(url, try arena.print("http://127.0.0.1:{d}", .{failing.port}));
        const interrupted = try arena.print("zeptos: resuming interrupted turn exec\n{s}zeptos: session {s}\n", .{
            "zeptos: Messages HTTP 400: {\"type\":\"error\"," ++
                "\"error\":{\"type\":\"invalid_request_error\"," ++
                "\"message\":\"messages: text content blocks must be non-empty\"}," ++
                "\"request_id\":\"req_fixture\"}\n",
            id,
        });
        if (case == .salvaged) {
            // Without --salvage the session is refused, and with it the frames before the
            // damage resume, as after the cut, and the whole file stays beside it.
            const refused = try boundedRun(arena, io, &env, &(flags ++ [_][]const u8{ "--resume", id, "again" }));
            const want = try arena.print(
                "zeptos: the saved session {s} is corrupt, and --salvage keeps its records " ++
                    "before the damage\n",
                .{id},
            );
            if (refused.term != .exited or refused.term.exited != 1 or
                !std.mem.eql(u8, refused.stderr, want))
            {
                std.debug.print("  zeptos exec --resume ({any}): {s}\n", .{ refused.term, refused.stderr });
                ok = false;
                continue;
            }
        }
        const again = flags ++ [_][]const u8{ "--resume", id, "again" };
        const resumed = try boundedRun(
            arena,
            io,
            &env,
            if (case == .salvaged) &(again ++ [_][]const u8{"--salvage"}) else &again,
        );
        const stderr = if (case == .refused)
            try arena.print("zeptos: the saved session {s} cannot resume: Corrupt\n", .{id})
        else
            interrupted;
        const exited_1 = resumed.term == .exited and resumed.term.exited == 1;
        const copy = try arena.print("{s}.corrupt", .{path});
        const kept = case != .salvaged or if (cwd.readFileAlloc(io, copy, arena, .limited(1 << 20))) |c|
            std.mem.eql(u8, c, bytes)
        else |_|
            false;
        if (exited_1 and kept and std.mem.eql(u8, resumed.stderr, stderr)) continue;
        std.debug.print("  zeptos exec --resume ({any}): {s}\n", .{ resumed.term, resumed.stderr });
        ok = false;
    }
    return ok;
}

/// Sends SIGKILL to `pid` after 10 s, unless it is canceled first.
const Watchdog = struct {
    fn run(io: std.Io, pid: std.posix.pid_t) std.Io.Cancelable!void {
        try io.sleep(.fromMilliseconds(10_000), .awake);
        std.posix.kill(pid, .KILL) catch {};
    }
};

/// Runs `argv` with stdout ignored and returns its exit and its stderr, at most 64 KiB. A
/// watchdog sends SIGKILL after 10 s, so a process that never exits ends as killed.
fn boundedRun(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
) !struct { term: std.process.Child.Term, stderr: []const u8 } {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    var watchdog = try io.concurrent(Watchdog.run, .{ io, child.id.? });
    var buffer: [4096]u8 = undefined;
    var reader = child.stderr.?.reader(io, &buffer);
    // A spinning zeptos writes until it dies, so the read stops at the limit and the rest drains.
    const limit: std.Io.Limit = .limited(1 << 16);
    const stderr = reader.interface.allocRemaining(arena, limit) catch |err| switch (err) {
        error.StreamTooLong => drained: {
            _ = reader.interface.discardRemaining() catch {};
            break :drained "(more than 64 KiB)";
        },
        else => |other| return other,
    };
    // Stderr closed, so zeptos is exiting, and the watchdog never signals a reused pid.
    watchdog.cancel(io) catch {};
    return .{ .term = try child.wait(io), .stderr = stderr };
}

/// The pid that `crash-pid.json`'s command writes to `work/pid`, polled every 20 ms for up to
/// 5 s, or null when none arrives.
fn commandPid(arena: std.mem.Allocator, io: std.Io, work: []const u8) !?std.posix.pid_t {
    const path = try std.fs.path.join(arena, &.{ work, "pid" });
    for (0..250) |_| {
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64)) catch "";
        if (std.mem.endsWith(u8, text, "\n")) return try std.fmt.parseInt(
            std.posix.pid_t,
            text[0 .. text.len - 1],
            10,
        );
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    return null;
}

/// Whether process `pid` ends within `ms` milliseconds, polled every 20 ms.
fn ends(io: std.Io, pid: std.posix.pid_t, ms: u32) !bool {
    std.debug.assert(pid > 0);
    std.debug.assert(ms >= 20);
    for (0..ms / 20) |_| {
        std.posix.kill(pid, @fromBackingInt(0)) catch return true;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    return false;
}

/// Runs `zeptos exec --json go` against `crash-sleep.json`, whose Bash call sleeps 30 s, and reads
/// the first event line. The line must arrive within 10 s and while zeptos still runs, so zeptos dies by
/// the SIGKILL sent after it. A host that buffers its event lines writes them only at exit,
/// past the sleep.
fn jsonStreams(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-json-{x}", .{nonce});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const temp = try std.fs.path.join(arena, &.{ base, "tmp" });
    for ([_][]const u8{ work, temp }) |dir| try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, base) catch {};

    const fixture = try std.fs.path.join(arena, &.{ fixtures, "zeptos/crash-sleep.json" });
    var mock = try Mock.startArgs(io, &.{ mock_path, "script", fixture });
    defer mock.stop(io);
    var env = try environ.clone(arena);
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
    try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
    try env.put("TMPDIR", temp);
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];

    var child = try std.process.spawn(
        io,
        .{
            .argv = &.{
                zeptos_abs,
                "exec",
                "--orchestration",
                "direct",
                "--ephemeral",
                "--json",
                "-m",
                "custom-claude",
                "go",
            },
            .cwd = .{ .path = work },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        },
    );
    const started: std.Io.Timestamp = .now(io, .awake);
    var buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.reader(io, &buffer);
    // The wait ends at the line or at the end of stdout, when zeptos exits.
    const line = reader.interface.takeDelimiterExclusive('\n') catch "";
    const waited_ms = started.untilNow(io, .awake).toMilliseconds();
    std.posix.kill(child.id.?, .KILL) catch {};
    const term = try child.wait(io);
    const killed = term == .signal and term.signal == .KILL;
    // A buffered line comes out at exit, past the sleep, and can still beat the kill.
    if (!killed or waited_ms > 10_000 or !std.mem.startsWith(
        u8,
        line,
        "{\"protocol_version\":1,",
    )) {
        std.debug.print(
            "  zeptos ended {any} after {d} ms, before its first event line: {s}\n",
            .{ term, waited_ms, line },
        );
        return false;
    }
    return true;
}

/// Runs `zeptos exec --trajectory` on two scripts and reads each file with `std.json`. Expected
/// values come from the fixtures by hand. `bash-parallel.json`: one reply calls Bash twice
/// (`toolu_01One` echoes `one`, `toolu_02Two` echoes `two`), then `Done.`, so both calls and both
/// results share one agent step. Usage is 30 + 30 input and 40 + 3 output tokens.
/// `compact-auto.json`: a Bash call whose reply reports 170,000 input tokens, the summary call
/// (170,000 in, 40 out), then `Done.` (30 in, 3 out), so a system step sits between the two agent
/// steps and the totals are 340,030 and 20 + 40 + 3 = 63. `agents-spawn.json` with `--max-depth 1`:
/// the root spawns an agent (30 in, 20 out) and answers `Waiting.` (30, 3), and the agent's
/// completion is a second user step whose turn answers `Done.` (30, 3). Agent 1 calls
/// `submit_result` (30, 20) and answers `Submitted.` (30, 3), and is embedded as `agent-1`, which
/// the spawn's result names. The root's totals add both turns and the agent's: 150 and 49.
fn trajectories(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-trajectory-{x}", .{nonce});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const temp = try std.fs.path.join(arena, &.{ base, "tmp" });
    for ([_][]const u8{ work, temp }) |dir| try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, base) catch {};
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];

    const Result = struct {
        source_call_id: []const u8,
        content: []const u8,
        extra: struct { status: []const u8 },
        subagent_trajectory_ref: ?[]const struct { trajectory_id: []const u8 } = null,
    };
    const Step = struct {
        step_id: u32,
        source: []const u8,
        message: []const u8,
        tool_calls: ?[]const struct {
            tool_call_id: []const u8,
            function_name: []const u8,
            arguments: std.json.Value,
        } = null,
        observation: ?struct { results: []const Result } = null,
    };
    const File = struct {
        schema_version: []const u8,
        agent: struct { name: []const u8, model_name: []const u8 },
        steps: []const Step,
        final_metrics: struct {
            total_prompt_tokens: u64,
            total_completion_tokens: u64,
            total_steps: u64,
        },
        subagent_trajectories: ?[]const struct {
            trajectory_id: []const u8,
            steps: []const Step,
            final_metrics: struct { total_prompt_tokens: u64, total_completion_tokens: u64 },
        } = null,
    };
    const cases = [_]struct {
        fixture: []const u8,
        depth: []const u8 = "0",
        stdout: []const u8 = "Done.\n",
        tool: []const u8 = "Bash",
        sources: []const []const u8,
        calls: []const []const u8,
        prompt: u64,
        completion: u64,
        agent: bool = false,
    }{
        .{
            .fixture = "zeptos/bash-parallel.json",
            .sources = &.{ "user", "agent", "agent" },
            .calls = &.{ "toolu_01One", "toolu_02Two" },
            .prompt = 60,
            .completion = 43,
        },
        .{
            .fixture = "zeptos/compact-auto.json",
            .sources = &.{ "user", "agent", "system", "agent" },
            .calls = &.{"toolu_01Echo"},
            .prompt = 340_030,
            .completion = 63,
        },
        .{
            .fixture = "zeptos/agents-spawn.json",
            .depth = "1",
            .stdout = "Waiting.\nDone.\n",
            .tool = "spawn_agent",
            .sources = &.{ "user", "agent", "agent", "user", "agent" },
            .calls = &.{"toolu_01Spawn"},
            .prompt = 150,
            .completion = 49,
            .agent = true,
        },
    };
    for (cases) |case| {
        var mock = try Mock.startArgs(
            io,
            &.{ mock_path, "script", try std.fs.path.join(arena, &.{ fixtures, case.fixture }) },
        );
        defer mock.stop(io);
        var env = try environ.clone(arena);
        try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
        try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
        try env.put("TMPDIR", temp);
        const path = try std.fs.path.join(arena, &.{ base, "trajectory.json" });
        const result = try std.process.run(
            arena,
            io,
            .{
                .argv = &.{
                    zeptos_abs,
                    "exec",
                    "--orchestration",
                    "direct",
                    "--ephemeral",
                    "-m",
                    "custom-claude",
                    "--max-depth",
                    case.depth,
                    "--trajectory",
                    path,
                    "go",
                },
                .cwd = .{ .path = work },
                .environ_map = &env,
            },
        );
        if (result.term != .exited or result.term.exited != 0 or !std.mem.eql(
            u8,
            result.stdout,
            case.stdout,
        )) {
            std.debug.print(
                "  {s}: zeptos exec ({any}): {s}{s}\n",
                .{ case.fixture, result.term, result.stdout, result.stderr },
            );
            return false;
        }
        const text = try cwd.readFileAlloc(io, path, arena, .limited(1 << 20));
        const file = std.json.parseFromSliceLeaky(
            File,
            arena,
            text,
            .{ .ignore_unknown_fields = true },
        ) catch |err| {
            std.debug.print(
                "  {s}: the trajectory does not read ({s}): {s}\n",
                .{ case.fixture, @errorName(err), text },
            );
            return false;
        };
        var ok = std.mem.eql(
            u8,
            file.schema_version,
            "ATIF-v1.8",
        ) and std.mem.eql(
            u8,
            file.agent.name,
            "zeptos",
        ) and std.mem.eql(u8, file.agent.model_name, "custom-claude");
        ok = ok and file.steps.len == case.sources.len and
            file.final_metrics.total_steps == case.sources.len;
        ok = ok and file.final_metrics.total_prompt_tokens == case.prompt and
            file.final_metrics.total_completion_tokens == case.completion;
        if (ok) for (file.steps, case.sources, 1..) |step, source, id| {
            ok = ok and step.step_id == id and std.mem.eql(u8, step.source, source);
        };
        // The first agent step holds every call of its reply and each call's result, in order.
        if (ok) {
            const step = file.steps[1];
            const calls = step.tool_calls orelse &.{};
            const results = if (step.observation) |o| o.results else &.{};
            ok = calls.len == case.calls.len and results.len == case.calls.len and std.mem.eql(
                u8,
                step.message,
                "",
            );
            if (ok) for (calls, results, case.calls) |call, r, id| {
                ok = ok and std.mem.eql(
                    u8,
                    call.tool_call_id,
                    id,
                ) and std.mem.eql(
                    u8,
                    call.function_name,
                    case.tool,
                ) and call.arguments == .object and std.mem.eql(
                    u8,
                    r.source_call_id,
                    id,
                ) and std.mem.eql(u8, r.extra.status, "completed");
            };
            ok = ok and std.mem.eql(u8, file.steps[file.steps.len - 1].message, "Done.");
            // The spawn's result refers to agent 1, which the root embeds with its own steps.
            const refs = if (results.len > 0) results[0].subagent_trajectory_ref orelse
                &.{} else &.{};
            const agents = file.subagent_trajectories orelse &.{};
            if (case.agent) {
                ok = ok and refs.len == 1 and std.mem.eql(
                    u8,
                    refs[0].trajectory_id,
                    "agent-1",
                ) and agents.len == 1;
                ok = ok and std.mem.eql(
                    u8,
                    agents[0].trajectory_id,
                    "agent-1",
                ) and agents[0].steps.len == 3 and std.mem.eql(
                    u8,
                    agents[0].steps[2].message,
                    "Submitted.",
                );
                ok = ok and agents[0].final_metrics.total_prompt_tokens == 60 and
                    agents[0].final_metrics.total_completion_tokens == 23;
            } else ok = ok and refs.len == 0 and agents.len == 0;
        }
        if (!ok) {
            std.debug.print("  {s}: unexpected trajectory: {s}\n", .{ case.fixture, text });
            return false;
        }
    }
    return true;
}

/// Runs `zeptos exec --max-depth 2` on `agents-crash.json`: the root spawns a lead, the lead spawns a
/// worker and naps in Bash, and the worker's Bash call touches `started` and sleeps. zeptos is killed
/// with SIGKILL once `started` exists, then resumed on `agents-crash-resume.json`. Both cut-off
/// tool calls end with the crash text and their turns go on, the worker's completion steers into
/// the lead's second nap, and the lead's completion is the root's next turn after its prompt.
/// Each completion reaches its parent once: the resumed run sends exactly its 8 scripted
/// requests, and the most completion prompts naming agent 1 or agent 2 in one request is 1 each.
/// Runs `agents-spawn.json` with `--json` and reads every line with `std.json`: the session's lines
/// carry no `agent`, and agent 1's carry `"agent":1` first, with their own seq from 0 in order.
/// Expected values from the fixture: the root calls `spawn_agent`, and the greeter answers
/// `Submitted.` and completes.
fn jsonAgentEvents(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    var mock = try Mock.startArgs(
        io,
        &.{
            mock_path,
            "script",
            try std.fs.path.join(arena, &.{ fixtures, "zeptos/agents-spawn.json" }),
        },
    );
    defer mock.stop(io);
    var env = try environ.clone(arena);
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
    try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
    var tag: [4]u8 = undefined;
    io.random(&tag);
    const work = try arena.print("/tmp/zeptos-replay-json-{x}", .{&tag});
    try std.Io.Dir.cwd().createDirPath(io, work);
    defer std.Io.Dir.cwd().deleteTree(io, work) catch {};
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try std.Io.Dir.cwd().realPathFile(io, zeptos_path, &zeptos_buffer)];
    const result = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{
                zeptos_abs,
                "exec",
                "--orchestration",
                "direct",
                "--ephemeral",
                "-m",
                "custom-claude",
                "--max-depth",
                "1",
                "--json",
                "ping",
            },
            .cwd = .{ .path = work },
            .environ_map = &env,
        },
    );
    if (!result.term.success() or result.stderr.len != 0) {
        std.debug.print("  zeptos exec --json ({any}): {s}\n", .{ result.term, result.stderr });
        return false;
    }
    const Line = struct {
        agent: ?u32 = null,
        seq: u64,
        type: []const u8,
        payload: struct { tool: ?[]const u8 = null, text: ?[]const u8 = null },
    };
    var spawned = false;
    var next_seq: u64 = 0;
    var submitted = false;
    var last: []const u8 = "";
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, result.stdout, "\n"), '\n');
    while (lines.next()) |text| {
        const line = std.json.parseFromSliceLeaky(
            Line,
            arena,
            text,
            .{ .ignore_unknown_fields = true },
        ) catch {
            std.debug.print("  not one event: {s}\n", .{text});
            return false;
        };
        const agent = line.agent orelse {
            if (std.mem.eql(
                u8,
                line.type,
                "tool.call",
            ) and std.mem.eql(u8, line.payload.tool orelse "", "spawn_agent")) spawned = true;
            continue;
        };
        if (agent != 1 or !std.mem.startsWith(u8, text, "{\"agent\":1,") or line.seq != next_seq) {
            std.debug.print("  agent line out of place: {s}\n", .{text});
            return false;
        }
        next_seq += 1;
        if (std.mem.eql(
            u8,
            line.type,
            "assistant.message",
        ) and std.mem.eql(u8, line.payload.text orelse "", "Submitted.")) submitted = true;
        last = line.type;
    }
    if (spawned and submitted and std.mem.eql(u8, last, "run.completed")) return true;
    std.debug.print(
        "  spawned {any}, submitted {any}, last agent event {s}\n{s}\n",
        .{ spawned, submitted, last, result.stdout },
    );
    return false;
}

/// `agents-drives-bound.json` twice: the root starts agents 1 and 2 in one reply, agent 1 holds
/// the file `a-busy` for 5 s, and agent 2 submits `PAR1ALLEL` when it finds it 0.5 s in, else
/// `SER1IAL`.
/// With one drive agent 2 starts after agent 1 ends, so the root answers `Serial.` last. With the
/// default both run at once and the root answers `Parallel.`, which shows the case can fail.
fn maxDrives(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos = zeptos_buffer[0..try std.Io.Dir.cwd().realPathFile(io, zeptos_path, &zeptos_buffer)];
    const runs = [_]struct { drives: []const u8, stdout: []const u8 }{
        .{ .drives = "1", .stdout = "Waiting.\nGot A.\nSerial.\n" },
        .{ .drives = "64", .stdout = "Waiting.\nParallel.\nGot A.\n" },
    };
    for (runs) |run| {
        var mock = try Mock.startArgs(
            io,
            &.{
                mock_path,
                "script",
                try std.fs.path.join(arena, &.{ fixtures, "zeptos/agents-drives-bound.json" }),
            },
        );
        defer mock.stop(io);
        var env = try environ.clone(arena);
        try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
        try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
        var tag: [4]u8 = undefined;
        io.random(&tag);
        const work = try arena.print("/tmp/zeptos-replay-drives-{x}", .{&tag});
        try std.Io.Dir.cwd().createDirPath(io, work);
        defer std.Io.Dir.cwd().deleteTree(io, work) catch {};
        const result = try std.process.run(
            arena,
            io,
            .{
                .argv = &.{
                    zeptos,
                    "exec",
                    "--orchestration",
                    "direct",
                    "--ephemeral",
                    "-m",
                    "custom-claude",
                    "--max-depth",
                    "1",
                    "--max-drives",
                    run.drives,
                    "ping",
                },
                .cwd = .{ .path = work },
                .environ_map = &env,
            },
        );
        if (!result.term.success() or !std.mem.eql(u8, result.stdout, run.stdout)) {
            std.debug.print(
                "  --max-drives {s} ({any}): {s}{s}\n",
                .{ run.drives, result.term, result.stdout, result.stderr },
            );
            return false;
        }
    }
    return true;
}

/// `cell-agents-drives-bound.json` on `zeptos hand --stdio`: the two agents' cells run Bash, agent 1
/// holding `a-busy` for 5 s and agent 2 checking for it 0.5 s in. The hand runs one call at a
/// time, so agent 2's check waits for agent 1 and the root answers `Serial.` (expected from the
/// fixture). The frames hold the two Bash calls and no cell. The completions arrive in either
/// order, so the lines compare sorted.
fn handTree(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos = zeptos_buffer[0..try std.Io.Dir.cwd().realPathFile(io, zeptos_path, &zeptos_buffer)];
    var mock = try Mock.startArgs(
        io,
        &.{
            mock_path,
            "script",
            try std.fs.path.join(arena, &.{ fixtures, "zeptos/cell-agents-drives-bound.json" }),
        },
    );
    defer mock.stop(io);
    var env = try environ.clone(arena);
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
    try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
    var tag: [4]u8 = undefined;
    io.random(&tag);
    const base = try arena.print("/tmp/zeptos-replay-hand-tree-{x}", .{&tag});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const hand_dir = try std.fs.path.join(arena, &.{ base, "hand" });
    const frames = try std.fs.path.join(arena, &.{ base, "frames" });
    for ([_][]const u8{ work, hand_dir }) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const command = try arena.print(
        "tee -a {s} | {s} hand --stdio --name h1 -C {s}",
        .{ frames, zeptos, hand_dir },
    );
    const result = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{
                zeptos,
                "exec",
                "--ephemeral",
                "-m",
                "custom-claude",
                "--max-depth",
                "2",
                "--hand",
                command,
                "ping",
            },
            .cwd = .{ .path = work },
            .environ_map = &env,
        },
    );
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, result.stdout, '\n');
    while (it.next()) |line| try lines.append(arena, line);
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    const sorted = try std.mem.join(arena, ",", lines.items);
    const sent = std.Io.Dir.cwd().readFileAlloc(io, frames, arena, .limited(1 << 20)) catch "";
    const bash = std.mem.count(u8, sent, "{\"Call\":{\"name\":\"Bash\"");
    const cell = std.mem.indexOf(u8, sent, "{\"Execute\":{") != null;
    if (result.term.success() and std.mem.eql(
        u8,
        sorted,
        "Got A.,Serial.,Waiting.",
    ) and bash == 2 and !cell) return true;
    std.debug.print(
        "  {any} stdout {s} bash {d} cell {any}\n{s}\n",
        .{ result.term, sorted, bash, cell, result.stderr },
    );
    return false;
}

/// `agents-host-message.json` in a saved session: `zeptos exec` runs the root and its greeter, then
/// `zeptos send --max-depth 1 --agent 1` sends the greeter `Now say bye.`. Expected from the fixture:
/// `sent` and nothing from the root, since the greeter's answer stays with it (the script has no
/// answer for a second completion turn), and `unknown-agent` with exit 1 for agent 5.
fn sendToAgent(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    var mock = try Mock.startArgs(
        io,
        &.{
            mock_path,
            "script",
            try std.fs.path.join(arena, &.{ fixtures, "zeptos/agents-host-message.json" }),
        },
    );
    defer mock.stop(io);
    var env = try environ.clone(arena);
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
    try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
    var tag: [4]u8 = undefined;
    io.random(&tag);
    const base = try arena.print("/tmp/zeptos-replay-send-agent-{x}", .{&tag});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    try std.Io.Dir.cwd().createDirPath(io, work);
    try std.Io.Dir.cwd().createDirPath(io, home);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos = zeptos_buffer[0..try std.Io.Dir.cwd().realPathFile(io, zeptos_path, &zeptos_buffer)];
    const first = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{
                zeptos,
                "exec",
                "--orchestration",
                "direct",
                "--home",
                home,
                "-m",
                "custom-claude",
                "--max-depth",
                "1",
                "ping",
            },
            .cwd = .{ .path = work },
            .environ_map = &env,
        },
    );
    const marker = "zeptos: session ";
    const at = std.mem.lastIndexOf(u8, first.stderr, marker) orelse {
        std.debug.print("  zeptos exec ({any}): {s}{s}\n", .{ first.term, first.stdout, first.stderr });
        return false;
    };
    const session = std.mem.trimEnd(u8, first.stderr[at + marker.len ..], "\n");
    const sent = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{
                zeptos,
                "send",
                "--home",
                home,
                "-m",
                "custom-claude",
                "--max-depth",
                "1",
                "--agent",
                "1",
                session,
                "Now say bye.",
            },
            .cwd = .{ .path = work },
            .environ_map = &env,
        },
    );
    const unknown = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{
                zeptos,
                "send",
                "--home",
                home,
                "-m",
                "custom-claude",
                "--max-depth",
                "1",
                "--agent",
                "5",
                session,
                "x",
            },
            .cwd = .{ .path = work },
            .environ_map = &env,
        },
    );
    const refused = switch (unknown.term) {
        .exited => |code| code == 1,
        else => false,
    };
    if (first.term.success() and std.mem.eql(
        u8,
        first.stdout,
        "Waiting.\nDone.\n",
    ) and sent.term.success() and std.mem.eql(
        u8,
        sent.stdout,
        "sent\n",
    ) and refused and std.mem.eql(u8, unknown.stdout, "unknown-agent\n")) return true;
    std.debug.print(
        "  exec: {s}\n  send: ({any}) {s}{s}\n  unknown: ({any}) {s}\n",
        .{ first.stdout, sent.term, sent.stdout, sent.stderr, unknown.term, unknown.stdout },
    );
    return false;
}

/// `queue-steer.json`: `zeptos exec` runs `sleep 3; echo slept` in Bash while `zeptos send --steer`
/// queues `also this`. Expected from the fixture: `steered`, and two requests, the second
/// carrying the Bash result and then the steer. A steer that arrives after the next request has
/// left starts a turn of its own, a third request.
fn sendSteer(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var tag: [4]u8 = undefined;
    io.random(&tag);
    const base = try arena.print("/tmp/zeptos-replay-send-steer-{x}", .{&tag});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    for ([_][]const u8{ work, home, record }) |dir| try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, base) catch {};
    var mock = try Mock.startArgs(
        io,
        &.{
            mock_path,
            "replay",
            try std.fs.path.join(arena, &.{ fixtures, "zeptos/queue-steer.json" }),
            "--record",
            record,
        },
    );
    defer mock.stop(io);
    var env = try environ.clone(arena);
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
    try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];
    var child = try std.process.spawn(
        io,
        .{
            .argv = &.{ zeptos, "exec", "--orchestration", "direct", "--home", home, "sleep" },
            .cwd = .{ .path = work },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        },
    );
    var reaped = false;
    defer if (!reaped) {
        child.kill(io);
    };
    // The first request is recorded as it arrives, and its reply asks for the 3 s Bash call, so
    // half a second later the call runs. The wait for the request is bounded at 20 s.
    const first = try std.fs.path.join(arena, &.{ record, "req-0.json" });
    var waited: u32 = 0;
    while (waited < 400) : (waited += 1) {
        if (cwd.access(io, first, .{})) |_| break else |_| {}
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    try io.sleep(.fromMilliseconds(500), .awake);
    var sessions = try cwd.openDir(
        io,
        try std.fs.path.join(arena, &.{ home, "sessions" }),
        .{ .iterate = true },
    );
    defer sessions.close(io);
    var it = sessions.iterate();
    const name = while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".owner")) break entry.name;
    } else return error.NoSession;
    const session = try arena.dupe(u8, name[0 .. name.len - ".owner".len]);
    const sent = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{ zeptos, "send", "--home", home, "--steer", session, "also this" },
            .cwd = .{ .path = work },
            .environ_map = &env,
        },
    );
    const term = try child.wait(io);
    reaped = true;
    const second = bodyOf(
        arena,
        io,
        try std.fs.path.join(arena, &.{ record, "req-1.json" }),
    ) catch "";
    const third = if (cwd.access(
        io,
        try std.fs.path.join(arena, &.{ record, "req-2.json" }),
        .{},
    )) |_| true else |_| false;
    const slept = std.mem.indexOf(u8, second, "slept");
    const steer = std.mem.indexOf(u8, second, "also this");
    if (term.success() and std.mem.eql(
        u8,
        sent.stdout,
        "steered\n",
    ) and slept != null and steer != null and slept.? < steer.? and !third) return true;
    std.debug.print(
        "  exec: {any}, send: ({any}) {s}{s}, steer in req-1: {}, req-2 sent: {}\n",
        .{ term, sent.term, sent.stdout, sent.stderr, steer != null, third },
    );
    return false;
}

/// What a terminal showed, the questions it answered, and the directory of recorded requests.
const Asked = struct { count: u32, shown: []const u8, record: []const u8 };

/// Runs `zeptos exec --permission-mode ask` on a terminal of its own, which `script` opens. It
/// types `y` before the first question, one of `answers` after each question, and nothing after
/// the last. The caller deletes `record`.
fn askOnTerminal(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    paths: struct { mock: []const u8, zeptos: []const u8, fixture: []const u8 },
    answers: []const []const u8,
) !Asked {
    const cwd = std.Io.Dir.cwd();
    var tag: [4]u8 = undefined;
    io.random(&tag);
    const record = try arena.print("/tmp/zeptos-replay-ask-{x}", .{&tag});
    try cwd.createDirPath(io, record);
    errdefer cwd.deleteTree(io, record) catch {};
    var mock = try Mock.startArgs(
        io,
        &.{ paths.mock, "script", paths.fixture, "--record", record },
    );
    defer mock.stop(io);
    var env = try environ.clone(arena);
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
    try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
    const command = [_][]const u8{
        try cwd.realPathFileAlloc(io, paths.zeptos, arena), "exec",          "--ephemeral",
        "--orchestration",                                  "direct",        "--permission-mode",
        "ask",                                              "--max-depth",   "1",
        "-m",                                               "custom-claude", "go",
    };
    // util-linux takes the command as one string, and BSD's `script` as arguments.
    const argv: []const []const u8 = if (@import("builtin").os.tag == .macos)
        try std.mem.concat(arena, []const u8, &.{ &.{ "script", "-q", "/dev/null" }, &command })
    else
        &.{ "script", "-qec", try std.mem.join(arena, " ", &command), "/dev/null" };
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = record },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    var watchdog = try io.concurrent(Watchdog.run, .{ io, child.id.? });
    defer watchdog.cancel(io) catch {};
    try child.stdin.?.writeStreamingAll(io, "y\n");
    var buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buffer);
    var shown: std.ArrayList(u8) = .empty;
    var count: u32 = 0;
    // The output ends with the process, which the watchdog bounds.
    while (reader.interface.takeByte()) |byte| {
        try shown.append(arena, byte);
        if (!std.mem.endsWith(u8, shown.items, "[N]o: ")) continue;
        count += 1;
        if (count > answers.len) continue;
        const answer = try arena.print("{s}\n", .{answers[count - 1]});
        try child.stdin.?.writeStreamingAll(io, answer);
    } else |_| {}
    return .{ .count = count, .shown = shown.items, .record = record };
}

/// A reply with two Bash calls asks about each. Expected: as many questions as answers, `one` in
/// the next request only when the first answer allows it, and `two` always.
fn asksOnTerminal(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
    answers: []const []const u8,
) !bool {
    std.debug.assert(answers.len > 0);
    const asked = try askOnTerminal(arena, io, environ, .{
        .mock = mock_path,
        .zeptos = zeptos_path,
        .fixture = try std.fs.path.join(arena, &.{ fixtures, "zeptos/bash-parallel.json" }),
    }, answers);
    defer std.Io.Dir.cwd().deleteTree(io, asked.record) catch {};
    const path = try std.fs.path.join(arena, &.{ asked.record, "req-1.json" });
    const next = bodyOf(arena, io, path) catch "";
    const denied = std.mem.count(u8, next, "The user denied this tool call.");
    const one = std.mem.indexOf(u8, next, "\"one\"") != null;
    const two = std.mem.indexOf(u8, next, "\"two\"") != null;
    const allowed = !std.mem.eql(u8, answers[0], "n");
    if (asked.count == answers.len and one == allowed and two and
        denied == @intFromBool(!allowed) and
        std.mem.indexOf(u8, asked.shown, "sleep 0.5; echo one") != null) return true;
    std.debug.print(
        "  asked {d}, one {}, two {}, denied {d}: {s}\n",
        .{ asked.count, one, two, denied, asked.shown },
    );
    return false;
}

/// The root starts an agent and interrupts it, and `a` allows both tools. It does so again while
/// the second agent's question about Bash waits for an answer that never comes. Expected: the
/// interrupt passes that question and ends it, and the root's turn completes.
fn interruptsQuestion(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const asked = try askOnTerminal(arena, io, environ, .{
        .mock = mock_path,
        .zeptos = zeptos_path,
        .fixture = try std.fs.path.join(arena, &.{ fixtures, "zeptos/agents-interrupt-ask.json" }),
    }, &.{ "a", "a" });
    defer std.Io.Dir.cwd().deleteTree(io, asked.record) catch {};
    if (asked.count == 3 and std.mem.indexOf(u8, asked.shown, "Done.") != null) return true;
    std.debug.print("  asked {d}: {s}\n", .{ asked.count, asked.shown });
    return false;
}

const Silence = enum { head, stall };

/// `zeptos exec` waits for a silent model while another process queues a prompt with `zeptos send` and
/// then cancels the turn. Expected: `queued` and `cancelled`, both within 10 s, where the model's
/// own deadline is minutes away. After `head`, whose fixture answers a second request, the queued
/// prompt then runs. After `stall`, nothing is queued and `zeptos exec` ends.
fn sendSilent(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    paths: struct { mock: []const u8, zeptos: []const u8, fixtures: []const u8 },
    silence: Silence,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var tag: [4]u8 = undefined;
    io.random(&tag);
    const base = try arena.print("/tmp/zeptos-replay-silent-{x}", .{&tag});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    for ([_][]const u8{ work, home, record }) |dir| try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, base) catch {};
    const fixture = if (silence == .head) "anthropic/restart.json" else "anthropic/stall.json";
    const script = try std.fs.path.join(arena, &.{ paths.fixtures, fixture });
    var mock = try Mock.startArgs(io, &.{ paths.mock, "replay", script, "--record", record });
    defer mock.stop(io);
    var env = try environ.clone(arena);
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
    try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
    const zeptos = try cwd.realPathFileAlloc(io, paths.zeptos, arena);
    var child = try std.process.spawn(io, .{
        .argv = &.{ zeptos, "exec", "--orchestration", "direct", "--home", home, "ping" },
        .cwd = .{ .path = work },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var reaped = false;
    // `zeptos` ends its turn first on the SIGTERM that `kill` sends.
    defer if (!reaped) {
        std.posix.kill(child.id.?, .KILL) catch {};
        _ = child.wait(io) catch {};
    };
    // The first request is recorded as it arrives. The wait for it is bounded at 20 s.
    const first = try std.fs.path.join(arena, &.{ record, "req-0.json" });
    var waited: u32 = 0;
    while (waited < 400) : (waited += 1) {
        if (cwd.access(io, first, .{})) |_| break else |_| {}
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    const sessions_path = try std.fs.path.join(arena, &.{ home, "sessions" });
    var sessions = try cwd.openDir(io, sessions_path, .{ .iterate = true });
    defer sessions.close(io);
    var it = sessions.iterate();
    const session = while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".owner")) continue;
        break try arena.dupe(u8, entry.name[0 .. entry.name.len - ".owner".len]);
    } else return error.NoSession;

    if (silence == .head) {
        const sent = std.process.run(arena, io, .{
            .argv = &.{ zeptos, "send", "--home", home, session, "next" },
            .cwd = .{ .path = work },
            .environ_map = &env,
            .timeout = .{ .duration = .{ .raw = .fromMilliseconds(10_000), .clock = .awake } },
        }) catch |err| {
            std.debug.print("  zeptos send: {t}\n", .{err});
            return false;
        };
        if (!std.mem.eql(u8, sent.stdout, "queued\n")) {
            std.debug.print("  zeptos send: {s}{s}\n", .{ sent.stdout, sent.stderr });
            return false;
        }
    }
    var inbox = try host.inbox.Inbox.open(arena, io, sessions, session);
    defer inbox.close();
    _ = try inbox.queue("{\"type\":\"cancel\",\"request_id\":\"exec\"}");
    waited = 0;
    const answer = while (waited < 200) : (waited += 1) {
        if (try inbox.poll()) |word| break word;
        try io.sleep(.fromMilliseconds(50), .awake);
    } else "none";
    if (!std.mem.eql(u8, answer, "cancelled")) {
        std.debug.print("  cancel: {s}\n", .{answer});
        return false;
    }
    _ = try child.wait(io);
    reaped = true;
    const second = bodyOf(
        arena,
        io,
        try std.fs.path.join(arena, &.{ record, "req-1.json" }),
    ) catch "";
    const ran = std.mem.indexOf(u8, second, "next") != null;
    if (ran != (silence == .head)) std.debug.print("  queued prompt ran: {}\n", .{ran});
    return ran == (silence == .head);
}

/// The goldens of `tests/golden/hand-*` that `handProbes` plays, with the directory each runs in:
/// the repository root, or a directory of its own for a probe that writes files.
const hand_probes = [_]struct {
    dir: []const u8,
    name: []const u8,
    own_dir: bool = false,
    pricing: bool = false,
}{
    .{ .dir = "tests/golden/hand-selected-tools/", .name = "idle" },
    .{ .dir = "tests/golden/hand-selected-tools/", .name = "busy" },
    .{ .dir = "tests/golden/hand-job-notices/", .name = "wait" },
    .{ .dir = "tests/golden/hand-job-notices/", .name = "join" },
    .{ .dir = "tests/golden/hand-frame-limit/", .name = "big" },
    .{ .dir = "tests/golden/hand-exec-cut/", .name = "cut" },
    .{ .dir = "tests/golden/hand-read-room/", .name = "read" },
    .{ .dir = "tests/golden/hand-exec-forms/", .name = "forms" },
    .{ .dir = "tests/golden/hand-kept-bound/", .name = "bound" },
    .{ .dir = "tests/golden/hand-kept-bound/", .name = "session" },
    .{ .dir = "tests/golden/hand-pricing/", .name = "pricing", .own_dir = true, .pricing = true },
    .{ .dir = "tests/golden/hand-written/", .name = "written", .own_dir = true },
    // Cells on the hand: exec and wait, nested calls, the store, cancels, and refusals.
    .{ .dir = "tests/golden/hand-cells/", .name = "run", .own_dir = true },
    .{ .dir = "tests/golden/hand-cells/", .name = "cancel", .own_dir = true },
    .{ .dir = "tests/golden/hand-cells/", .name = "callback", .own_dir = true },
    .{ .dir = "tests/golden/hand-cells/", .name = "cap", .own_dir = true },
    // A call whose selected tools rule out background commands, then a cell that starts one.
    .{ .dir = "tests/golden/hand-cells/", .name = "background", .own_dir = true },
};

/// Plays each of `hand_probes` against its own `zeptos hand --listen`, and compares each reply, charge
/// included, with the recorded one.
fn handProbes(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    zeptos_path: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];
    const repo = try cwd.realPathFileAlloc(io, ".", arena);
    var ok = true;
    for (hand_probes) |p| {
        var tag: [4]u8 = undefined;
        io.random(&tag);
        const own = try arena.print("/tmp/zeptos-replay-hand-{x}", .{&tag});
        if (p.own_dir) try cwd.createDirPath(io, own);
        defer if (p.own_dir) cwd.deleteTree(io, own) catch {};
        const root = if (p.own_dir) try cwd.realPathFileAlloc(io, own, arena) else repo;
        handProbe(arena, io, environ, zeptos, root, repo, p.dir, p.name, p.pricing) catch |err| {
            std.debug.print("  {s}{s}: {t}\n", .{ p.dir, p.name, err });
            ok = false;
        };
    }
    return ok;
}

/// Sends `zeptos hand --listen` a message in fragments that leave 6 bytes of its frame buffer, then
/// a header of 14, and requires the hand to close the connection within 10 s.
fn handFragments(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    zeptos: []const u8,
) !void {
    var child = try std.process.spawn(io, .{
        .argv = &.{ zeptos, "hand", "--listen", "127.0.0.1:0", "--name", "h1", "--token", "t" },
        .environ_map = environ,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    defer child.kill(io);
    var line_buffer: [1024]u8 = undefined;
    var errors = child.stderr.?.reader(io, &line_buffer);
    const line = try errors.interface.takeDelimiterExclusive('\n');
    const marker = "listening on 127.0.0.1:";
    const at = (std.mem.indexOf(u8, line, marker) orelse return error.NoAddress) + marker.len;
    const end = std.mem.indexOfScalarPos(u8, line, at, ' ') orelse line.len;
    const port = try std.fmt.parseInt(u16, line[at..end], 10);

    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var out_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    const w = &writer.interface;
    try w.writeAll("GET / HTTP/1.1\r\nHost: h\r\nAuthorization: Bearer t\r\n" ++
        "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n");
    try w.flush();
    var in_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    const status = try reader.interface.takeDelimiterInclusive('\n');
    if (std.mem.indexOf(u8, status, " 101 ") == null) return error.NoUpgrade;

    // A masked fragment has a header of 14 bytes, and the reader's buffer holds 1 MiB.
    const first = try arena.alloc(u8, (1 << 20) - 14);
    @memset(first, 'x');
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, first.len, .big);
    const key: [4]u8 = @splat(0);
    try w.writeAll("\x01\xff" ++ &length ++ &key);
    try w.writeAll(first);
    try w.writeAll("\x00\x88" ++ &key ++ "xxxxxxxx");
    try w.writeAll("\x80\xff" ++ &length ++ &key);
    try w.flush();

    const started: std.Io.Timestamp = .now(io, .awake);
    var watchdog = try io.concurrent(Watchdog.run, .{ io, child.id.? });
    defer watchdog.cancel(io) catch {};
    _ = reader.interface.discardRemaining() catch |err| switch (err) {
        error.ReadFailed => {},
    };
    if (started.untilNow(io, .awake).toMilliseconds() >= 9_000) return error.HandKeptReading;
}

fn handProbe(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    zeptos: []const u8,
    root: []const u8,
    repo: []const u8,
    dir: []const u8,
    name: []const u8,
    priced: bool,
) !void {
    const gpa = std.heap.smp_allocator;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(
        arena,
        &.{ zeptos, "hand", "--listen", "127.0.0.1:0", "--name", "h1", "--token", "t", "-C", root },
    );
    if (priced) try argv.appendSlice(
        arena,
        &.{ "--pricing", try std.fs.path.join(arena, &.{ repo, dir, "rules.json" }) },
    );
    // The hand keeps task files under `TMPDIR`, which macOS sets to a directory under
    // `/var/folders`, so the run uses `/tmp`, as the recorded `<tasks>` path does.
    var env = try environ.clone(arena);
    try env.put("TMPDIR", "/tmp");
    var child = try std.process.spawn(
        io,
        .{
            .argv = argv.items,
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .pipe,
        },
    );
    defer {
        child.kill(io);
    }
    // The first line names the address: `hand: h1 listening on 127.0.0.1:PORT for DIR`.
    var line_buffer: [1024]u8 = undefined;
    var reader = child.stderr.?.reader(io, &line_buffer);
    const line = try reader.interface.takeDelimiterExclusive('\n');
    const marker = "listening on ";
    const at = (std.mem.indexOf(u8, line, marker) orelse return error.NoAddress) + marker.len;
    const address = line[at .. std.mem.indexOfScalarPos(u8, line, at, ' ') orelse line.len];

    // Each step is a frame the recorded hand received and how many replies the probe then read.
    const Step = struct { send: std.json.Value, wait: usize = 1 };
    const steps = try std.Io.Dir.cwd().readFileAlloc(
        io,
        try arena.print("{s}{s}.steps.jsonl", .{ dir, name }),
        arena,
        .limited(1 << 20),
    );
    const replies = try std.Io.Dir.cwd().readFileAlloc(
        io,
        try arena.print("{s}{s}.replies.jsonl", .{ dir, name }),
        arena,
        .limited(1 << 20),
    );
    const hand = try host.hand.Hand.dial(
        gpa,
        io,
        .{
            .url = try arena.print("ws://{s}/", .{address}),
            .token = "t",
        },
        40_000,
    );
    defer hand.close();
    var want = std.mem.splitScalar(u8, std.mem.trimEnd(u8, replies, "\n"), '\n');
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, steps, "\n"), '\n');
    while (lines.next()) |step_line| {
        const step = try std.json.parseFromSliceLeaky(Step, arena, step_line, .{});
        try hand.send(try std.json.Stringify.valueAlloc(arena, step.send, .{}));
        // The replies a step waits for come in the order their calls end, which concurrent calls
        // race for, so both sides are compared in id order.
        const gots = try arena.alloc([]const u8, step.wait);
        const raws = try arena.alloc([]const u8, step.wait);
        for (gots, raws) |*got, *raw| {
            got.* = while (true) {
                const text = try hand.readText(arena);
                // A cell's callbacks to the brain's host tools go out as the replies do.
                if (std.mem.indexOf(u8, text, "\"type\":\"reply\"") != null or
                    std.mem.indexOf(u8, text, "\"type\":\"callback") != null) break text;
            };
            raw.* = want.next() orelse return error.ExtraReply;
        }
        std.mem.sort([]const u8, gots, {}, byReplyId);
        std.mem.sort([]const u8, raws, {}, byReplyId);
        for (gots, raws) |got, raw| {
            // A charge is compared as bytes, since its number is written as serde_json writes it.
            if (std.mem.indexOf(u8, raw, ",\"charge\":")) |c| {
                const mine = got[std.mem.indexOf(u8, got, ",\"charge\":") orelse got.len ..];
                if (!std.mem.eql(u8, raw[c..], mine)) {
                    std.debug.print(
                        "  charge: want {s}\n          got  {s}\n",
                        .{ raw[c..], mine },
                    );
                    return error.ChargeDiffers;
                }
            }
            // The recorded probe's workspace was /tmp/selhw, and times and chunk ids are named.
            const expected = try nameTimes(
                arena,
                try nameTasks(arena, try std.mem.replaceOwned(u8, arena, raw, "/tmp/selhw", "<w>")),
            );
            var a = try std.json.parseFromSliceLeaky(std.json.Value, arena, expected, .{});
            var b = try std.json.parseFromSliceLeaky(
                std.json.Value,
                arena,
                try nameTimes(
                    arena,
                    try nameTasks(arena, try std.mem.replaceOwned(u8, arena, got, root, "<w>")),
                ),
                .{},
            );
            try nameFacts(arena, &a);
            try nameFacts(arena, &b);
            const want_text = try std.json.Stringify.valueAlloc(arena, a, .{});
            const got_text = try std.json.Stringify.valueAlloc(arena, b, .{});
            if (!std.mem.eql(u8, want_text, got_text)) {
                std.debug.print(
                    "  {s}{s}:\n  want {s}\n  got  {s}\n",
                    .{ dir, name, want_text, got_text },
                );
                return error.ReplyDiffers;
            }
        }
    }
    if (want.next() != null) return error.MissingReply;
}

/// Names a background task's directory and id, which differ by product and draw, in a reply's
/// text.
fn nameTasks(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    // The recorded hand's session was `local`, and `zeptos hand --name h1` names its session `h1`.
    var named = try std.mem.replaceOwned(
        u8,
        arena,
        try std.mem.replaceOwned(u8, arena, text, "/tmp/zeptos/local/tasks/", "<tasks>/"),
        "/tmp/zeptos/h1/tasks/",
        "<tasks>/",
    );
    for ([_][]const u8{ "with ID: ", "<tasks>/", "<task-id>" }) |marker| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, named, at, marker)) |i| {
            const from = i + marker.len;
            if (from + 9 > named.len) break;
            named = try std.mem.concat(
                arena,
                u8,
                &.{ named[0..from], "<task>", named[from + 9 ..] },
            );
            at = from;
        }
    }
    return named;
}

/// Names the measured times of a cell's result in a reply's text: the wall time of its header and
/// how long a nested call still running at a yield ran.
fn nameTimes(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var named = text;
    for ([_][2][]const u8{ .{ "Wall time ", " seconds" }, .{ "running for ", " s" } }) |span| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, named, at, span[0])) |i| {
            const from = i + span[0].len;
            const end = std.mem.indexOfPos(u8, named, from, span[1]) orelse break;
            named = try std.mem.concat(arena, u8, &.{ named[0..from], "<t>", named[end..] });
            at = from;
        }
    }
    return named;
}

/// Names the machine facts of a reply value as the golden names them.
fn nameFacts(arena: std.mem.Allocator, value: *std.json.Value) !void {
    switch (value.*) {
        .object => |*o| for (o.keys(), o.values()) |k, *v| {
            // zeptos's Claude Bash writes no structured result, so a recorded one reads as null.
            if (std.mem.eql(
                u8,
                k,
                "structured_result",
            ) and v.* == .object and v.object.get(
                "stdout",
            ) != null) v.* = .null else if (std.mem.eql(u8, k, "wall_time_seconds")) v.* = .{
                .string = "<seconds>",
            } else if (std.mem.eql(u8, k, "chunk_id")) v.* = .{
                .string = "<chunk>",
            } else if (std.mem.eql(
                u8,
                k,
                "Err",
            ) and std.mem.startsWith(u8, v.string, "remote frame of ")) {
                // The unsent frame's size counts the fields above, which differ.
                const s = v.string;
                v.* = .{
                    .string = try std.mem.concat(
                        arena,
                        u8,
                        &.{
                            "remote frame of <n>",
                            s[std.mem.indexOf(u8, s, " bytes exceeds").?..],
                        },
                    ),
                };
            } else if ((std.mem.eql(
                u8,
                k,
                "output_prefix",
            ) or std.mem.eql(
                u8,
                k,
                "output",
            )) and v.* == .string and std.mem.startsWith(u8, v.string, "Chunk ID: ")) {
                // The text's first two lines hold the chunk id and the wall time.
                const s = v.string;
                const second = std.mem.indexOfScalarPos(
                    u8,
                    s,
                    std.mem.indexOfScalar(u8, s, '\n').? + 1,
                    '\n',
                ).?;
                v.* = .{
                    .string = try std.mem.concat(
                        arena,
                        u8,
                        &.{ "Chunk ID: <chunk>\nWall time: <seconds> seconds", s[second..] },
                    ),
                };
            } else try nameFacts(arena, v);
        },
        else => {},
    }
}

fn byReplyId(_: void, a: []const u8, b: []const u8) bool {
    return replyId(a) < replyId(b);
}

fn replyId(text: []const u8) u64 {
    const key = "\"id\":";
    const at = (std.mem.indexOf(u8, text, key) orelse return 0) + key.len;
    var end = at;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return std.fmt.parseInt(u64, text[at..end], 10) catch 0;
}

fn treeSurvivesKill(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-tree-crash-{x}", .{nonce});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    const records = [2][]const u8{
        try std.fs.path.join(arena, &.{ base, "record" }),
        try std.fs.path.join(arena, &.{ base, "record2" }),
    };
    for ([_][]const u8{ work, home, records[0], records[1] }) |dir| try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, base) catch {};
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];

    {
        var mock = try Mock.startArgs(
            io,
            &.{
                mock_path,
                "script",
                try std.fs.path.join(arena, &.{ fixtures, "zeptos/agents-crash.json" }),
                "--record",
                records[0],
            },
        );
        defer mock.stop(io);
        var env = try environ.clone(arena);
        try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
        try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
        var child = try std.process.spawn(
            io,
            .{
                .argv = &.{
                    zeptos_abs,
                    "exec",
                    "--orchestration",
                    "direct",
                    "--home",
                    home,
                    "-m",
                    "custom-claude",
                    "--max-depth",
                    "2",
                    "ping",
                },
                .cwd = .{ .path = work },
                .environ_map = &env,
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            },
        );
        // The worker's command touches `started` a second after it starts, by when the lead's
        // nap has begun. The wait for the file is bounded at 20 s.
        const started = try std.fs.path.join(arena, &.{ work, "started" });
        var waited: u32 = 0;
        while (waited < 400) : (waited += 1) {
            if (cwd.access(io, started, .{})) |_| break else |_| {}
            try io.sleep(.fromMilliseconds(50), .awake);
        }
        try std.posix.kill(child.id.?, .KILL);
        _ = try child.wait(io);
        if (waited == 400) {
            std.debug.print("  the worker's Bash call never started\n", .{});
            return false;
        }
    }

    var sessions = try cwd.openDir(
        io,
        try std.fs.path.join(arena, &.{ home, "sessions" }),
        .{ .iterate = true },
    );
    defer sessions.close(io);
    var it = sessions.iterate();
    const name = while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".tree")) break entry.name;
    } else return error.NoTreeLog;
    const id = try arena.dupe(u8, name[0 .. name.len - ".tree".len]);
    var mock = try Mock.startArgs(
        io,
        &.{
            mock_path,
            "script",
            try std.fs.path.join(arena, &.{ fixtures, "zeptos/agents-crash-resume.json" }),
            "--record",
            records[1],
        },
    );
    defer mock.stop(io);
    var env = try environ.clone(arena);
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{mock.port}));
    try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
    const result = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{
                zeptos_abs,
                "exec",
                "--orchestration",
                "direct",
                "--home",
                home,
                "-m",
                "custom-claude",
                "--max-depth",
                "2",
                "--resume",
                id,
                "next",
            },
            .cwd = .{ .path = work },
            .environ_map = &env,
        },
    );
    if (!result.term.success() or !std.mem.eql(u8, result.stdout, "Next.\nDone.\n")) {
        std.debug.print(
            "  zeptos exec --resume ({any}): {s}{s}\n",
            .{ result.term, result.stdout, result.stderr },
        );
        return false;
    }
    // The most times one request names each agent's completion.
    var named: [2]usize = .{ 0, 0 };
    var sent: usize = 0;
    for (records, 0..) |record, run| {
        var n: usize = 0;
        while (true) : (n += 1) {
            const body = bodyOf(
                arena,
                io,
                try std.fs.path.join(arena, &.{ record, try arena.print("req-{d}.json", .{n}) }),
            ) catch |err| switch (err) {
                error.FileNotFound => break,
                else => return err,
            };
            if (run == 1) sent += 1;
            for (&named, [_][]const u8{
                "<agent_completion agent_id=\\\"1\\\"",
                "<agent_completion agent_id=\\\"2\\\"",
            }) |*most, marker| {
                most.* = @max(most.*, std.mem.count(u8, body, marker));
            }
        }
    }
    if (sent != 8 or named[0] != 1 or named[1] != 1) {
        std.debug.print(
            "  the resumed run sent {d} requests, and one request named agent 1's completion up " ++
                "to {d} times and agent 2's up to {d}\n",
            .{ sent, named[0], named[1] },
        );
        return false;
    }
    return true;
}

/// What zeptos-mock's issuer recorded in `record`: token requests, refused ones, and 401s.
const IssuerLog = struct {
    redeemed: usize = 0,
    refused: usize = 0,
    rejected: usize = 0,
    revoked: usize = 0,
    requests: usize = 0,
};

fn issuerLog(arena: std.mem.Allocator, io: std.Io, record: []const u8) !IssuerLog {
    var log: IssuerLog = .{};
    while (true) : (log.requests += 1) {
        const text = std.Io.Dir.cwd().readFileAlloc(
            io,
            try arena.print("{s}/req-{d}.json", .{ record, log.requests }),
            arena,
            .limited(16 << 20),
        ) catch |err| switch (err) {
            error.FileNotFound => return log,
            else => return err,
        };
        const Record = struct { path: []const u8, mismatch: ?[]const u8 = null };
        const r = try std.json.parseFromSliceLeaky(
            Record,
            arena,
            text,
            .{ .ignore_unknown_fields = true },
        );
        const token = std.mem.eql(u8, r.path, "/v1/oauth/token");
        const revoke = std.mem.eql(u8, r.path, "/v1/oauth/token/revoke");
        if (token and r.mismatch == null) log.redeemed += 1;
        if (token and r.mismatch != null) log.refused += 1;
        if (revoke and r.mismatch == null) log.revoked += 1;
        if (!token and !revoke and r.mismatch != null) log.rejected += 1;
    }
}

/// The environment of a `zeptos` on the login in `home` against the mock on `port`.
fn loginEnv(
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    port: u16,
) !std.process.Environ.Map {
    var env = try environ.clone(arena);
    _ = env.swapRemove("ZEPTOS_ANTHROPIC_API_KEY");
    _ = env.swapRemove("ANTHROPIC_API_KEY");
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", try arena.print("http://127.0.0.1:{d}", .{port}));
    try env.put(
        "ZEPTOS_CLAUDE_TOKEN_URL",
        try arena.print("http://127.0.0.1:{d}/v1/oauth/token", .{port}),
    );
    return env;
}

/// A login record with `access` and `refresh`, never past its deadline.
fn loginRecord(arena: std.mem.Allocator, access: []const u8, refresh: []const u8) ![]const u8 {
    return arena.print(
        "{{\"version\":1,\"access_token\":\"{s}\",\"refresh_token\":\"{s}\",\"expires_at_ms\":99" ++
            "99999999999,\"account_id\":null}}",
        .{ access, refresh },
    );
}

/// Starts four `zeptos exec` processes at once on a saved login whose access token zeptos-mock's issuer
/// no longer takes (`access-0`) and whose refresh token is the newest (`refresh-1`). Each gets a
/// 401 unless it starts after the rotation, and one rotates: the issuer records exactly one
/// redemption and none refused, every
/// process answers, and the file holds generation 2 with mode 0600. A process that rotated
/// without reading the file under the lock would redeem `refresh-1` again and be refused.
fn loginSharedRefresh(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-login-{x}", .{nonce});
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    for ([_][]const u8{ home, record }) |dir| try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, base) catch {};
    try cwd.writeFile(
        io,
        .{
            .sub_path = try std.fs.path.join(arena, &.{ home, "claude.json" }),
            .data = try loginRecord(arena, "access-0", "refresh-1"),
        },
    );
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];

    var mock = try Mock.startArgs(
        io,
        &.{
            mock_path,
            "script",
            try std.fs.path.join(arena, &.{ fixtures, "anthropic/hello.json" }),
            "--issuer",
            "--record",
            record,
        },
    );
    defer mock.stop(io);
    var env = try loginEnv(arena, environ, mock.port);
    var children: [4]std.process.Child = undefined;
    for (&children) |*child| child.* = try std.process.spawn(
        io,
        .{
            .argv = &.{
                zeptos_abs,
                "exec",
                "--orchestration",
                "direct",
                "--ephemeral",
                "--home",
                home,
                "ping",
            },
            .cwd = .{ .path = base },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        },
    );
    var answered: usize = 0;
    for (&children) |*child| {
        var buffer: [256]u8 = undefined;
        var reader = child.stdout.?.reader(io, &buffer);
        const out = try reader.interface.allocRemaining(arena, .limited(64 << 10));
        const term = try child.wait(io);
        if (term.success() and std.mem.eql(
            u8,
            out,
            "Hello from zeptos.\n",
        )) answered += 1 else std.debug.print("  zeptos ({any}): {s}\n", .{ term, out });
    }
    const log = try issuerLog(arena, io, record);
    const saved = try cwd.readFileAlloc(
        io,
        try std.fs.path.join(arena, &.{ home, "claude.json" }),
        arena,
        .limited(4096),
    );
    const stat = try cwd.statFile(io, try std.fs.path.join(arena, &.{ home, "claude.json" }), .{});
    const mode = stat.permissions.toMode() & 0o777;
    const fresh = std.mem.indexOf(
        u8,
        saved,
        "\"access_token\":\"access-2\",\"refresh_token\":\"refresh-2\"",
    ) != null;
    if (answered != 4 or log.redeemed != 1 or log.refused != 0 or log.rejected == 0 or !fresh or
        mode != 0o600)
    {
        std.debug.print(
            "  {d} of 4 answered, {d} redeemed, {d} refused, {d} rejected, mode {o}, login {s}\n",
            .{ answered, log.redeemed, log.refused, log.rejected, mode, saved },
        );
        return false;
    }
    return true;
}

/// Runs `zeptos exec` on the codex harness with a saved ChatGPT login for `acct-1` whose access token
/// the issuer no longer takes. The 401 sends the refresh body byte for byte, in its field
/// order, the file then holds generation 2 with
/// the account kept, and the resend names the account and answers.
fn loginChatGptRefresh(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-login-{x}", .{nonce});
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    for ([_][]const u8{ home, record }) |dir| try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, base) catch {};
    const login = try std.fs.path.join(arena, &.{ home, "chatgpt.json" });
    try cwd.writeFile(
        io,
        .{
            .sub_path = login,
            .data = "{\"version\":1,\"access_token\":\"access-0\",\"refresh_token\":\"refresh-1" ++
                "\",\"expires_at_ms\":9999999999999,\"account_id\":\"acct-1\"}",
        },
    );
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];

    var mock = try Mock.startArgs(
        io,
        &.{
            mock_path,
            "script",
            try std.fs.path.join(arena, &.{ fixtures, "zeptos/codex-ping.json" }),
            "--issuer",
            "--record",
            record,
        },
    );
    defer mock.stop(io);
    var env = try environ.clone(arena);
    for ([_][]const u8{
        "ZEPTOS_ANTHROPIC_BASE_URL",
        "ZEPTOS_OPENAI_API_KEY",
        "OPENAI_API_KEY",
    }) |name| _ = env.swapRemove(name);
    try env.put(
        "ZEPTOS_CHATGPT_BASE_URL",
        try arena.print("http://127.0.0.1:{d}/backend-api/codex", .{mock.port}),
    );
    try env.put(
        "ZEPTOS_CHATGPT_TOKEN_URL",
        try arena.print("http://127.0.0.1:{d}/v1/oauth/token", .{mock.port}),
    );
    const result = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{
                zeptos_abs,
                "exec",
                "--orchestration",
                "direct",
                "--ephemeral",
                "--home",
                home,
                "--harness",
                "codex",
                "-m",
                "gpt-6.1-sol",
                "ping",
            },
            .cwd = .{ .path = base },
            .environ_map = &env,
        },
    );
    const log = try issuerLog(arena, io, record);
    const saved = try cwd.readFileAlloc(io, login, arena, .limited(4096));
    // Requests in order: the 401, the redemption, the resend.
    const Request = struct {
        path: []const u8,
        headers: std.json.ArrayHashMap([]const u8),
        body: ?[]const u8 = null,
    };
    var requests: [3]Request = undefined;
    for (&requests, 0..) |*r, i| r.* = std.json.parseFromSliceLeaky(
        Request,
        arena,
        cwd.readFileAlloc(
            io,
            try arena.print("{s}/req-{d}.json", .{ record, i }),
            arena,
            .limited(1 << 20),
        ) catch "{}",
        .{ .ignore_unknown_fields = true },
    ) catch .{ .path = "", .headers = .{} };
    const want_body = "{\"client_id\":\"app_EMoamEEZ73f0CkXaXp7hrann\",\"grant_type\":\"refresh_" ++
        "token\",\"refresh_token\":\"refresh-1\"}";
    const ok = result.term.success() and std.mem.eql(u8, result.stdout, "pong\n") and
        log.redeemed == 1 and log.refused == 0 and log.rejected == 1 and
        std.mem.eql(u8, requests[1].body orelse "", want_body) and
        std.mem.eql(u8, requests[2].path, "/backend-api/codex/responses") and
        std.mem.eql(u8, requests[2].headers.map.get("chatgpt-account-id") orelse "", "acct-1") and
        std.mem.indexOf(
            u8,
            saved,
            "\"access_token\":\"access-2\",\"refresh_token\":\"refresh-2\"",
        ) != null and
        std.mem.indexOf(u8, saved, "\"account_id\":\"acct-1\"") != null;
    if (!ok) std.debug.print(
        "  zeptos ({any}): {s}{s}  {d} redeemed, {d} refused, {d} rejected, refresh body {s}, " ++
            "resend {s} as {s}, login {s}\n",
        .{
            result.term,
            result.stdout,
            result.stderr,
            log.redeemed,
            log.refused,
            log.rejected,
            requests[1].body orelse "-",
            requests[2].path,
            requests[2].headers.map.get("chatgpt-account-id") orelse "-",
            saved,
        },
    );
    return ok;
}

/// Runs `zeptos exec` on `zeptos/login-rotate.json`: its Bash call rotates the login at the issuer and
/// saves generation 2 as another process would, so zeptos's next request, with `access-1`, gets a
/// 401. zeptos reads the file under the lock, adopts `access-2` without a redemption of its own
/// (G2), and its one resend answers.
fn loginAdoptedMidTurn(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
    expired: bool,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-login-{x}", .{nonce});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    for ([_][]const u8{ work, record }) |dir| try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, base) catch {};
    try cwd.writeFile(
        io,
        .{
            .sub_path = try std.fs.path.join(arena, &.{ work, "claude.json" }),
            .data = try loginRecord(arena, "access-1", "refresh-1"),
        },
    );
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];

    const fixture = if (expired) "zeptos/login-rotate-expired.json" else "zeptos/login-rotate.json";
    var mock = try Mock.startArgs(
        io,
        &.{
            mock_path,
            "script",
            try std.fs.path.join(arena, &.{ fixtures, fixture }),
            "--issuer",
            "--record",
            record,
        },
    );
    defer mock.stop(io);
    // The Bash command reads the issuer's URL from a file, since the workspace passes it no
    // ZEPTOS_ variable.
    try cwd.writeFile(
        io,
        .{
            .sub_path = try std.fs.path.join(arena, &.{ work, "token-url" }),
            .data = try arena.print("http://127.0.0.1:{d}/v1/oauth/token", .{mock.port}),
        },
    );
    var env = try loginEnv(arena, environ, mock.port);
    const result = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{
                zeptos_abs,
                "exec",
                "--orchestration",
                "direct",
                "--ephemeral",
                "--home",
                work,
                "ping",
            },
            .cwd = .{ .path = work },
            .environ_map = &env,
        },
    );
    const log = try issuerLog(arena, io, record);
    // G1: a saved login past its deadline is redeemed, not adopted, so its refresh adds a request.
    const redeemed: usize = if (expired) 2 else 1;
    if (!result.term.success() or !std.mem.eql(
        u8,
        result.stdout,
        "Done.\n",
    ) or log.redeemed != redeemed or log.refused != 0 or log.rejected != 1 or
        log.requests != redeemed + 3)
    {
        std.debug.print(
            "  zeptos exec ({any}): {s}{s}  {d} redeemed, {d} refused, {d} rejected, {d} requests\n",
            .{
                result.term,
                result.stdout,
                result.stderr,
                log.redeemed,
                log.refused,
                log.rejected,
                log.requests,
            },
        );
        return false;
    }
    return true;
}

/// Runs `zeptos exec` on a saved login whose every model request the script refuses with a 401. zeptos
/// redeems the login once, resends once, and fails on the second 401 (G5).
fn loginRefusedTwice(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-login-{x}", .{nonce});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    for ([_][]const u8{ work, record }) |dir| try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, base) catch {};
    try cwd.writeFile(
        io,
        .{
            .sub_path = try std.fs.path.join(arena, &.{ work, "claude.json" }),
            .data = try loginRecord(arena, "access-1", "refresh-1"),
        },
    );
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];

    var mock = try Mock.startArgs(
        io,
        &.{
            mock_path,
            "script",
            try std.fs.path.join(arena, &.{ fixtures, "zeptos/login-unauthorized.json" }),
            "--issuer",
            "--record",
            record,
        },
    );
    defer mock.stop(io);
    var env = try loginEnv(arena, environ, mock.port);
    const result = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{ zeptos_abs, "exec", "--ephemeral", "--home", work, "ping" },
            .cwd = .{ .path = work },
            .environ_map = &env,
        },
    );
    const log = try issuerLog(arena, io, record);
    const exit: ?u8 = switch (result.term) {
        .exited => |code| code,
        else => null,
    };
    if (exit != 1 or result.stdout.len != 0 or std.mem.indexOf(
        u8,
        result.stderr,
        "401",
    ) == null or log.redeemed != 1 or log.refused != 0 or log.rejected != 0 or log.requests != 3) {
        std.debug.print(
            "  zeptos exec ({any}): {s}{s}  {d} redeemed, {d} refused, {d} rejected, {d} requests\n",
            .{
                result.term,
                result.stdout,
                result.stderr,
                log.redeemed,
                log.refused,
                log.rejected,
                log.requests,
            },
        );
        return false;
    }
    return true;
}

/// Runs `zeptos exec` on a saved login whose model request the script refuses with a 401, with the
/// token URL on a port nothing listens on. zeptos fails the request and keeps the login, since an
/// unreachable issuer says nothing about the refresh token (`release_fail`, specs/013-login).
fn loginIssuerDown(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const work = try arena.print("/tmp/zeptos-login-{x}", .{nonce});
    try cwd.createDirPath(io, work);
    defer cwd.deleteTree(io, work) catch {};
    const login = try std.fs.path.join(arena, &.{ work, "claude.json" });
    const saved = try loginRecord(arena, "access-1", "refresh-1");
    try cwd.writeFile(io, .{ .sub_path = login, .data = saved });
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos_abs = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];

    var mock = try Mock.startArgs(
        io,
        &.{
            mock_path,
            "script",
            try std.fs.path.join(arena, &.{ fixtures, "zeptos/login-unauthorized.json" }),
        },
    );
    defer mock.stop(io);
    var env = try loginEnv(arena, environ, mock.port);
    try env.put("ZEPTOS_CLAUDE_TOKEN_URL", "http://127.0.0.1:1/v1/oauth/token");
    const result = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{ zeptos_abs, "exec", "--ephemeral", "--home", work, "ping" },
            .cwd = .{ .path = work },
            .environ_map = &env,
        },
    );
    const after = cwd.readFileAlloc(io, login, arena, .limited(64 << 10)) catch "";
    const exit: ?u8 = switch (result.term) {
        .exited => |code| code,
        else => null,
    };
    if (exit != 1 or result.stdout.len != 0 or !std.mem.eql(u8, after, saved)) {
        std.debug.print(
            "  zeptos exec ({any}): {s}{s}  login after: {s}\n",
            .{ result.term, result.stdout, result.stderr, after },
        );
        return false;
    }
    return true;
}

/// A GET of `url` as a browser sends it, without following a redirect.
fn browse(
    arena: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
) !struct { status: u32, location: []const u8, body: []const u8 } {
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    var request = try client.request(
        .GET,
        try std.Uri.parse(url),
        .{ .redirect_behavior = .unhandled, .keep_alive = false },
    );
    defer request.deinit();
    try request.sendBodiless();
    var response = try request.receiveHead(&.{});
    const location = try arena.dupe(u8, response.head.location orelse "");
    const status: u32 = @backingInt(response.head.status);
    var buffer: [1024]u8 = undefined;
    const body = try response.reader(&buffer).allocRemaining(arena, .limited(64 << 10));
    return .{ .status = status, .location = location, .body = body };
}

/// Runs `zeptos login <target>` on `home` and plays the browser: it opens the printed URL at the
/// mock's `/oauth/authorize`, which answers with a redirect that carries a code, and sends that
/// redirect to zeptos's listener with its state replaced by `state` when set. With `manual`, it
/// pastes `code#state` on stdin instead. Returns zeptos's stdout and stderr, its success, the
/// authorization URL it printed, and the page zeptos answered the redirect with.
fn signIn(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    zeptos: []const u8,
    home: []const u8,
    target: []const u8,
    manual: bool,
    state: ?[]const u8,
) !struct { ok: bool, out: []const u8, err: []const u8, url: []const u8 = "", page: []const u8 } {
    const argv: []const []const u8 = if (manual) &.{
        zeptos,
        "login",
        target,
        "--manual",
        "--no-browser",
        "--home",
        home,
    } else &.{ zeptos, "login", target, "--no-browser", "--home", home };
    var child = try std.process.spawn(
        io,
        .{ .argv = argv, .environ_map = env, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe },
    );
    var buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.reader(io, &buffer);
    const line = reader.interface.takeDelimiterInclusive('\n') catch "";
    const start = std.mem.indexOf(u8, line, "http://") orelse {
        child.kill(io);
        return .{ .ok = false, .out = line, .err = "zeptos printed no URL", .page = "" };
    };
    const end = std.mem.indexOfScalarPos(u8, line, start, ' ') orelse line.len - 1;
    const url = try arena.dupe(u8, line[start..end]);
    const authorize = try browse(arena, io, url);
    var page: []const u8 = "";
    if (authorize.status != 302) {
        child.kill(io);
        return .{
            .ok = false,
            .out = "",
            .err = try arena.print(
                "authorize answered {d}: {s}",
                .{ authorize.status, authorize.body },
            ),
            .page = "",
        };
    }
    var redirect = authorize.location;
    if (state) |s| redirect = try arena.print(
        "{s}{s}",
        .{ redirect[0 .. std.mem.indexOf(u8, redirect, "&state=").? + 7], s },
    );
    if (manual) {
        const query = redirect[std.mem.indexOfScalar(u8, redirect, '?').? + 1 ..];
        const code = query[5..std.mem.indexOfScalar(u8, query, '&').?];
        const pasted = try arena.print(
            "{s}#{s}\n",
            .{ code, query[std.mem.indexOf(u8, query, "state=").? + 6 ..] },
        );
        try child.stdin.?.writeStreamingAll(io, pasted);
    } else {
        page = (try browse(arena, io, redirect)).body;
    }
    child.stdin.?.close(io);
    child.stdin = null;
    const rest = try reader.interface.allocRemaining(arena, .limited(64 << 10));
    var err_buffer: [1024]u8 = undefined;
    var err_reader = child.stderr.?.reader(io, &err_buffer);
    const err = try err_reader.interface.allocRemaining(arena, .limited(64 << 10));
    const term = try child.wait(io);
    return .{ .ok = term.success(), .out = rest, .err = err, .url = url, .page = page };
}

/// Signs in with `zeptos login claude` through the loopback redirect, runs a turn on the saved
/// login against the issuer that takes only its newest access token, shows it with `zeptos login
/// status`, and signs out with `zeptos logout`, which revokes the refresh token. Then a redirect
/// with another state fails and saves nothing, and a pasted `code#state` signs in. The mock
/// refuses a code grant whose verifier does not hash to the sign-in's challenge.
fn loginSignIn(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-login-{x}", .{nonce});
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    try cwd.createDirPath(io, record);
    defer cwd.deleteTree(io, base) catch {};
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];
    var mock = try Mock.startArgs(
        io,
        &.{
            mock_path,
            "script",
            try std.fs.path.join(arena, &.{ fixtures, "anthropic/hello.json" }),
            "--issuer",
            "--record",
            record,
        },
    );
    defer mock.stop(io);
    var env = try loginEnv(arena, environ, mock.port);
    try env.put(
        "ZEPTOS_CLAUDE_AUTHORIZE_URL",
        try arena.print("http://127.0.0.1:{d}/oauth/authorize", .{mock.port}),
    );
    const file = try std.fs.path.join(arena, &.{ home, "claude.json" });

    const first = try signIn(arena, io, &env, zeptos, home, "claude", false, null);
    const saved = cwd.readFileAlloc(io, file, arena, .limited(4096)) catch "";
    const mode = if (cwd.statFile(
        io,
        file,
        .{},
    )) |stat| stat.permissions.toMode() & 0o777 else |_| 0;
    const turn = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{
                zeptos,
                "exec",
                "--orchestration",
                "direct",
                "--ephemeral",
                "--home",
                home,
                "ping",
            },
            .environ_map = &env,
        },
    );
    const status = try std.process.run(
        arena,
        io,
        .{ .argv = &.{ zeptos, "login", "status", "--home", home }, .environ_map = &env },
    );
    const logout = try std.process.run(
        arena,
        io,
        .{ .argv = &.{ zeptos, "logout", "--home", home }, .environ_map = &env },
    );
    const gone = if (cwd.access(io, file, .{})) |_| false else |_| true;
    const after = try std.process.run(
        arena,
        io,
        .{ .argv = &.{ zeptos, "login", "status", "--home", home }, .environ_map = &env },
    );
    const forged = try signIn(arena, io, &env, zeptos, home, "claude", false, "forged");
    const forged_saved = if (cwd.access(io, file, .{})) |_| true else |_| false;
    const pasted = try signIn(arena, io, &env, zeptos, home, "claude", true, null);
    const pasted_saved = cwd.readFileAlloc(io, file, arena, .limited(4096)) catch "";
    const log = try issuerLog(arena, io, record);

    const checks = [_]struct { bool, []const u8 }{
        .{ first.ok and std.mem.eql(u8, first.out, "signed in to Claude\n"), first.err },
        .{ std.mem.indexOf(u8, first.page, "Signed in to Claude.") != null, first.page },
        .{
            std.mem.indexOf(
                u8,
                saved,
                "\"access_token\":\"access-2\",\"refresh_token\":\"refresh-2\"",
            ) != null and mode == 0o600,
            saved,
        },
        .{
            turn.term.success() and std.mem.eql(u8, turn.stdout, "Hello from zeptos.\n"),
            turn.stderr,
        },
        .{
            std.mem.startsWith(
                u8,
                status.stdout,
                "signed in to Claude, the access token expires in 59 min",
            ),
            status.stdout,
        },
        .{ std.mem.eql(u8, logout.stdout, "signed out of Claude\n") and gone, logout.stderr },
        .{
            std.mem.eql(u8, after.stdout, "not signed in to Claude\nnot signed in to ChatGPT\n"),
            after.stdout,
        },
        .{
            !forged.ok and !forged_saved and std.mem.indexOf(
                u8,
                forged.page,
                "sign-in failed",
            ) != null,
            forged.err,
        },
        .{
            pasted.ok and std.mem.indexOf(
                u8,
                pasted_saved,
                "\"access_token\":\"access-4\"",
            ) != null,
            pasted.err,
        },
        .{ log.redeemed == 2 and log.refused == 0 and log.revoked == 1 and log.rejected == 0, "" },
    };
    for (checks, 0..) |check, i| if (!check[0]) {
        std.debug.print(
            "  check {d} failed: {s}\n  {d} redeemed, {d} refused, {d} revoked, {d} rejected\n",
            .{ i, check[1], log.redeemed, log.refused, log.revoked, log.rejected },
        );
        return false;
    };
    return true;
}

/// Signs in with `zeptos login chatgpt --device` against the issuer, which answers the first poll
/// 403, and checks each request against Codex CLI's `device_code_auth`, written out here by hand.
/// The saved login runs a turn on the ChatGPT lane.
fn loginChatGptDevice(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-login-device-{x}", .{nonce});
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    try cwd.createDirPath(io, record);
    defer cwd.deleteTree(io, base) catch {};
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];
    var mock = try Mock.startArgs(io, &.{
        mock_path,
        "script",
        try std.fs.path.join(arena, &.{ fixtures, "zeptos/codex-ping.json" }),
        "--issuer",
        "--record",
        record,
    });
    defer mock.stop(io);
    var env = try environ.clone(arena);
    for ([_][]const u8{ "ZEPTOS_OPENAI_API_KEY", "OPENAI_API_KEY" }) |name| _ = env.swapRemove(name);
    const origin = try arena.print("http://127.0.0.1:{d}", .{mock.port});
    try env.put("ZEPTOS_CHATGPT_BASE_URL", try arena.print("{s}/backend-api/codex", .{origin}));
    try env.put("ZEPTOS_CHATGPT_TOKEN_URL", try arena.print("{s}/v1/oauth/token", .{origin}));
    try env.put("ZEPTOS_CHATGPT_DEVICE_URL", origin);

    const login = try std.process.run(arena, io, .{
        .argv = &.{ zeptos, "login", "chatgpt", "--device", "--home", home },
        .environ_map = &env,
    });
    const turn = try std.process.run(arena, io, .{
        .argv = &.{
            zeptos,        "exec", "--orchestration", "direct", "--ephemeral",
            "--home",      home,   "--harness",       "codex",  "-m",
            "gpt-6.1-sol", "ping",
        },
        .cwd = .{ .path = base },
        .environ_map = &env,
    });
    const Request = struct { path: []const u8 = "", body: ?[]const u8 = null };
    var bodies: [4][]const u8 = undefined;
    var paths: [4][]const u8 = undefined;
    for (0..4) |i| {
        const r = std.json.parseFromSliceLeaky(
            Request,
            arena,
            cwd.readFileAlloc(
                io,
                try arena.print("{s}/req-{d}.json", .{ record, i }),
                arena,
                .limited(1 << 20),
            ) catch "{}",
            .{ .ignore_unknown_fields = true },
        ) catch Request{};
        paths[i] = r.path;
        bodies[i] = r.body orelse "";
    }
    const poll = "{\"device_auth_id\":\"dev-1\",\"user_code\":\"CODE-1\"}";
    const exchange = try arena.print(
        "grant_type=authorization_code&code=code-2&redirect_uri=http%3A%2F%2F127.0.0.1%3A{d}%2F" ++
            "deviceauth%2Fcallback&client_id=app_EMoamEEZ73f0CkXaXp7hrann&code_verifier=device-" ++
            "verifier-0123456789abcdefghijklmnopqrstuvwxyz",
        .{mock.port},
    );
    const prompt = try arena.print(
        "open {s}/codex/device and enter the code CODE-1, which expires in 15 minutes\n" ++
            "signed in to ChatGPT as acct-1\n",
        .{origin},
    );
    const checks = [_]struct { bool, []const u8 }{
        .{ login.term.success() and std.mem.eql(u8, login.stdout, prompt), login.stderr },
        .{ std.mem.eql(u8, paths[0], "/api/accounts/deviceauth/usercode"), paths[0] },
        .{
            std.mem.eql(u8, bodies[0], "{\"client_id\":\"app_EMoamEEZ73f0CkXaXp7hrann\"}"),
            bodies[0],
        },
        .{ std.mem.eql(u8, paths[1], "/api/accounts/deviceauth/token"), paths[1] },
        .{ std.mem.eql(u8, bodies[1], poll) and std.mem.eql(u8, bodies[2], poll), bodies[2] },
        .{ std.mem.eql(u8, paths[3], "/v1/oauth/token"), paths[3] },
        .{ std.mem.eql(u8, bodies[3], exchange), bodies[3] },
        .{ turn.term.success() and std.mem.eql(u8, turn.stdout, "pong\n"), turn.stderr },
    };
    for (checks, 0..) |check, i| if (!check[0]) {
        std.debug.print("  check {d} failed: {s}\n", .{ i, check[1] });
        return false;
    };
    return true;
}

/// Signs in with `zeptos login chatgpt` through Codex CLI's callback port and checks the
/// authorization URL and the form-encoded code exchange against Codex CLI's, written out here by
/// hand. The saved login runs a turn on the ChatGPT lane, `zeptos login status` shows it, and
/// `zeptos logout chatgpt` deletes it without a revocation. A redirect with another state saves
/// nothing, and `--manual` is refused.
fn loginChatGptSignIn(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock_path: []const u8,
    zeptos_path: []const u8,
    fixtures: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const base = try arena.print("/tmp/zeptos-login-{x}", .{nonce});
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    try cwd.createDirPath(io, record);
    defer cwd.deleteTree(io, base) catch {};
    var zeptos_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zeptos = zeptos_buffer[0..try cwd.realPathFile(io, zeptos_path, &zeptos_buffer)];
    var mock = try Mock.startArgs(
        io,
        &.{
            mock_path,
            "script",
            try std.fs.path.join(arena, &.{ fixtures, "zeptos/codex-ping.json" }),
            "--issuer",
            "--record",
            record,
        },
    );
    defer mock.stop(io);
    var env = try environ.clone(arena);
    for ([_][]const u8{ "ZEPTOS_OPENAI_API_KEY", "OPENAI_API_KEY" }) |name| _ = env.swapRemove(name);
    try env.put(
        "ZEPTOS_CHATGPT_BASE_URL",
        try arena.print("http://127.0.0.1:{d}/backend-api/codex", .{mock.port}),
    );
    try env.put(
        "ZEPTOS_CHATGPT_TOKEN_URL",
        try arena.print("http://127.0.0.1:{d}/v1/oauth/token", .{mock.port}),
    );
    try env.put(
        "ZEPTOS_CHATGPT_AUTHORIZE_URL",
        try arena.print("http://127.0.0.1:{d}/oauth/authorize", .{mock.port}),
    );
    const file = try std.fs.path.join(arena, &.{ home, "chatgpt.json" });

    const first = try signIn(arena, io, &env, zeptos, home, "chatgpt", false, null);
    const saved = cwd.readFileAlloc(io, file, arena, .limited(4096)) catch "";
    const mode = if (cwd.statFile(
        io,
        file,
        .{},
    )) |stat| stat.permissions.toMode() & 0o777 else |_| 0;
    // The redirect names whichever of the two callback ports was free.
    const port: []const u8 = if (std.mem.indexOf(
        u8,
        first.url,
        "localhost%3A1457",
    ) != null) "1457" else "1455";
    const redirect = try arena.print("http%3A%2F%2Flocalhost%3A{s}%2Fauth%2Fcallback", .{port});
    const url_head = try arena.print(
        "http://127.0.0.1:{d}/oauth/authorize?response_type=code&client_id=app_EMoamEEZ73f0CkXaX" ++
            "p7hrann&redirect_uri={s}&scope=openid+profile+email+offline_access+api.connectors.r" ++
            "ead+api.connectors.invoke&code_challenge=",
        .{ mock.port, redirect },
    );
    const challenge_end = std.mem.indexOfPos(u8, first.url, url_head.len, "&") orelse first.url.len;
    const url_tail = first.url[challenge_end..];
    const Request = struct { headers: std.json.ArrayHashMap([]const u8), body: ?[]const u8 = null };
    const exchange = std.json.parseFromSliceLeaky(
        Request,
        arena,
        cwd.readFileAlloc(
            io,
            try arena.print("{s}/req-1.json", .{record}),
            arena,
            .limited(1 << 20),
        ) catch "{}",
        .{ .ignore_unknown_fields = true },
    ) catch Request{ .headers = .{} };
    const exchange_body: []const u8 = exchange.body orelse "";
    const body_head = try arena.print(
        "grant_type=authorization_code&code=code-0&redirect_uri={s}&client_id=app_EMoamEEZ73f0Ck" ++
            "XaXp7hrann&code_verifier=",
        .{redirect},
    );
    const turn = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{
                zeptos,
                "exec",
                "--orchestration",
                "direct",
                "--ephemeral",
                "--home",
                home,
                "--harness",
                "codex",
                "-m",
                "gpt-6.1-sol",
                "ping",
            },
            .cwd = .{ .path = base },
            .environ_map = &env,
        },
    );
    const status = try std.process.run(
        arena,
        io,
        .{ .argv = &.{ zeptos, "login", "status", "--home", home }, .environ_map = &env },
    );
    const logout = try std.process.run(
        arena,
        io,
        .{ .argv = &.{ zeptos, "logout", "chatgpt", "--home", home }, .environ_map = &env },
    );
    const gone = if (cwd.access(io, file, .{})) |_| false else |_| true;
    const forged = try signIn(arena, io, &env, zeptos, home, "codex", false, "forged");
    const forged_saved = if (cwd.access(io, file, .{})) |_| true else |_| false;
    const manual = try std.process.run(
        arena,
        io,
        .{ .argv = &.{ zeptos, "login", "openai", "--manual", "--home", home }, .environ_map = &env },
    );
    const log = try issuerLog(arena, io, record);

    const checks = [_]struct { bool, []const u8 }{
        .{ first.ok and std.mem.eql(u8, first.out, "signed in to ChatGPT as acct-1\n"), first.err },
        .{
            std.mem.eql(u8, first.page, "ChatGPT login completed. You can close this window."),
            first.page,
        },
        .{
            std.mem.startsWith(u8, first.url, url_head) and challenge_end - url_head.len == 43,
            first.url,
        },
        .{
            std.mem.startsWith(
                u8,
                url_tail,
                "&code_challenge_method=S256&id_token_add_organizations=true&codex_cli_simplifie" ++
                    "d_flow=true&state=",
            ) and std.mem.endsWith(u8, url_tail, "&originator=codex_cli_rs"),
            url_tail,
        },
        .{
            std.mem.startsWith(
                u8,
                exchange_body,
                body_head,
            ) and exchange_body.len == body_head.len + 43,
            exchange_body,
        },
        .{
            std.mem.eql(
                u8,
                exchange.headers.map.get("content-type") orelse "",
                "application/x-www-form-urlencoded",
            ),
            exchange.headers.map.get("content-type") orelse "-",
        },
        .{
            std.mem.indexOf(
                u8,
                saved,
                "\"access_token\":\"access-2\",\"refresh_token\":\"refresh-2\"",
            ) != null and std.mem.indexOf(
                u8,
                saved,
                "\"account_id\":\"acct-1\"",
            ) != null and mode == 0o600,
            saved,
        },
        .{ turn.term.success() and std.mem.eql(u8, turn.stdout, "pong\n"), turn.stderr },
        .{
            std.mem.startsWith(
                u8,
                status.stdout,
                "not signed in to Claude\nsigned in to ChatGPT as acct-1, the access token " ++
                    "expires in 59 min",
            ),
            status.stdout,
        },
        .{ std.mem.eql(u8, logout.stdout, "signed out of ChatGPT\n") and gone, logout.stderr },
        .{
            !forged.ok and !forged_saved and std.mem.eql(
                u8,
                forged.page,
                "ChatGPT login failed. Return to the terminal for details.",
            ),
            forged.err,
        },
        .{
            !manual.term.success() and std.mem.indexOf(
                u8,
                manual.stderr,
                "takes no --manual",
            ) != null,
            manual.stderr,
        },
        .{ log.redeemed == 1 and log.refused == 0 and log.revoked == 0 and log.rejected == 0, "" },
    };
    for (checks, 0..) |check, i| if (!check[0]) {
        std.debug.print(
            "  check {d} failed: {s}\n  {d} redeemed, {d} refused, {d} revoked, {d} rejected\n",
            .{ i, check[1], log.redeemed, log.refused, log.revoked, log.rejected },
        );
        return false;
    };
    return true;
}

fn msOf(arena: std.mem.Allocator, io: std.Io, path: []const u8) !u64 {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20));
    return (try std.json.parseFromSliceLeaky(
        struct { ms: u64 },
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    )).ms;
}

fn bodyOf(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20));
    // zeptos-mock records the body as raw text, and the goldens store it parsed.
    const Record = struct { body: std.json.Value };
    const body = (try std.json.parseFromSliceLeaky(
        Record,
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    )).body;
    return if (body == .string) body.string else std.json.Stringify.valueAlloc(arena, body, .{});
}

/// The task ids and the session seen in zeptos's requests of one case, in order of first appearance.
const Tasks = struct {
    numbered: bool,
    counted: bool,
    ids: [8][]const u8 = undefined,
    len: usize = 0,
    session: ?[]const u8 = null,

    fn note(tasks: *Tasks, id: []const u8) !void {
        for (tasks.ids[0..tasks.len]) |known| if (std.mem.eql(u8, known, id)) return;
        if (tasks.len == tasks.ids.len) return error.TooManyTasks;
        tasks.ids[tasks.len] = id;
        tasks.len += 1;
    }
};

/// The body with machine facts replaced, ids removed, and keys sorted. Normalized:
/// - the working directory, the date, the platform, the OS version, and the shell, which belong
///   to the machine;
/// - in Code Mode, the `Wall time` of an `exec` output's header, which times the cell, `<wall>`,
///   and how long a nested call still running at a yield has run, `<ran>`;
/// - under `temp`, each cwd marker `{temp}/zeptos-{session}-{id}-cwd`, which becomes
///   `<marker>`, and each task directory `{temp}/zeptos/{session}/tasks`, which becomes
///   `<tasks>`;
/// - each task id, which becomes `<task>`, or `<task-N>` by first appearance when the case is
///   `numbered`, and stays when it is `counted`, and the session id, which becomes `<session>`.
///   Both are random otherwise.
/// - the five digits of a subscription body's checksum, `cch=<cch>`.
/// Removed: `metadata.user_id`, which holds session and device ids.
fn canonical(
    arena: std.mem.Allocator,
    body: []const u8,
    workdirs: []const []const u8,
    temp: ?[]const u8,
    tasks: *Tasks,
) ![]const u8 {
    var text = try spawnSessions(arena, body);
    for (workdirs) |dir| text = try std.mem.replaceOwned(u8, arena, text, dir, "<workdir>");
    if (temp) |dir| {
        // The task files name the session and the ids: `{temp}/zeptos/{session}/tasks/{id}.output`.
        const prefix = try arena.print("{s}/zeptos/", .{dir});
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, text, from, prefix)) |at| {
            const session_end = std.mem.indexOfScalarPos(
                u8,
                text,
                at + prefix.len,
                '/',
            ) orelse break;
            const session = text[at + prefix.len .. session_end];
            if (!std.mem.startsWith(u8, text[session_end..], "/tasks/")) break;
            const id_start = session_end + "/tasks/".len;
            const id_end = std.mem.indexOfPos(u8, text, id_start, ".output") orelse break;
            if (tasks.session == null) tasks.session = try arena.dupe(u8, session);
            try tasks.note(try arena.dupe(u8, text[id_start..id_end]));
            from = id_end;
        }
        if (tasks.session) |session| {
            for (tasks.ids[0..tasks.len]) |id| {
                const marker = try arena.print("{s}/zeptos-{s}-{s}-cwd", .{ dir, session, id });
                text = try std.mem.replaceOwned(u8, arena, text, marker, "<marker>");
            }
            text = try std.mem.replaceOwned(
                u8,
                arena,
                text,
                try arena.print("{s}/zeptos/{s}/tasks", .{ dir, session }),
                "<tasks>",
            );
            if (!tasks.counted) for (tasks.ids[0..tasks.len], 1..) |id, n| {
                const name = if (tasks.numbered) try arena.print("<task-{d}>", .{n}) else "<task>";
                text = try std.mem.replaceOwned(u8, arena, text, id, name);
            };
            text = try std.mem.replaceOwned(u8, arena, text, session, "<session>");
        }
    }
    text = try machineFacts(arena, text);
    // A Code Mode `exec` output's header times the cell, and a nested call still running at a
    // yield names how long it has run.
    for ([_][2][]const u8{
        .{ "\\nWall time ", " seconds\\nOutput:" },
        .{ ", running for ", " s" },
    }, [_][]const u8{ "<wall>", "<ran>" }) |span, name| {
        var out: std.ArrayList(u8) = .empty;
        var rest = text;
        while (std.mem.indexOf(u8, rest, span[0])) |at| {
            const start = at + span[0].len;
            const end = std.mem.indexOfPos(u8, rest, start, span[1]) orelse break;
            try out.appendSlice(arena, rest[0..start]);
            try out.appendSlice(arena, name);
            rest = rest[end..];
        }
        try out.appendSlice(arena, rest);
        text = out.items;
    }
    // A subscription body's checksum hashes the ids replaced above. `planRaw` checks it.
    if (std.mem.indexOf(
        u8,
        text,
        "; cch=",
    )) |at| if (text.len - at >= 12 and text[at + 11] == ';') {
        text = try std.mem.concat(arena, u8, &.{ text[0 .. at + 6], "<cch>", text[at + 11 ..] });
    };
    var value = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    if (value.object.getPtr("metadata")) |m| _ = m.object.orderedRemove("user_id");
    sortKeys(&value);
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

/// Name only the random child session between `agent_id` and `mode` in a spawn result.
/// A request quotes the result once, and a Code Mode cell can quote it again.
fn spawnSessions(arena: std.mem.Allocator, body: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = body;
    const escaped = "\\\"";
    const nested = "\\\\" ++ escaped;
    inline for (.{ "\"", escaped, nested, "\\\\\\\\" ++ nested }) |q| {
        const open = "{" ++ q ++ "agent_id" ++ q ++ ":";
        const key = "," ++ q ++ "session_id" ++ q ++ ":" ++ q;
        const close = q ++ "," ++ q ++ "mode" ++ q ++ ":";
        var from: u32 = 0;
        while (std.mem.indexOfPos(u8, rest, from, open)) |at| {
            from = @intCast(at + open.len);
            const tail = std.mem.trimStart(u8, rest[from..], "0123456789");
            if (tail.len == rest.len - from) continue;
            const id = std.mem.cutPrefix(u8, tail, key) orelse continue;
            if (id.len < 32 or !std.mem.startsWith(u8, id[32..], close)) continue;
            if (std.mem.indexOfNone(u8, id[0..32], "0123456789abcdef") != null) continue;
            try out.appendSlice(arena, rest[0 .. rest.len - id.len]);
            try out.appendSlice(arena, "<hex>");
            rest = id[32..];
            from = 0;
        }
        if (out.items.len != 0) {
            try out.appendSlice(arena, rest);
            rest = out.items;
            out = .empty;
        }
    }
    return rest;
}

/// The text with the date, the platform, the OS version, and the shell replaced by `<machine>`.
fn machineFacts(arena: std.mem.Allocator, body: []const u8) ![]const u8 {
    var text = body;
    for ([_][]const u8{
        "Today's date is ",
        "Today's date: ",
        "Platform: ",
        "OS Version: ",
        "Shell: ",
    }) |label| {
        var out: std.ArrayList(u8) = .empty;
        var rest = text;
        while (std.mem.indexOf(u8, rest, label)) |at| {
            try out.appendSlice(arena, rest[0 .. at + label.len]);
            try out.appendSlice(arena, "<machine>");
            rest = rest[at + label.len ..];
            // The fact ends at an escaped newline, at the period that ends the date sentence, or
            // at the end of the Code Mode environment block, whose last line is the date.
            const end = @min(
                std.mem.indexOf(u8, rest, "\\n") orelse rest.len,
                if (std.mem.eql(u8, label, "Today's date is ")) std.mem.indexOfScalar(
                    u8,
                    rest,
                    '.',
                ) orelse rest.len else if (std.mem.eql(
                    u8,
                    label,
                    "Today's date: ",
                )) std.mem.indexOfScalar(u8, rest, '"') orelse rest.len else rest.len,
            );
            rest = rest[end..];
        }
        try out.appendSlice(arena, rest);
        text = out.items;
    }
    return text;
}

/// A subscription request's body as sent, byte for byte, with only the named facts replaced:
/// the machine facts and working directories as `canonical` replaces them, the session id, the
/// device id, and the five checksum digits, which hash the bytes the ids are part of. Before
/// replacing it, the checksum is checked against the bytes zeptos sent: the low 20 bits of XXH64
/// with seed 0x4d659218e32a3268 over the body with `cch=00000` in its place, Claude Code's rule.
fn planRaw(arena: std.mem.Allocator, body: []const u8, workdirs: []const []const u8) ![]const u8 {
    var text = body;
    {
        const Body = struct { metadata: struct { user_id: []const u8 } };
        const parsed = try std.json.parseFromSliceLeaky(
            Body,
            arena,
            body,
            .{ .ignore_unknown_fields = true },
        );
        const ids = try std.json.parseFromSliceLeaky(
            struct { device_id: []const u8, session_id: []const u8 },
            arena,
            parsed.metadata.user_id,
            .{},
        );
        const at = (std.mem.indexOf(
            u8,
            body,
            "; cch=",
        ) orelse return error.NoChecksum) + "; cch=".len;
        const zeroed = try arena.dupe(u8, body);
        @memcpy(zeroed[at..][0..5], "00000");
        const sum = try arena.print(
            "{x:0>5}",
            .{std.hash.XxHash64.hash(0x4d659218e32a3268, zeroed) & 0xfffff},
        );
        if (!std.mem.eql(u8, sum, body[at..][0..5])) return error.WrongChecksum;
        text = try std.mem.replaceOwned(u8, arena, text, ids.session_id, "<session>");
        text = try std.mem.replaceOwned(u8, arena, text, ids.device_id, "<device>");
        text = try std.mem.replaceOwned(
            u8,
            arena,
            text,
            try arena.print("cch={s};", .{sum}),
            "cch=<cch>;",
        );
        for (workdirs) |dir| text = try std.mem.replaceOwned(u8, arena, text, dir, "<workdir>");
    }
    return machineFacts(arena, text);
}

fn sortKeys(value: *std.json.Value) void {
    switch (value.*) {
        .object => |*o| {
            const C = struct {
                keys: [][]const u8,
                pub fn lessThan(c: @This(), a: usize, b: usize) bool {
                    return std.mem.lessThan(u8, c.keys[a], c.keys[b]);
                }
            };
            o.sort(C{ .keys = o.keys() });
            for (o.values()) |*v| sortKeys(v);
        },
        .array => |*a| for (a.items) |*v| sortKeys(v),
        else => {},
    }
}

/// A `zeptos` command line that is refused before any request: its environment beyond `PATH` and a
/// fresh `HOME`, the whole stderr, the start of stdout, and the exit code. `<home>` in `argv`
/// names that `HOME`.
const Refusal = struct {
    argv: []const []const u8,
    env: []const [2][]const u8 = &.{},
    stderr: []const u8 = "",
    stdout: []const u8 = "",
    exit: u8 = 1,
};

/// A hand that answers with a catalog that names no `runtime_id`.
const hand_without_runtime = "printf '%s\\n' '{\"type\":\"catalog\",\"definitions\":[]," ++
    "\"name\":\"h\",\"resumable\":true}'; cat >/dev/null";

/// A hand that attaches and answers nothing more.
const hand_idle = "printf '%s\\n' '{\"type\":\"catalog\",\"definitions\":[]," ++
    "\"name\":\"h\",\"resumable\":true,\"runtime_id\":\"r\"}'; cat >/dev/null";

/// The texts are the ones `bindings/zig/cli/main.zig` prints.
const refusals = [_]Refusal{
    .{
        .argv = &.{ "exec", "--relative-addressing", "hi" },
        .stderr = "zeptos: --relative-addressing needs --max-depth\n",
    },
    .{
        .argv = &.{ "exec", "--hand", "zeptos hand --stdio", "--harness", "plain", "hi" },
        .stderr = "zeptos: --hand needs a harness with tools, not plain\n",
    },
    // H3: a hand whose catalog names no `runtime_id` could not show that it restarted.
    .{
        .argv = &.{ "exec", "--hand", hand_without_runtime, "hi" },
        .stderr = "zeptos: cannot attach the hand " ++ hand_without_runtime ++ ": BadFrame\n",
    },
    // A hand without `--model` attaches for the default model, and the next refusal prints.
    .{
        .argv = &.{ "exec", "--hand", hand_idle, "--mcp-config", "/nonexistent/mcp.json", "hi" },
        .stderr = "zeptos: cannot read /nonexistent/mcp.json: FileNotFound\n",
    },
    .{
        .argv = &.{
            "exec",
            "--runner-connect",
            "ws://127.0.0.1:1",
            "--harness",
            "plain",
            "hi",
        },
        .stderr = "zeptos: --runner-connect needs a harness with tools, not plain\n",
    },
    .{
        .argv = &.{ "exec", "--harness", "codex", "hi" },
        .stderr = "zeptos: the codex harness needs --model\n",
    },
    .{
        .argv = &.{ "exec", "--harness", "generic", "hi" },
        .stderr = "zeptos: the generic harness needs --model\n",
    },
    .{
        .argv = &.{ "exec", "--harness", "grok", "hi" },
        .stderr = "zeptos: the grok harness needs --model\n",
    },
    .{
        .argv = &.{ "exec", "--harness", "grok", "-m", "m", "--orchestration", "code-mode", "hi" },
        .env = &.{.{ "XAI_API_KEY", "k" }},
        .stderr = "zeptos: nobody has checked xai with zeptos yet\n" ++
            "zeptos: the grok harness has no code mode\n",
    },
    // Both harnesses speak Responses, and each vendor's endpoint takes one harness's requests.
    .{
        .argv = &.{ "exec", "--provider", "xai", "--harness", "codex", "-m", "grok-4.7", "hi" },
        .stderr = "zeptos: the Responses API of xai takes the grok harness, not codex\n",
    },
    .{
        .argv = &.{ "exec", "--provider", "openai", "--harness", "grok", "-m", "m", "hi" },
        .stderr = "zeptos: the Responses API of openai takes the codex harness, not grok\n",
    },
    .{
        .argv = &.{ "exec", "--harness", "gemini", "hi" },
        .stderr = "zeptos: the gemini harness needs --model\n",
    },
    // The gemini harness runs on google without `--provider`, and groq does not serve its protocol.
    .{
        .argv = &.{ "exec", "--harness", "gemini", "-m", "gemini-3.8-flash", "hi" },
        .stderr = "zeptos: google needs a key in GEMINI_API_KEY, or saved with zeptos login google\n",
    },
    .{
        .argv = &.{ "exec", "--provider", "groq", "--harness", "gemini", "-m", "m", "hi" },
        .stderr = "zeptos: groq does not serve gemini-interactions, which the gemini harness speaks\n",
    },
    .{
        .argv = &.{ "exec", "--provider", "openai", "hi" },
        .stderr = "zeptos: --provider needs --model\n",
    },
    .{
        .argv = &.{ "exec", "--provider", "nope", "-m", "m", "hi" },
        .stderr = "zeptos: unknown provider nope. zeptos providers lists them\n",
    },
    .{
        .argv = &.{ "exec", "--provider", "groq", "-m", "openai/gpt-oss-120b", "hi" },
        .stderr = "zeptos: groq needs a key in GROQ_API_KEY, or saved with zeptos login groq\n",
    },
    .{
        .argv = &.{ "exec", "--provider", "cloudflare-workers-ai", "-m", "m", "hi" },
        .stderr = "zeptos: cloudflare-workers-ai needs CLOUDFLARE_ACCOUNT_ID\n",
    },
    .{
        .argv = &.{ "exec", "--provider", "groq", "--harness", "claude", "-m", "m", "hi" },
        .stderr = "zeptos: groq does not serve anthropic-messages, which the claude harness speaks\n",
    },
    .{
        .argv = &.{"providers"},
        .stdout = "ollama                     turn     -                                    Ollama\n",
        .exit = 0,
    },
    .{ .argv = &.{ "exec", "--max-tokens", "many", "hi" }, .stdout = "usage: zeptos <command>\n" },
    .{
        .argv = &.{ "exec", "--orchestration", "sometimes", "hi" },
        .stdout = "usage: zeptos <command>\n",
    },
    .{ .argv = &.{ "exec", "--effort", "extreme", "hi" }, .stdout = "usage: zeptos <command>\n" },
    .{
        .argv = &.{ "exec", "--harness", "plain", "--output-schema", "schema.json", "hi" },
        .stderr = "zeptos: --output-schema needs the claude, codex, or grok harness\n",
    },
    .{
        .argv = &.{
            "exec",
            "--ephemeral",
            "--output-schema",
            "tests/fixtures/schemas/structured-output-pattern.json",
            "hi",
        },
        .stderr = "zeptos: tests/fixtures/schemas/structured-output-pattern.json is not a JSON " ++
            "Schema zeptos can apply\n",
    },
    // Its `$ref` names a map of properties. The first answer read it as a schema and aborted.
    .{
        .argv = &.{
            "exec",
            "--ephemeral",
            "--output-schema",
            "tests/fixtures/schemas/structured-output-ref.json",
            "hi",
        },
        .stderr = "zeptos: tests/fixtures/schemas/structured-output-ref.json is not a JSON " ++
            "Schema zeptos can apply\n",
    },
    .{ .argv = &.{ "exec", "--max-agents", "0", "hi" }, .stdout = "usage: zeptos <command>\n" },
    .{ .argv = &.{ "exec", "--runner-mode", "local", "hi" }, .stdout = "usage: zeptos <command>\n" },
    .{
        .argv = &.{ "exec", "--home", "<home>", "--resume", "nosuch", "hi" },
        .stderr = "zeptos: no saved session nosuch\n",
    },
    .{
        .argv = &.{ "exec", "--ephemeral", "hi" },
        .env = &.{.{ "ZEPTOS_CONNECT_TIMEOUT_MS", "soon" }},
        .stderr = "zeptos: ZEPTOS_CONNECT_TIMEOUT_MS must be a number of milliseconds\n",
    },
    .{
        .argv = &.{ "exec", "--ephemeral", "hi" },
        .env = &.{.{ "ZEPTOS_MCP_CALL_TIMEOUT_MS", "soon" }},
        .stderr = "zeptos: ZEPTOS_MCP_CALL_TIMEOUT_MS must be a number of milliseconds\n",
    },
    .{
        .argv = &.{ "exec", "--ephemeral", "--mcp-config", "/nonexistent/mcp.json", "hi" },
        .stderr = "zeptos: cannot read /nonexistent/mcp.json: FileNotFound\n",
    },
    .{
        .argv = &.{ "exec", "--ephemeral", "--mcp-config", "tests/fixtures/mcp/config-list.json", "hi" },
        .stderr = "zeptos: tests/fixtures/mcp/config-list.json is not an MCP config zeptos can read\n",
    },
    .{
        .argv = &.{ "exec", "--ephemeral", "--mcp-config", "tests/fixtures/mcp/config-gone.json", "hi" },
        .stderr = "zeptos: cannot open the MCP servers of tests/fixtures/mcp/config-gone.json: " ++
            "ConnectFailed\n",
    },
    .{
        .argv = &.{ "exec", "--ephemeral", "--mcp-config", "tests/fixtures/mcp/config-header.json", "hi" },
        .stderr = "zeptos: cannot open the MCP servers of tests/fixtures/mcp/config-header.json: " ++
            "InvalidServer\n",
    },
    .{
        .argv = &.{ "hand", "--listen", "10.1.2.3:4000", "--token", "t" },
        .stderr = "zeptos: plaintext runner listeners require loopback; use a TLS proxy for remote " ++
            "access\n",
    },
    .{
        .argv = &.{ "hand", "--listen", "localhost", "--token", "t" },
        .stderr = "zeptos: localhost is not an IP address and port\n",
    },
    .{
        .argv = &.{ "hand", "--listen", "127.0.0.1:0" },
        .stderr = "zeptos: zeptos hand needs --token or ZEPTOS_RUNNER_TOKEN\n",
    },
    .{
        .argv = &.{ "hand", "--stdio", "--listen", "127.0.0.1:0" },
        .stdout = "usage: zeptos <command>\n",
    },
    .{
        .argv = &.{ "hand", "--stdio", "--pricing", "/nonexistent/pricing.json" },
        .stderr = "zeptos: cannot read /nonexistent/pricing.json: FileNotFound\n",
    },
    .{
        .argv = &.{ "login", "bogus", "--home", "<home>" },
        .stderr = "zeptos: no login bogus. It is claude, chatgpt, status, or a provider that zeptos " ++
            "providers lists\n",
    },
    .{ .argv = &.{ "login", "--bogus" }, .stderr = "zeptos: unknown login argument --bogus\n" },
    .{
        .argv = &.{ "login", "chatgpt", "--manual", "--home", "<home>" },
        .stderr = "zeptos: login chatgpt takes no --manual, since the ChatGPT sign-in has no pasted " ++
            "code\n",
    },
    .{
        .argv = &.{ "login", "claude", "--home", "<home>" },
        .env = &.{.{ "ZEPTOS_CLAUDE_TOKEN_URL", "https://example.com/token" }},
        .stderr = "zeptos: ZEPTOS_CLAUDE_TOKEN_URL must be http to a loopback address with a port\n",
    },
    // A variable named for `zc`, the command's name before 0.0.7, still applies, and its ZEPTOS_
    // name wins when both are set.
    .{
        .argv = &.{ "login", "claude", "--home", "<home>" },
        .env = &.{.{ "ZEPTOS_CLAUDE_TOKEN_URL", "https://example.com/token" }},
        .stderr = "zeptos: ZEPTOS_CLAUDE_TOKEN_URL must be http to a loopback address with a port\n",
    },
    .{
        .argv = &.{ "login", "claude", "--home", "<home>" },
        .env = &.{
            .{ "ZEPTOS_CLAUDE_TOKEN_URL", "http://127.0.0.1:1/token" },
            .{ "ZEPTOS_CLAUDE_TOKEN_URL", "https://example.com/token" },
        },
        .stderr = "zeptos: ZEPTOS_CLAUDE_TOKEN_URL must be http to a loopback address with a port\n",
    },
    .{
        .argv = &.{ "login", "status", "--home", "<home>" },
        .stdout = "not signed in to Claude\nnot signed in to ChatGPT\n",
        .exit = 0,
    },
    .{ .argv = &.{"frobnicate"}, .stdout = "usage: zeptos <command>\n", .exit = 2 },
};

/// Whether `zeptos` refuses `case` as it records.
fn refuses(
    arena: std.mem.Allocator,
    io: std.Io,
    zeptos_path: []const u8,
    case: Refusal,
    index: usize,
) !bool {
    const home = try arena.print("/tmp/zeptos-replay-refusal-{d}", .{index});
    std.Io.Dir.cwd().deleteTree(io, home) catch {};
    try std.Io.Dir.cwd().createDirPath(io, home);
    defer std.Io.Dir.cwd().deleteTree(io, home) catch {};
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", home);
    for (case.env) |pair| try env.put(pair[0], pair[1]);
    const argv = try arena.alloc([]const u8, case.argv.len + 1);
    argv[0] = zeptos_path;
    for (argv[1..], case.argv) |*a, b| a.* = if (std.mem.eql(u8, b, "<home>")) home else b;
    const result = try std.process.run(arena, io, .{ .argv = argv, .environ_map = &env });
    const exited = switch (result.term) {
        .exited => |code| code == case.exit,
        else => false,
    };
    if (exited and std.mem.eql(
        u8,
        result.stderr,
        case.stderr,
    ) and std.mem.startsWith(u8, result.stdout, case.stdout)) return true;
    std.debug.print(
        "  zeptos ({any}): stdout {s}\n  stderr {s}\n",
        .{ result.term, result.stdout[0..@min(result.stdout.len, 200)], result.stderr },
    );
    return false;
}
