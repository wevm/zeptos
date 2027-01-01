//! zeptos-mock: a model provider stand-in for zeptos's tests and benchmarks.
//!
//! `zeptos-mock replay <fixture.json> [--port N] [--record DIR]` answers the Nth request with the Nth
//! recorded exchange and refuses a request that does not match it. `zeptos-mock script <script.json>`
//! answers every provider POST with the next exchange, wrapping around at the end. Every request is
//! checked against the provider contract rules in `contract.zig`, and a request that breaks one is
//! answered 400.
//!
//! `README.md` states the replay behavior: the order
//! rule, the `exchange N recorded M P` and `no recorded exchange for request N` texts, the 400 body
//! shape, and the `stall`, `cut`, `hold` and `unread` fixture fields.
//!
//! With `--issuer`, zeptos-mock is also an OAuth issuer for subscription logins, as
//! `specs/013-login/tla/Login.tla` models one: `POST /v1/oauth/token` redeems
//! the newest refresh token once and rotates both tokens, and a provider request must carry the
//! newest access token as a bearer, or it is answered 401. Generation N holds `access-N` and
//! `refresh-N`, starting at 1. The record files, numbered in arrival order, are the one ordered
//! log of redemptions and requests. `GET /oauth/authorize` starts a sign-in whose code
//! `POST /v1/oauth/token` redeems once against its PKCE challenge, and
//! `POST /v1/oauth/token/revoke` ends the newest generation.
//!
//! With `--jitter SEED`, or `ZEPTOS_MOCK_JITTER=SEED` in the environment, each answer waits a seeded
//! time and its body goes out in seeded pieces with seeded pauses, so a test run under many seeds
//! meets the replies at other split points and timings, and a failing seed replays them.
//!
//! With `--timing`, records carry `at_us` and answers write `res-<n>.json` on the monotonic
//! clock a harness reads, and `--lenient` records a contract violation instead of refusing it, so
//! `zig build metrics` times harnesses the rules were not written for.
//!
//! With `--restarts`, `POST /zeptos-mock/restart` says that the client died and starts again from
//! its store. Each request it then sends again gets the answer it had before, so the crash sweep
//! (`tests/scenarios/sweep.zig`) stops a session anywhere in a fixture.
//!
//! Startup prints one line, `{"port":N}`, to stdout. The process exits when stdin reaches end of
//! file. It binds 127.0.0.1 only and serves one connection at a time with keep-alive.
//!
//! The same source builds `zeptos-sim`, a local model provider for runs that cost nothing, with the
//! build option `sim`. `zeptos-sim forward <base-url>` sends each provider request through `shim.zig`
//! to a local model server, such as Ollama, and streams its answer back. `/zeptos-sim/queue` and
//! `/zeptos-sim/reset` queue exchanges that answer the next provider requests ahead of the mode, so a
//! test scripts a reply or a fault (a status, `cut`, `stall`, `hold`) at any point of a live run.
//! An exchange with `"forward": true` forwards and then applies its `cut` or `stall` to the live
//! bytes. With `--record`, forward mode also writes `fixture.json`, the run so far as a fixture
//! that replay and script mode read. zeptos-mock builds without any of this.

const std = @import("std");
const contract = @import("contract.zig");
const shim = @import("shim.zig");
const exchange = @import("exchange.zig");
const mcp = @import("mcp.zig");
const claude = @import("claude.zig");
const Exchange = exchange.Exchange;
const options = @import("options");
/// The program name in usage and diagnostics.
const program = if (options.sim) "zeptos-sim" else "zeptos-mock";
const Io = std.Io;
const net = std.Io.net;
const http = std.http;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The most bytes of request line and headers one request may send. The connection's read buffer
/// is this size, so a longer head is `error.HttpHeadersOversize` and gets a 431.
const max_head_bytes = 64 * 1024;
/// The most bytes of request body: Anthropic's 32 MB request limit, above the engine's 32 MiB
/// `request_bytes`, so a session near the limit reaches the mock. A longer body gets a 413 and
/// the connection closes.
const max_body_bytes = 33 * 1024 * 1024;
/// The connection's write buffer and the request body's transfer buffer.
const out_buffer_bytes = 64 * 1024;
/// With a jitter seed: the most a reply's head waits, the most bytes in one piece of its body,
/// and the most a piece waits after the one before. A piece of a few bytes splits SSE fields and
/// UTF-8 sequences, and the waits stay short enough for a suite to run a seed in seconds.
const jitter_head_ms = 30;
const jitter_piece_bytes = 64;
const jitter_gap_ms = 4;
const transfer_buffer_bytes = 16 * 1024;
/// What the per-request arena keeps between requests. The rest is returned to the allocator.
const arena_retain_bytes = 1024 * 1024;

const Mode = enum { replay, script, forward, mcp };

/// The value of the first header `name`, lowercase, or null.
fn headerValue(headers: []const http.Header, name: []const u8) ?[]const u8 {
    for (headers) |h| if (std.mem.eql(u8, h.name, name)) return h.value;
    return null;
}

/// The form-decoded value of the first `name` pair in `query`, or null.
fn queryValue(
    arena: std.mem.Allocator,
    query: []const u8,
    name: []const u8,
) error{OutOfMemory}!?[]const u8 {
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq], name)) continue;
        const value = pair[eq + 1 ..];
        const out = try arena.alloc(u8, value.len);
        var len: usize = 0;
        var i: usize = 0;
        while (i < value.len) : (i += 1) {
            out[len] = switch (value[i]) {
                '+' => ' ',
                '%' => if (i + 2 < value.len) escaped: {
                    const byte = std.fmt.parseUnsigned(
                        u8,
                        value[i + 1 .. i + 3],
                        16,
                    ) catch return null;
                    i += 2;
                    break :escaped byte;
                } else return null,
                else => |c| c,
            };
            len += 1;
        }
        return out[0..len];
    }
    return null;
}

const ServeError = error{ Canceled, AcceptFailed };

/// The most connections served at once. Clients keep idle pooled connections open, so serving one
/// at a time deadlocks them. Reaching the cap makes `accept` wait for a slot.
const max_connections = 16;

/// One connection's buffers and arena, allocated at startup and reused.
const Slot = struct {
    in_buffer: [max_head_bytes]u8,
    out_buffer: [out_buffer_bytes]u8,
    transfer_buffer: [transfer_buffer_bytes]u8,
    /// Holds one request's head copy, body, and rule texts. Reset before each request.
    arena: std.heap.ArenaAllocator,
};

