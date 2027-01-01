//! Deterministic simulation of the native host's MCP client (`bindings/zig/host/mcp.zig`,
//! `specs/019-mcp`) and the servers behind it, one seed per run.
//!
//! One host process opens one or two servers and runs several sessions that call their tools at
//! once, as the sessions of an SDK client share its `Mcp`. A server is a process with a stdin and
//! a stdout pipe, or an HTTP server. Everything runs on the sim's `std.Io` (`bindings/zig/sim/io.zig`), so
//! a line arrives in any pieces, a pipe can be full, and each deadline passes in virtual time.
//!
//! A server opens in either era, exits on `server/discover`, never answers it, or never opens. It
//! may write useless lines without end instead of an answer, to its opening or to a call. It
//! answers each call as its seed says: whole, in pieces, late, twice, after lines of no use,
//! after an answer to another request, after a request of its own, with an error, without the last
//! line's break, or never. A 2025 server over HTTP may forget its session at a call, and answers 404
//! until the host opens another. A server may exit before or after an answer, stop reading for a while or for
//! good, or stay when its stdin ends. The host cancels some calls midway.
//!
//! Checks, with the laws of `specs/019-mcp/README.md`:
//! - **M1. Own answer.** A call returns the result the server gave that call, byte for byte.
//! - **M2. At most once.** No call reaches a server twice.
//! - **M3. Whole lines.** Each line a server reads is one JSON-RPC message.
//! - **M4. Opening.** A server sees discovery, then the 2025 opening if it needs one, then the
//!   rest, and the host offers its tools and instructions, or reports why it did not open.
//! - **M5. Bounded.** Every call and every close ends in time, and a cancel ends a call at once.
//! - **M6. Usable.** A call fails only when its answer did not come in time, its server ended, or
//!   the server refused it, whatever the calls before it did.
//! - **M7. Refusals.** Each request of a server gets one `-32601`.
//! - **M8. No process left.** After `deinit`, no server runs and no allocation is left.
//! - **M9. Withdrawn.** A server that reads on hears once of each call the host gave up, and of no
//!   other. A 2026-07-28 server hears of it over HTTP by the closed response alone.
//!
//! Usage: mcp_sim [first_seed] [count] [--trace | --survey], as `bindings/zig/sim/tree.zig`.
const std = @import("std");
const host = @import("host_mcp");
const sim_io = @import("io.zig");
const Sim = sim_io.Sim;

const Io = std.Io;
const assert = std.debug.assert;
const Value = std.json.Value;

const max_servers = 2;
const max_sessions = 4;
const max_calls = 6;
const max_pages = 3;
const host_process = 1;
const http_process = 10;
/// How long bytes and a scheduler's turn may take between an answer and the call's return, with the
/// time a given up call spends on its notice.
const slack_ms = 150 + host.notice_ms;
/// The longest notice of a given up call.
const max_notice_bytes = 400;
/// How long the host waits for a server to exit, `stop_ms` in `bindings/zig/host/mcp.zig`.
const stop_ms = 2_000;

/// What the runs covered, summed over seeds for the summary line.
var totals: struct {
    answered: u64 = 0,
    refused: u64 = 0,
    failed: u64 = 0,
    canceled: u64 = 0,
    withdrawn: u64 = 0,
    turned_away: u64 = 0,
    unopened: u64 = 0,
} = .{};

/// How a server opens.
const Opening = enum {
    modern,
    /// Refuses discovery, as a server of the 2025 era does.
    refuses,
    /// Ends on any request before `initialize`, or over HTTP refuses it without a body.
    exits,
    /// Reads discovery and never answers it. Over HTTP, no server falls back from that.
    silent,
    /// Ends at once each time it starts, or closes each connection.
    dead,
    /// Never answers anything.
    mute,
    /// Answers nothing and writes useless lines without end.
    floods,
    /// Opens, then lists tools that are no array.
    garbled,

    fn failure(opening: Opening, http: bool) ?host.Error {
        return switch (opening) {
            .modern, .refuses, .exits => null,
            .silent => if (http) error.TimedOut else null,
            .dead => error.ConnectFailed,
            .mute, .floods => error.TimedOut,
            .garbled => error.InvalidMessage,
        };
    }
};

/// What a server does with one call.
const Fault = enum {
    clean,
    pieces,
    slow,
    late,
    twice,
    noise,
    stranger,
    asks,
    refuses,
    unended,
    silent,
    exits_before,
    exits_after,
    stalls,
    /// Answers, then reads nothing more.
    hangs,
    /// Writes useless lines past the call's deadline, and never an answer.
    floods,
    garbled,

    /// Whether an answer to the call follows.
    fn answers(fault: Fault) bool {
        return switch (fault) {
            .silent, .exits_before, .garbled, .floods => false,
            else => true,
        };
    }
};

const Call = struct {
    server: u32,
    /// The bytes of the result a server gives this call.
    expected: []const u8,
    /// The message of the error a server gives it instead.
    refusal: []const u8,
    fault: ?Fault = null,
    arrived: u32 = 0,
    /// The id of the request that carried the call.
    id: i64 = 0,
    started_ms: i64 = 0,
    /// The server sends a request during the call, whatever fault it would pick.
    asks: bool = false,
    /// The server wrote that request.
    asked: bool = false,
    /// The requests that the server sent before its answer.
    asked_before: u32 = 0,
    /// When the server had written the whole answer.
    answered_ms: ?i64 = null,
    returned: bool = false,
    /// The host returned neither a result nor an error of the server.
    given_up: bool = false,
    /// The pipe had no room for the notice of it.
    full: bool = false,
    /// How often the server refused it with its session.
    turned_away: u32 = 0,
};

