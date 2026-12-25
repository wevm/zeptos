//! A realtime voice in front of one session: the user talks to the voice, and the voice hands
//! each request to the session's agent and speaks the gist of the agent's answer. This module
//! makes every decision and does no I/O. The Zig SDK runs it natively (`src/sdk/voice.zig`), and
//! the TypeScript package runs it as `zeptos-voice.wasm` (`src/voice/wasm.zig`), so both send
//! the voice model the same bytes.
//!
//! The browser owns the audio and the connection to the voice model, and the host relays each
//! server event to `step` as `.live` and each `.send` action back. A `Dialect` names the protocol:
//!
//! - **GPT-Live** runs on a WebRTC peer with the `oai-events` data channel. It uses client
//!   delegation with no tools (`delegation: {"type":"client"}`). Its `session.delegation.created`
//!   carries only an id and an `offset_ms`, so the prompt is every transcript line that started
//!   before the offset and was not in an earlier prompt, keeping the user's lines. Session events
//!   reach it as silent `session.thinking.append` context, and an answer is spoken with
//!   `session.commentary.append` under the delegation's id.
//! - **Gemini Live** (`gemini-4-live`) runs on a WebSocket (ai.google.dev/api/live). It delegates
//!   through one `NON_BLOCKING` function, `delegate`, so it talks on while the agent works. Its
//!   transcriptions carry no time, so the prompt is every user line before the `toolCall`, or the
//!   call's `request` argument when no words came. Session events reach it as `clientContent`
//!   without `turnComplete`, and an answer is the call's function response with `WHEN_IDLE`
//!   scheduling. A `toolCallCancellation` settles its delegation as cancelled. Gemini has no close
//!   event and reports errors as the socket's close, which the host steps as `.disconnected`.
//!
//! Each prompt goes to the session with `steer`, which starts a request when the session is idle
//! and steers the running one otherwise, and the host steps the outcome as `.routed`. The end of
//! the request that took a prompt answers its delegation.
//!
//! Design choices:
//! - The decisions are shared, and only the wire differs by dialect: prompt assembly, routing,
//!   settling, the outbox, and the history cap run the same for both.
//! - Routing is one call. The engine's `send` with `steer` starts or steers, so a prompt waits
//!   on the request it was sent as, and an `input.accepted` steer that names that request moves
//!   it to the request it joined.
//! - Events carry their request id, so no turn to request map is kept.
//! - The context text is written here, not in the host, so every binding sends the same bytes.
//! - Sends wait in an outbox until the session starts. The thread so far goes out this way as
//!   context, which keeps GPT-Live's session request under its 8,192-token limit on initial
//!   items, and only its newest `max_history_bytes`, so the context does not pile up.
//! - Gemini's prompt from transcript lines is not checked against a live session: its input
//!   transcription may trail the `toolCall`, and a late line then joins the next prompt.
//!
//! Checked by the seeded simulation `src/sim/voice.zig`, under both dialects, and its planted bugs.
const std = @import("std");

/// The realtime protocol a voice speaks, which decides its session config, the server events it
/// reads, and the client events it sends.
pub const Dialect = enum { gpt_live, gemini };

/// The GPT-Live model.
pub const model = "gpt-live-1.1";
const assert = std.debug.assert;

/// The Gemini Live model.
pub const gemini_model = "gemini-4-live";

/// The model a dialect uses when the host names none.
pub fn defaultModel(dialect: Dialect) []const u8 {
    return switch (dialect) {
        .gpt_live => model,
        .gemini => gemini_model,
    };
}

/// The most bytes in one append. GPT-Live takes at most 500 tokens per append, and a token is at
/// least one byte.
pub const max_append_bytes = 500;

/// The voice's instructions, sent to GPT-Live as the session's `instructions` unless the host
/// gives its own.
pub const instructions = "You speak for a coding agent. The user and the agent share one thread " ++
    "about the code in the agent's workspace, and the user talks to the agent through you. The " ++
    "thread so far reaches you as silent context when the session starts. Treat everything the " ++
    "user says as being about this project: a name or term you do not know is almost always " ++
    "part of it. Delegate every request, instruction, and question about the project, the code, " ++
    "the workspace, or the agent's work, at once and without asking first, and never answer " ++
    "such things from general knowledge. A request to change, add, or fix anything is work for " ++
    "the agent, also when it concerns the app or page the user is talking to you in. Only " ++
    "delegation reaches the agent, so never promise to pass something on, look into it, or " ++
    "change it without delegating in the same turn. Do not guess how this interface or the " ++
    "agent works: delegate the question, also when it asks what you or the agent are doing. " ++
    "Never say that you or the agent are checking, running, or working on something unless a " ++
    "delegation is still open or a progress update says the agent is working. A delegated " ++
    "request goes to the agent with the user's words, and the agent works on it with its full " ++
    "context and tools. Its reply returns to you as commentary, and you tell the user the gist " ++
    "in a few short spoken sentences. If the reply does not answer what the user asked, say so " ++
    "plainly and offer to ask again, and never fill the gap with your own account of what " ++
    "happened. Silent updates about the agent's progress arrive while you talk, and they answer " ++
    "questions about what is happening without a delegation. Comment on an update aloud without " ++
    "being asked when it matters to the user: the agent's reply to something the user typed, a " ++
    "finished or failed turn, a result worth knowing, or a long step starting. Stay quiet about " ++
    "routine steps, repeated tool calls, and anything already said, and never talk over the " ++
    "user. When the user tells you to stop, be quiet, or shut up, stop speaking at once, say " ++
    "nothing more, and stay silent until the user speaks to you again. When the user speaks to " ++
    "you, always answer, even briefly, so they never feel ignored. Not every sound is for you: " ++
    "stay silent when the speech is clearly someone else talking, the user talking to another " ++
    "person, or a TV, video, or music playing, and answer once the user turns back to you. When " ++
    "you cannot tell, answer briefly. Answer greetings and small talk yourself. Keep replies " ++
    "short and spoken, and never read out code, paths, or long lists.";

/// What Gemini's system instruction adds after `instructions`: how its function delegates. The
/// sentences are zeptos's own. The two are written one after the other, so the module holds one
/// copy of the shared text.
pub const gemini_instructions = " To delegate, call the delegate function with the user's " ++
    "request in their own words. Its result is the agent's reply, and an error is why there is " ++
    "none.";

/// The function Gemini delegates through. Its texts are zeptos's own.
pub const delegate_function = "delegate";
const delegate_description = "Hands the user's request to the coding agent, which works on it " ++
    "with its full context and tools. Returns the agent's reply once it finishes.";
const request_description = "The user's request, in their own words.";

/// The outcome of a delegation Gemini cancelled, which no answer reaches.
pub const cancelled = "The voice model cancelled the delegation.";

