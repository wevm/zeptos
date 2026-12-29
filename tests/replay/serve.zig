//! Replay checks of `zeptos serve`: what it refuses with which exit code, a prompt that its brain
//! answers, one that it answers on the grok harness, the store after a SIGKILL whose last write a crash cut in the middle of a row,
//! the rows of many devices that write at once, a turn whose server dies at each of its moments,
//! and turns whose commands kill each server that runs them.
const std = @import("std");

const assert = std.debug.assert;

pub const Paths = struct {
    /// The base URL of a mock provider whose first eleven replies kill the server, and then `Done.`.
    crashing: []const u8,
    /// A mock of xAI's API, whose only reply is `pong`.
    grok: []const u8,
    /// The mock provider's base URL, whose first reply is `pong`.
    provider: []const u8,
    /// A provider that answers every session with a cell of two commands and then with text.
    storm: []const u8,
    zeptos: []const u8,
};

/// Whether every check of `zeptos serve` holds. Prints the first that does not.
pub fn check(
    arena: std.mem.Allocator,
    init: struct { io: std.Io, environ: *const std.process.Environ.Map, paths: Paths },
) !bool {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    var tag: [4]u8 = undefined;
    io.random(&tag);
    const base = try arena.print("/tmp/zeptos-replay-serve-{x}", .{&tag});
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    try cwd.createDirPath(io, work);
    defer cwd.deleteTree(io, base) catch {};
    var env = try init.environ.clone(arena);
    _ = env.swapRemove("ZEPTOS_SERVE_TOKEN");
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", init.paths.provider);
    try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-replay");
    const run: Run = .{
        .io = io,
        .arena = arena,
        .env = &env,
        .zeptos = try cwd.realPathFileAlloc(io, init.paths.zeptos, arena),
        .home = try std.fs.path.join(arena, &.{ base, "home" }),
        .work = work,
    };
    turn(&run) catch |err| {
        std.debug.print("  zeptos serve: {t}\n", .{err});
        return false;
    };
    try env.put("ZEPTOS_XAI_BASE_URL", init.paths.grok);
    try env.put("ZEPTOS_XAI_API_KEY", "xai-replay");
    var grok = run;
    grok.home = try std.fs.path.join(arena, &.{ base, "home-grok" });
    grok.harness = "grok";
    grok.model = "grok-4.7";
    grok.orchestration = "direct";
    answers(&grok) catch |err| {
        std.debug.print("  zeptos serve --harness grok: {t}\n", .{err});
        return false;
    };
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", init.paths.storm);
    storm(&run) catch |err| {
        std.debug.print("  zeptos serve through crashes: {t}\n", .{err});
        return false;
    };
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", init.paths.crashing);
    const crashing: Run = .{
        .io = io,
        .arena = arena,
        .env = &env,
        .zeptos = run.zeptos,
        .home = try std.fs.path.join(arena, &.{ base, "home-crashing" }),
        .work = work,
        .orchestration = "direct",
    };
    crashLoop(&crashing) catch |err| {
        std.debug.print("  zeptos serve in a crash loop: {t}\n", .{err});
        return false;
    };
    return true;
}

const token = "t0ken";
const log_path = "/v1/sessions/s1/read?scope=log/s1&from=0&limit=256";

const Run = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    zeptos: []const u8,
    home: []const u8,
    work: []const u8,
    harness: []const u8 = "claude",
    model: []const u8 = "custom-claude",
    /// How the model calls tools.
    orchestration: []const u8 = "code-mode",

    /// Runs `zeptos serve` with `args`, which must be refused with `code` and `message`.
    fn refused(
        run: *const Run,
        args: []const []const u8,
        want: struct { code: u8, message: []const u8 },
    ) !void {
        const argv = try std.mem.concat(run.arena, []const u8, &.{
            &.{ run.zeptos, "serve", "--home", run.home }, args,
        });
        const got = try std.process.run(run.arena, run.io, .{
            .argv = argv,
            .environ_map = run.env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
        });
        const coded = got.term == .exited and got.term.exited == want.code;
        if (coded and got.stdout.len == 0 and
            std.mem.indexOf(u8, got.stderr, want.message) != null) return;
        std.debug.print("  {any}: {s}{s}\n", .{ got.term, got.stdout, got.stderr });
        return error.NotRefused;
    }
};

