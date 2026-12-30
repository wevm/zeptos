//! zeptos-mock's exchanges: loading a fixture and choosing the exchange that answers a request.
//!
//! zeptos-mock, zeptos-sim, and the simulations share this one fault model: a status with its
//! headers, such as a 429 with `retry-after-ms`, `cut`, `stall`, `ping_ms`, `hold`, `delay_ms`,
//! `after`, and the routing fields `when`, `unless`, and `repeat`. `Script.answer` is replay and
//! script mode's choice for one request, by its number and its body. A simulation that draws its
//! own faults builds `Exchange` values and picks among them with `pick`.
//!
//! `tools/mock/README.md` states the replay rules. The module is pure: no `std.Io`, no clock, no
//! entropy, and
//! every allocation goes through the caller's arena.

const std = @import("std");
const http = std.http;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The largest fixture or script file, and the most bytes zeptos-sim queues until a reset. The
/// Responses script of the big metrics scenario holds 88 MB, since `response.completed` repeats
/// each reply.
pub const max_fixture_bytes = 128 * 1024 * 1024;

/// One recorded HTTP exchange, with the fixture-only fields of `Replay.ts`.
pub const Exchange = struct {
    method: []const u8,
    path: []const u8,
    status: u16,
    /// Response headers, minus those the server writes itself.
    headers: []const http.Header,
    body: []const u8,
    /// Send this many body bytes, then nothing more until the client closes.
    stall: ?usize,
    /// Send this many body bytes, then close the connection.
    cut: ?usize,
    /// After the `stall` bytes, or none, send an SSE `ping` event every this many milliseconds,
    /// and nothing else, until the client closes: bytes without content.
    ping_ms: ?usize,
    /// Never answer.
    hold: bool,
    /// Replay mode: read the request's head and nothing more, and never answer.
    unread: bool,
    /// Wait this many milliseconds before answering, so one session of an agent tree answers
    /// after another without changing any request it sends.
    delay_ms: ?usize,
    /// Script mode: answer only once the exchange with this index has answered, and then wait
    /// `delay_ms`. A slow request then moves both answers and keeps their order.
    after: ?usize,
    /// A WebSocket exchange, which neither zeptos-mock nor zeptos-sim serves.
    socket: bool,
    /// Script mode: answer only a request whose body contains this.
    when: ?[]const u8,
    /// Script mode: answer only a request whose body does not contain this.
    unless: ?[]const u8,
    /// Script mode: the exchange stays unused after it answers, for requests that many sessions
    /// send alike.
    repeat: bool,
    /// zeptos-sim forward mode: answer with the upstream's response, cut or stalled as above. Such an
    /// exchange needs no `response`.
    forward: bool,

    /// Whether a script answers `body` with this exchange.
    pub fn routes(e: Exchange, body: []const u8) bool {
        if (e.when) |w| if (std.mem.find(u8, body, w) == null) return false;
        if (e.unless) |u| if (std.mem.find(u8, body, u) != null) return false;
        return true;
    }
};

/// A routed script's answer to `body`: the first unused exchange that routes it, marked used
/// unless it repeats.
pub fn pick(exchanges: []const Exchange, used: []bool, body: []const u8) ?*const Exchange {
    for (exchanges, used) |*e, *u| {
        if (u.* or !e.routes(body)) continue;
        u.* = !e.repeat;
        return e;
    }
    return null;
}

pub const LoadError = error{ FixtureInvalid, OutOfMemory };

