//! The voice behind the C library's `zv_*`, with the names the SDK uses. blood/capi/voice.c lists
//! the inputs and actions, which cross as JSON.
const std = @import("std");
const json = std.json;

/// The realtime protocol a voice speaks, in the order of `zv_open`'s numbers.
pub const Dialect = enum(u32) { gpt_live = 0, gemini = 1 };

/// The GPT-Live model.
pub const model = "gpt-live-1.1";
/// The Gemini Live model.
pub const gemini_model = "gemini-4-live";
/// The most bytes in one append to GPT-Live.
pub const max_append_bytes = 500;
/// The function Gemini delegates through.
pub const delegate_function = "delegate";
/// The outcome of a delegation Gemini cancelled.
pub const cancelled = "The voice model cancelled the delegation.";
/// The first words of the thread so far.
pub const history_header = "The thread so far, before this voice session started:";
/// The most bytes of the thread so far sent when the voice starts.
pub const max_history_bytes = 4000;

/// What the session's agent did, reduced from one session event.
pub const Event = union(enum) {
    prompt: struct { request_id: []const u8, text: []const u8 },
    /// The running request `request_id` read request `from`'s prompt.
    steered: struct { request_id: []const u8, from: []const u8 },
    started: struct { request_id: []const u8 },
    message: struct { request_id: []const u8, text: []const u8 },
    tool: struct { request_id: []const u8, tool: []const u8 },
    completed: struct { request_id: []const u8 },
    failed: struct { request_id: []const u8, reason: []const u8 },
};

pub const Input = union(enum) {
    /// One server event as JSON text.
    live: []const u8,
    /// The transport closed, with its reason.
    disconnected: []const u8,
    /// A session event from before the voice started.
    history: Event,
    /// A session event as the session publishes it.
    event: Event,
    /// How the host's send of a `route` ended: the request id it sent, or why it failed.
    routed: struct {
        id: []const u8,
        result: union(enum) { request_id: []const u8, failed: []const u8 },
    },
    /// End the voice.
    close,
};

/// How the agent answered one or more delegations.
pub const Outcome = union(enum) {
    /// The request's last assistant message.
    answered: []const u8,
    /// Why there is no answer.
    failed: []const u8,

    pub fn text(outcome: Outcome) []const u8 {
        return switch (outcome) {
            inline else => |t| t,
        };
    }
};

/// One thing the host does. Its slices live until the next `step`.
pub const Action = union(enum) {
    /// Send this client event to the voice model.
    send: []const u8,
    /// Send `prompt` to the session with `steer`, then step `.routed` with the same `id`.
    route: struct { id: []const u8, prompt: []const u8 },
    /// The voice model delegated `id`. Without a prompt it waits for the next request to end.
    delegated: struct { id: []const u8, prompt: ?[]const u8 },
    /// The host's send of a delegation's prompt ended.
    routed: struct {
        id: []const u8,
        prompt: []const u8,
        request_id: ?[]const u8,
        failed: ?[]const u8,
    },
    /// An answer reached the delegations `ids`, spoken under the last one while the voice is open.
    settled: struct { ids: []const []const u8, outcome: Outcome },
    /// The voice model reported an error.
    live_error: struct { code: ?[]const u8, message: []const u8 },
    /// An input this voice cannot use.
    unexpected: []const u8,
    /// The voice ended, with the reason.
    ended: []const u8,
};

/// The session the voice model runs. Null takes the library's default.
pub const Config = struct {
    dialect: Dialect = .gpt_live,
    model: ?[]const u8 = null,
    voice: ?[]const u8 = null,
    instructions: ?[]const u8 = null,
};

const Handle = opaque {};
const Result = opaque {};

extern fn zv_open(dialect: u32) ?*Handle;
extern fn zv_close(voice: ?*Handle) void;
extern fn zv_step(voice: ?*Handle, input: [*]const u8, len: u32) ?*Result;
extern fn zv_session_config(config: [*]const u8, len: u32) ?*Result;
extern fn zv_result_ptr(result: *const Result) [*]const u8;
extern fn zv_result_len(result: *const Result) u32;
extern fn zv_result_free(result: *Result) void;