/// One `zeptos serve` process on a free port.
const Server = struct {
    child: std.process.Child,
    port: u16,

    fn start(run: *const Run) !Server {
        var child = try std.process.spawn(run.io, .{
            .argv = &.{
                run.zeptos,        "serve",           "--listen",  "127.0.0.1:0", "--token", token,
                "-m",              run.model,         "--home",    run.home,      "-C",      run.work,
                "--orchestration", run.orchestration, "--harness", run.harness,
            },
            .environ_map = run.env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .inherit,
        });
        errdefer child.kill(run.io);
        var buffer: [64]u8 = undefined;
        var reader = child.stdout.?.reader(run.io, &buffer);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        const Port = struct { port: u16 };
        const said = try std.json.parseFromSliceLeaky(Port, run.arena, line, .{});
        assert(said.port > 0);
        return .{ .child = child, .port = said.port };
    }

    /// Ends the process without a chance to clean up.
    fn crash(s: *Server, io: std.Io) !void {
        try std.posix.kill(s.child.id.?, .KILL);
        _ = try s.child.wait(io);
    }

    /// Waits for a command of the server's turn to kill it, up to 20 seconds.
    fn dies(s: *Server, io: std.Io) !void {
        var limit = try io.concurrent(stopLate, .{ io, s.child.id.? });
        defer limit.cancel(io);
        const ended = try s.child.wait(io);
        if (ended != .signal or ended.signal != .KILL) return error.ServerLives;
    }

    fn stopLate(io: std.Io, id: std.process.Child.Id) void {
        io.sleep(.fromSeconds(20), .awake) catch return;
        std.posix.kill(id, .TERM) catch {};
    }

    const Answer = struct { status: std.http.Status, body: []const u8 };

    fn ask(
        s: *const Server,
        run: *const Run,
        request: struct { path: []const u8, body: ?[]const u8 = null, token: []const u8 = token },
    ) !Answer {
        var client: std.http.Client = .{ .allocator = run.arena, .io = run.io };
        defer client.deinit();
        var body: std.Io.Writer.Allocating = .init(run.arena);
        const result = try client.fetch(.{
            .location = .{
                .url = try run.arena.print("http://127.0.0.1:{d}{s}", .{ s.port, request.path }),
            },
            .payload = request.body,
            .extra_headers = &.{.{
                .name = "authorization",
                .value = try run.arena.print("Bearer {s}", .{request.token}),
            }},
            .response_writer = &body.writer,
        });
        return .{ .status = result.status, .body = body.written() };
    }

    /// The log of session `s1` once it holds `text`, within 20 seconds.
    fn logWith(s: *const Server, run: *const Run, text: []const u8) ![]const u8 {
        for (0..1000) |_| {
            const got = try s.ask(run, .{ .path = log_path });
            if (got.status != .ok) return error.ReadRefused;
            if (std.mem.indexOf(u8, got.body, text) != null) return got.body;
            try run.io.sleep(.fromMilliseconds(20), .awake);
        }
        return error.TimedOut;
    }
};

