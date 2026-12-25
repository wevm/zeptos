//! Claude Code as a provider: each session's Messages requests go to an installed, signed-in
//! `claude` over stream-json instead of to the Anthropic API, so the turns run on the login
//! Claude Code holds. `claude_code/bridge.zig` decides what to write and read. This file owns the
//! processes, their pipes, and the bytes between them and the engine's transport.
//!
//! One process serves one session, started on its first request and kept while the session
//! sends requests that extend what it holds. The engine's tools run in the engine, never in
//! Claude Code: each tool call Claude Code asks for is held until the engine's next request
//! carries its result. A response the engine closes before its end interrupts the turn, which
//! is how a canceled request stops the process within one write.
//!
//! The process runs with the host's environment minus `bridge.unset`, plus `bridge.env`, in
//! `cwd`. `std.process.spawn` resolves a bare program name on this process's own `PATH`, so a
//! name without a slash is resolved here on the `PATH` of `environ_map`, which a service started
//! by launchd needs to find a `claude` in a login shell's `PATH`.
//!
//! Zig 0.17.1 leaves SIGPIPE at its default, which ends a process that writes to a pipe whose
//! reader exited. `init` ignores SIGPIPE, as the Node and Go runtimes do, so a `claude` that
//! exits mid-turn fails its write with an error instead.
const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");
const host = @import("host");
pub const bridge = @import("claude_code/bridge.zig");

const Io = std.Io;
const Writer = Io.Writer;
const Transport = host.net.Transport;

/// The longest line a process may write, such as a tool call with a large input.
pub const max_line_bytes = 8 << 20;
/// How long a probe waits for `initialize` to be answered.
pub const probe_ms = 30_000;

pub const Options = struct {
    /// The program, a path or a name looked up on `environ_map`'s `PATH`.
    path: []const u8 = "claude",
    /// Arguments before Claude Code's own, for a `path` that launches it, such as `npx` with
    /// `@anthropic-ai/claude-code`.
    args: []const []const u8 = &.{},
    /// The environment each process starts from. Borrowed for the host's lifetime.
    environ_map: *const std.process.Environ.Map,
    /// The working directory of each process, where Claude Code keeps its transcripts. Null
    /// inherits this process's.
    cwd: ?[]const u8 = null,
    /// Variables each process gets last, over `bridge.env` and after `bridge.unset`, such as a
    /// gateway's `ANTHROPIC_BASE_URL`.
    env: []const [2][]const u8 = &.{},
};

/// The processes of one provider's sessions.
pub const ClaudeCode = struct {
    gpa: std.mem.Allocator,
    io: Io,
    options: Options,
    mutex: Io.Mutex = .init,
    processes: std.StringArrayHashMapUnmanaged(*Process) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: Io, options: Options) ClaudeCode {
        ignoreSigpipe();
        return .{ .gpa = gpa, .io = io, .options = options };
    }

    /// Stops every process.
    pub fn deinit(self: *ClaudeCode) void {
        for (self.processes.keys(), self.processes.values()) |key, p| {
            p.deinit();
            self.gpa.free(key);
        }
        self.processes.deinit(self.gpa);
        self.* = undefined;
    }

    /// Stops `session`'s process, if one runs, and keeps the transcript it held: the session's
    /// next request starts `claude` again with `--resume`. For a host that closes idle sessions,
    /// so an idle session holds no process. Call it only while none of the session's requests is
    /// in flight, such as after the session closed.
    pub fn stop(self: *ClaudeCode, session: []const u8) void {
        const p = p: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            break :p self.processes.get(session) orelse return;
        };
        if (!p.started) return;
        p.stop();
        _ = p.bridge.exited(&p.sse.writer) catch {};
        p.sse.clearRetainingCapacity();
        assert(p.child == null);
        assert(p.bridge.phase == .stopped);
    }

    /// The transport a provider sends its requests through. Borrows `self`.
    pub fn transport(self: *ClaudeCode) Transport {
        return .{ .ctx = self, .request = send };
    }

    fn process(self: *ClaudeCode, session: []const u8) error{OutOfMemory}!*Process {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const entry = try self.processes.getOrPut(self.gpa, session);
        if (entry.found_existing) return entry.value_ptr.*;
        errdefer self.processes.swapRemoveAt(entry.index);
        const key = try self.gpa.dupe(u8, session);
        errdefer self.gpa.free(key);
        const p = try self.gpa.create(Process);
        p.* = .{ .owner = self, .bridge = .init(self.gpa) };
        entry.key_ptr.* = key;
        entry.value_ptr.* = p;
        return p;
    }

    fn send(ctx: ?*anyopaque, request: Transport.Request) Transport.Error!Transport.Response {
        const self: *ClaudeCode = @ptrCast(@alignCast(ctx.?));
        assert(request.method == .POST);
        const p = self.process(request.session) catch return error.RequestFailed;
        return p.send(request.body);
    }
};

