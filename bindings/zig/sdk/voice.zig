//! A realtime voice in front of a session, as the TypeScript package's `Voice`: the user talks
//! to the voice, the voice hands each request to the session's agent, and it speaks the gist of
//! the agent's answer. Every decision is `src/voice/conversation.blood`'s, which the TypeScript
//! package runs through `zeptos-voice.wasm`.
//!
//! The browser owns the audio and the connection to the voice model. `connect` opens the session
//! with the voice's `Provider`, from `voices`, which holds its own base URL and key or falls back
//! to the client's provider of the vendor. For GPT-Live it trades the browser's SDP offer for an
//! answer, and for Gemini Live it mints a one-use ephemeral token the browser opens its WebSocket
//! with. The client's providers otherwise serve only the agent, so the voice and the agent pick
//! their vendors apart. The host passes each server event to `receive`, a closed socket to
//! `disconnected`, and each event `Session.next` returns to `observe`, and sends each `.send`
//! action `next` returns back to the voice model. A delegation's words go to the session as
//! `send` with `steer` inside the call that took them. `wait` returns a delegation's answer.
//!
//! Differences from TypeScript, which pushes: Zig pulls actions with `next`, as `Session.next`
//! pulls events, and the host passes the session's events to `observe` and the thread so far as
//! `Options.history`, where TypeScript listens to the session and reads its log itself. `wait`
//! pulls the session's events itself and fails with `Idle` once the session has none left, where
//! TypeScript waits for the voice model too. `close` returns at once, and `.ended` comes from
//! `next`, where TypeScript's `close` resolves at the end. Zig has no `voice()` plugin, so each
//! voice names its provider in `Options`, where TypeScript's plugin also sets a default for its
//! voices. `connect` returns a `Connection` union, where TypeScript types its result by provider.
const std = @import("std");
const core = @import("voice");
const host = @import("host");
const Session = @import("session.zig").Session;
const Event = @import("event.zig").Event;
const providers = @import("providers.zig");

pub const Action = core.Action;
pub const Outcome = core.Outcome;

/// A voice vendor: the realtime model a voice speaks through, and the credentials `connect`
/// reaches it with, as TypeScript's `Voice.Provider`. Build one with `voices.gptLive` or
/// `voices.gemini`.
pub const Provider = struct {
    /// The voice protocol, which decides the session config and the events.
    id: core.Dialect = .gpt_live,
    /// The realtime model.
    model: []const u8 = core.model,
    /// The base URL and key `connect` sends with, or null for the client's provider of the
    /// vendor: `openai` for GPT-Live, `google` for Gemini.
    provider: ?providers.Provider = null,
};

/// What `connect` opened, by protocol.
pub const Connection = union(core.Dialect) {
    /// GPT-Live's SDP answer, which the browser sets as its remote description.
    gpt_live: struct { sdp: []const u8 },
    /// Gemini's WebSocket. The browser opens `url`, which holds the one-use ephemeral `token`,
    /// and sends `setup` as its first message.
    gemini: struct { setup: []const u8, token: []const u8, url: []const u8 },
};

/// The path of Gemini's WebSocket for ephemeral tokens (ai.google.dev, ephemeral tokens).
const gemini_socket = "/ws/google.ai.generativelanguage.v1beta.GenerativeService." ++
    "BidiGenerateContentConstrained";

