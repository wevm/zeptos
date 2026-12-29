//! The native host's network operations: `fetch`, `read`, and `close` on `std.http.Client`.
//! The engine names a path and headers. This host adds the provider's base URL and its
//! credential, so the engine never sees a token (spec, "Subscription logins live in the host").
//!
//! Responses use identity encoding only, so no decompressor is linked. Redirects are not
//! followed, and the body streams through `Response.reader`.
//!
//! A failed fetch reports whether a retry may fix it: a request that failed on the way may, and
//! a malformed head or URL may not. `std.http` folds an untrusted certificate into the same
//! `RequestFailed`, so it is retried.
//!
//! Four deadlines bound an attempt of a model call: 30 s to connect, 600 s from sending the body
//! to the response head, 300 s between two reads of the body, and 1,800 s for the whole attempt,
//! however often the stream sends bytes (`specs/003-retry` R10). A missed connect deadline fails
//! the fetch as a transport error a retry may fix. A missed head or attempt deadline fails it as a
//! timeout, and a missed read or attempt deadline after the head reports a timed-out stream.
//! An HTTP-date `retry-after` reaches the engine as `retry-after-ms` from the wall clock, since
//! the engine reads no clock. The connect and the head run beside a timer, and the loser is
//! canceled. The body's reads wait on a pump task with a deadline (`Stream`). The kernel also
//! drops a connection whose sent bytes go unacknowledged for `unacked_ms`, so a connection that
//! died in the pool fails at once. `within`, the timer race, lives in `login.zig`, which this
//! module imports and the login simulation builds alone.
//!
//! A provider's `Transport` sends its requests in place of `std.http`, as a TypeScript
//! provider's transport does, and the same deadlines, retry headers, and limiter apply.
const std = @import("std");
const dialer = @import("dialer.zig");
const engine = @import("engine");
const login_mod = @import("login.zig");

pub const Provider = struct {
    /// Scheme and host, such as `https://api.anthropic.com`. The engine's path is appended.
    base_url: []const u8,
    /// Follows `base_url`, before the engine's path, such as `/anthropic` on a caller's own base
    /// URL (`catalog.Route.rebase`).
    base_path: []const u8 = "",
    /// Sent as `key_header`, or with `bearer` as `authorization: Bearer KEY`, as OpenAI takes it.
    /// Empty sends none.
    api_key: []const u8,
    bearer: bool = false,
    /// The header that carries `api_key` without `bearer`: Anthropic's, or Google's
    /// `x-goog-api-key`.
    key_header: []const u8 = "x-api-key",
    /// Sends the requests in place of `std.http`. Null sends them with `std.http`.
    transport: ?Transport = null,
};

/// Sends a provider's requests in place of `std.http`, as a TypeScript provider's `transport`
/// does (`bindings/ts/src/Transport.ts`): the host hands it each request the engine wrote, with
/// the provider's base URL and credential added, and the engine reads the reply's body as it
/// arrives. The deadlines, the retry headers, and the limiter apply as they do to `std.http`,
/// except the connect deadline, since a transport exposes no connect step, as TypeScript's
/// `fetch` does not.
///
/// TypeScript aborts a request's `signal` at a missed deadline or a close. Here the call and the
/// body's reads run in tasks beside the session's thread, and those are canceled instead, so a
/// transport that blocks waits on `std.Io` and passes `error.Canceled` on. TypeScript's `type`
/// is left out, since `http` is its only kind.
pub const Transport = struct {
    ctx: ?*anyopaque = null,
    /// Sends one request and returns once the response head is known. Runs in a task beside
    /// the session's thread, canceled when the head deadline passes. `request`'s slices live
    /// until it returns.
    request: *const fn (ctx: ?*anyopaque, request: Request) Error!Response,

    /// A failure a retry may fix, as a request that failed on the way, a request that never left
    /// the machine, which has no network, or the cancelation of the call. A call waits up to an
    /// hour for a network.
    pub const Error = error{ RequestFailed, Offline, Canceled };

    /// One request the engine wrote, as TypeScript's `Transport.Request`.
    pub const Request = struct {
        method: std.http.Method,
        /// The provider's base URL joined with the engine's path.
        url: []const u8,
        /// `content-type`, the provider's credential, then the engine's other headers.
        headers: []const std.http.Header,
        body: []const u8,
        /// The id of the session the request belongs to.
        session: []const u8,
    };

    /// A response head and its body.
    pub const Response = struct {
        /// The HTTP status, from 100 to 599. Any other fails the request.
        status: u16,
        /// The response headers. A failed status's retry headers are read from them. They live
        /// until `close`.
        headers: []const std.http.Header = &.{},
        /// The body, read a piece at a time from a task beside the session's thread until it
        /// ends, fails, or the stream closes, and canceled at a missed deadline. It lives until
        /// `close`.
        body: *std.Io.Reader,
        ctx: ?*anyopaque = null,
        /// Called once when the engine closes the stream, the session ends, or the response
        /// is refused, after the last read returned. Frees what `request` allocated.
        close: ?*const fn (ctx: ?*anyopaque) void = null,
    };
};

/// How long each step of a model call may block, in milliseconds.
pub const Deadlines = struct {
    /// `MESSAGES_CONNECT_TIMEOUT`: the connection and its TLS handshake.
    connect_ms: u64 = 30_000,
    /// `MESSAGES_HEAD_TIMEOUT`: sending the body and receiving the response head.
    first_byte_ms: u64 = 600_000,
    /// `MESSAGES_STREAM_IDLE_TIMEOUT`: one read of the body.
    stall_ms: u64 = 300_000,
    /// The whole attempt, from the connect to the end of the body, however often the stream sends
    /// bytes. zeptos's own bound: an attempt that streams 64,000 output tokens at 40 tokens a
    /// second takes 1,600 s.
    attempt_ms: u64 = 1_800_000,
};

