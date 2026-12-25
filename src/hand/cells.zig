//! A hand's Code Mode cells: the `Execute` and `Wait` requests a brain sends for its `exec` and
//! `wait` calls, run on the cell loop (`src/cells`) beside the hand's tools, so a cell's nested
//! calls run here without a round trip to the brain. Each session the brain names has its own
//! loop, which holds the session's cells and stored values. The hosts (`zeptos hand` and the Node hand
//! server through `zeptos-hand-server.wasm`) carry out the operations the loop sends: a `cell`
//! operation goes to the cell runtime (a Zembed sandbox in either), a nested call runs on
//! the workspace as a `Call` does, a `wait` is a timer answered with the host's monotonic clock in
//! milliseconds, and a `cancel` stops the operation it names. The host answers each through
//! `Server.cellAnswer`.
//!
//! The protocol is zeptos's own. A request is `{"Execute":{...}}` for `exec` and
//! `{"Wait":{...}}` for `wait`, each with `input`, the call's input as the engine writes it,
//! `context`, the `RemoteContext` a `Call` carries, and `harness`, `codex` or `claude`, which picks
//! the loop's texts and yields. The reply is `{"Ok":{"output":R,"success":B}}`, with `R` the call's
//! result as a JSON string or array, the bytes the loop beside a brain writes, and `B` whether the
//! loop marks it ok. Like a `Call`, a resumable request keeps its reply until the brain acks it.
//!
//! Rules:
//! - An `exec` or `wait` starts once the host stamps it with its clock (a 0 ms `wait`), as the
//!   engine stamps one.
//! - A `Wait` for a session with no loop answers that the hand restarted or reconnected, since a
//!   loop lives only on the connection that made it.
//! - `CancelTurn` for the turn of the session's cells, and `Cancel`, end the session's cells (C7),
//!   and each open request ends with `CALL_CANCELLED`. `CancelCall` naming an open request's call
//!   ends that request with `CALL_CANCELLED`, and its cell runs on: the observer takes the running
//!   status at once, which is dropped, so a later `wait` can observe the cell.
//! - A nested call takes the session's tool selection: a tool left out fails as a `Call` does.
//! - A request's `host_tools` names the brain's host tools. A nested call to one goes to the
//!   brain as a `callback` frame (`core.remote.writeCallback`), outside the tool selection, with
//!   the call id the brain's engine gives the same call beside it. The brain's `callback_result`
//!   answers it with the tool's text, and a cell that ends first sends a `callback_cancel`.
//! - A dropped connection ends every cell (`disconnected`), so no cell runs without a brain.
//!
//! Bounds: 64 sessions with a loop, where a new one replaces the oldest without live cells or is
//! refused, and 64 open requests per session. Allocates per call from the server's `gpa`.
const std = @import("std");
const core = @import("core");
const cells = @import("cells");
const json = core.json;
const assert = std.debug.assert;

/// Sessions with a loop.
const max_sessions = 64;
/// Open `Execute` and `Wait` requests per session.
const max_requests = 64;

/// An operation the host carries out, with its strings in the arena of the call that returned it.
pub const Op = struct {
    id: u64,
    kind: cells.Kind,
    /// For `cancel`: the operation to stop.
    stream: u64 = 0,
    /// For `cell`: the request for the cell runtime. For `wait`: the milliseconds.
    payload: []const u8 = "",
    /// For `tool`: the nested call, which the host runs as it runs a `Call`.
    session: []const u8 = "",
    turn: []const u8 = "",
    call_id: []const u8 = "",
    name: []const u8 = "",
    input: []const u8 = "{}",
    budget: u64 = std.math.maxInt(u64),
    model: []const u8 = "",
};

/// What a request or an answer asks of the host: replies to send, which the server writes, the
/// `callback` and `callback_cancel` frames for the brain, then operations to carry out.
pub const Step = struct {
    replies: []const Reply = &.{},
    frames: []const []const u8 = &.{},
    ops: []const Op = &.{},
};

/// One request a session's loop answers.
const Request = struct {
    /// The loop's call index.
    index: u16,
    id: u64,
    flags: core.hands.Flags,
    /// The stamp `wait`, and 0 once the call started.
    stamp: u64,
    name: []u8,
    /// The call's id as the brain named it, and as the loop names its cell.
    brain_id: []u8,
    call_id: []u8,
    input: []u8,
    /// A `CancelCall` answered it, so its result is dropped.
    cancelled: bool = false,
};