pub const Voice = struct {
    gpa: std.mem.Allocator,
    session: *Session,
    /// The voice vendor the voice speaks through.
    provider: Provider,
    conversation: core.Conversation,
    /// The session config, owned: GPT-Live's `session` of `POST /v1/live/sessions`, or Gemini's
    /// `setup`.
    config: []u8,
    /// Actions `next` has yet to return, and their bytes.
    queue: std.ArrayList(Action) = .empty,
    head: u32 = 0,
    arena: std.heap.ArenaAllocator,
    /// Each settled delegation's outcome by id, and their bytes, for `wait`. One entry per
    /// delegation, as a session keeps each request.
    outcomes: std.StringHashMapUnmanaged(Outcome) = .empty,
    kept: std.heap.ArenaAllocator,
    /// What `connect` opened, its bytes in `kept`.
    connection: ?Connection = null,
    ended: bool = false,

    pub const Options = struct {
        /// The voice vendor, from `voices.gptLive` or `voices.gemini`.
        provider: Provider = .{},
        /// The vendor's output voice, such as GPT-Live's `marin` or Gemini's `Kore`, or null for
        /// its default.
        voice: ?[]const u8 = null,
        /// The voice model's instructions, in place of zeptos's, which speak for a coding agent.
        /// On Gemini, zeptos's sentences about the `delegate` function follow them. Borrowed
        /// until `open` returns, which copies them into the config.
        instructions: ?[]const u8 = null,
        /// The session's events so far, sent to the voice model as the thread so far once it
        /// starts.
        history: []const Event = &.{},
    };

    /// Creates a voice in front of `session`. Free it with `deinit`.
    pub fn open(
        gpa: std.mem.Allocator,
        session: *Session,
        options: Options,
    ) error{OutOfMemory}!*Voice {
        const self = try gpa.create(Voice);
        errdefer gpa.destroy(self);
        const config = try core.sessionConfig(gpa, .{
            .dialect = options.provider.id,
            .model = options.provider.model,
            .voice = options.voice,
            .instructions = options.instructions,
        });
        self.* = .{
            .gpa = gpa,
            .session = session,
            .provider = options.provider,
            .conversation = .init(gpa, options.provider.id),
            .config = config,
            .arena = .init(gpa),
            .kept = .init(gpa),
        };
        errdefer self.deinit();
        std.debug.assert(self.config.len > 0);
        std.debug.assert(self.queue.items.len == 0);
        for (options.history) |event| if (reduce(event)) |reduced| try self.feed(
            .{ .history = reduced },
        );
        return self;
    }

    pub fn deinit(self: *Voice) void {
        self.conversation.deinit();
        self.queue.deinit(self.gpa);
        self.arena.deinit();
        self.outcomes.deinit(self.gpa);
        self.kept.deinit();
        self.gpa.free(self.config);
        self.gpa.destroy(self);
    }

    /// Takes one server event: a GPT-Live data-channel message or a Gemini WebSocket message.
    pub fn receive(self: *Voice, event: []const u8) error{OutOfMemory}!void {
        try self.feed(.{ .live = event });
    }

    /// Ends the voice because its connection closed, with the close's reason. Gemini reports
    /// its errors this way.
    pub fn disconnected(self: *Voice, reason: []const u8) error{OutOfMemory}!void {
        try self.feed(.{ .disconnected = reason });
    }

    /// Takes one event `Session.next` returned. Events of child agents and live deltas are skipped.
    pub fn observe(self: *Voice, event: Event) error{OutOfMemory}!void {
        if (event.agent != 0 or event.live) return;
        if (reduce(event)) |reduced| try self.feed(.{ .event = reduced });
    }

    /// Ends the voice. On GPT-Live the first call sends `session.close` and the voice ends at
    /// `session.closed`, and a second ends it at once. A Gemini voice ends at once, and the host
    /// closes the socket.
    pub fn close(self: *Voice) error{OutOfMemory}!void {
        try self.feed(.close);
    }

    pub const ConnectOptions = struct {
        /// The browser's SDP offer, which GPT-Live needs and Gemini does not use.
        sdp: []const u8 = "",
    };

    pub const ConnectError = error{
        OutOfMemory,
        /// Neither the voice's provider nor the client's provider of the vendor has an API key.
        /// A ChatGPT plan serves no GPT-Live.
        NoProvider,
        /// The request did not reach the vendor, or its answer did not arrive.
        RequestFailed,
        /// The vendor refused the session, or answered without an SDP or a token.
        Refused,
    };

    /// Opens the voice model's session with the voice's provider, or the client's provider of
    /// the vendor when the voice's has none. GPT-Live: posts `config` and the SDP offer to
    /// `POST /v1/live/sessions` and returns the answer. Gemini: mints a one-use ephemeral token at
    /// `POST /v1beta/auth_tokens`, locked to `config`, and returns the socket URL and the setup
    /// message. The connection lives until `deinit`.
    pub fn connect(self: *Voice, options: ConnectOptions) ConnectError!Connection {
        std.debug.assert(self.provider.id == .gemini or options.sdp.len > 0);
        const vendor = switch (self.provider.id) {
            .gpt_live => "openai",
            .gemini => "google",
        };
        const client_providers = self.session.client.options.providers;
        const provider = self.provider.provider orelse for (client_providers) |p| {
            if (std.mem.eql(u8, p.id, vendor)) break p;
        } else return error.NoProvider;
        if (provider.plan != null or provider.api_key.len == 0) return error.NoProvider;

        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const request = try self.connectRequest(a, provider, options.sdp);
        var client: std.http.Client = .{
            .allocator = self.gpa,
            .io = host.dialer.over(self.session.io),
        };
        defer client.deinit();
        const answer = host.login.within(
            self.session.io,
            self.session.client.options.deadlines.first_byte_ms,
            post,
            .{ a, &client, request },
        ) orelse return error.RequestFailed;
        const text = answer catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.RequestFailed,
        };
        if (text.status / 100 != 2) return error.Refused;
        self.connection = try self.opened(a, provider, text.body);
        std.debug.assert(self.connection != null);
        return self.connection.?;
    }

    /// The request that opens the session: GPT-Live's session with the SDP offer, or Gemini's
    /// one-use token locked to the setup.
    fn connectRequest(
        self: *const Voice,
        a: std.mem.Allocator,
        provider: providers.Provider,
        sdp: []const u8,
    ) error{OutOfMemory}!Request {
        std.debug.assert(provider.api_key.len > 0);
        return switch (self.provider.id) {
            .gpt_live => .{
                .header = .{
                    .name = "authorization",
                    .value = try a.print("Bearer {s}", .{provider.api_key}),
                },
                .url = try std.mem.concat(a, u8, &.{ provider.base_url, "/live/sessions" }),
                .body = try a.print(
                    "{{\"session\":{s},\"transport\":{{\"sdp\":{f},\"type\":\"webrtc\"}}}}",
                    .{ self.config, std.json.fmt(sdp, .{}) },
                ),
            },
            .gemini => .{
                .header = .{ .name = "x-goog-api-key", .value = provider.api_key },
                .url = try std.mem.concat(a, u8, &.{ provider.base_url, "/auth_tokens" }),
                .body = try a.print(
                    "{{\"uses\":1,\"bidiGenerateContentSetup\":{s}}}",
                    .{self.config},
                ),
            },
        };
    }

    /// The connection an answer of status 2xx opened, its bytes in `kept`.
    fn opened(
        self: *Voice,
        a: std.mem.Allocator,
        provider: providers.Provider,
        body: []const u8,
    ) ConnectError!Connection {
        const k = self.kept.allocator();
        const parse: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        switch (self.provider.id) {
            .gpt_live => {
                const Created = struct { transport: struct { sdp: []const u8 } };
                const created = std.json.parseFromSliceLeaky(Created, a, body, parse) catch
                    return error.Refused;
                return .{ .gpt_live = .{ .sdp = try k.dupe(u8, created.transport.sdp) } };
            },
            .gemini => {
                const Token = struct { name: []const u8 };
                const token = std.json.parseFromSliceLeaky(Token, a, body, parse) catch
                    return error.Refused;
                if (token.name.len == 0) return error.Refused;
                return .{ .gemini = .{
                    .setup = try k.print("{{\"setup\":{s}}}", .{self.config}),
                    .token = try k.dupe(u8, token.name),
                    .url = try socketUrl(k, provider.base_url, token.name),
                } };
            },
        }
    }

    pub const WaitOptions = struct {
        /// The delegation's id, from GPT-Live's `session.delegation.created` or Gemini's
        /// `toolCall`.
        id: []const u8,
    };

    pub const WaitError = Session.Error || error{
        /// The voice ended before the delegation settled.
        Ended,
        /// The session has no events left and the delegation has not settled.
        Idle,
    };

    /// Returns the answer to delegation `id`, pulling the session's events into `observe` until
    /// it settles. Actions stay queued for `next`. The outcome lives until `deinit`.
    pub fn wait(self: *Voice, options: WaitOptions) WaitError!Outcome {
        std.debug.assert(options.id.len > 0);
        while (true) {
            if (self.outcomes.get(options.id)) |outcome| return outcome;
            if (self.ended) return error.Ended;
            const event = try self.session.next() orelse return error.Idle;
            try self.observe(event);
        }
    }

    /// Returns the next action, or null when none waits. An action lives until the next
    /// `receive`, `observe`, or `close` after `next` returned null.
    pub fn next(self: *Voice) ?Action {
        std.debug.assert(self.head <= self.queue.items.len);
        if (self.head == self.queue.items.len) return null;
        self.head += 1;
        return self.queue.items[self.head - 1];
    }

    fn feed(self: *Voice, input: core.Input) error{OutOfMemory}!void {
        if (self.head == self.queue.items.len) {
            self.queue.clearRetainingCapacity();
            self.head = 0;
            _ = self.arena.reset(.retain_capacity);
        }
        std.debug.assert(self.head <= self.queue.items.len);
        try self.stepIn(input);
    }

    /// Steps the conversation and queues its actions. A route sends the words to the session at
    /// once, so its result steps before any event of the request it started.
    fn stepIn(self: *Voice, input: core.Input) error{OutOfMemory}!void {
        const actions = try self.conversation.step(input);
        // A route steps the conversation again, which frees these actions, so copy them first.
        const a = self.arena.allocator();
        const copied = try a.alloc(Action, actions.len);
        for (actions, copied) |action, *out| out.* = try copy(a, action);
        for (copied) |action| switch (action) {
            .route => |r| {
                var why: [64]u8 = undefined;
                const routed: @FieldType(
                    @FieldType(core.Input, "routed"),
                    "result",
                ) = if (self.session.send(.{ .prompt = r.prompt, .steer = true })) |request|
                    .{ .request_id = request.id }
                else |err|
                    .{ .failed = kebab(&why, @errorName(err)) };
                try self.stepIn(.{ .routed = .{ .id = r.id, .result = routed } });
            },
            .settled => |settled| {
                try self.keep(settled);
                try self.queue.append(self.gpa, action);
            },
            .ended => {
                self.ended = true;
                try self.queue.append(self.gpa, action);
            },
            else => try self.queue.append(self.gpa, action),
        };
    }

    /// Records a settled outcome under each of its delegation ids, for `wait`.
    fn keep(self: *Voice, settled: @FieldType(Action, "settled")) error{OutOfMemory}!void {
        std.debug.assert(settled.ids.len > 0);
        const a = self.kept.allocator();
        const outcome: Outcome = switch (settled.outcome) {
            .answered => |t| .{ .answered = try a.dupe(u8, t) },
            .failed => |t| .{ .failed = try a.dupe(u8, t) },
        };
        try self.outcomes.ensureUnusedCapacity(self.gpa, @intCast(settled.ids.len));
        for (settled.ids) |id| self.outcomes.putAssumeCapacity(try a.dupe(u8, id), outcome);
        std.debug.assert(self.outcomes.count() > 0);
    }
};

