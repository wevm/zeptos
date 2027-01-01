//! Deterministic simulation of the engine (`src/engine`) behind a seeded host, one seed per
//! run.
//!
//! The host answers the engine's operations in a seeded order, as a native or wasm host may:
//! fetches with a 200 or a fault from `bindings/zig/sim/engine.faults.json`, reads in pieces of any size
//! down to one byte, with a stream error event, a failed read, or a timeout now and then, tool
//! calls
//! with results or errors, permits that allow or deny, holds, waits, and stores, which it answers
//! in order as the operation's contract requires. It answers an operation after the engine
//! cancelled or closed it, which the engine must drop. Between answers it sends commands: new
//! requests, resends with the same or another prompt, steers, and cancels. And it crashes: the
//! engine closes with operations in flight, and a new one resumes from the records the store made
//! durable, which are those it acknowledged and any prefix of those it wrote and had not.
//!
//! The replies are Anthropic Messages streams the sim writes from a seeded plan of text and
//! `Bash` or `Read` calls, in the shape of `tests/fixtures/anthropic/tool.json`.
//!
//! The faults are zeptos-mock's fixture format, read with `tools/mock/exchange.zig`, so `zeptos-mock
//! script bindings/zig/sim/engine.faults.json` serves the same ones over HTTP. An error status answers with
//! its headers and body, from `rate-limit.json`, `server-error.json`, and `invalid.json` in
//! `tests/fixtures/anthropic`. An exchange whose body is empty answers with the sim's reply. `cut`
//! ends that body early, `stall` ends it and times out the next read, and `hold` times out the
//! fetch, as a host's timeouts do. `when`, `unless`, and `repeat` route a fault by the request's
//! body as in script mode, with `exchange.pick`. A refused connection and a malformed head have
//! no form in the format, so the sim draws them itself.
//!
//! Checks:
//! - **Contract.** Every request the engine sends passes zeptos-mock's provider contract
//!   (`tools/mock/contract.zig`), so history
//!   stays a valid sequence of messages, tool uses, and results through retries, cancels, and
//!   resumes.
//! - **Intent before effect (J3).** A tool call goes out only once its intent record, whose input
//!   digest is FNV-1a 64 of the call as dispatched, is acknowledged.
//! - **At most once (J4).** No tool call id goes out twice, across every crash and resume.
//! - **One end per request.** No request ends twice, across crashes (Q laws, J7).
//! - **A stored cancel holds (J12).** Once a cancelling record is durable, no model call or tool
//!   call goes out until a finished record follows it, in this engine or one resumed after a
//!   crash between the cancel and the store's acknowledgement of its outcomes.
//! - **Borrow.** A fetch's request stays unchanged until its stream's close, and a checkpoint
//!   store's record until its answer, so a host may read them in place (`engine.Sink`).
//! - **Late answers.** An answer to an operation the engine stopped waiting for is dropped
//!   without an error.
//! - **Liveness and no leak.** Once the host stops sending work, every operation gets its answer,
//!   the engine goes idle, every request that started ends, and every allocation is freed.
//!
//! Usage: engine_sim [first_seed] [count] [--trace | --survey], as `bindings/zig/sim/tree.zig`.
const std = @import("std");
const engine_mod = @import("engine");
const contract = @import("contract");
const exchange = @import("exchange");

const Engine = engine_mod.Engine;
const Host = @import("engine_host.zig");
const OpHeader = engine_mod.OpHeader;

/// Requests the host sends in one world.
const max_requests = 6;
const max_crashes = 3;
/// Actions before the world drains.
const max_actions = 1_500;

const Op = struct {
    header: OpHeader,
    payload: []u8,
    /// The host never answers it on its own, as a hung tool, permit, or hold. Only cancel or the
    /// host's deadline ends it (F10).
    hung: bool = false,
    /// The engine's own bytes, which a host may read in place of `payload` until the stream's
    /// `close` for a fetch, or until the answer for a checkpoint store (`engine.Sink`).
    borrowed: []const u8 = &.{},
};

/// The body of a fetch the host answered, read through `read` operations.
const Stream = struct {
    body: []u8,
    at: u32 = 0,
    /// The body ends early at this offset, as a cut connection does.
    cut: ?u32 = null,
    /// After `cut`, a read times out instead of reading the end, as a stalled body does.
    stall: bool = false,
};

const Request = struct {
    id: []u8,
    text: []u8,
    started: bool = false,
    ends: u32 = 0,
    /// A crash may have taken it before it ended: it was refused, its records were not durable,
    /// or its turn's finished record became durable before its end went out.
    lost: bool = false,
};