/// Holds the requests of every session on one provider after a throttled answer: a 429 or 529
/// with a Retry-After makes each later request wait until it passed, plus a random share of up to
/// a quarter of the wait, so the sessions do not resume together. The SDK's client keeps one per
/// provider, and a host may share one across clients. A hold lasts at most `max_hold_ms`.
pub const Limiter = struct {
    mutex: std.Io.Mutex = .init,
    /// The awake-clock time in ns before which no request goes out, 0 for none.
    until_ns: i96 = 0,

    /// The longest hold, the 60 s ceiling of a plain wait (`specs/003-retry` R4).
    pub const max_hold_ms: u64 = 60_000;

    /// Holds later requests for `ms` milliseconds from now, unless an earlier hold lasts longer.
    pub fn hold(limiter: *Limiter, io: std.Io, ms: u64) void {
        const until = std.Io.Clock.Timestamp.now(io, .awake).raw.toNanoseconds() +
            @as(i96, @min(ms, max_hold_ms)) * std.time.ns_per_ms;
        limiter.mutex.lockUncancelable(io);
        defer limiter.mutex.unlock(io);
        limiter.until_ns = @max(limiter.until_ns, until);
        std.debug.assert(limiter.until_ns >= until);
    }

    /// Waits until the hold passed, plus a random share of it. A cancelation is passed on.
    pub fn ready(limiter: *Limiter, io: std.Io) std.Io.Cancelable!void {
        limiter.mutex.lockUncancelable(io);
        const until = limiter.until_ns;
        limiter.mutex.unlock(io);
        const left = until - std.Io.Clock.Timestamp.now(io, .awake).raw.toNanoseconds();
        if (left <= 0) return;
        var bytes: [4]u8 = undefined;
        io.random(&bytes);
        const share: i96 = std.mem.readInt(u16, bytes[0..2], .little);
        const spread = @divTrunc(@divTrunc(left, 4) * share, 65_536);
        std.debug.assert(spread >= 0);
        try io.sleep(.fromNanoseconds(@intCast(left + spread)), .awake);
    }
};

/// An open response whose body the engine reads in pieces. Once the first `read` comes, a pump
/// task reads the body into `ring` beside the drive loop, and each `read` takes what the ring
/// holds, waiting on `filled` until bytes come, the body ends, or a deadline passes. One task per
/// response, since a timer race per read (`login.within`) starts two tasks and wakes two threads
/// for every 16 KiB read. The pump is canceled at a missed deadline or a close.
const Stream = struct {
    /// When the attempt's deadline passes.
    deadline: std.Io.Clock.Timestamp,
    /// Where the body comes from: a `std.http` response, or a transport's.
    source: union(enum) {
        http: struct {
            request: std.http.Client.Request,
            response: std.http.Client.Response,
            transfer: [64]u8,
        },
        transport: Transport.Response,
    },
    body: *std.Io.Reader,
    pump: ?std.Io.Future(void) = null,
    /// When `Net.readable` first waited for the next `read`, whose stall counts from there.
    idle_since: ?std.Io.Clock.Timestamp = null,
    /// Guards `start`, `len`, and `end`. The pump writes only the free part of `ring` and
    /// `read` reads only the filled part, so the bytes move outside the lock.
    mutex: std.Io.Mutex = .init,
    /// Signaled when the pump adds bytes or the body ends.
    filled: std.Io.Condition = .init,
    /// Signaled when a `read` takes bytes, which frees room.
    drained: std.Io.Condition = .init,
    ring: [ring_bytes]u8 = undefined,
    /// The filled part of `ring`: `len` bytes from `start`, wrapping at its end.
    start: u32 = 0,
    len: u32 = 0,
    /// How the body ended, once the pump read its end: null while it runs, else the error,
    /// or null inside for its end of stream.
    end: ?(?std.Io.Reader.Error) = null,

    /// What a `read` found: bytes, the end, an error of the body, or a missed deadline.
    const Took = union(enum) { bytes: u32, end, failed: std.Io.Reader.Error, timeout };

    /// Moves up to `buffer.len` bytes from the ring into `buffer`, waiting until `ms` passed for
    /// the first of them. Starts the pump on the first call. Without a unit of concurrency, as in
    /// a single-threaded build, it reads the body itself with no deadline, as `within` does.
    fn take(stream: *Stream, io: std.Io, buffer: []u8, ms: u64) Took {
        std.debug.assert(buffer.len > 0);
        if (stream.pump == null) stream.pump = io.concurrent(pumpBody, .{ stream, io }) catch {
            const n = readSome(stream.body, buffer) catch |err| return .{ .failed = err };
            return if (n == 0) .end else .{ .bytes = n };
        };
        const deadline: std.Io.Clock.Timestamp = .fromNow(
            io,
            .{ .raw = .fromMilliseconds(@intCast(ms)), .clock = .awake },
        );
        stream.mutex.lockUncancelable(io);
        defer stream.mutex.unlock(io);
        while (stream.len == 0) {
            if (stream.end) |end| return if (end) |err| .{ .failed = err } else .end;
            // A canceled wait ends as a missed deadline, as `within` returns null for it.
            stream.filled.waitTimeout(io, &stream.mutex, .{ .deadline = deadline }) catch |err| {
                if (err == error.Canceled) io.recancel();
                return .timeout;
            };
        }
        const n: u32 = @intCast(@min(buffer.len, stream.len));
        const first = @min(n, ring_bytes - stream.start);
        @memcpy(buffer[0..first], stream.ring[stream.start..][0..first]);
        @memcpy(buffer[first..n], stream.ring[0 .. n - first]);
        stream.start = (stream.start + n) % ring_bytes;
        stream.len -= n;
        stream.drained.signal(io);
        std.debug.assert(stream.len < ring_bytes);
        return .{ .bytes = n };
    }

    /// Waits at most until `until` for something to `take`, and returns whether there is.
    fn ready(stream: *Stream, io: std.Io, until: std.Io.Clock.Timestamp) bool {
        if (stream.pump == null) stream.pump = io.concurrent(pumpBody, .{ stream, io }) catch
            return true;
        stream.mutex.lockUncancelable(io);
        defer stream.mutex.unlock(io);
        while (stream.len == 0 and stream.end == null) {
            stream.filled.waitTimeout(io, &stream.mutex, .{ .deadline = until }) catch |err| {
                if (err == error.Timeout) return false;
                // The `take` that follows meets the cancelation.
                io.recancel();
                return true;
            };
        }
        return true;
    }

    /// Stops the pump and waits for it, so the body is no longer read. After a missed deadline
    /// the body is unusable, and the engine closes the stream.
    fn stopPump(stream: *Stream, io: std.Io) void {
        if (stream.pump) |*p| p.cancel(io);
        stream.pump = null;
        stream.mutex.lockUncancelable(io);
        defer stream.mutex.unlock(io);
        if (stream.end == null) stream.end = error.ReadFailed;
    }
};

