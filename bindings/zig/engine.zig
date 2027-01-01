//! The engine behind the C library's `zeptos_*`, with the names the SDK, the host and the CLI use.
//! One session lives behind a handle. The library passes operations and events to the `Sink` before a
//! call returns, and after each call the fields of `Engine` say where the session stands.
const std = @import("std");
const core = @import("core");
const families = @import("families");

pub const OpKind = enum(u16) {
    /// A model request: an HTTP/1.1 style head, then the body. The host adds the base URL and credentials.
    fetch = 1,
    /// Read up to `limit` bytes of the body of fetch `stream`.
    read = 2,
    /// Release fetch `stream`.
    close = 3,
    /// Run a tool call. Payload: `{"id":...,"name":...,"input":{...}}`.
    tool = 4,
    /// Ask whether a tool call may run.
    permit = 5,
    /// Stop operation `stream`, whose answer the engine no longer waits for.
    cancel = 6,
    /// Hold the turn, which would end.
    hold = 7,
    /// Wait before the next attempt of a model call. Payload: milliseconds, as decimal digits.
    wait = 8,
    /// Append one journal record to the session's store.
    store = 9,
    /// Run or resume a Code Mode cell.
    cell = 10,
    /// Run the host's hooks for one event.
    hook = 11,
    /// Attach the named hand for this turn.
    select_hand = 12,
};

/// The flag of a `tool` operation for a Code Mode cell's nested call.
pub const nested_flag: u16 = 1;
/// The flag of a `tool` operation for an `exec` or `wait` call that runs on the session's hand.
pub const cell_flag: u16 = 2;
/// The model of a session whose host names none.
pub const default_model = "claude-opus-5-5";

/// The fixed header in front of every operation.
pub const OpHeader = extern struct {
    /// Unique per engine, never reused. The host passes it back to `complete`.
    id: u64,
    node: u64,
    /// The operation that `read`, `close` and `cancel` are about.
    stream: u64,
    hand: u32,
    kind: OpKind,
    flags: u16,
    /// Payload bytes after the header.
    len: u32,
    /// For `read`: the most bytes the host may answer with.
    limit: u32,
};

/// The bounds a host may set. Reaching one fails the run with a typed reason.
pub const Limits = extern struct {
    event_bytes: u32 = 64 << 10,
    read_bytes: u32 = 16 << 10,
    scratch_bytes: u32 = 64 << 10,
    reply_bytes: u32 = 1 << 20,
    request_bytes: u32 = 32 << 20,
    tool_calls: u32 = 64,
    result_bytes: u32 = 8 << 20,
    queue: u32 = 16,
    model_calls: u32 = 500,
};

/// What `zeptos_command` and `zeptos_complete` answer.
pub const Status = enum(i32) {
    ok = 0,
    out_of_memory = -1,
    invalid_command = -2,
    busy = -3,
    no_run = -4,
    unknown_operation = -5,
    invalid_argument = -6,
    queue_full = -7,
    not_queued = -8,
    not_running = -9,
    conflict = -10,
    corrupt = -11,
    limit_exceeded = -12,
    unsupported = -13,
};

pub const Error = error{
    OutOfMemory,
    InvalidCommand,
    Busy,
    NoRun,
    UnknownOperation,
    QueueFull,
    NotQueued,
    NotRunning,
    Conflict,
    Corrupt,
    LimitExceeded,
    Unsupported,
};

/// Where a session's operations and events go. Neither callback may call the engine. The payload of a
/// `fetch` stays until the engine closes the fetch, that of a `store` until the host answers it, and
/// any other until the callback returns.
pub const Sink = struct {
    ctx: ?*anyopaque,
    op: *const fn (ctx: ?*anyopaque, header: *const OpHeader, payload: []const u8) void,
    emit: *const fn (ctx: ?*anyopaque, event: []const u8) void,
    /// The events the host has hooks for now, one bit for each of `core.hooks.Event`. Each command,
    /// answer and poll asks, so a change on any thread counts from the next one.
    hooks: ?*const fn (ctx: ?*anyopaque) u8 = null,
};

pub const Harness = enum { claude, plain, codex, generic, grok, gemini };

/// Whether this build links `harness`.
pub fn serves(comptime harness: Harness) bool {
    return switch (harness) {
        .claude, .plain => families.anthropic,
        .codex => families.openai,
        .grok => families.openai and families.anthropic,
        .generic => families.chat,
        .gemini => families.gemini,
    };
}

/// Whether this build links a harness that calls MCP tools.
pub const serves_mcp = serves(.claude) or serves(.codex);

/// Where a session is between two calls.
pub const Phase = enum(u8) {
    idle,
    queued,
    fetching,
    streaming,
    retrying,
    holding,
    hooking,
    selecting,
    tools,
    journaling,
    closing,
};

/// How a request the session holds stands.
pub const Standing = enum(u8) { queued, started, steered, dequeued };

/// A request of the session.
pub const Request = struct {
    id: []const u8,
    state: Standing,
    /// It ran to an end that the journal holds.
    ended: bool,
};

