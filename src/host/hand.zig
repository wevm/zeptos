//! The brain's connection to one hand: `zeptos exec --runner-connect` dials a hand that listens,
//! as `zeptos hand --listen` does, sends its tool calls as `Call` requests, and reads the replies. The
//! calls of every agent of a tree share the connection and run side by side, `max_requests` at
//! once. A cell runs alone, after the requests before it. The `CancelTurn` that ends a turn names
//! its session alone, so it goes out beside the calls of other agents.
//! `zeptos exec --hand COMMAND` starts a hand instead and speaks the same frames over its stdin and
//! stdout, one a line, the stdio transport (spec deviation D-7).
//!
//! No task of its own reads the connection. One of the waiting callers reads it at a time, and
//! gives each reply to the caller whose request id it names.
//!
//! The dial carries a bearer header, the first frame is an `ack` with no ids, and the turn ends
//! with `CancelTurn`, as zeptos's recorded frames in `tests/golden/hand-direct-exec` show. The
//! frames are `core.remote`'s and `core.hands`'s. While a cell's request waits, the brain runs
//! each host tool a `callback` frame names and answers with `callback_result`, and skips a
//! `callback_cancel`, since its host tools run to their end on this thread.
//!
//! A hand is at `ws://` or `wss://`, at an IP address or a host name. `wss://` verifies the
//! certificate and its host against the system's certificates or `Address.ca_file`. A hand behind
//! a proxy that signs callers in by `authorization` takes that header from `Address.headers`, and
//! its own token travels in `token_header` instead.
//!
//! Bounds: a hand's message may be 1 MiB, the frame buffer, where the flag offers 64 MiB, and a
//! longer one drops the connection. One 40 s deadline covers TLS, the upgrade, and the catalog,
//! and the name lookup and the TCP connect before them are bounded by the system.
//!
//! `core.hands` (`specs/011-hands`, H1 to H6 and H9) decides each move of a request. Requests to a
//! hand whose catalog says `resumable` set `resumable`. An ack frees the reply on the hand.
//! A socket that drops is dialed again every 500 ms for at most 30 s, and the
//! request is resumed there: the hand sends the reply it kept, answers when a running call ends,
//! or answers that it never received the request. A hand with another `runtime_id` restarted and
//! lost the call, so its outcome is unknown, and a request that went out is never sent again.
//! The brain refuses a catalog without `runtime_id`, since a restarted hand would read as the
//! same runtime and its NOT_RECEIVED would commit a call that ran as not dispatched (H3).
//!
//! The ledger lives in memory, and the session's journal is the durable record (`specs/011-hands`,
//! H4 and H5 as restated on 2026-12-06). The engine journals a call's intent before it emits the
//! tool operation (J3), so a request reaches the hand only after that. The brain acks journaled
//! nested replies after the append, and other replies once read. A brain that dies without a
//! durable outcome never runs the call again (J4). Each new brain draws its first id
//! at random, so it never reads a reply the hand kept for an earlier one. A hand reached by stdio
//! ends with its pipes, so a drop there leaves the call unknown. A later call dials again too.
//!
//! A lazy hand (`Hand.lazy`) starts parked, with the directory it will report declared. The first
//! request connects it or starts its command, and `idle_ms` after the turn that used it ended, it
//! parks again: the connection closes, or the process ends. A dial that finds no hand repeats for
//! `reconnect_ms`, and a command runs once for each call that needs it. A hand that reports
//! another directory runs nothing.
//!
//! While a host tool runs, the brain holds the hand's frames, at most `max_held_frames` and
//! `max_held_bytes`. A hand that sends more fails the request with `error.Backlog`, and the brain
//! drops the connection, so the call's outcome is unknown.
const std = @import("std");
const dialer = @import("dialer.zig");
const spawnPlain = @import("spawn.zig").plain;
const core = @import("core");
const tls = std.crypto.tls;
const ws = core.websocket;
const remote = core.remote;
const json = core.json;

/// The brain's host tools a cell on the hand calls: their names, which an `Execute` or `Wait`
/// sends, and the function that runs one call and returns its text, allocated in `arena`.
pub const HostTools = struct {
    names: []const []const u8,
    ctx: *anyopaque,
    run: *const fn (
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        name: []const u8,
        input: []const u8,
        call_id: []const u8,
    ) error{OutOfMemory}!HostResult,
};

pub const HostResult = struct { text: []const u8, failed: bool };

/// One host tool call a cell made through a callback, and its result.
pub const Answered = struct { name: []const u8, result: HostResult };

pub const Error = error{
    InvalidUrl,
    /// A header or the token holds a character no header can, or a header is one the upgrade sets.
    InvalidHeader,
    ConnectFailed,
    /// The server's certificate is not trusted, or it answered the upgrade with something other
    /// than 101 and the right accept key, or it answered a request with `Err`, whose message is
    /// in `Options.message`.
    Refused,
    /// The connection dropped and the hand, reached again, never received the request, so it
    /// did not run.
    NotDispatched,
    /// The connection ended or broke a protocol rule.
    Dropped,
    /// The hand sent a frame zeptos cannot read, or a catalog without `runtime_id`.
    BadFrame,
    /// The hand sent more than `max_held_frames` frames or `max_held_bytes` bytes while a host
    /// tool of the brain ran. The brain dropped the connection, so the call's outcome is unknown.
    Backlog,
    /// The upgrade and the catalog took longer than the deadline.
    TimedOut,
    OutOfMemory,
    Canceled,
};

/// How long the upgrade and the catalog may take together: 40 s.
pub const handshake_ms: u64 = 40_000;

/// The `max_frame_bytes` request flag: 64 MiB.
pub const max_frame_bytes: u64 = 64 << 20;

/// How long a brain whose connection dropped dials the hand again before the call's outcome is
/// unknown: 30 s, a dial every `redial_ms`.
pub const reconnect_ms: u64 = 30_000;
const redial_ms: u64 = 500;

/// The frames, and their bytes, the brain holds while one host tool runs. A hand sends one reply
/// and the updates and callbacks of the cell that waits, so 64 frames and 4 MiB, four frames of
/// the largest size, cover a hand that keeps the protocol.
const max_held_frames: u32 = 64;
const max_held_bytes: u32 = 4 << 20;

/// The most requests one connection holds at once. One past them waits for another to end.
pub const max_requests: u32 = 64;

/// Carries the hand's token when `Address.headers` sets `authorization` for a proxy.
pub const token_header = "x-zeptos-hand-token";

/// How a listening hand is reached.
pub const Address = struct {
    /// `ws://` or `wss://`, then an IP address or a host name, with an optional port and path.
    url: []const u8,
    token: []const u8 = "",
    /// Sent with each upgrade, such as the `authorization` of a proxy in front of the hand.
    headers: []const std.http.Header = &.{},
    /// A PEM file of the certificates `wss://` trusts in place of the system's.
    ca_file: ?[]const u8 = null,

    const Target = struct {
        secure: bool,
        host: []const u8,
        port: u16,
        authority: []const u8,
        path: []const u8,
    };

    /// The parts of the URL, which borrow it.
    fn target(a: Address) error{InvalidUrl}!Target {
        for (a.url) |c| if (c <= ' ' or c >= 0x7f or c == '#') return error.InvalidUrl;
        const secure = std.mem.startsWith(u8, a.url, "wss://");
        if (!secure and !std.mem.startsWith(u8, a.url, "ws://")) return error.InvalidUrl;
        const tail = a.url[if (secure) 6 else 5..];
        const slash = std.mem.indexOfScalar(u8, tail, '/') orelse tail.len;
        const authority = tail[0..slash];
        const end = if (std.mem.startsWith(u8, authority, "["))
            (std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidUrl) + 1
        else
            std.mem.indexOfScalar(u8, authority, ':') orelse authority.len;
        const host = std.mem.trim(u8, authority[0..end], "[]");
        const given = authority[end..];
        if (given.len > 0 and given[0] != ':') return error.InvalidUrl;
        const port = if (given.len == 0)
            @as(u16, if (secure) 443 else 80)
        else
            std.fmt.parseInt(u16, given[1..], 10) catch return error.InvalidUrl;
        if (port == 0) return error.InvalidUrl;
        if (std.Io.net.IpAddress.parse(host, port)) |_| {} else |_| _ = std.Io.net.HostName.init(host) catch return error.InvalidUrl;
        return .{
            .secure = secure,
            .host = host,
            .port = port,
            .authority = authority,
            .path = if (slash == tail.len) "/" else tail[slash..],
        };
    }

    fn check(a: Address) error{ InvalidUrl, InvalidHeader }!void {
        _ = try a.target();
        if (!plain(a.token)) return error.InvalidHeader;
        for (a.headers) |h| {
            if (h.name.len == 0 or !plain(h.value)) return error.InvalidHeader;
            for (h.name) |c| if (!std.ascii.isAlphanumeric(c) and
                std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return error.InvalidHeader;
            if (std.ascii.startsWithIgnoreCase(h.name, "sec-websocket-"))
                return error.InvalidHeader;
            for ([_][]const u8{ "connection", "host", "upgrade", token_header }) |own|
                if (std.ascii.eqlIgnoreCase(h.name, own)) return error.InvalidHeader;
        }
    }

    /// Whether `value` ends no header line.
    fn plain(value: []const u8) bool {
        for (value) |c| if ((c < ' ' and c != '\t') or c == 0x7f) return false;
        return true;
    }

    /// Whether `headers` sign the brain in at a proxy, which takes the place of the hand's bearer.
    fn authorizes(a: Address) bool {
        for (a.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "authorization")) return true;
        return false;
    }

    fn dupe(a: Address, arena: std.mem.Allocator) error{OutOfMemory}!Address {
        const headers = try arena.alloc(std.http.Header, a.headers.len);
        for (a.headers, headers) |from, *to| to.* = .{
            .name = try arena.dupe(u8, from.name),
            .value = try arena.dupe(u8, from.value),
        };
        return .{
            .url = try arena.dupe(u8, a.url),
            .token = try arena.dupe(u8, a.token),
            .headers = headers,
            .ca_file = if (a.ca_file) |path| try arena.dupe(u8, path) else null,
        };
    }
};