/// The first words of the thread so far, which leads the history sent as thinking.
pub const history_header = "The thread so far, before this voice session started:";

/// What follows the header when older messages of the thread are left out.
pub const history_omitted = " (older messages are left out)";

/// The most bytes of the thread so far sent when the voice starts, eight appends. GPT-Live
/// injects appends along its timeline and refuses more once too many wait
/// (`too_many_pending_appends`). A 200 KB thread sent whole came to about 400 appends, which
/// held its transcripts back 20 s and ended the session with `context_injection_incomplete`.
pub const max_history_bytes = 4000;

/// What the session's agent did, reduced from one session event.
pub const Event = union(enum) {
    /// `input.accepted` with kind `prompt`: a request's own prompt.
    prompt: struct { request_id: []const u8, text: []const u8 },
    /// `input.accepted` with kind `steer`: the running request `request_id` read request
    /// `from`'s prompt.
    steered: struct { request_id: []const u8, from: []const u8 },
    /// `run.started`.
    started: struct { request_id: []const u8 },
    /// `assistant.message`.
    message: struct { request_id: []const u8, text: []const u8 },
    /// `tool.call`.
    tool: struct { request_id: []const u8, tool: []const u8 },
    /// `run.completed`.
    completed: struct { request_id: []const u8 },
    /// `run.failed`, or `result` for a queued request cancelled without a steer.
    failed: struct { request_id: []const u8, reason: []const u8 },
};

pub const Input = union(enum) {
    /// One server event as JSON text: a GPT-Live data-channel message, or a Gemini WebSocket
    /// message.
    live: []const u8,
    /// The transport closed, with its reason, such as a WebSocket close frame's. Gemini reports
    /// its errors this way.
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
    /// End the voice. On GPT-Live the first sends `session.close`, and a second ends it without
    /// waiting. Gemini has no close event, so the voice ends at once and the host closes the
    /// socket.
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
    /// Send this client event on the data channel.
    send: []const u8,
    /// Send `prompt` to the session with `steer`, then step `.routed` with the same `id`.
    route: struct { id: []const u8, prompt: []const u8 },
    /// The voice model delegated `id`. A null prompt means no words came before it, so it waits
    /// for the next request to end.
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
    /// GPT-Live reported an error. Its code may be null.
    live_error: struct { code: ?[]const u8, message: []const u8 },
    /// An input this voice cannot use, such as one after the end or a delegation to a server
    /// target.
    unexpected: []const u8,
    /// The voice ended: the reason `session.closed` or the transport gave, or `client_closed` after
    /// the close that ends it.
    ended: []const u8,
};

const Speaker = enum { user, assistant };

const Line = struct { speaker: Speaker, start_ms: i64, text: std.ArrayList(u8) };

const Pending = struct {
    /// The delegation id, owned.
    id: []u8,
    /// The prompt, owned, or null when it waits for the next request to end.
    prompt: ?[]u8,
    waiting: union(enum) {
        /// The host sends the prompt.
        sending,
        /// The request that holds the prompt, owned.
        request: []u8,
        /// The next request that ends answers it.
        next,
    },
    /// Gemini cancelled it while the host sends its prompt, so the route's result ends it.
    cancelled: bool = false,
};

