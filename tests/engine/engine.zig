//! The engine's tests from `src/engine.zig` at 1ae7751b: sessions through `command`, `complete` and `poll`, whose operations and
//! events a recording host answers and keeps. They run on the Zig engine, and on Blood's over `bindings/zig/engine.zig`, which a
//! library of `tests/engine/library.sh` serves. `Engine` here has the fields that the tests read under the names they have in Zig.
//!
//! Three of the Zig tests live elsewhere, since each looks inside one engine: what a streamed token allocates, for Messages and for
//! Responses, in `src/engine/stream_tests.blood`, and the text of a transcript in `src/reply/transcript_tests.blood`.
const std = @import("std");
const core = @import("core");
const engine_mod = @import("engine");
const attachments = core.attachments;
const journal = core.journal;
const json = core.json;
const turn = core.turn;
const testing = std.testing;

const Error = engine_mod.Error;
const Harness = engine_mod.Harness;
const OpHeader = engine_mod.OpHeader;
const OpKind = engine_mod.OpKind;
const Phase = @FieldType(engine_mod.Engine, "phase");
const Sink = engine_mod.Sink;
const cell_flag = engine_mod.cell_flag;
const nested_flag = engine_mod.nested_flag;

/// What a call that a cancel or a crash cut off reports to the model.
const interrupted_text = "This tool call was interrupted, so its outcome is unknown. Check " ++
    "what it did before you run it again.";
/// The type bytes of the records that the journal core does not read.
const request_record: u8 = 4;
const checkpoint_record: u8 = 6;

/// The record in an entry's first 16 bytes, or null for bytes the engine never writes.
fn decodeRecord(bytes: *const [16]u8) ?journal.Record {
    return .{
        .input = std.mem.readInt(u64, bytes[0..8], .little),
        .step = std.mem.readInt(u32, bytes[8..12], .little),
        .type = std.enums.fromInt(journal.Type, bytes[12]) orelse return null,
        .kind = std.enums.fromInt(journal.Kind, bytes[13]) orelse return null,
        .offset = std.mem.readInt(u16, bytes[14..16], .little),
    };
}

/// Whether the Zig engine serves the module, whose fields this file reads. The library's engine shows them through
/// `tests/engine/internals.blood`.
const in_zig = @hasField(engine_mod.Engine, "history");

extern fn zeptos_internals(engine: *const anyopaque, at: *[*]const u8, len: *usize) ?*anyopaque;
extern fn zeptos_internals_free(result: ?*anyopaque) void;
extern fn zeptos_open_refusal(queue: u32, model_calls: u32) i32;

/// An engine, and where it stands after the last call.
const Engine = struct {
    inner: *engine_mod.Engine,
    /// Holds what the library showed, until `close`.
    arena: std.heap.ArenaAllocator,
    limits: engine_mod.Limits,
    phase: Phase = .idle,
    model: []const u8 = "",
    broken: ?[]const u8 = null,
    waiting: u64 = 0,
    next_op: u64 = 0,
    max_tokens: u32 = 0,
    harness: Harness = .claude,
    state: struct { phase: turn.Phase = .queued, sent: u32 = 0 } = .{},
    summarizing: ?struct { after: u32 } = null,
    history: struct { items: []const []const u8 = &.{} } = .{},
    notices: struct { items: []const void = &.{} } = .{},
    requests: struct { items: []const Request = &.{} } = .{},
    inbox: struct { running: u32 = 0, queue: []const u32 = &.{}, queued: u32 = 0 } = .{},

    const Request = struct { id: []const u8, text: []const u8, files: []const u8 };

    fn open(gpa: std.mem.Allocator, limits: engine_mod.Limits, sink: Sink) Error!*Engine {
        const inner = engine_mod.Engine.open(gpa, limits, sink) catch |err| {
            // `zeptos_open` returns NULL for limits that the engine refuses with a code.
            if (!in_zig and zeptos_open_refusal(limits.queue, limits.model_calls) == -2) return error.InvalidCommand;
            return err;
        };
        errdefer inner.close();
        const self = try gpa.create(Engine);
        errdefer gpa.destroy(self);
        self.* = .{ .inner = inner, .arena = .init(gpa), .limits = limits };
        try self.look();
        return self;
    }

    fn close(self: *Engine) void {
        const gpa = self.arena.child_allocator;
        self.inner.close();
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn command(self: *Engine, bytes: []const u8) Error!void {
        defer self.look() catch @panic("out of memory");
        return self.inner.command(bytes);
    }

    fn complete(self: *Engine, id: u64, status: u32, bytes: []const u8) Error!void {
        defer self.look() catch @panic("out of memory");
        return self.inner.complete(id, status, bytes);
    }

    fn poll(self: *Engine) u32 {
        defer self.look() catch @panic("out of memory");
        return self.inner.poll();
    }

    fn knows(self: *const Engine, id: []const u8) bool {
        return self.inner.knows(id);
    }

    fn findRequest(self: *const Engine, id: []const u8) ?u32 {
        for (self.requests.items, 0..) |r, i| if (std.mem.eql(u8, r.id, id)) return @intCast(i);
        return null;
    }

    fn look(self: *Engine) error{OutOfMemory}!void {
        const arena = self.arena.allocator();
        const e = self.inner;
        self.phase = e.phase;
        self.model = try arena.dupe(u8, e.model);
        self.broken = if (e.broken) |why| try arena.dupe(u8, why) else null;
        if (in_zig) {
            self.waiting = e.waiting;
            self.next_op = e.next_op;
            self.max_tokens = e.max_tokens;
            self.harness = e.harness;
            self.state = .{ .phase = e.state.phase, .sent = e.state.sent };
            self.summarizing = if (e.summarizing) |s| .{ .after = s.after } else null;
            self.history.items = e.history.items;
            self.notices.items = nothing(e.notices.items.len);
            const requests = try arena.alloc(Request, e.requests.items.len);
            for (requests, e.requests.items) |*r, from| r.* = .{ .id = from.id, .text = from.text, .files = from.files };
            self.requests.items = requests;
            const waiting = try arena.alloc(u32, e.inbox.queued);
            for (waiting, e.inbox.queue[0..e.inbox.queued]) |*w, id| w.* = id;
            self.inbox = .{ .running = e.inbox.running, .queue = waiting, .queued = e.inbox.queued };
            return;
        }
        var at: [*]const u8 = undefined;
        var len: usize = 0;
        const result = zeptos_internals(e.handle, &at, &len) orelse return error.OutOfMemory;
        defer zeptos_internals_free(result);
        var from: Reader = .{ .bytes = try arena.dupe(u8, at[0..len]) };
        self.waiting = from.int(u64);
        self.next_op = from.int(u64);
        self.max_tokens = from.int(u32);
        self.harness = std.meta.stringToEnum(Harness, from.text()).?;
        self.state = .{ .phase = @fromBackingInt(@intCast(from.int(u32))), .sent = from.int(u32) };
        const after = from.int(u32);
        self.summarizing = if (after == 0) null else .{ .after = after - 1 };
        const history = try arena.alloc([]const u8, from.int(u32));
        for (history) |*segment| segment.* = from.text();
        self.history.items = history;
        self.notices.items = nothing(from.int(u32));
        const requests = try arena.alloc(Request, from.int(u32));
        for (requests) |*r| r.* = .{ .id = from.text(), .text = from.text(), .files = from.text() };
        self.requests.items = requests;
        self.inbox.running = from.int(u32);
        const waiting = try arena.alloc(u32, from.int(u32));
        for (waiting) |*w| w.* = from.int(u32);
        self.inbox.queue = waiting;
        self.inbox.queued = @intCast(waiting.len);
        std.debug.assert(from.bytes.len == 0);
    }

    fn nothing(len: usize) []const void {
        const none: [1024]void = @splat({});
        return none[0..len];
    }
};

const Reader = struct {
    bytes: []const u8,

    fn int(r: *Reader, comptime T: type) T {
        defer r.bytes = r.bytes[@sizeOf(T)..];
        return std.mem.readInt(T, r.bytes[0..@sizeOf(T)], .little);
    }

    fn text(r: *Reader) []const u8 {
        const len = r.int(u32);
        defer r.bytes = r.bytes[len..];
        return r.bytes[0..len];
    }
};

const TestHost = struct {
    gpa: std.mem.Allocator,
    ops: std.ArrayList(Op) = .empty,
    events: std.ArrayList([]u8) = .empty,
    requests: std.ArrayList([]u8) = .empty,
    /// Every operation's payload, parallel to `ops`.
    payloads: std.ArrayList([]u8) = .empty,
    /// The session's store: each `store` payload, answered at once, when `journal` is set.
    journal: bool = false,
    stored: std.ArrayList([]u8) = .empty,
    /// A clock for Code Mode's timers: `serveScript` answers a 0 ms `wait` with this time and
    /// leaves longer ones for the test to fire. Without it every `wait` fires at once.
    clock: ?u64 = null,
    /// The host crashes once the store holds this many records: later stores stay unanswered
    /// and serving stops, as a killed process leaves them.
    crash_at: ?u32 = null,
    /// The store fails once it holds this many records: that store is answered with a failure,
    /// later ones stay unanswered, and serving stops.
    fail_at: ?u32 = null,
    /// How many records the store held when each tool operation went out.
    stored_at_tool: std.ArrayList(u32) = .empty,

    const Op = struct { header: OpHeader };
    const ToolAnswer = struct { status: u32, text: []const u8 };

    fn sink(self: *TestHost) Sink {
        return .{ .ctx = self, .op = onOp, .emit = onEmit };
    }

    fn onOp(ctx: ?*anyopaque, header: *const OpHeader, payload: []const u8) void {
        const self: *TestHost = @ptrCast(@alignCast(ctx.?));
        self.ops.append(self.gpa, .{ .header = header.* }) catch unreachable;
        self.payloads.append(
            self.gpa,
            self.gpa.dupe(u8, payload) catch unreachable,
        ) catch unreachable;
        if (header.kind == .fetch) self.requests.append(
            self.gpa,
            self.gpa.dupe(u8, payload) catch unreachable,
        ) catch unreachable;
        if (header.kind == .tool) self.stored_at_tool.append(
            self.gpa,
            @intCast(self.stored.items.len),
        ) catch unreachable;
    }

    fn onEmit(ctx: ?*anyopaque, event: []const u8) void {
        const self: *TestHost = @ptrCast(@alignCast(ctx.?));
        self.events.append(self.gpa, self.gpa.dupe(u8, event) catch unreachable) catch unreachable;
    }

    fn deinit(self: *TestHost) void {
        for (self.events.items) |e| self.gpa.free(e);
        for (self.requests.items) |r| self.gpa.free(r);
        for (self.payloads.items) |p| self.gpa.free(p);
        self.payloads.deinit(self.gpa);
        for (self.stored.items) |p| self.gpa.free(p);
        self.stored.deinit(self.gpa);
        self.stored_at_tool.deinit(self.gpa);
        self.events.deinit(self.gpa);
        self.requests.deinit(self.gpa);
        self.ops.deinit(self.gpa);
    }

    /// Answers the engine's operations until it waits for none: the fetch with `status`, then
    /// `body` in reads of at most `chunk` bytes, then the end of the body.
    fn serve(self: *TestHost, engine: *Engine, status: u32, body: []const u8, chunk: u32) !void {
        // Operations from earlier runs are settled, so only new ones are answered.
        self.ops.clearRetainingCapacity();
        for (self.payloads.items) |p| self.gpa.free(p);
        self.payloads.clearRetainingCapacity();
        var offset: u32 = 0;
        var answered: u32 = 0;
        while (engine.poll() != 0) {
            while (answered < self.ops.items.len) : (answered += 1) {
                const header = self.ops.items[answered].header;
                switch (header.kind) {
                    .fetch => try engine.complete(header.id, status, &.{}),
                    .read => {
                        const n = @min(chunk, header.limit, body.len - offset);
                        try engine.complete(header.id, 0, body[offset..][0..n]);
                        offset += n;
                    },
                    .hold, .wait => try engine.complete(header.id, 0, &.{}),
                    .close, .cancel => {},
                    .tool, .permit, .cell, .hook, .select_hand => return error.TestUnexpectedTool,
                    .store => if (!try self.store(
                        engine,
                        header,
                        self.payloads.items[answered],
                    )) return,
                }
            }
        }
    }

    /// Answers model attempts in order: fetch `k` gets `attempts[k]`. Each wait is answered at
    /// once when `waits` is true. Otherwise serving stops at the first wait, unanswered.
    fn serveAttempts(
        self: *TestHost,
        engine: *Engine,
        attempts: []const Attempt,
        waits: bool,
    ) !void {
        self.ops.clearRetainingCapacity();
        for (self.payloads.items) |p| self.gpa.free(p);
        self.payloads.clearRetainingCapacity();
        var current: Attempt = undefined;
        var fetches: u32 = 0;
        var offset: u32 = 0;
        var answered: u32 = 0;
        while (engine.poll() != 0 and answered < self.ops.items.len) {
            while (answered < self.ops.items.len) : (answered += 1) {
                const header = self.ops.items[answered].header;
                switch (header.kind) {
                    .fetch => {
                        current = attempts[fetches];
                        fetches += 1;
                        offset = 0;
                        try engine.complete(header.id, current.status, current.head);
                    },
                    .read => {
                        if (offset == current.body.len) {
                            try engine.complete(
                                header.id,
                                current.end,
                                if (current.end == 0) "" else "read timed out",
                            );
                            continue;
                        }
                        const n = @min(header.limit, current.body.len - offset);
                        try engine.complete(header.id, 0, current.body[offset..][0..n]);
                        offset += n;
                    },
                    .wait => if (waits) try engine.complete(header.id, 0, "") else return,
                    .hold => try engine.complete(header.id, 0, &.{}),
                    .close, .cancel => {},
                    .tool, .permit, .cell, .hook, .select_hand => return error.TestUnexpectedTool,
                    .store => if (!try self.store(
                        engine,
                        header,
                        self.payloads.items[answered],
                    )) return,
                }
            }
        }
    }

    /// Answers a run of several model calls and tool calls. Model call `k` gets `bodies[k]`
    /// whole. A tool call is answered by `answer`, which gets the operation and its payload, and
    /// returns null to leave it unanswered.
    fn serveScript(
        self: *TestHost,
        engine: *Engine,
        bodies: []const []const u8,
        answer: *const fn (OpHeader, []const u8) ?ToolAnswer,
    ) !void {
        self.ops.clearRetainingCapacity();
        for (self.payloads.items) |p| self.gpa.free(p);
        self.payloads.clearRetainingCapacity();
        var model_calls: u32 = 0;
        var body: []const u8 = "";
        var offset: u32 = 0;
        var answered: u32 = 0;
        while (engine.poll() != 0 and answered < self.ops.items.len) {
            while (answered < self.ops.items.len) : (answered += 1) {
                const header = self.ops.items[answered].header;
                switch (header.kind) {
                    .fetch => {
                        body = bodies[model_calls];
                        model_calls += 1;
                        offset = 0;
                        try engine.complete(header.id, 200, &.{});
                    },
                    .read => {
                        const n = @min(header.limit, body.len - offset);
                        try engine.complete(header.id, 0, body[offset..][0..n]);
                        offset += n;
                    },
                    .hold => try engine.complete(header.id, 0, &.{}),
                    .wait => if (self.clock) |now| {
                        var digits: [20]u8 = undefined;
                        if (std.mem.eql(
                            u8,
                            self.payloads.items[answered],
                            "0",
                        )) try engine.complete(
                            header.id,
                            0,
                            try std.fmt.bufPrint(&digits, "{d}", .{now}),
                        );
                    } else try engine.complete(header.id, 0, &.{}),
                    .close, .cancel => {},
                    .tool, .permit, .cell, .hook, .select_hand => if (answer(
                        header,
                        self.payloads.items[answered],
                    )) |a| try engine.complete(header.id, a.status, a.text),
                    .store => if (!try self.store(
                        engine,
                        header,
                        self.payloads.items[answered],
                    )) return,
                }
            }
        }
    }

    /// Answers the model call the engine already asked for with `body`, whole.
    fn serveScriptContinue(self: *TestHost, engine: *Engine, body: []const u8) !void {
        // The fetch was issued during the last completion, so its id is what the engine waits for.
        try engine.complete(engine.waiting, 200, &.{});
        var offset: u32 = 0;
        while (engine.phase == .streaming) {
            const n = @min(engine.limits.read_bytes, body.len - offset);
            try engine.complete(engine.waiting, 0, body[offset..][0..n]);
            offset += n;
        }
        if (engine.phase == .holding) try engine.complete(engine.waiting, 0, &.{});
        _ = self;
    }

    /// Stores a record and answers it, or returns false once the host crashed.
    fn store(self: *TestHost, engine: *Engine, header: OpHeader, payload: []const u8) !bool {
        if (!self.journal) return error.TestUnexpectedStore;
        if (self.crash_at) |at| if (self.stored.items.len >= at) return false;
        if (self.fail_at) |at| if (self.stored.items.len >= at) {
            try engine.complete(header.id, 1, "disk full");
            return false;
        };
        try self.stored.append(self.gpa, try self.gpa.dupe(u8, payload));
        try engine.complete(header.id, 0, "");
        return true;
    }

    fn eventTypes(self: *TestHost, out: []u8) []const u8 {
        var len: u32 = 0;
        for (self.events.items) |e| {
            const start = std.mem.indexOf(u8, e, "\"type\":\"").? + 8;
            const end = std.mem.indexOfScalarPos(u8, e, start, '"').?;
            @memcpy(out[len..][0 .. end - start], e[start..end]);
            len += @intCast(end - start);
            out[len] = ' ';
            len += 1;
        }
        return out[0..len];
    }
};

const hello_body = @embedFile("core/fixtures/anthropic_hello.sse");

/// One model attempt as a test host answers it.
const Attempt = struct {
    /// The fetch's completion status: an HTTP status, or 0 and 1 for transport failures.
    status: u32,
    /// The fetch's completion payload: retry headers, or a transport failure's text.
    head: []const u8 = "",
    body: []const u8 = "",
    /// How the body ends: 0 at its end, or a failed read with this status.
    end: u32 = 0,
};

test "one text turn streams deltas, records history, and completes, for every read size" {
    // Read sizes from 1 byte to the whole body, so every split of every SSE event is covered.
    for ([_]u32{ 1, 2, 3, 7, 64, 1 << 20 }) |chunk| {
        var host: TestHost = .{ .gpa = testing.allocator };
        defer host.deinit();
        const engine = try Engine.open(testing.allocator, .{}, host.sink());
        defer engine.close();
        try engine.command(
            "{\"type\":\"settings\",\"model\":\"claude-haiku-5-5\",\"max_tokens\":1024}",
        );
        try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}");
        try host.serve(engine, 200, hello_body, chunk);

        var types_buffer: [512]u8 = undefined;
        const types = host.eventTypes(&types_buffer);
        try testing.expect(
            std.mem.startsWith(u8, types, "input.accepted run.started assistant.delta "),
        );
        try testing.expect(std.mem.endsWith(u8, types, "assistant.message run.completed "));
        const last = host.events.items[host.events.items.len - 1];
        try testing.expect(
            std.mem.indexOf(
                u8,
                last,
                "\"usage\":{\"input_tokens\":24,\"output_tokens\":6}",
            ) != null,
        );
        const message = host.events.items[host.events.items.len - 2];
        try testing.expect(
            std.mem.indexOf(u8, message, "\"text\":\"Hello from zeptos.\"") != null,
        );
        // The `seq` counter counts from 0 with no gaps.
        for (host.events.items, 0..) |e, i| {
            var needle: [32]u8 = undefined;
            try testing.expect(
                std.mem.indexOf(u8, e, try std.fmt.bufPrint(&needle, "\"seq\":{d},", .{i})) != null,
            );
        }
        try testing.expectEqual(@as(u32, 2), engine.history.items.len);
        try testing.expectEqual(Phase.idle, engine.phase);
    }
}

test "the second turn sends the whole conversation in order" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"settings\",\"harness\":\"plain\"}");
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}");
    try host.serve(engine, 200, hello_body, 1 << 20);
    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"and \\\"again\\\"\"}");
    try host.serve(engine, 200, hello_body, 1 << 20);

    const request = host.requests.items[1];
    try testing.expect(std.mem.startsWith(u8, request, "POST /v1/messages\n"));
    const body = request[std.mem.indexOf(u8, request, "\n\n").? + 2 ..];
    const Body = struct {
        model: []const u8,
        messages: []const struct { role: []const u8, content: []const struct { text: []const u8 } },
    };
    const parsed = try std.json.parseFromSlice(
        Body,
        testing.allocator,
        body,
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    const expected = [_][2][]const u8{
        .{ "user", "ping" },
        .{ "assistant", "Hello from zeptos." },
        .{ "user", "and \"again\"" },
    };
    try testing.expectEqual(expected.len, parsed.value.messages.len);
    for (expected, parsed.value.messages) |want, got| {
        try testing.expectEqualStrings(want[0], got.role);
        try testing.expectEqualStrings(want[1], got.content[0].text);
    }
}

test "an HTTP 400 fails at once with the status and body, and the engine is reusable" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}");
    try host.serveAttempts(engine, &.{.{ .status = 400, .body = invalid_body }}, true);
    // 400 is not transient, so no wait and no second attempt.
    try testing.expectEqual(@as(u32, 1), host.requests.items.len);
    for (host.ops.items) |op| try testing.expect(op.header.kind != .wait);
    var types_buffer: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "input.accepted run.started run.failed ",
        host.eventTypes(&types_buffer),
    );
    try expectFailure(
        "Messages HTTP 400: " ++ invalid_body,
        host.events.items[host.events.items.len - 1],
    );
    // The failed prompt stays in history, since admitted input is kept.
    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"ping\"}");
    try host.serve(engine, 200, hello_body, 64);
    try testing.expect(
        std.mem.indexOf(u8, host.events.items[host.events.items.len - 1], "run.completed") != null,
    );
}

test "a malformed model event fails the run with the reducer's error name" {
    // The name comes from a comptime switch over the reducer's error set, so a wrong arm or a
    // shared constant shows here. Two errors pin that each arm names its own error.
    const start = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{}}\n\n";
    const cases = [_]struct { body: []const u8, message: []const u8 }{
        .{
            .body = start ++ "event: content_block_stop\ndata: " ++
                "{\"type\":\"content_block_stop\",\"index\":1e0}\n\n",
            .message = "invalid model stream: InvalidEvent",
        },
        // A stop without a `message_delta` stop reason.
        .{
            .body = start ++ "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
            .message = "invalid model stream: IncompleteStream",
        },
    };
    for (cases) |case| {
        var host: TestHost = .{ .gpa = testing.allocator };
        defer host.deinit();
        const engine = try Engine.open(testing.allocator, .{}, host.sink());
        defer engine.close();
        try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}");
        try host.serve(engine, 200, case.body, 4096);
        try expectFailure(case.message, host.events.items[host.events.items.len - 1]);
    }
}

/// The HTTP 500 and 400 bodies of `tests/fixtures/zeptos/retry-500.json` and `retry-400.json`.
const server_error_body = "{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"I" ++
    "nternal server error\"},\"request_id\":\"req_zc\"}";
const invalid_body = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"messag" ++
    "e\":\"messages: at least one message is required\"},\"request_id\":\"req_zc\"}";