/// A TLS connection. One task may read it while another writes, as each side has its own keys,
/// buffers, and counter. A server that asks for new client keys (TLS 1.3 `update_requested`)
/// breaks the connection, since Zig 0.17.1's client never announces them, and the brain resumes
/// its requests on another.
const Secure = struct {
    stream: std.Io.net.Stream,
    reader: std.Io.net.Stream.Reader,
    writer: std.Io.net.Stream.Writer,
    client: tls.Client,
    buffers: [4][tls.Client.min_buffer_len]u8,

    /// Verifies the server for `host`.
    fn greet(
        s: *Secure,
        h: *Hand,
        host: []const u8,
    ) error{ Canceled, Dropped, Refused }!void {
        var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
        h.io.random(&entropy);
        s.client = tls.Client.init(&s.reader.interface, &s.writer.interface, .{
            .host = .{ .explicit = host },
            .ca = .{ .bundle = .{
                .gpa = h.gpa,
                .io = h.io,
                .lock = &h.trusted_lock,
                .bundle = &h.trusted,
            } },
            .read_buffer = &s.buffers[2],
            .write_buffer = &s.buffers[3],
            .entropy = &entropy,
            .realtime_now = std.Io.Clock.real.now(h.io),
            // A WebSocket ends with its own close frame.
            .allow_truncation_attacks = true,
        }) catch |err| {
            if (s.reader.err) |cause| if (cause == error.Canceled) return error.Canceled;
            if (s.writer.err) |cause| if (cause == error.Canceled) return error.Canceled;
            return switch (err) {
                error.ReadFailed, error.WriteFailed, error.TlsConnectionTruncated => error.Dropped,
                else => error.Refused,
            };
        };
    }

    /// Returns decrypted bytes, or 0 at the end. A canceled read keeps the record it was in.
    fn read(s: *Secure, buf: []u8) error{ Canceled, Dropped }!usize {
        const r = &s.client.reader;
        s.reader.err = null;
        while (r.bufferedLen() == 0) r.fillMore() catch |err| {
            if (err == error.EndOfStream) return 0;
            const cause = s.reader.err orelse return error.Dropped;
            return if (cause == error.Canceled) error.Canceled else error.Dropped;
        };
        const n = @min(buf.len, r.bufferedLen());
        @memcpy(buf[0..n], r.buffered()[0..n]);
        r.toss(n);
        return n;
    }

    fn write(s: *Secure, head: []const u8, body: []const u8) std.Io.Writer.Error!void {
        try s.client.writer.writeAll(head);
        try s.client.writer.writeAll(body);
        try s.client.writer.flush();
        try s.writer.interface.flush();
    }
};

/// Where frames travel: WebSocket messages on a socket, or one JSON frame a line over a pipe
/// pair, the stdio transport (`zeptos hand --stdio`).
pub const Wire = union(enum) {
    socket: std.Io.net.Stream,
    secure: *Secure,
    lines: struct { in: std.Io.File, out: std.Io.File },
    /// A dropped socket, closed, until a dial opens another.
    down,

    pub fn read(wire: Wire, io: std.Io, buf: []u8) error{ Canceled, Dropped }!u32 {
        // Every caller reads into a fixed input buffer of a few KiB.
        std.debug.assert(buf.len > 0);
        std.debug.assert(buf.len <= std.math.maxInt(u32));
        var bufs = [_][]u8{buf};
        const n = switch (wire) {
            .socket => |s| s.read(io, &bufs),
            .secure => |s| s.read(buf),
            .lines => |l| l.in.readStreaming(io, &bufs),
            .down => return error.Dropped,
        } catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            error.EndOfStream => 0,
            else => error.Dropped,
        };
        std.debug.assert(n <= buf.len);
        return @intCast(n);
    }

    pub fn writeAll(wire: Wire, io: std.Io, bytes: []const u8) error{Dropped}!void {
        return wire.writeFrame(io, "", bytes);
    }

    /// Writes `head` then `body` in one write when they fit the buffer, and with no flush
    /// between them otherwise. A frame sent as two small writes waits for the peer's delayed
    /// ACK under Nagle's algorithm, about 40 ms on Linux, so each call paid it twice.
    pub fn writeFrame(
        wire: Wire,
        io: std.Io,
        head: []const u8,
        body: []const u8,
    ) error{Dropped}!void {
        var buf: [4096]u8 = undefined;
        switch (wire) {
            .socket => |s| {
                var w = s.writer(io, &buf);
                w.interface.writeAll(head) catch return error.Dropped;
                w.interface.writeAll(body) catch return error.Dropped;
                w.interface.flush() catch return error.Dropped;
            },
            .secure => |s| s.write(head, body) catch return error.Dropped,
            .lines => |l| {
                var w = l.out.writerStreaming(io, &buf);
                w.interface.writeAll(head) catch return error.Dropped;
                w.interface.writeAll(body) catch return error.Dropped;
                w.interface.flush() catch return error.Dropped;
            },
            .down => return error.Dropped,
        }
    }
};

/// Collects one line of the stdio transport in `buffer`, which bounds it.
pub const Lines = struct {
    buffer: []u8,
    /// The bytes of the current line, at most `buffer.len`.
    len: u32 = 0,
    /// The last call returned a line, so the next one starts a new line.
    taken: bool = false,

    /// Takes bytes from `pending` up to and including a newline, and returns the line without
    /// it once it is whole. `error.TooLong` when a line fills the buffer.
    pub fn take(self: *Lines, pending: *[]const u8) error{TooLong}!?[]const u8 {
        if (self.taken) {
            self.len = 0;
            self.taken = false;
        }
        std.debug.assert(self.buffer.len <= std.math.maxInt(u32));
        std.debug.assert(self.len <= self.buffer.len);
        const end = std.mem.indexOfScalar(u8, pending.*, '\n');
        const piece = pending.*[0 .. end orelse pending.len];
        if (piece.len > self.buffer.len - self.len) return error.TooLong;
        @memcpy(self.buffer[self.len..][0..piece.len], piece);
        self.len += @intCast(piece.len);
        pending.* = pending.*[@min(pending.len, piece.len + 1)..];
        if (end == null) return null;
        self.taken = true;
        return self.buffer[0..self.len];
    }
};