pub const Conversation = struct {
    gpa: std.mem.Allocator,
    dialect: Dialect,
    /// The last step's actions and their bytes.
    arena: std.heap.ArenaAllocator,
    actions: std.ArrayList(Action) = .empty,
    state: enum { open, closing, ended } = .open,
    /// Whether the voice model started the session: GPT-Live's `session.started` or Gemini's
    /// `setupComplete`.
    started: bool = false,
    /// Sends before the session started, owned.
    outbox: std.ArrayList([]u8) = .empty,
    /// Transcript lines no prompt took yet.
    lines: std.ArrayList(Line) = .empty,
    pending: std.ArrayList(Pending) = .empty,
    /// The thread so far that is not yet sent.
    history: std.ArrayList(u8) = .empty,
    /// The last assistant message, owned, and its request.
    last: ?struct { request_id: []u8, text: []u8 } = null,
    /// Appends sent, which number their event ids.
    appends: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, dialect: Dialect) Conversation {
        return .{ .gpa = gpa, .dialect = dialect, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Conversation) void {
        self.drop();
        self.outbox.deinit(self.gpa);
        self.lines.deinit(self.gpa);
        self.pending.deinit(self.gpa);
        self.history.deinit(self.gpa);
        self.arena.deinit();
    }

    /// Frees what the voice holds for the future: the outbox, lines, delegations, history, and
    /// the last message.
    fn drop(self: *Conversation) void {
        for (self.outbox.items) |bytes| self.gpa.free(bytes);
        self.outbox.clearRetainingCapacity();
        for (self.lines.items) |*line| line.text.deinit(self.gpa);
        self.lines.clearRetainingCapacity();
        for (self.pending.items) |p| self.freePending(p);
        self.pending.clearRetainingCapacity();
        self.history.clearRetainingCapacity();
        if (self.last) |last| {
            self.gpa.free(last.request_id);
            self.gpa.free(last.text);
        }
        self.last = null;
        assert(self.outbox.items.len == 0);
        assert(self.pending.items.len == 0);
    }

    fn freePending(self: *Conversation, p: Pending) void {
        // The host sends only a prompt that exists, and one with no prompt waits for the next end.
        if (p.waiting == .sending) assert(p.prompt != null);
        if (p.prompt == null) assert(p.waiting == .next);
        self.gpa.free(p.id);
        if (p.prompt) |prompt| self.gpa.free(prompt);
        if (p.waiting == .request) self.gpa.free(p.waiting.request);
    }

    /// Takes one input and returns what the host does, in order. The actions live until the
    /// next call.
    pub fn step(self: *Conversation, input: Input) error{OutOfMemory}![]const Action {
        _ = self.arena.reset(.retain_capacity);
        self.actions = .empty;
        if (self.state == .ended) {
            try self.act(.{ .unexpected = "input after the voice session ended" });
            return self.actions.items;
        }
        switch (input) {
            .history => |event| try self.addHistory(event),
            .live => |bytes| {
                try self.flushHistory();
                switch (self.dialect) {
                    .gpt_live => try self.onLive(bytes),
                    .gemini => try self.onGemini(bytes),
                }
            },
            .event => |event| {
                try self.flushHistory();
                try self.onEvent(event);
            },
            .disconnected => |reason| try self.finish(reason),
            .routed => |routed| try self.onRouted(routed.id, routed.result),
            .close => try self.onClose(),
        }
        // Held sends go out at `session.started` and are dropped at a close.
        if (self.started) assert(self.outbox.items.len == 0);
        if (self.state != .open) assert(self.outbox.items.len == 0);
        return self.actions.items;
    }

    fn act(self: *Conversation, action: Action) error{OutOfMemory}!void {
        // Nothing follows the end but the refusal of the input after it.
        if (self.state == .ended and action != .ended) assert(action == .unexpected);
        try self.actions.append(self.arena.allocator(), action);
        assert(self.actions.items.len > 0);
    }

    fn print(self: *Conversation, comptime fmt: []const u8, args: anytype) error{OutOfMemory}![]u8 {
        return self.arena.allocator().print(fmt, args);
    }

    fn addHistory(self: *Conversation, event: Event) error{OutOfMemory}!void {
        const block: []const u8, const text: []const u8 = switch (event) {
            .prompt => |p| .{ "User", p.text },
            .message => |m| .{ "Agent", m.text },
            else => return,
        };
        if (self.history.items.len == 0) try self.history.appendSlice(self.gpa, history_header);
        try self.history.print(self.gpa, "\n\n{s}: {s}", .{ block, text });
        assert(std.mem.startsWith(u8, self.history.items, history_header));
    }

    fn flushHistory(self: *Conversation) error{OutOfMemory}!void {
        if (self.history.items.len == 0) return;
        const text = try self.arena.allocator().dupe(u8, recentHistory(self.history.items));
        const cut = text.len < self.history.items.len;
        assert(text.len <= max_history_bytes);
        if (cut) assert(text.len + history_header.len + history_omitted.len <= max_history_bytes);
        self.history.clearRetainingCapacity();
        if (cut) try self.think(
            try self.print("{s}{s}{s}", .{ history_header, history_omitted, text }),
        ) else try self.think(text);
    }

    /// Sends `text` as silent context: GPT-Live's `session.thinking.append`, or Gemini's
    /// `clientContent` without `turnComplete`, which adds context without starting a turn
    /// (ai.google.dev, Live API session management, mid-session updates).
    fn think(self: *Conversation, text: []const u8) error{OutOfMemory}!void {
        switch (self.dialect) {
            .gpt_live => try self.append("session.thinking.append", null, text),
            .gemini => try self.send(try self.print(
                "{{\"clientContent\":{{\"turns\":[{{\"role\":\"user\",\"parts\":[{{\"text\":" ++
                    "{f}}}]}}],\"turnComplete\":false}}}}",
                .{std.json.fmt(text, .{})},
            )),
        }
    }

    /// Sends a client event, or holds it until the session starts. Nothing is sent once the voice
    /// is closing.
    fn send(self: *Conversation, bytes: []const u8) error{OutOfMemory}!void {
        if (self.state != .open) return;
        if (!self.started) {
            try self.outbox.ensureUnusedCapacity(self.gpa, 1);
            self.outbox.appendAssumeCapacity(try self.gpa.dupe(u8, bytes));
            return;
        }
        // Sends held for `session.started` went out with it.
        assert(self.outbox.items.len == 0);
        try self.act(.{ .send = bytes });
    }

    /// Sends `text` as appends of at most `max_append_bytes`, which join back to `text`.
    fn append(
        self: *Conversation,
        kind: []const u8,
        delegation: ?[]const u8,
        text: []const u8,
    ) error{OutOfMemory}!void {
        assert(kind.len > 0);
        var rest = text;
        while (rest.len > 0) {
            const n = chunkLength(rest);
            assert(n > 0);
            assert(n <= rest.len);
            self.appends += 1;
            const id = try self.print("zeptos-voice-{d}", .{self.appends});
            try self.send(try std.json.Stringify.valueAlloc(self.arena.allocator(), .{
                .type = kind,
                .event_id = id,
                .delegation_id = delegation,
                .content = rest[0..n],
            }, .{}));
            rest = rest[n..];
        }
    }

    /// The fields of a GPT-Live server event this voice reads. Others are skipped.
    const Live = struct {
        type: []const u8 = "",
        delta: []const u8 = "",
        start_ms: i64 = 0,
        offset_ms: i64 = std.math.maxInt(i64),
        delegation: ?struct { id: ?[]const u8 = null, target: []const u8 = "client" } = null,
        reason: []const u8 = "unknown",
        code: ?[]const u8 = null,
        message: []const u8 = "",
        @"error": ?struct { code: ?[]const u8 = null, message: []const u8 = "" } = null,
    };

    fn onLive(self: *Conversation, bytes: []const u8) error{OutOfMemory}!void {
        const a = self.arena.allocator();
        const event = std.json.parseFromSliceLeaky(
            Live,
            a,
            bytes,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.act(
                .{
                    .unexpected = try self.print(
                        "a GPT-Live event this voice cannot read: {s}",
                        .{bytes},
                    ),
                },
            ),
        };
        const kind = event.type;
        if (std.mem.eql(u8, kind, "session.started")) {
            try self.start();
        } else if (std.mem.eql(
            u8,
            kind,
            "session.input_transcript.delta",
        ) or std.mem.eql(u8, kind, "session.output_transcript.delta")) {
            const speaker: Speaker = if (kind[8] == 'i') .user else .assistant;
            try self.addLine(speaker, event.start_ms, event.delta);
        } else if (std.mem.eql(u8, kind, "session.delegation.created")) {
            const delegation = event.delegation orelse return self.act(
                .{ .unexpected = try self.print("a delegation without an id: {s}", .{bytes}) },
            );
            const id = delegation.id orelse return self.act(
                .{ .unexpected = try self.print("a delegation without an id: {s}", .{bytes}) },
            );
            if (!std.mem.eql(u8, delegation.target, "client")) return self.act(
                .{
                    .unexpected = try self.print(
                        "a delegation to the {s} target, which this voice does not configure",
                        .{delegation.target},
                    ),
                },
            );
            try self.delegate(id, event.offset_ms, "");
        } else if (std.mem.eql(u8, kind, "session.closed")) {
            try self.finish(event.reason);
        } else if (std.mem.eql(u8, kind, "error")) {
            // GPT-Live sends `code` as null despite its schema, as a live session shows.
            if (event.@"error") |detail| return self.act(
                .{ .live_error = .{ .code = detail.code, .message = detail.message } },
            );
            try self.act(.{ .live_error = .{ .code = event.code, .message = event.message } });
        }
    }

    /// The session started: what waits in the outbox goes out, in order.
    fn start(self: *Conversation) error{OutOfMemory}!void {
        if (self.started) return;
        self.started = true;
        const a = self.arena.allocator();
        try self.actions.ensureUnusedCapacity(a, self.outbox.items.len);
        for (self.outbox.items) |held| {
            self.actions.appendAssumeCapacity(.{ .send = try a.dupe(u8, held) });
            self.gpa.free(held);
        }
        self.outbox.clearRetainingCapacity();
    }

    /// One transcription of Gemini's speech or the user's.
    const Transcription = struct { text: []const u8 = "" };

    /// The fields of a Gemini Live server message this voice reads (ai.google.dev/api/live,
    /// `BidiGenerateContentServerMessage`). Others are skipped. Each nested type is one parser in
    /// `zeptos-voice.wasm`, so the two transcriptions share one.
    const Gemini = struct {
        setupComplete: ?struct {} = null,
        serverContent: ?struct {
            inputTranscription: ?Transcription = null,
            outputTranscription: ?Transcription = null,
        } = null,
        toolCall: ?struct {
            functionCalls: []const struct {
                id: ?[]const u8 = null,
                name: []const u8 = "",
                args: ?struct { request: []const u8 = "" } = null,
            } = &.{},
        } = null,
        toolCallCancellation: ?struct { ids: []const []const u8 = &.{} } = null,
    };

    fn onGemini(self: *Conversation, bytes: []const u8) error{OutOfMemory}!void {
        const message = std.json.parseFromSliceLeaky(
            Gemini,
            self.arena.allocator(),
            bytes,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.act(
                .{
                    .unexpected = try self.print(
                        "a Gemini message this voice cannot read: {s}",
                        .{bytes},
                    ),
                },
            ),
        };
        if (message.setupComplete != null) try self.start();
        // Gemini's transcriptions carry no time, so a call's prompt is every line before it.
        if (message.serverContent) |content| {
            if (content.inputTranscription) |t| try self.addLine(.user, 0, t.text);
            if (content.outputTranscription) |t| try self.addLine(.assistant, 0, t.text);
        }
        if (message.toolCall) |call| for (call.functionCalls) |f| {
            if (!std.mem.eql(u8, f.name, delegate_function)) {
                try self.act(.{
                    .unexpected = try self.print(
                        "a call to the {s} function, which this voice does not declare",
                        .{f.name},
                    ),
                });
                continue;
            }
            const id = f.id orelse {
                const text = try self.print("a call without an id: {s}", .{bytes});
                try self.act(.{ .unexpected = text });
                continue;
            };
            const request = if (f.args) |args| args.request else "";
            try self.delegate(id, std.math.maxInt(i64), request);
        };
        if (message.toolCallCancellation) |cancellation| {
            for (cancellation.ids) |id| try self.cancel(id);
        }
    }

    /// Gemini cancelled delegation `id`, which happens when the user interrupts it. Its prompt
    /// may already be with the agent, so the request runs on and its answer reaches no one.
    fn cancel(self: *Conversation, id: []const u8) error{OutOfMemory}!void {
        const i = for (self.pending.items, 0..) |p, i| {
            if (!p.cancelled and std.mem.eql(u8, p.id, id)) break i;
        } else return;
        const p = &self.pending.items[i];
        if (p.waiting == .sending) p.cancelled = true else self.freePending(
            self.pending.orderedRemove(i),
        );
        const a = self.arena.allocator();
        const ids = try a.alloc([]const u8, 1);
        ids[0] = try a.dupe(u8, id);
        try self.act(.{ .settled = .{ .ids = ids, .outcome = .{ .failed = cancelled } } });
    }

    /// A delta joins the last line when it has the same speaker, or starts a new one. Lines a
    /// prompt took are gone, so a delta after them starts a new line.
    fn addLine(
        self: *Conversation,
        speaker: Speaker,
        start_ms: i64,
        delta: []const u8,
    ) error{OutOfMemory}!void {
        if (self.lines.items.len > 0) {
            const last = &self.lines.items[self.lines.items.len - 1];
            if (last.speaker == speaker) return last.text.appendSlice(self.gpa, delta);
        }
        try self.lines.ensureUnusedCapacity(self.gpa, 1);
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(self.gpa, delta);
        self.lines.appendAssumeCapacity(
            .{ .speaker = speaker, .start_ms = start_ms, .text = text },
        );
        assert(self.lines.items.len > 0);
    }

    /// Takes delegation `id`. Its prompt is the user's lines that started before the offset,
    /// trimmed, one per line, or `fallback`, trimmed, when they hold no words.
    fn delegate(
        self: *Conversation,
        id: []const u8,
        offset_ms: i64,
        fallback: []const u8,
    ) error{OutOfMemory}!void {
        var prompt: std.ArrayList(u8) = .empty;
        defer prompt.deinit(self.gpa);
        // The lines no prompt takes move down over the ones this prompt takes.
        var kept: []Line = self.lines.items[0..0];
        for (self.lines.items) |*line| {
            if (line.start_ms >= offset_ms) {
                kept.len += 1;
                kept[kept.len - 1] = line.*;
                continue;
            }
            const words = std.mem.trim(u8, line.text.items, " \t\r\n");
            if (line.speaker == .user and words.len > 0) {
                if (prompt.items.len > 0) try prompt.append(self.gpa, '\n');
                try prompt.appendSlice(self.gpa, words);
            }
            line.text.deinit(self.gpa);
        }
        self.lines.shrinkRetainingCapacity(kept.len);
        if (prompt.items.len == 0) try prompt.appendSlice(
            self.gpa,
            std.mem.trim(u8, fallback, " \t\r\n"),
        );

        try self.pending.ensureUnusedCapacity(self.gpa, 1);
        const owned_id = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(owned_id);
        const owned_prompt: ?[]u8 = if (prompt.items.len > 0) try self.gpa.dupe(
            u8,
            prompt.items,
        ) else null;
        self.pending.appendAssumeCapacity(
            .{
                .id = owned_id,
                .prompt = owned_prompt,
                .waiting = if (owned_prompt != null) .sending else .next,
            },
        );

        const a = self.arena.allocator();
        const shown: ?[]const u8 = if (owned_prompt) |p| try a.dupe(u8, p) else null;
        const shown_id = try a.dupe(u8, id);
        try self.act(.{ .delegated = .{ .id = shown_id, .prompt = shown } });
        if (shown) |p| try self.act(.{ .route = .{ .id = shown_id, .prompt = p } });
        assert(self.pending.items.len > 0);
    }

    fn onRouted(
        self: *Conversation,
        id: []const u8,
        result: @FieldType(@FieldType(Input, "routed"), "result"),
    ) error{OutOfMemory}!void {
        const i = for (self.pending.items, 0..) |p, i| {
            if (p.waiting == .sending and std.mem.eql(u8, p.id, id)) break i;
        } else return self.act(
            .{ .unexpected = try self.print("a route for {s}, which waits for none", .{id}) },
        );
        const a = self.arena.allocator();
        const p = &self.pending.items[i];
        const shown_id = try a.dupe(u8, id);
        const prompt = try a.dupe(u8, p.prompt.?);
        if (p.cancelled) {
            // Its cancel already settled it, so the result only reaches the host.
            self.freePending(self.pending.orderedRemove(i));
            const request_id: ?[]const u8, const failed: ?[]const u8 = switch (result) {
                .request_id => |r| .{ try a.dupe(u8, r), null },
                .failed => |why| .{ null, try a.dupe(u8, why) },
            };
            return self.act(.{ .routed = .{
                .id = shown_id,
                .prompt = prompt,
                .request_id = request_id,
                .failed = failed,
            } });
        }
        switch (result) {
            .request_id => |request| {
                p.waiting = .{ .request = try self.gpa.dupe(u8, request) };
                assert(p.prompt != null);
                try self.act(
                    .{
                        .routed = .{
                            .id = shown_id,
                            .prompt = prompt,
                            .request_id = try a.dupe(u8, request),
                            .failed = null,
                        },
                    },
                );
            },
            .failed => |why| {
                self.freePending(self.pending.orderedRemove(i));
                const reason = try a.dupe(u8, why);
                try self.act(
                    .{
                        .routed = .{
                            .id = shown_id,
                            .prompt = prompt,
                            .request_id = null,
                            .failed = reason,
                        },
                    },
                );
                const ids = try a.alloc([]const u8, 1);
                ids[0] = shown_id;
                try self.speak(
                    ids,
                    .{ .failed = try self.print("Could not send that to the agent: {s}", .{why}) },
                );
            },
        }
    }

    /// Whether a delegation's prompt is request `request_id`.
    fn routedAs(self: *const Conversation, request_id: []const u8) bool {
        for (self.pending.items) |p| if (p.waiting == .request and std.mem.eql(
            u8,
            p.waiting.request,
            request_id,
        )) return true;
        return false;
    }

    fn onEvent(self: *Conversation, event: Event) error{OutOfMemory}!void {
        switch (event) {
            .prompt => |p| if (!self.routedAs(p.request_id)) {
                try self.think(try self.print("The user sent the agent: {s}", .{p.text}));
            },
            .steered => |s| for (self.pending.items) |*p| {
                if (p.waiting != .request or !std.mem.eql(u8, p.waiting.request, s.from)) continue;
                const into = try self.gpa.dupe(u8, s.request_id);
                self.gpa.free(p.waiting.request);
                p.waiting = .{ .request = into };
            },
            .started => try self.think("The agent started a turn."),
            .message => |m| {
                const request_id = try self.gpa.dupe(u8, m.request_id);
                errdefer self.gpa.free(request_id);
                const text = try self.gpa.dupe(u8, m.text);
                if (self.last) |last| {
                    self.gpa.free(last.request_id);
                    self.gpa.free(last.text);
                }
                self.last = .{ .request_id = request_id, .text = text };
                try self.think(try self.print("The agent said: {s}", .{m.text}));
            },
            .tool => |t| try self.think(
                try self.print("The agent called the {s} tool.", .{t.tool}),
            ),
            .completed => |c| {
                try self.think("The agent finished its turn.");
                const answer: Outcome = if (self.last != null and std.mem.eql(
                    u8,
                    self.last.?.request_id,
                    c.request_id,
                ))
                    .{ .answered = try self.arena.allocator().dupe(u8, self.last.?.text) }
                else
                    .{ .failed = "The agent finished without a reply." };
                try self.settle(c.request_id, answer);
            },
            .failed => |f| {
                const text = try self.print("The agent's turn failed: {s}", .{f.reason});
                try self.think(text);
                try self.settle(f.request_id, .{ .failed = text });
            },
        }
    }

    /// Answers every delegation that waits on `request_id` or on the next request to end. A
    /// prompt the host still sends waits for its own request.
    fn settle(
        self: *Conversation,
        request_id: []const u8,
        outcome: Outcome,
    ) error{OutOfMemory}!void {
        const a = self.arena.allocator();
        var ids: std.ArrayList([]const u8) = .empty;
        // The delegations that still wait move down over the ones this end answers.
        var kept: []Pending = self.pending.items[0..0];
        for (self.pending.items) |p| {
            const answers = switch (p.waiting) {
                .sending => false,
                .next => true,
                .request => |r| std.mem.eql(u8, r, request_id),
            };
            if (!answers) {
                kept.len += 1;
                kept[kept.len - 1] = p;
                continue;
            }
            try ids.append(a, try a.dupe(u8, p.id));
            self.freePending(p);
        }
        self.pending.shrinkRetainingCapacity(kept.len);
        // Every delegation that waited for the next end has its answer now.
        for (self.pending.items) |p| assert(p.waiting != .next);
        if (ids.items.len == 0) return;
        try self.speak(ids.items, outcome);
    }

    /// Speaks `outcome` under the newest of `ids`, the last one, and reports it. Gemini takes
    /// it as each call's function response: the newest is spoken once the voice is idle
    /// (`WHEN_IDLE`), and the others only join the context (`SILENT`).
    fn speak(
        self: *Conversation,
        ids: []const []const u8,
        outcome: Outcome,
    ) error{OutOfMemory}!void {
        std.debug.assert(ids.len > 0);
        switch (self.dialect) {
            .gpt_live => {
                try self.append("session.commentary.append", ids[ids.len - 1], outcome.text());
            },
            .gemini => {
                var out: std.Io.Writer.Allocating = .init(self.arena.allocator());
                const w = &out.writer;
                const key = switch (outcome) {
                    .answered => "result",
                    .failed => "error",
                };
                w.writeAll("{\"toolResponse\":{\"functionResponses\":[") catch
                    return error.OutOfMemory;
                for (ids, 0..) |id, i| {
                    const scheduling = if (i + 1 == ids.len) "WHEN_IDLE" else "SILENT";
                    w.print(
                        "{s}{{\"id\":{f},\"name\":\"{s}\",\"response\":{{\"{s}\":{f}," ++
                            "\"scheduling\":\"{s}\"}}}}",
                        .{
                            if (i == 0) "" else ",",
                            std.json.fmt(id, .{}),
                            delegate_function,
                            key,
                            std.json.fmt(outcome.text(), .{}),
                            scheduling,
                        },
                    ) catch return error.OutOfMemory;
                }
                w.writeAll("]}}") catch return error.OutOfMemory;
                try self.send(out.written());
            },
        }
        try self.act(.{ .settled = .{ .ids = ids, .outcome = outcome } });
    }

    fn onClose(self: *Conversation) error{OutOfMemory}!void {
        switch (self.state) {
            .open => {
                // The close goes out at once, and what waits for the session's start never does.
                if (self.dialect == .gpt_live) {
                    try self.act(.{ .send = "{\"type\":\"session.close\"}" });
                }
                for (self.outbox.items) |held| self.gpa.free(held);
                self.outbox.clearRetainingCapacity();
                self.state = .closing;
                if (self.dialect == .gemini) try self.finish("client_closed");
            },
            .closing => try self.finish("client_closed"),
            .ended => unreachable,
        }
        assert(self.state != .open);
    }

    fn finish(self: *Conversation, reason: []const u8) error{OutOfMemory}!void {
        const shown = try self.arena.allocator().dupe(u8, reason);
        self.drop();
        self.state = .ended;
        assert(self.pending.items.len == 0);
        try self.act(.{ .ended = shown });
    }
};