const Server = struct {
    io: Io,
    /// Thread-safe. Owns each forwarded request's client and the queue and fixture state.
    gpa: Allocator,
    mode: Mode,
    /// Forward mode: the model server's base URL, such as `http://127.0.0.1:11434`. Empty in
    /// replay and script mode.
    upstream: []const u8 = "",
    /// Forward mode: the model every forwarded body names instead of its own.
    model: ?[]const u8 = null,
    /// zeptos-sim: exchanges posted to `/zeptos-sim/queue`, each with its used flag, all living in
    /// `queue_arena` until `/zeptos-sim/reset`. Guarded by `mutex`.
    queue: std.ArrayList(Exchange) = .empty,
    queue_used: std.ArrayList(bool) = .empty,
    queue_arena: std.heap.ArenaAllocator,
    /// The request bytes queued since the last reset, bounded by `exchange.max_fixture_bytes`.
    queue_bytes: usize = 0,
    /// Forward mode with `--record`: the exchanges of `fixture.json`, comma separated, owned by
    /// `gpa` and bounded by `exchange.max_fixture_bytes`. Guarded by `mutex`.
    saved: std.ArrayList(u8) = .empty,
    /// Replay and script mode's state, guarded by `mutex`.
    script: exchange.Script,
    record: ?Io.Dir,
    slots: *[max_connections]Slot,
    /// When the server started listening, on the monotonic clock. Records time requests from it.
    started: Io.Timestamp,
    /// Guards `script`, `received`, and `free`.
    mutex: Io.Mutex = .init,
    /// Requests received so far, which numbers the record files.
    received: u64 = 0,
    /// Indexes of the slots no connection holds.
    free: [max_connections]u8 = undefined,
    free_len: usize = 0,
    /// Counts free slots, so that `serve` waits when all are taken.
    permits: Io.Semaphore = .{ .permits = max_connections },
    connections: Io.Group = .init,
    /// With `--issuer`, the generation of the newest tokens, guarded by `mutex`. 0 without.
    generation: u32 = 0,
    /// With `--issuer`, the sign-in that `GET /oauth/authorize` started: its PKCE challenge, its
    /// redirect, and the number in its code, which the code grant must match. Guarded by
    /// `mutex`, and `challenge_len` is 0 when none is pending.
    challenge: [64]u8 = undefined,
    challenge_len: usize = 0,
    redirect: [512]u8 = undefined,
    redirect_len: usize = 0,
    code: u64 = 0,
    /// With `--issuer`, the device code polls answered so far. The first is answered 403, as
    /// while the user has not entered the code, and the next grants. Guarded by `mutex`.
    device_polls: u32 = 0,
    /// With `--jitter SEED` or `ZEPTOS_MOCK_JITTER`, the seed that delays and splits each answer.
    jitter: ?u64 = null,
    /// With `--timing`, each record adds `at_us`, the head's arrival on the monotonic clock in
    /// microseconds, which a harness reads with the same clock, and each answered request writes
    /// `res-<n>.json` with the first and last byte of its answer on that clock.
    timing: bool = false,
    /// With `--lenient`, a request that breaks a contract rule is recorded with its violations and
    /// answered as if it broke none, so a harness the rules were not written for still runs.
    lenient: bool = false,
    /// With `--restarts`, the replies that a client reads again after `/zeptos-mock/restart`,
    /// guarded by `mutex`.
    replies: ?exchange.Replies = null,
    /// MCP mode: the fixture and what the server remembers between messages, guarded by `mutex`.
    mcp_fixture: ?*const mcp.Fixture = null,
    mcp_state: mcp.State = .{},

    /// Accepts connections until canceled, each served concurrently in a free slot.
    fn serve(s: *Server, listener: *net.Server) ServeError!void {
        defer s.connections.cancel(s.io);
        for (&s.free, 0..) |*f, i| f.* = @intCast(i);
        s.free_len = max_connections;
        while (true) {
            try s.permits.wait(s.io);
            const stream = listener.accept(s.io) catch |err| {
                s.permits.post(s.io);
                switch (err) {
                    error.Canceled => return error.Canceled,
                    error.ConnectionAborted, error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => continue,
                    else => return error.AcceptFailed,
                }
            };
            s.mutex.lockUncancelable(s.io);
            std.debug.assert(s.free_len > 0);
            s.free_len -= 1;
            const slot = &s.slots[s.free[s.free_len]];
            s.mutex.unlock(s.io);
            s.connections.concurrent(s.io, Server.connection, .{ s, slot, stream }) catch {
                s.log("no thread for another connection, closed it", .{});
                s.release(slot, stream);
            };
        }
    }

    fn release(s: *Server, slot: *Slot, stream: net.Stream) void {
        stream.close(s.io);
        s.mutex.lockUncancelable(s.io);
        s.free[s.free_len] = @intCast(slot - &s.slots[0]);
        s.free_len += 1;
        s.mutex.unlock(s.io);
        s.permits.post(s.io);
    }

    const Connection = struct {
        reader: net.Stream.Reader,
        writer: net.Stream.Writer,
        slot: *Slot,
        /// The current request head's arrival on the monotonic clock, in microseconds.
        at_us: i64 = 0,
        /// When the current request's body was read whole, on the same clock. The time from it
        /// to the answer's first byte is the mock's own: the contract, the route, the record.
        body_us: i64 = 0,

        /// Maps a failed read or write to the end of the connection, or to `error.Canceled`.
        fn failed(c: *const Connection) error{Canceled}!bool {
            if (c.reader.err) |e| if (e == error.Canceled) return error.Canceled;
            if (c.writer.err) |e| if (e == error.Canceled) return error.Canceled;
            return false;
        }

        /// Reads until the client closes, for exchanges that never finish their answer.
        fn waitForClose(c: *Connection) error{Canceled}!bool {
            _ = c.reader.interface.discardRemaining() catch return c.failed();
            return false;
        }
    };

    /// Serves requests on one connection until it closes, then frees its slot.
    fn connection(s: *Server, slot: *Slot, stream: net.Stream) Io.Cancelable!void {
        defer s.release(slot, stream);
        var c: Connection = .{
            .reader = stream.reader(s.io, &slot.in_buffer),
            .writer = stream.writer(s.io, &slot.out_buffer),
            .slot = slot,
        };
        var server = http.Server.init(&c.reader.interface, &c.writer.interface);
        while (true) {
            _ = slot.arena.reset(.{ .retain_with_limit = arena_retain_bytes });
            var request = server.receiveHead() catch |err| switch (err) {
                error.HttpHeadersOversize => {
                    s.log("request head over {d} bytes, answered 431", .{max_head_bytes});
                    return rawReply(&c, "431 Request Header Fields Too Large");
                },
                error.HttpHeadersInvalid => return rawReply(&c, "400 Bad Request"),
                error.HttpConnectionClosing, error.HttpRequestTruncated => return,
                error.ReadFailed => {
                    _ = try c.failed();
                    return;
                },
            };
            const keep = s.handle(&request, &c) catch |err| switch (err) {
                error.WriteFailed, error.ReadFailed => try c.failed(),
                error.HttpExpectationFailed => false,
                error.OutOfMemory => blk: {
                    s.log("out of memory, closed the connection", .{});
                    break :blk false;
                },
                error.Canceled => |e| return e,
            };
            if (!keep) return;
        }
    }

    fn rawReply(c: *Connection, status: []const u8) error{Canceled}!void {
        const w = &c.writer.interface;
        w.print("HTTP/1.1 {s}\r\nconnection: close\r\ncontent-length: 0\r\n\r\n", .{status}) catch {
            _ = try c.failed();
            return;
        };
        w.flush() catch {
            _ = try c.failed();
        };
    }

    const HandleError = error{
        OutOfMemory,
        Canceled,
        WriteFailed,
        ReadFailed,
        HttpExpectationFailed,
    };

    /// Whether the next exchange leaves the request's body unread, which uses the exchange up.
    fn takeUnread(s: *Server) bool {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const exchanges = s.script.exchanges;
        if (s.script.next >= exchanges.len or !exchanges[s.script.next].unread) return false;
        s.script.next += 1;
        return true;
    }

    /// Answers one request. Returns whether the connection stays open for the next.
    fn handle(s: *Server, request: *http.Server.Request, c: *Connection) HandleError!bool {
        const arena = c.slot.arena.allocator();
        // Taken when the head arrives, so a large body does not shift the time between requests.
        const ms = s.started.untilNow(s.io, .awake).toMilliseconds();
        c.at_us = monotonicUs(s.io);
        const method = @tagName(request.head.method);
        // The head's strings point into the read buffer, which reading the body reuses.
        const path = try arena.dupe(u8, request.head.target);
        var headers: std.ArrayList(http.Header) = .empty;
        var it = request.iterateHeaders();
        while (it.next()) |h| try headers.append(arena, .{
            .name = try std.ascii.allocLowerString(arena, h.name),
            .value = try arena.dupe(u8, h.value),
        });

        if (s.mode == .replay and s.takeUnread()) {
            s.mutex.lockUncancelable(s.io);
            const n = s.received;
            s.received += 1;
            s.mutex.unlock(s.io);
            // The record tells a test that the head arrived, so the body is on its way.
            if (s.record) |dir|
                try s.writeRecord(c, dir, n, ms, method, path, headers.items, "", &.{}, null);
            // A read here would make room for the rest of the body. `stop` ends the wait.
            while (true) try s.io.sleep(.fromSeconds(60), .awake);
        }
        if (request.head.content_length) |len| if (len > max_body_bytes) {
            s.log(
                "{s} {s}: body of {d} bytes is over {d}, answered 413",
                .{ method, path, len, max_body_bytes },
            );
            try s.reply(
                c,
                request,
                .payload_too_large,
                "request_too_large",
                "request body is over the " ++ program ++ " limit",
                false,
            );
            return false;
        };
        const body_reader = try request.readerExpectContinue(&c.slot.transfer_buffer);
        const body = body_reader.allocRemaining(
            arena,
            .limited(max_body_bytes),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed => return c.failed(),
            error.StreamTooLong => {
                s.log(
                    "{s} {s}: body is over {d} bytes, answered 413",
                    .{ method, path, max_body_bytes },
                );
                try s.reply(
                    c,
                    request,
                    .payload_too_large,
                    "request_too_large",
                    "request body is over the " ++ program ++ " limit",
                    false,
                );
                return false;
            },
        };
        c.body_us = monotonicUs(s.io);

        if (options.sim and std.mem.startsWith(u8, path, "/zeptos-sim/")) return s.control(
            c,
            request,
            method,
            path,
            body,
        );
        if (s.replies) |*replies| if (std.mem.eql(u8, path, "/zeptos-mock/restart")) {
            {
                s.mutex.lockUncancelable(s.io);
                defer s.mutex.unlock(s.io);
                try replies.restart();
            }
            try request.respond("", .{ .status = .no_content });
            return true;
        };
        if (s.mode == .mcp) return s.mcpAnswer(
            c,
            request,
            .{ .method = method, .path = path, .headers = headers.items, .body = body, .ms = ms },
        );

        // `zeptos-mock` serves no WebSocket. A Responses client that asks for one falls back to HTTPS
        // after a 426.
        if (headerValue(
            headers.items,
            "upgrade",
        )) |upgrade| if (std.ascii.eqlIgnoreCase(upgrade, "websocket")) {
            s.mutex.lockUncancelable(s.io);
            const n = s.received;
            s.received += 1;
            s.mutex.unlock(s.io);
            const why = program ++ " serves no WebSocket, answered 426";
            if (s.record) |dir| try s.writeRecord(
                c,
                dir,
                n,
                ms,
                method,
                path,
                headers.items,
                body,
                &.{},
                why,
            );
            s.log("request {d}: {s} {s}: {s}", .{ n, method, path, why });
            try request.respond("", .{ .status = .upgrade_required, .keep_alive = false });
            return false;
        };
        // A ChatGPT request is compressed with zstd, as `bindings/zig/host/net.zig` sends it. The
        // contract and the record see the decoded body, and the header stays in the record.
        const decoded = if (headerValue(
            headers.items,
            "content-encoding",
        )) |encoding| if (std.ascii.eqlIgnoreCase(encoding, "zstd")) zstd: {
            var in: Io.Reader = .fixed(body);
            var out: Io.Writer.Allocating = .init(arena);
            var stream: std.compress.zstd.Decompress = .init(&in, &.{}, .{});
            _ = stream.reader.streamRemaining(&out.writer) catch {
                s.log("{s} {s}: the zstd body does not decode, answered 400", .{ method, path });
                try s.reply(
                    c,
                    request,
                    .bad_request,
                    "invalid_request_error",
                    "the zstd body does not decode",
                    true,
                );
                return true;
            };
            break :zstd out.written();
        } else body else body;

        if (s.generation > 0) if (try s.issue(
            c,
            request,
            method,
            path,
            headers.items,
            decoded,
            ms,
        )) |keep| return keep;
        const rules = try contract.check(arena, method, path, headers.items, decoded);
        const refuse = rules.len > 0 and !s.lenient;

        // Pick the exchange, or name why there is none.
        var exchange_found: ?*const Exchange = null;
        var mismatch: ?[]const u8 = null;
        // A client that starts again may ask for more than the script holds. It ends at once.
        var mismatch_status: http.Status = if (s.replies == null)
            .internal_server_error
        else
            .bad_request;
        // A queued exchange answers ahead of the mode. Its copy lives in the request's arena, so
        // a reset during the answer frees nothing it reads.
        var queued: Exchange = undefined;
        var forwarding = false;
        s.mutex.lockUncancelable(s.io);
        const n = s.received;
        s.received += 1;
        const provider = std.mem.eql(u8, method, "POST") and exchange.providerPath(path);
        const from_queue = if (!refuse and provider) exchange.pick(
            s.queue.items,
            s.queue_used.items,
            decoded,
        ) else null;
        if (from_queue) |q| {
            queued = q.*;
            queued.body = try arena.dupe(u8, q.body);
            const copies = try arena.alloc(http.Header, q.headers.len);
            for (copies, q.headers) |*copy, h| copy.* = .{
                .name = try arena.dupe(u8, h.name),
                .value = try arena.dupe(u8, h.value),
            };
            queued.headers = copies;
            exchange_found = &queued;
        } else if (!refuse) switch (s.mode) {
            .replay, .script => |mode| switch (if (s.repeated(decoded)) |e|
                exchange.Answer{ .exchange = e }
            else
                s.script.answer(
                    if (mode == .replay) .replay else .script,
                    method,
                    path,
                    decoded,
                )) {
                .exchange => |e| {
                    exchange_found = e;
                    if (s.replies) |*replies| replies.keep(decoded, e) catch
                        fatal(s.io, "out of memory for a reply", .{});
                },
                .missing => |index| mismatch = try arena.print(
                    "no recorded exchange for request {d}",
                    .{index},
                ),
                .socket => |index| mismatch = try arena.print(
                    "exchange {d} recorded a socket, which " ++ program ++ " does not serve",
                    .{index},
                ),
                .recorded => |index| mismatch = try arena.print(
                    "exchange {d} recorded {s} {s}",
                    .{ index, s.script.exchanges[index].method, s.script.exchanges[index].path },
                ),
                .not_provider => {
                    mismatch = "script mode answers only POST requests to a provider path";
                    mismatch_status = .not_found;
                },
                .empty => mismatch = "the script has no exchanges",
                .unrouted => mismatch = "no unused script exchange routes this request",
            },
            .forward => if (provider) {
                forwarding = true;
            } else {
                mismatch = "forward mode answers only POST requests to a provider path";
                mismatch_status = .not_found;
            },
            // MCP mode answers every request in `mcpAnswer` before it reaches the contract.
            .mcp => unreachable,
        };
        if (exchange_found) |e| if (e.forward and s.mode != .forward) {
            mismatch = "a forward exchange answers only in zeptos-sim forward mode";
        };
        s.mutex.unlock(s.io);

        // Record before answering, so a client that has its answer can read the file.
        if (s.record) |dir| try s.writeRecord(
            c,
            dir,
            n,
            ms,
            method,
            path,
            headers.items,
            decoded,
            rules,
            mismatch,
        );

        if (refuse) {
            const message = try arena.print(
                "{s} {s}: {s}",
                .{ method, path, try std.mem.join(arena, ", ", rules) },
            );
            s.log("request {d}: {s}", .{ n, message });
            try s.reply(c, request, .bad_request, "invalid_request_error", message, true);
            return true;
        }
        if (mismatch) |m| {
            const message = try arena.print("{s} {s}: {s}", .{ method, path, m });
            s.log("request {d}: {s}", .{ n, message });
            try s.reply(c, request, mismatch_status, "zeptos_mock_mismatch", message, true);
            return true;
        }

        if (options.sim and forwarding) return s.forward(
            c,
            request,
            path,
            headers.items,
            decoded,
            null,
        );
        const e = exchange_found.?;
        if (e.hold) return c.waitForClose();
        if (e.after) |index| try s.waitAnswered(index);
        if (e.delay_ms) |delay| try s.io.sleep(.fromMilliseconds(@intCast(delay)), .awake);
        if (options.sim and e.forward) return s.forward(
            c,
            request,
            path,
            headers.items,
            decoded,
            e,
        );
        if (e.stall orelse e.cut orelse if (e.ping_ms != null) @as(usize, 0) else null) |limit| {
            // As Node writes a response it never ends: chunked, one chunk, no last chunk.
            const w = request.server.out;
            const status: http.Status = @fromBackingInt(@as(u10, @intCast(e.status)));
            try w.print("HTTP/1.1 {d} {s}\r\n", .{ e.status, status.phrase() orelse "" });
            for (e.headers) |h| try w.print("{s}: {s}\r\n", .{ h.name, h.value });
            try w.writeAll("transfer-encoding: chunked\r\n\r\n");
            const prefix = e.body[0..@min(limit, e.body.len)];
            if (prefix.len > 0) try w.print("{x}\r\n{s}\r\n", .{ prefix.len, prefix });
            try w.flush();
            if (e.ping_ms) |every| return s.ping(w, every);
            if (e.stall != null) return c.waitForClose();
            return false;
        }
        defer s.markAnswered(e);
        if (s.jitter) |seed| return s.jittered(c, request, e, seed, n);
        const first_us = monotonicUs(s.io);
        try request.respond(e.body, .{
            .status = @fromBackingInt(@as(u10, @intCast(e.status))),
            .extra_headers = e.headers,
        });
        if (s.timing) if (s.record) |dir| s.writeTiming(c, dir, n, first_us, monotonicUs(s.io));
        return true;
    }

    /// Waits until the routed script's exchange `index` has answered, at most 10 s, so a run that
    /// never asks for it ends and shows what it did instead.
    fn waitAnswered(s: *Server, index: usize) Io.Cancelable!void {
        for (0..1000) |_| {
            s.mutex.lockUncancelable(s.io);
            const done = index >= s.script.answered.len or s.script.answered[index];
            s.mutex.unlock(s.io);
            if (done) return;
            try s.io.sleep(.fromMilliseconds(10), .awake);
        }
        s.log("exchange {d} did not answer within 10 s", .{index});
    }

    /// Lets the exchanges after `e` answer. A queued exchange is a copy outside the script.
    fn markAnswered(s: *Server, e: *const Exchange) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        for (s.script.exchanges, 0..) |*own, i| {
            if (own == e and i < s.script.answered.len) s.script.answered[i] = true;
        }
    }

    /// Sends an SSE `ping` event every `ms` milliseconds until a write fails, because the client
    /// closed the connection.
    fn ping(s: *Server, w: *Io.Writer, ms: usize) Io.Cancelable!bool {
        const event = "event: ping\ndata: {\"type\": \"ping\"}\n\n";
        while (true) {
            try s.io.sleep(.fromMilliseconds(@intCast(ms)), .awake);
            w.print("{x}\r\n{s}\r\n", .{ event.len, event }) catch return false;
            w.flush() catch return false;
        }
    }

    const McpRequest = struct {
        method: []const u8,
        path: []const u8,
        headers: []const http.Header,
        body: []const u8,
        ms: i64,
    };

    /// MCP mode over Streamable HTTP: answers a POST to `/mcp` from the fixture, as JSON or as
    /// server-sent events, the way the reference server answered it. A GET or DELETE is answered
    /// 405, which the specification allows a server that opens no stream and ends no session.
    fn mcpAnswer(
        s: *Server,
        c: *Connection,
        request: *http.Server.Request,
        r: McpRequest,
    ) HandleError!bool {
        const arena = c.slot.arena.allocator();
        const path = r.path[0 .. std.mem.findScalar(u8, r.path, '?') orelse r.path.len];
        const post = std.mem.eql(u8, r.method, "POST");
        s.mutex.lockUncancelable(s.io);
        const n = s.received;
        s.received += 1;
        const answered: ?mcp.Reply = if (post and std.mem.eql(u8, path, "/mcp"))
            try mcp.answer(
                arena,
                s.mcp_fixture.?,
                &s.mcp_state,
                .{ .body = r.body, .headers = r.headers },
                s.lenient,
            )
        else
            null;
        s.mutex.unlock(s.io);
        const answer = answered orelse {
            const why = if (post) "MCP mode serves POST /mcp only" else "MCP mode opens no " ++
                "stream and ends no session, answered 405";
            if (s.record) |dir| try s.writeRecord(
                c,
                dir,
                n,
                r.ms,
                r.method,
                r.path,
                r.headers,
                r.body,
                &.{},
                why,
            );
            s.log("request {d}: {s} {s}: {s}", .{ n, r.method, r.path, why });
            try request.respond(
                "",
                .{
                    .status = if (post) .not_found else .method_not_allowed,
                    .extra_headers = &.{.{ .name = "allow", .value = "POST" }},
                },
            );
            return true;
        };
        std.debug.assert(answer.status >= 200);
        if (s.record) |dir| try s.writeRecord(
            c,
            dir,
            n,
            r.ms,
            r.method,
            r.path,
            r.headers,
            r.body,
            answer.violations,
            answer.mismatch,
        );
        if (answer.violations.len > 0 or answer.mismatch != null) s.log(
            "request {d}: {s}",
            .{ n, answer.messages[answer.messages.len - 1] },
        );
        var headers: std.ArrayList(http.Header) = .empty;
        if (answer.content_type) |t| try headers.append(
            arena,
            .{ .name = "content-type", .value = t },
        );
        if (answer.session) |id| try headers.append(
            arena,
            .{ .name = "mcp-session-id", .value = id },
        );
        const sse = answer.content_type != null and std.mem.startsWith(
            u8,
            answer.content_type.?,
            "text/event-stream",
        );
        if (answer.delay_ms > 0) try s.io.sleep(.fromMilliseconds(answer.delay_ms), .awake);
        const respond: std.http.Server.Request.RespondOptions = .{
            .status = @fromBackingInt(@as(u10, @intCast(answer.status))),
            .extra_headers = headers.items,
        };
        if (answer.repeat > 1) {
            var chunk: [transfer_buffer_bytes]u8 = undefined;
            var stream = try request.respondStreaming(&chunk, .{ .respond_options = respond });
            for (0..answer.repeat) |i| {
                if (i > 0) try s.io.sleep(.fromMilliseconds(answer.every_ms), .awake);
                try stream.writer.writeAll(answer.raw orelse "");
                try stream.flush();
            }
            try stream.end();
            return true;
        }
        var out: Io.Writer.Allocating = .init(arena);
        if (answer.raw) |raw| {
            try out.writer.writeAll(raw);
        } else if (sse) {
            for (answer.messages) |m| try out.writer.print("event: message\ndata: {s}\n\n", .{m});
        } else if (answer.messages.len > 0) {
            // A JSON body holds one message, and the server sent its notifications only on streams.
            try out.writer.writeAll(answer.messages[answer.messages.len - 1]);
        }
        try request.respond(out.written(), respond);
        return true;
    }

    /// Writes `res-<n>.json`: when the answer's first byte was handed to the socket and when its
    /// last byte was flushed, on the clock of `at_us`. A failed write is logged and dropped.
    fn writeTiming(
        s: *Server,
        c: *Connection,
        dir: Io.Dir,
        n: u64,
        first_us: i64,
        last_us: i64,
    ) void {
        var buffer: [128]u8 = undefined;
        var name_buffer: [32]u8 = undefined;
        const data = std.fmt.bufPrint(
            &buffer,
            "{{\"body_us\":{d},\"first_us\":{d},\"last_us\":{d}}}\n",
            .{ c.body_us, first_us, last_us },
        ) catch unreachable;
        const name = std.fmt.bufPrint(&name_buffer, "res-{d}.json", .{n}) catch unreachable;
        dir.writeFile(s.io, .{ .sub_path = name, .data = data }) catch |err|
            s.log("cannot write timing {s}: {t}", .{ name, err });
    }

    /// Answers with `e` after a seeded delay, its body in seeded pieces with a seeded pause
    /// before each, so a client meets the reply's bytes at other times and split points on each
    /// seed. The draws depend only on the seed and the request's number, so a seed replays the
    /// same timing for the same arrival order.
    /// The answer that a restarted client had to the same request, or null.
    fn repeated(s: *Server, body: []const u8) ?*const exchange.Exchange {
        const replies = if (s.replies) |*r| r else return null;
        return replies.repeat(body);
    }

    fn jittered(
        s: *Server,
        c: *Connection,
        request: *http.Server.Request,
        e: *const Exchange,
        seed: u64,
        n: u64,
    ) HandleError!bool {
        var prng: std.Random.DefaultPrng = .init(seed ^ (n +% 1) *% 0x9e3779b97f4a7c15);
        const r = prng.random();
        const pause = struct {
            fn at(io: Io, ms: u64) error{Canceled}!void {
                if (ms > 0) try io.sleep(.fromMilliseconds(@intCast(ms)), .awake);
            }
        }.at;
        try pause(s.io, r.uintLessThan(u64, jitter_head_ms));
        const w = request.server.out;
        const status: http.Status = @fromBackingInt(@as(u10, @intCast(e.status)));
        try w.print("HTTP/1.1 {d} {s}\r\n", .{ e.status, status.phrase() orelse "" });
        for (e.headers) |h| try w.print("{s}: {s}\r\n", .{ h.name, h.value });
        try w.print("content-length: {d}\r\n\r\n", .{e.body.len});
        var at: usize = 0;
        while (at < e.body.len) {
            const piece = @min(e.body.len - at, 1 + r.uintLessThan(usize, jitter_piece_bytes));
            try w.writeAll(e.body[at..][0..piece]);
            try w.flush();
            at += piece;
            if (at < e.body.len) try pause(s.io, r.uintLessThan(u64, jitter_gap_ms));
        }
        try w.flush();
        _ = c;
        return true;
    }

    /// Codex CLI's device code endpoints: `usercode` issues `CODE-1`, and `token` answers 403
    /// once and then grants a code with its verifier, whose challenge and the redirect
    /// `http://<host>/deviceauth/callback` the code grant must then match.
    fn device(
        s: *Server,
        c: *Connection,
        request: *http.Server.Request,
        bare: []const u8,
        headers: []const http.Header,
        body: []const u8,
        ms: i64,
    ) HandleError!bool {
        const arena = c.slot.arena.allocator();
        const verifier = "device-verifier-0123456789abcdefghijklmnopqrstuvwxyz";
        const Poll = struct { device_auth_id: []const u8 = "", user_code: []const u8 = "" };
        const poll = std.json.parseFromSliceLeaky(
            Poll,
            arena,
            body,
            .{ .ignore_unknown_fields = true },
        ) catch Poll{};
        s.mutex.lockUncancelable(s.io);
        const n = s.received;
        s.received += 1;
        var status: http.Status = .ok;
        var answer: []const u8 = "{}";
        var refused: ?[]const u8 = null;
        if (std.mem.eql(u8, bare, "/api/accounts/deviceauth/usercode")) {
            s.device_polls = 0;
            answer = "{\"device_auth_id\":\"dev-1\",\"user_code\":\"CODE-1\",\"interval\":\"1\"}";
        } else if (!std.mem.eql(u8, bare, "/api/accounts/deviceauth/token")) {
            status = .not_found;
            refused = "no such device endpoint";
        } else if (!std.mem.eql(u8, poll.device_auth_id, "dev-1") or
            !std.mem.eql(u8, poll.user_code, "CODE-1"))
        {
            status = .bad_request;
            refused = "the poll names another device code";
        } else if (s.device_polls == 0) {
            s.device_polls += 1;
            status = .forbidden;
            answer = "{\"error\":\"authorization_pending\"}";
        } else {
            s.device_polls += 1;
            var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
            _ = std.base64.url_safe_no_pad.Encoder.encode(s.challenge[0..43], &digest);
            s.challenge_len = 43;
            const redirect = try arena.print(
                "http://{s}/deviceauth/callback",
                .{headerValue(headers, "host") orelse ""},
            );
            @memcpy(s.redirect[0..redirect.len], redirect);
            s.redirect_len = redirect.len;
            s.code = n;
            answer = try arena.print(
                "{{\"authorization_code\":\"code-{d}\",\"code_challenge\":\"\",\"code_verifier\":" ++
                    "\"{s}\"}}",
                .{ n, verifier },
            );
        }
        s.mutex.unlock(s.io);
        if (s.record) |dir| try s.writeRecord(
            c,
            dir,
            n,
            ms,
            "POST",
            bare,
            headers,
            body,
            &.{},
            refused,
        );
        if (refused) |why| s.log("request {d}: POST {s}: {s}", .{ n, bare, why });
        try request.respond(answer, .{
            .status = status,
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        });
        return true;
    }

    /// The issuer's part of a request: redeems a refresh token, or answers 401 to a provider
    /// request without the newest access token. Null when the request goes on to the script.
    fn issue(
        s: *Server,
        c: *Connection,
        request: *http.Server.Request,
        method: []const u8,
        path: []const u8,
        headers: []const http.Header,
        body: []const u8,
        ms: i64,
    ) HandleError!?bool {
        const arena = c.slot.arena.allocator();
        const bare = exchange.stripQuery(path);
        if (std.mem.eql(u8, method, "POST") and std.mem.startsWith(
            u8,
            bare,
            "/api/accounts/deviceauth/",
        )) return try s.device(c, request, bare, headers, body, ms);
        const token_path = std.mem.eql(
            u8,
            method,
            "POST",
        ) and std.mem.eql(u8, bare, "/v1/oauth/token");
        const revoke_path = std.mem.eql(
            u8,
            method,
            "POST",
        ) and std.mem.eql(u8, bare, "/v1/oauth/token/revoke");
        const authorize_path = std.mem.eql(
            u8,
            method,
            "GET",
        ) and std.mem.eql(u8, bare, "/oauth/authorize");
        if (!token_path and !revoke_path and !authorize_path and !(std.mem.eql(
            u8,
            method,
            "POST",
        ) and exchange.providerPath(path))) return null;
        s.mutex.lockUncancelable(s.io);
        const n = s.received;
        const generation = s.generation;
        var rotated = false;
        // A ChatGPT code grant, form-encoded, whose answer carries an ID token.
        var form = false;
        var refused: ?[]const u8 = null;
        var location: ?[]const u8 = null;
        if (authorize_path) {
            const query = if (std.mem.findScalar(u8, path, '?')) |q| path[q + 1 ..] else "";
            const redirect = try queryValue(arena, query, "redirect_uri") orelse "";
            const challenge = try queryValue(arena, query, "code_challenge") orelse "";
            const state = try queryValue(arena, query, "state") orelse "";
            if (!std.mem.eql(u8, try queryValue(arena, query, "response_type") orelse "", "code")) {
                refused = "response_type is not code";
            } else if (!std.mem.eql(
                u8,
                try queryValue(arena, query, "code_challenge_method") orelse "",
                "S256",
            )) {
                refused = "code_challenge_method is not S256";
            } else if (challenge.len != 43 or redirect.len == 0 or redirect.len > s.redirect.len or
                state.len == 0)
            {
                refused = "the challenge, redirect, or state is missing";
            } else {
                @memcpy(s.challenge[0..challenge.len], challenge);
                s.challenge_len = challenge.len;
                @memcpy(s.redirect[0..redirect.len], redirect);
                s.redirect_len = redirect.len;
                s.code = n;
                location = try arena.print("{s}?code=code-{d}&state={s}", .{ redirect, n, state });
            }
        } else if (token_path) {
            const Grant = struct { grant_type: []const u8 = "", refresh_token: []const u8 =
                "",
                code: []const u8 = "", redirect_uri: []const u8 = "", code_verifier: []const u8 =
                    "" };
            form = body.len > 0 and body[0] != '{';
            const grant = if (form) Grant{
                .grant_type = try queryValue(arena, body, "grant_type") orelse "",
                .code = try queryValue(arena, body, "code") orelse "",
                .redirect_uri = try queryValue(arena, body, "redirect_uri") orelse "",
                .code_verifier = try queryValue(arena, body, "code_verifier") orelse "",
            } else std.json.parseFromSliceLeaky(
                Grant,
                arena,
                body,
                .{ .ignore_unknown_fields = true },
            ) catch Grant{};
            if (form and !std.mem.eql(
                u8,
                grant.grant_type,
                "authorization_code",
            )) refused = "a form body carries only a code grant";
            if (refused != null) {} else if (std.mem.eql(
                u8,
                grant.grant_type,
                "authorization_code",
            )) {
                var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(grant.code_verifier, &digest, .{});
                var challenge: [43]u8 = undefined;
                _ = std.base64.url_safe_no_pad.Encoder.encode(&challenge, &digest);
                if (s.challenge_len == 0 or !std.mem.eql(
                    u8,
                    grant.code,
                    try arena.print("code-{d}", .{s.code}),
                )) {
                    refused = "the code is not the pending sign-in's";
                } else if (!std.mem.eql(u8, grant.redirect_uri, s.redirect[0..s.redirect_len])) {
                    refused = "the redirect_uri is not the sign-in's";
                } else if (!std.mem.eql(u8, &challenge, s.challenge[0..s.challenge_len])) {
                    refused = "the code_verifier does not match the code_challenge";
                } else {
                    s.challenge_len = 0;
                    s.generation += 1;
                    rotated = true;
                }
            } else if (!std.mem.eql(u8, grant.grant_type, "refresh_token")) {
                refused = "the grant is neither refresh_token nor authorization_code";
            } else if (!std.mem.eql(
                u8,
                grant.refresh_token,
                try arena.print("refresh-{d}", .{generation}),
            )) {
                refused = "the refresh token is not the newest";
            } else {
                s.generation += 1;
                rotated = true;
            }
        } else if (revoke_path) {
            const Revoke = struct { token: []const u8 = "" };
            const revoke = std.json.parseFromSliceLeaky(
                Revoke,
                arena,
                body,
                .{ .ignore_unknown_fields = true },
            ) catch Revoke{};
            // Revoking the newest refresh token ends its generation, so no token of it works.
            if (std.mem.eql(
                u8,
                revoke.token,
                try arena.print("refresh-{d}", .{generation}),
            )) s.generation += 1 else refused = "the token is not the newest refresh token";
        } else {
            const want = try arena.print("Bearer access-{d}", .{generation});
            const got = for (headers) |h| {
                if (std.mem.eql(u8, h.name, "authorization")) break h.value;
            } else "";
            if (std.mem.eql(u8, got, want)) {
                s.mutex.unlock(s.io);
                return null;
            }
            refused = "the access token is not the newest";
        }
        s.received += 1;
        s.mutex.unlock(s.io);

        if (s.record) |dir| try s.writeRecord(
            c,
            dir,
            n,
            ms,
            method,
            path,
            headers,
            body,
            &.{},
            refused,
        );
        if (location) |to| {
            try request.respond(
                "",
                .{ .status = .found, .extra_headers = &.{.{ .name = "location", .value = to }} },
            );
            return true;
        }
        // RFC 7009: a revocation answers 200 whether or not the token was live.
        if (revoke_path) {
            if (refused) |why| s.log("request {d}: {s} {s}: {s}", .{ n, method, path, why });
            try request.respond(
                "{}",
                .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} },
            );
            return true;
        }
        if (rotated and form) {
            // The `id_token` claims: the account under `https://api.openai.com/auth`. zeptos never
            // checks the signature.
            const claims = "{\"email\":\"user@example.com\",\"https://api.openai.com/auth\":{\"c" ++
                "hatgpt_account_id\":\"acct-1\",\"chatgpt_plan_type\":\"plus\"}}";
            var payload: [std.base64.url_safe_no_pad.Encoder.calcSize(claims.len)]u8 = undefined;
            _ = std.base64.url_safe_no_pad.Encoder.encode(&payload, claims);
            const answer = try arena.print(
                "{{\"id_token\":\"eyJhbGciOiJub25lIn0.{s}.sig\",\"access_token\":\"access-{d}\"," ++
                    "\"refresh_token\":\"refresh-{d}\",\"expires_in\":3600}}",
                .{ &payload, generation + 1, generation + 1 },
            );
            try request.respond(
                answer,
                .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} },
            );
            return true;
        }
        if (rotated) {
            const answer = try arena.print(
                "{{\"access_token\":\"access-{d}\",\"refresh_token\":\"refresh-{d}\",\"expires_i" ++
                    "n\":3600,\"token_type\":\"Bearer\",\"scope\":\"user:profile user:inference " ++
                    "user:sessions:claude_code\"}}",
                .{ generation + 1, generation + 1 },
            );
            try request.respond(
                answer,
                .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} },
            );
            return true;
        }
        s.log("request {d}: {s} {s}: {s}", .{ n, method, path, refused.? });
        if (token_path or authorize_path) {
            try request.respond("{\"error\":\"invalid_grant\",\"error_description\":\"refresh " ++
                "token is invalid\"}", .{
                .status = .bad_request,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            });
            return true;
        }
        try s.reply(
            c,
            request,
            .unauthorized,
            "authentication_error",
            "invalid bearer token",
            true,
        );
        return true;
    }

    /// zeptos-sim's control endpoints. `POST /zeptos-sim/queue` appends the exchanges of a fixture body to the
    /// queue, `POST /zeptos-sim/reset` empties it, and `GET /zeptos-sim/queue` reads it. Each answers
    /// `{"queued":N}`, the queued exchanges that can still answer.
    fn control(
        s: *Server,
        c: *Connection,
        request: *http.Server.Request,
        method: []const u8,
        path: []const u8,
        body: []const u8,
    ) HandleError!bool {
        const arena = c.slot.arena.allocator();
        const bare = exchange.stripQuery(path);
        const post = std.mem.eql(u8, method, "POST");
        if (post and std.mem.eql(u8, bare, "/zeptos-sim/queue")) {
            // Parse once in the request's arena, so a bad body leaves nothing in the queue's.
            var at: u32 = 0;
            const checked = exchange.load(arena, body, &at) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FixtureInvalid => {
                    try s.reply(
                        c,
                        request,
                        .bad_request,
                        "invalid_request_error",
                        try arena.print("exchange {d} is invalid", .{at}),
                        true,
                    );
                    return true;
                },
            };
            for (checked, 0..) |e, i| if (e.socket) {
                try s.reply(
                    c,
                    request,
                    .bad_request,
                    "invalid_request_error",
                    try arena.print("exchange {d} is a socket, which zeptos-sim does not serve", .{i}),
                    true,
                );
                return true;
            };
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            if (s.queue_bytes + body.len > exchange.max_fixture_bytes) {
                try s.reply(
                    c,
                    request,
                    .payload_too_large,
                    "request_too_large",
                    "the queue is over the zeptos-sim limit",
                    true,
                );
                return true;
            }
            const queue_arena = s.queue_arena.allocator();
            const added = exchange.load(
                queue_arena,
                try queue_arena.dupe(u8, body),
                &at,
            ) catch return error.OutOfMemory;
            try s.queue.appendSlice(queue_arena, added);
            try s.queue_used.appendNTimes(queue_arena, false, added.len);
            s.queue_bytes += body.len;
            return s.queueReply(c, request);
        }
        if (post and std.mem.eql(u8, bare, "/zeptos-sim/reset")) {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            _ = s.queue_arena.reset(.free_all);
            s.queue = .empty;
            s.queue_used = .empty;
            s.queue_bytes = 0;
            return s.queueReply(c, request);
        }
        if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, bare, "/zeptos-sim/queue")) {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            return s.queueReply(c, request);
        }
        try s.reply(
            c,
            request,
            .not_found,
            "zeptos_mock_mismatch",
            try arena.print("{s} {s}: no such zeptos-sim endpoint", .{ method, path }),
            true,
        );
        return true;
    }

    /// Answers `{"queued":N}`. The caller holds `mutex`.
    fn queueReply(s: *Server, c: *Connection, request: *http.Server.Request) HandleError!bool {
        var left: usize = 0;
        for (s.queue_used.items) |used| left += @intFromBool(!used);
        const text = try c.slot.arena.allocator().print("{{\"queued\":{d}}}", .{left});
        try request.respond(
            text,
            .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} },
        );
        return true;
    }

    /// Sends a provider request through the shim to the upstream and streams its answer back,
    /// with its status and content type. The upstream gets the client's headers, such as
    /// `anthropic-version` and `anthropic-beta`, without credentials, hop-by-hop headers, or the
    /// body encoding, since the body goes decoded. `fault`, a forward exchange, stops the answer
    /// after its `cut` or `stall` bytes, as a replayed exchange does. A failed upstream is
    /// answered 502.
    fn forward(
        s: *Server,
        c: *Connection,
        request: *http.Server.Request,
        path: []const u8,
        headers: []const http.Header,
        body: []const u8,
        fault: ?*const Exchange,
    ) HandleError!bool {
        const arena = c.slot.arena.allocator();
        var passed: std.ArrayList(http.Header) = .empty;
        for (headers) |h| {
            const dropped = for ([_][]const u8{
                "authorization", "x-api-key",         "cookie",           "proxy-authorization", "host",       "content-length",
                "content-type",  "transfer-encoding", "content-encoding", "accept-encoding",     "connection", "keep-alive",
                "upgrade",       "expect",            "te",               "user-agent",
            }) |name| {
                if (std.mem.eql(u8, h.name, name)) break true;
            } else false;
            if (!dropped) try passed.append(arena, h);
        }
        // `providerPath` held.
        const url = (try shim.target(arena, s.upstream, path)) orelse unreachable;
        const sent = try arena.dupe(u8, try shim.rewrite(arena, path, body, s.model));
        const uri = std.Uri.parse(url) catch {
            try s.reply(
                c,
                request,
                .bad_gateway,
                "api_error",
                try arena.print("zeptos-sim: the upstream URL {s} does not parse", .{url}),
                true,
            );
            return true;
        };

        var client: http.Client = .{ .allocator = s.gpa, .io = s.io };
        defer client.deinit();
        var upstream = client.request(.POST, uri, .{
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = passed.items,
            .redirect_behavior = .unhandled,
            .keep_alive = false,
        }) catch |err| return s.upstreamFailed(c, request, url, @errorName(err));
        defer upstream.deinit();
        upstream.transfer_encoding = .{ .content_length = sent.len };
        upstream.sendBodyComplete(
            sent,
        ) catch |err| return s.upstreamFailed(c, request, url, @errorName(err));
        var response = upstream.receiveHead(
            &.{},
        ) catch |err| return s.upstreamFailed(c, request, url, @errorName(err));
        const status = response.head.status;
        // The head's strings live until `reader`.
        const content_type = try arena.dupe(
            u8,
            response.head.content_type orelse "application/json",
        );
        const reader = response.reader(&c.slot.transfer_buffer);

        var buffer: [256]u8 = undefined;
        var out = try request.respondStreaming(&buffer, .{ .respond_options = .{
            .status = status,
            .extra_headers = &.{.{ .name = "content-type", .value = content_type }},
        } });
        const limit: ?usize = if (fault) |f| f.stall orelse f.cut else null;
        var saved: ?std.ArrayList(u8) = if (s.record != null and fault == null) .empty else null;
        var written: usize = 0;
        var chunk: [transfer_buffer_bytes]u8 = undefined;
        while (true) {
            if (limit) |l| if (written >= l) break;
            var got = readSome(reader, &chunk) catch {
                // The upstream cut its answer, so the client sees the same cut.
                try out.flush();
                return false;
            };
            if (got == 0) break;
            if (limit) |l| got = @min(got, l - written);
            try out.writer.writeAll(chunk[0..got]);
            try out.writer.flush();
            try out.flush();
            written += got;
            if (saved) |*list| try list.appendSlice(arena, chunk[0..got]);
        }
        if (fault) |f| {
            if (f.stall != null) return c.waitForClose();
            if (f.cut != null) return false;
        }
        try out.end();
        if (saved) |list| s.save(path, @backingInt(status), content_type, list.items);
        return true;
    }

    fn upstreamFailed(
        s: *Server,
        c: *Connection,
        request: *http.Server.Request,
        url: []const u8,
        why: []const u8,
    ) HandleError!bool {
        const message = try c.slot.arena.allocator().print(
            "zeptos-sim: the upstream {s} failed: {s}",
            .{ url, why },
        );
        s.log("{s}", .{message});
        try s.reply(c, request, .bad_gateway, "api_error", message, true);
        return true;
    }

    /// Appends a forwarded exchange to `fixture.json` in the record directory and rewrites the
    /// file, so it holds the run so far as a fixture. Past `exchange.max_fixture_bytes` it stops
    /// growing.
    fn save(
        s: *Server,
        path: []const u8,
        status: u16,
        content_type: []const u8,
        body: []const u8,
    ) void {
        var item: Io.Writer.Allocating = .init(s.gpa);
        defer item.deinit();
        var j: std.json.Stringify = .{ .writer = &item.writer };
        j.write(.{
            .request = .{ .method = "POST", .path = path },
            .response = .{
                .status = status,
                .headers = .{ .@"content-type" = content_type },
                .body = body,
            },
        }) catch return s.log("cannot save exchange for {s}: out of memory", .{path});

        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.saved.items.len + item.written().len + 2 > exchange.max_fixture_bytes) return s.log(
            "fixture.json is full, did not save {s}",
            .{path},
        );
        if (s.saved.items.len > 0) s.saved.appendSlice(
            s.gpa,
            ",\n",
        ) catch return s.log("cannot save exchange for {s}: out of memory", .{path});
        s.saved.appendSlice(
            s.gpa,
            item.written(),
        ) catch return s.log("cannot save exchange for {s}: out of memory", .{path});
        var file: Io.Writer.Allocating = .init(s.gpa);
        defer file.deinit();
        file.writer.print(
            "[\n{s}\n]\n",
            .{s.saved.items},
        ) catch return s.log("cannot save exchange for {s}: out of memory", .{path});
        s.record.?.writeFile(
            s.io,
            .{ .sub_path = "fixture.json", .data = file.written() },
        ) catch |err|
            s.log("cannot write fixture.json: {t}", .{err});
    }

    /// Answers with a JSON error body in the shape of `Replay.ts`.
    fn reply(
        s: *Server,
        c: *Connection,
        request: *http.Server.Request,
        status: http.Status,
        kind: []const u8,
        message: []const u8,
        keep_alive: bool,
    ) error{ OutOfMemory, WriteFailed, HttpExpectationFailed }!void {
        _ = s;
        const arena = c.slot.arena.allocator();
        var out: Io.Writer.Allocating = .init(arena);
        var j: std.json.Stringify = .{ .writer = &out.writer };
        writeError(&j, kind, message) catch return error.OutOfMemory;
        try request.respond(out.written(), .{
            .status = status,
            .keep_alive = keep_alive,
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        });
    }

    fn writeError(
        j: *std.json.Stringify,
        kind: []const u8,
        message: []const u8,
    ) std.json.Stringify.Error!void {
        try j.beginObject();
        try j.objectField("error");
        try j.beginObject();
        try j.objectField("message");
        try j.write(message);
        try j.objectField("type");
        try j.write(kind);
        try j.endObject();
        try j.objectField("type");
        try j.write("error");
        try j.endObject();
    }

    /// Writes `req-<n>.json`: `{body, headers, method, mismatch?, ms, path, violations?}` with the
    /// raw body string. Repeated headers join with ", " and credentials are redacted.
    fn writeRecord(
        s: *Server,
        c: *Connection,
        dir: Io.Dir,
        n: u64,
        ms: i64,
        method: []const u8,
        path: []const u8,
        headers: []const http.Header,
        body: []const u8,
        rules: []const []const u8,
        mismatch: ?[]const u8,
    ) error{OutOfMemory}!void {
        const arena = c.slot.arena.allocator();
        var out: Io.Writer.Allocating = .init(arena);
        var j: std.json.Stringify = .{
            .writer = &out.writer,
            .options = .{ .whitespace = .indent_2 },
        };
        const at_us: ?i64 = if (s.timing) c.at_us else null;
        writeRecordJson(
            &j,
            arena,
            at_us,
            ms,
            method,
            path,
            headers,
            body,
            rules,
            mismatch,
        ) catch return error.OutOfMemory;
        out.writer.writeByte('\n') catch return error.OutOfMemory;
        const name = try arena.print("req-{d}.json", .{n});
        dir.writeFile(s.io, .{ .sub_path = name, .data = out.written() }) catch |err|
            s.log("cannot write record {s}: {t}", .{ name, err });
    }

    fn writeRecordJson(
        j: *std.json.Stringify,
        arena: Allocator,
        at_us: ?i64,
        ms: i64,
        method: []const u8,
        path: []const u8,
        headers: []const http.Header,
        body: []const u8,
        rules: []const []const u8,
        mismatch: ?[]const u8,
    ) (std.json.Stringify.Error || error{OutOfMemory})!void {
        try j.beginObject();
        if (at_us) |at| {
            try j.objectField("at_us");
            try j.write(at);
        }
        try j.objectField("body");
        try j.write(body);
        try j.objectField("headers");
        try j.beginObject();
        for (headers, 0..) |h, i| {
            const seen = for (headers[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.name, h.name)) break true;
            } else false;
            if (seen) continue;
            var value: []const u8 = h.value;
            for (headers[i + 1 ..]) |later| if (std.mem.eql(u8, later.name, h.name)) {
                value = try arena.print("{s}, {s}", .{ value, later.value });
            };
            for ([_][]const u8{
                "authorization",
                "x-api-key",
                "x-goog-api-key",
                "cookie",
                "proxy-authorization",
            }) |secret|
                if (std.mem.eql(u8, h.name, secret)) {
                    value = "<redacted>";
                };
            try j.objectField(h.name);
            try j.write(value);
        }
        try j.endObject();
        try j.objectField("method");
        try j.write(method);
        if (mismatch) |m| {
            try j.objectField("mismatch");
            try j.write(m);
        }
        try j.objectField("ms");
        try j.write(ms);
        try j.objectField("path");
        try j.write(path);
        if (rules.len > 0) {
            try j.objectField("violations");
            try j.write(rules);
        }
        try j.endObject();
    }

    /// Writes one line to stderr. A failed write is dropped: stderr is diagnostics only.
    fn log(s: *Server, comptime format: []const u8, args: anytype) void {
        var buffer: [4096]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, program ++ ": " ++ format ++ "\n", args) catch blk: {
            buffer[buffer.len - 4 ..].* = "...\n".*;
            break :blk &buffer;
        };
        Io.File.stderr().writeStreamingAll(s.io, line) catch {};
    }
};