const Answer = struct { status: u32, body: []const u8 };

/// One POST `connect` sends.
const Request = struct { header: std.http.Header, url: []const u8, body: []u8 };

/// The largest answer `connect` reads: an SDP answer or a token is a few kilobytes.
const max_answer_bytes = 64 << 10;

/// Gemini's WebSocket URL for `token`: the origin of `base_url` on `ws` or `wss`, the socket
/// path, and the token as the `access_token` query.
fn socketUrl(
    a: std.mem.Allocator,
    base_url: []const u8,
    token: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(token.len > 0);
    const scheme_end = (std.mem.indexOf(u8, base_url, "://") orelse 0);
    const scheme = if (std.mem.eql(u8, base_url[0..scheme_end], "http")) "ws" else "wss";
    const rest = base_url[if (scheme_end == 0) 0 else scheme_end + 3..];
    const host_end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    var query: std.Io.Writer.Allocating = .init(a);
    std.Uri.Component.percentEncode(&query.writer, token, isUnreserved) catch
        return error.OutOfMemory;
    const url = try a.print("{s}://{s}{s}?access_token={s}", .{
        scheme,
        rest[0..host_end],
        gemini_socket,
        query.written(),
    });
    std.debug.assert(url.len > token.len);
    return url;
}

/// The bytes JavaScript's `encodeURIComponent` leaves as they are, as TypeScript's `connect`
/// encodes the token.
fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.!~*'()", c) != null;
}