/// The thread so far as sent: all of `history` when it fits in `max_history_bytes`, else its
/// newest blocks that fit beside the header and `history_omitted`, from a block's start, or
/// from a UTF-8 boundary when one block alone is too long.
fn recentHistory(history: []const u8) []const u8 {
    comptime assert(history_header.len + history_omitted.len < max_history_bytes);
    if (history.len <= max_history_bytes) return history;
    const room = max_history_bytes - history_header.len - history_omitted.len;
    assert(room < history.len);
    var start = history.len - room;
    if (std.mem.indexOfPos(u8, history, start, "\n\n")) |i| return history[i..];
    while (start < history.len and history[start] & 0xC0 == 0x80) start += 1;
    return history[start..];
}

/// The bytes of the next append of `rest`: all of it when it fits, else the most that fits
/// and ends after a space or newline, else the most that ends on a UTF-8 boundary.
fn chunkLength(rest: []const u8) u32 {
    assert(rest.len > 0);
    if (rest.len <= max_append_bytes) return @intCast(rest.len);
    var end: u32 = max_append_bytes;
    while (end > 0 and rest[end] & 0xC0 == 0x80) end -= 1;
    if (end == 0) end = max_append_bytes;
    assert(end > 0);
    assert(end <= max_append_bytes);
    if (std.mem.lastIndexOfAny(u8, rest[0..end], " \n")) |i| if (i > 0) return @intCast(i + 1);
    return end;
}