/// Checks that `event` is a `run.failed` event whose message is `want`.
fn expectFailure(want: []const u8, event: []const u8) !void {
    const Failed = struct {
        type: []const u8,
        payload: struct { @"error": struct { message: []const u8 } },
    };
    const parsed = try std.json.parseFromSlice(
        Failed,
        testing.allocator,
        event,
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    try testing.expectEqualStrings("run.failed", parsed.value.type);
    try testing.expectEqualStrings(want, parsed.value.payload.@"error".message);
}

/// The payloads of every `wait` operation, joined by spaces.
fn waitDelays(host: *TestHost, out: []u8) []const u8 {
    var len: u32 = 0;
    for (host.ops.items, host.payloads.items) |op, payload| if (op.header.kind == .wait) {
        @memcpy(out[len..][0..payload.len], payload);
        len += @intCast(payload.len);
        out[len] = ' ';
        len += 1;
    };
    return out[0..len];
}

test "a 500 waits the jittered backoff, then sends the same request again as one turn step" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}");
    try host.serveAttempts(
        engine,
        &.{ .{ .status = 500, .body = server_error_body }, .{ .status = 200, .body = hello_body } },
        true,
    );

    // Attempt 1 of call 0: min(500 ms * 2^0, 32 s) * (100 + (31 * 0 + 17 * 1) mod 26) / 100 =
    // 585 ms, the gap the `claude-direct-retry-500` golden records.
    var delays: [64]u8 = undefined;
    try testing.expectEqualStrings("585 ", waitDelays(&host, &delays));
    try testing.expectEqual(@as(u32, 2), host.requests.items.len);
    try testing.expectEqualStrings(host.requests.items[0], host.requests.items[1]);
    // The failed attempt's stream is released before the wait.
    var kinds: [16]OpKind = undefined;
    var n: u32 = 0;
    for (host.ops.items) |op| if (op.header.kind != .read) {
        kinds[n] = op.header.kind;
        n += 1;
    };
    try testing.expectEqualSlices(
        OpKind,
        &.{ .fetch, .close, .wait, .fetch, .close, .hold },
        kinds[0..n],
    );
    var types_buffer: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "input.accepted run.started model.attempt.retrying assistant.delta assistant.delta " ++
            "assistant.message run.completed ",
        host.eventTypes(&types_buffer),
    );
    try testing.expectEqualStrings(
        "{\"protocol_version\":1,\"request_id\":\"r1\",\"seq\":2,\"type\":\"model.attempt.retryi" ++
            "ng\",\"payload\":{\"model_call_index\":0,\"error_class\":\"http_server\",\"attempt" ++
            "\":1,\"next_attempt\":2,\"max_attempts\":11,\"delay_ns\":585000000,\"server_request" ++
            "ed_delay\":false,\"throttled\":false,\"error\":\"Messages HTTP 500: " ++
            "{\\\"type\\\":\\\"error\\\",\\\"error\\\":{\\\"type\\\":\\\"api_error\\\",\\\"messa" ++
            "ge\\\":\\\"Internal server error\\\"},\\\"request_id\\\":\\\"req_zc\\\"}\"}}",
        host.events.items[2],
    );
    // The turn counted one model call, and the retried text is the same call's.
    try testing.expectEqual(@as(u32, 1), engine.state.sent);
    try testing.expect(
        std.mem.indexOf(u8, host.events.items[3], "\"model_call_index\":0,") != null,
    );
}

test "retry headers and the status decide the wait, the budget, and whether to retry at all" {
    const cases = [_]struct {
        status: u32,
        head: []const u8,
        delays: []const u8,
        retrying: []const u8,
    }{
        // 429 with retry-after-ms: max(1200 jittered by 117% to 1404, backoff 585, patient share
        // 600 s / 2^9) = 1404 ms at seed 0. Throttled calls get 10 attempts.
        .{
            .status = 429,
            .head = "retry-after-ms: 1200\n",
            .delays = "1404 ",
            .retrying = "\"attempt\":1,\"next_attempt\":2,\"max_attempts\":10,\"delay_ns\":14040" ++
                "00000,\"server_requested_delay\":true,\"throttled\":true,",
        },
        // 529 without one: the patient share 600,000 / 2^9 = 1171.875 ms, cut to whole ms, then
        // jittered by 117% at seed 0 to 1370 ms.
        .{
            .status = 529,
            .head = "",
            .delays = "1370 ",
            .retrying = "\"error_class\":\"http_overloaded\",\"attempt\":1,\"next_attempt\":2,\"" ++
                "max_attempts\":10,\"delay_ns\":1370000000,",
        },
        // `retry-after` in seconds, the header name in another case, jittered to 3510 ms.
        .{
            .status = 503,
            .head = "Retry-After: 3\n",
            .delays = "3510 ",
            .retrying = "\"server_requested_delay\":true,",
        },
        // `x-should-retry` overrides the status both ways.
        .{ .status = 503, .head = "x-should-retry: false\n", .delays = "", .retrying = "" },
        .{
            .status = 400,
            .head = "x-should-retry: true\n",
            .delays = "585 ",
            .retrying = "\"error_class\":\"http\",",
        },
    };
    for (cases) |case| {
        var host: TestHost = .{ .gpa = testing.allocator };
        defer host.deinit();
        const engine = try Engine.open(testing.allocator, .{}, host.sink());
        defer engine.close();
        try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}");
        try host.serveAttempts(
            engine,
            &.{
                .{ .status = case.status, .head = case.head, .body = server_error_body },
                .{ .status = 200, .body = hello_body },
            },
            true,
        );
        var delays: [64]u8 = undefined;
        try testing.expectEqualStrings(case.delays, waitDelays(&host, &delays));
        const last = host.events.items[host.events.items.len - 1];
        if (case.delays.len == 0) {
            try testing.expect(std.mem.indexOf(u8, last, "\"type\":\"run.failed\"") != null);
            try testing.expectEqual(@as(u32, 1), host.requests.items.len);
        } else {
            try testing.expect(std.mem.indexOf(u8, last, "\"type\":\"run.completed\"") != null);
            try testing.expect(std.mem.indexOf(u8, host.events.items[2], case.retrying) != null);
        }
    }
}

test "the run fails with the last attempt's text once the attempts run out" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}");
    // This host answers each wait at once: the engine reads no clock, so the waits it asks for
    // (3 min 4 s here) cost a test nothing.
    const failures: [12]Attempt = @splat(.{ .status = 500, .body = server_error_body });
    try host.serveAttempts(engine, &failures, true);

    // The waits after attempts 1 to 10 of call 0, by hand from `specs/003-retry`: the backoff
    // 500 ms * 2^(n-1), capped at 32 s, times (100 + 17n mod 26) / 100.
    var delays: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "585 1080 2500 4640 8560 19840 36800 33920 39360 36480 ",
        waitDelays(&host, &delays),
    );
    try testing.expectEqual(@as(u32, 11), host.requests.items.len);
    try expectFailure(
        "Messages HTTP 500: " ++ server_error_body,
        host.events.items[host.events.items.len - 1],
    );
    try testing.expectEqual(turn.Phase.failed, engine.state.phase);
    try testing.expectEqual(@as(u32, 1), engine.state.sent);
}

test "cancel during a wait ends the run as cancelled without another attempt and drops the late answer" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}");
    try host.serveAttempts(
        engine,
        &.{ .{ .status = 500, .body = server_error_body }, .{ .status = 200, .body = hello_body } },
        false,
    );
    const wait = host.ops.items[host.ops.items.len - 1].header;
    try testing.expectEqual(OpKind.wait, wait.kind);
    try testing.expectEqual(@as(u32, 1), engine.poll());

    try engine.command("{\"type\":\"cancel\"}");
    const last_op = host.ops.items[host.ops.items.len - 1].header;
    try testing.expectEqual(OpKind.cancel, last_op.kind);
    try testing.expectEqual(wait.id, last_op.stream);
    try testing.expectEqual(@as(u32, 0), engine.poll());
    const events_after = host.events.items.len;
    try testing.expect(
        std.mem.indexOf(
            u8,
            host.events.items[events_after - 1],
            "\"status\":\"cancelled\"",
        ) != null,
    );

    // The timer's late answer sends no attempt and emits nothing.
    const ops_after = host.ops.items.len;
    try engine.complete(wait.id, 0, "");
    try testing.expectEqual(events_after, host.events.items.len);
    try testing.expectEqual(ops_after, host.ops.items.len);
    try testing.expectEqual(@as(u32, 1), host.requests.items.len);
    try testing.expectEqual(Phase.idle, engine.phase);
}

test "stream failures retry by the retry rules and a second stall ends the call" {
    // Text, then an error event, as tests/fixtures/zeptos/retry-overloaded.json streams it.
    const partial = "event: message_start\ndata: " ++
        "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":3}}}\n\nevent: " ++
        "content_block_start\ndata: " ++
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"te" ++
        "xt\":\"\"}}\n\nevent: content_block_delta\ndata: " ++
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text" ++
        "\":\"Partial\"}}\n\n";
    const overloaded = partial ++ "event: error\ndata: " ++
        "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"" ++
        "}}\n\n";
    const cases = [_]struct {
        attempts: []const Attempt,
        delays: []const u8,
        retrying: []const u8,
        failure: ?[]const u8,
    }{
        // Throttled after the stream opened: 10 attempts, not patient, the plain backoff.
        .{
            .attempts = &.{
                .{ .status = 200, .body = overloaded },
                .{ .status = 200, .body = hello_body },
            },
            .delays = "585 ",
            .retrying = "\"error_class\":\"stream_overloaded\",\"attempt\":1,\"next_attempt\":2," ++
                "\"max_attempts\":10,\"delay_ns\":585000000,\"server_requested_delay\":false,\"t" ++
                "hrottled\":true,\"error\":\"Messages stream error overloaded_error: Overloaded\"",
            .failure = null,
        },
        // The body ends before message_stop.
        .{
            .attempts = &.{
                .{ .status = 200, .body = partial },
                .{ .status = 200, .body = hello_body },
            },
            .delays = "585 ",
            .retrying = "\"error_class\":\"incomplete_stream\",\"attempt\":1,\"next_attempt\":2," ++
                "\"max_attempts\":11,\"delay_ns\":585000000,\"server_requested_delay\":false,\"t" ++
                "hrottled\":false,\"error\":\"Messages stream ended before message_stop\"",
            .failure = null,
        },
        // A refused connection, then a cut body.
        .{
            .attempts = &.{
                .{ .status = 0, .head = "ConnectionRefused" },
                .{ .status = 200, .body = partial, .end = 1 },
                .{ .status = 200, .body = hello_body },
            },
            .delays = "585 1080 ",
            .retrying = "\"error_class\":\"transport\",\"attempt\":1,\"next_attempt\":2,\"max_at" ++
                "tempts\":11,\"delay_ns\":585000000,\"server_requested_delay\":false,\"throttled" ++
                "\":false,\"error\":\"Messages transport: ConnectionRefused\"",
            .failure = null,
        },
        // A failure no retry can fix ends the call at once.
        .{
            .attempts = &.{.{ .status = 1, .head = "InvalidUrl" }},
            .delays = "",
            .retrying = "",
            .failure = "Messages transport: InvalidUrl",
        },
        // R7: a stall, a 500, then a second stall ends the call with the suffix ", twice in a row".
        .{
            .attempts = &.{
                .{ .status = 200, .body = partial, .end = 2 },
                .{ .status = 500, .body = server_error_body },
                .{ .status = 200, .body = partial, .end = 2 },
            },
            .delays = "585 1080 ",
            .retrying = "\"error_class\":\"transport_timeout\"",
            .failure = "Messages transport: read timed out, twice in a row",
        },
    };
    for (cases) |case| {
        var host: TestHost = .{ .gpa = testing.allocator };
        defer host.deinit();
        const engine = try Engine.open(testing.allocator, .{}, host.sink());
        defer engine.close();
        try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}");
        try host.serveAttempts(engine, case.attempts, true);
        var delays: [64]u8 = undefined;
        try testing.expectEqualStrings(case.delays, waitDelays(&host, &delays));
        try testing.expectEqual(case.attempts.len, host.requests.items.len);
        var retrying: ?[]const u8 = null;
        for (host.events.items) |e| if (retrying == null and std.mem.indexOf(
            u8,
            e,
            "model.attempt.retrying",
        ) != null) {
            retrying = e;
        };
        if (case.retrying.len > 0) try testing.expect(
            std.mem.indexOf(u8, retrying.?, case.retrying) != null,
        );
        const last = host.events.items[host.events.items.len - 1];
        if (case.failure) |text| {
            try expectFailure(text, last);
        } else try testing.expect(std.mem.indexOf(u8, last, "\"type\":\"run.completed\"") != null);
    }
}

test "a stream cut before message_stop fails after its last attempt, and a late answer after cancel is dropped" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}");
    try host.serve(engine, 200, hello_body[0 .. hello_body.len / 2], 64);
    try testing.expect(
        std.mem.indexOf(
            u8,
            host.events.items[host.events.items.len - 1],
            "ended before message_stop",
        ) != null,
    );

    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"ping\"}");
    _ = engine.poll();
    const fetch = host.ops.items[host.ops.items.len - 1].header;
    try engine.command("{\"type\":\"cancel\"}");
    try testing.expect(
        std.mem.indexOf(
            u8,
            host.events.items[host.events.items.len - 1],
            "\"status\":\"cancelled\"",
        ) != null,
    );
    // The fetch answered after the cancel changes nothing, and an id never issued is refused.
    try engine.complete(fetch.id, 200, &.{});
    try testing.expectEqual(@as(u32, 0), engine.poll());
    try testing.expectError(error.UnknownOperation, engine.complete(engine.next_op, 200, &.{}));
    try testing.expectEqual(OpKind.close, host.ops.items[host.ops.items.len - 1].header.kind);
}

test "commands take strings as strings and integers as plain digits" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"settings\",\"max_tokens\":4096,\"model\":\"m\"}");
    try testing.expectEqual(@as(u32, 4096), engine.max_tokens);
    for ([_][]const u8{
        "{\"type\":\"settings\",\"max_tokens\":1e3}",
        "{\"type\":\"settings\",\"max_tokens\":-1}",
        "{\"type\":\"settings\",\"max_tokens\":4294967296}",
        "{\"type\":\"settings\",\"model\":[109]}",
        "{\"type\":[115,101,110,100]}",
    }) |bad| try testing.expectError(error.InvalidCommand, engine.command(bad));
}

test "a host tool schema reaches the request as the host wrote it, minified" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    // The schema comes before the name, beside an unknown nested field, and holds number
    // spellings, nested objects, and strings with spaces and escapes that must survive.
    try engine.command(
        \\{"type":"settings","tools":[
        \\  {"input_schema": { "type": "object",
        \\     "properties": { "n": { "type": "number", "maximum": 1000.0, "default": 1e3, "minimum": -0.50 },
        \\       "s": { "type": "string", "description": "a \"b\"  c\\", "enum": [ "x y", "\u00e9" ] } },
        \\     "required": [ "n" ] },
        \\   "extra": {"input_schema": 1}, "name": "Lookup", "effect": "none"},
        \\  {"name": "Ping", "description": "pings", "input_schema": {}}
        \\]}
    );
    try testing.expectError(
        error.InvalidCommand,
        engine.command("{\"type\":\"settings\",\"tools\":[{\"name\":\"X\"}]}"),
    );
    try testing.expectError(
        error.InvalidCommand,
        engine.command("{\"type\":\"settings\",\"tools\":[{\"name\":\"X\",\"input_schema\":[]}]}"),
    );
    try testing.expectError(
        error.InvalidCommand,
        engine.command(
            "{\"type\":\"settings\",\"tools\":[{\"name\":\"X\",\"input_schema\":{},\"input_schem" ++
                "a\":{}}]}",
        ),
    );
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}");
    try host.serve(engine, 200, hello_body, 1 << 20);

    const want =
        \\,{"name":"Lookup","description":"","input_schema":{"type":"object","properties":{"n":{"type":"number","maximum":1000.0,"default":1e3,"minimum":-0.50},"s":{"type":"string","description":"a \"b\"  c\\","enum":["x y","\u00e9"]}},"required":["n"]}},{"name":"Ping","description":"pings","input_schema":{}}],"metadata":
    ;
    try testing.expect(std.mem.indexOf(u8, requestBody(host.requests.items[0]), want) != null);
}

test "commands are validated and settings wait for an idle engine" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try testing.expectError(error.InvalidCommand, engine.command("not json"));
    try testing.expectError(error.InvalidCommand, engine.command("{\"type\":\"launch\"}"));
    try testing.expectError(
        error.InvalidCommand,
        engine.command("{\"type\":\"send\",\"request_id\":\"r\",\"text\":\"\"}"),
    );
    try testing.expectError(error.InvalidCommand, engine.command("{\"type\":\"steer\"}"));
    try testing.expectError(error.NoRun, engine.command("{\"type\":\"cancel\"}"));
    try testing.expectError(
        error.NotQueued,
        engine.command("{\"type\":\"steer\",\"request_id\":\"r\"}"),
    );
    try testing.expectError(
        error.NotQueued,
        engine.command("{\"type\":\"cancel\",\"request_id\":\"r\"}"),
    );
    try engine.command("{\"type\":\"send\",\"request_id\":\"r\",\"text\":\"a\"}");
    try testing.expectError(error.Busy, engine.command("{\"type\":\"settings\",\"model\":\"m\"}"));
    // The running request is not queued, so it cannot be steered.
    try testing.expectError(
        error.NotQueued,
        engine.command("{\"type\":\"steer\",\"request_id\":\"r\"}"),
    );
    // The queue core takes a limit from 1 to 64 only.
    try testing.expectError(
        error.InvalidCommand,
        Engine.open(testing.allocator, .{ .queue = 0 }, host.sink()),
    );
    try testing.expectError(
        error.InvalidCommand,
        Engine.open(testing.allocator, .{ .queue = 65 }, host.sink()),
    );
}

/// A reply of SSE events: optional text, then tool calls given as `id`, `name`, input JSON.
fn scriptedReply(gpa: std.mem.Allocator, text: []const u8, calls: []const [3][]const u8) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(gpa);
    try body.appendSlice(
        gpa,
        "event: message_start\ndata: " ++
            "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":5}}}\n\n",
    );
    var index: u32 = 0;
    if (text.len > 0) {
        try body.print(
            gpa,
            "event: content_block_start\ndata: " ++
                "{{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"t" ++
                "ext\",\"text\":\"\"}}}}\n\nevent: content_block_delta\ndata: " ++
                "{{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"text_delt" ++
                "a\",\"text\":\"{s}\"}}}}\n\nevent: content_block_stop\ndata: " ++
                "{{\"type\":\"content_block_stop\",\"index\":0}}\n\n",
            .{text},
        );
        index += 1;
    }
    for (calls) |call| {
        try body.print(
            gpa,
            "event: content_block_start\ndata: " ++
                "{{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":" ++
                "\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\",\"input\":{{}}}}}}\n\n",
            .{ index, call[0], call[1] },
        );
        var escaped: [256]u8 = undefined;
        var out: json.Out = .init(&escaped);
        try out.string(call[2]);
        try body.print(
            gpa,
            "event: content_block_delta\ndata: " ++
                "{{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"input_j" ++
                "son_delta\",\"partial_json\":{s}}}}}\n\nevent: content_block_stop\ndata: " ++
                "{{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n",
            .{ index, out.written(), index },
        );
        index += 1;
    }
    try body.print(
        gpa,
        "event: message_delta\ndata: " ++
            "{{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\"}},\"usage\":{{\"ou" ++
            "tput_tokens\":7}}}}\n\nevent: message_stop\ndata: {{\"type\":\"message_stop\"}}\n\n",
        .{if (calls.len > 0) "tool_use" else "end_turn"},
    );
    return body.toOwnedSlice(gpa);
}

fn requestBody(request: []const u8) []const u8 {
    return request[std.mem.indexOf(u8, request, "\n\n").? + 2 ..];
}

const WireBlock = struct {
    type: []const u8,
    text: ?[]const u8 = null,
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    input: ?std.json.Value = null,
    tool_use_id: ?[]const u8 = null,
    content: ?[]const u8 = null,
    is_error: ?bool = null,
};
const WireBody = struct {
    messages: []const struct { role: []const u8, content: []const WireBlock },
};

fn echoTool(header: OpHeader, payload: []const u8) ?TestHost.ToolAnswer {
    if (header.kind != .tool) return null;
    if (std.mem.indexOf(u8, payload, "\"name\":\"Bash\"") != null) return .{
        .status = 0,
        .text = "hi",
    };
    return .{ .status = 1, .text = "no such tool" };
}

test "a tool call runs on the host and its result goes back in the next request" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"settings\",\"harness\":\"plain\"}");
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"say hi\"}");
    const first = try scriptedReply(
        testing.allocator,
        "",
        &.{.{ "toolu_1", "Bash", "{\"command\":\"echo hi\"}" }},
    );
    defer testing.allocator.free(first);
    const second = try scriptedReply(testing.allocator, "Done.", &.{});
    defer testing.allocator.free(second);
    try host.serveScript(engine, &.{ first, second }, echoTool);

    // The tool operation carried the call, and the events say what ran.
    var tool_payload: ?[]const u8 = null;
    for (host.ops.items, host.payloads.items) |op, payload| if (op.header.kind == .tool) {
        tool_payload = payload;
    };
    try testing.expectEqualStrings(
        "{\"id\":\"toolu_1\",\"name\":\"Bash\",\"input\":{\"command\":\"echo hi\"}}",
        tool_payload.?,
    );
    var types_buffer: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "input.accepted run.started tool.call tool.result assistant.delta assistant.message " ++
            "run.completed ",
        host.eventTypes(&types_buffer),
    );

    // The second request holds the tool_use and the tool_result, in the Messages shape.
    try testing.expectEqual(@as(u32, 2), host.requests.items.len);
    const parsed = try std.json.parseFromSlice(
        WireBody,
        testing.allocator,
        requestBody(host.requests.items[1]),
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    const m = parsed.value.messages;
    try testing.expectEqual(@as(u32, 3), m.len);
    try testing.expectEqualStrings("tool_use", m[1].content[0].type);
    try testing.expectEqualStrings(
        "echo hi",
        m[1].content[0].input.?.object.get("command").?.string,
    );
    try testing.expectEqualStrings("toolu_1", m[2].content[0].tool_use_id.?);
    try testing.expectEqualStrings("hi", m[2].content[0].content.?);
    try testing.expectEqual(false, m[2].content[0].is_error.?);
    try testing.expectEqual(@as(u32, 4), engine.history.items.len);
}