/// The bytes a pump reads ahead of the engine: four of the engine's default 16 KiB reads.
const ring_bytes = 64 << 10;

/// The pump task: reads the body into the free part of the ring until it ends, fails, or the
/// task is canceled.
fn pumpBody(stream: *Stream, io: std.Io) void {
    while (true) {
        const free: []u8 = free: {
            stream.mutex.lock(io) catch return;
            defer stream.mutex.unlock(io);
            while (stream.len == ring_bytes) stream.drained.wait(io, &stream.mutex) catch return;
            const at = (stream.start + stream.len) % ring_bytes;
            const until = if (at < stream.start) stream.start else ring_bytes;
            break :free stream.ring[at..until];
        };
        std.debug.assert(free.len > 0);
        const read = readSome(stream.body, free);
        stream.mutex.lock(io) catch return;
        defer stream.mutex.unlock(io);
        const n = read catch |err| {
            stream.end = err;
            stream.filled.signal(io);
            return;
        };
        if (n == 0) {
            stream.end = @as(?std.Io.Reader.Error, null);
            stream.filled.signal(io);
            return;
        }
        stream.len += n;
        std.debug.assert(stream.len <= ring_bytes);
        stream.filled.signal(io);
    }
}

pub const Net = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    provider: Provider,
    deadlines: Deadlines = .{},
    client: std.http.Client,
    streams: std.AutoHashMapUnmanaged(u64, *Stream) = .empty,
    read_buffer: []u8 = &.{},
    /// A subscription login that authorizes the requests in place of `provider.api_key`, owned.
    login: ?login_mod.Login = null,
    /// The provider's limiter the sessions share, borrowed. Null holds no request.
    limiter: ?*Limiter = null,
    /// The id of the session whose requests these are, which a transport receives. Borrowed.
    session: []const u8 = "",
    /// The error the last fetch's connect or send failed with, which `RequestFailed` folds
    /// away, so the failure's text can name it, as `RequestFailed: ConnectionRefused`.
    cause: ?dialer.Cause = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, provider: Provider) Net {
        return .{
            .gpa = gpa,
            .io = io,
            .provider = provider,
            .client = .{ .allocator = gpa, .io = dialer.over(io) },
        };
    }

    pub fn deinit(self: *Net) void {
        var it = self.streams.valueIterator();
        while (it.next()) |stream| self.release(stream.*);
        self.streams.deinit(self.gpa);
        self.gpa.free(self.read_buffer);
        if (self.login) |*l| l.deinit();
        self.client.deinit();
    }

    /// Authorizes requests with the login `source` names, read now. False when it has none.
    /// A Claude login exists only in a build with the anthropic family and a ChatGPT login only
    /// with the openai family, and a build with neither links none of their code.
    pub fn useLogin(
        self: *Net,
        source: login_mod.Source,
    ) (login_mod.LoadError || error{NoHome})!bool {
        if (comptime !logins) return false;
        if (!engine.serves(.claude) and source.issuer.kind == .claude) return false;
        if (!engine.serves(.codex) and source.issuer.kind == .chatgpt) return false;
        self.login = try login_mod.Login.open(self.gpa, self.io, source) orelse return false;
        self.provider.api_key = self.login.?.access;
        self.provider.bearer = true;
        return true;
    }

    /// Closes the idle connections the client keeps for its next request. An agent that waits
    /// for mail calls it, so a tree of idle agents holds no sockets.
    pub fn closeIdle(self: *Net) void {
        const pool = &self.client.connection_pool;
        const size = pool.free_size;
        pool.resize(self.io, 0) catch return;
        pool.resize(self.io, size) catch return;
    }

    /// How a `fetch` operation ended: what the engine's `complete` takes.
    pub const Fetched = struct {
        status: u32,
        text: [retry_head_bytes]u8 = undefined,
        len: u32 = 0,

        pub fn answer(f: *const Fetched) []const u8 {
            std.debug.assert(f.len <= f.text.len);
            return f.text[0..f.len];
        }

        fn failure(status: u32, comptime format: []const u8, args: anytype) Fetched {
            var f: Fetched = .{ .status = status };
            f.len = @intCast((std.fmt.bufPrint(&f.text, format, args) catch unreachable).len);
            return f;
        }
    };

    /// Sends a `fetch` operation's request and waits for the head of its response. Reaches no
    /// engine, so another task may run it while the engine goes on. No other call of the net runs
    /// meanwhile.
    pub fn fetchOp(self: *Net, header: engine.OpHeader, payload: []const u8) Fetched {
        std.debug.assert(header.kind == .fetch);
        var fetched: Fetched = .{ .status = 0 };
        fetched.status = self.fetch(header.id, payload, &fetched.text, &fetched.len) catch |err|
            return self.fetchFailed(err);
        // A 401 on a login goes through the shared refresh, and the request goes once more (G5). A
        // refresh that fails leaves the 401 for the engine.
        const refused = logins and fetched.status == 401;
        if (refused) if (self.login) |*l| if (l.recover(&self.client)) |_| {
            if (self.streams.fetchRemove(header.id)) |entry| self.release(entry.value);
            self.provider.api_key = l.access;
            fetched.len = 0;
            fetched.status = self.fetch(header.id, payload, &fetched.text, &fetched.len) catch |err|
                return self.fetchRefused(err);
        } else |_| {};
        return fetched;
    }

    fn fetchFailed(self: *Net, err: FetchError) Fetched {
        var text: [96]u8 = undefined;
        return switch (err) {
            // A retry may fix a connect that timed out, but it is no timeout of a sent request, so
            // it does not count toward R7.
            error.ConnectTimedOut => .failure(
                0,
                "connect timed out after {d} s",
                .{self.deadlines.connect_ms / 1000},
            ),
            error.HeadTimedOut => .failure(
                2,
                "no response head after {d} s",
                .{self.deadlines.first_byte_ms / 1000},
            ),
            error.AttemptTimedOut => .failure(2, "{s}", .{self.attemptText(&text)}),
            else => self.fetchRefused(err),
        };
    }

    /// Only a request that failed on the way or never left the machine may succeed when sent again.
    fn fetchRefused(self: *Net, err: FetchError) Fetched {
        var text: [96]u8 = undefined;
        const status: u32 = switch (err) {
            error.Offline => 3,
            error.RequestFailed => status: {
                const cause = self.cause orelse break :status 0;
                break :status if (dialer.offline(self.client.io, cause)) 3 else 0;
            },
            else => 1,
        };
        return .failure(status, "{s}", .{self.errorText(&text, err)});
    }

    /// Waits at most until `until` for the next bytes, the end, or a missed deadline of `stream_id`,
    /// so a caller can do other work before a `read` that would block. Returns whether the `read`
    /// is answered at once. The stall deadline runs from the first call.
    pub fn readable(self: *Net, stream_id: u64, until: std.Io.Clock.Timestamp) bool {
        const stream = self.streams.get(stream_id) orelse return true;
        const now: std.Io.Clock.Timestamp = .now(self.io, .awake);
        if (stream.idle_since == null) stream.idle_since = now;
        if (stream.ready(self.io, until)) return true;
        std.debug.assert(stream.idle_since != null);
        return self.stallMs(stream) == 0 or remainingMs(self.io, stream.deadline) == 0;
    }

    /// How long the next `read` may still wait for bytes.
    fn stallMs(self: *const Net, stream: *const Stream) u64 {
        const since = stream.idle_since orelse return self.deadlines.stall_ms;
        const waited = since.durationTo(.now(self.io, .awake)).raw.toMilliseconds();
        return self.deadlines.stall_ms -| @as(u64, @intCast(@max(waited, 0)));
    }

    /// Performs one operation and answers it on `e`. Blocks until the operation is done.
    pub fn perform(
        self: *Net,
        e: *engine.Engine,
        header: engine.OpHeader,
        payload: []const u8,
    ) engine.Error!void {
        switch (header.kind) {
            .fetch => {
                const fetched = self.fetchOp(header, payload);
                return e.complete(header.id, fetched.status, fetched.answer());
            },
            .read => {
                const stream = self.streams.get(
                    header.stream,
                ) orelse return e.complete(header.id, 1, "unknown stream");
                if (self.read_buffer.len < header.limit) {
                    self.read_buffer = try self.gpa.realloc(self.read_buffer, header.limit);
                }
                // R10: the read waits at most until the attempt's deadline, which no byte moves.
                const left = remainingMs(self.io, stream.deadline);
                const stall = self.stallMs(stream);
                stream.idle_since = null;
                const took: Stream.Took = if (left == 0) .timeout else stream.take(
                    self.io,
                    self.read_buffer[0..header.limit],
                    @min(stall, left),
                );
                const n = switch (took) {
                    .bytes => |n| n,
                    .end => 0,
                    // The body reader's own error, such as a truncated chunk, says more than its
                    // `ReadFailed`.
                    .failed => |err| {
                        const named = switch (stream.source) {
                            .http => |*h| h.response.bodyErr() orelse err,
                            .transport => err,
                        };
                        return e.complete(header.id, 1, @errorName(named));
                    },
                    .timeout => {
                        // The canceled read leaves the body unusable, and the engine closes the
                        // stream.
                        stream.stopPump(self.io);
                        var text: [96]u8 = undefined;
                        if (left <= stall) return e.complete(
                            header.id,
                            2,
                            self.attemptText(&text),
                        );
                        return e.complete(
                            header.id,
                            2,
                            std.fmt.bufPrint(
                                &text,
                                "the Messages stream sent no data for {d} s; the stream stalled",
                                .{self.deadlines.stall_ms / 1000},
                            ) catch unreachable,
                        );
                    },
                };
                std.debug.assert(n <= header.limit);
                return e.complete(header.id, 0, self.read_buffer[0..n]);
            },
            .close => if (self.streams.fetchRemove(header.stream)) |entry| self.release(
                entry.value,
            ),
            // `drive.zig` performs every other operation itself, never here.
            .tool, .permit, .cancel, .hold, .wait, .store, .cell, .hook => unreachable,
            .select_hand => unreachable,
        }
    }

    pub const FetchError = error{
        OutOfMemory,
        InvalidHead,
        InvalidUrl,
        /// A transport answered with a status outside 100 to 599.
        InvalidStatus,
        RequestFailed,
        /// The machine has no network, as a transport reports it.
        Offline,
        ConnectTimedOut,
        HeadTimedOut,
        AttemptTimedOut,
    };

    fn failed(self: *Net, err: dialer.Cause) error{RequestFailed} {
        self.cause = err;
        return error.RequestFailed;
    }

    /// The name of `err`, followed by its cause when it is a `RequestFailed` that has one, in
    /// `buffer`.
    fn errorText(self: *const Net, buffer: []u8, err: FetchError) []const u8 {
        if (err != error.RequestFailed) return @errorName(err);
        const cause = self.cause orelse return @errorName(err);
        return std.fmt.bufPrint(buffer, "{t}: {t}", .{ err, cause }) catch @errorName(err);
    }

    /// The text of a missed attempt deadline, in `buffer`.
    fn attemptText(self: *const Net, buffer: []u8) []const u8 {
        return std.fmt.bufPrint(
            buffer,
            "the attempt passed its deadline of {d} s",
            .{self.deadlines.attempt_ms / 1000},
        ) catch unreachable;
    }

    /// Sends the request and reads the response head. Returns the HTTP status. The body stays
    /// open under `id` for `read`. For an error status, writes the retry headers the engine
    /// classifies to `head` (`OpKind.fetch`).
    fn fetch(
        self: *Net,
        id: u64,
        payload: []const u8,
        head: *[retry_head_bytes]u8,
        head_len: *u32,
    ) FetchError!u32 {
        self.cause = null;
        const head_end = std.mem.indexOf(u8, payload, "\n\n") orelse return error.InvalidHead;
        var lines = std.mem.splitScalar(u8, payload[0..head_end], '\n');
        const request_line = lines.next() orelse return error.InvalidHead;
        const space = std.mem.indexOfScalar(u8, request_line, ' ') orelse return error.InvalidHead;
        const method = std.meta.stringToEnum(
            std.http.Method,
            request_line[0..space],
        ) orelse return error.InvalidHead;
        const path = request_line[space + 1 ..];

        var headers: [24]std.http.Header = undefined;
        var count: u32 = 0;
        var bearer: [4096]u8 = undefined;
        if (self.provider.api_key.len > 0) {
            headers[0] = if (self.provider.bearer)
                .{
                    .name = "authorization",
                    .value = std.fmt.bufPrint(
                        &bearer,
                        "Bearer {s}",
                        .{self.provider.api_key},
                    ) catch return error.InvalidHead,
                }
            else
                .{ .name = self.provider.key_header, .value = self.provider.api_key };
            count = 1;
        }
        var content_type: []const u8 = "application/json";
        // `std.http` sends its own user agent unless one replaces it.
        var user_agent: std.http.Client.Request.Headers.Value = .default;
        while (lines.next()) |line| {
            const colon = std.mem.indexOf(u8, line, ": ") orelse return error.InvalidHead;
            const name = line[0..colon];
            if (std.ascii.eqlIgnoreCase(name, "content-type")) {
                content_type = line[colon + 2 ..];
                continue;
            }
            if (std.ascii.eqlIgnoreCase(name, "user-agent")) {
                user_agent = .{ .override = line[colon + 2 ..] };
                continue;
            }
            if (count == headers.len) return error.InvalidHead;
            headers[count] = .{ .name = name, .value = line[colon + 2 ..] };
            count += 1;
        }
        const body = payload[head_end + 2 ..];
        // A ChatGPT login names its account and sends the body as a zstd frame. The frame holds
        // raw blocks, so it is not smaller, only the same encoding.
        const chatgpt = engine.serves(
            .codex,
        ) and if (self.login) |l| l.issuer.kind == .chatgpt else false;
        if (chatgpt) {
            if (count + 2 > headers.len) return error.InvalidHead;
            headers[count] = .{ .name = "content-encoding", .value = "zstd" };
            headers[count + 1] = .{ .name = "chatgpt-account-id", .value = self.login.?.account };
            count += 2;
        }

        // A throttled answer to any session on this provider holds this request too.
        if (self.limiter) |l| l.ready(self.io) catch {
            self.io.recancel();
            return error.RequestFailed;
        };
        const url = try std.mem.concat(self.gpa, u8, &.{
            self.provider.base_url, self.provider.base_path, path,
        });
        defer self.gpa.free(url);
        const uri = std.Uri.parse(url) catch return error.InvalidUrl;

        const stream = try self.gpa.create(Stream);
        errdefer self.gpa.destroy(stream);
        stream.pump = null;
        stream.idle_since = null;
        stream.mutex = .init;
        stream.filled = .init;
        stream.drained = .init;
        stream.start = 0;
        stream.len = 0;
        stream.end = null;
        stream.deadline = .fromNow(
            self.io,
            .{ .raw = .fromMilliseconds(@intCast(self.deadlines.attempt_ms)), .clock = .awake },
        );
        // Reserved first, so an open response is never dropped for want of a slot.
        try self.streams.ensureUnusedCapacity(self.gpa, 1);
        if (self.provider.transport) |t| {
            var all: [headers.len + 2]std.http.Header = undefined;
            all[0] = .{ .name = "content-type", .value = content_type };
            @memcpy(all[1..][0..count], headers[0..count]);
            var n: u32 = count + 1;
            switch (user_agent) {
                .override => |value| {
                    all[n] = .{ .name = "user-agent", .value = value };
                    n += 1;
                },
                .default, .omit => {},
            }
            std.debug.assert(n <= all.len);
            // The transport receives the bytes `std.http` would send, a zstd frame included.
            const sent = if (chatgpt) try self.gpa.alloc(u8, @intCast(zstdLen(body.len))) else body;
            defer if (chatgpt) self.gpa.free(sent);
            if (chatgpt) {
                var w: std.Io.Writer = .fixed(@constCast(sent));
                writeZstd(&w, body) catch unreachable;
                std.debug.assert(w.end == sent.len);
            }
            stream.source = .{ .transport = try self.sendTransport(t, .{
                .method = method,
                .url = url,
                .headers = all[0..n],
                .body = sent,
                .session = self.session,
            }, stream.deadline) };
        } else {
            stream.source = .{ .http = undefined };
            const h = &stream.source.http;
            h.request = (login_mod.within(self.io, @min(
                self.deadlines.connect_ms,
                remainingMs(self.io, stream.deadline),
            ), std.http.Client.request, .{ &self.client, method, uri, .{
                .headers = .{
                    .content_type = .{ .override = content_type },
                    .accept_encoding = .{ .override = "identity" },
                    .user_agent = user_agent,
                },
                .extra_headers = headers[0..count],
                .redirect_behavior = .unhandled,
            } }) orelse return error.ConnectTimedOut) catch |err| return self.failed(err);
            errdefer dialer.abandon(&h.request);
            boundUnacked(h.request.connection.?.stream_reader.stream.socket.handle);
            h.request.transfer_encoding = .{
                .content_length = if (chatgpt) zstdLen(body.len) else body.len,
            };
            const left = remainingMs(self.io, stream.deadline);
            h.response = (login_mod.within(
                self.io,
                @min(self.deadlines.first_byte_ms, left),
                sendAndReceive,
                .{ &h.request, body, chatgpt },
            ) orelse return if (left <= self.deadlines.first_byte_ms)
                error.AttemptTimedOut
            else
                error.HeadTimedOut) catch |err| return self.failed(err);
        }
        errdefer comptime unreachable;

        const status: u32, const answered: ResponseHeaders = switch (stream.source) {
            .http => |*h| .{ @backingInt(h.response.head.status), .{ .head = h.response.head } },
            .transport => |r| .{ r.status, .{ .list = r.headers } },
        };
        // The head's strings live until `reader`, so the headers are copied first.
        if (status / 100 != 2) head_len.* = retryHeaders(
            answered,
            head,
            std.Io.Timestamp.now(self.io, .real).toSeconds(),
        );
        const throttled = status == 429 or status == 529;
        if (self.limiter) |l| if (throttled) if (retryAfterMs(head[0..head_len.*])) |ms| {
            l.hold(self.io, ms);
        };
        stream.body = switch (stream.source) {
            .http => |*h| h.response.reader(&h.transfer),
            .transport => |r| r.body,
        };
        self.streams.putAssumeCapacity(id, stream);
        return status;
    }

    /// Sends `request` through `t` and waits for its head until the head or the attempt deadline
    /// passes. A late head that came while the call was canceled is kept, as `within` keeps it.
    fn sendTransport(
        self: *Net,
        t: Transport,
        request: Transport.Request,
        deadline: std.Io.Clock.Timestamp,
    ) FetchError!Transport.Response {
        const left = remainingMs(self.io, deadline);
        const response = (login_mod.within(
            self.io,
            @min(self.deadlines.first_byte_ms, left),
            callTransport,
            .{ t, request },
        ) orelse return if (left <= self.deadlines.first_byte_ms)
            error.AttemptTimedOut
        else
            error.HeadTimedOut) catch |err| return switch (err) {
            error.Offline => error.Offline,
            error.RequestFailed, error.Canceled => error.RequestFailed,
        };
        // A status from outside the process is checked, never asserted.
        if (response.status < 100 or response.status > 599) {
            if (response.close) |close| close(response.ctx);
            return error.InvalidStatus;
        }
        return response;
    }

    fn release(self: *Net, stream: *Stream) void {
        // The pump has returned, so the body is no longer read when its owner frees it.
        stream.stopPump(self.io);
        std.debug.assert(stream.pump == null);
        switch (stream.source) {
            .http => |*h| h.request.deinit(),
            .transport => |r| if (r.close) |close| close(r.ctx),
        }
        self.gpa.destroy(stream);
    }
};