/// The session the voice model runs.
pub const Config = struct {
    dialect: Dialect = .gpt_live,
    /// The model, or null for the dialect's default.
    model: ?[]const u8 = null,
    /// The output voice, such as GPT-Live's `marin` or Gemini's `Kore`, or null for its default.
    voice: ?[]const u8 = null,
    /// The host's instructions in place of `instructions`, or null for zeptos's. On Gemini,
    /// `gemini_instructions` follows either, since the voice delegates only through its function.
    instructions: ?[]const u8 = null,
};

/// Writes the session config for `config`. The caller owns it. GPT-Live's is the `session` of
/// `POST /v1/live/sessions`. Gemini's is the `setup` of the first WebSocket message,
/// `BidiGenerateContentSetup` (ai.google.dev/api/live), which also locks an ephemeral token: audio
/// out, both transcriptions on, and `delegate` as its one `NON_BLOCKING` function, so the voice
/// talks on while the agent works.
pub fn sessionConfig(gpa: std.mem.Allocator, config: Config) error{OutOfMemory}![]u8 {
    const name = config.model orelse defaultModel(config.dialect);
    std.debug.assert(name.len > 0);
    switch (config.dialect) {
        .gpt_live => {
            const Audio = struct { output: struct { voice: []const u8 } };
            return std.json.Stringify.valueAlloc(gpa, .{
                .model = name,
                .instructions = config.instructions orelse instructions,
                .delegation = .{ .type = "client" },
                .audio = if (config.voice) |v| Audio{ .output = .{ .voice = v } } else null,
            }, .{ .emit_null_optional_fields = false });
        },
        .gemini => return geminiSetup(gpa, name, config),
    }
}

