//! Replay checks of `zeptos serve`: what it refuses with which exit code, a prompt that its brain
//! answers, the store after a SIGKILL whose last write a crash cut in the middle of a row, the
//! rows of many devices that write at once, and a turn whose command kills each server that runs it.
const std = @import("std");

const assert = std.debug.assert;

pub const Paths = struct {
    /// The base URL of a mock provider whose first six replies kill the server, and then `Done.`.
    crashing: []const u8,
    /// The mock provider's base URL, whose first reply is `pong`.
    provider: []const u8,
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
    try env.put("ZEPTOS_ANTHROPIC_BASE_URL", init.paths.crashing);
    const crashing: Run = .{
        .io = io,
        .arena = arena,
        .env = &env,
        .zeptos = run.zeptos,
        .home = try std.fs.path.join(arena, &.{ base, "home-crashing" }),
        .work = work,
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
                run.zeptos,        "serve",         "--listen", "127.0.0.1:0", "--token", token,
                "-m",              "custom-claude", "--home",   run.home,      "-C",      run.work,
                "--orchestration", "direct",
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
    server = try race(run, server);
    try server.crash(run.io);
}

/// A turn whose command kills its server runs again on the next five servers. The seventh leaves
/// it alone, until the session's next message.
fn crashLoop(run: *const Run) !void {
    var server = try Server.start(run);
    const send = "/v1/sessions/s1/send";
    const first = "{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"stop\"}";
    const sent = try server.ask(run, .{ .path = send, .body = first });
    if (sent.status != .ok) return error.SendRefused;
    for (0..6) |_| {
        errdefer server.child.kill(run.io);
        const ended = try server.child.wait(run.io);
        if (ended != .signal) return error.ServerLives;
        server = try Server.start(run);
    }
    defer server.child.kill(run.io);
    // The mock's next reply ends the turn, so a seventh start would show within this time.
    try run.io.sleep(.fromMilliseconds(1500), .awake);
    const left = try server.ask(run, .{ .path = log_path });
    if (std.mem.indexOf(u8, left.body, "run.completed") != null) return error.StartedAgain;

    const next = "{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"go on\"}";
    const again = try server.ask(run, .{ .path = send, .body = next });
    if (again.status != .ok) return error.SendRefused;
    _ = try server.logWith(run, "run.completed");
}

const writers = 8;
const rounds = 16;
/// Ends each row, so an append takes long enough for another to meet it halfway.
const padding: [32 << 10]u8 = @splat('.');

/// Lets every writer append to a scope of its own and to one that all share, then crashes the
/// server and reads what each writer was told had landed.
fn race(run: *const Run, first: Server) !Server {
    var server = first;
    var won: [writers][rounds]bool = @splat(@splat(false));
    var tasks: [writers]std.Io.Future(@typeInfo(@TypeOf(write)).@"fn".return_type.?) = undefined;
    for (&tasks, &won, 0..) |*task, *wins, i|
        task.* = try run.io.concurrent(write, .{ &server, run, @as(u32, @intCast(i)), wins });
    for (&tasks) |*task| try task.await(run.io);
    try server.crash(run.io);
    server = try Server.start(run);
    errdefer server.child.kill(run.io);
    const Page = struct { more: bool, rows: []const []const u8 };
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
    return server;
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
    const path = try std.fs.path.join(run.arena, &.{ run.home, "store", name });
    const file = try std.Io.Dir.cwd().openFile(run.io, path, .{ .mode = .write_only });
    defer file.close(run.io);
    try file.writePositionalAll(run.io, "\"cut\",\n\"{\\\"cut", try file.length(run.io));
}