const Server = struct {
    index: u32,
    name: []const u8,
    http: bool,
    opening: Opening,
    pages: u32,
    /// Processes started, or 1 for an HTTP server.
    starts: u32 = 0,
    ended: bool = false,
    /// The host gave the server up when the sessions had ended.
    broken: bool = false,
    /// Whether the process stays after its stdin ends.
    stubborn: bool = false,
    /// Requests the server sent, those the host refused, and those before an answer the host read.
    asked: u32 = 0,
    asks_refused: u32 = 0,
    asks_passed: u32 = 0,
    /// The request ids of the current process, which none repeats.
    ids: std.AutoHashMapUnmanaged(i64, void) = .empty,
    /// How often the server heard that each request is over.
    heard: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    session: []const u8 = "",
    /// The client ended the opening of `session` with its notification.
    ready: bool = false,
    /// The sessions the HTTP server opened and forgot.
    sessions: u32 = 0,
    forgotten: u32 = 0,
    port: u16 = 0,

    const Stage = enum { fresh, refused, initialized, open };
};

const World = struct {
    gpa: std.mem.Allocator,
    /// Outlives every task, since a killed one frees nothing.
    arena: std.mem.Allocator,
    sim: *Sim,
    rng: std.Random.DefaultPrng,
    open_ms: u64,
    call_ms: u64,
    /// Out of 256, how often a call meets a fault, and how often the host cancels one.
    faults: u8,
    cancels: u8,
    /// Out of 256, how often a 2025 server over HTTP forgets its session at a call.
    forgets: u8,
    servers: []Server,
    calls: std.ArrayList(*Call) = .empty,
    mcp: ?*host.Mcp = null,
    opened: bool = false,
    done: bool = false,
    failure: ?[]const u8 = null,
    failure_buf: [8192]u8 = undefined,
    trace: bool,

    fn fail(w: *World, comptime fmt: []const u8, args: anytype) void {
        if (w.failure != null) return;
        w.failure = std.fmt.bufPrint(&w.failure_buf, fmt, args) catch "a failure too long to print";
        assert(w.failure.?.len > 0);
    }

    fn note(w: *World, comptime fmt: []const u8, args: anytype) void {
        if (w.trace) std.debug.print("{d:>7} ms  " ++ fmt ++ "\n", .{w.now()} ++ args);
    }

    fn now(w: *World) i64 {
        return @intCast(@divTrunc(w.sim.elapsed().nanoseconds, std.time.ns_per_ms));
    }

    fn below(w: *World, n: u64) u64 {
        return w.rng.random().uintLessThan(u64, n);
    }

    fn sleep(w: *World, ms: u64) void {
        w.sim.io().sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
    }

    fn print(w: *World, comptime fmt: []const u8, args: anytype) []const u8 {
        return w.arena.print(fmt, args) catch @panic("out of memory");
    }

    fn pickFault(w: *World) Fault {
        if (w.rng.random().int(u8) >= w.faults) return .clean;
        return w.rng.random().enumValue(Fault);
    }
};

/// Writes `bytes` whole or in pieces with pauses. False when the reader is gone.
fn put(w: *World, out: anytype, bytes: []const u8, pieces: bool) bool {
    var rest = bytes;
    while (rest.len > 0) {
        const n = if (pieces) 1 + w.below(rest.len) else rest.len;
        out.write(w.sim.io(), rest[0..n]) catch return false;
        rest = rest[n..];
        if (pieces and rest.len > 0) w.sleep(w.below(4));
    }
    return true;
}

const Pipe = struct {
    file: Io.File,

    fn write(p: Pipe, io: Io, bytes: []const u8) !void {
        try p.file.writeStreamingAll(io, bytes);
    }
};

const Socket = struct {
    writer: *Io.net.Stream.Writer,

    fn write(s: Socket, io: Io, bytes: []const u8) !void {
        _ = io;
        try s.writer.interface.writeAll(bytes);
        try s.writer.interface.flush();
    }
};

/// One stdio server's process: reads each line and answers it.
fn program(ctx: *anyopaque, io: Io, argv: []const []const u8, stdin: Io.File, stdout: Io.File) void {
    const w: *World = @ptrCast(@alignCast(ctx));
    assert(argv.len == 2);
    const s = &w.servers[std.fmt.parseInt(u32, argv[1], 10) catch unreachable];
    s.starts += 1;
    s.ended = false;
    s.ids = .empty;
    defer s.ended = true;
    w.note("{s} starts, {t}", .{ s.name, s.opening });
    if (s.opening == .dead) return;
    const buffer = w.arena.alloc(u8, 256 << 10) catch return w.fail("out of memory", .{});
    var reader = stdin.readerStreaming(io, buffer);
    var stage: Server.Stage = .fresh;
    while (true) {
        const line = reader.interface.takeDelimiterInclusive('\n') catch {
            // The host gives a server up exactly when a write ended inside a line.
            const part = reader.interface.buffered().len;
            checkRefusals(w, s);
            checkWithdrawn(w, s);
            if (w.opened and (part > 0) != s.broken) w.fail(
                "M3, M6: {s} read {d} bytes of a line that never ends, given up: {}",
                .{ s.name, part, s.broken },
            );
            while (s.stubborn) w.sleep(60_000);
            return;
        };
        const message = std.json.parseFromSliceLeaky(Value, w.arena, line, .{}) catch
            return w.fail("M3: {s} read a line that is not JSON: {s}", .{ s.name, line });
        if (!onMessage(w, s, &stage, message, Pipe{ .file = stdout })) return;
    }
}