/// Parses a fixture: a JSON array of `{request: {method, path, body}, response: {status,
/// headers, body}}`. On `error.FixtureInvalid`, `at` holds the index of the bad exchange. Every
/// returned slice lives in `arena`.
pub fn load(arena: Allocator, bytes: []const u8, at: *u32) LoadError![]const Exchange {
    at.* = 0;
    const root = std.json.parseFromSliceLeaky(Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.FixtureInvalid,
    };
    if (root != .array) return error.FixtureInvalid;
    const exchanges = try arena.alloc(Exchange, root.array.items.len);
    for (root.array.items, exchanges, 0..) |item, *exchange, index| {
        at.* = std.math.cast(u32, index) orelse return error.FixtureInvalid;
        if (item != .object) return error.FixtureInvalid;
        const request = field(item, "request", .object) orelse return error.FixtureInvalid;
        exchange.* = .{
            .method = (field(request, "method", .string) orelse return error.FixtureInvalid).string,
            .path = (field(request, "path", .string) orelse return error.FixtureInvalid).string,
            .status = 0,
            .headers = &.{},
            .body = "",
            .stall = try count(item, "stall"),
            .cut = try count(item, "cut"),
            .ping_ms = try count(item, "ping_ms"),
            .hold = if (item.object.get("hold")) |h| h == .bool and h.bool else false,
            .unread = if (item.object.get("unread")) |u| u == .bool and u.bool else false,
            .delay_ms = try count(item, "delay_ms"),
            .after = try count(item, "after"),
            .socket = item.object.get("socket") != null,
            .when = if (field(item, "when", .string)) |w| w.string else null,
            .unless = if (field(item, "unless", .string)) |u| u.string else null,
            .repeat = if (item.object.get("repeat")) |r| r == .bool and r.bool else false,
            .forward = if (item.object.get("forward")) |f| f == .bool and f.bool else false,
        };

        if (exchange.after) |after| if (after >= exchanges.len or after == index)
            return error.FixtureInvalid;
        if (exchange.socket or exchange.forward) continue;
        const response = field(item, "response", .object) orelse return error.FixtureInvalid;
        const status = field(response, "status", .integer) orelse return error.FixtureInvalid;
        if (status.integer < 200 or status.integer > 599) return error.FixtureInvalid;
        exchange.status = @intCast(status.integer);
        exchange.body = (field(
            response,
            "body",
            .string,
        ) orelse return error.FixtureInvalid).string;
        var headers: std.ArrayList(http.Header) = .empty;
        if (field(response, "headers", .object)) |object| {
            var it = object.object.iterator();
            while (it.next()) |entry| {
                const name = entry.key_ptr.*;
                if (entry.value_ptr.* != .string) return error.FixtureInvalid;
                const value = entry.value_ptr.string;
                // `std.http` asserts on these, and they are bytes from outside the process.
                if (name.len == 0 or std.mem.findAny(
                    u8,
                    name,
                    ":\r\n",
                ) != null) return error.FixtureInvalid;
                if (std.mem.findAny(u8, value, "\r\n") != null) return error.FixtureInvalid;
                if (ownHeader(name)) continue;
                try headers.append(arena, .{ .name = name, .value = value });
            }
        }
        exchange.headers = headers.items;
    }
    return exchanges;
}

fn field(object: Value, name: []const u8, comptime tag: std.meta.Tag(Value)) ?Value {
    const v = object.object.get(name) orelse return null;
    return if (v == tag) v else null;
}

fn count(object: Value, name: []const u8) LoadError!?usize {
    const v = object.object.get(name) orelse return null;
    if (v != .integer or v.integer < 0) return error.FixtureInvalid;
    return @intCast(v.integer);
}

/// Headers the server writes itself, which a fixture header must not duplicate.
fn ownHeader(name: []const u8) bool {
    for ([_][]const u8{ "content-length", "transfer-encoding", "connection" }) |own|
        if (std.ascii.eqlIgnoreCase(name, own)) return true;
    return false;
}

/// Replay and script mode's state between requests: the fixture, the next exchange in file
/// order, and, for a routed script, which exchanges answered.
pub const Script = struct {
    exchanges: []const Exchange,
    /// The number of the next request in file order. Replay answers request N with exchange N,
    /// and an unrouted script with exchange N modulo the length.
    next: usize = 0,
    /// A routed script's used flags, one per exchange. Empty for any other fixture.
    used: []bool = &.{},
    /// Which exchanges of a routed script sent their whole answer, for `Exchange.after`.
    answered: []bool = &.{},

    /// A script over `exchanges`, routed when any exchange has `when` or `unless`. The flags
    /// live in `arena`.
    pub fn init(arena: Allocator, exchanges: []const Exchange) error{OutOfMemory}!Script {
        for (exchanges) |e| if (e.when != null or e.unless != null) {
            const used = try arena.alloc(bool, exchanges.len);
            @memset(used, false);
            const answered = try arena.alloc(bool, exchanges.len);
            @memset(answered, false);
            return .{ .exchanges = exchanges, .used = used, .answered = answered };
        };
        return .{ .exchanges = exchanges };
    }

    /// The exchange that answers a request in `mode`, or why none does. Each call is one
    /// request: replay and an unrouted script move to the next exchange, and a routed script
    /// marks the one it picks.
    pub fn answer(
        self: *Script,
        mode: enum { replay, script },
        method: []const u8,
        path: []const u8,
        body: []const u8,
    ) Answer {
        switch (mode) {
            .replay => {
                const index = self.next;
                self.next += 1;
                if (index >= self.exchanges.len) return .{ .missing = index };
                const e = &self.exchanges[index];
                if (e.socket) return .{ .socket = index };
                if (!std.mem.eql(u8, e.method, method) or !pathMatches(path, e.path)) return .{
                    .recorded = index,
                };
                return .{ .exchange = e };
            },
            .script => {
                if (!std.mem.eql(u8, method, "POST") or !providerPath(path)) return .not_provider;
                if (self.exchanges.len == 0) return .empty;
                if (self.used.len > 0) return if (pick(self.exchanges, self.used, body)) |e| .{
                    .exchange = e,
                } else .unrouted;
                const index = self.next % self.exchanges.len;
                self.next += 1;
                const e = &self.exchanges[index];
                if (e.socket) return .{ .socket = index };
                return .{ .exchange = e };
            },
        }
    }
};