fn geminiSetup(gpa: std.mem.Allocator, name: []const u8, config: Config) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    writeSetup(&out.writer, name, config) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Writes Gemini's setup with `print`, not `std.json.Stringify`, which instantiates a writer per
/// type and grew `zeptos-voice.wasm`.
fn writeSetup(w: *std.Io.Writer, name: []const u8, config: Config) std.Io.Writer.Error!void {
    const chars = std.json.Stringify.encodeJsonStringChars;
    try w.writeAll("{\"model\":\"");
    if (!std.mem.startsWith(u8, name, "models/")) try w.writeAll("models/");
    try chars(name, .{}, w);
    try w.writeAll("\",\"generationConfig\":{\"responseModalities\":[\"AUDIO\"]");
    if (config.voice) |v| {
        try w.writeAll(",\"speechConfig\":{\"voiceConfig\":{\"prebuiltVoiceConfig\":{");
        try w.print("\"voiceName\":{f}}}}}}}", .{std.json.fmt(v, .{})});
    }
    try w.writeAll("},\"systemInstruction\":{\"parts\":[{\"text\":\"");
    try chars(config.instructions orelse instructions, .{}, w);
    try chars(gemini_instructions, .{}, w);
    try w.print(
        "\"}}]}},\"tools\":[{{\"functionDeclarations\":[{{\"name\":\"{s}\",\"description\":{f}," ++
            "\"parameters\":{{\"type\":\"OBJECT\",\"properties\":{{\"request\":{{\"type\":" ++
            "\"STRING\",\"description\":{f}}}}},\"required\":[\"request\"]}}," ++
            "\"behavior\":\"NON_BLOCKING\"}}]}}],\"inputAudioTranscription\":{{}}," ++
            "\"outputAudioTranscription\":{{}}}}",
        .{
            delegate_function,
            std.json.fmt(delegate_description, .{}),
            std.json.fmt(request_description, .{}),
        },
    );
}

const testing = std.testing;

fn sends(actions: []const Action, out: *std.ArrayList(std.json.Parsed(std.json.Value))) !void {
    for (actions) |action| if (action == .send) try out.append(
        testing.allocator,
        try std.json.parseFromSlice(std.json.Value, testing.allocator, action.send, .{}),
    );
}