pub const Hand = struct {
    /// The host's tool names, borrowed for the life of this attachment.
    allowed_tools: ?[]const []const u8 = null,
    gpa: std.mem.Allocator,
    io: std.Io,
    wire: Wire,
    /// The hand's process on the stdio transport.
    child: ?std.process.Child = null,
    lines: Lines = .{ .buffer = &.{} },
    /// Set by the deadline's task when it ends a handshake that ran too long.
    timed_out: std.atomic.Value(bool) = .init(false),
    reader: ws.Reader,
    buffer: []u8,
    /// The catalog's name, workspace, and tool count, owned.
    name: []u8,
    workspace: ?[]u8,
    tools: u32,
    /// Whether the hand keeps a reply until its `ack` and answers `resume`, from its catalog.
    resumable: bool = false,
    /// The hand runs Code Mode cells: its first catalog leaves out `tools_only`.
    cells: bool = false,
    next_id: u64 = 1,
    /// Names this attachment's cells on the hand, which drops the ones an earlier brain left.
    cell_run: u64 = 1,
    /// Guards the ledger, the flights, and the fields that follow. No caller holds it while it
    /// reads, writes, or dials.
    mutex: std.Io.Mutex = .init,
    /// Wakes every waiting caller: a reply came, the reader left, or a request ended.
    changed: std.Io.Condition = .init,
    /// One caller reads the connection or dials it again. The others wait for `changed`.
    busy: bool = false,
    /// How many requests run, whether one runs alone, and how many wait to.
    active: u32 = 0,
    alone: bool = false,
    waiting_alone: u32 = 0,
    /// Raised each time the hand could not be reached again.
    gave_up: u32 = 0,
    /// Where a dropped connection dials again, in `addresses`. Null on the stdio transport, whose
    /// hand ends with its pipes.
    redial: ?Address = null,
    addresses: std.heap.ArenaAllocator,
    /// The certificates `wss://` trusts, read once.
    trusted: std.crypto.Certificate.Bundle = .empty,
    trusted_lock: std.Io.RwLock = .init,
    /// The command a parked hand starts, owned, and its environment, the caller's.
    command: ?[]u8 = null,
    environ: ?*const std.process.Environ.Map = null,
    /// The hand holds no request and no connection, so the next request may reach a new one.
    /// Only a lazy hand parks.
    parked: bool = false,
    is_lazy: bool = false,
    /// The directory a hand reported in place of the declared one, owned.
    elsewhere: ?[]u8 = null,
    /// How long a lazy hand stays after its session's turn. Null keeps it until `close`.
    idle_ms: ?u32 = null,
    /// The session's turn used the hand and has not ended.
    in_turn: bool = false,
    /// How many `run_on_hand` calls of agents use the hand. Each pauses between its requests.
    agent_calls: u32 = 0,
    /// The task that parks the hand.
    idle: ?std.Io.Future(void) = null,
    /// The ledger of the requests, which `core.hands` decides for. A request's slot is its call in
    /// the ledger, and its frames carry the id in its flight.
    ledger: core.hands.State = .{ .calls = &.{} },
    calls: [max_requests]core.hands.Call = @splat(.{}),
    flights: [max_requests]Flight = @splat(.{}),
    /// Guards whole frames out, and which connection takes them. An ack goes out under it alone,
    /// so no caller's wait holds one back.
    writer: std.Io.Mutex = .init,
    /// The runtime allowed to receive acks, null between connections.
    runtime: ?u64 = null,
    /// The runtime of the first catalog, and whether a later one had another. A hand that restarted
    /// forgot what the session read.
    first_runtime: ?u64 = null,
    restarted: bool = false,
    /// The number of the connection that is open, as the ledger counts them.
    link: u32 = 0,
    /// Bytes read from the socket that the frame reader had no room for yet.
    input: [16384]u8 = undefined,
    pending: []const u8 = &.{},
    /// Text frames read while a host tool ran, oldest first, which `readText` returns before it
    /// reads more. They live in the arena of the request that read them.
    held: std.ArrayList([]const u8) = .empty,

    /// A request in flight. `id` is 0 in a free one.
    const Flight = struct {
        id: u64 = 0,
        /// The caller's, which waits, so the reader may put the reply there.
        arena: ?std.mem.Allocator = null,
        result: ?remote.Result = null,
        ack: ?Ack = null,
    };

    /// What a request may do besides wait for its reply.
    pub const Options = struct {
        /// Takes the ack of the reply, which the caller sends once its journal holds the result.
        /// Without it the request acks the reply itself.
        ack: ?*?Ack = null,
        /// The last instant the caller's lease permits the request to go out, on `Clock.boot`.
        lease: ?*const Lease = null,
        /// Set to the message of an `Err` reply, in the request's arena.
        message: ?*[]const u8 = null,
        /// Runs with no other request, for a cell.
        alone: bool = false,
        /// The session has no past, which the hand hears unless it restarted since.
        fresh: bool = false,
        /// Answers the `callback` frames of a cell. Null answers each with an `Err`.
        host_tools: ?HostTools = null,
        /// Takes each host tool call the callbacks made, oldest first, in the request's arena, so
        /// a cell the connection fails under can name the calls it made through the brain.
        answered: ?*std.ArrayList(Answered) = null,
    };

    /// A lease's end in milliseconds on `Clock.boot`, which its owner moves as it renews.
    pub const Lease = std.atomic.Value(i64);

    /// Dials `address`, which is copied, sends the token, and reads the hand's catalog.
    pub fn dial(
        gpa: std.mem.Allocator,
        io: std.Io,
        address: Address,
        deadline_ms: u64,
    ) Error!*Hand {
        try address.check();
        const self = try create(gpa, io);
        errdefer self.close();
        self.redial = try address.dupe(self.addresses.allocator());
        try self.connect(deadline_ms);
        return self;
    }

    /// A connection's first request id: a random draw below 2^52. A hand keeps an unacked reply
    /// by its id for its whole life, so a brain that restarted, or a second brain, would read
    /// that reply for a new call that reused its id. JavaScript reads ids as numbers, exact up to
    /// 2^53.
    fn firstId(io: std.Io) u64 {
        var bytes: [8]u8 = undefined;
        io.random(&bytes);
        return 1 + (std.mem.readInt(u64, &bytes, .little) >> 12);
    }

    /// Opens the socket to the redial URL and runs the handshake. On failure no socket is open.
    fn connect(self: *Hand, deadline_ms: u64) Error!void {
        const target = try self.redial.?.target();
        if (target.secure and self.trusted.map.count() == 0) try self.trust();
        const io = dialer.over(self.io);
        const stream = (if (std.Io.net.IpAddress.parse(target.host, target.port)) |address|
            address.connect(io, .{ .mode = .stream })
        else |_|
            // `check` read it as a host name.
            (std.Io.net.HostName.init(target.host) catch unreachable)
                .connect(io, target.port, .{ .mode = .stream })) catch |err|
            return if (err == error.Canceled) error.Canceled else error.ConnectFailed;
        self.wire = wire: {
            if (!target.secure) break :wire .{ .socket = stream };
            errdefer stream.close(self.io);
            const s = try self.gpa.create(Secure);
            s.* = .{
                .stream = stream,
                .reader = stream.reader(self.io, &s.buffers[0]),
                .writer = stream.writer(self.io, &s.buffers[1]),
                .client = undefined,
                .buffers = undefined,
            };
            break :wire .{ .secure = s };
        };
        errdefer self.hangUp();
        self.reader = ws.Reader.init(.client, self.buffer);
        self.pending = &.{};
        self.timed_out.store(false, .release);
        // The connector sets TCP_NODELAY. Without it, the request after the first `ack`, which
        // gets no reply, waits for the hand's delayed ACK, about 40 ms on Linux. A failure leaves
        // the default, only slower.
        // `std.posix.setsockopt` stops the process when the peer already reset the connection.
        const on: c_int = 1;
        _ = std.posix.system.setsockopt(
            stream.socket.handle,
            std.posix.IPPROTO.TCP,
            std.posix.TCP.NODELAY,
            std.mem.asBytes(&on),
            @sizeOf(c_int),
        );
        try self.handshake(deadline_ms, target);
    }

    /// Reads the certificates that `wss://` trusts.
    fn trust(self: *Hand) Error!void {
        const now = std.Io.Clock.real.now(self.io);
        const read = if (self.redial.?.ca_file) |path|
            self.trusted.addCertsFromFilePath(self.gpa, self.io, now, .cwd(), path)
        else
            self.trusted.rescan(self.gpa, self.io, now);
        read catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            else => error.ConnectFailed,
        };
    }

    /// Starts `command` under `sh -c` and speaks the stdio transport over its stdin and stdout,
    /// as `zeptos exec --hand 'ssh host zeptos hand --stdio'` does. Its stderr is zeptos's.
    pub fn spawn(
        gpa: std.mem.Allocator,
        io: std.Io,
        command: []const u8,
        environ: ?*const std.process.Environ.Map,
        deadline_ms: u64,
    ) Error!*Hand {
        const self = try create(gpa, io);
        errdefer self.close();
        self.command = try gpa.dupe(u8, command);
        self.environ = environ;
        try self.start(deadline_ms);
        return self;
    }

    /// How a parked hand is reached, and the directory it will report.
    pub const Lazy = struct {
        /// Exactly one of `address` and `command`.
        address: ?Address = null,
        command: ?[]const u8 = null,
        environ: ?*const std.process.Environ.Map = null,
        idle_ms: ?u32 = null,
        workspace: []const u8,
    };

    /// A hand that connects or starts with the first request. The strings are copied, and
    /// `environ` outlives the hand.
    pub fn lazy(
        gpa: std.mem.Allocator,
        io: std.Io,
        options: Lazy,
    ) error{ InvalidHeader, InvalidUrl, OutOfMemory }!*Hand {
        std.debug.assert(options.workspace.len > 0);
        const self = try create(gpa, io);
        errdefer self.close();
        self.is_lazy = true;
        self.parked = true;
        self.idle_ms = options.idle_ms;
        self.workspace = try gpa.dupe(u8, options.workspace);
        self.environ = options.environ;
        if (options.command) |command| {
            self.command = try gpa.dupe(u8, command);
            return self;
        }
        const address = options.address orelse return error.InvalidUrl;
        try address.check();
        self.redial = try address.dupe(self.addresses.allocator());
        return self;
    }

    /// A hand without a connection.
    fn create(gpa: std.mem.Allocator, io: std.Io) error{OutOfMemory}!*Hand {
        const self = try gpa.create(Hand);
        errdefer gpa.destroy(self);
        const buffer = try gpa.alloc(u8, 1 << 20);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .addresses = .init(gpa),
            .wire = .down,
            .lines = .{ .buffer = buffer },
            .reader = ws.Reader.init(.client, buffer),
            .buffer = buffer,
            .name = &.{},
            .workspace = null,
            .tools = 0,
        };
        self.ledger.calls = &self.calls;
        self.next_id = firstId(io);
        self.cell_run = firstId(io);
        return self;
    }

    /// Starts the command and runs the handshake. On failure no process runs.
    fn start(self: *Hand, deadline_ms: u64) Error!void {
        std.debug.assert(self.wire == .down);
        std.debug.assert(self.child == null);
        self.child = spawnPlain(
            self.io,
            .{
                .argv = &.{ "sh", "-c", self.command.? },
                .environ_map = self.environ,
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .inherit,
                .pgid = 0,
            },
        ) catch return error.ConnectFailed;
        const child = &self.child.?;
        self.wire = .{ .lines = .{ .in = child.stdout.?, .out = child.stdin.? } };
        errdefer self.hangUp();
        self.lines = .{ .buffer = self.buffer };
        self.pending = &.{};
        self.timed_out.store(false, .release);
        try self.handshake(deadline_ms, null);
    }

    /// Closes the socket, or ends the hand's process: end of input ends the hand, and SIGTERM to
    /// its group bounds a hand that does not stop.
    fn hangUp(self: *Hand) void {
        // A cancel must not leave the process unreaped.
        const protection = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(protection);
        switch (self.wire) {
            .socket => |s| s.close(self.io),
            .secure => |s| {
                s.stream.close(self.io);
                self.gpa.destroy(s);
            },
            .lines => {
                self.child.?.stdin.?.close(self.io);
                self.child.?.stdin = null;
                std.posix.kill(-self.child.?.id.?, .TERM) catch {};
                self.child.?.kill(self.io);
                self.child = null;
            },
            .down => {},
        }
        self.wire = .down;
    }

    /// TLS and the upgrade on a socket, then the opening `ack` and the catalog, within `deadline_ms`.
    /// A deadline that passes ends the connection, or the hand's process, so the read fails.
    fn handshake(
        self: *Hand,
        deadline_ms: u64,
        socket: ?Address.Target,
    ) Error!void {
        var deadline = self.io.concurrent(watch, .{ self, deadline_ms }) catch null;
        defer if (deadline) |*d| d.cancel(self.io);
        self.greet(
            socket,
        ) catch |err| return if (self.timed_out.load(.acquire)) error.TimedOut else err;
    }

    fn greet(self: *Hand, socket: ?Address.Target) Error!void {
        if (self.wire == .secure) try self.wire.secure.greet(self, socket.?.host);
        if (socket) |target| try self.upgrade(target);
        // The brain opens with an `ack` of nothing, as a brain with no replies to settle.
        try self.send("{\"type\":\"ack\",\"ids\":[]}");
        try self.readCatalog();
    }

    fn watch(self: *Hand, deadline_ms: u64) void {
        self.io.sleep(.fromMilliseconds(@intCast(deadline_ms)), .awake) catch return;
        self.timed_out.store(true, .release);
        self.cut();
    }

    /// Ends the connection, or the hand's process, so whoever reads it sees the end.
    fn cut(self: *Hand) void {
        switch (self.wire) {
            .socket => |s| s.shutdown(self.io, .both) catch {},
            .secure => |s| s.stream.shutdown(self.io, .both) catch {},
            // The whole group, since a child of the shell may hold the pipe open.
            .lines => std.posix.kill(-self.child.?.id.?, .KILL) catch {},
            .down => {},
        }
    }

    pub fn close(self: *Hand) void {
        self.stopIdle();
        // A close with no payload.
        if (self.wire != .down and self.reader.sendClose()) self.writeFrame(.close, "") catch {};
        self.hangUp();
        self.addresses.deinit();
        self.trusted.deinit(self.gpa);
        if (self.command) |command| self.gpa.free(command);
        if (self.elsewhere) |path| self.gpa.free(path);
        self.gpa.free(self.buffer);
        self.gpa.free(self.name);
        if (self.workspace) |w| self.gpa.free(w);
        self.gpa.destroy(self);
    }

    fn upgrade(self: *Hand, target: Address.Target) Error!void {
        const address = self.redial.?;
        var nonce: [16]u8 = undefined;
        self.io.random(&nonce);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &nonce);
        var head: std.Io.Writer.Allocating = .init(self.gpa);
        defer head.deinit();
        head.writer.print(
            "GET {s} HTTP/1.1\r\nHost: {s}\r\nConnection: Upgrade\r\nUpgrade: " ++
                "websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: " ++
                "{s}\r\n{s}{s}\r\n",
            .{
                target.path,
                target.authority,
                &key,
                if (address.authorizes()) token_header ++ ": " else "Authorization: Bearer ",
                address.token,
            },
        ) catch return error.OutOfMemory;
        for (address.headers) |h|
            head.writer.print("{s}: {s}\r\n", .{ h.name, h.value }) catch return error.OutOfMemory;
        head.writer.writeAll("\r\n") catch return error.OutOfMemory;
        try self.writeAll(head.written());
        // The response head, read a byte at a time so no frame byte after it is consumed.
        var response: [4096]u8 = undefined;
        var n: u32 = 0;
        while (n < 4 or !std.mem.eql(u8, response[n - 4 .. n], "\r\n\r\n")) {
            if (n == response.len) return error.Refused;
            if (try self.readSome(response[n .. n + 1]) == 0) return error.Dropped;
            n += 1;
        }
        const text = response[0..n];
        if (!std.mem.startsWith(u8, text, "HTTP/1.1 101")) return error.Refused;
        const accept = ws.acceptKey(&key);
        var lines = std.mem.splitSequence(u8, text, "\r\n");
        while (lines.next()) |line| {
            const sep = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(line[0..sep], "sec-websocket-accept")) continue;
            if (std.mem.eql(u8, std.mem.trim(u8, line[sep + 1 ..], " "), &accept)) return;
        }
        return error.Refused;
    }

    fn readCatalog(self: *Hand) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const frame = try self.readFrame(arena.allocator());
        const catalog = switch (frame) {
            .catalog => |c| c,
            else => return error.BadFrame,
        };
        const T = []const json.Raw;
        const defs = json.parse(
            T,
            arena.allocator(),
            catalog.definitions,
        ) catch return error.BadFrame;
        if (self.is_lazy) {
            if (self.elsewhere) |path| self.gpa.free(path);
            self.elsewhere = null;
            const reported = catalog.workspace orelse "";
            if (!std.mem.eql(u8, self.workspace.?, reported)) {
                self.elsewhere = try self.gpa.dupe(u8, reported);
                return error.Refused;
            }
        }
        // A hand that starts anew may offer other tools, since the prompt names none of them.
        if (self.name.len > 0 and !self.parked and (self.tools != defs.len or self.cells == catalog.tools_only or
            !std.mem.eql(u8, self.workspace orelse "", catalog.workspace orelse "")))
            return error.Refused;
        self.tools = @intCast(defs.len);
        self.resumable = catalog.resumable;
        // H3: a catalog without a runtime id cannot show that the hand restarted.
        const runtime_id = catalog.runtime_id orelse return error.BadFrame;
        const runtime = std.hash.Wyhash.hash(0, runtime_id);
        self.mutex.lockUncancelable(self.io);
        _ = core.hands.step(&self.ledger, .{ .connected = runtime });
        self.restarted = self.restarted or runtime != (self.first_runtime orelse runtime);
        self.first_runtime = self.first_runtime orelse runtime;
        const link = self.ledger.conn;
        self.mutex.unlock(self.io);
        self.writer.lockUncancelable(self.io);
        self.runtime = runtime;
        self.link = link;
        self.writer.unlock(self.io);
        // A dialed-again hand keeps the catalog it named first: the session's requests already
        // name it.
        if (self.name.len > 0) return;
        self.cells = !catalog.tools_only;
        self.name = try self.gpa.dupe(u8, catalog.name orelse "hand");
        if (self.is_lazy) return;
        if (catalog.workspace) |w| self.workspace = try self.gpa.dupe(u8, w);
    }

    /// Ends session `session_id`'s turn on the hand with `CancelTurn`, so the hand counts the
    /// next turn. A hand that cannot be reached has no turn left to end, and neither does a parked
    /// one, which stays parked. Counts `idle_ms` from here.
    pub fn endTurn(self: *Hand, session_id: []const u8) error{OutOfMemory}!void {
        if (!self.leaveTurn()) return;
        defer self.restLater();
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        _ = self.request(
            arena.allocator(),
            .{ .cancel_turn = .{ .session_id = session_id } },
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }

    /// Counts `idle_ms` from here, without a `CancelTurn`. An agent's turn ends so on a hand of its
    /// own, as on a hand it shares.
    pub fn endAgentTurn(self: *Hand) void {
        if (self.leaveTurn()) self.restLater();
    }

    /// Notes that an agent's `run_on_hand` call uses the hand, which then stays until `endCall`.
    /// Several agents may call it at once.
    pub fn beginCall(self: *Hand) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.agent_calls += 1;
    }

    /// Ends what `beginCall` began, and counts `idle_ms` from here. While the session's own turn
    /// uses the hand, its end counts.
    pub fn endCall(self: *Hand) void {
        self.stopIdle();
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.agent_calls -= 1;
        }
        self.restLater();
    }

    /// Returns whether the hand is still connected, or not yet.
    fn leaveTurn(self: *Hand) bool {
        self.stopIdle();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.in_turn = false;
        return !self.parked;
    }

    fn stopIdle(self: *Hand) void {
        self.mutex.lockUncancelable(self.io);
        var idle = self.idle;
        self.idle = null;
        self.mutex.unlock(self.io);
        // `rest` takes the mutex, so the wait for its end must not hold it.
        if (idle) |*task| task.cancel(self.io);
    }

    fn restLater(self: *Hand) void {
        const ms = self.idle_ms orelse return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Another caller's wait counts from its own start, and starts over with each request.
        if (self.in_turn or self.idle != null) return;
        // Without a task the hand stays until `close`.
        self.idle = self.io.concurrent(rest, .{ self, ms }) catch null;
    }

    /// Notes that the session's own turn uses the hand, which then stays until `endTurn`, however
    /// long the model thinks, since the turn's background commands run there.
    pub fn beginTurn(self: *Hand) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.in_turn = true;
    }

    /// Whether a `beginTurn` has no `endTurn` yet.
    pub fn inTurn(self: *Hand) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.in_turn;
    }

    /// Parks the hand once no request came for `ms`, unless another turn took it. The agents a
    /// turn leaves running call on, so each of their requests starts the wait over.
    fn rest(self: *Hand, ms: u32) void {
        std.debug.assert(self.is_lazy);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            const seen = self.next_id;
            {
                self.mutex.unlock(self.io);
                defer self.mutex.lockUncancelable(self.io);
                self.io.sleep(.fromMilliseconds(ms), .awake) catch return;
            }
            if (self.in_turn or self.parked) return;
            if (self.next_id != seen or self.active > 0 or self.busy or self.agent_calls > 0) continue;
            // A request that comes meanwhile waits for `busy`, then reaches the hand again.
            self.busy = true;
            _ = core.hands.step(&self.ledger, .dropped);
            self.mutex.unlock(self.io);
            if (self.reader.sendClose()) self.writeFrame(.close, "") catch {};
            self.disconnect();
            self.mutex.lockUncancelable(self.io);
            self.busy = false;
            self.parked = true;
            self.changed.broadcast(self.io);
            return;
        }
    }

    /// Runs one call on the hand and returns its output text, allocated in `arena`.
    pub fn call(
        self: *Hand,
        arena: std.mem.Allocator,
        operation: remote.Operation,
        options: Options,
    ) Error!remote.Output {
        const value = try self.request(arena, operation, options);
        return remote.outputFromWire(arena, value) catch error.BadFrame;
    }

    pub const Ack = struct {
        hand: *Hand,
        runtime: u64,
        id: u64,

        pub fn send(ack: Ack) void {
            const h = ack.hand;
            h.writer.lockUncancelable(h.io);
            defer h.writer.unlock(h.io);
            if (h.runtime != ack.runtime) return;
            var small: [64]u8 = undefined;
            var w: json.Out = .init(&small);
            core.hands.writeAck(&w, &.{ack.id}) catch unreachable;
            h.writeLocked(.text, w.written()) catch {};
        }
    };

    /// Sends one request and returns its `Ok` value, in `arena`. An `Err` reply is
    /// `error.Refused`. `core.hands` decides each move: a reply is acked once read, and a
    /// connection that drops is dialed again for `reconnect_ms` and each request resumed there, so
    /// a call runs at most once. A hand that restarted, or one reached by stdio, leaves the outcome
    /// unknown, `error.Dropped`.
    pub fn request(
        self: *Hand,
        arena: std.mem.Allocator,
        operation: remote.Operation,
        options: Options,
    ) Error![]const u8 {
        const operation_text = try arena.alloc(u8, remote.operationSize(operation));
        var op: json.Out = .init(operation_text);
        remote.writeOperation(&op, operation) catch return error.OutOfMemory;
        const frame = try arena.alloc(u8, op.written().len + 512);
        const x = try self.enter(arena, options.alone);
        defer self.leave(x);
        return self.run(x, .{ .buffer = frame, .operation = op.written() }, options);
    }

    /// Whether a connection to the hand stands now.
    pub fn attached(self: *Hand) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.ledger.up;
    }

    /// Sends one request and waits for nothing: its reply names no flight, so the reader drops it. A
    /// hand that is out of reach does not hear it.
    pub fn tell(self: *Hand, operation: remote.Operation) void {
        // `operationSize` bounds an operation without a payload at 4096 bytes.
        std.debug.assert(remote.operationSize(operation) <= 4096);
        var buffer: [3 * 4096]u8 = undefined;
        var op: json.Out = .init(buffer[0..4096]);
        remote.writeOperation(&op, operation) catch return;
        self.mutex.lockUncancelable(self.io);
        const id = self.next_id;
        self.next_id += 1;
        self.mutex.unlock(self.io);
        var out: json.Out = .init(buffer[4096..]);
        core.hands.writeRequest(&out, id, op.written(), .{}) catch return;
        self.writer.lockUncancelable(self.io);
        defer self.writer.unlock(self.io);
        if (self.runtime == null) return;
        self.writeLocked(.text, out.written()) catch {};
    }

    /// Takes a slot for a request, once no request that runs alone is in the way.
    fn enter(self: *Hand, arena: std.mem.Allocator, alone: bool) Error!u32 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (alone) {
            self.waiting_alone += 1;
            defer self.waiting_alone -= 1;
            while (self.active > 0) try self.changed.wait(self.io, &self.mutex);
        } else while (self.alone or self.waiting_alone > 0 or self.active == max_requests)
            try self.changed.wait(self.io, &self.mutex);
        std.debug.assert(!self.alone);
        std.debug.assert(self.active < max_requests);
        self.active += 1;
        self.alone = alone;
        const x: u32 = for (self.flights, 0..) |f, i| {
            if (f.id == 0) break @intCast(i);
        } else unreachable;
        self.flights[x] = .{ .id = self.next_id, .arena = arena };
        self.next_id += 1;
        self.calls[x] = .{};
        // The hand is attached before the session's first request, which names it.
        _ = core.hands.step(&self.ledger, .{ .admit = x });
        return x;
    }

    /// Frees a request's slot. A reply that still comes has no flight and is dropped.
    fn leave(self: *Hand, x: u32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        std.debug.assert(self.active > 0);
        std.debug.assert(self.flights[x].id != 0);
        self.flights[x] = .{};
        self.calls[x] = .{};
        self.active -= 1;
        self.alone = false;
        self.held = .empty;
        self.changed.broadcast(self.io);
    }

    /// A request's operation, and the buffer its frame is written to.
    const Outgoing = struct { buffer: []u8, operation: []const u8 };

    fn run(self: *Hand, x: u32, outgoing: Outgoing, options: Options) Error![]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const c = &self.calls[x];
        const gave_up = self.gave_up;
        while (true) {
            const before = c.phase;
            const link = self.ledger.conn;
            switch (core.hands.act(&self.ledger, x)) {
                // H4: the journal holds the call's intent before its tool operation reaches the
                // host (J3), and the request row is the brain's own, in memory.
                .record => _ = core.hands.step(&self.ledger, .{ .recorded = x }),
                .send => {
                    try self.io.checkCancel();
                    if (options.lease) |lease| {
                        const now = std.Io.Clock.boot.now(self.io).toMilliseconds();
                        if (now >= lease.load(.acquire)) {
                            if (options.message) |m|
                                m.* = "The lease expired before the hand call started.";
                            return error.Refused;
                        }
                    }
                    self.sendUnlocked(link, writeRequest(outgoing, .{
                        .id = self.flights[x].id,
                        .resumable = self.resumable,
                        .fresh = options.fresh and !self.restarted,
                    }));
                },
                .resume_call => {
                    var small: [64]u8 = undefined;
                    var w: json.Out = .init(&small);
                    core.hands.writeResume(&w, &.{self.flights[x].id}) catch unreachable;
                    self.sendUnlocked(link, w.written());
                },
                // `deliver` takes the ack with the reply, while the connection still stands.
                .ack, .store => unreachable,
                .commit => |commit| return self.outcome(x, commit.outcome, options),
                // A move with no plan, such as an outcome found unknown, asks again.
                .none => if (c.phase == before) {
                    if (!self.ledger.up and self.gave_up != gave_up) {
                        const path = self.elsewhere orelse return error.NotDispatched;
                        if (options.message) |m| m.* = try self.flights[x].arena.?.print(
                            "The hand works in {s}, not in {s}, so this call did not run.",
                            .{ path, self.workspace.? },
                        );
                        return error.Refused;
                    }
                    if (self.busy)
                        try self.changed.wait(self.io, &self.mutex)
                    else if (self.ledger.up)
                        try self.readOne(x, options)
                    else
                        try self.reconnect();
                },
            }
        }
    }

    fn writeRequest(
        outgoing: Outgoing,
        options: struct { id: u64, resumable: bool, fresh: bool },
    ) []const u8 {
        var out: json.Out = .init(outgoing.buffer);
        core.hands.writeRequest(&out, options.id, outgoing.operation, .{
            .max_frame_bytes = max_frame_bytes,
            .compact = true,
            .output_prefix = true,
            .resumable = options.resumable,
            .answers = true,
            .asks = true,
            .shared_images = true,
            .fresh = options.fresh,
        }) catch unreachable;
        return out.written();
    }

    /// What request `x` returns, with its reply acked or the ack given to the caller.
    fn outcome(
        self: *Hand,
        x: u32,
        committed: core.hands.Outcome,
        options: Options,
    ) Error![]const u8 {
        const flight = &self.flights[x];
        if (flight.ack) |ack| {
            flight.ack = null;
            if (options.ack) |pending| pending.* = ack else {
                self.mutex.unlock(self.io);
                defer self.mutex.lockUncancelable(self.io);
                // A failed ack leaves the reply kept on the hand, which frees it at its next `ack`
                // or with the session, so the call's outcome stands.
                ack.send();
            }
        }
        switch (committed) {
            .value => switch (flight.result.?) {
                .ok => |value| return value,
                .err => |message| {
                    if (options.message) |m| m.* = message;
                    return error.Refused;
                },
            },
            .not_dispatched => return error.NotDispatched,
            .unknown => return error.Dropped,
        }
    }

    /// Writes a frame on connection `link` without the lock. A later connection never takes it,
    /// since the hand would run a request there whose resume it already answered (H3).
    fn sendUnlocked(self: *Hand, link: u32, text: []const u8) void {
        self.mutex.unlock(self.io);
        defer self.mutex.lockUncancelable(self.io);
        self.writer.lockUncancelable(self.io);
        defer self.writer.unlock(self.io);
        if (self.runtime == null or self.link != link) return;
        // The reader sees the end, dials again, and the request is resumed there.
        self.writeLocked(.text, text) catch self.cut();
    }

    /// Reads one frame for whoever waits on it, with the lock released meanwhile. Request `x`'s
    /// caller reads, and only a request that runs alone gets callbacks.
    fn readOne(self: *Hand, x: u32, options: Options) Error!void {
        std.debug.assert(!self.busy);
        std.debug.assert(self.ledger.up);
        self.busy = true;
        self.mutex.unlock(self.io);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const read = self.readFrame(scratch.allocator());
        const answered: Error!void = if (read) |frame| switch (frame) {
            .callback => |c| if (options.alone)
                self.answerCallback(self.flights[x].arena.?, c, options),
            else => {},
        } else |_| {};
        self.mutex.lockUncancelable(self.io);
        self.busy = false;
        self.changed.broadcast(self.io);
        const frame = read catch |err| switch (err) {
            error.Dropped => return self.reconnect(),
            error.BadFrame => {
                // It may have been any request's reply, so none of them can wait for it.
                self.forget();
                return error.BadFrame;
            },
            else => return err,
        };
        try answered;
        if (frame == .reply) self.deliver(frame.reply.id, frame.reply.result) catch |err| {
            self.forget();
            return err;
        };
    }

    /// Gives a reply to the request it names, and takes its ack (H5, H9).
    fn deliver(self: *Hand, id: u64, result: remote.Result) error{OutOfMemory}!void {
        std.debug.assert(id != 0);
        const x: u32 = for (self.flights, 0..) |f, i| {
            if (f.id == id) break @intCast(i);
        } else return;
        const flight = &self.flights[x];
        const kind: core.hands.Reply = switch (result) {
            .err => |e| if (std.mem.eql(u8, e, core.hands.not_received)) .not_received else .value,
            .ok => .value,
        };
        const held: remote.Result = switch (result) {
            .ok => |value| .{ .ok = try flight.arena.?.dupe(u8, value) },
            .err => |message| .{ .err = try flight.arena.?.dupe(u8, message) },
        };
        const reply: core.hands.Event = .{ .reply = .{ .id = core.hands.id(x), .reply = kind } };
        if (core.hands.step(&self.ledger, reply) == .none) return;
        flight.result = held;
        _ = core.hands.step(&self.ledger, .{ .stored = x });
        if (core.hands.act(&self.ledger, x) == .ack)
            flight.ack = .{ .hand = self, .runtime = self.ledger.runtime, .id = id };
        std.debug.assert(flight.ack != null);
    }

    /// Leaves the outcome of every request the hand holds unknown.
    fn forget(self: *Hand) void {
        for (0..max_requests) |x|
            _ = core.hands.step(&self.ledger, .{ .deadline = @intCast(x) });
    }

    /// Runs the host tool a `callback` frame names and sends its `callback_result`. A name the
    /// brain lacks answers with an `Err`. A failed send leaves the cell to end with the connection.
    /// While the tool runs on a socket, `keepAlive` reads on, so the hand's heartbeat, which drops
    /// a brain silent for a whole period (20 s on `zeptos hand`), keeps the connection and its cell.
    fn answerCallback(
        self: *Hand,
        arena: std.mem.Allocator,
        callback: @FieldType(remote.Frame, "callback"),
        options: Options,
    ) Error!void {
        const name = callback.name;
        const Context = struct { call_id: json.String = .{ .value = "" } };
        const context = json.parse(Context, arena, callback.context) catch Context{};
        const call_id = context.call_id.value;
        var kept_arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer kept_arena.deinit();
        var kept: std.ArrayList([]const u8) = .empty;
        var keep = if (self.wire != .lines) self.io.concurrent(
            keepAlive,
            .{ self, kept_arena.allocator(), &kept },
        ) catch null else null;
        const result: HostResult = run: {
            const tools = options.host_tools orelse break :run .{
                .text = try arena.print("the brain has no host tool named `{s}`", .{name}),
                .failed = true,
            };
            for (tools.names) |n| if (std.mem.eql(u8, n, name)) break :run try tools.run(
                tools.ctx,
                arena,
                name,
                callback.input,
                call_id,
            );
            break :run .{
                .text = try arena.print("the brain has no host tool named `{s}`", .{name}),
                .failed = true,
            };
        };
        // A drop the task read shows again at the request loop's next read.
        const held = if (keep) |*k| k.cancel(self.io) else {};
        if (options.answered) |calls|
            try calls.append(arena, .{ .name = try arena.dupe(u8, name), .result = result });
        if (held) |_| {} else |err| if (err == error.Backlog) {
            // The frames past the bound are still unread, so the connection goes, and the call
            // in flight is unknown.
            self.mutex.lockUncancelable(self.io);
            _ = core.hands.step(&self.ledger, .dropped);
            self.forget();
            self.mutex.unlock(self.io);
            self.disconnect();
            return error.Backlog;
        }
        self.held = .empty;
        try self.held.ensureTotalCapacity(arena, kept.items.len);
        for (kept.items) |text| self.held.appendAssumeCapacity(try arena.dupe(u8, text));
        var out: json.Out = .init(try arena.alloc(u8, result.text.len * 6 + 96));
        remote.writeCallbackResult(&out, callback.id, result.failed, result.text) catch unreachable;
        self.send(out.written()) catch {};
    }

    /// Reads frames until canceled, answering pings, and keeps each text frame in `kept`, in
    /// `arena`, the task's own. `error.Backlog` past `max_held_frames` or `max_held_bytes`.
    fn keepAlive(
        self: *Hand,
        arena: std.mem.Allocator,
        kept: *std.ArrayList([]const u8),
    ) Error!void {
        std.debug.assert(self.wire != .lines);
        std.debug.assert(kept.items.len == 0);
        var bytes: u64 = 0;
        while (true) {
            const text = try self.readText(arena);
            bytes += text.len;
            if (kept.items.len >= max_held_frames or bytes > max_held_bytes) return error.Backlog;
            try kept.append(arena, text);
        }
    }

    /// After the connection dropped: dials the hand again every `redial_ms` until it answers or
    /// `reconnect_ms` passes, then `core.hands` compares its runtime. Cannot reach a hand on the
    /// stdio transport, one that keeps no replies, or one past the grace, which leaves the outcome
    /// of the requests it holds unknown. The lock is released while it dials. A lazy hand that
    /// is out of reach parks, so the next request reaches for it anew.
    fn reconnect(self: *Hand) Error!void {
        std.debug.assert(!self.busy);
        self.busy = true;
        _ = core.hands.step(&self.ledger, .dropped);
        self.mutex.unlock(self.io);
        const reached = self.redialed();
        self.mutex.lockUncancelable(self.io);
        self.busy = false;
        self.changed.broadcast(self.io);
        if (try reached) {
            self.parked = false;
            return;
        }
        self.forget();
        self.gave_up += 1;
        self.parked = self.is_lazy;
    }

    fn redialed(self: *Hand) Error!bool {
        self.disconnect();
        if (self.redial == null) {
            // The process that dropped held what it ran, so only a parked hand starts another.
            if (!self.parked) return false;
            self.start(handshake_ms) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => return false,
            };
            return true;
        }
        if (!self.resumable and !self.parked) return false;
        const started: std.Io.Timestamp = .now(self.io, .awake);
        while (started.untilNow(self.io, .awake).toMilliseconds() < reconnect_ms) {
            if (self.connect(handshake_ms)) return true else |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                error.Refused => return false,
                else => {},
            }
            try self.io.sleep(.fromMilliseconds(redial_ms), .awake);
        }
        return false;
    }

    fn disconnect(self: *Hand) void {
        self.writer.lockUncancelable(self.io);
        defer self.writer.unlock(self.io);
        self.runtime = null;
        self.hangUp();
    }

    pub fn send(self: *Hand, text: []const u8) Error!void {
        try self.writeFrame(.text, text);
    }

    fn writeFrame(self: *Hand, opcode: ws.Opcode, payload: []const u8) Error!void {
        self.writer.lockUncancelable(self.io);
        defer self.writer.unlock(self.io);
        try self.writeLocked(opcode, payload);
    }

    /// Writes one masked frame. The payload is masked in a copy, a piece at a time.
    fn writeLocked(self: *Hand, opcode: ws.Opcode, payload: []const u8) Error!void {
        // The stdio transport carries text frames only, one a line. JSON escapes every newline
        // inside a frame, so a newline ends one.
        if (self.wire == .lines) {
            if (opcode != .text) return;
            return self.wire.writeFrame(self.io, payload, "\n");
        }
        // A cancel of `keepAlive` never ends a pong half written.
        const protection = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(protection);
        var key: [4]u8 = undefined;
        self.io.random(&key);
        var head: [ws.max_header]u8 = undefined;
        // The header goes out with the first piece, in one write.
        var first = ws.header(&head, opcode, true, payload.len, key);
        var piece: [4096]u8 = undefined;
        // A byte offset into the payload, which may exceed a `u32` in principle.
        var at: u64 = 0;
        while (true) {
            const n = @min(piece.len, payload.len - at);
            @memcpy(piece[0..n], payload[at..][0..n]);
            ws.mask(piece[0..n], key, at);
            self.wire.writeFrame(self.io, first, piece[0..n]) catch return error.Dropped;
            first = "";
            at += n;
            std.debug.assert(at <= payload.len);
            if (at == payload.len) break;
        }
    }

    /// Reads until a text message decodes as a frame, answering pings and closes on the way.
    pub fn readFrame(self: *Hand, arena: std.mem.Allocator) Error!remote.Frame {
        return remote.decode(arena, try self.readText(arena), max_frame_bytes) catch error.BadFrame;
    }

    /// Reads until a text message, in `arena`, answering pings and closes on the way.
    pub fn readText(self: *Hand, arena: std.mem.Allocator) Error![]const u8 {
        if (self.held.items.len > 0) return arena.dupe(u8, self.held.orderedRemove(0));
        while (true) {
            if (self.wire == .lines) {
                const line = self.lines.take(&self.pending) catch return error.Dropped;
                if (line) |l| return arena.dupe(u8, l);
                const n = try self.readSome(&self.input);
                if (n == 0) return error.Dropped;
                self.pending = self.input[0..n];
                continue;
            }
            if (self.pending.len > 0) self.pending = self.pending[self.reader.push(self.pending)..];
            const message = self.reader.next() catch return error.Dropped;
            if (self.reader.reply) |reply| {
                self.reader.reply = null;
                try self.writeFrame(reply.opcode, reply.bytes());
            }
            if (message) |m| switch (m) {
                .text => |t| return arena.dupe(u8, t),
                .close => return error.Dropped,
                else => continue,
            };
            if (self.pending.len > 0) continue;
            const n = try self.readSome(&self.input);
            if (n == 0) return error.Dropped;
            self.pending = self.input[0..n];
        }
    }

    fn readSome(self: *Hand, buf: []u8) Error!u32 {
        return self.wire.read(self.io, buf);
    }

    fn writeAll(self: *Hand, bytes: []const u8) Error!void {
        return self.wire.writeAll(self.io, bytes);
    }
};