/// One session's `claude` and the response it streams.
const Process = struct {
    owner: *ClaudeCode,
    bridge: bridge.Bridge,
    child: ?std.process.Child = null,
    stdout: []u8 = &.{},
    reader: Io.File.Reader = undefined,
    /// Lines for stdin, written out after each step.
    input: Writer.Allocating = undefined,
    /// Response bytes not read yet, from `sent` on.
    sse: Writer.Allocating = undefined,
    sent: usize = 0,
    /// The arena of one request or one line.
    arena: std.heap.ArenaAllocator = undefined,
    ended: bool = false,
    failure: [4096]u8 = undefined,
    failure_reader: Io.Reader = undefined,
    headers: [2]std.http.Header = undefined,
    retry_after: [24]u8 = undefined,
    body: Io.Reader = .{
        .vtable = &.{ .stream = stream },
        .buffer = &.{},
        .seek = 0,
        .end = 0,
    },
    started: bool = false,

    fn setup(p: *Process) void {
        if (p.started) return;
        const gpa = p.owner.gpa;
        p.input = .init(gpa);
        p.sse = .init(gpa);
        p.arena = .init(gpa);
        p.started = true;
    }

    fn deinit(p: *Process) void {
        const gpa = p.owner.gpa;
        p.stop();
        p.bridge.deinit();
        if (p.started) {
            p.input.deinit();
            p.sse.deinit();
            p.arena.deinit();
        }
        gpa.free(p.stdout);
        gpa.destroy(p);
    }

    fn stop(p: *Process) void {
        const io = p.owner.io;
        var child = p.child orelse return;
        p.child = null;
        // Closing stdin asks Claude Code to exit, and the kill reaps it.
        if (child.stdin) |stdin| stdin.close(io);
        child.stdin = null;
        child.kill(io);
        assert(p.child == null);
    }

    fn send(p: *Process, body: []const u8) Transport.Error!Transport.Response {
        p.setup();
        _ = p.arena.reset(.retain_capacity);
        p.input.clearRetainingCapacity();
        p.sse.clearRetainingCapacity();
        p.sent = 0;
        p.ended = false;
        assert(p.started);
        assert(p.input.written().len == 0);
        var fresh: [2][36]u8 = undefined;
        for (&fresh) |*id| uuid(p.owner.io, id);

        const plan = p.bridge.request(
            p.arena.allocator(),
            body,
            fresh,
            &p.input.writer,
        ) catch return error.RequestFailed;
        if (plan.stop) p.stop();
        if (plan.start) |args| p.spawn(args) catch |err| {
            // No process runs, so the next request starts one.
            _ = p.bridge.exited(&p.sse.writer) catch {};
            assert(!p.bridge.response.open);
            return p.failed(switch (err) {
                error.NotFound => "Claude Code is not installed: `claude` is not on PATH.",
                else => "Claude Code did not start.",
            }, 503);
        };
        if (!p.bridge.response.open) return p.failed(null, 0);
        // A request the head deadline cancels interrupts the turn, so the next one can follow.
        errdefer p.abandon();
        try p.flush();

        while (true) switch (try p.next()) {
            .head => return .{ .status = 200, .body = &p.body, .ctx = p, .close = close },
            .failed => return p.failed(null, 0),
            .end, .none => {},
        };
    }

    fn abandon(p: *Process) void {
        p.bridge.close(&p.input.writer) catch {};
        p.flush() catch {};
    }

    /// Reads one line and feeds it to the bridge. A process that exited reports `exited`.
    fn next(p: *Process) Transport.Error!bridge.Event {
        const reader = &p.reader.interface;
        const line: ?[]u8 = if (p.child == null) null else reader.takeDelimiter('\n') catch |err|
            switch (err) {
                error.ReadFailed => canceled: {
                    const e = p.reader.err orelse break :canceled null;
                    if (e == error.Canceled) return error.Canceled;
                    break :canceled null;
                },
                // A line past `max_line_bytes` ends the process: the bridge cannot read the rest.
                error.StreamTooLong => null,
            };
        const arena = p.arena.allocator();
        const event = if (line) |bytes|
            p.bridge.line(arena, bytes, &p.input.writer, &p.sse.writer)
        else exited: {
            p.stop();
            break :exited p.bridge.exited(&p.sse.writer);
        };
        const e = event catch return error.RequestFailed;
        try p.flush();
        if (e == .end) p.ended = true;
        return e;
    }

    /// Writes the lines for stdin. A write to an exited process is dropped: its end is read
    /// from stdout next.
    fn flush(p: *Process) Transport.Error!void {
        const bytes = p.input.written();
        defer p.input.clearRetainingCapacity();
        if (bytes.len == 0) return;
        const child = p.child orelse return;
        const stdin = child.stdin orelse return;
        stdin.writeStreamingAll(p.owner.io, bytes) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {},
        };
    }

    /// A failed response: the bridge's failure, or `message` with `status`.
    fn failed(p: *Process, message: ?[]const u8, status: u16) Transport.Response {
        var f = p.bridge.failure;
        if (message) |m| f = .{ .status = status, .message = m };
        if (f.status == 0) f.status = 500;
        var w: Writer = .fixed(&p.failure);
        f.writeBody(&w) catch {};
        p.failure_reader = .fixed(w.buffered());
        // Claude Code retried the call itself, so the engine retries none of it again.
        p.headers[0] = .{ .name = "x-should-retry", .value = "false" };
        var count: usize = 1;
        if (f.resets_at) |at| {
            const now = Io.Clock.real.now(p.owner.io).toSeconds();
            const ms: i64 = @max(0, at - now) * 1000;
            p.headers[1] = .{
                .name = "retry-after-ms",
                .value = std.fmt.bufPrint(&p.retry_after, "{d}", .{ms}) catch "0",
            };
            count = 2;
        }
        return .{ .status = f.status, .headers = p.headers[0..count], .body = &p.failure_reader };
    }

    fn spawn(p: *Process, args: []const []const u8) error{ NotFound, Failed, OutOfMemory }!void {
        assert(p.child == null);
        const owner = p.owner;
        const arena = p.arena.allocator();
        var env = try environ(arena, owner.options);
        const program = try resolve(arena, owner.io, owner.options.path, &env) orelse
            return error.NotFound;
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(arena, program);
        try argv.appendSlice(arena, owner.options.args);
        try argv.appendSlice(arena, args);
        p.child = std.process.spawn(owner.io, .{
            .argv = argv.items,
            .environ_map = &env,
            .cwd = if (owner.options.cwd) |c| .{ .path = c } else .inherit,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch return error.Failed;
        if (p.stdout.len == 0) p.stdout = try owner.gpa.alloc(u8, max_line_bytes);
        p.reader = p.child.?.stdout.?.readerStreaming(owner.io, p.stdout);
    }

    fn close(ctx: ?*anyopaque) void {
        const p: *Process = @ptrCast(@alignCast(ctx.?));
        p.bridge.close(&p.input.writer) catch {};
        p.flush() catch {};
    }

    fn stream(r: *Io.Reader, w: *Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const p: *Process = @fieldParentPtr("body", r);
        while (true) {
            const pending = p.sse.written()[p.sent..];
            if (pending.len > 0) {
                const n = limit.minInt(pending.len);
                try w.writeAll(pending[0..n]);
                p.sent += n;
                return n;
            }
            if (p.ended) return error.EndOfStream;
            p.sse.clearRetainingCapacity();
            p.sent = 0;
            _ = p.arena.reset(.retain_capacity);
            _ = p.next() catch return error.ReadFailed;
        }
    }
};

/// The environment of a process: the host's, minus `bridge.unset`, plus `bridge.env` and the
/// options' own.
fn environ(arena: std.mem.Allocator, options: Options) error{OutOfMemory}!std.process.Environ.Map {
    var env = try options.environ_map.clone(arena);
    for (bridge.unset) |name| _ = env.swapRemove(name);
    for (bridge.env) |pair| try env.put(pair[0], pair[1]);
    for (options.env) |pair| try env.put(pair[0], pair[1]);
    return env;
}

/// The path of `name`: itself when it names a directory, else the first match on `PATH`.
fn resolve(
    arena: std.mem.Allocator,
    io: Io,
    name: []const u8,
    env: *const std.process.Environ.Map,
) error{OutOfMemory}!?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return name;
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", ':');
    while (dirs.next()) |dir| {
        const path = try std.fs.path.join(arena, &.{ dir, name });
        Io.Dir.cwd().access(io, path, .{ .execute = true }) catch continue;
        return path;
    }
    return null;
}