test "live deltas take seq 0 and no seq, and tool input streams as tool.input.delta in every harness" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const claude_call = try scriptedReply(
        a,
        "",
        &.{.{ "toolu_1", "Bash", "{\"command\":\"echo hi\"}" }},
    );
    const claude_done = try scriptedReply(a, "Done.", &.{});
    const chat_call = chatStream(&.{
        "{\"role\":\"assistant\",\"content\":null}",
        "{\"tool_calls\":[{\"index\":0,\"id\":\"call_zcShell\",\"type\":\"function\",\"function" ++
            "\":{\"name\":\"shell\",\"arguments\":\"{\\\"action\\\":\\\"run\\\",\\\"c\"}}]}",
        "{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"ommand\\\":\\\"echo " ++
            "hi\\\"}\"}}]}",
    }, "tool_calls");
    const chat_done = chatStream(&.{"{\"role\":\"assistant\",\"content\":\"Done.\"}"}, "stop");
    const Case = struct { settings: []const u8, bodies: []const []const u8, events: []const u8 };
    // Each expectation is written by hand from the scripted streams: the deltas a stream carries,
    // in its order, and the seqs of the other events counting 0, 1, 2, and on without gaps.
    const cases = [_]Case{
        .{
            .settings = "{\"type\":\"settings\",\"harness\":\"plain\",\"live_deltas\":true,\"too" ++
                "l_input_deltas\":true}",
            .bodies = &.{ claude_call, claude_done },
            .events = "0 input.accepted\n1 run.started\n0 tool.input.delta " ++
                "{\"model_call_index\":0,\"call_id\":\"toolu_1\",\"tool\":\"Bash\",\"text\":\"{" ++
                "\\\"command\\\":\\\"echo hi\\\"}\"}\n" ++
                "2 tool.call\n3 tool.result\n0 assistant.delta\n4 assistant.message\n5 " ++
                "run.completed\n",
        },
        .{
            // Without live deltas, each delta takes the next seq, so a log keeps them.
            .settings = "{\"type\":\"settings\",\"harness\":\"plain\",\"tool_input_deltas\":true}",
            .bodies = &.{ claude_call, claude_done },
            .events = "0 input.accepted\n1 run.started\n2 tool.input.delta " ++
                "{\"model_call_index\":0,\"call_id\":\"toolu_1\",\"tool\":\"Bash\",\"text\":\"{" ++
                "\\\"command\\\":\\\"echo hi\\\"}\"}\n" ++
                "3 tool.call\n4 tool.result\n5 assistant.delta\n6 assistant.message\n7 " ++
                "run.completed\n",
        },
        .{
            // Live deltas without tool input keep the input off the events.
            .settings = "{\"type\":\"settings\",\"harness\":\"plain\",\"live_deltas\":true}",
            .bodies = &.{ claude_call, claude_done },
            .events = "0 input.accepted\n1 run.started\n2 tool.call\n3 tool.result\n0 " ++
                "assistant.delta\n4 assistant.message\n5 run.completed\n",
        },
        .{
            .settings = "{\"type\":\"settings\",\"harness\":\"generic\",\"model\":\"custom-chat" ++
                "\",\"session_id\":\"s1\",\"live_deltas\":true,\"tool_input_deltas\":true}",
            .bodies = &.{ chat_call, chat_done },
            .events = "0 input.accepted\n1 run.started\n0 tool.input.delta " ++
                "{\"model_call_index\":0,\"call_id\":\"call_zcShell\",\"tool\":\"shell\",\"text" ++
                "\":\"{\\\"action\\\":\\\"run\\\",\\\"c\"}\n" ++
                "0 tool.input.delta " ++
                "{\"model_call_index\":0,\"call_id\":\"call_zcShell\",\"tool\":\"shell\",\"text" ++
                "\":\"ommand\\\":\\\"echo hi\\\"}\"}\n" ++
                "2 tool.call\n3 tool.result\n0 assistant.delta\n4 assistant.message\n5 " ++
                "run.completed\n",
        },
        .{
            // `core/fixtures/codex_exec_echo.json` streams the arguments in two pieces.
            .settings = "{\"type\":\"settings\",\"harness\":\"codex\",\"model\":\"custom-gpt\"," ++
                "\"session_id\":\"s1\",\"live_deltas\":true,\"tool_input_deltas\":true}",
            .bodies = try fixtureBodies(a, "core/fixtures/codex_exec_echo.json"),
            .events = "0 input.accepted\n1 run.started\n0 tool.input.delta " ++
                "{\"model_call_index\":0,\"call_id\":\"call_zcEcho\",\"tool\":\"exec_command\"," ++
                "\"text\":\"{\\\"cmd\\\": \\\"\"}\n" ++
                "0 tool.input.delta " ++
                "{\"model_call_index\":0,\"call_id\":\"call_zcEcho\",\"tool\":\"exec_command\"," ++
                "\"text\":\"echo hi\\\"}\"}\n" ++
                "2 tool.call\n3 tool.result\n0 assistant.delta\n4 assistant.message\n5 " ++
                "run.completed\n",
        },
    };
    for (cases) |case| {
        var host: TestHost = .{ .gpa = testing.allocator };
        defer host.deinit();
        const engine = try Engine.open(testing.allocator, .{}, host.sink());
        defer engine.close();
        try engine.command(case.settings);
        try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"do it\"}");
        try host.serveScript(engine, case.bodies, outTool);
        var lines: std.ArrayList(u8) = .empty;
        defer lines.deinit(testing.allocator);
        for (host.events.items) |e| {
            const Wire = struct { seq: u64, type: []const u8 };
            const parsed = try std.json.parseFromSlice(
                Wire,
                testing.allocator,
                e,
                .{ .ignore_unknown_fields = true },
            );
            defer parsed.deinit();
            try lines.print(testing.allocator, "{d} {s}", .{ parsed.value.seq, parsed.value.type });
            if (std.mem.eql(u8, parsed.value.type, "tool.input.delta")) try lines.print(
                testing.allocator,
                " {s}",
                .{e[std.mem.indexOf(u8, e, "\"payload\":").? + 10 .. e.len - 1]},
            );
            try lines.append(testing.allocator, '\n');
        }
        try testing.expectEqualStrings(case.events, lines.items);
    }
}

test "a summary call that fails or is cancelled ends the turn and leaves history as it was" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    // The scripted reply counts 5 input and 7 output tokens, which reaches a limit of 12.
    try engine.command(
        "{\"type\":\"settings\",\"harness\":\"plain\",\"context_window_tokens\":1000,\"auto_comp" ++
            "act_token_limit\":12}",
    );
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"say hi\"}");
    const first = try scriptedReply(
        testing.allocator,
        "",
        &.{.{ "toolu_1", "Bash", "{\"command\":\"echo hi\"}" }},
    );
    defer testing.allocator.free(first);
    // A summary cut off at the output limit did not end normally.
    const cut = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{}}\n\n" ++
        "event: content_block_start\ndata: " ++
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"te" ++
        "xt\":\"Summ\"}}\n\n" ++
        "event: message_delta\ndata: " ++
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}\n\nevent: " ++
        "message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
    try host.serveScript(engine, &.{ first, cut }, echoTool);
    var types_buffer: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "input.accepted run.started tool.call tool.result model.compaction.started " ++
            "model.compaction.failed run.failed ",
        host.eventTypes(&types_buffer),
    );
    try testing.expect(
        std.mem.indexOf(
            u8,
            host.events.items[5],
            "\"after_model_call_index\":1,\"error\":\"compaction summary did not end normally\"",
        ) != null,
    );
    // The summary request holds the history before the round, then the `compact.md` instructions.
    const summary = try std.json.parseFromSlice(
        WireBody,
        testing.allocator,
        requestBody(host.requests.items[1]),
        .{ .ignore_unknown_fields = true },
    );
    defer summary.deinit();
    try testing.expectEqual(@as(u32, 2), summary.value.messages.len);
    try testing.expectEqualStrings("say hi", summary.value.messages[0].content[0].text.?);
    try testing.expect(
        std.mem.startsWith(
            u8,
            summary.value.messages[1].content[0].text.?,
            "CRITICAL: Respond with TEXT ONLY.",
        ),
    );
    // C4: the prompt, the reply, and its result stay.
    try testing.expectEqual(@as(u32, 3), engine.history.items.len);

    // The next turn's prompt is due at once, so it compacts before its first call, and a cancel
    // during that summary call ends the run with history whole and the prompt after it.
    const events_before: u32 = @intCast(host.events.items.len);
    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"again\"}");
    _ = engine.poll();
    try testing.expectEqual(Phase.fetching, engine.phase);
    try testing.expectEqual(@as(?u32, 0), if (engine.summarizing) |s| s.after else null);
    try engine.command("{\"type\":\"cancel\"}");
    var since: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "input.accepted@r2 run.started@r2 model.compaction.started@r2 " ++
            "model.compaction.failed@r2 run.failed@r2 ",
        eventsSince(&host, events_before, &since),
    );
    try testing.expectEqual(@as(u32, 4), engine.history.items.len);
    try testing.expectEqual(Phase.idle, engine.phase);
}

fn denyAll(header: OpHeader, payload: []const u8) ?TestHost.ToolAnswer {
    _ = payload;
    return switch (header.kind) {
        .permit => .{ .status = 1, .text = "not on this machine" },
        else => .{ .status = 0, .text = "ran anyway" },
    };
}

test "in ask mode a denied call never runs and the model sees the reason" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"settings\",\"harness\":\"plain\",\"permission_mode\":\"ask\"}");
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
    const first = try scriptedReply(
        testing.allocator,
        "",
        &.{.{ "t", "Bash", "{\"command\":\"rm -rf /\"}" }},
    );
    defer testing.allocator.free(first);
    const second = try scriptedReply(testing.allocator, "Understood.", &.{});
    defer testing.allocator.free(second);
    try host.serveScript(engine, &.{ first, second }, denyAll);
    for (host.ops.items) |op| try testing.expect(op.header.kind != .tool);
    const parsed = try std.json.parseFromSlice(
        WireBody,
        testing.allocator,
        requestBody(host.requests.items[1]),
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    const result = parsed.value.messages[2].content[0];
    try testing.expectEqualStrings("not on this machine", result.content.?);
    try testing.expectEqual(true, result.is_error.?);
    try testing.expect(
        std.mem.indexOf(u8, host.events.items[host.events.items.len - 1], "run.completed") != null,
    );
}

fn never(header: OpHeader, payload: []const u8) ?TestHost.ToolAnswer {
    _ = header;
    _ = payload;
    return null;
}

test "cancel during a tool call records the interrupted result and drops the late answer" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"settings\",\"harness\":\"plain\"}");
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
    const first = try scriptedReply(
        testing.allocator,
        "",
        &.{.{ "t", "Bash", "{\"command\":\"sleep 100\"}" }},
    );
    defer testing.allocator.free(first);
    try host.serveScript(engine, &.{first}, never);
    var tool_op: u64 = 0;
    for (host.ops.items) |op| if (op.header.kind == .tool) {
        tool_op = op.header.id;
    };
    try engine.command("{\"type\":\"cancel\"}");
    // The host is told to stop the call, and its late answer changes nothing.
    try testing.expectEqual(OpKind.cancel, host.ops.items[host.ops.items.len - 1].header.kind);
    try testing.expectEqual(tool_op, host.ops.items[host.ops.items.len - 1].header.stream);
    try engine.complete(tool_op, 0, "finished after all");
    try testing.expectEqual(@as(u32, 0), engine.poll());
    const last = engine.history.items[engine.history.items.len - 1];
    try testing.expect(std.mem.indexOf(u8, last, interrupted_text) != null);
    try testing.expect(std.mem.indexOf(u8, last, "\"is_error\":true") != null);
    try testing.expect(
        std.mem.indexOf(
            u8,
            host.events.items[host.events.items.len - 1],
            "\"status\":\"cancelled\"",
        ) != null,
    );
}

/// Starts a run of `text` and answers its model call with `body`, whole, leaving the hold the
/// reply asks for unanswered. Returns the hold operation.
fn runToHold(host: *TestHost, engine: *Engine, text: []const u8, body: []const u8) !OpHeader {
    var send_buffer: [128]u8 = undefined;
    try engine.command(
        try std.fmt.bufPrint(
            &send_buffer,
            "{{\"type\":\"send\",\"request_id\":\"{s}\",\"text\":\"{s}\"}}",
            .{ text, text },
        ),
    );
    try testing.expectEqual(@as(u32, 1), engine.poll());
    try engine.complete(engine.waiting, 200, &.{});
    var offset: u32 = 0;
    while (engine.phase == .streaming) {
        const n = @min(engine.limits.read_bytes, body.len - offset);
        try engine.complete(engine.waiting, 0, body[offset..][0..n]);
        offset += n;
    }
    var holds: u32 = 0;
    var hold: OpHeader = undefined;
    for (host.ops.items, host.payloads.items) |op, payload| if (op.header.kind == .hold) {
        holds += 1;
        hold = op.header;
        try testing.expectEqual(@as(u32, 0), payload.len);
    };
    try testing.expectEqual(@as(u32, 1), holds);
    return hold;
}

test "a reply without tools emits one hold and completes only after its answer" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    const hold = try runToHold(&host, engine, "ping", hello_body);

    // The run waits for the hold: the reply is recorded but the turn has not completed.
    try testing.expectEqual(@as(u32, 1), engine.poll());
    try testing.expectEqual(Phase.holding, engine.phase);
    var types_buffer: [512]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, host.eventTypes(&types_buffer), "assistant.message "));
    try testing.expectEqual(@as(u32, 2), engine.history.items.len);

    // The answer's bytes are ignored. A second answer to the same hold changes nothing.
    try engine.complete(hold.id, 0, "ignored");
    try testing.expectEqual(@as(u32, 0), engine.poll());
    const events_after = host.events.items.len;
    try testing.expect(
        std.mem.indexOf(
            u8,
            host.events.items[events_after - 1],
            "\"type\":\"run.completed\"",
        ) != null,
    );
    try engine.complete(hold.id, 0, "");
    try testing.expectEqual(events_after, host.events.items.len);
    try testing.expectEqual(Phase.idle, engine.phase);
    for (host.ops.items) |op| try testing.expect(
        op.header.kind != .hold or op.header.id == hold.id,
    );
}

test "a steer during a hold ends it at once and the next call reads the steer" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    const hold = try runToHold(&host, engine, "ping", hello_body);
    try testing.expectEqual(@as(u32, 1), engine.poll());
    try testing.expectEqual(Phase.holding, engine.phase);

    // The host still waits for background work, so it has not answered the hold.
    const ops_before = host.ops.items.len;
    try engine.command("{\"type\":\"send\",\"request_id\":\"turn\",\"text\":\"turn\",\"steer\":true}");
    const cancel = host.ops.items[ops_before].header;
    try testing.expectEqual(OpKind.cancel, cancel.kind);
    try testing.expectEqual(hold.id, cancel.stream);
    try testing.expectEqual(Phase.fetching, engine.phase);
    const last = engine.history.items[engine.history.items.len - 1];
    try testing.expect(std.mem.indexOf(u8, last, "turn") != null);

    // The late answer to the hold changes nothing.
    const events_after = host.events.items.len;
    try engine.complete(hold.id, 0, "");
    try testing.expectEqual(events_after, host.events.items.len);
    try testing.expectEqual(Phase.fetching, engine.phase);
}

test "cancel during a hold tells the host to stop it and drops the late answer" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    const hold = try runToHold(&host, engine, "ping", hello_body);

    try engine.command("{\"type\":\"cancel\"}");
    const last_op = host.ops.items[host.ops.items.len - 1].header;
    try testing.expectEqual(OpKind.cancel, last_op.kind);
    try testing.expectEqual(hold.id, last_op.stream);
    try testing.expectEqual(@as(u32, 0), engine.poll());
    const events_after = host.events.items.len;
    try testing.expect(
        std.mem.indexOf(
            u8,
            host.events.items[events_after - 1],
            "\"status\":\"cancelled\"",
        ) != null,
    );

    // The late answer neither completes the cancelled run nor emits anything.
    try engine.complete(hold.id, 0, "");
    try testing.expectEqual(events_after, host.events.items.len);
    try testing.expectEqual(Phase.idle, engine.phase);

    // The engine is reusable: the next run holds again and completes on its answer.
    host.ops.clearRetainingCapacity();
    for (host.payloads.items) |p| testing.allocator.free(p);
    host.payloads.clearRetainingCapacity();
    const next = try runToHold(&host, engine, "again", hello_body);
    try engine.complete(next.id, 0, "");
    try testing.expect(
        std.mem.indexOf(
            u8,
            host.events.items[host.events.items.len - 1],
            "\"type\":\"run.completed\"",
        ) != null,
    );
}

/// The one text block in a golden request that contains `needle`, stored already normalized as
/// the golden's README says, and the notice in it: from `<task-notification>` to its end, without
/// the `<system-reminder>` close of a held notice. The placeholders stay literal, so a notice
/// pushed
/// with them reproduces the golden text.
fn goldenNotice(
    arena: std.mem.Allocator,
    case: []const u8,
    request: []const u8,
    needle: []const u8,
) !struct { text: []const u8, notice: []const u8 } {
    const path = try arena.print("tests/golden/{s}/{s}.json", .{ case, request });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1 << 20));
    const golden = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    var found: ?[]const u8 = null;
    for (golden.object.get("body").?.object.get("messages").?.array.items) |message| {
        for (message.object.get("content").?.array.items) |block| {
            const text = block.object.get("text") orelse continue;
            if (std.mem.find(u8, text.string, needle) == null) continue;
            if (found != null) return error.NeedleNotUnique;
            found = text.string;
        }
    }
    const text = found orelse return error.NeedleMissing;
    const notice = text[std.mem.find(u8, text, "<task-notification>").?..];
    const close = "\n</system-reminder>";
    return .{
        .text = text,
        .notice = if (std.mem.endsWith(
            u8,
            notice,
            close,
        )) notice[0 .. notice.len - close.len] else notice,
    };
}

fn pushNotice(engine: *Engine, notice: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var out: json.Out = .init(&buffer);
    try out.raw("{\"type\":\"notice\",\"text\":");
    try out.string(notice);
    try out.byte('}');
    try engine.command(out.written());
}

const NoticeBody = struct {
    messages: []const struct {
        role: []const u8,
        content: []const struct { type: []const u8, text: ?[]const u8 = null },
    },
};

test "notices queued during a tool round follow its results as one system message" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const golden = try goldenNotice(
        arena.allocator(),
        "claude-direct-bash-background",
        "req-2",
        "<task-notification>",
    );
    // The round's notices join with a blank line, each behind its own preamble.
    const twice = try std.mem.concat(arena.allocator(), u8, &.{ golden.text, "\n\n", golden.text });

    for ([_]struct {
        count: u32,
        want: []const u8,
    }{ .{ .count = 1, .want = golden.text }, .{ .count = 2, .want = twice } }) |case| {
        var host: TestHost = .{ .gpa = testing.allocator };
        defer host.deinit();
        const engine = try Engine.open(testing.allocator, .{}, host.sink());
        defer engine.close();
        try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
        const first = try scriptedReply(
            testing.allocator,
            "",
            &.{.{ "toolu_02Fg", "Bash", "{\"command\":\"sleep 3; echo fg\"}" }},
        );
        defer testing.allocator.free(first);
        try host.serveScript(engine, &.{first}, never);
        var tool_op: u64 = 0;
        for (host.ops.items) |op| if (op.header.kind == .tool) {
            tool_op = op.header.id;
        };
        for (0..case.count) |_| try pushNotice(engine, golden.notice);
        try engine.complete(tool_op, 0, "fg");

        try testing.expectEqual(@as(u32, 2), host.requests.items.len);
        const parsed = try std.json.parseFromSlice(
            NoticeBody,
            testing.allocator,
            requestBody(host.requests.items[1]),
            .{ .ignore_unknown_fields = true },
        );
        defer parsed.deinit();
        const m = parsed.value.messages;
        try testing.expectEqualStrings("tool_result", m[m.len - 2].content[0].type);
        try testing.expectEqualStrings("system", m[m.len - 1].role);
        try testing.expectEqual(@as(u32, 1), m[m.len - 1].content.len);
        try testing.expectEqualStrings(case.want, m[m.len - 1].content[0].text.?);
        // The queue cleared: the next request carries no second copy.
        try testing.expectEqual(@as(u32, 0), engine.notices.items.len);
    }
}

test "notices queued before a hold's answer become one user reminder each and send the next call" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const golden = try goldenNotice(
        arena.allocator(),
        "claude-direct-bash-moved",
        "req-2",
        "<task-notification>",
    );

    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    const hold = try runToHold(&host, engine, "go", hello_body);
    try pushNotice(engine, golden.notice);
    try pushNotice(engine, golden.notice);
    try engine.complete(hold.id, 0, "");

    // The turn did not complete: the notices sent the next model call.
    try testing.expectEqual(Phase.fetching, engine.phase);
    try testing.expectEqual(@as(u32, 2), host.requests.items.len);
    const parsed = try std.json.parseFromSlice(
        NoticeBody,
        testing.allocator,
        requestBody(host.requests.items[1]),
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    const m = parsed.value.messages;
    try testing.expectEqualStrings("assistant", m[m.len - 3].role);
    for (m[m.len - 2 ..]) |message| {
        try testing.expectEqualStrings("user", message.role);
        try testing.expectEqual(@as(u32, 1), message.content.len);
        try testing.expectEqualStrings(golden.text, message.content[0].text.?);
    }

    // The next reply holds again, and an answer with nothing queued completes the turn.
    try engine.complete(engine.waiting, 200, &.{});
    var offset: u32 = 0;
    while (engine.phase == .streaming) {
        const n = @min(engine.limits.read_bytes, hello_body.len - offset);
        try engine.complete(engine.waiting, 0, hello_body[offset..][0..n]);
        offset += n;
    }
    try engine.complete(engine.waiting, 0, "");
    try testing.expect(
        std.mem.indexOf(
            u8,
            host.events.items[host.events.items.len - 1],
            "\"type\":\"run.completed\"",
        ) != null,
    );
}

test "a notice needs a run of the claude harness and fits the request limit" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{ .request_bytes = 16 }, host.sink());
    defer engine.close();
    try testing.expectError(error.NoRun, engine.command("{\"type\":\"notice\",\"text\":\"x\"}"));

    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
    try testing.expectError(error.InvalidCommand, engine.command("{\"type\":\"notice\"}"));
    try testing.expectError(
        error.InvalidCommand,
        engine.command("{\"type\":\"notice\",\"text\":\"\"}"),
    );
    // The queue holds at most 16 bytes in all.
    try engine.command("{\"type\":\"notice\",\"text\":\"0123456789\"}");
    try testing.expectError(
        error.InvalidCommand,
        engine.command("{\"type\":\"notice\",\"text\":\"0123456\"}"),
    );
    try engine.command("{\"type\":\"notice\",\"text\":\"012345\"}");
    try engine.command("{\"type\":\"cancel\"}");

    // A cancelled run's notices are dropped, so the cap starts over, but not for the plain harness.
    try engine.command("{\"type\":\"settings\",\"harness\":\"plain\"}");
    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"go\"}");
    try testing.expectError(
        error.InvalidCommand,
        engine.command("{\"type\":\"notice\",\"text\":\"x\"}"),
    );
    try testing.expectEqual(@as(u32, 0), engine.notices.items.len);
}

fn sendPrompt(engine: *Engine, id: []const u8, text: []const u8, steer: bool) Error!void {
    var buffer: [256]u8 = undefined;
    const command = std.fmt.bufPrint(
        &buffer,
        "{{\"type\":\"send\",\"request_id\":\"{s}\",\"text\":\"{s}\",\"steer\":{}}}",
        .{ id, text, steer },
    ) catch unreachable;
    return engine.command(command);
}

/// The event types of the events from `from` on, each with its request id: `type@id `.
fn eventsSince(host: *TestHost, from: u32, out: []u8) []const u8 {
    var len: u32 = 0;
    for (host.events.items[from..]) |e| {
        const Head = struct { request_id: []const u8, type: []const u8 };
        const head = std.json.parseFromSlice(
            Head,
            testing.allocator,
            e,
            .{ .ignore_unknown_fields = true },
        ) catch unreachable;
        defer head.deinit();
        const written = std.fmt.bufPrint(
            out[len..],
            "{s}@{s} ",
            .{ head.value.type, head.value.request_id },
        ) catch unreachable;
        len += @intCast(written.len);
    }
    return out[0..len];
}

/// Forgets the operations so far, so `runToHold` sees only the next run's.
fn forgetOps(host: *TestHost) void {
    host.ops.clearRetainingCapacity();
    for (host.payloads.items) |p| testing.allocator.free(p);
    host.payloads.clearRetainingCapacity();
}

fn countHolds(host: *const TestHost) u32 {
    var n: u32 = 0;
    for (host.ops.items) |op| n += @intFromBool(op.header.kind == .hold);
    return n;
}