const testing = std.testing;

/// The hand side of `tests/golden/hand-direct-exec`, played from its recorded frames: it
/// answers the upgrade for bearer `t`, sends the recorded catalog, answers each request with
/// the next recorded reply under the request's id, and keeps the brain's frames.
const Peer = struct {
    listener: std.Io.net.Server,
    catalog: []const u8,
    replies: []const []const u8,
    brain: std.ArrayList([]u8) = .empty,
    closed: bool = false,

    fn run(peer: *Peer, io: std.Io, gpa: std.mem.Allocator) !void {
        const stream = try peer.listener.accept(io);
        defer stream.close(io);
        var head: [4096]u8 = undefined;
        var n: u32 = 0;
        while (n < 4 or !std.mem.eql(u8, head[n - 4 .. n], "\r\n\r\n")) {
            var one = [_][]u8{head[n .. n + 1]};
            if (try stream.read(io, &one) == 0) return error.EndOfStream;
            n += 1;
        }
        const key_at = std.mem.indexOf(u8, head[0..n], "Sec-WebSocket-Key: ").? + 19;
        const key = head[key_at..][0..24];
        var buf: [1024]u8 = undefined;
        var w = stream.writer(io, &buf);
        if (std.mem.indexOf(u8, head[0..n], "\r\nAuthorization: Bearer t\r\n") == null) {
            try w.interface.writeAll("HTTP/1.1 401 Unauthorized\r\ncontent-length: 0\r\n\r\n");
            return w.interface.flush();
        }
        try w.interface.print(
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: " ++
                "Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
            .{&ws.acceptKey(key)},
        );
        try send(&w.interface, peer.catalog);
        const frames = try gpa.alloc(u8, 1 << 20);
        defer gpa.free(frames);
        var reader: ws.Reader = .init(.server, frames);
        var input: [4096]u8 = undefined;
        var replied: u32 = 0;
        while (true) {
            const message = try reader.next() orelse {
                var into = [_][]u8{&input};
                const got = try stream.read(io, &into);
                if (got == 0) return;
                std.debug.assert(reader.push(input[0..got]) == got);
                continue;
            };
            switch (message) {
                .text => |text| {
                    try peer.brain.append(gpa, try gpa.dupe(u8, text));
                    const at = std.mem.indexOf(u8, text, "\"id\":") orelse continue;
                    if (!std.mem.startsWith(u8, text, "{\"type\":\"request\"")) continue;
                    const end = std.mem.indexOfScalarPos(u8, text, at, ',').?;
                    const reply = try std.mem.replaceOwned(
                        u8,
                        gpa,
                        peer.replies[replied],
                        "\"<id>\"",
                        text[at + 5 .. end],
                    );
                    defer gpa.free(reply);
                    replied += 1;
                    try send(&w.interface, reply);
                },
                .close => {
                    peer.closed = true;
                    var h: [ws.max_header]u8 = undefined;
                    try w.interface.writeAll(ws.header(&h, .close, true, 0, null));
                    return w.interface.flush();
                },
                else => {},
            }
        }
    }

    fn send(w: *std.Io.Writer, text: []const u8) !void {
        var h: [ws.max_header]u8 = undefined;
        try w.writeAll(ws.header(&h, .text, true, text.len, null));
        try w.writeAll(text);
        try w.flush();
    }
};

