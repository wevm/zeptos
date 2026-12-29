//! The attempts of one model call: when a failed attempt is sent again, how long the engine waits
//! first, and when the call gives up. The engine reports an event, `step` answers with a `Plan`,
//! and the engine carries out the plan. A wait is a host timer, so the core reads no clock. Pure:
//! no I/O, no clock, no allocation.
//!
//! Model: `specs/003-retry/tla/Retry.tla`. Laws: `specs/003-retry/README.md` (R1 to R13). Each rule
//! below names its law.
//!
//! `classify` turns an HTTP status with its headers and body, a transport error, or a stream error
//! into the `Failure` that `step` reads, so the engine never decides retry policy itself.
//!
//! Design choices:
//! - Time is whole milliseconds, as in the model. The patient share and a fractional
//!   `retry-after-ms` lose their sub-millisecond part.
//! - A `retry-after` in HTTP date form reads as absent here, since its delay needs the current
//!   time. Each host converts a date to `retry-after-ms` before the engine reads the headers.
//! - The jitter takes a per-session `seed` the host draws from its entropy, so sessions that
//!   fail together do not retry together. A server's Retry-After and a patient share get the same
//!   jitter above them, never below, and a plain wait's jitter stops at the 60 s ceiling.
//! - A timeout counts toward R7 whether the response head or the stream timed out, so two
//!   attempt deadlines end a call (`specs/003-retry` R7, R10).
//! - A JSON body that needs more than `json_scratch_bytes` of unescaped strings reads as not JSON.
//! - Server tools, message threads, hedging, and parked calls are not served, so they have no
//!   branches here.
//!
//! The codex harness's failures are classified by the Responses rules below into the same kinds,
//! and `step` plans their attempts:
//! - `step` keeps the Claude loop's budget, backoff, and patience, the only ones `specs/003-retry`
//!   models, so the codex lane retries as the Claude lane does.
//! - An error event's own `retry_after` seconds and its `headers` are not read, so its wait is
//!   the backoff.
//!
//! The generic harness's Chat Completions HTTP failures are classified by `classifyChatHttp`, and
//! `step` plans their attempts as it does for the other lanes. The generic lane's waits and
//! budget are the Claude loop's.
//!
//! The gemini harness's Interactions failures follow Google's API errors page
//! (`classifyInteractionsHttp`, `classifyInteractionsError`), with the Claude loop's waits.
const std = @import("std");

/// The backoff, jitter, and attempt constants of the Claude loop.
const base_ms: u64 = 500;
const cap_ms: u64 = 32_000;
const jitter_percent: u64 = 25;
const throttled_attempts: u8 = 10;
const throttled_wait_ms: u64 = 180_000;
const patience_ms: u64 = 600_000;
const longest_wait_ms: u64 = 60_000;
/// How long one call waits for a network in all (R13).
const offline_limit_ms: u32 = 3_600_000;
const attempts_tools_on: u8 = 11;
const attempts_tools_off: u8 = 3;

comptime {
    // A throttled call never gets more attempts than the static maximum, so R1 bounds both.
    std.debug.assert(throttled_attempts <= attempts_tools_on);
    std.debug.assert(attempts_tools_off < attempts_tools_on);
    // The backoff shift below stays inside u64 for every attempt.
    std.debug.assert(attempts_tools_on < 32);
    // Every offline wait after the sixth takes at least `cap_ms`, so the hour ends before their
    // count passes a `u8`.
    std.debug.assert(offline_limit_ms / cap_ms + 6 < std.math.maxInt(u8));
}

/// What failed, as `step` needs it. Each kind is one row of the model's failure kinds.
pub const Kind = enum(u8) {
    /// Not transient: the call fails at once.
    rejected,
    /// Transient, neither patient nor throttled.
    server,
    /// HTTP 502, 503, or 504: patient before the stream opened.
    unavailable,
    /// HTTP 429 or 529: patient before the stream opened, and throttled.
    throttled,
    /// A `rate_limit_error` or `overloaded_error` stream event: throttled.
    stream_throttled,
    /// A transport timeout on a sent request. After the stream opened it is a stall.
    timeout,
    /// The machine has no network, so the request never left it: no attempt is used up.
    offline,
};

pub const Failure = struct {
    kind: Kind,
    /// The server's Retry-After in milliseconds, or null when it sent none.
    retry_after_ms: ?u64 = null,
    /// The response stream had opened.
    opened: bool = false,
};

pub const Event = union(enum) {
    /// Send the call's first attempt.
    start,
    /// The attempt in flight returned a complete message.
    succeeded,
    /// The attempt in flight failed.
    failed: Failure,
    /// The wait's timer fired.
    timer_fired,
    cancel,
};

pub const Phase = enum(u8) { idle, sending, waiting, completed, failed, cancelled };

/// Why a call failed. `stalled_twice` tells the engine to add ", twice in a row" to the
/// transport error's detail.
pub const Reason = enum(u8) {
    none,
    rejected,
    attempts,
    wait_too_long,
    throttled_wait,
    patience,
    stalled_twice,
    offline,
};