fn turn(run: *const Run) !void {
    const loopback = "is not a loopback IP:PORT";
    try run.refused(&.{ "--listen", "127.0.0.1:0" }, .{ .code = 1, .message = "--token" });
    try run.refused(
        &.{ "--listen", "10.0.0.1:0", "--token", token },
        .{ .code = 1, .message = loopback },
    );
    try run.refused(
        &.{ "--listen", "127.0.0.1:0", "--token", token, "--harness", "codex" },
        .{ .code = 1, .message = "needs --model" },
    );
    try run.refused(
        &.{ "--listen", "127.0.0.1:0", "--token", token, "--max-connections", "4000000000" },
        .{ .code = 1, .message = "open files, too few for --max-connections 4000000000" },
    );

    var server = try Server.start(run);
    errdefer server.child.kill(run.io);
    try run.refused(
        &.{ "--listen", "127.0.0.1:0", "--token", token },
        .{ .code = 1, .message = "another zeptos serve uses" },
    );
    const denied = try server.ask(run, .{ .path = log_path, .token = "other" });
    if (denied.status != .unauthorized) return error.Admitted;
    const sent = try server.ask(run, .{
        .path = "/v1/sessions/s1/send",
        .body = "{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}",
    });
    if (sent.status != .ok) return error.SendRefused;
    _ = try server.logWith(run, "run.completed");

    // Rows that nobody claims, so the log cannot change between the two reads below.
    const row = "{\"path\":\"/x\"}";
    try appendApp(&server, run, .{ .expected = 0, .row = row });
    const before = try server.ask(run, .{ .path = app_path });
    const log = try server.ask(run, .{ .path = log_path });
    try server.crash(run.io);
    // The rows of the empty namespace, which the server's store names `%`.
    try tear(run, "app%2F%25%2Fnotes.jsonl");
    try tear(run, "log%2F%25%2Fs1.jsonl");

    server = try Server.start(run);
    const after = try server.ask(run, .{ .path = app_path });
    if (!std.mem.eql(u8, before.body, after.body)) return error.RowsChanged;
    const log_after = try server.ask(run, .{ .path = log_path });
    if (!std.mem.eql(u8, log.body, log_after.body)) return error.LogChanged;
    // The next row replaces the cut ones, and a third start reads both. It ends where the first
    // cut line did, so a store that kept what follows would read an empty row.
    try appendApp(&server, run, .{ .expected = 1, .row = "abc" });
    try server.crash(run.io);
    server = try Server.start(run);
    const both = try server.ask(run, .{ .path = app_path });
    if (std.mem.indexOf(u8, both.body, "/x") == null) return error.RowLost;
    if (std.mem.indexOf(u8, both.body, "\"abc\"]") == null) return error.RowLost;
    try race(run, &server);
    try server.crash(run.io);
}

/// Starts a server whose brain answers `ping` with `pong` on `run`'s harness.
fn answers(run: *const Run) !void {
    var server = try Server.start(run);
    defer server.child.kill(run.io);
    const sent = try server.ask(run, .{
        .path = "/v1/sessions/s1/send",
        .body = "{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}",
    });
    if (sent.status != .ok) return error.SendRefused;
    const log = try server.logWith(run, "run.completed");
    if (std.mem.indexOf(u8, log, "pong") == null) return error.NoReply;
    // 1,200 input tokens at $2 and 40 output tokens at $6 a million, by the price of `xai`, which
    // another provider at the same URL does not list.
    if (std.mem.indexOf(u8, log, "cost_usd\\\":0.00264") == null) return error.NoCost;
}

/// The delays before a crash, each longer than the last, until a turn ends before its first crash.
const max_storms = 64;
const storm_step_ms = 25;

/// Kills the server ever later in a turn, and once more as long after its restart. The device
/// repeats its prompt under one request id, as a device does whose connection broke. The turn must
/// end once, each command of its cell must run at most once, and the log must keep each row that a
/// stream sent.
fn storm(whole: *const Run) !void {
    const counted = try std.fs.path.join(whole.arena, &.{ whole.work, "runs" });
    var cuts: u32 = 0;
    for (0..max_storms) |i| {
        // A server also recalls every session that its store left open.
        var own = whole.*;
        own.home = try own.arena.print("{s}-{d}", .{ whole.home, i });
        const run = &own;
        std.Io.Dir.cwd().deleteFile(run.io, counted) catch |err| if (err != error.FileNotFound)
            return err;
        const id = try run.arena.print("storm{d}", .{i});
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        var stream: Run = run.*;
        // Only the reader uses this arena, since an arena serves one thread.
        stream.arena = arena.allocator();
        var sent: std.ArrayList([]const u8) = .empty;
        var ended = false;
        for (0..2) |life| {
            var server = try Server.start(run);
            var reader = try run.io.concurrent(follow, .{ &server, &stream, id, &sent });
            var prompt = try run.io.concurrent(send, .{ &server, run, id });
            try run.io.sleep(.fromMilliseconds(@intCast(i * storm_step_ms)), .awake);
            const log = try contents(run, id);
            if (life == 0) ended = std.mem.indexOf(u8, log, "run.completed") != null;
            try server.crash(run.io);
            // The crash may have cut the prompt, and the next start repeats it. The stream always
            // ends with the crash, so any error is a row that it skipped or garbled.
            prompt.await(run.io) catch {};
            try reader.await(run.io);
        }
        var server = try Server.start(run);
        defer server.crash(run.io) catch {};
        try send(&server, run, id);
        const log = try finished(&server, run, id);
        const file = std.Io.Dir.cwd().readFileAlloc(run.io, counted, run.arena, .limited(4096));
        const ran = file catch |err| if (err == error.FileNotFound) "" else return err;
        const one = std.mem.count(u8, ran, "one");
        const two = std.mem.count(u8, ran, "two");
        if (one > 1 or two > 1) return error.RanTwice;
        cuts += @intFromBool(one == 1 and two == 0);
        for (sent.items, 0..) |row, at| {
            if (at >= log.len or !std.mem.eql(u8, row, log[at])) return error.StreamedRowLost;
        }
        if (!ended) continue;
        // The first crash came after the whole turn, and an earlier one between its two commands.
        if (one != 1 or two != 1 or cuts == 0) return error.CommandLost;
        return;
    }
    return error.NeverEnded;
}