/// How long sent bytes may wait for the peer's acknowledgment before the kernel drops the
/// connection, in milliseconds. A pooled connection that died silently, as after a sleep or a
/// network change, then fails the request at once with a transport error a retry may fix,
/// instead of waiting out the 600 s head deadline. zeptos's own bound: Claude Code and Codex
/// CLI set none.
const unacked_ms = 60_000;

/// Sets `unacked_ms` on a model connection's socket: `TCP_USER_TIMEOUT` on Linux and
/// `TCP_RXT_CONNDROPTIME`, in seconds, on macOS. A socket that refuses it keeps the kernel's own
/// bound, as before. It runs for every request, so a connection from the pool has it too.
fn boundUnacked(handle: std.posix.socket_t) void {
    comptime std.debug.assert(unacked_ms % 1000 == 0);
    comptime std.debug.assert(unacked_ms < (Deadlines{}).first_byte_ms);
    const option: u32, const value: c_int = switch (@import("builtin").os.tag) {
        .linux => .{ std.os.linux.TCP.USER_TIMEOUT, unacked_ms },
        .macos => .{ std.c.TCP.RXT_CONNDROPTIME, unacked_ms / 1000 },
        else => return,
    };
    // `std.posix.setsockopt` stops the process when the peer already reset the connection.
    _ = std.posix.system.setsockopt(
        handle,
        std.posix.IPPROTO.TCP,
        option,
        std.mem.asBytes(&value),
        @sizeOf(c_int),
    );
}

