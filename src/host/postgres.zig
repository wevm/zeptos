//! A Postgres client for `store.Postgres`: a pool of connections that speak protocol 3.0
//! (https://www.postgresql.org/docs/17/protocol-flow.html). Zig's standard library has no driver,
//! where a TypeScript host passes `pg`'s `Pool`.
//!
//! `run` sends every statement of a call at once and reads the answers after, so a call takes one
//! round trip whatever it holds. Statements are unnamed, so a pooler in front of the server, such
//! as PgBouncer in transaction mode, may answer each call from another server connection.
//!
//! Sign-in is by trust, cleartext, MD5, or SCRAM-SHA-256 (RFC 5802, RFC 7677), whose server
//! signature is checked. Passwords are used as they are, without SASLprep.
//!
//! Bounds: `Options.max_connections` connections, `max_message_bytes` for one message of the
//! server, `connect_ms` to connect and sign in, and `answer_ms` for a call's answer.
const std = @import("std");
const dialer = @import("dialer.zig");
const within = @import("login.zig").within;

const Allocator = std.mem.Allocator;
const Certificate = std.crypto.Certificate;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const Md5 = std.crypto.hash.Md5;
const Sha256 = std.crypto.hash.sha2.Sha256;
const assert = std.debug.assert;
const tls = std.crypto.tls;

/// Postgres refuses to build a value longer than 1 GB.
const max_message_bytes = 1 << 30;
const connect_ms = 15_000;

/// A host that vanished or a dropped route ends no connection, so only a deadline ends the wait. A
/// client of the store server gives up on a request after 30 s, and hears of the failure before.
const answer_ms = 20_000;

pub const Options = struct {
    max_connections: u32 = 10,
    /// Hears why a call or a connection failed, in the server's words. From any thread.
    fail: ?*const fn (message: []const u8) void = null,
};

pub const Param = union(enum) {
    int: i64,
    text: ?[]const u8,
    /// A `bigint[]`.
    ints: []const i64,
    /// A `text[]`.
    texts: []const []const u8,
};

pub const Statement = struct { sql: []const u8, params: []const Param = &.{} };

/// The first column of each row that one statement returned.
pub const Rows = []const []const u8;

pub const Error = error{
    OutOfMemory,
    /// A row with the same unique key exists.
    Exists,
    /// The server refused a statement, and nothing of the call was committed.
    Refused,
    /// The connection is gone or could not open. A call that was sent may have been committed.
    Lost,
};

/// Why a connection ended.
const Cause = Error || std.Io.net.HostName.ConnectError || std.Io.net.Stream.Reader.Error ||
    std.Io.net.Stream.Writer.Error || std.Io.Reader.Error || tls.Client.InitError ||
    std.crypto.errors.Error || error{
    /// The server broke the protocol.
    InvalidMessage,
    /// The server asks for a sign-in that this client does not speak.
    UnknownSignIn,
    /// The server did not prove that it knows the password.
    ServerNotProven,
};