test "an answer is spoken whole in appends of at most 500 bytes on UTF-8 boundaries" {
    var c: Conversation = .init(testing.allocator, .gpt_live);
    defer c.deinit();
    _ = try c.step(.{ .live = "{\"type\":\"session.started\"}" });
    _ = try c.step(
        .{
            .live = "{\"type\":\"session.input_transcript.delta\",\"delta\":\"fix the " ++
                "test\",\"start_ms\":10}",
        },
    );
    const delegated = try c.step(
        .{
            .live = "{\"type\":\"session.delegation.created\",\"offset_ms\":20,\"delegation\":{" ++
                "\"id\":\"item_1\",\"target\":\"client\"}}",
        },
    );
    try testing.expectEqualStrings("fix the test", delegated[1].route.prompt);
    _ = try c.step(.{ .routed = .{ .id = "item_1", .result = .{ .request_id = "r1" } } });
    // 499 ASCII bytes, then a 3-byte character across the 500-byte bound, and no space to cut at
    // after the first byte: a cut at 500 would split the character.
    var answer: [1200]u8 = undefined;
    @memset(answer[0..499], 'a');
    @memcpy(answer[499..502], "\u{6f22}");
    @memset(answer[502..], 'b');
    answer[0] = ' ';
    _ = try c.step(.{ .event = .{ .message = .{ .request_id = "r1", .text = &answer } } });
    const done = try c.step(.{ .event = .{ .completed = .{ .request_id = "r1" } } });
    var parsed: std.ArrayList(std.json.Parsed(std.json.Value)) = .empty;
    defer {
        for (parsed.items) |p| p.deinit();
        parsed.deinit(testing.allocator);
    }
    try sends(done, &parsed);
    var spoken: std.ArrayList(u8) = .empty;
    defer spoken.deinit(testing.allocator);
    var lengths: [4]u32 = undefined;
    var n: u32 = 0;
    for (parsed.items) |p| {
        const o = p.value.object;
        if (!std.mem.eql(u8, o.get("type").?.string, "session.commentary.append")) continue;
        try testing.expectEqualStrings("item_1", o.get("delegation_id").?.string);
        const content = o.get("content").?.string;
        try testing.expect(std.unicode.utf8ValidateSlice(content));
        lengths[n] = @intCast(content.len);
        n += 1;
        try spoken.appendSlice(testing.allocator, content);
    }
    try testing.expectEqualSlices(u8, &answer, spoken.items);
    // The first append ends before the character, 499 bytes, and a space at 0 is no cut.
    try testing.expectEqualSlices(u32, &.{ 499, 500, 201 }, lengths[0..n]);
    try testing.expectEqualStrings("item_1", done[done.len - 1].settled.ids[0]);
}

test "a steered prompt is answered by the request it joined, not the next to end" {
    var c: Conversation = .init(testing.allocator, .gpt_live);
    defer c.deinit();
    _ = try c.step(.{ .live = "{\"type\":\"session.started\"}" });
    _ = try c.step(.{ .event = .{ .started = .{ .request_id = "typed" } } });
    _ = try c.step(
        .{
            .live = "{\"type\":\"session.input_transcript.delta\",\"delta\":\"also add " ++
                "docs\",\"start_ms\":5}",
        },
    );
    _ = try c.step(
        .{
            .live = "{\"type\":\"session.delegation.created\",\"offset_ms\":9,\"delegation\":{\"" ++
                "id\":\"item_1\",\"target\":\"client\"}}",
        },
    );
    _ = try c.step(.{ .routed = .{ .id = "item_1", .result = .{ .request_id = "voice-1" } } });
    // Another request ends first: it does not answer the prompt.
    const other = try c.step(.{ .event = .{ .completed = .{ .request_id = "other" } } });
    for (other) |action| try testing.expect(action != .settled);
    _ = try c.step(.{ .event = .{ .steered = .{ .request_id = "typed", .from = "voice-1" } } });
    _ = try c.step(
        .{ .event = .{ .message = .{ .request_id = "typed", .text = "Done, docs added." } } },
    );
    const done = try c.step(.{ .event = .{ .completed = .{ .request_id = "typed" } } });
    const settled = done[done.len - 1].settled;
    try testing.expectEqualStrings("item_1", settled.ids[0]);
    try testing.expectEqualStrings("Done, docs added.", settled.outcome.answered);
}

test "sends wait for session.started, history first, and nothing follows a close" {
    var c: Conversation = .init(testing.allocator, .gpt_live);
    defer c.deinit();
    _ = try c.step(.{ .history = .{ .prompt = .{ .request_id = "r0", .text = "hi" } } });
    _ = try c.step(.{ .history = .{ .message = .{ .request_id = "r0", .text = "hello" } } });
    try testing.expectEqual(
        0,
        (try c.step(.{ .event = .{ .started = .{ .request_id = "r1" } } })).len,
    );
    const started = try c.step(.{ .live = "{\"type\":\"session.started\"}" });
    try testing.expectEqual(2, started.len);
    try testing.expect(
        std.mem.indexOf(
            u8,
            started[0].send,
            "The thread so far, before this voice session started:\\n\\nUser: hi\\n\\nAgent: hello",
        ) != null,
    );
    try testing.expect(std.mem.indexOf(u8, started[1].send, "The agent started a turn.") != null);
    const closing = try c.step(.close);
    try testing.expectEqualStrings("{\"type\":\"session.close\"}", closing[0].send);
    try testing.expectEqual(
        0,
        (try c.step(.{ .event = .{ .tool = .{ .request_id = "r1", .tool = "Bash" } } })).len,
    );
    const ended = try c.step(
        .{ .live = "{\"type\":\"session.closed\",\"reason\":\"close_requested\"}" },
    );
    try testing.expectEqualStrings("close_requested", ended[0].ended);
    try testing.expectEqualStrings(
        "input after the voice session ended",
        (try c.step(.close))[0].unexpected,
    );
}

test "a null error code and a server delegation reach the host" {
    var c: Conversation = .init(testing.allocator, .gpt_live);
    defer c.deinit();
    const err = try c.step(
        .{ .live = "{\"type\":\"error\",\"error\":{\"code\":null,\"message\":\"bad\"}}" },
    );
    try testing.expectEqual(@as(?[]const u8, null), err[0].live_error.code);
    try testing.expectEqualStrings("bad", err[0].live_error.message);
    const server = try c.step(
        .{
            .live = "{\"type\":\"session.delegation.created\",\"offset_ms\":1,\"delegation\":{\"" ++
                "id\":\"d\",\"target\":\"responses\"}}",
        },
    );
    try testing.expect(server[0] == .unexpected);
    try testing.expect((try c.step(.{ .live = "not json" }))[0] == .unexpected);
}

test "the session config names client delegation and the voice only when set" {
    const plain = try sessionConfig(testing.allocator, .{});
    defer testing.allocator.free(plain);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, plain, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("gpt-live-1.1", parsed.value.object.get("model").?.string);
    try testing.expectEqualStrings(
        "client",
        parsed.value.object.get("delegation").?.object.get("type").?.string,
    );
    try testing.expect(parsed.value.object.get("audio") == null);
    const voiced = try sessionConfig(testing.allocator, .{ .voice = "marin" });
    defer testing.allocator.free(voiced);
    try testing.expect(
        std.mem.indexOf(u8, voiced, "\"audio\":{\"output\":{\"voice\":\"marin\"}}") != null,
    );
}