/// The server's tool selections.
pub const Selections = std.StringArrayHashMapUnmanaged(?[]u8);

const Session = struct {
    key: []u8,
    /// Numbers the session's cells for the cell runtime, which one process holds for every
    /// session.
    serial: u64,
    loop: cells.Loop,
    requests: std.ArrayList(Request) = .empty,
    next_index: u16 = 0,
    /// The facts the latest request named, which nested calls carry.
    turn: []u8 = &.{},
    budget: u64 = std.math.maxInt(u64),
    model: []u8 = &.{},
    /// The brain's host tools the latest request named, which the session's cells call through
    /// `callback` frames.
    host_tools: []const []const u8 = &.{},

    fn live(s: *const Session) bool {
        assert(s.requests.items.len <= max_requests);
        for (s.loop.state.slots) |slot| if (slot.id != 0) return true;
        return s.requests.items.len > 0;
    }
};

/// The request one reply answers, which the server writes and keeps.
pub const Reply = struct {
    id: u64,
    /// The session the request named, by which the server keeps the reply.
    session: []const u8,
    flags: core.hands.Flags,
    result: union(enum) { ok: []const u8, cancelled },
};

pub const Cells = struct {
    gpa: std.mem.Allocator,
    sessions: std.ArrayList(*Session) = .empty,
    next_op: u64 = 1,
    next_serial: u64 = 1,
    /// What the running step makes, in its arena.
    arena: std.mem.Allocator = undefined,
    ops: std.ArrayList(Op) = .empty,
    replies: std.ArrayList(Reply) = .empty,
    frames: std.ArrayList([]const u8) = .empty,
    /// The operations of nested calls sent to the brain as `callback` frames and not yet
    /// answered, each numbered by its operation.
    callbacks: std.ArrayList(u64) = .empty,
    /// Nested calls answered without running, carried out after the loop returns, since the loop
    /// takes no answer while it sends.
    refused: std.ArrayList(struct { op: u64, text: []const u8 }) = .empty,
    /// The session whose loop runs, for its sink.
    current: ?*Session = null,
    /// The server's tool selections by session, each newline-joined or null for every tool,
    /// for the running step.
    selections: *const Selections = undefined,

    pub fn deinit(self: *Cells) void {
        for (self.sessions.items) |s| self.free(s);
        self.sessions.deinit(self.gpa);
        self.callbacks.deinit(self.gpa);
        self.* = undefined;
    }

    /// Starts `exec` (`wait` false) or `wait` request `id`: the host stamps it first.
    pub fn request(
        self: *Cells,
        arena: std.mem.Allocator,
        selections: *const Selections,
        id: u64,
        flags: core.hands.Flags,
        operation: []const u8,
        wait: bool,
    ) error{OutOfMemory}!union(enum) { step: Step, refused: []const u8 } {
        assert(self.current == null);
        assert(self.sessions.items.len <= max_sessions);
        const Context = struct {
            call_id: json.String,
            session_id: json.String,
            turn_id: ?json.String = null,
            output_token_budget: ?json.Uint(u64) = null,
            model: ?json.String = null,
        };
        const Body = struct { input: json.Raw = .{}, context: Context, harness: ?json.String =
            null,
            host_tools: []const json.String = &.{} };
        const Parsed = struct { Execute: ?Body = null, Wait: ?Body = null };
        const parsed = json.parse(Parsed, arena, operation) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{
                .refused = "the hand could not read this operation; it was not dispatched",
            },
        };
        const body = (if (wait) parsed.Wait else parsed.Execute) orelse return .{
            .refused = "the hand could not read this operation; it was not dispatched",
        };
        const claude = if (body.harness) |h| std.mem.eql(u8, h.value, "claude") else false;
        const key = body.context.session_id.value;
        const session = self.find(key) orelse found: {
            if (wait) return .{
                .refused = "this hand has no cells for the session: it restarted or reconnected " ++
                    "since the cell started, so the cell's outcome is unknown",
            };
            break :found try self.open(
                key,
            ) orelse return .{
                .refused = "this hand runs cells for 64 sessions already; end a session's cells " ++
                    "first. Nothing ran.",
            };
        };
        if (session.requests.items.len >= max_requests) return .{
            .refused = "this session has 64 exec and wait calls open on the hand; nothing ran",
        };
        session.loop.claude = claude;
        try self.replace(&session.turn, if (body.context.turn_id) |t| t.value else "");
        try self.replace(&session.model, if (body.context.model) |m| m.value else "");
        session.budget = if (body.context.output_token_budget) |b| b.value else std.math.maxInt(
            u64,
        );
        try self.setHostTools(session, body.host_tools);
        self.begin(arena, selections);
        const name = try self.gpa.dupe(u8, if (wait) "wait" else "exec");
        errdefer self.gpa.free(name);
        const brain_id = try self.gpa.dupe(u8, body.context.call_id.value);
        errdefer self.gpa.free(brain_id);
        // The runtime holds the cells of every session, so a cell's id names its session.
        const call_id = try self.gpa.print(
            "{d}/{s}",
            .{ session.serial, body.context.call_id.value },
        );
        errdefer self.gpa.free(call_id);
        const input = try self.gpa.dupe(
            u8,
            if (body.input.bytes.len > 0) body.input.bytes else "{}",
        );
        errdefer self.gpa.free(input);
        try session.requests.ensureUnusedCapacity(self.gpa, 1);
        const stamp = self.send(.wait, 0, "0");
        session.requests.appendAssumeCapacity(
            .{
                .index = session.next_index,
                .id = id,
                .flags = flags,
                .stamp = stamp,
                .name = name,
                .brain_id = brain_id,
                .call_id = call_id,
                .input = input,
            },
        );
        session.next_index = nextIndex(session);
        assert(session.requests.items.len <= max_requests);
        return .{ .step = try self.finish() };
    }

    /// The brain answered the `callback` frame of operation `op` with the host tool's text, failed
    /// or not. An operation no callback waits on, such as one whose cell ended, takes nothing.
    pub fn callbackAnswer(
        self: *Cells,
        arena: std.mem.Allocator,
        selections: *const Selections,
        op: u64,
        failed: bool,
        text: []const u8,
    ) error{OutOfMemory}!Step {
        self.begin(arena, selections);
        const at = std.mem.indexOfScalar(u64, self.callbacks.items, op) orelse return self.finish();
        _ = self.callbacks.swapRemove(at);
        // Each operation id is sent once, so no other callback waits on it.
        assert(std.mem.indexOfScalar(u64, self.callbacks.items, op) == null);
        try self.route(op, @intFromBool(failed), text);
        return self.finish();
    }

    /// Operation `op` ended with `status` and `bytes`.
    pub fn answer(
        self: *Cells,
        arena: std.mem.Allocator,
        selections: *const Selections,
        op: u64,
        status: u32,
        bytes: []const u8,
    ) error{OutOfMemory}!Step {
        self.begin(arena, selections);
        try self.route(op, status, bytes);
        assert(self.current == null);
        return self.finish();
    }

    /// Ends the cells of session `key`, or only those of `turn` when it names the turn of the
    /// session's latest request, and every open request of the session. Returns the requests
    /// that end, each answered `CALL_CANCELLED`, with the operations to stop.
    pub fn cancel(
        self: *Cells,
        arena: std.mem.Allocator,
        selections: *const Selections,
        key: []const u8,
        turn: ?[]const u8,
        call_id: ?[]const u8,
    ) error{OutOfMemory}!Step {
        self.begin(arena, selections);
        const session = self.find(key) orelse return self.finish();
        assert(session.requests.items.len <= max_requests);
        if (call_id) |cid| {
            for (session.requests.items, 0..) |*r, i| {
                if (r.cancelled or !std.mem.eql(u8, r.brain_id, cid)) continue;
                try self.replies.append(arena, .{
                    .id = r.id,
                    .session = session.key,
                    .flags = r.flags,
                    .result = .cancelled,
                });
                // A request still waiting for its stamp starts nothing. One that started keeps
                // its place until the loop answers it, and that answer is dropped.
                if (r.stamp == 0) {
                    r.cancelled = true;
                    // The observer it holds lets go, so a later `wait` can take the cell.
                    self.current = session;
                    defer self.current = null;
                    try session.loop.release(r.index);
                } else {
                    try self.ops.append(
                        arena,
                        .{ .id = self.nextOp(), .kind = .cancel, .stream = r.stamp },
                    );
                    self.freeRequest(session.requests.orderedRemove(i));
                }
                break;
            }
            return self.finish();
        }
        if (turn) |t| if (!std.mem.eql(u8, t, session.turn)) return self.finish();
        try self.end(session);
        assert(session.requests.items.len == 0);
        return self.finish();
    }

    /// The connection ended: every cell ends, with its operations stopped.
    pub fn disconnected(
        self: *Cells,
        arena: std.mem.Allocator,
        selections: *const Selections,
    ) error{OutOfMemory}!Step {
        self.begin(arena, selections);
        for (self.sessions.items) |s| try self.end(s);
        const step = try self.finish();
        for (self.sessions.items) |s| self.free(s);
        self.sessions.clearRetainingCapacity();
        assert(self.current == null);
        assert(self.sessions.items.len == 0);
        return step;
    }

    fn end(self: *Cells, session: *Session) error{OutOfMemory}!void {
        assert(self.current == null);
        assert(session.requests.items.len <= max_requests);
        self.current = session;
        defer self.current = null;
        session.loop.end();
        for (session.requests.items) |r| {
            if (!r.cancelled) try self.replies.append(self.arena, .{
                .id = r.id,
                .session = session.key,
                .flags = r.flags,
                .result = .cancelled,
            });
            if (r.stamp != 0) try self.ops.append(
                self.arena,
                .{ .id = self.nextOp(), .kind = .cancel, .stream = r.stamp },
            );
            self.freeRequest(r);
        }
        session.requests.clearRetainingCapacity();
    }

    fn begin(self: *Cells, arena: std.mem.Allocator, selections: *const Selections) void {
        // A step never starts inside another: the loop's sink runs only within one.
        assert(self.current == null);
        assert(self.sessions.items.len <= max_sessions);
        self.arena = arena;
        self.selections = selections;
        self.ops = .empty;
        self.replies = .empty;
        self.frames = .empty;
        self.refused = .empty;
    }

    /// Answers the refused nested calls, which may refuse more, then returns the step.
    fn finish(self: *Cells) error{OutOfMemory}!Step {
        while (self.refused.items.len > 0) {
            const r = self.refused.orderedRemove(0);
            try self.route(r.op, 1, r.text);
        }
        assert(self.current == null);
        assert(self.refused.items.len == 0);
        return .{
            .ops = self.ops.items,
            .replies = self.replies.items,
            .frames = self.frames.items,
        };
    }

    fn route(self: *Cells, op: u64, status: u32, bytes: []const u8) error{OutOfMemory}!void {
        assert(self.current == null);
        for (self.sessions.items) |session| {
            for (session.requests.items) |*r| if (r.stamp == op) {
                r.stamp = 0;
                // The loop may answer the request before it returns, which frees its strings.
                const index = r.index;
                const name = try self.arena.dupe(u8, r.name);
                const call_id = try self.arena.dupe(u8, r.call_id);
                const input = try self.arena.dupe(u8, r.input);
                self.current = session;
                defer self.current = null;
                return session.loop.call(index, name, call_id, input, cells.clock(bytes));
            };
            self.current = session;
            defer self.current = null;
            if (try session.loop.answer(op, status, bytes)) return;
        }
    }

    fn nextOp(self: *Cells) u64 {
        assert(self.next_op != 0);
        defer self.next_op += 1;
        return self.next_op;
    }

    fn send(self: *Cells, kind: cells.Kind, stream: u64, payload: []const u8) u64 {
        // A nested call carries its session, which only `sinkSend` knows.
        assert(kind != .tool);
        if (kind != .cancel) assert(stream == 0);
        const id = self.nextOp();
        self.push(
            .{ .id = id, .kind = kind, .stream = stream, .payload = payload },
        ) catch self.lost(id);
        return id;
    }

    /// Records `o` for the host, its payload copied to the step's arena.
    fn push(self: *Cells, o: Op) error{OutOfMemory}!void {
        assert(o.id != 0);
        assert(o.id < self.next_op);
        var copy = o;
        copy.payload = try self.arena.dupe(u8, o.payload);
        try self.ops.append(self.arena, copy);
    }

    fn sinkSend(ctx: *anyopaque, kind: cells.Kind, stream: u64, payload: []const u8) u64 {
        const self: *Cells = @ptrCast(@alignCast(ctx));
        const session = self.current.?;
        // The loop names the operation a `cancel` stops, and 0 for every other kind.
        if (kind != .cancel) assert(stream == 0);
        const id = self.nextOp();
        // A nested call the brain runs stops there with a `callback_cancel`.
        if (kind == .cancel) if (std.mem.indexOfScalar(u64, self.callbacks.items, stream)) |at| {
            _ = self.callbacks.swapRemove(at);
            self.frame(stream, null) catch {};
            return id;
        };
        if (kind != .tool) {
            self.push(
                .{ .id = id, .kind = kind, .stream = stream, .payload = payload },
            ) catch self.lost(id);
            return id;
        }
        // A nested call: `{"id","name","input"}`, which the host runs as a `Call`.
        // The payload lives in the loop's buffer, so the parse reads a copy that outlives it.
        const Nested = struct { id: json.String, name: json.String, input: json.Raw = .{} };
        const copy = self.arena.dupe(u8, payload) catch return self.lostId(id);
        const nested = json.parse(Nested, self.arena, copy) catch {
            self.refused.append(
                self.arena,
                .{
                    .op = id,
                    .text = "the hand could not read this nested call; it was not dispatched",
                },
            ) catch self.lost(id);
            return id;
        };
        // The loop names a host tool as the brain declared it, and the brain runs it under the id
        // its own engine gives the call beside it, without the session's serial.
        for (session.host_tools) |host| if (std.mem.eql(u8, host, nested.name.value)) {
            const serial = self.arena.print("{d}/", .{session.serial}) catch return self.lostId(id);
            const call_id = if (std.mem.startsWith(
                u8,
                nested.id.value,
                serial,
            )) nested.id.value[serial.len..] else nested.id.value;
            self.callbacks.ensureUnusedCapacity(self.gpa, 1) catch return self.lostId(id);
            self.frame(
                id,
                .{
                    .name = host,
                    .input = if (nested.input.bytes.len > 0) nested.input.bytes else "{}",
                    .call_id = call_id,
                },
            ) catch return self.lostId(id);
            self.callbacks.appendAssumeCapacity(id);
            return id;
        };
        if (self.selections.get(
            session.key,
        )) |selected| if (selected) |names| if (!permits(names, nested.name.value)) {
            const text = self.arena.print(
                "hand tool `{s}` is not permitted for this session",
                .{nested.name.value},
            ) catch "hand tool is not permitted for this session";
            self.refused.append(self.arena, .{ .op = id, .text = text }) catch self.lost(id);
            return id;
        };
        self.ops.append(self.arena, .{
            .id = id,
            .kind = .tool,
            .session = self.arena.dupe(u8, session.key) catch return self.lostId(id),
            .turn = self.arena.dupe(u8, session.turn) catch return self.lostId(id),
            .call_id = nested.id.value,
            .name = nested.name.value,
            .input = if (nested.input.bytes.len > 0) nested.input.bytes else "{}",
            .budget = session.budget,
            .model = self.arena.dupe(u8, session.model) catch return self.lostId(id),
        }) catch self.lost(id);
        return id;
    }

    /// Records the `callback` frame of operation `op` for `call`, or its `callback_cancel` for
    /// null.
    fn frame(
        self: *Cells,
        op: u64,
        call: ?struct { name: []const u8, input: []const u8, call_id: []const u8 },
    ) error{OutOfMemory}!void {
        assert(op != 0);
        assert(op < self.next_op);
        const size = if (call) |c| c.name.len * 6 + c.input.len + c.call_id.len * 6 + 128 else 64;
        var out: json.Out = .init(try self.arena.alloc(u8, size));
        if (call) |c| core.remote.writeCallback(
            &out,
            op,
            c.name,
            c.input,
            c.call_id,
        ) catch unreachable else core.remote.writeCallbackCancel(&out, op) catch unreachable;
        try self.frames.append(self.arena, out.written());
    }

    /// An operation the step had no memory to record: it ends as a failed one, so its cell does
    /// not wait on it.
    fn lost(self: *Cells, id: u64) void {
        assert(id != 0);
        assert(id < self.next_op);
        self.refused.append(
            self.arena,
            .{
                .op = id,
                .text = "the hand ran out of memory for this call; it was not dispatched",
            },
        ) catch {};
    }

    fn lostId(self: *Cells, id: u64) u64 {
        self.lost(id);
        return id;
    }

    fn sinkResult(ctx: *anyopaque, index: u16, ok: bool, out: []const u8) void {
        const self: *Cells = @ptrCast(@alignCast(ctx));
        const session = self.current.?;
        assert(index != core.cells.no_call);
        for (session.requests.items, 0..) |r, i| if (r.index == index) {
            const removed = session.requests.orderedRemove(i);
            defer self.freeRequest(removed);
            if (removed.cancelled) return;
            const text = std.mem.concat(
                self.arena,
                u8,
                &.{ "{\"output\":", out, if (ok) ",\"success\":true}" else ",\"success\":false}" },
            ) catch return;
            self.replies.append(
                self.arena,
                .{
                    .id = removed.id,
                    .session = session.key,
                    .flags = removed.flags,
                    .result = .{ .ok = text },
                },
            ) catch {};
            return;
        };
    }

    fn find(self: *Cells, key: []const u8) ?*Session {
        assert(self.sessions.items.len <= max_sessions);
        for (self.sessions.items) |s| if (std.mem.eql(u8, s.key, key)) return s;
        return null;
    }

    /// A new session's loop, replacing the oldest without live cells when all are taken. Null
    /// when every session has live cells.
    fn open(self: *Cells, key: []const u8) error{OutOfMemory}!?*Session {
        assert(self.find(key) == null);
        if (self.sessions.items.len >= max_sessions) {
            const idle = for (self.sessions.items, 0..) |s, i| {
                if (!s.live()) break i;
            } else return null;
            self.free(self.sessions.orderedRemove(idle));
        }
        try self.sessions.ensureUnusedCapacity(self.gpa, 1);
        const session = try self.gpa.create(Session);
        errdefer self.gpa.destroy(session);
        const owned = try self.gpa.dupe(u8, key);
        session.* = .{
            .key = owned,
            .serial = self.next_serial,
            .loop = .{
                .gpa = self.gpa,
                .serial = self.next_serial,
                .sink = .{ .ctx = self, .send = sinkSend, .result = sinkResult },
            },
        };
        self.next_serial += 1;
        self.sessions.appendAssumeCapacity(session);
        assert(self.sessions.items.len <= max_sessions);
        return session;
    }

    fn free(self: *Cells, session: *Session) void {
        for (session.requests.items) |r| self.freeRequest(r);
        session.requests.deinit(self.gpa);
        session.loop.deinit();
        self.gpa.free(session.key);
        self.gpa.free(session.turn);
        self.gpa.free(session.model);
        self.freeHostTools(session);
        self.gpa.destroy(session);
    }

    fn freeRequest(self: *Cells, r: Request) void {
        self.gpa.free(r.name);
        self.gpa.free(r.brain_id);
        self.gpa.free(r.call_id);
        self.gpa.free(r.input);
    }

    /// Keeps `names` as the session's host tools, which its loop resolves names against.
    fn setHostTools(
        self: *Cells,
        session: *Session,
        names: []const json.String,
    ) error{OutOfMemory}!void {
        const owned = try self.gpa.alloc([]const u8, names.len);
        // Names not copied yet stay empty, which `free` takes as it takes a copy.
        @memset(owned, &.{});
        errdefer {
            for (owned) |n| self.gpa.free(n);
            self.gpa.free(owned);
        }
        for (names, owned) |n, *o| o.* = try self.gpa.dupe(u8, n.value);
        assert(owned.len == names.len);
        self.freeHostTools(session);
        session.host_tools = owned;
        session.loop.host_names = owned;
    }

    fn freeHostTools(self: *Cells, session: *Session) void {
        for (session.host_tools) |n| self.gpa.free(n);
        self.gpa.free(session.host_tools);
        session.host_tools = &.{};
    }

    fn replace(self: *Cells, field: *[]u8, value: []const u8) error{OutOfMemory}!void {
        if (std.mem.eql(u8, field.*, value)) return;
        const copy = try self.gpa.dupe(u8, value);
        self.gpa.free(field.*);
        field.* = copy;
        assert(field.len == value.len);
    }
};

/// The next free call index of `session`. `core.cells.no_call` marks no call, so it is skipped.
fn nextIndex(session: *const Session) u16 {
    // At most `max_requests` indexes are taken, so a free one exists among the 2^16.
    assert(session.requests.items.len <= max_requests);
    var i = session.next_index;
    while (true) {
        i +%= 1;
        if (i == core.cells.no_call) continue;
        const taken = for (session.requests.items) |r| {
            if (r.index == i) break true;
        } else false;
        if (!taken) {
            assert(i != core.cells.no_call);
            return i;
        }
    }
}

/// Whether a newline-joined selection names `name`.
fn permits(names: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, names, '\n');
    while (it.next()) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}
