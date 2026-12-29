//! A session's context compaction: when a compaction may start and is due, where it cuts history,
//! what history holds after it, what it journals, and how often a turn recovers from an overflow.
//! The engine reports an event, `step` answers with a `Plan`, and the engine carries out the
//! plan: it sends the summary call, swaps history segments with `pack` when the plan commits, and
//! stores the entries the core counts. A resume after a crash is the engine's: it rebuilds
//! history from the journal and sets the core's shape from it.
//! Pure: no I/O, no clock, no allocation. History is the engine's, and the core keeps its shape:
//! its length, where the current round starts, and whether a summary leads it.
//!
//! Model: `specs/005-compaction/tla/Compaction.tla`. Laws: `specs/005-compaction/README.md` (C1 to
//! C4, C7 to C11, and C15 to C19). Each rule below names its law.
//!
//! The entries of a session, and the journal records of `journal.zig` that carry them: a prompt
//! and the steers read at a step boundary ride in the payload of the next model step's intent, a
//! reply is a model step's result, a tool result is a tool step's result, a compaction's intent
//! is the intent of its summary step, its commit is that step's result, whose payload holds the
//! cut, the summary, and the reply's usage, and an end is the turn's finished record. A summary
//! step is a model call to the journal (`journal.Kind.compact`), so J3, J5, and J6 apply to it: it
//! acts once its intent and every record before it are stored, a stored reply replays, and a
//! summary with no stored reply is asked again.
//!
//! Design choices:
//! - Steers read at the boundary where a compaction starts follow the kept messages after the
//!   commit (C11).
//! - A commit is one stored entry.
//! - History changes only at the commit (C4).
//! - A manual compaction while a turn runs returns `busy`.
//! - A session whose provider can compact asks it for a block first, as Codex CLI rust-v0.174.0
//!   does for a provider with `remote_compaction` (`codex-rs/core/src/tasks/compact.rs:64`). A
//!   failed block falls back to the local summary, which Codex CLI does not do (C16). A recovery
//!   asks for the local summary only, since the provider just refused the request a block would
//!   send (C17).
//! - A switch to a model that cannot read the block at history's head compacts at the next
//!   boundary, before any model call, as Codex CLI rust-v0.174.0 does when the compaction hash
//!   changes (`maybe_run_previous_model_inline_compact` in `codex-rs/core/src/session/turn.rs`).
//!   The block then counts as a message to summarize, and the engine asks its writer (C18).
const std = @import("std");
const journal = @import("journal.zig");

/// Tokens reserved below the context window when no limit is set.
pub const reserved_tokens: u64 = 33_000;
/// Automatic compactions fewer than this many replies apart are rapid.
pub const rapid_rounds: u8 = 3;
/// Rapid automatic compactions in a row before the cap holds the next one back.
pub const rapid_limit: u8 = 2;
/// The journal kind of a summary step: a model call, replayed and asked again as one.
pub const summary_kind: journal.Kind = .compact;

/// Whose rule sets the threshold: Claude Code's for the claude and plain harnesses, Codex CLI's
/// for the codex and gemini harnesses, and the generic harness's own for the generic harness.
pub const Rule = enum(u8) { claude, codex, generic };

/// The estimate at which automatic compaction is due. C10: never above the window.
/// - Claude Code: a set limit clamped to the window, or else the window less
///   `reserved_tokens`, or 95% of a window of `reserved_tokens` or fewer.
/// - Codex CLI: 90% of the window, or a set limit below it (`auto_compact_token_limit` in
///   `codex-rs/protocol/src/openai_models.rs:575-586`).
/// - Generic harness: a set limit clamped to the window, or else 80% of the window. The engine
///   knows no output reserve, so the whole window counts as input.
pub fn threshold(window: u64, limit: ?u64, rule: Rule) u64 {
    std.debug.assert(window > 0);
    if (rule == .codex) return @min(limit orelse window, window / 10 * 9 + window % 10 * 9 / 10);
    if (limit) |l| return @min(l, window);
    if (rule == .generic) return window / 100 * 80 + window % 100 * 80 / 100;
    if (window <= reserved_tokens) return window / 100 * 95 + window % 100 * 95 / 100;
    return window - reserved_tokens;
}