/// A random version 4 UUID in its text form.
fn uuid(io: Io, out: *[36]u8) void {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    @memcpy(out[0..8], hex[0..8]);
    out[8] = '-';
    @memcpy(out[9..13], hex[8..12]);
    out[13] = '-';
    @memcpy(out[14..18], hex[12..16]);
    out[18] = '-';
    @memcpy(out[19..23], hex[16..20]);
    out[23] = '-';
    @memcpy(out[24..36], hex[20..32]);
}

fn ignoreSigpipe() void {
    if (builtin.os.tag == .windows) return;
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &action, null);
}

/// What `probe` found.
pub const Status = struct {
    state: State,
    /// Claude Code's version, or null when it did not answer.
    version: ?[]const u8 = null,
    /// The account's email, or null when signed out or when Claude Code named none.
    email: ?[]const u8 = null,
    /// The plan, such as `Claude Max`, or null.
    subscription: ?[]const u8 = null,
    /// Why the probe failed, for `failed`.
    message: ?[]const u8 = null,

    pub const State = enum {
        /// No `claude` on `PATH`.
        missing,
        /// `claude` runs and holds no login.
        signed_out,
        /// `claude` runs, is signed in, and is new enough.
        ready,
        /// `claude` did not answer, or is older than `bridge.min_version`.
        failed,
    };
};