/// With `--restarts`, the exchange that answered each request, so a client that died and starts
/// again from its store reads the replies it had. Requests are kept by digest.
pub const Replies = struct {
    arena: Allocator,
    /// Every request that an exchange answered, in order.
    served: std.ArrayList(Served) = .empty,
    /// The requests before the last `restart` that the client has not sent again.
    again: std.ArrayList(Served) = .empty,

    const Served = struct { digest: u64, exchange: *const Exchange };

    /// The client died. Each request it sends again gets the answer it had, in the order it had
    /// them, and a request it never sent moves on in the script.
    pub fn restart(self: *Replies) error{OutOfMemory}!void {
        self.again.clearRetainingCapacity();
        try self.again.appendSlice(self.arena, self.served.items);
        std.debug.assert(self.again.items.len == self.served.items.len);
    }

    /// The answer `body` had before the last restart, once for each time it had one.
    pub fn repeat(self: *Replies, body: []const u8) ?*const Exchange {
        const digest = digestOf(body);
        for (self.again.items, 0..) |served, i| if (served.digest == digest)
            return self.again.orderedRemove(i).exchange;
        return null;
    }

    pub fn keep(self: *Replies, body: []const u8, e: *const Exchange) error{OutOfMemory}!void {
        try self.served.append(self.arena, .{ .digest = digestOf(body), .exchange = e });
    }

    /// The digest of `body` without its UUIDs, its dates, and Codex's `turn_id`. They name a
    /// process or its day, or count its turns, and do not name a request.
    fn digestOf(body: []const u8) u64 {
        var hash: std.hash.Fnv1a_64 = .init();
        var at: usize = 0;
        while (at < body.len) {
            if (isUuid(body[at..])) {
                at += 36;
            } else if (isDate(body[at..])) {
                at += 10;
            } else if (std.mem.startsWith(u8, body[at..], "turn_id")) {
                at = std.mem.indexOfScalarPos(u8, body, at, ',') orelse body.len;
            } else {
                hash.update(body[at..][0..1]);
                at += 1;
            }
        }
        return hash.final();
    }

    fn isUuid(text: []const u8) bool {
        if (text.len < 36) return false;
        for (text[0..36], 0..) |c, i| switch (i) {
            8, 13, 18, 23 => if (c != '-') return false,
            else => if (!std.ascii.isHex(c)) return false,
        };
        return true;
    }

    /// Whether `text` starts with a date as `YYYY-MM-DD`.
    fn isDate(text: []const u8) bool {
        if (text.len < 10) return false;
        for (text[0..10], 0..) |c, i| switch (i) {
            4, 7 => if (c != '-') return false,
            else => if (!std.ascii.isDigit(c)) return false,
        };
        return true;
    }
};

/// `Script.answer`'s result. The server words each refusal, so its texts stay in one place.
pub const Answer = union(enum) {
    exchange: *const Exchange,
    /// Replay: request N came after the last exchange.
    missing: usize,
    /// Exchange N recorded a WebSocket.
    socket: usize,
    /// Replay: exchange N recorded another method or path.
    recorded: usize,
    /// Script: the request is not a POST to a provider path.
    not_provider,
    /// Script: the fixture has no exchanges.
    empty,
    /// Routed script: no unused exchange routes the body.
    unrouted,
};

/// Whether a received path matches a recorded one: equal after dropping the query, or one is a
/// suffix of the other that starts at a `/`, as when a client's base URL drops or adds `/v1`.
pub fn pathMatches(received: []const u8, recorded: []const u8) bool {
    const a = stripQuery(received);
    const b = stripQuery(recorded);
    if (std.mem.eql(u8, a, b)) return true;
    const short, const long = if (a.len < b.len) .{ a, b } else .{ b, a };
    return short.len > 1 and short[0] == '/' and std.mem.endsWith(u8, long, short);
}

pub fn stripQuery(path: []const u8) []const u8 {
    return path[0 .. std.mem.findScalar(u8, path, '?') orelse path.len];
}