pub const State = struct {
    /// Tools are off: 3 attempts, and nothing is patient or throttled.
    tools_off: bool,
    /// The call's index in the turn, from 0. It seeds the jitter.
    index: u32,
    /// The session's seed, from the host's entropy. It spreads the jitter across sessions.
    seed: u32 = 0,
    phase: Phase = .idle,
    /// The attempt in flight or just failed, from 1. 0 before `start`. An offline wait takes the
    /// attempt back, so it is 0 again when the first one never left the machine.
    attempt: u8 = 0,
    /// Offline waits so far, which set the next one's backoff and jitter.
    offline_waits: u8 = 0,
    /// Milliseconds of offline waits so far, which `waited_ms` leaves out.
    offline_ms: u32 = 0,
    /// Milliseconds of retry waits so far, counted when each wait starts.
    waited_ms: u64 = 0,
    /// An earlier attempt of this call timed out.
    stalled: bool = false,
    reason: Reason = .none,

    pub fn terminal(self: State) bool {
        return switch (self.phase) {
            .completed, .failed, .cancelled => true,
            .idle, .sending, .waiting => false,
        };
    }

    comptime {
        // One per model call in flight.
        std.debug.assert(@sizeOf(State) == 32);
    }
};

/// The data of the `model.attempt.retrying` event. After an offline failure `next_attempt` is
/// `attempt`, since the attempt never left the machine.
pub const Retrying = struct {
    attempt: u8,
    next_attempt: u8,
    max_attempts: u8,
    delay_ms: u64,
    server_requested_delay: bool,
    throttled: bool,
};

pub const End = struct { phase: Phase, reason: Reason };

pub const Plan = union(enum) {
    none,
    /// Send this attempt, from 1.
    send: u8,
    /// Emit the retrying event, then start a timer for `delay_ms`.
    wait: Retrying,
    /// The call just ended. Report the outcome once.
    end: End,
};

pub fn step(state: *State, event: Event) Plan {
    // R8: an ended call stays ended, and late outcomes and timers are dropped.
    if (state.terminal()) return .none;
    switch (event) {
        .start => {
            if (state.phase != .idle) return .none;
            return send(state);
        },
        .succeeded => {
            if (state.phase != .sending) return .none;
            return finish(state, .completed, .none);
        },
        .failed => |failure| {
            if (state.phase != .sending) return .none;
            return fail(state, failure);
        },
        .timer_fired => {
            // R9: a fired timer always sends the next attempt, so every wait ends.
            if (state.phase != .waiting) return .none;
            return send(state);
        },
        .cancel => {
            // R5: cancel ends a wait or an attempt at once, and an idle call never sends.
            return finish(state, .cancelled, .none);
        },
    }
}

fn maxAttempts(tools_off: bool) u8 {
    return if (tools_off) attempts_tools_off else attempts_tools_on;
}

fn send(state: *State) Plan {
    if (state.phase != .idle) std.debug.assert(state.phase == .waiting);
    state.attempt += 1;
    // R1: a wait starts only below the attempt budget, so the next attempt stays within it.
    std.debug.assert(state.attempt <= maxAttempts(state.tools_off));
    state.phase = .sending;
    return .{ .send = state.attempt };
}

fn fail(state: *State, failure: Failure) Plan {
    const n = state.attempt;
    std.debug.assert(n >= 1);
    std.debug.assert(n <= maxAttempts(state.tools_off));
    if (failure.kind == .offline) return failOffline(state);
    const tools = !state.tools_off;
    // Patient only before the stream opened, and only with tools on.
    const patient = !failure.opened and tools and (failure.kind == .unavailable or
        failure.kind == .throttled);
    // R3: the jitter is a function of the session's seed, the call index, and the attempt, so
    // the core reads no entropy itself. A Retry-After gets the same jitter above it, and wins
    // when it is longer. A plain wait's jitter stops at the ceiling the server's value is under.
    const jitter = jitterPercent(state, n);
    const backoff = backoffMs(n) * jitter / 100;
    var delay = backoff;
    if (failure.retry_after_ms) |after| delay = @max(hinted(after, jitter, patient), backoff);
    // Throttled with tools on, which caps the call at 10 attempts.
    const throttled = tools and (failure.kind == .throttled or failure.kind == .stream_throttled);
    const attempts = if (throttled) throttled_attempts else maxAttempts(state.tools_off);
    // R7: a timeout of the head or of the stream, and the second anywhere in the call ends it,
    // whatever failed between. The attempt deadline is a timeout too (R10).
    const stall = failure.kind == .timeout;
    const stalled_again = stall and state.stalled;
    state.stalled = state.stalled or stall;
    // R3: a patient wait takes at least its share of the patience left, halved for each
    // attempt still to come, with the same jitter, so a share that beats a short Retry-After
    // does not put every session of a 429 storm on one millisecond.
    if (patient) delay = @max(delay, patientShare(state.waited_ms, attempts -| n) * jitter / 100);

    // R2: a failure that is not transient ends the call at once.
    if (failure.kind == .rejected) return finish(state, .failed, .rejected);
    // R1, R4, R7: the attempt budget, the wait budget, and the second stall.
    const after = state.waited_ms +| delay;
    const reason: Reason = if (patient) reason: {
        if (n >= attempts) break :reason .attempts;
        if (after > patience_ms) break :reason .patience;
        break :reason .none;
    } else reason: {
        if (stalled_again) break :reason .stalled_twice;
        if (n >= attempts) break :reason .attempts;
        if (delay > longest_wait_ms) break :reason .wait_too_long;
        if (throttled and after > throttled_wait_ms) break :reason .throttled_wait;
        break :reason .none;
    };
    if (reason != .none) return finish(state, .failed, reason);

    // R6: the plan that starts the wait carries the retrying event, so the host sees it first.
    state.waited_ms = after;
    state.phase = .waiting;
    return .{ .wait = .{
        .attempt = n,
        .next_attempt = n + 1,
        .max_attempts = attempts,
        .delay_ms = delay,
        .server_requested_delay = failure.retry_after_ms != null,
        .throttled = throttled,
    } };
}