const Page = struct { more: bool = false, from: u32 = 0, rows: []const []const u8 };

/// Adds the rows of `id`'s log that a stream sends to `sent` until the server dies.
fn follow(
    server: *const Server,
    run: *const Run,
    id: []const u8,
    sent: *std.ArrayList([]const u8),
) !void {
    const path = "/v1/sessions/{s}/follow?scope=log/{s}&from={d}";
    const url = "http://127.0.0.1:{d}" ++ path;
    var client: std.http.Client = .{ .allocator = run.arena, .io = run.io };
    defer client.deinit();
    var body: std.Io.Writer.Allocating = .init(run.arena);
    const over = client.fetch(.{
        .location = .{ .url = try run.arena.print(url, .{ server.port, id, id, sent.items.len }) },
        .extra_headers = &.{.{ .name = "authorization", .value = "Bearer " ++ token }},
        .response_writer = &body.writer,
    });
    // Nobody closes the stream but the crash.
    if (over) |_| return error.FollowRefused else |_| {}

    var rest: []const u8 = body.written();
    while (std.mem.indexOf(u8, rest, "\n\n")) |end| : (rest = rest[end + 2 ..]) {
        if (!std.mem.startsWith(u8, rest, "data: ")) continue;
        const text = rest["data: ".len..end];
        const page = try std.json.parseFromSliceLeaky(Page, run.arena, text, .{});
        if (page.from != sent.items.len) return error.StreamSkipped;
        try sent.appendSlice(run.arena, page.rows);
    }
}

/// Queues the prompt of `id` past the inbox's rows, under one request id each time, as a device
/// does that found no answer to its last message.
fn send(server: *const Server, whole: *const Run, id: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var run = whole.*;
    run.arena = arena.allocator();
    const inbox = try run.arena.print("/v1/sessions/{s}/read?scope=inbox/{s}", .{ id, id });
    const read = try server.ask(&run, .{ .path = inbox });
    const page = try std.json.parseFromSliceLeaky(Page, run.arena, read.body, .{});
    const from = page.rows.len;
    const got = try server.ask(&run, .{
        .path = try run.arena.print("/v1/sessions/{s}/send?from={d}", .{ id, from }),
        .body = "{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}",
    });
    if (got.status != .ok) return error.SendRefused;
}

/// The bytes of `id`'s log in the server's store, or none before its first row.
fn contents(run: *const Run, id: []const u8) ![]const u8 {
    const name = try run.arena.print("log%2F%25%2F{s}.jsonl", .{id});
    const path = try std.fs.path.join(run.arena, &.{ run.home, "store", name });
    const all = std.Io.Dir.cwd().readFileAlloc(run.io, path, run.arena, .limited(1 << 20));
    return all catch |err| if (err == error.FileNotFound) "" else err;
}