/// The `retry-after-ms` that `retryHeaders` wrote in whole milliseconds, or the whole seconds of
/// its `retry-after`, or null.
fn retryAfterMs(lines: []const u8) ?u64 {
    var it = std.mem.splitScalar(u8, lines, '\n');
    var seconds: ?u64 = null;
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "retry-after-ms: ")) {
            const text = line["retry-after-ms: ".len..];
            const whole = text[0 .. std.mem.indexOfScalar(u8, text, '.') orelse text.len];
            return std.fmt.parseUnsigned(u64, whole, 10) catch null;
        }
        if (std.mem.startsWith(u8, line, "retry-after: ")) seconds = std.fmt.parseUnsigned(
            u64,
            line["retry-after: ".len..],
            10,
        ) catch null;
    }
    return if (seconds) |n| n *| 1000 else null;
}

/// The milliseconds left until `deadline`, 0 once it passed.
fn remainingMs(io: std.Io, deadline: std.Io.Clock.Timestamp) u64 {
    const ns = std.Io.Clock.Timestamp.now(io, .awake).durationTo(deadline).raw.toNanoseconds();
    return @intCast(@max(0, @divTrunc(ns, std.time.ns_per_ms)));
}

/// The engine keeps at most this much of a failed response's retry headers.
const retry_head_bytes = 512;