/// R13: the request never left the machine, so the attempt does not count, and the call sends it
/// again after its own backoff, until its offline waits total an hour.
fn failOffline(state: *State) Plan {
    const left = offline_limit_ms - state.offline_ms;
    if (left == 0) return finish(state, .failed, .offline);
    const n = state.attempt;
    const m = state.offline_waits + 1;
    const delay = @min(backoffMs(m) * jitterPercent(state, m) / 100, left);
    std.debug.assert(delay > 0);
    state.offline_waits = m;
    state.offline_ms += @intCast(delay);
    state.attempt = n - 1;
    state.phase = .waiting;
    return .{ .wait = .{
        .attempt = n,
        .next_attempt = n,
        .max_attempts = maxAttempts(state.tools_off),
        .delay_ms = delay,
        .server_requested_delay = false,
        .throttled = false,
    } };
}

/// The backoff after `n` failures, before its jitter.
fn backoffMs(n: u8) u64 {
    std.debug.assert(n >= 1);
    return @min(base_ms << @min(n - 1, 31), cap_ms);
}

/// R3: the percentage that spreads the `n`th wait, from 100 to 125.
fn jitterPercent(state: *const State, n: u8) u64 {
    const mixed = @as(u64, state.seed) + @as(u64, state.index) * 31 + @as(u64, n) * 17;
    return 100 + mixed % (jitter_percent + 1);
}

/// A Retry-After with the jitter above it. A plain wait's jitter stops at the 60 s ceiling, or at
/// the server's own value past it, so the jitter alone never ends a call (R4).
fn hinted(after_ms: u64, jitter: u64, patient: bool) u64 {
    std.debug.assert(jitter >= 100);
    std.debug.assert(jitter <= 100 + jitter_percent);
    const spread = after_ms / 100 *| jitter +| after_ms % 100 * jitter / 100;
    if (patient) return spread;
    return @min(spread, @max(after_ms, longest_wait_ms));
}

/// A patient wait's share of the patience left: `2^retries_left` saturates at `u32::MAX`.
fn patientShare(waited_ms: u64, retries_left: u8) u64 {
    const divisor: u64 = if (retries_left < 32) @as(
        u64,
        1,
    ) << @intCast(retries_left) else std.math.maxInt(u32);
    return (patience_ms -| waited_ms) / divisor;
}

fn finish(state: *State, phase: Phase, reason: Reason) Plan {
    std.debug.assert(!state.terminal());
    std.debug.assert((phase == .failed) == (reason != .none));
    state.phase = phase;
    state.reason = reason;
    return .{ .end = .{ .phase = phase, .reason = reason } };
}

/// An HTTP response with an error status. Header values are the first of each name, or null.
pub const Http = struct {
    status: u16,
    body: []const u8,
    should_retry: ?[]const u8 = null,
    retry_after_ms: ?[]const u8 = null,
    retry_after: ?[]const u8 = null,
};

/// The failures of one attempt.
pub const Cause = union(enum) {
    http: Http,
    /// A transport error, before or after the stream opened.
    transport: struct { retryable: bool, timeout: bool, unsent: bool, opened: bool },
    /// The machine has no network, so the request never left it.
    offline,
    /// An `error` event in the stream.
    stream_error: struct { kind: []const u8, message: []const u8 },
    /// The stream ended before `message_stop`.
    incomplete,
    /// A JSON, protocol, or auth error. Never transient, so whether the stream opened does not
    /// matter.
    invalid,
    /// A Responses HTTP response with an error status.
    responses_http: Http,
    /// A `response.failed` or `error` event of a Responses stream, its whole JSON.
    responses_event: []const u8,
    /// A Chat Completions HTTP response with an error status.
    chat_http: Http,
    /// An Interactions HTTP response with an error status.
    interactions_http: Http,
    /// The code of an Interactions `error` event, or a final status that is a failure.
    interactions_error: []const u8,
};

pub fn classify(cause: Cause) Failure {
    return switch (cause) {
        .responses_http => |http| classifyResponsesHttp(http),
        .responses_event => |event| classifyResponsesEvent(event),
        .chat_http => |http| classifyChatHttp(http),
        .interactions_http => |http| classifyInteractionsHttp(http),
        .interactions_error => |code| classifyInteractionsError(code),
        else => classifyMessages(cause),
    };
}