/// Answers one message. False when the server ends.
fn onMessage(w: *World, s: *Server, stage: *Server.Stage, message: Value, out: anytype) bool {
    if (message != .object) {
        w.fail("M3: {s} read a message that is not an object", .{s.name});
        return false;
    }
    const id = message.object.get("id");
    const method = message.object.get("method") orelse {
        onRefusal(w, s, message);
        return true;
    };
    if (id) |n| {
        const slot = s.ids.getOrPut(w.arena, n.integer) catch @panic("out of memory");
        if (slot.found_existing) w.fail("M4: {s} read request id {d} twice", .{ s.name, n.integer });
    }
    const name = method.string;
    w.note("{s} reads {s} {d}", .{ s.name, name, if (id) |n| n.integer else 0 });
    if (s.opening == .mute) return true;
    if (s.opening == .floods) return flood(w, out, "", 60 * w.open_ms);
    if (std.mem.eql(u8, name, "tools/call")) {
        if (stage.* != .open) w.fail("M4: {s} read a call before it opened", .{s.name});
        return onCall(w, s, message, out);
    }
    if (std.mem.eql(u8, name, "tools/list")) {
        if (stage.* != .open) w.fail("M4: {s} read tools/list before it opened", .{s.name});
        return reply(w, out, id.?.integer, listed(w, s, message));
    }
    if (std.mem.eql(u8, name, "notifications/cancelled")) {
        hear(w, s, message);
        return true;
    }
    return onOpening(w, s, stage, message, out);
}

/// The opening's messages, in the order the eras allow.
fn onOpening(w: *World, s: *Server, stage: *Server.Stage, message: Value, out: anytype) bool {
    const name = message.object.get("method").?.string;
    const modern = s.opening == .modern or s.opening == .garbled;
    if (std.mem.eql(u8, name, "server/discover")) {
        if (stage.* != .fresh or s.starts > 1)
            w.fail("M4: {s} read discovery after its opening began", .{s.name});
        const id = message.object.get("id").?.integer;
        stage.* = if (modern) .open else .refused;
        if (modern) return reply(w, out, id, w.print(
            "{{\"supportedVersions\":[\"2026-07-28\"],\"instructions\":\"use {s}\"}}",
            .{s.name},
        ));
        if (s.opening == .exits) return false;
        if (s.opening == .silent) return true;
        return put(w, out, w.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32601,\"message\":\"no\"}}}}\n",
            .{id},
        ), true);
    }
    if (std.mem.eql(u8, name, "initialize")) {
        const restarted = s.opening == .exits and s.starts == 2;
        if (modern or stage.* != if (restarted) Server.Stage.fresh else .refused)
            w.fail("M4: {s} read initialize out of order", .{s.name});
        stage.* = .initialized;
        return reply(w, out, message.object.get("id").?.integer, w.print(
            "{{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{{\"tools\":{{}}}}," ++
                "\"instructions\":\"use {s}\"}}",
            .{s.name},
        ));
    }
    if (!std.mem.eql(u8, name, "notifications/initialized") or stage.* != .initialized)
        w.fail("M4: {s} read {s} out of order", .{ s.name, name });
    stage.* = .open;
    return true;
}

/// One page of the server's tools, whose own names hold a character no tool name keeps.
fn listed(w: *World, s: *const Server, message: Value) []const u8 {
    if (s.opening == .garbled) return "{\"tools\":{}}";
    const params = message.object.get("params");
    const cursor = if (params) |p| p.object.get("cursor") else null;
    const page: u32 = if (cursor) |c| std.fmt.parseInt(u32, c.string, 10) catch 0 else 0;
    if (page >= s.pages) w.fail("M4: {s} was asked for page {d}", .{ s.name, page });
    const next = if (page + 1 < s.pages) w.print(",\"nextCursor\":\"{d}\"", .{page + 1}) else "";
    return w.print(
        "{{\"tools\":[{{\"name\":\"t/{d}\",\"inputSchema\":{{\"type\":\"object\"}}}}]{s}}}",
        .{ page, next },
    );
}

fn reply(w: *World, out: anytype, id: i64, result: []const u8) bool {
    const text = w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}\n", .{ id, result });
    return put(w, out, text, true);
}

/// The host's answer to a request of the server's.
fn onRefusal(w: *World, s: *Server, message: Value) void {
    const id = message.object.get("id") orelse
        return w.fail("M3: {s} read a message with neither a method nor an id", .{s.name});
    const err = message.object.get("error") orelse
        return w.fail("M7: {s} read a result for its request", .{s.name});
    if (err.object.get("code").?.integer != -32601)
        w.fail("M7: {s} read another error than -32601", .{s.name});
    s.asks_refused += 1;
    if (id.integer != asked_id + s.asks_refused)
        w.fail("M7: {s} read an answer to request {d}", .{ s.name, id.integer });
}

/// M7: the host refuses a request before it reads an answer behind it, so a server that reads on
/// has read the refusal, also when a cancel ended the call that met the request.
fn checkRefusals(w: *World, s: *const Server) void {
    if (s.asks_refused < s.asks_passed or s.asks_refused > s.asked) w.fail(
        "M7: {s} read {d} refusals of {d} requests",
        .{ s.name, s.asks_refused, s.asked },
    );
}

/// Records the notice of a given up call.
fn hear(w: *World, s: *Server, message: Value) void {
    const id = message.object.get("params").?.object.get("requestId").?.integer;
    const slot = s.heard.getOrPutValue(w.arena, id, 0) catch @panic("out of memory");
    slot.value_ptr.* += 1;
    totals.withdrawn += 1;
}

