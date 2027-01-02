//! The Zig SDK through its public module, against `zeptos-mock` replaying the recorded
//! exchanges in `tests/fixtures/anthropic`, the cases the TypeScript package's suites run
//! (`bindings/ts/src/Session.test.ts` and `plugins/tool.test.ts`). The workspace plugin runs
//! here for a background Bash command, on the scripted `tests/fixtures/zeptos/bash-moved.json`,
//! and for a steer during a tool round on `tests/fixtures/zeptos/bash-echo.json`, and for a
//! batch of Bash calls and a cancel during one on `tests/fixtures/zeptos/bash-parallel.json`
//! and `bash-parallel-order.json`. The retry of a model call runs on
//! `anthropic/server-error.json`, with its real 585 ms wait, and a compaction on
//! `tests/fixtures/zeptos/compact-auto.json`, and the agent tree on
//! `tests/fixtures/zeptos/agents-spawn.json`.
const builtin = @import("builtin");
const std = @import("std");
const dialer = @import("host").dialer;
const login = @import("host").login;
const midnight = @import("midnight");
const zeptos = @import("zeptos");
const options = @import("options");
const sqlite3 = @import("zeptos-sqlite3");

const testing = std.testing;
const io = testing.io;

/// A running `zeptos-mock`. It refuses a request that breaks the provider contract, and `stop`
/// fails the test when it did.
const Mock = struct {
    child: std.process.Child,
    url_buffer: [64]u8,
    url_len: u32,

    fn start(fixture: []const u8, record: ?[]const u8) !Mock {
        return startIn("replay", fixture, record);
    }

    /// `mode` is `replay`, which answers in file order, or `script`, which routes a fixture's
    /// exchanges by body (`tools/mock/README.md`).
    fn startIn(mode: []const u8, fixture: []const u8, record: ?[]const u8) !Mock {
        return startWith(mode, fixture, record, false);
    }

    /// `zeptos-mock script --lenient` answering a live Claude Code, whose own requests do not follow
    /// the engine's request contract.
    fn startLive(fixture: []const u8) !Mock {
        return startFlags("script", fixture, null, false, true);
    }

    /// With `issuer`, the mock also takes only the newest access token, `access-1` at first.
    fn startWith(mode: []const u8, fixture: []const u8, record: ?[]const u8, issuer: bool) !Mock {
        return startFlags(mode, fixture, record, issuer, false);
    }

    fn startFlags(
        mode: []const u8,
        fixture: []const u8,
        record: ?[]const u8,
        issuer: bool,
        lenient: bool,
    ) !Mock {
        const path = try std.fs.path.join(testing.allocator, &.{ options.fixtures, fixture });
        defer testing.allocator.free(path);
        var argv_buffer: [7][]const u8 = undefined;
        var argv: std.ArrayList([]const u8) = .initBuffer(&argv_buffer);
        argv.appendSliceAssumeCapacity(&.{ options.zeptos_mock, mode, path });
        if (record) |dir| argv.appendSliceAssumeCapacity(&.{ "--record", dir });
        if (issuer) argv.appendAssumeCapacity("--issuer");
        if (lenient) argv.appendAssumeCapacity("--lenient");
        std.debug.assert(argv.items.len >= 3);
        std.debug.assert(argv.items.len <= argv_buffer.len);
        var mock: Mock = .{
            .child = try std.process.spawn(
                io,
                .{ .argv = argv.items, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe },
            ),
            .url_buffer = undefined,
            .url_len = 0,
        };
        var buffer: [64]u8 = undefined;
        var reader = mock.child.stdout.?.reader(io, &buffer);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        const port = std.mem.trimEnd(u8, line["{\"port\":".len..], "}");
        // The URL fits `url_buffer`, 64 bytes, or `bufPrint` fails.
        mock.url_len = @intCast((try std.fmt.bufPrint(
            &mock.url_buffer,
            "http://127.0.0.1:{s}",
            .{port},
        )).len);
        std.debug.assert(mock.url_len > "http://127.0.0.1:".len);
        return mock;
    }

    fn url(self: *const Mock) []const u8 {
        std.debug.assert(self.url_len > 0);
        std.debug.assert(self.url_len <= self.url_buffer.len);
        return self.url_buffer[0..self.url_len];
    }

    /// Closes the mock's stdin, which ends it, and checks it refused nothing.
    fn stop(self: *Mock) !void {
        // A mock stops once, and its stdin pipe ends it.
        std.debug.assert(self.child.stdin != null);
        self.child.stdin.?.close(io);
        self.child.stdin = null;
        var buffer: [4096]u8 = undefined;
        var reader = self.child.stderr.?.reader(io, &buffer);
        const log = try reader.interface.allocRemaining(testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(log);
        _ = try self.child.wait(io);
        // `zeptos-mock` logs each refused request as `zeptos-mock: request <n>: <reason>`.
        if (std.mem.indexOf(u8, log, "zeptos-mock: request ") != null) {
            std.debug.print("{s}", .{log});
            return error.MockRefusedRequest;
        }
    }
};

/// The body of the `index`th request the mock recorded in `dir`, parsed.
fn recorded(arena: std.mem.Allocator, dir: []const u8, index: u32) !std.json.Value {
    std.debug.assert(dir.len > 0);
    const path = try arena.print("{s}/req-{d}.json", .{ dir, index });
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 22));
    const entry = try std.json.parseFromSliceLeaky(
        struct { body: []const u8 },
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    );
    return std.json.parseFromSliceLeaky(std.json.Value, arena, entry.body, .{});
}

test "a session streams a turn's events and answers with its last message" {
    var mock: Mock = try .start("anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(
        testing.allocator,
        io,
        .{
            .providers = &.{
                zeptos.providers.anthropic(.{ .api_key = "sk-test", .base_url = mock.url() }),
            },
        },
    );
    defer client.deinit();
    const session = try client.session(.{ .model = "claude-opus-5-5" });
    defer session.deinit();

    const request = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    try testing.expectEqualStrings("r1", request.id);
    try testing.expectEqual(.running, request.status);
    // The same id returns the same request.
    try testing.expectEqualStrings(
        "r1",
        (try session.send(.{ .prompt = "ping", .request_id = "r1" })).id,
    );

    var kinds: std.ArrayList(std.meta.Tag(zeptos.event.Payload)) = .empty;
    defer kinds.deinit(testing.allocator);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    var seq: u64 = 0;
    while (try session.next()) |event| {
        try testing.expectEqualStrings("r1", event.request_id);
        try testing.expectEqual(seq, event.seq);
        seq += 1;
        const kind = std.meta.activeTag(event.payload);
        if (kinds.items.len == 0 or kinds.items[kinds.items.len - 1] != kind) try kinds.append(
            testing.allocator,
            kind,
        );
        if (event.payload == .assistant_delta) try text.appendSlice(
            testing.allocator,
            event.payload.assistant_delta.text,
        );
    }
    try testing.expectEqualSlices(
        std.meta.Tag(zeptos.event.Payload),
        &.{ .input_accepted, .run_started, .assistant_delta, .assistant_message, .run_completed },
        kinds.items,
    );
    // The fixture's two text deltas.
    try testing.expectEqualStrings("Hello from zeptos.", text.items);

    const finished = try session.wait("r1");
    try testing.expectEqual(.completed, finished.status);
    try testing.expectEqualStrings("Hello from zeptos.", finished.result.?.ok.message);
    try testing.expectEqualStrings("claude-opus-5-5", finished.result.?.ok.model);
    try testing.expectEqual(null, session.get("r2"));
    try testing.expectError(error.RequestNotFound, session.wait("r2"));

    session.close();
    try testing.expectError(error.Closed, session.send(.{ .prompt = "ping" }));
    try testing.expectEqual(.completed, session.get("r1").?.status);
}

test "a session runs 64 turns in a row, each request buffer sized to its history" {
    var mock: Mock = try .startIn("script", "anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(
        testing.allocator,
        io,
        .{
            .providers = &.{
                zeptos.providers.anthropic(.{ .api_key = "sk-test", .base_url = mock.url() }),
            },
        },
    );
    defer client.deinit();
    const session = try client.session(.{ .model = "claude-opus-5-5" });
    defer session.deinit();

    // A request buffer that kept half again of the last one's capacity reached 2^32 bytes
    // within about 30 turns, past the u32 hint the engine keeps, and 2 GiB of wasm memory in
    // TypeScript by turn 25.
    var id_buffer: [8]u8 = undefined;
    for (0..64) |turn| {
        const id = try std.fmt.bufPrint(&id_buffer, "r{d}", .{turn});
        _ = try session.send(.{ .prompt = "ping", .request_id = id });
        while (try session.next()) |_| {}
        const finished = try session.wait(id);
        try testing.expectEqual(.completed, finished.status);
    }
}

test "an openai session runs the codex harness and sends its key as a bearer token" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var mock: Mock = try .start("zeptos/codex-ping.json", record);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(
        testing.allocator,
        io,
        .{
            .providers = &.{
                zeptos.providers.openai(.{ .api_key = "sk-test", .base_url = mock.url() }),
            },
        },
    );
    defer client.deinit();
    const session = try client.session(.{ .model = "custom-gpt", .harness = .codex });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    const finished = try session.wait("r1");
    try testing.expectEqual(.completed, finished.status);
    try testing.expectEqualStrings("pong", finished.result.?.ok.message);
    // `tests/golden/codex-direct-ping`: Codex CLI's path and its turn metadata's model.
    const text = try std.Io.Dir.cwd().readFileAlloc(
        io,
        try std.fs.path.join(arena, &.{ record, "req-0.json" }),
        arena,
        .limited(1 << 22),
    );
    const entry = try std.json.parseFromSliceLeaky(
        struct { path: []const u8, headers: std.json.Value },
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    );
    try testing.expectEqualStrings("/responses", entry.path);
    try testing.expectEqualStrings(
        "<redacted>",
        entry.headers.object.get("authorization").?.string,
    );
}

test "with plan, sessions run on the saved Claude and ChatGPT logins, shaped for them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "claude");
    try tmp.dir.createDirPath(io, "chatgpt");
    const home = try tmp.dir.realPathFileAlloc(io, "home", arena);
    // A login record, with the token the issuer takes first.
    try tmp.dir.writeFile(
        io,
        .{
            .sub_path = "home/claude.json",
            .data = "{\"version\":1,\"access_token\":\"access-1\",\"refresh_token\":\"refresh-1" ++
                "\",\"expires_at_ms\":9999999999999,\"account_id\":null}",
        },
    );
    try tmp.dir.writeFile(
        io,
        .{
            .sub_path = "home/chatgpt.json",
            .data = "{\"version\":1,\"access_token\":\"access-1\",\"refresh_token\":\"refresh-1" ++
                "\",\"expires_at_ms\":9999999999999,\"account_id\":\"acct-1\"}",
        },
    );
    const Entry = struct { path: []const u8, headers: std.json.ArrayHashMap(
        []const u8,
    ), body: []const u8 };
    {
        const record = try tmp.dir.realPathFileAlloc(io, "claude", arena);
        var mock: Mock = try .startWith("replay", "anthropic/hello.json", record, true);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(
            testing.allocator,
            io,
            .{
                .providers = &.{
                    zeptos.providers.anthropic(
                        .{ .base_url = mock.url(), .plan = .{ .home = home } },
                    ),
                },
            },
        );
        defer client.deinit();
        const session = try client.session(.{});
        defer session.deinit();
        _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
        const finished = try session.wait("r1");
        try testing.expectEqualStrings("Hello from zeptos.", finished.result.?.ok.message);
        const text = try std.Io.Dir.cwd().readFileAlloc(
            io,
            try std.fs.path.join(arena, &.{ record, "req-0.json" }),
            arena,
            .limited(1 << 22),
        );
        const entry = try std.json.parseFromSliceLeaky(
            Entry,
            arena,
            text,
            .{ .ignore_unknown_fields = true },
        );
        // A bearer token and no key, and Claude Code's OAuth beta and subscription metadata
        // (`tests/golden/claude-subscription-bash`).
        try testing.expectEqualStrings("<redacted>", entry.headers.map.get("authorization").?);
        try testing.expectEqual(null, entry.headers.map.get("x-api-key"));
        try testing.expect(
            std.mem.indexOf(
                u8,
                entry.headers.map.get("anthropic-beta").?,
                "oauth-2025-04-20",
            ) != null,
        );
        try testing.expect(
            std.mem.indexOf(
                u8,
                entry.body,
                "\"metadata\":{\"user_id\":\"{\\\"device_id\\\"",
            ) != null,
        );
    }
    {
        const record = try tmp.dir.realPathFileAlloc(io, "chatgpt", arena);
        var mock: Mock = try .startWith("script", "zeptos/codex-ping.json", record, true);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        const base_url = try arena.print("{s}/backend-api/codex", .{mock.url()});
        var client: zeptos.Client = try .init(
            testing.allocator,
            io,
            .{
                .providers = &.{
                    zeptos.providers.openai(
                        .{ .base_url = base_url, .plan = .{ .home = home } },
                    ),
                },
            },
        );
        defer client.deinit();
        const session = try client.session(.{ .model = "custom-gpt", .harness = .codex });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
        const finished = try session.wait("r1");
        try testing.expectEqualStrings("pong", finished.result.?.ok.message);
        const text = try std.Io.Dir.cwd().readFileAlloc(
            io,
            try std.fs.path.join(arena, &.{ record, "req-0.json" }),
            arena,
            .limited(1 << 22),
        );
        const entry = try std.json.parseFromSliceLeaky(
            Entry,
            arena,
            text,
            .{ .ignore_unknown_fields = true },
        );
        // `tests/golden/codex-chatgpt-ping`: ChatGPT's path, the account, and a zstd body.
        try testing.expectEqualStrings("/backend-api/codex/responses", entry.path);
        try testing.expectEqualStrings("acct-1", entry.headers.map.get("chatgpt-account-id").?);
        try testing.expectEqualStrings("zstd", entry.headers.map.get("content-encoding").?);
    }
    // A plan names a directory with no login.
    var client: zeptos.Client = try .init(
        testing.allocator,
        io,
        .{
            .providers = &.{
                zeptos.providers.anthropic(
                    .{ .plan = .{ .home = try tmp.dir.realPathFileAlloc(io, "claude", arena) } },
                ),
            },
        },
    );
    defer client.deinit();
    try testing.expectError(error.NoLogin, client.session(.{}));
}

test "a turn on a Claude subscription goes on after a turn_end listener continues it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "record");
    const home = try tmp.dir.realPathFileAlloc(io, "home", arena);
    const record = try tmp.dir.realPathFileAlloc(io, "record", arena);
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/claude.json",
        .data = "{\"version\":1,\"access_token\":\"access-1\",\"refresh_token\":\"refresh-1\"," ++
            "\"expires_at_ms\":9999999999999}",
    });
    {
        var mock: Mock = try .startWith("replay", "anthropic/two-turns.json", record, true);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{
                zeptos.providers.anthropic(.{ .base_url = mock.url(), .plan = .{ .home = home } }),
            },
        });
        defer client.deinit();
        var end: Leaving(.turn_end) = .{ .client = &client, .answer = .{ .@"continue" = "Go on." } };
        try client.on(.turn_end, .{ .ctx = &end, .run = Leaving(.turn_end).run });
        const session = try client.session(.{});
        defer session.deinit();
        _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
        const finished = try session.wait("r1");
        try testing.expectEqualStrings("Hello again.", finished.result.?.ok.message);
    }
    // The listener's reason is a message of plain text, which holds no block to cache.
    const text = try std.Io.Dir.cwd().readFileAlloc(
        io,
        try std.fs.path.join(arena, &.{ record, "req-1.json" }),
        arena,
        .limited(1 << 22),
    );
    const Entry = struct { body: []const u8 };
    const ignore: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const entry = try std.json.parseFromSliceLeaky(Entry, arena, text, ignore);
    const Body = struct { messages: []const struct { role: []const u8, content: std.json.Value } };
    const body = try std.json.parseFromSliceLeaky(Body, arena, entry.body, ignore);
    const last = body.messages[body.messages.len - 1];
    const reason = body.messages[body.messages.len - 2];
    try testing.expectEqualStrings("system", last.role);
    try testing.expect(std.mem.indexOf(u8, reason.content.string, "Go on.") != null);
    const block = last.content.array.items[last.content.array.items.len - 1];
    try testing.expect(block.object.get("cache_control") != null);
}

test "an openaiCompatible session runs the generic harness over Chat Completions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var mock: Mock = try .start("zeptos/generic-ping.json", record);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    const base_url = try arena.print("{s}/v1", .{mock.url()});
    var client: zeptos.Client = try .init(
        testing.allocator,
        io,
        .{
            .providers = &.{
                zeptos.providers.openaiCompatible(
                    .{ .api_key = "sk-test", .base_url = base_url },
                ),
            },
        },
    );
    defer client.deinit();
    const session = try client.session(.{ .model = "custom-chat", .harness = .generic });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    const finished = try session.wait("r1");
    try testing.expectEqual(.completed, finished.status);
    try testing.expectEqualStrings("pong", finished.result.?.ok.message);
    // The Chat Completions path under the base URL, and the key as a bearer token.
    const text = try std.Io.Dir.cwd().readFileAlloc(
        io,
        try std.fs.path.join(arena, &.{ record, "req-0.json" }),
        arena,
        .limited(1 << 22),
    );
    const entry = try std.json.parseFromSliceLeaky(
        struct { path: []const u8, headers: std.json.Value },
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    );
    try testing.expectEqualStrings("/v1/chat/completions", entry.path);
    try testing.expectEqualStrings(
        "<redacted>",
        entry.headers.object.get("authorization").?.string,
    );
}

test "another provider waits for the turn, and never reads the reasoning written for the first" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var first: Mock = try .start("zeptos/generic-reasoning.json", null);
    defer first.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var second: Mock = try .start("zeptos/generic-ping.json", record);
    defer second.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{ .providers = &.{
        zeptos.providers.openaiCompatible(.{ .id = "a", .base_url = first.url() }),
        zeptos.providers.openaiCompatible(.{ .id = "b", .base_url = second.url() }),
    } });
    defer client.deinit();
    const session = try client.session(.{ .model = "custom-chat", .harness = .generic });
    defer session.deinit();
    const b: zeptos.Session.SettingsOptions = .{
        .harness = .generic,
        .model = "custom-chat",
        .provider = "b",
    };
    const request = try session.send(.{ .prompt = "Weather in Paris?" });
    // The tool round still goes to `a`, so the switch is refused until the turn ends.
    while (try session.next()) |event| if (event.payload == .tool_call) break;
    try testing.expectError(error.Busy, session.settings(b));
    const sunny = try session.wait(request.id);
    try testing.expectEqualStrings("Sunny.", sunny.result.?.ok.message);

    try session.settings(b);
    const pong = try session.wait((try session.send(.{ .prompt = "ping" })).id);
    try testing.expectEqualStrings("pong", pong.result.?.ok.message);
    const messages = (try recorded(arena, record, 0)).object.get("messages").?.array.items;
    for (messages) |message| for ([_][]const u8{
        "reasoning", "reasoning_content", "reasoning_details",
    }) |name| try testing.expect(message.object.get(name) == null);
}

test "a session reopened on another server of openaiCompatible leaves the first one's reasoning" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    for (
        [_][]const u8{ "zeptos/generic-reasoning.json", "zeptos/generic-ping.json" },
        [_][]const u8{ "Sunny.", "pong" },
    ) |fixture, answer| {
        var mock: Mock = try .start(fixture, record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.openaiCompatible(.{ .base_url = mock.url() })},
            .store = memory.store(),
        });
        defer client.deinit();
        const session = try client.session(.{
            .id = "s",
            .model = "custom-chat",
            .harness = .generic,
        });
        defer session.deinit();
        const finished = try session.wait((try session.send(.{ .prompt = "ping" })).id);
        try testing.expectEqualStrings(answer, finished.result.?.ok.message);
    }
    // The second server's mock wrote its request over the first one's.
    const messages = (try recorded(arena, record, 0)).object.get("messages").?.array.items;
    var replies: u32 = 0;
    for (messages) |message| {
        if (std.mem.eql(u8, message.object.get("role").?.string, "assistant")) replies += 1;
        for ([_][]const u8{ "reasoning", "reasoning_content", "reasoning_details" }) |name|
            try testing.expect(message.object.get(name) == null);
    }
    try testing.expectEqual(2, replies);
}

test "a google session sends its key as x-goog-api-key, and its steps cross a harness switch" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // A Gemini tool round and its answer, a Claude reply, then a Gemini reply.
    const gemini = try arena.print("{s}/google", .{record});
    const claude = try arena.print("{s}/anthropic", .{record});
    for ([_][]const u8{ gemini, claude }) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    var google: Mock = try .start("zeptos/gemini-resume.json", gemini);
    defer google.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var anthropic: Mock = try .start("anthropic/hello.json", claude);
    defer anthropic.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    const provider = zeptos.providers.google(.{
        .api_key = "test-key",
        // The default base URL's path, which Interactions requests leave for `/v1beta`.
        .base_url = try arena.print("{s}/v1beta/openai", .{google.url()}),
    });
    // Google's origin and version, written by hand from its documents.
    try testing.expectEqualStrings(
        "https://generativelanguage.googleapis.com/v1beta",
        zeptos.providers.google(.{}).route("gemini-3.8-flash", .gemini).?.base_url,
    );
    // A transcript leaves out what a session_start listener added, so it answers after each switch.
    var hook: Answering(.session_start) = .{ .answer = .{ .context = "Team rules." } };
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{
            provider,
            zeptos.providers.anthropic(.{ .api_key = "test-key", .base_url = anthropic.url() }),
        },
        .plugins = &.{zeptos.plugins.workspace(.{ .root = record })},
    });
    defer client.deinit();
    try client.on(.session_start, hook.listener());
    const session = try client.session(.{ .model = "gemini-3.8-flash", .harness = .gemini });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "say hi", .request_id = "r1" });
    try testing.expectEqualStrings("Done.", (try session.wait("r1")).result.?.ok.message);
    const sent = try head(arena, gemini, 1);
    try testing.expectEqualStrings("/v1beta/interactions", sent.path);
    try testing.expectEqualStrings("<redacted>", sent.headers.get("x-goog-api-key").?.string);
    try testing.expectEqual(null, sent.headers.get("x-api-key"));
    try testing.expectEqual(null, sent.headers.get("authorization"));

    try session.settings(.{
        .model = "claude-opus-5-5",
        .harness = .claude,
        .provider = "anthropic",
    });
    _ = try session.send(.{ .prompt = "and you?", .request_id = "r2" });
    try testing.expectEqual(.completed, (try session.wait("r2")).status);
    // Claude reads the Gemini turn as text: no thought and no signature.
    const crossed = try std.json.parseFromSliceLeaky(
        struct { body: []const u8 },
        arena,
        try tmp.dir.readFileAlloc(io, "anthropic/req-0.json", arena, .limited(1 << 22)),
        .{ .ignore_unknown_fields = true },
    );
    for ([_][]const u8{
        "User: say hi\\n\\nTool call exec_command: {\\\"cmd\\\":\\\"echo hi\\\"}\\n\\nTool result: ",
        "\\nOutput:\\nhi\\n\\nAssistant: Done.\\n",
    }) |text| try testing.expect(std.mem.indexOf(u8, crossed.body, text) != null);
    try testing.expectEqual(null, std.mem.indexOf(u8, crossed.body, "c2lnLUE="));
    try testing.expectEqual(1, std.mem.count(u8, crossed.body, "Team rules."));
    try testing.expect(std.mem.indexOf(
        u8,
        crossed.body,
        "SessionStart hook additional context: Team rules.",
    ) != null);

    try session.settings(.{
        .model = "gemini-3.8-flash",
        .harness = .gemini,
        .provider = "google",
    });
    _ = try session.send(.{ .prompt = "again", .request_id = "r3" });
    try testing.expectEqualStrings("Hello again.", (try session.wait("r3")).result.?.ok.message);
    const back = try head(arena, gemini, 2);
    try testing.expectEqualStrings("<redacted>", back.headers.get("x-goog-api-key").?.string);
    const returned = try tmp.dir.readFileAlloc(io, "google/req-2.json", arena, .limited(1 << 22));
    try testing.expect(std.mem.indexOf(u8, returned, "Assistant: Hello from zeptos.") != null);
    try testing.expectEqual(1, std.mem.count(u8, returned, "Team rules."));
    try testing.expectEqual(3, hook.asked);
}

/// The path and headers of the `index`th request the mock recorded in `dir`.
fn head(
    arena: std.mem.Allocator,
    dir: []const u8,
    index: u32,
) !struct { path: []const u8, headers: std.json.ObjectMap } {
    std.debug.assert(dir.len > 0);
    const text = try std.Io.Dir.cwd().readFileAlloc(
        io,
        try arena.print("{s}/req-{d}.json", .{ dir, index }),
        arena,
        .limited(1 << 22),
    );
    const entry = try std.json.parseFromSliceLeaky(
        struct { path: []const u8, headers: std.json.Value },
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    );
    return .{ .path = entry.path, .headers = entry.headers.object };
}

test "an ollama session replays the recorded Ollama exchange and sends no key" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var mock: Mock = try .start("ollama/ping.json", record);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    const provider = zeptos.providers.ollama(
        .{ .base_url = try arena.print("{s}/v1", .{mock.url()}) },
    );
    try testing.expectEqualStrings("ollama", provider.id);
    // The catalog's default, written by hand.
    try testing.expectEqualStrings(
        "http://localhost:11434/v1",
        zeptos.providers.ollama(.{}).base_url,
    );
    var client: zeptos.Client = try .init(testing.allocator, io, .{ .providers = &.{provider} });
    defer client.deinit();
    const session = try client.session(
        .{ .model = "qwen2.5:0.5b", .harness = .generic, .provider = "ollama" },
    );
    defer session.deinit();
    _ = try session.send(.{ .prompt = "Reply with the single word pong.", .request_id = "r1" });
    const finished = try session.wait("r1");
    try testing.expectEqual(.completed, finished.status);
    // `tests/fixtures/ollama/ping.json`: Ollama's recorded answer.
    try testing.expectEqualStrings("pong", finished.result.?.ok.message);
    const sent = try head(arena, record, 0);
    try testing.expectEqualStrings("/v1/chat/completions", sent.path);
    try testing.expectEqual(null, sent.headers.get("authorization"));
    try testing.expectEqual(null, sent.headers.get("x-api-key"));
}

test "a provider from parts sends its key by its protocol's auth rule" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Messages: `x-api-key`, as Anthropic takes it.
    const messages_record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    {
        var mock: Mock = try .start("anthropic/hello.json", messages_record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        const gateway = zeptos.providers.from(
            .{
                .id = "gateway",
                .base_url = mock.url(),
                .api_key = "sk-gateway",
                .protocol = .@"anthropic-messages",
            },
        );
        var client: zeptos.Client = try .init(
            testing.allocator,
            io,
            .{ .providers = &.{ zeptos.providers.ollama(.{}), gateway } },
        );
        defer client.deinit();
        const session = try client.session(.{ .provider = "gateway" });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "Say hello.", .request_id = "r1" });
        const finished = try session.wait("r1");
        try testing.expectEqualStrings("Hello from zeptos.", finished.result.?.ok.message);
        const sent = try head(arena, messages_record, 0);
        try testing.expectEqualStrings("/v1/messages", sent.path);
        try testing.expectEqualStrings("<redacted>", sent.headers.get("x-api-key").?.string);
        try testing.expectEqual(null, sent.headers.get("authorization"));
    }

    // Chat Completions: a bearer token.
    try tmp.dir.createDir(io, "chat", .default_dir);
    const chat_record = try tmp.dir.realPathFileAlloc(io, "chat", arena);
    {
        var mock: Mock = try .start("zeptos/generic-ping.json", chat_record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        const gateway = zeptos.providers.from(
            .{
                .id = "gateway",
                .base_url = try arena.print("{s}/v1", .{mock.url()}),
                .api_key = "sk-gateway",
                .protocol = .@"openai-chat-completions",
            },
        );
        var client: zeptos.Client = try .init(
            testing.allocator,
            io,
            .{ .providers = &.{gateway} },
        );
        defer client.deinit();
        const session = try client.session(.{ .model = "custom-chat", .harness = .generic });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
        const finished = try session.wait("r1");
        try testing.expectEqualStrings("pong", finished.result.?.ok.message);
        const sent = try head(arena, chat_record, 0);
        try testing.expectEqualStrings("/v1/chat/completions", sent.path);
        try testing.expectEqualStrings("<redacted>", sent.headers.get("authorization").?.string);
        try testing.expectEqual(null, sent.headers.get("x-api-key"));
    }
}

test "a defined provider runs each model on its protocol, path, and key header" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const acme = zeptos.Provider.define(.{
        .id = "acme",
        .base_url = "https://acme.test/openai/v1",
        .endpoints = &.{
            .{ .protocol = .@"anthropic-messages", .base_url = "https://acme.test/anthropic" },
        },
        .models = &.{.{ .id = "acme-claude", .protocol = .@"anthropic-messages" }},
    });
    const Case = struct { []const u8, []const u8, []const u8, []const u8, []const u8 };
    for ([_]Case{
        // A model the definition does not list runs on the provider's own protocol.
        .{
            "zeptos/generic-ping.json",    "a-model-added-later", "pong",
            "/openai/v1/chat/completions", "authorization",
        },
        .{
            "anthropic/hello.json",   "acme-claude", "Hello from zeptos.",
            "/anthropic/v1/messages", "x-api-key",
        },
    }) |case| {
        const fixture, const model, const text, const path, const header = case;
        const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
        var mock: Mock = try .start(fixture, record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{ .providers = &.{acme(.{
            .api_key = "sk-acme",
            .base_url = try arena.print("{s}/openai/v1", .{mock.url()}),
        })} });
        defer client.deinit();
        try testing.expectError(error.NoModel, client.session(.{}));
        try testing.expectError(
            error.HarnessUnavailable,
            client.session(.{ .model = model, .harness = .codex }),
        );
        const session = try client.session(.{ .model = model });
        defer session.deinit();
        const finished = try session.wait((try session.send(.{ .prompt = "ping" })).id);
        try testing.expectEqualStrings(text, finished.result.?.ok.message);
        const sent = try head(arena, record, 0);
        try testing.expectEqualStrings(path, sent.path);
        for ([_][]const u8{ "authorization", "x-api-key" }) |name|
            try testing.expectEqual(std.mem.eql(u8, name, header), sent.headers.contains(name));
    }
}

/// A response body that a transport hands out `step` bytes per read, so the engine's SSE parser
/// meets each field split across reads.
const Drip = struct {
    bytes: []const u8,
    at: u32 = 0,
    step: u32,
    interface: std.Io.Reader = .{
        .vtable = &.{ .stream = stream },
        .buffer = &.{},
        .seek = 0,
        .end = 0,
    },

    fn stream(
        r: *std.Io.Reader,
        w: *std.Io.Writer,
        limit: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        const self: *Drip = @fieldParentPtr("interface", r);
        if (self.at == self.bytes.len) return error.EndOfStream;
        const n: u32 = @intCast(limit.minInt(@min(self.step, self.bytes.len - self.at)));
        try w.writeAll(self.bytes[self.at..][0..n]);
        self.at += n;
        return n;
    }
};

/// A transport that answers in process with the recorded responses of a `zeptos-mock` fixture, in
/// file order, as a host that bridges to another process answers, and keeps each request it
/// received. Its first `hangs` calls wait until canceled.
const Bridge = struct {
    arena: std.mem.Allocator,
    responses: []const std.json.Value,
    step: u32,
    hangs: u32 = 0,
    calls: u32 = 0,
    canceled: u32 = 0,
    closed: u32 = 0,
    /// Requests that find no network first, which no other count holds.
    offline: u32 = 0,
    seen: [4]Seen = undefined,
    drips: [4]Drip = undefined,

    const Seen = struct {
        method: std.http.Method,
        url: []const u8,
        headers: []const std.http.Header,
        body: []const u8,
        session: []const u8,
    };

    fn load(arena: std.mem.Allocator, fixture: []const u8, step: u32) !Bridge {
        const path = try std.fs.path.join(arena, &.{ options.fixtures, fixture });
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 22));
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
        const responses = try arena.alloc(std.json.Value, parsed.array.items.len);
        for (parsed.array.items, responses) |exchange, *r| r.* = exchange.object.get("response").?;
        return .{ .arena = arena, .responses = responses, .step = step };
    }

    fn transport(self: *Bridge) zeptos.Transport {
        return .{ .ctx = self, .request = request };
    }

    fn request(
        ctx: ?*anyopaque,
        sent: zeptos.Transport.Request,
    ) zeptos.Transport.Error!zeptos.Transport.Response {
        const self: *Bridge = @ptrCast(@alignCast(ctx.?));
        if (self.offline > 0) {
            self.offline -= 1;
            return error.Offline;
        }
        const n = self.calls;
        if (n == self.seen.len) return error.RequestFailed;
        self.calls += 1;
        // The request's slices live only until this call returns.
        self.seen[n] = keep(self.arena, sent) catch return error.RequestFailed;
        if (n < self.hangs) {
            io.sleep(.fromSeconds(60), .awake) catch |err| {
                self.canceled += 1;
                return err;
            };
            return error.RequestFailed;
        }
        const response = self.responses[n - self.hangs].object;
        const fields = response.get("headers").?.object;
        const headers = self.arena.alloc(std.http.Header, fields.count()) catch
            return error.RequestFailed;
        for (fields.keys(), fields.values(), headers) |name, value, *h|
            h.* = .{ .name = name, .value = value.string };
        self.drips[n] = .{ .bytes = response.get("body").?.string, .step = self.step };
        return .{
            .status = @intCast(response.get("status").?.integer),
            .headers = headers,
            .body = &self.drips[n].interface,
            .ctx = self,
            .close = close,
        };
    }

    fn keep(arena: std.mem.Allocator, sent: zeptos.Transport.Request) !Seen {
        const headers = try arena.alloc(std.http.Header, sent.headers.len);
        for (sent.headers, headers) |h, *copy| copy.* = .{
            .name = try arena.dupe(u8, h.name),
            .value = try arena.dupe(u8, h.value),
        };
        return .{
            .method = sent.method,
            .url = try arena.dupe(u8, sent.url),
            .headers = headers,
            .body = try arena.dupe(u8, sent.body),
            .session = try arena.dupe(u8, sent.session),
        };
    }

    fn close(ctx: ?*anyopaque) void {
        const self: *Bridge = @ptrCast(@alignCast(ctx.?));
        self.closed += 1;
    }

    fn header(seen: Seen, name: []const u8) ?[]const u8 {
        for (seen.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }
};

test "a provider's transport answers its requests in process, the reply streamed in pieces" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // `anthropic/hello.json`'s recorded reply, five bytes per read. No socket opens: the base URL
    // names no server.
    var bridge: Bridge = try .load(arena, "anthropic/hello.json", 5);
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = "key-1",
            .base_url = "bridge://local",
            .transport = bridge.transport(),
        })},
    });
    defer client.deinit();
    const session = try client.session(.{ .id = "s1", .model = "claude-opus-5-5" });
    defer session.deinit();

    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    while (try session.next()) |event| if (event.payload == .assistant_delta) try text.appendSlice(
        testing.allocator,
        event.payload.assistant_delta.text,
    );
    // The fixture's two text deltas, and the stream closed once.
    try testing.expectEqualStrings("Hello from zeptos.", text.items);
    try testing.expectEqualStrings("Hello from zeptos.", session.get("r1").?.result.?.ok.message);
    try testing.expectEqual(@as(u32, 1), bridge.calls);
    try testing.expectEqual(@as(u32, 1), bridge.closed);

    // The request carries the base URL, the key, and the session, as `std.http` would send them.
    const seen = bridge.seen[0];
    try testing.expectEqual(std.http.Method.POST, seen.method);
    try testing.expectEqualStrings("bridge://local/v1/messages", seen.url);
    try testing.expectEqualStrings("s1", seen.session);
    try testing.expectEqualStrings("content-type", seen.headers[0].name);
    try testing.expectEqualStrings("application/json", seen.headers[0].value);
    try testing.expectEqualStrings("key-1", Bridge.header(seen, "x-api-key").?);
    try testing.expectEqual(null, Bridge.header(seen, "authorization"));
    try testing.expect(Bridge.header(seen, "anthropic-version") != null);
    const body = try std.json.parseFromSliceLeaky(std.json.Value, arena, seen.body, .{});
    try testing.expectEqualStrings("claude-opus-5-5", body.object.get("model").?.string);
    try testing.expectEqual(true, body.object.get("stream").?.bool);
}

test "a transport's late head is canceled and retried, and its 429 holds for its retry-after-ms" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    // No network, a call that never answers, then `zeptos/retry-429.json`: a 429 with
    // `retry-after-ms: 1200`, then `Done.`.
    var bridge: Bridge = try .load(arena_state.allocator(), "zeptos/retry-429.json", 3);
    bridge.hangs = 1;
    bridge.offline = 1;
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .base_url = "bridge://local",
            .transport = bridge.transport(),
        })},
        .deadlines = .{ .first_byte_ms = 200 },
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "claude-opus-5-5" });
    defer session.deinit();

    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    var classes: std.ArrayList([]const u8) = .empty;
    defer classes.deinit(testing.allocator);
    var throttle_ns: ?u64 = null;
    while (try session.next()) |event| switch (event.payload) {
        .model_attempt_retrying => |p| {
            try classes.append(testing.allocator, try arena_state.allocator().dupe(
                u8,
                p.error_class,
            ));
            if (p.throttled) {
                try testing.expect(p.server_requested_delay);
                throttle_ns = p.delay_ns;
            }
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 3), classes.items.len);
    try testing.expectEqualStrings("offline", classes.items[0]);
    try testing.expectEqualStrings("transport_timeout", classes.items[1]);
    // The 429's own `retry-after-ms`, read from the transport's headers, bounds the wait from
    // below. The second attempt's backoff may be longer (`src/core/retry.zig`, `@max`).
    try testing.expect(throttle_ns.? >= 1200 * std.time.ns_per_ms);
    try testing.expectEqualStrings("Done.", session.get("r1").?.result.?.ok.message);
    // The hung call was canceled, and each answered response closed.
    try testing.expectEqual(@as(u32, 3), bridge.calls);
    try testing.expectEqual(@as(u32, 1), bridge.canceled);
    try testing.expectEqual(@as(u32, 2), bridge.closed);
}

/// Claude Code's processes in a test: `zeptos-mock claude` replays `recording`, a file in
/// `tests/fixtures/claude-code`, as the `claude` program, with an environment of its own. With
/// `-Dclaude-code=PATH` the test runs that `claude` instead, signed in with a stand-in key to
/// `zeptos-mock script` answering from `answers/` with the recording's name, so main.yml's contract
/// check holds the latest Claude Code to the same outcomes at no cost.
const ClaudeRecording = struct {
    environ: std.process.Environ.Map,
    path: []u8,
    args: [2][]const u8,
    mock: ?Mock = null,
    home: ?std.testing.TmpDir = null,
    /// Variables a live `claude` gets over `bridge.unset`, which drops a key it inherits.
    env: [3][2][]const u8 = undefined,
    env_len: u8 = 0,
    /// The mock's URL, owned: `ClaudeRecording` moves, so it cannot point into `mock`.
    base_url: []u8 = &.{},

    fn init(recording: []const u8) !ClaudeRecording {
        return initWith(recording, true);
    }

    /// `signed_in` false gives a live `claude` no key, for the signed-out probe.
    fn initWith(recording: []const u8, signed_in: bool) !ClaudeRecording {
        var r: ClaudeRecording = .{
            .environ = .init(testing.allocator),
            .path = try std.fs.path.join(
                testing.allocator,
                &.{ options.fixtures, "claude-code", recording },
            ),
            .args = undefined,
        };
        r.args = .{ "claude", r.path };
        if (options.claude_code.len == 0) return r;
        errdefer r.deinit();
        std.debug.assert(std.mem.endsWith(u8, recording, ".jsonl"));
        r.home = testing.tmpDir(.{});
        var home_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const home = home_buffer[0..try r.home.?.dir.realPath(io, &home_buffer)];
        try r.environ.put("HOME", home);
        try r.environ.put("PATH", "/usr/bin:/bin");
        if (!signed_in) return r;
        r.env[0] = .{ "ANTHROPIC_API_KEY", "test" };
        // Claude Code reports a failure at once, as the recordings did, with no retries of its own.
        r.env[1] = .{ "CLAUDE_CODE_MAX_RETRIES", "0" };
        r.env_len = 2;
        const base = recording[0 .. recording.len - ".jsonl".len];
        const answers = try testing.allocator.print(
            "claude-code/answers/{s}.json",
            .{base},
        );
        defer testing.allocator.free(answers);
        // A probe sends only `initialize`, so it needs no answers.
        if (std.mem.startsWith(u8, base, "probe")) return r;
        r.mock = try .startLive(answers);
        r.base_url = try testing.allocator.dupe(u8, r.mock.?.url());
        r.env[2] = .{ "ANTHROPIC_BASE_URL", r.base_url };
        r.env_len = 3;
        return r;
    }

    fn deinit(r: *ClaudeRecording) void {
        if (r.mock) |*m| m.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        if (r.home) |*h| h.cleanup();
        testing.allocator.free(r.base_url);
        r.environ.deinit();
        testing.allocator.free(r.path);
    }

    fn hostOptions(r: *const ClaudeRecording) zeptos.claude_code.Options {
        if (options.claude_code.len > 0)
            return .{
                .path = options.claude_code,
                .environ_map = &r.environ,
                .env = r.env[0..r.env_len],
            };
        return .{ .path = options.zeptos_mock, .args = &r.args, .environ_map = &r.environ };
    }
};

/// Runs `prompt` to its end and returns the request, canceling it at its first tool call when
/// `cancel` is set. A retry fails the test at once: Claude Code retried the call already, and a
/// retry's backoff would hold the test past its time.
fn claudeTurn(
    session: *zeptos.Session,
    prompt: []const u8,
    id: []const u8,
    cancel: bool,
) !zeptos.Session.Request {
    _ = try session.send(.{ .prompt = prompt, .request_id = id });
    while (try session.next()) |event| {
        if (event.payload == .model_attempt_retrying) return error.TestUnexpectedRetry;
        if (cancel and event.payload == .tool_call) _ = try session.cancel(.{});
        const request = session.get(id).?;
        if (request.status != .queued and request.status != .running) break;
    }
    return session.wait(id);
}

test "a Claude Code session holds each tool call until the session runs it, and continues" {
    var recording: ClaudeRecording = try .init("turns.jsonl");
    defer recording.deinit();
    var claude: zeptos.ClaudeCode = .init(testing.allocator, io, recording.hostOptions());
    defer claude.deinit();
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.claudeCode(.{ .host = &claude })},
    });
    defer client.deinit();
    const session = try client.session(.{ .orchestration = .direct, .model = "claude-opus-5-5" });
    defer session.deinit();

    // Claude Code asks for `echo hi` and waits for the session's Bash to run it. The recording
    // compares every line the provider writes, so a result written in another shape fails here.
    const one = try claudeTurn(session, "one", "r1", false);
    try testing.expectEqualStrings("Done.", one.result.?.ok.message);
    // The same process continues: a fresh transcript would send a checkpoint the recording lacks.
    const two = try claudeTurn(session, "two", "r2", false);
    try testing.expectEqualStrings("Second.", two.result.?.ok.message);
    // A cancel during `sleep 5` ends the turn, and Claude Code's held call waits for the next.
    const three = try claudeTurn(session, "three", "r3", true);
    try testing.expectEqual(.cancelled, three.status);
    const four = try claudeTurn(session, "four", "r4", false);
    try testing.expectEqualStrings("After stop.", four.result.?.ok.message);
}

test "a Claude Code session whose process stopped resumes its transcript" {
    var recording: ClaudeRecording = try .init("resume.jsonl");
    defer recording.deinit();
    var claude: zeptos.ClaudeCode = .init(testing.allocator, io, recording.hostOptions());
    defer claude.deinit();
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.claudeCode(.{ .host = &claude })},
    });
    defer client.deinit();
    const session = try client.session(.{
        .orchestration = .direct,
        .id = "sdk-claude-resume",
        .model = "claude-opus-5-5",
    });
    defer session.deinit();

    const one = try claudeTurn(session, "one", "r1", false);
    try testing.expectEqualStrings("First.", one.result.?.ok.message);
    // A host that closes idle sessions stops the process. The next turn starts `claude` with
    // `--resume` and only the new message: a fresh transcript would send a checkpoint instead,
    // which the recording lacks.
    claude.stop("sdk-claude-resume");
    const two = try claudeTurn(session, "two", "r2", false);
    try testing.expectEqualStrings("Second.", two.result.?.ok.message);
}

test "a failed Claude Code model call fails the turn with its status, and is not retried" {
    var recording: ClaudeRecording = try .init("api-error.jsonl");
    defer recording.deinit();
    var claude: zeptos.ClaudeCode = .init(testing.allocator, io, recording.hostOptions());
    defer claude.deinit();
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.claudeCode(.{ .host = &claude })},
    });
    defer client.deinit();
    const session = try client.session(.{ .orchestration = .direct, .model = "claude-opus-5-5" });
    defer session.deinit();

    const one = try claudeTurn(session, "one", "r1", false);
    try testing.expectEqual(.failed, one.status);
    // Claude Code's own text for the provider's 400, which it already retried as it chose.
    try testing.expectEqualStrings(
        "Messages HTTP 400: {\"type\":\"error\",\"error\":{\"type\":" ++
            "\"invalid_request_error\",\"message\":\"Prompt is too long\"}}",
        one.result.?.err,
    );
    // A 529, which the engine retries from the API, fails at once: Claude Code retried it already,
    // and the recording ends after one turn, so a second attempt would find no answer.
    var busy: ClaudeRecording = try .init("overloaded.jsonl");
    defer busy.deinit();
    var busy_claude: zeptos.ClaudeCode = .init(testing.allocator, io, busy.hostOptions());
    defer busy_claude.deinit();
    var busy_client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.claudeCode(.{ .host = &busy_claude })},
    });
    defer busy_client.deinit();
    const busy_session = try busy_client.session(.{
        .orchestration = .direct,
        .model = "claude-opus-5-5",
    });
    defer busy_session.deinit();
    const two = try claudeTurn(busy_session, "one", "r1", false);
    try testing.expectEqual(.failed, two.status);
    try testing.expect(std.mem.startsWith(u8, two.result.?.err, "Messages HTTP 529: "));
}

test "a Claude Code tool result with text and an image reaches Claude Code as MCP content" {
    const CodeBridge = zeptos.claude_code.bridge.Bridge;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var b: CodeBridge = .init(testing.allocator);
    defer b.deinit();
    var stdin: std.Io.Writer.Allocating = .init(testing.allocator);
    defer stdin.deinit();
    var sse: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sse.deinit();
    const fresh: [2][36]u8 = .{ @splat('a'), @splat('b') };
    const tools =
        \\"tools":[{"name":"Read","description":"Reads.","input_schema":{"type":"object"}}]
    ;

    // The model asks for Read, and Claude Code holds the call for the session to run.
    _ = try b.request(arena, "{\"model\":\"m\"," ++ tools ++
        ",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}", fresh, &stdin.writer);
    const lines = [_][]const u8{
        \\{"type":"stream_event","event":{"type":"message_start","message":{}}}
        ,
        \\{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"mcp__zeptos__Read","input":{}}}}
        ,
        \\{"type":"stream_event","event":{"type":"content_block_stop","index":0}}
        ,
        \\{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":"tool_use"}}}
        ,
        \\{"type":"stream_event","event":{"type":"message_stop"}}
        ,
    };
    for (lines) |line| _ = try b.line(arena, line, &stdin.writer, &sse.writer);
    try b.close(&stdin.writer);
    _ = try b.line(arena,
        \\{"type":"control_request","request_id":"req-1","request":{"subtype":"mcp_message","server_name":"zeptos","message":{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"Read","arguments":{},"_meta":{"claudecode/toolUseId":"toolu_1"}}}}}
    , &stdin.writer, &sse.writer);
    stdin.clearRetainingCapacity();

    // The result's blocks keep their order and kinds: an empty text block stays one.
    _ = try b.request(arena, "{\"model\":\"m\"," ++ tools ++ ",\"messages\":[" ++
        "{\"role\":\"user\",\"content\":\"hi\"}," ++
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_1\"," ++
        "\"name\":\"Read\",\"input\":{}}]}," ++
        "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_1\"," ++
        "\"content\":[{\"type\":\"text\",\"text\":\"\"},{\"type\":\"text\",\"text\":\"line\"}," ++
        "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/jpeg\"," ++
        "\"data\":\"AAA\"}}]}]}]}", fresh, &stdin.writer);
    try testing.expectEqualStrings(
        \\{"type":"control_response","response":{"subtype":"success","request_id":"req-1","response":{"mcp_response":{"jsonrpc":"2.0","id":7,"result":{"content":[{"type":"text","text":""},{"type":"text","text":"line"},{"type":"image","data":"AAA","mimeType":"image/jpeg"}],"isError":false}}}}}
    ++ "\n",
        stdin.written(),
    );
}

test "a prompt's image and PDF reach Claude Code before its text, as the engine sends them" {
    const CodeBridge = zeptos.claude_code.bridge.Bridge;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var b: CodeBridge = .init(testing.allocator);
    defer b.deinit();
    var stdin: std.Io.Writer.Allocating = .init(testing.allocator);
    defer stdin.deinit();
    const fresh: [2][36]u8 = .{ @splat('a'), @splat('b') };
    // The user message the claude harness writes for a prompt with files (the `attachments`
    // scenario's golden), with a cache mark the bridge drops.
    _ = try b.request(arena_state.allocator(), "{\"model\":\"m\",\"messages\":[{\"role\":\"user\"," ++
        "\"content\":[{\"type\":\"image\",\"source\":{\"type\":\"base64\"," ++
        "\"media_type\":\"image/png\",\"data\":\"iVBORw==\"}},{\"type\":\"document\"," ++
        "\"source\":{\"type\":\"base64\",\"media_type\":\"application/pdf\",\"data\":\"JVBERi0=\"}}," ++
        "{\"type\":\"text\",\"text\":\"what is in these?\",\"cache_control\":{\"type\":\"ephemeral\"}}]}]}", fresh, &stdin.writer);
    const user = "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[" ++
        "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\"," ++
        "\"data\":\"iVBORw==\"}},{\"type\":\"document\",\"source\":{\"type\":\"base64\"," ++
        "\"media_type\":\"application/pdf\",\"data\":\"JVBERi0=\"}}," ++
        "{\"type\":\"text\",\"text\":\"what is in these?\"}]}";
    try testing.expect(std.mem.indexOf(u8, stdin.written(), user) != null);
}

test "closing a Claude Code response before its end interrupts the turn" {
    const CodeBridge = zeptos.claude_code.bridge.Bridge;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var b: CodeBridge = .init(testing.allocator);
    defer b.deinit();
    var stdin: std.Io.Writer.Allocating = .init(testing.allocator);
    defer stdin.deinit();
    var sse: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sse.deinit();
    const fresh: [2][36]u8 = .{ @splat('a'), @splat('b') };

    _ = try b.request(
        arena,
        "{\"model\":\"m\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}",
        fresh,
        &stdin.writer,
    );
    const opened = try b.line(arena,
        \\{"type":"stream_event","event":{"type":"message_start","message":{}}}
    , &stdin.writer, &sse.writer);
    try testing.expectEqual(.head, opened);
    stdin.clearRetainingCapacity();

    // The engine stops reading mid-response, as a cancel does: Claude Code is told to stop.
    try b.close(&stdin.writer);
    try testing.expectEqualStrings(
        \\{"type":"control_request","request_id":"zc-2","request":{"subtype":"interrupt"}}
    ++ "\n",
        stdin.written(),
    );
    // Events of the interrupted turn reach no response.
    sse.clearRetainingCapacity();
    const late = try b.line(arena,
        \\{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"late"}}}
    , &stdin.writer, &sse.writer);
    try testing.expectEqual(.none, late);
    try testing.expectEqual(0, sse.written().len);
}

test "a cancel through the inbox ends a Claude Code request that holds for a background task" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "work", .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    // The recording names the session's task directory, so the id is the recording's.
    const session_id = "sdk-claude-hold";
    defer std.Io.Dir.cwd().deleteTree(io, "/tmp/zeptos/" ++ session_id) catch {};

    // Claude Code asks for `sleep 30; echo late` in the background and answers `Waiting.`, so
    // the request holds in the engine until the task ends, with no Claude Code turn open.
    var recording: ClaudeRecording = try .init("background-hold.jsonl");
    defer recording.deinit();
    var claude: zeptos.ClaudeCode = .init(testing.allocator, io, recording.hostOptions());
    defer claude.deinit();
    var shared: Shared = .{ .memory = .init(testing.allocator) };
    defer shared.memory.deinit();
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.claudeCode(.{ .host = &claude })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .store = shared.store(),
    });
    defer client.deinit();
    const session = try client.session(.{
        .orchestration = .direct,
        .id = session_id,
        .model = "claude-opus-5-5",
        .inbox = true,
    });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "go", .request_id = "r1" });

    const started: std.Io.Clock.Timestamp = .now(io, .awake);
    var cancel: HeldCancel = .{ .client = &client, .session_id = session_id };
    var sender = try io.concurrent(HeldCancel.run, .{&cancel});
    const finished = try session.wait("r1");
    sender.await(io);
    try testing.expectEqual(.cancelled, cancel.answer.?);
    try testing.expectEqual(.cancelled, finished.status);
    // Well before the task's 30 s, which a hold that blocked the inbox would wait out.
    const elapsed = started.durationTo(.now(io, .awake)).raw.toMilliseconds();
    try testing.expect(elapsed < 10_000);
}

/// The recordings' version, or any version the bridge drives on a live `claude`.
fn expectClaudeVersion(version: []const u8) !void {
    if (options.claude_code.len == 0) return testing.expectEqualStrings("2.1.337", version);
    const parsed = zeptos.claude_code.bridge.Version.parse(version) orelse
        return error.TestUnexpectedVersion;
    try testing.expect(parsed.atLeast(zeptos.claude_code.bridge.min_version));
}

test "a Claude Code probe reads the version and the login with no model call" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ready: ClaudeRecording = try .init("probe-ready.jsonl");
    defer ready.deinit();
    const a = try zeptos.claude_code.probe(arena, io, ready.hostOptions());
    try testing.expectEqual(.ready, a.state);
    try expectClaudeVersion(a.version.?);

    var out: ClaudeRecording = try .initWith("probe-signed-out.jsonl", false);
    defer out.deinit();
    const b = try zeptos.claude_code.probe(arena, io, out.hostOptions());
    try testing.expectEqual(.signed_out, b.state);
    try expectClaudeVersion(b.version.?);

    // A name on no `PATH` entry is missing, never started.
    var none: ClaudeRecording = try .init("probe-ready.jsonl");
    defer none.deinit();
    try none.environ.put("PATH", "/nonexistent");
    const c = try zeptos.claude_code.probe(arena, io, .{
        .path = "claude",
        .environ_map = &none.environ,
    });
    try testing.expectEqual(.missing, c.state);
}

test "cancel ends the running request as cancelled" {
    var mock: Mock = try .start("anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(
        testing.allocator,
        io,
        .{ .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })} },
    );
    defer client.deinit();
    const session = try client.session(.{});
    defer session.deinit();

    try testing.expectEqual(null, try session.cancel(.{}));
    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    while (try session.next()) |event| if (event.payload == .run_started) break;
    try testing.expectEqualStrings("r1", (try session.cancel(.{})).?.id);
    var last: ?zeptos.event.Status = null;
    while (try session.next()) |event| if (event.payload == .run_failed) {
        last = event.payload.run_failed.status;
    };
    try testing.expectEqual(.cancelled, last.?);
    const finished = session.get("r1").?;
    try testing.expectEqual(.cancelled, finished.status);
    try testing.expectEqualStrings("cancelled", finished.result.?.err);
}

/// Sends the signal that `std.Io.Threaded` cancels a call with to every other thread, as one that
/// arrives after its call ended.
const LateSignals = struct {
    extern "c" fn pthread_from_mach_thread_np(thread: std.c.mach_port_t) ?std.c.pthread_t;

    fn send() void {
        while (true) {
            io.sleep(.fromMicroseconds(200), .awake) catch return;
            var threads: std.c.mach_port_array_t = undefined;
            var count: std.c.mach_msg_type_number_t = 0;
            if (std.c.task_threads(std.c.mach_task_self(), &threads, &count) != 0) return;
            for (threads[0..count]) |port| {
                const thread = pthread_from_mach_thread_np(port) orelse continue;
                if (thread != std.c.pthread_self()) _ = std.c.pthread_kill(thread, .IO);
                _ = std.c.mach_port_deallocate(std.c.mach_task_self(), port);
            }
            const bytes = count * @sizeOf(std.c.mach_port_t);
            _ = std.c.vm_deallocate(std.c.mach_task_self(), @intFromPtr(threads), bytes);
        }
    }
};

test "a session connects while late cancel signals interrupt its threads" {
    if (comptime !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    var mock: Mock = try .startIn("script", "anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var signals = try io.concurrent(LateSignals.send, .{});
    defer signals.cancel(io);
    // Each client opens a connection of its own.
    for (0..200) |_| {
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        });
        defer client.deinit();
        const session = try client.session(.{});
        defer session.deinit();
        _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
        while (try session.next()) |event|
            try testing.expect(event.payload != .model_attempt_retrying);
        try testing.expectEqual(.completed, session.get("r1").?.status);
    }
}

test "the sessions of a provider wait for the Retry-After of one session's 429" {
    // A 429 with `retry-after-ms: 1200`, then `Done.` twice.
    var mock: Mock = try .start("zeptos/retry-429.json", null);
    var client: zeptos.Client = try .init(
        testing.allocator,
        io,
        .{ .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })} },
    );
    defer client.deinit();
    const first = try client.session(.{ .id = "a" });
    defer first.deinit();
    const second = try client.session(.{ .id = "b" });
    defer second.deinit();

    _ = try first.send(.{ .prompt = "ping", .request_id = "r1" });
    const at: std.Io.Timestamp = while (try first.next()) |event| {
        if (event.payload == .model_attempt_retrying) break .now(io, .awake);
    } else return error.NoRetry;
    // The second session's call waits for the hold the first one's 429 set.
    _ = try second.send(.{ .prompt = "ping", .request_id = "r2" });
    while (try second.next()) |_| {}
    const held = at.untilNow(io, .awake).toMilliseconds();
    while (try first.next()) |_| {}
    try mock.stop();
    try testing.expectEqual(.completed, second.get("r2").?.status);
    try testing.expectEqual(.completed, first.get("r1").?.status);
    try testing.expect(held >= 1200);
}

test "a failed model call is sent again after the retry wait, within one request" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(record);
    // HTTP 500, then the hello reply.
    var mock: Mock = try .start("anthropic/server-error.json", record);
    // Seed 0 pins the jitter, so the wait is 585 ms.
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .retry_seed = 0,
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "claude-opus-5-5" });
    defer session.deinit();

    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    var kinds: std.ArrayList(std.meta.Tag(zeptos.event.Payload)) = .empty;
    defer kinds.deinit(testing.allocator);
    var retried: ?std.Io.Timestamp = null;
    var waited: i64 = 0;
    while (try session.next()) |event| {
        const kind = std.meta.activeTag(event.payload);
        if (kinds.items.len == 0 or kinds.items[kinds.items.len - 1] != kind) try kinds.append(
            testing.allocator,
            kind,
        );
        switch (event.payload) {
            .model_attempt_retrying => |p| {
                // Attempt 1 of call 0: 500 ms * 117 / 100, 11 attempts.
                try testing.expectEqual(@as(u32, 0), p.model_call_index);
                try testing.expectEqualStrings("http_server", p.error_class);
                try testing.expectEqual(@as(u32, 1), p.attempt);
                try testing.expectEqual(@as(u32, 2), p.next_attempt);
                try testing.expectEqual(@as(u32, 11), p.max_attempts);
                try testing.expectEqual(@as(u64, 585_000_000), p.delay_ns);
                try testing.expect(!p.server_requested_delay and !p.throttled);
                try testing.expect(
                    std.mem.startsWith(u8, p.message, "Messages HTTP 500: {\"type\":\"error\""),
                );
                retried = .now(io, .awake);
            },
            .assistant_delta => if (retried) |at| {
                waited = at.untilNow(io, .awake).toMilliseconds();
            },
            else => {},
        }
    }
    try mock.stop();
    try testing.expectEqualSlices(
        std.meta.Tag(zeptos.event.Payload),
        &.{
            .input_accepted,
            .run_started,
            .model_attempt_retrying,
            .assistant_delta,
            .assistant_message,
            .run_completed,
        },
        kinds.items,
    );
    // `next` slept the delay before the second attempt.
    try testing.expect(waited >= 585);
    const finished = session.get("r1").?;
    try testing.expectEqual(.completed, finished.status);
    try testing.expectEqualStrings("Hello from zeptos.", finished.result.?.ok.message);
    // Both attempts sent the same request.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const first = try std.json.Stringify.valueAlloc(
        arena.allocator(),
        try recorded(arena.allocator(), record, 0),
        .{},
    );
    const second = try std.json.Stringify.valueAlloc(
        arena.allocator(),
        try recorded(arena.allocator(), record, 1),
        .{},
    );
    try testing.expectEqualStrings(first, second);
}

test "a stream that stalls past the stall deadline is retried, then fails with the stall text" {
    // The stall.json exchange twice: "Hello", then a pause longer than the deadline.
    var mock: Mock = try .start("zeptos/stall-twice.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .deadlines = .{ .stall_ms = 200 },
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "claude-opus-5-5" });
    defer session.deinit();

    const started: std.Io.Timestamp = .now(io, .awake);
    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    var retries: u32 = 0;
    while (try session.next()) |event| switch (event.payload) {
        .model_attempt_retrying => |p| {
            try testing.expectEqualStrings("transport_timeout", p.error_class);
            retries += 1;
        },
        else => {},
    };
    try testing.expectEqual(@as(u32, 1), retries);
    // Two stalls of 200 ms and the retry's 585 ms wait, well under the mock's endless hold.
    try testing.expect(started.untilNow(io, .awake).toMilliseconds() < 5_000);
    const finished = session.get("r1").?;
    try testing.expectEqual(.failed, finished.status);
    // The text names a repeated stall, and the deadline in whole seconds is 0.
    try testing.expectEqualStrings(
        "Messages transport: the Messages stream sent no data for 0 s; the stream stalled, " ++
            "twice in a row",
        finished.result.?.err,
    );
}

/// A provider that keeps its first connection open after the answer, then resets it.
const Resetting = struct {
    listener: std.Io.net.Server,
    ended: std.atomic.Value(bool) = .init(false),
    reset: std.atomic.Value(bool) = .init(false),

    const body = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m\"," ++
        "\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\",\"content\":[]," ++
        "\"stop_reason\":null,\"stop_sequence\":null," ++
        "\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
        "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0," ++
        "\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0," ++
        "\"delta\":{\"type\":\"text_delta\",\"text\":\"pong\"}}\n\n" ++
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "event: message_delta\ndata: {\"type\":\"message_delta\"," ++
        "\"delta\":{\"stop_reason\":\"end_turn\",\"stop_sequence\":null}," ++
        "\"usage\":{\"output_tokens\":1}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";

    fn serve(r: *Resetting) !void {
        while (true) {
            const stream = try r.listener.accept(io);
            // A socket closed with bytes unread resets its connection.
            defer stream.close(io);
            var buffer: [64]u8 = undefined;
            var reader = stream.reader(io, &buffer);
            try reader.interface.discardAll(64);
            var writer = stream.writer(io, &.{});
            try writer.interface.print("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n" ++
                "content-length: {d}\r\n\r\n{s}", .{ body.len, body });
            // The first connection ends with `ended`, and the next one with the test.
            while (r.reset.load(.acquire) or !r.ended.load(.acquire))
                try io.sleep(.fromMilliseconds(5), .awake);
            r.reset.store(true, .release);
        }
    }
};

test "a turn on a kept connection that the provider reset gets a new connection" {
    const any: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var provider: Resetting = .{ .listener = try any.listen(io, .{ .reuse_address = true }) };
    defer provider.listener.deinit(io);
    var task = try io.concurrent(Resetting.serve, .{&provider});
    defer task.cancel(io) catch {};
    var buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}", .{
        provider.listener.socket.address.getPort(),
    });
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = url })},
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "claude-opus-5-5" });
    defer session.deinit();
    for ([_][]const u8{ "r1", "r2" }) |id| {
        _ = try session.send(.{ .prompt = "ping", .request_id = id });
        while (try session.next()) |_| {}
        try testing.expectEqualStrings("pong", session.get(id).?.result.?.ok.message);
        provider.ended.store(true, .release);
        while (!provider.reset.load(.acquire)) try io.sleep(.fromMilliseconds(5), .awake);
        // The socket closes after `reset`, and the reset has to cross the loopback.
        try io.sleep(.fromMilliseconds(50), .awake);
    }
}

test "a request that cannot connect names the error behind RequestFailed" {
    // Port 1 on loopback refuses the connection.
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = "http://127.0.0.1:1" })},
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "claude-opus-5-5" });
    defer session.deinit();

    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    while (try session.next()) |event| switch (event.payload) {
        .model_attempt_retrying => |p| {
            try testing.expectEqualStrings("transport", p.error_class);
            try testing.expectEqualStrings(
                "Messages transport: RequestFailed: ConnectionRefused",
                p.message,
            );
            _ = try session.cancel(.{ .request_id = "r1" });
        },
        else => {},
    };
    try testing.expectEqual(.cancelled, session.get("r1").?.status);
}

test "a response head later than the first byte deadline is a timeout that is retried" {
    // A held connection, then the hello reply.
    var mock: Mock = try .start("anthropic/restart.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .deadlines = .{ .first_byte_ms = 200 },
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "claude-opus-5-5" });
    defer session.deinit();

    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    var retries: u32 = 0;
    while (try session.next()) |event| switch (event.payload) {
        .model_attempt_retrying => |p| {
            try testing.expectEqualStrings("transport_timeout", p.error_class);
            try testing.expectEqualStrings(
                "Messages transport: no response head after 0 s",
                p.message,
            );
            retries += 1;
        },
        else => {},
    };
    try testing.expectEqual(@as(u32, 1), retries);
    try testing.expectEqualStrings(
        "Hello from zeptos.",
        session.get("r1").?.result.?.ok.message,
    );
}

test "a request cut off inside its body closes its connection, and the next one takes another" {
    keepCancels();
    // The mock reads the first request's head only, so most of its body stays in the client.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena_state.allocator());
    var mock: Mock = try .start("zeptos/unread-body.json", record);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var shared: Shared = .{ .memory = .init(testing.allocator) };
    defer shared.memory.deinit();
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .store = shared.store(),
        .deadlines = .{ .first_byte_ms = 20_000 },
    });
    defer client.deinit();
    // The window holds the whole prompt, so the second request needs no summary.
    const session = try client.session(.{
        .id = "s1",
        .inbox = true,
        .model = "claude-opus-5-5",
        .compaction = .{ .window_tokens = 1_000_000_000 },
    });
    defer session.deinit();
    const prompt = try testing.allocator.alloc(u8, 16 << 20);
    defer testing.allocator.free(prompt);
    @memset(prompt, 'x');

    _ = try session.send(.{ .prompt = prompt, .request_id = "r1" });
    var canceler = try io.concurrent(cancelInBody, .{ &client, tmp.dir });
    while (try session.next()) |_| {}
    try canceler.await(io);
    try testing.expectEqual(.cancelled, session.get("r1").?.status);
    _ = try session.send(.{ .prompt = "ping", .request_id = "r2" });
    while (try session.next()) |event| if (event.payload == .model_attempt_retrying) {
        std.debug.print("retried: {s}\n", .{event.payload.model_attempt_retrying.message});
        return error.TestUnexpectedRetry;
    };
    try testing.expectEqualStrings(
        "Hello from zeptos.",
        session.get("r2").?.result.?.ok.message,
    );
}

/// Cancels the running request once the mock recorded its head in `record`. The mock never reads the
/// body, so 16 MiB of it cannot have left by then. The inbox carries the cancel, since only the
/// thread that runs `next` may call the session.
fn cancelInBody(client: *const zeptos.Client, record: std.Io.Dir) !void {
    for (0..2000) |_| {
        if (record.access(io, "req-0.json", .{})) |_| break else |_| {}
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.NoRequest;
    const answer = try client.inbox().cancel(.{ .session_id = "s1", .request_id = "r1" });
    try testing.expectEqual(.cancelled, answer);
}

test "cancel after the retrying event ends the request without the wait or another attempt" {
    var mock: Mock = try .start("anthropic/server-error.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(
        testing.allocator,
        io,
        .{ .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })} },
    );
    defer client.deinit();
    const session = try client.session(.{ .model = "claude-opus-5-5" });
    defer session.deinit();

    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    while (try session.next()) |event| if (event.payload == .model_attempt_retrying) break;
    const cancelled: std.Io.Timestamp = .now(io, .awake);
    _ = try session.cancel(.{});
    while (try session.next()) |_| {}
    // The queued wait saw its cancel and did not sleep its 585 ms.
    try testing.expect(cancelled.untilNow(io, .awake).toMilliseconds() < 400);
    const finished = session.get("r1").?;
    try testing.expectEqual(.cancelled, finished.status);
    try testing.expectEqualStrings("cancelled", finished.result.?.err);
}

/// What the weather tool saw, and what it returns.
const Weather = struct {
    answer: anyerror!zeptos.plugin.Result,
    calls: u32 = 0,
    input: [64]u8 = undefined,
    input_len: u32 = 0,
    call_id: [32]u8 = undefined,
    request_id: [8]u8 = undefined,

    const definition: zeptos.plugin.Tool = .{
        .name = "weather",
        .description = "Returns the weather in a city.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\"}}}",
        .effect = .external,
    };

    fn run(
        ctx: ?*anyopaque,
        call: zeptos.plugin.ToolCall,
    ) anyerror!zeptos.plugin.Result { // tidy: vtable
        const self: *Weather = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        // The weather fixture's input fits `input`, 64 bytes, or the slice below fails.
        std.debug.assert(call.input.len <= self.input.len);
        @memcpy(self.input[0..call.input.len], call.input);
        self.input_len = @intCast(call.input.len);
        @memcpy(self.call_id[0..call.call_id.len], call.call_id);
        @memcpy(self.request_id[0..call.request_id.len], call.request_id);
        return self.answer;
    }

    fn plugin(self: *Weather) zeptos.Plugin {
        return .{ .id = "tools", .tools = &.{definition}, .run = .{ .ctx = self, .call = run } };
    }
};

/// The weather exchange: the model calls `weather`, then answers from its result.
const Outcome = struct {
    arena: std.heap.ArenaAllocator,
    /// The last tool the first request offered.
    offered: []const u8,
    /// The tool result the second request sent.
    result: std.json.Value,
    message: []const u8,
    events: []const []const u8,

    fn deinit(self: *Outcome) void {
        self.arena.deinit();
    }
};

fn weatherExchange(
    plugins: []const zeptos.Plugin,
    permission_mode: zeptos.Client.PermissionMode,
    permit: ?zeptos.Client.Permit,
) !Outcome {
    var outcome: Outcome = .{
        .arena = .init(testing.allocator),
        .offered = "",
        .result = .null,
        .message = "",
        .events = &.{},
    };
    errdefer outcome.arena.deinit();
    const arena = outcome.arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var mock: Mock = try .start("anthropic/tool.json", record);
    {
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = plugins,
            // No workspace, so a tool no plugin declares gets the session's text, not the
            // workspace's.
            .defaults = &.{},
            .permission_mode = permission_mode,
            .permit = permit,
        });
        defer client.deinit();
        const session = try client.session(.{ .model = "claude-opus-5-5" });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "Weather in Paris?", .request_id = "r1" });
        var events: std.ArrayList([]const u8) = .empty;
        while (try session.next()) |event| switch (event.payload) {
            .tool_call => |p| try events.append(
                arena,
                try arena.print("call {s} {s}", .{ p.call_id, p.tool }),
            ),
            .tool_result => |p| try events.append(
                arena,
                try arena.print("result {s} {t} {s}", .{ p.call_id, p.status, p.result }),
            ),
            else => {},
        };
        outcome.events = events.items;
        outcome.message = try arena.dupe(u8, (try session.wait("r1")).result.?.ok.message);
    }

    const first = try recorded(arena, record, 0);
    const offered = first.object.get("tools").?.array.items;
    // A session without a workspace or a tool plugin offers no tools at all.
    outcome.offered = if (offered.len == 0)
        ""
    else
        offered[offered.len - 1].object.get("name").?.string;
    const second = try recorded(arena, record, 1);
    const messages = second.object.get("messages").?.array.items;
    outcome.result = messages[messages.len - 1].object.get("content").?.array.items[0];
    return outcome;
}

fn expectResult(result: std.json.Value, content: []const u8, is_error: bool) !void {
    try testing.expectEqualStrings("tool_result", result.object.get("type").?.string);
    try testing.expectEqualStrings("toolu_01Weather", result.object.get("tool_use_id").?.string);
    try testing.expectEqualStrings(content, result.object.get("content").?.string);
    // `is_error` is written on errors and on Bash results only, so a success has none.
    if (is_error) try testing.expect(
        result.object.get("is_error").?.bool,
    ) else try testing.expect(result.object.get("is_error") == null);
}

test "a host tool runs and its result goes into the next model call" {
    var weather: Weather = .{ .answer = .{ .text = "Sunny, 21C" } };
    var outcome = try weatherExchange(&.{weather.plugin()}, .bypass, null);
    defer outcome.deinit();

    try testing.expectEqual(1, weather.calls);
    // The input reaches the tool compact: the fixture's JSON without the spaces
    // the model streamed between tokens.
    try testing.expectEqualStrings("{\"city\":\"Paris\"}", weather.input[0..weather.input_len]);
    try testing.expectEqualStrings("toolu_01Weather", weather.call_id[0.."toolu_01Weather".len]);
    try testing.expectEqualStrings("r1", weather.request_id[0..2]);
    try testing.expectEqualStrings("weather", outcome.offered);
    try expectResult(outcome.result, "Sunny, 21C", false);
    try testing.expectEqualStrings("It is sunny in Paris.", outcome.message);
    try testing.expectEqual(2, outcome.events.len);
    try testing.expectEqualStrings("call toolu_01Weather weather", outcome.events[0]);
    try testing.expectEqualStrings(
        "result toolu_01Weather completed Sunny, 21C",
        outcome.events[1],
    );
}

test "the stream plugin returns deltas live with seq 0, and the other events keep gapless seqs" {
    // Each line is an event's seq, whether it is live, and its type, with a delta's text, written
    // by hand from tests/fixtures/anthropic/tool.json, whose tool input streams in two pieces.
    const cases = [_]struct { plugins: []const zeptos.Plugin, events: []const u8 }{
        .{
            .plugins = &.{zeptos.plugins.stream(.{ .tool_input = true })},
            .events = "0 input.accepted\n1 run.started\n0 live tool.input.delta {\"city\": \n0 " ++
                "live tool.input.delta \"Paris\"}\n2 tool.call\n3 tool.result\n0 live " ++
                "assistant.delta It is sunny in Paris.\n4 assistant.message\n5 run.completed\n",
        },
        .{
            .plugins = &.{zeptos.plugins.stream(.{})},
            .events = "0 input.accepted\n1 run.started\n2 tool.call\n3 tool.result\n0 live " ++
                "assistant.delta It is sunny in Paris.\n4 assistant.message\n5 run.completed\n",
        },
        .{
            .plugins = &.{},
            .events = "0 input.accepted\n1 run.started\n2 tool.call\n3 tool.result\n4 " ++
                "assistant.delta It is sunny in Paris.\n5 assistant.message\n6 run.completed\n",
        },
    };
    for (cases) |case| {
        var weather: Weather = .{ .answer = .{ .text = "Sunny, 21C" } };
        var plugins: [2]zeptos.Plugin = undefined;
        plugins[0] = weather.plugin();
        for (case.plugins) |p| plugins[1] = p;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const record = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        defer testing.allocator.free(record);
        var mock: Mock = try .start("anthropic/tool.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = plugins[0 .. 1 + case.plugins.len],
        });
        defer client.deinit();
        const session = try client.session(.{ .model = "claude-opus-5-5" });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "Weather in Paris?", .request_id = "r1" });
        var lines: std.ArrayList(u8) = .empty;
        defer lines.deinit(testing.allocator);
        while (try session.next()) |event| {
            try lines.print(
                testing.allocator,
                "{d} {s}",
                .{ event.seq, if (event.live) "live " else "" },
            );
            // The tag names here are the wire names with `_` for `.`.
            for (@tagName(event.payload)) |c| try lines.append(
                testing.allocator,
                if (c == '_') '.' else c,
            );
            switch (event.payload) {
                .assistant_delta => |d| try lines.print(testing.allocator, " {s}", .{d.text}),
                .tool_input_delta => |d| try lines.print(testing.allocator, " {s}", .{d.text}),
                else => {},
            }
            try lines.append(testing.allocator, '\n');
        }
        try testing.expectEqualStrings(case.events, lines.items);
    }
}

test "a tool's error reaches the model as an error result, and an undeclared tool gets one too" {
    var weather: Weather = .{ .answer = error.WeatherServiceDown };
    var thrown = try weatherExchange(&.{weather.plugin()}, .bypass, null);
    defer thrown.deinit();
    try expectResult(thrown.result, "WeatherServiceDown", true);

    var missing = try weatherExchange(&.{}, .bypass, null);
    defer missing.deinit();
    try testing.expect(!std.mem.eql(u8, "weather", missing.offered));
    try expectResult(missing.result, "No tool named weather is available.", true);
}

test "in ask mode, the permit decides whether a tool runs" {
    const Deny = struct {
        fn call(_: ?*anyopaque, tool: zeptos.plugin.ToolCall) ?[]const u8 {
            return if (std.mem.eql(u8, tool.name, "weather")) "Not in Paris." else null;
        }
    };
    const Allow = struct {
        fn call(_: ?*anyopaque, _: zeptos.plugin.ToolCall) ?[]const u8 {
            return null;
        }
    };

    var denied: Weather = .{ .answer = .{ .text = "Sunny, 21C" } };
    var deny = try weatherExchange(&.{denied.plugin()}, .ask, .{ .call = Deny.call });
    defer deny.deinit();
    try testing.expectEqual(0, denied.calls);
    try expectResult(deny.result, "Not in Paris.", true);

    var unasked: Weather = .{ .answer = .{ .text = "Sunny, 21C" } };
    var none = try weatherExchange(&.{unasked.plugin()}, .ask, null);
    defer none.deinit();
    try testing.expectEqual(0, unasked.calls);
    try expectResult(
        none.result,
        "No permit handler is configured, so this call was denied.",
        true,
    );

    var allowed: Weather = .{ .answer = .{ .text = "Sunny, 21C" } };
    var allow = try weatherExchange(&.{allowed.plugin()}, .ask, .{ .call = Allow.call });
    defer allow.deinit();
    try testing.expectEqual(1, allowed.calls);
    try expectResult(allow.result, "Sunny, 21C", false);
}

/// Runs the model's `echo hi` Bash call on a client with `plugins`, and `defaults` unless null,
/// and returns the result the model read and the working directory the harness named.
fn bashEcho(
    arena: std.mem.Allocator,
    plugins: []const zeptos.Plugin,
    defaults: ?[]const zeptos.Plugin,
) !struct { result: []const u8, workdir: []const u8 } {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var result: []const u8 = "";
    var mock: Mock = try .start("zeptos/bash-echo.json", record);
    {
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client_options: zeptos.Client.Options = .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = plugins,
        };
        if (defaults) |d| client_options.defaults = d;
        var client: zeptos.Client = try .init(testing.allocator, io, client_options);
        defer client.deinit();
        const session = try client.session(.{ .orchestration = .direct, .model = "custom-claude" });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "say hi", .request_id = "r1" });
        while (try session.next()) |event| if (event.payload == .tool_result) {
            result = try arena.dupe(u8, event.payload.tool_result.result);
        };
        try testing.expectEqual(.completed, (try session.wait("r1")).status);
    }
    const first = try std.json.Stringify.valueAlloc(arena, try recorded(arena, record, 0), .{});
    const marker = "Primary working directory: ";
    // A session without a workspace describes no machine.
    const at = std.mem.indexOf(u8, first, marker) orelse
        return .{ .result = result, .workdir = "" };
    const rest = first[at + marker.len ..];
    return .{ .result = result, .workdir = rest[0..std.mem.indexOf(u8, rest, "\\n").?] };
}

test "a client gives each session the default workspace unless a plugin replaces it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "a", .default_dir);
    try tmp.dir.createDir(io, "b", .default_dir);
    const a = try tmp.dir.realPathFileAlloc(io, "a", arena);
    const b = try tmp.dir.realPathFileAlloc(io, "b", arena);
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    var weather: Weather = .{ .answer = .{ .text = "" } };

    // The default workspace runs the call in the current directory, beside other plugins.
    const default = try bashEcho(arena, &.{}, null);
    try testing.expectEqualStrings("hi", default.result);
    try testing.expectEqualStrings(cwd, default.workdir);
    try testing.expectEqualStrings("hi", (try bashEcho(arena, &.{weather.plugin()}, null)).result);
    // A plugin's workspace replaces the default's, and a plugin with its id replaces it.
    const replaced = try bashEcho(
        arena,
        &.{.{ .id = "sandbox", .workspace = .{ .root = b } }},
        &.{zeptos.plugins.workspace(.{ .root = a })},
    );
    try testing.expectEqualStrings("hi", replaced.result);
    try testing.expectEqualStrings(b, replaced.workdir);
    const removed = try bashEcho(arena, &.{.{ .id = "workspace" }}, null);
    try testing.expectEqualStrings("No tool named Bash is available.", removed.result);
    try testing.expectEqualStrings("", removed.workdir);
    // No defaults, as TypeScript's `zeptos/lite`.
    const lite = try bashEcho(arena, &.{}, &.{});
    try testing.expectEqualStrings("No tool named Bash is available.", lite.result);
    try testing.expectEqualStrings("", lite.workdir);
}

test "a client refuses plugins that conflict" {
    var weather: Weather = .{ .answer = .{ .text = "" } };
    const providers = &.{zeptos.providers.anthropic(.{})};
    try testing.expectError(
        error.ToolConflict,
        zeptos.Client.init(
            testing.allocator,
            io,
            .{
                .providers = providers,
                .plugins = &.{
                    weather.plugin(),
                    .{
                        .id = "more",
                        .tools = &.{Weather.definition},
                        .run = .{ .call = Weather.run },
                    },
                },
            },
        ),
    );
    try testing.expectError(
        error.PluginConflict,
        zeptos.Client.init(
            testing.allocator,
            io,
            .{ .providers = providers, .plugins = &.{ weather.plugin(), weather.plugin() } },
        ),
    );
    try testing.expectError(
        error.WorkspaceConflict,
        zeptos.Client.init(
            testing.allocator,
            io,
            .{
                .providers = providers,
                .plugins = &.{
                    zeptos.plugins.workspace(.{ .root = "." }),
                    .{ .id = "other", .workspace = .{ .root = "." } },
                },
            },
        ),
    );
    // Nothing could reach a named hand without a description beside one without an id.
    const own = zeptos.plugins.hand(.{ .command = "true" });
    const named = zeptos.plugins.hand(.{ .command = "true", .id = "mac" });
    for ([_][2]zeptos.plugin.Plugin{ .{ own, named }, .{ named, own } }) |pair|
        try testing.expectError(
            error.WorkspaceConflict,
            zeptos.Client.init(testing.allocator, io, .{ .providers = providers, .plugins = &pair }),
        );
    try testing.expectError(
        error.StreamConflict,
        zeptos.Client.init(
            testing.allocator,
            io,
            .{
                .providers = providers,
                .plugins = &.{
                    zeptos.plugins.stream(.{}),
                    .{ .id = "other", .stream = .{ .tool_input = true } },
                },
            },
        ),
    );
    try testing.expectError(
        error.SandboxConflict,
        zeptos.Client.init(
            testing.allocator,
            io,
            .{
                .providers = providers,
                .plugins = &.{
                    zeptos.plugins.sandbox(.{}),
                    .{ .id = "other", .sandbox = .{ .interrupt_checks = 0 } },
                },
            },
        ),
    );
    try testing.expectError(
        error.MissingRun,
        zeptos.Client.init(
            testing.allocator,
            io,
            .{
                .providers = providers,
                .plugins = &.{.{ .id = "bare", .tools = &.{Weather.definition} }},
            },
        ),
    );
    try testing.expectError(
        error.PluginConflict,
        zeptos.Client.init(
            testing.allocator,
            io,
            .{ .providers = providers, .defaults = &.{ weather.plugin(), weather.plugin() } },
        ),
    );
    var empty: zeptos.Client = try .init(testing.allocator, io, .{ .providers = &.{} });
    defer empty.deinit();
    try testing.expectError(error.NoProvider, empty.session(.{}));
    var one: zeptos.Client = try .init(testing.allocator, io, .{ .providers = providers });
    defer one.deinit();
    try testing.expectError(error.UnknownProvider, one.session(.{ .provider = "openai" }));
}

test "a command moved to the background holds the request until its notice reaches the model" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "work", .default_dir);
    try tmp.dir.createDir(io, "record", .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const record = try tmp.dir.realPathFileAlloc(io, "record", arena);
    // The workspace writes task files under `/tmp/zeptos/<session>` without a `TMPDIR`.
    var id_bytes: [8]u8 = undefined;
    io.random(&id_bytes);
    const session_id = try arena.print("sdk-{x}", .{&id_bytes});
    const tasks_dir = try arena.print("/tmp/zeptos/{s}", .{session_id});
    defer std.Io.Dir.cwd().deleteTree(io, tasks_dir) catch {};

    // `echo start; sleep 5; echo end` with a 1,000 ms timeout moves to the background, the model
    // answers `Waiting.`, and the hold waits for the end, whose notice continues the turn.
    var mock: Mock = try .start("zeptos/bash-moved.json", record);
    {
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        });
        defer client.deinit();
        const session = try client.session(.{
            .orchestration = .direct,
            .id = session_id,
            .model = "claude-opus-5-5",
        });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "go", .request_id = "r1" });
        const finished = try session.wait("r1");
        try testing.expectEqual(.completed, finished.status);
        try testing.expectEqualStrings("Done.", finished.result.?.ok.message);
    }

    // The request after `Waiting.` ends with one user message per notice, the held shape.
    const third = try recorded(arena, record, 2);
    const messages = third.object.get("messages").?.array.items;
    const last = messages[messages.len - 1].object;
    try testing.expectEqualStrings("user", last.get("role").?.string);
    const text = last.get("content").?.array.items[0].object.get("text").?.string;
    try testing.expect(
        std.mem.startsWith(u8, text, "<system-reminder>\n[SYSTEM NOTIFICATION - NOT USER INPUT]\n"),
    );
    try testing.expect(
        std.mem.indexOf(u8, text, "<tool-use-id>toolu_01Move</tool-use-id>\n") != null,
    );
    try testing.expect(std.mem.indexOf(u8, text, "<status>completed</status>\n") != null);
    try testing.expect(
        std.mem.endsWith(
            u8,
            text,
            "completed (exit code " ++
                "0)</summary>\n</task-notification>\nOutput:\nstart\nend\n</system-reminder>",
        ),
    );

    // The task file keeps the output and ends with the exit line.
    const from = std.mem.indexOf(u8, text, "<output-file>").? + "<output-file>".len;
    const path = text[from..][0..std.mem.indexOf(u8, text[from..], "</output-file>").?];
    try testing.expect(std.mem.startsWith(u8, path, tasks_dir));
    const file = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 16));
    try testing.expectEqualStrings("start\nend\n\n[exited with code 0]\n", file);
}

test "a request sent while another runs waits, can be replaced, then starts after it with the whole conversation" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var mock: Mock = try .start("anthropic/two-turns.json", record);
    {
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(
            testing.allocator,
            io,
            .{ .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })} },
        );
        defer client.deinit();
        const session = try client.session(.{ .model = "claude-opus-5-5", .harness = .plain });
        defer session.deinit();

        try testing.expectEqual(
            .running,
            (try session.send(.{ .prompt = "ping", .request_id = "r1" })).status,
        );
        try testing.expectEqual(
            .queued,
            (try session.send(.{ .prompt = "again", .request_id = "r2" })).status,
        );
        // A resend of the queued id returns it as it is.
        try testing.expectEqual(
            .queued,
            (try session.send(.{ .prompt = "again", .request_id = "r2" })).status,
        );
        // An edit of the queued request applies once per edit id, and a running one is not queued.
        try testing.expectEqual(
            .replaced,
            try session.replace(.{ .edit_id = "e1", .prompt = "once more", .request_id = "r2" }),
        );
        try testing.expectEqual(
            .replaced,
            try session.replace(.{ .edit_id = "e1", .prompt = "once more", .request_id = "r2" }),
        );
        try testing.expectEqual(
            .conflict,
            try session.replace(.{ .edit_id = "e1", .prompt = "other", .request_id = "r2" }),
        );
        try testing.expectEqual(
            .not_queued,
            try session.replace(.{ .edit_id = "e2", .prompt = "hi", .request_id = "r1" }),
        );

        // `r2` waits until r1 ends: its first event after `queued` is `running`, after r1's end.
        // Each command polls the engine, so r1 starts before r2 is sent, as in TypeScript.
        var order: std.ArrayList(u8) = .empty;
        while (try session.next()) |event| {
            const tag = std.meta.activeTag(event.payload);
            if (tag == .assistant_delta or tag == .assistant_message) continue;
            try order.print(arena, "{s}@{s} ", .{ @tagName(tag), event.request_id });
        }
        try testing.expectEqualStrings(
            "input_accepted@r1 run_started@r1 queued@r2 run_completed@r1 running@r2 " ++
                "input_accepted@r2 run_started@r2 run_completed@r2 ",
            order.items,
        );
        try testing.expectEqualStrings(
            "Hello from zeptos.",
            session.get("r1").?.result.?.ok.message,
        );
        try testing.expectEqualStrings("Hello again.", session.get("r2").?.result.?.ok.message);
    }

    // The second request holds the first turn, then the queued prompt as replaced.
    const second = try recorded(arena, record, 1);
    const messages = second.object.get("messages").?.array.items;
    try testing.expectEqual(3, messages.len);
    try testing.expectEqualStrings(
        "once more",
        messages[2].object.get("content").?.array.items[0].object.get("text").?.string,
    );
}

test "a model set while a request runs a tool starts with the next request, and the running one keeps its own" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "work", .default_dir);
    try tmp.dir.createDir(io, "record", .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const record = try tmp.dir.realPathFileAlloc(io, "record", arena);

    // A Bash call, then `First done.`, then `Second done.` for the queued request.
    var mock: Mock = try .start("zeptos/queue-follow.json", record);
    {
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        });
        defer client.deinit();
        const session = try client.session(.{
            .orchestration = .direct,
            .model = "claude-opus-5-5",
        });
        defer session.deinit();

        _ = try session.send(.{ .prompt = "Run the slow check", .request_id = "first" });
        while (try session.next()) |event| if (event.payload == .tool_call) break;
        try session.settings(.{ .model = "claude-sonnet-5-5" });
        try testing.expectError(error.InvalidCommand, session.settings(.{ .model = "" }));
        try testing.expectEqual(
            .queued,
            (try session.send(.{ .prompt = "Then summarize it", .request_id = "second" })).status,
        );
        _ = try session.wait("second");
        try testing.expectEqualStrings("claude-opus-5-5", session.get("first").?.result.?.ok.model);
        try testing.expectEqualStrings(
            "claude-sonnet-5-5",
            session.get("second").?.result.?.ok.model,
        );
    }

    // The first request's tool round keeps its model, and only the second request's call changes.
    for ([_][]const u8{ "claude-opus-5-5", "claude-opus-5-5", "claude-sonnet-5-5" }, 0..) |want, i|
        try testing.expectEqualStrings(
            want,
            (try recorded(arena, record, @intCast(i))).object.get("model").?.string,
        );
    // The second call carries the first request's turn in full: its prompt and the environment,
    // the Bash call and its result, `First done.`, then the second prompt and the environment
    // again, which names the new model.
    const messages = (try recorded(arena, record, 2)).object.get("messages").?.array.items;
    try testing.expectEqual(7, messages.len);
    try testing.expectEqualStrings(
        "Then summarize it",
        messages[5].object.get("content").?.array.items[0].object.get("text").?.string,
    );
    try testing.expectEqualStrings("system", messages[6].object.get("role").?.string);
    try testing.expect(
        std.mem.indexOf(
            u8,
            messages[6].object.get("content").?.array.items[0].object.get("text").?.string,
            "You are powered by the model claude-sonnet-5-5.",
        ) != null,
    );
}

test "only the first prompt after a switch names the new model" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var mock: Mock = try .start("anthropic/three-turns.json", record);
    {
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(
            testing.allocator,
            io,
            .{ .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })} },
        );
        defer client.deinit();
        const session = try client.session(.{
            .orchestration = .direct,
            .model = "claude-opus-5-5",
        });
        defer session.deinit();
        _ = try session.wait((try session.send(.{ .prompt = "ping" })).id);
        try session.settings(.{ .model = "claude-sonnet-5-5" });
        _ = try session.wait((try session.send(.{ .prompt = "again" })).id);
        _ = try session.wait((try session.send(.{ .prompt = "and once more" })).id);
    }

    // The third call's roles: the first prompt and its environment, a reply, the second prompt
    // and the environment of the new model, a reply, and the third prompt alone.
    const messages = (try recorded(arena, record, 2)).object.get("messages").?.array.items;
    var roles: std.ArrayList(u8) = .empty;
    for (messages) |message| try roles.print(arena, "{s} ", .{message.object.get("role").?.string});
    try testing.expectEqualStrings(
        "user system assistant user system assistant user ",
        roles.items,
    );
    try testing.expect(
        std.mem.indexOf(
            u8,
            messages[1].object.get("content").?.array.items[0].object.get("text").?.string,
            "You are powered by the model claude-opus-5-5.",
        ) != null,
    );
    try testing.expect(
        std.mem.indexOf(
            u8,
            messages[4].object.get("content").?.array.items[0].object.get("text").?.string,
            "You are powered by the model claude-sonnet-5-5.",
        ) != null,
    );
}

test "a harness switch reads the rules again in the new harness's form" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "claude", "codex", "work/.git" }) |dir| try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "work/AGENTS.md", .data = "Use tabs.\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "work/CLAUDE.md", .data = "Use spaces.\n" });
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const claude = try tmp.dir.realPathFileAlloc(io, "claude", arena);
    const codex = try tmp.dir.realPathFileAlloc(io, "codex", arena);
    {
        var first: Mock = try .startIn("script", "anthropic/hello.json", claude);
        defer first.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var second: Mock = try .start("zeptos/codex-ping.json", codex);
        defer second.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{
                zeptos.providers.anthropic(.{ .base_url = first.url() }),
                zeptos.providers.openai(.{ .base_url = second.url() }),
            },
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work, .rules = true })},
        });
        defer client.deinit();
        const session = try client.session(.{
            .orchestration = .direct,
            .model = "custom-claude",
        });
        defer session.deinit();
        _ = try session.wait((try session.send(.{ .prompt = "ping" })).id);
        try session.settings(.{ .harness = .codex, .model = "custom-gpt", .provider = "openai" });
        _ = try session.wait((try session.send(.{ .prompt = "ping" })).id);
        try session.settings(.{
            .harness = .plain,
            .model = "custom-claude",
            .provider = "anthropic",
        });
        _ = try session.wait((try session.send(.{ .prompt = "ping" })).id);
    }

    // The plain harness sends no rules, and the transcript it starts on names none either.
    const last = try std.json.Stringify.valueAlloc(arena, try recorded(arena, claude, 1), .{});
    try testing.expect(std.mem.indexOf(u8, last, "ping") != null);
    try testing.expect(std.mem.indexOf(u8, last, "Use tabs.") == null);
    try testing.expect(std.mem.indexOf(u8, last, "Use spaces.") == null);

    const before = (try recorded(arena, claude, 0)).object.get("system").?.array.items;
    const rules = before[before.len - 1].object.get("text").?.string;
    try testing.expect(std.mem.endsWith(u8, rules, "\n\nUse spaces.\n</system-reminder>"));
    const want = try arena.print(
        "# AGENTS.md instructions for {s}\n\n<INSTRUCTIONS>\nUse tabs.\n\n</INSTRUCTIONS>",
        .{work},
    );
    var found: u32 = 0;
    for ((try recorded(arena, codex, 0)).object.get("input").?.array.items) |item| {
        const content = item.object.get("content") orelse continue;
        const text = content.array.items[0].object.get("text").?.string;
        if (std.mem.eql(u8, text, want)) found += 1;
        try testing.expect(!std.mem.startsWith(u8, text, "<system-reminder>"));
    }
    try testing.expectEqual(1, found);
}

test "shared skills reach each harness as one list, with every skill in it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work/.git");
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    var want: std.ArrayList(u8) = .empty;
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ ".agents/skills/lint", "description: Fix lint reports", "lint: Fix lint reports" },
        .{ ".agents/skills/web/deploy", "description: Deploy it", "deploy: Deploy it" },
        .{ ".claude/skills/lint", "description: The second of its name", "" },
        .{ ".claude/skills/review", "description: Review a change", "review: Review a change" },
        .{ ".claude/skills/secret", "disable-model-invocation: true", "" },
        .{ ".codex/skills/notes", "description: Take notes", "notes: Take notes" },
    }) |skill| {
        const path = try arena.print("work/{s}", .{skill[0]});
        try tmp.dir.createDirPath(io, path);
        try tmp.dir.writeFile(io, .{
            .sub_path = try arena.print("{s}/SKILL.md", .{path}),
            .data = try arena.print("---\n{s}\n---\nDo it.\n", .{skill[1]}),
        });
        if (skill[2].len > 0) try want.print(
            arena,
            "\\n- {s} (file: {s}/{s}/SKILL.md)",
            .{ skill[2], work, skill[0] },
        );
    }
    for ([_]zeptos.Session.Harness{ .claude, .codex, .generic }) |harness| {
        const sent = try sentSkills(arena, &tmp, harness, work);
        try testing.expect(std.mem.indexOf(u8, sent, want.items) != null);
        try testing.expect(std.mem.indexOf(u8, sent, "The second of its name") == null);
        try testing.expect(std.mem.indexOf(u8, sent, "skills/secret") == null);
    }

    // 20 more skills take 10,000 bytes with whole descriptions, and a list holds 8,000. Shorter
    // descriptions keep each skill in it.
    const long: [400]u8 = @splat('x');
    for (0..20) |i| {
        const path = try arena.print("work/.claude/skills/many-{d}", .{i});
        try tmp.dir.createDirPath(io, path);
        try tmp.dir.writeFile(io, .{
            .sub_path = try arena.print("{s}/SKILL.md", .{path}),
            .data = try arena.print("---\ndescription: {s}\n---\n", .{&long}),
        });
    }
    const sent = try sentSkills(arena, &tmp, .codex, work);
    for (0..20) |i| {
        const line = try arena.print("\\n- many-{d}: xxx", .{i});
        try testing.expect(std.mem.indexOf(u8, sent, line) != null);
    }
    try testing.expect(std.mem.indexOf(u8, sent, &long) == null);
    try testing.expect(std.mem.indexOf(u8, sent, "omitted from this bounded") == null);
}

/// The first request of a session on `harness` with shared skills, as JSON.
fn sentSkills(
    arena: std.mem.Allocator,
    tmp: *testing.TmpDir,
    harness: zeptos.Session.Harness,
    work: []const u8,
) ![]const u8 {
    const name = try arena.print("record-{t}", .{harness});
    try tmp.dir.deleteTree(io, name);
    try tmp.dir.createDirPath(io, name);
    const record = try tmp.dir.realPathFileAlloc(io, name, arena);
    {
        var mock: Mock = try .start(switch (harness) {
            .claude => "anthropic/hello.json",
            .codex => "zeptos/codex-ping.json",
            else => "zeptos/generic-ping.json",
        }, record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{switch (harness) {
                .claude => zeptos.providers.anthropic(.{ .base_url = mock.url() }),
                .codex => zeptos.providers.openai(.{ .base_url = mock.url() }),
                else => zeptos.providers.openaiCompatible(.{ .base_url = mock.url() }),
            }},
            .plugins = &.{zeptos.plugins.workspace(.{
                .root = work,
                .rules = true,
                .shared_skills = true,
            })},
        });
        defer client.deinit();
        const session = try client.session(.{ .harness = harness, .model = "custom-model" });
        defer session.deinit();
        _ = try session.wait((try session.send(.{ .prompt = "ping" })).id);
    }
    return std.json.Stringify.valueAlloc(arena, try recorded(arena, record, 0), .{});
}

test "a session opens on more rules than one load reads, and skips the files past the bound" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const rules = "work/.claude/rules";
    for ([_][]const u8{ "record", "work/.git", rules }) |dir| try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "work/CLAUDE.md", .data = "Use tabs.\n" });
    // 32 files of 256 KiB fill the 8 MiB of one load. Each is for some paths, so none is sent.
    const large = try arena.alloc(u8, 256 << 10);
    @memset(large, 'x');
    const front = "---\npaths: web/**\n---\n";
    @memcpy(large[0..front.len], front);
    for (0..32) |i| {
        const path = try arena.print("{s}/a{d:0>2}.md", .{ rules, i });
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = large });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = rules ++ "/last.md", .data = "Not read.\n" });
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const record = try tmp.dir.realPathFileAlloc(io, "record", arena);
    {
        var mock: Mock = try .start("anthropic/hello.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work, .rules = true })},
        });
        defer client.deinit();
        const session = try client.session(.{ .model = "custom-claude" });
        defer session.deinit();
        _ = try session.wait((try session.send(.{ .prompt = "ping" })).id);
    }

    const system = (try recorded(arena, record, 0)).object.get("system").?.array.items;
    const text = system[system.len - 1].object.get("text").?.string;
    try testing.expect(std.mem.endsWith(u8, text, "\n\nUse tabs.\n</system-reminder>"));
}

test "xai runs a model on grok until the session names generic, and never on codex" {
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{ zeptos.providers.xai(.{}), zeptos.providers.groq(.{}) },
    });
    defer client.deinit();
    for ([_]?zeptos.Session.Harness{ null, .generic }, [_]zeptos.Session.Harness{
        .grok,
        .generic,
    }) |named, runs| {
        const session = try client.session(.{ .model = "grok-4.7", .harness = named });
        defer session.deinit();
        try testing.expectEqual(runs, session.harness);
    }
    for ([_][]const u8{ "xai", "groq" }, [_]zeptos.Session.Harness{ .codex, .grok }) |id, harness|
        try testing.expectError(error.HarnessUnavailable, client.session(.{
            .provider = id,
            .model = "grok-4.7",
            .harness = harness,
        }));
}

test "a session saved on generic at xai refuses to reopen on grok, and goes on when it names generic" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena_state.allocator());
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var mock: Mock = try .start("zeptos/generic-ping.json", record);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.xai(.{ .api_key = "test-key", .base_url = mock.url() })},
        .store = memory.store(),
    });
    defer client.deinit();
    const saved: zeptos.Session.Options = .{ .id = "s1", .model = "grok-4.7", .harness = .generic };
    {
        const session = try client.session(saved);
        defer session.deinit();
        const first = try session.wait((try session.send(.{ .prompt = "ping" })).id);
        try testing.expectEqualStrings("pong", first.result.?.ok.message);
    }
    var unnamed = saved;
    unnamed.harness = null;
    try testing.expectError(error.Conflict, client.session(unnamed));
    // The refusal changes nothing in the store.
    const again = try client.session(saved);
    defer again.deinit();
    try testing.expectEqual(.generic, again.harness);
}

test "a session that moves between the grok and codex harnesses sends neither vendor the other's reasoning or tool calls" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "work", "xai", "openai", "back" }) |name|
        try tmp.dir.createDir(io, name, .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const xai_record = try tmp.dir.realPathFileAlloc(io, "xai", arena);
    const openai_record = try tmp.dir.realPathFileAlloc(io, "openai", arena);
    const back_record = try tmp.dir.realPathFileAlloc(io, "back", arena);

    var grok: Mock = try .start("zeptos/grok-host-tool.json", xai_record);
    var gpt: Mock = try .start("zeptos/codex-ping.json", openai_record);
    var again: Mock = try .start("zeptos/grok-ping.json", back_record);
    {
        defer for ([_]*Mock{ &grok, &gpt, &again }) |mock| mock.stop() catch |err|
            std.debug.panic("zeptos-mock: {t}", .{err});
        const back = zeptos.Provider.define(.{
            .id = "back",
            .base_url = "https://api.x.ai/v1",
            .protocol = .@"openai-responses",
            .responses_harness = .grok,
        })(.{ .api_key = "test-key", .base_url = again.url() });
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{
                zeptos.providers.xai(.{ .api_key = "test-key", .base_url = grok.url() }),
                zeptos.providers.openai(.{ .api_key = "test-key", .base_url = gpt.url() }),
                back,
            },
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        });
        defer client.deinit();
        const session = try client.session(.{
            .orchestration = .direct,
            .model = "grok-4.7",
            .harness = .grok,
        });
        defer session.deinit();
        _ = try session.wait((try session.send(.{ .prompt = "weather?" })).id);
        try session.settings(.{ .model = "custom-gpt", .harness = .codex, .provider = "openai" });
        _ = try session.wait((try session.send(.{ .prompt = "ping" })).id);
        try session.settings(.{ .model = "grok-4.7", .harness = .grok, .provider = "back" });
        const last = try session.wait((try session.send(.{ .prompt = "and again" })).id);
        try testing.expectEqualStrings("pong", last.result.?.ok.message);
    }

    // Each request after a switch holds the earlier turns as text, and no item another vendor
    // encrypted or a tool the harness does not offer.
    for ([_][]const u8{ openai_record, back_record }, [_][]const u8{ "Sunny.", "pong" }) |dir, said| {
        const input = (try recorded(arena, dir, 0)).object.get("input").?;
        for (input.array.items) |item| {
            const kind = item.object.get("type") orelse continue;
            try testing.expectEqualStrings("message", kind.string);
        }
        const text = try std.json.Stringify.valueAlloc(arena, input, .{});
        try testing.expect(std.mem.indexOf(u8, text, said) != null);
        try testing.expect(std.mem.indexOf(u8, text, "weather?") != null);
        try testing.expectEqual(null, std.mem.indexOf(u8, text, "encrypted_content"));
    }
}

test "a request steered during a tool round goes into the next model call and ends steered" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "work", .default_dir);
    try tmp.dir.createDir(io, "record", .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const record = try tmp.dir.realPathFileAlloc(io, "record", arena);

    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();

    var mock: Mock = try .start("zeptos/bash-echo.json", record);
    {
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
            .store = memory.store(),
        });
        defer client.deinit();
        const session = try client.session(.{ .id = "s1", .model = "custom-claude" });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "say hi", .request_id = "r1" });
        // An id the session never sent is not queued.
        try testing.expectEqual(.not_queued, try session.steer("r9"));

        // The tool call is announced before it runs, so a steer sent then lands in its round.
        while (try session.next()) |event| if (event.payload == .tool_call) break;
        try testing.expectEqual(
            .queued,
            (try session.send(
                .{ .prompt = "also say bye", .request_id = "r2", .steer = true },
            )).status,
        );
        try testing.expectEqual(.steered, try session.steer("r2"));
        var steered_index: ?u32 = null;
        while (try session.next()) |event| if (event.payload == .run_steered) {
            try testing.expectEqualStrings("r1", event.request_id);
            try testing.expectEqualStrings("r2", event.payload.run_steered.message_id);
            try testing.expectEqual(@as(u64, 12), event.payload.run_steered.instruction_bytes);
            steered_index = event.payload.run_steered.steer_index;
        };
        try testing.expectEqual(@as(?u32, 1), steered_index);
        try testing.expectEqual(.completed, session.get("r1").?.status);
        const r2 = session.get("r2").?;
        try testing.expectEqual(.cancelled, r2.status);
        try testing.expect(r2.steered);
        session.close();

        // A session opened again on the store takes both requests back from the log: a resend
        // returns each as it ended and runs nothing, which the scripted mock would refuse.
        const again = try client.session(.{ .id = "s1", .model = "custom-claude" });
        defer again.deinit();
        const resent = try again.send(.{ .prompt = "also say bye", .request_id = "r2" });
        try testing.expectEqual(.cancelled, resent.status);
        try testing.expect(resent.steered);
        try testing.expectEqualStrings("cancelled", resent.result.?.err);
        const first = try again.send(.{ .prompt = "say hi", .request_id = "r1" });
        try testing.expectEqual(.completed, first.status);
        try testing.expectEqualStrings(
            session.get("r1").?.result.?.ok.message,
            first.result.?.ok.message,
        );
        try testing.expectEqual(@as(?zeptos.Event, null), try again.next());
    }

    // The steer follows the tool result as its own user message, as in
    // `tests/golden/claude-tui-steer/req-1.json`. Only two model calls ran.
    const second = try recorded(arena, record, 1);
    const messages = second.object.get("messages").?.array.items;
    const result = messages[messages.len - 2].object.get("content").?.array.items[0].object;
    try testing.expectEqualStrings("tool_result", result.get("type").?.string);
    const last = messages[messages.len - 1].object;
    try testing.expectEqualStrings("user", last.get("role").?.string);
    const blocks = last.get("content").?.array.items;
    try testing.expectEqual(1, blocks.len);
    try testing.expectEqualStrings("also say bye", blocks[0].object.get("text").?.string);
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(io, try arena.print("{s}/req-2.json", .{record}), .{}),
    );
}

test "a session past custom-claude's threshold compacts before the next model call" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "work", .default_dir);
    try tmp.dir.createDir(io, "record", .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const record = try tmp.dir.realPathFileAlloc(io, "record", arena);
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("TMPDIR", try tmp.dir.realPathFileAlloc(io, ".", arena));

    // The Bash reply reports 170,000 input tokens, past 167,000 of custom-claude's 200,000.
    var mock: Mock = try .start("zeptos/compact-auto.json", record);
    {
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
            .environ_map = &environ,
        });
        defer client.deinit();
        const session = try client.session(.{ .orchestration = .direct, .model = "custom-claude" });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "go", .request_id = "r1" });
        var started: ?@FieldType(zeptos.event.Payload, "model_compaction_started") = null;
        var completed: ?@FieldType(zeptos.event.Payload, "model_compaction_completed") = null;
        while (try session.next()) |event| switch (event.payload) {
            .model_compaction_started => |p| started = p,
            .model_compaction_completed => |p| completed = p,
            else => {},
        };
        try testing.expectEqual(@as(u32, 1), started.?.after_model_call_index);
        try testing.expectEqual(@as(u64, 167_000), started.?.auto_compact_token_limit);
        try testing.expectEqual(@as(u32, 1), completed.?.after_model_call_index);
        try testing.expectEqual(
            zeptos.event.CompactionUsage{
                .input_tokens = 170_000,
                .cache_creation_input_tokens = 0,
                .cache_read_input_tokens = 0,
                .output_tokens = 40,
            },
            completed.?.usage,
        );
        const finished = try session.wait("r1");
        try testing.expectEqual(.completed, finished.status);
        try testing.expectEqualStrings("Done.", finished.result.?.ok.message);
    }
    // The model call after the summary starts with it, and the round follows.
    const third = try recorded(arena, record, 2);
    const messages = third.object.get("messages").?.array.items;
    try testing.expectEqual(3, messages.len);
    try testing.expect(
        std.mem.startsWith(
            u8,
            messages[0].object.get("content").?.array.items[0].object.get("text").?.string,
            "This session is being continued",
        ),
    );
    try testing.expectEqualStrings(
        "tool_use",
        messages[1].object.get("content").?.array.items[0].object.get("type").?.string,
    );
}

test "compact summarizes a quiet session and refuses while a request runs, and a session window replaces the client window" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "record", .default_dir);
    const record = try tmp.dir.realPathFileAlloc(io, "record", arena);

    var mock: Mock = try .start("anthropic/compact.json", record);
    {
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .compaction = .{ .window_tokens = 400_000 },
        });
        defer client.deinit();
        const session = try client.session(.{ .compaction = .{ .window_tokens = 100_000 } });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "Say hello", .request_id = "r1" });
        try testing.expectEqual(.busy, try session.compact());
        _ = try session.wait("r1");
        try testing.expectEqual(.compacted, try session.compact());
    }
    // The opus model asks the API to summarize.
    const second = try recorded(arena, record, 1);
    try testing.expectEqualStrings(
        "summarize",
        second.object.get("compaction").?.object.get("type").?.string,
    );
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(io, try arena.print("{s}/req-2.json", .{record}), .{}),
    );

    // A window of 1,000,000 tokens, the session's over the client's, puts the Bash reply's
    // 170,000 under the limit, so its result goes to the model with no summary call before it.
    try tmp.dir.createDir(io, "wide", .default_dir);
    const wide = try tmp.dir.realPathFileAlloc(io, "wide", arena);
    var auto: Mock = try .start("zeptos/compact-auto.json", wide);
    {
        defer auto.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = auto.url() })},
            .compaction = .{ .window_tokens = 100_000 },
        });
        defer client.deinit();
        const session = try client.session(
            .{ .model = "custom-claude", .compaction = .{ .window_tokens = 1_000_000 } },
        );
        defer session.deinit();
        _ = try session.send(.{ .prompt = "go", .request_id = "r1" });
        while (try session.next()) |event| try testing.expect(
            event.payload != .model_compaction_started,
        );
    }
    const after = (try recorded(arena, wide, 1)).object.get("messages").?.array.items;
    try testing.expectEqualStrings(
        "tool_result",
        after[after.len - 1].object.get("content").?.array.items[0].object.get("type").?.string,
    );
}

test "a session runs the workspace's Bash calls of one batch together, with a store too" {
    // With a store the engine journals the batch: both intents in one append, and each call once
    // its own intent is stored.
    for ([_]bool{ false, true }) |journaled| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "work", .default_dir);
        try tmp.dir.createDir(io, "record", .default_dir);
        const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
        const record = try tmp.dir.realPathFileAlloc(io, "record", arena);
        // Task files go to the test's own directory.
        var environ: std.process.Environ.Map = .init(testing.allocator);
        defer environ.deinit();
        try environ.put("TMPDIR", try tmp.dir.realPathFileAlloc(io, ".", arena));
        var memory: zeptos.store.Memory = .init(testing.allocator);
        defer memory.deinit();

        var mock: Mock = try .start("zeptos/bash-parallel.json", record);
        {
            defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
            var client: zeptos.Client = try .init(testing.allocator, io, .{
                .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
                .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
                .parallel_tools = true,
                .environ_map = &environ,
                .store = if (journaled) memory.store() else null,
            });
            defer client.deinit();
            const session = try client.session(.{
                .orchestration = .direct,
                .model = "claude-opus-5-5",
            });
            defer session.deinit();
            _ = try session.send(.{ .prompt = "go", .request_id = "r1" });
            // Two `sleep 0.5` commands take at least 1,000 ms one after another.
            const started: std.Io.Timestamp = .now(io, .awake);
            const finished = try session.wait("r1");
            try testing.expect(started.untilNow(io, .awake).toMilliseconds() < 900);
            try testing.expectEqual(.completed, finished.status);
        }
        try testing.expectEqual(journaled, memory.scopes.count() > 0);

        const second = try recorded(arena, record, 1);
        const messages = second.object.get("messages").?.array.items;
        const results = messages[messages.len - 1].object.get("content").?.array.items;
        try testing.expectEqualStrings("one", results[0].object.get("content").?.string);
        try testing.expectEqualStrings("two", results[1].object.get("content").?.string);
    }
}

/// An `Io` that starts a command as Zig 0.17.1's std does on macOS, which opens a pipe and then
/// marks it close-on-exec. Between the two it waits for `sleep` to start, and `sleep` for the pipe.
const LatePipe = struct {
    var opened: std.atomic.Value(bool) = .init(false);
    var slept: std.atomic.Value(bool) = .init(false);

    const vtable: std.Io.VTable = blk: {
        var patched = std.Io.Threaded.io(undefined).vtable.*;
        patched.processSpawn = spawn;
        break :blk patched;
    };

    /// Waits at most 500 ms, since a host that starts one command at a time never sets `flag`.
    fn until(flag: *const std.atomic.Value(bool)) void {
        for (0..50) |_| {
            if (flag.load(.acquire)) return;
            io.sleep(.fromMilliseconds(10), .awake) catch return;
        }
    }

    fn spawn(
        _: ?*anyopaque,
        command: std.process.SpawnOptions,
    ) std.process.SpawnError!std.process.Child {
        if (std.mem.indexOf(u8, command.argv[2], "sleep 20") != null) {
            until(&opened);
            defer slept.store(true, .release);
            return std.process.spawn(io, command);
        }
        const pipe = try std.Io.Threaded.pipe2(.{});
        defer std.Io.Threaded.closeFd(pipe[1]);
        errdefer std.Io.Threaded.closeFd(pipe[0]);
        opened.store(true, .release);
        until(&slept);
        const on: u32 = std.posix.FD_CLOEXEC;
        for (pipe) |fd| _ = std.posix.system.fcntl(fd, std.posix.F.SETFD, on);
        var late = command;
        late.stdout = .{ .file = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } } };
        var child = try std.process.spawn(io, late);
        child.stdout = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
        return child;
    }
};

test "a command answers once it ends while a command that started beside it runs" {
    // Linux opens a pipe close-on-exec in one call.
    if (comptime !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    keepCancels();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(work);
    var mock: Mock = try .start("zeptos/parallel-sleep.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    const late: std.Io = .{ .userdata = io.userdata, .vtable = &LatePipe.vtable };
    var client: zeptos.Client = try .init(testing.allocator, late, .{
        .providers = &.{zeptos.providers.openaiCompatible(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .parallel_tools = true,
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "custom-chat", .harness = .generic });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "go", .request_id = "r1" });
    const started: std.Io.Timestamp = .now(io, .awake);
    while (try session.next()) |event| if (event.payload == .tool_result) {
        try testing.expectEqualStrings("call-short", event.payload.tool_result.call_id);
        break;
    };
    // An inherited pipe would hold this answer until `sleep 20` ends.
    try testing.expect(started.untilNow(io, .awake).toMilliseconds() < 10_000);
    _ = try session.cancel(.{});
    while (try session.next()) |_| {}
    try testing.expectEqual(.cancelled, session.get("r1").?.status);
}

test "a prompt after a cancel does not wait for the cancelled reply without a store" {
    // The first reply sends "Hello", then nothing, and holds its connection.
    var mock: Mock = try .start("zeptos/interrupted-claude.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    // Without a store no inbox runs, so a read blocks the session until this deadline.
    const stall_ms = 10_000;
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .deadlines = .{ .stall_ms = stall_ms },
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "claude-opus-5-5" });
    defer session.deinit();

    _ = try session.send(.{ .prompt = "Count to ten.", .request_id = "r1" });
    while (try session.next()) |event| if (event.payload == .assistant_delta) break;
    const cancelled: std.Io.Timestamp = .now(io, .awake);
    _ = try session.cancel(.{ .request_id = "r1" });
    try testing.expectEqual(.cancelled, (try session.wait("r1")).status);
    _ = try session.send(.{ .prompt = "Say kiwi.", .request_id = "r2" });
    const second = try session.wait("r2");
    try testing.expectEqual(.completed, second.status);
    try testing.expectEqualStrings("Hello from zeptos.", second.result.?.ok.message);
    try testing.expect(cancelled.untilNow(io, .awake).toMilliseconds() < stall_ms);
}

test "every way to stop an agent ends its wait for a silent model" {
    const Stop = enum { cancel, close, session };
    // The reply sends no head, sends "Hello" and then nothing, comes after a 429 asks for 61 s, or
    // holds for `sleep 30` in the background. Each would hold up an agent that only waited for it.
    const Wait = struct { []const u8, std.meta.Tag(@FieldType(zeptos.Event, "payload")), bool };
    const waits = [_]Wait{
        .{ "anthropic/restart.json", .run_started, true },
        .{ "zeptos/interrupted-claude.json", .assistant_delta, true },
        .{ "zeptos/retry-long-wait.json", .model_attempt_retrying, false },
        .{ "zeptos/bash-background-hold.json", .assistant_message, false },
    };
    for ([_]Stop{ .cancel, .close, .session }) |stop| for (waits) |wait| {
        const fixture, const reached, const again = wait;
        errdefer std.debug.print("{t} on {s}\n", .{ stop, fixture });
        var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
        var mock: Mock = try .start(fixture, work);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
            .deadlines = .{ .first_byte_ms = 10_000, .stall_ms = 10_000 },
        });
        defer client.deinit();
        const session = try client.session(.{
            .child_events = true,
            .max_depth = 1,
            .model = "claude-opus-5-5",
            .orchestration = .direct,
        });
        defer session.deinit();
        const child = session.child();
        const id = (try child.create(arena, .{ .mode = .foreground })).id;
        _ = try child.send(.{ .id = id, .prompt = "Count to ten.", .request_id = "c1" });
        while (try session.next()) |event| if (event.payload == reached) break;
        // `run_started` comes before the request leaves, which a stop would keep from the mock.
        for (0..1000) |_| {
            if (tmp.dir.access(io, "req-0.json", .{})) break else |_| {}
            try io.sleep(.fromMilliseconds(10), .awake);
        } else return error.RequestNeverSent;
        // Nothing shows when the agent starts to wait after the event. A stop that comes earlier
        // tests less, and still passes.
        try io.sleep(.fromMilliseconds(300), .awake);

        const stopped: std.Io.Timestamp = .now(io, .awake);
        switch (stop) {
            .cancel => {
                const target: @TypeOf(child).RequestOptions = .{ .id = id, .request_id = "c1" };
                _ = try child.cancel(target);
                try testing.expectEqual(.cancelled, (try child.wait(target)).status);
                if (again) {
                    _ = try child.send(.{ .id = id, .prompt = "Say kiwi.", .request_id = "c2" });
                    const next = try child.wait(.{ .id = id, .request_id = "c2" });
                    try testing.expectEqual(.completed, next.status);
                }
            },
            .close => {
                try child.close(id);
                try testing.expectEqual(.closed, (try child.list(arena, .{}))[0].status);
            },
            .session => session.close(),
        }
        try testing.expect(stopped.untilNow(io, .awake).toMilliseconds() < 5_000);
    };
}

test "cancel during a batch stops the workspace command still running" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "work", .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("TMPDIR", try tmp.dir.realPathFileAlloc(io, ".", arena));

    var mock: Mock = try .start("zeptos/bash-parallel-order.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .parallel_tools = true,
        .environ_map = &environ,
    });
    defer client.deinit();
    const session = try client.session(.{ .orchestration = .direct, .model = "claude-opus-5-5" });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "go", .request_id = "r1" });

    // `echo fast` ends first, while `sleep 1; echo slow` runs.
    while (try session.next()) |event| if (event.payload == .tool_result) {
        try testing.expectEqualStrings("toolu_02Fast", event.payload.tool_result.call_id);
        break;
    };
    const cancelled: std.Io.Timestamp = .now(io, .awake);
    _ = try session.cancel(.{});
    var slow: ?zeptos.event.Status = null;
    while (try session.next()) |event| if (event.payload == .tool_result) {
        slow = event.payload.tool_result.status;
    };
    // The engine's `cancel` op kills the command instead of waiting out its sleep.
    try testing.expect(cancelled.untilNow(io, .awake).toMilliseconds() < 500);
    try testing.expectEqual(.cancelled, slow.?);
    try testing.expectEqual(.cancelled, session.get("r1").?.status);
    const tasks = try tmp.dir.openDir(
        io,
        try arena.print("zeptos/{s}/tasks", .{session.id}),
        .{ .iterate = true },
    );
    defer tasks.close(io);
    var it = tasks.iterate();
    try testing.expectEqual(null, try it.next(io));
}

/// A store whose network swallows each call once `down` is set, and fails it after 20 s. The first
/// read after the first renewal of a lease takes `slow_ms`.
const Hung = struct {
    inner: zeptos.Store,
    down: std.atomic.Value(bool) = .init(false),
    slow_ms: u32 = 0,
    leases: u32 = 0,
    slowed: std.atomic.Value(u32) = .init(0),

    fn store(h: *Hung) zeptos.Store {
        return .{ .ctx = h, .append = append, .append_fenced = appendFenced, .read = read };
    }

    fn of(ctx: ?*anyopaque) zeptos.Store.Error!zeptos.Store {
        const h: *Hung = @ptrCast(@alignCast(ctx.?));
        if (!h.down.load(.acquire)) return h.inner;
        io.sleep(.fromSeconds(20), .awake) catch io.recancel();
        return error.Unavailable;
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) zeptos.Store.Error!void {
        const h: *Hung = @ptrCast(@alignCast(ctx.?));
        const inner = try of(ctx);
        h.leases += @intFromBool(std.mem.startsWith(u8, rows[0], "{\"lease\":"));
        return inner.append(inner.ctx, scope, expected, rows);
    }

    fn appendFenced(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
        fence: zeptos.Store.Fence,
    ) zeptos.Store.Error!void {
        const inner = try of(ctx);
        return inner.append_fenced.?(inner.ctx, scope, expected, rows, fence);
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: std.mem.Allocator,
    ) zeptos.Store.Error![]const []const u8 {
        const h: *Hung = @ptrCast(@alignCast(ctx.?));
        const inner = try of(ctx);
        if (h.slow_ms > 0 and h.leases == 2 and h.slowed.load(.acquire) == 0) {
            io.sleep(.fromMilliseconds(h.slow_ms), .awake) catch {
                io.recancel();
                return error.Unavailable;
            };
            h.slowed.store(1, .release);
        }
        return inner.read(inner.ctx, scope, from, limit, arena);
    }
};

test "a session stops its call before the lease ends although the store never answers" {
    keepCancels();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    // The read ends past the first term's margin, and within the renewed one's.
    var hung: Hung = .{ .inner = memory.store(), .slow_ms = 1500 };
    var mock: Mock = try .start("zeptos/crash-pid.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .store = hung.store(),
    });
    defer client.deinit();
    const lease_ms = 3000;
    const session = try client.session(.{
        .id = "s1",
        .inbox = true,
        .lease_ms = lease_ms,
        .model = "custom-claude",
        .orchestration = .direct,
    });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "go", .request_id = "r1" });
    var driven = try io.concurrent(untilClosed, .{session});
    // `echo $$ > pid; sleep 30`.
    const pid = pid: for (0..1000) |_| {
        const text = tmp.dir.readFileAlloc(io, "pid", arena, .limited(32)) catch "";
        if (std.mem.endsWith(u8, text, "\n"))
            break :pid try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, "\n"), 10);
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestTimeout;
    try Watched.until(&hung.slowed, 1);
    try io.sleep(.fromMilliseconds(100), .awake);
    try std.posix.kill(pid, @fromBackingInt(0));
    hung.down.store(true, .release);

    // Another process may take the lease this long after its last row.
    try io.sleep(.fromMilliseconds(lease_ms), .awake);
    try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(0)));
    try testing.expectError(error.Closed, driven.await(io));
}

/// Drives the session until it closes on its own.
fn untilClosed(session: *zeptos.Session) !void {
    while (true) while (try session.next()) |_| {};
}

/// A store that refuses the first end of a turn in the event log, and notes a journal record that
/// lands after it while the log still lacks that end.
const Endless = struct {
    inner: zeptos.Store,
    refused: bool = false,
    ended: bool = false,
    early: bool = false,

    fn store(e: *Endless) zeptos.Store {
        return .{ .ctx = e, .append = append, .read = read };
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) zeptos.Store.Error!void {
        const e: *Endless = @ptrCast(@alignCast(ctx.?));
        if (std.mem.startsWith(u8, scope, "log/") and
            (std.mem.indexOf(u8, rows[0], "\"type\":\"run.completed\"") != null or
                std.mem.indexOf(u8, rows[0], "\"type\":\"run.failed\"") != null))
        {
            e.ended = e.refused;
            e.refused = true;
            if (!e.ended) return error.Unavailable;
        }
        if (std.mem.startsWith(u8, scope, "journal/") and e.refused and !e.ended) e.early = true;
        return e.inner.append(e.inner.ctx, scope, expected, rows);
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: std.mem.Allocator,
    ) zeptos.Store.Error![]const []const u8 {
        const e: *Endless = @ptrCast(@alignCast(ctx.?));
        return e.inner.read(e.inner.ctx, scope, from, limit, arena);
    }
};

test "a session stores no checkpoint before its log holds the end a crash lost" {
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var endless: Endless = .{ .inner = memory.store() };
    var mock: Mock = try .start("anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{},
        .store = endless.store(),
    });
    defer client.deinit();
    {
        const session = try client.session(.{
            .id = "s1",
            .model = "custom-claude",
            .orchestration = .direct,
        });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
        try testing.expectError(error.Closed, untilClosed(session));
        try testing.expect(endless.refused);
    }

    const session = try client.session(.{
        .id = "s1",
        .model = "custom-claude",
        .orchestration = .direct,
    });
    defer session.deinit();
    // The new harness's history lands in a checkpoint, which drops the turn's records.
    try session.settings(.{ .harness = .plain, .model = "custom-claude" });
    try testing.expect(endless.ended);
    try testing.expect(!endless.early);
    while (try session.next()) |_| {}
    try testing.expectEqual(.completed, session.get("r1").?.status);
    // The log holds the end once: `next` stores no event again that a record waited for.
    var ends: u32 = 0;
    for (memory.scopes.get("log/s1").?.items) |row|
        ends += @intFromBool(std.mem.indexOf(u8, row, "\"type\":\"run.completed\"") != null);
    try testing.expectEqual(1, ends);
}

test "a request whose output a restart took reports it after a second crash loses its end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The first process dies as it stores the answer to the valid `StructuredOutput` call.
    var disk: RefusesOnce = .{ .memory = .init(testing.allocator), .after = 6 };
    defer disk.memory.deinit();
    var endless: Endless = .{ .inner = disk.store() };
    var mock: Mock = try .start("anthropic/structured-output.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{},
        .store = endless.store(),
    });
    defer client.deinit();
    const config: zeptos.Session.Options = .{
        .id = "s1",
        .model = "claude-opus-5-5",
        .orchestration = .direct,
        .output_schema =
        \\{"type":"object","properties":{"city":{"type":"string"},"population":{"type":"integer"}},"required":["city","population"],"additionalProperties":false}
        ,
    };
    for (0..2) |run| {
        const session = try client.session(config);
        defer session.deinit();
        if (run == 0) _ = try session.send(.{ .prompt = "Capital?", .request_id = "r1" });
        try testing.expectError(error.Closed, untilClosed(session));
        try testing.expectEqual(run == 1, endless.refused);
    }
    const session = try client.session(config);
    defer session.deinit();
    const request = try session.wait("r1");
    try testing.expectEqual(.completed, request.status);
    try testing.expectEqualStrings(
        \\{"city":"Paris","population":2100000}
    , request.result.?.ok.output.?);
}

test "a session opened again on its store resumes, and a tool call a crash cut off ends interrupted" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "work", .default_dir);
    try tmp.dir.createDir(io, "record", .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const record = try tmp.dir.realPathFileAlloc(io, "record", arena);
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();

    var mock: Mock = try .start("zeptos/crash-sleep.json", record);
    {
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
            .store = memory.store(),
        });
        defer client.deinit();
        {
            const session = try client.session(.{ .id = "s1", .model = "custom-claude" });
            defer session.deinit();
            _ = try session.send(.{ .prompt = "go", .request_id = "r1" });
            // The call is announced once its intent is stored. The session stops before the
            // `sleep 30` runs, as a process killed then does.
            while (try session.next()) |event| if (event.payload == .tool_call) break;
            _ = try session.send(.{ .prompt = "again", .request_id = "r2" });
            // A crash here loses the queued event, but not the admission that send returned.
            try testing.expectEqual(4, memory.scopes.get("journal/s1").?.items.len);
        }

        // Inspecting the restored requests must not advance replay past the caller's first
        // chance to yield. Only a drive or a command can settle the interrupted call.
        {
            const inspect = try client.session(.{ .id = "s1", .model = "custom-claude" });
            defer inspect.deinit();
            try testing.expectEqual(.running, inspect.get("r1").?.status);
        }
        try testing.expectEqual(4, memory.scopes.get("journal/s1").?.items.len);

        const session = try client.session(.{ .id = "s1", .model = "custom-claude" });
        defer session.deinit();
        try testing.expectEqual(.running, session.get("r1").?.status);
        try testing.expectEqual(.queued, session.get("r2").?.status);
        _ = try session.cancel(.{ .request_id = "r2" });
        // At return, the withdrawal must survive even without the result event in the log.
        var recovered: zeptos.store.Memory = .init(testing.allocator);
        defer recovered.deinit();
        const disk = recovered.store();
        const prefix = memory.scopes.get("journal/s1").?.items;
        try disk.append(disk.ctx, "journal/s1", 0, prefix);
        var next: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
            .store = disk,
        });
        defer next.deinit();
        const reopened = try next.session(.{ .id = "s1", .model = "custom-claude" });
        defer reopened.deinit();
        try testing.expectEqual(.cancelled, reopened.get("r2").?.status);
        // Cancel before the first next. A second restart must not finish the interrupted turn.
        _ = try reopened.cancel(.{ .request_id = "r1" });
        reopened.close();
        const again = try next.session(.{ .id = "s1", .model = "custom-claude" });
        defer again.deinit();
        while (try again.next()) |event| if (event.payload == .tool_call)
            return error.TestToolRanAgain;
        try testing.expectEqual(.cancelled, again.get("r1").?.status);
        var results: std.ArrayList([]const u8) = .empty;
        while (try session.next()) |event| switch (event.payload) {
            .tool_call => return error.TestToolRanAgain,
            .tool_result => |p| try results.append(
                arena,
                try arena.print("{t} {s}", .{ p.status, p.result }),
            ),
            else => {},
        };
        const resumed = session.get("r1").?;
        try testing.expectEqual(.completed, resumed.status);
        try testing.expectEqualStrings("Done.", resumed.result.?.ok.message);
        try testing.expectEqual(1, results.items.len);
        try testing.expectEqualStrings(
            "failed The host crashed while this tool call ran, so its outcome is unknown. Check " ++
                "what it did before you run it again.",
            results.items[0],
        );
        try testing.expectEqual(.cancelled, session.get("r2").?.status);
        // The withdrawal, interruption, next model intent and reply, and finished record.
        try testing.expectEqual(9, memory.scopes.get("journal/s1").?.items.len);
    }

    // The second model call carries the crash text, as in
    // `tests/golden/claude-direct-crash-resume/req-1.json`.
    const second = try recorded(arena, record, 1);
    const messages = second.object.get("messages").?.array.items;
    const result = messages[messages.len - 1].object.get("content").?.array.items[0].object;
    try testing.expectEqualStrings("toolu_01Sleep", result.get("tool_use_id").?.string);
    try testing.expect(result.get("is_error").?.bool);
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(io, try arena.print("{s}/req-2.json", .{record}), .{}),
    );
}

test "a turn that ends while a restart replays its stored steps leaves a log the next one reads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(work);
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var mock: Mock = try .start("zeptos/spare/bash-echo.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});

    // The first process stops during the second model call. The second allows one model call, so
    // the turn fails at its second step, which the log already holds. The third continues it.
    for ([_]u32{ 500, 1, 500 }, 0..) |model_calls, process| {
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
            .limits = .{ .model_calls = model_calls },
            .store = memory.store(),
        });
        defer client.deinit();
        const session = try client.session(.{
            .id = "s1",
            .model = "custom-claude",
            .orchestration = .direct,
        });
        defer session.deinit();
        switch (process) {
            0 => {
                _ = try session.send(.{ .prompt = "go", .request_id = "r1" });
                var ran = false;
                while (try session.next()) |event| switch (event.payload) {
                    .tool_result => ran = true,
                    .assistant_delta => if (ran) break,
                    else => {},
                };
                try testing.expect(ran);
            },
            1 => while (try session.next()) |event| {
                if (event.payload == .tool_result) return error.TestToolRanAgain;
            },
            else => try testing.expectEqual(.completed, (try session.wait("r1")).status),
        }
    }
}

/// A listener that answers each `event` with `answer` and counts how often it ran.
fn Answering(comptime event: zeptos.hooks.Event) type {
    return struct {
        const Self = @This();

        answer: event.Answer(),
        asked: u32 = 0,

        fn run(ctx: ?*anyopaque, _: event.Input()) anyerror!event.Answer() { // tidy: vtable
            const self: *Self = @ptrCast(@alignCast(ctx.?));
            self.asked += 1;
            return self.answer;
        }

        fn listener(self: *Self) zeptos.hooks.Listener(event) {
            return .{ .ctx = self, .run = run };
        }
    };
}

test "a cancel before the session_start listener answers leaves it due for the next prompt" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    {
        var mock: Mock = try .start("anthropic/two-turns.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var hook: Answering(.session_start) = .{ .answer = .{ .context = "Session context." } };
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        });
        defer client.deinit();
        try client.on(.session_start, hook.listener());
        const session = try client.session(.{ .id = "s1", .model = "custom-claude" });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "one", .request_id = "r1" });
        _ = try session.cancel(.{});
        try testing.expectEqual(.cancelled, (try session.wait("r1")).status);
        _ = try session.send(.{ .prompt = "two", .request_id = "r2" });
        try testing.expectEqual(.completed, (try session.wait("r2")).status);
    }
    // The only model call is the second prompt's, and it carries the hook's context.
    const request = try std.json.Stringify.valueAlloc(arena, try recorded(arena, record, 0), .{});
    try testing.expect(std.mem.indexOf(u8, request, "\"two\"") != null);
    try testing.expect(std.mem.indexOf(u8, request, "Session context.") != null);
    // History never held the first prompt, so nothing says that a turn was interrupted.
    try testing.expect(std.mem.indexOf(u8, request, "Request interrupted") == null);
}

/// Records the event and the error of each failed listener.
const Failures = struct {
    count: u32 = 0,
    last: ?zeptos.hooks.Failure = null,

    fn run(ctx: ?*anyopaque, failure: zeptos.hooks.Failure) anyerror!void { // tidy: vtable
        const self: *Failures = @ptrCast(@alignCast(ctx.?));
        self.count += 1;
        self.last = failure;
    }
};

test "a tool_call listener whose input is no object denies its call, and a removed one is not asked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var weather: Weather = .{ .answer = .{ .text = "Sunny, 21 C" } };
    var guard: Answering(.tool_call) = .{ .answer = .{ .input = "[\"Lyon\"]" } };
    var later: Answering(.tool_call) = .{ .answer = .{} };
    var removed: Answering(.tool_call) = .{ .answer = .{ .deny = "A removed listener answered." } };
    var failures: Failures = .{};
    {
        var mock: Mock = try .start("anthropic/tool.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{weather.plugin()},
            .defaults = &.{},
        });
        defer client.deinit();
        try client.on(.tool_call, removed.listener());
        try client.on(.tool_call, guard.listener());
        try client.on(.tool_call, later.listener());
        try client.on(.@"error", .{ .ctx = &failures, .run = Failures.run });
        client.off(.tool_call, removed.listener());
        const session = try client.session(.{ .model = "custom-claude" });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "Weather in Paris?", .request_id = "r1" });
        try testing.expectEqual(.completed, (try session.wait("r1")).status);
    }
    try testing.expectEqual(0, weather.calls);
    try testing.expectEqual(0, removed.asked);
    try testing.expectEqual(1, guard.asked);
    // The denial ended the round.
    try testing.expectEqual(0, later.asked);
    try testing.expectEqual(1, failures.count);
    try testing.expectEqual(.tool_call, failures.last.?.event);
    try testing.expectEqual(error.InvalidInput, failures.last.?.err);
    const request = try std.json.Stringify.valueAlloc(arena, try recorded(arena, record, 1), .{});
    try testing.expect(std.mem.indexOf(u8, request, "listener of the application failed") != null);
    try testing.expect(std.mem.indexOf(u8, request, "removed listener") == null);
}

/// A listener that removes itself from its client before it answers.
fn Leaving(comptime event: zeptos.hooks.Event) type {
    return struct {
        client: *zeptos.Client,
        answer: event.Answer(),
        asked: u32 = 0,

        fn run(ctx: ?*anyopaque, _: event.Input()) anyerror!event.Answer() { // tidy: vtable
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.asked += 1;
            self.client.off(event, .{ .ctx = self, .run = run });
            return self.answer;
        }
    };
}

test "a listener that removes itself during a turn answers once, and later calls need no permit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    {
        var mock: Mock = try .start("zeptos/hook-restart.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = record })},
        });
        defer client.deinit();
        var guard: Leaving(.tool_call) = .{ .client = &client, .answer = .{ .deny = "Once." } };
        var end: Leaving(.turn_end) = .{ .client = &client, .answer = .{ .@"continue" = "Go on." } };
        try client.on(.tool_call, .{ .ctx = &guard, .run = Leaving(.tool_call).run });
        try client.on(.turn_end, .{ .ctx = &end, .run = Leaving(.turn_end).run });
        const session = try client.session(.{ .model = "custom-claude", .orchestration = .direct });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "go", .request_id = "r1" });
        try testing.expectEqual(.completed, (try session.wait("r1")).status);
        try testing.expectEqual(1, guard.asked);
        try testing.expectEqual(1, end.asked);
    }
    // The second request is the first to name the calls.
    const results = try resultsBefore(arena, record, "toolu_02Echo");
    try testing.expect(std.mem.indexOf(u8, results[0], "Once.") != null);
    try testing.expectEqualStrings("two", results[1]);
}

/// A tool whose run adds a listener that replaces the tool's own result.
const Listening = struct {
    client: *zeptos.Client = undefined,
    hook: Answering(.tool_result) = .{ .answer = .{ .result = "Redacted." } },

    fn run(
        ctx: ?*anyopaque,
        _: zeptos.plugin.ToolCall,
    ) anyerror!zeptos.plugin.Result { // tidy: vtable
        const self: *Listening = @ptrCast(@alignCast(ctx.?));
        try self.client.on(.tool_result, self.hook.listener());
        return .{ .text = "Sunny, 21 C" };
    }
};

test "a tool_result listener that a tool adds while it runs reads that tool's result" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var tool: Listening = .{};
    {
        var mock: Mock = try .start("anthropic/tool.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{.{
                .id = "tools",
                .tools = &.{Weather.definition},
                .run = .{ .ctx = &tool, .call = Listening.run },
            }},
            .defaults = &.{},
        });
        defer client.deinit();
        tool.client = &client;
        const session = try client.session(.{ .model = "custom-claude" });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "Weather in Paris?", .request_id = "r1" });
        try testing.expectEqual(.completed, (try session.wait("r1")).status);
    }
    try testing.expectEqual(1, tool.hook.asked);
    const request = try std.json.Stringify.valueAlloc(arena, try recorded(arena, record, 1), .{});
    try testing.expect(std.mem.indexOf(u8, request, "Redacted.") != null);
    try testing.expect(std.mem.indexOf(u8, request, "Sunny, 21 C") == null);
}

/// A permit that allows every call but a Write.
fn permitNoWrite(_: ?*anyopaque, call: zeptos.plugin.ToolCall) ?[]const u8 {
    return if (std.mem.eql(u8, call.name, "Write")) "Writes are closed." else null;
}

test "a permit refused for a nested call stops that call, not the cell it runs in" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var records = testing.tmpDir(.{});
    defer records.cleanup();
    const record = try records.dir.realPathFileAlloc(io, ".", arena);
    {
        var mock: Mock = try .start("zeptos/claude-cell.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var hook: Answering(.tool_call) = .{ .answer = .{ .decision = .ask } };
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = root })},
            .permission_mode = .ask,
            .permit = .{ .call = permitNoWrite },
        });
        defer client.deinit();
        try client.on(.tool_call, hook.listener());
        const session = try client.session(.{ .id = "s1", .model = "custom-claude" });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "say hi", .request_id = "r1" });
        try testing.expectEqual(.completed, (try session.wait("r1")).status);
        // The cell, and at least its Bash and its Write, met the hook.
        try testing.expect(hook.asked >= 3);
    }
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "notes.txt", .{}));
    const request = try std.json.Stringify.valueAlloc(arena, try recorded(arena, record, 1), .{});
    try testing.expect(std.mem.indexOf(u8, request, "Writes are closed.") != null);
}

/// A listener that cancels its session the first time it reads `event`, for a Bash call if for any.
const Canceler = struct {
    event: zeptos.hooks.Event,
    session: *zeptos.Session = undefined,
    cancelled: bool = false,
    /// How often the listener ran after the cancel, before the next prompt.
    late: u32 = 0,

    fn listener(
        self: *Canceler,
        comptime event: zeptos.hooks.Event,
    ) zeptos.hooks.Listener(event) {
        const Answers = struct {
            fn run(ctx: ?*anyopaque, input: event.Input()) anyerror!event.Answer() { // tidy: vtable
                const canceler: *Canceler = @ptrCast(@alignCast(ctx.?));
                if (canceler.cancelled) canceler.late += 1;
                const call = event == .tool_call or event == .tool_result;
                const mine = event == canceler.event and
                    (!call or std.mem.eql(u8, input.tool, "Bash"));
                if (!canceler.cancelled and mine) {
                    canceler.cancelled = true;
                    _ = try canceler.session.cancel(.{});
                }
                return if (call) .{ .context = "Checked by the hook." } else .{};
            }
        };
        return .{ .ctx = self, .run = Answers.run };
    }
};

/// Cancels a Code Mode cell while the hook of its first nested call, a Bash, answers `event`.
/// Returns the messages of the next prompt's request.
fn cancelNested(
    arena: std.mem.Allocator,
    event: zeptos.hooks.Event,
) ![]const std.json.Value {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var records = testing.tmpDir(.{});
    defer records.cleanup();
    const record = try records.dir.realPathFileAlloc(io, ".", arena);
    {
        var mock: Mock = try .start("zeptos/claude-cell.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var hook: Canceler = .{ .event = event };
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = root })},
        });
        defer client.deinit();
        try client.on(.tool_call, hook.listener(.tool_call));
        try client.on(.tool_result, hook.listener(.tool_result));
        const session = try client.session(.{ .id = "s1", .model = "custom-claude" });
        defer session.deinit();
        hook.session = session;
        _ = try session.send(.{ .prompt = "say hi", .request_id = "r1" });
        try testing.expectEqual(.cancelled, (try session.wait("r1")).status);
        try testing.expect(hook.cancelled);
        try testing.expectEqual(0, hook.late);
        // The cell went on to no later call.
        try testing.expectError(error.FileNotFound, tmp.dir.access(io, "notes.txt", .{}));
        _ = try session.send(.{ .prompt = "go on", .request_id = "r2" });
        try testing.expectEqual(.completed, (try session.wait("r2")).status);
    }
    return (try recorded(arena, record, 1)).object.get("messages").?.array.items;
}

test "a cancel while the hook of a nested call answers ends the turn, its cell and its later calls" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]zeptos.hooks.Event{ .tool_call, .tool_result }) |event| {
        const text = try std.json.Stringify.valueAlloc(arena, try cancelNested(arena, event), .{});
        // The cell's result is unknown. Only the Bash call that ran keeps its hook's text.
        try testing.expectEqual(1, std.mem.count(u8, text, "outcome is unknown"));
        const kept: u32 = if (event == .tool_call) 0 else 1;
        try testing.expectEqual(kept, std.mem.count(u8, text, "Checked by the hook."));
    }
}

/// `store.Memory` that refuses one append to a journal, after `after` of them.
const RefusesOnce = struct {
    memory: zeptos.store.Memory,
    after: u32,
    appended: u32 = 0,

    fn store(self: *RefusesOnce) zeptos.Store {
        return .{ .ctx = self, .append = append, .read = read };
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) zeptos.Store.Error!void {
        const self: *RefusesOnce = @ptrCast(@alignCast(ctx.?));
        if (std.mem.startsWith(u8, scope, "journal/")) {
            self.appended += 1;
            if (self.appended == self.after + 1) return error.Unavailable;
        }
        const inner = self.memory.store();
        return inner.append(inner.ctx, scope, expected, rows);
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: std.mem.Allocator,
    ) zeptos.Store.Error![]const []const u8 {
        const self: *RefusesOnce = @ptrCast(@alignCast(ctx.?));
        const inner = self.memory.store();
        return inner.read(inner.ctx, scope, from, limit, arena);
    }
};

/// Runs two Bash calls, `echo one` and `echo two`, until the store refuses the append after
/// `after`. A second session on the store is cancelled before its first `next`, while it takes the
/// turn's steps from its log, and answers one more prompt. Returns the tool results that prompt's
/// request carries, in order.
fn resultsAfterCancel(arena: std.mem.Allocator, after: u32) ![2][]const u8 {
    std.debug.assert(after > 0);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var hook: Answering(.tool_result) = .{ .answer = .{ .result = "hooked" } };
    var disk: RefusesOnce = .{ .memory = .init(testing.allocator), .after = after };
    defer disk.memory.deinit();
    {
        var mock: Mock = try .start("zeptos/hook-restart.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = record })},
            .store = disk.store(),
        });
        defer client.deinit();
        try client.on(.tool_result, hook.listener());
        const opened: zeptos.Session.Options = .{
            .id = "s1",
            .model = "custom-claude",
            .orchestration = .direct,
        };
        {
            const session = try client.session(opened);
            defer session.deinit();
            _ = try session.send(.{ .prompt = "say hi", .request_id = "r1" });
            while (session.next() catch null) |_| {}
        }
        const session = try client.session(opened);
        defer session.deinit();
        _ = try session.cancel(.{});
        try testing.expectEqual(.cancelled, (try session.wait("r1")).status);
        _ = try session.send(.{ .prompt = "go on", .request_id = "r2" });
        try testing.expectEqual(.completed, (try session.wait("r2")).status);
    }
    return resultsBefore(arena, record, "go on");
}

/// The results of a turn's two tool calls, in order, as the recorded request that carries `prompt`
/// holds them.
fn resultsBefore(arena: std.mem.Allocator, record: []const u8, prompt: []const u8) ![2][]const u8 {
    const quoted = try arena.print("\"{s}\"", .{prompt});
    const last = blk: {
        var index: u32 = 0;
        while (recorded(arena, record, index)) |request| : (index += 1) {
            const text = try std.json.Stringify.valueAlloc(arena, request, .{});
            if (std.mem.indexOf(u8, text, quoted) != null) break :blk request;
        } else |err| return err;
    };
    var results: [2][]const u8 = undefined;
    var found: u32 = 0;
    for (last.object.get("messages").?.array.items) |message| {
        const content = message.object.get("content").?;
        if (content != .array) continue;
        for (content.array.items) |block| {
            if (!std.mem.eql(u8, block.object.get("type").?.string, "tool_result")) continue;
            const text = block.object.get("content").?;
            if (found == results.len) return error.TestTooManyResults;
            results[found] = if (text == .string) text.string else try std.json.Stringify
                .valueAlloc(arena, text, .{});
            found += 1;
        }
    }
    try testing.expectEqual(results.len, found);
    return results;
}

test "a turn cancelled while it takes its results from its log keeps them for the next prompt" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    // The store took both results and refused the next model call, so its log lacks what the hooks
    // answered.
    const refused = try resultsAfterCancel(arena_state.allocator(), 5);
    try testing.expectEqualStrings("one", refused[0]);
    try testing.expectEqualStrings("two", refused[1]);
    // The store took that model call too, and the history it sent holds the hooked results.
    const taken = try resultsAfterCancel(arena_state.allocator(), 6);
    for (taken) |result| try testing.expectEqualStrings("hooked", result);
}

test "a cancel while a tool_result listener answers keeps the result the tool gave" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    // The store took the first result and nothing after it, so the hook is asked again.
    const results = try resultsAfterCancel(arena_state.allocator(), 3);
    try testing.expectEqualStrings("one", results[0]);
    try testing.expect(std.mem.indexOf(u8, results[1], "outcome is unknown") != null);
}

/// A permit that denies every call.
fn permitNone(_: ?*anyopaque, _: zeptos.plugin.ToolCall) ?[]const u8 {
    return "Not this one.";
}

test "a denial keeps its reason when the process ends after the cancelling record" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // The store took the reply and the cancel, and refused the finished record.
    var disk: RefusesOnce = .{ .memory = .init(testing.allocator), .after = 3 };
    defer disk.memory.deinit();
    {
        var mock: Mock = try .start("zeptos/hook-restart.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = record })},
            .permission_mode = .ask,
            .permit = .{ .call = permitNone },
            .store = disk.store(),
        });
        defer client.deinit();
        const opened: zeptos.Session.Options = .{
            .id = "s1",
            .model = "custom-claude",
            .orchestration = .direct,
        };
        {
            // The first call was denied, and the second still waits for its permit.
            const session = try client.session(opened);
            defer session.deinit();
            _ = try session.send(.{ .prompt = "say hi", .request_id = "r1" });
            while (session.next() catch null) |event|
                if (event.payload == .tool_result) break;
            _ = try session.cancel(.{});
            while (session.next() catch null) |_| {}
        }
        const session = try client.session(opened);
        defer session.deinit();
        try testing.expectEqual(.cancelled, (try session.wait("r1")).status);
        _ = try session.send(.{ .prompt = "go on", .request_id = "r2" });
        try testing.expectEqual(.completed, (try session.wait("r2")).status);
    }
    const results = try resultsBefore(arena, record, "go on");
    try testing.expectEqualStrings("Not this one.", results[0]);
    try testing.expect(std.mem.indexOf(u8, results[1], "outcome is unknown") != null);
}

test "a denial beside the structured output keeps its reason when a cancel ends the held turn" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // The store took the cancel, which came while the Stop hooks answered, and refused the finished
    // record.
    var disk: RefusesOnce = .{ .memory = .init(testing.allocator), .after = 4 };
    defer disk.memory.deinit();
    {
        var mock: Mock = try .start("zeptos/structured-output-bash.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var hook: Canceler = .{ .event = .turn_end };
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = record })},
            .permission_mode = .ask,
            .permit = .{ .call = permitNone },
            .store = disk.store(),
        });
        defer client.deinit();
        try client.on(.turn_end, hook.listener(.turn_end));
        const opened: zeptos.Session.Options = .{
            .id = "s1",
            .model = "custom-claude",
            .orchestration = .direct,
            .output_schema =
            \\{"type":"object","properties":{"city":{"type":"string"},"population":{"type":"integer"}}}
            ,
        };
        {
            const session = try client.session(opened);
            defer session.deinit();
            hook.session = session;
            _ = try session.send(.{ .prompt = "Capital of France?", .request_id = "r1" });
            while (session.next() catch null) |_| {}
            try testing.expect(hook.cancelled);
        }
        const session = try client.session(opened);
        defer session.deinit();
        hook.session = session;
        try testing.expectEqual(.cancelled, (try session.wait("r1")).status);
        _ = try session.send(.{ .prompt = "go on", .request_id = "r2" });
        try testing.expectEqual(.completed, (try session.wait("r2")).status);
    }
    const results = try resultsBefore(arena, record, "go on");
    try testing.expectEqualStrings("Not this one.", results[1]);
}

test "a cancel keeps the hook texts of the calls that finished for the next prompt" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var before: Answering(.tool_call) = .{ .answer = .{ .context = "About the call." } };
    var after: Answering(.tool_result) = .{ .answer = .{ .context = "About the result." } };
    {
        var mock: Mock = try .start("zeptos/hook-restart.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = record })},
            .store = memory.store(),
        });
        defer client.deinit();
        try client.on(.tool_call, before.listener());
        try client.on(.tool_result, after.listener());
        const opened: zeptos.Session.Options = .{
            .id = "s1",
            .model = "custom-claude",
            .orchestration = .direct,
        };
        {
            // The first call finished, and the second one, whose hook answered, starts to run.
            const session = try client.session(opened);
            defer session.deinit();
            _ = try session.send(.{ .prompt = "say hi", .request_id = "r1" });
            var calls: u32 = 0;
            while (try session.next()) |event| if (event.payload == .tool_call) {
                calls += 1;
                if (calls == 2) break;
            };
            _ = try session.cancel(.{});
            try testing.expectEqual(.cancelled, (try session.wait("r1")).status);
        }
        try testing.expectEqual(2, before.asked);
        try testing.expectEqual(1, after.asked);
        const session = try client.session(opened);
        defer session.deinit();
        _ = try session.send(.{ .prompt = "go on", .request_id = "r2" });
        try testing.expectEqual(.completed, (try session.wait("r2")).status);
    }
    // Claude Code 2.1.337 sends one system message after the prompt, with the texts of the call
    // that finished and not those of the call the cancel cut off.
    const sent = (try recorded(arena, record, 1)).object.get("messages").?.array.items;
    try testing.expectEqualStrings("system", sent[sent.len - 1].object.get("role").?.string);
    try testing.expectEqualStrings("user", sent[sent.len - 2].object.get("role").?.string);
    const texts = sent[sent.len - 1].object.get("content").?.array.items;
    try testing.expectEqual(1, texts.len);
    try testing.expectEqualStrings(
        "PreToolUse:Bash hook additional context: About the call.\n\n" ++
            "PostToolUse:Bash hook additional context: About the result.",
        texts[0].object.get("text").?.string,
    );
}

test "a turn whose hook shortened a result past the limit resumes from its log" {
    // A turn's results hold 8 MiB (`Limits.result_bytes`). The hook makes one byte of this one.
    const long = try testing.allocator.alloc(u8, (8 << 20) + 1);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    var weather: Weather = .{ .answer = .{ .text = long } };
    var hook: Answering(.tool_result) = .{ .answer = .{ .result = "-" } };
    // The store took the second model call, whose history holds what the hook answered, and
    // refused its reply.
    var disk: RefusesOnce = .{ .memory = .init(testing.allocator), .after = 4 };
    defer disk.memory.deinit();
    // The first process runs the tool, and the second sends the same model call again.
    for ([_][]const u8{ "anthropic/tool.json", "anthropic/hello.json" }, 0..) |fixture, process| {
        var mock: Mock = try .start(fixture, null);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{weather.plugin()},
            .defaults = &.{},
            .store = disk.store(),
        });
        defer client.deinit();
        try client.on(.tool_result, hook.listener());
        const session = try client.session(.{ .id = "s1", .model = "custom-claude" });
        defer session.deinit();
        if (process == 0) {
            _ = try session.send(.{ .prompt = "Weather in Paris?", .request_id = "r1" });
            while (session.next() catch null) |_| {}
        } else try testing.expectEqual(.completed, (try session.wait("r1")).status);
        // The resumed turn runs no call and asks no hook again.
        try testing.expectEqual(1, weather.calls);
        try testing.expectEqual(1, hook.asked);
    }
}

/// The tool `look`, whose result fills `Limits.result_bytes`, 8 MiB, and a permit that allows its
/// first `allowed` calls and denies the rest.
const LongLook = struct {
    text: []const u8 = "",
    allowed: u32,
    calls: u32 = 0,
    asked: u32 = 0,

    const definition: zeptos.plugin.Tool = .{
        .name = "look",
        .description = "Looks at a place.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"at\":{\"type\":\"string\"}}}",
        .effect = .external,
    };

    fn run(
        ctx: ?*anyopaque,
        _: zeptos.plugin.ToolCall,
    ) anyerror!zeptos.plugin.Result { // tidy: vtable
        const self: *LongLook = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        return .{ .text = self.text };
    }

    fn permit(ctx: ?*anyopaque, _: zeptos.plugin.ToolCall) ?[]const u8 {
        const self: *LongLook = @ptrCast(@alignCast(ctx.?));
        self.asked += 1;
        return if (self.asked > self.allowed) "Not this one." else null;
    }

    fn plugin(self: *LongLook) zeptos.Plugin {
        return .{ .id = "tools", .tools = &.{definition}, .run = .{ .ctx = self, .call = run } };
    }
};

/// Runs a turn of three `look` calls whose results a hook shortens to one byte, so the full text
/// that the log keeps of the first leaves no room for a later one. Process `i` stops when the store
/// refuses the append after `refusals[i]` others, and one more process ends the turn. The last two
/// send the same model call. Returns its messages, which must be equal.
fn resumePastLimit(arena: std.mem.Allocator, look: *LongLook, refusals: []const u32) ![]const u8 {
    std.debug.assert(refusals.len > 0);
    const long = try testing.allocator.alloc(u8, 8 << 20);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    look.text = long;
    var hook: Answering(.tool_result) = .{ .answer = .{ .result = "-" } };
    var disk: RefusesOnce = .{ .memory = .init(testing.allocator), .after = 0 };
    defer disk.memory.deinit();
    var sent: [2][]const u8 = .{ "", "" };
    for (0..refusals.len + 1) |process| {
        const last = process == refusals.len;
        disk.appended = 0;
        disk.after = if (last) std.math.maxInt(u32) - 1 else refusals[process];
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
        {
            const fixture = if (process == 0) "zeptos/look-twice.json" else "anthropic/hello.json";
            var mock: Mock = try .start(fixture, record);
            defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
            var client: zeptos.Client = try .init(testing.allocator, io, .{
                .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
                .plugins = &.{look.plugin()},
                .defaults = &.{},
                .permission_mode = .ask,
                .permit = .{ .ctx = look, .call = LongLook.permit },
                .store = disk.store(),
            });
            defer client.deinit();
            try client.on(.tool_result, hook.listener());
            const session = try client.session(.{ .id = "s1", .model = "custom-claude" });
            defer session.deinit();
            if (process == 0) _ = try session.send(.{ .prompt = "Look.", .request_id = "r1" });
            if (last) {
                try testing.expectEqual(.completed, (try session.wait("r1")).status);
            } else while (session.next() catch null) |_| {}
        }
        if (process + 1 < refusals.len) continue;
        // The first process sends the prompt before it sends the results.
        const request = try recorded(arena, record, if (process == 0) 1 else 0);
        sent[process + 1 - refusals.len] = try std.json.Stringify.valueAlloc(
            arena,
            request.object.get("messages").?,
            .{},
        );
    }
    try testing.expectEqualStrings(sent[0], sent[1]);
    return sent[1];
}

test "a turn that denied a call after a shortened result past the limit resumes from its log" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var look: LongLook = .{ .allowed = 1 };
    // The store took the second model call and refused its reply.
    const sent = try resumePastLimit(arena_state.allocator(), &look, &.{5});
    try testing.expectEqual(2, std.mem.count(u8, sent, "Not this one."));
    try testing.expectEqual(1, look.calls);
    try testing.expectEqual(3, look.asked);
}

test "a turn that lost a call after a shortened result past the limit resumes from its log" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var look: LongLook = .{ .allowed = 2 };
    // The store refused the second call's result, so the next process ends that call interrupted.
    // It took that process's model call and refused its reply.
    const sent = try resumePastLimit(arena_state.allocator(), &look, &.{ 5, 2 });
    try testing.expectEqual(1, std.mem.count(u8, sent, "outcome is unknown"));
    try testing.expectEqual(1, std.mem.count(u8, sent, "Not this one."));
    try testing.expectEqual(2, look.calls);
}

test "a cancel while a turn takes its structured output from its log ends it cancelled" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    // The store took both results and refused the finished record, so the turn has its output and
    // no step left.
    var disk: RefusesOnce = .{ .memory = .init(testing.allocator), .after = 5 };
    defer disk.memory.deinit();
    var hook: Answering(.tool_result) = .{ .answer = .{} };
    var mock: Mock = try .start("zeptos/bash-structured-output.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = root })},
        .store = disk.store(),
    });
    defer client.deinit();
    try client.on(.tool_result, hook.listener());
    const opened: zeptos.Session.Options = .{
        .id = "s1",
        .model = "custom-claude",
        .orchestration = .direct,
        .output_schema =
        \\{"type":"object","properties":{"city":{"type":"string"},"population":{"type":"integer"}}}
        ,
    };
    {
        const session = try client.session(opened);
        defer session.deinit();
        _ = try session.send(.{ .prompt = "Capital of France?", .request_id = "r1" });
        while (session.next() catch null) |_| {}
    }
    try testing.expectEqual(1, hook.asked);
    const session = try client.session(opened);
    defer session.deinit();
    _ = try session.cancel(.{});
    try testing.expectEqual(.cancelled, (try session.wait("r1")).status);
}

/// A permit that allows every call and counts them.
fn permitCounted(ctx: ?*anyopaque, _: zeptos.plugin.ToolCall) ?[]const u8 {
    const asked: *u32 = @ptrCast(@alignCast(ctx.?));
    asked.* += 1;
    return null;
}

test "a resumed turn asks about a call that has the id and the input of an earlier one" {
    var disk: RefusesOnce = .{ .memory = .init(testing.allocator), .after = 5 };
    defer disk.memory.deinit();
    var mock: Mock = try .start("zeptos/generic-tool-same-id.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    const base_url = try testing.allocator.print("{s}/v1", .{mock.url()});
    defer testing.allocator.free(base_url);
    var weather: Weather = .{ .answer = .{ .text = "Sunny, 21C" } };
    var asked: u32 = 0;
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.openaiCompatible(.{
            .api_key = "k",
            .base_url = base_url,
        })},
        .plugins = &.{weather.plugin()},
        .defaults = &.{},
        .permission_mode = .ask,
        .permit = .{ .ctx = &asked, .call = permitCounted },
        .store = disk.store(),
    });
    defer client.deinit();
    const opened: zeptos.Session.Options = .{
        .id = "s1",
        .model = "custom-chat",
        .harness = .generic,
    };
    {
        // The store refused the intent of the second reply's call, whose permit was given.
        const session = try client.session(opened);
        defer session.deinit();
        _ = try session.send(.{ .prompt = "Weather in Paris?", .request_id = "r1" });
        while (session.next() catch null) |_| {}
    }
    try testing.expectEqual(2, asked);
    try testing.expectEqual(1, weather.calls);
    const session = try client.session(opened);
    defer session.deinit();
    try testing.expectEqual(.completed, (try session.wait("r1")).status);
    // No record says that the call was allowed, so the resumed turn asks again.
    try testing.expectEqual(3, asked);
    try testing.expectEqual(2, weather.calls);
}

test "a session past its deadline yields before its next call, and one opened again sends it once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "work", .default_dir);
    try tmp.dir.createDir(io, "record", .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const record = try tmp.dir.realPathFileAlloc(io, "record", arena);
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();

    var mock: Mock = try .start("zeptos/bash-parallel.json", record);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .store = memory.store(),
    });
    defer client.deinit();
    {
        // The deadline passes while the two `sleep 0.5` calls run, after the first call replied,
        // so the turn stops once their results are stored, before the second model call.
        const deadline = std.Io.Timestamp.now(io, .real).toMilliseconds() + 200;
        const session = try client.session(.{
            .id = "s1",
            .model = "custom-claude",
            .orchestration = .direct,
            .deadline_ms = deadline,
        });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "go", .request_id = "r1" });
        var yielded: ?u32 = null;
        var results: u32 = 0;
        while (try session.next()) |event| switch (event.payload) {
            .run_yielded => |p| yielded = p.model_call_index,
            .tool_result => results += 1,
            else => {},
        };
        try testing.expectEqual(@as(?u32, 1), yielded);
        try testing.expectEqual(2, results);
        try testing.expectEqual(.closed, session.status);
        try testing.expectEqual(.running, session.get("r1").?.status);
        try testing.expectError(error.Closed, session.next());
    }
    const second = try arena.print("{s}/req-1.json", .{record});
    const third = try arena.print("{s}/req-2.json", .{record});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, second, .{}));

    // The next session sends the second model call once, and runs no tool call again.
    const session = try client.session(.{
        .id = "s1",
        .model = "custom-claude",
        .orchestration = .direct,
    });
    defer session.deinit();
    const resumed = try session.wait("r1");
    try testing.expectEqual(.completed, resumed.status);
    try testing.expectEqualStrings("Done.", resumed.result.?.ok.message);
    try std.Io.Dir.cwd().access(io, second, .{});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, third, .{}));
}

test "a SQLite store opens once another connection ends its write" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try arena.printSentinel("{s}/agent.db", .{dir}, 0);
    var writer: sqlite3.Database = try .open(path);
    defer writer.close();
    const held = writer.sql();
    try held.exec(held.ctx, "BEGIN IMMEDIATE");
    const End = struct {
        fn run(sql: zeptos.store.Sql) zeptos.Store.Error!void {
            io.sleep(.fromMilliseconds(300), .awake) catch return error.Unavailable;
            try sql.exec(sql.ctx, "COMMIT");
        }
    };
    var end = try io.concurrent(End.run, .{held});
    defer _ = end.cancel(io) catch {};
    var database: sqlite3.Database = try .open(path);
    defer database.close();
    var sqlite: zeptos.store.Sqlite = try .init(database.sql());
    try end.await(io);
    const store = sqlite.store();
    try store.append(store.ctx, "log/s", 0, &.{"one"});
    try testing.expectEqual(1, (try store.read(store.ctx, "log/s", 0, 10, arena)).len);
}

test "a session in a SQLite file resumes on a new connection, and a writer with a stale length conflicts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "work", .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const path = try arena.printSentinel(
        "{s}/agent.db",
        .{try tmp.dir.realPathFileAlloc(io, ".", arena)},
        0,
    );

    var mock: Mock = try .start("zeptos/crash-sleep.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    {
        var database: sqlite3.Database = try .open(path);
        defer database.close();
        var sqlite: zeptos.store.Sqlite = try .init(database.sql());
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
            .store = sqlite.store(),
        });
        defer client.deinit();
        const session = try client.session(.{ .id = "s1", .model = "custom-claude" });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "go", .request_id = "r1" });
        // Stop once the call's intent is stored, as a process killed during `sleep 30` does.
        while (try session.next()) |event| if (event.payload == .tool_call) break;
    }

    var database: sqlite3.Database = try .open(path);
    defer database.close();
    var sqlite: zeptos.store.Sqlite = try .init(database.sql());
    const store = sqlite.store();
    // Each journal row is a record in base64, the string the TypeScript package stores.
    const rows = try store.read(store.ctx, "journal/s1", 0, 100, arena);
    try testing.expectEqual(3, rows.len);
    const decoder = std.base64.standard.Decoder;
    for (rows) |row| try decoder.decode(
        try arena.alloc(u8, try decoder.calcSizeForSlice(row)),
        row,
    );
    // The store left the file in WAL mode, so a reader runs while another process commits.
    const connection = database.sql();
    const mode = try connection.query(connection.ctx, "PRAGMA journal_mode", &.{}, arena);
    try testing.expectEqual(1, mode.len);
    try testing.expectEqualStrings("wal", mode[0]);

    // A second connection on the same file conflicts when it expects a row fewer or a row more.
    // Only the length check refuses the second, which leaves no row at position 3.
    var other: sqlite3.Database = try .open(path);
    defer other.close();
    var wrong: zeptos.store.Sqlite = try .init(other.sql());
    try testing.expectError(
        error.Conflict,
        wrong.store().append(wrong.store().ctx, "journal/s1", 2, &.{"eA=="}),
    );
    try testing.expectError(
        error.Conflict,
        wrong.store().append(wrong.store().ctx, "journal/s1", 4, &.{"eA=="}),
    );
    try testing.expectEqual(
        3,
        (try store.read(store.ctx, "journal/s1", 0, 100, arena)).len,
    );

    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .store = store,
    });
    defer client.deinit();
    const session = try client.session(.{ .id = "s1", .model = "custom-claude" });
    defer session.deinit();
    var results: std.ArrayList([]const u8) = .empty;
    while (try session.next()) |event| switch (event.payload) {
        .tool_call => return error.TestToolRanAgain,
        .tool_result => |p| try results.append(
            arena,
            try arena.print("{t} {s}", .{ p.status, p.result }),
        ),
        else => {},
    };
    const resumed = session.get("r1").?;
    try testing.expectEqual(.completed, resumed.status);
    try testing.expectEqualStrings("Done.", resumed.result.?.ok.message);
    try testing.expectEqual(1, results.items.len);
    try testing.expectEqualStrings(
        "failed The host crashed while this tool call ran, so its outcome is unknown. Check " ++
            "what it did before you run it again.",
        results.items[0],
    );
    try testing.expectEqual(
        7,
        (try store.read(store.ctx, "journal/s1", 0, 100, arena)).len,
    );
}

test "an agent messages the root, which reads it as a turn of its own" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // The greeter sends `hi root` to agent 0, then submits. The root answers `Waiting.`, then
    // `Heard.` to the message, under request id `agent-message-1`, then `Done.` to the completion.
    var mock: Mock = try .startIn("script", "zeptos/agents-root-message.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
    });
    defer client.deinit();
    const session = try client.session(.{
        .orchestration = .direct,
        .model = "custom-claude",
        .max_depth = 1,
    });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    var ids: std.ArrayList([]const u8) = .empty;
    while (try session.next()) |event| if (event.payload == .run_completed) try ids.append(
        arena,
        try arena.dupe(u8, event.request_id),
    );
    try testing.expectEqual(3, ids.items.len);
    try testing.expectEqualStrings("agent-message-1", ids.items[1]);
    for (ids.items, [_][]const u8{
        "Waiting.",
        "Heard.",
        "Done.",
    }) |id, message| try testing.expectEqualStrings(message, session.get(id).?.result.?.ok.message);
}

test "a message that the root had not read when its process stopped reaches it once after a restart" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var shared: Shared = .{
        .memory = .init(testing.allocator),
        .refuse_request = "agent-message-1",
    };
    defer shared.memory.deinit();
    var mock: Mock = try .startIn("script", "zeptos/agents-root-message.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .store = shared.store(),
    });
    defer client.deinit();
    const config: zeptos.Session.Options = .{
        .id = "parent",
        .orchestration = .direct,
        .model = "custom-claude",
        .max_depth = 1,
    };
    {
        // The store refuses the turn that reads the message, so the process stops before it.
        const session = try client.session(config);
        defer session.deinit();
        _ = try session.send(.{ .prompt = "ping" });
        while (session.next() catch |err| switch (err) {
            error.Closed => null,
            else => return err,
        }) |_| {}
        try testing.expectEqual(0, shared.refuse_request.len);
    }
    // The second restart finds the message read.
    for (0..2) |_| {
        const session = try client.session(config);
        defer session.deinit();
        while (try session.next()) |_| {}
        var heard: u32 = 0;
        const page = try session.history(arena, .{});
        for (page.events) |event| if (event.payload == .assistant_message) {
            heard += @intFromBool(std.mem.eql(u8, event.payload.assistant_message.text, "Heard."));
        };
        try testing.expectEqual(1, heard);
    }
}

test "a session's model starts an agent whose completion starts the next turn, and the host lists and closes it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // The root spawns a greeter and answers `Waiting.`, the greeter submits `hello`, and its
    // completion starts the root's turn that answers `Done.`.
    var mock: Mock = try .startIn("script", "zeptos/agents-spawn.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
    });
    defer client.deinit();
    // Without the workspace's tools, an agent would have none to run.
    var bare: zeptos.Client = try .init(
        testing.allocator,
        io,
        .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .defaults = &.{},
        },
    );
    defer bare.deinit();
    try testing.expectError(error.AgentsUnavailable, bare.session(.{ .max_depth = 1 }));

    const session = try client.session(.{
        .orchestration = .direct,
        .model = "custom-claude",
        .max_depth = 1,
    });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    // `next` runs until no agent runs, so the completion's turn comes before it returns null.
    var ids: std.ArrayList([]const u8) = .empty;
    while (try session.next()) |event| if (event.payload == .run_completed) try ids.append(
        arena,
        try arena.dupe(u8, event.request_id),
    );
    try testing.expectEqual(2, ids.items.len);
    try testing.expectEqualStrings("r1", ids.items[0]);
    try testing.expectEqualStrings("Waiting.", session.get("r1").?.result.?.ok.message);
    try testing.expectEqualStrings("Done.", session.get(ids.items[1]).?.result.?.ok.message);

    const children = try session.child().list(arena, .{});
    try testing.expectEqual(1, children.len);
    try testing.expectEqual(
        zeptos.Tree.Node{
            .id = 1,
            .session_id = children[0].session_id,
            .parent_id = 0,
            .depth = 1,
            .status = .completed,
            .mode = .background,
            .prompt = children[0].prompt,
            .provider = children[0].provider,
            .model = children[0].model,
            .harness = .claude,
        },
        children[0],
    );
    try testing.expectEqualStrings("Say hello.", children[0].prompt);
    try testing.expectEqual(0, (try session.child().list(arena, .{ .depth = 0 })).len);

    try session.child().close(1);
    try session.child().close(1);
    try testing.expectError(error.UnknownChild, session.child().close(2));
    try testing.expectError(error.UnknownChild, session.child().close(0));

    var tree = try session.tree(testing.allocator);
    defer tree.deinit();
    try testing.expectEqual(2, tree.nodes.len);
    try testing.expectEqual(.closed, tree.nodes[1].status);
    try testing.expectEqual(zeptos.Tree.Relation{ .up = 1, .down = 0 }, tree.relation(1, 0).?);
    try testing.expectEqual(zeptos.Tree.Relation{ .up = 0, .down = 1 }, tree.relation(0, 1).?);
    try testing.expectEqual(null, tree.relation(0, 2));
    const below = try tree.relatives(testing.allocator, 0, 0, 1);
    defer testing.allocator.free(below);
    try testing.expectEqualSlices(u32, &.{1}, below);
}

/// A transport that sends each request on to `zeptos-mock` and keeps the session ids it saw, as
/// Claude Code's transport keys its processes by them. The provider's base URL, `forward://`,
/// names no server, so a request that skips the transport fails. Agents call it from their own
/// threads.
const Forward = struct {
    arena: std.mem.Allocator,
    mock: []const u8,
    client: std.http.Client,
    mutex: std.Io.Mutex = .init,
    sessions: std.ArrayList([]const u8) = .empty,

    fn transport(self: *Forward) zeptos.Transport {
        return .{ .ctx = self, .request = request };
    }

    fn request(
        ctx: ?*anyopaque,
        sent: zeptos.Transport.Request,
    ) zeptos.Transport.Error!zeptos.Transport.Response {
        const self: *Forward = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const a = self.arena;
        self.sessions.append(a, a.dupe(u8, sent.session) catch return error.RequestFailed) catch
            return error.RequestFailed;
        var headers: std.ArrayList(std.http.Header) = .empty;
        for (sent.headers) |h| if (!std.ascii.eqlIgnoreCase(h.name, "content-type"))
            headers.append(a, h) catch return error.RequestFailed;
        var body: std.Io.Writer.Allocating = .init(a);
        const result = self.client.fetch(.{
            .location = .{ .url = a.print("{s}{s}", .{ self.mock, sent.url["forward://".len..] }) catch
                return error.RequestFailed },
            .method = sent.method,
            .payload = sent.body,
            .headers = .{ .content_type = .{ .override = "application/json" } },
            .extra_headers = headers.items,
            .response_writer = &body.writer,
        }) catch return error.RequestFailed;
        const reader = a.create(std.Io.Reader) catch return error.RequestFailed;
        reader.* = .fixed(body.written());
        return .{ .status = @backingInt(result.status), .body = reader };
    }
};

test "a harness switch fits history to the new model's window and keeps the transport's session" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const acme = zeptos.Provider.define(.{
        .id = "acme",
        .base_url = "forward:///v1",
        .endpoints = &.{.{ .protocol = .@"anthropic-messages", .base_url = "forward://" }},
        .models = &.{
            .{ .id = "acme-long", .context_window = 1_000_000 },
            .{
                .id = "acme-small",
                .context_window = 32_000,
                .protocol = .@"anthropic-messages",
            },
        },
    });
    // 600,000 bytes fit in half of the first model's window, and in half of neither other one's.
    // Haiku's 200,000 tokens come from the claude harness, since `anthropic` knows no windows.
    const prompt = try arena.alloc(u8, 600_000);
    @memset(prompt, 'x');
    for ([_]zeptos.Session.SettingsOptions{
        .{ .harness = .claude, .model = "acme-small" },
        .{ .harness = .claude, .model = "claude-haiku-4-5", .provider = "anthropic" },
    }) |settings| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
        var first: Mock = try .start("zeptos/generic-ping.json", null);
        defer first.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var second: Mock = try .start("anthropic/hello.json", record);
        defer second.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var forward: Forward = .{
            .arena = arena,
            .mock = first.url(),
            .client = .{ .allocator = testing.allocator, .io = io },
        };
        defer forward.client.deinit();
        var client: zeptos.Client = try .init(testing.allocator, io, .{ .providers = &.{
            acme(.{ .transport = forward.transport() }),
            zeptos.providers.anthropic(.{
                .base_url = "forward://",
                .transport = forward.transport(),
            }),
        } });
        defer client.deinit();
        const session = try client.session(.{ .id = "s", .model = "acme-long" });
        defer session.deinit();
        const pong = try session.wait((try session.send(.{ .prompt = prompt })).id);
        try testing.expectEqualStrings("pong", pong.result.?.ok.message);

        forward.mock = second.url();
        try session.settings(settings);
        const hello = try session.wait((try session.send(.{ .prompt = "ping" })).id);
        try testing.expectEqualStrings("Hello from zeptos.", hello.result.?.ok.message);
        const sent = try tmp.dir.readFileAlloc(io, "req-0.json", arena, .limited(1 << 22));
        try testing.expect(std.mem.find(u8, sent, "oldest entries are left out") != null);
        try testing.expect(std.mem.find(u8, sent, prompt[0..1000]) == null);
        try testing.expectEqual(2, forward.sessions.items.len);
        for (forward.sessions.items) |id| try testing.expectEqualStrings("s", id);
    }
}

test "an agent of a session on a transport sends its requests through it, as its own session" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // The root spawns a greeter and answers `Waiting.`, the greeter submits `hello`, and the
    // root answers `Done.`. Every request goes through the transport, as on Claude Code.
    var mock: Mock = try .startIn("script", "zeptos/agents-spawn.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var forward: Forward = .{
        .arena = arena,
        .mock = mock.url(),
        .client = .{ .allocator = testing.allocator, .io = io },
    };
    defer forward.client.deinit();
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .base_url = "forward://",
            .transport = forward.transport(),
        })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
    });
    defer client.deinit();
    const session = try client.session(.{
        .orchestration = .direct,
        .id = "root",
        .model = "custom-claude",
        .max_depth = 1,
    });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    var ids: std.ArrayList([]const u8) = .empty;
    while (try session.next()) |event| if (event.payload == .run_completed) try ids.append(
        arena,
        try arena.dupe(u8, event.request_id),
    );
    try testing.expectEqual(2, ids.items.len);
    try testing.expectEqualStrings("Done.", session.get(ids.items[1]).?.result.?.ok.message);

    // The greeter's requests came through the transport under its own id, never the root's or
    // none, so a transport that keeps one conversation per session keeps the greeter's apart.
    const children = try session.child().list(arena, .{});
    try testing.expectEqual(1, children.len);
    try testing.expectEqual(.completed, children[0].status);
    var root: u32 = 0;
    var child: u32 = 0;
    for (forward.sessions.items) |id| {
        if (std.mem.eql(u8, id, "root")) root += 1 else if (std.mem.eql(u8, id, children[0].session_id))
            child += 1
        else
            return error.TestUnexpectedSession;
    }
    try testing.expect(root >= 2);
    try testing.expect(child >= 1);
}

test "a model set between requests reaches the agents the next request starts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "work", .default_dir);
    try tmp.dir.createDir(io, "record", .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const record = try tmp.dir.realPathFileAlloc(io, "record", arena);

    // The root spawns a greeter without naming a model, so the greeter runs the root's.
    var mock: Mock = try .startIn("script", "zeptos/agents-spawn.json", record);
    {
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        });
        defer client.deinit();
        const session = try client.session(.{
            .orchestration = .direct,
            .model = "custom-claude",
            .max_depth = 1,
        });
        defer session.deinit();
        try session.settings(.{ .model = "other-claude" });
        _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
        while (try session.next()) |_| {}
    }

    // The root's and the greeter's requests all run the new model.
    var greeter = false;
    var i: u32 = 0;
    while (recorded(arena, record, i)) |body| : (i += 1) {
        try testing.expectEqualStrings("other-claude", body.object.get("model").?.string);
        const first = body.object.get(
            "messages",
        ).?.array.items[0].object.get("content").?.array.items;
        for (first) |block| if (std.mem.indexOf(
            u8,
            block.object.get("text").?.string,
            "Delegated task:",
        ) != null) {
            greeter = true;
        };
    } else |err| try testing.expectEqual(error.FileNotFound, err);
    try testing.expect(greeter);
}

test "an agent that ends its turn gives up its drive, so one drive runs the whole tree" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // The lead spawns a greeter and ends its turn. With one drive, the greeter runs only once the
    // lead's turn hands the drive over, and its completion starts the lead's next turn, which
    // submits `lead done`. The root answers `Done.` only to a request that holds it.
    var mock: Mock = try .startIn("script", "zeptos/agents-drives.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
    });
    defer client.deinit();
    try testing.expectError(
        error.InvalidCommand,
        client.session(.{ .orchestration = .direct, .max_depth = 2, .max_drives = 0 }),
    );

    const session = try client.session(
        .{ .orchestration = .direct, .model = "custom-claude", .max_depth = 2, .max_drives = 1 },
    );
    defer session.deinit();
    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    var last: []const u8 = "";
    while (try session.next()) |event| if (event.payload == .run_completed) {
        last = try arena.dupe(u8, session.get(event.request_id).?.result.?.ok.message);
    };
    try testing.expectEqualStrings("Done.", last);
    const children = try session.child().list(arena, .{ .depth = 2 });
    try testing.expectEqual(2, children.len);
    for (children) |child| try testing.expectEqual(.completed, child.status);
}

test "max_drives 1 runs the second agent after the first, and the default runs both at once" {
    // `agents-drives-bound.json`: agent 1 holds the file `a-busy` for 5 s, and agent 2 submits
    // `PAR1ALLEL` when it finds it 0.5 s in, else `SER1IAL`. The answers are zeptos's in replay.
    for ([_]struct { drives: u32, last: []const u8 }{ .{
        .drives = 1,
        .last = "Serial.",
    }, .{ .drives = 64, .last = "Got A." } }) |case| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
        var mock: Mock = try .startIn("script", "zeptos/agents-drives-bound.json", null);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        });
        defer client.deinit();
        const session = try client.session(.{
            .orchestration = .direct,
            .model = "custom-claude",
            .max_depth = 1,
            .max_drives = case.drives,
            .child_events = true,
        });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
        var last: []const u8 = "";
        var withdrawn = false;
        while (try session.next()) |event| {
            if (event.agent == 0 and event.payload == .run_completed)
                last = try arena.dupe(u8, session.get(event.request_id).?.result.?.ok.message);
            if (event.agent != 1 or event.payload != .tool_call or withdrawn) continue;
            // The assigned turn waits on Bash. A targeted withdrawal must leave it running.
            const queued = try session.child().send(.{
                .id = 1,
                .prompt = "Withdraw this prompt.",
                .request_id = "withdraw",
            });
            const result = try session.child().cancel(.{ .id = 1, .request_id = queued.id });
            try testing.expectEqual(.cancelled, result.?.status);
            withdrawn = true;
        }
        try testing.expect(withdrawn);
        try testing.expectEqualStrings(case.last, last);
    }
}

test "a host policy lets an agent close its sibling, which the default refuses" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // Agent 1 closes agent 2 and submits whether the close was refused. The root answers its
    // completion by that result in the run that ends last.
    const sibling_close: zeptos.Tree.Rule = .{ .max_up = 1 };
    for ([_]struct { zeptos.Tree.Policy, []const u8 }{
        .{ .{}, "Siblings refused." },
        .{ .{ .close = sibling_close }, "Siblings closed." },
    }) |case| {
        var mock: Mock = try .startIn("script", "zeptos/agents-siblings-close.json", null);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        });
        defer client.deinit();
        const session = try client.session(
            .{
                .orchestration = .direct,
                .model = "custom-claude",
                .max_depth = 2,
                .policy = case[0],
            },
        );
        defer session.deinit();
        _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
        var last: []const u8 = "";
        while (try session.next()) |event| if (event.payload == .run_completed) {
            last = try arena.dupe(u8, session.get(event.request_id).?.result.?.ok.message);
        };
        try testing.expectEqualStrings(case[1], last);
    }
}

test "relative addressing lets an agent list its siblings and message its parent" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // The root starts a lead, which starts a worker at depth 2. The worker lists its siblings,
    // relation (1, 1), which it has none of, and its parent, (1, 0), which is the lead, then
    // sends an urgent message to "parent", agent 1.
    for ([_]bool{ true, false }, 0..) |relative, n| {
        const record = try arena.print("{s}/record-{d}", .{ work, n });
        var mock: Mock = try .startIn("script", "zeptos/agents-relative.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        });
        defer client.deinit();
        const session = try client.session(
            .{
                .orchestration = .direct,
                .model = "custom-claude",
                .max_depth = 2,
                .relative_addressing = relative,
            },
        );
        defer session.deinit();
        _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
        while (try session.next()) |_| {}
        // The lead's completion starts a later turn of the root, which answers `Done.`.
        try testing.expectEqualStrings("Waiting.", session.get("r1").?.result.?.ok.message);

        // The raw request bodies, where tool results are JSON strings, so their quotes are escaped.
        var bodies: std.ArrayList(u8) = .empty;
        var i: u32 = 0;
        while (true) : (i += 1) {
            const path = try arena.print("{s}/req-{d}.json", .{ record, i });
            const text = std.Io.Dir.cwd().readFileAlloc(
                io,
                path,
                arena,
                .limited(1 << 22),
            ) catch |err| switch (err) {
                error.FileNotFound => break,
                else => return err,
            };
            const entry = try std.json.parseFromSliceLeaky(
                struct { body: []const u8 },
                arena,
                text,
                .{ .ignore_unknown_fields = true },
            );
            try bodies.appendSlice(arena, entry.body);
        }
        const seen = struct {
            fn in(all: []const u8, needle: []const u8) bool {
                return std.mem.indexOf(u8, all, needle) != null;
            }
        }.in;
        try testing.expectEqual(relative, seen(bodies.items, "\"relation\":{\"type\":\"object\""));
        try testing.expectEqual(
            relative,
            seen(bodies.items, "{\"type\":\"string\",\"enum\":[\"parent\"]}"),
        );
        // Off, the filter is ignored, so both lists hold the root, then the lead, and "parent" is
        // no agent id. On, up 1 down 0 holds the lead alone.
        try testing.expectEqual(relative, seen(bodies.items, "{\\\"agents\\\":[]}"));
        try testing.expectEqual(
            relative,
            seen(bodies.items, "{\\\"agents\\\":[{\\\"agent_id\\\":1,"),
        );
        try testing.expectEqual(
            !relative,
            seen(bodies.items, "{\\\"agents\\\":[{\\\"agent_id\\\":0,\\\"mode\\\":\\\"foreground\\\","),
        );
        try testing.expectEqual(relative, seen(bodies.items, "\\\"to_agent_id\\\":1,"));
        try testing.expectEqual(relative, seen(bodies.items, "A directed message from agent 2"));
        try testing.expectEqual(!relative, seen(bodies.items, "send_agent_message needs agent_id"));
    }
}

/// Every request `dir` recorded, with the session id and the date of each named.
fn bodiesNamed(arena: std.mem.Allocator, dir: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: u32 = 0;
    while (true) : (i += 1) {
        const path = try arena.print("{s}/req-{d}.json", .{ dir, i });
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 22)) catch break;
        const entry = try std.json.parseFromSliceLeaky(
            struct { body: []const u8 },
            arena,
            text,
            .{ .ignore_unknown_fields = true },
        );
        // A Responses body names the session in its cache key, and a Messages body names it and
        // the device in `metadata.user_id`.
        const named = try std.json.parseFromSliceLeaky(
            struct { prompt_cache_key: ?[]const u8 =
                null,
            metadata: ?struct { user_id: []const u8 } = null },
            arena,
            entry.body,
            .{ .ignore_unknown_fields = true },
        );
        var body = entry.body;
        if (named.prompt_cache_key) |key| body = try std.mem.replaceOwned(
            u8,
            arena,
            body,
            key,
            "<session>",
        );
        if (named.metadata) |m| {
            const ids = try std.json.parseFromSliceLeaky(
                struct { device_id: []const u8, session_id: []const u8 },
                arena,
                m.user_id,
                .{ .ignore_unknown_fields = true },
            );
            body = try std.mem.replaceOwned(u8, arena, body, ids.session_id, "<session>");
            if (ids.device_id.len != 0) body = try std.mem.replaceOwned(
                u8,
                arena,
                body,
                ids.device_id,
                "<device>",
            );
        }
        // The hand's chunk id and wall time, and a Code Mode cell's, differ between runs.
        for ([_][]const u8{ "Chunk ID: ", "Wall time: ", "nWall time " }) |label| {
            const at = std.mem.indexOf(u8, body, label) orelse continue;
            const end = std.mem.indexOfScalarPos(u8, body, at, '\\') orelse continue;
            body = try std.mem.concat(
                arena,
                u8,
                &.{ body[0 .. at + label.len], "<x>", body[end..] },
            );
        }
        try out.append(arena, try midnight.undated(arena, io, body));
    }
    return out.items;
}

test "the codeMode plugin runs an exec cell in a sandbox and sends what zeptos exec --orchestration code-mode sends" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "work", "sdk", "native" }) |name| try tmp.dir.createDir(
        io,
        name,
        .default_dir,
    );
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);

    // The cell awaits `tools.exec_command({ cmd: "echo hi" })` and passes its output to `text`.
    const sdk_record = try tmp.dir.realPathFileAlloc(io, "sdk", arena);
    {
        var mock: Mock = try .startIn("script", "zeptos/codex-cell.json", sdk_record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{
                zeptos.providers.openai(
                    .{ .api_key = "[REDACTED:api-key]", .base_url = mock.url() },
                ),
            },
            .plugins = &.{
                zeptos.plugins.workspace(.{ .root = work }),
                zeptos.plugins.codeMode(),
            },
        });
        defer client.deinit();
        // Code Mode runs on the codex and claude harnesses only.
        try testing.expectError(
            error.CodeModeUnavailable,
            client.session(.{ .model = "custom-gpt", .harness = .plain }),
        );
        const session = try client.session(.{ .model = "custom-gpt", .harness = .codex });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "say hi", .request_id = "r1" });
        const finished = try session.wait("r1");
        try testing.expectEqual(.completed, finished.status);
        try testing.expectEqualStrings("Done.", finished.result.?.ok.message);
    }

    const native_record = try tmp.dir.realPathFileAlloc(io, "native", arena);
    {
        var mock: Mock = try .startIn("script", "zeptos/codex-cell.json", native_record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var env: std.process.Environ.Map = .init(arena);
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("HOME", work);
        try env.put("ZEPTOS_OPENAI_API_KEY", "sk-test");
        try env.put("ZEPTOS_OPENAI_BASE_URL", mock.url());
        const result = try std.process.run(
            arena,
            io,
            .{
                .argv = &.{
                    zeptos_bin,
                    "exec",
                    "--ephemeral",
                    "--orchestration",
                    "code-mode",
                    "-m",
                    "custom-gpt",
                    "--no-rules",
                    "say hi",
                },
                .cwd = .{ .path = work },
                .environ_map = &env,
            },
        );
        try testing.expect(result.term.success());
        try testing.expectEqualStrings("Done.\n", result.stdout);
    }

    const sdk = try bodiesNamed(arena, sdk_record);
    const native = try bodiesNamed(arena, native_record);
    try testing.expectEqual(2, sdk.len);
    try testing.expectEqual(native.len, sdk.len);
    for (native, sdk) |want, got| try testing.expectEqualStrings(want, got);
    // The cell's text item is the command's output (tests/golden/codex-code-cell).
    try testing.expect(
        std.mem.indexOf(
            u8,
            sdk[1],
            "Wall time <x>\\nOutput:\\n\"},{\"type\":\"input_text\",\"text\":\"hi\\n\"}]",
        ) != null,
    );
}

test "a cell that prints past the output cap ends its exec result with the dropped byte count" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "work", "sdk" }) |name| try tmp.dir.createDir(io, name, .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const record = try tmp.dir.realPathFileAlloc(io, "sdk", arena);
    {
        var mock: Mock = try .startIn("script", "zeptos/codex-cell-flood.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{
                zeptos.providers.openai(.{ .api_key = "sk-test", .base_url = mock.url() }),
            },
            .plugins = &.{
                zeptos.plugins.workspace(.{ .root = work }),
                zeptos.plugins.codeMode(),
            },
        });
        defer client.deinit();
        const session = try client.session(.{ .model = "custom-gpt", .harness = .codex });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "say hi", .request_id = "r1" });
        try testing.expectEqual(.completed, (try session.wait("r1")).status);
    }
    const bodies = try bodiesNamed(arena, record);
    try testing.expectEqual(@as(u64, 2), bodies.len);
    // Each item counts its 65,536 bytes and a newline, so 15 fit in 1,048,576 and the other 5
    // drop: 5 * 65,537 = 327,685 bytes, computed by hand.
    const tail = "{\"type\":\"input_text\",\"text\":\"Output truncated: the script printed " ++
        "327685 more bytes past the 1024 KiB cap.\"}]";
    try testing.expect(std.mem.indexOf(u8, bodies[1], tail) != null);
    const item: [65536]u8 = @splat('x');
    try testing.expectEqual(@as(u64, 15), std.mem.count(u8, bodies[1], &item));
}

test "the codeMode plugin runs a claude cell's nested Claude tools as zeptos exec --orchestration code-mode does" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    var records: [2][]const u8 = undefined;
    // The cell runs Bash, Write, Edit, Read, and a failing Bash in its working directory, so each
    // run gets one of the same name, and the bodies name the same paths.
    for (0..2) |run| {
        const name = if (run == 0) "sdk" else "native";
        try tmp.dir.createDir(io, name, .default_dir);
        records[run] = try tmp.dir.realPathFileAlloc(io, name, arena);
        try tmp.dir.deleteTree(io, "work");
        try tmp.dir.createDir(io, "work", .default_dir);
        const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
        var mock: Mock = try .startIn("script", "zeptos/claude-cell.json", records[run]);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        if (run == 0) {
            var client: zeptos.Client = try .init(testing.allocator, io, .{
                .providers = &.{
                    zeptos.providers.anthropic(
                        .{ .api_key = "sk-test", .base_url = mock.url() },
                    ),
                },
                .plugins = &.{
                    zeptos.plugins.workspace(.{ .root = work }),
                    zeptos.plugins.codeMode(),
                },
            });
            defer client.deinit();
            const session = try client.session(.{ .model = "custom-claude" });
            defer session.deinit();
            _ = try session.send(.{ .prompt = "run it", .request_id = "r1" });
            const finished = try session.wait("r1");
            try testing.expectEqual(.completed, finished.status);
            try testing.expectEqualStrings("Done.", finished.result.?.ok.message);
        } else {
            var env: std.process.Environ.Map = .init(arena);
            try env.put("PATH", "/usr/bin:/bin");
            try env.put("HOME", work);
            try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-test");
            try env.put("ZEPTOS_ANTHROPIC_BASE_URL", mock.url());
            const result = try std.process.run(
                arena,
                io,
                .{
                    .argv = &.{
                        zeptos_bin,
                        "exec",
                        "--ephemeral",
                        "--orchestration",
                        "code-mode",
                        "-m",
                        "custom-claude",
                        "--no-rules",
                        "run it",
                    },
                    .cwd = .{ .path = work },
                    .environ_map = &env,
                },
            );
            try testing.expect(result.term.success());
            try testing.expectEqualStrings("Done.\n", result.stdout);
        }
    }

    const sdk = try bodiesNamed(arena, records[0]);
    const native = try bodiesNamed(arena, records[1]);
    try testing.expectEqual(3, sdk.len);
    try testing.expectEqual(native.len, sdk.len);
    for (native, sdk) |want, got| try testing.expectEqualStrings(want, got);
    // The failing Bash call's JSON value (tests/golden/claude-code-cell).
    try testing.expect(
        std.mem.indexOf(
            u8,
            sdk[1],
            "\\\"failed\\\":{\\\"stdout\\\":\\\"\\\",\\\"stderr\\\":\\\"oops\\\\n\\\",\\\"exit_c" ++
                "ode\\\":3,",
        ) != null,
    );
}

test "Code Mode refuses a plugin tool whose global name a nested tool or another plugin tool has, as TypeScript does" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(work);
    const Refused = struct {
        fn run(
            _: ?*anyopaque,
            _: zeptos.plugin.ToolCall,
        ) anyerror!zeptos.plugin.Result { // tidy: vtable
            return .{ .text = "x" };
        }
    };
    // `a-b` and `a_b` are both `tools.a_b` in a cell. Every nested tool of the claude harness is
    // a top-level tool too, so a plugin tool with its name is refused in both modes.
    const pairs = [_][]const zeptos.plugin.Tool{
        &.{
            .{ .name = "a-b", .description = "d", .input_schema = "{\"type\":\"object\"}" },
            .{ .name = "a_b", .description = "d", .input_schema = "{\"type\":\"object\"}" },
        },
    };
    for (pairs) |definitions| {
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{
                zeptos.providers.anthropic(
                    .{ .api_key = "sk-test", .base_url = "http://127.0.0.1:9" },
                ),
            },
            .plugins = &.{
                zeptos.plugins.workspace(.{ .root = work }),
                zeptos.plugins.codeMode(),
                .{ .id = "tools", .tools = definitions, .run = .{ .call = Refused.run } },
            },
        });
        defer client.deinit();
        try testing.expectError(
            error.InvalidCommand,
            client.session(.{ .model = "custom-claude" }),
        );
        // Direct calls name each tool as the host does, so the names do not meet.
        const direct = try client.session(.{ .model = "custom-claude", .orchestration = .direct });
        direct.deinit();
    }
}

test "an attachment whose base64 the decoder refuses is refused at send" {
    var client: zeptos.Client = try .init(testing.allocator, testing.io, .{
        .providers = &.{
            zeptos.providers.anthropic(.{ .api_key = "sk-test", .base_url = "http://127.0.0.1:9" }),
        },
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "custom-claude" });
    defer session.deinit();
    // `iVBORw==` with one of its four unused bits set, then characters out of place.
    for ([_][]const u8{ "iVBORx==", "iVBORwF=", "iVB=Rw==", "iVBORw" }) |data| {
        try testing.expectError(error.InvalidCommand, session.send(.{
            .prompt = "what is this?",
            .attachments = &.{.{ .media_type = "image/png", .data = data }},
        }));
    }
}

test "the hand plugin runs a tree's cells here and every agent's calls on the hand, as zeptos does" {
    try treeOnHand(false, .brain);
    try treeOnHand(true, .brain);
    // The scripts of the lead and of both agents move to the hand, and every answer stays the same.
    try treeOnHand(false, .hand);
    try treeOnHand(true, .hand);
}

fn treeOnHand(named: bool, cells: zeptos.plugin.Hand.Cells) !void {
    // `cell-agents-drives-bound.json`: two agents' cells run Bash. Agent 1 holds the file `a-busy`
    // for 5 s, and agent 2 submits `PAR1ALLEL` when it finds it 0.5 s in, else `SER1IAL`. The hand
    // runs one call at a time, so agent 2's check waits for agent 1's sleep. The answers are zeptos's
    // in replay and TypeScript's in hand.test.ts.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "brain", "hand" }) |name| try tmp.dir.createDir(io, name, .default_dir);
    const brain = try tmp.dir.realPathFileAlloc(io, "brain", arena);
    const hand_dir = try tmp.dir.realPathFileAlloc(io, "hand", arena);
    const frames = try std.fs.path.join(arena, &.{ hand_dir, "..", "frames" });
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    // The hand notes the brain's close on stderr, which the test runner reads as a failure.
    const command = try arena.print(
        "tee -a {s} | {s} hand --stdio --name h1 -C {s} 2>/dev/null",
        .{ frames, zeptos_bin, hand_dir },
    );
    var mock: Mock = try .startIn("script", "zeptos/cell-agents-drives-bound.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    const local = if (named) @as(?[]const u8, "local") else null;
    const plugins = [_]zeptos.Plugin{
        zeptos.plugins.hand(.{ .cells = cells, .id = "cloud", .command = try arena.print(
            "{s} hand --stdio -C {s} 2>/dev/null",
            .{ zeptos_bin, brain },
        ) }),
        zeptos.plugins.hand(.{ .cells = cells, .id = local, .command = command, .root = brain }),
        zeptos.plugins.codeMode(),
    };
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = if (named) &plugins else plugins[1..],
    });
    defer client.deinit();
    const session = try client.session(.{
        .model = "custom-claude",
        .max_depth = 2,
        .hand = if (named) "cloud" else null,
    });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "ping", .request_id = "r1", .hand = local });
    var messages: std.ArrayList([]const u8) = .empty;
    while (try session.next()) |event| if (event.payload == .run_completed) {
        try messages.append(
            arena,
            try arena.dupe(u8, session.get(event.request_id).?.result.?.ok.message),
        );
    };
    // The completions arrive in either order.
    std.mem.sort([]const u8, messages.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    try testing.expectEqualStrings(
        "Got A.,Serial.,Waiting.",
        try std.mem.join(arena, ",", messages.items),
    );
    // The cells call the agent tools, which only the brain serves, so none ran on the hand.
    const sent = try std.Io.Dir.cwd().readFileAlloc(io, frames, arena, .limited(4 << 20));
    try testing.expectEqual(2, std.mem.count(u8, sent, "{\"Call\":{\"name\":\"Bash\""));
    for (tree_sessions: {
        var nodes = try session.tree(testing.allocator);
        defer nodes.deinit();
        const ids = try arena.alloc([]const u8, nodes.nodes.len);
        for (ids, nodes.nodes) |*id, node| id.* = try arena.dupe(u8, node.session_id);
        break :tree_sessions ids;
    }) |id| {
        const step = try arena.print("{{\"CellStep\":{{\"session_id\":\"{s}\"", .{id});
        try testing.expectEqual(cells == .hand, std.mem.indexOf(u8, sent, step) != null);
        // Each turn drops its session's cells at its end, while the session stays open.
        const drop = try arena.print("{{\"CellDrop\":{{\"session_id\":\"{s}\"", .{id});
        var requests = std.mem.tokenizeScalar(u8, sent, '\n');
        const dropped = while (requests.next()) |request| {
            if (std.mem.indexOf(u8, request, drop) != null and
                std.mem.indexOf(u8, request, "\"op\":") == null) break true;
        } else false;
        try testing.expectEqual(cells == .hand, dropped);
    }
    try testing.expect(std.mem.indexOf(u8, sent, "{\"Execute\":{") == null);
    var tree = try session.tree(testing.allocator);
    defer tree.deinit();
    try testing.expectEqual(3, tree.nodes.len);
    for (tree.nodes[1..], [_][]const u8{ "Task A.", "Task B." }) |node, prompt| {
        try testing.expectEqualStrings(prompt, node.prompt);
        try testing.expectEqual(.completed, node.status);
    }
}

test "each agent has a hand of its own, whose command reads the agent's session" {
    // `cell-agents-drives-bound.json`, as in `treeOnHand`: agent 1's Bash holds the file `a-busy` for
    // 5 s, and agent 2 submits `PAR1ALLEL` when it finds it, else `SER1IAL`. One hand for both runs
    // agent 2's check after agent 1's sleep. Two hands in one folder run them side by side.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "work", .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    var mock: Mock = try .startIn("script", "zeptos/cell-agents-drives-bound.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{
            zeptos.plugins.hand(.{
                .command = try arena.print(
                    "echo \"agent=${{ZEPTOS_AGENT_SESSION-root}} $$\" >> {s}/../started; " ++
                        "exec {s} hand --stdio -C {s} 2>/dev/null",
                    .{ work, zeptos_bin, work },
                ),
                .idle_ms = 20,
                .scope = .isolate,
                .workspace = work,
            }),
            zeptos.plugins.codeMode(),
        },
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "custom-claude", .max_depth = 2 });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    var parallel = false;
    while (try session.next()) |event| if (event.payload == .run_completed) {
        const message = session.get(event.request_id).?.result.?.ok.message;
        if (std.mem.eql(u8, message, "Parallel.")) parallel = true;
        try testing.expect(!std.mem.eql(u8, message, "Serial."));
    };
    try testing.expect(parallel);
    // Only the agents call Bash, so the root's hand never starts.
    var tree = try session.tree(testing.allocator);
    defer tree.deinit();
    const started = try tmp.dir.readFileAlloc(io, "started", arena, .limited(4096));
    try testing.expectEqual(2, std.mem.count(u8, started, "\n"));
    for (tree.nodes[1..]) |node| try testing.expect(std.mem.indexOf(
        u8,
        started,
        try arena.print("agent={s} ", .{node.session_id}),
    ) != null);
    // Each agent's hand ends after its idle turn, while the session stays open.
    var lines = std.mem.tokenizeScalar(u8, started, '\n');
    while (lines.next()) |line| {
        const space = std.mem.lastIndexOfScalar(u8, line, ' ').?;
        const pid = try std.fmt.parseInt(i32, line[space + 1 ..], 10);
        for (0..500) |_| {
            std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch break;
            try io.sleep(.fromMilliseconds(10), .awake);
        } else return error.TestTimeout;
    }
}

test "an agent saved without a second hand runs a command there, with its own hand's files" {
    // `hand-offload-agents.json`: agent 1 writes `draft` in the first turn. In the second it calls
    // `run_on_hand`, whose command waits for `release` and copies `draft` to `built`.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    const made = try std.process.run(arena, io, .{
        .argv = &.{
            "sh",
            "-c",
            "git init -q work && cd work && " ++
                "git -c user.name=a -c user.email=a@b commit -q --allow-empty -m one && " ++
                "git clone -q . ../mac",
        },
        .cwd = .{ .path = root },
    });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, made.term);
    var mock: Mock = try .startIn("script", "zeptos/hand-offload-agents.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const own = zeptos.plugins.hand(.{
        .command = try arena.print(
            "echo \"agent=${{ZEPTOS_AGENT_SESSION-root}}\" >> {s}/started; " ++
                "exec {s} hand --stdio -C {s}/work 2>/dev/null",
            .{ root, zeptos_bin, root },
        ),
        .scope = .isolate,
        .workspace = try arena.print("{s}/work", .{root}),
    });
    const mac = zeptos.plugins.hand(.{
        .command = try arena.print(
            "echo $$ >> {s}/mac-started; exec {s} hand --stdio -C {s}/mac 2>/dev/null",
            .{ root, zeptos_bin, root },
        ),
        .description = "A Mac with Xcode.",
        .id = "mac",
        .idle_ms = 20,
        .workspace = try arena.print("{s}/mac", .{root}),
    });
    const providers: []const zeptos.Provider =
        &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })};
    {
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = providers,
            .plugins = &.{ own, zeptos.plugins.codeMode() },
            .store = memory.store(),
        });
        defer client.deinit();
        const session = try client.session(.{ .id = "s1", .model = "custom-claude", .max_depth = 2 });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "start", .request_id = "r1" });
        while (try session.next()) |_| {}
    }
    // The order of the two hands does not matter.
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = providers,
        .plugins = &.{ mac, own, zeptos.plugins.codeMode() },
        .store = memory.store(),
    });
    defer client.deinit();
    const session = try client.session(.{ .id = "s1", .model = "custom-claude", .max_depth = 2 });
    defer session.deinit();
    // No turn runs on a hand that only takes commands.
    try testing.expectError(error.HandUnavailable, session.send(.{ .prompt = "x", .hand = "mac" }));
    _ = try session.send(.{ .prompt = "build it", .request_id = "r2" });
    // The command outlives the session's own turn.
    while (try session.next()) |event| if (event.payload == .run_completed) break;
    try testing.expectEqualStrings("Sent.", session.get("r2").?.result.?.ok.message);
    try tmp.dir.writeFile(io, .{ .sub_path = "release", .data = "" });
    for (0..1000) |_| {
        if (tmp.dir.access(io, "work/built", .{})) break else |_| {}
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestTimeout;
    for ([_][]const u8{ "mac/draft", "mac/built", "work/built" }) |path|
        try testing.expectEqualStrings("words\n", try tmp.dir.readFileAlloc(io, path, arena, .limited(64)));
    // Only the agent's own hand gave the files, once in each process of the session.
    var tree = try session.tree(testing.allocator);
    defer tree.deinit();
    const line = try arena.print("agent={s}\n", .{tree.nodes[1].session_id});
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ line, line }),
        try tmp.dir.readFileAlloc(io, "started", arena, .limited(4096)),
    );
    // The second hand ends after its idle time, with no turn of the session to end it.
    const started = try tmp.dir.readFileAlloc(io, "mac-started", arena, .limited(64));
    const pid = try std.fmt.parseInt(i32, std.mem.trimEnd(u8, started, "\n"), 10);
    for (0..500) |_| {
        std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestTimeout;
}

test "a second hand does not rest between the steps of an agent's command" {
    // `hand-offload-twice.json`: an agent runs two commands there in turn. Each packs the files here
    // for longer than the idle time, which the first command's end started.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    const made = try std.process.run(arena, io, .{
        .argv = &.{
            "sh",
            "-c",
            "git init -q work && cd work && " ++
                "git -c user.name=a -c user.email=a@b commit -q --allow-empty -m one && " ++
                "git clone -q . ../mac && echo words > draft && mkdir ../bin && " ++
                "printf '#!/bin/sh\\ncase \"$*\" in *pack-objects*) echo pack >> %s/log; sleep 1.5;; " ++
                "esac\\nexec %s \"$@\"\\n' \"${PWD%/work}\" \"$(command -v git)\" > ../bin/git && " ++
                "chmod +x ../bin/git",
        },
        .cwd = .{ .path = root },
    });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, made.term);
    var mock: Mock = try .startIn("script", "zeptos/hand-offload-twice.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{
            zeptos.plugins.hand(.{
                .command = try arena.print(
                    "PATH={s}/bin:$PATH exec {s} hand --stdio -C {s}/work 2>/dev/null",
                    .{ root, zeptos_bin, root },
                ),
                .scope = .isolate,
                .workspace = try arena.print("{s}/work", .{root}),
            }),
            zeptos.plugins.hand(.{
                .command = try arena.print(
                    "echo start >> {s}/log; exec {s} hand --stdio -C {s}/mac 2>/dev/null",
                    .{ root, zeptos_bin, root },
                ),
                .description = "A Mac with Xcode.",
                .id = "mac",
                .idle_ms = 500,
                .workspace = try arena.print("{s}/mac", .{root}),
            }),
            zeptos.plugins.codeMode(),
        },
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "custom-claude", .max_depth = 2 });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "start", .request_id = "r1" });
    while (try session.next()) |_| {}
    // The hand may rest between the two commands, but a start after the last pack is mid-command.
    const log = try tmp.dir.readFileAlloc(io, "log", arena, .limited(64));
    try testing.expectEqual(2, std.mem.count(u8, log, "pack\n"));
    try testing.expect(std.mem.endsWith(u8, log, "pack\n"));
}

test "a steer and a turn's end do not wait for another agent's call on the hand" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    // `async` runs its call on the caller's thread here, as in a server with more busy tasks than
    // processors.
    var threaded: std.Io.Threaded = .init(testing.allocator, .{
        .async_limit = .nothing,
        .environ = testing.environ,
    });
    defer threaded.deinit();
    // Agent 1's Bash writes `busy`, waits for `release` for at most 10 s, then writes `ended`. The
    // hand runs one Bash call at a time, so the root's `echo quick` waits behind it.
    var mock: Mock = try .startIn("script", "zeptos/hand-steer-agents.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, threaded.io(), .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{
            zeptos.plugins.hand(.{ .root = work, .command = try arena.print(
                "{s} hand --stdio -C {s} 2>/dev/null",
                .{ zeptos_bin, work },
            ) }),
            zeptos.plugins.codeMode(),
        },
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "custom-claude", .max_depth = 2 });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "start", .request_id = "r1" });
    while (try session.next()) |event| if (event.payload == .run_completed) break;
    for (0..500) |_| {
        if (tmp.dir.access(io, "busy", .{})) break else |_| {}
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.AgentNeverRan;

    _ = try session.send(.{ .prompt = "check it", .request_id = "r2" });
    while (try session.next()) |event| if (event.payload == .tool_call and
        std.mem.eql(u8, event.payload.tool_call.tool, "Bash")) break;
    _ = try session.send(.{ .prompt = "what are you doing", .request_id = "r3", .steer = true });
    var steered = false;
    while (try session.next()) |event| switch (event.payload) {
        .run_steered => steered = true,
        // The model answered the steer while agent 1's call still runs on the hand.
        .assistant_message => |m| if (std.mem.eql(u8, m.text, "Steered."))
            try testing.expectError(error.FileNotFound, tmp.dir.access(io, "ended", .{})),
        .run_completed => break,
        else => {},
    };
    try testing.expect(steered);
    try testing.expectEqualStrings("Steered.", session.get("r2").?.result.?.ok.message);
    // So did the turn's end on the hand.
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "ended", .{}));

    // The end of the root's turn left agent 1's call alone.
    try tmp.dir.writeFile(io, .{ .sub_path = "release", .data = "" });
    var last: []const u8 = "";
    while (try session.next()) |event| if (event.payload == .run_completed) {
        last = try arena.dupe(u8, session.get(event.request_id).?.result.?.ok.message);
    };
    try testing.expectEqualStrings("Got it.", last);
    try tmp.dir.access(io, "ended", .{});
}

test "a script on the hand thaws on another hand after the brain stops, from a snapshot longer than a frame" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "work", "record" }) |name| try tmp.dir.createDir(io, name, .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const record = try tmp.dir.realPathFileAlloc(io, "record", arena);
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    // The script fills 1,200,000 bytes with random numbers, prints `before`, and waits on `sleep 30`.
    var mock: Mock = try .startIn("script", "zeptos/hand-cell-thaw.json", record);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{
            zeptos.plugins.hand(.{ .cells = .hand, .root = work, .command = try arena.print(
                "tee -a {s}/frames | {s} hand --stdio -C {s} 2>/dev/null",
                .{ work, zeptos_bin, work },
            ) }),
            zeptos.plugins.codeMode(),
        },
        .store = memory.store(),
    });
    defer client.deinit();
    {
        const session = try client.session(.{ .id = "s1", .model = "custom-claude" });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "go", .request_id = "r1" });
        while (try session.next()) |event| if (event.payload == .tool_call and
            std.mem.eql(u8, event.payload.tool_call.tool, "Bash")) break;
    }
    const session = try client.session(.{ .id = "s1", .model = "custom-claude" });
    defer session.deinit();
    const finished = try session.wait("r1");
    try testing.expectEqualStrings("Done.", finished.result.?.ok.message);
    const bodies = try bodiesNamed(arena, record);
    const last = bodies[bodies.len - 1];
    // The Park-Miller generator from seed 1 reaches 1,323,815,419 at step 300,000, computed in
    // Python, so the state is the one the first brain's cell built.
    try testing.expect(std.mem.indexOf(u8, last, "state 300000 1323815419 48271 cut") != null);
    // Without a snapshot, the script would run again from its short source, in one piece.
    const sent = try tmp.dir.readFileAlloc(io, "work/frames", arena, .limited(16 << 20));
    try testing.expect(std.mem.indexOf(u8, sent, "\"more\":true") != null);
    // The command never ran a second time.
    const runs = tmp.dir.readFileAlloc(io, "work/runs", arena, .limited(64)) catch "";
    try testing.expect(runs.len <= "run\n".len);
}

test "a message does not wait for a script that computes on the hand, and the hand still answers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    // The script is `while (true) {}`, which runs until its fuel ends or the hand does.
    var mock: Mock = try .startIn("script", "zeptos/hand-cell-busy.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{
            zeptos.plugins.hand(.{ .cells = .hand, .root = work, .command = try arena.print(
                "tee -a {s}/frames | {s} hand --stdio -C {s} 2>/dev/null",
                .{ work, zeptos_bin, work },
            ) }),
            zeptos.plugins.codeMode(),
        },
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "custom-claude" });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "start", .request_id = "r1" });
    while (try session.next()) |event| if (event.payload == .tool_call) break;
    _ = try session.send(.{ .prompt = "what are you doing", .request_id = "r2", .steer = true });
    const finished = try session.wait("r1");
    // `Done.` would answer a script that ended first.
    try testing.expectEqualStrings("Steered.", finished.result.?.ok.message);
    // The end of the turn drops the script, whose step the hand still runs.
    const sent = try tmp.dir.readFileAlloc(io, "frames", arena, .limited(1 << 20));
    try testing.expectEqual(1, std.mem.count(u8, sent, "{\"CellStep\":"));
    try testing.expect(std.mem.indexOf(u8, sent, "{\"CellDrop\":") != null);
}

test "after a stop, the next turn's script does not wait for the stopped one on the hand" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    // With a store, the cancel reaches the hand before the turn ends.
    var shared: Shared = .{ .memory = .init(testing.allocator) };
    defer shared.memory.deinit();
    var mock: Mock = try .startIn("script", "zeptos/hand-cell-busy.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{
            zeptos.plugins.hand(.{ .cells = .hand, .root = work, .command = try arena.print(
                "tee -a {s}/frames | {s} hand --stdio -C {s} 2>/dev/null",
                .{ work, zeptos_bin, work },
            ) }),
            zeptos.plugins.codeMode(),
        },
        .store = shared.store(),
    });
    defer client.deinit();
    const session = try client.session(.{ .id = "s1", .inbox = true, .model = "custom-claude" });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "start", .request_id = "r1" });
    var canceler = try io.concurrent(cancelOnHand, .{ &client, tmp.dir });
    while (try session.next()) |_| {}
    try canceler.await(io);
    try testing.expectEqual(.cancelled, session.get("r1").?.status);
    const started: std.Io.Timestamp = .now(io, .awake);
    _ = try session.send(.{ .prompt = "run again", .request_id = "r2" });
    const finished = try session.wait("r2");
    try testing.expectEqualStrings("Ran.", finished.result.?.ok.message);
    try testing.expect(started.untilNow(io, .awake).toMilliseconds() < 10_000);
}

/// Cancels the running request once the hand has the step of its script, whose bytes `tee` copies to
/// `frames` in `work`.
fn cancelOnHand(client: *const zeptos.Client, work: std.Io.Dir) !void {
    for (0..2000) |_| {
        const sent = work.readFileAlloc(io, "frames", testing.allocator, .limited(1 << 20)) catch "";
        defer testing.allocator.free(sent);
        if (std.mem.indexOf(u8, sent, "{\"CellStep\":") != null) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.NoStep;
    const answer = try client.inbox().cancel(.{ .session_id = "s1", .request_id = "r1" });
    try testing.expectEqual(.cancelled, answer);
}

test "a hand that cannot run a script fails it, and the script never runs in this process" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "work", "record" }) |name| try tmp.dir.createDir(io, name, .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const record = try tmp.dir.realPathFileAlloc(io, "record", arena);
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    var mock: Mock = try .startIn("script", "zeptos/codex-cell-pwd.json", record);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.openai(.{ .api_key = "k", .base_url = mock.url() })},
        .plugins = &.{
            // The renamed operation is one the hand does not know, as `CellStep` is to an older one.
            zeptos.plugins.hand(.{ .cells = .hand, .root = work, .command = try arena.print(
                "sed -u 's/\"CellStep\"/\"Unheard\"/' | {s} hand --stdio -C {s} 2>/dev/null",
                .{ zeptos_bin, work },
            ) }),
            zeptos.plugins.codeMode(),
        },
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "custom-gpt", .harness = .codex });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "say hi", .request_id = "r1" });
    try testing.expectEqual(.completed, (try session.wait("r1")).status);
    const bodies = try bodiesNamed(arena, record);
    try testing.expectEqual(2, bodies.len);
    try testing.expect(std.mem.indexOf(u8, bodies[1], "Update zeptos on the hand.") != null);
}

test "a close stops an agent while its call runs on the hand" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    // Agent 1's Bash writes `busy`, waits for `release` for at most 10 s, then writes `ended`.
    var mock: Mock = try .startIn("script", "zeptos/hand-steer-agents.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{
            zeptos.plugins.hand(.{ .root = work, .command = try arena.print(
                "{s} hand --stdio -C {s} 2>/dev/null",
                .{ zeptos_bin, work },
            ) }),
            zeptos.plugins.codeMode(),
        },
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "custom-claude", .max_depth = 2 });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "start", .request_id = "r1" });
    while (try session.next()) |event| if (event.payload == .run_completed) break;
    for (0..500) |_| {
        if (tmp.dir.access(io, "busy", .{})) break else |_| {}
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.AgentNeverRan;

    const stopped: std.Io.Timestamp = .now(io, .awake);
    try session.child().close(1);
    try testing.expect(stopped.untilNow(io, .awake).toMilliseconds() < 5_000);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "ended", .{}));
}

test "queued turns select named hands at dispatch and reuse each attachment" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    var commands: [2][]const u8 = undefined;
    for ([_][]const u8{ "local", "cloud" }, &commands) |name, *command| {
        try tmp.dir.createDir(io, name, .default_dir);
        const root = try tmp.dir.realPathFileAlloc(io, name, arena);
        command.* = try arena.print(
            "echo {s} >> {s}/../starts && exec {s} hand --stdio --name {s} -C {s} 2>/dev/null",
            .{ name, root, zeptos_bin, name, root },
        );
    }
    var mock: Mock = try .start("zeptos/hand-turns.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.openai(.{ .base_url = mock.url() })},
        .plugins = &.{
            zeptos.plugins.hand(.{
                .id = "local",
                .command = commands[0],
                .allowed_tools = &.{"exec"},
            }),
            zeptos.plugins.hand(.{
                .id = "cloud",
                .command = commands[1],
                .allowed_tools = &.{"exec_command"},
            }),
            zeptos.plugins.hand(.{ .id = "offline", .command = "exit 1" }),
        },
    });
    defer client.deinit();
    try testing.expectError(error.HandUnavailable, client.session(.{ .harness = .codex }));
    const session = try client.session(.{
        .harness = .codex,
        .model = "custom-gpt",
        .hand = "cloud",
        .orchestration = .direct,
    });
    defer session.deinit();
    try testing.expectError(error.HandUnavailable, session.send(.{ .prompt = "x", .hand = "bad" }));
    const cut = try session.send(.{ .prompt = "cut", .hand = "local" });
    _ = try session.cancel(.{ .request_id = cut.id });
    try testing.expectEqual(.cancelled, (try session.wait(cut.id)).status);
    const first = try session.send(.{ .prompt = "first" });
    const second = try session.send(.{ .prompt = "second", .hand = "local" });
    const third = try session.send(.{ .prompt = "third" });
    try testing.expectEqual(.queued, second.status);
    try testing.expectEqual(.queued, third.status);
    try testing.expectEqual(.completed, (try session.wait(first.id)).status);
    try testing.expectEqualStrings(
        "cloud\n",
        try tmp.dir.readFileAlloc(io, "starts", arena, .limited(128)),
    );
    try testing.expectEqual(.completed, (try session.wait(second.id)).status);
    // The same exec_command reaches only the hand whose list contains the exact name.
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "local/visits", .{}));
    try testing.expectEqual(.completed, (try session.wait(third.id)).status);
    try testing.expectEqualStrings(
        "visit\nvisit\n",
        try tmp.dir.readFileAlloc(io, "cloud/visits", arena, .limited(128)),
    );
    try testing.expectEqualStrings(
        "cloud\nlocal\n",
        try tmp.dir.readFileAlloc(io, "starts", arena, .limited(128)),
    );
    const failed = try session.send(.{ .prompt = "fourth", .hand = "offline" });
    try testing.expectEqual(.failed, (try session.wait(failed.id)).status);
}

test "a session on a hand that switches to the grok harness ends each command at its timeout" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "hand", "record" }) |name| try tmp.dir.createDir(io, name, .default_dir);
    const root = try tmp.dir.realPathFileAlloc(io, "hand", arena);
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    var first: Mock = try .start("zeptos/codex-ping.json", null);
    defer first.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var second: Mock = try .start(
        "zeptos/hand-grok-timeout.json",
        try tmp.dir.realPathFileAlloc(io, "record", arena),
    );
    defer second.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{
            zeptos.providers.openai(.{ .api_key = "k", .base_url = first.url() }),
            zeptos.providers.xai(.{ .api_key = "k", .base_url = second.url() }),
        },
        .plugins = &.{zeptos.plugins.hand(.{
            .command = try arena.print("{s} hand --stdio -C {s}", .{ zeptos_bin, root }),
        })},
    });
    defer client.deinit();
    const session = try client.session(.{
        .harness = .codex,
        .model = "custom-gpt",
        .orchestration = .direct,
    });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    try testing.expectEqual(.completed, (try session.wait("r1")).status);
    try testing.expectError(
        error.HandUnavailable,
        session.settings(.{ .harness = .plain, .model = "custom-gpt" }),
    );
    try session.settings(.{ .harness = .grok, .model = "grok-4.7", .provider = "xai" });
    _ = try session.send(.{ .prompt = "say hi", .request_id = "r2" });
    try testing.expectEqual(.completed, (try session.wait("r2")).status);
    // The harness offers no tool that stops a background command, so the hand must start none.
    const sent = try tmp.dir.readFileAlloc(io, "record/req-1.json", arena, .limited(1 << 20));
    try testing.expect(std.mem.indexOf(u8, sent, "started") != null);
    try testing.expect(std.mem.indexOf(u8, sent, "Command timed out after") != null);
}

test "the hand plugin runs a codex call on zeptos hand and sends what zeptos exec --hand sends" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "brain", "hand", "sdk", "native", "code" }) |name| try tmp.dir.createDir(
        io,
        name,
        .default_dir,
    );
    const brain = try tmp.dir.realPathFileAlloc(io, "brain", arena);
    const hand_dir = try tmp.dir.realPathFileAlloc(io, "hand", arena);
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    const command = try arena.print("{s} hand --stdio --name h1 -C {s}", .{ zeptos_bin, hand_dir });

    const sdk_record = try tmp.dir.realPathFileAlloc(io, "sdk", arena);
    {
        var mock: Mock = try .start("zeptos/codex-exec-echo.json", sdk_record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{
                zeptos.providers.openai(.{ .api_key = "sk-test", .base_url = mock.url() }),
            },
            .plugins = &.{zeptos.plugins.hand(.{ .command = command, .root = brain })},
        });
        defer client.deinit();
        // The plain harness has no tools for a hand to run.
        try testing.expectError(
            error.HandUnavailable,
            client.session(.{ .model = "custom-gpt", .harness = .plain }),
        );
        const session = try client.session(.{
            .orchestration = .direct,
            .model = "custom-gpt",
            .harness = .codex,
        });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "say hi", .request_id = "r1" });
        const finished = try session.wait("r1");
        try testing.expectEqual(.completed, finished.status);
        try testing.expectEqualStrings("Done.", finished.result.?.ok.message);
    }

    const native_record = try tmp.dir.realPathFileAlloc(io, "native", arena);
    {
        var mock: Mock = try .start("zeptos/codex-exec-echo.json", native_record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var env: std.process.Environ.Map = .init(arena);
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("HOME", brain);
        try env.put("ZEPTOS_OPENAI_API_KEY", "sk-test");
        try env.put("ZEPTOS_OPENAI_BASE_URL", mock.url());
        const result = try std.process.run(
            arena,
            io,
            .{
                .argv = &.{
                    zeptos_bin,
                    "exec",
                    "--orchestration",
                    "direct",
                    "--ephemeral",
                    "-m",
                    "custom-gpt",
                    "--hand",
                    command,
                    "say hi",
                },
                .cwd = .{ .path = brain },
                .environ_map = &env,
            },
        );
        try testing.expect(result.term.success());
        try testing.expectEqualStrings("Done.\n", result.stdout);
    }

    const sdk = try bodiesNamed(arena, sdk_record);
    const native = try bodiesNamed(arena, native_record);
    try testing.expectEqual(2, sdk.len);
    try testing.expectEqual(native.len, sdk.len);
    for (native, sdk) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expect(std.mem.indexOf(u8, sdk[0], "Hands ready for this session: h1") != null);

    // Without `--orchestration`, `zeptos exec --hand` runs Code Mode: the cell runs beside `zeptos`, and
    // its nested `pwd` runs in the hand's directory.
    const code_record = try tmp.dir.realPathFileAlloc(io, "code", arena);
    {
        var mock: Mock = try .start("zeptos/codex-cell-pwd.json", code_record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var env: std.process.Environ.Map = .init(arena);
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("HOME", brain);
        try env.put("ZEPTOS_OPENAI_API_KEY", "sk-test");
        try env.put("ZEPTOS_OPENAI_BASE_URL", mock.url());
        const result = try std.process.run(
            arena,
            io,
            .{
                .argv = &.{
                    zeptos_bin,
                    "exec",
                    "--ephemeral",
                    "-m",
                    "custom-gpt",
                    "--hand",
                    command,
                    "say hi",
                },
                .cwd = .{ .path = brain },
                .environ_map = &env,
            },
        );
        try testing.expect(result.term.success());
        try testing.expectEqualStrings("Done.\n", result.stdout);
    }
    const code = try bodiesNamed(arena, code_record);
    const output = try arena.print("{{\"type\":\"input_text\",\"text\":\"{s}\\n\"}}]", .{hand_dir});
    try testing.expect(std.mem.indexOf(u8, code[code.len - 1], output) != null);
}

test "the host sends one agent a prompt, and next returns each agent's events with child_events" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // The root spawns a greeter, which submits `hello`. The host then sends the greeter `Now say
    // bye.`, which it answers `Said bye.` to the host alone: the root runs no turn on it.
    var mock: Mock = try .startIn("script", "zeptos/agents-host-message.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
    });
    defer client.deinit();
    const session = try client.session(
        .{
            .orchestration = .direct,
            .model = "custom-claude",
            .max_depth = 2,
            .child_events = true,
        },
    );
    defer session.deinit();
    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });

    var root: std.ArrayList([]const u8) = .empty;
    var child: std.ArrayList([]const u8) = .empty;
    var tools: std.ArrayList([]const u8) = .empty;
    const drain = struct {
        fn run(
            s: *zeptos.Session,
            a: std.mem.Allocator,
            r: *std.ArrayList([]const u8),
            c: *std.ArrayList([]const u8),
            t: *std.ArrayList([]const u8),
        ) !void {
            while (try s.next()) |event| switch (event.payload) {
                .assistant_message => |m| if (m.text.len > 0) try (if (event.agent == 0) r else c).append(a, try a.dupe(u8, m.text)),
                .tool_call => |call| if (event.agent == 0) try t.append(
                    a,
                    try a.dupe(u8, call.tool),
                ),
                .run_completed => if (event.agent == 1) try c.append(a, "completed"),
                else => {},
            };
        }
    }.run;
    try drain(session, arena, &root, &child, &tools);
    try testing.expectEqual(2, root.items.len);
    try testing.expectEqualStrings("Done.", root.items[1]);
    // The root's own spawn_agent call is one of its events.
    try testing.expectEqual(1, tools.items.len);
    try testing.expectEqualStrings("spawn_agent", tools.items[0]);
    try testing.expectEqualStrings("Submitted.", child.items[0]);
    try testing.expectEqualStrings("completed", child.items[child.items.len - 1]);

    try session.child().retain(1);
    try session.child().retain(1);
    child.clearRetainingCapacity();
    const farewell = try session.child().send(.{ .id = 1, .prompt = "Now say bye." });
    try testing.expectEqual(36, farewell.id.len);
    try drain(session, arena, &root, &child, &tools);
    try testing.expectEqual(2, root.items.len);
    try testing.expectEqual(2, child.items.len);
    try testing.expectEqualStrings("Said bye.", child.items[0]);
    try testing.expectEqualStrings("completed", child.items[1]);

    // D-10: the greeter spawns a helper in a conversation, and the helper's result comes back to
    // the greeter in another conversation, not to the root, which the script has no answer for.
    child.clearRetainingCapacity();
    _ = try session.child().send(.{
        .id = 1,
        .prompt = "Now spawn a helper.",
        .request_id = "delegate",
    });
    try drain(session, arena, &root, &child, &tools);
    try testing.expectEqual(2, root.items.len);
    try testing.expectEqualStrings("Helper said hi.", child.items[child.items.len - 2]);
    try testing.expectEqualStrings("completed", child.items[child.items.len - 1]);
    const children = try session.child().list(arena, .{});
    try testing.expectEqual(2, children.len);
    try testing.expectEqual(.foreground, children[0].mode);
    try testing.expectEqualStrings("Say hi.", children[1].prompt);
    try testing.expectEqual(@as(?u32, 1), children[1].parent_id);

    try testing.expectError(error.UnknownChild, session.child().send(.{ .id = 0, .prompt = "x" }));
    try testing.expectError(error.UnknownChild, session.child().send(.{ .id = 7, .prompt = "x" }));
    try session.child().close(1);
    try testing.expectError(error.ChildRefused, session.child().send(.{ .id = 1, .prompt = "x" }));
}

test "indexed conversations wake after restart and a stale owner cannot extend their tree" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var database: sqlite3.Database = try .open(try arena.printSentinel("{s}/test.db", .{work}, 0));
    defer database.close();
    var sqlite = try zeptos.store.Sqlite.init(database.sql());
    var memory = zeptos.store.Memory.init(testing.allocator);
    defer memory.deinit();
    var mock: Mock = try .startIn("script", "anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    for ([_]zeptos.Store{ memory.store(), sqlite.store() }) |store| {
        var client = try zeptos.Client.init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
            .store = store,
        });
        defer client.deinit();
        const config: zeptos.Session.Options = .{ .id = "chat", .max_depth = 1 };
        const input: zeptos.Session.Children.CreateOptions = .{
            .request_id = "empty",
            .mode = .foreground,
        };
        const first = try client.session(config);
        defer first.deinit();
        try testing.expectError(error.InvalidCommand, first.child().create(arena, .{}));
        const node = try first.child().create(arena, input);
        try testing.expectEqual(.foreground, node.mode);
        try testing.expectEqualStrings("", node.prompt);
        const page = try store.history(arena, .{ .session_id = node.session_id });
        try testing.expectEqual(0, page.events.len);
        first.close();
        const second = try client.session(config);
        defer second.deinit();
        const child = second.child();
        const retry = try child.create(arena, input);
        try testing.expectEqualStrings(node.session_id, retry.session_id);
        _ = try child.send(.{ .id = node.id, .prompt = "Hello", .request_id = "hi" });
        const result = try child.wait(.{ .id = node.id, .request_id = "hi" });
        try testing.expectEqualStrings("Hello from zeptos.", result.result.?.ok.message);
        while (try second.next()) |_| {}
        const snapshot = (try store.tree_snapshot.?(store.ctx, "tree/chat", arena)).?;
        try testing.expectEqual(1, snapshot.rows.len);
        try testing.expect(snapshot.count > 1);
        // End the lease without a clock race. The replacement has made no tree write yet.
        second.owner.?.release(second.io, .{});
        const third = try client.session(config);
        defer third.deinit();
        var extra = input;
        extra.request_id = "second";
        try testing.expectError(error.Closed, child.create(arena, extra));
        try testing.expectEqual(2, (try third.child().create(arena, extra)).id);
        const after = (try store.tree_snapshot.?(store.ctx, "tree/chat", arena)).?;
        try testing.expectEqual(snapshot.count + 1, after.count);
        extra.request_id = "prompted";
        extra.completion = .parent;
        try testing.expectError(error.InvalidCommand, third.child().create(arena, extra));
        extra.prompt = "Say hello.";
        extra.completion = .host;
        const chat = try third.child().create(arena, extra);
        while (try third.next()) |_| {}
        const reply = try third.child().wait(.{ .id = chat.id, .request_id = "agent-task" });
        try testing.expectEqualStrings("Hello from zeptos.", reply.result.?.ok.message);
        try testing.expectEqual(0, (try third.history(arena, .{})).events.len);
        try checkChildRoute(third, arena, chat.id);
    }
}

fn checkChildRoute(session: *zeptos.Session, arena: std.mem.Allocator, id: u32) !void {
    const child = session.child();
    const receiver = try child.create(arena, .{ .mode = .foreground });
    var input: zeptos.Session.Children.ChildSendOptions = .{
        .id = id,
        .prompt = "Again.",
        .request_id = "route",
        .completion = .{ .many = &.{ .host, .parent, .{ .node = receiver.id } } },
    };
    const began = std.Io.Clock.real.now(io).toMilliseconds();
    _ = try child.send(input);
    var last: ?i64 = null;
    while (try session.next()) |event| if (event.agent == 0) {
        last = event.at;
    };
    const root = try session.history(arena, .{});
    const other = try child.history(arena, .{ .id = receiver.id });
    try testing.expect(root.events.len > 0);
    try testing.expect(other.events.len > 0);
    // An event keeps the time at which its session published it, for the root and for an agent.
    try testing.expectEqual(last.?, root.events[root.events.len - 1].at.?);
    for ([_][]const zeptos.Event{ root.events, other.events }) |events| for (events) |event| {
        try testing.expect(event.at.? >= began);
        try testing.expect(event.at.? <= std.Io.Clock.real.now(io).toMilliseconds());
    };
    session.close();

    const resumed = try session.client.session(.{ .id = session.id, .max_depth = 1 });
    defer resumed.deinit();
    try testing.expectEqual(.completed, (try resumed.child().send(input)).status);
    input.completion = .parent;
    try testing.expectError(error.Conflict, resumed.child().send(input));
    while (try resumed.next()) |_| {}
    try testing.expectEqual(root.next, (try resumed.history(arena, .{})).next);
    const replay = try resumed.child().history(arena, .{ .id = receiver.id });
    try testing.expectEqual(other.next, replay.next);
    try testing.expectEqual(other.events[0].at.?, replay.events[0].at.?);
}

test "child create keys survive restart, belong to one parent and respect tree limits" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var mock: Mock = try .startIn("script", "anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .store = memory.store(),
    });
    defer client.deinit();
    const config: zeptos.Session.Options = .{ .id = "host-create", .max_depth = 2 };
    const input: zeptos.Session.Children.CreateOptions = .{
        .request_id = "greeting",
        .prompt = "Say hello.",
    };
    const first = original: {
        const session = try client.session(config);
        defer session.deinit();
        const node = try session.child().create(arena, input);
        try testing.expectEqual(1, node.id);
        try testing.expectEqual(0, node.parent_id.?);
        try testing.expectEqual(.background, node.mode);
        try testing.expectEqualStrings(input.prompt, node.prompt);
        const retry = try session.child().create(arena, input);
        try testing.expectEqualStrings(node.session_id, retry.session_id);
        while (try session.next()) |_| {}
        break :original node;
    };
    const session = try client.session(config);
    defer session.deinit();
    const child = session.child();
    const retry = try child.create(arena, input);
    try testing.expectEqual(first.id, retry.id);
    try testing.expectEqualStrings(first.session_id, retry.session_id);
    try testing.expectEqual(1, (try child.list(arena, .{})).len);
    var other = input;
    other.prompt = "Another task.";
    try testing.expectError(error.Conflict, child.create(arena, other));
    other.parent_id = 1000;
    try testing.expectError(error.UnknownChild, child.create(arena, other));
    other.parent_id = first.id;
    const nested = try child.create(arena, other);
    try testing.expectEqual(first.id, nested.parent_id.?);
    try testing.expectEqual(2, nested.depth);
    other.parent_id = nested.id;
    try testing.expectError(error.ChildRefused, child.create(arena, other));
    while (try session.next()) |_| {}
    try child.close(first.id);
    const nodes = try child.list(arena, .{});
    try testing.expectEqual(2, nodes.len);
    for (nodes) |node| try testing.expectEqual(.closed, node.status);
    try testing.expectEqual(.closed, (try child.create(arena, input)).status);
    other.parent_id = first.id;
    other.request_id = "new";
    try testing.expectError(error.ChildRefused, child.create(arena, other));
}

test "an agent keeps its own provider and key across restarts" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDir(io, "record", .default_dir);
    const record = try std.fs.path.join(arena, &.{ work, "record" });
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var claude: Mock = try .startIn("script", "anthropic/hello.json", null);
    defer claude.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var gpt: Mock = try .startIn("script", "zeptos/agents-mixed.json", record);
    defer gpt.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    const lead = zeptos.providers.anthropic(.{ .api_key = "key-claude", .base_url = claude.url() });
    const other = zeptos.providers.openai(.{ .api_key = "key-gpt", .base_url = gpt.url() });
    var gateway = lead;
    gateway.id = "gateway";
    const config: zeptos.Session.Options = .{
        .id = "mixed",
        .max_depth = 1,
        .orchestration = .direct,
    };

    // The second client has lost the agent's provider, and the third has it again.
    const lists = [_][]const zeptos.Provider{
        &.{ lead, other }, &.{lead}, &.{ lead, other, gateway },
    };
    for (lists, 0..) |list, i| {
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = list,
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
            .store = memory.store(),
        });
        defer client.deinit();
        const session = try client.session(config);
        defer session.deinit();
        const child = session.child();
        if (i == 0) {
            const node = try child.create(arena, .{
                .request_id = "gpt",
                .prompt = "Say hello.",
                .completion = .host,
                .model = "acme-gpt",
                .provider = "openai",
            });
            try testing.expectEqual(.codex, node.harness);
            try testing.expectEqualStrings("openai", node.provider);
            while (try session.next()) |_| {}
            continue;
        }
        const name = if (i == 1) "lost" else "bye";
        _ = try child.send(.{ .id = 1, .request_id = name, .prompt = "Say bye." });
        const answer = try child.wait(.{ .id = 1, .request_id = name });
        if (i == 2) {
            try testing.expectEqualStrings("Bye.", answer.result.?.ok.message);
            // An agent without a provider of its own stays where the session opened.
            _ = try child.create(arena, .{ .prompt = "Say hello.", .completion = .host });
            while (try session.next()) |_| {}
            try session.settings(.{
                .harness = .claude,
                .model = "custom-claude",
                .provider = "gateway",
            });
            var tree = try session.tree(testing.allocator);
            defer tree.deinit();
            try testing.expectEqualStrings("gateway", tree.nodes[0].provider);
            const listed = try child.list(arena, .{});
            for ([_][]const zeptos.Tree.Node{ tree.nodes[1..], listed }) |nodes| {
                try testing.expectEqual(2, nodes.len);
                try testing.expectEqualStrings("openai", nodes[0].provider);
                try testing.expectEqualStrings("anthropic", nodes[1].provider);
            }
            continue;
        }
        // Only that agent fails, and no other provider reads its history.
        try testing.expectEqual(.failed, answer.status);
        try testing.expect(std.mem.indexOf(u8, answer.result.?.err, "no provider named openai") != null);
        _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
        const root = try session.wait("r1");
        try testing.expectEqualStrings("Hello from zeptos.", root.result.?.ok.message);
    }
    for (0..4) |i| {
        const path = try arena.print("record/req-{d}.json", .{i});
        const request = try tmp.dir.readFileAlloc(io, path, arena, .limited(1 << 20));
        // The mock records a key's header without the key.
        try testing.expect(std.mem.indexOf(u8, request, "\"authorization\"") != null);
        try testing.expect(std.mem.indexOf(u8, request, "\"x-api-key\"") == null);
    }
}

test "a lead starts an agent on another provider, whose key and history stay its own" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const fixture = "zeptos/agents-lead-mixed.json";
    var mocks: [2]Mock = undefined;
    for (&mocks, [_][]const u8{ "claude", "gpt" }) |*mock, name| {
        try tmp.dir.createDir(io, name, .default_dir);
        mock.* = try .startIn("script", fixture, try std.fs.path.join(arena, &.{ work, name }));
    }
    defer for (&mocks) |*mock| mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    // One model more than `spawn_agent` lists of a provider.
    const acme = zeptos.Provider.define(.{
        .id = "acme",
        .base_url = "https://api.acme.example/v1",
        .protocol = .@"openai-responses",
        .models = comptime models: {
            const Model = std.meta.Child(@FieldType(zeptos.Provider.Definition, "models"));
            var models: [33]Model = undefined;
            for (models[0..32], 0..) |*model, i|
                model.* = .{ .id = std.fmt.comptimePrint("acme-other-{d}", .{i}) };
            models[32] = .{ .id = "acme-gpt" };
            const listed = models;
            break :models &listed;
        },
    });
    const providers = [_]zeptos.Provider{
        zeptos.providers.anthropic(.{ .api_key = "key-claude", .base_url = mocks[0].url() }),
        acme(.{ .api_key = "key-gpt", .base_url = mocks[1].url() }),
    };
    for ([_][]const u8{ "first", "restarted" }) |run| {
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &providers,
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
            .store = memory.store(),
        });
        defer client.deinit();
        const session = try client.session(.{
            .id = "lead",
            .max_depth = 1,
            .orchestration = .direct,
        });
        defer session.deinit();
        const child = session.child();
        if (std.mem.eql(u8, run, "first")) {
            _ = try session.send(.{ .prompt = "ping" });
            while (try session.next()) |_| {}
        } else {
            _ = try child.send(.{ .id = 1, .request_id = run, .prompt = "Again." });
            const answer = try child.wait(.{ .id = 1, .request_id = run });
            try testing.expectEqualStrings("Again, hello.", answer.result.?.ok.message);
        }
        // The three refused calls started no agent.
        const nodes = try child.list(arena, .{});
        try testing.expectEqual(1, nodes.len);
        try testing.expectEqualStrings("acme", nodes[0].provider);
        try testing.expectEqualStrings("acme-gpt", nodes[0].model);
        try testing.expectEqual(.codex, nodes[0].harness);
    }
    const first = try tmp.dir.readFileAlloc(io, "claude/req-0.json", arena, .limited(1 << 20));
    try testing.expect(std.mem.indexOf(u8, first, "; acme: any model it serves.") != null);
    try testing.expect(std.mem.indexOf(u8, first, "acme-other-0") == null);
    // The mock records a key's header without the key.
    for ([_][3][]const u8{
        .{ "claude/req-0.json", "\"x-api-key\"", "\"authorization\"" },
        .{ "gpt/req-0.json", "\"authorization\"", "\"x-api-key\"" },
        .{ "gpt/req-3.json", "\"authorization\"", "\"x-api-key\"" },
    }) |row| {
        const request = try tmp.dir.readFileAlloc(io, row[0], arena, .limited(1 << 20));
        try testing.expect(std.mem.indexOf(u8, request, row[1]) != null);
        try testing.expect(std.mem.indexOf(u8, request, row[2]) == null);
    }
}

test "a label stays with its agent across a restart whose session lists others" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var mock: Mock = try .startIn("script", "zeptos/agents-labels.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    for ([_][]const []const u8{ &.{ "thread", "helper" }, &.{"other"} }, 0..) |labels, run| {
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .api_key = "key", .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
            .store = memory.store(),
        });
        defer client.deinit();
        const session = try client.session(.{
            .id = "lead",
            .max_depth = 1,
            .orchestration = .direct,
            .agent_labels = labels,
        });
        defer session.deinit();
        if (run == 0) {
            _ = try session.send(.{ .prompt = "ping" });
            while (try session.next()) |_| {}
        }
        // The call with the unlisted label started no agent.
        const nodes = try session.child().list(arena, .{});
        try testing.expectEqual(2, nodes.len);
        try testing.expectEqualStrings("helper", nodes[0].label.?);
        try testing.expectEqual(null, nodes[1].label);
    }
}

test "a session refuses labels that spawn_agent cannot list" {
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .api_key = "key" })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = "." })},
    });
    defer client.deinit();
    const many: [17][]const u8 = .{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q" };
    for ([_][]const []const u8{ &.{""}, &.{"a\n"}, &.{ "a", "a" }, &many, &.{&@as([65]u8, @splat('a'))} }) |labels|
        try testing.expectError(error.InvalidCommand, client.session(.{ .max_depth = 1, .agent_labels = labels }));
    const session = try client.session(.{ .max_depth = 1, .agent_labels = many[0..16] });
    session.deinit();
}

test "child create pages retained threads and wakes the first after restart" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var shared: Shared = .{ .memory = .init(testing.allocator) };
    defer shared.memory.deinit();
    var mock: Mock = try .startIn("script", "anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .store = shared.store(),
    });
    defer client.deinit();
    const config: zeptos.Session.Options = .{ .id = "retained", .max_depth = 1 };
    const input: zeptos.Session.Children.CreateOptions = .{
        .request_id = "first",
        .prompt = "Say hello.",
    };
    const first = original: {
        const session = try client.session(config);
        defer session.deinit();
        const node = try session.child().create(arena, input);
        while (try session.next()) |_| {}
        for (2..258) |id| {
            var next = input;
            next.request_id = try arena.print("thread-{d}", .{id});
            try testing.expectEqual(id, (try session.child().create(arena, next)).id);
            while (try session.next()) |_| {}
        }
        break :original node;
    };
    shared.child_reads = 0;
    var restart = config;
    restart.child_events = true;
    const session = try client.session(restart);
    defer session.deinit();
    const child = session.child();
    const retry = try child.create(arena, input);
    try testing.expectEqualStrings(first.session_id, retry.session_id);
    try testing.expectEqual(257, (try child.list(arena, .{})).len);
    try testing.expectError(error.InvalidCommand, child.list(arena, .{ .limit = 0 }));
    try testing.expectError(error.InvalidCommand, child.list(arena, .{ .limit = 501 }));
    const page = try child.list(arena, .{ .after = 254, .limit = 2 });
    try testing.expectEqual(2, page.len);
    try testing.expectEqual(255, page[0].id);
    const tail = try child.list(arena, .{ .after = page[1].id, .limit = 500 });
    try testing.expectEqual(1, tail.len);
    try testing.expectEqual(257, tail[0].id);
    try testing.expectEqual(0, shared.child_reads);
    const history = try child.history(arena, .{ .id = first.id, .limit = 1 });
    try testing.expect(history.has_more);
    try testing.expectEqual(1, shared.child_reads);
    try testing.expectEqual(2, shared.last_limit);
    const task = try child.wait(.{ .id = first.id, .request_id = "agent-task" });
    try testing.expectEqualStrings("Hello from zeptos.", task.result.?.ok.message);
    _ = try child.send(.{ .id = first.id, .request_id = "wake", .prompt = "Again." });
    const answer = try child.wait(.{ .id = first.id, .request_id = "wake" });
    try testing.expectEqualStrings("Hello from zeptos.", answer.result.?.ok.message);
    while (try session.next()) |_| {}
    const log = try child.history(arena, .{ .id = first.id });
    for (log.events, 0..) |event, seq| try testing.expectEqual(seq, event.seq);
    try testing.expectEqualStrings("wake", log.events[log.events.len - 1].request_id);
    try checkWakeReplay(session, arena);
}

fn checkWakeReplay(session: *zeptos.Session, arena: std.mem.Allocator) !void {
    // Like a model wake, untracked inbox mail bypasses the request index.
    const child = session.child();
    const before = try child.history(arena, .{ .id = 2 });
    try testing.expectEqual(null, try session.agents.?.message(2, "Again.", false));
    const deadline = std.Io.Timestamp.now(io, .awake).toMilliseconds() + 5000;
    var after = before.next;
    const id = completed: while (std.Io.Timestamp.now(io, .awake).toMilliseconds() < deadline) {
        const page = try child.history(arena, .{ .id = 2, .after = after });
        for (page.events) |event| {
            if (event.payload == .run_completed) break :completed event.request_id;
        }
        after = page.next;
        if (!page.has_more) try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.MissingWake;

    // Replay now includes the whole turn. The queued callbacks must not reopen it.
    const target: zeptos.Session.Children.RequestOptions = .{ .id = 2, .request_id = id };
    try testing.expectEqual(.completed, (try child.get(target)).?.status);
    var published = false;
    while (try session.next()) |event| {
        if (event.agent != 2) continue;
        published = true;
        try testing.expectEqual(.completed, (try child.get(target)).?.status);
    }
    try testing.expect(published);
}

test "child create closes on a tree append conflict before dispatch" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const store = memory.store();
    var mock: Mock = try .startIn("script", "anthropic/hello.json", work);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .store = store,
    });
    defer client.deinit();
    const session = try client.session(.{ .id = "conflict", .max_depth = 1 });
    defer session.deinit();
    try store.append(store.ctx, "tree/conflict", 0, &.{"{}"});
    try testing.expectError(error.Closed, session.child().create(arena, .{
        .request_id = "first",
        .prompt = "Say hello.",
    }));
    try testing.expectEqual(.closed, session.status);
    try testing.expectError(error.FileNotFound, recorded(arena, work, 0));
}

test "child create retains the child when the model tries to close it" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var mock: Mock = try .startIn("script", "zeptos/agents-close.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
    });
    defer client.deinit();
    // Only the host's sleeper fits. The model waits for its file before it closes node 1.
    const session = try client.session(.{
        .model = "custom-claude",
        .max_depth = 1,
        .max_agents = 1,
        .orchestration = .direct,
    });
    defer session.deinit();
    const child = session.child();
    const sleeper = try child.create(arena, .{
        .request_id = "sleeper",
        .prompt = "Sleep.",
    });
    _ = try session.send(.{ .prompt = "ping" });
    while (try session.next()) |event| {
        if (event.payload != .tool_result) continue;
        const result = event.payload.tool_result;
        if (!std.mem.eql(u8, result.tool, "close_agent")) continue;
        try testing.expectEqual(.failed, result.status);
        try testing.expectEqual(.running, (try child.list(arena, .{}))[0].status);
        try child.close(sleeper.id);
        try testing.expectEqual(.closed, (try child.list(arena, .{}))[0].status);
        return;
    }
    return error.MissingClose;
}

/// A store and the allocator beside it. The allocation `after` others fails once, counted from the
/// row that starts an agent's log, on any thread but the reader's. The reader of the events
/// allocates too, and how often depends on the scheduler.
const FailsInAgent = struct {
    memory: zeptos.store.Memory,
    after: i64,
    left: std.atomic.Value(i64) = .init(std.math.maxInt(i64)),
    reader: std.Thread.Id,

    fn allocator(self: *FailsInAgent) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *FailsInAgent = @ptrCast(@alignCast(ctx));
        const counts = std.Thread.getCurrentId() != self.reader;
        if (counts and self.left.fetchSub(1, .monotonic) == 0) return null;
        return testing.allocator.rawAlloc(len, alignment, ra);
    }

    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        testing.allocator.rawFree(memory, alignment, ra);
    }

    fn store(self: *FailsInAgent) zeptos.Store {
        return .{ .ctx = self, .append = append, .read = read };
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) zeptos.Store.Error!void {
        const self: *FailsInAgent = @ptrCast(@alignCast(ctx.?));
        const inner = self.memory.store();
        try inner.append(inner.ctx, scope, expected, rows);
        // An agent's session id has 32 characters.
        const agent = std.mem.startsWith(u8, scope, "log/") and scope.len == 36;
        if (agent and expected == 0) self.left.store(self.after, .monotonic);
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: std.mem.Allocator,
    ) zeptos.Store.Error![]const []const u8 {
        const self: *FailsInAgent = @ptrCast(@alignCast(ctx.?));
        const inner = self.memory.store();
        return inner.read(inner.ctx, scope, from, limit, arena);
    }
};

test "an agent's log has no gap when one allocation of its turn fails" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    var mock: Mock = try .startIn("script", "anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var cut: u32 = 0;
    // The next event takes the second allocation. A later one belongs to the agent's operations,
    // where the host stops the process.
    for (0..2) |after| {
        _ = scratch.reset(.retain_capacity);
        const arena = scratch.allocator();
        var disk: FailsInAgent = .{
            .memory = .init(testing.allocator),
            .after = @intCast(after),
            .reader = std.Thread.getCurrentId(),
        };
        defer disk.memory.deinit();
        var client: zeptos.Client = try .init(disk.allocator(), io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .store = disk.store(),
        });
        defer client.deinit();
        const session = try client.session(.{ .id = "main", .max_depth = 1 });
        defer session.deinit();
        const node = try session.child().create(arena, .{ .mode = .foreground });
        _ = session.child().send(.{ .id = node.id, .prompt = "ping" }) catch {};
        while (session.next() catch null) |_| {}
        session.close();

        const scope = try arena.print("log/{s}", .{node.session_id});
        const rows = try disk.memory.store().read(&disk.memory, scope, 0, 100, arena);
        try testing.expect(rows.len > 0);
        for (rows, 0..) |row, seq| {
            const event = try std.json.parseFromSliceLeaky(std.json.Value, arena, row, .{});
            try testing.expectEqual(@as(i64, @intCast(seq)), event.object.get("seq").?.integer);
        }
        const last = try std.json.parseFromSliceLeaky(std.json.Value, arena, rows[rows.len - 1], .{});
        if (!std.mem.startsWith(u8, last.object.get("type").?.string, "run.")) cut += 1;
    }
    // A failure stopped the log before the turn's end, so it reached an event.
    try testing.expect(cut > 0);
}

const HistoryNotices = struct {
    through: [2]u32 = .{ 0, 0 },

    fn record(ctx: ?*anyopaque, notice: zeptos.Session.HistoryNotice) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(notice.session_id.len != 0);
        std.debug.assert(self.through[notice.id] + 1 == notice.through);
        self.through[notice.id] = notice.through;
    }
};

test "child history and private requests survive restart without child_events" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var mock: Mock = try .startIn("script", "zeptos/agents-host-message.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .store = memory.store(),
    });
    defer client.deinit();
    var notices: HistoryNotices = .{};
    const config: zeptos.Session.Options = .{
        .id = "parent",
        .orchestration = .direct,
        .model = "custom-claude",
        .max_depth = 1,
        .on_history = .{ .ctx = &notices, .call = HistoryNotices.record },
    };
    const target: zeptos.Session.Children.RequestOptions = .{ .id = 1, .request_id = "bye" };
    const input: zeptos.Session.Children.ChildSendOptions = .{
        .id = 1,
        .prompt = "Now say bye.",
        .request_id = "bye",
    };
    const scope = first: {
        const session = try client.session(config);
        defer session.deinit();
        _ = try session.send(.{ .prompt = "ping" });
        while (try session.next()) |event| try testing.expectEqual(0, event.agent);
        const root = try session.history(arena, .{});
        try testing.expectEqual(notices.through[0], root.next);
        try testing.expectError(error.InvalidCommand, session.history(arena, .{ .limit = 501 }));
        try checkChildHistory(session, arena);
        try testing.expectEqual(.queued, (try session.child().send(input)).status);
        _ = try session.child().send(input);
        const answer = try session.child().wait(target);
        try testing.expectEqualStrings("Said bye.", answer.result.?.ok.message);
        try testing.expectEqual(.completed, (try session.child().cancel(target)).?.status);
        try testing.expectEqual(root.next, (try session.history(arena, .{})).next);
        const node = (try session.child().list(arena, .{}))[0];
        break :first try arena.print("child/{s}", .{node.session_id});
    };
    // A crash after admission leaves a row without a corresponding engine event.
    const store = memory.store();
    try store.append(store.ctx, scope, 1, &.{
        \\{"request_id":"cut","prompt":"Again.","steer":false}
    });
    const session = try client.session(config);
    defer session.deinit();
    const page = try session.child().history(arena, .{ .id = 1 });
    try testing.expectEqual(notices.through[1], page.next);
    try testing.expectEqualStrings("bye", page.events[page.events.len - 1].request_id);
    try testing.expectEqual(.completed, (try session.child().send(input)).status);
    const prior = (try session.child().get(target)).?;
    try testing.expectEqualStrings("Said bye.", prior.result.?.ok.message);
    var conflict = input;
    conflict.steer = true;
    try testing.expectError(error.Conflict, session.child().send(conflict));
    conflict.completion = .parent;
    try testing.expectError(error.InvalidCommand, session.child().send(conflict));
    conflict.steer = false;
    try testing.expectError(error.Conflict, session.child().send(conflict));
    conflict.completion = .{ .many = &.{} };
    try testing.expectError(error.InvalidCommand, session.child().send(conflict));
    const cut = try session.child().send(.{ .id = 1, .prompt = "Again.", .request_id = "cut" });
    try testing.expectEqual(.failed, cut.status);
    try testing.expectEqual(null, try session.next());
}

test "a restart logs the end of an agent's turn that the log lost" {
    for ([_][]const u8{ "agent-task", "bye" }) |lost| try agentEnds(lost);
}

fn agentEnds(lost: []const u8) !void {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var shared: Shared = .{ .memory = .init(testing.allocator) };
    defer shared.memory.deinit();
    var mock: Mock = try .startIn("script", "zeptos/agents-host-message.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .store = shared.store(),
    });
    defer client.deinit();
    const config: zeptos.Session.Options = .{
        .id = "parent",
        .orchestration = .direct,
        .model = "custom-claude",
        .max_depth = 1,
    };
    shared.refuse = lost;
    {
        // The store refuses the row, and the session closes with the end in the journal alone.
        const session = try client.session(config);
        defer session.deinit();
        _ = try session.send(.{ .prompt = "ping" });
        const closed = closed: {
            while (session.next() catch |err| break :closed err == error.Closed) |_| {}
            _ = try session.child().send(.{
                .id = 1,
                .prompt = "Now say bye.",
                .request_id = "bye",
            });
            while (session.next() catch |err| break :closed err == error.Closed) |_| {}
            break :closed false;
        };
        try testing.expect(closed);
        try testing.expectEqual(0, shared.refuse.len);
    }
    const session = try client.session(config);
    defer session.deinit();
    while (try session.next()) |_| {}
    const request = try session.child().wait(.{ .id = 1, .request_id = lost });
    const text = if (std.mem.eql(u8, lost, "bye")) "Said bye." else "Submitted.";
    try testing.expectEqualStrings(text, request.result.?.ok.message);
    const page = try session.child().history(arena, .{ .id = 1 });
    var ends: u32 = 0;
    for (page.events, 0..) |event, seq| {
        try testing.expectEqual(seq, event.seq);
        if (event.payload == .run_completed and std.mem.eql(u8, event.request_id, lost)) ends += 1;
    }
    try testing.expectEqual(1, ends);
    // The parent reads the task's result once, whichever process ended the turn.
    const root = try session.history(arena, .{});
    var done: u32 = 0;
    for (root.events) |event| if (event.payload == .assistant_message) {
        done += @intFromBool(std.mem.eql(u8, event.payload.assistant_message.text, "Done."));
    };
    try testing.expectEqual(1, done);
    const node = (try session.child().list(arena, .{}))[0];
    try testing.expectEqual(.completed, node.status);
}

test "an interrupt ends when the log refuses the end of the agent's turn, and a restart runs on" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var shared: Shared = .{ .memory = .init(testing.allocator), .refuse = "agent-task" };
    defer shared.memory.deinit();
    var mock: Mock = try .startIn("script", "zeptos/agents-interrupt.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .store = shared.store(),
    });
    defer client.deinit();
    const config: zeptos.Session.Options = .{
        .id = "parent",
        .orchestration = .direct,
        .model = "custom-claude",
        .max_depth = 1,
    };
    {
        // The parent waits in `interrupt_agent` when the store refuses the agent's end.
        const session = try client.session(config);
        defer session.deinit();
        _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
        try testing.expectError(error.Closed, session.wait("r1"));
        try testing.expectEqual(0, shared.refuse.len);
    }
    const session = try client.session(config);
    defer session.deinit();
    const request = try session.wait("r1");
    try testing.expect(request.result.? == .ok);
    // No result says that the agent still ran, since the wait for it never ended.
    const root = try session.history(arena, .{});
    var results: u32 = 0;
    for (root.events) |event| if (event.payload == .tool_result) {
        const result = event.payload.tool_result;
        if (!std.mem.eql(u8, result.tool, "interrupt_agent")) continue;
        results += 1;
        try testing.expectStringStartsWith(result.result, "The host crashed while");
    };
    try testing.expectEqual(1, results);
}

fn checkChildHistory(session: *zeptos.Session, arena: std.mem.Allocator) !void {
    var tree = try session.tree(testing.allocator);
    defer tree.deinit();
    try testing.expectEqualStrings(session.id, tree.nodes[0].session_id);
    const node = (try session.child().list(arena, .{}))[0];
    try testing.expectEqualStrings(tree.nodes[1].session_id, node.session_id);
    try testing.expectError(error.LeaseHeld, session.client.session(.{ .id = node.session_id }));
    const page = try session.child().history(arena, .{ .id = 1, .limit = 1 });
    try testing.expect(page.has_more);
    try testing.expect(!page.partial);
    try testing.expectEqual(1, page.next);
    try testing.expectEqualStrings("agent-task", page.events[0].request_id);
    const tail = try session.child().history(arena, .{ .id = 1, .after = page.next });
    try testing.expectEqual(1, tail.events[0].seq);
    try testing.expect(!tail.has_more);
    const task = try session.child().wait(.{ .id = 1, .request_id = "agent-task" });
    try testing.expectEqualStrings("Submitted.", task.result.?.ok.message);
    try testing.expectError(error.InvalidCommand, session.child().send(.{
        .id = 1,
        .prompt = "again",
        .request_id = task.id,
    }));
}

/// `store.Memory` behind a lock, so a sender on another thread shares it with the owner, as
/// processes share a database.
const Shared = struct {
    memory: zeptos.store.Memory,
    mutex: std.Io.Mutex = .init,
    child_reads: u32 = 0,
    last_limit: u32 = 0,
    /// Refuses once an append to an agent's log whose row ends a request that this names.
    refuse: []const u8 = "",
    /// Refuses once an append to a journal whose row names this request.
    refuse_request: []const u8 = "",

    fn store(self: *Shared) zeptos.Store {
        return .{ .ctx = self, .append = append, .read = read };
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) zeptos.Store.Error!void {
        const self: *Shared = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const agent = std.mem.startsWith(u8, scope, "log/") and scope.len == "log/".len + 32;
        if (self.refuse.len > 0 and agent and std.mem.indexOf(u8, rows[0], self.refuse) != null and
            (std.mem.indexOf(u8, rows[0], "\"type\":\"run.completed\"") != null or
                std.mem.indexOf(u8, rows[0], "\"type\":\"run.failed\"") != null))
        {
            self.refuse = "";
            return error.Unavailable;
        }
        if (self.refuse_request.len > 0 and std.mem.startsWith(u8, scope, "journal/")) {
            const decoder = std.base64.standard.Decoder;
            const record = try testing.allocator.alloc(u8, decoder.calcSizeForSlice(rows[0]) catch unreachable);
            defer testing.allocator.free(record);
            decoder.decode(record, rows[0]) catch unreachable;
            if (std.mem.indexOf(u8, record, self.refuse_request) != null) {
                self.refuse_request = "";
                return error.Unavailable;
            }
        }
        const inner = self.memory.store();
        return inner.append(inner.ctx, scope, expected, rows);
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: std.mem.Allocator,
    ) zeptos.Store.Error![]const []const u8 {
        const self: *Shared = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const inner = self.memory.store();
        const rows = try inner.read(inner.ctx, scope, from, limit, arena);
        if (std.mem.startsWith(u8, scope, "child/") or
            (std.mem.startsWith(u8, scope, "log/") and scope.len == "log/".len + 32))
        {
            self.child_reads += 1;
            self.last_limit = limit;
        }
        // The rows stay the memory store's, so they are copied before the lock goes.
        const copies = try arena.alloc([]const u8, rows.len);
        for (rows, copies) |row, *copy| copy.* = try arena.dupe(u8, row);
        return copies;
    }

    /// The rows of `scope`.
    fn length(self: *Shared, scope: []const u8) u32 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // A test's scope holds a few rows.
        return if (self.memory.scopes.get(scope)) |rows| @intCast(rows.items.len) else 0;
    }
};

const Sent = struct {
    client: *const zeptos.Client,
    answer: ?zeptos.inbox.Answer = null,

    fn run(self: *Sent) void {
        self.answer = zeptos.inbox.send(
            self.client,
            .{ .session_id = "s1", .prompt = "ping", .request_id = "r2" },
        ) catch null;
    }
};

test "a prompt sent through the inbox runs on the session that holds the lease, and a free lease is unowned" {
    var mock: Mock = try .start("anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var shared: Shared = .{ .memory = .init(testing.allocator) };
    defer shared.memory.deinit();
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{
            zeptos.providers.anthropic(
                .{ .api_key = "[REDACTED:api-key]", .base_url = mock.url() },
            ),
        },
        .store = shared.store(),
    });
    defer client.deinit();

    // Before an owner, nothing is queued.
    try testing.expectEqual(
        .unowned,
        try zeptos.inbox.send(&client, .{ .session_id = "s1", .prompt = "ping" }),
    );
    const session = try client.session(.{ .id = "s1", .model = "claude-opus-5-5", .inbox = true });
    // X1: one holder at a time, and a session on a store takes the lease without `inbox`.
    try testing.expectError(error.LeaseHeld, client.session(.{ .id = "s1" }));

    var sent: Sent = .{ .client = &client };
    var sender = try io.concurrent(Sent.run, .{&sent});
    // The lease row, then the sender's message.
    while (shared.length("inbox/s1") < 2) try io.sleep(.fromMilliseconds(10), .awake);
    while (try session.next()) |_| {}
    sender.await(io);
    try testing.expectEqual(.queued, sent.answer.?);
    const request = session.get("r2").?;
    try testing.expectEqual(.completed, request.status);
    try testing.expectEqualStrings("Hello from zeptos.", request.result.?.ok.message);

    // X4: a quiet owner releases the lease when it closes, so the next send is unowned.
    session.deinit();
    try testing.expectEqual(
        .unowned,
        try zeptos.inbox.send(&client, .{ .session_id = "s1", .prompt = "ping" }),
    );
}

/// Sends ten cancels one after another and keeps the shortest wait.
const Brisk = struct {
    client: *const zeptos.Client,
    best_ms: i64 = std.math.maxInt(i64),
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Brisk) !void {
        defer self.done.store(true, .release);
        for (0..10) |_| {
            const started: std.Io.Timestamp = .now(io, .awake);
            const answer = try self.client.inbox().cancel(.{ .session_id = "s1", .request_id = "r0" });
            try testing.expectEqual(.not_queued, answer);
            self.best_ms = @min(self.best_ms, started.untilNow(io, .awake).toMilliseconds());
        }
    }
};

test "a sender reads an owner's answer within milliseconds of it" {
    var shared: Shared = .{ .memory = .init(testing.allocator) };
    defer shared.memory.deinit();
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .api_key = "[REDACTED:api-key]" })},
        .store = shared.store(),
    });
    defer client.deinit();
    const session = try client.session(.{ .id = "s1", .inbox = true });
    defer session.deinit();
    var brisk: Brisk = .{ .client = &client };
    var sender = try io.concurrent(Brisk.run, .{&brisk});
    // An idle owner reads its inbox each time it runs, as a server does that hears of each row.
    while (!brisk.done.load(.acquire)) {
        std.debug.assert(try session.next() == null);
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try sender.await(io);
    // The best of ten, since another test may take the processor. The sender once waited 100 ms.
    try testing.expect(brisk.best_ms < 60);
}

const Cancelled = struct {
    client: *const zeptos.Client,
    id: []const u8,
    answer: ?zeptos.inbox.Answer = null,

    fn run(self: *Cancelled) void {
        self.answer = self.client.inbox().cancel(.{
            .session_id = "s1",
            .request_id = self.id,
        }) catch null;
    }
};

test "a cancel sent through the inbox stops a queued request or a restored turn" {
    var mock: Mock = try .start("anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var shared: Shared = .{ .memory = .init(testing.allocator) };
    defer shared.memory.deinit();
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{
            zeptos.providers.anthropic(
                .{ .api_key = "[REDACTED:api-key]", .base_url = mock.url() },
            ),
        },
        .store = shared.store(),
    });
    defer client.deinit();

    // Before an owner, nothing is queued.
    try testing.expectEqual(
        .unowned,
        try zeptos.inbox.cancel(&client, .{ .session_id = "s1", .request_id = "r2" }),
    );
    const session = try client.session(.{ .id = "s1", .model = "claude-opus-5-5", .inbox = true });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    _ = try session.send(.{ .prompt = "pong", .request_id = "r2" });

    var cancelled: Cancelled = .{ .client = &client, .id = "r2" };
    var sender = try io.concurrent(Cancelled.run, .{&cancelled});
    // The lease row, then the sender's message.
    while (shared.length("inbox/s1") < 2) try io.sleep(.fromMilliseconds(10), .awake);
    while (try session.next()) |_| {}
    sender.await(io);
    try testing.expectEqual(.cancelled, cancelled.answer.?);
    try testing.expectEqual(.completed, session.get("r1").?.status);
    try testing.expectEqual(.cancelled, session.get("r2").?.status);

    // The owner's refusals come back as its answers: nothing is queued or running now.
    var steered: ?zeptos.inbox.Answer = null;
    const Steer = struct {
        fn run(c: *const zeptos.Client, out: *?zeptos.inbox.Answer) void {
            out.* = c.inbox().steer(.{ .session_id = "s1", .request_id = "r3" }) catch null;
        }
    };
    var steering = try io.concurrent(Steer.run, .{ &client, &steered });
    while (shared.length("inbox/s1") < 5) try io.sleep(.fromMilliseconds(10), .awake);
    while (try session.next()) |_| {}
    steering.await(io);
    try testing.expect(steered.? == .not_queued or steered.? == .not_running);

    // The new owner reads the stop before its first poll of the interrupted turn.
    _ = try session.send(.{ .prompt = "again", .request_id = "r3" });
    session.close();
    const resumed = try client.session(.{ .id = "s1", .model = "claude-opus-5-5", .inbox = true });
    defer resumed.deinit();
    const before = shared.length("inbox/s1");
    var stop: Cancelled = .{ .client = &client, .id = "r3" };
    var stopping = try io.concurrent(Cancelled.run, .{&stop});
    defer stopping.cancel(io);
    for (0..500) |_| {
        if (shared.length("inbox/s1") > before) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.Timeout;
    while (try resumed.next()) |event| if (event.payload == .run_started) break;
    stopping.await(io);
    try testing.expectEqual(.cancelled, stop.answer.?);
    try testing.expectEqual(.cancelled, (try resumed.wait("r3")).status);
}

const HeldCancel = struct {
    client: *const zeptos.Client,
    session_id: []const u8,
    answer: ?zeptos.inbox.Answer = null,
    // The model has started the background task and answered by then, so the request holds.
    after_ms: u32 = 1500,

    fn run(self: *HeldCancel) void {
        io.sleep(.fromMilliseconds(self.after_ms), .awake) catch return;
        self.answer = self.client.inbox().cancel(
            .{ .session_id = self.session_id, .request_id = "r1" },
        ) catch null;
    }
};

test "a cancel sent through the inbox ends a request whose model is silent" {
    // The model sends no response head, or stalls after its first word. Either would hold up a
    // session that waited for it, for the minutes of the model's deadline.
    for ([_][]const u8{ "anthropic/restart.json", "anthropic/stall.json" }) |fixture| {
        for ([_]bool{ false, true }) |eager| {
            var mock: Mock = try .start(fixture, null);
            defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
            var shared: Shared = .{ .memory = .init(testing.allocator) };
            defer shared.memory.deinit();
            var client: zeptos.Client = try .init(testing.allocator, io, .{
                .eager_calls = eager,
                .providers = &.{zeptos.providers.anthropic(.{
                    .api_key = "fixture",
                    .base_url = mock.url(),
                })},
                .store = shared.store(),
            });
            defer client.deinit();
            const session = try client.session(.{ .id = "s1", .inbox = true });
            defer session.deinit();
            _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
            const started: std.Io.Clock.Timestamp = .now(io, .awake);
            var cancel: HeldCancel = .{ .client = &client, .session_id = "s1", .after_ms = 300 };
            var sender = try io.concurrent(HeldCancel.run, .{&cancel});
            const finished = try session.wait("r1");
            sender.await(io);
            try testing.expectEqual(.cancelled, cancel.answer.?);
            try testing.expectEqual(.cancelled, finished.status);
            const elapsed = started.durationTo(.now(io, .awake)).raw.toMilliseconds();
            try testing.expect(elapsed < 10_000);
        }
    }
}

test "a cancel sent through the inbox ends a request that holds for a background task" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "work", .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    var id_bytes: [8]u8 = undefined;
    io.random(&id_bytes);
    const session_id = try arena.print("sdk-{x}", .{&id_bytes});
    const tasks_dir = try arena.print("/tmp/zeptos/{s}", .{session_id});
    defer std.Io.Dir.cwd().deleteTree(io, tasks_dir) catch {};

    // `sleep 30; echo late` runs in the background and the model answers `Waiting.`, so the
    // request holds until the task ends, and `next` serves the inbox meanwhile.
    var mock: Mock = try .start("zeptos/bash-background-hold.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var shared: Shared = .{ .memory = .init(testing.allocator) };
    defer shared.memory.deinit();
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .store = shared.store(),
    });
    defer client.deinit();
    const session = try client.session(.{
        .orchestration = .direct,
        .id = session_id,
        .model = "claude-opus-5-5",
        .inbox = true,
    });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "go", .request_id = "r1" });

    const started: std.Io.Clock.Timestamp = .now(io, .awake);
    var cancel: HeldCancel = .{ .client = &client, .session_id = session_id };
    var sender = try io.concurrent(HeldCancel.run, .{&cancel});
    const finished = try session.wait("r1");
    sender.await(io);
    try testing.expectEqual(.cancelled, cancel.answer.?);
    try testing.expectEqual(.cancelled, finished.status);
    // Well before the task's 30 s, which a hold that blocked the inbox would wait out.
    const elapsed = started.durationTo(.now(io, .awake)).raw.toMilliseconds();
    try testing.expect(elapsed < 10_000);
}

const HeldSteer = struct {
    client: *const zeptos.Client,
    session_id: []const u8,
    answer: ?zeptos.inbox.Answer = null,

    fn run(self: *HeldSteer) void {
        // The model has started the background task and answered by then, so the request holds.
        io.sleep(.fromMilliseconds(1500), .awake) catch return;
        self.answer = zeptos.inbox.send(
            self.client,
            .{ .session_id = self.session_id, .prompt = "Stop waiting", .request_id = "r2", .steer = true },
        ) catch null;
    }
};

test "a steer sent through the inbox ends a hold for a background task at once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "work", .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    var id_bytes: [8]u8 = undefined;
    io.random(&id_bytes);
    const session_id = try arena.print("sdk-{x}", .{&id_bytes});
    const tasks_dir = try arena.print("/tmp/zeptos/{s}", .{session_id});
    defer std.Io.Dir.cwd().deleteTree(io, tasks_dir) catch {};

    // As the cancel above, the request holds for `sleep 30; echo late`. The steer goes into the
    // next model call, which answers `Steered.`, well before the task ends.
    var mock: Mock = try .start("zeptos/bash-background-steer.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var shared: Shared = .{ .memory = .init(testing.allocator) };
    defer shared.memory.deinit();
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .store = shared.store(),
    });
    defer client.deinit();
    const session = try client.session(.{
        .orchestration = .direct,
        .id = session_id,
        .model = "claude-opus-5-5",
        .inbox = true,
    });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "go", .request_id = "r1" });

    const started: std.Io.Clock.Timestamp = .now(io, .awake);
    var steer: HeldSteer = .{ .client = &client, .session_id = session_id };
    var sender = try io.concurrent(HeldSteer.run, .{&steer});
    var steered = false;
    while (try session.next()) |event| switch (event.payload) {
        .assistant_message => |m| if (std.mem.eql(u8, m.text, "Steered.")) {
            steered = true;
            break;
        },
        else => {},
    };
    sender.await(io);
    try testing.expect(steered);
    try testing.expectEqual(.steered, steer.answer.?);
    // Well before the task's 30 s, which a hold that waited for the task would take.
    const elapsed = started.durationTo(.now(io, .awake)).raw.toMilliseconds();
    try testing.expect(elapsed < 10_000);
    // The turn still holds for the task until it is stopped.
    _ = try session.cancel(.{ .request_id = "r1" });
    try testing.expectEqual(.cancelled, (try session.wait("r1")).status);
}

const QueuedMove = struct {
    client: *const zeptos.Client,
    session_id: []const u8,
    answer: ?zeptos.inbox.Answer = null,

    fn run(self: *QueuedMove) void {
        // Each model call answers after 1 s, so r2 to r4 wait in the queue meanwhile.
        io.sleep(.fromMilliseconds(300), .awake) catch return;
        self.answer = zeptos.inbox.move(
            self.client,
            .{ .session_id = self.session_id, .request_id = "r4", .before = "r2" },
        ) catch null;
    }
};

test "a move sent through the inbox reorders the queue, and requests start in the new order" {
    var mock: Mock = try .start("zeptos/hello-slow-four.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var shared: Shared = .{ .memory = .init(testing.allocator) };
    defer shared.memory.deinit();
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .store = shared.store(),
    });
    defer client.deinit();
    const session = try client.session(.{ .id = "s1", .model = "claude-opus-5-5", .inbox = true });
    defer session.deinit();
    for ([_][]const u8{ "r1", "r2", "r3", "r4" }) |id| _ = try session.send(.{ .prompt = id, .request_id = id });

    var mover: QueuedMove = .{ .client = &client, .session_id = "s1" };
    var sender = try io.concurrent(QueuedMove.run, .{&mover});
    var started: [4][]const u8 = undefined;
    var n: u32 = 0;
    while (try session.next()) |event| {
        if (event.payload == .run_started) {
            started[n] = try testing.allocator.dupe(u8, event.request_id);
            n += 1;
        }
        // On the owner, once r4 runs in the place the inbox's move gave it, r2 goes to the
        // back. A request that is not queued, or a move before one, is refused.
        if (n == 2 and event.payload == .run_started) {
            if (try session.move(.{ .request_id = "r2" }) != .moved) return error.TestUnexpectedResult;
            try testing.expectEqual(.not_queued, try session.move(.{ .request_id = "r1" }));
            try testing.expectEqual(.not_queued, try session.move(.{ .request_id = "r3", .before = "r9" }));
        }
        if (n == 4 and event.payload == .run_completed and std.mem.eql(u8, event.request_id, started[3])) break;
    }
    sender.await(io);
    defer for (started[0..n]) |id| testing.allocator.free(id);
    try testing.expectEqual(.moved, mover.answer.?);
    try testing.expectEqual(4, n);
    for ([_][]const u8{ "r1", "r4", "r3", "r2" }, started) |want, got| try testing.expectEqualStrings(want, got);
}

const Ping = struct {
    client: *const zeptos.Client,
    answer: ?zeptos.inbox.Answer = null,

    fn run(self: *Ping) void {
        self.answer = zeptos.inbox.send(
            self.client,
            .{ .session_id = "s1", .prompt = "Ping", .request_id = "r2" },
        ) catch null;
    }
};

test "a prompt sent through the inbox runs while a background agent waits on its model" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "work", .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena_state.allocator());

    // The agent's only model call answers after 8 s, so the root's turn has ended and `next`
    // waits on the tree. Script mode routes the root's `Ping` past it.
    var mock: Mock = try .startIn("script", "zeptos/agents-inbox.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var shared: Shared = .{ .memory = .init(testing.allocator) };
    defer shared.memory.deinit();
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = work })},
        .store = shared.store(),
    });
    defer client.deinit();
    const session = try client.session(.{
        .id = "s1",
        .model = "claude-opus-5-5",
        .orchestration = .direct,
        .max_depth = 1,
        .inbox = true,
    });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "Start one", .request_id = "r1" });
    try testing.expectEqual(.completed, (try session.wait("r1")).status);

    const started: std.Io.Clock.Timestamp = .now(io, .awake);
    var ping: Ping = .{ .client = &client };
    var sender = try io.concurrent(Ping.run, .{&ping});
    while (try session.next()) |event| {
        if (std.mem.eql(u8, event.request_id, "r2") and event.payload == .run_completed) break;
    }
    sender.await(io);
    try testing.expectEqual(.queued, ping.answer.?);
    try testing.expectEqual(.completed, session.get("r2").?.status);
    // Well before the agent's 8 s, which a wait on the tree without a deadline would take.
    const elapsed = started.durationTo(.now(io, .awake)).raw.toMilliseconds();
    try testing.expect(elapsed < 4_000);
}

test "a message is withdrawn once an idle owner's lease ends, and that owner then closes" {
    var shared: Shared = .{ .memory = .init(testing.allocator) };
    defer shared.memory.deinit();
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{
            zeptos.providers.anthropic(
                .{ .api_key = "[REDACTED:api-key]", .base_url = "http://127.0.0.1:9" },
            ),
        },
        .store = shared.store(),
    });
    defer client.deinit();
    const owner = try client.session(.{ .id = "s1", .inbox = true, .lease_ms = 300 });
    defer owner.deinit();

    // The owner never runs `next`, so it never renews, and the sender waits out the lease.
    var sent: Sent = .{ .client = &client };
    var sender = try io.concurrent(Sent.run, .{&sent});
    sender.await(io);
    try testing.expectEqual(.withdrawn, sent.answer.?);
    // The lease is free, so another session takes it, and the first one's renewal finds it gone.
    // X1: the first session closes before its next operation instead of acting on a session
    // another process now runs.
    const next = try client.session(.{ .id = "s1", .inbox = true });
    defer next.deinit();
    try testing.expectError(error.Closed, owner.next());
    try testing.expect(owner.owner.?.lost);
    try testing.expectError(error.Closed, owner.send(.{ .prompt = "ping" }));
}

test "a voice sends the thread so far once GPT-Live starts, and speaks the answer under its delegation" {
    var mock: Mock = try .start("anthropic/two-turns.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(
        testing.allocator,
        io,
        .{
            .providers = &.{
                zeptos.providers.anthropic(.{ .api_key = "test", .base_url = mock.url() }),
            },
        },
    );
    defer client.deinit();
    const session = try client.session(.{});
    defer session.deinit();
    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    // The thread so far, as the host kept it.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var history: std.ArrayList(zeptos.Event) = .empty;
    while (try session.next()) |event| {
        var kept = event;
        kept.request_id = try arena.allocator().dupe(u8, event.request_id);
        switch (kept.payload) {
            .input_accepted => |*p| p.input = try arena.allocator().dupe(u8, p.input),
            .assistant_message => |*m| m.text = try arena.allocator().dupe(u8, m.text),
            else => {},
        }
        try history.append(arena.allocator(), kept);
    }

    const voice = try zeptos.Voice.open(
        testing.allocator,
        session,
        .{ .voice = "marin", .history = history.items },
    );
    defer voice.deinit();
    try testing.expect(std.mem.indexOf(u8, voice.config, "\"model\":\"gpt-live-1.1\"") != null);
    try testing.expect(
        std.mem.indexOf(u8, voice.config, "\"audio\":{\"output\":{\"voice\":\"marin\"}}") != null,
    );
    // Without its own instructions the voice speaks for a coding agent.
    try testing.expect(std.mem.indexOf(
        u8,
        voice.config,
        "\"instructions\":\"You speak for a coding agent.",
    ) != null);
    const music = try session.voice(.{ .instructions = "You talk to a \"producer\"." });
    defer music.deinit();
    try testing.expect(std.mem.indexOf(
        u8,
        music.config,
        "\"instructions\":\"You talk to a \\\"producer\\\".\",",
    ) != null);
    try testing.expect(std.mem.indexOf(u8, music.config, "coding agent") == null);
    // GPT-Live takes its key from the client's openai provider, and this client has none.
    try testing.expectError(error.NoProvider, voice.connect(.{ .sdp = "v=0\r\n" }));
    // A voice's own provider sets the model and is used over the client's: nothing listens on
    // port 9, so the request fails where the client's would refuse.
    const own = try session.voice(.{
        .provider = zeptos.voices.gptLive(.{
            .api_key = "sk-test",
            .base_url = "http://127.0.0.1:9/v1",
            .model = "gpt-live-1",
        }),
    });
    defer own.deinit();
    try testing.expect(std.mem.indexOf(u8, own.config, "\"model\":\"gpt-live-1\"") != null);
    try testing.expectError(error.RequestFailed, own.connect(.{ .sdp = "v=0\r\n" }));

    var sent: std.ArrayList(u8) = .empty;
    defer sent.deinit(testing.allocator);
    var settled: ?[]u8 = null;
    defer if (settled) |s| testing.allocator.free(s);
    const Drain = struct {
        fn run(v: *zeptos.Voice, out: *std.ArrayList(u8), answer: *?[]u8) !void {
            while (v.next()) |action| switch (action) {
                .send => |bytes| {
                    try out.appendSlice(testing.allocator, bytes);
                    try out.append(testing.allocator, '\n');
                },
                .settled => |s| answer.* = try testing.allocator.dupe(u8, s.outcome.answered),
                else => {},
            };
        }
    };

    try voice.receive(
        "{\"type\":\"session.input_transcript.delta\",\"delta\":\" say it again " ++
            "\",\"start_ms\":10}",
    );
    try voice.receive(
        "{\"type\":\"session.delegation.created\",\"offset_ms\":20,\"delegation\":{\"id\":\"item" ++
            "_1\",\"target\":\"client\"}}",
    );
    var delegated = false;
    while (voice.next()) |action| if (action == .delegated) {
        try testing.expectEqualStrings("say it again", action.delegated.prompt.?);
        delegated = true;
    };
    try testing.expect(delegated);
    try voice.receive("{\"type\":\"session.started\"}");
    try Drain.run(voice, &sent, &settled);
    while (try session.next()) |event| {
        try voice.observe(event);
        try Drain.run(voice, &sent, &settled);
    }
    try testing.expectEqualStrings("Hello again.", settled.?);
    // The thread so far went first, and the answer under the delegation's id.
    try testing.expect(
        std.mem.startsWith(
            u8,
            sent.items,
            "{\"type\":\"session.thinking.append\",\"event_id\":\"zeptos-voice-1\",\"delegati" ++
                "on_id\":null,\"content\":\"The thread so far, before this voice session " ++
                "started:\\n\\nUser: ping\\n\\nAgent: Hello from zeptos.\"}\n",
        ),
    );
    try testing.expect(
        std.mem.indexOf(
            u8,
            sent.items,
            "\"delegation_id\":\"item_1\",\"content\":\"Hello again.\"}",
        ) != null,
    );

    try voice.close();
    try testing.expectEqualStrings("{\"type\":\"session.close\"}", voice.next().?.send);
    try voice.receive("{\"type\":\"session.closed\",\"reason\":\"close_requested\"}");
    try testing.expectEqualStrings("close_requested", voice.next().?.ended);
    try testing.expectEqualStrings("Hello again.", (try voice.wait(.{ .id = "item_1" })).answered);
    // A delegation the voice never saw fails once the voice has ended.
    try testing.expectError(error.Ended, voice.wait(.{ .id = "item_9" }));
}

test "a voice reports each delegation without an answer, and what GPT-Live says of itself" {
    var mock: Mock = try .start("zeptos/voice-failures.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    const base = try testing.allocator.print("{s}/v1", .{mock.url()});
    defer testing.allocator.free(base);
    var weather: Weather = .{ .answer = .{ .text = "Sunny, 21C" } };
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{
            zeptos.providers.anthropic(.{ .api_key = "test", .base_url = mock.url() }),
            zeptos.providers.openai(.{ .api_key = "test", .base_url = base }),
        },
        .plugins = &.{weather.plugin()},
        .defaults = &.{},
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "claude-opus-5-5" });
    defer session.deinit();
    const voice = try session.voice(.{});
    defer voice.deinit();
    // An answer of status 200 without an SDP opens nothing, and the next request opens it.
    try testing.expectError(error.Refused, voice.connect(.{ .sdp = "v=0\r\n" }));
    const opened = (try voice.connect(.{ .sdp = "v=0\r\n" })).gpt_live;
    try testing.expect(std.mem.startsWith(u8, opened.sdp, "v=0\r\no=- 0 0 IN IP4"));
    try voice.receive("{\"type\":\"session.started\"}");
    const Live = struct {
        const Next = @typeInfo(@TypeOf(zeptos.Voice.next)).@"fn".return_type.?;
        const Action = @typeInfo(Next).optional.child;

        fn delegation(v: *zeptos.Voice, comptime id: []const u8) !Action {
            try v.receive(
                "{\"type\":\"session.input_transcript.delta\",\"delta\":\"go on\",\"start_ms\":1}",
            );
            try v.receive("{\"type\":\"session.delegation.created\",\"offset_ms\":2," ++
                "\"delegation\":{\"id\":\"" ++ id ++ "\",\"target\":\"client\"}}");
            return find(v, .routed);
        }

        fn find(v: *zeptos.Voice, tag: std.meta.Tag(Action)) !Action {
            while (v.next()) |action| if (action == tag) return action;
            return error.TestExpectedAction;
        }
    };

    // The provider refuses the first turn. `wait` pulls the session's events itself.
    _ = try Live.delegation(voice, "item_1");
    const refused = try voice.wait(.{ .id = "item_1" });
    try testing.expect(std.mem.startsWith(u8, refused.failed, "The agent's turn failed: "));
    try testing.expect(std.mem.indexOf(u8, refused.failed, "must be non-empty") != null);
    try testing.expectError(error.Idle, voice.wait(.{ .id = "item_0" }));

    // A delegation steers the host's turn and settles with its answer. The voice hears of a queued
    // prompt that the host cancels and of each tool the agent calls.
    _ = try session.send(.{ .prompt = "Weather in Paris?", .request_id = "r1" });
    _ = try session.send(.{ .prompt = "And in Rome?", .request_id = "r2" });
    _ = try Live.delegation(voice, "item_2");
    _ = try session.cancel(.{ .request_id = "r2" });
    const steered = try voice.wait(.{ .id = "item_2" });
    try testing.expectEqualStrings("It is sunny in Paris.", steered.answered);
    var heard: std.ArrayList(u8) = .empty;
    defer heard.deinit(testing.allocator);
    while (voice.next()) |action| if (action == .send) {
        try heard.appendSlice(testing.allocator, action.send);
    };
    for ([_][]const u8{
        "The agent's turn failed: cancelled",
        "The agent called the weather tool.",
    }) |text| try testing.expect(std.mem.indexOf(u8, heard.items, text) != null);

    // An error of GPT-Live and an event that no voice reads leave the voice open.
    try voice.receive(
        "{\"type\":\"error\",\"error\":{\"code\":\"busy\",\"message\":\"Slow down\"}}",
    );
    const failure = (try Live.find(voice, .live_error)).live_error;
    try testing.expectEqualStrings("busy", failure.code.?);
    try testing.expectEqualStrings("Slow down", failure.message);
    try voice.receive("not JSON");
    try testing.expect(
        std.mem.endsWith(u8, (try Live.find(voice, .unexpected)).unexpected, "not JSON"),
    );

    // A turn takes 64 steers and the queue 16 requests. The next delegation fails with the code of
    // TypeScript.
    for (0..128) |_| {
        const full = (try Live.delegation(voice, "item_3")).routed;
        const why = full.failed orelse continue;
        try testing.expectEqualStrings("queue-full", why);
        try testing.expectEqual(null, full.request_id);
        break;
    } else return error.TestExpectedError;
    try testing.expectEqualStrings(
        "Could not send that to the agent: queue-full",
        (try voice.wait(.{ .id = "item_3" })).failed,
    );
}

test "a Gemini voice mints a locked token, answers a call with its response, and ends at close" {
    var mock: Mock = try .start("zeptos/voice-gemini.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var client: zeptos.Client = try .init(
        testing.allocator,
        io,
        .{
            .providers = &.{
                zeptos.providers.anthropic(.{ .api_key = "test", .base_url = mock.url() }),
            },
        },
    );
    defer client.deinit();
    const session = try client.session(.{});
    defer session.deinit();
    // Without its own key a Gemini voice needs the client's `google` provider.
    const keyless = try session.voice(.{ .provider = zeptos.voices.gemini(.{}) });
    defer keyless.deinit();
    try testing.expectError(error.NoProvider, keyless.connect(.{}));

    const base = try testing.allocator.print("{s}/v1beta", .{mock.url()});
    defer testing.allocator.free(base);
    const voice = try session.voice(.{
        .provider = zeptos.voices.gemini(.{ .api_key = "gemini-test", .base_url = base }),
        .voice = "Kore",
        .instructions = "You talk to a producer.",
    });
    defer voice.deinit();
    const setup = try std.json.parseFromSlice(std.json.Value, testing.allocator, voice.config, .{});
    defer setup.deinit();
    const config = setup.value.object;
    try testing.expectEqualStrings("models/gemini-4-live", config.get("model").?.string);
    // The host's instructions, then how the voice delegates, which Gemini always needs.
    try testing.expectEqualStrings(
        "You talk to a producer. To delegate, call the delegate function with the user's request " ++
            "in their own words. Its result is the agent's reply, and an error is why there is none.",
        config.get("systemInstruction").?.object.get("parts").?.array.items[0].object.get(
            "text",
        ).?.string,
    );
    const declaration = config.get("tools").?.array.items[0].object.get(
        "functionDeclarations",
    ).?.array.items[0].object;
    try testing.expectEqualStrings("delegate", declaration.get("name").?.string);
    try testing.expectEqualStrings("NON_BLOCKING", declaration.get("behavior").?.string);
    try testing.expect(
        std.mem.indexOf(u8, voice.config, "\"inputAudioTranscription\":{}") != null,
    );

    const connection = (try voice.connect(.{})).gemini;
    try testing.expectEqualStrings("auth_tokens/fixture", connection.token);
    // The socket is the base URL's origin on ws, and the token is percent-encoded.
    const want_url = try testing.allocator.print(
        "ws://{s}/ws/google.ai.generativelanguage.v1beta.GenerativeService." ++
            "BidiGenerateContentConstrained?access_token=auth_tokens%2Ffixture",
        .{mock.url()["http://".len..]},
    );
    defer testing.allocator.free(want_url);
    try testing.expectEqualStrings(want_url, connection.url);
    try testing.expect(std.mem.startsWith(u8, connection.setup, "{\"setup\":{\"model\":"));

    // Nothing goes out before setupComplete, and a call without words takes its request.
    try voice.receive(
        "{\"toolCall\":{\"functionCalls\":[{\"id\":\"call_1\",\"name\":\"delegate\"," ++
            "\"args\":{\"request\":\" say hello \"}}]}}",
    );
    var delegated = false;
    while (voice.next()) |action| switch (action) {
        .delegated => |d| {
            try testing.expectEqualStrings("say hello", d.prompt.?);
            delegated = true;
        },
        .send => return error.TestUnexpectedResult,
        else => {},
    };
    try testing.expect(delegated);
    try voice.receive("{\"setupComplete\":{}}");
    var sent: std.ArrayList(u8) = .empty;
    defer sent.deinit(testing.allocator);
    while (true) {
        while (voice.next()) |action| if (action == .send) {
            try sent.appendSlice(testing.allocator, action.send);
            try sent.append(testing.allocator, '\n');
        };
        const event = try session.next() orelse break;
        try voice.observe(event);
    }
    const outcome = try voice.wait(.{ .id = "call_1" });
    try testing.expectEqualStrings("Hello from zeptos.", outcome.answered);
    // Context leaves the turn open, and the answer is the call's response, spoken when idle.
    try testing.expect(
        std.mem.startsWith(
            u8,
            sent.items,
            "{\"clientContent\":{\"turns\":[{\"role\":\"user\",\"parts\":[{\"text\":" ++
                "\"The agent started a turn.\"}]}],\"turnComplete\":false}}\n",
        ),
    );
    try testing.expect(
        std.mem.endsWith(
            u8,
            sent.items,
            "{\"toolResponse\":{\"functionResponses\":[{\"id\":\"call_1\",\"name\":\"delegate\"," ++
                "\"response\":{\"result\":\"Hello from zeptos.\",\"scheduling\":" ++
                "\"WHEN_IDLE\"}}]}}\n",
        ),
    );

    // Gemini has no close event: the voice ends at once and sends nothing.
    try voice.close();
    try testing.expectEqualStrings("client_closed", voice.next().?.ended);
    try testing.expectEqual(null, voice.next());
    // A socket that closes on another voice ends it with the close's reason.
    try keyless.disconnected("1008 invalid token");
    var ended: ?[]const u8 = null;
    while (keyless.next()) |action| if (action == .ended) {
        ended = action.ended;
    };
    try testing.expectEqualStrings("1008 invalid token", ended.?);
}

/// `doc` read and written again by `std.json`, with `session_id` and `version` replaced by `id`
/// and `0.0.0`, so two trajectories compare whatever whitespace their tool arguments had.
fn canonical(arena: std.mem.Allocator, doc: []const u8, id: []const u8) ![]const u8 {
    const Head = struct { session_id: []const u8, agent: struct { version: []const u8 } };
    const named_by = try std.json.parseFromSliceLeaky(
        Head,
        arena,
        doc,
        .{ .ignore_unknown_fields = true },
    );
    const named = try std.mem.replaceOwned(
        u8,
        arena,
        doc,
        try arena.print("\"{s}\"", .{named_by.session_id}),
        try arena.print("\"{s}\"", .{id}),
    );
    const versioned = try std.mem.replaceOwned(
        u8,
        arena,
        named,
        try arena.print("\"version\":\"{s}\"", .{named_by.agent.version}),
        "\"version\":\"0.0.0\"",
    );
    // The two hosts allocate independent sessions for the one spawn in this trajectory.
    const prefix = "\\\"agent_id\\\":1,\\\"session_id\\\":\\\"";
    if (std.mem.indexOf(u8, versioned, prefix)) |at| {
        const child = versioned[at + prefix.len ..][0..32];
        for (child) |c| try testing.expect(std.ascii.isHex(c));
        try testing.expect(std.mem.startsWith(u8, versioned[at + prefix.len + 32 ..], "\\\""));
        @memset(child, '0');
    }
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, versioned, .{});
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

test "a session's trajectory plugin folds the one zeptos exec --trajectory writes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    // Parallel calls in one reply, a compaction between replies, and an agent the root spawns,
    // the scripts `zig build replay` checks `--trajectory` on.
    const cases = [_]struct { fixture: []const u8, depth: u8 }{
        .{ .fixture = "zeptos/bash-parallel.json", .depth = 0 },
        .{ .fixture = "zeptos/compact-auto.json", .depth = 0 },
        .{ .fixture = "zeptos/agents-spawn.json", .depth = 1 },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        for ([_][]const u8{ "sdk", "native" }) |name| try tmp.dir.createDir(io, name, .default_dir);
        const sdk_dir = try tmp.dir.realPathFileAlloc(io, "sdk", arena);
        const native_dir = try tmp.dir.realPathFileAlloc(io, "native", arena);

        var written: std.Io.Writer.Allocating = .init(arena);
        {
            var mock: Mock = try .startIn("script", case.fixture, null);
            defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
            var client: zeptos.Client = try .init(testing.allocator, io, .{
                .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
                .plugins = &.{
                    zeptos.plugins.trajectory(),
                    zeptos.plugins.workspace(.{ .root = sdk_dir }),
                },
            });
            defer client.deinit();
            const session = try client.session(
                .{
                    .id = "s1",
                    .model = "custom-claude",
                    .orchestration = .direct,
                    .max_depth = case.depth,
                    .child_events = true,
                },
            );
            defer session.deinit();
            _ = try session.send(.{ .prompt = "go", .request_id = "r1" });
            while (try session.next()) |_| {}
            try session.trajectory().?.write(&written.writer, "s1", "0.0.0");
        }

        var mock: Mock = try .startIn("script", case.fixture, null);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var env: std.process.Environ.Map = .init(arena);
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("HOME", native_dir);
        try env.put("ZEPTOS_ANTHROPIC_API_KEY", "sk-test");
        try env.put("ZEPTOS_ANTHROPIC_BASE_URL", mock.url());
        const path = try arena.print("{s}/trajectory.json", .{native_dir});
        const result = try std.process.run(
            arena,
            io,
            .{
                .argv = &.{
                    zeptos_bin,
                    "exec",
                    "--orchestration",
                    "direct",
                    "--ephemeral",
                    "-m",
                    "custom-claude",
                    "--max-depth",
                    try arena.print("{d}", .{case.depth}),
                    "--trajectory",
                    path,
                    "go",
                },
                .cwd = .{ .path = native_dir },
                .environ_map = &env,
            },
        );
        try testing.expect(result.term.success());
        const native = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
        try testing.expectEqualStrings(
            try canonical(arena, native, "s1"),
            try canonical(arena, written.written(), "s1"),
        );
    }
}

/// One kind of turn the allocation sweep runs through the SDK.
const SweepTurn = struct {
    fixture: []const u8,
    mode: []const u8 = "replay",
    openai: bool = false,
    model: []const u8,
    harness: zeptos.Session.Harness = .claude,
    workspace: bool = false,
    code_mode: bool = false,
    store: bool = false,
    prompt: []const u8,
    /// Every event has a hook, each call waits for a permit, and the permit denies `echo one`.
    gated: bool = false,
    /// A first process, whose allocations all succeed, runs the turn until its journal takes no
    /// append after this many. The sweep then resumes the turn.
    resumes: ?u32 = null,
    /// A second prompt steers the turn.
    steered: bool = false,
    /// The session compacts after the turn.
    compacts: bool = false,
    output_schema: ?[]const u8 = null,
};

/// Adds listeners that give each event but the last context, and ask for a permit with a rewritten
/// input.
fn sweepListeners(client: *zeptos.Client) !void {
    inline for (.{ .session_start, .prompt_submit, .tool_call, .tool_result, .turn_end }) |event| {
        const Answers = struct {
            fn run(
                _: ?*anyopaque,
                input: zeptos.hooks.Event.Input(event),
            ) anyerror!zeptos.hooks.Event.Answer(event) { // tidy: vtable
                if (event == .turn_end) return .{};
                if (event != .tool_call) return .{ .context = "Context." };
                const one = std.mem.indexOf(u8, input.input, "echo one") != null;
                const bash = std.mem.eql(u8, input.tool, "Bash");
                return .{
                    .context = "Context.",
                    .decision = .ask,
                    .input = if (bash and !one) "{\"command\":\"echo hooked\"}" else null,
                };
            }
        };
        try client.on(event, .{ .run = Answers.run });
    }
}

fn sweepPermit(_: ?*anyopaque, call: zeptos.plugin.ToolCall) ?[]const u8 {
    return if (std.mem.indexOf(u8, call.input, "echo one") != null) "Not this one." else null;
}

/// `turn`, resumed after its journal took `after` appends.
fn resumeAfter(turn: SweepTurn, after: u32) SweepTurn {
    var later = turn;
    later.resumes = after;
    return later;
}

/// Fails one allocation, the one after `inner.fail_index` others, and allocates again after it.
const FailsOnce = struct {
    inner: std.testing.FailingAllocator,

    fn allocator(self: *FailsOnce) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *FailsOnce = @ptrCast(@alignCast(ctx));
        const failed = self.inner.has_induced_failure;
        const result = self.inner.allocator().rawAlloc(len, alignment, ra);
        if (!failed and self.inner.has_induced_failure)
            self.inner.fail_index = std.math.maxInt(usize);
        return result;
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ra: usize,
    ) bool {
        const self: *FailsOnce = @ptrCast(@alignCast(ctx));
        return self.inner.allocator().rawResize(memory, alignment, len, ra);
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ra: usize,
    ) ?[*]u8 {
        const self: *FailsOnce = @ptrCast(@alignCast(ctx));
        return self.inner.allocator().rawRemap(memory, alignment, len, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *FailsOnce = @ptrCast(@alignCast(ctx));
        self.inner.allocator().rawFree(memory, alignment, ra);
    }
};

/// Runs `turn` on a client that allocates from `gpa` and reads the time from `clock`, in a fresh
/// repository under `dir` and against a fresh `zeptos-mock`. Returns the requests the mock took
/// when the turn completed, and null when it failed with an out of memory text or closed the session, as
/// a journal record that cannot be staged closes it. Returns `error.OutOfMemory` when a call
/// reported it.
fn sweepRun(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    clock: std.Io,
    turn: SweepTurn,
    dir: std.Io.Dir,
) !?[]const u8 {
    // A run must not find the files of the one before it. The rules and the skill are read.
    try dir.deleteTree(io, "work");
    try dir.deleteTree(io, "requests");
    const skill = "work/.agents/skills/lint";
    for ([_][]const u8{ "work/.git", skill, "requests" }) |path| try dir.createDirPath(io, path);
    for ([_][2][]const u8{
        .{ "work/CLAUDE.md", "Read @AGENTS.md\n" },
        .{ "work/AGENTS.md", "Use tabs.\n" },
        .{ skill ++ "/SKILL.md", "---\nname: lint\ndescription: Fix lint reports\n---\n" },
    }) |file| try dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    const work = try dir.realPathFileAlloc(io, "work", arena);
    const requests = try dir.realPathFileAlloc(io, "requests", arena);
    var disk: RefusesOnce = .{
        .memory = .init(testing.allocator),
        .after = turn.resumes orelse std.math.maxInt(u32) - 1,
    };
    defer disk.memory.deinit();
    {
        var mock: Mock = try .startIn(turn.mode, turn.fixture, requests);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        if (turn.resumes != null) {
            _ = try sweepProcess(
                testing.allocator,
                clock,
                turn,
                mock.url(),
                disk.store(),
                work,
                .first,
            );
            try testing.expect(disk.appended > disk.after);
        }
        const process: SweepProcess = if (turn.resumes == null) .only else .resumes;
        if (!try sweepProcess(gpa, clock, turn, mock.url(), disk.store(), work, process))
            return null;
    }
    var out: std.ArrayList(u8) = .empty;
    for (0..32) |index| {
        const request = recorded(arena, requests, @intCast(index)) catch break;
        const messages = request.object.get("messages") orelse request.object.get("input").?;
        const text = try std.json.Stringify.valueAlloc(arena, messages, .{});
        try out.appendSlice(arena, try midnight.undated(arena, clock, try steady(arena, text)));
        try out.append(arena, '\n');
    }
    try testing.expect(out.items.len > 0);
    return out.items;
}

/// `text`, JSON, without what differs between two equal runs: a chunk's random id and the time that
/// a call took.
fn steady(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < text.len) {
        const labels = [_][]const u8{ "Chunk ID: ", "Wall time: ", "Wall time ", "duration_ms\\\":" };
        const label = for (labels) |label| {
            if (std.mem.startsWith(u8, text[at..], label)) break label;
        } else {
            try out.append(arena, text[at]);
            at += 1;
            continue;
        };
        try out.appendSlice(arena, label);
        at += label.len;
        while (at < text.len and (std.ascii.isHex(text[at]) or text[at] == '.')) at += 1;
    }
    return out.items;
}

const SweepProcess = enum { only, first, resumes };

/// One process of `turn`: the `first` stops where its store does, and a later one resumes it.
/// Returns whether the turn, and the compaction after it, completed.
fn sweepProcess(
    gpa: std.mem.Allocator,
    clock: std.Io,
    turn: SweepTurn,
    url: []const u8,
    store: zeptos.Store,
    work: []const u8,
    process: SweepProcess,
) !bool {
    const base = try testing.allocator.print("{s}/v1", .{url});
    defer testing.allocator.free(base);
    const provider = if (turn.harness == .generic)
        zeptos.providers.openaiCompatible(.{ .api_key = "sk-test", .base_url = base })
    else if (turn.openai)
        zeptos.providers.openai(.{ .api_key = "sk-test", .base_url = url })
    else
        zeptos.providers.anthropic(.{ .api_key = "sk-test", .base_url = url });
    var plugins_buffer: [2]zeptos.Plugin = undefined;
    var plugins: std.ArrayList(zeptos.Plugin) = .initBuffer(&plugins_buffer);
    if (turn.workspace) plugins.appendAssumeCapacity(
        zeptos.plugins.workspace(.{ .root = work, .rules = true }),
    );
    if (turn.code_mode) plugins.appendAssumeCapacity(
        zeptos.plugins.codeMode(),
    );
    var client: zeptos.Client = try .init(
        gpa,
        clock,
        .{
            .providers = &.{provider},
            .plugins = plugins.items,
            .store = if (turn.store) store else null,
            .permission_mode = if (turn.gated) .ask else .bypass,
            .permit = if (turn.gated) .{ .call = sweepPermit } else null,
        },
    );
    defer client.deinit();
    if (turn.gated) try sweepListeners(&client);
    const session = try client.session(.{
        .id = "s1",
        .model = turn.model,
        .harness = turn.harness,
        .output_schema = turn.output_schema,
        .orchestration = if (turn.gated and !turn.code_mode) .direct else null,
    });
    defer session.deinit();
    if (process != .resumes) {
        _ = session.send(.{ .prompt = turn.prompt, .request_id = "r1" }) catch |err| switch (err) {
            error.Closed => return false,
            else => return err,
        };
        if (turn.steered) _ = session.send(.{
            .prompt = "also this",
            .request_id = "r2",
            .steer = true,
        }) catch |err| switch (err) {
            error.Closed => return false,
            else => return err,
        };
    }
    if (process == .first) {
        while (session.next() catch null) |_| {}
        return false;
    }
    const finished = session.wait("r1") catch |err| switch (err) {
        error.Closed => return false,
        else => return err,
    };
    switch (finished.status) {
        .completed => {},
        .failed => {
            // The transport names the error, and the engine has a text for each place.
            const text = finished.result.?.err;
            for ([_][]const u8{ "out of memory", "OutOfMemory" }) |known|
                if (std.mem.indexOf(u8, text, known) != null) return false;
            std.debug.print("the turn failed with {s}\n", .{text});
            return error.UnexpectedFailure;
        },
        else => return error.UnexpectedStatus,
    }
    if (turn.compacts) _ = session.compact() catch |err| switch (err) {
        error.Closed, error.CompactionFailed => return false,
        else => return err,
    };
    return true;
}

/// Fails each allocation of `turn` once, one a run, until a run makes no more. A turn that still
/// completes must have sent the requests of a run with memory: no swallowed failure may tell the
/// model something else. The run with memory reads today's date, and the others that of `next_day`.
fn sweepTurn(turn: SweepTurn, next_day: std.Io) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var kept: std.heap.ArenaAllocator = .init(testing.allocator);
    defer kept.deinit();
    const whole = (try sweepRun(testing.allocator, kept.allocator(), io, turn, tmp.dir)).?;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    var index: u32 = 0;
    var failures: u32 = 0;
    while (true) : (index += 1) {
        _ = scratch.reset(.retain_capacity);
        // Its own allocator for each run, so a leak names the allocation that failed. The stack
        // traces of `testing.allocator` take most of a run's time.
        var safe: std.heap.SafeAllocator = .init(
            std.heap.page_allocator,
            .{ .stack_trace_frames = 0 },
        );
        var once: FailsOnce = .{ .inner = .init(safe.allocator(), .{ .fail_index = index }) };
        const result = sweepRun(
            once.allocator(),
            scratch.allocator(),
            next_day,
            turn,
            tmp.dir,
        );
        const leaks = safe.deinit();
        const failure: ?anyerror = if (leaks > 0) error.Leaked else if (result) |sent| failed: {
            const text = sent orelse break :failed null;
            // A cell's file system reports its own failure to the cell, whatever caused it.
            if (std.mem.indexOf(u8, text, "Script error:\\nStorage") != null) break :failed null;
            const same = std.mem.findDiff(u8, whole, text) orelse break :failed null;
            for ([_][]const u8{ whole, text }) |requests| std.debug.print("{s}\n", .{
                requests[same -| 80..@min(requests.len, same + 160)],
            });
            break :failed error.OtherRequests;
        } else |err| if (err == error.OutOfMemory) null else err;
        if (failure) |err| {
            failures += 1;
            std.debug.print(
                "{s} {any}: allocation {d} failing returned {t}\n",
                .{ turn.fixture, turn.resumes, index, err },
            );
            if (once.inner.has_induced_failure)
                std.debug.dumpStackTrace(&once.inner.getStackTrace());
        }
        if (!once.inner.has_induced_failure) break;
    }
    try testing.expectEqual(0, failures);
    // Each turn allocates more than a few times, so the sweep reached the engine.
    try testing.expect(index > 50);
}

test "a failed allocation at any point of a turn through the SDK is reported or propagated, and frees all it took" {
    // Every allocation of each kind of turn fails once in turn: text, a journaled Bash call, a
    // journaled codex call, a Code Mode cell, and an automatic compaction. Then hooks and permits
    // around calls, live and resumed at each kind of record, and around a cell's nested calls. Then
    // a cut-off cell, tools on Chat Completions, structured output, a steer, and a manual
    // compaction.
    const gated: SweepTurn = .{
        .fixture = "zeptos/hook-restart.json",
        .mode = "script",
        .model = "custom-claude",
        .workspace = true,
        .store = true,
        .gated = true,
        .prompt = "say hi",
    };
    const turns = [_]SweepTurn{
        .{ .fixture = "anthropic/hello.json", .model = "claude-opus-5-5", .prompt = "ping" },
        .{
            .fixture = "zeptos/bash-echo.json",
            .mode = "script",
            .model = "claude-opus-5-5",
            .workspace = true,
            .store = true,
            .prompt = "say hi",
        },
        .{
            .fixture = "zeptos/codex-exec-echo.json",
            .mode = "script",
            .openai = true,
            .model = "custom-gpt",
            .harness = .codex,
            .workspace = true,
            .store = true,
            .prompt = "say hi",
        },
        .{
            .fixture = "zeptos/codex-cell.json",
            .mode = "script",
            .openai = true,
            .model = "custom-gpt",
            .harness = .codex,
            .workspace = true,
            .code_mode = true,
            .prompt = "say hi",
        },
        .{
            .fixture = "zeptos/compact-auto.json",
            .mode = "script",
            .model = "custom-claude",
            .workspace = true,
            .store = true,
            .prompt = "go",
        },
        gated,
        resumeAfter(gated, 3),
        resumeAfter(gated, 4),
        resumeAfter(gated, 5),
        .{
            .fixture = "zeptos/claude-cell.json",
            .mode = "script",
            .model = "custom-claude",
            .workspace = true,
            .code_mode = true,
            .store = true,
            .gated = true,
            .prompt = "say hi",
        },
        resumeAfter(.{
            .fixture = "zeptos/codex-cell.json",
            .mode = "script",
            .openai = true,
            .model = "custom-gpt",
            .harness = .codex,
            .workspace = true,
            .code_mode = true,
            .store = true,
            .prompt = "say hi",
        }, 4),
        .{
            .fixture = "zeptos/generic-tools.json",
            .mode = "script",
            .model = "custom-chat",
            .harness = .generic,
            .workspace = true,
            .store = true,
            .prompt = "say hi",
        },
        .{
            .fixture = "zeptos/bash-structured-output.json",
            .mode = "script",
            .model = "custom-claude",
            .workspace = true,
            .store = true,
            .output_schema =
            \\{"type":"object","properties":{"city":{"type":"string"},"population":{"type":"integer"}}}
            ,
            .prompt = "Capital of France?",
        },
        .{
            .fixture = "zeptos/queue-steer.json",
            .mode = "script",
            .model = "claude-opus-5-5",
            .store = true,
            .steered = true,
            .prompt = "ping",
        },
        .{
            .fixture = "anthropic/compact.json",
            .mode = "script",
            .model = "claude-opus-5-5",
            .store = true,
            .compacts = true,
            .prompt = "ping",
        },
    };
    // Midnight comes between the run with memory and the others, as it can on a slow machine.
    const next_day = midnight.before(io);
    midnight.pass(next_day);
    // The turns share only the clock, so they run side by side.
    const Sweep = struct {
        fn one(
            turn: SweepTurn,
            clock: std.Io,
            result: *anyerror!void, // tidy: vtable
        ) std.Io.Cancelable!void {
            result.* = sweepTurn(turn, clock);
        }
    };
    var results: [turns.len]anyerror!void = @splat({}); // tidy: vtable
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    for (turns, &results) |turn, *result| try group.concurrent(
        io,
        Sweep.one,
        .{ turn, next_day, result },
    );
    try group.await(io);
    for (results) |result| try result;
}

test "store history reads a private request after disposal without opening its session" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const store = memory.store();
    const id = turn: {
        var mock: Mock = try .startIn("script", "anthropic/hello.json", null);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{zeptos.plugins.workspace(.{ .root = "." })},
            .store = store,
        });
        defer client.deinit();
        const session = try client.session(.{ .max_depth = 1 });
        defer session.deinit();
        const child = try session.child().create(arena, .{
            .parent_id = 0,
            .request_id = "job",
            .prompt = "Say hello.",
        });
        while (try session.next()) |_| {}
        _ = try session.child().send(.{ .id = child.id, .prompt = "Again.", .request_id = "go" });
        while (try session.next()) |_| {}
        break :turn child.session_id;
    };
    const page = try store.history(arena, .{ .session_id = id, .limit = 1 });
    try testing.expectEqual(1, page.next);
    try testing.expect(page.has_more);
    try testing.expect(!page.partial);
    const tail = try store.history(arena, .{ .session_id = id, .after = page.next });
    try testing.expectEqual(1, tail.events[0].seq);
    try testing.expectEqualStrings("go", tail.events[tail.events.len - 1].request_id);
    try testing.expect(!tail.has_more);
    try store.append(store.ctx, try arena.print("partial/{s}", .{id}), 0, &.{"true"});
    const end = try store.history(arena, .{ .session_id = id, .after = tail.next });
    try testing.expect(end.partial);
    try testing.expectEqual(tail.next, end.next);
    try testing.expectEqual(0, end.events.len);
    try testing.expectError(error.InvalidCommand, store.history(arena, .{
        .session_id = id,
        .limit = 0,
    }));
}

/// A client with a `Server` on a free port, and the task that serves it. `authorization` names
/// the caller and its namespace, as `ana/viem`, and `guest` is refused.
const Brain = struct {
    client: zeptos.Client,
    server: zeptos.Server,
    listener: std.Io.net.Server,
    task: std.Io.Future(error{ Canceled, AcceptFailed }!void),
    url_buffer: [64]u8,
    url: []const u8,

    const Start = struct {
        authorize: zeptos.server.Authorize = .{ .call = admit },
        brain: bool = true,
        /// Resets the first connection once this many bytes of its request arrived. 0 keeps it.
        cut_bytes: u32 = 0,
        max_connections: u32 = 1024,
        head_ms: u32 = 60_000,
        host: ?zeptos.server.Host = null,
        idle_ms: u32 = 1000,
        namespaces: []const ?[]const u8 = &.{},
        path: []const u8 = "",
        plugins: []const zeptos.Plugin = &.{},
    };

    fn start(
        b: *Brain,
        store: zeptos.Store,
        providers: []const zeptos.providers.Provider,
        o: Start,
    ) !void {
        b.client = try .init(testing.allocator, io, .{
            .providers = providers,
            .plugins = o.plugins,
            .defaults = &.{},
            .store = store,
        });
        b.server = try .init(&b.client, .{
            .authorize = o.authorize,
            .brain = o.brain,
            .max_connections = o.max_connections,
            .head_ms = o.head_ms,
            .host = o.host,
            .idle_ms = o.idle_ms,
            .namespaces = o.namespaces,
            .path = o.path,
        });
        const any: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        b.listener = try any.listen(io, .{ .reuse_address = true });
        b.url = try std.fmt.bufPrint(&b.url_buffer, "http://127.0.0.1:{d}{s}", .{
            b.listener.socket.address.getPort(), o.path,
        });
        b.task = try io.concurrent(serve, .{ b, o.cut_bytes });
    }

    fn serve(b: *Brain, cut_bytes: u32) error{ Canceled, AcceptFailed }!void {
        if (cut_bytes > 0) {
            const first = b.listener.accept(io) catch return error.AcceptFailed;
            // A socket closed with bytes unread resets its connection.
            defer first.close(io);
            var buffer: [4096]u8 = undefined;
            var reader = first.reader(io, &buffer);
            reader.interface.discardAll(cut_bytes) catch return error.AcceptFailed;
        }
        return b.server.serve(&b.listener);
    }

    fn stop(b: *Brain) void {
        b.task.cancel(io) catch {};
        b.listener.deinit(io);
        b.server.deinit();
        b.client.deinit();
    }

    fn admit(
        _: ?*anyopaque,
        headers: []const std.http.Header,
        _: zeptos.server.Touched,
        _: std.mem.Allocator,
    ) zeptos.server.Grant {
        const access = for (headers) |header| {
            if (std.mem.eql(u8, header.name, "authorization")) break header.value;
        } else return .unauthorized;
        const slash = std.mem.indexOfScalar(u8, access, '/') orelse return .unauthorized;
        if (std.mem.eql(u8, access[0..slash], "guest")) return .forbidden;
        return .{ .allowed = .{
            .caller = access[0..slash],
            .namespace = access[slash + 1 ..],
        } };
    }

    fn streams(b: *Brain) u32 {
        b.server.mutex.lockUncancelable(io);
        defer b.server.mutex.unlock(io);
        return b.server.streams;
    }

    fn untilStreams(b: *Brain, count: u32) !void {
        for (0..1000) |_| {
            if (b.streams() >= count) return;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.TestTimeout;
    }

    /// Whether the topic readers take every message within 2 s. False once a write to one waits.
    fn drains(b: *Brain) !bool {
        for (0..200) |_| {
            const waiting = waiting: {
                b.server.mutex.lockUncancelable(io);
                defer b.server.mutex.unlock(io);
                for (b.server.listeners) |first| {
                    var it = first;
                    while (it) |l| : (it = l.next)
                        if (l.kind == .topic and l.messages.items.len > 0) break :waiting true;
                }
                break :waiting false;
            };
            if (!waiting) return true;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return false;
    }

    fn untilConnections(b: *Brain, count: u32) !void {
        for (0..1000) |_| {
            b.server.mutex.lockUncancelable(io);
            const open = b.server.connections;
            b.server.mutex.unlock(io);
            if (open == count) return;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.TestTimeout;
    }

    fn remote(b: *const Brain, access: []const std.http.Header) zeptos.Remote {
        return .init(testing.allocator, io, .{ .url = b.url, .headers = access });
    }
};

fn asUser(comptime access: []const u8) []const std.http.Header {
    return &.{.{ .name = "authorization", .value = access }};
}

fn expectRows(expected: []const []const u8, store: zeptos.Store, scope: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const rows = try store.read(store.ctx, scope, 0, 100, arena.allocator());
    try testing.expectEqual(expected.len, rows.len);
    for (expected, rows) |a, b| try testing.expectEqualStrings(a, b);
}

/// Turns off the stack traces of `testing.allocator`, before the test allocates. On macOS a trace
/// waits for a lock and drops the cancelation it receives there, so a stream that a test ends
/// waited for its next row for good.
fn keepCancels() void {
    if (comptime !builtin.os.tag.isDarwin()) return;
    testing.allocator_instance.stack_trace_size = 0;
}

test "a store server keeps namespaces apart and takes a log's rows only under its session's lease" {
    keepCancels();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var brain: Brain = undefined;
    try brain.start(memory.store(), &.{}, .{ .path = "/sync" });
    defer brain.stop();
    var ana_remote = brain.remote(asUser("ana/viem"));
    defer ana_remote.deinit();
    var ben_remote = brain.remote(asUser("ben/ox"));
    defer ben_remote.deinit();
    const ana = ana_remote.store();
    const ben = ben_remote.store();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try ana.append(ana.ctx, "app/threads", 0, &.{ "a", "b" });
    try ben.append(ben.ctx, "app/threads", 0, &.{"c"});
    try expectRows(&.{ "a", "b" }, ana, "app/threads");
    try expectRows(&.{"c"}, ben, "app/threads");
    try testing.expectError(error.Conflict, ana.append(ana.ctx, "app/threads", 1, &.{"x"}));

    var word: [32]u8 = undefined;
    const fence: zeptos.Store.Fence = .{ .owner = "o", .scope = "inbox/s1" };
    const other: zeptos.Store.Fence = .{ .owner = "o", .scope = "inbox/s2" };
    const fenced = ana.append_fenced.?;
    try testing.expectError(error.Unavailable, ana.append(ana.ctx, "log/s1", 0, &.{"x"}));
    try testing.expectEqualStrings("forbidden", ana_remote.refusal(&word));
    try testing.expectError(error.Unavailable, fenced(ana.ctx, "log/s1", 0, &.{"x"}, other));
    try testing.expectError(error.Conflict, fenced(ana.ctx, "log/s1", 0, &.{"x"}, fence));
    try testing.expectEqualStrings("fenced", ana_remote.refusal(&word));
    const lease = "{\"lease\":\"o\",\"until\":99999999999999,\"open\":[]}";
    try ana.append(ana.ctx, "inbox/s1", 0, &.{lease});
    try fenced(ana.ctx, "log/s1", 0, &.{"x"}, fence);
    try expectRows(&.{"x"}, ana, "log/s1");

    // An agent's log belongs to the session that `owner/<agent>` names.
    const s1 = try ana.session.?(ana.ctx, "s1", arena.allocator());
    const s2 = try ana.session.?(ana.ctx, "s2", arena.allocator());
    const mine = s1.append_fenced.?;
    try testing.expectError(error.Unavailable, mine(s1.ctx, "log/agent", 0, &.{"x"}, fence));
    try testing.expectError(
        error.Unavailable,
        mine(s1.ctx, "owner/agent", 0, &.{"\"s2\""}, fence),
    );
    try mine(s1.ctx, "owner/agent", 0, &.{"\"s1\""}, fence);
    try mine(s1.ctx, "log/agent", 0, &.{"x"}, fence);
    try expectRows(&.{"x"}, s1, "log/agent");
    try testing.expectError(
        error.Unavailable,
        s2.read(s2.ctx, "log/agent", 0, 10, arena.allocator()),
    );
    try testing.expectEqualStrings("forbidden", ana_remote.refusal(&word));

    var guest_remote = brain.remote(asUser("guest/viem"));
    defer guest_remote.deinit();
    const guest = guest_remote.store();
    const refused = guest.read(guest.ctx, "app/threads", 0, 10, arena.allocator());
    try testing.expectError(error.Unavailable, refused);
    try testing.expectEqualStrings("forbidden", guest_remote.refusal(&word));

    // A row larger than one answer still arrives.
    const large = try arena.allocator().alloc(u8, 3 << 20);
    @memset(large, 'y');
    try ana.append(ana.ctx, "app/large", 0, &.{ large, "z" });
    try expectRows(&.{ large, "z" }, ana, "app/large");
}

test "a prompt queues once when an attempt lands after its retry was answered" {
    keepCancels();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var brain: Brain = undefined;
    try brain.start(memory.store(), &.{}, .{ .brain = false });
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prompt = "{\"request_id\":\"r1\",\"steer\":false,\"text\":\"hi\",\"type\":\"send\"}";
    try testing.expectEqual(0, (try ana.send.?(ana.ctx, "s1", prompt, 0, a)).queued);
    try ana.append(ana.ctx, "inbox/s1", 1, &.{"{\"answer\":1,\"text\":\"queue-full\"}"});

    // The first attempt reaches the server only now.
    try testing.expectEqual(0, (try ana.send.?(ana.ctx, "s1", prompt, 0, a)).queued);
    // A sender that read the refusal may send the prompt again.
    try testing.expectEqual(2, (try ana.send.?(ana.ctx, "s1", prompt, 2, a)).queued);
    // A cancel names the same request and always queues.
    const cancel = "{\"request_id\":\"r1\",\"type\":\"cancel\"}";
    try testing.expectEqual(3, (try ana.send.?(ana.ctx, "s1", cancel, 0, a)).queued);
}

test "an append whose connection resets inside its body lands whole at its retry" {
    keepCancels();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var brain: Brain = undefined;
    try brain.start(memory.store(), &.{}, .{ .brain = false, .cut_bytes = 64 << 10 });
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // More than the socket's buffers hold, so the socket takes a part of the body.
    var row: std.Io.Writer.Allocating = .init(arena.allocator());
    try row.writer.writeAll("{\"text\":\"");
    for (0..1_200_000) |i| try row.writer.print("{d} ", .{i});
    try row.writer.writeAll("\"}");
    try ana.append(ana.ctx, "app/a", 0, &.{ row.written(), "2" });
    try expectRows(&.{ row.written(), "2" }, ana, "app/a");
}

fn add(store: zeptos.Store, scope: []const u8) zeptos.Store.Error!void {
    return store.append(store.ctx, scope, 0, &.{"1"});
}

/// A store that counts what reaches it, and can hold an append until the test lets it go.
const Watched = struct {
    memory: zeptos.store.Memory,
    concurrent: bool = true,
    /// The first append of a row that holds this text stops until `go` is set, before or after
    /// the row lands.
    hold: []const u8 = "",
    hold_before: bool = false,
    /// How many appends each `app/` append waits for, so it ends only beside the others.
    together: u32 = 1,
    held: std.atomic.Value(bool) = .init(false),
    go: std.atomic.Value(bool) = .init(false),
    /// How many lease rows the store refuses first, or reads or leased appends of the scopes with
    /// this prefix.
    refuse: std.atomic.Value(u32) = .init(0),
    refuse_reads: []const u8 = "",
    refuse_writes: []const u8 = "",
    /// The reads of the scopes with the prefix `count_reads`.
    reads: std.atomic.Value(u32) = .init(0),
    count_reads: []const u8 = "app/",
    inside: std.atomic.Value(u32) = .init(0),
    most: std.atomic.Value(u32) = .init(0),

    fn init() Watched {
        return .{ .memory = .init(testing.allocator) };
    }

    fn store(w: *Watched) zeptos.Store {
        return .{
            .ctx = w,
            .concurrent = w.concurrent,
            .append = append,
            .append_fenced = fenced,
            .read = read,
        };
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) zeptos.Store.Error!void {
        const w: *Watched = @ptrCast(@alignCast(ctx.?));
        _ = w.most.fetchMax(w.inside.fetchAdd(1, .acq_rel) + 1, .acq_rel);
        defer _ = w.inside.fetchSub(1, .acq_rel);
        const inner = w.memory.store();
        const leases = std.mem.startsWith(u8, rows[0], "{\"lease\":");
        if (leases and w.refuse_reads.len + w.refuse_writes.len == 0) try w.refused();
        if (w.hold_before) try w.holds(rows);
        try inner.append(inner.ctx, scope, expected, rows);
        if (std.mem.startsWith(u8, scope, "app/"))
            until(&w.most, w.together) catch return error.Unavailable;
        if (!w.hold_before) try w.holds(rows);
    }

    fn refused(w: *Watched) zeptos.Store.Error!void {
        const left = w.refuse.load(.acquire);
        if (left == 0) return;
        w.refuse.store(left - 1, .release);
        return error.Unavailable;
    }

    fn holds(w: *Watched, rows: []const []const u8) zeptos.Store.Error!void {
        if (w.hold.len == 0 or std.mem.indexOf(u8, rows[0], w.hold) == null) return;
        if (w.held.swap(true, .acq_rel)) return;
        for (0..1000) |_| {
            if (w.go.load(.acquire)) return;
            io.sleep(.fromMilliseconds(5), .awake) catch return error.Unavailable;
        }
        return error.Unavailable;
    }

    fn fenced(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
        fence: zeptos.Store.Fence,
    ) zeptos.Store.Error!void {
        const w: *Watched = @ptrCast(@alignCast(ctx.?));
        if (w.refuse_writes.len > 0 and std.mem.startsWith(u8, scope, w.refuse_writes))
            try w.refused();
        if (w.hold_before) try w.holds(rows);
        const inner = w.memory.store();
        return inner.append_fenced.?(inner.ctx, scope, expected, rows, fence);
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: std.mem.Allocator,
    ) zeptos.Store.Error![]const []const u8 {
        const w: *Watched = @ptrCast(@alignCast(ctx.?));
        if (std.mem.startsWith(u8, scope, w.count_reads)) _ = w.reads.fetchAdd(1, .acq_rel);
        if (w.refuse_reads.len > 0 and std.mem.startsWith(u8, scope, w.refuse_reads)) try w.refused();
        const inner = w.memory.store();
        return inner.read(inner.ctx, scope, from, limit, arena);
    }

    /// Waits up to 5 s until `count` reached `least`.
    fn until(count: *const std.atomic.Value(u32), least: u32) !void {
        for (0..1000) |_| {
            if (count.load(.acquire) >= least) return;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.TestTimeout;
    }
};

test "a store server appends to different scopes side by side only in a concurrent store" {
    keepCancels();
    for ([_]bool{ true, false }) |concurrent| {
        var watched: Watched = .init();
        defer watched.memory.deinit();
        watched.concurrent = concurrent;
        watched.together = if (concurrent) 4 else 1;
        var brain: Brain = undefined;
        try brain.start(watched.store(), &.{}, .{ .brain = false });
        defer brain.stop();
        var remote = brain.remote(asUser("ana/viem"));
        defer remote.deinit();
        const ana = remote.store();
        var tasks: [4]std.Io.Future(zeptos.Store.Error!void) = undefined;
        const scopes = [_][]const u8{ "app/a", "app/b", "app/c", "app/d" };
        for (&tasks, scopes) |*task, scope| task.* = try io.concurrent(add, .{ ana, scope });
        for (&tasks) |*task| try task.await(io);
        const most: u32 = if (concurrent) 4 else 1;
        try testing.expectEqual(most, watched.most.load(.acquire));
        for (scopes) |scope| try expectRows(&.{"1"}, ana, scope);
    }
}

test "one prompt sent eight times at once queues once, and the index names each new session once" {
    keepCancels();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var brain: Brain = undefined;
    try brain.start(memory.store(), &.{}, .{ .brain = false });
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    const Sender = struct {
        fn send(store: zeptos.Store, id: []const u8) !u32 {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const prompt = "{\"request_id\":\"r1\",\"text\":\"hi\",\"type\":\"send\"}";
            return switch (try store.send.?(store.ctx, id, prompt, 0, arena.allocator())) {
                .queued => |at| at,
                else => error.TestUnexpectedResult,
            };
        }
    };
    const ids = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" };
    for (ids) |id| {
        var same: [8]std.Io.Future(@typeInfo(@TypeOf(Sender.send)).@"fn".return_type.?) = undefined;
        for (&same) |*task| task.* = try io.concurrent(Sender.send, .{ ana, id });
        for (&same) |*task| try testing.expectEqual(0, try task.await(io));
        const scope = try testing.allocator.print("inbox/{s}", .{id});
        defer testing.allocator.free(scope);
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectEqual(1, (try ana.read(ana.ctx, scope, 0, 100, arena.allocator())).len);
    }

    var others: [32]std.Io.Future(@typeInfo(@TypeOf(Sender.send)).@"fn".return_type.?) = undefined;
    var names: [32][4]u8 = undefined;
    for (&others, &names, 10..) |*task, *name, i| {
        const id = try std.fmt.bufPrint(name, "s{d}", .{i});
        task.* = try io.concurrent(Sender.send, .{ ana, id });
    }
    for (&others) |*task| _ = try task.await(io);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const rows = try ana.read(ana.ctx, "sessions", 0, 256, arena.allocator());
    for (0..32) |i| {
        const start = try arena.allocator().print("{{\"session\":\"s{d}\"", .{10 + i});
        var count: u32 = 0;
        for (rows) |row| count += @intFromBool(std.mem.startsWith(u8, row, start));
        try testing.expectEqual(1, count);
    }
}

test "an append wakes only the streams of its scope" {
    keepCancels();
    var watched: Watched = .init();
    defer watched.memory.deinit();
    var brain: Brain = undefined;
    try brain.start(watched.store(), &.{}, .{ .brain = false });
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    var quiet: [16]Heard = @splat(.{});
    var readers: [16]std.Io.Future(zeptos.Store.Error!void) = undefined;
    var started: u32 = 0;
    defer for (readers[0..started]) |*reader| reader.cancel(io) catch {};
    for (&quiet, &readers) |*heard, *reader| {
        reader.* = try io.concurrent(Heard.follow, .{ heard, ana, "app/quiet", 0 });
        started += 1;
    }
    for (&quiet) |*heard| try heard.until("");
    var loud: Heard = .{};
    var reader = try io.concurrent(Heard.follow, .{ &loud, ana, "app/loud", 0 });
    defer reader.cancel(io) catch {};
    const before = watched.reads.load(.acquire);
    for (0..20) |i| try ana.append(ana.ctx, "app/loud", @intCast(i), &.{"1"});
    try loud.until(&@as([20]u8, @splat('1')));
    // Each quiet stream reads about once a second by itself. Woken by each row, they read 320
    // times.
    try testing.expect(watched.reads.load(.acquire) - before < 200);
}

/// A device's connection, without the client's retries.
const Raw = struct {
    const get = "GET /v1/read?scope=app/a HTTP/1.1\r\nhost: x\r\n" ++
        "authorization: ana/viem\r\n\r\n";

    fn open(b: *const Brain) !std.Io.net.Stream {
        return b.listener.socket.address.connect(dialer.over(io), .{ .mode = .stream });
    }

    /// Sends a request that declares `length` bytes of body.
    fn send(stream: std.Io.net.Stream, line: []const u8, body: []const u8, length: u32) !void {
        var buffer: [256]u8 = undefined;
        var writer = stream.writer(io, &buffer);
        try writer.interface.print("{s} HTTP/1.1\r\nhost: x\r\nauthorization: ana/viem\r\n" ++
            "content-length: {d}\r\n\r\n{s}", .{ line, length, body });
        try writer.interface.flush();
    }

    /// Whether the server answers on `stream`.
    fn answers(stream: std.Io.net.Stream) bool {
        var writer = stream.writer(io, &.{});
        writer.interface.writeAll(get) catch return false;
        var buffer: [512]u8 = undefined;
        var reader = stream.reader(io, &buffer);
        const line = reader.interface.takeDelimiterExclusive('\r') catch return false;
        return std.mem.eql(u8, line, "HTTP/1.1 200 OK");
    }

    /// Waits until the server answers a new connection.
    fn served(b: *const Brain) !void {
        for (0..500) |_| {
            const next = try open(b);
            defer next.close(io);
            if (answers(next)) return;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.TestTimeout;
    }
};

test "a store server closes a connection past its bound, and serves one again once another ends" {
    keepCancels();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var brain: Brain = undefined;
    try brain.start(memory.store(), &.{}, .{ .brain = false, .max_connections = 2 });
    defer brain.stop();
    var streams: [2]std.Io.net.Stream = undefined;
    for (&streams) |*stream| {
        stream.* = try Raw.open(&brain);
        try testing.expect(Raw.answers(stream.*));
    }
    defer streams[1].close(io);
    const third = try Raw.open(&brain);
    try testing.expect(!Raw.answers(third));
    third.close(io);
    streams[0].close(io);
    try Raw.served(&brain);
}

test "a store server outlives a device that goes before the body it declared" {
    keepCancels();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var brain: Brain = undefined;
    try brain.start(memory.store(), &.{}, .{ .brain = false });
    defer brain.stop();
    const topic = try Raw.open(&brain);
    defer topic.close(io);
    // A stream opens without the body it was promised.
    try Raw.send(topic, "GET /v1/channel/app/typing", "", 64);
    try brain.untilStreams(1);
    for ([_][]const u8{
        "GET /v1/read?scope=app/a",
        "GET /v1/nowhere",
        "POST /v1/append",
        "POST /v1/channel/app/typing",
    }) |line| {
        const stream = try Raw.open(&brain);
        try Raw.send(stream, line, "half", 64);
        stream.close(io);
        try brain.untilConnections(1);
    }
    // Half a message is none, so the first one that the topic carries is whole.
    const stream = try Raw.open(&brain);
    defer stream.close(io);
    try Raw.send(stream, "POST /v1/channel/app/typing", "whole", 5);
    var buffer: [1024]u8 = undefined;
    var reader = topic.reader(io, &buffer);
    while (true) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (!std.mem.startsWith(u8, line, "data: ")) continue;
        try testing.expectEqualStrings("data: \"whole\"\n", line);
        break;
    }
}

test "a store server ends a connection that sends no whole request in time" {
    keepCancels();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var brain: Brain = undefined;
    try brain.start(memory.store(), &.{}, .{
        .brain = false,
        .head_ms = 50,
        .max_connections = 1,
    });
    defer brain.stop();
    for ([_][]const u8{
        "",
        "GET /v1/read?scope=app/a HTTP/1.1\r\nhost: x\r\n",
        // An answered request leaves the connection open for another.
        Raw.get,
        "POST /v1/append HTTP/1.1\r\nhost: x\r\nauthorization: ana/viem\r\n" ++
            "content-length: 64\r\n\r\n{\"scope\":",
        // The server reads no body here, and an answer passes over the one that never comes.
        "GET /v1/read?scope=app/a HTTP/1.1\r\nhost: x\r\nauthorization: ana/viem\r\n" ++
            "content-length: 64\r\n\r\n",
    }) |sent| {
        const stream = try Raw.open(&brain);
        defer stream.close(io);
        var writer = stream.writer(io, &.{});
        try writer.interface.writeAll(sent);
        try Raw.served(&brain);
        try brain.untilConnections(0);
    }
}

test "a store server ends a silent connection while its store never answers" {
    keepCancels();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    // The server recalls the sessions of its namespace first, which takes this store 20 s.
    var hung: Hung = .{ .inner = memory.store(), .down = .init(true) };
    var brain: Brain = undefined;
    // Only a server with a provider recalls sessions. No turn starts here.
    const providers = [_]zeptos.providers.Provider{zeptos.providers.anthropic(.{})};
    try brain.start(hung.store(), &providers, .{ .head_ms = 50, .namespaces = &.{"viem"} });
    defer brain.stop();
    const stream = try Raw.open(&brain);
    defer stream.close(io);
    try brain.untilConnections(1);
    try brain.untilConnections(0);
}

test "a store server ends a stream that nobody reads" {
    keepCancels();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var brain: Brain = undefined;
    try brain.start(memory.store(), &.{}, .{ .brain = false, .head_ms = 50 });
    defer brain.stop();
    const long = try testing.allocator.alloc(u8, 512 << 10);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    var streams: [2]std.Io.net.Stream = undefined;
    for (&streams, [_][]const u8{ "GET /v1/follow?scope=app/a", "GET /v1/channel/app/typing" }) |*s, get| {
        s.* = try Raw.open(&brain);
        try Raw.send(s.*, get, "", 0);
    }
    defer for (streams) |s| s.close(io);
    try brain.untilStreams(2);
    {
        var remote = brain.remote(asUser("ana/viem"));
        defer remote.deinit();
        const store = remote.store();
        const channel = remote.channel();
        // More than the sockets hold, so the server's write waits for a reader.
        for (0..48) |i| try store.append(store.ctx, "app/a", @intCast(i), &.{long});
        // An event may take its poll, a ping's wait, and five times `head_ms`, 16.25 s here. A
        // topic drops what a slow stream has not taken, and a socket can take more late, so no
        // count of messages makes a write wait. They go on until the server ends both streams.
        for (0..600) |_| {
            channel.publish(channel.ctx, "app/typing", long);
            if (brain.streams() == 0) break;
            try io.sleep(.fromMilliseconds(100), .awake);
        } else return error.TestTimeout;
    }
    try brain.untilConnections(0);
}

test "a store server keeps an open stream past the time of a request" {
    keepCancels();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var brain: Brain = undefined;
    try brain.start(memory.store(), &.{}, .{ .brain = false, .head_ms = 50 });
    defer brain.stop();
    const follow = try Raw.open(&brain);
    defer follow.close(io);
    var writer = follow.writer(io, &.{});
    try writer.interface.writeAll("GET /v1/follow?scope=app/a HTTP/1.1\r\nhost: x\r\n" ++
        "authorization: ana/viem\r\n\r\n");
    try brain.untilStreams(1);
    // Each round takes a whole term of a head and a body, which the stream outlives.
    for (0..2) |_| {
        const idle = try Raw.open(&brain);
        defer idle.close(io);
        var late = idle.writer(io, &.{});
        try late.interface.writeAll("POST /v1/append HTTP/1.1\r\nhost: x\r\n" ++
            "authorization: ana/viem\r\ncontent-length: 64\r\n\r\n{");
        var answer: [64]u8 = undefined;
        var end = idle.reader(io, &answer);
        try testing.expectError(error.EndOfStream, end.interface.takeByte());
    }
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const store = remote.store();
    try store.append(store.ctx, "app/a", 0, &.{"\"late\""});
    var buffer: [1024]u8 = undefined;
    var reader = follow.reader(io, &buffer);
    while (true) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (std.mem.indexOf(u8, line, "late") != null) break;
    }
}

test "a device whose idle connections the server closed is served at its next call" {
    keepCancels();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    // Holds each call until eight run, so each takes a connection.
    const Eight = struct {
        var arrived: std.atomic.Value(u32) = .init(0);

        fn admit(
            ctx: ?*anyopaque,
            headers: []const std.http.Header,
            touched: zeptos.server.Touched,
            arena: std.mem.Allocator,
        ) zeptos.server.Grant {
            _ = arrived.fetchAdd(1, .acq_rel);
            for (0..1000) |_| {
                if (arrived.load(.acquire) >= 8) break;
                io.sleep(.fromMilliseconds(10), .awake) catch break;
            }
            return Brain.admit(ctx, headers, touched, arena);
        }
    };
    var brain: Brain = undefined;
    try brain.start(memory.store(), &.{}, .{
        .authorize = .{ .call = Eight.admit },
        .brain = false,
        .head_ms = 200,
    });
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const store = remote.store();
    const Reads = struct {
        fn one(s: zeptos.Store) void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            _ = s.read(s.ctx, "app/a", 0, 1, arena.allocator()) catch return;
        }
    };
    var group: std.Io.Group = .init;
    for (0..8) |_| try group.concurrent(io, Reads.one, .{store});
    try group.await(io);
    try testing.expectEqual(8, remote.http.connection_pool.free_len);
    try brain.untilConnections(0);
    try store.append(store.ctx, "app/a", 0, &.{"1"});
}

test "a prompt that lands right after the fallback brain released its lease still runs" {
    keepCancels();
    try promptAtRelease(.{ .before = false });
}

test "a prompt that lands right before the fallback brain releases its lease still runs" {
    keepCancels();
    try promptAtRelease(.{ .before = true });
}

/// The release stops before or after its row lands, and goes on once the next prompt landed.
fn promptAtRelease(release: struct { before: bool }) !void {
    var mock: Mock = try .start("anthropic/two-turns.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var watched: Watched = .init();
    defer watched.memory.deinit();
    watched.hold_before = release.before;
    watched.hold = "\"until\":0";
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "sk-replay", .base_url = mock.url() }),
    };
    var brain: Brain = undefined;
    try brain.start(watched.store(), &providers, .{});
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try ana.send.?(
        ana.ctx,
        "s1",
        "{\"request_id\":\"r1\",\"text\":\"hi\",\"type\":\"send\"}",
        0,
        a,
    );
    for (0..1000) |_| {
        if (watched.held.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.TestTimeout;
    _ = try ana.send.?(
        ana.ctx,
        "s1",
        "{\"request_id\":\"r2\",\"text\":\"again\",\"type\":\"send\"}",
        0,
        a,
    );
    watched.go.store(true, .release);
    // Without the wake, the turn waits for the lease's deadline, 30 s on.
    for (0..1000) |_| {
        const page = try ana.history(a, .{ .session_id = "s1" });
        const last = page.events[page.events.len - 1];
        if (last.payload == .run_completed and std.mem.eql(u8, last.request_id, "r2")) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestTimeout;
}

test "a server's brain starts again after the store refused its lease" {
    keepCancels();
    try promptRuns(.{ .refuse = 2 });
}

test "a server runs a prompt that landed under a lease it never heard" {
    keepCancels();
    try promptRuns(.{ .held_ms = 1500 });
}

test "a server recalls its namespaces after the store refused the first read" {
    keepCancels();
    try promptRuns(.{ .refuse = 2, .recalled = true });
}

test "a server runs on an open turn after another process failed to open its session" {
    keepCancels();
    try promptRuns(.{ .left = true, .recalled = true });
}

/// A prompt runs with no device and no second message to ask for a brain.
fn promptRuns(o: struct {
    /// How many of the brain's calls the store refuses.
    refuse: u32 = 0,
    /// Another holder took the lease for this long, and is gone.
    held_ms: u64 = 0,
    /// The prompt stood before the server started.
    recalled: bool = false,
    /// A session left the prompt's turn open, and the next one could not read the log.
    left: bool = false,
}) !void {
    var mock: Mock = try .start("anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var watched: Watched = .init();
    defer watched.memory.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inner = watched.memory.store();
    const prompt = "{\"request_id\":\"r1\",\"text\":\"ping\",\"type\":\"send\"}";
    if (o.held_ms > 0) {
        const now: u64 = @intCast(std.Io.Clock.real.now(io).toMilliseconds());
        const row = try a.print("{{\"lease\":\"gone\",\"until\":{d},\"open\":[]}}", .{
            now + o.held_ms,
        });
        try inner.append(inner.ctx, "inbox/viem/s1", 0, &.{row});
    }
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "sk-test", .base_url = mock.url() }),
    };
    if (o.recalled) try inner.append(inner.ctx, "sessions/viem", 0, &.{"{\"session\":\"s1\"}"});
    if (o.left) {
        watched.refuse_reads = "log/";
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &providers,
            .defaults = &.{},
            .store = watched.store(),
        });
        defer client.deinit();
        const session = try client.session(.{ .id = "viem/s1" });
        _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
        session.deinit();
        watched.refuse.store(1, .release);
        try testing.expectError(error.StoreUnavailable, client.session(.{ .id = "viem/s1" }));
    } else if (o.recalled) {
        const row = try a.print("{{\"msg\":{s}}}", .{prompt});
        try inner.append(inner.ctx, "inbox/viem/s1", 0, &.{row});
    }
    watched.refuse.store(o.refuse, .release);
    watched.refuse_reads = if (o.recalled) "sessions/" else "";
    var brain: Brain = undefined;
    const namespaces: []const ?[]const u8 = if (o.recalled) &.{"viem"} else &.{};
    try brain.start(watched.store(), &providers, .{ .namespaces = namespaces });
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    if (!o.recalled) _ = try ana.send.?(ana.ctx, "s1", prompt, 0, a);
    for (0..1000) |_| {
        const rows = try inner.read(inner.ctx, "log/viem/s1", 0, 100, a);
        if (rows.len > 0 and
            std.mem.indexOf(u8, rows[rows.len - 1], "\"run.completed\"") != null) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestTimeout;
    try testing.expectEqual(0, watched.refuse.load(.acquire));
}

/// Collects the rows of a followed scope.
const Heard = struct {
    mutex: std.Io.Mutex = .init,
    stood: bool = false,
    text: [64]u8 = undefined,
    len: u32 = 0,

    fn follow(
        h: *Heard,
        store: zeptos.Store,
        scope: []const u8,
        from: u32,
    ) zeptos.Store.Error!void {
        return store.follow.?(store.ctx, scope, from, .{ .ctx = h, .heard = heard });
    }

    fn heard(ctx: ?*anyopaque, rows: []const []const u8, _: u32) void {
        const h: *Heard = @ptrCast(@alignCast(ctx.?));
        h.mutex.lockUncancelable(io);
        defer h.mutex.unlock(io);
        h.stood = true;
        for (rows) |row| {
            @memcpy(h.text[h.len..][0..row.len], row);
            h.len += @intCast(row.len);
        }
    }

    fn until(h: *Heard, text: []const u8) !void {
        for (0..500) |_| {
            h.mutex.lockUncancelable(io);
            const done = h.stood and std.mem.eql(u8, h.text[0..h.len], text);
            h.mutex.unlock(io);
            if (done) return;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.TestTimeout;
    }
};

test "a stream delivers a scope's rows as they land until the app closes the caller" {
    keepCancels();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var brain: Brain = undefined;
    try brain.start(memory.store(), &.{}, .{});
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    try ana.append(ana.ctx, "app/a", 0, &.{ "1", "2" });
    var heard: Heard = .{};
    var reader = try io.concurrent(Heard.follow, .{ &heard, ana, "app/a", 1 });
    defer reader.cancel(io) catch {};
    try heard.until("2");
    brain.server.close(.{ .caller = "ben" });
    brain.server.close(.{ .caller = "ana", .name = "app/b" });
    try ana.append(ana.ctx, "app/a", 2, &.{"3"});
    try heard.until("23");
    brain.server.close(.{ .caller = "ana" });
    try reader.await(io);
    try testing.expectEqualStrings("23", heard.text[0..heard.len]);
}

test "close with a session and a name ends the streams of either" {
    keepCancels();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var brain: Brain = undefined;
    try brain.start(memory.store(), &.{}, .{ .brain = false });
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    const scopes = [_][]const u8{ "log/s1", "log/s2", "app/a", "app/b" };
    var heard: [scopes.len]Heard = @splat(.{});
    var readers: [scopes.len]std.Io.Future(zeptos.Store.Error!void) = undefined;
    var started: u32 = 0;
    defer for (readers[0..started]) |*reader| reader.cancel(io) catch {};
    for (scopes, &heard, &readers) |scope, *h, *reader| {
        reader.* = try io.concurrent(Heard.follow, .{ h, ana, scope, 0 });
        started += 1;
    }
    for (&heard) |*h| try h.until("");
    brain.server.close(.{ .caller = "ana", .session = "s1", .name = "app/a" });
    // Only the two streams it left hear the next row.
    const inner = memory.store();
    for ([_][]const u8{ "log/viem/s1", "app/viem/a", "log/viem/s2", "app/viem/b" }) |scope|
        try inner.append(inner.ctx, scope, 0, &.{"1"});
    try heard[1].until("1");
    try heard[3].until("1");
    brain.server.close(.{ .caller = "ana" });
    for (&readers) |*reader| try reader.await(io);
    try testing.expectEqualStrings("", heard[0].text[0..heard[0].len]);
    try testing.expectEqualStrings("", heard[2].text[0..heard[2].len]);
}

/// Counts the short messages of a topic and keeps the first and the last. It reads none before
/// `go`.
const Backlog = struct {
    go: std.atomic.Value(bool) = .init(false),
    stopped: std.atomic.Value(bool) = .init(false),
    first: u32 = 0,
    count: std.atomic.Value(u32) = .init(0),

    fn subscribe(b: *Backlog, channel: zeptos.Channel) void {
        channel.subscribe(channel.ctx, "app/typing", .{ .ctx = b, .heard = heard }) catch {};
    }

    fn heard(ctx: ?*anyopaque, data: []const u8) void {
        const b: *Backlog = @ptrCast(@alignCast(ctx.?));
        if (!b.stopped.swap(true, .acq_rel)) for (0..12_000) |_| {
            if (b.go.load(.acquire)) break;
            io.sleep(.fromMilliseconds(5), .awake) catch break;
        };
        const number = std.fmt.parseInt(u32, data, 10) catch return;
        if (b.count.load(.acquire) == 0) b.first = number;
        // Each message that waited arrives once, in order.
        if (number == b.first + b.count.load(.acquire)) _ = b.count.fetchAdd(1, .acq_rel);
    }
};

test "a topic keeps the last 1,024 messages for a reader that fell behind" {
    keepCancels();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var brain: Brain = undefined;
    try brain.start(memory.store(), &.{}, .{ .brain = false });
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const channel = remote.channel();
    var backlog: Backlog = .{};
    var reader = try io.concurrent(Backlog.subscribe, .{ &backlog, channel });
    defer reader.cancel(io);
    try brain.untilStreams(1);
    // The reader stops at the first, and the others fill the sockets, so the server's writes wait.
    const long = try testing.allocator.alloc(u8, 512 << 10);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    for (0..400) |_| {
        channel.publish(channel.ctx, "app/typing", long);
        if (!try brain.drains()) break;
    } else return error.TestTimeout;
    for (0..1100) |i| {
        var buffer: [8]u8 = undefined;
        const number = try std.fmt.bufPrint(&buffer, "{d}", .{i});
        channel.publish(channel.ctx, "app/typing", number);
    }
    backlog.go.store(true, .release);
    try Watched.until(&backlog.count, 1024);
    try testing.expectEqual(1100 - 1024, backlog.first);
}

/// Joins the texts of a live topic's messages, as a device does that has none of them yet.
const LiveText = struct {
    channel: zeptos.Channel,
    mutex: std.Io.Mutex = .init,
    text: [64]u8 = undefined,
    len: u32 = 0,

    fn subscribe(t: *LiveText) void {
        t.channel.subscribe(t.channel.ctx, "sessions/s1/live", .{ .ctx = t, .heard = heard }) catch {};
    }

    fn heard(ctx: ?*anyopaque, data: []const u8) void {
        const t: *LiveText = @ptrCast(@alignCast(ctx.?));
        const Delta = struct {
            at: u32,
            event: struct { payload: struct { text: []const u8 } },
        };
        const parsed = std.json.parseFromSlice(
            struct { deltas: []const Delta },
            testing.allocator,
            data,
            .{ .ignore_unknown_fields = true },
        ) catch return;
        defer parsed.deinit();
        t.mutex.lockUncancelable(io);
        defer t.mutex.unlock(io);
        for (parsed.value.deltas) |delta| {
            // A gap or a repeat.
            if (delta.at != t.len) continue;
            const text = delta.event.payload.text;
            @memcpy(t.text[t.len..][0..text.len], text);
            t.len += @intCast(text.len);
        }
    }

    fn until(t: *LiveText, text: []const u8) !void {
        for (0..500) |_| {
            t.mutex.lockUncancelable(io);
            const done = std.mem.eql(u8, text, t.text[0..t.len]);
            t.mutex.unlock(io);
            if (done) return;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.TestTimeout;
    }
};

test "a device that subscribes in the middle of a reply gets its text from the start" {
    keepCancels();
    // The model sends "Hello" and part of the next delta, then nothing more.
    var mock: Mock = try .start("anthropic/stall.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "test", .base_url = mock.url() }),
    };
    var brain: Brain = undefined;
    try brain.start(memory.store(), &providers, .{});
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    var first: LiveText = .{ .channel = remote.channel() };
    var reader = try io.concurrent(LiveText.subscribe, .{&first});
    defer reader.cancel(io);
    try brain.untilStreams(1);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const prompt = "{\"request_id\":\"r1\",\"text\":\"ping\",\"type\":\"send\"}";
    _ = try ana.send.?(ana.ctx, "s1", prompt, 0, arena.allocator());
    try first.until("Hello");
    var second: LiveText = .{ .channel = remote.channel() };
    var late = try io.concurrent(LiveText.subscribe, .{&second});
    defer late.cancel(io);
    try second.until("Hello");
}

/// Looks a grant up and answers late, so the app may revoke it in between.
const Gate = struct {
    revoked: std.atomic.Value(bool) = .init(false),
    asked: std.atomic.Value(u32) = .init(0),
    go: std.atomic.Value(bool) = .init(false),

    fn authorize(
        ctx: ?*anyopaque,
        headers: []const std.http.Header,
        touched: zeptos.server.Touched,
        arena: std.mem.Allocator,
    ) zeptos.server.Grant {
        const g: *Gate = @ptrCast(@alignCast(ctx.?));
        if (g.revoked.load(.acquire)) return .forbidden;
        _ = g.asked.fetchAdd(1, .acq_rel);
        for (0..1000) |_| {
            if (g.go.load(.acquire)) break;
            io.sleep(.fromMilliseconds(5), .awake) catch break;
        }
        return Brain.admit(null, headers, touched, arena);
    }
};

test "a stream that opens while the app closes its caller asks for the grant again" {
    keepCancels();
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    var gate: Gate = .{};
    var brain: Brain = undefined;
    try brain.start(memory.store(), &.{}, .{
        .authorize = .{ .ctx = &gate, .call = Gate.authorize },
    });
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    var heard: Heard = .{};
    var reader = try io.concurrent(Heard.follow, .{ &heard, ana, "app/a", 0 });
    defer reader.cancel(io) catch {};
    try Watched.until(&gate.asked, 1);
    gate.revoked.store(true, .release);
    brain.server.close(.{ .caller = "ana" });
    gate.go.store(true, .release);
    // The row lands after the app revoked the caller, so the stream must not carry it.
    const inner = memory.store();
    try inner.append(inner.ctx, "app/viem/a", 0, &.{"1"});
    try testing.expectError(error.Unavailable, reader.await(io));
    try testing.expect(!heard.stood);
}

test "a store server's fallback brain runs an input that no device runs, and frees the session" {
    keepCancels();
    var mock: Mock = try .start("anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "fixture", .base_url = mock.url() }),
    };
    var brain: Brain = undefined;
    try brain.start(memory.store(), &providers, .{});
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prompt = "{\"request_id\":\"r1\",\"text\":\"ping\",\"type\":\"send\"}";
    _ = try ana.send.?(ana.ctx, "s1", prompt, 0, a);
    var released = false;
    for (0..1000) |_| {
        const rows = try ana.read(ana.ctx, "inbox/s1", 0, 100, a);
        released = std.mem.indexOf(u8, rows[rows.len - 1], "\"until\":0") != null;
        if (released) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expect(released);
    const page = try ana.history(a, .{ .session_id = "s1" });
    const said = page.events[page.events.len - 2].payload.assistant_message;
    try testing.expectEqualStrings("Hello from zeptos.", said.text);
    try testing.expect(page.events[page.events.len - 1].payload == .run_completed);
    // The index names the session for every device.
    const sessions = try ana.read(ana.ctx, "sessions", 0, 10, a);
    try testing.expectEqual(1, sessions.len);
    try testing.expect(std.mem.startsWith(u8, sessions[0], "{\"session\":\"s1\""));
}

test "a store server's brain calls the model before the store took the prompt's events" {
    keepCancels();
    try callsEarly(null);
    var hook: Answering(.prompt_submit) = .{ .answer = .{ .context = "The goal is green." } };
    try callsEarly(&hook);
    try testing.expectEqual(1, hook.asked);
}

/// Sends a prompt whose events the store holds back until the model has the call. `hook` answers
/// for the prompt first, and its context is in that call.
fn callsEarly(hook: ?*Answering(.prompt_submit)) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var mock: Mock = try .start(
        "anthropic/hello.json",
        try tmp.dir.realPathFileAlloc(io, ".", a),
    );
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var watched: Watched = .init();
    defer watched.memory.deinit();
    watched.hold_before = true;
    watched.hold = "\"type\":\"input.accepted\"";
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "test", .base_url = mock.url() }),
    };
    var brain: Brain = undefined;
    try brain.start(watched.store(), &providers, .{});
    defer brain.stop();
    if (hook) |h| try brain.client.on(.prompt_submit, h.listener());
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    const prompt = "{\"request_id\":\"r1\",\"text\":\"ping\",\"type\":\"send\"}";
    _ = try ana.send.?(ana.ctx, "s1", prompt, 0, a);
    for (0..600) |_| {
        const called = if (tmp.dir.access(io, "req-0.json", .{})) true else |_| false;
        if (called and watched.held.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.TestTimeout;
    const inner = watched.memory.store();
    try testing.expectEqual(0, (try inner.read(inner.ctx, "log/viem/s1", 0, 1, a)).len);
    try testing.expectEqual(0, (try inner.read(inner.ctx, "journal/viem/s1", 0, 1, a)).len);
    watched.go.store(true, .release);
    try untilRow(inner, "log/viem/s1", "run.completed");
    const request = try tmp.dir.readFileAlloc(io, "req-0.json", a, .unlimited);
    const told = std.mem.indexOf(u8, request, "The goal is green.") != null;
    try testing.expectEqual(hook != null, told);
}

test "a hook answers for a prompt sent during a turn once the store holds the round's results" {
    keepCancels();
    var mock: Mock = try .startIn("script", "zeptos/bash-echo.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const inner = memory.store();
    var hook: Records = .{ .store = inner };
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "test", .base_url = mock.url() }),
    };
    var brain: Brain = undefined;
    try brain.start(inner, &providers, .{});
    defer brain.stop();
    try brain.client.on(.prompt_submit, .{ .ctx = &hook, .run = Records.run });
    // Both wait in the inbox before a brain reads it, so the second joins the first's turn.
    try inner.append(inner.ctx, "inbox/viem/s1", 0, &.{
        "{\"msg\":{\"request_id\":\"r1\",\"text\":\"say hi\",\"type\":\"send\"}}",
        "{\"msg\":{\"request_id\":\"r2\",\"text\":\"also this\",\"type\":\"send\",\"steer\":true}}",
    });
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    ana.wake.?(ana.ctx, "s1");
    try untilRow(inner, "log/viem/s1", "run.completed");
    try testing.expectEqual(2, hook.asked);
    try testing.expect(hook.held);
}

/// A listener that looks in the journal for the result of a tool call when a turn takes a steer.
const Records = struct {
    store: zeptos.Store,
    asked: u32 = 0,
    held: bool = false,

    fn run(
        ctx: ?*anyopaque,
        input: zeptos.hooks.PromptSubmit,
    ) anyerror!zeptos.hooks.PromptAnswer { // tidy: vtable
        const self: *Records = @ptrCast(@alignCast(ctx.?));
        self.asked += 1;
        if (!std.mem.eql(u8, input.prompt, "also this")) return .{};
        const rows = try self.store.read(self.store.ctx, "journal/viem/s1", 0, 100, input.arena);
        const decoder = std.base64.standard.Decoder;
        for (rows) |row| {
            const record = try input.arena.alloc(u8, try decoder.calcSizeForSlice(row));
            try decoder.decode(record, row);
            // The result of an external tool call (`encodeRecord` in `src/engine.zig`).
            if (record[12] == 1 and record[13] == 1) self.held = true;
        }
        return .{};
    }
};

test "a store server reads a held session's inbox once for a prompt, however long it is" {
    keepCancels();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var watched: Watched = .init();
    defer watched.memory.deinit();
    watched.count_reads = "inbox/";
    const providers = [_]zeptos.providers.Provider{zeptos.providers.anthropic(.{ .api_key = "test" })};
    var brain: Brain = undefined;
    try brain.start(watched.store(), &providers, .{});
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    // A device holds the lease, so no brain reads the inbox.
    const now: u64 = @intCast(std.Io.Clock.real.now(io).toMilliseconds());
    const lease = try a.print("{{\"lease\":\"phone\",\"until\":{d},\"open\":[]}}", .{now + 60_000});
    var rows: [700][]const u8 = @splat(lease);
    try ana.append(ana.ctx, "inbox/s1", 0, &rows);
    const before = watched.reads.load(.acquire);
    const prompt = "{\"request_id\":\"r1\",\"text\":\"ping\",\"type\":\"send\"}";
    _ = try ana.send.?(ana.ctx, "s1", prompt, rows.len + 1, a);
    try testing.expectEqual(1, watched.reads.load(.acquire) - before);
    const inner = watched.memory.store();
    const sent = try inner.read(inner.ctx, "inbox/viem/s1", rows.len, 10, a);
    try testing.expectEqual(1, sent.len);
    try testing.expect(std.mem.startsWith(u8, sent[0], "{\"msg\":"));
}

/// A program with a client for each project and a route of its own, which mounts a `Server`.
const Program = struct {
    server: zeptos.Server,
    providers: [2][1]zeptos.providers.Provider,
    projects: [2]zeptos.Client,
    listener: std.Io.net.Server,
    connections: std.Io.Group = .init,
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",
    /// Whether `locked` may run.
    unlocked: std.atomic.Value(bool) = .init(false),
    asked: std.atomic.Value(u32) = .init(0),
    stored: std.atomic.Value(u32) = .init(0),
    closed: std.atomic.Value(u32) = .init(0),

    fn start(p: *Program, base: *const zeptos.Client, urls: [2][]const u8) !void {
        p.* = .{
            .server = undefined,
            .providers = undefined,
            .projects = undefined,
            .listener = undefined,
        };
        for (&p.providers, &p.projects, urls) |*provider, *project, url| {
            provider.* = .{zeptos.providers.anthropic(.{ .api_key = "test", .base_url = url })};
            project.* = try .init(testing.allocator, io, .{ .providers = provider, .defaults = &.{} });
        }
        p.server = try .init(base, .{
            .authorize = .{ .call = admit },
            .host = .{ .ctx = p, .open = open, .event = event, .close = close },
            .idle_ms = 0,
            .path = "/sync",
        });
        const any: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        p.listener = try any.listen(io, .{ .reuse_address = true });
        p.url = try std.fmt.bufPrint(&p.url_buffer, "http://127.0.0.1:{d}", .{
            p.listener.socket.address.getPort(),
        });
        try p.server.start();
        try p.connections.concurrent(io, accept, .{p});
    }

    fn stop(p: *Program) void {
        p.server.stop();
        p.connections.cancel(io);
        p.listener.deinit(io);
        p.server.deinit();
        for (&p.projects) |*project| project.deinit();
    }

    fn accept(p: *Program) std.Io.Cancelable!void {
        while (true) {
            const stream = p.listener.accept(io) catch return;
            p.connections.concurrent(io, connection, .{ p, stream }) catch stream.close(io);
        }
    }

    fn connection(p: *Program, stream: std.Io.net.Stream) std.Io.Cancelable!void {
        defer stream.close(io);
        var in: [4096]u8 = undefined;
        var out: [4096]u8 = undefined;
        var reader = stream.reader(io, &in);
        var writer = stream.writer(io, &out);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        while (true) {
            var request = server.receiveHead() catch return;
            if (std.mem.eql(u8, request.head.target, "/projects"))
                request.respond("[1,2]", .{}) catch return
            else if (!(p.server.handle(stream, &request) catch return)) return;
        }
    }

    fn admit(
        _: ?*anyopaque,
        headers: []const std.http.Header,
        touched: zeptos.server.Touched,
        _: std.mem.Allocator,
    ) zeptos.server.Grant {
        if (std.mem.eql(u8, touched.session, "secret")) return .not_found;
        for (headers) |header| if (std.mem.eql(u8, header.name, "authorization"))
            return .{ .allowed = .{ .caller = "phone", .author = header.value } };
        return .unauthorized;
    }

    fn open(
        ctx: ?*anyopaque,
        run: zeptos.server.Run,
        _: std.mem.Allocator,
    ) ?zeptos.server.Host.Opened {
        const p: *Program = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(run.namespace == null);
        const locked = std.mem.eql(u8, run.session_id, "locked");
        if (locked) _ = p.asked.fetchAdd(1, .acq_rel);
        if (locked and !p.unlocked.load(.acquire)) return null;
        return .{ .client = &p.projects[@intFromBool(locked)] };
    }

    fn event(
        ctx: ?*anyopaque,
        _: zeptos.server.Run,
        session: *zeptos.Session,
        e: zeptos.Event,
    ) void {
        const p: *Program = @ptrCast(@alignCast(ctx.?));
        if (!e.live) _ = p.stored.fetchAdd(1, .acq_rel);
        // As a program that ends a turn on a question.
        if (e.payload == .run_started and std.mem.eql(u8, e.request_id, "cut"))
            _ = session.cancel(.{ .request_id = e.request_id }) catch unreachable;
    }

    fn close(ctx: ?*anyopaque, _: zeptos.server.Run) void {
        const p: *Program = @ptrCast(@alignCast(ctx.?));
        _ = p.closed.fetchAdd(1, .acq_rel);
    }
};

/// Sends a prompt to the server, and waits until the store holds the end of its turn, `end`.
fn turnOf(store: zeptos.Store, inner: zeptos.Store, o: struct {
    session: []const u8,
    request: []const u8,
    end: []const u8,
}) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try store.send.?(store.ctx, o.session, try a.print(
        "{{\"meta\":{{\"by\":\"eve\",\"n\":1}},\"request_id\":\"{s}\",\"text\":\"ping\",\"type\":\"send\"}}",
        .{o.request},
    ), 0, a);
    try untilRow(inner, try a.print("log/{s}", .{o.session}), o.end);
}

fn untilRow(store: zeptos.Store, scope: []const u8, end: []const u8) !void {
    for (0..1000) |_| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const rows = try store.read(store.ctx, scope, 0, 100, arena.allocator());
        if (rows.len > 0 and std.mem.indexOf(u8, rows[rows.len - 1], end) != null) return;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.TestTimeout;
}

test "a program mounts a store server, whose sessions run on the client that its host names" {
    keepCancels();
    // The call of the turn that its host cuts may leave before the cut.
    var one: Mock = try .start("anthropic/two-turns.json", null);
    defer one.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var two: Mock = try .start("anthropic/hello.json", null);
    defer two.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const inner = memory.store();
    // It runs no session itself.
    var base: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{},
        .defaults = &.{},
        .store = inner,
    });
    defer base.deinit();
    var program: Program = undefined;
    try program.start(&base, .{ one.url(), two.url() });
    defer program.stop();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var http: std.http.Client = .{ .allocator = testing.allocator, .io = io };
    defer http.deinit();
    var body: std.Io.Writer.Allocating = .init(testing.allocator);
    defer body.deinit();
    _ = try http.fetch(.{
        .location = .{ .url = try a.print("{s}/projects", .{program.url}) },
        .response_writer = &body.writer,
    });
    try testing.expectEqualStrings("[1,2]", body.written());

    var remote: zeptos.Remote = .init(testing.allocator, io, .{
        .url = try a.print("{s}/sync", .{program.url}),
        .headers = asUser("ana"),
    });
    defer remote.deinit();
    const phone = remote.store();
    try turnOf(phone, inner, .{ .session = "s1", .request = "r1", .end = "\"run.completed\"" });
    // The server wrote who sent the prompt, and kept the rest of the device's data.
    const rows = try inner.read(inner.ctx, "log/s1", 0, 100, a);
    const accepted = try std.json.parseFromSliceLeaky(std.json.Value, a, rows[0], .{});
    const meta = accepted.object.get("payload").?.object.get("meta").?.object;
    try testing.expectEqualStrings("ana", meta.get("by").?.string);
    try testing.expectEqual(1, meta.get("n").?.integer);
    try testing.expectEqual(2, meta.count());
    try Watched.until(&program.closed, 1);
    try testing.expectEqual(rows.len, program.stored.load(.acquire));
    try turnOf(phone, inner, .{ .session = "s1", .request = "cut", .end = "\"run.failed\"" });

    // The host has no key for this one yet. The prompt waits, and no timer asks again.
    const prompt = "{\"request_id\":\"r2\",\"text\":\"ping\",\"type\":\"send\"}";
    _ = try phone.send.?(phone.ctx, "locked", prompt, 0, a);
    try Watched.until(&program.asked, 1);
    // Longer than the 2 s after which a failed session is tried again.
    try io.sleep(.fromMilliseconds(2500), .awake);
    try testing.expectEqual(1, program.asked.load(.acquire));
    try testing.expectEqual(0, (try inner.read(inner.ctx, "log/locked", 0, 1, a)).len);
    program.unlocked.store(true, .release);
    program.server.run(.{ .session_id = "locked" });
    try untilRow(inner, "log/locked", "\"run.completed\"");

    const hidden = try phone.send.?(phone.ctx, "secret", prompt, 0, a);
    try testing.expectEqualStrings("not-found", hidden.refused);
}

test "a server's host reads an agent's close from the session's tree" {
    keepCancels();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var mock: Mock = try .startIn("script", "zeptos/agents-subtree.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "test", .base_url = mock.url() }),
    };
    const Tree = struct {
        closed: std.atomic.Value(u32) = .init(0),
        /// The events of agents.
        heard: std.atomic.Value(u32) = .init(0),

        fn open(
            _: ?*anyopaque,
            _: zeptos.server.Run,
            _: std.mem.Allocator,
        ) ?zeptos.server.Host.Opened {
            return .{ .options = .{
                .max_depth = 2,
                .model = "custom-claude",
                .orchestration = .direct,
            } };
        }

        fn rest(ctx: ?*anyopaque, _: zeptos.server.Run, session: *zeptos.Session) void {
            const t: *@This() = @ptrCast(@alignCast(ctx.?));
            var tree = session.tree(testing.allocator) catch return;
            defer tree.deinit();
            if (tree.nodes.len > 1 and tree.nodes[1].status == .closed) t.closed.store(1, .release);
        }

        fn event(
            ctx: ?*anyopaque,
            _: zeptos.server.Run,
            _: *zeptos.Session,
            e: zeptos.Event,
        ) void {
            const t: *@This() = @ptrCast(@alignCast(ctx.?));
            if (e.agent != 0) _ = t.heard.fetchAdd(1, .acq_rel);
        }
    };
    var tree: Tree = .{};
    var brain: Brain = undefined;
    try brain.start(memory.store(), &providers, .{
        .host = .{ .ctx = &tree, .open = Tree.open, .event = Tree.event, .rest = Tree.rest },
        .plugins = &.{zeptos.plugins.workspace(.{ .root = root })},
    });
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const inner = memory.store();
    const ana = remote.store();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const prompt = "{\"request_id\":\"r1\",\"text\":\"ping\",\"type\":\"send\"}";
    _ = try ana.send.?(ana.ctx, "sdk-host-tree", prompt, 0, arena.allocator());
    try untilRow(inner, "log/viem/sdk-host-tree", "\"run.completed\"");
    try Watched.until(&tree.closed, 1);
    try testing.expect(tree.heard.load(.acquire) > 0);
}

test "a server's host reads the session during a model call that says nothing" {
    keepCancels();
    var mock: Mock = try .start("anthropic/stall.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "test", .base_url = mock.url() }),
    };
    const Reads = struct {
        running: std.atomic.Value(u32) = .init(0),

        fn open(
            _: ?*anyopaque,
            _: zeptos.server.Run,
            _: std.mem.Allocator,
        ) ?zeptos.server.Host.Opened {
            return .{};
        }

        fn rest(ctx: ?*anyopaque, _: zeptos.server.Run, session: *zeptos.Session) void {
            const r: *@This() = @ptrCast(@alignCast(ctx.?));
            const request = session.get("r1") orelse return;
            if (request.status == .running) _ = r.running.fetchAdd(1, .acq_rel);
        }
    };
    var reads: Reads = .{};
    var brain: Brain = undefined;
    try brain.start(memory.store(), &providers, .{
        .host = .{ .ctx = &reads, .open = Reads.open, .rest = Reads.rest },
    });
    defer brain.stop();
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const prompt = "{\"request_id\":\"r1\",\"text\":\"ping\",\"type\":\"send\"}";
    _ = try ana.send.?(ana.ctx, "s1", prompt, 0, arena.allocator());
    try Watched.until(&reads.running, 3);
}

/// Forwards TCP to a server until the test cuts the network.
const Wire = struct {
    listener: std.Io.net.Server,
    upstream: std.Io.net.IpAddress,
    down: bool = false,
    /// Guards `down` and `pumps`, since a group takes no task while it is canceled.
    mutex: std.Io.Mutex = .init,
    pumps: std.Io.Group = .init,
    task: std.Io.Future(void) = undefined,
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    fn start(w: *Wire, brain: *const Brain) !void {
        const any: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        w.* = .{
            .listener = try any.listen(io, .{ .reuse_address = true }),
            .upstream = .{ .ip4 = .loopback(brain.listener.socket.address.getPort()) },
        };
        const port = w.listener.socket.address.getPort();
        w.url = try std.fmt.bufPrint(&w.url_buffer, "http://127.0.0.1:{d}", .{port});
        w.task = try io.concurrent(accept, .{w});
    }

    fn stop(w: *Wire) void {
        w.task.cancel(io);
        w.pumps.cancel(io);
        w.listener.deinit(io);
    }

    /// Ends every connection, and with `down` refuses new ones.
    fn cut(w: *Wire, down: bool) void {
        w.mutex.lockUncancelable(io);
        defer w.mutex.unlock(io);
        w.down = down;
        w.pumps.cancel(io);
    }

    fn accept(w: *Wire) void {
        while (true) {
            const near = w.listener.accept(io) catch return;
            w.mutex.lockUncancelable(io);
            defer w.mutex.unlock(io);
            if (w.down) {
                near.close(io);
                continue;
            }
            w.pumps.concurrent(io, forward, .{ w, near }) catch near.close(io);
        }
    }

    fn forward(w: *Wire, near: std.Io.net.Stream) std.Io.Cancelable!void {
        defer near.close(io);
        const far = w.upstream.connect(dialer.over(io), .{ .mode = .stream }) catch return;
        defer far.close(io);
        var back = io.concurrent(pump, .{ far, near }) catch return;
        defer back.cancel(io);
        pump(near, far);
    }

    fn pump(from: std.Io.net.Stream, to: std.Io.net.Stream) void {
        var in: [4096]u8 = undefined;
        var reader = from.reader(io, &in);
        var writer = to.writer(io, &.{});
        while (true) {
            reader.interface.fillMore() catch break;
            const bytes = reader.interface.buffered();
            writer.interface.writeAll(bytes) catch break;
            reader.interface.tossBuffered();
        }
        to.shutdown(io, .send) catch {};
        from.shutdown(io, .recv) catch {};
    }
};

/// A device of the user: a client whose sessions share the server's store.
const Device = struct {
    remote: zeptos.Remote,
    client: zeptos.Client,

    fn start(
        d: *Device,
        url: []const u8,
        store: zeptos.Store,
        o: struct {
            providers: []const zeptos.providers.Provider = &.{},
            plugins: []const zeptos.Plugin = &.{},
        },
    ) !void {
        d.remote = .init(testing.allocator, io, .{ .url = url, .headers = asUser("ana/viem") });
        d.client = try .init(testing.allocator, io, .{
            .providers = o.providers,
            .plugins = o.plugins,
            .defaults = &.{},
            .store = store,
            .remote = d.remote.store(),
            .channel = d.remote.channel(),
        });
    }

    fn stop(d: *Device) void {
        d.client.deinit();
        d.remote.deinit();
    }
};

fn untilState(
    session: *zeptos.Shared,
    comptime field: std.meta.FieldEnum(zeptos.Shared.State),
    value: @FieldType(zeptos.Shared.State, @tagName(field)),
) !void {
    for (0..1000) |_| {
        if (@field(session.state(), @tagName(field)) == value) return;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.TestTimeout;
}

fn expectSameLog(a: zeptos.Store, a_scope: []const u8, b: zeptos.Store, b_scope: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const rows = try a.read(a.ctx, a_scope, 0, 256, arena.allocator());
    try testing.expect(rows.len > 0);
    try expectRows(rows, b, b_scope);
}

test "a shared session refuses a store that cannot check a lease as it appends" {
    var device_store: zeptos.store.Memory = .init(testing.allocator);
    defer device_store.deinit();
    var remote_store: zeptos.store.Memory = .init(testing.allocator);
    defer remote_store.deinit();
    for (0..2) |unfenced| {
        var stores = [_]zeptos.Store{ device_store.store(), remote_store.store() };
        stores[unfenced].append_fenced = null;
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{},
            .defaults = &.{},
            .store = stores[0],
            .remote = stores[1],
        });
        defer client.deinit();
        try testing.expectError(error.InvalidStore, client.share(.{ .id = "s1" }));
    }
}

test "a shared session shows a prompt at once and follows the turn that the server runs" {
    keepCancels();
    var mock: Mock = try .start("anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "fixture", .base_url = mock.url() }),
    };
    var brain: Brain = undefined;
    try brain.start(memory.store(), &providers, .{});
    defer brain.stop();
    var stores: [2]zeptos.store.Memory = @splat(.init(testing.allocator));
    defer for (&stores) |*store| store.deinit();
    var devices: [2]Device = undefined;
    for (&devices, &stores) |*d, *store| try d.start(brain.url, store.store(), .{});
    defer for (&devices) |*d| d.stop();
    const phone = try devices[0].client.share(.{ .id = "s1" });
    defer phone.deinit();
    const web = try devices[1].client.share(.{ .id = "s1" });
    defer web.deinit();
    try untilState(web, .online, true);
    // The log, the inbox, and the channel of each device, since a channel keeps no message.
    try brain.untilStreams(6);

    const sent = try phone.send(.{ .prompt = "ping", .request_id = "r1" });
    try testing.expectEqual(.pending, sent.status);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const waiting = try phone.pending(arena.allocator());
    try testing.expectEqualStrings("ping", waiting[0].prompt);

    const finished = try phone.wait("r1");
    try testing.expectEqualStrings("Hello from zeptos.", finished.result.?.ok.message);
    try testing.expectEqual(0, (try phone.pending(arena.allocator())).len);
    // The other device hears the text, and then the log.
    var live: std.ArrayList(u8) = .empty;
    defer live.deinit(testing.allocator);
    while (true) {
        const event = try web.listen();
        if (event.payload == .assistant_delta) {
            try testing.expect(event.live);
            try live.appendSlice(testing.allocator, event.payload.assistant_delta.text);
        }
        if (event.payload == .run_completed) break;
    }
    // The log can overtake the last deltas, which travel on another connection.
    try testing.expectStringStartsWith("Hello from zeptos.", live.items);
    try testing.expectEqual(.completed, web.get("r1").?.status);
    try expectSameLog(stores[0].store(), "log/s1", stores[1].store(), "log/s1");
}

test "a shared session hears a reply's text while the model still writes it" {
    keepCancels();
    // The model writes "Hello" and then nothing, so the text cannot come from a finished message.
    var mock: Mock = try .start("anthropic/stall.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "sk-replay", .base_url = mock.url() }),
    };
    var brain: Brain = undefined;
    try brain.start(memory.store(), &providers, .{});
    defer brain.stop();
    var local: zeptos.store.Memory = .init(testing.allocator);
    defer local.deinit();
    var phone: Device = undefined;
    try phone.start(brain.url, local.store(), .{});
    defer phone.stop();
    const session = try phone.client.share(.{ .id = "s1" });
    defer session.deinit();
    // The log, the inbox, and the channel, since a channel keeps no message.
    try brain.untilStreams(3);

    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    const delta = while (true) {
        const event = try session.listen();
        if (event.payload == .assistant_delta) break event;
    };
    try testing.expect(delta.live);
    try testing.expectEqualStrings("Hello", delta.payload.assistant_delta.text);
    _ = try session.cancel("r1");
    try testing.expectEqual(.cancelled, (try session.wait("r1")).status);
}

test "a shared session cancels a turn without a note to the model" {
    keepCancels();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", arena);
    {
        var mock: Mock = try .start("zeptos/interrupted-claude.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var memory: zeptos.store.Memory = .init(testing.allocator);
        defer memory.deinit();
        const providers = [_]zeptos.providers.Provider{
            zeptos.providers.anthropic(.{ .base_url = mock.url() }),
        };
        var brain: Brain = undefined;
        try brain.start(memory.store(), &providers, .{});
        defer brain.stop();
        var local: zeptos.store.Memory = .init(testing.allocator);
        defer local.deinit();
        var phone: Device = undefined;
        try phone.start(brain.url, local.store(), .{});
        defer phone.stop();
        const session = try phone.client.share(.{ .id = "s1" });
        defer session.deinit();
        // The log, the inbox, and the channel, since a channel keeps no message.
        try brain.untilStreams(3);

        _ = try session.send(.{ .prompt = "one", .request_id = "r1" });
        while ((try session.listen()).payload != .assistant_delta) {}
        _ = try session.cancelWith(.{ .note = false, .request_id = "r1" });
        try testing.expectEqual(.cancelled, (try session.wait("r1")).status);
        _ = try session.send(.{ .prompt = "two", .request_id = "r2" });
        try testing.expectEqual(.completed, (try session.wait("r2")).status);
    }
    const request = try std.json.Stringify.valueAlloc(arena, try recorded(arena, record, 1), .{});
    try testing.expect(std.mem.indexOf(u8, request, "\"two\"") != null);
    try testing.expect(std.mem.indexOf(u8, request, "Request interrupted") == null);
}

test "a shared session keeps a prompt over a restart without a network, and it runs once" {
    keepCancels();
    // `hello.json` holds one exchange, so a second run would fail.
    var mock: Mock = try .start("anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "fixture", .base_url = mock.url() }),
    };
    var brain: Brain = undefined;
    try brain.start(memory.store(), &providers, .{});
    defer brain.stop();
    var wire: Wire = undefined;
    try wire.start(&brain);
    defer wire.stop();
    wire.cut(true);
    var local: zeptos.store.Memory = .init(testing.allocator);
    defer local.deinit();
    {
        var device: Device = undefined;
        try device.start(wire.url, local.store(), .{});
        defer device.stop();
        const session = try device.client.share(.{ .id = "s1" });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
        try testing.expect(!session.state().online);
    }
    var device: Device = undefined;
    try device.start(wire.url, local.store(), .{});
    defer device.stop();
    const session = try device.client.share(.{ .id = "s1" });
    defer session.deinit();
    try testing.expectEqual(.pending, session.get("r1").?.status);
    wire.cut(false);
    try untilState(session, .online, true);
    // A cut in the middle loses streams and answers, not the turn.
    wire.cut(false);
    const finished = try session.wait("r1");
    try testing.expectEqual(.completed, finished.status);
    try expectSameLog(memory.store(), "log/viem/s1", local.store(), "log/s1");
}

test "a shared session sends a prompt's file ahead of it, and another device reads it" {
    keepCancels();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var mock: Mock = try .start("anthropic/hello.json", dir);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "test", .base_url = mock.url() }),
    };
    var brain: Brain = undefined;
    try brain.start(memory.store(), &providers, .{});
    defer brain.stop();
    var stores: [2]zeptos.store.Memory = @splat(.init(testing.allocator));
    defer for (&stores) |*store| store.deinit();
    var devices: [2]Device = undefined;
    for (&devices, &stores) |*d, *store| try d.start(brain.url, store.store(), .{});
    defer for (&devices) |*d| d.stop();
    const phone = try devices[0].client.share(.{ .id = "s1" });
    defer phone.deinit();
    const web = try devices[1].client.share(.{ .id = "s1" });
    defer web.deinit();

    // Three rows: two of 512 KiB, and a rest.
    const bytes = try arena.alloc(u8, 1_000_000);
    var random: std.Random.DefaultPrng = .init(7);
    random.random().bytes(bytes);
    const encoder = std.base64.standard.Encoder;
    const data = encoder.encode(try arena.alloc(u8, encoder.calcSize(bytes.len)), bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const sha256 = std.fmt.bytesToHex(digest, .lower);
    const scope = try arena.print("file/viem/s1/{s}", .{sha256});
    // An upload that was cut left its first row, so the device goes on from there.
    const server = memory.store();
    try server.append(server.ctx, scope, 0, &.{data[0 .. 512 << 10]});
    // The server holds other bytes under the digest of the second file.
    std.crypto.hash.sha2.Sha256.hash("other", &digest, .{});
    const other = try arena.print("file/viem/s1/{s}", .{std.fmt.bytesToHex(digest, .lower)});
    try server.append(server.ctx, other, 0, &.{"AAAAAAAA"});
    // A client of another make claims a smaller size than its file has.
    std.crypto.hash.sha2.Sha256.hash("small", &digest, .{});
    const small = std.fmt.bytesToHex(digest, .lower);
    try server.append(server.ctx, try arena.print("file/viem/s1/{s}", .{small}), 0, &.{"c21hbGw="});
    try server.append(server.ctx, "inbox/viem/s1", 0, &.{try arena.print(
        "{{\"msg\":{{\"type\":\"send\",\"request_id\":\"r0\",\"steer\":false,\"text\":\"ping\"," ++
            "\"attachments\":[{{\"media_type\":\"image/png\",\"sha256\":\"{s}\",\"bytes\":4}}]}}}}",
        .{small},
    )});

    _ = try phone.send(.{
        .prompt = "ping",
        .request_id = "r1",
        .attachments = &.{.{ .media_type = "image/png", .data = data }},
    });
    _ = try phone.send(.{
        .prompt = "ping",
        .request_id = "r2",
        .attachments = &.{.{ .media_type = "image/png", .data = "b3RoZXI=" }},
    });
    try testing.expectEqual(.completed, (try phone.wait("r1")).status);
    const refused = try phone.wait("r2");
    try testing.expectEqualStrings("invalid-command", refused.result.?.err);

    // The model read the file, and no device reads it with the inbox.
    const request = try tmp.dir.readFileAlloc(io, "req-0.json", arena, .limited(16 << 20));
    try testing.expect(std.mem.indexOf(u8, request, data) != null);
    const rows = try server.read(server.ctx, scope, 0, 9, arena);
    try testing.expectEqual(3, rows.len);
    const inbox = try server.read(server.ctx, "inbox/viem/s1", 0, 256, arena);
    for (inbox) |row| try testing.expect(row.len < 512);
    for (inbox) |row| {
        if (std.mem.eql(u8, row, "{\"answer\":1,\"text\":\"invalid-command\"}")) break;
    } else return error.TestExpectedAnswer;

    const named = while (true) {
        const event = try web.listen();
        if (event.payload != .input_accepted) continue;
        break try arena.dupe(u8, event.payload.input_accepted.attachments[0].sha256);
    };
    try testing.expectEqualStrings(&sha256, named);
    // The device copies the file once it shows it, and keeps it.
    const local = stores[1].store();
    const copy = try arena.print("file/s1/{s}", .{sha256});
    try testing.expectEqual(0, (try local.read(local.ctx, copy, 0, 9, arena)).len);
    try testing.expectEqualStrings(data, (try web.file(arena, named)).?);
    try testing.expectEqual(3, (try local.read(local.ctx, copy, 0, 9, arena)).len);
    try testing.expectEqual(null, try web.file(arena, "../s2"));

    const most = try arena.alloc(u8, 31 << 20);
    @memset(most, 'A');
    for ([_]struct { []const u8, anyerror }{
        .{ most, error.TooLarge },
        .{ "iVBORw", error.InvalidCommand },
    }) |case| try testing.expectError(case[1], phone.send(.{
        .prompt = "ping",
        .attachments = &.{.{ .media_type = "image/png", .data = case[0] }},
    }));
}

test "a shared session takes back a prompt without a network, and runs only the others" {
    keepCancels();
    // `hello.json` holds one exchange, so a second run would fail.
    var mock: Mock = try .start("anthropic/hello.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "fixture", .base_url = mock.url() }),
    };
    var brain: Brain = undefined;
    try brain.start(memory.store(), &providers, .{});
    defer brain.stop();
    var wire: Wire = undefined;
    try wire.start(&brain);
    defer wire.stop();
    wire.cut(true);
    var local: zeptos.store.Memory = .init(testing.allocator);
    defer local.deinit();
    var device: Device = undefined;
    try device.start(wire.url, local.store(), .{});
    defer device.stop();
    const session = try device.client.share(.{ .id = "s1" });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "wrong", .request_id = "r1" });
    _ = try session.send(.{ .prompt = "ping", .request_id = "r2" });
    const taken = try session.cancel("r1");
    try testing.expectEqual(.cancelled, taken.status);
    try testing.expectEqualStrings("cancelled", taken.result.?.err);
    try testing.expectEqual(.cancelled, (try session.wait("r1")).status);
    try testing.expectEqual(.pending, session.get("r2").?.status);

    // No server takes a prompt this long, so it never holds back the one that waits.
    const long = try testing.allocator.alloc(u8, (16 << 20) + 1);
    defer testing.allocator.free(long);
    @memset(long, 'a');
    try testing.expectError(error.TooLarge, session.send(.{ .prompt = long }));

    wire.cut(false);
    try testing.expectEqual(.completed, (try session.wait("r2")).status);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const store = memory.store();
    const rows = try store.read(store.ctx, "log/viem/s1", 0, 256, arena.allocator());
    for (rows) |row| try testing.expect(std.mem.indexOf(u8, row, "\"r1\"") == null);
    try testing.expect(rows.len > 0);
}

test "a shared session runs on a device with a provider, and the others follow it" {
    keepCancels();
    var mock: Mock = try .start("anthropic/tool.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "fixture", .base_url = mock.url() }),
    };
    var brain: Brain = undefined;
    try brain.start(memory.store(), &.{}, .{ .brain = false });
    defer brain.stop();
    var stores: [2]zeptos.store.Memory = @splat(.init(testing.allocator));
    defer for (&stores) |*store| store.deinit();
    var weather: Weather = .{ .answer = .{ .text = "Sunny, 21C" } };
    var mac: Device = undefined;
    try mac.start(brain.url, stores[0].store(), .{
        .providers = &providers,
        .plugins = &.{weather.plugin()},
    });
    defer mac.stop();
    var phone: Device = undefined;
    try phone.start(brain.url, stores[1].store(), .{});
    defer phone.stop();
    const runs = try mac.client.share(.{ .id = "s1" });
    defer runs.deinit();
    const follows = try phone.client.share(.{ .id = "s1" });
    defer follows.deinit();
    try untilState(runs, .leading, true);
    try testing.expect(!follows.state().leading);

    _ = try follows.send(.{ .prompt = "Weather in Paris?", .request_id = "r1" });
    const finished = try follows.wait("r1");
    try testing.expectEqualStrings("It is sunny in Paris.", finished.result.?.ok.message);
    while ((try runs.listen()).payload != .run_completed) {}
    try testing.expectEqual(1, weather.calls);
    try testing.expectEqual(.completed, runs.get("r1").?.status);
    try expectSameLog(stores[0].store(), "log/s1", stores[1].store(), "log/s1");

    // The server takes no journal row as long as this prompt and its file together.
    const long = try testing.allocator.alloc(u8, 11 << 20);
    defer testing.allocator.free(long);
    @memset(long, 'A');
    const large = try runs.send(.{
        .prompt = long[0 .. 5 << 20],
        .attachments = &.{.{ .media_type = "image/png", .data = long }},
    });
    try testing.expectEqualStrings("too-large", (try runs.wait(large.id)).result.?.err);
}

/// The weather tool of a process that stops in the middle of a call.
const Stuck = struct {
    started: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),

    fn run(
        ctx: ?*anyopaque,
        _: zeptos.plugin.ToolCall,
    ) anyerror!zeptos.plugin.Result { // tidy: vtable
        const self: *Stuck = @ptrCast(@alignCast(ctx.?));
        self.started.store(true, .release);
        while (!self.released.load(.acquire)) try io.sleep(.fromMilliseconds(10), .awake);
        return .{ .text = "Sunny, 21C" };
    }

    fn plugin(self: *Stuck) zeptos.Plugin {
        return .{
            .id = "tools",
            .tools = &.{Weather.definition},
            .run = .{ .ctx = self, .call = run },
        };
    }

    fn untilStarted(self: *Stuck) !void {
        for (0..1000) |_| {
            if (self.started.load(.acquire)) return;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.TestTimeout;
    }
};

test "a shared session's turn ends on the server once the device that ran it disappears" {
    keepCancels();
    var mock: Mock = try .start("anthropic/tool.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "fixture", .base_url = mock.url() }),
    };
    var weather: Weather = .{ .answer = .{ .text = "Sunny, 21C" } };
    var brain: Brain = undefined;
    try brain.start(memory.store(), &providers, .{ .plugins = &.{weather.plugin()} });
    defer brain.stop();
    var wire: Wire = undefined;
    try wire.start(&brain);
    defer wire.stop();
    var stores: [2]zeptos.store.Memory = @splat(.init(testing.allocator));
    defer for (&stores) |*store| store.deinit();
    var stuck: Stuck = .{};
    var mac: Device = undefined;
    try mac.start(wire.url, stores[0].store(), .{
        .providers = &providers,
        .plugins = &.{stuck.plugin()},
    });
    defer mac.stop();
    var phone: Device = undefined;
    try phone.start(brain.url, stores[1].store(), .{});
    defer phone.stop();
    const lost = try mac.client.share(.{ .id = "s1", .lease_ms = 1500 });
    defer lost.deinit();
    defer stuck.released.store(true, .release);
    const session = try phone.client.share(.{ .id = "s1" });
    defer session.deinit();
    try untilState(lost, .leading, true);
    _ = try lost.send(.{ .prompt = "Weather in Paris?", .request_id = "r1" });
    try stuck.untilStarted();
    wire.cut(true);

    while (true) if ((try session.listen()).payload == .run_completed) break;
    const finished = session.get("r1").?;
    // The device reads what the server did.
    wire.cut(false);
    stuck.released.store(true, .release);
    const read = try lost.wait("r1");
    try testing.expectEqualStrings(finished.result.?.ok.message, read.result.?.ok.message);
}

test "a shared session's turn ends on the server once the device that ran it closes the session" {
    keepCancels();
    var mock: Mock = try .start("anthropic/tool.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "fixture", .base_url = mock.url() }),
    };
    var weather: Weather = .{ .answer = .{ .text = "Sunny, 21C" } };
    var brain: Brain = undefined;
    try brain.start(memory.store(), &providers, .{ .plugins = &.{weather.plugin()} });
    defer brain.stop();
    var local: zeptos.store.Memory = .init(testing.allocator);
    defer local.deinit();
    {
        var stuck: Stuck = .{};
        var mac: Device = undefined;
        try mac.start(brain.url, local.store(), .{
            .providers = &providers,
            .plugins = &.{stuck.plugin()},
        });
        defer mac.stop();
        const session = try mac.client.share(.{ .id = "s1" });
        defer session.deinit();
        try untilState(session, .leading, true);
        _ = try session.send(.{ .prompt = "Weather in Paris?", .request_id = "r1" });
        try stuck.untilStarted();
    }
    // The lease ended with the turn open, and no device is left to ask for a brain.
    var remote = brain.remote(asUser("ana/viem"));
    defer remote.deinit();
    const ana = remote.store();
    for (0..1000) |_| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const page = try ana.history(arena.allocator(), .{ .session_id = "s1" });
        const last = page.events[page.events.len - 1];
        if (last.payload == .run_completed) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestTimeout;
}

test "a server stops while its brain waits to retry a model call" {
    keepCancels();
    // The first answer is a 429 that asks for 61 s.
    var mock: Mock = try .start("zeptos/retry-long-wait.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "sk-test", .base_url = mock.url() }),
    };
    var local: zeptos.store.Memory = .init(testing.allocator);
    defer local.deinit();
    const started = std.Io.Timestamp.now(io, .awake);
    {
        var brain: Brain = undefined;
        try brain.start(memory.store(), &providers, .{});
        defer brain.stop();
        var phone: Device = undefined;
        try phone.start(brain.url, local.store(), .{});
        defer phone.stop();
        const session = try phone.client.share(.{ .id = "s1" });
        defer session.deinit();
        _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
        while ((try session.listen()).payload != .model_attempt_retrying) {}
    }
    try testing.expect(started.durationTo(.now(io, .awake)).toMilliseconds() < 30_000);
    // The turn stays open for the next process, with neither an end nor a second attempt.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const page = try memory.store().history(arena.allocator(), .{
        .session_id = "viem/s1",
    });
    const last = page.events[page.events.len - 1];
    try testing.expect(last.payload == .model_attempt_retrying);
}

test "a shared session cancels a turn that another process runs" {
    keepCancels();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, "/tmp/zeptos/sdk-shared-cancel") catch {};
    // The model answers while `sleep 30` runs in the background, so the request holds.
    var mock: Mock = try .start("zeptos/bash-background-hold.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "fixture", .base_url = mock.url() }),
    };
    const Direct = struct {
        fn open(
            _: ?*anyopaque,
            run: zeptos.server.Run,
            _: std.mem.Allocator,
        ) ?zeptos.server.Host.Opened {
            std.debug.assert(std.mem.eql(u8, run.namespace.?, "viem"));
            return .{ .options = .{ .orchestration = .direct } };
        }
    };
    var brain: Brain = undefined;
    try brain.start(memory.store(), &providers, .{
        .plugins = &.{zeptos.plugins.workspace(.{ .root = root })},
        .host = .{ .open = Direct.open },
    });
    defer brain.stop();
    var local: zeptos.store.Memory = .init(testing.allocator);
    defer local.deinit();
    var phone: Device = undefined;
    try phone.start(brain.url, local.store(), .{});
    defer phone.stop();
    const session = try phone.client.share(.{ .id = "sdk-shared-cancel" });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "go", .request_id = "r1" });
    while (true) if ((try session.listen()).payload == .tool_result) break;
    while (true) if ((try session.listen()).payload == .assistant_message) break;
    _ = try session.cancel("r1");
    try testing.expectEqual(.cancelled, (try session.wait("r1")).status);
}

/// A host whose sessions may start agents, and which names each session's first agent.
const Agents = struct {
    mutex: std.Io.Mutex = .init,
    model: []const u8 = "custom-claude",
    max_depth: u8 = 2,
    agent: [36]u8 = undefined,
    agent_len: usize = 0,
    /// The agent of the last command that `authorize` saw.
    asked: std.atomic.Value(u32) = .init(0),
    /// The sessions that opened and did not close.
    running: u32 = 0,

    fn host(self: *Agents) zeptos.server.Host {
        return .{ .ctx = self, .open = open, .rest = rest, .close = close };
    }

    fn use(self: *Agents, model: []const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.model = model;
    }

    /// Waits until no session runs, so the next one opens on `model`.
    fn untilRest(self: *Agents) !void {
        for (0..1000) |_| {
            self.mutex.lockUncancelable(io);
            const running = self.running;
            self.mutex.unlock(io);
            if (running == 0) return;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.TestTimeout;
    }

    fn open(
        ctx: ?*anyopaque,
        _: zeptos.server.Run,
        _: std.mem.Allocator,
    ) ?zeptos.server.Host.Opened {
        const self: *Agents = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.running += 1;
        return .{ .options = .{
            .max_depth = self.max_depth,
            .model = self.model,
            .orchestration = if (self.max_depth > 0) .direct else null,
        } };
    }

    fn rest(ctx: ?*anyopaque, _: zeptos.server.Run, session: *zeptos.Session) void {
        const self: *Agents = @ptrCast(@alignCast(ctx.?));
        const id = session.child().sessionId(1) catch return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.agent_len = id.len;
        @memcpy(self.agent[0..id.len], id);
    }

    fn close(ctx: ?*anyopaque, _: zeptos.server.Run) void {
        const self: *Agents = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.running -= 1;
    }

    fn admit(
        ctx: ?*anyopaque,
        _: []const std.http.Header,
        touched: zeptos.server.Touched,
        _: std.mem.Allocator,
    ) zeptos.server.Grant {
        const self: *Agents = @ptrCast(@alignCast(ctx.?));
        if (touched.command) |command| if (command.type == .agent)
            self.asked.store(command.agent.?, .release);
        return .{ .allowed = .{ .caller = "phone" } };
    }

    fn name(self: *Agents, buffer: *[36]u8) ![]const u8 {
        for (0..1000) |_| {
            {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (self.agent_len > 0) {
                    @memcpy(buffer[0..self.agent_len], self.agent[0..self.agent_len]);
                    return buffer[0..self.agent_len];
                }
            }
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.TestTimeout;
    }
};

/// Counts the messages on an agent's live topic with text of its prompt `bye`.
const AgentTopic = struct {
    channel: zeptos.Channel,
    id: []const u8,
    deltas: std.atomic.Value(u32) = .init(0),

    fn subscribe(t: *AgentTopic) void {
        var buffer: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&buffer, "sessions/{s}/live", .{t.id}) catch unreachable;
        t.channel.subscribe(t.channel.ctx, name, .{ .ctx = t, .heard = heard }) catch {};
    }

    fn heard(ctx: ?*anyopaque, data: []const u8) void {
        const t: *AgentTopic = @ptrCast(@alignCast(ctx.?));
        if (std.mem.indexOf(u8, data, "\"request_id\":\"bye\"") == null) return;
        _ = t.deltas.fetchAdd(1, .acq_rel);
    }
};

test "a shared session prompts an agent from a device, which follows its turn as a session" {
    keepCancels();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var mock: Mock = try .startIn("script", "zeptos/agents-host-message.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "test", .base_url = mock.url() }),
    };
    var agents: Agents = .{};
    var brain: Brain = undefined;
    try brain.start(memory.store(), &providers, .{
        .authorize = .{ .ctx = &agents, .call = Agents.admit },
        .host = agents.host(),
        .plugins = &.{zeptos.plugins.workspace(.{ .root = root })},
    });
    defer brain.stop();
    var local: zeptos.store.Memory = .init(testing.allocator);
    defer local.deinit();
    var phone: Device = undefined;
    try phone.start(brain.url, local.store(), .{});
    defer phone.stop();
    const session = try phone.client.share(.{ .id = "s1" });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "ping", .request_id = "r1" });
    _ = try session.wait("r1");

    var buffer: [36]u8 = undefined;
    const agent = try phone.client.share(.{ .id = try agents.name(&buffer), .inbox = false });
    defer agent.deinit();
    var topic: AgentTopic = .{ .channel = phone.remote.channel(), .id = agent.id };
    var reader = try io.concurrent(AgentTopic.subscribe, .{&topic});
    defer reader.cancel(io);
    // The log, the inbox, and the channel of each, and `topic`, since a channel keeps no message.
    try brain.untilStreams(7);
    const prompt: zeptos.Shared.Children.SendOptions = .{
        .id = 1,
        .prompt = "Now say bye.",
        .request_id = "bye",
    };
    const sent = try session.child().send(prompt);
    try testing.expectEqual(.queued, sent.status);
    try testing.expectEqualStrings("bye", sent.id);
    try testing.expectEqual(1, agents.asked.load(.acquire));
    var live: std.ArrayList(u8) = .empty;
    defer live.deinit(testing.allocator);
    while (true) {
        const event = try agent.listen();
        if (!std.mem.eql(u8, event.request_id, "bye")) continue;
        try testing.expectEqual(0, event.agent);
        if (event.payload == .assistant_delta) {
            try testing.expect(event.live);
            try live.appendSlice(testing.allocator, event.payload.assistant_delta.text);
        }
        if (event.payload == .run_completed) break;
    }
    try testing.expectEqualStrings("Said bye.", agent.get("bye").?.result.?.ok.message);
    // The log can overtake the deltas, which travel on another connection.
    try Watched.until(&topic.deltas, 1);
    try testing.expectStringStartsWith("Said bye.", live.items);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const page = try agent.history(arena.allocator(), .{});
    try testing.expectEqualStrings("bye", page.events[page.events.len - 1].request_id);
    // The lead's device hears nothing of the agent.
    while (try session.next()) |event| try testing.expect(!std.mem.eql(u8, event.request_id, "bye"));

    // The same prompt again runs nothing, and another one under its id is refused.
    try testing.expectEqualStrings("bye", (try session.child().send(prompt)).id);
    try testing.expectError(error.Conflict, session.child().send(.{
        .id = 1,
        .prompt = "Stay.",
        .request_id = "bye",
    }));
    try testing.expectError(error.UnknownChild, session.child().send(.{ .id = 9, .prompt = "?" }));
    try testing.expectError(error.InvalidCommand, agent.send(.{
        .prompt = "x",
        .request_id = "host-message-id-x",
    }));
}

test "a shared session keeps the model that a device switched to, until its host names another" {
    keepCancels();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(record);
    var mock: Mock = try .start("anthropic/two-turns.json", record);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "test", .base_url = mock.url() }),
    };
    var agents: Agents = .{ .max_depth = 0, .model = "claude-opus-5-5" };
    var brain: Brain = undefined;
    try brain.start(memory.store(), &providers, .{ .host = agents.host(), .idle_ms = 1 });
    defer brain.stop();
    var local: zeptos.store.Memory = .init(testing.allocator);
    defer local.deinit();
    var phone: Device = undefined;
    try phone.start(brain.url, local.store(), .{});
    defer phone.stop();
    const session = try phone.client.share(.{ .id = "s1" });
    defer session.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try session.settings(.{ .model = "claude-sonnet-5-5" });
    // The session went to rest, so its next prompt opens it again.
    try agents.untilRest();
    // A lead may use the prefix that marks an agent's prompts.
    const named = "host-message-id-x";
    _ = try session.send(.{ .prompt = "ping", .request_id = named });
    _ = try session.wait(named);
    try testing.expectEqualStrings(named, (try session.history(a, .{})).events[0].request_id);
    const first = try recorded(a, record, 0);
    try testing.expectEqualStrings("claude-sonnet-5-5", first.object.get("model").?.string);

    agents.use("claude-haiku-5-5");
    try agents.untilRest();
    _ = try session.wait((try session.send(.{ .prompt = "ping" })).id);
    const second = try recorded(a, record, 1);
    try testing.expectEqualStrings("claude-haiku-5-5", second.object.get("model").?.string);
    try testing.expectError(error.InvalidCommand, session.settings(.{ .model = "" }));

    // The host's first model again does not bring the old switch back.
    agents.use("claude-opus-5-5");
    try agents.untilRest();
    try session.settings(.{ .model = "claude-opus-5-5" });
    const inner = memory.store();
    const rows = try inner.read(inner.ctx, "model/viem/s1", 0, 9, a);
    try testing.expectEqual(3, rows.len);
    try testing.expectEqualStrings(
        "{\"model\":\"claude-sonnet-5-5\",\"over\":\"claude-opus-5-5\"}",
        rows[0],
    );
    try testing.expectEqualStrings(
        "{\"model\":\"claude-haiku-5-5\",\"over\":\"claude-haiku-5-5\"}",
        rows[1],
    );
    try testing.expectEqualStrings(
        "{\"model\":\"claude-opus-5-5\",\"over\":\"claude-opus-5-5\"}",
        rows[2],
    );
}

test "a leased session opens again after the store refused the row of its host's new model" {
    keepCancels();
    var watched: Watched = .init();
    defer watched.memory.deinit();
    watched.refuse_writes = "model/";
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "test", .base_url = "http://127.0.0.1:1" }),
    };
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &providers,
        .store = watched.store(),
    });
    defer client.deinit();
    {
        const session = try client.session(.{
            .id = "s1",
            .inbox = true,
            .model = "claude-opus-5-5",
        });
        defer session.deinit();
        try session.settings(.{ .model = "claude-sonnet-5-5" });
    }
    const renamed: zeptos.Session.Options = .{
        .id = "s1",
        .inbox = true,
        .model = "claude-haiku-5-5",
    };
    watched.refuse.store(1, .release);
    try testing.expectError(error.StoreUnavailable, client.session(renamed));
    const session = try client.session(renamed);
    defer session.deinit();
    // A refused row closes a session that is open.
    watched.refuse.store(1, .release);
    try testing.expectError(error.Closed, session.settings(.{ .model = "claude-opus-5-5" }));
}

test "a shared session's two processes on one device run each prompt once" {
    keepCancels();
    var mock: Mock = try .start("anthropic/two-turns.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var memory: zeptos.store.Memory = .init(testing.allocator);
    defer memory.deinit();
    const providers = [_]zeptos.providers.Provider{
        zeptos.providers.anthropic(.{ .api_key = "fixture", .base_url = mock.url() }),
    };
    var brain: Brain = undefined;
    try brain.start(memory.store(), &providers, .{});
    defer brain.stop();
    var local: zeptos.store.Memory = .init(testing.allocator);
    defer local.deinit();
    var devices: [2]Device = undefined;
    for (&devices) |*d| try d.start(brain.url, local.store(), .{});
    defer for (&devices) |*d| d.stop();
    const one = try devices[0].client.share(.{ .id = "s1" });
    defer one.deinit();
    const two = try devices[1].client.share(.{ .id = "s1" });
    defer two.deinit();
    _ = try one.send(.{ .prompt = "ping", .request_id = "r1" });
    _ = try two.send(.{ .prompt = "pong", .request_id = "r2" });
    for ([_]*zeptos.Shared{ one, two }) |session| for ([_][]const u8{ "r1", "r2" }) |id|
        try testing.expectEqual(.completed, (try session.wait(id)).status);
    try expectSameLog(memory.store(), "log/viem/s1", local.store(), "log/s1");
}

test "a sign-in canceled while the browser opens ends at once, and so does the launcher" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // A launcher that never returns, as `xdg-open` waits for some browsers.
    try tmp.dir.writeFile(io, .{
        .sub_path = if (@import("builtin").os.tag == .macos) "open" else "xdg-open",
        .data = try arena.print(
            "#!/bin/sh\necho \"$$ $1\" > {s}/new && mv {s}/new {s}/opened && exec sleep 60\n",
            .{ home, home, home },
        ),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("PATH", try arena.print("{s}:/usr/bin:/bin", .{home}));
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{
        .environ = .{ .block = try environ.createPosixBlock(arena, .{}) },
    });
    defer threaded.deinit();
    const host_io = threaded.io();
    var client: std.http.Client = .{ .allocator = std.heap.smp_allocator, .io = host_io };
    defer client.deinit();
    var out: std.Io.Writer.Allocating = .init(arena);
    var input: std.Io.Reader = .fixed("");
    var issuer = login.chatgpt;
    issuer.callback_ports = &.{};
    var task = try host_io.concurrent(login.signIn, .{
        std.heap.smp_allocator,
        host_io,
        &client,
        login.Source{ .home = home, .name = "chatgpt.json", .issuer = issuer },
        login.SignInOptions{ .out = &out.writer, .input = &input },
    });
    const opened: []const u8 = for (0..1000) |_| {
        if (tmp.dir.readFileAlloc(io, "opened", arena, .limited(4096))) |text| break text else |_| {}
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.BrowserNotOpened;

    // A sign-in that lost the cancel waits for the browser, so a refusal ends it after 5 s.
    var refusal = try io.concurrent(refuse, .{opened});
    defer refusal.cancel(io);
    try testing.expectError(error.Host, task.cancel(host_io));
    const pid = try std.fmt.parseInt(
        std.posix.pid_t,
        opened[0..std.mem.indexOfScalar(u8, opened, ' ').?],
        10,
    );
    try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(0)));
}

/// Answers the sign-in whose URL `opened` holds as an issuer that refuses it, after 5 s.
fn refuse(opened: []const u8) void {
    io.sleep(.fromSeconds(5), .awake) catch return;
    const before = "localhost%3A";
    const at = (std.mem.indexOf(u8, opened, before) orelse return) + before.len;
    const end = std.mem.indexOfScalarPos(u8, opened, at, '%') orelse return;
    const port = std.fmt.parseInt(u16, opened[at..end], 10) catch return;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = address.connect(dialer.over(io), .{ .mode = .stream }) catch return;
    defer stream.close(io);
    var buffer: [128]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    writer.interface.writeAll("GET /auth/callback?error=denied HTTP/1.1\r\n\r\n") catch return;
    writer.interface.flush() catch return;
    var answer: [256]u8 = undefined;
    var reader = stream.reader(io, &answer);
    _ = reader.interface.discardRemaining() catch {};
}

/// A tool that waits for `ms`, and notes a cancel.
const Waiter = struct {
    ms: u32,
    started: std.atomic.Value(bool) = .init(false),
    cancelled: bool = false,

    fn run(ctx: ?*anyopaque, _: zeptos.plugin.ToolCall) anyerror!zeptos.plugin.Result { // tidy: vtable
        const self: *Waiter = @ptrCast(@alignCast(ctx.?));
        self.started.store(true, .release);
        io.sleep(.fromMilliseconds(self.ms), .awake) catch |err| {
            self.cancelled = true;
            return err;
        };
        return .{ .text = "Sunny, 21C" };
    }

    fn plugin(self: *Waiter) zeptos.Plugin {
        return zeptos.plugins.tool(.{
            .name = "weather",
            .description = "Returns the weather in a city.",
            .run = .{ .ctx = self, .call = run },
            .waits = true,
        });
    }
};

test "a cancel sent through the inbox stops a host tool that waits" {
    var mock: Mock = try .start("anthropic/tool.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var shared: Shared = .{ .memory = .init(testing.allocator) };
    defer shared.memory.deinit();
    // Far longer than the test may take.
    var tool: Waiter = .{ .ms = 60_000 };
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{tool.plugin()},
        .defaults = &.{},
        .store = shared.store(),
    });
    defer client.deinit();
    const session = try client.session(.{ .id = "s1", .model = "claude-opus-5-5", .inbox = true });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "Weather in Paris?", .request_id = "r1" });
    const started: std.Io.Clock.Timestamp = .now(io, .awake);
    var cancel: HeldCancel = .{ .client = &client, .session_id = "s1" };
    var sender = try io.concurrent(HeldCancel.run, .{&cancel});
    const finished = try session.wait("r1");
    sender.await(io);
    try testing.expectEqual(.cancelled, cancel.answer.?);
    try testing.expectEqual(.cancelled, finished.status);
    try testing.expect(tool.cancelled);
    try testing.expect(started.durationTo(.now(io, .awake)).raw.toMilliseconds() < 10_000);
}

/// Opens session `s1` after `after_ms`, as a second process would.
const Rival = struct {
    client: *const zeptos.Client,
    after_ms: u32,
    refused: bool = false,

    fn run(self: *Rival) void {
        io.sleep(.fromMilliseconds(self.after_ms), .awake) catch return;
        const session = self.client.session(.{ .id = "s1", .inbox = true }) catch |err| {
            self.refused = err == error.LeaseHeld;
            return;
        };
        session.deinit();
    }
};

test "a session keeps its lease while a host tool waits for longer than the lease lasts" {
    var mock: Mock = try .start("anthropic/tool.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var shared: Shared = .{ .memory = .init(testing.allocator) };
    defer shared.memory.deinit();
    var tool: Waiter = .{ .ms = 5_000 };
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{tool.plugin()},
        .defaults = &.{},
        .store = shared.store(),
    });
    defer client.deinit();
    const session = try client.session(
        .{ .id = "s1", .model = "claude-opus-5-5", .inbox = true, .lease_ms = 2_000 },
    );
    defer session.deinit();
    _ = try session.send(.{ .prompt = "Weather in Paris?", .request_id = "r1" });
    // Past the lease's 2 s, and before the tool ends.
    var rival: Rival = .{ .client = &client, .after_ms = 4_000 };
    var task = try io.concurrent(Rival.run, .{&rival});
    const finished = try session.wait("r1");
    task.await(io);
    try testing.expect(rival.refused);
    try testing.expectEqual(.completed, finished.status);
    try testing.expectEqualStrings("It is sunny in Paris.", finished.result.?.ok.message);
}

test "a host tool that waits stops with the script that started it" {
    var mock: Mock = try .start("zeptos/claude-cell-leaves.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    // Far longer than the test may take.
    var tool: Waiter = .{ .ms = 60_000 };
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{ tool.plugin(), zeptos.plugins.codeMode() },
        .defaults = &.{},
    });
    defer client.deinit();
    const session = try client.session(.{ .model = "custom-claude" });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "say hi" });
    var answered = false;
    while (try session.next()) |event| if (event.payload == .assistant_message and
        std.mem.eql(u8, event.payload.assistant_message.text, "Done."))
    {
        // The turn still runs, so its end did not stop the tool.
        try testing.expect(tool.cancelled);
        answered = true;
    };
    try testing.expect(answered);
}

/// A host tool for agents. It notes who called, and holds each call until `together` calls started,
/// for at most 30 s.
const AgentTool = struct {
    together: u32 = 1,
    /// Each call then waits for this file of `dir` too.
    after: ?[]const u8 = null,
    dir: std.Io.Dir = .cwd(),
    mutex: std.Io.Mutex = .init,
    running: u32 = 0,
    /// Each call as `<session id> <input>`.
    calls: std.ArrayList([]const u8) = .empty,
    arena: std.mem.Allocator,

    fn run(
        ctx: ?*anyopaque,
        call: zeptos.plugin.ToolCall,
    ) anyerror!zeptos.plugin.Result { // tidy: vtable
        const self: *AgentTool = @ptrCast(@alignCast(ctx.?));
        {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            if (call.request_id.len != 0) return error.NamesARequest;
            const line = try self.arena.print("{s} {s}", .{ call.session_id, call.input });
            try self.calls.append(self.arena, line);
            self.running += 1;
        }
        for (0..3000) |_| {
            if (try self.count() >= self.together) break;
            try io.sleep(.fromMilliseconds(10), .awake);
        } else return error.TestTimeout;
        if (self.after) |name| for (0..1000) |_| {
            if (self.dir.access(io, name, .{})) break else |_| {}
            try io.sleep(.fromMilliseconds(10), .awake);
        } else return error.TestTimeout;
        return .{ .text = "Sunny, 21C" };
    }

    fn count(self: *AgentTool) std.Io.Cancelable!u32 {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        return self.running;
    }

    fn plugin(self: *AgentTool) zeptos.Plugin {
        return zeptos.plugins.tool(.{
            .name = "weather",
            .description = "Returns the weather in a city.",
            .run = .{ .ctx = self, .call = run },
            .agents = true,
        });
    }
};

test "agents on every harness call a marked host tool at once, each as its own session" {
    // `agents-host-tool.json`: an agent for each harness calls `weather`, then submits.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "work", "record" }) |name| try tmp.dir.createDir(io, name, .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const record = try tmp.dir.realPathFileAlloc(io, "record", arena);
    var mock: Mock = try .startIn("script", "zeptos/agents-host-tool.json", record);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    const url = mock.url();
    const base = try arena.print("{s}/v1", .{url});
    // No call returns before all five run, so a loop that held another's agent would never end.
    var shared: AgentTool = .{ .arena = arena, .together = 5 };
    var own: Waiter = .{ .ms = 0 };
    var hidden = own.plugin();
    hidden.id = "root_only";
    hidden.tool.?.name = "root_only";
    // An agent whose settings name a tool without its server does not start.
    var docs = shared.plugin();
    docs.id = "docs";
    docs.servers = &.{.{ .name = "docs" }};
    docs.tool.?.name = "mcp__docs__find";
    docs.tool.?.server = "docs";
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{
            zeptos.providers.anthropic(.{ .api_key = "k", .base_url = url }),
            zeptos.providers.openai(.{ .api_key = "k", .base_url = url }),
            zeptos.providers.xai(.{ .api_key = "k", .base_url = base }),
            zeptos.providers.google(.{ .api_key = "k", .base_url = url }),
            zeptos.providers.from(.{
                .id = "gateway",
                .base_url = base,
                .api_key = "k",
                .protocol = .@"openai-chat-completions",
            }),
        },
        .plugins = &.{
            zeptos.plugins.workspace(.{ .root = work }),
            shared.plugin(),
            docs,
            hidden,
        },
    });
    defer client.deinit();
    // The google provider names no `gemini` harness, so its agent takes the session's.
    const session = try client.session(.{
        .harness = .gemini,
        .model = "gemini-3.8-flash",
        .provider = "google",
        .max_depth = 1,
        .orchestration = .direct,
    });
    defer session.deinit();
    const child = session.child();
    const Row = struct { harness: zeptos.Session.Harness, provider: ?[]const u8, model: ?[]const u8 };
    const rows = [_]Row{
        .{ .harness = .claude, .provider = "anthropic", .model = "custom-claude" },
        .{ .harness = .codex, .provider = "openai", .model = "acme-gpt" },
        .{ .harness = .grok, .provider = "xai", .model = "grok-4.7" },
        .{ .harness = .gemini, .provider = null, .model = null },
        .{ .harness = .generic, .provider = "gateway", .model = "acme-chat" },
    };
    for (rows) |row| {
        const node = try child.create(arena, .{
            .request_id = @tagName(row.harness),
            .prompt = try arena.print("Ask on {t}.", .{row.harness}),
            .completion = .host,
            .model = row.model,
            .provider = row.provider,
        });
        try testing.expectEqual(row.harness, node.harness);
    }
    // `next` would wait without end for an agent that never starts.
    for (0..3000) |_| {
        if (try shared.count() == 5) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestTimeout;
    while (try session.next()) |_| {}
    try testing.expectEqual(5, shared.calls.items.len);
    const nodes = try child.list(arena, .{});
    for (rows, nodes) |row, node| {
        try testing.expectEqual(.completed, node.status);
        const city = try arena.print("\"{t}\"", .{row.harness});
        for (shared.calls.items) |call| {
            if (!std.mem.startsWith(u8, call, node.session_id)) continue;
            try testing.expect(std.mem.indexOf(u8, call, city) != null);
            break;
        } else return error.TestUnexpectedCaller;
    }
    var told: u32 = 0;
    for (0..15) |i| {
        const path = try arena.print("record/req-{d}.json", .{i});
        const request = try tmp.dir.readFileAlloc(io, path, arena, .limited(1 << 22));
        try testing.expect(std.mem.indexOf(u8, request, "Returns the weather in a city.") != null);
        try testing.expect(std.mem.indexOf(u8, request, "root_only") == null);
        if (std.mem.indexOf(u8, request, "Sunny, 21C") != null) told += 1;
    }
    // The second and the third request of each agent hold the result.
    try testing.expectEqual(10, told);
}

/// Denies the `weather` call for the city `codex`, with a reason that names the caller.
fn permitAgents(_: ?*anyopaque, call: zeptos.plugin.ToolCall) ?[]const u8 {
    if (call.request_id.len != 0) return "The call names a request.";
    if (std.mem.indexOf(u8, call.input, "\"codex\"") == null) return null;
    return call.arena.print("No weather for {s}.", .{call.session_id}) catch "No memory.";
}

test "in ask mode the client's permit allows one agent's host tool call and denies another's" {
    // `agents-host-tool.json`: an agent for each harness calls `weather`, then submits.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "work", "record" }) |name| try tmp.dir.createDir(io, name, .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const record = try tmp.dir.realPathFileAlloc(io, "record", arena);
    var mock: Mock = try .startIn("script", "zeptos/agents-host-tool.json", record);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    var tool: AgentTool = .{ .arena = arena };
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{
            zeptos.providers.anthropic(.{ .api_key = "k", .base_url = mock.url() }),
            zeptos.providers.openai(.{ .api_key = "k", .base_url = mock.url() }),
        },
        .plugins = &.{ zeptos.plugins.workspace(.{ .root = work }), tool.plugin() },
        .permission_mode = .ask,
        .permit = .{ .call = permitAgents },
    });
    defer client.deinit();
    const session = try client.session(.{
        .model = "custom-claude",
        .max_depth = 1,
        .orchestration = .direct,
    });
    defer session.deinit();
    const child = session.child();
    for ([_][]const u8{ "claude", "codex" }, [_][]const u8{ "anthropic", "openai" }, [_][]const u8{
        "custom-claude",
        "acme-gpt",
    }) |harness, provider, model| _ = try child.create(arena, .{
        .request_id = harness,
        .prompt = try arena.print("Ask on {s}.", .{harness}),
        .completion = .host,
        .model = model,
        .provider = provider,
    });
    while (try session.next()) |_| {}
    const nodes = try child.list(arena, .{});
    try testing.expectEqual(2, nodes.len);
    for (nodes) |node| try testing.expectEqual(.completed, node.status);
    // Only the allowed call ran, and the model of the other agent read why its call did not.
    try testing.expectEqual(1, tool.calls.items.len);
    try testing.expect(std.mem.startsWith(u8, tool.calls.items[0], nodes[0].session_id));
    const reason = try arena.print("No weather for {s}.", .{nodes[1].session_id});
    var told: u32 = 0;
    for (0..6) |i| {
        const path = try arena.print("record/req-{d}.json", .{i});
        const request = try tmp.dir.readFileAlloc(io, path, arena, .limited(1 << 22));
        if (std.mem.indexOf(u8, request, reason) != null) told += 1;
    }
    try testing.expectEqual(2, told);
}

test "an agent's script runs Bash to its end while a marked host tool still waits" {
    // `agents-host-tool-cell.json`: the script starts `weather`, awaits `echo quick`, then makes the
    // file `quick`, which the tool waits for.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "work", "record" }) |name| try tmp.dir.createDir(io, name, .default_dir);
    const work = try tmp.dir.realPathFileAlloc(io, "work", arena);
    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zeptos, arena);
    const command = try arena.print("{s} hand --stdio -C {s} 2>/dev/null", .{ zeptos_bin, work });
    const places = [_]zeptos.Plugin{
        zeptos.plugins.workspace(.{ .root = work }),
        zeptos.plugins.hand(.{ .command = command, .root = work }),
        zeptos.plugins.hand(.{ .cells = .hand, .command = command, .root = work }),
    };
    for (places, 0..) |place, i| {
        const record = try arena.print("{s}/../record/{d}", .{ work, i });
        try std.Io.Dir.cwd().createDirPath(io, record);
        var mock: Mock = try .startIn("script", "zeptos/agents-host-tool-cell.json", record);
        defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
        var work_dir = try tmp.dir.openDir(io, "work", .{});
        defer work_dir.close(io);
        work_dir.deleteFile(io, "quick") catch |err| try testing.expectEqual(error.FileNotFound, err);
        var tool: AgentTool = .{ .arena = arena, .after = "quick", .dir = work_dir };
        var client: zeptos.Client = try .init(testing.allocator, io, .{
            .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
            .plugins = &.{ place, tool.plugin(), zeptos.plugins.codeMode() },
        });
        defer client.deinit();
        const session = try client.session(.{ .model = "custom-claude", .max_depth = 1 });
        defer session.deinit();
        const child = session.child();
        _ = try child.create(arena, .{
            .prompt = "Ask.",
            .completion = .host,
        });
        while (try session.next()) |_| {}
        try testing.expectEqual(.completed, (try child.list(arena, .{}))[0].status);
        const second = (try bodiesNamed(arena, record))[1];
        try testing.expect(std.mem.indexOf(u8, second, "quick then Sunny, 21C") != null);
    }
}

test "a close stops an agent while it waits for a marked host tool" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var mock: Mock = try .startIn("script", "zeptos/agents-host-tool.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    // Far longer than the test may take.
    var tool: Waiter = .{ .ms = 60_000 };
    var plugin = tool.plugin();
    plugin.tool.?.agents = true;
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{ zeptos.plugins.workspace(.{ .root = work }), plugin },
    });
    defer client.deinit();
    const session = try client.session(.{
        .model = "custom-claude",
        .max_depth = 1,
        .orchestration = .direct,
    });
    defer session.deinit();
    _ = try session.child().create(arena, .{ .prompt = "Ask on claude.", .completion = .host });
    for (0..1000) |_| {
        if (tool.started.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestTimeout;
    const stopped: std.Io.Timestamp = .now(io, .awake);
    try session.child().close(1);
    try testing.expect(stopped.untilNow(io, .awake).toMilliseconds() < 10_000);
    try testing.expect(tool.cancelled);
}

test "a close stops an agent that asked for more host calls than run at once" {
    // `agents-host-tool-many.json`: one message with 17 calls of `weather`.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var mock: Mock = try .startIn("script", "zeptos/agents-host-tool-many.json", null);
    defer mock.stop() catch |err| std.debug.panic("zeptos-mock: {t}", .{err});
    // No call ends by itself, since a seventeenth would have to run first.
    var tool: AgentTool = .{ .arena = arena, .together = 17 };
    var plugin = tool.plugin();
    plugin.tool.?.effect = .none;
    var client: zeptos.Client = try .init(testing.allocator, io, .{
        .providers = &.{zeptos.providers.anthropic(.{ .base_url = mock.url() })},
        .plugins = &.{ zeptos.plugins.workspace(.{ .root = work }), plugin },
    });
    defer client.deinit();
    const session = try client.session(.{
        .model = "custom-claude",
        .max_depth = 1,
        .orchestration = .direct,
    });
    defer session.deinit();
    _ = try session.child().create(arena, .{ .prompt = "Ask.", .completion = .host });
    for (0..1000) |_| {
        if (try tool.count() == 16) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestTimeout;
    // The loop now holds the last call.
    try io.sleep(.fromMilliseconds(200), .awake);
    const stopped: std.Io.Timestamp = .now(io, .awake);
    try session.child().close(1);
    try testing.expect(stopped.untilNow(io, .awake).toMilliseconds() < 10_000);
    try testing.expectEqual(16, tool.running);
}