/// The Messages lane's causes and the transport ones both lanes share, so a build that links
/// only Messages carries no Responses rules (`classify` takes any cause).
pub fn classifyMessages(cause: Cause) Failure {
    switch (cause) {
        .http => |http| {
            // `x-should-retry` decides when it is `true` or `false`.
            const transient = shouldRetry(http.should_retry) orelse transient: {
                var scratch: [json_scratch_bytes]u8 = undefined;
                const body = Body.parse(&scratch, http.body);
                const payment = http.status == 402 and body != null and body.?.transientPayment();
                const upstream = body != null and body.?.upstreamRejected();
                break :transient (retryableStatus(http.status) or payment) and !upstream;
            };
            const kind: Kind = if (!transient)
                .rejected
            else if (http.status == 429 or http.status == 529)
                .throttled
            else if (http.status == 502 or http.status == 503 or http.status == 504)
                .unavailable
            else
                .server;
            return .{
                .kind = kind,
                .retry_after_ms = retryAfter(http.retry_after_ms, http.retry_after),
            };
        },
        .transport => |transport| {
            // Transient when retryable or a timeout.
            const kind: Kind = if (transport.timeout and !transport.unsent)
                .timeout
            else if (transport.retryable or transport.timeout)
                .server
            else
                .rejected;
            return .{ .kind = kind, .opened = transport.opened };
        },
        .stream_error => |stream| {
            // The stream error types that are transient.
            const kinds = [_][]const u8{
                "overloaded_error",
                "api_error",
                "rate_limit_error",
                "timeout_error",
            };
            const known = for (kinds) |k| {
                if (std.mem.eql(u8, stream.kind, k)) break true;
            } else false;
            const kind: Kind = if (!known or upstreamClientError(stream.message))
                .rejected
            else if (std.mem.eql(
                u8,
                stream.kind,
                "rate_limit_error",
            ) or std.mem.eql(u8, stream.kind, "overloaded_error"))
                .stream_throttled
            else
                .server;
            return .{ .kind = kind, .opened = true };
        },
        .offline => return .{ .kind = .offline },
        // A stream that ended before its last event is a server failure.
        .incomplete => return .{ .kind = .server, .opened = true },
        .invalid => return .{ .kind = .rejected },
        .responses_http,
        .responses_event,
        .chat_http,
        .interactions_http,
        .interactions_error,
        => unreachable,
    }
}

/// A Responses HTTP error status.
pub fn classifyResponsesHttp(http: Http) Failure {
    // `x-should-retry`, else a retryable status whose body is not a terminal provider error.
    // Patience follows the status, which the Claude kinds already split.
    const transient = shouldRetry(
        http.should_retry,
    ) orelse (retryableStatus(http.status) and !responsesTerminal(http.body));
    const kind: Kind = if (!transient)
        .rejected
    else if (http.status == 429)
        .throttled
    else if (http.status == 502 or http.status == 503 or http.status == 504)
        .unavailable
    else
        .server;
    // The wait reads `retry-after-ms`, then `retry-after`.
    return .{ .kind = kind, .retry_after_ms = retryAfter(http.retry_after_ms, http.retry_after) };
}

/// A Responses `response.failed` or `error` event.
pub fn classifyResponsesEvent(event: []const u8) Failure {
    const class = responsesEventClass(event) orelse return .{ .kind = .rejected, .opened = true };
    // A rate limit or an overload event waits as a throttled stream error.
    const throttled = std.mem.eql(
        u8,
        class,
        "api_rate_limit",
    ) or std.mem.eql(u8, class, "api_overload");
    return .{ .kind = if (throttled) .stream_throttled else .server, .opened = true };
}

/// Classifies a Chat Completions HTTP error status. A 429 and every 5xx but 501 and 505 are
/// retried. A 429 whose body names `insufficient_quota` is a used-up quota, which is not retried.
/// The wait is `retry-after-ms`, the form each host gives a `retry-after` date, then the
/// `retry-after` header in whole seconds. `x-should-retry` is not read.
pub fn classifyChatHttp(http: Http) Failure {
    const server_status = http.status >= 500 and http.status <= 599 and http.status != 501 and
        http.status != 505;
    const transient = server_status or (http.status == 429 and !quotaBody(http.body));
    const kind: Kind = if (!transient)
        .rejected
    else if (http.status == 429)
        .throttled
    else if (http.status == 502 or http.status == 503 or http.status == 504)
        .unavailable
    else
        .server;
    return .{ .kind = kind, .retry_after_ms = retryAfter(http.retry_after_ms, http.retry_after) };
}

/// An Interactions HTTP error status, by https://ai.google.dev/gemini-api/docs/api-errors and
/// the retry strategy of /troubleshooting (read on 2026-12-28): 408, 429, and 5xx are transient,
/// but not a used-up daily quota (`quota_exceeded`) or an unimplemented feature (501). The wait
/// is the `retry-after` header when the server sends one, which neither page names.
pub fn classifyInteractionsHttp(http: Http) Failure {
    const server_status = http.status >= 500 and http.status <= 599 and http.status != 501;
    const transient = server_status or http.status == 408 or
        (http.status == 429 and !dailyQuota(http.body));
    const kind: Kind = if (!transient)
        .rejected
    else if (http.status == 429)
        .throttled
    else if (http.status == 502 or http.status == 503 or http.status == 504)
        .unavailable
    else
        .server;
    return .{ .kind = kind, .retry_after_ms = retryAfter(null, http.retry_after) };
}

/// An Interactions `error` event's code. The page's 429 codes but `quota_exceeded` wait as a
/// throttled stream, and its 5xx codes retry, with `gateway_timeout`, which the streaming page
/// shows. A blocked reply (`safety`), a malformed call, or any other code is not retried.
pub fn classifyInteractionsError(code: []const u8) Failure {
    const kinds = [_]struct { []const u8, Kind }{
        .{ "rate_limit_exceeded", .stream_throttled },
        .{ "too_many_requests", .stream_throttled },
        .{ "api_error", .server },
        .{ "deadline_exceeded", .server },
        .{ "gateway_timeout", .server },
        .{ "service_unavailable", .server },
    };
    for (kinds) |entry| if (std.mem.eql(u8, code, entry[0]))
        return .{ .kind = entry[1], .opened = true };
    return .{ .kind = .rejected, .opened = true };
}