/// M9, once the server read all that the host sent and every call ended.
fn checkWithdrawn(w: *World, s: *const Server) void {
    var known: u32 = 0;
    for (w.calls.items) |call| {
        if (call.server != s.index or call.id == 0) continue;
        const heard = s.heard.get(call.id) orelse 0;
        // The host gave the call up before it read that the server refused the session.
        if (call.arrived == 0 and heard <= 1) {
            known += heard;
            continue;
        }
        const closes = s.http and (s.opening == .modern or s.opening == .garbled);
        const want = @intFromBool(call.given_up and !closes);
        // The host may read the whole page that is no message just as the deadline ends the call.
        const read = s.http and call.fault == .garbled;
        known += heard;
        if (heard > want or (heard < want and !call.full and !read)) w.fail(
            "M9: {s} heard {d} times, not {d}, that request {d} is over",
            .{ s.name, heard, want, call.id },
        );
    }
    var total: u32 = 0;
    var it = s.heard.valueIterator();
    while (it.next()) |heard| total += heard.*;
    if (total != known) w.fail("M9: {s} heard {d} notices of no call", .{ s.name, total - known });
}

/// A server's own requests take ids past any the host reaches, so a mix-up shows.
const asked_id = 9000;

/// Records a call's arrival and picks what becomes of it.
fn arrive(w: *World, s: *Server, message: Value) ?*Call {
    const params = message.object.get("params").?.object;
    const token = params.get("arguments").?.object.get("token").?.integer;
    const call = w.calls.items[@intCast(token)];
    call.arrived += 1;
    call.id = message.object.get("id").?.integer;
    if (call.arrived > 1) w.fail("M2: {s} read call {d} twice", .{ s.name, token });
    if (call.server != s.index) w.fail("M1: {s} read a call for another server", .{s.name});
    if (!std.mem.startsWith(u8, params.get("name").?.string, "t/"))
        w.fail("M1: {s} read a tool name it does not have", .{s.name});
    call.fault = if (call.asks) .asks else w.pickFault();
    w.note("{s} takes call {d}, {t}", .{ s.name, token, call.fault.? });
    if (w.failure != null) return null;
    return call;
}

/// The JSON-RPC message that answers `call`, without its line break.
fn answerText(w: *World, call: *const Call, id: i64) []const u8 {
    assert(call.fault.?.answers());
    if (call.fault.? == .refuses) return w.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"{s}\"}}}}",
        .{ id, call.refusal },
    );
    return w.print("{{\"jsonrpc\":\"2.0\",\"result\":{s},\"id\":{d}}}", .{ call.expected, id });
}

/// Lines a client skips: none is an answer, a request, or, for some, JSON.
const useless = [_][]const u8{
    "",
    "starting up",
    "{\"jsonrpc\":\"2.0\",",
    "[]",
    "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"data\":\"hi\"}}",
    "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32700,\"message\":\"Parse error\"},\"id\":null}",
    "{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"result\":{\"content\":[]}}",
};

fn uselessLine(w: *World) []const u8 {
    return useless[w.below(useless.len)];
}

/// An answer to a request the host did not send, or no longer waits for.
fn strangerText(w: *World, s: *const Server, id: i64) []const u8 {
    // A stdio server answers an id it read before, whose request is over, or one no request had.
    const known = s.http or s.ids.contains(id - 1);
    const other = if (id > 1 and known and w.rng.random().boolean()) id - 1 else id + 1000;
    return w.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"content\":[],\"stranger\":true}}}}",
        .{other},
    );
}

/// Writes useless lines for `ms`, each long before a deadline since the last. False when the
/// reader is gone.
fn flood(w: *World, out: anytype, before: []const u8, ms: u64) bool {
    const step = @min(w.open_ms, w.call_ms) / 4;
    assert(step > 0);
    for (0..ms / step) |_| {
        w.sleep(step);
        if (!put(w, out, w.print("{s}{s}\n", .{ before, uselessLine(w) }), false)) return false;
    }
    return true;
}

/// Answers one call over stdio. False when the server ends.
fn onCall(w: *World, s: *Server, message: Value, out: anytype) bool {
    checkRefusals(w, s);
    const id = message.object.get("id").?.integer;
    const call = arrive(w, s, message) orelse return false;
    const fault = call.fault.?;
    switch (fault) {
        .slow => w.sleep(w.below(w.call_ms / 2)),
        .late => w.sleep(w.call_ms + 1 + w.below(w.call_ms / 4)),
        .noise => for (0..1 + w.below(3)) |_| {
            if (!put(w, out, w.print("{s}\n", .{uselessLine(w)}), false)) return false;
        },
        .stranger => if (!put(w, out, w.print("{s}\n", .{strangerText(w, s, id)}), true)) return false,
        .asks => {
            s.asked += 1;
            if (!put(w, out, w.print(
                "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"roots/list\"}}\n",
                .{asked_id + s.asked},
            ), true)) return false;
            call.asked = true;
        },
        .exits_before => return false,
        .silent => return true,
        .floods => return flood(w, out, "", 2 * w.call_ms),
        .garbled => return put(w, out, "{\"jsonrpc\":\"2.0\",\"result\":\n", false),
        else => {},
    }
    call.asked_before = s.asked;
    const end: []const u8 = switch (fault) {
        .unended => "",
        .pieces => "\r\n",
        else => "\n",
    };
    const text = w.print("{s}{s}", .{ answerText(w, call, id), end });
    if (!put(w, out, text, fault == .pieces)) return false;
    if (fault == .twice and !put(w, out, text, false)) return false;
    // Without its break the last line ends with the process.
    if (fault != .unended) call.answered_ms = w.now();
    if (fault == .stalls) w.sleep(w.call_ms * 3);
    while (fault == .hangs) w.sleep(60_000);
    return fault != .unended and fault != .exits_after;
}

/// The HTTP server: accepts connections and answers each in its own task.
fn accept(w: *World, s: *Server, listener: *Io.net.Server) void {
    const io = w.sim.io();
    while (true) {
        const stream = listener.accept(io) catch return;
        _ = io.concurrent(serve, .{ w, s, stream }) catch return w.fail("no task", .{});
    }
}