const World = struct {
    gpa: std.mem.Allocator,
    rng: std.Random.DefaultPrng,
    /// The faults a fetch may meet, and which of those that do not repeat already answered.
    faults: []const exchange.Exchange,
    used: []bool,
    engine: ?*Engine = null,
    /// The seed, which names the trace a trace build writes (`saveTrace`).
    seed: u64 = 0,
    /// The seed's session settings, and what its hooks and permits answered.
    host: Host,
    /// Operations the host has not answered, in arrival order.
    ops: std.ArrayList(Op) = .empty,
    /// Operations the engine cancelled or closed, which the host may still answer late.
    late: std.ArrayList(u64) = .empty,
    streams: std.AutoHashMapUnmanaged(u64, Stream) = .empty,
    /// Records the store acknowledged, and those it wrote and has not, in order.
    durable: std.ArrayList([]u8) = .empty,
    written: std.ArrayList([]u8) = .empty,
    requests: std.ArrayList(Request) = .empty,
    dispatched: std.StringHashMapUnmanaged(void) = .empty,
    tool_ids: u32 = 0,
    /// The retry wait the engine started and the host has not fired or seen cancelled. A fetch
    /// must not go out while it is set (R2: the next attempt waits for its own timer).
    wait: ?u64 = null,
    crashes: u32 = 0,
    /// Engines closed so far, which names the next one's trace.
    closed: u32 = 0,
    draining: bool = false,
    /// A store failed, so the engine stopped and must report nothing until the host restarts it
    /// from the store, as each host does.
    store_failed: bool = false,
    failure: ?[]const u8 = null,
    failure_buf: [512]u8 = undefined,
    trace: Trace = .{},

    fn rand(w: *World) std.Random {
        return w.rng.random();
    }

    fn fail(w: *World, comptime fmt: []const u8, args: anytype) void {
        if (w.failure != null) return;
        w.failure = std.fmt.bufPrint(&w.failure_buf, fmt, args) catch "a failure too long to print";
    }

    fn note(w: *World, comptime fmt: []const u8, args: anytype) void {
        w.trace.add(fmt, args);
    }

    /// Counts what the world did while the engine stood in its phase, for `Host.Coverage`.
    fn cover(w: *World, act: Host.Act) void {
        const e = w.engine orelse return;
        totals.coverage.add(@tagName(e.phase), act);
    }

    fn sink(w: *World) engine_mod.Sink {
        return .{ .ctx = w, .op = onOp, .emit = onEmit };
    }

    fn onOp(ctx: ?*anyopaque, header: *const OpHeader, payload: []const u8) void {
        const w: *World = @ptrCast(@alignCast(ctx.?));
        w.op(header.*, payload) catch w.fail("out of memory", .{});
    }

    fn op(w: *World, header: OpHeader, payload: []const u8) error{OutOfMemory}!void {
        w.note(
            "op {d} {s} stream {d} len {d}",
            .{ header.id, @tagName(header.kind), header.stream, payload.len },
        );
        switch (header.kind) {
            // A cancel or close needs no answer, and its target may still be answered late.
            .cancel, .close => {
                if (w.wait == header.stream) w.wait = null;
                try w.late.append(w.gpa, header.stream);
                // The engine may free a closed fetch's request, so the host stops borrowing it.
                for (w.ops.items) |*o| if (o.header.id == header.stream) {
                    o.borrowed = &.{};
                };
                return;
            },
            .wait => w.wait = header.id,
            .fetch => {
                totals.fetches += 1;
                if (w.wait) |id| w.fail("a model call went out before its retry wait {d} fired", .{id});
                w.checkRequest(payload);
                if (w.host.fetched()) |why| w.fail("{s}", .{why});
                if (w.cancelHeld())
                    w.fail("a model call went out after a stored cancel (J12)", .{});
            },
            .tool => {
                try w.checkTool(payload);
                if (w.host.ran(payload)) |why| w.fail("{s}", .{why});
                if (w.cancelHeld()) w.fail("a tool call went out after a stored cancel (J12)", .{});
            },
            .permit => if (w.host.permitAsked(payload)) |why| w.fail("{s}", .{why}),
            .hook => if (w.host.hookAsked(payload)) |why| w.fail("{s}", .{why}),
            // The host writes a record at once and acknowledges it after its sync.
            .store => {
                try w.written.append(w.gpa, try w.gpa.dupe(u8, payload));
                w.host.records += 1;
            },
            else => {},
        }
        const hangs = switch (header.kind) {
            .tool, .permit, .hold, .hook => !w.draining and w.rand().uintLessThan(u8, 25) == 0,
            else => false,
        };
        if (hangs) totals.hung += 1;
        const checkpoint = header.kind == .store and payload.len >= 16 and payload[12] == 6 and
            std.mem.allEqual(u8, payload[0..12], 0);
        try w.ops.append(w.gpa, .{
            .header = header,
            .payload = try w.gpa.dupe(u8, payload),
            .hung = hangs,
            .borrowed = if (header.kind == .fetch or checkpoint) payload else &.{},
        });
    }

    fn onEmit(ctx: ?*anyopaque, event: []const u8) void {
        const w: *World = @ptrCast(@alignCast(ctx.?));
        const Event = struct {
            request_id: ?[]const u8 = null,
            type: []const u8,
            payload: std.json.Value = .null,
        };
        const parsed = std.json.parseFromSlice(
            Event,
            w.gpa,
            event,
            .{ .ignore_unknown_fields = true },
        ) catch
            return w.fail("an event is not JSON: {s}", .{event[0..@min(event.len, 200)]});
        defer parsed.deinit();
        const e = parsed.value;
        w.note("event {s} {s}", .{ e.type, e.request_id orelse "" });
        if (w.host.emitted(e.type, e.payload)) |why| w.fail("{s}", .{why});
        const id = e.request_id orelse return;
        const request = w.find(id) orelse return;
        const end = std.mem.eql(
            u8,
            e.type,
            "run.completed",
        ) or std.mem.eql(u8, e.type, "run.failed") or std.mem.eql(u8, e.type, "result");
        if (std.mem.eql(
            u8,
            e.type,
            "run.started",
        ) or std.mem.eql(u8, e.type, "running")) request.started = true;
        if (w.store_failed) w.fail(
            "request {s} published {s} after its store failed",
            .{ id, e.type },
        );
        if (std.mem.eql(u8, e.type, "run.completed") and w.cancelEnded())
            w.fail("request {s} completed after a stored cancel (J12)", .{id});
        if (end) {
            request.ends += 1;
            // J7: neither an earlier queue record nor an append still in flight settles a waiter.
            if (std.mem.eql(u8, e.type, "result") and !names(w.durable.items, id))
                w.fail("request {s} ended before its record was durable (J7)", .{id});
            w.note("request {s} ends: {s}", .{ id, e.type });
            if (request.ends > 1) w.fail("request {s} ended {d} times", .{ id, request.ends });
        }
    }

    fn find(w: *World, id: []const u8) ?*Request {
        for (w.requests.items) |*r| if (std.mem.eql(u8, r.id, id)) return r;
        return null;
    }

    /// The request must pass the provider contract.
    fn checkRequest(w: *World, payload: []const u8) void {
        var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const split = std.mem.indexOf(
            u8,
            payload,
            "\n\n",
        ) orelse return w.fail("a fetch has no head", .{});
        var lines = std.mem.splitScalar(u8, payload[0..split], '\n');
        const first = lines.next().?;
        const space = std.mem.indexOfScalar(
            u8,
            first,
            ' ',
        ) orelse return w.fail("a fetch head starts {s}", .{first});
        var headers: std.ArrayList(std.http.Header) = .empty;
        while (lines.next()) |line| {
            const colon = std.mem.indexOf(u8, line, ": ") orelse continue;
            headers.append(
                arena,
                .{
                    .name = std.ascii.allocLowerString(arena, line[0..colon]) catch return,
                    .value = line[colon + 2 ..],
                },
            ) catch return;
        }
        const rules = contract.check(
            arena,
            first[0..space],
            first[space + 1 ..],
            headers.items,
            payload[split + 2 ..],
        ) catch return w.fail("out of memory", .{});
        if (rules.len > 0) {
            if (w.trace.all) std.debug.print("{s}\n", .{payload[split + 2 ..]});
            w.fail("a request breaks the contract: {s}", .{rules[0]});
        }
        const why = w.host.request(arena, payload[split + 2 ..]) catch return w.fail("out of memory", .{});
        if (why) |text| w.fail("{s}", .{text});
    }

    /// J3 and J4: the call's intent is acknowledged, and its id never went out before.
    fn checkTool(w: *World, payload: []const u8) error{OutOfMemory}!void {
        const digest = std.hash.Fnv1a_64.hash(payload);
        const stored = for (w.durable.items) |record| {
            if (record.len >= 16 and std.mem.readInt(
                u64,
                record[0..8],
                .little,
            ) == digest and record[12] == 0) break true;
        } else false;
        if (!stored) w.fail(
            "tool call {s} went out before its intent was stored (J3)",
            .{payload[0..@min(payload.len, 120)]},
        );
        const Call = struct { id: []const u8 };
        const parsed = std.json.parseFromSlice(
            Call,
            w.gpa,
            payload,
            .{ .ignore_unknown_fields = true },
        ) catch return w.fail("a tool payload is not JSON", .{});
        defer parsed.deinit();
        const entry = try w.dispatched.getOrPut(w.gpa, parsed.value.id);
        if (entry.found_existing) return w.fail(
            "tool call {s} went out twice (J4)",
            .{parsed.value.id},
        );
        entry.key_ptr.* = try w.gpa.dupe(u8, parsed.value.id);
    }

    fn open(w: *World, entries: []const []const u8) error{ OutOfMemory, Refused }!void {
        const e = Engine.open(w.gpa, w.host.limits, w.sink()) catch return error.OutOfMemory;
        w.engine = e;
        w.host.opened(entries);
        var buf: [1024]u8 = undefined;
        e.command(w.host.settings(&buf)) catch |err| {
            w.fail("settings refused: {t}", .{err});
            return error.Refused;
        };
        if (entries.len == 0) return;
        var resume_cmd: std.Io.Writer.Allocating = .init(w.gpa);
        defer resume_cmd.deinit();
        const out = &resume_cmd.writer;
        out.writeAll("{\"type\":\"resume\",\"entries\":[") catch return error.OutOfMemory;
        for (entries, 0..) |entry, i| {
            out.writeAll(if (i == 0) "\"" else ",\"") catch return error.OutOfMemory;
            std.base64.standard.Encoder.encodeWriter(out, entry) catch return error.OutOfMemory;
            out.writeByte('"') catch return error.OutOfMemory;
        }
        out.writeAll("]}") catch return error.OutOfMemory;
        e.command(resume_cmd.written()) catch |err| {
            w.fail("resume of {d} durable records refused: {t}", .{ entries.len, err });
            return error.Refused;
        };
    }

    /// One seeded action. False when none is left.
    fn tick(w: *World) error{ OutOfMemory, Refused }!bool {
        const r = w.rand();
        const e = w.engine.?;
        if (w.store_failed) {
            // A host stops the session once its store fails, and opens it again from the store.
            if (e.poll() != 0) w.fail("a stopped engine waits for {d} operations", .{e.poll()});
            try w.crash();
            return true;
        }
        if (e.yielded) {
            // J11, L11: the host closes the yielded engine and continues the session in another.
            try w.reopen();
            return true;
        }
        // A phase that waits for one answer passes in a tick, so it gets more of the rare acts.
        const brief = switch (e.phase) {
            .fetching, .retrying, .holding, .hooking, .closing => true,
            else => false,
        };
        const can_command = !w.draining and r.uintLessThan(u8, if (brief) 3 else 10) == 0;
        if (can_command) {
            try w.command();
        } else if (!w.draining and w.crashes < max_crashes and
            r.uintLessThan(u16, if (brief) 60 else 400) == 0)
        {
            try w.crash();
        } else if (w.wait != null and !w.draining and r.uintLessThan(u8, 6) == 0) {
            // A cancel during a retry's wait, whose late answer must start nothing (R5, R8).
            w.note("cancel during wait {d}", .{w.wait.?});
            w.cover(.cancel);
            e.command("{\"type\":\"cancel\"}") catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => w.note("refused: {t}", .{err}),
            };
        } else if (w.late.items.len > 0 and r.uintLessThan(u8, 8) == 0) {
            // A late answer to an operation the engine no longer waits for.
            const id = w.late.swapRemove(r.uintLessThan(u64, w.late.items.len));
            for (w.ops.items, 0..) |o, i| if (o.header.id == id and o.header.kind != .store) {
                if (w.keepsStale(o)) {
                    try w.late.append(w.gpa, id);
                    break;
                }
                w.note("late answer to op {d}", .{id});
                w.cover(.late);
                try w.answer(@intCast(i), true);
                break;
            };
        } else if (w.ops.items.len > 0) {
            // Stores are answered oldest first, every other operation in any order.
            var i: u32 = @intCast(r.uintLessThan(u64, w.ops.items.len));
            if (w.ops.items[i].header.kind == .store) {
                i = for (w.ops.items, 0..) |o, k| {
                    if (o.header.kind == .store) break @intCast(k);
                } else unreachable;
            }
            if (w.ops.items[i].hung and !w.draining) return w.cancelHung(i);
            if (w.keepsStale(w.ops.items[i])) return true;
            const id = w.ops.items[i].header.id;
            const stale = std.mem.indexOfScalar(u64, w.late.items, id) != null;
            // Most dropped operations linger, so their answers meet a later phase.
            if (stale and !w.draining and r.uintLessThan(u8, 4) != 0) return true;
            if (stale) w.cover(.late);
            try w.answer(i, stale);
        } else if (w.draining) {
            // An engine that just reopened begins its work at its first poll.
            _ = e.poll();
            return w.ops.items.len > 0;
        } else try w.command();
        _ = w.engine.?.poll();
        return true;
    }

    /// A cancelled retry wait waits, most of the time, for the engine to start another, so its
    /// late answer meets a retry in flight.
    fn keepsStale(w: *World, o: Op) bool {
        if (o.header.kind != .wait or w.draining or w.wait != null) return false;
        return w.rand().uintLessThan(u8, 8) != 0;
    }

    /// The host gives up on a hung operation and cancels the session's work. The engine must
    /// stop waiting for the operation in the same command, so the run ends without its answer.
    fn cancelHung(w: *World, i: u32) error{OutOfMemory}!bool {
        const hung = w.ops.items[i].header;
        w.note("cancel for hung op {d} ({s})", .{ hung.id, @tagName(hung.kind) });
        w.cover(.cancel);
        w.engine.?.command("{\"type\":\"cancel\"}") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => w.note("refused: {t}", .{err}),
        };
        _ = w.engine.?.poll();
        w.ops.items[i].hung = false;
        totals.cancelled_hung += 1;
        if (std.mem.indexOfScalar(u64, w.late.items, hung.id) == null) w.fail(
            "cancel left hung op {d} ({s}) in flight",
            .{ hung.id, @tagName(hung.kind) },
        );
        return true;
    }

    /// Answers operation `i`. The engine dropped a `stale` one, so its answer decides nothing.
    fn answer(w: *World, i: u32, stale: bool) error{OutOfMemory}!void {
        const r = w.rand();
        const o = w.ops.orderedRemove(i);
        defer w.gpa.free(o.payload);
        // Borrow: a host that reads the engine's bytes when it performs the operation, as
        // `Queue.Pending` in `bindings/zig/host/drive.zig` does, reads what the engine sent.
        if (!std.mem.eql(u8, o.borrowed, o.payload[0..o.borrowed.len])) return w.fail(
            "the engine changed the bytes of op {d} ({s}) a host may borrow",
            .{ o.header.id, @tagName(o.header.kind) },
        );
        const e = w.engine.?;
        const id = o.header.id;
        var buf: [1200]u8 = undefined;
        const status: u32, const bytes: []const u8 = switch (o.header.kind) {
            .fetch => fetch: {
                const roll = r.uintLessThan(u8, 100);
                if (!w.draining and roll >= 97) {
                    const failure: struct {
                        u32,
                        []const u8,
                    } = if (roll < 99) .{ 0, "connection refused" } else .{ 1, "malformed head" };
                    w.note("answer fetch {d}: {s}", .{ id, failure[1] });
                    break :fetch failure;
                }
                const picked = if (w.draining or roll < 78) null else w.fault(o.payload);
                const f = picked orelse {
                    try w.streams.put(w.gpa, id, .{ .body = try w.reply(o.payload) });
                    w.note("answer fetch {d}: 200", .{id});
                    break :fetch .{ 200, "" };
                };
                totals.faults += 1;
                if (f.hold or f.stall != null) totals.timeouts += 1;
                if (f.hold) {
                    w.note("answer fetch {d}: held", .{id});
                    break :fetch .{ 2, "timed out waiting for the response head" };
                }
                const body = if (f.body.len == 0) try w.reply(o.payload) else try w.gpa.dupe(u8, f.body);
                const end = f.stall orelse f.cut;
                try w.streams.put(
                    w.gpa,
                    id,
                    .{
                        .body = body,
                        // A fault body is a fixture of a few KiB.
                        .cut = if (end) |n| @intCast(@min(n, body.len)) else null,
                        .stall = f.stall != null,
                    },
                );
                var head: std.Io.Writer = .fixed(&buf);
                for (f.headers) |h| head.print("{s}: {s}\n", .{ h.name, h.value }) catch break;
                w.note(
                    "answer fetch {d}: {d} cut {?d} stall {?d}",
                    .{ id, f.status, f.cut, f.stall },
                );
                break :fetch .{ f.status, head.buffered() };
            },
            .read => read: {
                const s = w.streams.getPtr(
                    o.header.stream,
                ) orelse break :read .{ 1, "no such stream" };
                if (!w.draining and r.uintLessThan(u8, 80) == 0) {
                    w.note("answer read {d}: fails", .{id});
                    break :read if (r.boolean()) .{
                        1,
                        "connection reset",
                    } else .{ 2, "read timed out" };
                }
                const end = s.cut orelse s.body.len;
                if (s.stall and s.at >= end) break :read .{ 2, "read timed out" };
                const left = end - @min(s.at, end);
                const most = @min(left, o.header.limit);
                const drawn = if (most == 0) 0 else 1 + r.uintLessThan(u64, @min(most, 200));
                const n: u32 = @intCast(drawn);
                const piece = s.body[s.at..][0..n];
                s.at += n;
                std.debug.assert(s.at <= end);
                break :read .{ 0, piece };
            },
            .tool => tool: {
                // A hung call's deadline answers it with a typed failure, as each host does.
                if (o.hung) break :tool .{ 1, "the tool call passed its deadline of 900 s" };
                const err = r.uintLessThan(u8, 10) == 0;
                if (!stale and !err) w.host.answered(o.payload);
                if (w.host.large and !w.draining and r.uintLessThan(u8, 6) == 0) {
                    // Past `reply_bytes` with the reply's other results, so the turn may fail.
                    w.note("answer tool {d}: 1000 bytes", .{id});
                    break :tool .{ @intFromBool(err), &@as([1000]u8, @splat('x')) };
                }
                const text = std.fmt.bufPrint(
                    &buf,
                    "{s} of call {s} for op {d}",
                    .{ if (err) "error" else "output", callId(o.payload), id },
                ) catch unreachable;
                w.note("answer tool {d}: {s}", .{ id, text });
                break :tool .{ @intFromBool(err), text };
            },
            .permit => permit: {
                const allowed = !o.hung and r.uintLessThan(u8, 4) != 0;
                const reason: []const u8 = if (allowed)
                    ""
                else if (o.hung)
                    "the permit passed its deadline of 900 s"
                else if (id % 2 == 0) "not on this machine" else "";
                if (!stale) w.host.permitAnswered(o.payload, allowed, reason);
                w.note("answer permit {d}: {}", .{ id, allowed });
                break :permit .{ @intFromBool(!allowed), reason };
            },
            .hook => hook: {
                if (stale) break :hook .{ 0, "[{\"decision\":\"block\",\"reason\":\"late\"}]" };
                const a = w.host.answer(r, o.payload, w.draining);
                totals.hooks += 1;
                w.note("answer hook {d}: {d} {s}", .{ id, a.status, a.bytes });
                break :hook .{ a.status, a.bytes };
            },
            // The sim names no hand.
            .select_hand => unreachable,
            .hold => .{ 0, "" },
            .wait => wait: {
                if (w.wait == id) w.wait = null;
                // A host whose timer table is full says so, and the run fails.
                if (!w.draining and r.uintLessThan(u8, 30) == 0) break :wait .{ 1, "no timer" };
                break :wait .{ 0, "" };
            },
            .store => store: {
                const record = w.written.orderedRemove(0);
                const failed = !w.draining and r.uintLessThan(u16, 300) == 0;
                if (failed) {
                    // A failed store leaves nothing durable, and the engine stops journaling.
                    w.gpa.free(record);
                    for (w.written.items) |rest| w.gpa.free(rest);
                    w.written.clearRetainingCapacity();
                    // From the end, so a removal moves only operations already checked.
                    var k = w.ops.items.len;
                    while (k > 0) {
                        k -= 1;
                        if (w.ops.items[k].header.kind == .store) w.gpa.free(
                            w.ops.orderedRemove(k).payload,
                        );
                    }
                    w.note("store {d} fails", .{id});
                    w.store_failed = true;
                    break :store .{ 1, "disk full" };
                }
                try w.durable.append(w.gpa, record);
                break :store .{ 0, "" };
            },
            .cancel, .close, .cell => unreachable,
        };
        e.complete(id, status, bytes) catch |err| switch (err) {
            error.UnknownOperation => {},
            else => w.fail(
                "complete of op {d} ({s}) failed: {t}",
                .{ id, @tagName(o.header.kind), err },
            ),
        };
        const again = switch (o.header.kind) {
            .tool, .permit, .hook, .hold, .wait, .fetch, .read => true,
            else => false,
        };
        // T4: a host may report an outcome twice, and the engine drops the second report,
        // whatever it says.
        if (again and r.uintLessThan(u8, 20) == 0) {
            w.note("duplicate answer to {s} {d}", .{ @tagName(o.header.kind), id });
            w.cover(.twice);
            e.complete(id, r.uintLessThan(u32, 2), "a duplicate report") catch |err| switch (err) {
                error.UnknownOperation => {},
                else => w.fail("a duplicate answer to op {d} failed: {t}", .{ id, err }),
            };
        }
    }

    /// The call id a tool payload starts with, `{"id":"..."`.
    fn callId(payload: []const u8) []const u8 {
        const head = "{\"id\":\"";
        std.debug.assert(std.mem.startsWith(u8, payload, head));
        return std.mem.sliceTo(payload[head.len..], '"');
    }

    /// A fault from the catalog that routes the fetch's body, tried from a seeded start so each
    /// fault is drawn about as often, or null when none routes it.
    fn fault(w: *World, payload: []const u8) ?*const exchange.Exchange {
        const split = std.mem.indexOf(u8, payload, "\n\n") orelse return null;
        const first = std.mem.sliceTo(payload[0..split], '\n');
        const space = std.mem.indexOfScalar(u8, first, ' ') orelse return null;
        const start = w.rand().uintLessThan(u64, w.faults.len);
        for (0..w.faults.len) |k| {
            const i = (start + k) % w.faults.len;
            const e = &w.faults[i];
            if (!std.mem.eql(
                u8,
                e.method,
                first[0..space],
            ) or !exchange.pathMatches(first[space + 1 ..], e.path)) continue;
            if (exchange.pick(
                w.faults[i..][0..1],
                w.used[i..][0..1],
                payload[split + 2 ..],
            )) |picked| return picked;
        }
        return null;
    }

    /// A provider's summary block, in the shape of `tests/fixtures/anthropic/compact.json`.
    const summary_block = "event: content_block_start\ndata: " ++
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"compaction\"," ++
        "\"content\":\"The sim talked.\",\"signature\":\"c2lnbmF0dXJl\"}}\n\n" ++
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":" ++
        "\"compaction\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":14}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";

    /// A seeded reply to a request: text, then up to three tool calls, in Anthropic's stream, or
    /// the provider's summary when the request asks for one.
    fn reply(w: *World, payload: []const u8) error{OutOfMemory}![]u8 {
        const r = w.rand();
        var out: std.Io.Writer.Allocating = .init(w.gpa);
        defer out.deinit();
        const o = &out.writer;
        const long = w.host.compacts and !w.draining and r.uintLessThan(u8, 8) == 0;
        const calls = if (w.draining) 0 else r.uintLessThan(u8, 4);
        // Usage near the window of 100,000 tokens makes a compaction due.
        // Near the threshold of 67,000 a notice or a steer decides, which a resume must repeat.
        const tokens: u32 = if (!w.host.compacts or w.draining) 40 else switch (r.uintLessThan(u8, 4)) {
            0 => 80_000,
            1 => 66_900 + r.uintLessThan(u32, 100),
            else => 40,
        };
        o.print(
            "event: message_start\ndata: " ++
                "{{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_sim\",\"type\":\"message" ++
                "\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\",\"content\":[],\"stop_r" ++
                "eason\":null,\"stop_sequence\":null,\"usage\":{{\"input_tokens\":{d},\"cache_crea" ++
                "tion_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":1}}}}}}\n\n",
            .{tokens},
        ) catch return error.OutOfMemory;
        const asked = std.mem.indexOf(u8, payload, "\"compaction\":{\"type\":\"summarize\"}") != null;
        if (asked and r.uintLessThan(u8, 4) != 0) {
            o.writeAll(summary_block) catch return error.OutOfMemory;
            return out.toOwnedSlice();
        }
        var index: u32 = 0;
        if (calls == 0 or r.boolean()) {
            o.print(
                "event: content_block_start\ndata: " ++
                    "{{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type" ++
                    "\":\"text\",\"text\":\"\"}}}}\n\n",
                .{index},
            ) catch return error.OutOfMemory;
            o.print(
                "event: content_block_delta\ndata: " ++
                    "{{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"tex" ++
                    "t_delta\",\"text\":\"h\\u00e9llo \"}}}}\n\n",
                .{index},
            ) catch return error.OutOfMemory;
            o.print(
                "event: content_block_delta\ndata: " ++
                    "{{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"tex" ++
                    "t_delta\",\"text\":\"w\\u00f6rld{s}\"}}}}\n\n",
                // A summary longer than what it replaces is discarded (C19).
                .{ index, if (long) &@as([6_000]u8, @splat('y')) else "" },
            ) catch return error.OutOfMemory;
            o.print(
                "event: content_block_stop\ndata: " ++
                    "{{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n",
                .{index},
            ) catch return error.OutOfMemory;
            index += 1;
        }
        if (!w.draining and r.uintLessThan(u8, 40) == 0) {
            o.writeAll(
                "event: error\ndata: " ++
                    "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"" ++
                    "Overloaded\"}}\n\n",
            ) catch return error.OutOfMemory;
            return out.toOwnedSlice();
        }
        for (0..calls) |_| {
            w.tool_ids += 1;
            const read = r.uintLessThan(u8, 3) == 0;
            const output = w.host.schema and r.uintLessThan(u8, 4) == 0;
            o.print(
                "event: content_block_start\ndata: " ++
                    "{{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type" ++
                    "\":\"tool_use\",\"id\":\"toolu_{d}\",\"name\":\"{s}\",\"input\":{{}}}}}}\n\n",
                .{ index, w.tool_ids, if (output) "StructuredOutput" else if (read) "Read" else "Bash" },
            ) catch return error.OutOfMemory;
            const input = if (output)
                (if (r.boolean()) "{\\\"n\\\": 1}" else "{\\\"n\\\": \\\"x\\\"}")
            else if (read) "{\\\"file_path\\\": \\\"/w/a.txt\\\"}" else "{\\\"command\\\": \\\"echo hi\\\"}";
            o.print(
                "event: content_block_delta\ndata: " ++
                    "{{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"inp" ++
                    "ut_json_delta\",\"partial_json\":\"{s}\"}}}}\n\n",
                .{ index, input },
            ) catch return error.OutOfMemory;
            o.print(
                "event: content_block_stop\ndata: " ++
                    "{{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n",
                .{index},
            ) catch return error.OutOfMemory;
            index += 1;
        }
        o.print(
            "event: message_delta\ndata: " ++
                "{{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\",\"stop_sequenc" ++
                "e\":null}},\"usage\":{{\"output_tokens\":12}}}}\n\nevent: message_stop\ndata: " ++
                "{{\"type\":\"message_stop\"}}\n\n",
            .{if (!w.draining and r.uintLessThan(u8, 40) == 0)
                (if (r.boolean()) "max_tokens" else "refusal")
            else if (calls > 0) "tool_use" else "end_turn"},
        ) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    fn command(w: *World) error{OutOfMemory}!void {
        const r = w.rand();
        const e = w.engine.?;
        var buf: [256]u8 = undefined;
        // A send can arrive while the engine waits for the last run's records before it yields.
        if (e.yield_asked and e.phase == .idle) return w.send();
        if (r.uintLessThan(u8, 3) == 0) return w.other();
        const roll = r.uintLessThan(u8, 10);
        const known = w.requests.items.len > 0;
        if (roll < 5 or !known) return w.send();
        const req = &w.requests.items[r.uintLessThan(u64, w.requests.items.len)];
        const cmd = switch (roll) {
            5 => std.fmt.bufPrint(
                &buf,
                "{{\"type\":\"send\",\"request_id\":\"{s}\",\"text\":\"{s}\"}}",
                .{ req.id, req.text },
            ),
            6 => std.fmt.bufPrint(
                &buf,
                "{{\"type\":\"send\",\"request_id\":\"{s}\",\"text\":\"other {s}\"}}",
                .{ req.id, req.id },
            ),
            7 => std.fmt.bufPrint(&buf, "{{\"type\":\"steer\",\"request_id\":\"{s}\"}}", .{req.id}),
            8 => std.fmt.bufPrint(
                &buf,
                "{{\"type\":\"cancel\",\"request_id\":\"{s}\"}}",
                .{req.id},
            ),
            else => std.fmt.bufPrint(&buf, "{{\"type\":\"cancel\"}}", .{}),
        } catch unreachable;
        w.note("command {s}", .{cmd});
        w.cover(switch (roll) {
            5, 6 => .send,
            7 => .steer,
            else => .cancel,
        });
        e.command(cmd) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => w.note("refused: {t}", .{err}),
        };
    }

    /// Sends a new prompt, which may ask to steer.
    fn send(w: *World) error{OutOfMemory}!void {
        const r = w.rand();
        const e = w.engine.?;
        var buf: [256]u8 = undefined;
        if (w.requests.items.len >= max_requests) return;
        const n = w.requests.items.len + 1;
        const id = try w.gpa.dupe(u8, std.fmt.bufPrint(&buf, "r{d}", .{n}) catch unreachable);
        errdefer w.gpa.free(id);
        const text = try w.gpa.dupe(
            u8,
            std.fmt.bufPrint(&buf, "prompt {d}", .{n}) catch unreachable,
        );
        errdefer w.gpa.free(text);
        try w.requests.append(w.gpa, .{ .id = id, .text = text });
        const steer = r.uintLessThan(u8, 4) == 0;
        w.note("send {s}{s}", .{ id, if (steer) " (steer)" else "" });
        w.cover(if (steer) .steer else .send);
        const cmd = std.fmt.bufPrint(
            &buf,
            "{{\"type\":\"send\",\"request_id\":\"{s}\",\"text\":\"{s}\",\"steer\":{}}}",
            .{ id, text, steer },
        ) catch unreachable;
        e.command(cmd) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A refused send never joined the session.
            else => {
                w.note("send refused: {t}", .{err});
                w.requests.items[w.requests.items.len - 1].lost = true;
            },
        };
    }

    /// A command besides a send, a steer, and a cancel.
    fn other(w: *World) error{OutOfMemory}!void {
        const r = w.rand();
        var buf: [256]u8 = undefined;
        const n = 1 + r.uintLessThan(u64, @max(1, w.requests.items.len));
        // A world without compactions checks that history only grows.
        const roll = r.uintLessThan(u8, 6);
        if (roll == 2 and !w.host.compacts) return;
        // An idle engine with every record stored yields at once, so most yields wait for a turn or
        // for the records of the last one.
        if (roll == 1 and w.engine.?.phase == .idle and w.written.items.len == 0 and
            r.uintLessThan(u8, 10) != 0) return;
        const act: Host.Act, const cmd = switch (roll) {
            0 => .{ .notice, "{\"type\":\"notice\",\"text\":\"a background command ended\"}" },
            1 => .{ .yield, "{\"type\":\"yield\"}" },
            2 => .{ .compact, "{\"type\":\"compact\",\"request_id\":\"c1\"}" },
            3 => .{ .@"switch", if (r.boolean())
                "{\"type\":\"switch\",\"model\":\"sim-model\"}"
            else
                "{\"type\":\"switch\",\"model\":\"claude-opus-5-5\"}" },
            // An edit keeps the prompt's text, since the sim's checks find a request by it.
            4 => .{ .edit, std.fmt.bufPrint(&buf, "{{\"type\":\"replace\",\"request_id\":\"r{d}\"," ++
                "\"edit_id\":\"e{d}\",\"text\":\"prompt {d}\"}}", .{ n, r.uintLessThan(u8, 3), n }) catch
                unreachable },
            else => .{ .move, std.fmt.bufPrint(&buf, "{{\"type\":\"move\",\"request_id\":\"r{d}\"," ++
                "\"before\":\"r{d}\"}}", .{ n, 1 + r.uintLessThan(u8, max_requests) }) catch
                unreachable },
        };
        w.note("command {s}", .{cmd});
        w.cover(act);
        w.engine.?.command(cmd) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => w.note("refused: {t}", .{err}),
        };
    }

    /// The engine yielded, with every record stored, so no request is lost.
    fn reopen(w: *World) error{ OutOfMemory, Refused }!void {
        const e = w.engine.?;
        w.note("yielded with {d} durable records", .{w.durable.items.len});
        w.list();
        if (e.poll() != 0) w.fail("a yielded engine waits for {d} operations", .{e.poll()});
        if (w.written.items.len != 0) w.fail("a yield left a record unstored (J11)", .{});
        totals.yields += 1;
        w.saveTrace();
        e.close();
        w.engine = null;
        w.closed += 1;
        w.wait = null;
        w.clearOps();
        try w.open(w.durable.items);
    }

    /// The process dies: operations in flight are lost, and a new engine resumes from what the
    /// store made durable, the acknowledged records and any prefix of the written ones.
    fn crash(w: *World) error{ OutOfMemory, Refused }!void {
        w.cover(.crash);
        w.crashes += 1;
        w.closed += 1;
        const r = w.rand();
        const synced = r.uintLessThan(u64, w.written.items.len + 1);
        for (w.written.items, 0..) |record, i| {
            if (i < synced) try w.durable.append(w.gpa, record) else w.gpa.free(record);
        }
        w.written.clearRetainingCapacity();
        w.note("crash {d}: {d} durable records", .{ w.crashes, w.durable.items.len });
        if (w.cancelHeld()) totals.held += 1;
        w.list();
        w.saveTrace();
        w.engine.?.close();
        w.engine = null;
        w.wait = null;
        w.store_failed = false;
        w.clearOps();
        // A request that had not ended may come back from its queued record or its turn, or
        // not: its records were not durable, or its turn's finished record became durable
        // before its end went out, which is J7's order. Either way it ends at most once.
        for (w.requests.items) |*req| {
            if (req.ends == 0) req.lost = true;
        }
        try w.open(w.durable.items);
    }

    /// Prints the durable records of a traced seed: type, step, kind, and payload size.
    fn list(w: *const World) void {
        if (!w.trace.all) return;
        for (w.durable.items) |d| std.debug.print(
            "    record {c}{d}{c} +{d}\n",
            .{
                "IRXFKCPV"[d[12]],
                std.mem.readInt(u32, d[8..12], .little),
                "mescn"[d[13]],
                d.len - 16,
            },
        );
    }

    /// J12: a durable cancelling record (type 5) with no finished record (type 3) after it.
    fn cancelHeld(w: *const World) bool {
        var held = false;
        for (w.durable.items) |d| {
            if (d[12] == 5) held = true;
            if (d[12] == 3) held = false;
        }
        return held;
    }

    /// J12: the last turn that finished (3) holds a cancelling record (5).
    fn cancelEnded(w: *const World) bool {
        var held = false;
        var ended = false;
        for (w.durable.items) |d| {
            if (d[12] == 5) held = true;
            if (d[12] != 3) continue;
            ended = held;
            held = false;
        }
        return ended;
    }

    /// A request record (4) must name a steer (0) or withdrawal (1), not just admission (2).
    fn names(records: []const []u8, id: []const u8) bool {
        for (records) |d| {
            if (d[12] != 4 or d[13] > 1 or d.len < 20) continue;
            const len = std.mem.readInt(u32, d[16..20], .little);
            if (len == id.len and d.len >= 20 + len and std.mem.eql(
                u8,
                d[20..][0..len],
                id,
            )) return true;
        }
        return false;
    }

    fn clearOps(w: *World) void {
        for (w.ops.items) |o| w.gpa.free(o.payload);
        w.ops.clearRetainingCapacity();
        w.late.clearRetainingCapacity();
        var it = w.streams.valueIterator();
        while (it.next()) |s| w.gpa.free(s.body);
        w.streams.clearRetainingCapacity();
    }

    fn drain(w: *World) error{ OutOfMemory, Refused }!void {
        w.draining = true;
        w.note("drain", .{});
        var n: u32 = 0;
        while (w.failure == null and try w.tick()) : (n += 1) if (n > 100_000) return w.fail(
            "the engine never settles",
            .{},
        );
        if (w.failure != null) return;
        const e = w.engine.?;
        if (e.poll() != 0) return w.fail(
            "the engine waits for {d} operations with none outstanding",
            .{e.poll()},
        );
        // A request lost to a crash may end or not, but a run that came back must.
        if (e.phase != .idle and e.broken == null and !e.yielded) return w.fail(
            "the engine settles in phase {t} with nothing left to answer",
            .{e.phase},
        );
        for (w.requests.items) |req| if (!req.lost and req.ends != 1) return w.fail(
            "request {s} ended {d} times",
            .{ req.id, req.ends },
        );
    }

    /// A trace build writes the engine's records to `<dir>/sim-<seed>-<crash>.ndjson`, one file
    /// per engine, for `tools/tracecheck.zig`.
    fn saveTrace(w: *World) void {
        const dir = Engine.trace_dir orelse return;
        const e = w.engine orelse return;
        std.debug.assert(dir.len > 0);
        std.debug.assert(e.trace_log.items.len <= e.trace_log.capacity);
        var buffer: [128]u8 = undefined;
        const path = std.fmt.bufPrint(
            &buffer,
            "{s}/sim-{d}-{d}.ndjson",
            .{ dir, w.seed, w.closed },
        ) catch return;
        const io = std.Io.Threaded.global_single_threaded.io();
        const cwd = std.Io.Dir.cwd();
        cwd.writeFile(io, .{ .sub_path = path, .data = e.trace_log.items }) catch return;
    }

    fn deinit(w: *World) void {
        w.saveTrace();
        if (w.engine) |e| e.close();
        w.clearOps();
        w.ops.deinit(w.gpa);
        w.late.deinit(w.gpa);
        w.streams.deinit(w.gpa);
        for (w.durable.items) |d| w.gpa.free(d);
        w.durable.deinit(w.gpa);
        for (w.written.items) |d| w.gpa.free(d);
        w.written.deinit(w.gpa);
        for (w.requests.items) |req| {
            w.gpa.free(req.id);
            w.gpa.free(req.text);
        }
        w.requests.deinit(w.gpa);
        var keys = w.dispatched.keyIterator();
        while (keys.next()) |k| w.gpa.free(k.*);
        w.dispatched.deinit(w.gpa);
    }
};