/// Whether an Interactions error body's `error.code` is `quota_exceeded`.
fn dailyQuota(body: []const u8) bool {
    var scratch: [json_scratch_bytes]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    const parsed = parseLoose(
        struct { @"error": ?struct { code: AnyString = .{} } = null },
        fba.allocator(),
        body,
    ) orelse return false;
    const object = parsed.@"error" orelse return false;
    return std.mem.eql(u8, nonEmpty(object.code) orelse return false, "quota_exceeded");
}

/// Whether the body's code is `insufficient_quota`. The code is the top-level `code`, else that
/// of `error` or `providerError`: its `code`, else its
/// `type` unless that names a wrapper (`error`, `AI_APICallError`), else the same of the object
/// nested in it.
fn quotaBody(body: []const u8) bool {
    const Inner = struct { code: AnyString = .{}, type: AnyString = .{} };
    const Object = struct { code: AnyString = .{}, type: AnyString = .{}, @"error": ?Inner = null };
    var scratch: [json_scratch_bytes]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    const parsed = parseLoose(
        struct { code: AnyString = .{}, @"error": ?Object = null, providerError: ?Object = null },
        fba.allocator(),
        body,
    ) orelse return false;
    const code: ?[]const u8 = code: {
        if (nonEmpty(parsed.code)) |code| break :code code;
        for ([_]?Object{ parsed.@"error", parsed.providerError }) |maybe| {
            const object = maybe orelse continue;
            if (nonEmpty(object.code)) |code| break :code code;
            if (codeType(object.type)) |code| break :code code;
            const nested = object.@"error" orelse continue;
            if (nonEmpty(nested.code)) |code| break :code code;
            if (codeType(nested.type)) |code| break :code code;
        }
        break :code null;
    };
    return std.mem.eql(u8, code orelse return false, "insufficient_quota");
}

/// `jsonValueString`: a non-empty string.
fn nonEmpty(field: AnyString) ?[]const u8 {
    const text = field.value orelse return null;
    return if (text.len > 0) text else null;
}

/// `errorObjectType`: a `type` that names the error, not a wrapper.
fn codeType(field: AnyString) ?[]const u8 {
    const text = nonEmpty(field) orelse return null;
    for ([_][]const u8{
        "error",
        "AI_APICallError",
    }) |wrapper| if (std.mem.eql(u8, text, wrapper)) return null;
    return text;
}

/// The retry class of a Responses error event, or null when it is terminal or not an error
/// envelope, which is not retried. The engine
/// reports the class as the retrying event's `error_class`.
pub fn responsesEventClass(event: []const u8) ?[]const u8 {
    var scratch: [json_scratch_bytes]u8 = undefined;
    const envelope = Envelope.parse(&scratch, event) orelse return null;
    if (envelope.terminal()) return null;
    const code = textOf(envelope.code) orelse textOf(envelope.err().code);
    const discriminator = code orelse textOf(envelope.err().type) orelse "";
    const event_type = textOf(envelope.type) orelse "";
    const failed = std.mem.eql(u8, event_type, "response.failed");
    if (std.mem.eql(u8, event_type, "response.incomplete")) return "api_incomplete";
    const classes = [_][2][]const u8{
        .{ "server_is_overloaded", "api_overload" },             .{ "slow_down", "api_overload" },
        .{ "rate_limit_exceeded", "api_rate_limit" },            .{ "server_error", "api_server" },
        .{ "websocket_connection_limit_reached", "api_server" },
    };
    for (classes) |c| if (std.mem.eql(u8, discriminator, c[0])) return c[1];
    // Codex CLI 0.169.1 retries a `response.failed` with any other code (`Retryable` in
    // `codex-api/src/sse/responses_error.rs`). It acts on an `error` event only when its code is
    // terminal (`codex-api/src/sse/responses.rs`), so the stream that then closes without
    // `response.completed` is retried as well. Both retry here as a server error. The one
    // difference: a stream that went on to complete after such an event would succeed in Codex.
    // Codex CLI 0.174.0 drifts from this rule (`parse_error_event` and
    // `parse_terminal_provider_error`): `credit_balance_exhausted` and the API key, project, and
    // organization spend limits end the turn, and `server_is_overloaded` and
    // `policy_capacity_unavailable` events wait for their retry-after. zeptos keeps 0.169.1's rule.
    return if (failed) "api_failed" else "api_error";
}

/// Whether an HTTP body holds a terminal provider error.
fn responsesTerminal(body: []const u8) bool {
    var scratch: [json_scratch_bytes]u8 = undefined;
    const envelope = Envelope.parse(&scratch, body) orelse return false;
    return envelope.terminal();
}

fn textOf(field: ?Envelope.Text) ?[]const u8 {
    return if (field) |f| f.value else null;
}

/// Whether an error code marks a failure that no retry fixes.
fn terminalCode(code: ?[]const u8) bool {
    const text = code orelse return false;
    const codes = [_][]const u8{
        "context_length_exceeded",
        "insufficient_quota",
        "usage_not_included",
        "cyber_policy",
        "misalignment_policy_violation",
        "invalid_prompt",
        "bio_policy",
    };
    for (codes) |c| if (std.mem.eql(u8, text, c)) return true;
    return false;
}