const Host = extern struct {
    ctx: ?*anyopaque,
    op: *const fn (?*anyopaque, *const OpHeader, [*]const u8, usize) callconv(.c) void,
    emit: *const fn (?*anyopaque, [*]const u8, usize) callconv(.c) void,
};

extern fn zeptos_open(limits: ?*const Limits, host: ?*const Host) ?*anyopaque;
extern fn zeptos_close(engine: ?*anyopaque) void;
extern fn zeptos_command(engine: ?*anyopaque, ptr: ?[*]const u8, len: usize) i32;
extern fn zeptos_complete(engine: ?*anyopaque, id: u64, status: u32, ptr: ?[*]const u8, len: usize) i32;
extern fn zeptos_poll(engine: ?*anyopaque) u32;
extern fn zeptos_state(engine: ?*anyopaque, len: *usize) ?[*]const u8;
extern fn zeptos_requests(engine: ?*anyopaque, len: *usize) ?[*]const u8;
extern fn zeptos_standing(engine: ?*anyopaque, id: [*]const u8, len: usize) i32;
// Only a traced library has these two.
extern fn zeptos_trace(engine: *anyopaque, records: *[*]const u8, len: *usize) ?*anyopaque;
extern fn zeptos_trace_free(records: *anyopaque) void;

/// One session. Every field but `gpa` is read only.
pub const Engine = struct {
    gpa: std.mem.Allocator,
    handle: *anyopaque,
    sink: Sink,
    hook_bits: u8 = 0,
    phase: Phase = .idle,
    /// A store failed, or a yield ended the session here.
    stopped: bool = false,
    /// The engine stopped for a yield, and every record it made is stored.
    yielded: bool = false,
    /// The host asked for a yield.
    yield_asked: bool = false,
    /// A manual compaction runs in place of a turn.
    manual: bool = false,
    journal_on: bool = false,
    /// The hooks of a steer have yet to answer.
    asking: bool = false,
    /// The host has yet to answer a `store`.
    storing: bool = false,
    /// A turn runs, whose request is `request_id`.
    running: bool = false,
    model: []const u8 = default_model,
    request_id: []const u8 = "",
    /// The effort a child inherits, empty for the API's own.
    effort: []const u8 = "",
    active_hand: []const u8 = "",
    /// Why every later run fails, once a store failed or a resume was refused.
    broken: ?[]const u8 = null,

    /// What a traced library recorded (tests/traces/library.sh), which the host writes to `trace_dir`.
    trace_log: std.ArrayList(u8) = .empty,

    /// The directory that the host of a trace build (`zig build traces`) writes its traces to.
    pub const trace_dir: ?[]const u8 = if (@hasDecl(families, "trace_dir")) families.trace_dir else null;

    pub fn open(gpa: std.mem.Allocator, limits: Limits, sink: Sink) Error!*Engine {
        const self = try gpa.create(Engine);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .handle = undefined, .sink = sink };
        const host: Host = .{ .ctx = self, .op = onOp, .emit = onEmit };
        self.handle = zeptos_open(&limits, &host) orelse return error.OutOfMemory;
        errdefer zeptos_close(self.handle);
        self.look();
        if (self.stopped) return error.OutOfMemory;
        return self;
    }

    pub fn close(self: *Engine) void {
        zeptos_close(self.handle);
        self.trace_log.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    pub fn command(self: *Engine, bytes: []const u8) Error!void {
        self.askHooks();
        const status = zeptos_command(self.handle, bytes.ptr, bytes.len);
        self.look();
        return refusal(status);
    }

    /// Answers operation `id`.
    pub fn complete(self: *Engine, id: u64, status: u32, bytes: []const u8) Error!void {
        self.askHooks();
        const answer = zeptos_complete(self.handle, id, status, bytes.ptr, bytes.len);
        self.look();
        return refusal(answer);
    }

    /// Runs until no progress is possible, and returns how many operations the engine waits for.
    pub fn poll(self: *Engine) u32 {
        self.askHooks();
        const open_ops = zeptos_poll(self.handle);
        self.look();
        return open_ops;
    }

    /// Whether the session holds request `id`, live or restored from the journal (`specs/008-inbox`, X6).
    pub fn knows(self: *const Engine, id: []const u8) bool {
        return self.standing(id) != null;
    }

    pub fn standing(self: *const Engine, id: []const u8) ?Standing {
        const code = zeptos_standing(self.handle, id.ptr, id.len);
        return if (code < 0) null else @fromBackingInt(@intCast(code));
    }

    pub fn childEffort(self: *const Engine) []const u8 {
        return self.effort;
    }

    /// The requests of the session, and the indexes of the waiting ones, the next one first. Both stay
    /// in `arena`.
    pub fn requests(self: *Engine, arena: std.mem.Allocator) error{OutOfMemory}!struct { []const Request, []const u32 } {
        var len: usize = 0;
        const at = zeptos_requests(self.handle, &len) orelse return error.OutOfMemory;
        var from: Reader = .{ .bytes = try arena.dupe(u8, at[0..len]) };
        const all = try arena.alloc(Request, from.word());
        for (all) |*r| r.* = .{
            .state = @fromBackingInt(from.byte()),
            .ended = from.byte() != 0,
            .id = from.text(),
        };
        const waiting = try arena.alloc(u32, from.word());
        for (waiting) |*index| index.* = from.word();
        std.debug.assert(from.bytes.len == 0);
        // The library writes both answers to one buffer, which the texts of `look` point into.
        self.look();
        return .{ all, waiting };
    }

    /// Reads where the session stands. The texts stay until the next call. The library has no state to
    /// give once memory ran out in a call, which ends the session.
    fn look(self: *Engine) void {
        var len: usize = 0;
        const at = zeptos_state(self.handle, &len) orelse {
            self.stopped = true;
            self.broken = "out of memory";
            self.model = "";
            self.request_id = "";
            self.effort = "";
            self.active_hand = "";
            return;
        };
        var from: Reader = .{ .bytes = at[0..len] };
        self.phase = @fromBackingInt(from.byte());
        const flags = from.byte();
        self.stopped = flags & 1 != 0;
        self.yielded = flags & 2 != 0;
        self.manual = flags & 4 != 0;
        self.journal_on = flags & 8 != 0;
        self.asking = flags & 16 != 0;
        self.running = flags & 32 != 0;
        self.storing = flags & 128 != 0;
        self.yield_asked = from.byte() != 0;
        self.model = from.text();
        self.request_id = from.text();
        self.effort = from.text();
        self.active_hand = from.text();
        const why = from.text();
        self.broken = if (flags & 64 != 0) why else null;
        std.debug.assert(from.bytes.len == 0);
        // A record that is lost would let the check pass on less than the engine did.
        if (trace_dir != null) self.takeTrace() catch @panic("out of memory for a trace");
    }

    fn takeTrace(self: *Engine) error{OutOfMemory}!void {
        var at: [*]const u8 = undefined;
        var len: usize = 0;
        const records = zeptos_trace(self.handle, &at, &len) orelse return error.OutOfMemory;
        defer zeptos_trace_free(records);
        try self.trace_log.appendSlice(self.gpa, at[0..len]);
    }

    /// Names the events the host has hooks for now, when they changed.
    fn askHooks(self: *Engine) void {
        const ask = self.sink.hooks orelse return;
        const bits = ask(self.sink.ctx);
        if (bits == self.hook_bits) return;
        var buffer: [256]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        out.writeAll("{\"type\":\"hooks\",\"hooks\":[") catch unreachable;
        var first = true;
        for (std.enums.values(core.hooks.Event)) |event| {
            if (bits & @as(u8, 1) << @intCast(@backingInt(event)) == 0) continue;
            out.print("{s}\"{s}\"", .{ if (first) "" else ",", event.name() }) catch unreachable;
            first = false;
        }
        out.writeAll("]}") catch unreachable;
        // Only a stopped engine refuses it, and that one asks no hook.
        if (zeptos_command(self.handle, out.buffered().ptr, out.end) == 0) self.hook_bits = bits;
    }

    fn onOp(ctx: ?*anyopaque, header: *const OpHeader, payload: [*]const u8, len: usize) callconv(.c) void {
        const self: *Engine = @ptrCast(@alignCast(ctx.?));
        self.sink.op(self.sink.ctx, header, payload[0..len]);
    }

    fn onEmit(ctx: ?*anyopaque, event: [*]const u8, len: usize) callconv(.c) void {
        const self: *Engine = @ptrCast(@alignCast(ctx.?));
        self.sink.emit(self.sink.ctx, event[0..len]);
    }
};

const Reader = struct {
    bytes: []const u8,

    fn byte(r: *Reader) u8 {
        defer r.bytes = r.bytes[1..];
        return r.bytes[0];
    }

    fn word(r: *Reader) u32 {
        defer r.bytes = r.bytes[4..];
        return std.mem.readInt(u32, r.bytes[0..4], .little);
    }

    fn text(r: *Reader) []const u8 {
        const len = r.word();
        defer r.bytes = r.bytes[len..];
        return r.bytes[0..len];
    }
};

fn refusal(status: i32) Error!void {
    return switch (@as(Status, @fromBackingInt(status))) {
        .ok => {},
        .out_of_memory => error.OutOfMemory,
        .invalid_command => error.InvalidCommand,
        .busy => error.Busy,
        .no_run => error.NoRun,
        .unknown_operation => error.UnknownOperation,
        // Only a call without an engine or its bytes gets it.
        .invalid_argument => unreachable,
        .queue_full => error.QueueFull,
        .not_queued => error.NotQueued,
        .not_running => error.NotRunning,
        .conflict => error.Conflict,
        .corrupt => error.Corrupt,
        .limit_exceeded => error.LimitExceeded,
        .unsupported => error.Unsupported,
    };
}