/// One model call's usage. Tokens are the provider's counts.
pub const Usage = struct {
    input: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    output: u64 = 0,
};

pub const Phase = enum(u8) {
    /// No turn runs.
    idle,
    /// The turn waits for tool results, or stands at a step boundary once `open` is 0.
    tools,
    /// A model call is in flight.
    call,
    /// A summary call is in flight.
    compacting,
};

/// How the running compaction asks for its summary.
pub const Asking = enum(u8) {
    /// The provider writes a block: Anthropic's `compaction` or the Responses `compaction` item.
    provider,
    /// The model writes a summary, asked by the harness's prompt.
    local,
};

pub const Mode = enum(u8) {
    /// Due at a step boundary.
    auto,
    /// After the provider refused a request as too large.
    recovery,
    /// The host asked between turns.
    manual,
    /// The model switched to one that cannot read the block at history's head (C18).
    switch_model,
};

pub const Reply = struct {
    calls: u8,
    /// The estimate after the reply: its input, cache, and output tokens.
    tokens: u64,
    /// The reply joined history as a message. A reply with no text and no calls joins nothing.
    message: bool = true,
};

/// The step a resumed turn's journal holds at a boundary.
pub const Logged = enum(u8) { none, call, compact };

pub const Boundary = struct {
    /// Steers read at this boundary, which join history after any compaction.
    steers: u8 = 0,
    /// Their estimate.
    tokens: u64 = 0,
    /// A resumed turn repeats the choice its journal holds. The estimate, C7's and C8's counters,
    /// and the threshold may all differ from those the choice was made with.
    logged: Logged = .none,
};

/// Messages the engine adds to history at a step boundary outside a prompt, a reply, or a
/// tool result: notices and hook texts after a batch, and at a hold the host's notices, the
/// steers read there, a blocked stop's feedback, or the output enforcement's text.
pub const Appended = struct {
    messages: u8,
    /// Their estimate.
    tokens: u64,
};

pub const Summary = struct {
    /// The estimate of the request after the commit: the summary, the kept messages, and the
    /// steers held.
    tokens: u64,
    /// The estimate of the summary message alone.
    summary: u64,
    /// The estimate of the messages before the cut, which the summary replaces.
    replaced: u64,
    /// The estimate of the steers held, which join history when the summary is discarded.
    held: u64,
};

pub const Event = union(enum) {
    /// A turn starts. Its prompt joined history, with this estimate.
    prompt: u64,
    /// The model replied.
    reply: Reply,
    /// A tool result arrived, with this estimate. A batch's results join history as one
    /// message, the engine's one segment, with the batch's last result.
    result: u64,
    /// The engine added messages to history at a step boundary.
    appended: Appended,
    /// The turn sends its next model call: before its first, after the last result of a batch, or
    /// at a hold with steers pending.
    boundary: Boundary,
    /// The provider refused the request as too large, or the reply stopped at the window.
    overflow,
    /// The summary call returned.
    summarized: Summary,
    /// The summary call failed after its retries, or the provider wrote no block.
    failed,
    /// The host cancelled the turn during the summary call.
    cancelled,
    /// The host asks for a manual compaction.
    compact,
    /// The turn ended at a hold, or failed or was cancelled outside a summary call.
    end,
    /// The host stored the oldest entry not yet stored.
    stored,
    /// Between turns the host switched models: true when the new model cannot read the block at
    /// history's head.
    switched: bool,
};

pub const Start = struct {
    /// The messages before the cut are summarized.
    cut: u32,
    mode: Mode,
    asking: Asking,
    /// Steers held until the commit.
    steers: u8,
};

pub const Commit = struct {
    /// Replace `history[0..cut]` with the summary, through `pack`.
    cut: u32,
    /// Then append the steers held.
    steers: u8,
    /// The summary is the provider's block.
    block: bool,
};