/// A Responses error envelope: the fields the terminal and class rules read. Typed as serde
/// types them, so a document whose field has another JSON type reads as no envelope, as
/// `serde_json::from_str` fails on it. std.json reads it, as the rest of this file does, so
/// the module imports nothing but std and `zig build mutate` can check a copy alone.
const Envelope = struct {
    type: ?Text = null,
    code: ?Text = null,
    detail: ?Text = null,
    @"error": ?ApiError = null,
    response: ?struct { @"error": ?ApiError = null } = null,

    /// A string field, which fails the whole parse when it holds another JSON type, as a serde
    /// `String` does. Its own parser keeps std.json's generic slice and number parsers out of the
    /// binaries.
    const Text = struct {
        value: []const u8,

        pub fn jsonParse(
            gpa: std.mem.Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!Text {
            if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
            return switch (try source.nextAllocMax(
                gpa,
                .alloc_if_needed,
                options.max_value_len.?,
            )) {
                inline .string, .allocated_string => |slice| .{ .value = slice },
                else => unreachable,
            };
        }
    };

    const ApiError = struct { type: ?Text = null, code: ?Text = null, message: ?Text = null };

    /// The strings of the result may point into `scratch`.
    fn parse(scratch: []u8, text: []const u8) ?Envelope {
        var fba: std.heap.FixedBufferAllocator = .init(scratch);
        return std.json.parseFromSliceLeaky(
            Envelope,
            fba.allocator(),
            text,
            .{ .ignore_unknown_fields = true },
        ) catch null;
    }

    fn responseError(self: *const Envelope) ?ApiError {
        return if (self.response) |r| r.@"error" else null;
    }

    /// The event's error, else its response's.
    fn err(self: *const Envelope) ApiError {
        return self.@"error" orelse self.responseError() orelse .{};
    }

    fn terminal(self: *const Envelope) bool {
        if (terminalCode(textOf(self.code)) or terminalCode(textOf(self.type))) return true;
        for ([_]?ApiError{ self.@"error", self.responseError() }) |maybe| {
            const e = maybe orelse continue;
            if (terminalCode(textOf(e.code)) or terminalCode(textOf(e.type))) return true;
            if (textOf(e.message)) |message| if (upstreamClientError(message)) return true;
        }
        if (textOf(self.detail)) |detail| if (upstreamClientError(detail)) return true;
        return false;
    }
};

/// The statuses a retry may fix.
fn retryableStatus(status: u16) bool {
    return status == 408 or status == 409 or status == 429 or (status >= 500 and status <= 599);
}

/// The `x-should-retry` header: the exact bytes, untrimmed.
fn shouldRetry(value: ?[]const u8) ?bool {
    const bytes = value orelse return null;
    if (std.mem.eql(u8, bytes, "true")) return true;
    if (std.mem.eql(u8, bytes, "false")) return false;
    return null;
}

/// The server's requested wait: `retry-after-ms` first, else whole seconds of `retry-after`.
fn retryAfter(after_ms: ?[]const u8, after: ?[]const u8) ?u64 {
    if (after_ms) |raw| if (headerText(raw)) |text| if (milliseconds(text)) |ms| return ms;
    const text = headerText(after orelse return null) orelse return null;
    if (text.len == 0) return null;
    var seconds: u64 = 0;
    for (text) |c| {
        if (c < '0' or c > '9') return null;
        // `value.parse().unwrap_or(u64::MAX)`: an overflow saturates.
        seconds = std.math.add(
            u64,
            std.math.mul(u64, seconds, 10) catch std.math.maxInt(u64),
            c - '0',
        ) catch std.math.maxInt(u64);
    }
    return seconds *| 1000;
}

/// `HeaderValue::to_str` then `str::trim`: visible ASCII and tabs only, spaces and tabs trimmed.
fn headerText(raw: []const u8) ?[]const u8 {
    for (raw) |c| if (c != '\t' and (c < 32 or c >= 127)) return null;
    return std.mem.trim(u8, raw, " \t");
}

/// A `retry-after-ms` value: Rust's `f64` grammar, then a `Duration`, which
/// rejects a negative, infinite, or NaN value. The sub-millisecond part is dropped.
///
/// The floor is taken of the exact decimal value instead of an `f64`, which keeps the float
/// parser and its tables, about 21 KB, out of the engine wasm. The two agree unless the text
/// has more than 15 significant digits and the `f64` rounds across a whole millisecond.
fn milliseconds(text: []const u8) ?u64 {
    // A header value comes from the host's bounded header buffer, far below 4 GiB, and a longer
    // one reads as no value.
    if (text.len > std.math.maxInt(u32)) return null;
    var i: u32 = 0;
    var negative = false;
    if (i < text.len and (text[i] == '+' or text[i] == '-')) {
        negative = text[i] == '-';
        i += 1;
    }
    // The value is digits × 10^(exponent - fraction digits). `whole` keeps the leading digits,
    // and `count` counts every significant digit, so a magnitude past u128 is still known.
    var whole: u128 = 0;
    var count: i64 = 0; // significant digits read, leading zeros skipped
    var fraction: i64 = 0; // digits read after the point
    var digits: u32 = 0;
    var point = false;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '.' and !point) {
            point = true;
            continue;
        }
        if (!std.ascii.isDigit(c)) break;
        digits += 1;
        if (point) fraction += 1;
        if (count == 0 and c == '0') continue;
        count += 1;
        if (count <= 30) whole = whole * 10 + (c - '0');
    }
    if (digits == 0) return null;
    std.debug.assert(digits <= i);
    var exponent: i64 = 0;
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        i += 1;
        var exponent_negative = false;
        if (i < text.len and (text[i] == '+' or text[i] == '-')) {
            exponent_negative = text[i] == '-';
            i += 1;
        }
        const start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) exponent = @min(
            exponent * 10 + (text[i] - '0'),
            1 << 40,
        );
        if (i == start) return null;
        if (exponent_negative) exponent = -exponent;
    }
    if (i != text.len) return null;
    if (count == 0) return 0; // zero, including -0, whatever the exponent
    // Digits kept in `whole`, and the power of ten that scales them to the value.
    const kept = @min(count, 30);
    const scale = exponent - fraction + (count - kept);
    const integer_digits = kept + scale;
    // `Duration::try_from_secs_f64` fails below zero, but a negative value that the `f64`
    // rounds to -0, below 2^-1075 (2.4703282292062327e-324), reads as zero.
    if (negative) {
        if (integer_digits < -323) return 0;
        if (integer_digits > -323) return null;
        var leading = whole;
        if (kept > 17) {
            for (0..@intCast(kept - 17)) |_| leading /= 10;
        } else {
            for (0..@intCast(17 - kept)) |_| leading *= 10;
        }
        return if (leading <= 24703282292062327) 0 else null;
    }
    if (integer_digits <= 0) return 0;
    // Past u64::MAX seconds, 1.8e22 ms, the Duration fails.
    if (integer_digits > 23) return null;
    var value = whole;
    if (scale >= 0) {
        for (0..@intCast(scale)) |_| value *= 10;
    } else {
        for (0..@intCast(-scale)) |_| value /= 10;
    }
    if (value / 1000 >= 1 << 64) return null;
    return std.math.cast(u64, value) orelse std.math.maxInt(u64);
}