/// One voice. A library out of memory leaves no handle, and each step then reports it.
pub const Conversation = struct {
    handle: ?*Handle,
    /// The actions of the last step.
    arena: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator, dialect: Dialect) Conversation {
        return .{ .handle = zv_open(@backingInt(dialect)), .arena = .init(gpa) };
    }

    pub fn deinit(self: *Conversation) void {
        zv_close(self.handle);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Takes one input and returns what the host does, in order.
    pub fn step(self: *Conversation, input: Input) error{OutOfMemory}![]const Action {
        var text: std.Io.Writer.Allocating = .init(self.arena.child_allocator);
        defer text.deinit();
        writeInput(&text.writer, input) catch return error.OutOfMemory;
        const bytes = text.written();
        const result = zv_step(self.handle, bytes.ptr, @intCast(bytes.len)) orelse
            return error.OutOfMemory;
        defer zv_result_free(result);

        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();
        const wire = json.parseFromSliceLeaky([]const Wire, arena, textOf(result), .{
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        const actions = try arena.alloc(Action, wire.len);
        for (wire, actions) |from, *to| to.* = from.action();
        return actions;
    }
};

/// Returns the session config for `config`, which the caller owns.
pub fn sessionConfig(gpa: std.mem.Allocator, config: Config) error{OutOfMemory}![]u8 {
    const bytes = try json.Stringify.valueAlloc(gpa, .{
        .dialect = switch (config.dialect) {
            .gpt_live => "gpt-live",
            .gemini => "gemini",
        },
        .model = config.model,
        .voice = config.voice,
        .instructions = config.instructions,
    }, .{});
    defer gpa.free(bytes);
    const result = zv_session_config(bytes.ptr, @intCast(bytes.len)) orelse
        return error.OutOfMemory;
    defer zv_result_free(result);
    return gpa.dupe(u8, textOf(result));
}

fn textOf(result: *const Result) []const u8 {
    return zv_result_ptr(result)[0..zv_result_len(result)];
}

fn writeInput(w: *std.Io.Writer, input: Input) std.Io.Writer.Error!void {
    try w.print("{{\"type\":\"{t}\"", .{input});
    switch (input) {
        .live => |text| try writeMember(w, "json", text),
        .disconnected => |reason| try writeMember(w, "reason", reason),
        .history, .event => |event| switch (event) {
            inline else => |members, kind| {
                try writeMember(w, "kind", @tagName(kind));
                inline for (comptime std.meta.fieldNames(@TypeOf(members))) |name|
                    try writeMember(w, name, @field(members, name));
            },
        },
        .routed => |routed| {
            try writeMember(w, "id", routed.id);
            switch (routed.result) {
                inline else => |text, name| try writeMember(w, @tagName(name), text),
            }
        },
        .close => {},
    }
    try w.writeByte('}');
}

fn writeMember(w: *std.Io.Writer, name: []const u8, value: []const u8) std.Io.Writer.Error!void {
    try w.print(",\"{s}\":{f}", .{ name, json.fmt(value, .{}) });
}

/// The members of every action, of which each type holds its own.
const Wire = struct {
    type: std.meta.Tag(Action),
    code: ?[]const u8 = null,
    event: []const u8 = "",
    failed: ?[]const u8 = null,
    id: []const u8 = "",
    ids: []const []const u8 = &.{},
    message: []const u8 = "",
    outcome: std.meta.Tag(Outcome) = .failed,
    prompt: ?[]const u8 = null,
    reason: []const u8 = "",
    request_id: ?[]const u8 = null,
    text: []const u8 = "",

    fn action(w: Wire) Action {
        return switch (w.type) {
            .send => .{ .send = w.event },
            .route => .{ .route = .{ .id = w.id, .prompt = w.prompt.? } },
            .delegated => .{ .delegated = .{ .id = w.id, .prompt = w.prompt } },
            .routed => .{ .routed = .{
                .id = w.id,
                .prompt = w.prompt.?,
                .request_id = w.request_id,
                .failed = w.failed,
            } },
            .settled => .{ .settled = .{ .ids = w.ids, .outcome = switch (w.outcome) {
                .answered => .{ .answered = w.text },
                .failed => .{ .failed = w.text },
            } } },
            .live_error => .{ .live_error = .{ .code = w.code, .message = w.message } },
            .unexpected => .{ .unexpected = w.text },
            .ended => .{ .ended = w.reason },
        };
    }
};