test "a call runs on a hand that plays the recorded frames, and the brain sends the recorded frames" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The recorded frames, one JSON object a line. Each hand frame is sent as the golden holds
    // it, with its request id put back.
    const golden = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "tests/golden/hand-direct-exec/frames.jsonl",
        arena,
        .limited(1 << 20),
    );
    const Line = struct { from: []const u8, frame: ?std.json.Value = null };
    var brain_want: std.ArrayList([]const u8) = .empty;
    var catalog: []const u8 = "";
    var replies: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, golden, "\n"), '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSliceLeaky(
            Line,
            arena,
            line,
            .{ .ignore_unknown_fields = true },
        );
        const frame = parsed.frame orelse continue;
        const text = try std.json.Stringify.valueAlloc(arena, frame, .{});
        if (std.mem.eql(u8, parsed.from, "brain")) {
            try brain_want.append(arena, text);
        } else if (std.mem.startsWith(u8, text, "{\"type\":\"catalog\"")) {
            catalog = text;
        } else {
            // `"<id-N>"` marks where the hand put the request's id.
            const at = std.mem.indexOf(u8, text, "\"<id-").?;
            const end = std.mem.indexOfScalarPos(u8, text, at + 1, '"').? + 1;
            try replies.append(
                arena,
                try std.mem.concat(arena, u8, &.{ text[0..at], "\"<id>\"", text[end..] }),
            );
        }
    }

    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var peer: Peer = .{
        .listener = try address.listen(io, .{}),
        .catalog = catalog,
        .replies = replies.items,
    };
    defer {
        for (peer.brain.items) |b| gpa.free(b);
        peer.brain.deinit(gpa);
        peer.listener.deinit(io);
    }
    var future = try io.concurrent(Peer.run, .{ &peer, io, gpa });
    const url = try arena.print("ws://127.0.0.1:{d}/", .{peer.listener.socket.address.getPort()});
    const hand = try Hand.dial(gpa, io, .{ .url = url, .token = "t" }, handshake_ms);
    try testing.expectEqualStrings("h1", hand.name);
    try testing.expectEqual(@as(u32, 12), hand.tools);
    const session = "01a1f816-d94e-7000-91ed-b64012a98ba9";
    const output = try hand.call(arena, .{ .call = .{ .name = "exec_command", .input = "{\"cmd\":\"echo hi\"}", .context = .{
        .model = "custom-gpt",
        .session_id = session,
        .call_id = "call_zcEcho",
        .turn_id = session ++ ":1",
        .output_token_budget = 2500,
        .host_context = "01a1f816-d950-7001-b85f-9b95aeccf0c5",
    } } }, .{});
    // The recorded reply's prefix joined with its structured output, as the model read it.
    try testing.expectEqualStrings(
        "Chunk ID: <chunk>\nWall time: <seconds> seconds\nProcess exited with code 0\nOriginal " ++
            "token count: 1\nOutput:\nhi\n",
        output.output,
    );
    try testing.expect(output.success);
    try testing.expectEqualStrings(
        "null",
        try hand.request(arena, .{ .cancel_turn = .{ .session_id = session } }, .{}),
    );
    hand.close();
    try future.await(io);
    try testing.expect(peer.closed);

    // The brain's frames are the recorded ones with their ids, session, and host context named
    // back. Request ids count up from a random first id, named `<id-N>` in order.
    try testing.expectEqual(brain_want.items.len, peer.brain.items.len);
    var request_ids: std.ArrayList([]const u8) = .empty;
    for (peer.brain.items) |got| if (std.mem.startsWith(u8, got, "{\"type\":\"request\",\"id\":")) {
        const at = "{\"type\":\"request\",\"id\":".len;
        try request_ids.append(arena, got[at..std.mem.indexOfScalarPos(u8, got, at, ',').?]);
    };
    try testing.expectEqual(2, request_ids.items.len);
    try testing.expectEqual(
        try std.fmt.parseInt(u64, request_ids.items[0], 10) + 1,
        try std.fmt.parseInt(u64, request_ids.items[1], 10),
    );
    for (brain_want.items, peer.brain.items) |want, got| {
        var named = try std.mem.replaceOwned(u8, arena, got, session, "<session_id-1>");
        named = try std.mem.replaceOwned(
            u8,
            arena,
            named,
            "01a1f816-d950-7001-b85f-9b95aeccf0c5",
            "<host_context-1>",
        );
        for (request_ids.items, 1..) |id, n| {
            named = try std.mem.replaceOwned(
                u8,
                arena,
                named,
                try arena.print("\"id\":{s},", .{id}),
                try arena.print("\"id\":\"<id-{d}>\",", .{n}),
            );
            named = try std.mem.replaceOwned(
                u8,
                arena,
                named,
                try arena.print("\"ids\":[{s}]", .{id}),
                try arena.print("\"ids\":[\"<id-{d}>\"]", .{n}),
            );
        }
        try testing.expectEqualStrings(want, named);
    }
}