/// A POST path that script mode answers: a Messages, Chat Completions, Responses, or
/// Interactions endpoint.
pub fn providerPath(path: []const u8) bool {
    const bare = stripQuery(path);
    for ([_][]const u8{ "/messages", "/chat/completions", "/responses", "/interactions" }) |suffix|
        if (std.mem.endsWith(u8, bare, suffix)) return true;
    return false;
}

test "a path matches with or without /v1 and a query, but not a different endpoint" {
    try std.testing.expect(pathMatches("/v1/messages", "/v1/messages"));
    try std.testing.expect(pathMatches("/messages", "/v1/messages"));
    try std.testing.expect(pathMatches("/v1/messages?beta=true", "/v1/messages"));
    try std.testing.expect(pathMatches("/proxy/v1/messages", "/v1/messages"));
    try std.testing.expect(!pathMatches("/v1/messages/count_tokens", "/v1/messages"));
    try std.testing.expect(!pathMatches("/", "/v1/messages"));
    try std.testing.expect(!pathMatches("/v1/xmessages", "/v1/messages"));
}

test "every recorded fixture loads, and the failure fields survive" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try std.Io.Dir.cwd().openDir(
        std.testing.io,
        "tests/fixtures/anthropic",
        .{ .iterate = true },
    );
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    var loaded: usize = 0;
    while (try it.next(std.testing.io)) |entry| {
        const bytes = try dir.readFileAlloc(
            std.testing.io,
            entry.name,
            arena,
            .limited(max_fixture_bytes),
        );
        var at: u32 = 0;
        const exchanges = try load(arena, bytes, &at);
        try std.testing.expect(exchanges.len > 0);
        if (std.mem.eql(u8, entry.name, "stall.json")) try std.testing.expectEqual(
            @as(?usize, 579),
            exchanges[0].stall,
        );
        if (std.mem.eql(u8, entry.name, "cut.json")) try std.testing.expectEqual(
            @as(?usize, 579),
            exchanges[0].cut,
        );
        if (std.mem.eql(u8, entry.name, "rate-limit.json")) try std.testing.expectEqual(
            @as(u16, 429),
            exchanges[0].status,
        );
        loaded += 1;
    }
    try std.testing.expect(loaded >= 14);
}

test "every zeptos script loads, and the retry scripts keep their failures and the agent scripts their delays" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try std.Io.Dir.cwd().openDir(
        std.testing.io,
        "tests/fixtures/zeptos",
        .{ .iterate = true },
    );
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    while (try it.next(std.testing.io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        const bytes = try dir.readFileAlloc(
            std.testing.io,
            entry.name,
            arena,
            .limited(max_fixture_bytes),
        );
        var at: u32 = 0;
        const exchanges = try load(arena, bytes, &at);
        try std.testing.expect(exchanges.len > 0);
        if (std.mem.eql(u8, entry.name, "retry-429.json")) {
            try std.testing.expectEqual(@as(u16, 429), exchanges[0].status);
            try std.testing.expectEqualStrings("retry-after-ms", exchanges[0].headers[1].name);
            try std.testing.expectEqualStrings("1200", exchanges[0].headers[1].value);
        }
        if (std.mem.eql(u8, entry.name, "retry-cut.json")) try std.testing.expect(
            exchanges[0].cut != null,
        );
        if (std.mem.eql(u8, entry.name, "agents-spawn.json")) try std.testing.expectEqual(
            @as(?usize, 500),
            exchanges[1].delay_ms,
        );
    }
}

test "a routed script answers each body with the first unused exchange that routes it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const script =
        \\[{"when": "child", "request": {"method": "POST", "path": "/v1/messages"}, "response": {"status": 200, "body": "a"}},
        \\ {"unless": "child", "request": {"method": "POST", "path": "/v1/messages"}, "response": {"status": 200, "body": "b"}},
        \\ {"request": {"method": "POST", "path": "/v1/messages"}, "response": {"status": 200, "body": "c"}}]
    ;
    var at: u32 = 0;
    const exchanges = try load(arena_state.allocator(), script, &at);
    try std.testing.expect(
        exchanges[0].routes("the child asks") and !exchanges[0].routes("the root asks"),
    );
    try std.testing.expect(
        !exchanges[1].routes("the child asks") and exchanges[1].routes("the root asks"),
    );
    try std.testing.expect(exchanges[2].routes("the child asks") and exchanges[2].routes("anyone"));
}