/// Reads one request, answers it, and closes the connection a while later, as a server closes an
/// idle one. A client that sends a second request on it loses that request.
fn serve(w: *World, s: *Server, stream: Io.net.Stream) void {
    const io = w.sim.io();
    defer stream.close(io);
    if (s.opening == .dead) return;
    const buffer = w.arena.alloc(u8, 256 << 10) catch return w.fail("out of memory", .{});
    var reader = stream.reader(io, buffer);
    var writer = stream.writer(io, &.{});
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = server.receiveHead() catch return;
    var seen: Headers = .{};
    var it = request.iterateHeaders();
    while (it.next()) |h| seen.read(w, h);
    const length = request.head.content_length orelse return w.fail("M3: a body without length", .{});
    const body_reader = request.readerExpectContinue(&.{}) catch return;
    const body = body_reader.readAlloc(w.arena, @intCast(length)) catch return;
    const message = std.json.parseFromSliceLeaky(Value, w.arena, body, .{}) catch
        return w.fail("M3: {s} read a body that is not JSON: {s}", .{ s.name, body });
    respond(w, s, message, seen, .{ .writer = &writer });
    w.sleep(w.below(2 * w.call_ms));
}

const Headers = struct {
    method: []const u8 = "",
    name: []const u8 = "",
    session: []const u8 = "",

    fn read(h: *Headers, w: *World, header: std.http.Header) void {
        const slot = if (std.ascii.eqlIgnoreCase(header.name, "mcp-method"))
            &h.method
        else if (std.ascii.eqlIgnoreCase(header.name, "mcp-name"))
            &h.name
        else if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id"))
            &h.session
        else
            return;
        slot.* = w.print("{s}", .{header.value});
    }
};

/// Answers one POST.
fn respond(w: *World, s: *Server, message: Value, seen: Headers, out: Socket) void {
    const method = (message.object.get("method") orelse
        return w.fail("M7: an HTTP server read an answer", .{})).string;
    const id: i64 = if (message.object.get("id")) |n| n.integer else 0;
    w.note("{s} reads {s} {d}", .{ s.name, method, id });
    if (s.opening == .mute) return w.sleep(4 * w.open_ms);
    if (s.opening == .floods) return respondFlood(w, out, 60 * w.open_ms);
    const modern = s.opening == .modern or s.opening == .garbled;
    const discovers = std.mem.eql(u8, method, "server/discover");
    if ((modern or discovers) and !std.mem.eql(u8, seen.method, method))
        w.fail("M4: {s} read {s} without its Mcp-Method", .{ s.name, method });
    if (discovers) {
        if (modern) return json(w, out, .{ .id = id, .result = w.print(
            "{{\"supportedVersions\":[],\"instructions\":\"use {s}\"}}",
            .{s.name},
        ) });
        if (s.opening == .silent) return w.sleep(4 * w.open_ms);
        const status = if (s.opening == .exits) "400 Bad Request" else "404 Not Found";
        _ = put(w, out, w.print("HTTP/1.1 {s}\r\ncontent-length: 0\r\n\r\n", .{status}), true);
        return;
    }
    if (std.mem.eql(u8, method, "initialize")) {
        if (seen.session.len > 0) w.fail("M4: {s} read initialize for a session", .{s.name});
        s.sessions += 1;
        s.ready = false;
        s.session = w.print("session-{d}-{d}", .{ s.sessions, w.below(1 << 30) });
        return json(w, out, .{ .id = id, .session = s.session, .result = w.print(
            "{{\"protocolVersion\":\"2025-11-25\",\"instructions\":\"use {s}\"}}",
            .{s.name},
        ) });
    }
    if (std.mem.eql(u8, method, "notifications/cancelled")) hear(w, s, message);
    const calls = std.mem.eql(u8, method, "tools/call");
    if (!modern and !knows(w, s, seen.session, calls)) return turnAway(w, message, calls, out);
    if (std.mem.eql(u8, method, "notifications/initialized")) s.ready = true;
    if (!modern and !s.ready) w.fail("M4: {s} read {s} before its session was ready", .{
        s.name,
        method,
    });
    if (std.mem.startsWith(u8, method, "notifications/")) {
        _ = put(w, out, "HTTP/1.1 202 Accepted\r\ncontent-length: 0\r\n\r\n", true);
        return;
    }
    if (std.mem.eql(u8, method, "tools/list"))
        return json(w, out, .{ .id = id, .result = listed(w, s, message) });
    if (modern and !std.mem.startsWith(u8, seen.name, "t/"))
        w.fail("M4: {s} read a call without its Mcp-Name", .{s.name});
    respondCall(w, s, message, id, out);
}

/// Whether the server still knows the session `named`, which it may forget at a call.
fn knows(w: *World, s: *Server, named: []const u8, calls: bool) bool {
    if (!std.mem.startsWith(u8, named, "session-"))
        w.fail("M4: {s} read a request for session '{s}'", .{ s.name, named });
    if (!std.mem.eql(u8, named, s.session)) return false;
    if (!calls or w.rng.random().int(u8) >= w.forgets) return true;
    w.note("{s} forgets {s}", .{ s.name, s.session });
    s.session = "";
    s.forgotten += 1;
    return false;
}

/// Refuses a request of a forgotten session, unread.
fn turnAway(w: *World, message: Value, calls: bool, out: Socket) void {
    if (calls) {
        const params = message.object.get("params").?.object;
        const token = params.get("arguments").?.object.get("token").?.integer;
        const call = w.calls.items[@intCast(token)];
        call.turned_away += 1;
        call.id = message.object.get("id").?.integer;
        if (call.turned_away > 2) w.fail("M2: call {d} was sent a third time", .{token});
        totals.turned_away += 1;
    }
    const body = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32001,\"message\":" ++
        "\"Session not found\"}}";
    _ = put(w, out, w.print(
        "HTTP/1.1 404 Not Found\r\ncontent-type: application/json\r\n" ++
            "content-length: {d}\r\n\r\n{s}",
        .{ body.len, body },
    ), true);
}