fn countFetches(host: *const TestHost) u32 {
    var n: u32 = 0;
    for (host.ops.items) |op| n += @intFromBool(op.header.kind == .fetch);
    return n;
}

/// Equal JSON values, with object keys in any order.
fn sameJson(a: std.json.Value, b: std.json.Value) bool {
    switch (a) {
        .object => |o| {
            if (b != .object or b.object.count() != o.count()) return false;
            var it = o.iterator();
            while (it.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse return false;
                if (!sameJson(entry.value_ptr.*, other)) return false;
            }
            return true;
        },
        .array => |items| {
            if (b != .array or b.array.items.len != items.items.len) return false;
            for (items.items, b.array.items) |x, y| if (!sameJson(x, y)) return false;
            return true;
        },
        .string => |text| return b == .string and std.mem.eql(u8, text, b.string),
        .bool => |v| return b == .bool and v == b.bool,
        .integer => |v| return b == .integer and v == b.integer,
        .null => return b == .null,
        else => return false,
    }
}

test "a send during a run queues, starts after the run ends, and a resend queues nothing" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"settings\",\"harness\":\"plain\"}");
    const hold = try runToHold(&host, engine, "ping", hello_body);
    const before: u32 = @intCast(host.events.items.len);

    // Q1, Q2: the second prompt waits while the first holds, and the host hears it is queued.
    try sendPrompt(engine, "r2", "again", false);
    try testing.expectEqual(@as(u32, 1), engine.poll());
    try testing.expectEqual(@as(u32, 1), countFetches(&host));
    // Q3: a resend of a waiting, running, or new id with the same prompt changes nothing, and
    // the same id with another prompt is a conflict.
    try sendPrompt(engine, "r2", "again", false);
    try sendPrompt(engine, "ping", "ping", false);
    try testing.expectError(error.Conflict, sendPrompt(engine, "r2", "other", false));
    try testing.expectEqual(@as(u32, 1), countFetches(&host));
    var buffer: [1024]u8 = undefined;
    try testing.expectEqualStrings("queued@r2 ", eventsSince(&host, before, &buffer));

    // The first run completes on its hold, and only then the second starts.
    try engine.complete(hold.id, 0, "");
    try testing.expectEqual(@as(u32, 1), engine.poll());
    try testing.expectEqual(@as(u32, 2), countFetches(&host));
    try testing.expectEqualStrings(
        "queued@r2 run.completed@ping running@r2 input.accepted@r2 run.started@r2 ",
        eventsSince(&host, before, &buffer),
    );
    try host.serveScriptContinue(engine, hello_body);
    try testing.expectEqual(Phase.idle, engine.phase);

    // The second request carries the first turn and then its own prompt.
    const parsed = try std.json.parseFromSlice(
        WireBody,
        testing.allocator,
        requestBody(host.requests.items[1]),
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    const m = parsed.value.messages;
    try testing.expectEqual(@as(u32, 3), m.len);
    try testing.expectEqualStrings("ping", m[0].content[0].text.?);
    try testing.expectEqualStrings("Hello from zeptos.", m[1].content[0].text.?);
    try testing.expectEqualStrings("again", m[2].content[0].text.?);
    // A resend after the request ended still queues nothing.
    try sendPrompt(engine, "r2", "again", false);
    try testing.expectEqual(@as(u32, 0), engine.poll());
    try testing.expectEqual(Phase.idle, engine.phase);
}

test "a replace edits a queued request's prompt once per edit id, and refuses one that is not queued" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"settings\",\"harness\":\"plain\"}");
    const hold = try runToHold(&host, engine, "ping", hello_body);
    try sendPrompt(engine, "r2", "again", false);
    const replace = "{\"type\":\"replace\",\"request_id\":\"r2\",\"edit_id\":\"e1\",\"text\":\"o" ++
        "nce more\"}";
    try engine.command(replace);
    // The same edit again is a no-op, and the edit id with other text a conflict.
    try engine.command(replace);
    try testing.expectError(
        error.Conflict,
        engine.command(
            "{\"type\":\"replace\",\"request_id\":\"r2\",\"edit_id\":\"e1\",\"text\":\"other\"}",
        ),
    );
    try testing.expectError(
        error.NotQueued,
        engine.command(
            "{\"type\":\"replace\",\"request_id\":\"ping\",\"edit_id\":\"e2\",\"text\":\"hi\"}",
        ),
    );
    try testing.expectError(
        error.NotQueued,
        engine.command(
            "{\"type\":\"replace\",\"request_id\":\"none\",\"edit_id\":\"e3\",\"text\":\"hi\"}",
        ),
    );
    try testing.expectError(
        error.InvalidCommand,
        engine.command("{\"type\":\"replace\",\"request_id\":\"r2\",\"text\":\"hi\"}"),
    );
    // The replaced prompt is the request's now, so a resend with the old one conflicts.
    try testing.expectError(error.Conflict, sendPrompt(engine, "r2", "again", false));
    try sendPrompt(engine, "r2", "once more", false);
    try engine.complete(hold.id, 0, "");
    _ = engine.poll();
    try host.serveScriptContinue(engine, hello_body);
    const parsed = try std.json.parseFromSlice(
        WireBody,
        testing.allocator,
        requestBody(host.requests.items[1]),
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    const m = parsed.value.messages;
    try testing.expectEqualStrings("once more", m[m.len - 1].content[0].text.?);
    // Once it ran, its receipt still answers the edit, and a new edit finds it not queued.
    try engine.command(replace);
    try testing.expectError(
        error.NotQueued,
        engine.command(
            "{\"type\":\"replace\",\"request_id\":\"r2\",\"edit_id\":\"e4\",\"text\":\"late\"}",
        ),
    );
}

test "a cancel of a queued request dequeues it, and the next one starts in its place" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"settings\",\"harness\":\"plain\"}");
    const hold = try runToHold(&host, engine, "ping", hello_body);
    try sendPrompt(engine, "r2", "two", false);
    try sendPrompt(engine, "r3", "three", false);
    const before: u32 = @intCast(host.events.items.len);

    // Q6: r2 leaves the queue as cancelled and never runs. A second cancel finds it gone.
    try engine.command("{\"type\":\"cancel\",\"request_id\":\"r2\"}");
    try testing.expectError(
        error.NotQueued,
        engine.command("{\"type\":\"cancel\",\"request_id\":\"r2\"}"),
    );
    try testing.expectError(
        error.NotQueued,
        engine.command("{\"type\":\"steer\",\"request_id\":\"r2\"}"),
    );
    try engine.complete(hold.id, 0, "");
    _ = engine.poll();
    var buffer: [1024]u8 = undefined;
    try testing.expectEqualStrings(
        "result@r2 run.completed@ping running@r3 input.accepted@r3 run.started@r3 ",
        eventsSince(&host, before, &buffer),
    );
    try testing.expect(
        std.mem.endsWith(
            u8,
            host.events.items[before],
            "\"type\":\"result\",\"payload\":{\"status\":\"cancelled\",\"cancelled\":true}}",
        ),
    );

    // A cancel by id of the running request stops it, and the queue is empty after.
    try engine.command("{\"type\":\"cancel\",\"request_id\":\"r3\"}");
    try testing.expect(
        std.mem.indexOf(
            u8,
            host.events.items[host.events.items.len - 1],
            "\"request_id\":\"r3\",\"seq\":",
        ) != null,
    );
    try testing.expect(
        std.mem.indexOf(
            u8,
            host.events.items[host.events.items.len - 1],
            "\"status\":\"cancelled\"",
        ) != null,
    );
    try testing.expectEqual(@as(u32, 0), engine.poll());
    try testing.expectEqual(Phase.idle, engine.phase);
}

test "the queue takes 16 waiting requests and refuses a 17th with queue-full" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"settings\",\"harness\":\"plain\"}");
    _ = try runToHold(&host, engine, "ping", hello_body);
    // Q7: the running request does not count, and the default limit is 16.
    var id_buffer: [8]u8 = undefined;
    for (1..17) |i| try sendPrompt(
        engine,
        try std.fmt.bufPrint(&id_buffer, "q{d}", .{i}),
        "wait",
        false,
    );
    const before: u32 = @intCast(host.events.items.len);
    try testing.expectError(error.QueueFull, sendPrompt(engine, "q17", "wait", false));
    try testing.expectEqual(before, host.events.items.len);
    // Q7: a send with steer that the running turn takes needs no slot.
    try sendPrompt(engine, "q18", "wait", true);
    // A refused id is not recorded, so it can be sent again once a slot frees.
    try engine.command("{\"type\":\"cancel\",\"request_id\":\"q1\"}");
    try sendPrompt(engine, "q17", "other", false);

    // A limit of one refuses the second waiting request.
    var small_host: TestHost = .{ .gpa = testing.allocator };
    defer small_host.deinit();
    const small = try Engine.open(testing.allocator, .{ .queue = 1 }, small_host.sink());
    defer small.close();
    try small.command("{\"type\":\"settings\",\"harness\":\"plain\"}");
    _ = try runToHold(&small_host, small, "ping", hello_body);
    try sendPrompt(small, "a", "wait", false);
    try testing.expectError(error.QueueFull, sendPrompt(small, "b", "wait", false));
}

test "a steer is read at the next model call after a tool round, as the golden records it" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"settings\",\"model\":\"custom-claude\"}");
    try sendPrompt(engine, "r1", "first prompt", false);
    const first = try scriptedReply(
        testing.allocator,
        "",
        &.{
            .{
                "toolu_01Sleep",
                "Bash",
                "{\"command\": \"sleep 3; echo slept\", \"description\": \"Sleep\"}",
            },
        },
    );
    defer testing.allocator.free(first);
    const done = try scriptedReply(testing.allocator, "Done.", &.{});
    defer testing.allocator.free(done);
    // The tool call stays unanswered, as the Bash command sleeps.
    try host.serveScript(engine, &.{first}, never);
    var tool: ?OpHeader = null;
    for (host.ops.items) |op| if (op.header.kind == .tool) {
        tool = op.header;
    };
    const before: u32 = @intCast(host.events.items.len);

    // Sent and steered while the tool runs: the turn accepts it and the request ends steered.
    try sendPrompt(engine, "r2", "steer prompt", false);
    try engine.command("{\"type\":\"steer\",\"request_id\":\"r2\"}");
    // Steering it again answers as steered, and a resend queues nothing.
    try engine.command("{\"type\":\"steer\",\"request_id\":\"r2\"}");
    try sendPrompt(engine, "r2", "steer prompt", true);
    var buffer: [1024]u8 = undefined;
    try testing.expectEqualStrings(
        "queued@r2 input.accepted@r1 result@r2 ",
        eventsSince(&host, before, &buffer),
    );
    try testing.expect(
        std.mem.endsWith(
            u8,
            host.events.items[before + 1],
            "\"payload\":{\"session_id\":\"root\",\"kind\":\"steer\",\"request_id\":\"r2\",\"inp" ++
                "ut\":\"steer prompt\"}}",
        ),
    );
    try testing.expect(
        std.mem.endsWith(
            u8,
            host.events.items[before + 2],
            "\"payload\":{\"status\":\"cancelled\",\"cancelled\":true,\"steered\":true}}",
        ),
    );

    try engine.complete(tool.?.id, 0, "slept");
    try testing.expectEqual(@as(u32, 2), host.requests.items.len);
    try host.serveScriptContinue(engine, done);
    try testing.expectEqual(Phase.idle, engine.phase);
    try testing.expect(
        std.mem.startsWith(
            u8,
            eventsSince(&host, before + 3, &buffer),
            "tool.result@r1 run.steered@r1 assistant.delta@r1 ",
        ),
    );
    try testing.expect(
        std.mem.endsWith(
            u8,
            host.events.items[before + 4],
            "\"payload\":{\"steer_index\":1,\"instruction_bytes\":12,\"message_id\":\"r2\"}}",
        ),
    );
    // The steered request never runs on its own: one turn, two model calls.
    try testing.expectEqual(@as(u32, 2), host.requests.items.len);

    // The second call ends with the tool result and then the steer, each as the golden records.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const golden_bytes = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        "tests/golden/claude-tui-steer/req-1.json",
        arena,
        .limited(1 << 20),
    );
    const golden = try std.json.parseFromSliceLeaky(std.json.Value, arena, golden_bytes, .{});
    const theirs = golden.object.get("body").?.object.get("messages").?.array.items;
    const ours = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        requestBody(host.requests.items[1]),
        .{},
    )).object.get("messages").?.array.items;
    try testing.expectEqual(theirs.len, ours.len);
    for (theirs[theirs.len - 3 ..], ours[ours.len - 3 ..]) |t, o| try testing.expect(
        sameJson(t, o),
    );
}

test "steers end a hold and go into the next call, in order" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"settings\",\"harness\":\"plain\"}");
    const hold = try runToHold(&host, engine, "ping", hello_body);

    // Q5: a steer ends the hold at once, so the turn sends another call with it.
    try sendPrompt(engine, "r2", "also this", true);
    try testing.expectEqual(@as(u32, 2), countFetches(&host));
    try testing.expectEqual(Phase.fetching, engine.phase);
    // A steer during that call waits for it, then ends the next hold before it asks the host.
    try sendPrompt(engine, "r3", "and this", true);
    try engine.complete(hold.id, 0, "");
    try testing.expectEqual(@as(u32, 2), countFetches(&host));
    const holds_before = countHolds(&host);
    try host.serveScriptContinue(engine, hello_body);
    try testing.expectEqual(holds_before, countHolds(&host));
    try testing.expectEqual(@as(u32, 3), countFetches(&host));
    try host.serveScriptContinue(engine, hello_body);
    try testing.expectEqual(Phase.idle, engine.phase);
    try testing.expect(
        std.mem.indexOf(u8, host.events.items[host.events.items.len - 1], "run.completed") != null,
    );
    const parsed = try std.json.parseFromSlice(
        WireBody,
        testing.allocator,
        requestBody(host.requests.items[2]),
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    const m = parsed.value.messages;
    try testing.expectEqual(@as(u32, 5), m.len);
    try testing.expectEqualStrings("also this", m[2].content[0].text.?);
    try testing.expectEqualStrings("and this", m[4].content[0].text.?);
    try testing.expectEqualStrings("user", m[4].role);
}

/// The script every journal test runs: the prompt `go`, a Bash call `echo hi` that answers `hi`,
/// then `Done.`, under the claude harness.
const JournalScript = struct {
    first: []u8,
    second: []u8,

    fn init() !JournalScript {
        const first = try scriptedReply(
            testing.allocator,
            "",
            &.{.{ "t1", "Bash", "{\"command\":\"echo hi\"}" }},
        );
        errdefer testing.allocator.free(first);
        return .{ .first = first, .second = try scriptedReply(testing.allocator, "Done.", &.{}) };
    }

    fn deinit(self: JournalScript) void {
        testing.allocator.free(self.first);
        testing.allocator.free(self.second);
    }
};

/// Opens an engine on `host` with the claude harness, the date `date`, and `journal` set.
fn openJournaled(host: *TestHost, date: []const u8) !*Engine {
    host.journal = true;
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    errdefer engine.close();
    var buffer: [256]u8 = undefined;
    try engine.command(
        try std.fmt.bufPrint(
            &buffer,
            "{{\"type\":\"settings\",\"workdir\":\"/w\",\"date\":\"{s}\",\"session_id\":\"s1\"," ++
                "\"journal\":true}}",
            .{date},
        ),
    );
    return engine;
}

/// The stored records as type, step, and kind: `I0m` is the intent of step 0, a model call, and
/// `X`, `R`, and `F` are interrupted, result, and finished. `Ks` and `Kd` name a request that was
/// steered or dequeued.
fn storedRecords(stored: []const []const u8, out: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(out);
    for (stored) |payload| {
        if (payload[12] == request_record) {
            w.writeAll(switch (payload[13]) {
                0 => "Ks ",
                1 => "Kd ",
                else => "Kq ",
            }) catch unreachable;
            continue;
        }
        const r = decodeRecord(payload[0..16]).?;
        const t: u8 = switch (r.type) {
            .intent => 'I',
            .result => 'R',
            .interrupted => 'X',
            .finished => 'F',
            .cancelling => 'C',
        };
        w.print("{c}{d}", .{ t, r.step }) catch unreachable;
        if (r.type != .finished) w.writeByte(@tagName(r.kind)[0]) catch unreachable;
        w.writeByte(' ') catch unreachable;
    }
    return w.buffered();
}

/// The `resume` command for `stored`, as a host builds it.
fn resumeCommand(stored: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"type\":\"resume\",\"entries\":[");
    for (stored, 0..) |payload, i| {
        try out.writer.writeAll(if (i == 0) "\"" else ",\"");
        try std.base64.standard.Encoder.encodeWriter(&out.writer, payload);
        try out.writer.writeByte('"');
    }
    try out.writer.writeAll("]}");
    return out.toOwnedSlice();
}

/// Runs the journal script until the store holds `crash_at` records, as a process killed there
/// leaves it, and returns a host whose store holds them. The tool call answers with `answer`.
fn crashAt(
    crash_at: ?u32,
    answer: *const fn (OpHeader, []const u8) ?TestHost.ToolAnswer,
) !TestHost {
    const script: JournalScript = try .init();
    defer script.deinit();
    var host: TestHost = .{ .gpa = testing.allocator, .crash_at = crash_at };
    errdefer host.deinit();
    const engine = try openJournaled(&host, "2026-11-18");
    defer engine.close();
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
    try host.serveScript(engine, &.{ script.first, script.second }, answer);
    return host;
}

/// Opens a second engine, as a restarted process does, resumes it from `stored`, and serves it
/// the rest of the script from its second reply.
fn resumeFrom(host: *TestHost, stored: []const []const u8, date: []const u8) !*Engine {
    const script: JournalScript = try .init();
    defer script.deinit();
    const engine = try openJournaled(host, date);
    errdefer engine.close();
    const command = try resumeCommand(stored);
    defer testing.allocator.free(command);
    try engine.command(command);
    try host.serveScript(engine, &.{script.second}, echoTool);
    return engine;
}

/// The second request of an unjournaled run of the script: what a resumed turn must send.
fn ephemeralSecondRequest() ![]u8 {
    const script: JournalScript = try .init();
    defer script.deinit();
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command(
        "{\"type\":\"settings\",\"workdir\":\"/w\",\"date\":\"2026-11-18\",\"session_id\":\"s1\"}",
    );
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
    try host.serveScript(engine, &.{ script.first, script.second }, echoTool);
    return testing.allocator.dupe(u8, host.requests.items[1]);
}

test "a journaled turn stores a record before each step acts and sends what an unjournaled one sends" {
    var host = try crashAt(null, echoTool);
    defer host.deinit();
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "I0m R0m I1e R1e I2m R2m F3 ",
        storedRecords(host.stored.items, &buffer),
    );
    // J3: the tool went out once its intent was the third record stored.
    try testing.expectEqualSlices(u32, &.{3}, host.stored_at_tool.items);
    const second = try ephemeralSecondRequest();
    defer testing.allocator.free(second);
    try testing.expectEqualStrings(second, host.requests.items[1]);
    var types: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "input.accepted run.started tool.call tool.result assistant.delta assistant.message " ++
            "run.completed ",
        host.eventTypes(&types),
    );
    // The tool step's payload is its status and text, and its input digest covers the call.
    const tool_result = host.stored.items[3];
    try testing.expectEqualStrings("\x00hi", tool_result[16..]);
    // FNV-1a 64 of `{"id":"t1","name":"Bash","input":{"command":"echo hi"}}`, computed by hand
    // outside Zig: offset basis 0xcbf29ce484222325, prime 0x100000001b3, xor then multiply.
    try testing.expectEqual(0x6294535b9df96ccb, decodeRecord(tool_result[0..16]).?.input);
}

test "a crash before the tool's intent is stored runs it once on resume" {
    var crashed = try crashAt(2, echoTool);
    defer crashed.deinit();
    // The reply was stored, and the intent after it was not, so the tool never ran.
    try testing.expectEqual(@as(u32, 0), crashed.stored_at_tool.items.len);
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    for (crashed.stored.items) |p| try host.stored.append(
        testing.allocator,
        try testing.allocator.dupe(u8, p),
    );
    const engine = try resumeFrom(&host, crashed.stored.items, "2026-11-18");
    defer engine.close();
    // J5: the stored reply replays without a model call, and the tool runs once its intent is
    // stored.
    try testing.expectEqualSlices(u32, &.{3}, host.stored_at_tool.items);
    try testing.expectEqual(@as(u32, 1), host.requests.items.len);
    const second = try ephemeralSecondRequest();
    defer testing.allocator.free(second);
    try testing.expectEqualStrings(second, host.requests.items[0]);
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "I0m R0m I1e R1e I2m R2m F3 ",
        storedRecords(host.stored.items, &buffer),
    );
    var types: [512]u8 = undefined;
    // The stored reply has no text, so its replay emits nothing.
    try testing.expectEqualStrings(
        "running input.accepted run.started tool.call tool.result assistant.delta " ++
            "assistant.message run.completed ",
        host.eventTypes(&types),
    );
}

test "a crash after the tool's intent ends it interrupted with the crash text, never run again" {
    var crashed = try crashAt(null, never);
    defer crashed.deinit();
    var buffer: [256]u8 = undefined;
    // The tool went out after its intent was stored, and the process died before it answered.
    try testing.expectEqualStrings("I0m R0m I1e ", storedRecords(crashed.stored.items, &buffer));
    try testing.expectEqualSlices(u32, &.{3}, crashed.stored_at_tool.items);
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    for (crashed.stored.items) |p| try host.stored.append(
        testing.allocator,
        try testing.allocator.dupe(u8, p),
    );
    const engine = try resumeFrom(&host, crashed.stored.items, "2026-11-18");
    defer engine.close();
    // J4: no tool operation, and the model reads the crash text as an error result.
    try testing.expectEqual(@as(u32, 0), host.stored_at_tool.items.len);
    try testing.expectEqualStrings(
        "I0m R0m I1e X1e I2m R2m F3 ",
        storedRecords(host.stored.items, &buffer),
    );
    try testing.expectEqual(@as(u32, 1), host.requests.items.len);
    const parsed = try std.json.parseFromSlice(
        WireBody,
        testing.allocator,
        requestBody(host.requests.items[0]),
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    const result = parsed.value.messages[parsed.value.messages.len - 1].content[0];
    try testing.expectEqualStrings("t1", result.tool_use_id.?);
    try testing.expectEqualStrings(
        "The host crashed while this tool call ran, so its outcome is unknown. Check what it " ++
            "did before you run it again.",
        result.content.?,
    );
    try testing.expectEqual(true, result.is_error.?);
    var types: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "running input.accepted run.started tool.result assistant.delta assistant.message " ++
            "run.completed ",
        host.eventTypes(&types),
    );

    // A second crash before the next model call replays the interrupted outcome.
    var again: TestHost = .{ .gpa = testing.allocator };
    defer again.deinit();
    const resumed = try resumeFrom(&again, host.stored.items[0..4], "2026-11-18");
    defer resumed.close();
    try testing.expectEqual(@as(u32, 0), again.stored_at_tool.items.len);
    try testing.expectEqualStrings(host.requests.items[0], again.requests.items[0]);
}