/// The last actions of a run, printed with a failure.
const Trace = struct {
    lines: [64][250]u8 = undefined,
    lens: [64]u8 = @splat(0),
    next: u32 = 0,
    all: bool = false,

    fn add(t: *Trace, comptime fmt: []const u8, args: anytype) void {
        const slot = &t.lines[t.next % t.lines.len];
        var w: std.Io.Writer = .fixed(slot);
        w.print(fmt, args) catch {};
        comptime std.debug.assert(@sizeOf(@TypeOf(slot.*)) <= std.math.maxInt(u8));
        t.lens[t.next % t.lines.len] = @intCast(w.end);
        t.next += 1;
        if (t.all) std.debug.print("{s}\n", .{slot[0..w.end]});
    }

    fn dump(t: *const Trace) void {
        const start = t.next -| t.lines.len;
        for (start..t.next) |i| std.debug.print(
            "  {s}\n",
            .{t.lines[i % t.lines.len][0..t.lens[i % t.lines.len]]},
        );
    }
};

/// What every seed of a run did, printed at the end so a change that stops reaching a path shows.
var totals: struct {
    tools: u64 = 0,
    crashes: u64 = 0,
    fetches: u64 = 0,
    ends: u64 = 0,
    faults: u64 = 0,
    timeouts: u64 = 0,
    held: u64 = 0,
    hung: u64 = 0,
    cancelled_hung: u64 = 0,
    hooks: u64 = 0,
    yields: u64 = 0,
    coverage: Host.Coverage = .{},
} = .{};