/// A response's headers: a `std.http` head, or a transport's list.
const ResponseHeaders = union(enum) {
    head: std.http.Client.Response.Head,
    list: []const std.http.Header,

    /// The value of the first header named `name`, in any case, or null.
    fn first(headers: ResponseHeaders, name: []const u8) ?[]const u8 {
        std.debug.assert(name.len > 0);
        switch (headers) {
            .head => |h| {
                var it = h.iterateHeaders();
                while (it.next()) |header| {
                    if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
                }
            },
            .list => |list| for (list) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
            },
        }
        return null;
    }
};

/// Calls a transport, as `within` needs a function known at compile time.
fn callTransport(t: Transport, request: Transport.Request) Transport.Error!Transport.Response {
    std.debug.assert(request.url.len > 0);
    return t.request(t.ctx, request);
}

/// Writes the first `x-should-retry`, `retry-after-ms`, and `retry-after` of `headers` as
/// `name: value` lines, each whole line that fits, and returns the length. A `retry-after` in
/// HTTP-date form, with no `retry-after-ms`, becomes `retry-after-ms` from `now_s`, the Unix time
/// in seconds, so a session never retries sooner than the server asked.
fn retryHeaders(headers: ResponseHeaders, out: *[retry_head_bytes]u8, now_s: i64) u32 {
    var len: u32 = 0;
    var has_ms = false;
    for ([_][]const u8{ "x-should-retry", "retry-after-ms", "retry-after" }) |name| {
        const value = headers.first(name) orelse continue;
        const line = out[len..];
        if (name.len + value.len + 3 > line.len) continue;
        const date = if (has_ms) null else httpDate(value);
        if (std.mem.eql(u8, name, "retry-after") and date != null) {
            const wait_s: u64 = @intCast(@max(0, date.? - now_s));
            len += @intCast((std.fmt.bufPrint(
                line,
                "retry-after-ms: {d}\n",
                .{wait_s * 1000},
            ) catch continue).len);
            continue;
        }
        has_ms = has_ms or std.mem.eql(u8, name, "retry-after-ms");
        // A line fits what is left of `out`, `retry_head_bytes` long.
        len += @intCast((std.fmt.bufPrint(
            line,
            "{s}: {s}\n",
            .{ name, value },
        ) catch unreachable).len);
        std.debug.assert(len <= out.len);
    }
    std.debug.assert(len <= out.len);
    return len;
}