fn json(w: *World, out: Socket, options: struct {
    id: i64,
    result: []const u8,
    session: []const u8 = "",
}) void {
    const body = w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{
        options.id,
        options.result,
    });
    const named = if (options.session.len == 0) "" else w.print(
        "Mcp-Session-Id: {s}\r\n",
        .{options.session},
    );
    _ = put(w, out, w.print(
        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n{s}content-length: {d}\r\n\r\n{s}",
        .{ named, body.len, body },
    ), true);
}

/// Answers a call over HTTP with a JSON body or an event stream.
fn respondCall(w: *World, s: *Server, message: Value, id: i64, out: Socket) void {
    const call = arrive(w, s, message) orelse return;
    const fault = call.fault.?;
    switch (fault) {
        .slow => w.sleep(w.below(w.call_ms / 2)),
        .late => w.sleep(w.call_ms + 1 + w.below(w.call_ms / 4)),
        .exits_before => return,
        .silent => return w.sleep(4 * w.call_ms),
        .floods => return respondFlood(w, out, 60 * w.call_ms),
        .garbled => {
            const page = "<html>down</html>";
            _ = put(w, out, w.print(
                "HTTP/1.1 502 Bad Gateway\r\ncontent-type: text/html\r\ncontent-length: {d}\r\n\r\n{s}",
                .{ page.len, page },
            ), true);
            return;
        },
        else => {},
    }
    const answer = answerText(w, call, id);
    const stream = switch (fault) {
        .twice, .noise, .stranger, .unended, .pieces, .stalls => true,
        else => false,
    };
    const body = if (stream) events(w, s, fault, id, answer) else answer;
    const length = body.len + @as(u64, if (fault == .stalls) 10 else 0);
    const head = w.print("HTTP/1.1 {s}\r\nContent-Type: {s}\r\ncontent-length: {d}\r\n\r\n", .{
        if (fault == .refuses and w.rng.random().boolean()) "400 Bad Request" else "200 OK",
        if (stream) "Text/Event-Stream; charset=utf-8" else "application/json",
        length,
    });
    if (!put(w, out, head, true) or !put(w, out, body, true)) return;
    // A body that never ends holds its answer back, since the host reads it to its end.
    if (fault == .stalls) return w.sleep(4 * w.call_ms);
    call.answered_ms = w.now();
}

/// Answers with an event stream that holds useless lines and does not end within `ms`.
fn respondFlood(w: *World, out: Socket, ms: u64) void {
    const head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n" ++
        "content-length: 8000000\r\n\r\n";
    if (put(w, out, head, true)) _ = flood(w, out, "data: ", ms);
}

/// `answer` as an event stream, with what the fault puts around it.
fn events(w: *World, s: *const Server, fault: Fault, id: i64, answer: []const u8) []const u8 {
    const end = ([_][]const u8{ "\n", "\r\n", "\r" })[w.below(3)];
    const before = switch (fault) {
        .noise => w.print(": ping{s}data: {s}{s}{s}", .{ end, uselessLine(w), end, end }),
        .stranger => w.print("data: {s}{s}{s}", .{ strangerText(w, s, id), end, end }),
        else => "",
    };
    const event = w.print("event: message{s}data: {s}{s}", .{ end, answer, end });
    if (fault == .unended) return w.print("{s}{s}", .{ before, event });
    if (fault == .twice) return w.print("{s}{s}{s}{s}{s}", .{ before, event, end, event, end });
    return w.print("{s}{s}{s}", .{ before, event, end });
}

/// The host: opens the servers, runs its sessions, and closes the servers.
fn run(w: *World) void {
    const io = w.sim.io();
    defer w.done = true;
    var configs: [max_servers]host.Server = undefined;
    var expected: ?host.Error = null;
    for (w.servers, configs[0..w.servers.len]) |s, *c| {
        c.* = .{ .name = s.name };
        if (s.http) c.url = w.print("http://127.0.0.1:{d}/mcp", .{s.port}) else {
            c.command = "sim-server";
            c.args = w.arena.dupe([]const u8, &.{w.print("{d}", .{s.index})}) catch return;
        }
        if (expected == null) expected = s.opening.failure(s.http);
    }
    const options: host.Mcp.Options = .{ .open_ms = w.open_ms, .call_ms = w.call_ms };
    const mcp = host.Mcp.connect(w.gpa, io, configs[0..w.servers.len], options) catch |err| {
        if (expected == null or err != expected.?)
            w.fail("M4: the servers did not open: {t}, not {?t}", .{ err, expected });
        totals.unopened += 1;
        return checkEnded(w);
    };
    if (expected) |err| w.fail("M4: the servers opened, not {t}", .{err});
    w.mcp = mcp;
    w.opened = true;
    checkOffer(w, mcp);
    var sessions: [max_sessions]Io.Future(void) = undefined;
    const count = 1 + w.below(max_sessions);
    for (sessions[0..count]) |*f| f.* = io.concurrent(session, .{ w, mcp }) catch
        return w.fail("no task", .{});
    for (sessions[0..count]) |*f| f.await(io);
    if (w.failure != null) return;
    w.sleep(w.below(50));
    for (w.servers) |*s| if (!s.http) {
        s.broken = mcp.connections[s.index].transport.stdio.broken;
    };
    const begin = w.now();
    mcp.deinit();
    const took = w.now() - begin;
    if (took > stop_ms * w.servers.len + slack_ms) w.fail("M5: the close took {d} ms", .{took});
    checkEnded(w);
    // A notice may overtake its call on another connection, so the call may still be on its way.
    w.sleep(slack_ms);
    // A stdio server checks its own once its stdin ends.
    for (w.servers) |*s| if (s.http) {
        checkWithdrawn(w, s);
        checkSessions(w, s);
    };
}