fn runSeed(faults: []const exchange.Exchange, seed: u64, trace: bool, quiet: bool) ?[]const u8 {
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    var used: [64]bool = @splat(false);
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var w: World = .{
        .host = undefined,
        .gpa = safe.allocator(),
        .rng = .init(seed),
        .seed = seed,
        .faults = faults,
        .used = used[0..faults.len],
    };
    w.trace.all = trace;
    w.host = .init(arena.allocator(), w.rand());
    var settings: [1024]u8 = undefined;
    w.note("seed {d}: {s}", .{ seed, w.host.settings(&settings) });
    run: {
        w.open(&.{}) catch break :run;
        var n: u32 = 0;
        while (w.failure == null and n < max_actions) : (n += 1) {
            _ = w.tick() catch break :run;
            // Nothing happens in a session whose requests all ended.
            const spent = w.requests.items.len == max_requests and w.engine.?.phase == .idle;
            if (spent and w.rand().uintLessThan(u8, 30) == 0) break;
        }
        if (w.failure == null) w.drain() catch break :run;
    }
    if (w.failure == null and w.engine == null) w.fail("out of memory", .{});
    const failure = if (w.failure) |f| (std.heap.page_allocator.dupe(
        u8,
        f,
    ) catch "out of memory") else null;
    if (failure != null and !quiet) w.trace.dump();
    totals.tools += w.dispatched.count();
    totals.crashes += w.crashes;
    for (w.requests.items) |req| totals.ends += req.ends;
    w.deinit();
    if (safe.deinit() != 0 and failure == null) return "leaked memory";
    return failure;
}