test "a crash after the tool's outcome replays it, and the stored prompt is sent, not a new one" {
    var crashed = try crashAt(4, echoTool);
    defer crashed.deinit();
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    // The restarted process runs on another day, and the prompt keeps the first day's date.
    const engine = try resumeFrom(&host, crashed.stored.items, "2026-11-19");
    defer engine.close();
    try testing.expectEqual(@as(u32, 0), host.stored_at_tool.items.len);
    try testing.expectEqual(@as(u32, 1), host.requests.items.len);
    const second = try ephemeralSecondRequest();
    defer testing.allocator.free(second);
    try testing.expectEqualStrings(second, host.requests.items[0]);
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("I2m R2m F3 ", storedRecords(host.stored.items, &buffer));
}

/// The script every batch journal test runs: the prompt `go`, one reply with the Bash calls `a`
/// (`echo a`) and `b` (`echo b`), then `Done.`, under the claude harness with parallel tools, so
/// both calls form one batch.
const BatchScript = struct {
    first: []u8,
    second: []u8,

    fn init() !BatchScript {
        const first = try scriptedReply(
            testing.allocator,
            "",
            &.{
                .{ "a", "Bash", "{\"command\":\"echo a\"}" },
                .{ "b", "Bash", "{\"command\":\"echo b\"}" },
            },
        );
        errdefer testing.allocator.free(first);
        return .{ .first = first, .second = try scriptedReply(testing.allocator, "Done.", &.{}) };
    }

    fn deinit(self: BatchScript) void {
        testing.allocator.free(self.first);
        testing.allocator.free(self.second);
    }

    /// Opens an engine on `host` with parallel tools, and `journal` unless `ephemeral`.
    fn open(host: *TestHost, ephemeral: bool) !*Engine {
        host.journal = !ephemeral;
        const engine = try Engine.open(testing.allocator, .{}, host.sink());
        errdefer engine.close();
        var buffer: [256]u8 = undefined;
        try engine.command(
            try std.fmt.bufPrint(
                &buffer,
                "{{\"type\":\"settings\",\"workdir\":\"/w\",\"date\":\"2026-11-18\",\"session_id" ++
                    "\":\"s1\",\"parallel_tools\":true,\"journal\":{}}}",
                .{!ephemeral},
            ),
        );
        return engine;
    }

    /// Runs the script once, as a process that answers each call with `answer` and is then
    /// killed, and returns the host with its requests and the records its store holds.
    fn run(
        ephemeral: bool,
        answer: *const fn (OpHeader, []const u8) ?TestHost.ToolAnswer,
    ) !TestHost {
        const script: BatchScript = try .init();
        defer script.deinit();
        var host: TestHost = .{ .gpa = testing.allocator };
        errdefer host.deinit();
        const engine = try open(&host, ephemeral);
        defer engine.close();
        try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
        try host.serveScript(engine, &.{ script.first, script.second }, answer);
        return host;
    }

    /// Resumes a restarted process from what `crashed` stored and serves it `Done.`.
    fn resumeFrom(host: *TestHost, crashed: *const TestHost) !*Engine {
        const script: BatchScript = try .init();
        defer script.deinit();
        for (crashed.stored.items) |p| try host.stored.append(
            testing.allocator,
            try testing.allocator.dupe(u8, p),
        );
        const engine = try open(host, false);
        errdefer engine.close();
        const command = try resumeCommand(crashed.stored.items);
        defer testing.allocator.free(command);
        try engine.command(command);
        try host.serveScript(engine, &.{script.second}, echoTool);
        return engine;
    }
};

fn answerBatch(header: OpHeader, payload: []const u8) ?TestHost.ToolAnswer {
    if (header.kind != .tool) return null;
    if (std.mem.indexOf(u8, payload, "\"id\":\"a\"") != null) return .{ .status = 0, .text = "a" };
    return .{ .status = 0, .text = "b" };
}

fn answerOnlyB(header: OpHeader, payload: []const u8) ?TestHost.ToolAnswer {
    if (std.mem.indexOf(u8, payload, "\"id\":\"a\"") != null) return null;
    return answerBatch(header, payload);
}

/// The text and error flag of each tool result in the last message of `request`.
fn batchResults(request: []const u8, out: []u8) ![]const u8 {
    const parsed = try std.json.parseFromSlice(
        WireBody,
        testing.allocator,
        requestBody(request),
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    var w: std.Io.Writer = .fixed(out);
    for (parsed.value.messages[parsed.value.messages.len - 1].content) |block| {
        try w.print(
            "{s}={s}{s} ",
            .{ block.tool_use_id.?, block.content.?, if (block.is_error.?) " (error)" else "" },
        );
    }
    return w.buffered();
}

test "a journaled batch begins every intent at once and runs each call once its own intent is stored" {
    var host = try BatchScript.run(false, answerBatch);
    defer host.deinit();
    var buffer: [256]u8 = undefined;
    // J9: both intents went out together, call b's with offset 1 in its batch.
    try testing.expectEqualStrings(
        "I0m R0m I1e I2e R1e R2e I3m R3m F4 ",
        storedRecords(host.stored.items, &buffer),
    );
    try testing.expectEqual(@as(u16, 1), decodeRecord(host.stored.items[3][0..16]).?.offset);
    // J3: call a went out once its intent was the third record stored, before b's intent was.
    try testing.expectEqualSlices(u32, &.{ 3, 4 }, host.stored_at_tool.items);
    // Both calls ran before either answered: b went out before a's result was made.
    var kinds: [64]u8 = undefined;
    var n: u32 = 0;
    for (host.ops.items) |op| if (op.header.kind == .tool or op.header.kind == .store) {
        kinds[n] = if (op.header.kind == .tool) 't' else 's';
        n += 1;
    };
    try testing.expectEqualStrings("sstt", kinds[2..6]);
    // The requests are those of the same run without a journal.
    var ephemeral = try BatchScript.run(true, answerBatch);
    defer ephemeral.deinit();
    try testing.expectEqual(@as(u32, 2), host.requests.items.len);
    for (ephemeral.requests.items, host.requests.items) |want, got| try testing.expectEqualStrings(
        want,
        got,
    );
    try testing.expectEqualStrings("a=a b=b ", try batchResults(host.requests.items[1], &buffer));
}

test "a resumed model call that is cancelled keeps the tool results in history once" {
    // Found by `bindings/zig/sim/engine.zig` (seed 63): the finished record stored the segments the model
    // step's intent already held, so the next resume sent the tool results twice.
    var crashed = try crashAt(5, echoTool);
    defer crashed.deinit();
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "I0m R0m I1e R1e I2m ",
        storedRecords(crashed.stored.items, &buffer),
    );
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    for (crashed.stored.items) |p| try host.stored.append(
        testing.allocator,
        try testing.allocator.dupe(u8, p),
    );
    {
        const engine = try openJournaled(&host, "2026-11-18");
        defer engine.close();
        const command = try resumeCommand(crashed.stored.items);
        defer testing.allocator.free(command);
        try engine.command(command);
        // The model call goes out again, and is cancelled before it replies.
        _ = engine.poll();
        try testing.expectEqual(OpKind.fetch, host.ops.items[host.ops.items.len - 1].header.kind);
        try engine.command("{\"type\":\"cancel\"}");
        var answered: u32 = 0;
        while (answered < host.ops.items.len) : (answered += 1) {
            const op = host.ops.items[answered].header;
            if (op.kind == .store) _ = try host.store(engine, op, host.payloads.items[answered]);
        }
        try testing.expectEqualStrings(
            "I0m R0m I1e R1e I2m C3m R2m F3 ",
            storedRecords(host.stored.items, &buffer),
        );
    }
    // A later process resumes the finished turn and sends the next prompt after it.
    var next: TestHost = .{ .gpa = testing.allocator };
    defer next.deinit();
    for (host.stored.items) |p| try next.stored.append(
        testing.allocator,
        try testing.allocator.dupe(u8, p),
    );
    const engine = try openJournaled(&next, "2026-11-18");
    defer engine.close();
    const command = try resumeCommand(host.stored.items);
    defer testing.allocator.free(command);
    try engine.command(command);
    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"again\"}");
    const script: JournalScript = try .init();
    defer script.deinit();
    try next.serveScript(engine, &.{script.second}, echoTool);
    const parsed = try std.json.parseFromSlice(
        WireBody,
        testing.allocator,
        requestBody(next.requests.items[0]),
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    var results: u32 = 0;
    for (parsed.value.messages) |m| for (m.content) |block| {
        if (block.tool_use_id) |id| results += @intFromBool(std.mem.eql(u8, id, "t1"));
    };
    try testing.expectEqual(1, results);
}

test "a crash with both calls of a batch in flight ends each interrupted on resume" {
    // The process dies with both calls running, as parallel tools leave them.
    var crashed = try BatchScript.run(false, never);
    defer crashed.deinit();
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "I0m R0m I1e I2e ",
        storedRecords(crashed.stored.items, &buffer),
    );
    try testing.expectEqualSlices(u32, &.{ 3, 4 }, crashed.stored_at_tool.items);
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try BatchScript.resumeFrom(&host, &crashed);
    defer engine.close();
    // J4, J9: each call gets its own interrupted record and never runs again.
    try testing.expectEqual(@as(u32, 0), host.stored_at_tool.items.len);
    try testing.expectEqualStrings(
        "I0m R0m I1e I2e X1e X2e I3m R3m F4 ",
        storedRecords(host.stored.items, &buffer),
    );
    try testing.expectEqual(@as(u32, 1), host.requests.items.len);
    const text = "The host crashed while this tool call ran, so its outcome is unknown. Check " ++
        "what it did before you run it again.";
    try testing.expectEqualStrings(
        "a=" ++ text ++ " (error) b=" ++ text ++ " (error) ",
        try batchResults(host.requests.items[0], &buffer),
    );
}

test "a crash after one call of a batch replays its result and ends the other interrupted" {
    // Call b answered and its result was stored, and a still ran when the process died.
    var crashed = try BatchScript.run(false, answerOnlyB);
    defer crashed.deinit();
    var buffer: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "I0m R0m I1e I2e R2e ",
        storedRecords(crashed.stored.items, &buffer),
    );
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try BatchScript.resumeFrom(&host, &crashed);
    defer engine.close();
    // J5: b replays without running, and a reads interrupted.
    try testing.expectEqual(@as(u32, 0), host.stored_at_tool.items.len);
    try testing.expectEqualStrings(
        "I0m R0m I1e I2e R2e X1e I3m R3m F4 ",
        storedRecords(host.stored.items, &buffer),
    );
    try testing.expectEqualStrings(
        "a=The host crashed while this tool call ran, so its outcome is unknown. Check what it " ++
            "did before you run it again. (error) b=b ",
        try batchResults(host.requests.items[0], &buffer),
    );
}

test "a crash after the finished record restores history and writes no second finished record" {
    var crashed = try crashAt(null, echoTool);
    defer crashed.deinit();
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    host.journal = true;
    const engine = try openJournaled(&host, "2026-11-18");
    defer engine.close();
    const command = try resumeCommand(crashed.stored.items);
    defer testing.allocator.free(command);
    try engine.command(command);
    // J7: the turn ended in the log, so nothing runs and nothing is stored.
    try testing.expectEqual(@as(u32, 0), engine.poll());
    try testing.expectEqual(Phase.idle, engine.phase);
    try testing.expectEqual(@as(u32, 0), host.events.items.len);
    try testing.expectEqual(@as(u32, 4), engine.history.items.len);
    // A resend of the restored request queues nothing, and a new prompt follows the whole turn.
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
    try testing.expectEqual(@as(u32, 0), engine.poll());
    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"next\"}");
    try host.serve(engine, 200, hello_body, 1 << 20);
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("I0m R0m F1 ", storedRecords(host.stored.items, &buffer));
    const parsed = try std.json.parseFromSlice(
        WireBody,
        testing.allocator,
        requestBody(host.requests.items[0]),
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    // The first prompt's segment holds the harness's two messages, then the turn and the prompt.
    const m = parsed.value.messages;
    try testing.expectEqual(@as(u32, 6), m.len);
    try testing.expectEqualStrings("tool_use", m[2].content[0].type);
    try testing.expectEqualStrings("hi", m[3].content[0].content.?);
    try testing.expectEqualStrings("Done.", m[4].content[0].text.?);
    // The first prompt's harness preamble is not written again for the second.
    try testing.expectEqual(@as(u32, 1), m[5].content.len);
    try testing.expectEqualStrings("next", m[5].content[0].text.?);
}

test "a steered and a dequeued request stay known after a restart, so their resends queue nothing" {
    const script: JournalScript = try .init();
    defer script.deinit();
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const first = try openJournaled(&host, "2026-11-18");
    defer first.close();
    try first.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
    try first.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"also\"}");
    try first.command("{\"type\":\"send\",\"request_id\":\"r3\",\"text\":\"later\"}");
    try first.command("{\"type\":\"steer\",\"request_id\":\"r2\"}");
    try first.command("{\"type\":\"cancel\",\"request_id\":\"r3\"}");
    // The four request records went out with the commands, before any of the turn's: r2 and r3
    // queued, then steered and dequeued.
    for (host.ops.items, host.payloads.items) |op, payload| if (op.header.kind == .store) {
        try testing.expect(try host.store(first, op.header, payload));
    };
    try host.serveScript(first, &.{ script.first, script.second }, echoTool);
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "Kq Kq Ks Kd I0m R0m I1e R1e I2m R2m F3 ",
        storedRecords(host.stored.items, &buffer),
    );

    // A restart from the store: a resend of either id with its prompt queues nothing and ends
    // nothing, and one with another prompt conflicts, as before the restart.
    var again: TestHost = .{ .gpa = testing.allocator };
    defer again.deinit();
    const engine = try openJournaled(&again, "2026-11-18");
    defer engine.close();
    const command = try resumeCommand(host.stored.items);
    defer testing.allocator.free(command);
    try engine.command(command);
    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"also\"}");
    try engine.command("{\"type\":\"send\",\"request_id\":\"r3\",\"text\":\"later\"}");
    try engine.command(
        "{\"type\":\"send\",\"request_id\":\"r3\",\"text\":\"later\",\"steer\":true}",
    );
    try testing.expectEqual(@as(u32, 0), engine.poll());
    try testing.expectEqual(@as(u32, 0), again.events.items.len);
    try testing.expectError(
        error.Conflict,
        engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"other\"}"),
    );
    try testing.expect(engine.knows("r3"));

    // A record that names no request, or carries more than its two fields, is corrupt.
    for ([_][]const u8{ "\x00\x00\x00\x00", "\x02\x00\x00\x00r9\x01\x00\x00\x00x\x00" }) |payload| {
        var record: [16]u8 = @splat(0);
        record[12] = request_record;
        const bytes = try std.mem.concat(testing.allocator, u8, &.{ &record, payload });
        defer testing.allocator.free(bytes);
        var corrupt: TestHost = .{ .gpa = testing.allocator };
        defer corrupt.deinit();
        const refused = try openJournaled(&corrupt, "2026-11-18");
        defer refused.close();
        const bad = try resumeCommand(&.{bytes});
        defer testing.allocator.free(bad);
        try testing.expectError(error.Corrupt, refused.command(bad));
    }
}

test "a move reorders the queue, and a restart reads the moved order" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const first = try openJournaled(&host, "2026-11-18");
    defer first.close();
    try first.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
    for ([_][]const u8{ "r2", "r3", "r4" }) |id| try sendPrompt(first, id, id, false);
    try first.command("{\"type\":\"move\",\"request_id\":\"r4\",\"before\":\"r2\"}");
    // The same move again changes nothing.
    try first.command("{\"type\":\"move\",\"request_id\":\"r4\",\"before\":\"r2\"}");
    try first.command("{\"type\":\"move\",\"request_id\":\"r2\"}");
    try expectQueue(first, &.{ "r4", "r3", "r2" });
    // The running request, an unknown one, and a move before either are not queued.
    try testing.expectError(error.NotQueued, first.command("{\"type\":\"move\",\"request_id\":\"r1\"}"));
    try testing.expectError(error.NotQueued, first.command("{\"type\":\"move\",\"request_id\":\"r9\"}"));
    try testing.expectError(
        error.NotQueued,
        first.command("{\"type\":\"move\",\"request_id\":\"r2\",\"before\":\"r1\"}"),
    );
    // An edit stores the queue again, and keeps the moved order across a restart too.
    try first.command("{\"type\":\"replace\",\"request_id\":\"r3\",\"edit_id\":\"e1\",\"text\":\"edited\"}");
    for (host.ops.items, host.payloads.items) |op, payload| if (op.header.kind == .store) {
        try testing.expect(try host.store(first, op.header, payload));
    };

    var again: TestHost = .{ .gpa = testing.allocator };
    defer again.deinit();
    const engine = try openJournaled(&again, "2026-11-18");
    defer engine.close();
    const command = try resumeCommand(host.stored.items);
    defer testing.allocator.free(command);
    try engine.command(command);
    // r1's turn stored nothing, so the moved queue's head starts, and the rest wait in order.
    try testing.expectEqualStrings("r4", engine.requests.items[engine.inbox.running].id);
    try expectQueue(engine, &.{ "r3", "r2" });
    try testing.expectEqualStrings("edited", engine.requests.items[engine.findRequest("r3").?].text);
}

fn expectQueue(engine: *const Engine, ids: []const []const u8) !void {
    const queued = engine.inbox.queue[0..engine.inbox.queued];
    try testing.expectEqual(ids.len, queued.len);
    for (ids, queued) |id, known| try testing.expectEqualStrings(id, engine.requests.items[known].id);
}

test "a queued request keeps its files across a restart, and a resend without them conflicts" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const first = try openJournaled(&host, "2026-11-18");
    defer first.close();
    const with_files = "{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"look\"," ++
        "\"attachments\":[{\"media_type\":\"image/png\",\"data\":\"iVBORw==\"}]}";
    try first.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
    try first.command(with_files);
    for (host.ops.items, host.payloads.items) |op, payload| if (op.header.kind == .store) {
        try testing.expect(try host.store(first, op.header, payload));
    };

    var again: TestHost = .{ .gpa = testing.allocator };
    defer again.deinit();
    const engine = try openJournaled(&again, "2026-11-18");
    defer engine.close();
    const command = try resumeCommand(host.stored.items);
    defer testing.allocator.free(command);
    try engine.command(command);
    try engine.command(with_files);
    try testing.expectError(
        error.Conflict,
        engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"look\"}"),
    );
    const held = engine.requests.items[engine.findRequest("r2").?];
    var files: [attachments.max_count]attachments.Attachment = undefined;
    const list = try attachments.decode(held.files, &files);
    try testing.expectEqual(1, list.len);
    try testing.expectEqualStrings("iVBORw==", list[0].data);

    // An unknown media type, data that is not base64, and 21 files are refused.
    const png = "{\"media_type\":\"image/png\",\"data\":\"iVBORw==\"}";
    for ([_][]const u8{
        "[{\"media_type\":\"image/svg+xml\",\"data\":\"iVBORw==\"}]",
        "[{\"media_type\":\"image/png\",\"data\":\"iVBORw=\"}]",
        comptime many: {
            var json_list: []const u8 = "[" ++ png;
            for (0..attachments.max_count) |_| json_list = json_list ++ "," ++ png;
            break :many json_list ++ "]";
        },
    }) |list_json| {
        const bad = try std.mem.concat(testing.allocator, u8, &.{
            "{\"type\":\"send\",\"request_id\":\"r9\",\"text\":\"x\",\"attachments\":",
            list_json,
            "}",
        });
        defer testing.allocator.free(bad);
        try testing.expectError(error.InvalidCommand, engine.command(bad));
    }
}

test "a failed store stops the engine without an end, and the resumed session ends the request once" {
    const script: JournalScript = try .init();
    defer script.deinit();
    // Each store from the first to the finished record fails in turn.
    for (0..5) |fail_at| {
        var host: TestHost = .{ .gpa = testing.allocator, .fail_at = @intCast(fail_at) };
        defer host.deinit();
        const first = try openJournaled(&host, "2026-11-18");
        defer first.close();
        try first.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
        try host.serveScript(first, &.{ script.first, script.second }, echoTool);
        try testing.expectEqual(@as(u32, 0), first.poll());
        try testing.expectEqualStrings("the journal store failed: disk full", first.broken.?);
        try testing.expectError(
            error.InvalidCommand,
            first.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"next\"}"),
        );
        for (host.events.items) |e| {
            try testing.expect(std.mem.indexOf(u8, e, "\"type\":\"run.completed\"") == null);
            try testing.expect(std.mem.indexOf(u8, e, "\"type\":\"run.failed\"") == null);
        }

        var again: TestHost = .{ .gpa = testing.allocator };
        defer again.deinit();
        const engine = try resumeFrom(&again, host.stored.items, "2026-11-18");
        defer engine.close();
        var ends: u32 = 0;
        for (again.events.items) |e| ends += @intFromBool(
            std.mem.indexOf(u8, e, "\"type\":\"run.completed\"") != null,
        );
        // Without its first intent the request is in no record, and is forgotten as a queued
        // request is in a crash.
        try testing.expectEqual(@as(u32, @intFromBool(fail_at > 0)), ends);
    }
}

test "a record made for other input fails the turn, and the session takes no more turns" {
    var crashed = try crashAt(null, never);
    defer crashed.deinit();
    // The stored reply asks for `echo HI`, and the tool's intent was made for `echo hi`.
    const reply = crashed.stored.items[1];
    const at = std.mem.indexOf(u8, reply, "echo hi").?;
    reply[at + 5] = 'H';
    reply[at + 6] = 'I';
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try resumeFrom(&host, crashed.stored.items, "2026-11-18");
    defer engine.close();
    // J6: no tool runs, no model call goes out, and nothing is appended.
    try testing.expectEqual(@as(u32, 0), host.stored_at_tool.items.len);
    try testing.expectEqual(@as(u32, 0), host.requests.items.len);
    try testing.expectEqual(@as(u32, 0), host.stored.items.len);
    try expectFailure(
        "the journal recorded step 1 of this turn for other input",
        host.events.items[host.events.items.len - 1],
    );
    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"next\"}");
    try testing.expectEqual(@as(u32, 0), engine.poll());
    try expectFailure(
        "the journal recorded step 1 of this turn for other input",
        host.events.items[host.events.items.len - 1],
    );

    // A model step whose stored reply was made for another conversation fails at step 0.
    var other = try crashAt(2, echoTool);
    defer other.deinit();
    const prompt = other.stored.items[0];
    const go = std.mem.lastIndexOf(u8, prompt, "\"text\":\"go\"").?;
    prompt[go + 8] = 'G';
    var refused: TestHost = .{ .gpa = testing.allocator };
    defer refused.deinit();
    const first = try resumeFrom(&refused, other.stored.items, "2026-11-18");
    defer first.close();
    try testing.expectEqual(@as(u32, 0), refused.requests.items.len);
    try expectFailure(
        "the journal recorded step 0 of this turn for other input",
        refused.events.items[refused.events.items.len - 1],
    );
}

/// The script every journaled compaction test runs under the plain harness with a limit of 50:
/// the prompt `go`, a Bash call whose reply counts 45 input and 7 output tokens, which reach it,
/// a summary by the prompt path, then `Done.`, whose 12 tokens do not.
const CompactScript = struct {
    bodies: [3][]u8,

    fn init() !CompactScript {
        const call = try scriptedReply(
            testing.allocator,
            "",
            &.{.{ "t1", "Bash", "{\"command\":\"echo hi\"}" }},
        );
        defer testing.allocator.free(call);
        const first = try std.mem.replaceOwned(
            u8,
            testing.allocator,
            call,
            "\"input_tokens\":5",
            "\"input_tokens\":45",
        );
        errdefer testing.allocator.free(first);
        const summary = try scriptedReply(testing.allocator, "<summary>S</summary>", &.{});
        errdefer testing.allocator.free(summary);
        return .{
            .bodies = .{ first, summary, try scriptedReply(testing.allocator, "Done.", &.{}) },
        };
    }

    fn deinit(self: CompactScript) void {
        for (self.bodies) |b| testing.allocator.free(b);
    }

    /// Opens an engine on `host` with `journal` as given.
    fn open(host: *TestHost, journaled: bool) !*Engine {
        host.journal = journaled;
        const engine = try Engine.open(testing.allocator, .{}, host.sink());
        errdefer engine.close();
        var buffer: [256]u8 = undefined;
        try engine.command(
            try std.fmt.bufPrint(
                &buffer,
                "{{\"type\":\"settings\",\"harness\":\"plain\",\"session_id\":\"s1\",\"context_w" ++
                    "indow_tokens\":1000,\"auto_compact_token_limit\":50,\"journal\":{}}}",
                .{journaled},
            ),
        );
        return engine;
    }
};