/// Where a URL points, and how to sign in there.
const Target = struct {
    host: std.Io.net.HostName,
    port: u16,
    user: []const u8,
    password: []const u8,
    database: []const u8,
    secure: bool,
    /// The file of the certificates to trust, in place of the system's.
    root: ?[]const u8,

    /// Reads `postgres://user:password@host:port/database?sslmode=verify-full`.
    fn parse(arena: Allocator, url: []const u8) error{ OutOfMemory, InvalidUrl }!Target {
        const uri = std.Uri.parse(url) catch return error.InvalidUrl;
        const known = std.mem.eql(u8, uri.scheme, "postgres") or
            std.mem.eql(u8, uri.scheme, "postgresql");
        if (!known) return error.InvalidUrl;
        const name = try raw(arena, uri.host orelse return error.InvalidUrl);
        const user = if (uri.user) |user| try raw(arena, user) else "postgres";
        const path = std.mem.trimStart(u8, try raw(arena, uri.path), "/");
        const local = std.mem.eql(u8, name, "localhost") or std.mem.startsWith(u8, name, "127.");
        var target: Target = .{
            .host = std.Io.net.HostName.init(name) catch return error.InvalidUrl,
            .port = uri.port orelse 5432,
            .user = user,
            .password = if (uri.password) |password| try raw(arena, password) else "",
            .database = if (path.len > 0) path else user,
            .secure = !local,
            .root = null,
        };
        var pairs = std.mem.splitScalar(u8, if (uri.query) |q| q.percent_encoded else "", '&');
        while (pairs.next()) |pair| {
            const at = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            const value = try raw(arena, .{ .percent_encoded = pair[at + 1 ..] });
            if (std.mem.eql(u8, pair[0..at], "sslrootcert")) target.root = value;
            if (!std.mem.eql(u8, pair[0..at], "sslmode")) continue;
            const Mode = enum { disable, require, @"verify-ca", @"verify-full" };
            const mode = std.meta.stringToEnum(Mode, value) orelse return error.InvalidUrl;
            target.secure = mode != .disable;
        }
        for ([_][]const u8{ user, target.database, target.password }) |text|
            if (std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidUrl;
        return target;
    }

    fn raw(arena: Allocator, part: std.Uri.Component) error{OutOfMemory}![]const u8 {
        return arena.dupe(u8, try part.toRawMaybeAlloc(arena));
    }
};

pub const Pool = struct {
    gpa: Allocator,
    io: std.Io,
    options: Options,
    arena: std.heap.ArenaAllocator,
    target: Target,
    bundle: Certificate.Bundle = .empty,
    bundle_lock: std.Io.RwLock = .init,
    /// Guards every field below.
    mutex: std.Io.Mutex = .init,
    freed: std.Io.Condition = .init,
    idle: std.ArrayList(*Connection) = .empty,
    /// The connections in use and idle.
    open: u32 = 0,

    pub const InitError = error{
        OutOfMemory,
        /// Not a `postgres://` URL, or one with an `sslmode` that would not verify the server.
        InvalidUrl,
        /// The certificates to trust could not be read.
        Unavailable,
    };

    /// Opens no connection yet.
    pub fn init(gpa: Allocator, io: std.Io, url: []const u8, options: Options) InitError!Pool {
        assert(options.max_connections > 0);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const target: Target = try .parse(arena.allocator(), url);
        var pool: Pool = .{
            .gpa = gpa,
            .io = io,
            .options = options,
            .arena = arena,
            .target = target,
        };
        errdefer pool.bundle.deinit(gpa);
        try pool.idle.ensureTotalCapacity(gpa, options.max_connections);
        errdefer pool.idle.deinit(gpa);
        if (!target.secure) return pool;
        const now = std.Io.Clock.real.now(io);
        if (target.root) |path| {
            const cwd = std.Io.Dir.cwd();
            pool.bundle.addCertsFromFilePath(gpa, io, now, cwd, path) catch
                return error.Unavailable;
        } else pool.bundle.rescan(gpa, io, now) catch return error.Unavailable;
        return pool;
    }

    /// No call may be running.
    pub fn deinit(p: *Pool) void {
        assert(p.idle.items.len == p.open);
        for (p.idle.items) |c| {
            c.leave();
            c.close(p);
        }
        p.idle.deinit(p.gpa);
        p.bundle.deinit(p.gpa);
        p.arena.deinit();
    }

    /// Runs `statements` in one round trip and returns the rows of each, allocated in `arena`.
    /// They are one transaction. From any thread: a call waits for a free connection.
    ///
    /// A server that restarted leaves the pool's idle connections dead, so a call that loses one
    /// runs again on another and sets `repeated`: its first attempt may have been committed. A call
    /// without an answer in `answer_ms` fails, since the next connection may be as silent.
    pub fn run(
        p: *Pool,
        arena: Allocator,
        statements: []const Statement,
        repeated: *bool,
    ) Error![]const Rows {
        assert(statements.len > 0);
        while (true) {
            const taken = try p.take();
            const c = taken.connection;
            const answer = within(p.io, answer_ms, Connection.run, .{ c, p, arena, statements }) orelse {
                p.report("the server did not answer in time");
                p.drop(c);
                return error.Lost;
            };
            const rows = answer catch |err| {
                const again = err == error.Lost and taken.reused and !c.canceled;
                switch (err) {
                    error.Exists, error.Refused => p.give(c),
                    // Unread answers would answer the next call.
                    error.OutOfMemory, error.Lost => p.drop(c),
                }
                if (!again) return err;
                repeated.* = true;
                continue;
            };
            p.give(c);
            return rows;
        }
    }

    fn take(p: *Pool) Error!struct { connection: *Connection, reused: bool } {
        {
            p.mutex.lockUncancelable(p.io);
            defer p.mutex.unlock(p.io);
            while (true) {
                if (p.idle.pop()) |c| return .{ .connection = c, .reused = true };
                if (p.open < p.options.max_connections) break;
                p.freed.wait(p.io, &p.mutex) catch {
                    p.io.recancel();
                    return error.Lost;
                };
            }
            p.open += 1;
        }
        errdefer p.closed();
        const c = within(p.io, connect_ms, Connection.open, .{p}) orelse {
            p.report("the server did not answer in time");
            return error.Lost;
        };
        return .{ .connection = try c, .reused = false };
    }

    fn give(p: *Pool, c: *Connection) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        p.idle.appendAssumeCapacity(c);
        p.freed.signal(p.io);
    }

    fn drop(p: *Pool, c: *Connection) void {
        c.close(p);
        p.closed();
    }

    fn closed(p: *Pool) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        assert(p.open > 0);
        p.open -= 1;
        p.freed.signal(p.io);
    }

    fn ended(p: *const Pool, err: Cause) void {
        var buffer: [128]u8 = undefined;
        p.report(std.fmt.bufPrint(&buffer, "the connection ended: {t}", .{err}) catch
            "the connection ended");
    }

    fn report(p: *const Pool, message: []const u8) void {
        if (p.options.fail) |fail| fail(message);
    }
};