pub const Plan = union(enum) {
    /// Nothing to do.
    none,
    /// Append this many steers read at the boundary to history, then send the model call.
    call: u8,
    /// Store the intent, then send the summary call over the messages before the cut.
    compact: Start,
    /// The provider wrote no block. Ask for the local summary over the same cut.
    local,
    /// The summary arrived. Swap history, then go on: a turn sends its next call through a
    /// `boundary`, and a manual compaction leaves the session idle.
    commit: Commit,
    /// The automatic compaction's summary is no smaller than what it replaces (C19). History
    /// stays as it was, the steers held join it, and the turn sends its call through a
    /// `boundary`, which compacts nothing again before a reply.
    discard: u8,
    /// The turn fails, or the manual compaction does. History is as it was.
    fail,
    /// A turn runs, so a manual compaction is refused.
    busy,
};

/// One session. A session starts from `.{ .threshold = ... }`.
pub const State = struct {
    /// From `threshold`, or null when nothing compacts automatically.
    threshold: ?u64 = null,
    phase: Phase = .idle,
    /// The running compaction's mode.
    mode: Mode = .auto,
    /// The provider can compact, so a compaction asks it for a block first (C16, C17).
    provider: bool = false,
    /// How the running compaction asks.
    asking: Asking = .local,
    /// History starts with a summary.
    summary: bool = false,
    /// A compaction committed and no reply came since (C7).
    fresh: bool = false,
    /// The turn compacted after an overflow (C9).
    recovered: bool = false,
    /// The model cannot read the block at history's head (C18).
    foreign: bool = false,
    /// Tool calls of the last reply not yet answered.
    open: u8 = 0,
    /// Steers read at the boundary where the running compaction started (C11).
    held: u8 = 0,
    /// Automatic compactions in a row fewer than `rapid_rounds` replies apart (C8).
    rapid: u8 = 0,
    /// Replies since the last compaction, up to `rapid_rounds`.
    rounds: u8 = rapid_rounds,
    /// History messages, the summary included. A message is one of the engine's history
    /// segments, so `len` and every cut index its history directly.
    len: u32 = 0,
    /// Messages before the current round, which starts at its reply or the turn's prompt.
    anchor: u32 = 0,
    /// The running compaction's cut.
    cut: u32 = 0,
    /// Entries made, the stored ones first, and entries stored.
    made: u32 = 0,
    stored: u32 = 0,
    /// The estimate of the next request.
    estimate: u64 = 0,

    comptime {
        // One per session, with no pointer, so the same on every target.
        std.debug.assert(@sizeOf(State) == 56);
        std.debug.assert(@sizeOf(Asking) == 1);
    }
};