test "a journaled compaction stores one summary step, and every crash in it resumes the history before or after" {
    const script: CompactScript = try .init();
    defer script.deinit();
    var plain: TestHost = .{ .gpa = testing.allocator };
    defer plain.deinit();
    const unjournaled = try CompactScript.open(&plain, false);
    defer unjournaled.close();
    try unjournaled.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
    try plain.serveScript(unjournaled, &script.bodies, echoTool);
    try testing.expectEqual(@as(u32, 3), plain.requests.items.len);

    var full: TestHost = .{ .gpa = testing.allocator };
    defer full.deinit();
    {
        const engine = try CompactScript.open(&full, true);
        defer engine.close();
        try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
        try full.serveScript(engine, &script.bodies, echoTool);
        var buffer: [256]u8 = undefined;
        try testing.expectEqualStrings(
            "I0m R0m I1e R1e I2c R2c I3m R3m F4 ",
            storedRecords(full.stored.items, &buffer),
        );
        for (plain.requests.items, full.requests.items) |a, b| try testing.expectEqualStrings(a, b);
        try expectSameHistory(unjournaled, engine);
    }

    // J5: a crash after the tool's result, after the summary's intent, after its result, and
    // after the next call's intent and result. Once the summary is stored it replays.
    const fetches = [_]u32{ 2, 2, 1, 1, 0 };
    for (4..9, fetches) |crash_at, expected| {
        var crashed: TestHost = .{ .gpa = testing.allocator, .crash_at = @intCast(crash_at) };
        defer crashed.deinit();
        {
            const engine = try CompactScript.open(&crashed, true);
            defer engine.close();
            try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
            try crashed.serveScript(engine, &script.bodies, echoTool);
        }
        var host: TestHost = .{ .gpa = testing.allocator };
        defer host.deinit();
        for (crashed.stored.items) |p| try host.stored.append(
            testing.allocator,
            try testing.allocator.dupe(u8, p),
        );
        const engine = try CompactScript.open(&host, true);
        defer engine.close();
        const command = try resumeCommand(crashed.stored.items);
        defer testing.allocator.free(command);
        try engine.command(command);
        try host.serveScript(engine, script.bodies[3 - expected ..], never);
        errdefer std.debug.print("crash at {d}\n", .{crash_at});
        try testing.expectEqual(expected, host.requests.items.len);
        for (host.requests.items, plain.requests.items[3 - expected ..]) |a, b| try testing.expectEqualStrings(b, a);
        var buffer: [256]u8 = undefined;
        try testing.expectEqualStrings(
            "I0m R0m I1e R1e I2c R2c I3m R3m F4 ",
            storedRecords(host.stored.items, &buffer),
        );
        try expectSameHistory(unjournaled, engine);
    }

    // A restarted session restores the compacted history and the core's state, so each next
    // prompt runs as in the session that never stopped: `next` does not compact, from the last
    // reply's 12 tokens, and a prompt of 50 estimated tokens compacts before its first call, which
    // needs the history's shape, the summary and the turn after it.
    const long = "{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"word word word word word " ++
        "word word word word word word word word word word word word word word word word word " ++
        "word word word word word word word word word word word word word word word word word " ++
        "word \"}";
    const next = "{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"next\"}";
    for ([_][]const u8{ next, long }, [_]u32{ 1, 3 }) |prompt, calls| {
        var reference: TestHost = .{ .gpa = testing.allocator };
        defer reference.deinit();
        const kept = try CompactScript.open(&reference, false);
        defer kept.close();
        try kept.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
        try reference.serveScript(kept, &script.bodies, echoTool);
        var host: TestHost = .{ .gpa = testing.allocator };
        defer host.deinit();
        for (full.stored.items) |p| try host.stored.append(
            testing.allocator,
            try testing.allocator.dupe(u8, p),
        );
        const engine = try CompactScript.open(&host, true);
        defer engine.close();
        const command = try resumeCommand(full.stored.items);
        defer testing.allocator.free(command);
        try engine.command(command);
        try expectSameHistory(kept, engine);
        try kept.command(prompt);
        try reference.serveScript(kept, script.bodies[3 - calls ..], echoTool);
        try engine.command(prompt);
        try host.serveScript(engine, script.bodies[3 - calls ..], echoTool);
        try testing.expectEqual(3 + calls, reference.requests.items.len);
        try testing.expectEqual(calls, host.requests.items.len);
        for (host.requests.items, reference.requests.items[3..]) |a, b| try testing.expectEqualStrings(b, a);
        try expectSameHistory(kept, engine);
    }
}

test "a manual compaction summarizes the whole history between requests, and is refused while one waits or runs" {
    const script: CompactScript = try .init();
    defer script.deinit();
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try CompactScript.open(&host, false);
    defer engine.close();
    // With nothing in history there is nothing to summarize, and nothing starts.
    try testing.expectError(
        error.NoRun,
        engine.command("{\"type\":\"compact\",\"request_id\":\"c0\"}"),
    );
    try testing.expectError(error.InvalidCommand, engine.command("{\"type\":\"compact\"}"));
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
    // While a request runs, or waits, the command refuses without compacting.
    try testing.expectError(
        error.Busy,
        engine.command("{\"type\":\"compact\",\"request_id\":\"c1\"}"),
    );
    try host.serveScript(engine, &script.bodies, echoTool);
    try testing.expectEqual(Phase.idle, engine.phase);
    const before: u32 = @intCast(host.events.items.len);
    const sent = host.requests.items.len;
    try engine.command("{\"type\":\"compact\",\"request_id\":\"c1\"}");
    // A send during the compaction waits behind it.
    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"next\"}");
    try host.serveScript(engine, &.{ script.bodies[1], script.bodies[2] }, echoTool);
    var since: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "queued@r2 model.compaction.started@c1 model.compaction.completed@c1 running@r2 " ++
            "input.accepted@r2 run.started@r2 assistant.delta@r2 assistant.message@r2 " ++
            "run.completed@r2 ",
        eventsSince(&host, before, &since),
    );
    try testing.expect(
        std.mem.indexOf(u8, host.events.items[before + 1], "\"after_model_call_index\":0") != null,
    );
    // The summary request holds the whole history, then the `compact.md` instructions.
    const summary = try std.json.parseFromSlice(
        WireBody,
        testing.allocator,
        requestBody(host.requests.items[sent]),
        .{ .ignore_unknown_fields = true },
    );
    defer summary.deinit();
    const m = summary.value.messages;
    try testing.expectEqualStrings("Done.", m[m.len - 2].content[0].text.?);
    try testing.expect(
        std.mem.startsWith(u8, m[m.len - 1].content[0].text.?, "CRITICAL: Respond with TEXT ONLY."),
    );
    // The next request starts with the summary, which asks for no resume, and then the prompt.
    const next = try std.json.parseFromSlice(
        WireBody,
        testing.allocator,
        requestBody(host.requests.items[sent + 1]),
        .{ .ignore_unknown_fields = true },
    );
    defer next.deinit();
    try testing.expectEqual(@as(u32, 2), next.value.messages.len);
    const text = next.value.messages[0].content[0].text.?;
    try testing.expect(std.mem.startsWith(u8, text, "This session is being continued"));
    try testing.expect(std.mem.indexOf(u8, text, "Please continue the conversation") == null);
    try testing.expectEqualStrings("next", next.value.messages[1].content[0].text.?);

    // A cancel during the summary call ends the compaction with history as it was, and no run
    // event.
    const kept = engine.history.items.len;
    const cancelled: u32 = @intCast(host.events.items.len);
    try engine.command("{\"type\":\"compact\",\"request_id\":\"c2\"}");
    _ = engine.poll();
    try testing.expectEqual(Phase.fetching, engine.phase);
    try engine.command("{\"type\":\"cancel\"}");
    try testing.expectEqualStrings(
        "model.compaction.started@c2 model.compaction.failed@c2 ",
        eventsSince(&host, cancelled, &since),
    );
    try testing.expectEqual(kept, engine.history.items.len);
    try testing.expectEqual(Phase.idle, engine.phase);
}

test "a journaled manual compaction is one step, and a crash in it resumes the history before or after" {
    const script: CompactScript = try .init();
    defer script.deinit();
    var plain: TestHost = .{ .gpa = testing.allocator };
    defer plain.deinit();
    const unjournaled = try CompactScript.open(&plain, false);
    defer unjournaled.close();
    try unjournaled.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
    try plain.serveScript(unjournaled, &script.bodies, echoTool);
    try unjournaled.command("{\"type\":\"compact\",\"request_id\":\"c1\"}");
    try plain.serveScript(unjournaled, script.bodies[1..2], never);

    // The turn's 9 records, then the compaction's intent, result, and finished record.
    for ([_]?u32{ null, 10, 11 }, [_]u32{ 0, 1, 0 }) |crash_at, fetches| {
        var crashed: TestHost = .{ .gpa = testing.allocator, .crash_at = crash_at };
        defer crashed.deinit();
        {
            const engine = try CompactScript.open(&crashed, true);
            defer engine.close();
            try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
            try crashed.serveScript(engine, &script.bodies, echoTool);
            try engine.command("{\"type\":\"compact\",\"request_id\":\"c1\"}");
            try crashed.serveScript(engine, script.bodies[1..2], never);
            if (crash_at == null) {
                var buffer: [256]u8 = undefined;
                try testing.expectEqualStrings(
                    "I0m R0m I1e R1e I2c R2c I3m R3m F4 I0c R0c F1 ",
                    storedRecords(crashed.stored.items, &buffer),
                );
                try testing.expectEqualStrings(plain.requests.items[3], crashed.requests.items[3]);
            }
        }
        var host: TestHost = .{ .gpa = testing.allocator };
        defer host.deinit();
        for (crashed.stored.items) |p| try host.stored.append(
            testing.allocator,
            try testing.allocator.dupe(u8, p),
        );
        const engine = try CompactScript.open(&host, true);
        defer engine.close();
        const command = try resumeCommand(crashed.stored.items);
        defer testing.allocator.free(command);
        try engine.command(command);
        try host.serveScript(engine, script.bodies[1..2], never);
        errdefer std.debug.print("crash at {?d}\n", .{crash_at});
        try testing.expectEqual(fetches, host.requests.items.len);
        if (fetches == 1) try testing.expectEqualStrings(
            plain.requests.items[3],
            host.requests.items[0],
        );
        var buffer: [256]u8 = undefined;
        try testing.expectEqualStrings(
            "I0m R0m I1e R1e I2c R2c I3m R3m F4 I0c R0c F1 ",
            storedRecords(host.stored.items, &buffer),
        );
        try expectSameHistory(unjournaled, engine);
        try testing.expectEqual(Phase.idle, engine.phase);
    }
}

fn expectSameHistory(expected: *const Engine, actual: *const Engine) !void {
    try testing.expectEqual(expected.history.items.len, actual.history.items.len);
    for (expected.history.items, actual.history.items) |a, b| try testing.expectEqualStrings(a, b);
}

test "a resume of records the engine could not have written is refused and changes nothing" {
    var crashed = try crashAt(null, echoTool);
    defer crashed.deinit();
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try openJournaled(&host, "2026-11-18");
    defer engine.close();
    const s = crashed.stored.items;
    // Out of order, a turn after a finished one that starts with a result, a cut reply, a bad
    // record type, a turn that starts with a tool call, and not base64.
    const cut = s[1][0 .. s[1].len - 3];
    var bad_type: [16]u8 = s[0][0..16].*;
    bad_type[12] = 9;
    const cases = [_][]const []const u8{
        &.{ s[1], s[0] },
        &.{ s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[1] },
        &.{ s[0], cut },
        &.{&bad_type},
        &.{s[2]},
    };
    for (cases) |entries| {
        const command = try resumeCommand(entries);
        defer testing.allocator.free(command);
        try testing.expectError(error.Corrupt, engine.command(command));
        try testing.expectEqual(@as(u32, 0), engine.history.items.len);
        try testing.expectEqual(@as(u32, 0), engine.requests.items.len);
    }
    try testing.expectError(
        error.Corrupt,
        engine.command("{\"type\":\"resume\",\"entries\":[\"%%%\"]}"),
    );
    // During a run the engine is busy, and without `journal` there is nothing to resume into.
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}");
    try testing.expectError(error.Busy, engine.command("{\"type\":\"resume\",\"entries\":[]}"));
    var plain: TestHost = .{ .gpa = testing.allocator };
    defer plain.deinit();
    const unjournaled = try Engine.open(testing.allocator, .{}, plain.sink());
    defer unjournaled.close();
    try testing.expectError(
        error.InvalidCommand,
        unjournaled.command("{\"type\":\"resume\",\"entries\":[]}"),
    );
}

test "a cancelled journaled turn stores its outcome and finished record before it reports the end" {
    const script: JournalScript = try .init();
    defer script.deinit();
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try openJournaled(&host, "2026-11-18");
    defer engine.close();
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"go\"}");
    try host.serveScript(engine, &.{script.first}, never);
    host.crash_at = @intCast(host.stored.items.len);
    const before = host.ops.items.len;
    try engine.command("{\"type\":\"cancel\"}");
    // The tool's interrupted outcome and the finished record wait for the store, and so does the
    // end.
    try testing.expectEqual(Phase.closing, engine.phase);
    try testing.expect(
        std.mem.indexOf(u8, host.events.items[host.events.items.len - 1], "run.failed") == null,
    );
    // J12: the cancelling record goes to the store alone, and the outcomes follow once it is.
    var stores: u32 = 0;
    for (host.ops.items[before..]) |op| stores += @intFromBool(op.header.kind == .store);
    try testing.expectEqual(@as(u32, 1), stores);
    var at = before;
    while (at < host.ops.items.len) : (at += 1) {
        const op = host.ops.items[at];
        if (op.header.kind != .store) continue;
        try testing.expectEqual(Phase.closing, engine.phase);
        const payload = try testing.allocator.dupe(u8, host.payloads.items[at]);
        try host.stored.append(testing.allocator, payload);
        try engine.complete(op.header.id, 0, "");
    }
    try testing.expectEqual(Phase.idle, engine.phase);
    try testing.expect(
        std.mem.indexOf(
            u8,
            host.events.items[host.events.items.len - 1],
            "\"status\":\"cancelled\"",
        ) != null,
    );
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "I0m R0m I1e C2m R1e F2 ",
        storedRecords(host.stored.items, &buffer),
    );

    // A resume restores the cancelled turn's history and runs nothing.
    var later: TestHost = .{ .gpa = testing.allocator };
    defer later.deinit();
    const resumed = try openJournaled(&later, "2026-11-18");
    defer resumed.close();
    const command = try resumeCommand(host.stored.items);
    defer testing.allocator.free(command);
    try resumed.command(command);
    try testing.expectEqual(@as(u32, 0), resumed.poll());
    try testing.expectEqual(@as(u32, 3), resumed.history.items.len);
    try testing.expect(std.mem.indexOf(u8, resumed.history.items[2], interrupted_text) != null);
}

/// The response bodies of a zeptos-mock fixture, each owned by `arena`.
fn fixtureBodies(arena: std.mem.Allocator, comptime path: []const u8) ![]const []const u8 {
    const Fixture = []const struct { response: struct { body: []const u8 } };
    const exchanges = try std.json.parseFromSliceLeaky(
        Fixture,
        arena,
        @embedFile(path),
        .{ .ignore_unknown_fields = true },
    );
    const bodies = try arena.alloc([]const u8, exchanges.len);
    for (exchanges, bodies) |e, *b| b.* = e.response.body;
    return bodies;
}

fn outTool(header: OpHeader, payload: []const u8) ?TestHost.ToolAnswer {
    _ = payload;
    if (header.kind != .tool) return null;
    return .{ .status = 0, .text = "out\n" };
}

test "the codex harness posts Responses requests and sends a function call and its output back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command(
        "{\"type\":\"settings\",\"harness\":\"codex\",\"model\":\"custom-gpt\",\"session_id\":\"" ++
            "s1\",\"workdir\":\"/w\",\"date\":\"2026-11-18\"}",
    );
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"say hi\"}");
    // `tests/fixtures/zeptos/codex-exec-echo.json`: `exec_command` with `{"cmd": "echo hi"}`, then
    // `Done.`.
    try host.serveScript(
        engine,
        try fixtureBodies(arena.allocator(), "core/fixtures/codex_exec_echo.json"),
        outTool,
    );

    // The head the `codex-direct-exec` golden records, and the path the host puts after its
    // base URL.
    try testing.expectEqual(@as(u32, 2), host.requests.items.len);
    const first = host.requests.items[0];
    // A custom model's body is not lite, so it carries no lite marker.
    try testing.expectEqualStrings(
        "POST /responses\ncontent-type: application/json\naccept: " ++
            "text/event-stream\nx-codex-exclude: " ++
            "tools,usage.attribution\nx-codex-exclude-stream-fields: " ++
            "delta.sequence_number,reasoning.added.encrypted_content\nsession-id: " ++
            "s1\nthread-id: s1\nx-client-request-id: s1\n\n{\"model\":\"custom-gpt\",\"input\":[",
        first[0 .. std.mem.indexOf(u8, first, "\n\n").? + 33],
    );
    // The tool reads the arguments as the model wrote them, unescaped, and so does the event.
    var tool_payload: ?[]const u8 = null;
    for (host.ops.items, host.payloads.items) |op, payload| if (op.header.kind == .tool) {
        tool_payload = payload;
    };
    try testing.expectEqualStrings(
        "{\"id\":\"call_zcEcho\",\"name\":\"exec_command\",\"input\":{\"cmd\": \"echo hi\"}}",
        tool_payload.?,
    );
    const call_event = for (host.events.items) |e| {
        if (std.mem.indexOf(u8, e, "\"tool.call\"") != null) break e;
    } else unreachable;
    try testing.expect(
        std.mem.indexOf(u8, call_event, "\"arguments\":{\"cmd\": \"echo hi\"},") != null,
    );
    // The second request ends with the call as the reply sent it and its output, whose id names
    // history segment 2, then the turn metadata of this engine's first turn. Hand-written from
    // the `codex-direct-exec` golden's req-1 with zeptos's ids.
    const second = requestBody(host.requests.items[1]);
    const items = "{\"type\":\"function_call\",\"id\":\"fc_zc1\",\"name\":\"exec_command\",\"arg" ++
        "uments\":\"{\\\"cmd\\\": \\\"echo " ++
        "hi\\\"}\",\"call_id\":\"call_zcEcho\",\"status\":\"completed\"},{\"type\":\"function_ca" ++
        "ll_output\",\"id\":\"fco_s1-2-0\",\"call_id\":\"call_zcEcho\",\"output\":\"out\\n\"}]," ++
        "\"tools\":[";
    try testing.expect(std.mem.indexOf(u8, second, items) != null);
    try testing.expect(
        std.mem.endsWith(
            u8,
            second,
            "\"turn_id\\\":\\\"s1:1\\\",\\\"request_kind\\\":\\\"turn\\\",\\\"model\\\":\\\"cust" ++
                "om-gpt\\\",\\\"reasoning_effort\\\":\\\"low\\\"}\"}}",
        ),
    );
    var types_buffer: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "input.accepted run.started tool.call tool.result assistant.delta assistant.message " ++
            "run.completed ",
        host.eventTypes(&types_buffer),
    );

    // A second turn counts 2 and sends the first turn's message item back.
    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"again\"}");
    try host.serveScript(
        engine,
        (try fixtureBodies(arena.allocator(), "core/fixtures/codex_ping.json")),
        outTool,
    );
    const third = requestBody(host.requests.items[2]);
    try testing.expect(
        std.mem.indexOf(
            u8,
            third,
            "{\"type\":\"message\",\"id\":\"msg_zc2\",\"role\":\"assistant\",\"content\":[{\"typ" ++
                "e\":\"output_text\",\"text\":\"Done.\",\"annotations\":[]}],\"status\":\"comple" ++
                "ted\"}",
        ) != null,
    );
    try testing.expect(std.mem.indexOf(u8, third, "\"turn_id\\\":\\\"s1:2\\\"") != null);
}

/// A host that runs the cell of `codex_cell.json` as a script: the cell asks for an
/// `exec_command` and a tool the catalog lacks, then ends without printing once its
/// `exec_command` settles.
fn cellScript(header: OpHeader, payload: []const u8) ?TestHost.ToolAnswer {
    return switch (header.kind) {
        .tool => {
            std.debug.assert(header.flags == nested_flag);
            return .{
                .status = 0,
                .text = "Chunk ID: ab12cd\nWall time: 0.0512 seconds\nProcess exited with code " ++
                    "3\nOriginal token count: 1\nOutput:\nhi\n",
            };
        },
        .cell => if (std.mem.indexOf(u8, payload, "\"source\":") != null)
            .{
                .status = 0,
                .text = "{\"calls\":[{\"id\":1,\"tool\":\"exec_command\",\"input\":\"{\\\"cmd\\" ++
                    "\":\\\"echo " ++
                    "hi\\\"}\"},{\"id\":2,\"tool\":\"nope\",\"input\":\"null\"}],\"output\":[]}",
            }
        else if (std.mem.indexOf(u8, payload, "\"call\":1,") != null)
            .{ .status = 1, .text = "{\"now\":1300,\"calls\":[],\"output\":[]}" }
        else
            .{ .status = 0, .text = "{\"calls\":[],\"output\":[]}" },
        else => null,
    };
}