/// The Unix time in seconds of an IMF-fixdate, such as `Sun, 06 Nov 1994 08:49:37 GMT`, the form
/// RFC 9110 5.6.7 requires a sender to use, or null for any other text.
fn httpDate(text: []const u8) ?i64 {
    const value = std.mem.trim(u8, text, " \t");
    if (value.len != 29 or value[3] != ',' or !std.mem.endsWith(u8, value, " GMT")) return null;
    const months = "JanFebMarAprMayJunJulAugSepOctNovDec";
    const month = for (0..12) |i| {
        if (std.mem.eql(u8, value[8..11], months[i * 3 ..][0..3])) break i;
    } else return null;
    const day = std.fmt.parseInt(u8, value[5..7], 10) catch return null;
    const year = std.fmt.parseInt(u16, value[12..16], 10) catch return null;
    const hour = std.fmt.parseInt(u8, value[17..19], 10) catch return null;
    const minute = std.fmt.parseInt(u8, value[20..22], 10) catch return null;
    const second = std.fmt.parseInt(u8, value[23..25], 10) catch return null;
    if (year < 1970 or day == 0 or day > 31 or hour > 23 or minute > 59 or second > 60) return null;
    // Days from the civil date, after Howard Hinnant's `days_from_civil`.
    const y: i64 = @as(i64, year) - @intFromBool(month < 2);
    const m: i64 = @intCast(month);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * @mod(m + 10, 12) + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146_097 + doe - 719_468;
    return days * 86_400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second;
}

fn sendAndReceive(
    request: *std.http.Client.Request,
    body: []const u8,
    zstd: bool,
) (std.http.Client.Request.ReceiveHeadError || std.Io.Writer.Error)!std.http.Client.Response {
    // `sendBodyComplete` would take `body` as the writer's buffer, and a partial socket write
    // moves the rest of that buffer to its front. The body is the engine's request, which a
    // retry sends again, so it goes through a small buffer of its own and is never written.
    var buffer: [64]u8 = undefined;
    var writer = try request.sendBodyUnflushed(&buffer);
    if (zstd) try writeZstd(&writer.writer, body) else try writer.writer.writeAll(body);
    try writer.end();
    try request.connection.?.flush();
    return request.receiveHead(&.{});
}

/// Whether this build reads a subscription login: Claude's needs the anthropic family and
/// ChatGPT's the openai family.
const logins = engine.serves(.claude) or engine.serves(.codex);

/// The largest zstd block, `Block_Maximum_Size` for a 128 KiB window (RFC 8878, 3.1.1.2).
const zstd_block = 128 << 10;

/// The length of `writeZstd`'s frame for a body of `n` bytes: the magic number, the frame
/// header, and a 3-byte header per block, with one empty block for an empty body.
fn zstdLen(n: u64) u64 {
    return 4 + 2 + n + 3 * @max(1, std.math.divCeil(u64, n, zstd_block) catch unreachable);
}

/// Writes `body` as one zstd frame of raw blocks (RFC 8878, 3.1.1): the magic number, a frame
/// header with no content size, checksum, or dictionary and a 128 KiB window, then blocks of at
/// most `zstd_block` bytes, the last one marked. std has no zstd encoder.
fn writeZstd(w: *std.Io.Writer, body: []const u8) std.Io.Writer.Error!void {
    try w.writeAll(&.{ 0x28, 0xb5, 0x2f, 0xfd, 0x00, 7 << 3 });
    var at: u64 = 0;
    while (true) {
        // `@min` with a comptime bound narrows its type, and the shift below needs 24 bits.
        const size: u32 = @min(body.len - at, zstd_block);
        std.debug.assert(size <= zstd_block);
        const last = at + size == body.len;
        const header: u24 = @intCast(size << 3 | @intFromBool(last));
        try w.writeAll(&.{ @truncate(header), @truncate(header >> 8), @truncate(header >> 16) });
        try w.writeAll(body[at..][0..size]);
        at += size;
        std.debug.assert(at <= body.len);
        if (last) return;
    }
}