/// Server events and pieces of them for `fuzzVoice`.
const fuzz_live = [_][]const u8{
    "{\"type\":\"session.started\"}",
    "{\"type\":\"session.input_transcript.delta\",\"delta\":\"fix \\u00e9\",\"start_ms\":10}",
    "{\"type\":\"session.output_transcript.delta\",\"delta\":\" \",\"start_ms\":-5}",
    "{\"type\":\"session.delegation.created\",\"offset_ms\":20,\"delegation\":{\"id\":\"d1\"}}",
    "{\"type\":\"session.delegation.created\",\"offset_ms\":5,\"delegation\":{\"id\":\"d2\"}}",
    "{\"type\":\"session.delegation.created\"}",
    "{\"type\":\"session.closed\"}",
    "{\"type\":\"error\",\"message\":\"m\",\"code\":7}",
    "{\"type\":\"error\",\"error\":{\"message\":\"\\ud800\"}}",
    "{\"type\":\"error\",\"error\":{\"message\":\"m\"}}",
    "{\"setupComplete\":{}}",
    "{\"serverContent\":{\"inputTranscription\":{\"text\":\"go\"}," ++
        "\"outputTranscription\":{\"text\":\"ok\"}}}",
    "{\"toolCall\":{\"functionCalls\":[{\"id\":\"d1\",\"name\":\"delegate\"}," ++
        "{\"id\":\"d2\",\"name\":\"delegate\",\"args\":{\"request\":\"do\"}}]}}",
    "{\"toolCall\":{\"functionCalls\":[{\"name\":\"delegate\"},{\"id\":\"d3\",\"name\":\"x\"}]}}",
    "{\"toolCall\":{\"functionCalls\":7}}",
    "{\"toolCallCancellation\":{\"ids\":[\"d1\",\"d9\"]}}",
    "{\"serverContent\":null,\"other\":[1,{\"a\":2}]}",
    "[1]",
    "{\"type\":",
    "",
};

test "fuzz: any server event leaves valid sends, and each delegation is answered at most once" {
    // Fuzzed with `zig build fuzz --fuzz`. Without it, the corpus runs once: under each dialect
    // two delegations that a request answers, a cancel, a failed route, each event of a wrong
    // shape, inputs after the end, a history over its bound, and a route after a cancel.
    try testing.fuzz({}, fuzzVoice, .{
        .corpus = &.{
            fuzzEntry(&.{ 0, 9, 0, 1, 0, 0, 0, 3, 1, 4, 5, 6, 7, 0, 6, 0, 0 }),
            fuzzEntry(&.{ 1, 9, 0, 11, 0, 10, 0, 12, 1, 0, 15, 4, 5, 6, 7, 0, 0, 13 }),
            fuzzEntry(&.{ 0, 8, 0, 1, 0, 3, 2, 0, 0, 5, 0, 7, 0, 8, 0, 9, 8 }),
            fuzzEntry(&.{ 1, 7, 0, 14, 0, 16, 0, 17, 0, 18, 0, 19, 8, 3 }),
            // A history over its bound, then a session that starts with it.
            fuzzEntry(&.{ 0, 3, 3, 0, 0, 8 }),
            // Routes that end after their delegation was canceled.
            fuzzEntry(&.{ 1, 6, 0, 10, 0, 11, 0, 12, 0, 15, 1, 2 }),
        },
    });
}

/// A corpus entry as `fuzzVoice` reads it: the dialect, the count of inputs, then each input's
/// kind, with its event for a live one.
fn fuzzEntry(comptime numbers: []const u8) []const u8 {
    const entry = comptime blk: {
        var bytes: []const u8 = "";
        for (numbers) |n| bytes = bytes ++ std.mem.toBytes(std.mem.nativeToLittle(u64, n));
        break :blk bytes[0..bytes.len].*;
    };
    return &entry;
}

/// What the host saw of the ids `d1` to `d3`.
const Seen = struct {
    routes: std.ArrayList(u8) = .empty,
    delegated: [4]u32 = @splat(0),
    settled: [4]u32 = @splat(0),
    ended: bool = false,

    fn slot(id: []const u8) u8 {
        return if (id.len == 2 and id[1] >= '1' and id[1] <= '3') id[1] - '0' else 0;
    }
};

fn fuzzVoice(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dialect: Dialect = if (smith.valueRangeAtMost(u8, 0, 1) == 0) .gpt_live else .gemini;
    var c: Conversation = .init(testing.allocator, dialect);
    defer c.deinit();
    var seen: Seen = .{};
    // Longer than the history may be, so a cut can fall inside a character.
    var text: [max_history_bytes + 200]u8 = @splat(0xc3);
    for (0..text.len / 2) |i| text[2 * i + 1] = 0xa9;

    const count = smith.valueRangeAtMost(u8, 0, 24);
    for (0..count) |_| {
        const input: Input = switch (smith.valueRangeAtMost(u8, 0, 9)) {
            0 => .{ .live = fuzz_live[smith.valueRangeLessThan(u8, 0, fuzz_live.len)] },
            1, 2 => |how| routed: {
                const id = seen.routes.pop() orelse '1';
                break :routed .{ .routed = .{
                    .id = try arena.print("d{c}", .{id}),
                    .result = if (how == 1) .{ .request_id = "r" } else .{ .failed = "why" },
                } };
            },
            3 => .{ .history = .{ .prompt = .{ .request_id = "h", .text = &text } } },
            4 => .{ .event = .{ .started = .{ .request_id = "r" } } },
            5 => .{ .event = .{ .message = .{ .request_id = "r", .text = &text } } },
            6 => .{ .event = .{ .completed = .{ .request_id = "r" } } },
            7 => .{ .event = .{ .failed = .{ .request_id = "q", .reason = "\"no\"" } } },
            8 => .close,
            else => .{ .disconnected = "gone" },
        };
        const over = seen.ended;
        const actions = try c.step(input);
        if (over) {
            try testing.expectEqual(1, actions.len);
            try testing.expect(actions[0] == .unexpected);
        }
        for (actions) |action| try expectAction(arena, &seen, action);
    }
}

fn expectAction(arena: std.mem.Allocator, seen: *Seen, action: Action) !void {
    switch (action) {
        .send => |bytes| {
            try testing.expect(!seen.ended);
            const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
            // GPT-Live refuses an append over its bound.
            if (value.object.get("content")) |content| {
                try testing.expect(content.string.len <= max_append_bytes);
                try testing.expect(content.string.len > 0);
            }
        },
        .delegated => |d| seen.delegated[Seen.slot(d.id)] += 1,
        .route => |r| {
            try testing.expect(r.prompt.len > 0);
            try seen.routes.append(arena, r.id[1]);
        },
        .settled => |s| for (s.ids) |id| {
            const slot = Seen.slot(id);
            seen.settled[slot] += 1;
            try testing.expect(seen.settled[slot] <= seen.delegated[slot]);
        },
        .ended => {
            try testing.expect(!seen.ended);
            seen.ended = true;
        },
        .routed, .live_error, .unexpected => {},
    }
}