test "a Code Mode exec call runs as a cell whose nested calls run as tool operations" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The call starts at 1000 ms on the host's clock and the cell ends at 1300 ms.
    var host: TestHost = .{ .gpa = testing.allocator, .clock = 1000 };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command(
        "{\"type\":\"settings\",\"harness\":\"codex\",\"model\":\"custom-gpt\",\"session_id\":\"" ++
            "s1\",\"workdir\":\"/w\",\"date\":\"2026-11-18\",\"orchestration\":\"code-mode\"}",
    );
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"say hi\"}");
    try host.serveScript(
        engine,
        try fixtureBodies(arena.allocator(), "core/fixtures/codex_cell.json"),
        cellScript,
    );

    // The cell starts with the call's JavaScript, and its known nested call goes to the host
    // under an id of its own. The unknown one never reaches the host.
    var payloads: std.ArrayList(u8) = .empty;
    for (host.ops.items, host.payloads.items) |op, payload| if (op.header.kind == .cell or
        op.header.kind == .tool)
    {
        try payloads.appendSlice(arena.allocator(), payload);
        try payloads.append(arena.allocator(), '\n');
    };
    try testing.expectEqualStrings(
        "{\"id\":\"call_zcCell\",\"source\":\"const r = await tools.exec_command({ cmd: " ++
            "\\\"echo hi\\\" " ++
            "});\\ntext(r.output);\",\"context\":\"{\\\"stored\\\":[],\\\"room\\\":1048576}\"," ++
            "\"slot\":\"0\"}\n" ++
            "{\"id\":\"call_zcCell/code-1\",\"name\":\"exec_command\",\"input\":{\"cmd\":\"echo " ++
            "hi\"}}\n" ++
            // The TOOL_NOT_AVAILABLE text, then the structured result exec_command returns to a
            // cell, both from recorded cells.
            "{\"id\":\"call_zcCell\",\"call\":2,\"value\":\"TOOL_NOT_AVAILABLE: no tool named " ++
            "\\\"nope\\\" is callable in this cell. The exec description lists the callable " ++
            "tools.\",\"failed\":true,\"slot\":\"0\"}\n" ++
            "{\"id\":\"call_zcCell\",\"call\":1,\"value\":{\"chunk_id\":\"ab12cd\",\"wall_time_s" ++
            "econds\":0.0512,\"exit_code\":3,\"original_token_count\":1,\"output\":\"hi\\n\"},\"" ++
            "failed\":false,\"slot\":\"0\"}\n",
        payloads.items,
    );
    // The cell printed nothing, so its output is the summary of the calls that returned.
    const second = requestBody(host.requests.items[1]);
    const output = "{\"type\":\"custom_tool_call_output\",\"id\":\"ctco_s1-2-0\",\"call_id\":\"c" ++
        "all_zcCell\",\"output\":[{\"type\":\"input_text\",\"text\":\"Script completed\\nWall " ++
        "time 0.3 seconds\\nOutput:\\n\"},{\"type\":\"input_text\",\"text\":\"The script " ++
        "printed nothing. 1 nested call(s) returned, 0 of them failed:\\n- exec_command exit " ++
        "code 3 after 0.1 s\\nThe latest, exec_command, returned:\\nChunk ID: ab12cd\\nWall " ++
        "time: 0.0512 seconds\\nProcess exited with code 3\\nOriginal token count: " ++
        "1\\nOutput:\\nhi\\n\"}]}";
    try testing.expect(std.mem.indexOf(u8, second, output) != null);
    var types_buffer: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "input.accepted run.started tool.call tool.result assistant.delta assistant.message " ++
            "run.completed ",
        host.eventTypes(&types_buffer),
    );

    // Journaled, the exec call is one step whose result is the output, and its nested call
    // stores its intent and result inside it (J3), so an engine restarted after a crash past that
    // result sends the same output back without running the cell again.
    var journaled: TestHost = .{ .gpa = testing.allocator, .journal = true, .clock = 1000 };
    defer journaled.deinit();
    const settings = "{\"type\":\"settings\",\"harness\":\"codex\",\"model\":\"custom-gpt\",\"se" ++
        "ssion_id\":\"s1\",\"workdir\":\"/w\",\"date\":\"2026-11-18\",\"orchestration\":\"code-m" ++
        "ode\",\"journal\":true}";
    {
        const first = try Engine.open(testing.allocator, .{}, journaled.sink());
        defer first.close();
        try first.command(settings);
        try first.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"say hi\"}");
        try journaled.serveScript(
            first,
            try fixtureBodies(arena.allocator(), "core/fixtures/codex_cell.json"),
            cellScript,
        );
    }
    var records: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "I0m R0m I1e I1n R1n R1e I2m R2m F3 ",
        storedRecords(journaled.stored.items, &records),
    );
    var restarted: TestHost = .{ .gpa = testing.allocator, .journal = true, .clock = 1000 };
    defer restarted.deinit();
    const again = try Engine.open(testing.allocator, .{}, restarted.sink());
    defer again.close();
    try again.command(settings);
    const command = try resumeCommand(journaled.stored.items[0..6]);
    defer testing.allocator.free(command);
    try again.command(command);
    try restarted.serveScript(
        again,
        (try fixtureBodies(arena.allocator(), "core/fixtures/codex_cell.json"))[1..],
        cellScript,
    );
    for (restarted.ops.items) |op| try testing.expect(
        op.header.kind != .cell and op.header.kind != .tool,
    );
    try testing.expect(
        std.mem.indexOf(u8, requestBody(restarted.requests.items[0]), output) != null,
    );
}

/// A hand that runs cells: the `exec` call reaches it whole, flagged, and its answer is the cell's
/// output, here a JSON array of content items.
fn handCellScript(header: OpHeader, payload: []const u8) ?TestHost.ToolAnswer {
    return switch (header.kind) {
        .tool => {
            std.debug.assert(header.flags == cell_flag);
            std.debug.assert(
                std.mem.startsWith(u8, payload, "{\"id\":\"call_zcCell\",\"name\":\"exec\","),
            );
            return .{
                .status = 0,
                .text = "[{\"type\":\"input_text\",\"text\":\"Script completed\\nWall time 0.0 " ++
                    "seconds\\nOutput:\\n\"},{\"type\":\"input_text\",\"text\":\"hi\\n\"}]",
            };
        },
        else => null,
    };
}

/// A hand whose connection fails while it runs the cell: the answer is zeptos's text, not JSON.
fn handCellLostScript(header: OpHeader, _: []const u8) ?TestHost.ToolAnswer {
    return switch (header.kind) {
        .tool => .{ .status = 1, .text = "The hand's connection failed while it ran this cell." },
        else => null,
    };
}

/// `handCellScript` behind a brain that permits every call.
fn permittedHandCellScript(header: OpHeader, payload: []const u8) ?TestHost.ToolAnswer {
    if (header.kind == .permit) return .{ .status = 0, .text = "" };
    return handCellScript(header, payload);
}

test "with hand_cells an exec call goes to the hand whole after its permit, and its answer is the output, raw when it is JSON and as text otherwise" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const settings = "{\"type\":\"settings\",\"harness\":\"codex\",\"model\":\"custom-gpt\",\"se" ++
        "ssion_id\":\"s1\",\"workdir\":\"/w\",\"date\":\"2026-11-18\",\"orchestration\":\"code-m" ++
        "ode\",\"hand_cells\":true}";
    {
        var host: TestHost = .{ .gpa = testing.allocator, .clock = 1000 };
        defer host.deinit();
        const engine = try Engine.open(testing.allocator, .{}, host.sink());
        defer engine.close();
        try engine.command(settings);
        try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"say hi\"}");
        try host.serveScript(
            engine,
            try fixtureBodies(arena.allocator(), "core/fixtures/codex_cell.json"),
            handCellScript,
        );
        // No cell runs beside the brain, and the hand's content items are the call's output.
        for (host.ops.items) |op| try testing.expect(op.header.kind != .cell);
        try testing.expect(
            std.mem.indexOf(
                u8,
                requestBody(host.requests.items[1]),
                "\"call_id\":\"call_zcCell\",\"output\":[{\"type\":\"input_text\",\"text\":\"Scr" ++
                    "ipt completed\\nWall time 0.0 " ++
                    "seconds\\nOutput:\\n\"},{\"type\":\"input_text\",\"text\":\"hi\\n\"}]}",
            ) != null,
        );
    }
    {
        var host: TestHost = .{ .gpa = testing.allocator, .clock = 1000 };
        defer host.deinit();
        const engine = try Engine.open(testing.allocator, .{}, host.sink());
        defer engine.close();
        try engine.command(settings);
        try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"say hi\"}");
        try host.serveScript(
            engine,
            try fixtureBodies(arena.allocator(), "core/fixtures/codex_cell.json"),
            handCellLostScript,
        );
        try testing.expect(
            std.mem.indexOf(
                u8,
                requestBody(host.requests.items[1]),
                "\"call_id\":\"call_zcCell\",\"output\":\"The hand's connection failed while it " ++
                    "ran this cell.\"}",
            ) != null,
        );
    }
    {
        // In ask mode the exec call's permit comes first, on the brain, and the cell then runs on
        // the hand. Its nested calls ask for none.
        var host: TestHost = .{ .gpa = testing.allocator, .clock = 1000 };
        defer host.deinit();
        const engine = try Engine.open(testing.allocator, .{}, host.sink());
        defer engine.close();
        try engine.command(settings);
        try engine.command("{\"type\":\"settings\",\"permission_mode\":\"ask\"}");
        try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"say hi\"}");
        try host.serveScript(
            engine,
            try fixtureBodies(arena.allocator(), "core/fixtures/codex_cell.json"),
            permittedHandCellScript,
        );
        var kinds: [16]u8 = undefined;
        var n: u32 = 0;
        for (host.ops.items) |op| if (op.header.kind == .permit or op.header.kind == .tool or
            op.header.kind == .cell)
        {
            kinds[n] = switch (op.header.kind) {
                .permit => 'p',
                .tool => 't',
                else => 'c',
            };
            n += 1;
        };
        try testing.expectEqualStrings("pt", kinds[0..n]);
        try testing.expect(
            std.mem.indexOf(
                u8,
                requestBody(host.requests.items[1]),
                "\"call_id\":\"call_zcCell\",\"output\":[{\"type\":\"input_text\",\"text\":\"Scr" ++
                    "ipt completed",
            ) != null,
        );
    }
}

/// A host that runs a claude cell as a script: the cell reads a missing file and runs a failing
/// command, then ends without printing once both settle.
fn claudeCellScript(header: OpHeader, payload: []const u8) ?TestHost.ToolAnswer {
    return switch (header.kind) {
        // The direct catalog's answers, as `src/workspace/workspace.blood` writes them.
        .tool => if (std.mem.indexOf(u8, payload, "\"name\":\"Read\"") != null)
            .{
                .status = 1,
                .text = "<tool_use_error>File does not exist. Note: your current working " ++
                    "directory is /w.</tool_use_error>",
            }
        else
            .{
                .status = 0,
                .text = "{\"stdout\":\"\",\"stderr\":\"oops\\n\",\"exit_code\":3,\"interrupted\"" ++
                    ":false,\"truncated\":false,\"background\":false,\"status\":\"completed\",\"" ++
                    "task_id\":null,\"output_file\":null,\"output_bytes\":null,\"message\":null}",
            },
        .cell => if (std.mem.indexOf(u8, payload, "\"source\":") != null)
            .{
                .status = 0,
                .text = "{\"calls\":[{\"id\":1,\"tool\":\"Read\",\"input\":\"{\\\"file_path\\\":" ++
                    "\\\"gone.txt\\\"}\"},{\"id\":2,\"tool\":\"Bash\",\"input\":\"{\\\"command\\" ++
                    "\":\\\"exit 3\\\"}\"}],\"output\":[]}",
            }
        else if (std.mem.indexOf(u8, payload, "\"call\":2,") != null)
            .{ .status = 1, .text = "{\"now\":1300,\"calls\":[],\"output\":[]}" }
        else
            .{ .status = 0, .text = "{\"calls\":[],\"output\":[]}" },
        else => null,
    };
}

test "a claude Code Mode cell gets nested errors without their wrapper and Bash's JSON value, and a top-level Bash call is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var host: TestHost = .{ .gpa = testing.allocator, .clock = 1000 };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command(
        "{\"type\":\"settings\",\"harness\":\"claude\",\"model\":\"custom-claude\",\"session_id" ++
            "\":\"s1\",\"workdir\":\"/w\",\"date\":\"2026-11-22\",\"orchestration\":\"code-mode\"}",
    );
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"run it\"}");
    // `tests/fixtures/zeptos/claude-cell.json`: an `exec` call, a top-level `Bash` call, then `Done.`.
    try host.serveScript(
        engine,
        try fixtureBodies(arena.allocator(), "core/fixtures/claude_cell.json"),
        claudeCellScript,
    );

    var resolves: std.ArrayList(u8) = .empty;
    for (host.ops.items, host.payloads.items) |op, payload| if (op.header.kind == .cell and
        std.mem.indexOf(u8, payload, "\"call\":") != null)
    {
        try resolves.appendSlice(arena.allocator(), payload);
        try resolves.append(arena.allocator(), '\n');
    };
    // A nested file tool's error has no `<tool_use_error>` wrapper, and Bash's value is its
    // JSON, not an error for its exit code.
    try testing.expectEqualStrings(
        "{\"id\":\"toolu_01Cell\",\"call\":1,\"value\":\"File does not exist. Note: your " ++
            "current working directory is /w.\",\"failed\":true,\"slot\":\"0\"}\n" ++
            "{\"id\":\"toolu_01Cell\",\"call\":2,\"value\":{\"stdout\":\"\",\"stderr\":\"oops\\n" ++
            "\",\"exit_code\":3,\"interrupted\":false,\"truncated\":false,\"background\":false," ++
            "\"status\":\"completed\",\"task_id\":null,\"output_file\":null,\"output_bytes\":nul" ++
            "l,\"message\":null},\"failed\":false,\"slot\":\"0\"}\n",
        resolves.items,
    );
    // The top-level call never reaches the host, and gets the refusal, as the `claude-code-cell`
    // golden's req-2 records it.
    for (host.ops.items, host.payloads.items) |op, payload| if (op.header.kind == .tool) try testing.expect(op.header.flags == nested_flag and std.mem.indexOf(u8, payload, "toolu_01Top") == null);
    try testing.expect(
        std.mem.indexOf(
            u8,
            requestBody(host.requests.items[2]),
            "{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_01Top\",\"content\":\"Bash is " ++
                "not a top-level tool, and nothing ran. The top-level tools are exec and wait. " ++
                "Call Bash inside exec through the global tools object: `await " ++
                "tools.Bash(...)`.\",\"is_error\":true}",
        ) != null,
    );
}

/// A host whose cells store, print an image, and yield: the first cell of a session stores `k`
/// and ends, and a cell that starts with `k` stored prints and yields with nothing to wait on.
fn storingScript(header: OpHeader, payload: []const u8) ?TestHost.ToolAnswer {
    if (header.kind != .cell) return null;
    if (std.mem.indexOf(u8, payload, "\"source\":") == null) return null;
    if (std.mem.indexOf(u8, payload, "\\\"stored\\\":[]") != null)
        return .{
            .status = 1,
            .text = "{\"calls\":[],\"output\":[{\"text\":\"a\",\"type\":\"text\"},{\"detail\":\"" ++
                "low\",\"image_url\":\"data:image/png;base64,AA==\",\"type\":\"image\"},{\"text\":" ++
                "\"b\",\"type\":\"text\"}],\"stores\":[{\"key\":\"k\",\"value\":\"{\\\"n\\\":1}" ++
                "\"},{\"key\":\"é\",\"value\":\"2\"}]}",
        };
    return .{
        .status = 0,
        .text = "{\"calls\":[],\"output\":[{\"text\":\"half\",\"type\":\"text\"}],\"yield\":true}",
    };
}

test "a cell's stored values reach the session's next cell, its images become output items, and yield_control yields at once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var host: TestHost = .{ .gpa = testing.allocator, .clock = 1000 };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command(
        "{\"type\":\"settings\",\"harness\":\"codex\",\"model\":\"custom-gpt\",\"session_id\":\"" ++
            "s1\",\"workdir\":\"/w\",\"date\":\"2026-11-18\",\"orchestration\":\"code-mode\"}",
    );
    const bodies = try fixtureBodies(arena.allocator(), "core/fixtures/codex_cell.json");
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"say hi\"}");
    try host.serveScript(engine, bodies, storingScript);
    // A text item after an image starts a new item, and the image keeps its detail.
    try testing.expect(
        std.mem.indexOf(
            u8,
            requestBody(host.requests.items[1]),
            "{\"type\":\"input_text\",\"text\":\"a\"},{\"type\":\"input_image\",\"image_url\":\"" ++
                "data:image/png;base64,AA==\",\"detail\":\"low\"},{\"type\":\"input_text\",\"text" ++
                "\":\"b\"}]",
        ) != null,
    );

    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"again\"}");
    try host.serveScript(engine, bodies, storingScript);
    var start: []const u8 = "";
    for (host.ops.items, host.payloads.items) |op, payload| if (op.header.kind == .cell) {
        start = payload;
    };
    // The room is 1 MiB less 10 code units: 8 for `k` and `{"n":1}`, and 2 for `é` and `2`.
    try testing.expect(
        std.mem.indexOf(
            u8,
            start,
            ",\"context\":\"{\\\"stored\\\":[{\\\"key\\\":\\\"k\\\",\\\"value\\\":\\\"{\\\\\\\"n" ++
                "\\\\\\\":1}\\\"},{\\\"key\\\":\\\"é\\\",\\\"value\\\":\\\"2\\\"}],\\\"room\\\":" ++
                "1048566}\",\"slot\":\"0\"}",
        ) != null,
    );
    // The host never fires the 30 s timer, so only yield_control returns the running status, at
    // the start's clock.
    try testing.expectEqual(4, host.requests.items.len);
    try testing.expect(
        std.mem.indexOf(
            u8,
            requestBody(host.requests.items[3]),
            "\"text\":\"Script running with cell ID 2\\nWall time 0.0 " ++
                "seconds\\nOutput:\\n\"},{\"type\":\"input_text\",\"text\":\"half\"}]",
        ) != null,
    );
}

/// A host whose cell sets a 0 ms and a 5 s timer, clears the second, and ends once the first
/// settles.
fn timerScript(header: OpHeader, payload: []const u8) ?TestHost.ToolAnswer {
    if (header.kind != .cell) return null;
    if (std.mem.indexOf(u8, payload, "\"source\":") != null)
        return .{
            .status = 0,
            .text = "{\"calls\":[{\"id\":1,\"input\":\"0\",\"timer\":true,\"tool\":\"setTimeout" ++
                "\"},{\"id\":2,\"input\":\"5000\",\"timer\":true,\"tool\":\"setTimeout\"}],\"out" ++
                "put\":[],\"cleared\":[2]}",
        };
    if (std.mem.indexOf(u8, payload, "\"call\":1,") != null) return .{
        .status = 1,
        .text = "{\"calls\":[],\"output\":[]}",
    };
    return .{ .status = 0, .text = "{\"calls\":[],\"output\":[]}" };
}

test "a cell's timers are host waits that settle their calls, a cleared timer's wait is cancelled, and no summary lists them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var host: TestHost = .{ .gpa = testing.allocator, .clock = 1000 };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command(
        "{\"type\":\"settings\",\"harness\":\"codex\",\"model\":\"custom-gpt\",\"session_id\":\"" ++
            "s1\",\"workdir\":\"/w\",\"date\":\"2026-11-18\",\"orchestration\":\"code-mode\"}",
    );
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"say hi\"}");
    try host.serveScript(
        engine,
        try fixtureBodies(arena.allocator(), "core/fixtures/codex_cell.json"),
        timerScript,
    );

    var five_s: u64 = 0;
    var cancelled = false;
    var resolves: std.ArrayList(u8) = .empty;
    for (host.ops.items, host.payloads.items) |op, payload| switch (op.header.kind) {
        .wait => if (std.mem.eql(u8, payload, "5000")) {
            five_s = op.header.id;
        },
        .cancel => cancelled = cancelled or (five_s != 0 and op.header.stream == five_s),
        .cell => if (std.mem.indexOf(u8, payload, "\"call\":") != null) {
            try resolves.appendSlice(arena.allocator(), payload);
            try resolves.append(arena.allocator(), '\n');
        },
        .tool => return error.TestUnexpectedTool,
        else => {},
    };
    try testing.expect(cancelled);
    // The cleared timer settles at once, and the 0 ms one when its wait returns.
    try testing.expectEqualStrings(
        "{\"id\":\"call_zcCell\",\"call\":2,\"value\":null,\"failed\":false,\"slot\":\"0\"}\n" ++
            "{\"id\":\"call_zcCell\",\"call\":1,\"value\":null,\"failed\":false,\"slot\":\"0\"}\n",
        resolves.items,
    );
    // A timer is no nested call: the output names none returned and none abandoned.
    try testing.expect(
        std.mem.indexOf(
            u8,
            requestBody(host.requests.items[1]),
            "\"call_id\":\"call_zcCell\",\"output\":\"Script completed\\nWall time 0.0 " ++
                "seconds\\nOutput:\\n\"}",
        ) != null,
    );
}

/// A host whose cell waits on nothing, so only its observer's timer or a preemption returns.
fn idleScript(header: OpHeader, payload: []const u8) ?TestHost.ToolAnswer {
    if (header.kind != .cell or std.mem.indexOf(u8, payload, "\"source\":") == null) return null;
    return .{
        .status = 0,
        .text = "{\"calls\":[],\"output\":[{\"text\":\"started\",\"type\":\"text\"}]}",
    };
}

test "a steer yields an observed cell at once, and the next model call reads the running status and the steer" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var host: TestHost = .{ .gpa = testing.allocator, .clock = 1000 };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command(
        "{\"type\":\"settings\",\"harness\":\"codex\",\"model\":\"custom-gpt\",\"session_id\":\"" ++
            "s1\",\"workdir\":\"/w\",\"date\":\"2026-11-18\",\"orchestration\":\"code-mode\"}",
    );
    const bodies = try fixtureBodies(arena.allocator(), "core/fixtures/codex_cell.json");
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"say hi\"}");
    try host.serveScript(engine, bodies[0..1], idleScript);
    // The host never fires the 30 s timer, so the turn waits on the cell.
    try testing.expectEqual(1, host.requests.items.len);
    try engine.command(
        "{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"stop and report\",\"steer\":true}",
    );
    try host.serveScript(engine, bodies[1..], idleScript);
    try testing.expectEqual(2, host.requests.items.len);
    const second = requestBody(host.requests.items[1]);
    const status = std.mem.indexOf(
        u8,
        second,
        "\"output\":[{\"type\":\"input_text\",\"text\":\"Script running with cell ID 1\\nWall " ++
            "time 0.0 seconds\\nOutput:\\n\"},{\"type\":\"input_text\",\"text\":\"started\"}]",
    ).?;
    // The steer follows the round's results.
    try testing.expect(std.mem.indexOfPos(u8, second, status, "stop and report") != null);
}

/// The cell of `codex_cell.json`, whose `exec_command` never returns.
fn cellWaits(header: OpHeader, payload: []const u8) ?TestHost.ToolAnswer {
    if (header.kind == .tool) return null;
    return cellScript(header, payload);
}

test "a cancel during a cell's nested call stops the call and tells the host to drop the cell" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var host: TestHost = .{ .gpa = testing.allocator, .clock = 1000 };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command(
        "{\"type\":\"settings\",\"harness\":\"codex\",\"model\":\"custom-gpt\",\"session_id\":\"" ++
            "s1\",\"workdir\":\"/w\",\"date\":\"2026-11-18\",\"orchestration\":\"code-mode\"}",
    );
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"say hi\"}");
    try host.serveScript(
        engine,
        try fixtureBodies(arena.allocator(), "core/fixtures/codex_cell.json"),
        cellWaits,
    );
    // The cell waits on its exec_command with no cell operation open: the last one settled the
    // unknown call.
    var cell_op: u64 = 0;
    var nested_op: u64 = 0;
    var timer_op: u64 = 0;
    var timer_ms: []const u8 = "";
    for (host.ops.items, host.payloads.items) |op, payload| switch (op.header.kind) {
        .cell => cell_op = op.header.id,
        .tool => nested_op = op.header.id,
        .wait => if (!std.mem.eql(u8, payload, "0")) {
            timer_op = op.header.id;
            timer_ms = payload;
        },
        else => {},
    };
    // The exec call's yield: 30 s and 1 s of grace.
    try testing.expectEqualStrings("31000", timer_ms);
    const before = host.ops.items.len;
    try engine.command("{\"type\":\"cancel\"}");
    var cancelled: [3]u64 = .{ 0, 0, 0 };
    var n: u32 = 0;
    for (host.ops.items[before..]) |op| if (op.header.kind == .cancel) {
        cancelled[n] = op.header.stream;
        n += 1;
    };
    // C7: the turn's end cancels the nested call, the observer's timer, and the cell.
    try testing.expectEqual(@as(u32, 3), n);
    try testing.expectEqualSlices(u64, &.{ nested_op, timer_op, cell_op }, &cancelled);
    // The nested call's late answer changes nothing.
    try engine.complete(
        nested_op,
        0,
        "Chunk ID: ab12cd\nWall time: 0.0512 seconds\nProcess exited with code 0\nOriginal " ++
            "token count: 1\nOutput:\nhi\n",
    );
    try testing.expectEqual(@as(u32, 0), engine.poll());
    try testing.expect(
        std.mem.indexOf(
            u8,
            host.events.items[host.events.items.len - 1],
            "\"status\":\"cancelled\"",
        ) != null,
    );
}