/// M4: the calls that meet a forgotten session open one between them. A call given up on its way may
/// leave one unused.
fn checkSessions(w: *World, s: *const Server) void {
    var most = s.forgotten + 1;
    for (w.calls.items) |call| most += @intFromBool(call.given_up);
    if (s.sessions > most) w.fail("M4: {s} opened {d} sessions", .{ s.name, s.sessions });
}

/// M4: the host offers each page's tool and the server's instructions.
fn checkOffer(w: *World, mcp: *const host.Mcp) void {
    var tools: u32 = 0;
    for (w.servers) |s| {
        tools += s.pages;
        const text = mcp.instructions(s.name);
        if (!std.mem.eql(u8, text, w.print("use {s}", .{s.name})))
            w.fail("M4: {s} has the instructions '{s}'", .{ s.name, text });
        for (0..s.pages) |page| if (!mcp.has(w.print("mcp__{s}__t_{d}", .{ s.name, page })))
            w.fail("M4: {s} lacks the tool of page {d}", .{ s.name, page });
    }
    if (mcp.tools.len != tools) w.fail("M4: the host offers {d} tools", .{mcp.tools.len});
}

/// M7 and M8, once every server closed.
fn checkEnded(w: *World) void {
    if (w.sim.running() > 0) w.fail("M8: {d} servers still run", .{w.sim.running()});
}

/// One session: calls tools one after another, and cancels some calls.
fn session(w: *World, mcp: *host.Mcp) void {
    const io = w.sim.io();
    for (0..1 + w.below(max_calls)) |_| {
        w.sleep(w.below(w.call_ms / 2));
        const s = &w.servers[w.below(w.servers.len)];
        const token = w.calls.items.len;
        const call = w.arena.create(Call) catch return;
        call.* = .{
            .server = s.index,
            .expected = w.print(
                "{{ \"content\" : [{{\"type\":\"text\",\"text\":\"call {d}\"}}] }}",
                .{token},
            ),
            .refusal = w.print("no call {d}", .{token}),
        };
        w.calls.append(w.arena, call) catch return;
        // Raw line breaks between tokens are white space, and must not end the line.
        const pad = w.arena.alloc(u8, w.below(2) * w.below(30_000)) catch return;
        @memset(pad, 'x');
        const arguments = w.print("{{\n\"token\":{d},\r\n\"pad\":\"{s}\"}}", .{ token, pad });
        const name = w.print("mcp__{s}__t_{d}", .{ s.name, w.below(s.pages) });
        call.started_ms = w.now();
        // As in the drive loop, a call's memory goes with the call. A notice may go out later.
        var memory: std.heap.ArenaAllocator = .init(w.gpa);
        defer memory.deinit();
        const lent = memory.allocator();
        var future = io.concurrent(host.Mcp.result, .{ mcp, lent, name, arguments }) catch
            return w.fail("no task", .{});
        const cancels = w.rng.random().int(u8) < w.cancels;
        if (cancels) {
            awaitCancel(w, s, call);
            const begin = w.now();
            w.note("cancel call {d}", .{token});
            const answer = future.cancel(io) catch return w.fail("out of memory", .{});
            if (w.now() - begin > slack_ms)
                w.fail("M5: a cancel took {d} ms", .{w.now() - begin});
            totals.canceled += 1;
            if (!answer.failed) checkAnswer(w, call, answer) else giveUp(w, call, answer);
            call.returned = true;
        } else checkAnswer(w, call, future.await(io) catch return w.fail("out of memory", .{}));
        if (w.failure != null) return;
    }
}

/// Waits until the host cancels `call`: before its first byte, while the host refuses a request of
/// the server, or at any time.
fn awaitCancel(w: *World, s: *const Server, call: *Call) void {
    assert(call.server == s.index);
    switch (w.below(3)) {
        0 => w.sleep(w.below(3)),
        1 => w.sleep(w.below(w.call_ms)),
        else => {
            if (s.http) return;
            call.asks = true;
            const until = w.now() + @as(i64, @intCast(w.call_ms / 2));
            while (!call.asked and w.now() < until) w.sleep(1);
            // The host has read the request, and has yet to write its refusal.
            const stdout = w.mcp.?.connections[s.index].transport.stdio.child.stdout.?;
            w.sim.awaitRead(stdout, w.sim.latency_ms);
        },
    }
}

/// Records whether the failure of `call` came from the host, which then tells the server.
fn giveUp(w: *World, call: *Call, answer: host.Answer) void {
    assert(answer.failed);
    // The server answered over HTTP, with a page that is no message.
    const refused = std.mem.endsWith(u8, answer.text, "failed: server-refused.");
    call.given_up = !refused and !std.mem.startsWith(u8, answer.text, "MCP error ");
    const s = w.servers[call.server];
    if (s.http) return;
    const stdin = w.mcp.?.connections[s.index].transport.stdio.child.stdin.?;
    call.full = w.sim.roomOf(stdin) < max_notice_bytes;
}