/// POSTs the request's body as JSON to its URL with its header and reads the whole answer into
/// `arena`. It asks for identity encoding and reads without a decompressor, as `host.net` does.
fn post(arena: std.mem.Allocator, client: *std.http.Client, r: Request) !Answer {
    const url = r.url;
    const body = r.body;
    std.debug.assert(url.len > 0);
    std.debug.assert(body.len > 0);
    const uri = try std.Uri.parse(url);
    var request = try client.request(.POST, uri, .{
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = &.{r.header},
        .redirect_behavior = .unhandled,
    });
    defer request.deinit();
    request.transfer_encoding = .{ .content_length = body.len };
    try request.sendBodyComplete(body);
    var response = try request.receiveHead(&.{});
    const status: u32 = @backingInt(response.head.status);
    var transfer: [1024]u8 = undefined;
    const reader = response.reader(&transfer);
    return .{
        .status = status,
        .body = try reader.allocRemaining(arena, .limited(max_answer_bytes)),
    };
}

/// `action` with its bytes in `a`.
fn copy(a: std.mem.Allocator, action: Action) error{OutOfMemory}!Action {
    return switch (action) {
        .send => |bytes| .{ .send = try a.dupe(u8, bytes) },
        .route => |r| .{
            .route = .{ .id = try a.dupe(u8, r.id), .prompt = try a.dupe(u8, r.prompt) },
        },
        .delegated => |d| .{
            .delegated = .{
                .id = try a.dupe(u8, d.id),
                .prompt = if (d.prompt) |p| try a.dupe(u8, p) else null,
            },
        },
        .routed => |r| .{ .routed = .{
            .id = try a.dupe(u8, r.id),
            .prompt = try a.dupe(u8, r.prompt),
            .request_id = if (r.request_id) |id| try a.dupe(u8, id) else null,
            .failed = if (r.failed) |f| try a.dupe(u8, f) else null,
        } },
        .settled => |s| blk: {
            const ids = try a.alloc([]const u8, s.ids.len);
            for (s.ids, ids) |id, *out| out.* = try a.dupe(u8, id);
            break :blk .{ .settled = .{ .ids = ids, .outcome = switch (s.outcome) {
                .answered => |t| .{ .answered = try a.dupe(u8, t) },
                .failed => |t| .{ .failed = try a.dupe(u8, t) },
            } } };
        },
        .live_error => |e| .{
            .live_error = .{
                .code = if (e.code) |c| try a.dupe(u8, c) else null,
                .message = try a.dupe(u8, e.message),
            },
        },
        .unexpected => |t| .{ .unexpected = try a.dupe(u8, t) },
        .ended => |t| .{ .ended = try a.dupe(u8, t) },
    };
}