test "a ready hand adds the runner summary before the first prompt's developer context" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command(
        "{\"type\":\"settings\",\"harness\":\"codex\",\"model\":\"custom-gpt\",\"session_id\":\"" ++
            "s1\",\"workdir\":\"<workdir>\",\"date\":\"2026-11-20\",\"hand_name\":\"h1\",\"hand_" ++
            "workspace\":\"<workdir>\",\"hand_tools\":12}",
    );
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"say hi\"}");
    try host.serveScript(
        engine,
        try fixtureBodies(a, "core/fixtures/codex_exec_echo.json"),
        outTool,
    );
    // The first request with a hand attached in replace mode, as the golden records it: the
    // item texts in order, which `std.json` reads from both bodies.
    const Item = struct {
        role: ?[]const u8 = null,
        content: ?[]const struct { text: ?[]const u8 = null } = null,
    };
    const Golden = struct { body: struct { input: []const Item } };
    const golden_bytes = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        "tests/golden/codex-hand-exec/req-0.json",
        a,
        .limited(1 << 20),
    );
    const golden = try std.json.parseFromSliceLeaky(
        Golden,
        a,
        golden_bytes,
        .{ .ignore_unknown_fields = true },
    );
    const ours = try std.json.parseFromSliceLeaky(
        struct { input: []const Item },
        a,
        requestBody(host.requests.items[0]),
        .{ .ignore_unknown_fields = true },
    );
    try testing.expectEqual(golden.body.input.len, ours.input.len);
    for (golden.body.input, ours.input, 0..) |want, got, i| {
        try testing.expectEqualStrings(want.role.?, got.role.?);
        // The environment context carries the machine's date and time zone.
        if (i == 3) continue;
        try testing.expectEqualStrings(want.content.?[0].text.?, got.content.?[0].text.?);
    }
    // The summary rides only on the first prompt.
    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"again\"}");
    try host.serveScript(engine, try fixtureBodies(a, "core/fixtures/codex_ping.json"), outTool);
    const third = requestBody(host.requests.items[2]);
    const note = "Hands ready for this session:";
    try testing.expectEqual(@as(u32, 1), std.mem.count(u8, third, note));
}

test "codex failures retry by Codex CLI's Responses classes and texts, and known models are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pong = (try fixtureBodies(arena.allocator(), "core/fixtures/codex_ping.json"))[0];
    const failed = "data: " ++
        "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\",\"mess" ++
        "age\":\"boom\"}}}\n\n";
    const quota = "data: " ++
        "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"insufficient_quota\"}" ++
        "}}\n\n";
    // Codex CLI's Responses retry classes and error texts, by hand. The waits are the Claude
    // step's (`specs/003-retry`): a 429 before the stream opened is patient, max(585, 600,000 / 2^9
    // = 1,171 jittered by 117%) = 1,370 ms, and every other wait is the first backoff.
    const cases = [_]struct {
        attempts: []const Attempt,
        retrying: []const u8,
        failure: ?[]const u8 = null,
    }{
        .{
            .attempts = &.{
                .{ .status = 429, .body = "{\"error\":{\"code\":\"rate_limit_exceeded\"}}" },
                .{ .status = 200, .body = pong },
            },
            .retrying = "\"error_class\":\"https_rate_limit\",\"attempt\":1,\"next_attempt\":2," ++
                "\"max_attempts\":10,\"delay_ns\":1370000000,\"server_requested_delay\":false,\"" ++
                "throttled\":true,\"error\":\"Responses HTTPS request was rejected with HTTP " ++
                "429: {\\\"error\\\":{\\\"code\\\":\\\"rate_limit_exceeded\\\"}}\"",
        },
        .{
            .attempts = &.{ .{ .status = 200, .body = failed }, .{ .status = 200, .body = pong } },
            .retrying = "\"error_class\":\"api_server\",\"attempt\":1,\"next_attempt\":2,\"max_a" ++
                "ttempts\":11,\"delay_ns\":585000000,\"server_requested_delay\":false,\"throttle" ++
                "d\":false,\"error\":\"Responses API returned an error event: " ++
                "{\\\"type\\\":\\\"response.failed\\\"",
        },
        .{
            .attempts = &.{
                .{ .status = 0, .head = "ConnectionRefused" },
                .{ .status = 200, .body = pong },
            },
            .retrying = "\"error_class\":\"https_transport\",\"attempt\":1,\"next_attempt\":2,\"" ++
                "max_attempts\":11,\"delay_ns\":585000000,\"server_requested_delay\":false,\"thr" ++
                "ottled\":false,\"error\":\"Responses HTTPS request failed: ConnectionRefused\"",
        },
        .{
            .attempts = &.{
                .{ .status = 200, .body = "data: {\"type\":\"response.created\"}\n\n" },
                .{ .status = 200, .body = pong },
            },
            .retrying = "\"error_class\":\"premature_close\",\"attempt\":1,\"next_attempt\":2,\"" ++
                "max_attempts\":11,\"delay_ns\":585000000,\"server_requested_delay\":false,\"thr" ++
                "ottled\":false,\"error\":\"Responses WebSocket closed without a close frame\"",
        },
        // A terminal provider error and a status that is never retried end the call at once.
        .{
            .attempts = &.{.{ .status = 200, .body = quota }},
            .retrying = "",
            .failure = "Responses API returned an error event: " ++
                "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"insufficient_" ++
                "quota\"}}}",
        },
        .{
            .attempts = &.{.{ .status = 400, .body = "bad" }},
            .retrying = "",
            .failure = "Responses HTTPS request was rejected with HTTP 400: bad",
        },
    };
    for (cases) |case| {
        var host: TestHost = .{ .gpa = testing.allocator };
        defer host.deinit();
        const engine = try Engine.open(testing.allocator, .{}, host.sink());
        defer engine.close();
        try engine.command(
            "{\"type\":\"settings\",\"harness\":\"codex\",\"model\":\"custom-gpt\"}",
        );
        try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}");
        try host.serveAttempts(engine, case.attempts, true);
        try testing.expectEqual(case.attempts.len, host.requests.items.len);
        var retrying: ?[]const u8 = null;
        for (host.events.items) |e| if (retrying == null and std.mem.indexOf(
            u8,
            e,
            "model.attempt.retrying",
        ) != null) {
            retrying = e;
        };
        if (case.retrying.len > 0) try testing.expect(
            std.mem.indexOf(u8, retrying.?, case.retrying) != null,
        );
        const last = host.events.items[host.events.items.len - 1];
        if (case.failure) |text| {
            try expectFailure(text, last);
        } else try testing.expect(std.mem.indexOf(u8, last, "\"type\":\"run.completed\"") != null);
    }
}

/// A Chat Completions stream of `deltas` (each a chunk's `delta` object), then `finish`, usage,
/// and `[DONE]`, as the `generic-` scripts of tests/fixtures/zeptos stream.
fn chatStream(comptime deltas: []const []const u8, comptime finish: []const u8) []const u8 {
    comptime var body: []const u8 = "";
    inline for (deltas) |delta| body = body ++ "data: " ++
        "{\"id\":\"c\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":" ++ delta ++ ",\"finish_reason\":null}]}\n\n";
    return body ++ "data: " ++
        "{\"id\":\"c\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":" ++
        "{},\"finish_reason\":\"" ++ finish ++ "\"}]}\n\n" ++
        "data: " ++
        "{\"id\":\"c\",\"object\":\"chat.completion.chunk\",\"choices\":[],\"usage\":{\"prompt_t" ++
        "okens\":30,\"completion_tokens\":5,\"total_tokens\":35}}\n\ndata: [DONE]\n\n";
}

const chat_pong = chatStream(
    &.{ "{\"role\":\"assistant\",\"content\":\"po\"}", "{\"content\":\"ng\"}" },
    "stop",
);

test "the generic harness posts Chat Completions requests and sends a tool call and its result back" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command(
        "{\"type\":\"settings\",\"harness\":\"generic\",\"model\":\"custom-chat\",\"session_id\"" ++
            ":\"s1\",\"workdir\":\"/w\",\"date\":\"2026-11-18\"}",
    );
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"do it\"}");
    // An `exec_command` call whose arguments come in two fragments, then `Done.`.
    const call = chatStream(&.{
        "{\"role\":\"assistant\",\"content\":null}",
        "{\"tool_calls\":[{\"index\":0,\"id\":\"call_zcShell\",\"type\":\"function\",\"function" ++
            "\":{\"name\":\"exec_command\",\"arguments\":\"{\\\"c\"}}]}",
        "{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"md\\\":\\\"echo " ++
            "hi\\\"}\"}}]}",
    }, "tool_calls");
    const done = chatStream(&.{"{\"role\":\"assistant\",\"content\":\"Done.\"}"}, "stop");
    try host.serveScript(engine, &.{ call, done }, outTool);

    // The Chat Completions path after the base URL, and the system prompt first.
    try testing.expectEqual(@as(u32, 2), host.requests.items.len);
    const first = host.requests.items[0];
    const head = "POST /chat/completions\ncontent-type: application/json\naccept: " ++
        "text/event-stream\n\n{\"model\":\"custom-chat\",\"stream\":true,\"stream_options\":{\"i" ++
        "nclude_usage\":true},\"messages\":[{\"role\":\"system\",";
    try testing.expectEqualStrings(head, first[0..head.len]);
    var tool_payload: ?[]const u8 = null;
    for (host.ops.items, host.payloads.items) |op, payload| if (op.header.kind == .tool) {
        tool_payload = payload;
    };
    try testing.expectEqualStrings(
        "{\"id\":\"call_zcShell\",\"name\":\"exec_command\",\"input\":{\"cmd\":\"echo hi\"}}",
        tool_payload.?,
    );
    // The assistant message with the call as the model streamed it, and the tool message with
    // this host's result.
    const second = requestBody(host.requests.items[1]);
    const sent = "{\"role\":\"user\",\"content\":\"do " ++
        "it\"},{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"call_zcShell\"" ++
        ",\"type\":\"function\",\"function\":{\"name\":\"exec_command\",\"arguments\":\"{" ++
        "\\\"cmd\\\":\\\"echo " ++
        "hi\\\"}\"}}]},{\"role\":\"tool\",\"content\":\"out\\n\",\"tool_call_id\":\"call_zcShell" ++
        "\"}],\"tools\":[";
    try testing.expect(std.mem.indexOf(u8, second, sent) != null);
    var types_buffer: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "input.accepted run.started tool.call tool.result assistant.delta assistant.message " ++
            "run.completed ",
        host.eventTypes(&types_buffer),
    );

    // A second turn sends the first turn's text reply back as an assistant message.
    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"again\"}");
    try host.serveScript(engine, &.{chat_pong}, outTool);
    try testing.expect(
        std.mem.indexOf(
            u8,
            requestBody(host.requests.items[2]),
            "{\"role\":\"assistant\",\"content\":\"Done.\"},{\"role\":\"user\",\"content\":\"aga" ++
                "in\"}]",
        ) != null,
    );
}

test "generic failures retry by the Chat Completions rules, and an error chunk ends the turn" {
    const error_chunk = "data: " ++
        "{\"id\":\"c\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":" ++
        "{\"role\":\"assistant\",\"content\":\"Partial\"},\"finish_reason\":null}]}\n\ndata: " ++
        "{\"error\":{\"message\":\"The server is " ++
        "overloaded.\",\"type\":\"server_error\",\"code\":null}}\n\n";
    const cut = "data: " ++
        "{\"id\":\"c\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":" ++
        "{\"role\":\"assistant\",\"content\":\"Partial\"},\"finish_reason\":null}]}\n\n";
    // The classes of `classifyChatHttp` and the recovery causes. The waits are the Claude step's:
    // a 429 before the stream opened is patient, max(585, 1,171 jittered) ms, `retry-after`
    // raises a wait, and every other wait is the first backoff.
    const cases = [_]struct {
        attempts: []const Attempt,
        retrying: []const u8 = "",
        failure: ?[]const u8 = null,
    }{
        .{
            .attempts = &.{
                .{ .status = 500, .body = "boom" },
                .{ .status = 200, .body = chat_pong },
            },
            .retrying = "\"error_class\":\"provider_unavailable\",\"attempt\":1,\"next_attempt\"" ++
                ":2,\"max_attempts\":11,\"delay_ns\":585000000,\"server_requested_delay\":false," ++
                "\"throttled\":false,\"error\":\"Chat Completions HTTP 500: boom\"",
        },
        .{
            .attempts = &.{
                .{ .status = 429, .head = "retry-after: 2\n", .body = "{}" },
                .{ .status = 200, .body = chat_pong },
            },
            .retrying = "\"error_class\":\"rate_limited\",\"attempt\":1,\"next_attempt\":2,\"max" ++
                "_attempts\":10,\"delay_ns\":2340000000,\"server_requested_delay\":true,\"thrott" ++
                "led\":true,",
        },
        .{
            .attempts = &.{
                .{ .status = 0, .head = "ConnectionRefused" },
                .{ .status = 200, .body = chat_pong },
            },
            .retrying = "\"attempt\":1,\"next_attempt\":2,\"max_attempts\":11,\"delay_ns\":58500" ++
                "0000,\"server_requested_delay\":false,\"throttled\":false,\"error\":\"Chat " ++
                "Completions transport: ConnectionRefused\"",
        },
        // A status not retried, a used-up quota, an error chunk, and a stream that ends
        // before `[DONE]` end the call at once.
        .{
            .attempts = &.{.{ .status = 501, .body = "no" }},
            .failure = "Chat Completions HTTP 501: no",
        },
        .{
            .attempts = &.{
                .{ .status = 429, .body = "{\"error\":{\"code\":\"insufficient_quota\"}}" },
            },
            .failure = "Chat Completions HTTP 429: {\"error\":{\"code\":\"insufficient_quota\"}}",
        },
        .{
            .attempts = &.{.{ .status = 200, .body = error_chunk }},
            .failure = "Chat Completions stream error server_error: The server is overloaded.",
        },
        .{
            .attempts = &.{.{ .status = 200, .body = cut }},
            .failure = "Chat Completions stream ended before [DONE]",
        },
    };
    for (cases) |case| {
        var host: TestHost = .{ .gpa = testing.allocator };
        defer host.deinit();
        const engine = try Engine.open(testing.allocator, .{}, host.sink());
        defer engine.close();
        try engine.command(
            "{\"type\":\"settings\",\"harness\":\"generic\",\"model\":\"custom-chat\"}",
        );
        try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}");
        try host.serveAttempts(engine, case.attempts, true);
        try testing.expectEqual(case.attempts.len, host.requests.items.len);
        var retrying: ?[]const u8 = null;
        for (host.events.items) |e| if (retrying == null and std.mem.indexOf(
            u8,
            e,
            "model.attempt.retrying",
        ) != null) {
            retrying = e;
        };
        if (case.retrying.len > 0) try testing.expect(
            std.mem.indexOf(u8, retrying.?, case.retrying) != null,
        ) else try testing.expect(retrying == null);
        const last = host.events.items[host.events.items.len - 1];
        if (case.failure) |text| {
            try expectFailure(text, last);
        } else try testing.expect(std.mem.indexOf(u8, last, "\"type\":\"run.completed\"") != null);
    }
}

test "a switch to another harness sends history as one transcript in the new harness's shape" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    try engine.command(
        "{\"type\":\"settings\",\"session_id\":\"s1\",\"workdir\":\"/w\",\"date\":\"2026-11-18\"}",
    );
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"say hi\"}");
    // A switch waits for an idle session, and the running request keeps its harness.
    try testing.expectError(
        error.Busy,
        engine.command("{\"type\":\"switch\",\"harness\":\"codex\",\"model\":\"custom-gpt\"}"),
    );
    const call = try scriptedReply(
        testing.allocator,
        "",
        &.{.{ "toolu_1", "Bash", "{\"command\":\"echo hi\"}" }},
    );
    defer testing.allocator.free(call);
    const done = try scriptedReply(testing.allocator, "Done.", &.{});
    defer testing.allocator.free(done);
    try host.serveScript(engine, &.{ call, done }, echoTool);
    try testing.expectEqual(@as(usize, 4), engine.history.items.len);

    // Claude to Codex: one Responses user item after Codex's context, then the prompt.
    try engine.command("{\"type\":\"switch\",\"harness\":\"codex\",\"model\":\"custom-gpt\"}");
    try testing.expectEqual(@as(usize, 1), engine.history.items.len);
    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"again\"}");
    try host.serveScript(
        engine,
        try fixtureBodies(arena.allocator(), "core/fixtures/codex_exec_echo.json"),
        outTool,
    );
    try testing.expectEqual(@as(u32, 4), host.requests.items.len);
    const codex_request = host.requests.items[2];
    try testing.expect(std.mem.startsWith(u8, codex_request, "POST /responses\n"));
    const Item = struct {
        type: []const u8 = "",
        role: []const u8 = "",
        content: []const struct { text: []const u8 = "" } = &.{},
    };
    const Responses = struct { model: []const u8, input: []const Item };
    const sent = try std.json.parseFromSliceLeaky(
        Responses,
        arena.allocator(),
        requestBody(codex_request),
        .{ .ignore_unknown_fields = true },
    );
    try testing.expectEqualStrings("custom-gpt", sent.model);
    // Codex's developer items, the environment, the transcript, and the prompt.
    const n = sent.input.len;
    try testing.expect(n >= 4);
    for (sent.input[0 .. n - 3]) |item| try testing.expectEqualStrings("developer", item.role);
    try testing.expect(std.mem.startsWith(u8, sent.input[n - 3].content[0].text, "<environment_context>"));
    try testing.expectEqualStrings("user", sent.input[n - 2].role);
    // Hand-written from the claude turn: the prompt, the Bash call, echoTool's result, and the
    // reply. The attribution reminder and the environment message are left out.
    try testing.expect(std.mem.endsWith(
        u8,
        sent.input[n - 2].content[0].text,
        "<transcript>\nUser: say hi\n\nTool call Bash: {\"command\":\"echo hi\"}\n\n" ++
            "Tool result: hi\n\nAssistant: Done.\n\n</transcript>",
    ));
    try testing.expectEqualStrings("again", sent.input[n - 1].content[0].text);
    // Codex's own tools, which the model then calls.
    try testing.expect(std.mem.indexOf(u8, codex_request, "\"name\":\"exec_command\"") != null);
    try testing.expect(std.mem.indexOf(u8, codex_request, "\"name\":\"Bash\"") == null);

    // Codex to Chat Completions: the codex turn's call and output join the earlier transcript.
    try engine.command("{\"type\":\"switch\",\"harness\":\"generic\",\"model\":\"custom-chat\"}");
    try engine.command("{\"type\":\"send\",\"request_id\":\"r3\",\"text\":\"third\"}");
    try host.serveScript(engine, &.{chat_pong}, outTool);
    const chat_request = host.requests.items[4];
    try testing.expect(std.mem.startsWith(u8, chat_request, "POST /chat/completions\n"));
    const Message = struct { role: []const u8, content: ?[]const u8 = null };
    const chat_sent = try std.json.parseFromSliceLeaky(
        struct { model: []const u8, messages: []const Message },
        arena.allocator(),
        requestBody(chat_request),
        .{ .ignore_unknown_fields = true },
    );
    try testing.expectEqualStrings("custom-chat", chat_sent.model);
    // Codex's prompt and permissions as system messages, its environment, the transcript, and
    // the prompt.
    const m = chat_sent.messages.len;
    try testing.expectEqual(5, m);
    for (chat_sent.messages[0 .. m - 3]) |message| try testing.expectEqualStrings("system", message.role);
    try testing.expect(std.mem.startsWith(u8, chat_sent.messages[m - 3].content.?, "<environment_context>"));
    try testing.expectEqualStrings("user", chat_sent.messages[m - 2].role);
    const text = chat_sent.messages[m - 2].content.?;
    try testing.expect(std.mem.indexOf(u8, text, "User: again\n\nTool call exec_command: {\"cmd\": \"echo hi\"}\n\nTool result: out\n\nAssistant: Done.\n\n</transcript>") != null);
    // Codex's context items are its own, so the transcript leaves them out.
    try testing.expect(std.mem.indexOf(u8, text, "<environment_context>") == null);
    try testing.expect(std.mem.indexOf(u8, text, "permissions instructions") == null);
    try testing.expectEqualStrings("third", chat_sent.messages[m - 1].content.?);
}

test "a journaled switch stores a checkpoint of the new harness, and a resume on the old one is refused" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try openJournaled(&host, "2026-11-18");
    defer engine.close();
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"ping\"}");
    try host.serve(engine, 200, hello_body, 4096);
    try engine.command("{\"type\":\"switch\",\"harness\":\"codex\",\"model\":\"custom-gpt\"}");
    // The command sent the checkpoint's store, which the host answers.
    const op = host.ops.items[host.ops.items.len - 1];
    try testing.expectEqual(OpKind.store, op.header.kind);
    try testing.expect(try host.store(engine, op.header, host.payloads.items[host.payloads.items.len - 1]));
    // The last record is the checkpoint, which holds the converted history and its harness.
    const last = host.stored.items[host.stored.items.len - 1];
    try testing.expectEqual(checkpoint_record, last[12]);
    const command = try resumeCommand(host.stored.items);
    defer testing.allocator.free(command);
    const settings = "{\"type\":\"settings\",\"workdir\":\"/w\",\"date\":\"2026-11-18\",\"sessio" ++
        "n_id\":\"s1\",\"journal\":true";

    var resumed_host: TestHost = .{ .gpa = testing.allocator, .journal = true };
    defer resumed_host.deinit();
    const resumed = try Engine.open(testing.allocator, .{}, resumed_host.sink());
    defer resumed.close();
    try resumed.command(settings ++ ",\"harness\":\"codex\",\"model\":\"custom-gpt\"}");
    try resumed.command(command);
    try expectSameHistory(engine, resumed);

    // The old harness would send Responses items as Messages, so the resume is refused.
    var old_host: TestHost = .{ .gpa = testing.allocator, .journal = true };
    defer old_host.deinit();
    const old = try Engine.open(testing.allocator, .{}, old_host.sink());
    defer old.close();
    try old.command(settings ++ "}");
    try testing.expectError(error.Conflict, old.command(command));
    try testing.expectEqual(@as(usize, 0), old.history.items.len);
}

test "a switch to another harness keeps what only the old one offers, and refuses it otherwise" {
    var host: TestHost = .{ .gpa = testing.allocator };
    defer host.deinit();
    const engine = try Engine.open(testing.allocator, .{}, host.sink());
    defer engine.close();
    // An empty history changes the harness at once.
    try engine.command("{\"type\":\"switch\",\"harness\":\"codex\",\"model\":\"custom-gpt\"}");
    try testing.expectEqual(Harness.codex, engine.harness);
    try testing.expectEqualStrings("custom-gpt", engine.model);
    try testing.expectError(
        error.InvalidCommand,
        engine.command("{\"type\":\"switch\",\"harness\":\"other\",\"model\":\"m\"}"),
    );
}