test "a repeated script exchange answers every request it routes, and the others answer once" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const script =
        \\[{"when": "root", "request": {"method": "POST", "path": "/v1/messages"}, "response": {"status": 200, "body": "a"}},
        \\ {"when": "child", "repeat": true, "request": {"method": "POST", "path": "/v1/messages"}, "response": {"status": 200, "body": "b"}},
        \\ {"request": {"method": "POST", "path": "/v1/messages"}, "response": {"status": 200, "body": "c"}}]
    ;
    var at: u32 = 0;
    const exchanges = try load(arena_state.allocator(), script, &at);
    var used: [3]bool = @splat(false);
    var answers: [6]u8 = undefined;
    for ([_][]const u8{
        "child",
        "root",
        "child",
        "root",
        "child",
        "root",
    }, &answers) |body, *answer| {
        answer.* = if (pick(exchanges, &used, body)) |e| e.body[0] else '-';
    }
    try std.testing.expectEqualStrings("babcb-", &answers);
}

test "a forward exchange loads without a response, and any other exchange still needs one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var at: u32 = 0;
    const exchanges = try load(arena_state.allocator(),
        \\[{"forward": true, "cut": 300, "request": {"method": "POST", "path": "/v1/messages"}}]
    , &at);
    try std.testing.expect(exchanges[0].forward);
    try std.testing.expectEqual(@as(?usize, 300), exchanges[0].cut);
    try std.testing.expectError(error.FixtureInvalid, load(arena_state.allocator(),
        \\[{"forward": false, "request": {"method": "POST", "path": "/v1/messages"}}]
    , &at));
}

test "a fixture header with a line break is refused, not asserted on" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var at: u32 = 0;
    const bad =
        \\[{"request":{"method":"POST","path":"/v1/messages"},
        \\  "response":{"status":200,"headers":{"x":"a\r\nb"},"body":""}}]
    ;
    try std.testing.expectError(error.FixtureInvalid, load(arena_state.allocator(), bad, &at));
}

test "replay answers request N with exchange N and names each refusal" {
    // A wrong request still uses up its exchange, as Replay.ts does, so the third request meets
    // exchange 2, and the fourth comes after the last.
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const fixture =
        \\[{"request": {"method": "POST", "path": "/v1/messages"}, "response": {"status": 200, "body": "a"}},
        \\ {"request": {"method": "POST", "path": "/v1/messages"}, "response": {"status": 429, "body": "b"}},
        \\ {"socket": true, "request": {"method": "GET", "path": "/v1/responses"}}]
    ;
    var at: u32 = 0;
    var script: Script = try .init(
        arena_state.allocator(),
        try load(arena_state.allocator(), fixture, &at),
    );
    try std.testing.expectEqualStrings(
        "a",
        script.answer(.replay, "POST", "/messages", "").exchange.body,
    );
    try std.testing.expectEqual(
        Answer{ .recorded = 1 },
        script.answer(.replay, "POST", "/v1/responses", ""),
    );
    try std.testing.expectEqual(
        Answer{ .socket = 2 },
        script.answer(.replay, "GET", "/v1/responses", ""),
    );
    try std.testing.expectEqual(
        Answer{ .missing = 3 },
        script.answer(.replay, "POST", "/v1/messages", ""),
    );
}

test "an unrouted script wraps around, and a routed one refuses a body nothing routes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var at: u32 = 0;
    var plain: Script = try .init(arena, try load(arena,
        \\[{"request": {"method": "POST", "path": "/v1/messages"}, "response": {"status": 200, "body": "a"}},
        \\ {"request": {"method": "POST", "path": "/v1/messages"}, "response": {"status": 200, "body": "b"}}]
    , &at));
    var bodies: [3]u8 = undefined;
    for (&bodies) |*b| b.* = plain.answer(.script, "POST", "/v1/messages", "").exchange.body[0];
    try std.testing.expectEqualStrings("aba", &bodies);
    try std.testing.expectEqual(
        Answer.not_provider,
        plain.answer(.script, "GET", "/v1/messages", ""),
    );

    var routed: Script = try .init(arena, try load(arena,
        \\[{"when": "root", "request": {"method": "POST", "path": "/v1/messages"}, "response": {"status": 200, "body": "r"}}]
    , &at));
    try std.testing.expectEqual(
        Answer.unrouted,
        routed.answer(.script, "POST", "/v1/messages", "child"),
    );
    try std.testing.expectEqualStrings(
        "r",
        routed.answer(.script, "POST", "/v1/messages", "root").exchange.body,
    );
    try std.testing.expectEqual(
        Answer.unrouted,
        routed.answer(.script, "POST", "/v1/messages", "root"),
    );

    var empty: Script = try .init(arena, &.{});
    try std.testing.expectEqual(Answer.empty, empty.answer(.script, "POST", "/v1/messages", ""));
}