/// M1 and M6: what the call returned against what its server did.
fn checkAnswer(w: *World, call: *Call, answer: host.Answer) void {
    assert(!call.returned);
    call.returned = true;
    w.note("a call returns {s}", .{answer.text});
    const now = w.now();
    const s = w.servers[call.server];
    if (now - call.started_ms > w.call_ms + slack_ms)
        return w.fail("M5: a call took {d} ms", .{now - call.started_ms});
    if (!answer.failed) {
        totals.answered += 1;
        const passed = &w.servers[call.server].asks_passed;
        passed.* = @max(passed.*, call.asked_before);
        if (!std.mem.eql(u8, answer.text, call.expected) or call.arrived != 1)
            w.fail("M1: a call returned {s}, not {s}", .{ answer.text, call.expected });
        return;
    }
    giveUp(w, call, answer);
    if (call.fault == .refuses and call.answered_ms != null) {
        const text = w.print("MCP error -32000: {s}", .{call.refusal});
        if (std.mem.eql(u8, answer.text, text)) {
            totals.refused += 1;
            return;
        }
    }
    totals.failed += 1;
    if (call.answered_ms) |at| if (now - at > slack_ms)
        return w.fail("M6: a call failed {d} ms after its answer: {s}", .{ now - at, answer.text });
    if (now - call.started_ms >= w.call_ms) return;
    if (s.http) {
        if (call.fault == .exits_before or call.fault == .garbled) return;
        // The server forgot the session of the second try too.
        if (call.turned_away == 2) return;
    } else if (s.ended or w.mcp.?.connections[s.index].transport.stdio.broken) return;
    w.fail("M6: a call failed after {d} ms on a live server: {s}", .{
        now - call.started_ms,
        answer.text,
    });
}

fn runSeed(gpa: std.mem.Allocator, seed: u64, trace: bool) !?[]const u8 {
    var sim: Sim = undefined;
    sim.init(gpa, seed);
    defer sim.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    var rng: std.Random.DefaultPrng = .init(seed ^ 0x9e3779b97f4a7c15);
    const random = rng.random();
    sim.preempt = random.uintAtMost(u8, 160);
    sim.latency_ms = random.uintAtMost(u32, 20);
    sim.socket_bytes = @as(u32, 512) << random.uintAtMost(u5, 7);
    var servers: [max_servers]Server = undefined;
    const count = 1 + random.uintLessThan(u32, max_servers);
    for (servers[0..count], 0..) |*s, i| s.* = .{
        .index = @intCast(i),
        .name = ([_][]const u8{ "one", "two" })[i],
        .http = random.uintLessThan(u8, 3) == 0,
        .opening = if (random.uintLessThan(u8, 8) == 0)
            random.enumValue(Opening)
        else
            ([_]Opening{ .modern, .refuses, .exits })[random.uintLessThan(u8, 3)],
        .stubborn = random.uintLessThan(u8, 8) == 0,
        .pages = 1 + random.uintLessThan(u32, max_pages),
    };
    var w: World = .{
        .gpa = gpa,
        .arena = arena_state.allocator(),
        .sim = &sim,
        .rng = .init(seed +% 1),
        .open_ms = 200 + random.uintLessThan(u64, 2000),
        .call_ms = 200 + random.uintLessThan(u64, 2000),
        .faults = if (random.uintLessThan(u8, 4) == 0) 0 else random.int(u8),
        .cancels = if (random.boolean()) 0 else random.uintAtMost(u8, 100),
        .forgets = if (random.boolean()) 0 else random.uintAtMost(u8, 120),
        .servers = servers[0..count],
        .trace = trace,
    };
    sim.program = .{
        .ctx = &w,
        .run = program,
        // A small pipe is full after a few calls that its server does not read.
        .pipe_bytes = @as(u32, 512) << random.uintAtMost(u5, if (random.boolean()) 1 else 7),
    };
    const io = sim.io();
    var listeners: [max_servers]Io.net.Server = undefined;
    for (w.servers, listeners[0..count]) |*s, *listener| if (s.http) {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        sim.spawning = http_process;
        defer sim.spawning = 0;
        s.starts = 1;
        listener.* = try address.listen(io, .{});
        s.port = listener.socket.address.getPort();
        _ = try sim.spawnProcess(http_process, accept, .{ &w, s, listener });
    };
    var future = try sim.spawnProcess(host_process, run, .{&w});
    // Each opening sends at most 10 messages, and each call comes after a pause and may be canceled.
    const bound_ms = count * 10 * w.open_ms + max_sessions * max_calls * 2 * w.call_ms + 60_000;
    while (!w.done and w.failure == null) {
        w.sleep(100);
        if (w.now() > bound_ms) w.fail("M5: the host has not ended after {d} ms", .{bound_ms});
    }
    if (w.done) future.await(io) else sim.killProcess(host_process);
    sim.killProcess(http_process);
    if (w.failure) |f| return try std.heap.page_allocator.dupe(u8, f);
    return null;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const seeds = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 500;
    const flag = if (args.len > 3) args[3] else "";
    const survey = std.mem.eql(u8, flag, "--survey");
    const trace = std.mem.eql(u8, flag, "--trace");
    var failures: u64 = 0;
    for (first..first + seeds) |seed| {
        var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
        const failure = try runSeed(safe.allocator(), seed, trace);
        const leaked = safe.deinit() != 0;
        const text = failure orelse if (leaked) "M8: memory leaked" else continue;
        failures += 1;
        std.debug.print(
            "mcp sim: seed {d} failed: {s}\n  replay: zig build sim -Dsim=mcp -Dseed={d}\n",
            .{ seed, text, seed },
        );
        if (!survey) std.process.exit(1);
    }
    std.debug.print(
        "mcp sim: {d} seeds from {d}, {d} failures ({d} calls answered, {d} refused, {d} failed, " ++
            "{d} canceled, {d} withdrawn, {d} turned away, {d} worlds unopened)\n",
        .{
            seeds,
            first,
            failures,
            totals.answered,
            totals.refused,
            totals.failed,
            totals.canceled,
            totals.withdrawn,
            totals.turned_away,
            totals.unopened,
        },
    );
    if (failures != 0) std.process.exit(1);
}