/// Scratch for the strings `std.json` unescapes while reading an error body or detail.
const json_scratch_bytes = 4096;

/// The fields of an error body that the transient rule reads.
const Body = struct {
    type: AnyString = .{},
    detail: AnyString = .{},
    @"error": ErrorField = .{},

    /// The strings of the result may point into `scratch`.
    fn parse(scratch: []u8, text: []const u8) ?Body {
        var fba: std.heap.FixedBufferAllocator = .init(scratch);
        return parseLoose(Body, fba.allocator(), text);
    }

    /// A payment error whose type is on the transient list.
    fn transientPayment(body: Body) bool {
        const kind = body.type.value orelse return false;
        const problems = [_][]const u8{
            "/reference#description/payment-failed",
            "https://paymentauth.org/problems/verification-failed",
            "https://paymentauth.org/problems/session/delta-too-small",
        };
        for (problems) |p| if (std.mem.eql(u8, kind, p)) return true;
        return false;
    }

    /// An error an upstream provider sent back as a client error.
    fn upstreamRejected(body: Body) bool {
        if (body.detail.value) |detail| if (upstreamClientError(detail)) return true;
        if (body.@"error".message.value) |message| if (upstreamClientError(message)) return true;
        return false;
    }
};

/// An upstream client error: `<digits>: <json>` whose `code` is a 4xx status
/// that is not retryable.
fn upstreamClientError(detail: []const u8) bool {
    const split = std.mem.indexOf(u8, detail, ": ") orelse return false;
    const code = detail[0..split];
    if (code.len == 0) return false;
    for (code) |c| if (!std.ascii.isDigit(c)) return false;
    var scratch: [json_scratch_bytes]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    const upstream = parseLoose(
        struct { code: AnyU64 = .{} },
        fba.allocator(),
        detail[split + 2 ..],
    ) orelse return false;
    const status = upstream.code.value orelse return false;
    if (status > std.math.maxInt(u16)) return false;
    return status >= 400 and status <= 499 and !retryableStatus(@intCast(status));
}

/// `serde_json::from_str::<Value>` followed by indexing: a document that is not JSON, or not an
/// object, has none of the fields. Later duplicate keys win, as in serde's map.
fn parseLoose(comptime T: type, scratch: std.mem.Allocator, text: []const u8) ?T {
    return std.json.parseFromSliceLeaky(T, scratch, text, .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .use_last,
    }) catch null;
}