/// Now on the monotonic clock in microseconds: `CLOCK_MONOTONIC` on Linux, which a harness's
/// runner reads too, so its times and the records' line up without an offset.
fn monotonicUs(io: Io) i64 {
    return @intCast(@divTrunc(Io.Timestamp.now(io, .awake).nanoseconds, 1000));
}

/// Reads at least one byte, or zero at the end of the body, as the host's `readSome` does.
fn readSome(reader: *Io.Reader, buffer: []u8) Io.Reader.Error!usize {
    var vec: [1][]u8 = .{buffer};
    while (true) {
        const n = reader.readVec(&vec) catch |err| switch (err) {
            error.EndOfStream => return 0,
            else => return err,
        };
        if (n > 0) return n;
    }
}

/// MCP mode over stdio: answers each line of stdin with the fixture's lines on stdout until stdin
/// closes. Records each message as `req-<n>.json` with method `MESSAGE` and path `stdio`.
fn mcpStdio(
    io: Io,
    gpa: Allocator,
    fixture: *const mcp.Fixture,
    record: ?Io.Dir,
    lenient: bool,
) !void {
    std.debug.assert(!fixture.http);
    var state: mcp.State = .{};
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const in_buffer = try gpa.alloc(u8, max_body_bytes);
    defer gpa.free(in_buffer);
    var stdin = Io.File.stdin().readerStreaming(io, in_buffer);
    var out_buffer: [out_buffer_bytes]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buffer);
    var n: u64 = 0;
    const started: Io.Timestamp = .now(io, .awake);
    while (true) : (n += 1) {
        _ = arena_state.reset(.{ .retain_with_limit = arena_retain_bytes });
        const arena = arena_state.allocator();
        const line = stdin.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream, error.ReadFailed => return,
            error.StreamTooLong => fatal(io, "a message is over {d} bytes", .{max_body_bytes}),
        };
        const body = std.mem.trim(u8, line, " \r\n");
        if (body.len == 0) continue;
        const reply = try mcp.answer(arena, fixture, &state, .{ .body = body }, lenient);
        if (record) |dir| {
            var out: Io.Writer.Allocating = .init(arena);
            var j: std.json.Stringify = .{
                .writer = &out.writer,
                .options = .{ .whitespace = .indent_2 },
            };
            const ms = started.untilNow(io, .awake).toMilliseconds();
            Server.writeRecordJson(
                &j,
                arena,
                null,
                ms,
                "MESSAGE",
                "stdio",
                &.{},
                body,
                reply.violations,
                reply.mismatch,
            ) catch return error.OutOfMemory;
            try out.writer.writeByte('\n');
            const name = try arena.print("req-{d}.json", .{n});
            dir.writeFile(io, .{ .sub_path = name, .data = out.written() }) catch |err|
                fatal(io, "cannot write record {s}: {t}", .{ name, err });
        }
        if (reply.violations.len > 0 or reply.mismatch != null) {
            const text = try arena.print(
                program ++ ": message {d}: {s}\n",
                .{ n, reply.messages[reply.messages.len - 1] },
            );
            Io.File.stderr().writeStreamingAll(io, text) catch {};
        }
        if (reply.delay_ms > 0) try io.sleep(.fromMilliseconds(reply.delay_ms), .awake);
        if (reply.raw) |raw| {
            for (0..reply.repeat) |i| {
                if (i > 0) try io.sleep(.fromMilliseconds(reply.every_ms), .awake);
                try stdout.interface.writeAll(raw);
                try stdout.interface.flush();
            }
        } else for (reply.messages) |m| {
            try stdout.interface.writeAll(m);
            try stdout.interface.writeByte('\n');
        }
        try stdout.interface.flush();
        if (reply.exit) return;
    }
}