/// Starts `claude`, sends only `initialize`, and reads its version and login. Calls no model.
/// Strings in the result live in `arena`.
pub fn probe(arena: std.mem.Allocator, io: Io, options: Options) error{OutOfMemory}!Status {
    ignoreSigpipe();
    var env = try environ(arena, options);
    const program = try resolve(arena, io, options.path, &env) orelse return .{ .state = .missing };
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, program);
    try argv.appendSlice(arena, options.args);
    try argv.appendSlice(arena, &bridge.probe_args);
    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = &env,
        .cwd = if (options.cwd) |c| .{ .path = c } else .inherit,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| return switch (err) {
        error.FileNotFound => .{ .state = .missing },
        else => .{ .state = .failed, .message = "Claude Code did not start." },
    };
    defer {
        if (child.stdin) |stdin| stdin.close(io);
        child.stdin = null;
        child.kill(io);
    }
    child.stdin.?.writeStreamingAll(io, bridge.probe_line) catch
        return .{ .state = .failed, .message = "Claude Code exited at start." };
    const buffer = try arena.alloc(u8, max_line_bytes);
    var reader = child.stdout.?.readerStreaming(io, buffer);
    const found = host.login.within(io, probe_ms, readStatus, .{ arena, &reader.interface }) orelse
        return .{ .state = .failed, .message = "Claude Code did not answer within 30 seconds." };
    const exited: Status = .{ .state = .failed, .message = "Claude Code exited at start." };
    const status = found catch return exited;
    const version = bridge.Version.parse(status.version orelse "") orelse
        return .{ .state = .failed, .message = "Claude Code did not report its version." };
    if (!version.atLeast(bridge.min_version)) return .{
        .state = .failed,
        .version = status.version,
        .message = try arena.print(
            "Claude Code {s} is too old: {d}.{d}.{d} or later is needed. Run `claude update`.",
            .{
                status.version.?,
                bridge.min_version.major,
                bridge.min_version.minor,
                bridge.min_version.patch,
            },
        ),
    };
    return .{
        .state = if (status.signed_in) .ready else .signed_out,
        .version = status.version,
        .email = status.email,
        .subscription = status.subscription,
    };
}

/// The probe's status, or `error.Exited` when stdout ended or failed before the answer.
fn readStatus(arena: std.mem.Allocator, reader: *Io.Reader) error{Exited}!bridge.Status {
    while (true) {
        const line = (reader.takeDelimiter('\n') catch return error.Exited) orelse
            return error.Exited;
        if (bridge.readProbe(arena, line)) |status| return status;
    }
}