/// The conversation's view of a session event, or null for one it does not read.
fn reduce(event: Event) ?core.Event {
    const id = event.request_id;
    return switch (event.payload) {
        .input_accepted => |p| if (p.steer) |from| .{
            .steered = .{ .request_id = id, .from = from },
        } else .{ .prompt = .{ .request_id = id, .text = p.input } },
        .run_started => .{ .started = .{ .request_id = id } },
        .assistant_message => |m| .{ .message = .{ .request_id = id, .text = m.text } },
        .tool_call => |t| .{ .tool = .{ .request_id = id, .tool = t.tool } },
        .run_completed => .{ .completed = .{ .request_id = id } },
        .run_failed => |f| .{ .failed = .{ .request_id = id, .reason = f.message } },
        .result => |r| if (r.steered) null else .{
            .failed = .{ .request_id = id, .reason = "cancelled" },
        },
        else => null,
    };
}

/// An error name in kebab case, as the TypeScript package's `CommandError` codes: `QueueFull`
/// is `queue-full`.
fn kebab(buffer: []u8, name: []const u8) []const u8 {
    // A capital letter takes two bytes, a dash and the letter.
    std.debug.assert(buffer.len >= 2);
    var n: u32 = 0;
    for (name, 0..) |c, i| {
        if (n + 2 > buffer.len) break;
        if (std.ascii.isUpper(c) and i > 0) {
            buffer[n] = '-';
            n += 1;
        }
        buffer[n] = std.ascii.toLower(c);
        n += 1;
    }
    std.debug.assert(n <= buffer.len);
    return buffer[0..n];
}