/// Returns when stdin reaches end of file or fails, which is the shutdown signal.
fn waitForStdinClose(io: Io) Io.Cancelable!void {
    var buffer: [256]u8 = undefined;
    while (true) {
        _ = Io.File.stdin().readStreaming(io, &.{&buffer}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return,
        };
    }
}

const usage = if (options.sim)
    \\usage: zeptos-sim forward <base-url> [--model NAME] [--port N] [--record DIR] [--issuer]
    \\       zeptos-sim replay <fixture.json> [--port N] [--record DIR] [--issuer] [--jitter SEED] [--timing] [--lenient]
    \\       zeptos-sim script <script.json> [--port N] [--record DIR] [--issuer] [--jitter SEED] [--timing] [--lenient]
    \\
    \\Prints {"port":N} once listening on 127.0.0.1 and exits when stdin closes.
    \\POST /zeptos-sim/queue with a fixture body queues exchanges that answer the next provider
    \\requests, POST /zeptos-sim/reset empties the queue, and GET /zeptos-sim/queue reads it.
    \\
else
    \\usage: zeptos-mock replay <fixture.json> [--port N] [--record DIR] [--issuer] [--jitter SEED] [--timing] [--lenient] [--restarts]
    \\       zeptos-mock script <script.json> [--port N] [--record DIR] [--issuer] [--jitter SEED] [--timing] [--lenient] [--restarts]
    \\       zeptos-mock mcp <tests/fixtures/mcp/NAME.json> [--port N] [--record DIR] [--authorization VALUE] [--lenient]
    \\       zeptos-mock claude <tests/fixtures/claude-code/NAME.jsonl> CLAUDE-ARGS...
    \\
    \\Prints {"port":N} once listening on 127.0.0.1 and exits when stdin closes.
    \\An MCP fixture recorded over stdio speaks MCP on stdin and stdout instead.
    \\Claude mode replays a recorded `claude` over stream-json on stdin and stdout, and so does
    \\any run with ZEPTOS_MOCK_CLAUDE=RECORDING, which takes every argument as Claude Code's.
    \\