test "the stdio transport's lines come out whole at every split point and byte at a time" {
    // Expected lines written by hand: an empty line between two frames is a line too.
    const input = "{\"a\":1}\n{\"b\":\"x\\ny\"}\n\n{}\n";
    const want = [_][]const u8{ "{\"a\":1}", "{\"b\":\"x\\ny\"}", "", "{}" };
    var buffer: [32]u8 = undefined;
    for (0..input.len + 1) |split| {
        var lines: Lines = .{ .buffer = &buffer };
        var got: u32 = 0;
        for ([_][]const u8{ input[0..split], input[split..] }) |part| {
            var pending = part;
            while (try lines.take(&pending)) |line| : (got += 1) try testing.expectEqualStrings(
                want[got],
                line,
            );
            try testing.expectEqual(0, pending.len);
        }
        try testing.expectEqual(want.len, got);
    }
    var lines: Lines = .{ .buffer = &buffer };
    var got: u32 = 0;
    for (0..input.len) |i| {
        var pending = input[i .. i + 1];
        if (try lines.take(&pending)) |line| {
            try testing.expectEqualStrings(want[got], line);
            got += 1;
        }
    }
    try testing.expectEqual(want.len, got);
    // A line of exactly the buffer's size fits, and one byte more does not.
    var exact: Lines = .{ .buffer = buffer[0..4] };
    var fits: []const u8 = "abcd\n";
    try testing.expectEqualStrings("abcd", (try exact.take(&fits)).?);
    var over: []const u8 = "abcde\n";
    try testing.expectError(error.TooLong, exact.take(&over));
}

test "a hand that sends no catalog fails the dial and the spawn at the deadline" {
    const io = testing.io;
    // A listener that accepts the connection and never answers the upgrade.
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(
        &url_buf,
        "ws://127.0.0.1:{d}/",
        .{listener.socket.address.getPort()},
    );
    const started: std.Io.Timestamp = .now(io, .awake);
    try testing.expectError(error.TimedOut, Hand.dial(testing.allocator, io, .{ .url = url, .token = "t" }, 200));
    // A process that never writes.
    try testing.expectError(
        error.TimedOut,
        Hand.spawn(testing.allocator, io, "sleep 30", null, 200),
    );
    try testing.expect(started.untilNow(io, .awake).toMilliseconds() < 10_000);
}