test "a zstd frame of raw blocks decodes to the body on both sides of each block bound" {
    // The zstd decoder of std reads the frames. A wrong block size, a missing last flag, or a frame
    // header the decoder refuses fails at one of these lengths.
    const gpa = std.testing.allocator;
    for ([_]u32{
        0,
        1,
        zstd_block - 1,
        zstd_block,
        zstd_block + 1,
        2 * zstd_block,
        2 * zstd_block + 7,
    }) |n| {
        const body = try gpa.alloc(u8, n);
        defer gpa.free(body);
        for (body, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 8));
        var frame: std.Io.Writer.Allocating = .init(gpa);
        defer frame.deinit();
        try writeZstd(&frame.writer, body);
        try std.testing.expectEqual(zstdLen(n), frame.written().len);
        var in: std.Io.Reader = .fixed(frame.written());
        const window = try gpa.alloc(
            u8,
            std.compress.zstd.default_window_len + std.compress.zstd.block_size_max,
        );
        defer gpa.free(window);
        var stream: std.compress.zstd.Decompress = .init(&in, window, .{});
        const got = try stream.reader.allocRemaining(gpa, .unlimited);
        defer gpa.free(got);
        try std.testing.expectEqualSlices(u8, body, got);
    }
}

/// Reads at least one byte, or zero at the end of the body.
fn readSome(reader: *std.Io.Reader, buffer: []u8) std.Io.Reader.Error!u32 {
    // The engine's read limit, a `u32`, sizes `buffer`.
    std.debug.assert(buffer.len > 0);
    std.debug.assert(buffer.len <= std.math.maxInt(u32));
    var vec: [1][]u8 = .{buffer};
    while (true) {
        const n = reader.readVec(&vec) catch |err| switch (err) {
            error.EndOfStream => return 0,
            else => return err,
        };
        std.debug.assert(n <= buffer.len);
        if (n > 0) return @intCast(n);
    }
}

/// The value of a retry header for `fuzzHeaders`.
const fuzz_values = [_][]const u8{
    "0",                             "120",                           "-1",                            "+5",
    "1.5",                           "99999999",                      "true",                          "18446744073709551615",
    "184467440737095516160",         " 7 ",                           "",                              "Sun, 31 Feb 2027 24:00:00 GMT",
    "Sun, 06 Nov 0001 08:49:37 GMT", "Sun, 06 Xyz 1994 08:49:37 GMT", "Sun, 00 Nov 1994 08:49:37 GMT", "Fri, 31 Dec 9999 23:59:59 GMT",
};

test "fuzz: a retry date reads as std.time.epoch writes it, and headers stay whole lines" {
    // Fuzzed with `zig build fuzz --fuzz`. Without it, the corpus runs once: the RFC's example
    // date, a leap day, the last second of a year, and values of a wrong shape.
    try std.testing.fuzz({}, fuzzHeaders, .{ .corpus = &.{
        fuzzEntry(&.{ 784_111_777, 0, 1, 2, 3 }),
        fuzzEntry(&.{ 951_782_400, 784_111_777, 3, 7, 16 }),
        fuzzEntry(&.{ 1_798_761_599, 5, 8, 10, 11 }),
        fuzzEntry(&.{ 0, 0, 15, 16, 14 }),
        fuzzEntry(&.{ 253_402_300_799, 1, 12, 13, 9 }),
    } });
}

/// A corpus entry as `fuzzHeaders` reads it: a date, the time now, and the three values.
fn fuzzEntry(comptime numbers: []const u64) []const u8 {
    const entry = comptime blk: {
        var bytes: []const u8 = "";
        for (numbers) |n| bytes = bytes ++ std.mem.toBytes(std.mem.nativeToLittle(u64, n));
        break :blk bytes[0..bytes.len].*;
    };
    return &entry;
}

fn fuzzHeaders(_: void, smith: *std.testing.Smith) anyerror!void {
    const testing = std.testing;
    // The last second of the year 9999, after which the form has no digits.
    const last = 253_402_300_799;
    const at = smith.valueRangeAtMost(u64, 0, last);
    const now = smith.valueRangeAtMost(u64, 0, last);
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = at };
    const year = epoch.getEpochDay().calculateYearDay();
    const day = year.calculateMonthDay();
    const time = epoch.getDaySeconds();
    const names = [_][]const u8{
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    };
    var buffer: [64]u8 = undefined;
    const date = try std.fmt.bufPrint(&buffer, "Mon, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        day.day_index + 1,         names[day.month.numeric() - 1],
        year.year,                 time.getHoursIntoDay(),
        time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    });
    try testing.expectEqual(@as(i64, @intCast(at)), httpDate(date).?);

    var list: [3]std.http.Header = undefined;
    for (&list, [_][]const u8{ "X-Should-Retry", "Retry-After-Ms", "Retry-After" }) |*h, name| {
        const i = smith.valueRangeAtMost(u8, 0, fuzz_values.len);
        h.* = .{ .name = name, .value = if (i == fuzz_values.len) date else fuzz_values[i] };
    }
    var out: [retry_head_bytes]u8 = undefined;
    const lines = out[0..retryHeaders(.{ .list = &list }, &out, @intCast(now))];
    try testing.expect(std.mem.endsWith(u8, lines, "\n"));
    try testing.expectEqual(3, std.mem.count(u8, lines, "\n"));
    const ms = retryAfterMs(lines);
    // A date sets the wait only when no milliseconds came, and a past one sets none.
    if (list[2].value.ptr != date.ptr) return;
    const own = std.fmt.parseFloat(f64, list[1].value) catch return;
    if (own != @floor(own) or own < 0 or own > 1e9 or list[1].value[0] == '+') return;
    try testing.expectEqual(@as(?u64, @intFromFloat(own)), ms);
}