;

fn fatal(io: Io, comptime format: []const u8, args: anytype) noreturn {
    var buffer: [4096]u8 = undefined;
    const line = std.fmt.bufPrint(
        &buffer,
        program ++ ": " ++ format ++ "\n",
        args,
    ) catch program ++ ": fatal error\n";
    Io.File.stderr().writeStreamingAll(io, line) catch {};
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    // Claude Code over stream-json, started in place of `claude` with Claude Code's arguments
    // when `ZEPTOS_MOCK_CLAUDE` names the recording, or as `zeptos-mock claude RECORDING ARGS...`.
    if (init.environ_map.get("ZEPTOS_MOCK_CLAUDE")) |recording|
        std.process.exit(try claude.run(io, arena, recording, args[1..]));
    if (args.len >= 3 and std.mem.eql(u8, args[1], "claude"))
        std.process.exit(try claude.run(io, arena, args[2], args[3..]));
    if (args.len < 3) fatal(io, "{s}", .{usage});
    const mode = std.meta.stringToEnum(Mode, args[1]) orelse fatal(io, "{s}", .{usage});
    if (mode == .forward and !options.sim) fatal(io, "{s}", .{usage});
    const fixture_path = args[2];
    var port: u16 = 0;
    var record_path: ?[]const u8 = null;
    var model: ?[]const u8 = null;
    var authorization: ?[]const u8 = null;
    var issuer = false;
    var timing = false;
    var lenient = false;
    var restarts = false;
    var jitter: ?u64 = if (init.environ_map.get("ZEPTOS_MOCK_JITTER")) |text| std.fmt.parseInt(
        u64,
        text,
        10,
    ) catch fatal(io, "bad ZEPTOS_MOCK_JITTER {s}", .{text}) else null;
    var i: usize = 3;
    while (i < args.len) : (i += 2) {
        if (std.mem.eql(u8, args[i], "--restarts")) {
            restarts = true;
            i -= 1;
            continue;
        }
        if (std.mem.eql(u8, args[i], "--issuer")) {
            issuer = true;
            i -= 1;
            continue;
        }
        if (std.mem.eql(u8, args[i], "--timing") or std.mem.eql(u8, args[i], "--lenient")) {
            if (args[i][2] == 't') timing = true else lenient = true;
            i -= 1;
            continue;
        }
        if (i + 1 >= args.len) fatal(io, "{s} needs a value\n{s}", .{ args[i], usage });
        if (std.mem.eql(u8, args[i], "--port")) {
            port = std.fmt.parseInt(
                u16,
                args[i + 1],
                10,
            ) catch fatal(io, "bad port {s}", .{args[i + 1]});
        } else if (std.mem.eql(u8, args[i], "--record")) {
            record_path = args[i + 1];
        } else if (mode == .forward and std.mem.eql(u8, args[i], "--model")) {
            model = args[i + 1];
        } else if (mode == .mcp and std.mem.eql(u8, args[i], "--authorization")) {
            authorization = args[i + 1];
        } else if (std.mem.eql(u8, args[i], "--jitter")) {
            jitter = std.fmt.parseInt(
                u64,
                args[i + 1],
                10,
            ) catch fatal(io, "bad jitter seed {s}", .{args[i + 1]});
        } else fatal(io, "unknown option {s}\n{s}", .{ args[i], usage });
    }

    var record: ?Io.Dir = null;
    if (record_path) |dir| {
        Io.Dir.cwd().createDirPath(
            io,
            dir,
        ) catch |err| fatal(io, "cannot create {s}: {t}", .{ dir, err });
        record = Io.Dir.cwd().openDir(
            io,
            dir,
            .{},
        ) catch |err| fatal(io, "cannot open {s}: {t}", .{ dir, err });
    }

    const mcp_fixture: ?*const mcp.Fixture = if (mode != .mcp) null else load: {
        const bytes = Io.Dir.cwd().readFileAlloc(
            io,
            fixture_path,
            arena,
            .limited(exchange.max_fixture_bytes),
        ) catch |err|
            fatal(io, "cannot read {s}: {t}", .{ fixture_path, err });
        const fixture = try arena.create(mcp.Fixture);
        fixture.* = mcp.load(
            arena,
            bytes,
        ) catch |err| fatal(io, "{s}: not an MCP fixture ({t})", .{ fixture_path, err });
        fixture.authorization = authorization;
        break :load fixture;
    };
    if (mcp_fixture) |fixture| if (!fixture.http) return mcpStdio(
        io,
        init.gpa,
        fixture,
        record,
        lenient,
    );

    var at: u32 = 0;
    const exchanges: []const Exchange = if (mode == .forward or mode == .mcp) &.{} else load: {
        const bytes = Io.Dir.cwd().readFileAlloc(
            io,
            fixture_path,
            arena,
            .limited(exchange.max_fixture_bytes),
        ) catch |err|
            fatal(io, "cannot read {s}: {t}", .{ fixture_path, err });
        break :load exchange.load(arena, bytes, &at) catch |err|
            fatal(io, "{s}: exchange {d} is invalid ({t})", .{ fixture_path, at, err });
    };
    if (mode == .forward) _ = std.Uri.parse(
        fixture_path,
    ) catch fatal(io, "bad base URL {s}", .{fixture_path});

    const slots = try arena.create([max_connections]Slot);
    for (slots) |*slot| slot.arena = .init(init.gpa);
    defer for (slots) |*slot| slot.arena.deinit();
    var server: Server = .{
        .io = io,
        .gpa = init.gpa,
        .mode = mode,
        .upstream = if (mode == .forward) fixture_path else "",
        .model = model,
        .queue_arena = .init(init.gpa),
        .script = try .init(arena, exchanges),
        .record = record,
        .slots = slots,
        .started = .now(io, .awake),
        .generation = @intFromBool(issuer),
        .jitter = jitter,
        .timing = timing,
        .lenient = lenient,
        .replies = if (restarts) .{ .arena = arena } else null,
        .mcp_fixture = mcp_fixture,
    };
    defer server.queue_arena.deinit();
    defer server.saved.deinit(init.gpa);

    const address: net.IpAddress = .{ .ip4 = .loopback(port) };
    var listener = address.listen(io, .{ .reuse_address = true }) catch |err|
        fatal(io, "cannot listen on 127.0.0.1:{d}: {t}", .{ port, err });
    defer listener.deinit(io);

    var line: [32]u8 = undefined;
    const announce = try std.fmt.bufPrint(
        &line,
        "{{\"port\":{d}}}\n",
        .{listener.socket.address.getPort()},
    );
    try Io.File.stdout().writeStreamingAll(io, announce);

    const Event = union(enum) { stdin: Io.Cancelable!void, serve: ServeError!void };
    var events: [2]Event = undefined;
    var select: Io.Select(Event) = .init(io, &events);
    defer select.cancelDiscard();
    try select.concurrent(.stdin, waitForStdinClose, .{io});
    try select.concurrent(.serve, Server.serve, .{ &server, &listener });
    switch (try select.await()) {
        // Exits at once: canceling a connection blocked in a stall's read hung on macOS 15, and
        // each
        // record file is written before its reply, so no recording is cut short.
        .stdin => std.process.exit(0),
        .serve => |result| result catch |err| fatal(io, "server stopped: {t}", .{err}),
    }
}

test {
    _ = contract;
    _ = exchange;
    _ = shim;
}