pub fn step(state: *State, event: Event) Plan {
    std.debug.assert(state.stored <= state.made);
    std.debug.assert(state.anchor <= state.len);
    if (state.phase == .compacting) std.debug.assert(state.cut <= state.len);
    switch (event) {
        .prompt => |tokens| {
            std.debug.assert(state.phase == .idle);
            begin(state, tokens);
            state.made += 1;
            return .none;
        },
        .reply => |r| {
            std.debug.assert(state.phase == .call);
            // A model call acts once every earlier entry is stored (J3).
            std.debug.assert(state.stored == state.made);
            replied(state, r);
            state.made += 1;
            return .none;
        },
        .result => |tokens| {
            std.debug.assert(state.phase == .tools);
            std.debug.assert(state.open > 0);
            state.open -= 1;
            if (state.open == 0) state.len += 1;
            state.estimate +|= tokens;
            state.made += 1;
            return .none;
        },
        .appended => |a| {
            // At a step boundary only: after a batch's last result, or at a hold.
            std.debug.assert(state.phase == .tools);
            std.debug.assert(state.open == 0);
            state.len += a.messages;
            state.estimate +|= a.tokens;
            return .none;
        },
        .boundary => |b| return boundary(state, b),
        .overflow => {
            std.debug.assert(state.phase == .call);
            // C9: one recovery per turn, and a second overflow fails it.
            if (state.recovered) return fail(state);
            if (!summarizable(state, state.anchor)) return fail(state);
            state.recovered = true;
            return start(state, .recovery, state.anchor, 0);
        },
        .summarized => |s| {
            if (state.phase != .compacting) return .none;
            // J3: the summary call goes out only once its intent and every entry before it are
            // stored, so a reply before then is not this compaction's.
            if (state.stored < state.made) return .none;
            // C19: a summary that does not shrink history never replaces it. An automatic
            // compaction goes on without it, and a recovery or manual one fails, as a failed
            // summary does (C4).
            if (!shrinks(state, s)) return if (state.mode == .auto) discard(state, s) else fail(state);
            return commit(state, s);
        },
        .failed => {
            if (state.phase != .compacting) return .none;
            // C16: a failed block falls back to the local summary over the same cut.
            if (state.asking == .provider) {
                state.asking = .local;
                return .local;
            }
            // C4: the swap never ran, so history keeps every message, and the turn fails.
            return fail(state);
        },
        .cancelled => {
            if (state.phase != .compacting) return .none;
            // C4: as a failure, and a cancel falls back to nothing.
            return fail(state);
        },
        .compact => {
            if (state.phase != .idle) return .busy;
            if (!summarizable(state, state.len)) return .none;
            // A manual compaction keeps nothing after the summary.
            return start(state, .manual, state.len, 0);
        },
        .end => {
            // The turn ended at a hold, or failed or was cancelled during a model call or a tool
            // batch. A summary call ends through `failed` or `cancelled` instead.
            if (state.phase != .tools) std.debug.assert(state.phase == .call);
            state.phase = .idle;
            state.open = 0;
            state.made += 1;
            return .none;
        },
        .stored => {
            std.debug.assert(state.stored < state.made);
            state.stored += 1;
            return .none;
        },
        .switched => |foreign| {
            std.debug.assert(state.phase == .idle);
            if (foreign) std.debug.assert(state.summary);
            state.foreign = foreign;
            return .none;
        },
    }
}

/// The check at the head of a round.
fn boundary(state: *State, b: Boundary) Plan {
    if (state.phase != .tools) return .none;
    // C1: a compaction due during a batch waits for the batch's last result, so it never starts
    // inside a tool batch.
    if (state.open != 0) return .none;
    switch (b.logged) {
        .none => {},
        .call => return call(state, b),
        .compact => {
            std.debug.assert(summarizable(state, state.anchor));
            const mode: Mode = if (state.foreign) .switch_model else .auto;
            return start(state, mode, state.anchor, b.steers);
        },
    }
    // C18: a block the model cannot read is summarized before any model call, whatever the
    // estimate.
    if (state.foreign) return start(state, .switch_model, state.anchor, b.steers);
    // C10: due at or above the threshold, counting the steers this request carries.
    const due = if (state.threshold) |t| state.estimate +| b.tokens >= t else false;
    // C3: the cut keeps the current round: its reply and every result of it, or the turn's
    // prompt before the turn's first reply.
    if (due and allowed(state) and summarizable(state, state.anchor)) return start(state, .auto, state.anchor, b.steers);
    return call(state, b);
}

/// The model call goes out, and the steers read at the boundary go with it.
fn call(state: *State, b: Boundary) Plan {
    std.debug.assert(state.phase == .tools);
    std.debug.assert(state.open == 0);
    state.len += b.steers;
    state.estimate +|= b.tokens;
    state.made += b.steers;
    state.phase = .call;
    return .{ .call = b.steers };
}

/// Whether an automatic compaction may start: not too soon after the last one.
fn allowed(state: *const State) bool {
    // C7: not again before the next reply, whatever the estimate after a compaction.
    if (state.fresh) return false;
    // C8: two rapid compactions hold the next one back until `rapid_rounds` replies pass.
    if (state.rapid >= rapid_limit and state.rounds < rapid_rounds) return false;
    return true;
}

/// C1: something besides an earlier summary the model can read lies before the cut.
fn summarizable(state: *const State, cut: u32) bool {
    return cut > @intFromBool(state.summary and !state.foreign);
}