/// `value[key].as_str()`: a string, or null for any other JSON value.
const AnyString = struct {
    value: ?[]const u8 = null,

    pub fn jsonParse(
        gpa: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!AnyString {
        if (try source.peekNextTokenType() != .string) {
            try source.skipValue();
            return .{};
        }
        return switch (try source.nextAllocMax(gpa, .alloc_if_needed, options.max_value_len.?)) {
            inline .string, .allocated_string => |slice| .{ .value = slice },
            else => unreachable,
        };
    }
};

/// `value["error"]`, whose `message` is read only when it is an object.
const ErrorField = struct {
    message: AnyString = .{},

    pub fn jsonParse(
        gpa: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!ErrorField {
        if (try source.peekNextTokenType() != .object_begin) {
            try source.skipValue();
            return .{};
        }
        const inner = try std.json.innerParse(
            struct { message: AnyString = .{} },
            gpa,
            source,
            options,
        );
        return .{ .message = inner.message };
    }
};

/// `value.as_u64()`: a non-negative integer literal that fits, or null for any other value.
const AnyU64 = struct {
    value: ?u64 = null,

    pub fn jsonParse(
        gpa: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!AnyU64 {
        if (try source.peekNextTokenType() != .number) {
            try source.skipValue();
            return .{};
        }
        const digits = switch (try source.nextAllocMax(
            gpa,
            .alloc_if_needed,
            options.max_value_len.?,
        )) {
            inline .number, .allocated_number => |slice| slice,
            else => unreachable,
        };
        var value: u64 = 0;
        for (digits) |c| {
            if (!std.ascii.isDigit(c)) return .{};
            value = std.math.mul(u64, value, 10) catch return .{};
            value = std.math.add(u64, value, c - '0') catch return .{};
        }
        return .{ .value = value };
    }
};

// R8 stays a unit test: no host sends an event to an ended call, and the model's graph has no
// edge out of an end, so neither an integration test nor the lab reaches the rule.
test "an ended call stays ended for every event" {
    // Exhaustively tested (domain): the three end phases, tools on and off, and every event kind,
    // failures of every kind with and without an open stream.
    for ([_]Phase{
        .completed,
        .failed,
        .cancelled,
    }) |phase| for ([_]bool{ false, true }) |tools_off| {
        var events: [4 + 2 * std.enums.values(Kind).len]Event = undefined;
        events[0..4].* = .{ .start, .succeeded, .timer_fired, .cancel };
        for (std.enums.values(Kind), 0..) |kind, i| {
            events[4 + 2 * i] = .{ .failed = .{ .kind = kind } };
            events[5 + 2 * i] = .{
                .failed = .{ .kind = kind, .opened = true, .retry_after_ms = 1000 },
            };
        }
        for (events) |event| {
            const before: State = .{
                .tools_off = tools_off,
                .index = 0,
                .phase = phase,
                .attempt = 1,
            };
            var state = before;
            try std.testing.expectEqual(Plan.none, step(&state, event));
            try std.testing.expectEqual(before, state);
        }
    };
}

test "fuzz: Retry-After values agree with the float and integer parsers" {
    // Fuzzed with `zig build fuzz --fuzz`. Without it, the corpus runs once.
    try std.testing.fuzz({}, fuzzRetryAfter, .{ .corpus = &retry_after_corpus });
}

/// The bytes a `retry-after-ms` value is drawn from. Any other byte maps onto them.
const number_bytes = "0123456789.eE+-";

/// Checks `milliseconds` against `std.fmt.parseFloat` and the whole seconds of `retryAfter`
/// against `std.fmt.parseInt`, two readers independent of the code under test.
fn fuzzRetryAfter(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [40]u8 = undefined;
    const text = buffer[0..smith.slice(&buffer)];
    for (text) |*c| if (std.mem.indexOfScalar(u8, number_bytes, c.*) == null) {
        c.* = number_bytes[c.* % number_bytes.len];
    };
    try std.testing.expectEqual(floatOracle(text), milliseconds(text));
    // Whole seconds are digits only, and an overflow saturates.
    const digits = text.len > 0 and for (text) |c| {
        if (!std.ascii.isDigit(c)) break false;
    } else true;
    const seconds: ?u64 = if (!digits) null else if (std.fmt.parseInt(u64, text, 10)) |n|
        n *| 1000
    else |_|
        std.math.maxInt(u64);
    try std.testing.expectEqual(seconds, retryAfter(null, text));
}

/// Rust's `f64` grammar, then `Duration::try_from_secs_f64` of the value in seconds, floored to
/// a millisecond. Values with more than 15 significant digits or past 2^53 ms, where an `f64`
/// rounds, read the same as `milliseconds` by definition.
fn floatOracle(text: []const u8) ?u64 {
    var i: u32 = 0;
    if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
    var digits: u32 = 0;
    var significant: u32 = 0;
    var point = false;
    while (i < text.len) : (i += 1) {
        if (text[i] == '.' and !point) {
            point = true;
            continue;
        }
        if (!std.ascii.isDigit(text[i])) break;
        digits += 1;
        if (significant > 0 or text[i] != '0') significant += 1;
    }
    if (digits == 0) return null;
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        i += 1;
        if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
        const start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        if (i == start) return null;
    }
    if (i != text.len) return null;
    const value = std.fmt.parseFloat(f64, text) catch return null;
    if (value == 0) return 0;
    if (value < 0) return null;
    if (significant > 15 or value >= 1 << 53) return milliseconds(text);
    return @intFromFloat(@floor(value));
}

/// The corpus: the headers of the retry fixtures, the grammar's edges, and values that round.
const retry_after_corpus = blk: {
    const texts = [_][]const u8{
        "1200",             "1500.5",               "0",                       "-0",    "+5",      ".5",      "5.",      "1e3",
        "1E-3",             "2.5e+2",               "-1",                      "1e",    "e3",      ".",       "",        "1.2.3",
        "999.999999999999", "18446744073709551615", "18446744073709551616000", "1e400", "-1E-400", "-2e-324", "-3e-324",
    };
    var entries: [texts.len][]const u8 = undefined;
    for (texts, &entries) |text, *entry| {
        const encoded = std.mem.toBytes(std.mem.nativeToLittle(u32, text.len)) ++ text[0..text.len].*;
        const final = encoded;
        entry.* = &final;
    }
    const final = entries;
    break :blk final;
};