/// Seeds that reach an order of events few others do, as a turn that fails in the last batch it
/// replays. Each failed on a bug of the engine or is the first that a planted bug of
/// `engine.mutations.json` fails, so a run from seed 0 adds them. When `mutate` misses a bug after
/// an edit here, find its seed again.
const rare = [_]u64{
    342, 1290, 94029642, 104039503, 8112, 224721, 322575, 162001323, 162020395, 265002160,
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const seeds = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 500;
    const flag = if (args.len > 3) args[3] else "";
    const survey = std.mem.eql(u8, flag, "--survey");
    var at: u32 = 0;
    const faults = exchange.load(
        init.arena.allocator(),
        @embedFile("engine.faults.json"),
        &at,
    ) catch |err| {
        std.debug.print("engine sim: bindings/zig/sim/engine.faults.json exchange {d}: {t}\n", .{ at, err });
        std.process.exit(1);
    };
    std.debug.assert(faults.len > 0);
    std.debug.assert(faults.len <= 64);
    var failures: u64 = 0;
    const more: u64 = if (first == 0) rare.len else 0;
    for (0..seeds + more) |i| {
        const seed = if (i < seeds) first + i else rare[i - seeds];
        if (runSeed(faults, seed, std.mem.eql(u8, flag, "--trace"), survey)) |failure| {
            failures += 1;
            std.debug.print(
                "engine sim: seed {d} failed: {s}\n  replay: zig build sim -Dsim=engine " ++
                    "-Dseed={d}\n",
                .{ seed, failure, seed },
            );
            if (!survey) std.process.exit(1);
        }
    }
    std.debug.print(
        "engine sim: {d} seeds from {d}, {d} failures ({d} model requests, {d} tool calls, {d} " ++
            "request ends, {d} crashes, {d} faults from engine.faults.json, {d} of them " ++
            "timeouts, {d} resumes with a stored cancel, {d} hung operations, {d} ended by " ++
            "cancel, {d} hook answers, {d} yields)\n",
        .{
            seeds,
            first,
            failures,
            totals.fetches,
            totals.tools,
            totals.ends,
            totals.crashes,
            totals.faults,
            totals.timeouts,
            totals.held,
            totals.hung,
            totals.cancelled_hung,
            totals.hooks,
            totals.yields,
        },
    );
    if (std.mem.eql(u8, flag, "--coverage")) totals.coverage.print();
    // Fewer seeds may miss a rare pair without a fault in the sim.
    if (first == 0 and seeds >= 1000) if (totals.coverage.missing()) |m| {
        std.debug.print("engine sim: no seed reached {s} while {s}\n", .{ m[1], m[0] });
        std.process.exit(1);
    };
    if (failures != 0) std.process.exit(1);
}