fn start(state: *State, mode: Mode, cut: u32, steers: u8) Plan {
    std.debug.assert(state.open == 0);
    std.debug.assert(cut <= state.len);
    // C4: history stays as it is until the commit. The intent is the summary step's.
    state.phase = .compacting;
    state.mode = mode;
    state.cut = cut;
    state.held = steers;
    // C17: the provider refused the request a block would summarize, so a recovery asks locally.
    state.asking = if (state.provider and mode != .recovery) .provider else .local;
    state.made += 1;
    return .{ .compact = .{ .cut = cut, .mode = mode, .asking = state.asking, .steers = steers } };
}

/// C19: whether a summary may replace history. A local summary must be smaller than the messages
/// it replaces. A provider's block is opaque, so its bytes say nothing of its tokens, and a
/// switch must replace the block the model cannot read whatever the summary's size (C18).
pub fn shrinks(state: *const State, s: Summary) bool {
    std.debug.assert(state.phase == .compacting);
    if (state.asking == .provider or state.mode == .switch_model) return true;
    return s.summary < s.replaced;
}

fn discard(state: *State, s: Summary) Plan {
    std.debug.assert(state.mode == .auto);
    std.debug.assert(state.phase == .compacting);
    const steers = state.held;
    // C4: history keeps every message, and C11: the steers held follow them.
    state.len += steers;
    state.estimate +|= s.held;
    // One stored entry, as a commit is, which carries the steers held.
    state.made += 1;
    state.held = 0;
    // C7: no automatic compaction before the next reply.
    state.fresh = true;
    state.phase = .tools;
    return .{ .discard = steers };
}

fn commit(state: *State, s: Summary) Plan {
    const steers = state.held;
    swap(state, steers, s.tokens);
    state.phase = if (state.mode == .manual) .idle else .tools;
    state.made += 1;
    return .{
        .commit = .{ .cut = state.cut, .steers = steers, .block = state.asking == .provider },
    };
}

/// The swap and the counters after it.
fn swap(state: *State, steers: u8, tokens: u64) void {
    std.debug.assert(state.phase == .compacting);
    std.debug.assert(state.cut <= state.len);
    // C2, C11: the summary, every message from the cut on, then the steers held.
    state.len = 1 + (state.len - state.cut) + steers;
    state.anchor = 1;
    state.summary = true;
    state.estimate = tokens;
    state.held = 0;
    // C18: the summary belongs to the model that sends the next call.
    state.foreign = false;
    // C7: no automatic compaction before the next reply.
    state.fresh = true;
    // C8: a manual or switch compaction resets the count, and a recovery counts one. The count
    // stops at the limit, since a resumed turn repeats its log's compactions whatever the cap.
    state.rapid = switch (state.mode) {
        .auto => if (state.rounds < rapid_rounds) @min(state.rapid + 1, rapid_limit) else 1,
        .recovery => 1,
        .manual, .switch_model => 0,
    };
    state.rounds = 0;
}

fn fail(state: *State) Plan {
    // The turn's end, or the manual compaction's, is stored as its finished record.
    state.phase = .idle;
    state.held = 0;
    state.made += 1;
    return .fail;
}

fn begin(state: *State, tokens: u64) void {
    state.len += 1;
    state.anchor = state.len - 1;
    state.estimate +|= tokens;
    state.open = 0;
    state.recovered = false;
    state.phase = .tools;
}

/// A reply re-arms automatic compaction (`advance_boundary`).
fn replied(state: *State, r: Reply) void {
    // A reply with calls always joins history, since its calls are in it.
    if (!r.message) std.debug.assert(r.calls == 0);
    state.anchor = state.len;
    state.len += @intFromBool(r.message);
    state.open = r.calls;
    state.estimate = r.tokens;
    state.fresh = false;
    state.rounds = @min(state.rounds + 1, rapid_rounds);
    state.phase = .tools;
}

/// History after a commit, in place: the summary, then every message from the cut on, in order
/// (C2). The engine then appends the steers the commit names.
pub fn pack(comptime T: type, history: []T, cut: u32, summary: T) []T {
    std.debug.assert(cut >= 1);
    std.debug.assert(cut <= history.len);
    const kept = history[cut..];
    @memmove(history[1..][0..kept.len], kept);
    history[0] = summary;
    return history[0 .. 1 + kept.len];
}