/// The rows of `id`'s log once its turn ended, within 20 seconds. The turn may end only once.
fn finished(server: *const Server, run: *const Run, id: []const u8) ![]const []const u8 {
    const path = try run.arena.print("/v1/sessions/{s}/read?scope=log/{s}", .{ id, id });
    for (0..1000) |_| {
        const got = try server.ask(run, .{ .path = path });
        const page = try std.json.parseFromSliceLeaky(Page, run.arena, got.body, .{});
        if (page.more) return error.LogTooLong;
        var ends: u32 = 0;
        for (page.rows) |row| {
            ends += @intFromBool(std.mem.indexOf(u8, row, "run.completed") != null);
        }
        if (ends > 1) return error.EndedTwice;
        if (ends == 1) return page.rows;
        try run.io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.TimedOut;
}

/// The first turn's command kills six servers, and the seventh ends the turn without a model call.
/// The turn queued behind it starts a count of its own: it kills five servers and then completes.
/// A turn queued behind an end whose lease row a crash kept from its next write runs too.
fn crashLoop(run: *const Run) !void {
    var server = try Server.start(run);
    try queue(&server, run, "r1");
    try queue(&server, run, "r2");
    for (0..6 + 5) |_| {
        try server.dies(run.io);
        server = try Server.start(run);
    }
    errdefer server.child.kill(run.io);
    try endsOnce(&server, run, .{ .id = "r1", .type = "run.failed", .code = "crashes" });
    try endsOnce(&server, run, .{ .id = "r2", .type = "run.completed" });

    try server.crash(run.io);
    // The lease row of a sixth holder that ended the turn and stopped before it wrote the row again.
    const row = "{\"lease\":\"gone\",\"until\":1,\"crashes\":6,\"open\":[]}";
    try append(run, "inbox%2F%25%2Fs1.jsonl", try run.arena.print(
        "{f}\n",
        .{std.json.fmt(row, .{})},
    ));
    server = try Server.start(run);
    try queue(&server, run, "r3");
    try endsOnce(&server, run, .{ .id = "r3", .type = "run.completed" });
    try server.crash(run.io);
}

/// Queues a prompt of session `s1` under request `id`.
fn queue(server: *const Server, run: *const Run, id: []const u8) !void {
    const sent = try server.ask(run, .{
        .path = "/v1/sessions/s1/send",
        .body = try run.arena.print(
            "{{\"type\":\"send\",\"request_id\":\"{s}\",\"text\":\"go on\"}}",
            .{id},
        ),
    });
    if (sent.status != .ok) return error.SendRefused;
}

const End = struct { id: []const u8, type: []const u8, code: ?[]const u8 = null };

/// Waits up to 20 seconds for the end of request `want.id`, which must be `want` and the only one.
fn endsOnce(server: *const Server, run: *const Run, want: End) !void {
    const Row = struct {
        request_id: ?[]const u8 = null,
        type: []const u8 = "",
        payload: struct { @"error": ?struct { code: ?[]const u8 = null } = null } = .{},
    };
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    for (0..1000) |_| {
        const got = try server.ask(run, .{ .path = log_path });
        const page = try std.json.parseFromSliceLeaky(Page, run.arena, got.body, .{});
        if (page.more) return error.LogTooLong;
        var ends: u32 = 0;
        for (page.rows) |text| {
            const row = try std.json.parseFromSliceLeaky(Row, run.arena, text, options);
            if (!std.mem.eql(u8, row.request_id orelse "", want.id)) continue;
            const failed = std.mem.eql(u8, row.type, "run.failed");
            if (!failed and !std.mem.eql(u8, row.type, "run.completed")) continue;
            ends += 1;
            if (!std.mem.eql(u8, row.type, want.type)) return error.WrongEnd;
            const code = if (row.payload.@"error") |e| e.code orelse "" else "";
            if (!std.mem.eql(u8, code, want.code orelse "")) return error.WrongCode;
        }
        if (ends > 1) return error.EndedTwice;
        if (ends == 1) return;
        try run.io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.TimedOut;
}

const writers = 8;
const rounds = 16;
/// Ends each row, so an append takes long enough for another to meet it halfway.
const padding: [32 << 10]u8 = @splat('.');

/// Lets every writer append to a scope of its own and to one that all share, then crashes the
/// server and reads what each writer was told had landed. `server` is the one that runs at the end.
fn race(run: *const Run, server: *Server) !void {
    var won: [writers][rounds]bool = @splat(@splat(false));
    var tasks: [writers]std.Io.Future(@typeInfo(@TypeOf(write)).@"fn".return_type.?) = undefined;
    for (&tasks, &won, 0..) |*task, *wins, i|
        task.* = try run.io.concurrent(write, .{ server, run, @as(u32, @intCast(i)), wins });
    for (&tasks) |*task| try task.await(run.io);
    try server.crash(run.io);
    server.* = try Server.start(run);
    const got = try server.ask(run, .{ .path = "/v1/read?scope=app/shared" });
    const shared = try std.json.parseFromSliceLeaky(Page, run.arena, got.body, .{});
    if (shared.rows.len != rounds) return error.RowsChanged;
    for (0..rounds) |round| {
        var winner: ?usize = null;
        for (won, 0..) |wins, i| if (wins[round]) {
            // Two writers were told that their row holds this position.
            if (winner != null) return error.TwoWinners;
            winner = i;
        };
        const row = try run.arena.print("{d} {d}{s}", .{
            winner orelse return error.NoWinner,
            round,
            &padding,
        });
        if (!std.mem.eql(u8, shared.rows[round], row)) return error.RowsChanged;
    }
    for (0..writers) |i| {
        const path = try run.arena.print("/v1/read?scope=app/own{d}", .{i});
        const own = try server.ask(run, .{ .path = path });
        const page = try std.json.parseFromSliceLeaky(Page, run.arena, own.body, .{});
        if (page.rows.len != rounds) return error.RowsChanged;
    }
}

fn write(server: *const Server, whole: *const Run, i: u32, won: *[rounds]bool) !void {
    // The arena of the run serves one thread.
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var run = whole.*;
    run.arena = arena.allocator();
    const Body = struct { scope: []const u8, expected: u32, rows: []const []const u8 };
    const own = try run.arena.print("app/own{d}", .{i});
    for (won, 0..) |*wins, round| {
        const row = try run.arena.print("{d} {d}{s}", .{ i, round, &padding });
        for ([_][]const u8{ own, "app/shared" }) |scope| {
            const body: Body = .{ .scope = scope, .expected = @intCast(round), .rows = &.{row} };
            while (true) {
                const got = try server.ask(&run, .{
                    .path = "/v1/append",
                    .body = try std.json.Stringify.valueAlloc(run.arena, body, .{}),
                });
                const shared = scope.ptr != own.ptr;
                if (got.status == .no_content) {
                    if (shared) wins.* = true;
                    break;
                }
                if (got.status != .conflict or !shared) return error.AppendRefused;
                // The row before may still be on its way, and the one here may have landed.
                const path = try run.arena.print(
                    "/v1/read?scope=app/shared&from={d}&limit=1",
                    .{round},
                );
                const there = try server.ask(&run, .{ .path = path });
                if (std.mem.indexOf(u8, there.body, "\"rows\":[]") == null) break;
            }
        }
    }
}

const app_path = "/v1/read?scope=app/notes&from=0&limit=256";

fn appendApp(
    server: *const Server,
    run: *const Run,
    a: struct { expected: u32, row: []const u8 },
) !void {
    const Body = struct { scope: []const u8, expected: u32, rows: []const []const u8 };
    const body: Body = .{ .scope = "app/notes", .expected = a.expected, .rows = &.{a.row} };
    const got = try server.ask(run, .{
        .path = "/v1/append",
        .body = try std.json.Stringify.valueAlloc(run.arena, body, .{}),
    });
    if (got.status == .no_content) return;
    std.debug.print("  append: {t} {s}\n", .{ got.status, got.body });
    return error.AppendRefused;
}

/// Writes the start of an append of two rows past the end of a scope's file, as a crash in the
/// write leaves it: the first row whole, and the second cut.
fn tear(run: *const Run, name: []const u8) !void {
    try append(run, name, "\"cut\",\n\"{\\\"cut");
}

/// Appends `text` to the file `name` of the server's store.
fn append(run: *const Run, name: []const u8, text: []const u8) !void {
    const path = try std.fs.path.join(run.arena, &.{ run.home, "store", name });
    const file = try std.Io.Dir.cwd().openFile(run.io, path, .{ .mode = .write_only });
    defer file.close(run.io);
    try file.writePositionalAll(run.io, text, try file.length(run.io));
}