const Connection = struct {
    stream: std.Io.net.Stream,
    reader: std.Io.net.Stream.Reader,
    writer: std.Io.net.Stream.Writer,
    secure: ?tls.Client = null,
    canceled: bool = false,
    buffers: [4][tls.Client.min_buffer_len]u8,

    fn open(p: *Pool) Error!*Connection {
        const c = try p.gpa.create(Connection);
        errdefer p.gpa.destroy(c);
        const at = p.target;
        const stream = at.host.connect(dialer.over(p.io), at.port, .{ .mode = .stream }) catch |err| {
            if (err == error.Canceled) p.io.recancel() else p.ended(err);
            return error.Lost;
        };
        errdefer stream.close(p.io);
        c.* = .{
            .stream = stream,
            .reader = stream.reader(p.io, &c.buffers[0]),
            .writer = stream.writer(p.io, &c.buffers[1]),
            .buffers = undefined,
        };
        if (at.secure) try c.encrypt(p);
        c.start(p) catch |err| return c.lost(p, err);
        return c;
    }

    /// Tells the server that the session ended. A server that is gone hears nothing.
    fn leave(c: *Connection) void {
        c.out().writeAll("X\x00\x00\x00\x04") catch {};
        c.flush() catch {};
    }

    fn close(c: *Connection, p: *Pool) void {
        c.stream.close(p.io);
        p.gpa.destroy(c);
    }

    /// Asks for TLS and verifies the server's certificate and its host.
    fn encrypt(c: *Connection, p: *Pool) Error!void {
        const answer = c.ask() catch |err| return c.lost(p, err);
        // Bytes that came with the answer were sent before TLS, perhaps by somebody else.
        if (answer != 'S' or c.reader.interface.bufferedLen() > 0) {
            p.report("the server does not offer TLS");
            return error.Lost;
        }
        var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
        p.io.random(&entropy);
        c.secure = tls.Client.init(&c.reader.interface, &c.writer.interface, .{
            .host = .{ .explicit = p.target.host.bytes },
            .ca = .{ .bundle = .{
                .gpa = p.gpa,
                .io = p.io,
                .lock = &p.bundle_lock,
                .bundle = &p.bundle,
            } },
            .read_buffer = &c.buffers[2],
            .write_buffer = &c.buffers[3],
            .entropy = &entropy,
            .realtime_now = std.Io.Clock.real.now(p.io),
        }) catch |err| return c.lost(p, err);
    }

    fn ask(c: *Connection) !u8 {
        const request_tls = 80_877_103;
        const w = &c.writer.interface;
        try w.writeInt(u32, 8, .big);
        try w.writeInt(u32, request_tls, .big);
        try w.flush();
        return c.reader.interface.takeByte();
    }

    fn out(c: *Connection) *std.Io.Writer {
        return if (c.secure) |*secure| &secure.writer else &c.writer.interface;
    }

    fn in(c: *Connection) *std.Io.Reader {
        return if (c.secure) |*secure| &secure.reader else &c.reader.interface;
    }

    fn flush(c: *Connection) std.Io.Writer.Error!void {
        if (c.secure) |*secure| try secure.writer.flush();
        try c.writer.interface.flush();
    }

    /// Names why the connection cannot go on. A canceled task's next wait reports the
    /// cancelation.
    fn lost(c: *Connection, p: *Pool, err: Cause) Error {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const cause: Cause = switch (err) {
            error.ReadFailed => c.reader.err orelse err,
            error.WriteFailed => c.writer.err orelse err,
            else => err,
        };
        if (cause == error.Canceled) {
            c.canceled = true;
            p.io.recancel();
        } else if (cause != error.Refused) p.ended(cause);
        return error.Lost;
    }

    /// Signs in and waits until the server takes statements.
    fn start(c: *Connection, p: *Pool) !void {
        var arena: std.heap.ArenaAllocator = .init(p.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const protocol = 3 << 16;
        var body: std.Io.Writer.Allocating = .init(a);
        try body.writer.writeInt(u32, protocol, .big);
        for ([_][2][]const u8{
            .{ "user", p.target.user },
            .{ "database", p.target.database },
            .{ "client_encoding", "UTF8" },
        }) |pair| try body.writer.print("{s}\x00{s}\x00", .{ pair[0], pair[1] });
        try body.writer.writeByte(0);
        try c.out().writeInt(u32, @intCast(body.written().len + 4), .big);
        try c.out().writeAll(body.written());
        try c.flush();
        var scram: ?Scram = null;
        while (true) {
            const m = try c.next(a);
            switch (m.kind) {
                'R' => try c.signIn(p, a, m.body, &scram),
                'E' => {
                    p.report(failure(m.body).message);
                    return error.Refused;
                },
                'Z' => return,
                else => {},
            }
        }
    }

    fn signIn(
        c: *Connection,
        p: *Pool,
        arena: Allocator,
        body: []const u8,
        scram: *?Scram,
    ) !void {
        if (body.len < 4) return error.InvalidMessage;
        const rest = body[4..];
        const password = p.target.password;
        switch (std.mem.readInt(u32, body[0..4], .big)) {
            0 => {},
            3 => try c.send('p', &.{ password, "\x00" }),
            5 => {
                if (rest.len != 4) return error.InvalidMessage;
                const inner = md5(&.{ password, p.target.user });
                try c.send('p', &.{ "md5", &md5(&.{ &inner, rest }), "\x00" });
            },
            10 => {
                const mechanism = "SCRAM-SHA-256\x00";
                if (!std.mem.startsWith(u8, rest, mechanism) and
                    std.mem.indexOf(u8, rest, "\x00" ++ mechanism) == null)
                    return error.UnknownSignIn;
                scram.* = .init(p.io);
                const first = try std.mem.concat(arena, u8, &.{ "n,,n=,r=", &scram.*.?.nonce });
                var len: [4]u8 = undefined;
                std.mem.writeInt(u32, &len, @intCast(first.len), .big);
                try c.send('p', &.{ mechanism, &len, first });
            },
            11 => {
                const s = if (scram.*) |*s| s else return error.InvalidMessage;
                try c.send('p', &.{try s.answer(arena, password, rest)});
            },
            12 => {
                const s = if (scram.*) |*s| s else return error.InvalidMessage;
                if (!s.proves(rest)) return error.ServerNotProven;
                scram.* = null;
            },
            else => return error.UnknownSignIn,
        }
        // A server that skips its proof is not the one that knows the password.
        if (std.mem.readInt(u32, body[0..4], .big) == 0 and scram.* != null)
            return error.ServerNotProven;
    }

    /// Sends one message, and what was written before it.
    fn send(c: *Connection, kind: u8, parts: []const []const u8) !void {
        var len: u64 = 4;
        for (parts) |part| len += part.len;
        const w = c.out();
        try w.writeByte(kind);
        try w.writeInt(u32, @intCast(len), .big);
        for (parts) |part| try w.writeAll(part);
        try c.flush();
    }

    const Message = struct { kind: u8, body: []const u8 };

    fn next(c: *Connection, arena: Allocator) !Message {
        const r = c.in();
        const kind = try r.takeByte();
        const len = try r.takeInt(u32, .big);
        if (len < 4 or len > max_message_bytes) return error.InvalidMessage;
        return .{ .kind = kind, .body = try r.readAlloc(arena, len - 4) };
    }

    fn run(
        c: *Connection,
        p: *Pool,
        arena: Allocator,
        statements: []const Statement,
    ) Error![]const Rows {
        return c.exchange(p, arena, statements) catch |err| switch (err) {
            error.Exists, error.Refused => |e| return e,
            else => return c.lost(p, err),
        };
    }

    fn exchange(
        c: *Connection,
        p: *Pool,
        arena: Allocator,
        statements: []const Statement,
    ) ![]const Rows {
        for (statements) |statement| try c.write(arena, statement);
        try c.send('S', &.{});
        const all = try arena.alloc(Rows, statements.len);
        var done: u32 = 0;
        var rows: std.ArrayList([]const u8) = .empty;
        var refused: ?Error = null;
        while (true) {
            const m = try c.next(arena);
            switch (m.kind) {
                'D' => try rows.append(arena, try column(m.body)),
                'C', 'I' => {
                    if (done == all.len) return error.InvalidMessage;
                    all[done] = rows.items;
                    done += 1;
                    rows = .empty;
                },
                'E' => {
                    const why = failure(m.body);
                    const exists = std.mem.eql(u8, why.code, "23505");
                    if (!exists) p.report(why.message);
                    refused = if (exists) error.Exists else error.Refused;
                },
                'Z' => {
                    if (m.body.len != 1) return error.InvalidMessage;
                    if (m.body[0] != 'I') try c.rollback(arena);
                    if (refused) |err| return err;
                    if (done != all.len) return error.InvalidMessage;
                    return all;
                },
                else => {},
            }
        }
    }

    /// Ends the transaction that a refused statement left open.
    fn rollback(c: *Connection, arena: Allocator) !void {
        try c.send('Q', &.{"ROLLBACK\x00"});
        while (true) {
            const m = try c.next(arena);
            if (m.kind == 'E') return error.InvalidMessage;
            if (m.kind == 'Z') return;
        }
    }

    /// Writes Parse, Bind, and Execute for the unnamed statement and portal.
    fn write(c: *Connection, arena: Allocator, statement: Statement) !void {
        const w = c.out();
        try w.writeByte('P');
        try w.writeInt(u32, @intCast(4 + 1 + statement.sql.len + 1 + 2), .big);
        try w.writeByte(0);
        try w.writeAll(statement.sql);
        // The statement's casts name the parameters' types.
        try w.writeAll("\x00\x00\x00");
        var bind: std.Io.Writer.Allocating = .init(arena);
        const b = &bind.writer;
        try b.writeAll("\x00\x00");
        try b.writeInt(u16, @intCast(statement.params.len), .big);
        for (statement.params) |param| try b.writeInt(u16, switch (param) {
            .int, .text => 0,
            .ints, .texts => 1,
        }, .big);
        try b.writeInt(u16, @intCast(statement.params.len), .big);
        for (statement.params) |param| try value(b, param);
        try b.writeInt(u16, 0, .big);
        try w.writeByte('B');
        const len = std.math.cast(u32, bind.written().len + 4) orelse return error.OutOfMemory;
        try w.writeInt(u32, len, .big);
        try w.writeAll(bind.written());
        try w.writeAll("E\x00\x00\x00\x09\x00\x00\x00\x00\x00");
    }

    /// Writes one parameter: text, or an array in the binary format of `array_send`.
    fn value(w: *std.Io.Writer, param: Param) std.Io.Writer.Error!void {
        const text_oid = 25;
        const int8_oid = 20;
        switch (param) {
            .int => |int| {
                var buffer: [20]u8 = undefined;
                const text = std.fmt.bufPrint(&buffer, "{d}", .{int}) catch unreachable;
                try w.writeInt(u32, @intCast(text.len), .big);
                try w.writeAll(text);
            },
            .text => |maybe| {
                const text = maybe orelse return w.writeInt(i32, -1, .big);
                try w.writeInt(u32, @intCast(text.len), .big);
                try w.writeAll(text);
            },
            .texts => |texts| {
                var len: u64 = 20;
                for (texts) |text| len += 4 + text.len;
                try array(w, @intCast(len), text_oid, @intCast(texts.len));
                for (texts) |text| {
                    try w.writeInt(u32, @intCast(text.len), .big);
                    try w.writeAll(text);
                }
            },
            .ints => |ints| {
                try array(w, @intCast(20 + 12 * ints.len), int8_oid, @intCast(ints.len));
                for (ints) |int| {
                    try w.writeInt(u32, 8, .big);
                    try w.writeInt(i64, int, .big);
                }
            },
        }
    }

    /// The head of an array with one dimension that starts at 1 and holds no null.
    fn array(w: *std.Io.Writer, len: u32, oid: u32, count: u32) std.Io.Writer.Error!void {
        for ([_]u32{ len, 1, 0, oid, count, 1 }) |word| try w.writeInt(u32, word, .big);
    }

    /// The first column of a row, empty for a null.
    fn column(body: []const u8) error{InvalidMessage}![]const u8 {
        if (body.len < 6) return error.InvalidMessage;
        const len = std.mem.readInt(i32, body[2..6], .big);
        if (len < 0) return "";
        const size: u32 = @intCast(len);
        if (size > body.len - 6) return error.InvalidMessage;
        return body[6..][0..size];
    }

    /// The SQLSTATE and the text of an error the server sent.
    fn failure(body: []const u8) struct { code: []const u8, message: []const u8 } {
        var code: []const u8 = "";
        var message: []const u8 = "the server refused the call";
        var fields = std.mem.splitScalar(u8, body, 0);
        while (fields.next()) |field| {
            if (field.len == 0) break;
            if (field[0] == 'C') code = field[1..];
            if (field[0] == 'M') message = field[1..];
        }
        return .{ .code = code, .message = message };
    }
};

fn md5(parts: []const []const u8) [32]u8 {
    var hash: Md5 = .init(.{});
    for (parts) |part| hash.update(part);
    var digest: [16]u8 = undefined;
    hash.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// One sign-in by SCRAM-SHA-256 without channel binding, since TLS verified the server.
const Scram = struct {
    nonce: [24]u8,
    /// What the server must sign to prove that it knows the password.
    signature: [32]u8 = undefined,
    answered: bool = false,

    fn init(io: std.Io) Scram {
        var bytes: [18]u8 = undefined;
        io.random(&bytes);
        var scram: Scram = .{ .nonce = undefined };
        _ = std.base64.standard.Encoder.encode(&scram.nonce, &bytes);
        return scram;
    }

    /// The client's proof for the server's challenge.
    fn answer(s: *Scram, arena: Allocator, password: []const u8, challenge: []const u8) ![]u8 {
        var nonce: []const u8 = "";
        var salt: []const u8 = "";
        var rounds: u32 = 0;
        var fields = std.mem.splitScalar(u8, challenge, ',');
        while (fields.next()) |field| {
            if (std.mem.startsWith(u8, field, "r=")) nonce = field[2..];
            if (std.mem.startsWith(u8, field, "s=")) salt = field[2..];
            if (std.mem.startsWith(u8, field, "i="))
                rounds = std.fmt.parseInt(u32, field[2..], 10) catch 0;
        }
        const ours = nonce.len > s.nonce.len and std.mem.startsWith(u8, nonce, &s.nonce);
        if (!ours or salt.len == 0 or rounds == 0) return error.InvalidMessage;
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(salt) catch return error.InvalidMessage;
        const salted = try arena.alloc(u8, size);
        decoder.decode(salted, salt) catch return error.InvalidMessage;
        var key: [32]u8 = undefined;
        std.crypto.pwhash.pbkdf2(&key, password, salted, rounds, HmacSha256) catch
            return error.InvalidMessage;
        const client = mac(&key, "Client Key");
        var stored: [32]u8 = undefined;
        Sha256.hash(&client, &stored, .{});
        const signed = try std.mem.concat(arena, u8, &.{
            "n=,r=", &s.nonce, ",", challenge, ",c=biws,r=", nonce,
        });
        var proof = mac(&stored, signed);
        for (&proof, client) |*byte, k| byte.* ^= k;
        s.signature = mac(&mac(&key, "Server Key"), signed);
        s.answered = true;
        var encoded: [44]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&encoded, &proof);
        return std.mem.concat(arena, u8, &.{ "c=biws,r=", nonce, ",p=", &encoded });
    }

    fn proves(s: *const Scram, final: []const u8) bool {
        if (!s.answered or final.len != 46 or !std.mem.startsWith(u8, final, "v=")) return false;
        var given: [32]u8 = undefined;
        std.base64.standard.Decoder.decode(&given, final[2..]) catch return false;
        return std.crypto.timing_safe.eql([32]u8, given, s.signature);
    }

    fn mac(key: []const u8, text: []const u8) [32]u8 {
        var result: [32]u8 = undefined;
        HmacSha256.create(&result, text, key);
        return result;
    }
};
