//! The engine: composes the pure cores behind three entry points, `command`, `complete`, and
//! `poll`, and reaches the outside only through a `Sink` that receives operations and events.
//! It does no I/O and reads no clock, so the same code runs in `zeptos`, in the C library, and in
//! the wasm module (spec, "The boundary is six functions").
//!
//! Scope: one root session, one run at a time with a queue behind it, the Anthropic Messages
//! protocol with
//! the `claude` harness (Claude Code 2.1.337's prompt and direct tools, captured by
//! `zig build capture`) or the `plain` writer, and a full tool loop: `core.turn` decides when to
//! call the model, `core.tools` decides which tool calls start, and `reply.zig` assembles each
//! reply and its results.
//!
//! The `codex` harness speaks OpenAI Responses (`core.protocol.openai_responses`) with the
//! prompt and tools of Codex CLI 0.174.0 and openai/codex at rust-v0.174.0 (`core.harness.codex`):
//! the request goes to `/responses`, a reply's output items go back into history as the API sent
//! them, and each call's result goes back as a `function_call_output` item. A failed attempt is
//! classified by the Responses rules (`retry.Cause.responses_http`, `responses_event`) and
//! reported with Codex CLI's texts and retry classes.
//!
//! The codex lane:
//! - Retries keep the Claude lane's budget and waits, so both lanes share one retry policy.
//! - Notices are refused, since the harness has no background tasks to report.
//! - The turn metadata counts the turns this engine began, so a host that keeps one engine across
//!   runs numbers them on.
//! - A steered prompt is one user message.
//!
//! Each model call runs `core.retry`: a failed attempt is classified from what the host reports
//! (the HTTP status, its retry headers and body, a transport failure, a stream error event, or a
//! body that ends before `message_stop`), and the plan emits `model.attempt.retrying` and a
//! `wait` operation, sends the same request again, or fails the run with the retry core's text.
//! The turn sees one failure when the call gives up.
//!
//! The retry:
//! - `model_call_index` counts from 0, as in the engine's text events.
//! - An error body is kept up to 4 KiB, so a longer one is cut in the error text.
//! - A transport failure's text is the host's, such as `HttpChunkTruncated` from `zeptos`'s
//!   `std.http`.
//!
//! A retried request carries no `x-stainless-retry-count`, jxom's decision in
//! `specs/003-retry/README.md`.
//!
//! Prompts go through `core.queue`: a send while a request runs waits as `queued` and starts when
//! the requests before it end, a resend of a known id queues nothing, `steer` moves a queued
//! prompt into the running turn, and `cancel` takes one out of the queue. Before each model call
//! after the first, the turn writes its pending steers as user messages, and at a hold they send
//! another call. The goldens `claude-tui-steer` and
//! `claude-tui-queued` record the message shape.
//!
//! The queue:
//! - A request that starts at once emits neither `queued` nor `running`, so a single run's events
//!   are what they were before the queue.
//! - `queued`, `running`, and `result` go in the agent event envelope with their fields as the
//!   payload.
//! - A steer's `input.accepted` has no `turn_id` or `item_id`, as a prompt's has none here.
//! - The engine keeps a prompt while its request waits or runs, and compares a resend's prompt
//!   by its FNV-1a digest. It keeps the newest `request_window` ended requests, each as id and
//!   digest, and forgets older ones (Q9). With `journal` set, a request that waits is a record,
//!   so a resume queues it again (J16). The `result` of a request that ended outside a turn goes
//!   out once its record is durable (J7).
//!
//! With `journal` set, every model call and tool call runs a `core.journal` step, the durable
//! step rule. The engine sends each record with its payload as a `store` operation, and the host
//! answers each once it is durable, in order. A model call's input digest covers the
//! conversation, the history segments without cache markers. A tool call's covers the call as
//! dispatched, `{"id","name","input"}`. A model intent carries the history segments the turn
//! added since the last record (the prompt, tool results, notices, and steers), a model result
//! the reply, a tool result its status and text, and the finished record the segments added
//! after the last step. A `resume` command hands the stored records back at session start.
//! Finished turns rebuild history from those payloads, and an unfinished one starts again from
//! its first step under the folded core: a stored outcome replays without acting, a tool call a
//! crash cut off ends with the crash text, and a record made for other input fails the turn.
//! Without `journal` nothing of this runs.
//!
//! The journal:
//! - The calls of a batch begin their steps at once, in call order, so their intents go out
//!   together and a host stores them with one sync, and each call runs once its own intent is
//!   stored. Steps are numbered, and each record names its offset in its batch. A resume that
//!   batches the calls otherwise, as without `parallel_tools` after a run with it, refuses the
//!   turn. A log whose read-only calls each ran alone, as before they shared a batch, keeps its
//!   own batches (`keepBatches`).
//! - A completed model step replays only for the same conversation. A model step with no reply
//!   is sent again with its stored history, never a regenerated prompt.
//! - Replay emits `assistant.message` for a stored reply and no deltas, tool events, or hold, and
//!   a resumed turn emits `running`. A tool call a crash cut off emits `tool.result` with status
//!   `failed` and the crash text.
//! - A refused turn ends journaling for the session: every later run fails, since a record
//!   appended after a turn with no finished record would corrupt the log.
//! - A store that fails stops the engine as a crash does, and the open request does not end, so
//!   the session resumed from the store ends it once, never twice.
//! - A queued request has its own record, as does a request that waits on a hand or prompt hook
//!   before its first intent. A steer or withdrawal supersedes that record before `result`.
//!   A steer at admission has no earlier record. Its result waits for the steer itself.
//! - A pending request binds the application's resource id. The first intent binds the resolved
//!   hand, workspace and host tools too. A mismatch leaves the interrupted turn open.
//! - A cancelled or failed turn stores the outcome it has and a finished record, so a resume never
//!   runs it again.
//!
//! Every turn runs `core.compaction` (`specs/005-compaction`, C1 to C4, C7 to C11, and C15 to
//! C19). At the head of each round, before the turn's first call and after a tool round or a hold
//! that goes on, the core compares the token estimate with the threshold: the host's
//! `context_window_tokens` and `auto_compact_token_limit`, or the harness's window for a known
//! Claude model, less 33,000 tokens. When it is due, a summary call goes out first and does not
//! count toward the step limit. For a known Claude model it asks the API (`compaction: {"type":
//! "summarize"}`), and otherwise, or after a refusal, the history before the cut followed by
//! `compact.md`. The commit swaps the summarized segments for one summary message, keeps the
//! current round verbatim after it, and then the round's call goes out. The events are
//! `model.compaction.started`, `completed`, and `failed`. A failed or cancelled summary fails the
//! turn with history as it was. The goldens `claude-*-compact*` record the requests.
//! With `journal` set the summary call is a step of kind `compact`, whose input digest covers the
//! segments before the cut and the cut. Its result holds the cut, the usage, and the summary's
//! history message, so a resume applies the commit from one record (J5) and a resumed turn
//! replays a stored summary or asks again for one with no result.
//!
//! Compaction:
//! - A steer read at the boundary that compacts follows the kept round (C11), so no steer is lost.
//! - Every summary attempt's usage counts toward the run's usage and is sent on `completed`.
//!   Events carry no durations.
//! - The estimate after a summary counts the new history and the last request's other bytes. A
//!   reply replaces it before the next check.
//! - A summary that the API later refuses leaves an earlier `compaction` block in history, and
//!   the kept round keeps its thinking blocks.
//! - A resumed session estimates its next request from the last stored reply's tokens and the
//!   segments after it, or after a summary from the restored history alone, where a live session
//!   also counts the last request's other bytes.
//! - A manual compaction while a request runs or waits returns `Busy`. It runs between requests
//! under the host's `request_id`, emits no
//!   run events, and a request sent meanwhile waits behind it. With nothing besides an earlier
//!   summary in history it returns `NoRun` and starts nothing.
//! - The codex harness asks the API for its `compaction` item, and the generic harness asks for
//!   compaction notes (`src/summary.zig`). The codex rules are in `core.harness.codex`.
//! - A failed block falls back to the local summary over the same cut (C16): the claude
//!   harness's `compact.md` and the codex harness's `compact-prompt.md`.
//! - A request refused for its size, an HTTP 413 or a 400 whose body names the context limit as
//!   `contextOverflow` reads it, or a Responses `context_length_exceeded` event, compacts
//!   the turn by the local summary and is sent again, once per turn (C9, C17). A second refusal
//!   fails the turn with the refusal's text. With `journal` set the refused model step stores
//!   the result `2`, which a resume replays as the same refusal.
//! - Codex item ids count every history segment ever made, so ids stay unique after a summary
//!   shortens history.
//!
//! `switch` names the model the next run starts on, while a request runs or between requests.
//! The running request keeps its model to its end, so one turn never mixes models. A switch:
//! - The session keeps its history, journal, and queue, and only later requests change.
//! - History stays as the earlier models wrote it: thinking blocks keep their signatures, and a
//!   codex prompt keeps the runtime identity of the model it was sent to. The claude harness
//!   follows the next prompt with its environment message, which names the new model
//!   (`claude.Prompt.switched`). The codex harness writes no `configuration_update` for it.
//! - The journal records no model, so a resumed session runs the model its host names in
//!   `settings`.
//!
//! A `switch` that names another `harness` changes harness and model between requests, and
//! returns `Busy` otherwise. History holds the old harness's wire shape, which the new one's
//! model cannot read:
//! - History becomes one user message in the new shape: the context a session's first prompt
//!   carries, then a text transcript of the prompts, replies, tool calls and results, and
//!   readable summaries (`transcript.zig`). Reasoning, images, and the old harness's context drop.
//! - The transcript leads history as a summary does, so a later compaction summarizes it.
//! - With `journal` set a checkpoint stores the new history in one record and names the harness,
//!   and a `resume` whose `settings` name another harness returns `Conflict`. A crash before the
//!   checkpoint is stored leaves the old history, which the old harness resumes. Without a
//!   checkpoint, `grok` refuses the messages of a Chat Completions or Messages session the same way.
//! - Agents, structured output, and Code Mode switch only to a harness that serves them.
const std = @import("std");
const core = @import("core");
const json = core.json;
const events = core.events;
const turn = core.turn;
const tools = core.tools;
const messages = core.protocol.anthropic_messages;
const claude = core.harness.claude;
const codex = core.harness.codex;
const grok = core.harness.grok;
const responses = core.protocol.openai_responses;
const generic = core.harness.generic;
const gemini = core.harness.gemini;
const chat = core.protocol.openai_chat;
const interactions = core.protocol.gemini_interactions;
const retry = core.retry;
const queue = core.queue;
const cells_mod = @import("cells");
const journal = core.journal;
const compaction = core.compaction;
const hooks = core.hooks;
const attachments = core.attachments;
const reply_mod = @import("reply.zig");
const summary_mod = @import("summary.zig");
const transcript = @import("transcript.zig");
const json_schema = @import("schema.zig");
/// The protocol families this build links (`-Dfamilies` in `build.zig`): `anthropic` serves the
/// claude and plain harnesses over Messages, `openai` the codex harness over Responses, `chat` the
/// generic harness over Chat Completions, and `gemini` the gemini harness over Interactions.
const families = @import("families");
/// `Engine.trace_dir`.
const trace_to: ?[]const u8 = if (@hasDecl(families, "trace_dir")) families.trace_dir else null;
const tracing = trace_to != null;
/// Whether this build links more than one protocol family, so a switch can cross them. The grok
/// harness, whose history codex cannot send (`sharesHistory`), needs two.
const many_families = @as(u8, @intFromBool(families.anthropic)) + @intFromBool(families.openai) +
    @intFromBool(families.chat) + @intFromBool(families.gemini) > 1;

/// Every operation the engine asks a host to perform. Values are part of the ABI and never
/// change meaning. Later milestones add store, file, shell, and cell operations.
pub const OpKind = enum(u16) {
    /// Payload: an HTTP/1.1 style head (`POST /v1/messages`, header lines, a blank line) then
    /// the body. The host adds the base URL and credentials, so the engine never holds a token.
    /// Completion status: the HTTP status. For a status outside 200 to 299 the payload holds the
    /// response's `x-should-retry`, `retry-after-ms`, and `retry-after` headers that are present,
    /// the first of each name, as `name: value` lines. Status 0 is a transport failure that a
    /// retry may fix, such as a refused connection, 1 one it cannot, such as a malformed head,
    /// 2 a deadline the host's connect or head wait missed, and 3 a request that never left the
    /// machine, which has no network. Their payload is the failure's text.
    fetch = 1,
    /// Read up to `limit` bytes of the body of fetch `stream`. Completion status 0 with the
    /// bytes, where zero bytes means the body ended. Status 1 is a transport failure, and 2 a
    /// read that timed out (a stalled stream). Their payload is the failure's text.
    read = 2,
    /// Release fetch `stream`. The host need not answer it, and an answer is dropped.
    close = 3,
    /// Run a tool call. Payload: `{"id":...,"name":...,"input":{...}}`. Completion status 0
    /// with the result text, or 1 with an error text the model sees as `is_error`.
    tool = 4,
    /// Ask whether a tool call may run. Same payload as `tool`. Completion status 0 allows it,
    /// 1 denies it, with the reason the model sees as the payload.
    permit = 5,
    /// Stop tool call, hold, or wait `stream`, whose answer the engine no longer waits for. The
    /// host need not answer it, and an answer is dropped.
    cancel = 6,
    /// Hold the turn: the reply had no tool calls and the turn would end. Payload: empty.
    /// Completion status 0 means the host has nothing to report, and the turn completes. The
    /// answer bytes are ignored. On cancel the engine sends `cancel` with this operation as
    /// `stream`.
    hold = 7,
    /// Wait before a model call's next attempt. Payload: the delay in milliseconds, as decimal
    /// digits. The host answers with status 0 when its timer fires, and the answer bytes are
    /// ignored. On cancel the engine sends `cancel` with this operation as `stream`.
    wait = 8,
    /// Append one journal record to the session's store. Payload: the record, 16 bytes (input
    /// digest u64, step u32, type u8, kind u8, the step's offset in its batch u16, little
    /// endian), then its payload. The host stores records in the order the engine sends them
    /// and answers each with status 0 once it is durable, in that order. Any other status means
    /// the store failed, with its text as the payload. Only a session with `journal` set sends it.
    /// For a nested result, `stream` names the tool operation to acknowledge after the append.
    store = 9,
    /// Run or resume a Code Mode cell, for an `exec` call. Payload: `{"id":...,"source":...}`
    /// starts the cell with the call's JavaScript, and `{"id":...,"call":N,"value":...,
    /// "failed":B}` settles its nested call N with a JSON value, as a rejection whose message is
    /// the value when `failed`. One cell operation per cell is in flight at a time. Completion
    /// status 0 means the cell waits on nested calls, 1 that it finished, and 2 that it failed,
    /// each with the cell's report: `{"calls":[{"id":N,"tool":...,"input":"<JSON text>"}],
    /// "output":[{"text":...}]}`, or `{"error":...}` for a failure, plus `"wall"`, its run time
    /// in seconds with one decimal, once it ended. On cancel the engine sends `cancel` with this
    /// operation as `stream`, and the host drops the cell. A nested call goes out as a `tool`
    /// operation with flag `nested_flag`, answered as any `tool` operation, with the direct
    /// catalog's text.
    cell = 10,
    /// Run the host's hooks for one event, in the order the host keeps them. Payload: Claude
    /// Code's hook input without the host's facts, `{"hook_event_name":...}` and the event's
    /// fields (`core.hooks`). Completion status 0 with a JSON array of Claude Code hook outputs,
    /// one per hook that matched, which the engine merges. Any other status means the hooks
    /// failed, and they add nothing. Flag `nested_flag` marks a Code Mode cell's nested call. On
    /// cancel the engine sends `cancel` with this operation as `stream`. Only a session whose
    /// `settings` or last `hooks` command names an event sends it. A `hooks` command replaces the
    /// events at once, also during a turn.
    hook = 11,
    /// Attach the named hand for this turn. Payload: its UTF-8 id. Status 0 returns the working
    /// directory, 2 the same for a hand that runs cells. Any other status fails the turn.
    select_hand = 12,
};

/// The flag of a `tool` operation for a Code Mode cell's nested call.
pub const nested_flag: u16 = 1;

/// The flag of a `tool` operation for an `exec` or `wait` call that runs on the session's hand,
/// with `hand_cells` set. The host sends it to the hand as an `Execute` or `Wait`
/// request and answers with the call's result: a JSON string or a JSON array of content items,
/// status 0 for a result the cell loop marks ok and 1 otherwise. An answer that is not JSON is
/// taken as text.
pub const cell_flag: u16 = 2;

/// The host's clock in a `wait` answer, milliseconds as decimal digits, or 0.
const clock = cells_mod.clock;
const nestedTool = cells_mod.nestedTool;
/// The nested tool a command the sandbox cannot run goes out as (`src/workspace/delegate.zig`).
const delegated_name = "sh.command";

/// The fixed header in front of every operation. `node` and `hand` are present from the
/// start so the agent tree and remote hands change no layout (plan, milestone 1).
pub const OpHeader = extern struct {
    /// Unique per engine, never reused. The host passes it back to `complete`.
    id: u64,
    /// The agent tree node that asked. 0 is the root.
    node: u64,
    /// For `read` and `close`: the fetch whose body this is. For `cancel`: the tool, hold, or
    /// wait operation.
    stream: u64,
    /// The hand that should run the operation. 0 is the local host.
    hand: u32,
    kind: OpKind,
    flags: u16,
    /// Payload bytes after the header.
    len: u32,
    /// For `read`: the most bytes the engine accepts.
    limit: u32,

    comptime {
        // The ABI golden: the same layout on 64-bit native and on wasm32.
        std.debug.assert(@sizeOf(OpHeader) == 40);
        std.debug.assert(@alignOf(OpHeader) == 8);
        std.debug.assert(@offsetOf(OpHeader, "hand") == 24);
        std.debug.assert(@offsetOf(OpHeader, "kind") == 28);
        std.debug.assert(@offsetOf(OpHeader, "len") == 32);
        std.debug.assert(@offsetOf(OpHeader, "limit") == 36);
    }
};

/// Where the engine sends work and events. Both calls must return without calling back into
/// the engine: a host queues the operation and completes it later.
///
/// A payload lives only during the call, except two. A `fetch`'s is the request buffer, which no
/// engine call rewrites or frees before it emits the `close` of that stream (the fetch's id). A
/// `store` of a checkpoint record (byte 12 of the record) stays until the engine reads that
/// store's completion, or until `deinit`. A host may borrow either between engine calls until
/// then (`Queue.Pending` in `src/host/drive.zig`). The engine reuses every other payload's buffer
/// before the host performs it.
pub const Sink = struct {
    ctx: ?*anyopaque,
    op: *const fn (ctx: ?*anyopaque, header: *const OpHeader, payload: []const u8) void,
    emit: *const fn (ctx: ?*anyopaque, event: []const u8) void,
    /// The events the host has hooks for now, one bit for each of `core.hooks.Event`. The engine asks
    /// at each command, answer and poll, so a change on any thread counts from the next one. Null
    /// for a host that names them in `settings` or a `hooks` command.
    hooks: ?*const fn (ctx: ?*anyopaque) u8 = null,
};

/// The model of a session whose host names none.
pub const default_model = "claude-opus-5-5";
const default_effort = "medium";

/// Every buffer the engine owns is sized from these. Defaults are measured in milestone 1
/// (`bench/budgets.zon`). Reaching a limit fails the run with a typed reason.
pub const Limits = extern struct {
    /// The SSE event the engine has room for at open. Anthropic events are a few hundred bytes, but
    /// a Responses server repeats a whole message or call in one event, so the buffer grows for a
    /// larger one, up to twice `reply_bytes` more.
    event_bytes: u32 = 64 << 10,
    /// The most bytes asked for per `read`.
    read_bytes: u32 = 16 << 10,
    /// JSON scratch for one SSE event's decoded strings. It grows with the event.
    scratch_bytes: u32 = 64 << 10,
    /// The largest reply content, escaped. Claude's 32,768 output tokens fit with room to spare.
    reply_bytes: u32 = 1 << 20,
    /// The largest request body. Bounds history.
    request_bytes: u32 = 32 << 20,
    /// The most tool calls in one reply.
    tool_calls: u32 = 64,
    /// The most result bytes, escaped, across one reply's tool calls. Bash output is capped at
    /// 30,000 characters per call, so 64 calls fit.
    result_bytes: u32 = 8 << 20,
    /// The most requests waiting behind the running one, from 1 to 64. A send past it is
    /// refused with `QueueFull` (`specs/004-queue` Q7, jxom's default of 16).
    queue: u32 = queue.default_limit,
    /// The most model calls in one turn, from 1. The call past it fails the turn with
    /// `run.failed` whose `error.code` is `model_calls` (`specs/001-turn` L4).
    model_calls: u32 = turn.default_calls,
};

pub const Error = error{
    OutOfMemory,
    InvalidCommand,
    Busy,
    NoRun,
    UnknownOperation,
    /// `limits.queue` requests already wait, or the running turn holds 64 unread steers.
    QueueFull,
    /// The request of a `steer` or `cancel` neither waits nor runs.
    NotQueued,
    /// No running turn takes steers, so the request stays queued.
    NotRunning,
    /// A `send` names a request the session has, with another prompt, or a `resume` holds a
    /// checkpoint of another harness than `settings` named.
    Conflict,
    /// The records of a `resume` are not a journal the engine could have written.
    Corrupt,
    /// The records of a `resume` need more than the engine's limits allow: a batch of more
    /// calls than `limits.tool_calls`, more waiting requests than `limits.queue`, or more bytes
    /// after the last checkpoint than `max_resume_bytes`. A host may resume them with higher
    /// limits.
    LimitExceeded,
    /// The records of a `resume` hold a checkpoint of a later format version.
    Unsupported,
};

/// `queued`: the queue core started a request, which begins on the next `poll`. `journaling`: a
/// model call waits for its records to be stored, or replays a stored reply on the next `poll`.
/// `closing`: the run ended and waits for its finished record to be stored.
/// `hooking`: the run waits for a SessionStart, UserPromptSubmit, or Stop hook operation.
const Phase = enum {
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

/// A stored outcome the engine takes up on the next `poll`, so a turn that replays many steps
/// does not nest a call per step.
const Deferred = union(enum) {
    /// Drain a resumed cell's already recorded answers before the next model request.
    resume_fetch,
    /// Replay the model reply stored at this index of the resumed log.
    model: u32,
    /// Replay the result of tool call `index`, stored at `at`.
    tool: struct { index: u16, at: u32 },
    /// Tool call `index` was cut off by a crash.
    interrupted: u16,
    /// Replay the summary stored at this index of the resumed log.
    compact: u32,
};

/// The result text of a tool call a crash cut off, which tells the model not to repeat it.
pub const crash_text = "The host crashed while this tool call ran, so its outcome is unknown. " ++
    "Check what it did before you run it again.";

/// The most nested calls of a turn's cells the journal holds at once. A nested call past it
/// waits for one to end, so a cell that runs more at once runs them in turns.
const max_nests = 32;

/// A journaled nested call's tool operation: its id, and its payload until it runs.
const NestOp = struct { op: u64 = 0, payload: []u8 = &.{} };

/// A nested reply waits for the store that commits it. A slot can already serve another call.
const Receipt = struct { store: u64, op: u64, result: []u8 };

/// A nested call waiting for a nest slot: its operation, its cell's id and step, its payload, the
/// snapshot of the cell's wait that its intent carries, base64, or empty, the cell's output
/// no observer read before the snapshot, or empty, and the replay that stands in when the
/// snapshot does not thaw: the answers since the last intent and the cell's start the first
/// time, or empty. The slices are owned.
const HeldNest = struct {
    op: u64,
    cell: u32,
    step: u32,
    payload: []u8,
    snapshot: []u8 = &.{},
    output: []u8 = &.{},
    answers: []u8 = &.{},
    start: []u8 = &.{},

    fn freeReplay(held: HeldNest, gpa: std.mem.Allocator) void {
        gpa.free(held.snapshot);
        gpa.free(held.output);
        gpa.free(held.answers);
        gpa.free(held.start);
    }
};

/// A cell a crash cut off, which the restart thaws once its first step past the stored ones
/// begins (J10): its id, the step that started it, and the record of its latest nested intent
/// that carries a snapshot or a replay.
const Thaw = struct { cell: u32, step: u32, at: u32 };

/// A thawed cell's nested call whose intent the log holds: its operation, which the log answers
/// at the next poll, and the record of its intent (J4, J10).
const NestReplay = struct { op: u64, at: u32 };

/// The most bytes of each nested call's result that the text of a cell a crash cut off repeats.
const lost_result_bytes = 2000;

/// The hook state of one tool call of the reply: which hook operation its `op` is, whether it
/// needs a permit, the PreToolUse replacement input and the result held for PostToolUse, owned,
/// and the hook texts it adds to the round's system message, escaped.
const CallHook = struct {
    asking: enum { none, pre, post } = .none,
    permit: bool = false,
    input: ?[]u8 = null,
    result: ?[]u8 = null,
    ok: bool = false,
    /// The held result is a JSON value, a cell's, not text.
    raw: bool = false,
    /// The held result sends `tool.result`, as a result a replayed step takes does not.
    emit: bool = true,
    /// The resumed log answers for the hooks and the permit, on the next `poll`.
    logged: ?Verdict = null,
    /// The denied call's result, owned, until a record holds it.
    denied: ?[]u8 = null,
    parts: std.ArrayList(u8) = .empty,

    fn reset(self: *CallHook, gpa: std.mem.Allocator) void {
        if (self.input) |b| gpa.free(b);
        if (self.result) |b| gpa.free(b);
        if (self.denied) |b| gpa.free(b);
        self.parts.deinit(gpa);
        self.* = .{};
    }
};

/// What a resumed turn's log says of a tool call that would meet its hooks or its permit again:
/// it began, with its intent at this index, or it was denied, as the later call's intent at this
/// index says.
const Verdict = union(enum) { ran: u32, denied: u32 };

/// The result text of a denied call whose denial came without a reason, or of one a journal from
/// before intents held denials names.
const denied_text = "The user denied this tool call.";

/// A Code Mode cell's nested call under hooks: the tool operation the cell waits on, the hook
/// operation in flight for it, and the call, `{"id","name","input"}`, owned, until it ends.
const NestHook = struct {
    op: u64,
    slot: u8,
    hook: u64 = 0,
    stage: enum { pre, permit, running, post } = .pre,
    /// The log answers it, so its events went out before the restart.
    logged: bool = false,
    payload: []u8,
    result: []u8 = &.{},
};

/// A nested call's tool operation payload, as the hook paths read it.
const Nested = struct {
    id: json.String,
    name: json.String,
    operation_id: ?json.String = null,
    original: ?json.String = null,
    input: json.Raw = .{},
};

/// The first text item of stored `exec` or `wait` result `text`, JSON as the cell loop wrote it,
/// still escaped, or null. It is the status, since a cell's output follows it.
fn statusText(text: []const u8) ?[]const u8 {
    // An item writes its type before its text, so the first text field is the status's.
    const field = "\"text\":\"";
    if (std.mem.startsWith(u8, text, "\"")) return text[1..];
    if (!std.mem.startsWith(u8, text, "[")) return null;
    const at = std.mem.indexOf(u8, text, field) orelse return null;
    std.debug.assert(at + field.len <= text.len);
    return text[at + field.len ..];
}

/// Whether stored `exec` or `wait` result `text` leaves its cell running: its status is the
/// running one, or the result is a second observer's refusal. Text the cell printed follows the
/// status, so it never matches.
fn leavesCellRunning(text: []const u8) bool {
    const first = statusText(text) orelse return false;
    std.debug.assert(first.len < text.len);
    if (std.mem.startsWith(u8, first, "Script running with cell ID ")) return true;
    // A refusal is a JSON string whose body is the one line the cell loop wrote.
    const marker = "Output:\\n";
    if (!std.mem.startsWith(u8, text, "\"Script failed\\n")) return false;
    const at = std.mem.indexOf(u8, text, marker) orelse return false;
    const body = text[at + marker.len ..];
    std.debug.assert(body.len < text.len);
    return std.mem.startsWith(u8, body, "exec cell ") and
        std.mem.endsWith(u8, body, " already has an active observer\"") and
        std.mem.indexOf(u8, body, "\\n") == null;
}

/// The optional fields a nested call's intent payload carries after the cell's id and the call,
/// in order (J10). An intent that carries a replay holds all four, each possibly empty.
const IntentField = enum(u32) { snapshot = 2, output = 3, answers = 4, start = 5 };

/// Field `which` of a nested call's intent payload, or null when the intent holds none.
fn intentField(payload: []const u8, which: IntentField) ?[]const u8 {
    var r: reply_mod.Reader = .{ .bytes = payload };
    for (0..@backingInt(which)) |_| _ = r.field() catch return null;
    if (r.at == r.bytes.len) return null;
    return r.field() catch null;
}

/// Checks the optional fields of a nested intent read back from the store, after its cell's id
/// and its call (J10): a snapshot, base64, which a thaw sends inside a JSON string, then the
/// cell's unread output, a report's `output` array. An intent that carries a replay holds four
/// fields, adding the cell's answers, an array, and its start, an object, any of them empty.
/// Without a replay, each field present holds bytes.
fn checkIntentFields(r: *reply_mod.Reader) error{Corrupt}!void {
    var fields: [4][]const u8 = @splat("");
    var count: u32 = 0;
    while (r.at != r.bytes.len) : (count += 1) {
        if (count == fields.len) return error.Corrupt;
        fields[count] = try r.field();
    }
    std.debug.assert(r.at == r.bytes.len);
    if (count == 3) return error.Corrupt;
    const ends = [_][2]u8{ .{ 0, 0 }, .{ '[', ']' }, .{ '[', ']' }, .{ '{', '}' } };
    for (fields[0..count], ends[0..count], 0..) |field, end, i| {
        if (field.len == 0) {
            if (count == fields.len) continue;
            return error.Corrupt;
        }
        if (i == 0) {
            for (field) |c| if (!std.ascii.isAlphanumeric(c) and
                c != '+' and c != '/' and c != '=') return error.Corrupt;
            continue;
        }
        if (field.len < 2 or field[0] != end[0] or field[field.len - 1] != end[1])
            return error.Corrupt;
    }
}

/// The highest id of a cell that `text`, a tool result or a history segment, says runs on, or 0.
/// A tool can print the marker with any number, so one past `u31` counts as none and ids after it
/// never overflow.
fn topCell(text: []const u8) u32 {
    const marker = "Script running with cell ID ";
    var top: u32 = 0;
    var rest = text;
    while (std.mem.indexOf(u8, rest, marker)) |at| {
        rest = rest[at + marker.len ..];
        const end = std.mem.indexOfNone(u8, rest, "0123456789") orelse rest.len;
        top = @max(top, std.fmt.parseInt(u31, rest[0..end], 10) catch 0);
    }
    return top;
}

/// The cell id a nested call's intent payload names in its first field.
fn nestCell(payload: []const u8) ?u32 {
    var r: reply_mod.Reader = .{ .bytes = payload };
    const id = r.field() catch return null;
    return std.fmt.parseInt(u32, id, 10) catch null;
}

/// A `store` outside a turn: its operation id, and the request whose end waits for it.
/// A request record the store has not acknowledged. `ends` reports that request's `result`, and
/// `run` the ending run's end, once it is durable.
const RequestStore = struct { id: u64, ends: ?queue.Id, run: bool = false };
/// A checkpoint record a host may borrow until its store answers (`Sink`).
const Checkpoint = struct { id: u64, bytes: std.ArrayList(u8) };

/// A request the session was sent, at the index of its `queue.Id`. The engine numbers requests
/// and keeps the newest `request_window` that ended, so a resend of one is known (Q9).
const Request = struct {
    /// The host's id, owned.
    id: []u8,
    /// The resolved host alias, owned. A restart must not substitute the new default.
    hand: []u8 = &.{},
    /// The prompt, owned, while the request waits or runs. It is freed once the request ends.
    text: []u8,
    /// The prompt's files as `attachments.encode` writes them, owned and freed with `text`.
    files: []u8 = &.{},
    /// The host's metadata, a JSON object, owned and freed with `text`. The model never reads it.
    meta: []u8 = &.{},
    /// Why a `dequeued` request failed before its turn stored a record, as the journal holds it,
    /// owned. Empty for one that was cancelled.
    failure: []u8 = &.{},
    /// What the UserPromptSubmit hooks added to an unread steer, escaped and owned.
    context: []u8 = &.{},
    /// The prompt's FNV-1a digest, which tells a resend from a conflict.
    digest: u64,
    state: enum { queued, started, steered, dequeued },
    /// A `queued` event went out, so its start sends `running`.
    announced: bool = false,
    /// A `resume` restarts it from the stored records of its turn.
    resumed: bool = false,
    /// Only a request still pending after the whole journal folds needs its original resource.
    mismatched: bool = false,
};

/// One file of a `send` command: a media type of `attachments.Kind`, base64 data, and a name.
const FileCommand = struct {
    media_type: json.String,
    data: json.String,
    name: json.String = .{ .value = "" },
};

/// A `send` command's files as one blob for the request, in `arena`. Refuses an unknown media
/// type, data that is not base64, a name that is not UTF-8, and more than `attachments.max_count`.
fn encodeFiles(arena: std.mem.Allocator, list: []const FileCommand) Error![]const u8 {
    if (list.len > attachments.max_count) return error.InvalidCommand;
    var files: [attachments.max_count]attachments.Attachment = undefined;
    for (list, 0..) |file, i| {
        const kind = attachments.kindOf(file.media_type.value) orelse return error.InvalidCommand;
        if (!attachments.validBase64(file.data.value)) return error.InvalidCommand;
        if (!std.unicode.utf8ValidateSlice(file.name.value)) return error.InvalidCommand;
        files[i] = .{
            .kind = kind,
            .data = file.data.value,
            .name = file.name.value,
            .sha256 = attachments.digest(file.data.value),
        };
    }
    const blob = try arena.alloc(u8, attachments.encodedLen(files[0..list.len]));
    attachments.encode(files[0..list.len], blob);
    return blob;
}

/// The most bytes of a request's `meta`.
const max_meta_bytes = 4096;

/// Whether `bytes`, one JSON value or nothing, is a request's metadata: an object on one line,
/// so the event that carries it stays one line.
fn validMeta(bytes: []const u8) bool {
    if (bytes.len == 0) return true;
    if (bytes.len > max_meta_bytes or bytes[0] != '{') return false;
    for (bytes) |c| if (c < 0x20) return false;
    return true;
}

/// Refuses a stored files blob that `attachments.encode` did not write.
fn checkFiles(blob: []const u8) error{Corrupt}!void {
    var files: [attachments.max_count]attachments.Attachment = undefined;
    _ = try attachments.decode(blob, &files);
}

/// The digest that tells a resend from a conflict. A prompt without files keeps the digest of its
/// text alone, which journals written before files existed hold.
fn promptDigest(text: []const u8, files: []const u8) u64 {
    var hash: std.hash.Fnv1a_64 = .init();
    hash.update(text);
    hash.update(files);
    return hash.final();
}

/// A `replace` applied to a queued request, its receipt: the host's edit id, owned, and the new
/// text's digest.
const Edit = struct { request: queue.Id, id: []u8, digest: u64 };

/// A running summary call (`core.compaction`): what it summarizes and how it asks.
const Summarizing = struct {
    /// History segments before this index are summarized.
    cut: u32,
    /// The summary request starts at this segment. It moves on when the provider refuses the
    /// request for its size, and the segments before it are summarized by nothing.
    from: u32 = 0,
    mode: compaction.Mode,
    /// The current round stays after the summary, which says so.
    kept: bool,
    /// The API summarizes: `compaction` in a Messages request, or the trigger of a Responses one.
    /// Otherwise the harness's prompt asks for it.
    server: bool,
    /// The prompt path asks again with `tool_choice` none after a reply that called tools.
    force_text: bool = false,
    /// The attempt's reply held a `compaction` block, or called a tool.
    block: bool = false,
    tools: bool = false,
    /// The attempt's Responses reply: its `compaction` items, and whether a message is open.
    blocks: u8 = 0,
    in_message: bool = false,
    /// The round the events name: 0 before the turn's first call.
    after: u32,
    /// Every attempt's usage, so the summary counts as any model call does.
    usage: compaction.Usage = .{},
};

pub const Harness = enum { claude, plain, codex, generic, grok, gemini };

/// Whether this build links `harness`. Code for a harness it does not link is never analyzed,
/// so an embedder pays only for its own family.
pub fn serves(comptime harness: Harness) bool {
    return switch (harness) {
        .claude, .plain => families.anthropic,
        .codex => families.openai,
        // It speaks Responses, and its tools are the workspace's Bash, Read, and Edit, which only a
        // build of the anthropic family links.
        .grok => families.openai and families.anthropic,
        .generic => families.chat,
        .gemini => families.gemini,
    };
}

/// Whether `harness` is the only one this build links, so a session runs it whatever its settings.
fn only(comptime harness: Harness) bool {
    inline for (comptime std.enums.values(Harness)) |other| {
        if (other != harness and serves(other)) return false;
    }
    return true;
}

/// Whether this build links a harness that calls MCP tools: Claude Code's or Codex CLI's.
pub const serves_mcp = serves(.claude) or serves(.codex);

comptime {
    const linked = families.anthropic or families.openai or families.chat or families.gemini;
    if (!linked) @compileError(
        "a build links at least one protocol family",
    );
}

/// The tool's own name in an MCP tool name `mcp__<server>__<tool>`, or null when `name` does not
/// start with the server's prefix.
fn mcpToolName(name: []const u8, server: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, "mcp__")) return null;
    const after = name["mcp__".len..];
    if (!std.mem.startsWith(u8, after, server)) return null;
    if (!std.mem.startsWith(u8, after[server.len..], "__")) return null;
    return after[server.len + 2 ..];
}

/// Appends `name` as Codex CLI exposes an MCP name to the Responses API: each character outside
/// `[A-Za-z0-9_]` becomes `_`, and an empty name is `_` (`sanitize_responses_api_tool_name`,
/// `codex-rs/codex-mcp/src/mcp/mod.rs` at rust-v0.174.0).
fn appendCodexName(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    name: []const u8,
) error{OutOfMemory}!void {
    const start = out.items.len;
    try out.ensureUnusedCapacity(gpa, @max(name.len, 1));
    for (name) |c| {
        // Codex replaces a whole character, so a UTF-8 sequence becomes one `_`.
        if (c & 0xc0 == 0x80) continue;
        out.appendAssumeCapacity(if (std.ascii.isAlphanumeric(c) or c == '_') c else '_');
    }
    if (out.items.len == start) out.appendAssumeCapacity('_');
    std.debug.assert(out.items.len > start);
}

/// An `ALL_TOOLS` entry before it is written: a global name and an escaped description.
const AllTool = struct { name: []const u8, escaped: []const u8 };

/// `text` JSON-escaped, without quotes, from `arena`.
fn escapeJson(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try appendJsonString(arena, &out, text);
    std.debug.assert(out.items.len >= 2);
    return out.items[1 .. out.items.len - 1];
}

/// `template` with each of `names` replaced by the value at its index, in one pass, so a value
/// that holds a name stays as it is.
fn fill(
    arena: std.mem.Allocator,
    template: []const u8,
    names: []const []const u8,
    values: []const []const u8,
) error{OutOfMemory}![]u8 {
    std.debug.assert(names.len == values.len);
    // A template is a harness text compiled into the engine, far below 4 GiB.
    std.debug.assert(template.len <= std.math.maxInt(u32));
    var out: std.ArrayList(u8) = .empty;
    var at: u32 = 0;
    outer: while (at < template.len) {
        for (names, values) |name, value| if (std.mem.startsWith(u8, template[at..], name)) {
            try out.appendSlice(arena, value);
            at += @intCast(name.len);
            continue :outer;
        };
        try out.append(arena, template[at]);
        at += 1;
    }
    std.debug.assert(at == template.len);
    return out.items;
}

fn freeHostTool(gpa: std.mem.Allocator, tool: HostTool) void {
    gpa.free(tool.name);
    gpa.free(tool.server);
    gpa.free(tool.codex);
}

/// Frees every tool in `tools` and the list. Out of line, since each `try` of a function that
/// defers it otherwise carries its own copy.
noinline fn freeHostTools(gpa: std.mem.Allocator, list: *std.ArrayList(HostTool)) void {
    for (list.items) |t| freeHostTool(gpa, t);
    list.deinit(gpa);
}

/// A tool the host defines. `server` names the MCP server that serves it, or is empty. For an
/// MCP tool, `codex` holds the namespace and function name the codex harness sends, joined, with
/// the namespace's length in `namespace_len`.
const HostTool = struct {
    name: []u8,
    effect: claude.Effect,
    /// A Code Mode cell that awaits the tool does not yield (`cells.Loop.host_waits`).
    waits: bool = false,
    server: []const u8 = "",
    codex: []const u8 = "",
    namespace_len: u32 = 0,
};

/// `bypass` runs every tool without asking, as headless `zeptos exec` does. `ask` asks
/// the host for a permit before every tool call with an effect, Claude Code's default mode.
pub const PermissionMode = enum { bypass, ask };

/// The result text of an MCP call whose answer is not the envelope `cells.mcp_result` reads,
/// zeptos's own.
pub const invalid_mcp_text = cells_mod.mcp_result.invalid_text;

/// The result text of a tool call whose outcome is unknown, which tells the model not to
/// repeat it.
pub const interrupted_text = "This tool call was interrupted, so its outcome is unknown. Check " ++
    "what it did before you run it again.";

/// The result text of a tool call the model asked for in a reply that did not end with its calls,
/// such as one cut off by the output limit. zeptos's own.
pub const unrun_text = "This tool call did not run, since the reply that asked for it ended early.";

/// The name `table` gives `value`, compared without case, or `fallback` and `value` in lowercase.
fn writeNamed(
    out: *json.Out,
    value: []const u8,
    table: []const [2][]const u8,
    fallback: []const u8,
) json.Error!void {
    for (table) |entry| if (std.ascii.eqlIgnoreCase(entry[0], value)) return out.raw(entry[1]);
    try out.raw(fallback);
    for (value) |c| try out.byte(std.ascii.toLower(c));
}

pub const Engine = struct {
    /// Where a trace build's host writes what each core is fed (`zig build traces`,
    /// `tools/tracecheck.zig`), or null. Other builds record nothing and carry none of the code.
    pub const trace_dir = trace_to;
    gpa: std.mem.Allocator,
    sink: Sink,
    limits: Limits,

    // Settings, owned.
    harness: Harness = if (serves(.claude)) .claude else if (serves(.codex)) .codex else if (serves(.generic))
        .generic
    else
        .gemini,
    model: []u8 = &.{},
    /// The model a `switch` named, owned, which the next run starts on.
    next_model: ?[]u8 = null,
    /// The host's id of the provider `model` runs on. With the model it names who wrote a Chat
    /// Completions reply, whose reasoning and signatures go back to no one else.
    provider: []u8 = &.{},
    /// The provider a `switch` named, owned, which starts with `next_model`.
    next_provider: ?[]u8 = null,
    /// The window a `switch` named, which starts with `next_model`. 0 is an unknown one.
    next_window: ?u64 = null,
    /// The price of `next_model`, null when it is unknown.
    next_price: ?core.price.Price = null,
    /// A switch changed the model since the last prompt, so the next one names the new model.
    model_switched: bool = false,
    system: []u8 = &.{},
    max_tokens: u32 = 32_768,
    effort: []u8 = &.{},
    session_id: []u8 = &.{},
    device_id: []u8 = &.{},
    workdir: []u8 = &.{},
    platform: []u8 = &.{},
    /// The machine's architecture as Node names it, sent in a subscription request's
    /// `x-stainless-arch`.
    arch: []u8 = &.{},
    shell: []u8 = &.{},
    os_version: []u8 = &.{},
    date: []u8 = &.{},
    /// The IANA time zone the codex harness tells the model.
    timezone: []u8 = &.{},
    /// `effort` was set, so the codex harness sends it instead of its low default, and the
    /// claude harness instead of the model's default.
    effort_set: bool = false,
    /// The JSON Schema a turn's structured output follows, minified, or empty for none. The
    /// claude harness offers it as `StructuredOutput` and the codex harness as `text.format`.
    output_schema: []u8 = &.{},
    /// The running turn's structured output: the input of its last valid `StructuredOutput`
    /// call, or the codex harness's last reply when it is JSON. Empty for none.
    output: std.ArrayList(u8) = .empty,
    /// `max_tokens` was set, so the claude harness sends it instead of the model's default.
    max_tokens_set: bool = false,
    is_git: bool = false,
    /// A Claude subscription authorizes the requests, so they take Claude Code's shape.
    plan: bool = false,
    parallel_tools: bool = false,
    /// The session may have children (`max_depth` above 0 in `settings`), so its harness offers
    /// the agent tree tools and the host serves them (`specs/010-tree`).
    agents: bool = false,
    /// `relative_addressing` in `settings`: the agent tools take `"parent"` and a `relation`
    /// filter (`specs/010-tree/README.md`, D-7).
    relative_addressing: bool = false,
    /// `agent_providers` in `settings`, as `claude.AgentFields` takes it.
    providers_schema: []u8 = &.{},
    providers_types: []u8 = &.{},
    /// `agent_labels` in `settings`, in the same form.
    labels_schema: []u8 = &.{},
    labels_types: []u8 = &.{},
    /// `orchestration` in `settings`: `code-mode` gives the codex harness the Code Mode
    /// catalog, `exec` and `wait`, and `direct` the direct catalog.
    code_mode: bool = false,
    /// `harness_tools` in `settings`: the claude, codex, and generic harnesses offer their own
    /// tools and the texts about them and the machine. A host turns it off when it has no
    /// workspace to run them, and the session then offers only the host's tools.
    harness_tools: bool = true,
    /// `live_deltas` in `settings`: `assistant.delta` and `tool.input.delta` go out with seq 0
    /// and take no seq, so a host keeps them off its log, as TypeScript's `stream()` plugin
    /// does. The other events' seqs stay gapless.
    live_deltas: bool = false,
    /// `tool_input_deltas` in `settings`: each piece of a tool call's input goes out as
    /// `tool.input.delta`.
    tool_input_deltas: bool = false,
    /// `nested_events` in `settings`: each nested call of a Code Mode cell that runs here sends
    /// `tool.call` and `tool.result` as a direct call does, with its `exec` call's id as
    /// `parent_call_id`.
    nested_events: bool = false,
    /// The raw id and name of the tool call whose input streams, for `tool.input.delta`.
    delta_call_id: std.ArrayList(u8) = .empty,
    delta_tool: std.ArrayList(u8) = .empty,
    permission_mode: PermissionMode = .bypass,
    /// Tools the host defines, serialized for the request, and their effect classes.
    /// `host_functions` holds the same tools as Responses function objects.
    host_tools: []u8 = &.{},
    host_functions: []u8 = &.{},
    /// `host_functions` with each MCP tool as a function under its host name, for a model whose
    /// API reads no namespace tool (`codex.Known.lite`).
    host_flat: []u8 = &.{},
    /// The same tools as Chat Completions function tool objects, for the generic harness.
    host_chat: []u8 = &.{},
    /// And as Interactions function tools.
    host_interactions: []u8 = &.{},
    host_effects: std.ArrayList(HostTool) = .empty,
    /// The same tools' names, borrowed from `host_effects`, which Code Mode's cells may call.
    host_names: [][]const u8 = &.{},
    /// Each of the same tools' MCP server, or empty, borrowed from `host_effects`.
    host_servers: [][]const u8 = &.{},
    /// Whether each of the same tools waits (`HostTool.waits`).
    host_waits: []bool = &.{},
    /// The same tools' entries in Code Mode's `exec` description, JSON-escaped, each after a
    /// blank line (`core.declaration`): the other tools' first, then the MCP tools'.
    host_nested: []u8 = &.{},
    /// The bytes of `host_nested` before its MCP entries. The codex harness sends only these,
    /// since Codex CLI defers MCP tools to `ALL_TOOLS`.
    host_nested_direct: u32 = 0,
    /// The host's sandbox as an entry of `exec`'s description, JSON-escaped after a blank line,
    /// from `sandbox_tools` in `settings`, or empty. The declaration is Zembed's, rendered by its
    /// shared `declarations` renderer, and the heading and sentence are zeptos's own.
    sandbox_nested: []u8 = &.{},
    /// The entries `exec` declares: `sandbox_nested` without the harness's tools, whose
    /// workspace serves files and commands itself, then `host_nested`.
    code_nested: []u8 = &.{},
    /// The bytes of `code_nested` the codex harness sends, before the MCP entries.
    code_nested_direct: u32 = 0,
    /// The MCP tools' `ALL_TOOLS` entries for codex cells, a JSON array, or empty.
    host_all_tools: []u8 = &.{},
    /// The MCP servers `settings` names, in name order, each with its instructions. Each name and
    /// text is owned.
    mcp_servers: []claude.McpServer = &.{},
    /// The hands summary the codex harness sends before the first prompt, from `hand_name`,
    /// `hand_workspace`, and `hand_tools` in `settings`, or empty.
    hands_note: []u8 = &.{},
    /// The rules of the user and the repository, and the skills they offer, in the harness's own
    /// texts (`src/workspace/rules.zig`), or empty.
    instructions: []u8 = &.{},
    skills: []u8 = &.{},
    /// History holds the current `instructions` and `skills`, which a restored one may not.
    rules_sent: bool = false,
    default_hand: []u8 = &.{},
    active_hand: []u8 = &.{},
    resource_id: []u8 = &.{},
    /// The stable target of a cell, independent of the hand process and VM instance.
    cell_scope: std.ArrayList(u8) = .empty,
    hand_switched: bool = false,
    /// `hooks` in `settings`: the events the host has hooks for (`core.hooks`).
    hook_set: hooks.Set = .{},
    /// The engine began a turn, so the session's SessionStart hooks ran.
    session_started: bool = false,
    /// The event of the hook operation the `hooking` phase waits for.
    hooking: hooks.Event = .stop,
    /// SessionStart's and UserPromptSubmit's texts for the next prompt, escaped.
    session_context: std.ArrayList(u8) = .empty,
    prompt_context: std.ArrayList(u8) = .empty,
    /// One hook state per tool call of the reply, sized at open.
    call_hooks: []CallHook = &.{},
    /// The nested calls of the turn's cells under hooks, and the hook texts they add to the next
    /// round's system message, escaped.
    nest_hooks: std.ArrayList(NestHook) = .empty,
    nest_parts: std.ArrayList(u8) = .empty,

    /// The conversation: serialized message objects, oldest first, each owned. A segment may
    /// hold several comma-joined messages, such as the Claude harness's first prompt.
    history: std.ArrayList([]u8) = .empty,
    /// The conversation digest of `history[0..digest_len]`, which `historyDigest` extends as
    /// segments append, so a model call hashes only what came since the last one. A change to
    /// history other than an append sets `digest_len` to 0.
    digest_hasher: std.hash.Fnv1a_64 = .init(),
    digest_len: u32 = 0,
    /// The last segment hashed, which an append leaves in place.
    digest_last: [*]const u8 = undefined,
    prompts: u32 = 0,
    /// Turns this engine began, the turn number of the codex turn metadata, which a
    /// resumed session counts from 1 again.
    turns: u32 = 0,
    next_op: u64 = 1,
    seq: u64 = 0,

    /// The prompt queue (`core.queue`), and every request by its queue id.
    inbox: queue.State,
    requests: std.ArrayList(Request) = .empty,

    // The current run.
    phase: Phase = .idle,
    /// The running request's id and prompt, borrowed from its `Request`.
    request_id: []const u8 = &.{},
    prompt: []const u8 = &.{},
    /// The running request's files, borrowed from its record as `prompt` is.
    prompt_files: []const u8 = &.{},
    /// Steers the turn read so far.
    steers: u32 = 0,
    state: turn.State = .{},
    call_index: u32 = 0,
    /// The attempts of the current model call. The turn sees the call fail only when they end.
    attempt: retry.State = .{ .tools_off = false, .index = 0 },
    /// The session's retry jitter seed, which the host draws from its entropy (`specs/003-retry`
    /// R3).
    retry_seed: u32 = 0,
    /// With `journal`: a model call goes out beside its intent instead of after it.
    eager_calls: bool = false,
    stream: u64 = 0,
    /// The model or hold operation whose completion the run waits for, or 0.
    waiting: u64 = 0,
    http_status: u16 = 0,
    reply: reply_mod.Reply,
    /// One `core.tools` call per tool call of the reply, sized at open.
    calls: []tools.Call,
    tool_reply: tools.Reply = undefined,
    /// Background notices the host queued with `notice`, each owned, for the next round's
    /// system message or the hold's answer. `notice_bytes` is their total length.
    notices: std.ArrayList([]u8) = .empty,
    /// At most `limits.request_bytes`, which `notice` checks before each append.
    notice_bytes: u32 = 0,
    /// A failed response's body, kept for `retry.classify` and the error message.
    error_body: std.ArrayList(u8) = .empty,
    /// A failed response's retry headers, as the fetch completion reported them.
    error_head: [512]u8 = undefined,
    error_head_len: u16 = 0,
    failure_buffer: [256]u8 = undefined,
    /// The text of the attempt that failed last, as the run's error names it. It holds an error
    /// body of 4 KiB with room for its prefix and ", twice in a row".
    attempt_error: [4096 + 256]u8 = undefined,
    usage: messages.Usage = .{},
    /// The turn's model calls so far at `price`, in pico-dollars.
    cost: u64 = 0,

    // Buffers sized at open.
    frame_buffer: []u8,
    scratch: []u8,
    framer: core.sse.Framer,
    reducer: messages.Reducer,
    /// The codex harness's reducer, over the same scratch.
    responses_reducer: responses.Reducer,
    /// The generic harness's reducer, over the same scratch, with a slot per tool call and a log
    /// of the reply's call fragments, sized at open when the build links the generic harness.
    chat_reducer: chat.Reducer = undefined,
    chat_calls: []chat.Call = &.{},
    chat_log: []u8 = &.{},
    /// The gemini harness's reducer, over the same scratch.
    interactions_reducer: interactions.Reducer = undefined,
    /// One event. Grows only between reads, never per token.
    event: std.ArrayList(u8) = .empty,
    /// The request every attempt of the current call sends. A turn's end frees it, since the next
    /// call writes it again, so a large history is not held twice between turns.
    request: std.ArrayList(u8) = .empty,
    /// The capacity `request` had when the last turn freed it, the next request's first try, so
    /// a large request is not written again at each doubling.
    request_hint: u32 = 0,
    /// Builds history segments and operation payloads.
    segment: std.ArrayList(u8) = .empty,
    /// The live cells of the turn, in Code Mode (`src/cells`), and the session's stored values.
    /// A restart starts with none stored.
    cell_loop: cells_mod.Loop,
    /// The session's hand runs its cells (`cell_flag`). In `ask` mode the call's permit comes
    /// first, as beside the engine, and covers the cell's nested calls.
    hand_cells: bool = false,

    // The journal (`core.journal`), with `journal` set.
    journal_on: bool = false,
    /// The running turn's journal state.
    jstate: journal.State = .{},
    /// The journal's slots for the steps of one batch, one per tool call a reply may hold.
    jslots: []journal.Slot,
    /// The journal's nest slots for the nested calls of the turn's cells (J10), and each one's
    /// tool operation: its id, and its payload, owned, until the call may run.
    jnests: [max_nests]journal.Nest = @splat(.{}),
    nest_ops: [max_nests]NestOp = @splat(.{}),
    receipts: std.ArrayList(Receipt) = .empty,
    /// Nested calls waiting for a free nest slot, oldest first, each owning its payload.
    held_nests: std.ArrayList(HeldNest) = .empty,
    /// Each live cell's step, the `exec` call that started it, by `core.cells` slot.
    cell_steps: [core.cells.max_cells]u32 = @splat(0),
    /// Cells of the restarted turn that thaw from their snapshots, oldest record first (J10).
    thaws: std.ArrayList(Thaw) = .empty,
    /// Thawed cells' nested calls that the log answers, oldest first (J4).
    nest_replays: std.ArrayList(NestReplay) = .empty,
    /// The operation of the nested call the log answers now, or 0.
    nest_logged: u64 = 0,
    /// Snapshot bytes the turn's nested intents carry, at most `max_snapshot_bytes`.
    snapshot_bytes: u64 = 0,
    /// The records and payloads of the turn a `resume` restarts, owned. `jstate.log` borrows
    /// `jlog` until the turn ends.
    jlog: []journal.Record = &.{},
    jpayloads: [][]u8 = &.{},
    /// `store` operations the host has not answered, oldest first.
    stores: std.ArrayList(u64) = .empty,
    /// The `stores` whose records name a request outside a turn, or hold a checkpoint, oldest
    /// first. Their answers skip the journal core, which counts only a turn's records.
    request_stores: std.ArrayList(RequestStore) = .empty,
    /// Bytes of the records stored since the last checkpoint (J1).
    jbytes: u64 = 0,
    /// One record and its payload for a `store` operation.
    store_buf: std.ArrayList(u8) = .empty,
    /// Checkpoint records whose stores the host has not answered, which it may borrow (`Sink`).
    checkpoints: std.ArrayList(Checkpoint) = .empty,
    /// History segments from this index on are in no stored record yet. Each segment is in a
    /// request of at most `limits.request_bytes`, a u32, so a segment count fits a u32.
    mark: u32 = 0,
    deferred: ?Deferred = null,
    // Compaction (`core.compaction`), with `journal` off.
    /// The host's `context_window_tokens` and `auto_compact_token_limit`.
    window_tokens: ?u64 = null,
    compact_limit: ?u64 = null,
    /// What the model costs, which the host names. Null when it is unknown.
    price: ?core.price.Price = null,
    cstate: compaction.State = .{},
    summarizing: ?Summarizing = null,
    /// The API refused a summary, so later ones use the prompt.
    summary_refused: bool = false,
    /// A manual compaction runs in place of a turn, under the host's `request_id`.
    manual: bool = false,
    manual_id: std.ArrayList(u8) = .empty,
    /// The resumed log holds an unfinished manual compaction, which starts again.
    manual_resumed: bool = false,
    /// Every `replace` applied, for the session's life, so a repeated edit answers by its receipt.
    edits: std.ArrayList(Edit) = .empty,
    /// History starts with a server summary's `compaction` block.
    compacted: bool = false,
    /// The model that owns the provider block at history's head, owned, or empty when history
    /// starts with no block or a block whose writer the journal did not record.
    block_model: []u8 = &.{},
    /// History segments that summaries removed, so `history.items.len + dropped` counts every
    /// segment ever made, which numbers codex item ids.
    dropped: u32 = 0,
    /// The end of the last finished turn a resume read, for a host whose log lost it (J15).
    last_end: ?StoredEnd = null,
    /// Steers read at the boundary where the running compaction started (C11).
    held: [queue.max_limit]queue.Id = undefined,
    held_len: u8 = 0,
    /// Steers whose UserPromptSubmit hooks answer before the turn reads them (K2): the first
    /// `asked_at` passed, and the one there waits for its answer. `asked_len` is 0 outside the wait.
    asked: [queue.max_limit]queue.Id = undefined,
    asked_at: u8 = 0,
    asked_len: u8 = 0,
    asked_then: Then = .call,
    round_reply: bool = false,
    /// The bytes of the last model request around its history segments, for the estimate after
    /// a compaction.
    request_overhead: u32 = 0,
    /// The summary's text, or a server summary's content, then its signature.
    summary_text: std.ArrayList(u8) = .empty,
    summary_signature: std.ArrayList(u8) = .empty,
    /// The summary request's messages: slices of history segments and `compact_message`.
    summary_parts: std.ArrayList([]const u8) = .empty,
    compact_message: std.ArrayList(u8) = .empty,

    /// Set after a refusal or a failed store. Every later run fails with this text.
    broken: ?[]const u8 = null,
    broken_buffer: [256]u8 = undefined,
    /// A store failed, so the engine stops as a crashed process does: `poll` returns 0, answers
    /// are dropped, and commands are refused. The open request does not end, since no finished
    /// record holds an end, and the session resumed from the store ends it once.
    stopped: bool = false,
    /// The end the run reports once its finished record is stored.
    ending: ?struct { payload: events.Payload, outcome: queue.Outcome } = null,
    /// The record count once the cancelling record is stored. Until then the cancel makes no
    /// other record, so the mark is the cancel's own commit point and a store takes it alone.
    cancel_mark: ?u32 = null,
    /// The last turn whose prompt history holds was cancelled. The next prompt then says so, on
    /// every harness but plain, or the model goes back to the cancelled task.
    interrupted: bool = false,
    /// Whether the next prompt says that the running turn was cancelled, once it is. The cancel
    /// command sets it, and so does the log of a turn that a restart ends cancelled.
    cancel_note: bool = true,
    /// The turn that the resumed session goes on with stopped its last `max_crashes` holders. It
    /// takes the outcomes its log holds, as after a cancel (J12), and then fails with `crashes`.
    crashed_out: bool = false,
    /// The host sent `yield`: the running turn stops at its next safe point, or the engine once
    /// the run ends, and no queued request starts.
    yield_asked: bool = false,
    /// The engine stopped for a yield, with `stopped` set: every record it made is stored, and
    /// the open request, if any, continues in the session resumed from the store.
    yielded: bool = false,
    /// A trace build's records, one JSON line each, which the host writes out at close.
    trace_log: if (tracing) std.ArrayList(u8) else void = if (tracing) .empty else {},

    pub fn open(gpa: std.mem.Allocator, limits: Limits, sink: Sink) Error!*Engine {
        // The queue core sizes its arrays for `max_limit`, and a host's limit comes from outside.
        if (limits.queue == 0 or limits.queue > queue.max_limit) return error.InvalidCommand;
        if (limits.model_calls == 0) return error.InvalidCommand;
        const self = try gpa.create(Engine);
        errdefer gpa.destroy(self);
        // Both limits are `u32`, so their sum fits `u64` and fits memory only below 4 GiB.
        const frame_bytes = @as(u64, limits.event_bytes) + limits.read_bytes;
        if (frame_bytes > std.math.maxInt(u32)) return error.OutOfMemory;
        const frame_buffer = try gpa.alloc(u8, @intCast(frame_bytes));
        errdefer gpa.free(frame_buffer);
        const scratch = try gpa.alloc(u8, limits.scratch_bytes);
        errdefer gpa.free(scratch);
        const calls = try gpa.alloc(tools.Call, @min(limits.tool_calls, std.math.maxInt(u16)));
        errdefer gpa.free(calls);
        // A model call is a batch alone, so the journal needs a slot even for a host that allows
        // no tool calls.
        const jslots = try gpa.alloc(journal.Slot, @max(calls.len, 1));
        errdefer gpa.free(jslots);
        // A build that runs only the generic harness sizes its reducer's buffers here, and any
        // other build when `settings` picks the harness (`sizeChat`).
        const chat_calls = try gpa.alloc(chat.Call, if (comptime only(.generic)) calls.len else 0);
        errdefer gpa.free(chat_calls);
        const chat_log = try gpa.alloc(u8, if (comptime only(.generic)) limits.reply_bytes else 0);
        errdefer gpa.free(chat_log);
        const call_hooks = try gpa.alloc(CallHook, calls.len);
        errdefer gpa.free(call_hooks);
        @memset(call_hooks, .{});
        self.* = .{
            .gpa = gpa,
            .sink = sink,
            .limits = limits,
            .frame_buffer = frame_buffer,
            .scratch = scratch,
            .framer = .init(frame_buffer),
            .reducer = .init(scratch),
            .responses_reducer = .init(scratch),
            .calls = calls,
            .jslots = jslots,
            .chat_calls = chat_calls,
            .chat_log = chat_log,
            .call_hooks = call_hooks,
            .inbox = .{ .limit = @intCast(limits.queue) },
            .reply = .{
                .gpa = gpa,
                .max_bytes = limits.reply_bytes,
                .max_result_bytes = limits.result_bytes,
                .max_calls = @intCast(calls.len),
            },
            .cell_loop = .{
                .gpa = gpa,
                .sink = .{
                    .ctx = self,
                    .send = cellSend,
                    .result = cellLoopResult,
                    .started = cellStarted,
                    .writes = cellWrites,
                    .ended = nestEnded,
                },
            },
        };
        errdefer self.event.deinit(gpa);
        try self.event.ensureTotalCapacity(gpa, 1024);
        // Defaults a host overrides with `settings`. The environment ones are what the Claude
        // harness tells the model, so a host should always set them.
        const defaults = [_]struct { *[]u8, []const u8 }{
            .{
                &self.model,
                default_model,
            },
            .{ &self.session_id, "root" },
            .{ &self.device_id, "" },
            .{ &self.effort, default_effort },
            .{ &self.workdir, "." },
            .{ &self.platform, "linux" },
            .{ &self.shell, "bash" },
            .{ &self.os_version, "" },
            .{ &self.date, "" },
            .{ &self.timezone, "Etc/UTC" },
            .{ &self.arch, "x64" },
        };
        var duped: u32 = 0;
        errdefer for (defaults[0..duped]) |d| gpa.free(d[0].*);
        for (defaults) |d| {
            d[0].* = try gpa.dupe(u8, d[1]);
            duped += 1;
        }
        return self;
    }

    pub fn close(self: *Engine) void {
        const gpa = self.gpa;
        if (tracing) self.trace_log.deinit(gpa);
        for (self.history.items) |segment| gpa.free(segment);
        self.history.deinit(gpa);
        self.clearNotices();
        self.notices.deinit(gpa);
        self.reply.deinit();
        self.error_body.deinit(gpa);
        self.event.deinit(gpa);
        self.request.deinit(gpa);
        self.segment.deinit(gpa);
        self.cell_loop.deinit();
        self.freeLog();
        self.stores.deinit(gpa);
        self.request_stores.deinit(gpa);
        self.store_buf.deinit(gpa);
        for (self.checkpoints.items) |*c| c.bytes.deinit(gpa);
        self.checkpoints.deinit(gpa);
        self.summary_text.deinit(gpa);
        self.summary_signature.deinit(gpa);
        self.summary_parts.deinit(gpa);
        self.compact_message.deinit(gpa);
        self.manual_id.deinit(gpa);
        self.forgetEnd();
        self.delta_call_id.deinit(gpa);
        self.delta_tool.deinit(gpa);
        for (self.edits.items) |edit| gpa.free(edit.id);
        self.edits.deinit(gpa);
        for (self.requests.items) |request| {
            gpa.free(request.id);
            gpa.free(request.hand);
            gpa.free(request.text);
            gpa.free(request.files);
            gpa.free(request.meta);
            gpa.free(request.failure);
            gpa.free(request.context);
        }
        self.requests.deinit(gpa);
        if (self.next_model) |model| gpa.free(model);
        if (self.next_provider) |provider| gpa.free(provider);
        gpa.free(self.block_model);
        inline for (.{
            "model",
            "provider",
            "system",
            "effort",
            "session_id",
            "device_id",
            "workdir",
            "platform",
            "arch",
            "shell",
            "os_version",
            "date",
            "timezone",
            "host_tools",
            "host_functions",
            "host_flat",
            "host_chat",
            "host_interactions",
            "host_nested",
            "sandbox_nested",
            "code_nested",
            "host_all_tools",
            "hands_note",
            "instructions",
            "skills",
            "default_hand",
            "active_hand",
            "resource_id",
            "output_schema",
            "providers_schema",
            "providers_types",
            "labels_schema",
            "labels_types",
        }) |name| gpa.free(@field(self, name));
        self.cell_scope.deinit(gpa);
        self.output.deinit(gpa);
        self.session_context.deinit(gpa);
        self.prompt_context.deinit(gpa);
        for (self.call_hooks) |*h| h.reset(gpa);
        gpa.free(self.call_hooks);
        for (self.nest_hooks.items) |n| {
            gpa.free(n.payload);
            gpa.free(n.result);
        }
        self.nest_hooks.deinit(gpa);
        self.nest_parts.deinit(gpa);
        self.clearHostEffects();
        self.clearMcpServers();
        gpa.free(self.frame_buffer);
        gpa.free(self.scratch);
        gpa.free(self.calls);
        gpa.free(self.jslots);
        for (self.nest_ops) |n| gpa.free(n.payload);
        for (self.receipts.items) |r| gpa.free(r.result);
        self.receipts.deinit(gpa);
        for (self.held_nests.items) |h| {
            gpa.free(h.payload);
            h.freeReplay(gpa);
        }
        self.held_nests.deinit(gpa);
        self.thaws.deinit(gpa);
        self.nest_replays.deinit(gpa);
        gpa.free(self.chat_calls);
        gpa.free(self.chat_log);
        gpa.destroy(self);
    }

    /// A JSON command. `settings` sets the harness, model, system prompt, limits, and the
    /// environment the harness describes. `send` queues a prompt, which starts on the next `poll`
    /// when nothing runs and after the requests before it otherwise. With `steer` it goes into
    /// the running turn instead, when one takes steers. A resend of a known `request_id` with the
    /// same prompt queues nothing. `meta`, an object of at most 4 KiB, returns on the request's
    /// `input.accepted` and never reaches the model. `steer` moves a queued request into the
    /// running turn. `cancel` ends the current run, or with `request_id` that request: a running one stops and a queued
    /// one leaves the queue. With `note` false, the next prompt does not tell the model that the
    /// turn was interrupted. `notice` queues a background notice for the model during a run of the
    /// `claude` harness. `resume`, with `journal` set and before any send, takes the records a
    /// store holds for the session, each base64, in `entries`: history comes back and an
    /// unfinished turn starts again. `seq` sets the next event's seq. `compact` summarizes the
    /// whole history between requests under its `request_id`, which starts on the next `poll`.
    /// `replace` sets a queued request's `text` once per `edit_id`: the same edit
    /// again changes nothing, the edit id with other text is a `Conflict`, and a request that is
    /// not queued is `NotQueued`. It emits no event. `report`, after a `resume`, emits the stored
    /// end of `request_id` again, for a host whose log lost it with the process: that of the last
    /// finished turn, with the `model` that the host's log names, or that of a request that never
    /// ran. `switch` sets `model` for the runs that start after it: at once between requests, and
    /// while one runs or waits, when the next one begins. `provider`, in `settings` or `switch`,
    /// is the host's id of the provider that serves the model. A `switch` without one stays on the
    /// provider. A `switch` may name the new model's `context_window_tokens`, 0 when it is unknown.
    /// `price`, in `settings` or `switch`, is the model's list price (`core/price.zig`), empty when
    /// it is unknown, and each `run.completed` then holds the turn's cost. `agent_providers`, in
    /// `settings`, lists the providers that `spawn_agent` may name, the session's own first.
    /// `agent_labels`, in `settings`, lists the labels that it may give an agent.
    pub fn command(self: *Engine, bytes: []const u8) Error!void {
        if (self.stopped) return error.InvalidCommand;
        self.askHooks();
        // `json.String` and `json.Uint` read only a string and plain digits. std.json's own
        // `[]const u8` and integer fields also accept byte arrays and `1e3`, through an f128
        // parser that would otherwise be about 26 KB of the wasm build.
        const S = json.String;
        const Command = struct {
            type: S,
            request_id: ?S = null,
            hand: ?S = null,
            default_hand: ?S = null,
            resource_id: ?S = null,
            text: ?S = null,
            edit_id: ?S = null,
            meta: json.Raw = .{},
            before: ?S = null,
            harness: ?S = null,
            model: ?S = null,
            provider: ?S = null,
            system: ?S = null,
            max_tokens: ?json.Uint(u32) = null,
            effort: ?S = null,
            session_id: ?S = null,
            device_id: ?S = null,
            workdir: ?S = null,
            platform: ?S = null,
            arch: ?S = null,
            shell: ?S = null,
            os_version: ?S = null,
            date: ?S = null,
            timezone: ?S = null,
            is_git: ?bool = null,
            plan: ?bool = null,
            parallel_tools: ?bool = null,
            max_depth: ?json.Uint(u8) = null,
            relative_addressing: ?bool = null,
            agent_providers: ?[]const struct { id: S, models: []const S = &.{} } = null,
            agent_labels: ?[]const S = null,
            orchestration: ?S = null,
            harness_tools: ?bool = null,
            instructions: ?S = null,
            skills: ?S = null,
            sandbox_tools: ?S = null,
            live_deltas: ?bool = null,
            tool_input_deltas: ?bool = null,
            nested_events: ?bool = null,
            permission_mode: ?S = null,
            steer: ?bool = null,
            journal: ?bool = null,
            note: bool = true,
            entries: ?[]const S = null,
            restore_queue: ?bool = null,
            crashes: ?json.Uint(u32) = null,
            seq: ?json.Uint(u64) = null,
            context_window_tokens: ?json.Uint(u64) = null,
            price: ?S = null,
            auto_compact_token_limit: ?json.Uint(u64) = null,
            hand_name: ?S = null,
            hand_workspace: ?S = null,
            hand_tools: ?json.Uint(u32) = null,
            hand_cells: ?bool = null,
            hooks: ?[]const S = null,
            retry_seed: ?json.Uint(u32) = null,
            eager_calls: ?bool = null,
            // Each tool's `input_schema` is skipped here and taken as raw bytes by `toolSchemas`.
            tools: ?[]const struct {
                name: S,
                description: S = .{ .value = "" },
                effect: S = .{ .value = "external" },
                waits: bool = false,
                server: S = .{ .value = "" },
            } = null,
            servers: ?[]const struct { name: S, instructions: S = .{ .value = "" } } = null,
            attachments: ?[]const FileCommand = null,
        };
        // Commands are rare and may carry tool schemas of any size, so they parse into an arena
        // that is freed on return, not into the per-event scratch.
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const cmd = json.parse(Command, arena.allocator(), bytes) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidCommand,
        };
        const Type = enum {
            settings,
            send,
            steer,
            cancel,
            notice,
            @"resume",
            compact,
            replace,
            report,
            move,
            @"switch",
            yield,
            hooks,
        };
        switch (std.meta.stringToEnum(Type, cmd.type.value) orelse return error.InvalidCommand) {
            .settings => {
                if (self.phase != .idle) return error.Busy;
                if (cmd.journal) |b| self.journal_on = b;
                if (cmd.harness) |h| self.harness = switch (std.meta.stringToEnum(
                    Harness,
                    h.value,
                ) orelse return error.InvalidCommand) {
                    inline else => |named| if (serves(
                        named,
                    )) named else return error.InvalidCommand,
                };
                if (self.on(.generic)) try self.sizeChat();
                inline for (.{
                    "model",
                    "provider",
                    "system",
                    "effort",
                    "session_id",
                    "device_id",
                    "default_hand",
                    "resource_id",
                    "workdir",
                    "platform",
                    "arch",
                    "shell",
                    "os_version",
                    "date",
                    "timezone",
                    "instructions",
                    "skills",
                }) |name|
                    if (@field(cmd, name)) |value| try self.replace(
                        &@field(self, name),
                        value.value,
                    );
                if (cmd.effort) |effort| {
                    // An empty effort takes back one that an earlier command set.
                    self.effort_set = effort.value.len > 0;
                    if (!self.effort_set) try self.replace(&self.effort, default_effort);
                }
                if (cmd.max_tokens) |n| {
                    self.max_tokens = n.value;
                    self.max_tokens_set = true;
                }
                if (cmd.is_git) |b| self.is_git = b;
                if (cmd.retry_seed) |n| self.retry_seed = n.value;
                if (cmd.eager_calls) |b| self.eager_calls = b;
                if (cmd.plan) |b| self.plan = b;
                if (cmd.parallel_tools) |b| self.parallel_tools = b;
                if (cmd.max_depth) |d| self.agents = d.value > 0;
                if (cmd.relative_addressing) |b| self.relative_addressing = b;
                if (cmd.agent_providers) |list| try self.setAgentProviders(list);
                if (cmd.agent_labels) |list| try self.setAgentLabels(list);
                if (cmd.orchestration) |o| self.code_mode = switch (std.meta.stringToEnum(
                    enum { @"code-mode", direct },
                    o.value,
                ) orelse return error.InvalidCommand) {
                    .@"code-mode" => true,
                    .direct => false,
                };
                if (cmd.harness_tools) |b| self.harness_tools = b;
                if (cmd.live_deltas) |b| self.live_deltas = b;
                if (cmd.tool_input_deltas) |b| self.tool_input_deltas = b;
                if (cmd.nested_events) |b| self.nested_events = b;
                if (cmd.permission_mode) |m| self.permission_mode = std.meta.stringToEnum(
                    PermissionMode,
                    m.value,
                ) orelse return error.InvalidCommand;
                if (cmd.context_window_tokens) |n| self.window_tokens =
                    if (n.value == 0) return error.InvalidCommand else n.value;
                if (cmd.price) |text| self.price = try readPrice(text.value);
                if (cmd.auto_compact_token_limit) |n| self.compact_limit =
                    if (n.value == 0) return error.InvalidCommand else n.value;
                if (cmd.servers) |list| if (serves_mcp) try self.setMcpServers(
                    list,
                ) else if (list.len > 0) return error.InvalidCommand;
                if (cmd.tools) |list| try self.setHostTools(
                    list,
                    try toolSchemas(
                        arena.allocator(),
                        bytes,
                        std.math.cast(u32, list.len) orelse return error.InvalidCommand,
                    ),
                );
                if (cmd.sandbox_tools) |d| try self.setSandbox(d.value);
                try self.joinNested();
                if (self.code_mode) try self.checkNested();
                // xAI takes no freeform tool, so the grok harness has no Code Mode.
                if (self.on(.grok) and self.code_mode) return error.InvalidCommand;
                // Agent nodes run the workspace's tools, and a Claude subscription expects
                // Claude Code's prompt.
                if (self.agents and !self.harness_tools) return error.InvalidCommand;
                if (self.plan and self.system.len > 0 and self.on(.claude))
                    return error.InvalidCommand;
                if (cmd.hand_cells) |b| self.hand_cells = b;
                // A build without the claude and codex harnesses links no schema checker.
                if (try rawMember(arena.allocator(), bytes, "output_schema")) |raw| {
                    if (comptime serves(.claude) or serves(.codex)) {
                        try self.setOutputSchema(arena.allocator(), raw);
                    } else if (!std.mem.eql(u8, raw, "null")) return error.InvalidCommand;
                }
                // Only the claude, codex, and grok harnesses offer structured output.
                if (self.output_schema.len > 0 and !self.on(
                    .claude,
                ) and !self.onResponses()) return error.InvalidCommand;
                if (comptime serves(.codex)) if (cmd.hand_name) |name| try self.setHand(
                    name.value,
                    if (cmd.hand_workspace) |w| w.value else null,
                    if (cmd.hand_tools) |n| n.value else 0,
                );
                if (cmd.resource_id) |id| if (id.value.len == 0) return error.InvalidCommand;
                // A plan-only update carries no catalog. Keep the current hand's binding.
                if (cmd.hand_name != null or cmd.resource_id != null or cmd.tools != null)
                    try self.bindResource(
                        self.active_hand,
                        if (cmd.hand_name != null) self.workdir else null,
                    );
                if (cmd.hooks) |list| self.takeHooks(try hookSet(list));
            },
            .hooks => self.takeHooks(try hookSet(cmd.hooks orelse return error.InvalidCommand)),
            .send => {
                const text = (cmd.text orelse return error.InvalidCommand).value;
                const id = (cmd.request_id orelse return error.InvalidCommand).value;
                if (text.len == 0 or id.len == 0) return error.InvalidCommand;
                const target = if (cmd.hand) |h| h.value else null;
                if (target) |h| if (h.len == 0 or self.default_hand.len == 0)
                    return error.InvalidCommand;
                const files = try encodeFiles(arena.allocator(), cmd.attachments orelse &.{});
                const meta = if (std.mem.eql(u8, cmd.meta.bytes, "null")) "" else cmd.meta.bytes;
                if (!validMeta(meta)) return error.InvalidCommand;
                try self.submit(.{
                    .id = id,
                    .text = text,
                    .files = files,
                    .meta = meta,
                    .steer = cmd.steer orelse false,
                    .target = target,
                });
            },
            .steer => {
                const id = (cmd.request_id orelse return error.InvalidCommand).value;
                const known = self.findRequest(id) orelse return error.NotQueued;
                if (self.requests.items[known].state == .queued)
                    try self.checkSteer(self.requests.items[known].hand);
                switch (queue.step(&self.inbox, .{ .steer = known })) {
                    .steered => self.steered(known),
                    // A request steered before answers `steered`, which the engine reads from
                    // its record.
                    .not_queued => if (self.requests.items[known].state != .steered) return error.NotQueued,
                    .not_running => return error.NotRunning,
                    else => unreachable,
                }
            },
            .cancel => {
                if (cmd.request_id) |id| {
                    const known = self.findRequest(id.value) orelse return error.NotQueued;
                    if (self.phase == .idle or known != self.inbox.running) {
                        // Q6: a queued request ends cancelled without running.
                        return switch (queue.step(&self.inbox, .{ .cancel = known })) {
                            .dequeued => self.withdraw(known),
                            .not_queued => error.NotQueued,
                            else => unreachable,
                        };
                    }
                }
                if (self.phase == .idle) return error.NoRun;
                // J12: an interrupted turn cannot commit a stop until its journal opens.
                // The original hand must confirm the resource before any recovery write.
                if (self.jlog.len != 0 and (self.phase == .queued or self.phase == .selecting))
                    return error.Busy;
                // The first cancel of a turn decides, and its record holds the decision.
                if (!self.jstate.cancelling) self.cancel_note = cmd.note;
                self.cancel();
            },
            .@"resume" => {
                if (self.phase != .idle) return error.Busy;
                // A resume rebuilds the session from nothing, so it comes before any send.
                if (!self.journal_on or self.requests.items.len != 0 or
                    self.history.items.len != 0) return error.InvalidCommand;
                const entries = cmd.entries orelse return error.InvalidCommand;
                // The restarted turn's `running` goes out with the host's next seq.
                const seq = self.seq;
                if (cmd.seq) |s| self.seq = s.value;
                errdefer self.seq = seq;
                try self.restore(arena.allocator(), entries);
                const crashes = if (cmd.crashes) |n| n.value else 0;
                self.crashed_out = crashes >= max_crashes and self.jlog.len != 0;
                // The SDK consumes these queue snapshots during open, outside the event log.
                if (cmd.restore_queue orelse false) {
                    const next = self.seq;
                    for (self.requests.items, 0..) |_, known| self.reportStored(
                        @intCast(known),
                        self.model,
                    ) catch continue;
                    for (self.inbox.queue[0..self.inbox.queued]) |known|
                        self.emitFor(self.requests.items[known].id, .queued);
                    self.seq = next;
                }
            },
            // J15: the journal holds an end that the host's log lost with the process.
            .report => {
                const id = (cmd.request_id orelse return error.InvalidCommand).value;
                const known = self.findRequest(id) orelse return error.InvalidCommand;
                try self.reportStored(known, if (cmd.model) |m| m.value else self.model);
            },
            .replace => {
                const id = (cmd.request_id orelse return error.InvalidCommand).value;
                const edit_id = (cmd.edit_id orelse return error.InvalidCommand).value;
                const text = (cmd.text orelse return error.InvalidCommand).value;
                if (id.len == 0 or edit_id.len == 0 or text.len == 0) return error.InvalidCommand;
                const known = self.findRequest(id) orelse return error.NotQueued;
                // An edit replaces the text and keeps the files.
                const digest = promptDigest(text, self.requests.items[known].files);
                // An edit applied before answers by its receipt, whatever the request's state now.
                for (self.edits.items) |edit| if (edit.request == known and std.mem.eql(
                    u8,
                    edit.id,
                    edit_id,
                ))
                    return if (edit.digest == digest) {} else error.Conflict;
                const request = &self.requests.items[known];
                if (request.state != .queued) return error.NotQueued;
                try self.edits.ensureUnusedCapacity(self.gpa, 1);
                const id_copy = try self.gpa.dupe(u8, edit_id);
                errdefer self.gpa.free(id_copy);
                const text_copy = try self.gpa.dupe(u8, text);
                errdefer comptime unreachable;
                self.gpa.free(request.text);
                request.text = text_copy;
                request.digest = digest;
                self.edits.appendAssumeCapacity(
                    .{ .request = known, .id = id_copy, .digest = digest },
                );
                // The queued records again, the edited one with its new text. A restart reads the
                // queue in the order of each request's last record, so all of them go again.
                self.storeQueue();
            },
            .move => {
                const id = (cmd.request_id orelse return error.InvalidCommand).value;
                const known = self.findRequest(id) orelse return error.NotQueued;
                const before: ?queue.Id = if (cmd.before) |b|
                    self.findRequest(b.value) orelse return error.NotQueued
                else
                    null;
                switch (queue.step(&self.inbox, .{ .move = .{ .id = known, .before = before } })) {
                    // A restart reads the queue in the order of each request's last record.
                    .none => self.storeQueue(),
                    .not_queued => return error.NotQueued,
                    else => unreachable,
                }
            },
            .compact => {
                const id = (cmd.request_id orelse return error.InvalidCommand).value;
                if (id.len == 0) return error.InvalidCommand;
                // A manual compaction runs only between requests and is `busy` otherwise. The
                // engine is idle only once the queue is empty.
                if (self.phase != .idle) return error.Busy;
                if (self.journal_on and self.broken != null) return error.InvalidCommand;
                try self.manual_id.resize(self.gpa, id.len);
                @memcpy(self.manual_id.items, id);
                self.cstate.threshold = self.compactThreshold();
                self.cstate.provider = self.providerCompacts();
                self.syncForeign();
                switch (self.cstep(.compact)) {
                    // Nothing besides an earlier summary lies in history.
                    .none => return error.NoRun,
                    .compact => {},
                    else => unreachable,
                }
                self.manual = true;
                self.phase = .queued;
            },
            .yield => {
                // Only a journal resumes what a yield leaves open. An agent tree and a hand's
                // cells hold state outside the journal, which a yield would cut.
                if (!self.journal_on or self.agents or self.hand_cells) return error.InvalidCommand;
                self.yield_asked = true;
                self.stopIfDone();
            },
            .@"switch" => {
                const model = (cmd.model orelse return error.InvalidCommand).value;
                if (model.len == 0) return error.InvalidCommand;
                // A switch without a price leaves the new model's unknown.
                const price = try readPrice(if (cmd.price) |text| text.value else "");
                if (cmd.harness) |h| {
                    const harness = switch (std.meta.stringToEnum(
                        Harness,
                        h.value,
                    ) orelse return error.InvalidCommand) {
                        inline else => |named| if (serves(
                            named,
                        )) named else return error.InvalidCommand,
                    };
                    if (harness != self.harness) return self.convert(
                        harness,
                        model,
                        if (cmd.provider) |p| p.value else null,
                        .{
                            .window = if (cmd.context_window_tokens) |n| n.value else null,
                            .price = price,
                        },
                        .{
                            // The texts of the old harness mean nothing on the new one.
                            if (cmd.instructions) |s| s.value else "",
                            if (cmd.skills) |s| s.value else "",
                        },
                    );
                }
                const copy = try self.gpa.dupe(u8, model);
                errdefer self.gpa.free(copy);
                if (cmd.provider) |provider| {
                    const provider_copy = try self.gpa.dupe(u8, provider.value);
                    if (self.next_provider) |old| self.gpa.free(old);
                    self.next_provider = provider_copy;
                }
                if (self.next_model) |old| self.gpa.free(old);
                self.next_model = copy;
                if (cmd.context_window_tokens) |n| self.next_window = n.value;
                self.next_price = price;
                if (self.phase == .idle) self.takeModel();
            },
            .notice => {
                if (self.phase == .idle or self.phase == .closing) return error.NoRun;
                // Only the Claude harness has a notice message shape.
                if (!self.on(.claude)) return error.InvalidCommand;
                const text = (cmd.text orelse return error.InvalidCommand).value;
                // Every queued notice goes into the next request, so the queue fits in one.
                if (text.len == 0 or
                    self.notice_bytes + text.len > self.limits.request_bytes) return error.InvalidCommand;
                const copy = try self.gpa.dupe(u8, text);
                errdefer self.gpa.free(copy);
                try self.notices.append(self.gpa, copy);
                // The check above keeps the total within `request_bytes`, a u32.
                self.notice_bytes += @intCast(text.len);
                std.debug.assert(self.notice_bytes <= self.limits.request_bytes);
            },
        }
    }

    fn checkSteer(self: *const Engine, hand: []const u8) Error!void {
        if (self.inbox.turn != .accepting) return;
        const running = self.requests.items[self.inbox.running];
        std.debug.assert(running.state == .started);
        if (!std.mem.eql(u8, running.hand, hand)) return error.Conflict;
    }

    const Submission = struct {
        id: []const u8,
        text: []const u8,
        files: []const u8,
        meta: []const u8,
        steer: bool,
        target: ?[]const u8,
    };

    /// Sends a request to the queue core. A new id is numbered and recorded, and a known one with
    /// the same prompt is a resend that queues nothing (Q3). A resend keeps the first metadata.
    fn submit(self: *Engine, new: Submission) Error!void {
        const id = new.id;
        const text = new.text;
        const files = new.files;
        const steer = new.steer;
        const target = new.target;
        const digest = promptDigest(text, files);
        if (self.findRequest(id)) |known| {
            const held = self.requests.items[known];
            if (held.digest != digest) return error.Conflict;
            if (target) |h| if (!std.mem.eql(u8, held.hand, h)) return error.Conflict;
            if (steer and held.state == .queued) try self.checkSteer(held.hand);
            // With `steer`, a known queued request is steered as a new one is.
            if (queue.step(
                &self.inbox,
                .{ .resend = .{ .id = known, .steer = steer } },
            ) == .steered) self.steered(known);
            return;
        }
        if (steer) if (target) |h| try self.checkSteer(h);
        const hand = target orelse if (steer and self.inbox.turn == .accepting and
            self.inbox.taken < self.inbox.steer_limit)
            self.requests.items[self.inbox.running].hand
        else
            self.default_hand;
        // Reserve first, so a refusal or a failed copy leaves the queue as it was.
        try self.requests.ensureUnusedCapacity(self.gpa, 1);
        const hand_copy = try self.gpa.dupe(u8, hand);
        errdefer self.gpa.free(hand_copy);
        const id_copy = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(id_copy);
        const text_copy = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(text_copy);
        const files_copy = try self.gpa.dupe(u8, files);
        errdefer self.gpa.free(files_copy);
        const meta_copy = try self.gpa.dupe(u8, new.meta);
        errdefer self.gpa.free(meta_copy);
        const known: queue.Id = @intCast(self.requests.items.len);
        const plan = queue.step(&self.inbox, .{ .send = .{ .id = known, .steer = steer } });
        if (plan == .queue_full) return error.QueueFull;
        errdefer comptime unreachable;
        self.requests.appendAssumeCapacity(.{
            .id = id_copy,
            .hand = hand_copy,
            .text = text_copy,
            .files = files_copy,
            .meta = meta_copy,
            .digest = digest,
            .state = .queued,
        });
        switch (plan) {
            .steered => self.steered(known),
            .none => {
                // Nothing runs, so the queue was empty and this request starts. Otherwise it
                // waits, and the host hears so. A request that starts at once sends neither
                // `queued` nor `running`, which keeps a single run's events as they were.
                // An idle engine that a yield stops once its records are stored starts nothing, and
                // the request waits in the journal for the engine that goes on.
                if (self.inbox.turn == .idle and !self.manual and !self.yield_asked) {
                    // A hand selection or prompt hook can block before the first intent. Keep
                    // this admission ahead of later sends even if the host dies in that gap.
                    const early = self.journal_on and (hand.len != 0 or
                        self.hooked(.user_prompt_submit) or
                        (!self.session_started and self.hooked(.session_start)));
                    if (early) self.storeRequest(known);
                    self.startNext();
                    if (early) self.requests.items[known].announced = true;
                    return;
                }
                self.requests.items[known].announced = true;
                self.emitFor(id_copy, .queued);
                // A waiting request is a journal record, so a restart queues it again.
                self.storeRequest(known);
            },
            else => unreachable,
        }
    }

    /// Whether the session holds request `id`, live or restored from the journal. An inbox owner
    /// answers a message that names one with the request it holds (`specs/008-inbox` X6).
    pub fn knows(self: *const Engine, id: []const u8) bool {
        return self.findRequest(id) != null;
    }

    fn findRequest(self: *const Engine, id: []const u8) ?queue.Id {
        for (self.requests.items, 0..) |request, i| if (std.mem.eql(
            u8,
            request.id,
            id,
        )) return @intCast(i);
        return null;
    }

    /// The queue core's start: the oldest queued request becomes the run, which begins on the
    /// next `poll`. Called after each send while idle and after each run ends, so a queued
    /// request never waits on an idle engine.
    fn startNext(self: *Engine) void {
        std.debug.assert(self.phase == .idle);
        const plan = queue.step(&self.inbox, .start);
        if (plan != .start) return;
        const request = &self.requests.items[plan.start];
        std.debug.assert(request.state == .queued);
        // The run borrows the record's strings, so starting allocates nothing.
        request.state = .started;
        self.request_id = request.id;
        self.prompt = request.text;
        self.prompt_files = request.files;
        self.phase = .queued;
        if (request.announced) self.emit(.running);
    }

    /// The request left the queue into the running turn: the turn accepts the steer, then the
    /// request ends.
    fn steered(self: *Engine, known: queue.Id) void {
        const request = &self.requests.items[known];
        request.state = .steered;
        self.emit(
            .{
                .input_accepted = .{
                    .session_id = self.session_id,
                    .text = request.text,
                    .steer = request.id,
                    .files = request.files,
                    .meta = request.meta,
                },
            },
        );
        self.storeRequest(known);
        self.preemptCells();
        // A hold that waits for background work ends at once, so the steer goes into the next
        // call rather than waiting for the work (`specs/004-queue`: a hold ends early when any
        // steer waits). The host stops waiting, and `release` drops its late answer.
        if (self.phase == .holding and self.waiting != 0) {
            const header: OpHeader = .{
                .id = self.nextId(),
                .node = 0,
                .stream = self.waiting,
                .hand = 0,
                .kind = .cancel,
                .flags = 0,
                .len = 0,
                .limit = 0,
            };
            self.sink.op(self.sink.ctx, &header, &.{});
            self.waiting = 0;
            self.endHold();
        }
    }

    /// A steer yields every observed cell at once, as Codex's `InstantInterrupt`, on by default,
    /// preempts an `exec` or `wait` observer when user input arrives
    /// (`core/src/session/input_queue.rs:322-342`, `code-mode-protocol/src/session.rs:190-205` at
    /// openai/codex `c376cf73`). The cells run on, and the next model call reads the steer.
    fn preemptCells(self: *Engine) void {
        // A build without the codex and claude harnesses runs no cells.
        if (comptime !(serves(.codex) or serves(.claude))) return;
        if (!self.code_mode) return;
        self.cell_loop.preempt() catch return self.fail("out of memory for a cell", .{});
    }

    /// A queued request ends `cancelled` without running.
    fn withdraw(self: *Engine, known: queue.Id) void {
        const request = &self.requests.items[known];
        request.state = .dequeued;
        self.storeRequest(known);
    }

    /// Stores a record naming a request that waits in the queue, or that ended without a turn,
    /// so a resumed session queues it again or knows its id and a resend queues nothing (Q3
    /// across a restart). The `result` of a request that ended goes out once the record is
    /// durable, as a turn's end does (J7).
    /// Stores each queued request's record again in queue order, so a restart reads the queue
    /// back in the order a move or an edit left it (J16).
    fn storeQueue(self: *Engine) void {
        for (self.inbox.queue[0..self.inbox.queued]) |known| self.storeRequest(known);
    }

    fn storeRequest(self: *Engine, known: queue.Id) void {
        const request = &self.requests.items[known];
        if (!self.journal_on or self.broken != null) {
            if (request.state != .queued) self.reportEnd(known);
            return;
        }
        self.beginStore() catch return self.storeFailed("out of memory for a journal record");
        self.request_stores.ensureUnusedCapacity(
            self.gpa,
            1,
        ) catch return self.storeFailed("out of memory for a journal record");
        self.writeKey(.{
            .id = request.id,
            .hand = request.hand,
            .scope = self.resource_id,
            .meta = request.meta,
        }) catch return self.storeFailed("out of memory for a journal record");
        self.writeBytes(
            request.text,
        ) catch return self.storeFailed("out of memory for a journal record");
        // Files follow the text only when the prompt has some, so a record without them reads
        // as before.
        if (request.files.len > 0) self.writeBytes(request.files) catch
            return self.storeFailed("out of memory for a journal record");
        self.store_buf.items[12] = request_record;
        self.store_buf.items[13] = switch (request.state) {
            .steered => 0,
            .dequeued => 1,
            .queued => 2,
            .started => unreachable,
        };
        const id = self.nextId();
        const ends: ?queue.Id = if (request.state == .queued) null else known;
        self.request_stores.appendAssumeCapacity(.{ .id = id, .ends = ends });
        self.sendStoreBuf(id, self.store_buf.items);
    }

    /// A request that ended outside a turn reports its `result`.
    fn reportEnd(self: *Engine, known: queue.Id) void {
        const request = &self.requests.items[known];
        std.debug.assert(request.state == .steered or request.state == .dequeued);
        self.emitFor(request.id, .{ .result = .{ .steered = request.state == .steered } });
    }

    /// Reports the end of `known` that the journal holds: the last finished turn's, or that of a
    /// request that ended outside a turn. `error.InvalidCommand` for any other request.
    fn reportStored(
        self: *Engine,
        known: queue.Id,
        model: []const u8,
    ) error{InvalidCommand}!void {
        const request = &self.requests.items[known];
        if (self.last_end) |*end| if (end.known == known) {
            // The price is the engine's own model's, so another model's turn has no cost here.
            const priced = self.price != null and std.mem.eql(u8, model, self.model);
            return self.emitFor(request.id, end.report(model, priced));
        };
        if (request.state != .steered and request.state != .dequeued) return error.InvalidCommand;
        if (request.failure.len > 0) return self.emitFor(request.id, .{ .run_failed = .{
            .status = .failed,
            .model = model,
            .message = request.failure,
        } });
        self.reportEnd(known);
    }

    fn forgetEnd(self: *Engine) void {
        if (self.last_end) |*end| end.deinit(self.gpa);
        self.last_end = null;
    }

    /// Writes the steers the queue core planned for the next model call into history, in order,
    /// each as its own user message after the round's results and notices.
    fn readSteers(self: *Engine, ids: []const queue.Id) error{ OutOfMemory, Full }!void {
        for (ids) |known| {
            const request = &self.requests.items[known];
            std.debug.assert(request.state == .steered);
            std.debug.assert(request.text.len > 0);
            var file_buf: [attachments.max_count]attachments.Attachment = undefined;
            const files = attachments.decode(request.files, &file_buf) catch unreachable;
            self.segment.clearRetainingCapacity();
            try self.segment.ensureTotalCapacity(
                self.gpa,
                request.text.len * 6 + self.hookBytes(request.context) + 128 +
                    attachments.overhead(files),
            );
            var out: json.Out = .init(self.segment.allocatedSlice());
            if (self.on(.codex))
                try codex.writeSteer(
                    &out,
                    self.codexOptions(),
                    self.history.items.len + self.dropped,
                    request.text,
                    files,
                )
            else if (self.on(.grok))
                try grok.writeUser(&out, request.text, files)
            else if (self.on(.generic))
                try chat.writeUserMessage(&out, request.text, files)
            else if (self.on(.gemini))
                try interactions.writeUserInput(&out, request.text, files)
            else
                try messages.writeUserMessage(&out, request.text, files);
            if (request.context.len > 0) {
                if (self.on(.claude))
                    try claude.writeSteerContext(&out, request.context)
                else {
                    // The steer's own message is the segment's item 0.
                    try out.byte(',');
                    try self.writeHookMessages(&out, .context, request.context, 1);
                }
            }
            try self.appendSegment(out.written());
            self.gpa.free(request.context);
            request.context = &.{};
            self.steers += 1;
            self.emit(
                .{
                    .run_steered = .{
                        .steer_index = self.steers,
                        .instruction_bytes = request.text.len,
                        .message_id = request.id,
                    },
                },
            );
        }
    }

    /// Sends the turn's next model call, with the steers that arrived since the last one.
    fn nextCall(self: *Engine, steers: []const queue.Id) void {
        self.call_index += 1;
        self.boundary(steers);
    }

    /// A stored intent already owns its history. After a summary the first fresh call also
    /// takes input that arrived during the summary or survived only in the journal.
    fn pendingSteers(self: *Engine) []const queue.Id {
        if (self.inbox.pending == 0 or self.replaying()) return &.{};
        const plan = queue.step(&self.inbox, .next_call);
        std.debug.assert(plan == .read);
        std.debug.assert(self.inbox.pending == 0);
        return plan.read;
    }

    /// What a turn does with the steers it takes.
    const Then = enum {
        /// They go into the next model call.
        call,
        /// They go into the call after a summary, which has its number already.
        boundary,
        /// They end a hold that has notices for the next call.
        held,
        /// They end a hold, and the turn holds again when none is left.
        hold,
    };

    /// Takes the unread steers for `then`. UserPromptSubmit hooks answer for each first, in order
    /// (K2). Claude Code 2.1.337 asks them for a prompt sent during a turn once the round's results
    /// are in. A blocked one reaches no model, and the turn goes on without it.
    fn takeSteers(self: *Engine, then: Then) void {
        const steers = self.pendingSteers();
        if (steers.len == 0 or !self.hooked(.user_prompt_submit)) return self.tookSteers(then, steers);
        std.debug.assert(self.asked_len == 0);
        @memcpy(self.asked[0..steers.len], steers);
        self.asked_len = @intCast(steers.len);
        self.asked_at = 0;
        self.asked_then = then;
        self.askSteer();
    }

    /// Asks for the steer at `asked_at`. A process that resumed this turn has not asked its
    /// SessionStart hooks yet, and they go first (K1). The next prompt holds their texts.
    fn askSteer(self: *Engine) void {
        std.debug.assert(self.asked_at < self.asked_len);
        if (!self.session_started and self.hooked(.session_start)) {
            _ = self.sendTurnHook(.session_start);
            return;
        }
        _ = self.sendTurnHook(.user_prompt_submit);
    }

    /// The hooks answered for the steer at `asked_at`. A steer that came during the wait is asked
    /// about too, since the next intent counts every steer stored before it as read.
    fn onSteerHook(self: *Engine, outcome: hooks.Outcome) void {
        const known = self.asked[self.asked_at];
        if (outcome.decision == .deny) {
            self.emit(.{ .input_blocked = .{
                .steer = self.requests.items[known].id,
                .reason = outcome.reason,
            } });
            self.asked_len -= 1;
            const rest = self.asked[self.asked_at..self.asked_len];
            @memmove(rest, self.asked[self.asked_at + 1 ..][0..rest.len]);
        } else {
            self.asked_at += 1;
            var context: std.ArrayList(u8) = .empty;
            defer context.deinit(self.gpa);
            self.writeContexts(&context, "UserPromptSubmit", "", outcome.contexts) catch
                return self.fail("out of memory for a hook answer", .{});
            const request = &self.requests.items[known];
            std.debug.assert(request.context.len == 0);
            request.context = context.toOwnedSlice(self.gpa) catch
                return self.fail("out of memory for a hook answer", .{});
        }
        // Q9 bounds the steers a turn takes, so all of them fit.
        const more = self.pendingSteers();
        @memcpy(self.asked[self.asked_len..][0..more.len], more);
        self.asked_len += @intCast(more.len);
        if (self.asked_at < self.asked_len) return self.askSteer();
        const steers = self.asked[0..self.asked_len];
        self.asked_len = 0;
        self.tookSteers(self.asked_then, steers);
    }

    fn tookSteers(self: *Engine, then: Then, steers: []const queue.Id) void {
        switch (then) {
            .call => self.nextCall(steers),
            .boundary => self.boundary(steers),
            .held => self.onHeld(true, steers),
            .hold => {
                if (steers.len > 0) return self.onHeld(true, steers);
                if (self.notices.items.len > 0) return self.endHold();
                self.hold();
            },
        }
    }

    /// The estimate of `steers` with what their hooks added.
    fn steerTokens(self: *const Engine, steers: []const queue.Id) u64 {
        var tokens: u64 = 0;
        for (steers) |known| {
            const request = &self.requests.items[known];
            tokens +|= estimateTokens(request.text) +| estimateTokens(request.context);
        }
        return tokens;
    }

    /// The head of a round, before the turn's first call and before each later one: the
    /// compaction core sends the model call, or a summary call first. `steers` go into this call,
    /// or wait for the summary's commit (C11).
    fn boundary(self: *Engine, steers: []const queue.Id) void {
        // The core's cut indexes `history`, so it must count every segment (C3).
        if (self.cstate.phase == .tools) std.debug.assert(self.cstate.len == self.history.items.len);
        const tokens = self.steerTokens(steers);
        const logged = self.loggedChoice();
        // The model or the provider may have changed since the log's summary was written, or the
        // provider wrote none, so the core asks as the first process did last (C16, C19).
        if (logged == .compact) self.cstate.provider = self.loggedServer();
        const plan = self.cstep(.{ .boundary = .{
            .steers = @intCast(steers.len),
            .tokens = tokens,
            .logged = logged,
        } });
        if (logged == .compact) self.cstate.provider = self.providerCompacts();
        switch (plan) {
            .call => {
                self.readSteers(steers) catch return self.fail("out of memory for history", .{});
                self.traceSync();
                self.startCall();
            },
            .compact => |start| {
                @memcpy(self.held[0..steers.len], steers);
                self.held_len = @intCast(steers.len);
                self.startSummary(start);
            },
            else => unreachable,
        }
    }

    /// Whether the resumed log holds a model call or a summary call as the turn's next step.
    fn loggedChoice(self: *const Engine) compaction.Logged {
        for (self.jlog) |r| {
            if (r.type != .intent or r.step != self.jstate.step or r.kind == .nested) continue;
            // Any other step here was stored for another turn's input, which `begin` refuses.
            return if (r.kind == .compact) .compact else .call;
        }
        return .none;
    }

    /// Whether the provider wrote the summary of the resumed log's next step, or would write it
    /// when the log holds none.
    fn loggedServer(self: *const Engine) bool {
        for (self.jlog, self.jpayloads) |r, payload| {
            if (r.type != .result or r.step != self.jstate.step or r.kind != .compact) continue;
            var reader: reply_mod.Reader = .{ .bytes = payload };
            // Zero marks a call that ended without a reply.
            if ((reader.int(u8) catch 0) == 0) break;
            const stored = readStoredSummary(&reader) catch break;
            return stored.server;
        }
        return self.providerCompacts();
    }

    /// Tells the compaction core about segments added at a step boundary outside a prompt, a
    /// reply, or a tool result, so its length and every cut it plans index `history`.
    fn appended(self: *Engine, segments: u8, tokens: u64) void {
        _ = self.cstep(.{ .appended = .{ .messages = segments, .tokens = tokens } });
    }

    /// Steps the compaction core. Each entry counts as stored once made, so a reply's usage counts
    /// when it arrives. With `journal` set the journal core orders the steps instead (J3).
    fn cstep(self: *Engine, event: compaction.Event) compaction.Plan {
        const plan = compaction.step(&self.cstate, event);
        while (self.cstate.stored < self.cstate.made) _ = compaction.step(&self.cstate, .stored);
        if (tracing) self.traceCompaction(event, plan);
        return plan;
    }

    /// A trace build's record of one compaction step: the event, the plan, and the history the
    /// engine holds once it carried the plan out. `traceSync` updates that length where the
    /// engine appends after the step. `specs/005-compaction/tla/TraceCompaction.tla` reads the
    /// records.
    fn traceCompaction(self: *Engine, event: compaction.Event, plan: compaction.Plan) void {
        comptime std.debug.assert(tracing);
        const n: u64 = switch (event) {
            .reply => |r| r.calls,
            .boundary => |b| b.steers,
            .appended => |a| a.messages,
            .switched => |foreign| @intFromBool(foreign),
            else => 0,
        };
        // Whether the reply joined history as a message.
        const m = switch (event) {
            .reply => |r| r.message,
            else => false,
        };
        const Shape = struct {
            cut: u32 = 0,
            mode: []const u8 = "auto",
            asking: []const u8 = "local",
            steers: u8 = 0,
        };
        const shape: Shape = switch (plan) {
            .compact => |s| .{
                .cut = s.cut,
                .mode = if (s.mode == .switch_model) "switch" else @tagName(s.mode),
                .asking = @tagName(s.asking),
                .steers = s.steers,
            },
            .commit => |c| .{
                .cut = c.cut,
                .asking = if (c.block) "provider" else "local",
                .steers = c.steers,
            },
            .discard => |steers| .{ .steers = steers },
            else => .{},
        };
        std.debug.assert(shape.cut <= self.history.items.len);
        self.trace_log.print(
            self.gpa,
            "{{\"core\":\"compaction\",\"e\":\"{s}\",\"n\":{d},\"m\":{d},\"plan\":\"{s}\"," ++
                "\"cut\":{d},\"mode\":\"{s}\",\"asking\":\"{s}\",\"steers\":{d},\"len\":{d}," ++
                "\"clen\":{d}}}\n",
            .{
                @tagName(event), n,            @intFromBool(m),
                @tagName(plan),  shape.cut,    shape.mode,
                shape.asking,    shape.steers, self.history.items.len,
                self.cstate.len,
            },
        ) catch {};
    }

    /// A trace build's history length after the engine appended what the last step planned.
    fn traceSync(self: *Engine) void {
        if (!tracing) return;
        std.debug.assert(self.trace_log.items.len > 0);
        self.trace_log.print(
            self.gpa,
            "{{\"core\":\"compaction\",\"e\":\"sync\",\"len\":{d}}}\n",
            .{self.history.items.len},
        ) catch {};
    }

    /// Steps the turn core, and in a trace build records the event and the state it left.
    fn tstep(self: *Engine, event: turn.Event) turn.Plan {
        const plan = turn.step(&self.state, event);
        if (tracing) self.traceTurn(event);
        return plan;
    }

    /// A trace build's record of one turn step: the event and the core's state after it.
    /// `specs/001-turn/tla/TraceTurn.tla` reads the records.
    fn traceTurn(self: *Engine, event: turn.Event) void {
        comptime std.debug.assert(tracing);
        // The event's argument: a reply's calls, or whether a hold answer has notices, a stop
        // was blocked, or a turn asks for structured output.
        const n: u32 = switch (event) {
            .reply => |calls| calls,
            .held => |notices| @intFromBool(notices),
            .stopped => |blocked| @intFromBool(blocked),
            .start => |start| @intFromBool(start.schema),
            else => 0,
        };
        const stop_hooks = switch (event) {
            .start => |start| start.stop,
            else => false,
        };
        std.debug.assert(self.state.continues <= self.state.max_continues);
        self.trace_log.print(
            self.gpa,
            "{{\"core\":\"turn\",\"e\":\"{s}\",\"n\":{d},\"h\":{d},\"phase\":\"{s}\"," ++
                "\"pending\":{d},\"sent\":{d}}}\n",
            .{
                @tagName(event),            n,                  @intFromBool(stop_hooks),
                @tagName(self.state.phase), self.state.pending, self.state.sent,
            },
        ) catch {};
    }

    /// Tells the compaction core, between turns, whether the model can read the block at history's
    /// head. Only the codex harness compacts for it (C18): the claude harness sends another
    /// model's block as text (`claude.Options.project_head`).
    fn syncForeign(self: *Engine) void {
        std.debug.assert(self.cstate.phase == .idle);
        if (!self.on(.codex)) return;
        _ = self.cstep(.{ .switched = self.headForeign() or self.loggedSwitch() });
    }

    /// Whether the resumed turn's log starts with the summary of a block that stands alone. Only a
    /// model that could not read the block asks for one, whatever model resumes the turn (C18).
    fn loggedSwitch(self: *const Engine) bool {
        if (!self.cstate.summary or self.cstate.len != 1) return false;
        return self.loggedChoice() == .compact;
    }

    /// C18: the block at history's head belongs to a model the current one cannot read. Both
    /// declare a compaction hash and the hashes differ, as `comp_hash_changed` in
    /// `codex-rs/core/src/session/turn.rs` at rust-v0.174.0 decides. A missing hash counts only for
    /// a model without the lite shape, whose API ignores a block.
    fn headForeign(self: *const Engine) bool {
        std.debug.assert(self.on(.codex));
        if (!self.cstate.summary or self.block_model.len == 0) return false;
        // Another vendor's model reads no block, and writes none itself (`providerCompacts`).
        if (codex.known(self.model)) |k| if (!k.lite) return true;
        const was = codex.compHash(self.block_model) orelse return false;
        const now = codex.compHash(self.model) orelse return false;
        return !std.mem.eql(u8, was, now);
    }

    /// The estimate at which automatic compaction is due, or null for none: the host's window and
    /// limit under the harness's rule, or the claude harness's window for its model
    /// (`claude.defaultWindow`). The engine holds no catalog of other models' windows.
    fn compactThreshold(self: *const Engine) ?u64 {
        const window = self.window_tokens orelse if (self.on(.claude))
            claude.defaultWindow(self.model)
        else
            return self.compact_limit;
        const rule: compaction.Rule = if (self.on(.codex) or self.on(.gemini))
            .codex
        else if (self.on(.generic) or self.on(.grok)) .generic else .claude;
        return compaction.threshold(window, self.compact_limit, rule);
    }

    /// Whether the provider writes a summary block: OpenAI's Responses API for the codex harness,
    /// whose provider Codex CLI gives `remote_compaction` (`model-provider/src/capabilities.rs:
    /// 34-55`), and the Messages API for a known Claude model until it refuses one. Chat
    /// Completions has none.
    fn providerCompacts(self: *const Engine) bool {
        // A known model without the lite shape is another vendor's, whose API ignores
        // `compaction_trigger`, as DeepSeek's does.
        if (self.on(.codex)) return if (codex.known(self.model)) |k| k.lite else true;
        return self.on(.claude) and claude.knownModel(self.model) and !self.summary_refused;
    }

    /// Starts the summary call of a compaction the core planned.
    fn startSummary(self: *Engine, start: compaction.Start) void {
        std.debug.assert(start.cut >= 1);
        std.debug.assert(start.cut <= self.history.items.len);
        std.debug.assert(self.cstate.len == self.history.items.len);
        self.summarizing = .{
            // C3: the core decides the cut, at the start of the current round.
            .cut = start.cut,
            .mode = start.mode,
            // In the middle of a turn the round from its reply on stays verbatim, and before the
            // turn's first call only the prompt follows the summary.
            .kept = self.round_reply,
            // C16, C17: the core decides whether the provider writes the summary.
            .server = start.asking == .provider,
            .after = self.call_index,
        };
        // The generic harness's request names the turns it summarizes.
        if (self.on(.generic)) summary_mod.writeRequest(
            self.gpa,
            &self.compact_message,
            self.history.items[0..start.cut],
        ) catch |err| return switch (err) {
            error.OutOfMemory => self.fail("out of memory for history", .{}),
            error.Corrupt => self.fail("history holds a message the summary cannot read", .{}),
        };
        self.emit(.{ .model_compaction_started = .{
            .after_model_call_index = self.call_index,
            .active_context_tokens = self.cstate.estimate,
            .auto_compact_token_limit = self.cstate.threshold orelse 0,
        } });
        if (!self.journal_on) return self.summaryAttempt();
        // The summary call is a step of kind `compact`, which acts once its records are stored.
        self.closeStream();
        self.attempt = .{
            .tools_off = self.on(.plain) and !self.agents,
            .index = self.call_index,
            .seed = self.retry_seed,
        };
        self.phase = .journaling;
        self.restoreContext() catch return self.fail("out of memory for history", .{});
        const cut = self.summarizing.?.cut;
        // The input covers the segments before the cut and the cut.
        const input = conversationDigest(self.history.items[0..cut]) +% cut;
        self.beginCall(.compact, input);
    }

    /// Sends the summary call, by the server or by the prompt, under a fresh `core.retry` state.
    fn summaryAttempt(self: *Engine) void {
        self.closeStream();
        self.attempt = .{
            .tools_off = self.on(.plain) and !self.agents,
            .index = self.call_index,
            .seed = self.retry_seed,
        };
        self.firstAttempt();
    }

    /// One event of a summary call's reply. Its text is no assistant text, so nothing is emitted.
    fn onSummaryEvent(self: *Engine, output: messages.Output) void {
        const s = &self.summarizing.?;
        switch (output) {
            .text => |t| {
                if (self.summary_text.items.len + t.text.len > self.limits.reply_bytes) return self.fail("the reply exceeded {d} bytes", .{self.limits.reply_bytes});
                self.summary_text.appendSlice(
                    self.gpa,
                    t.text,
                ) catch return self.failWith("out of memory for the summary");
            },
            .compaction => |c| {
                if (c.content.len > self.limits.reply_bytes) return self.fail(
                    "the reply exceeded {d} bytes",
                    .{self.limits.reply_bytes},
                );
                self.summary_text.clearRetainingCapacity();
                self.summary_signature.clearRetainingCapacity();
                self.summary_text.appendSlice(
                    self.gpa,
                    c.content,
                ) catch return self.failWith("out of memory for the summary");
                self.summary_signature.appendSlice(
                    self.gpa,
                    c.signature,
                ) catch return self.failWith("out of memory for the summary");
                s.block = true;
            },
            .tool_start => s.tools = true,
            .finished => |f| self.onSummaryFinished(f.raw, f.usage),
            .failed => |f| if (self.on(.generic))
                self.attemptFailed(
                    .invalid,
                    "Chat Completions stream error {s}: {s}",
                    .{ f.raw, f.message },
                )
            else if (self.on(.gemini))
                self.interactionFailed(f.raw, f.message)
            else
                self.attemptFailed(
                    .{ .stream_error = .{ .kind = f.raw, .message = f.message } },
                    "Messages stream error {s}: {s}",
                    .{ f.raw, f.message },
                ),
            else => {},
        }
    }

    /// The summary call replied: commit it, ask again by the prompt, or fail the turn.
    fn onSummaryFinished(self: *Engine, raw: []const u8, usage: messages.Usage) void {
        const s = &self.summarizing.?;
        s.usage.input +|= usage.input_tokens;
        s.usage.cache_read +|= usage.cache_read_tokens;
        s.usage.cache_write +|= usage.cache_write_tokens;
        s.usage.output +|= usage.output_tokens;
        if (self.onResponses()) {
            // A remote summary holds exactly one `compaction` item (`collect_compaction_output`).
            if (s.server) {
                const whole = s.blocks == 1 and std.mem.eql(u8, raw, "completed");
                return if (whole) self.commitSummary() else self.fallback();
            }
            if (!std.mem.eql(u8, raw, "completed")) return self.failWith(
                "compaction summary did not end normally",
            );
            // Codex CLI's text for a summary with no message (`compact.rs:848-852`).
            if (std.mem.trim(u8, self.summary_text.items, " \t\r\n").len == 0) {
                self.summary_text.clearRetainingCapacity();
                self.summary_text.appendSlice(
                    self.gpa,
                    "(no summary available)",
                ) catch return self.failWith("out of memory for the summary");
            }
            return self.commitSummary();
        }
        if (self.on(.generic) or self.on(.gemini)) {
            const whole = if (self.on(.gemini)) "completed" else "stop";
            if (!std.mem.eql(u8, raw, whole)) return self.failWith(
                "compaction summary did not end normally",
            );
            if (s.tools) return self.failWith("compaction returned a tool block");
            const text = std.mem.trim(u8, self.summary_text.items, " \t\r\n");
            if (text.len == 0) return self.failWith("compaction returned empty summary");
            return self.commitSummary();
        }
        if (s.server) {
            if (s.block and std.mem.eql(u8, raw, "compaction")) return self.commitSummary();
            // Any other reply refuses the summary for the session.
            self.summary_refused = true;
            return self.fallback();
        }
        if (s.tools and !s.force_text) {
            s.force_text = true;
            s.tools = false;
            self.summary_text.clearRetainingCapacity();
            return self.summaryAttempt();
        }
        if (!std.mem.eql(u8, raw, "end_turn")) return self.failWith(
            "compaction summary did not end normally",
        );
        if (s.tools) return self.failWith("compaction returned a tool block");
        if (std.mem.trim(u8, self.summary_text.items, " \t\r\n").len == 0) return self.failWith(
            "compaction returned empty summary",
        );
        self.commitSummary();
    }

    /// The provider wrote no block, so the local summary asks over the same cut (C16).
    fn fallback(self: *Engine) void {
        if (self.summary_refused) self.cstate.provider = false;
        const plan = self.cstep(.failed);
        std.debug.assert(plan == .local);
        self.summaryByPrompt();
    }

    /// One event of a codex summary call's reply: a remote summary's `compaction` item, or the
    /// text of the local summary's last message.
    fn onCodexSummaryEvent(self: *Engine, output: responses.Output) void {
        const s = &self.summarizing.?;
        switch (output) {
            .item_start => |item| if (item.kind == .message) {
                s.in_message = true;
                // The summary is the last message's text.
                if (!s.server) self.summary_text.clearRetainingCapacity();
            } else {
                s.tools = true;
            },
            .text => |t| if (!s.server) self.appendSummaryText(t.text),
            .item_done => |d| if (s.in_message) {
                s.in_message = false;
                if (!s.server) self.appendSummaryText(d.rest);
            },
            .compaction => |c| {
                s.blocks +|= 1;
                if (!s.server or s.blocks > 1) return;
                if (c.encrypted_content.len > self.limits.reply_bytes) return self.fail(
                    "the reply exceeded {d} bytes",
                    .{self.limits.reply_bytes},
                );
                self.summary_text.clearRetainingCapacity();
                self.summary_signature.clearRetainingCapacity();
                const content = c.encrypted_content;
                self.summary_text.appendSlice(self.gpa, content) catch return self.failWith(
                    "out of memory for the summary",
                );
                self.summary_signature.appendSlice(self.gpa, c.id) catch return self.failWith(
                    "out of memory for the summary",
                );
            },
            .finished => |f| self.onSummaryFinished(f.raw, f.usage),
            .failed => |f| self.attemptFailed(
                .{ .responses_event = f.event },
                "Responses API returned an error event: {s}",
                .{f.event},
            ),
            else => {},
        }
    }

    fn appendSummaryText(self: *Engine, text: []const u8) void {
        if (self.summary_text.items.len + text.len > self.limits.reply_bytes) {
            return self.fail("the reply exceeded {d} bytes", .{self.limits.reply_bytes});
        }
        self.summary_text.appendSlice(self.gpa, text) catch return self.failWith(
            "out of memory for the summary",
        );
    }

    /// The API refused a server summary, so `compact.md` asks for one.
    /// Where the summary request starts once it drops its oldest segment, and the results segment
    /// after it when that segment is a reply that called tools, or null when nothing is left. The
    /// system message that follows those results goes with them, since the Messages API refuses a
    /// request that starts with one.
    fn trimmedFrom(self: *const Engine) ?u32 {
        const s = self.summarizing.?;
        std.debug.assert(s.from < s.cut);
        var from = s.from + 1;
        // A reply's results are always the segment after it.
        if (from < s.cut and resultsSegment(self.history.items[from])) from += 1;
        const system = "{\"role\":\"system\"";
        while (from < s.cut and std.mem.startsWith(u8, self.history.items[from], system)) from += 1;
        return if (from < s.cut) from else null;
    }

    /// The provider refused the local summary request for its size: it starts at `from` and goes
    /// again under a fresh `core.retry` state, as Codex CLI resets its retries.
    fn trimSummary(self: *Engine, from: u32) void {
        const s = &self.summarizing.?;
        std.debug.assert(!s.server);
        std.debug.assert(from > s.from);
        std.debug.assert(from < s.cut);
        s.from = from;
        // The generic harness's request names the turns it summarizes.
        if (self.on(.generic)) summary_mod.writeRequest(
            self.gpa,
            &self.compact_message,
            self.history.items[s.from..s.cut],
        ) catch |err| return switch (err) {
            error.OutOfMemory => self.fail("out of memory for history", .{}),
            error.Corrupt => self.fail("history holds a message the summary cannot read", .{}),
        };
        self.summaryByPrompt();
    }

    fn summaryByPrompt(self: *Engine) void {
        const s = &self.summarizing.?;
        s.server = false;
        s.block = false;
        s.tools = false;
        s.blocks = 0;
        s.in_message = false;
        self.summary_text.clearRetainingCapacity();
        self.summaryAttempt();
    }

    /// The summary arrived: history becomes the summary and the messages kept after it (C2), the
    /// steers held join it (C11), and the turn's model call goes out through a boundary, which
    /// compacts nothing again before a reply (C7).
    fn commitSummary(self: *Engine) void {
        const s = self.summarizing.?;
        self.segment.clearRetainingCapacity();
        self.writeSummary(s) catch return self.fail("out of memory for history", .{});
        if (self.journal_on) {
            // J5: the step's result holds the cut and the summary message, so one stored record
            // switches history.
            self.beginStore() catch return self.fail("out of memory for a journal record", .{});
            self.writeSummaryResult(
                s,
                self.segment.items,
                compaction.shrinks(&self.cstate, self.summaryEstimate(self.segment.items)),
            ) catch return self.fail("out of memory for a journal record", .{});
            self.storeResult(self.jstate.batch);
        }
        self.applySummary(self.segment.items, self.model);
    }

    /// Swaps history for the summary message `bytes`, received or replayed. A block belongs to
    /// `writer`, which is empty when the journal did not record it.
    fn applySummary(self: *Engine, bytes: []const u8, writer: []const u8) void {
        const s = self.summarizing.?;
        // Reserved before the core commits, so a run that fails for memory leaves history whole.
        const summary = self.gpa.dupe(u8, bytes) catch
            return self.fail("out of memory for history", .{});
        const block_model = self.gpa.dupe(u8, if (s.server) writer else "") catch {
            self.gpa.free(summary);
            return self.fail("out of memory for history", .{});
        };
        const plan = self.cstep(.{ .summarized = self.summaryEstimate(bytes) });
        if (plan != .commit) {
            self.gpa.free(summary);
            self.gpa.free(block_model);
        }
        switch (plan) {
            .commit => {},
            .discard => |steers| return self.discardSummary(steers),
            .fail => return self.fail("the summary is no smaller than the history it replaces", .{}),
            else => unreachable,
        }
        std.debug.assert(plan.commit.steers == self.held_len);
        self.gpa.free(self.block_model);
        self.block_model = block_model;
        // C4: history changes here and nowhere before, in one swap.
        for (self.history.items[0..s.cut]) |segment| self.gpa.free(segment);
        self.digest_len = 0;
        self.history.items.len = compaction.pack(
            []u8,
            self.history.items,
            @intCast(s.cut),
            summary,
        ).len;
        self.traceSync();
        self.dropped += s.cut;
        // The summary is in the step's result, and the kept segments were in earlier records.
        self.mark = @intCast(self.history.items.len);
        self.compacted = s.server and self.on(.claude);
        self.summarizing = null;
        self.usage.input_tokens +|= s.usage.input;
        self.usage.output_tokens +|= s.usage.output;
        self.cost +|= self.costOf(summaryTokens(s.usage));
        self.emit(.{ .model_compaction_completed = .{ .after_model_call_index = s.after, .usage = .{
            .input_tokens = s.usage.input,
            .cache_creation_input_tokens = s.usage.cache_write,
            .cache_read_input_tokens = s.usage.cache_read,
            .output_tokens = s.usage.output,
        } } });
        // A manual compaction ends here, and its `run.completed` is not emitted.
        if (s.mode == .manual) return self.endRun(
            .{
                .run_completed = .{
                    .status = .completed,
                    .model = self.model,
                    .input_tokens = 0,
                    .output_tokens = 0,
                },
            },
            .completed,
        );
        const held = self.held[0..self.held_len];
        self.held_len = 0;
        self.readSteers(held) catch return self.fail("out of memory for history", .{});
        self.traceSync();
        self.takeSteers(.boundary);
    }

    /// The estimates the compaction core weighs a summary message `bytes` by: the request after
    /// the commit, the summary alone, and the segments before the cut it replaces (C19).
    fn summaryEstimate(self: *const Engine, bytes: []const u8) compaction.Summary {
        const s = self.summarizing.?;
        const summary = estimateTokens(bytes);
        var tokens: u64 = summary +| self.request_overhead / 4;
        for (self.history.items[s.cut..]) |segment| tokens +|= estimateTokens(segment);
        const held = self.steerTokens(self.held[0..self.held_len]);
        tokens +|= held;
        var replaced: u64 = 0;
        for (self.history.items[0..s.cut]) |segment| replaced +|= estimateTokens(segment);
        return .{ .tokens = tokens, .summary = summary, .replaced = replaced, .held = held };
    }

    /// C19: the automatic compaction's summary is no smaller than what it replaces, so history
    /// stays as it was, the steers held join it, and the turn's call goes out through a boundary
    /// that compacts nothing again before a reply (C7).
    fn discardSummary(self: *Engine, steers: u8) void {
        const s = self.summarizing.?;
        std.debug.assert(steers == self.held_len);
        self.summarizing = null;
        self.usage.input_tokens +|= s.usage.input;
        self.usage.output_tokens +|= s.usage.output;
        self.cost +|= self.costOf(summaryTokens(s.usage));
        self.emit(.{ .model_compaction_failed = .{
            .after_model_call_index = s.after,
            .message = "the summary is no smaller than the history it replaces",
        } });
        const held = self.held[0..self.held_len];
        self.held_len = 0;
        // The steers join after `mark`, so the next model step's intent stores them.
        self.readSteers(held) catch return self.fail("out of memory for history", .{});
        self.traceSync();
        self.takeSteers(.boundary);
    }

    /// Starts the manual compaction the `compact` command planned: one summary step over the
    /// whole history, with no prompt.
    fn beginManual(self: *Engine) void {
        self.request_id = self.manual_id.items;
        self.prompt = &.{};
        self.prompt_files = &.{};
        self.call_index = 0;
        self.usage = .{};
        self.cost = 0;
        self.openJournal(self.manual_resumed);
        self.manual_resumed = false;
        self.mark = @intCast(self.history.items.len);
        self.round_reply = false;
        self.startSummary(
            .{ .cut = self.cstate.cut, .mode = .manual, .asking = self.cstate.asking, .steers = 0 },
        );
    }

    /// Writes the summary's history message into `segment`.
    fn writeSummary(self: *Engine, s: Summarizing) error{ OutOfMemory, Full }!void {
        const resumes = s.mode != .manual;
        if (self.onResponses() or self.on(.gemini)) {
            // The prompts the budget keeps, newest first, then back in order.
            var kept: std.ArrayList([]const u8) = .empty;
            defer kept.deinit(self.gpa);
            var budget = if (self.on(.grok))
                grok.kept_prompt_tokens
            else
                codex.keptPromptTokens(s.server);
            var bytes: u32 = 0;
            var i = s.cut;
            newest: while (i > 0) {
                i -= 1;
                var items: std.ArrayList([]const u8) = .empty;
                defer items.deinit(self.gpa);
                var at: u32 = 0;
                while (codex.nextItem(self.history.items[i], &at)) |item| {
                    const keep = if (self.on(.grok))
                        grok.keptPrompt(item)
                    else if (self.on(.gemini))
                        gemini.keptPrompt(item)
                    else
                        codex.keptPrompt(item);
                    if (keep) try items.append(self.gpa, item);
                }
                var k = items.items.len;
                while (k > 0) {
                    k -= 1;
                    const tokens = estimateTokens(items.items[k]);
                    if (tokens > budget) break :newest;
                    budget -= tokens;
                    // The token budget bounds the kept bytes to a few MiB at most.
                    bytes += @intCast(items.items[k].len + 1);
                    try kept.append(self.gpa, items.items[k]);
                }
            }
            std.mem.reverse([]const u8, kept.items);
            if (self.on(.gemini)) {
                try self.segment.ensureTotalCapacity(
                    self.gpa,
                    bytes + self.summary_text.items.len * 6 + 2048,
                );
                var out: json.Out = .init(self.segment.allocatedSlice());
                try gemini.writeSummary(&out, kept.items, self.summary_text.items);
                self.segment.items.len = out.len;
                return;
            }
            const context = 16384 + self.workdir.len * 12 + self.timezone.len * 6 +
                self.contextBytes();
            try self.segment.ensureTotalCapacity(
                self.gpa,
                bytes + context +
                    (self.summary_text.items.len + self.summary_signature.items.len) * 6 + 2048,
            );
            var out: json.Out = .init(self.segment.allocatedSlice());
            if (self.on(.grok)) try grok.writeSummary(
                &out,
                self.grokOptions(),
                kept.items,
                self.summary_text.items,
            ) else try codex.writeSummary(
                &out,
                self.codexOptions(),
                self.history.items.len + self.dropped,
                kept.items,
                s.server,
                self.summary_text.items,
                self.summary_signature.items,
            );
            self.segment.items.len = out.len;
            return;
        }
        if (self.on(.generic)) return summary_mod.writeMessage(
            self.gpa,
            &self.segment,
            self.history.items[0..s.cut],
            self.summary_text.items,
        ) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt => error.Full,
        };
        if (s.server) {
            try self.segment.ensureTotalCapacity(
                self.gpa,
                (self.summary_text.items.len + self.summary_signature.items.len) * 6 + 2048,
            );
            var out: json.Out = .init(self.segment.allocatedSlice());
            try claude.writeCompactionMessage(
                &out,
                self.summary_text.items,
                self.summary_signature.items,
                resumes,
                s.kept,
            );
            self.segment.items.len = out.len;
            return;
        }
        var names: [64][]const u8 = undefined;
        const tools_used = claude.toolsUsed(self.history.items[0..s.cut], &names);
        var names_len = tools_used.len * 2;
        for (tools_used) |name| names_len += name.len;
        // `compactSummary` works in the signature buffer, which the prompt path does not use.
        self.summary_signature.clearRetainingCapacity();
        try self.summary_signature.ensureTotalCapacity(
            self.gpa,
            2 * self.summary_text.items.len + 16,
        );
        const summary = claude.compactSummary(
            self.summary_text.items,
            self.summary_signature.allocatedSlice(),
        );
        try self.segment.ensureTotalCapacity(self.gpa, (summary.len + names_len) * 6 + 2048);
        var out: json.Out = .init(self.segment.allocatedSlice());
        try claude.writeSummaryMessage(&out, summary, tools_used, resumes, s.kept);
        self.segment.items.len = out.len;
    }

    /// The messages of the next request: history, or for a summary call the history before the
    /// cut, which the prompt path follows with `compact.md`.
    fn requestHistory(self: *Engine) error{OutOfMemory}![]const []const u8 {
        const s = self.summarizing orelse return self.history.items;
        const before = self.history.items[s.from..s.cut];
        if (self.onResponses() or self.on(.generic) or self.on(.gemini)) {
            // The codex and grok requests end with the trigger or the prompt, the gemini one with
            // the prompt, and the generic one with the notes request `startSummary` wrote.
            if (!self.on(.generic)) {
                self.compact_message.clearRetainingCapacity();
                try self.compact_message.ensureTotalCapacity(self.gpa, 4096);
                var out: json.Out = .init(self.compact_message.allocatedSlice());
                const written = if (self.on(.grok))
                    grok.writeSummaryRequest(&out)
                else if (self.on(.gemini))
                    gemini.writeSummaryRequest(&out)
                else
                    codex.writeSummaryRequest(&out, s.server);
                written catch unreachable;
                self.compact_message.items.len = out.len;
            }
            const parts = &self.summary_parts;
            parts.clearRetainingCapacity();
            try parts.ensureTotalCapacity(self.gpa, before.len + 1);
            parts.appendSliceAssumeCapacity(before);
            parts.appendAssumeCapacity(self.compact_message.items);
            return parts.items;
        }
        if (s.server) return before;
        if (self.compact_message.items.len == 0) {
            try self.compact_message.ensureTotalCapacity(
                self.gpa,
                claude.compact_instructions.len * 2 + 64,
            );
            var out: json.Out = .init(self.compact_message.allocatedSlice());
            messages.writeTextMessage(&out, .user, claude.compact_instructions) catch unreachable;
            self.compact_message.items.len = out.len;
        }
        const parts = &self.summary_parts;
        parts.clearRetainingCapacity();
        try parts.ensureTotalCapacity(self.gpa, before.len + 1);
        parts.appendSliceAssumeCapacity(before);
        parts.appendAssumeCapacity(self.compact_message.items);
        return parts.items;
    }

    /// The compaction core's end of a turn: a running summary call fails or is cancelled with the
    /// run (C4), and otherwise the turn ends.
    fn endCompaction(self: *Engine, payload: events.Payload) void {
        if (self.summarizing) |s| {
            self.summarizing = null;
            self.held_len = 0;
            const failed = if (payload == .run_failed) payload.run_failed else return;
            self.emit(
                .{
                    .model_compaction_failed = .{
                        .after_model_call_index = s.after,
                        .message = failed.message,
                    },
                },
            );
            // C4: the run is over whatever ended it. `.failed` would fall back from the provider's
            // block to a local summary that no one asks for (C16), and leave the core compacting.
            // A summary the core refused has already ended the turn there.
            if (self.cstate.phase == .compacting) _ = self.cstep(.cancelled);
            std.debug.assert(self.cstate.phase == .idle);
            return;
        }
        if (self.cstate.phase == .tools or self.cstate.phase == .call) _ = self.cstep(.end);
    }

    fn clearNotices(self: *Engine) void {
        for (self.notices.items) |notice| self.gpa.free(notice);
        self.notices.clearRetainingCapacity();
        self.notice_bytes = 0;
    }

    /// Writes the queued notices into history and clears the queue: after a tool round as one
    /// system message, and at a hold's answer as one user message each.
    /// After a tool round, `hook_parts` holds the round's hook texts, escaped, which go first.
    fn appendNotices(
        self: *Engine,
        at: enum { round, hold },
        hook_parts: []const u8,
    ) error{ OutOfMemory, Full }!void {
        defer self.clearNotices();
        // Escaping grows a byte to at most 6, and the preamble and wrapping add under 1 KiB each.
        var capacity = hook_parts.len + 256;
        for (self.notices.items) |notice| capacity += notice.len * 6 + 1024;
        self.segment.clearRetainingCapacity();
        try self.segment.ensureTotalCapacity(self.gpa, capacity);
        if (hook_parts.len > 0 and !self.on(.claude)) {
            try self.segment.ensureTotalCapacity(self.gpa, self.hookBytes(hook_parts));
            var out: json.Out = .init(self.segment.allocatedSlice());
            try self.writeHookMessages(&out, .context, hook_parts, 0);
            try self.appendSegment(out.written());
            self.appended(1, estimateTokens(out.written()));
            if (self.notices.items.len == 0) return;
        }
        if (self.on(.gemini)) {
            for (self.notices.items) |notice| {
                var out: json.Out = .init(self.segment.allocatedSlice());
                try gemini.writeNotice(&out, notice);
                try self.appendSegment(out.written());
                self.appended(1, estimateTokens(out.written()));
            }
            return;
        }
        switch (at) {
            .round => {
                var out: json.Out = .init(self.segment.allocatedSlice());
                const parts = if (self.on(.claude)) hook_parts else "";
                try claude.writeRoundNotices(&out, parts, self.notices.items);
                try self.appendSegment(out.written());
                self.appended(1, estimateTokens(out.written()));
            },
            .hold => for (self.notices.items) |notice| {
                var out: json.Out = .init(self.segment.allocatedSlice());
                try claude.writeHeldNotice(&out, notice);
                try self.appendSegment(out.written());
                self.appended(1, estimateTokens(out.written()));
            },
        }
    }

    /// Runs until the engine can make no progress. Returns the number of operations waiting
    /// for the host.
    pub fn poll(self: *Engine) u32 {
        if (self.stopped) return 0;
        self.askHooks();
        while (true) {
            // A begin that fails ends its run, and the next queued request may start in its place.
            if (self.phase == .queued) {
                self.takeModel();
                if (self.manual) self.beginManual() else self.begin();
                continue;
            }
            if (self.phase == .tools) if (self.loggedCall()) |index| {
                self.takeVerdict(index);
                continue;
            };
            if (comptime serves(.claude) or serves(.codex)) {
                if (self.phase == .tools) if (self.localCall()) |index| {
                    self.answerLocal(index);
                    continue;
                };
            }
            if (comptime serves(.codex) or serves(.claude)) if (self.nest_replays.items.len > 0) {
                self.replayNest(self.nest_replays.orderedRemove(self.nextReplay()));
                continue;
            };
            const deferred = self.deferred orelse break;
            if (deferred == .resume_fetch) {
                if (self.stores.items.len != 0) break;
                for (self.cell_loop.state.slots) |slot| if (slot.busy) return 1;
            }
            self.deferred = null;
            self.replay(deferred);
        }
        const stores: u32 = @intCast(self.stores.items.len);
        if (self.phase == .tools) {
            var open_ops: u32 = 0;
            for (self.reply.calls.items) |call| open_ops += @intFromBool(call.op != 0);
            return open_ops + stores;
        }
        return @intFromBool(self.waiting != 0) + stores;
    }

    /// Answers one operation. `bytes` is valid only during the call. An answer to an operation
    /// the run no longer waits for, such as a read that raced a cancel or a close, is dropped.
    pub fn complete(self: *Engine, id: u64, status: u32, bytes: []const u8) Error!void {
        if (id == 0 or id >= self.next_op) return error.UnknownOperation;
        if (self.stopped) return;
        self.askHooks();
        // J2: the host stores records in order, so it answers the oldest first.
        if (self.stores.items.len > 0 and id == self.stores.items[0]) return self.onStored(
            status,
            bytes,
        );
        if (std.mem.indexOfScalar(
            u64,
            self.stores.items,
            id,
        ) != null) return error.UnknownOperation;
        // A cell lives across the model calls of its turn, so its answers come in any phase.
        if (comptime serves(.codex) or serves(.claude)) {
            if (comptime serves(.claude) or serves(.codex)) {
                if (self.onNestHook(id, status, bytes)) return;
            }
            if (self.onCellOp(id, status, bytes)) return;
        }
        switch (self.phase) {
            .fetching => {
                if (id != self.waiting) return;
                self.waiting = 0;
                // Status 0 and 1 are transport failures, with and without hope from a retry, and 2
                // a missed connect or head deadline, which the error reports as a timeout. After 3
                // the machine has no network, and the attempt does not count.
                if (status == 3) return self.transportFailed(.offline, bytes);
                if (status <= 2) return self.transportFailed(
                    .{ .transport = .{
                        .retryable = status != 1,
                        .timeout = status == 2,
                        .unsent = false,
                        .opened = false,
                    } },
                    bytes,
                );
                self.http_status = std.math.cast(u16, status) orelse 0;
                if (self.http_status / 100 != 2) {
                    const n = @min(bytes.len, self.error_head.len);
                    @memcpy(self.error_head[0..n], bytes[0..n]);
                    self.error_head_len = @intCast(n);
                }
                self.phase = .streaming;
                self.read();
            },
            .streaming => {
                if (id != self.waiting) return;
                self.waiting = 0;
                if (self.http_status / 100 != 2) return self.errorBody(status, bytes);
                // The stream had opened, so a timeout here is a stall.
                if (status != 0) return self.transportFailed(
                    .{ .transport = .{
                        .retryable = true,
                        .timeout = status == 2,
                        .unsent = false,
                        .opened = true,
                    } },
                    bytes,
                );
                // Some servers of Chat Completions close the stream after the finish reason and
                // send no `[DONE]`. The reply is whole by then.
                if (bytes.len == 0 and self.on(.generic) and
                    self.chat_reducer.phase == .finished) return self.onChatEvent("[DONE]");
                // Codex CLI names an early end `UnexpectedEnd` for both transports.
                if (bytes.len == 0) return if (self.on(.codex))
                    self.attemptFailed(
                        .incomplete,
                        "Responses WebSocket closed without a close frame",
                        .{},
                    )
                else if (self.on(.grok))
                    self.attemptFailed(
                        .incomplete,
                        "Responses stream ended before response.completed",
                        .{},
                    )
                else if (self.on(.generic))
                    // A stream that ends before its finish reason ends the turn without a retry.
                    self.attemptFailed(.invalid, "Chat Completions stream ended before [DONE]", .{})
                else if (self.on(.gemini))
                    self.attemptFailed(
                        .incomplete,
                        "Interactions stream ended before interaction.completed",
                        .{},
                    )
                else
                    self.attemptFailed(
                        .incomplete,
                        "Messages stream ended before message_stop",
                        .{},
                    );
                self.growFrame(bytes.len) catch
                    return self.fail("out of memory for an SSE event", .{});
                self.framer.push(
                    bytes,
                ) catch return self.fail(
                    "an SSE event exceeded {d} bytes",
                    .{self.mostEventBytes()},
                );
                while (self.phase == .streaming) {
                    const event = (self.framer.next() catch return self.fail(
                        "an SSE event names a type longer than {d} bytes",
                        .{core.sse.Framer.max_name},
                    )) orelse break;
                    self.growScratch(event.data.len) catch
                        return self.fail("out of memory for an SSE event", .{});
                    self.onEvent(event.name, event.data);
                }
                if (self.phase == .streaming and self.waiting == 0) self.read();
            },
            .retrying => {
                if (id != self.waiting) return;
                self.waiting = 0;
                // A host that could not start the timer says so, as a full timer table does, and
                // the run fails rather than retry at once. Any other answer means it fired.
                if (status != 0) return self.fail(
                    "the host could not time the retry's wait: {s}",
                    .{bytes[0..@min(bytes.len, 160)]},
                );
                const plan = retry.step(&self.attempt, .timer_fired);
                std.debug.assert(plan.send == self.attempt.attempt);
                self.send();
            },
            .holding => {
                if (id != self.waiting) return;
                self.waiting = 0;
                self.endHold();
            },
            .tools => {
                for (self.reply.calls.items, 0..) |*call, i| {
                    if (call.op != id) continue;
                    call.op = 0;
                    if (comptime serves(
                        .claude,
                    )) if (self.call_hooks[i].asking != .none) return self.onCallHook(
                        @intCast(i),
                        status,
                        bytes,
                    );
                    // Only the codex and claude harnesses run cells, so a build without them
                    // links none of this.
                    if (comptime serves(.codex) or serves(.claude)) if (self.isCellCall(call.*)) {
                        // In `ask` mode the call's permit is answered first, as any call's is.
                        if (self.calls[i].phase == .permitting) return self.onToolAnswer(
                            @intCast(i),
                            status,
                            bytes,
                        );
                        if (self.calls[i].phase != .running) return;
                        if (!self.onHand(call.*)) return self.onCellCall(@intCast(i), clock(bytes));
                        // The hand's result is JSON, and anything else is text.
                        if (bytes.len > 0 and (bytes[0] == '"' or bytes[0] == '[') and
                            (std.json.validate(
                                self.gpa,
                                bytes,
                            ) catch false)) return self.cellResult(@intCast(i), status == 0, bytes);
                        return self.textResult(@intCast(i), bytes);
                    };
                    return self.onToolAnswer(@intCast(i), status, bytes);
                }
            },
            .hooking => {
                if (comptime !serves(.claude)) unreachable;
                if (id != self.waiting) return;
                self.onTurnHook(status, bytes);
            },
            .selecting => {
                if (id != self.waiting) return;
                self.waiting = 0;
                if ((status != 0 and status != 2) or bytes.len == 0 or
                    !std.unicode.utf8ValidateSlice(bytes))
                    return self.fail("could not attach the selected hand", .{});
                self.hand_cells = status == 2;
                self.applyHand(bytes) catch return self.fail("out of memory for the hand", .{});
                if (self.jlog.len != 0) {
                    var head: reply_mod.Reader = .{ .bytes = self.jpayloads[0] };
                    const key = readKey(&head) catch unreachable;
                    if (!std.mem.eql(u8, key.scope, self.cell_scope.items))
                        return self.fail("the interrupted turn needs its original resource", .{});
                    self.openJournal(true);
                    if (self.stopped) return;
                }
                if (!self.turnHook()) self.beginPrompt();
            },
            .idle, .queued, .journaling, .closing => {},
        }
    }

    /// The source bytes of each tool's `input_schema` in a command that already parsed, in
    /// tool order. A schema is never decoded, so it reaches the model as the host wrote it,
    /// number spellings included, and the engine carries no float parser or dynamic JSON value.
    fn toolSchemas(
        arena: std.mem.Allocator,
        bytes: []const u8,
        count: u32,
    ) Error![]const []const u8 {
        return findToolSchemas(arena, bytes, count) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidCommand,
        };
    }

    fn findToolSchemas(
        arena: std.mem.Allocator,
        bytes: []const u8,
        count: u32,
    ) ![]const []const u8 {
        const schemas = try arena.alloc([]const u8, count);
        var scanner: std.json.Scanner = .initCompleteInput(arena, bytes);
        if (try scanner.next() != .object_begin) return error.InvalidCommand;
        while (true) {
            if (!try nextKeyIs(&scanner, arena, "tools")) {
                try scanner.skipValue();
                continue;
            }
            if (try scanner.next() != .array_begin) return error.InvalidCommand;
            for (schemas) |*schema| {
                if (try scanner.next() != .object_begin) return error.InvalidCommand;
                var found: ?[]const u8 = null;
                while (try scanner.peekNextTokenType() != .object_end) {
                    if (!try nextKeyIs(&scanner, arena, "input_schema")) {
                        try scanner.skipValue();
                        continue;
                    }
                    // Peeking moves the cursor past the colon and whitespace to the value's first
                    // byte.
                    if (found != null or
                        try scanner.peekNextTokenType() != .object_begin) return error.InvalidCommand;
                    const start = scanner.cursor;
                    try scanner.skipValue();
                    found = bytes[start..scanner.cursor];
                }
                _ = try scanner.next();
                schema.* = found orelse return error.InvalidCommand;
            }
            if (try scanner.next() != .array_end) return error.InvalidCommand;
            return schemas;
        }
    }

    /// The raw bytes of a top-level member of a command, or null when it has none.
    fn rawMember(arena: std.mem.Allocator, bytes: []const u8, name: []const u8) Error!?[]const u8 {
        return findMember(arena, bytes, name) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidCommand,
        };
    }

    fn findMember(arena: std.mem.Allocator, bytes: []const u8, name: []const u8) !?[]const u8 {
        var scanner: std.json.Scanner = .initCompleteInput(arena, bytes);
        if (try scanner.next() != .object_begin) return error.InvalidCommand;
        while (try scanner.peekNextTokenType() != .object_end) {
            const found = try nextKeyIs(&scanner, arena, name);
            // Peeking moves the cursor past the colon and whitespace to the value's first byte.
            _ = try scanner.peekNextTokenType();
            const start = scanner.cursor;
            try scanner.skipValue();
            if (found) return bytes[start..scanner.cursor];
        }
        return null;
    }

    /// Takes a structured output schema: `null` removes it, and any other value must be a schema
    /// `schema.check` accepts. It is kept minified, as Codex CLI serializes it.
    fn setOutputSchema(self: *Engine, arena: std.mem.Allocator, raw: []const u8) Error!void {
        if (std.mem.eql(u8, raw, "null")) return self.replace(&self.output_schema, "");
        json_schema.check(arena, raw) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidCommand,
        };
        // The schema comes from the host's command, so a length past 4 GiB is refused.
        if (raw.len > std.math.maxInt(u32)) return error.InvalidCommand;
        const min = try arena.alloc(u8, raw.len);
        var n: u32 = 0;
        var quoted = false;
        var escape = false;
        for (raw) |c| {
            const keep = quoted or (c != ' ' and c != '\n' and c != '\r' and c != '\t');
            if (quoted and !escape and c == '"') quoted = false else if (!quoted and
                c == '"') quoted = true;
            escape = quoted and !escape and c == '\\';
            if (!keep) continue;
            min[n] = c;
            n += 1;
        }
        std.debug.assert(n > 0);
        std.debug.assert(n <= raw.len);
        try self.replace(&self.output_schema, min[0..n]);
    }

    /// Reads an object key and reports whether it is `name`. Errors at the end of the object.
    fn nextKeyIs(scanner: *std.json.Scanner, arena: std.mem.Allocator, name: []const u8) !bool {
        return switch (try scanner.nextAlloc(arena, .alloc_if_needed)) {
            .string, .allocated_string => |key| std.mem.eql(u8, key, name),
            else => error.InvalidCommand,
        };
    }

    fn setHostTools(self: *Engine, list: anytype, schemas: []const []const u8) Error!void {
        var encoded: std.ArrayList(u8) = .empty;
        defer encoded.deinit(self.gpa);
        var functions: std.ArrayList(u8) = .empty;
        defer functions.deinit(self.gpa);
        var chat_tools: std.ArrayList(u8) = .empty;
        defer chat_tools.deinit(self.gpa);
        var steps_tools: std.ArrayList(u8) = .empty;
        defer steps_tools.deinit(self.gpa);
        var effects: std.ArrayList(HostTool) = .empty;
        errdefer freeHostTools(self.gpa, &effects);
        // The codex harness's MCP functions, each with its namespace and name (`HostTool.codex`),
        // which go into one namespace tool per server after the loop.
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const McpFunction = struct { tool: u32, json: []const u8 };
        var mcp_functions: std.ArrayList(McpFunction) = .empty;
        // Each tool's entry in Code Mode's `exec` description, rendered once here, since a
        // request writes only bytes.
        var nested: std.ArrayList(u8) = .empty;
        defer nested.deinit(self.gpa);
        var flat: std.ArrayList(u8) = .empty;
        defer flat.deinit(self.gpa);
        var nested_mcp: std.ArrayList(u8) = .empty;
        defer nested_mcp.deinit(self.gpa);
        var all_tools: std.ArrayList(AllTool) = .empty;
        for (list, schemas, 0..) |tool, schema, i| {
            if (tool.name.value.len == 0) return error.InvalidCommand;
            if ((serves(
                .claude,
            ) and (claude.toolInfo(
                tool.name.value,
                false,
            ) != null or claude.toolInfo(
                tool.name.value,
                true,
            ) != null)) or (serves(
                .codex,
            ) and (codex.toolInfo(
                tool.name.value,
                true,
                false,
            ) != null or codex.toolInfo(tool.name.value, false, true) != null)) or
                (serves(.grok) and grok.workspaceTool(tool.name.value) != null) or
                (serves(
                    .generic,
                ) and generic.toolInfo(tool.name.value) != null) or
                (serves(
                    .gemini,
                ) and gemini.toolInfo(tool.name.value) != null)) return error.InvalidCommand;
            const effect = std.meta.stringToEnum(
                claude.Effect,
                tool.effect.value,
            ) orelse return error.InvalidCommand;
            // A build without the claude or codex harness serves no MCP tool and links none of
            // their code, since `mcp_server` is then comptime empty.
            if (!serves_mcp and tool.server.value.len > 0) return error.InvalidCommand;
            const mcp_server: []const u8 = if (serves_mcp) tool.server.value else "";
            // An MCP tool is named `mcp__<server>__<tool>`, as Claude Code names it, after a
            // server `servers` declares.
            if (mcp_server.len > 0) {
                const declared = for (self.mcp_servers) |m| {
                    if (std.mem.eql(u8, m.name, mcp_server)) break true;
                } else false;
                if (!declared) return error.InvalidCommand;
                const rest = mcpToolName(
                    tool.name.value,
                    mcp_server,
                ) orelse return error.InvalidCommand;
                if (rest.len == 0) return error.InvalidCommand;
            }
            try encoded.appendSlice(self.gpa, if (i > 0) ",{\"name\":" else "{\"name\":");
            try appendJsonString(self.gpa, &encoded, tool.name.value);
            try encoded.appendSlice(self.gpa, ",\"description\":");
            try appendJsonString(self.gpa, &encoded, tool.description.value);
            // The schema's own bytes, minified: whitespace outside strings is dropped.
            try encoded.appendSlice(self.gpa, ",\"input_schema\":");
            const schema_start = encoded.items.len;
            try encoded.ensureUnusedCapacity(self.gpa, schema.len + 1);
            var in_string = false;
            var escaped = false;
            for (schema) |c| {
                if (in_string) {
                    in_string = escaped or c != '"';
                    escaped = !escaped and c == '\\';
                } else switch (c) {
                    ' ', '\t', '\r', '\n' => continue,
                    '"' => in_string = true,
                    else => {},
                }
                encoded.appendAssumeCapacity(c);
            }
            encoded.appendAssumeCapacity('}');
            // The Responses function object of a tool for the codex harness, as the
            // `codex-direct-ping` golden records it, with the same minified schema.
            // An MCP tool's function is named after the tool alone, inside its server's namespace,
            // as Codex CLI 0.174.0 sends it (`tests/oracle/codex/mcp.json`).
            var codex_name: std.ArrayList(u8) = .empty;
            var namespace_len: u32 = 0;
            if (serves(.codex)) {
                const a = arena_state.allocator();
                const function_name = if (mcp_server.len > 0) name: {
                    try codex_name.appendSlice(a, "mcp__");
                    try appendCodexName(a, &codex_name, mcp_server);
                    namespace_len = @intCast(codex_name.items.len);
                    try appendCodexName(a, &codex_name, mcpToolName(tool.name.value, mcp_server).?);
                    break :name codex_name.items[namespace_len..];
                } else tool.name.value;
                var function: std.ArrayList(u8) = .empty;
                try function.appendSlice(a, "{\"type\":\"function\",\"name\":");
                try appendJsonString(a, &function, function_name);
                const name_end = function.items.len;
                try function.appendSlice(a, ",\"description\":");
                try appendJsonString(a, &function, tool.description.value);
                try function.appendSlice(a, ",\"strict\":false,\"parameters\":");
                try function.appendSlice(a, encoded.items[schema_start .. encoded.items.len - 1]);
                try function.append(a, '}');
                // The same object, with the host's name in place of the namespaced one.
                if (flat.items.len > 0) try flat.append(self.gpa, ',');
                try flat.appendSlice(self.gpa, "{\"type\":\"function\",\"name\":");
                try appendJsonString(self.gpa, &flat, tool.name.value);
                try flat.appendSlice(self.gpa, function.items[name_end..]);
                if (mcp_server.len > 0) {
                    try mcp_functions.append(a, .{ .tool = @intCast(i), .json = function.items });
                } else {
                    if (functions.items.len > 0) try functions.append(self.gpa, ',');
                    try functions.appendSlice(self.gpa, function.items);
                }
            }
            // The Chat Completions function tool object.
            if (serves(.generic)) {
                try chat_tools.appendSlice(
                    self.gpa,
                    if (i > 0) ",{\"type\":\"function\",\"function\":{\"name\":" else "{\"type\":\"function\",\"function\":{\"name\":",
                );
                try appendJsonString(self.gpa, &chat_tools, tool.name.value);
                try chat_tools.appendSlice(self.gpa, ",\"description\":");
                try appendJsonString(self.gpa, &chat_tools, tool.description.value);
                try chat_tools.appendSlice(self.gpa, ",\"parameters\":");
                try chat_tools.appendSlice(
                    self.gpa,
                    encoded.items[schema_start .. encoded.items.len - 1],
                );
                try chat_tools.appendSlice(self.gpa, "}}");
            }
            // The Interactions function tool, `FunctionT` of `@google/genai` 3.12.0.
            if (serves(.gemini)) {
                try steps_tools.appendSlice(
                    self.gpa,
                    if (i > 0) ",{\"type\":\"function\",\"name\":" else "{\"type\":\"function\",\"name\":",
                );
                try appendJsonString(self.gpa, &steps_tools, tool.name.value);
                try steps_tools.appendSlice(self.gpa, ",\"description\":");
                try appendJsonString(self.gpa, &steps_tools, tool.description.value);
                try steps_tools.appendSlice(self.gpa, ",\"parameters\":");
                // The minified schema, and the brace that closes the Messages tool closes this one.
                try steps_tools.appendSlice(self.gpa, encoded.items[schema_start..]);
            }
            if (serves(.codex) or serves(.claude)) {
                var arena: std.heap.ArenaAllocator = .init(self.gpa);
                defer arena.deinit();
                const a = arena.allocator();
                var entry: std.ArrayList(u8) = .empty;
                try entry.appendSlice(a, "\n\n");
                core.declaration.appendEntry(
                    a,
                    &entry,
                    tool.name.value,
                    tool.description.value,
                    schema,
                    mcp_server.len == 0,
                ) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.InvalidSchema => error.InvalidCommand,
                };
                const into = if (mcp_server.len > 0) &nested_mcp else &nested;
                try into.ensureUnusedCapacity(self.gpa, entry.items.len * 6);
                var out: json.Out = .{
                    .buffer = into.allocatedSlice(),
                    .len = @intCast(into.items.len),
                };
                out.escaped(entry.items) catch unreachable;
                into.items.len = out.len;
                if (serves(.codex) and mcp_server.len > 0) try all_tools.append(
                    arena_state.allocator(),
                    try self.allToolEntry(
                        arena_state.allocator(),
                        tool.name.value,
                        tool.description.value,
                        mcp_server,
                        schema,
                    ),
                );
            }
            try effects.ensureUnusedCapacity(self.gpa, 1);
            const name = try self.gpa.dupe(u8, tool.name.value);
            const server = if (!serves_mcp) "" else self.gpa.dupe(u8, mcp_server) catch {
                self.gpa.free(name);
                return error.OutOfMemory;
            };
            const codex_owned = if (!serves(.codex)) "" else self.gpa.dupe(
                u8,
                codex_name.items,
            ) catch {
                self.gpa.free(name);
                self.gpa.free(server);
                return error.OutOfMemory;
            };
            effects.appendAssumeCapacity(
                .{
                    .name = name,
                    .effect = effect,
                    .waits = tool.waits,
                    .server = server,
                    .codex = codex_owned,
                    .namespace_len = namespace_len,
                },
            );
        }
        if (serves(.codex)) try self.appendNamespaces(
            &functions,
            effects.items,
            mcp_functions.items,
        );
        try self.replace(&self.host_functions, functions.items);
        try self.replace(&self.host_flat, flat.items);
        try self.replace(&self.host_chat, chat_tools.items);
        if (serves(.gemini)) try self.replace(&self.host_interactions, steps_tools.items);
        try self.replace(&self.host_tools, encoded.items);
        // The entries come from the host's command, so a length past 4 GiB is refused.
        const direct = std.math.cast(u32, nested.items.len) orelse return error.InvalidCommand;
        if (serves_mcp) try nested.appendSlice(self.gpa, nested_mcp.items);
        var all_tools_json: std.ArrayList(u8) = .empty;
        defer all_tools_json.deinit(self.gpa);
        if (serves(.codex)) try self.writeAllTools(&all_tools_json, all_tools.items);
        try self.replace(&self.host_nested, nested.items);
        if (serves(.codex)) try self.replace(&self.host_all_tools, all_tools_json.items);
        self.host_nested_direct = direct;
        const names = try self.gpa.alloc([]const u8, effects.items.len);
        errdefer self.gpa.free(names);
        for (names, effects.items) |*n, t| n.* = t.name;
        const waits = try self.gpa.alloc(bool, effects.items.len);
        errdefer self.gpa.free(waits);
        for (waits, effects.items) |*w, t| w.* = t.waits;
        // A build that serves no MCP tool keeps `host_servers` empty, which names no server.
        const servers = if (!serves_mcp) &.{} else try self.gpa.alloc(
            []const u8,
            effects.items.len,
        );
        for (servers, 0..) |*server, i| server.* = effects.items[i].server;
        self.clearHostEffects();
        self.host_effects = effects;
        self.host_names = names;
        self.host_servers = servers;
        self.host_waits = waits;
    }

    /// The most models that `spawn_agent` lists of one provider. OpenAI's 26 and Anthropic's 16 fit,
    /// and a router's hundreds would fill every request.
    const listed_models = 32;

    /// Renders the `provider` field of `spawn_agent`, whose text is zeptos's own. The first provider
    /// is the one this session runs on. A list of one leaves the field out, since there is no
    /// other to name.
    fn setAgentProviders(self: *Engine, list: anytype) Error!void {
        if (list.len < 2) {
            try self.replace(&self.providers_schema, "");
            return self.replace(&self.providers_types, "");
        }
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var ids: std.ArrayList(u8) = .empty;
        var union_: std.ArrayList(u8) = .empty;
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena, "The provider that runs the child and bills its use. Defaults to ");
        try text.appendSlice(arena, list[0].id.value);
        try text.appendSlice(arena, ". Another one needs a model of its own. Models by provider:");
        for (list, 0..) |entry, i| {
            if (entry.id.value.len == 0) return error.InvalidCommand;
            const id = try jsonText(arena, entry.id.value);
            if (i > 0) try ids.append(arena, ',');
            if (i > 0) try union_.appendSlice(arena, " | ");
            try ids.appendSlice(arena, id);
            try union_.appendSlice(arena, id);
            try text.appendSlice(arena, if (i > 0) "; " else " ");
            try text.appendSlice(arena, entry.id.value);
            const listed = entry.models.len > 0 and entry.models.len <= listed_models;
            if (!listed) try text.appendSlice(arena, ": any model it serves");
            if (listed) for (entry.models, 0..) |model, at| {
                try text.appendSlice(arena, if (at > 0) ", " else ": ");
                try text.appendSlice(arena, model.value);
            };
        }
        try text.append(arena, '.');
        const schema = try std.mem.concat(arena, u8, &.{
            "\"provider\":{\"type\":\"string\",\"enum\":[", ids.items,
            "],\"description\":",                           try jsonText(arena, text.items),
            "},",
        });
        const types = try jsonText(arena, try std.mem.concat(arena, u8, &.{
            "  // ", text.items, "\n  provider?: ", union_.items, ";\n",
        }));
        std.debug.assert(types.len > 2);
        // Both change or neither, so a failed allocation leaves the last list whole.
        const kept = try self.gpa.dupe(u8, schema);
        errdefer self.gpa.free(kept);
        try self.replace(&self.providers_types, types[1 .. types.len - 1]);
        self.gpa.free(self.providers_schema);
        self.providers_schema = kept;
    }

    /// The most labels that `spawn_agent` lists, and the most bytes of one, zeptos's own. Every
    /// request carries them.
    const max_labels = 16;
    const max_label_bytes = 64;

    /// Renders the `label` field of `spawn_agent`, whose text is zeptos's own. What a label means is
    /// the host's to say, in its instructions. An empty list leaves the field out.
    fn setAgentLabels(self: *Engine, list: anytype) Error!void {
        if (list.len > max_labels) return error.InvalidCommand;
        if (list.len == 0) {
            try self.replace(&self.labels_schema, "");
            return self.replace(&self.labels_types, "");
        }
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var ids: std.ArrayList(u8) = .empty;
        var union_: std.ArrayList(u8) = .empty;
        for (list, 0..) |label, i| {
            if (label.value.len == 0 or label.value.len > max_label_bytes) return error.InvalidCommand;
            for (label.value) |c| if (std.ascii.isControl(c)) return error.InvalidCommand;
            // A schema's `enum` holds each value once.
            for (list[0..i]) |other| if (std.mem.eql(u8, other.value, label.value))
                return error.InvalidCommand;
            const text = try jsonText(arena, label.value);
            if (i > 0) try ids.append(arena, ',');
            if (i > 0) try union_.appendSlice(arena, " | ");
            try ids.appendSlice(arena, text);
            try union_.appendSlice(arena, text);
        }
        const about = "What kind of agent this is, as your instructions define it.";
        const schema = try std.mem.concat(arena, u8, &.{
            "\"label\":{\"type\":\"string\",\"enum\":[", ids.items,
            "],\"description\":\"" ++ about ++ "\"},",
        });
        const types = try jsonText(arena, try std.mem.concat(arena, u8, &.{
            "  // " ++ about ++ "\n  label?: ", union_.items, ";\n",
        }));
        std.debug.assert(types.len > 2);
        // Both change or neither, as in `setAgentProviders`.
        const kept = try self.gpa.dupe(u8, schema);
        errdefer self.gpa.free(kept);
        try self.replace(&self.labels_types, types[1 .. types.len - 1]);
        self.gpa.free(self.labels_schema);
        self.labels_schema = kept;
    }

    /// `text` as a JSON string, in `arena`.
    fn jsonText(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
        // JSON escapes take at most six bytes for each byte.
        var out: json.Out = .init(try arena.alloc(u8, text.len * 6 + 2));
        out.string(text) catch unreachable;
        return out.written();
    }

    fn agentFields(self: *const Engine) claude.AgentFields {
        std.debug.assert((self.providers_schema.len == 0) == (self.providers_types.len == 0));
        std.debug.assert((self.labels_schema.len == 0) == (self.labels_types.len == 0));
        return .{
            .provider = .{ .schema = self.providers_schema, .types = self.providers_types },
            .label = .{ .schema = self.labels_schema, .types = self.labels_types },
        };
    }

    /// Takes the MCP servers of `settings`, in name order. A name repeats at most once.
    fn setMcpServers(self: *Engine, list: anytype) Error!void {
        const servers = try self.gpa.alloc(claude.McpServer, list.len);
        // At most `servers.len`, an allocation of 32-byte entries, so far below 2^32.
        var made: u32 = 0;
        errdefer {
            for (servers[0..made]) |m| {
                self.gpa.free(m.name);
                self.gpa.free(m.instructions);
            }
            self.gpa.free(servers);
        }
        for (list, servers) |entry, *server| {
            if (entry.name.value.len == 0) return error.InvalidCommand;
            const name = try self.gpa.dupe(u8, entry.name.value);
            const instructions = self.gpa.dupe(u8, entry.instructions.value) catch {
                self.gpa.free(name);
                return error.OutOfMemory;
            };
            server.* = .{ .name = name, .instructions = instructions };
            made += 1;
        }
        std.sort.insertion(claude.McpServer, servers, {}, struct {
            fn less(_: void, a: claude.McpServer, b: claude.McpServer) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);
        for (servers[1..], servers[0..servers.len -| 1]) |later, earlier| {
            if (std.mem.eql(u8, later.name, earlier.name)) return error.InvalidCommand;
        }
        std.debug.assert(made == servers.len);
        self.clearMcpServers();
        self.mcp_servers = servers;
    }

    fn clearMcpServers(self: *Engine) void {
        for (self.mcp_servers) |m| {
            self.gpa.free(m.name);
            self.gpa.free(m.instructions);
        }
        self.gpa.free(self.mcp_servers);
        self.mcp_servers = &.{};
    }

    /// An MCP tool's `ALL_TOOLS` entry: the tool's global name, and the JSON-escaped text that
    /// joins the tool's description, its server's instructions, and its declaration from
    /// `codex.mcp.all_tools`, as Codex CLI 0.174.0 lists one (`tests/oracle/codex/mcp.json`).
    /// Without instructions their part drops, as Codex adds no empty namespace prefix
    /// (`IndirectNamespacePrefixes`, `codex-rs/tools/src/indirect_namespace_prefixes.rs`).
    fn allToolEntry(
        self: *Engine,
        arena: std.mem.Allocator,
        name: []const u8,
        description: []const u8,
        server: []const u8,
        schema: []const u8,
    ) Error!AllTool {
        var declaration: std.ArrayList(u8) = .empty;
        core.declaration.appendDeclarationOf(
            arena,
            &declaration,
            name,
            schema,
            "CallToolResult",
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidSchema => error.InvalidCommand,
        };
        const instructions = for (self.mcp_servers) |m| {
            if (std.mem.eql(u8, m.name, server)) break std.mem.trim(u8, m.instructions, " \t\r\n");
        } else unreachable;
        // The template is JSON-escaped, so each value goes in escaped.
        const values = [_][]const u8{
            try escapeJson(arena, description),
            try escapeJson(arena, instructions),
            try escapeJson(arena, declaration.items),
        };
        const text = if (instructions.len == 0)
            try std.mem.concat(arena, u8, &.{ values[0], "\\n\\n", values[2] })
        else
            try fill(
                arena,
                codex.mcp.all_tools,
                &.{ "{description}", "{instructions}", "{declaration}" },
                &values,
            );
        return .{ .name = try core.declaration.globalName(arena, name), .escaped = text };
    }

    /// Writes the `ALL_TOOLS` entries as a JSON array in name order, or nothing for none.
    fn writeAllTools(
        self: *Engine,
        out: *std.ArrayList(u8),
        entries: []AllTool,
    ) error{OutOfMemory}!void {
        std.sort.insertion(AllTool, entries, {}, struct {
            fn less(_: void, a: AllTool, b: AllTool) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);
        for (entries, 0..) |entry, i| {
            try out.appendSlice(self.gpa, if (i == 0) "[{\"name\":" else ",{\"name\":");
            try appendJsonString(self.gpa, out, entry.name);
            try out.appendSlice(self.gpa, ",\"description\":\"");
            try out.appendSlice(self.gpa, entry.escaped);
            try out.appendSlice(self.gpa, "\"}");
        }
        if (entries.len > 0) try out.append(self.gpa, ']');
    }

    /// Appends one namespace tool per MCP server, in namespace order, each holding its server's
    /// functions in name order, as Codex CLI 0.174.0 sorts them (`tests/oracle/codex/mcp.json`).
    /// Two tools that share a namespace and a function name are refused, where Codex CLI renames
    /// one with a hash suffix.
    fn appendNamespaces(
        self: *Engine,
        functions: *std.ArrayList(u8),
        effects: []const HostTool,
        mcp_functions: anytype,
    ) Error!void {
        const Context = struct {
            effects: []const HostTool,
            fn less(
                context: @This(),
                a: @TypeOf(mcp_functions[0]),
                b: @TypeOf(mcp_functions[0]),
            ) bool {
                return std.mem.lessThan(
                    u8,
                    context.effects[a.tool].codex,
                    context.effects[b.tool].codex,
                ) or
                    (std.mem.eql(
                        u8,
                        context.effects[a.tool].codex,
                        context.effects[b.tool].codex,
                    ) and a.tool < b.tool);
            }
        };
        std.sort.insertion(
            @TypeOf(mcp_functions[0]),
            mcp_functions,
            Context{ .effects = effects },
            Context.less,
        );
        var current: []const u8 = "";
        for (mcp_functions, 0..) |function, at| {
            const tool = effects[function.tool];
            std.debug.assert(tool.namespace_len > 0);
            const namespace = tool.codex[0..tool.namespace_len];
            if (at > 0) {
                const before = effects[mcp_functions[at - 1].tool];
                if (std.mem.eql(
                    u8,
                    before.codex,
                    tool.codex,
                ) and before.namespace_len == tool.namespace_len) return error.InvalidCommand;
            }
            if (!std.mem.eql(u8, namespace, current)) {
                if (current.len > 0) try functions.appendSlice(self.gpa, "]}");
                if (functions.items.len > 0) try functions.append(self.gpa, ',');
                try functions.appendSlice(self.gpa, "{\"type\":\"namespace\",\"name\":");
                try appendJsonString(self.gpa, functions, namespace);
                try functions.appendSlice(self.gpa, ",\"description\":");
                try self.appendNamespaceDescription(functions, namespace, tool.server);
                try functions.appendSlice(self.gpa, ",\"tools\":[");
                current = namespace;
            } else try functions.append(self.gpa, ',');
            try functions.appendSlice(self.gpa, function.json);
        }
        if (current.len > 0) try functions.appendSlice(self.gpa, "]}");
    }

    /// A namespace's description is its server's instructions, trimmed. Without instructions it is
    /// Codex CLI's default (`default_namespace_description`, `codex-rs/tools/src/responses_api.rs`
    /// at rust-v0.174.0), read from source since no captured server lacks instructions.
    fn appendNamespaceDescription(
        self: *Engine,
        functions: *std.ArrayList(u8),
        namespace: []const u8,
        server: []const u8,
    ) Error!void {
        const instructions = for (self.mcp_servers) |m| {
            if (std.mem.eql(u8, m.name, server)) break m.instructions;
        } else unreachable;
        const trimmed = std.mem.trim(u8, instructions, " \t\r\n");
        if (trimmed.len > 0) return appendJsonString(self.gpa, functions, trimmed);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const text = try std.mem.concat(
            arena.allocator(),
            u8,
            &.{ "Tools in the ", namespace, " namespace." },
        );
        try appendJsonString(self.gpa, functions, text);
    }

    fn clearHostEffects(self: *Engine) void {
        for (self.host_effects.items) |t| freeHostTool(self.gpa, t);
        self.host_effects.deinit(self.gpa);
        self.host_effects = .empty;
        self.gpa.free(self.host_names);
        self.host_names = &.{};
        self.gpa.free(self.host_servers);
        self.host_servers = &.{};
        self.gpa.free(self.host_waits);
        self.host_waits = &.{};
    }

    /// A cell calls a host tool by its global name (`core.declaration`), so in Code Mode each
    /// host tool's global name is refused when a nested tool of the harness or another host
    /// tool has it. Codex CLI keeps the first tool of a name and drops the rest with a warning,
    /// and zeptos refuses instead, since the host owns its tool names.
    /// Renders the sandbox's TypeScript declaration as an entry of `exec`'s description. An
    /// empty declaration removes it.
    fn setSandbox(self: *Engine, declaration: []const u8) Error!void {
        if (declaration.len == 0) return self.replace(&self.sandbox_nested, "");
        const heading = "\n\n### `sandbox`\nThe session's sandbox, which every cell shares: " ++
            "JavaScript, Python, a shell, and files under `/workspace`, which last across " ++
            "cells.\n\nexec tool declaration:\n```ts\n";
        const text = std.mem.trimEnd(u8, declaration, &std.ascii.whitespace);
        const entry = try std.mem.concat(self.gpa, u8, &.{ heading, text, "\n```" });
        defer self.gpa.free(entry);
        // JSON escapes take at most six bytes for each byte.
        const buf = try self.gpa.alloc(u8, entry.len * 6);
        defer self.gpa.free(buf);
        var out: json.Out = .init(buf);
        out.escaped(entry) catch unreachable;
        std.debug.assert(out.len >= entry.len);
        try self.replace(&self.sandbox_nested, out.written());
    }

    /// Joins the entries `exec` declares, the sandbox's first, as `code_nested`.
    fn joinNested(self: *Engine) Error!void {
        const sandbox = if (self.code_mode and !self.harness_tools) self.sandbox_nested else "";
        const joined = try std.mem.concat(self.gpa, u8, &.{ sandbox, self.host_nested });
        self.gpa.free(self.code_nested);
        self.code_nested = joined;
        self.code_nested_direct = @intCast(sandbox.len + self.host_nested_direct);
        std.debug.assert(self.code_nested_direct <= self.code_nested.len);
    }

    fn checkNested(self: *const Engine) Error!void {
        // A build without the codex and claude harnesses runs no cells.
        if (comptime !(serves(.codex) or serves(.claude))) return;
        for (self.host_names, 0..) |name, i| {
            const global = try core.declaration.globalName(self.gpa, name);
            defer self.gpa.free(global);
            if (self.harness_tools and nestedTool(
                self.on(.claude),
                self.agents,
                global,
            )) return error.InvalidCommand;
            for (self.host_names[0..i]) |earlier| if (core.declaration.isGlobalName(
                earlier,
                global,
            )) return error.InvalidCommand;
        }
    }

    /// Admission facts for a tool name: the harness catalog, then the host's tools.
    fn toolInfo(self: *const Engine, name: []const u8) ?claude.ToolInfo {
        // The engine answers `StructuredOutput` itself, with no effect on the world.
        if (self.outputTool(name)) return .{
            .name = "StructuredOutput",
            .effect = .none,
            .gated = false,
        };
        // A session without the harness's tools knows only `exec` and `wait` of its catalog.
        const catalog = self.harness_tools or self.code_mode;
        if (catalog and self.on(.claude)) if (claude.toolInfo(name, self.code_mode)) |info|
            return info;
        if (catalog and self.on(
            .codex,
        )) if (codex.toolInfo(
            name,
            codex.known(self.model) != null,
            self.code_mode,
        )) |info| return info;
        if (self.harness_tools and self.on(.grok)) if (grok.toolInfo(name)) |info| return info;
        if (self.harness_tools and self.on(.generic)) if (generic.toolInfo(name)) |info|
            return info;
        if (self.harness_tools and self.on(.gemini)) if (gemini.toolInfo(name)) |info|
            return info;
        // A plain request offers the agent tools alone, so no host tool may answer a call.
        if (self.agents and self.on(.plain)) {
            for (claude.agent_names) |known| if (std.mem.eql(u8, known, name))
                return claude.toolInfo(name, false);
            return null;
        }
        for (self.host_effects.items) |t| if (std.mem.eql(u8, t.name, name))
            return .{ .name = t.name, .effect = t.effect, .gated = false };
        return null;
    }

    /// Whether the session runs `harness`, known at compile time when the build links no other
    /// family, so the other family's branches fold away.
    inline fn on(self: *const Engine, comptime harness: Harness) bool {
        if (!serves(harness)) return false;
        if (comptime only(harness)) return true;
        return self.harness == harness;
    }

    /// Whether the session speaks Responses: the codex or the grok harness.
    inline fn onResponses(self: *const Engine) bool {
        return self.on(.codex) or self.on(.grok);
    }

    fn replace(self: *Engine, field: *[]u8, value: []const u8) Error!void {
        const copy = try self.gpa.dupe(u8, value);
        self.gpa.free(field.*);
        field.* = copy;
    }

    /// The set of the events that a command lists by Claude Code's names.
    fn hookSet(list: []const json.String) error{InvalidCommand}!hooks.Set {
        var set: hooks.Set = .{};
        for (list) |name| set.add(hooks.parseEvent(name.value) orelse return error.InvalidCommand);
        return set;
    }

    /// Takes the events that a host with `Sink.hooks` has hooks for now.
    fn askHooks(self: *Engine) void {
        const ask = self.sink.hooks orelse return;
        const set: hooks.Set = .{ .bits = ask(self.sink.ctx) };
        if (set.bits != self.hook_set.bits) self.takeHooks(set);
    }

    /// Asks the host about the events of `set` from now on. The tools core learned ahead of time
    /// which calls wait for a verdict, so the ones that have not begun take it from `set`.
    fn takeHooks(self: *Engine, set: hooks.Set) void {
        self.hook_set = set;
        if (self.phase != .tools) return;
        const n = self.reply.calls.items.len;
        for (self.reply.calls.items, self.calls[0..n], self.call_hooks[0..n]) |call, *state, hook| {
            if (state.phase == .waiting) state.gated = hook.permit or self.preHooked(call);
        }
    }

    /// Moves the model a `switch` named into `model`, where a run reads it from its start.
    fn takeModel(self: *Engine) void {
        const model = self.next_model orelse return;
        if (self.prompts > 0 and !std.mem.eql(u8, model, self.model)) self.model_switched = true;
        self.gpa.free(self.model);
        self.model = model;
        self.next_model = null;
        self.price = self.next_price;
        if (self.next_provider) |provider| {
            self.gpa.free(self.provider);
            self.provider = provider;
            self.next_provider = null;
        }
        if (self.next_window) |n| self.window_tokens = if (n == 0) null else n;
        self.next_window = null;
    }

    /// Switches an idle session to `harness` and `model`. History holds the old harness's wire
    /// shape, which no model of the new one reads, so it becomes one user message in the new
    /// shape that holds its transcript (`transcript.zig`) after the new harness's context, as a
    /// session's first prompt carries it. With `journal` set a checkpoint that names the harness
    /// stores the new history in one record, so a crash leaves history in one shape or the other.
    fn convert(
        self: *Engine,
        harness: Harness,
        model: []const u8,
        provider: ?[]const u8,
        known: struct { window: ?u64, price: ?core.price.Price },
        rules: [2][]const u8,
    ) Error!void {
        if (self.phase != .idle) return error.Busy;
        // Agents run the root's settings, and a refused journal takes no more records.
        if (self.agents or (self.journal_on and self.broken != null)) return error.InvalidCommand;
        // Only the claude and codex harnesses offer Code Mode, and they and the grok harness offer
        // structured output.
        const direct = harness != .claude and harness != .codex;
        if (self.code_mode and direct) return error.InvalidCommand;
        if (self.output_schema.len > 0 and direct and harness != .grok) return error.InvalidCommand;
        const model_copy = try self.gpa.dupe(u8, model);
        errdefer self.gpa.free(model_copy);
        const provider_copy = try self.gpa.dupe(u8, provider orelse self.provider);
        errdefer self.gpa.free(provider_copy);
        const instructions = try self.gpa.dupe(u8, rules[0]);
        errdefer self.gpa.free(instructions);
        const skills = try self.gpa.dupe(u8, rules[1]);
        errdefer self.gpa.free(skills);
        const old_harness = self.harness;
        const old_model = self.model;
        const old_rules = [2][]u8{ self.instructions, self.skills };
        self.harness = harness;
        self.model = model_copy;
        // A transcript leaves out what the SessionStart hooks added, and a text that waits for the
        // next prompt has the old harness's shape. The hooks answer again, and history says which of
        // their texts it holds already (K10).
        self.session_started = false;
        self.session_context.clearRetainingCapacity();
        // The transcript below must fit the new model's window.
        const old_window = self.window_tokens;
        if (known.window orelse self.next_window) |n| self.window_tokens = if (n == 0) null else n;
        self.instructions = instructions;
        self.skills = skills;
        errdefer {
            self.harness = old_harness;
            self.model = old_model;
            self.window_tokens = old_window;
            self.instructions = old_rules[0];
            self.skills = old_rules[1];
        }
        if (self.code_mode) try self.checkNested();
        if (self.on(.generic)) try self.sizeChat();
        // Claude and plain share Messages, so only a switch across protocols converts, and a
        // build of one family links no transcript code.
        const segment: ?[]u8 = if (comptime !many_families)
            null
        else if (self.history.items.len == 0 or sharesHistory(old_harness, harness))
            null
        else
            try self.transcriptSegment(old_harness);
        errdefer comptime unreachable;
        self.gpa.free(old_model);
        self.gpa.free(self.provider);
        self.provider = provider_copy;
        self.price = known.price;
        for (old_rules) |text| self.gpa.free(text);
        if (self.next_model) |next| self.gpa.free(next);
        self.next_model = null;
        if (self.next_provider) |next| self.gpa.free(next);
        self.next_provider = null;
        self.next_window = null;
        // History kept in place names no new model, so the next claude prompt does.
        self.model_switched = segment == null and self.prompts > 0;
        if (segment) |s| {
            for (self.history.items) |old| self.gpa.free(old);
            // History lies in one request body of at most `request_bytes`, a u32.
            self.dropped += @intCast(self.history.items.len);
            self.history.items.len = 0;
            // History held at least one segment, so its capacity takes the transcript.
            self.history.appendAssumeCapacity(s);
            self.digest_len = 0;
            self.mark = 1;
            self.compacted = false;
            self.gpa.free(self.block_model);
            self.block_model = &.{};
            // The transcript leads history as a summary does, and the new model reads it.
            self.cstate.summary = true;
            self.cstate.foreign = false;
            self.cstate.len = 1;
            self.cstate.anchor = 1;
            self.cstate.estimate = estimateTokens(s);
            // The transcript carried the new harness's context.
            self.hand_switched = false;
        }
        // The checkpoint goes out whatever its size, since it records the harness.
        self.checkpoint(true);
    }

    /// History's transcript as one user message in the current harness's shape, after the
    /// context a session's first prompt carries. `from` wrote history. The transcript keeps the
    /// newest entries within half the current harness's compaction threshold, or 64,000 tokens
    /// without one, so the first request leaves room to compact.
    fn transcriptSegment(self: *Engine, from: Harness) Error![]u8 {
        const protocol = protocolOf(from);
        const tokens = (self.compactThreshold() orelse 128_000) / 2;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.gpa);
        transcript.write(
            self.gpa,
            &text,
            protocol,
            self.history.items,
            std.math.cast(usize, tokens *| 4) orelse std.math.maxInt(usize),
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt => error.Corrupt,
        };
        const capacity = text.items.len * 6 + 64 + 16384 + self.workdir.len * 12 +
            self.timezone.len * 6 + self.contextBytes() + self.session_context.items.len +
            self.prompt_context.items.len;
        const buffer = try self.gpa.alloc(u8, capacity);
        errdefer self.gpa.free(buffer);
        var out: json.Out = .init(buffer);
        const written = if (self.on(.codex))
            codex.writePrompt(
                &out,
                self.codexOptions(),
                self.history.items.len + self.dropped,
                text.items,
                &.{},
                true,
            )
        else if (self.on(.grok))
            grok.writePrompt(&out, self.grokOptions(), text.items, &.{}, true)
        else if (self.on(.generic))
            chat.writeTextMessage(&out, .user, text.items)
        else if (self.on(.gemini))
            interactions.writeUserInput(&out, text.items, &.{})
        else if (self.on(.claude))
            claude.writePrompt(&out, self.harnessOptions(), text.items, &.{}, .first)
        else
            messages.writeTextMessage(&out, .user, text.items);
        // The capacity covers each byte escaped as `\u00XX` and the harness's context.
        written catch return error.OutOfMemory;
        return self.shrink(buffer, out.written());
    }

    /// The wire shape `harness` writes history in.
    fn protocolOf(harness: Harness) transcript.Protocol {
        return switch (harness) {
            .claude, .plain => .messages,
            .codex, .grok => .responses,
            .generic => .chat,
            .gemini => .interactions,
        };
    }

    /// Whether `b` can send the history `a` wrote as it is. Codex and grok both write Responses
    /// items, but each vendor alone decrypts its reasoning, and xAI takes no freeform call.
    fn sharesHistory(a: Harness, b: Harness) bool {
        return protocolOf(a) == protocolOf(b) and (a == .grok) == (b == .grok);
    }

    fn harnessOptions(self: *const Engine) claude.Options {
        return .{
            .model = self.model,
            .max_tokens = if (self.max_tokens_set) self.max_tokens else claude.defaultMaxTokens(
                self.model,
            ) orelse self.max_tokens,
            .effort = if (self.effort_set) self.effort else claude.defaultEffort(
                self.model,
            ) orelse self.effort,
            .env = .{
                .workdir = self.workdir,
                .is_git = self.is_git,
                .platform = self.platform,
                .shell = self.shell,
                .os_version = self.os_version,
                .date = self.date,
            },
            .device_id = self.device_id,
            .session_id = self.session_id,
            .agents = self.agents,
            .relative_addressing = self.relative_addressing,
            .agent_fields = self.agentFields(),
            .host_tools = self.host_tools,
            .host_nested = self.code_nested,
            .mcp_servers = self.mcp_servers,
            .code_mode = self.code_mode,
            .output_schema = self.output_schema,
            .session_context = self.session_context.items,
            .prompt_context = self.prompt_context.items,
            .interrupted = self.interrupted,
            .instructions = self.instructions,
            .skills = self.skills,
            .system = self.system,
            .tools = self.harness_tools,
        };
    }

    /// Renders the hands summary for the hand `settings` names. An empty name removes it.
    fn setHand(
        self: *Engine,
        name: []const u8,
        workspace: ?[]const u8,
        tool_count: u32,
    ) Error!void {
        if (name.len == 0) return self.replace(&self.hands_note, "");
        const buf = try self.gpa.alloc(u8, 256 + name.len + (if (workspace) |w| w.len else 0));
        defer self.gpa.free(buf);
        var out: json.Out = .init(buf);
        codex.writeHands(
            &out,
            &.{.{ .name = name, .workspace = workspace, .tools = tool_count }},
        ) catch unreachable;
        try self.replace(&self.hands_note, out.written());
    }

    /// The bytes the hosts' texts in the codex harness's context take, each escaped.
    fn contextBytes(self: *const Engine) usize {
        return (self.hands_note.len + self.instructions.len + self.skills.len) * 6;
    }

    fn codexOptions(self: *const Engine) codex.Options {
        const known = codex.known(self.model);
        return .{
            .model = self.model,
            .effort = if (self.effort_set) self.effort else if (known) |k| k.effort else "low",
            .known = known,
            .env = .{
                .workdir = self.workdir,
                .shell = self.shell,
                .date = self.date,
                .timezone = self.timezone,
            },
            .session_id = self.session_id,
            .turn = self.turns,
            .host_tools = if (known != null and !known.?.lite)
                self.host_flat
            else
                self.host_functions,
            .host_nested = self.code_nested[0..self.code_nested_direct],
            .hands = self.hands_note,
            .instructions = self.instructions,
            .skills = self.skills,
            .hand_switched = self.hand_switched,
            .session_context = self.session_context.items,
            .prompt_context = self.prompt_context.items,
            .interrupted = self.interrupted,
            .code_mode = self.code_mode,
            .output_schema = self.output_schema,
            .agents = self.agents,
            .relative_addressing = self.relative_addressing,
            .agent_fields = self.agentFields(),
            .system = self.system,
            .tools = self.harness_tools,
        };
    }

    /// Sizes the generic harness's reducer buffers once, before the session's first request,
    /// so a session of another harness never holds them: in a safe build the allocator fills
    /// new memory, and the log is the reply's bound, 1 MiB by default. The log holds the reply's
    /// call ids, names, and arguments, which the reply holds too, so the reply's bound fits it.
    fn sizeChat(self: *Engine) Error!void {
        if (self.chat_log.len != 0) return;
        const chat_calls = try self.gpa.alloc(chat.Call, self.calls.len);
        errdefer self.gpa.free(chat_calls);
        const chat_log = try self.gpa.alloc(u8, self.limits.reply_bytes);
        self.gpa.free(self.chat_calls);
        self.gpa.free(self.chat_log);
        self.chat_calls = chat_calls;
        self.chat_log = chat_log;
    }

    /// The tag of the provider and model the session runs on.
    fn chatTag(self: *const Engine) chat.Tag {
        std.debug.assert(self.on(.generic) or self.on(.gemini));
        return chat.tagOf(self.provider, self.model);
    }

    /// The effort a child inherits, empty when the host set none and the harness leaves it to the
    /// API, whose default depends on the model and which may refuse a level it does not know.
    pub fn childEffort(self: *const Engine) []const u8 {
        std.debug.assert(self.agents);
        const named = self.on(.claude) or self.on(.codex);
        return if (named or self.effort_set) self.effort else "";
    }

    fn grokOptions(self: *const Engine) grok.Options {
        return .{
            .model = self.model,
            .effort = if (self.effort_set) self.effort else "",
            .max_tokens = if (self.max_tokens_set) self.max_tokens else null,
            .env = .{
                .workdir = self.workdir,
                .shell = self.shell,
                .date = self.date,
                .timezone = self.timezone,
            },
            .session_id = self.session_id,
            .host_tools = self.host_tools,
            .mcp_servers = self.mcp_servers,
            .output_schema = self.output_schema,
            .instructions = self.instructions,
            .skills = self.skills,
            .system = self.system,
            .agents = self.agents,
            .relative_addressing = self.relative_addressing,
            .agent_fields = self.agentFields(),
            .tools = self.harness_tools,
        };
    }

    fn geminiOptions(self: *const Engine) gemini.Options {
        return .{
            .model = self.model,
            .reader = self.chatTag(),
            .env = .{
                .workdir = self.workdir,
                .shell = self.shell,
                .date = self.date,
                .timezone = self.timezone,
            },
            .ask = self.permission_mode == .ask,
            .host_tools = self.host_interactions,
            .instructions = self.instructions,
            .skills = self.skills,
            .system = self.system,
            .agents = self.agents,
            .relative_addressing = self.relative_addressing,
            .agent_fields = self.agentFields(),
            .tools = self.harness_tools,
            .effort = if (self.effort_set) self.effort else "",
            .max_tokens = if (self.max_tokens_set) self.max_tokens else null,
            .summary = self.summarizing != null,
        };
    }

    fn genericOptions(self: *const Engine) generic.Options {
        return .{
            .model = self.model,
            .reader = self.chatTag(),
            .env = .{
                .timezone = self.timezone,
                .workdir = self.workdir,
                .shell = self.shell,
                .date = self.date,
            },
            .ask = self.permission_mode == .ask,
            .host_tools = self.host_chat,
            .instructions = self.instructions,
            .skills = self.skills,
            .system = self.system,
            .agents = self.agents,
            .relative_addressing = self.relative_addressing,
            .agent_fields = self.agentFields(),
            .tools = self.harness_tools,
            // The provider keeps its own default unless the caller set one.
            .effort = if (self.effort_set) self.effort else "",
        };
    }

    fn begin(self: *Engine) void {
        self.state = .{ .max_calls = self.limits.model_calls };
        self.call_index = 0;
        self.steers = 0;
        self.usage = .{};
        self.cost = 0;
        self.emit(.{ .input_accepted = .{
            .session_id = self.session_id,
            .text = self.prompt,
            .files = self.prompt_files,
            .meta = self.requests.items[self.inbox.running].meta,
        } });
        self.emit(.{ .run_started = .{ .model = self.model } });
        // A turn after a refusal or a failed store would append to a log with an open turn.
        if (self.journal_on) if (self.broken) |message| return self.failWith(message);
        self.turns += 1;
        self.mark = @intCast(self.history.items.len);
        const request = self.requests.items[self.inbox.running];
        const hand = request.hand;
        // Recovery can append interrupted receipts. Resolve a named hand before touching the log.
        if (!request.resumed or hand.len == 0) self.openJournal(request.resumed);
        if (self.stopped) return;
        if (hand.len != 0) {
            self.phase = .selecting;
            self.waiting = self.nextId();
            const header: OpHeader = .{
                .id = self.waiting,
                .node = 0,
                .stream = 0,
                .hand = 0,
                .kind = .select_hand,
                .flags = 0,
                .len = @intCast(hand.len),
                .limit = 0,
            };
            return self.sink.op(self.sink.ctx, &header, hand);
        }
        if (self.turnHook()) return;
        self.beginPrompt();
    }

    /// Named hands are a zeptos host policy. Refresh the harness context on a switch without
    /// rewriting earlier turns or offering the model a choice of machines.
    fn applyHand(self: *Engine, workdir: []const u8) Error!void {
        std.debug.assert(self.phase == .selecting);
        std.debug.assert(self.waiting == 0);
        const hand = self.requests.items[self.inbox.running].hand;
        if (std.mem.eql(u8, self.active_hand, hand) and std.mem.eql(u8, self.workdir, workdir)) return;
        const id = try self.gpa.dupe(u8, hand);
        errdefer self.gpa.free(id);
        const dir = try self.gpa.dupe(u8, workdir);
        errdefer self.gpa.free(dir);
        const note = if (serves(.codex) and self.on(.codex))
            try self.gpa.print("Selected hand: {s}", .{hand})
        else
            null;
        errdefer if (note) |s| self.gpa.free(s);
        try self.bindResource(hand, workdir);
        if (note) |s| {
            self.gpa.free(self.hands_note);
            self.hands_note = s;
        }
        self.gpa.free(self.active_hand);
        self.active_hand = id;
        self.gpa.free(self.workdir);
        self.workdir = dir;
        self.hand_switched = true;
    }

    /// The application versions semantics the engine cannot inspect. The schema digest catches
    /// accidental drift. Compare the actual target strings, never a digest of a room or path.
    fn bindResource(self: *Engine, hand: []const u8, workspace: ?[]const u8) error{OutOfMemory}!void {
        if (workspace == null and self.resource_id.len == 0 and self.host_tools.len == 0)
            return self.cell_scope.clearRetainingCapacity();
        var scope: std.ArrayList(u8) = .empty;
        errdefer scope.deinit(self.gpa);
        try appendJsonString(self.gpa, &scope, self.resource_id);
        try appendJsonString(self.gpa, &scope, hand);
        try appendJsonString(self.gpa, &scope, workspace orelse "");
        var contract: std.hash.Fnv1a_64 = .init();
        contract.update(self.host_tools);
        for (self.host_effects.items) |tool| contract.update(@tagName(tool.effect));
        contract.update(&.{ @intFromBool(self.harness_tools), @intFromBool(self.code_mode) });
        try scope.print(self.gpa, "{x}", .{contract.final()});
        self.cell_scope.deinit(self.gpa);
        self.cell_scope = scope;
    }

    /// The prompt joins history and the turn's first call goes out, once the hooks before it
    /// answered.
    fn beginPrompt(self: *Engine) void {
        // Between turns, before the prompt joins history, so the core's length still equals it.
        self.syncForeign();
        // The prompt joins history at admission, so the input is recorded before the call.
        self.appendPrompt() catch |err| return switch (err) {
            error.OutOfMemory => self.fail("out of memory for the prompt", .{}),
            error.Full => self.fail("history is full", .{}),
        };
        self.prompts += 1;
        self.round_reply = false;
        self.cstate.threshold = self.compactThreshold();
        self.cstate.provider = self.providerCompacts();
        // The prompt's text joins the estimate before the first call.
        _ = self.cstep(.{ .prompt = estimateTokens(self.prompt) });
        self.output.clearRetainingCapacity();
        // Only the claude harness takes the output through a tool call, which the turn awaits.
        // `onHeld` looks for Stop hooks when the turn would end, since a host may add one by then.
        const plan = self.tstep(.{ .start = .{
            .schema = self.output_schema.len > 0 and self.on(.claude),
            .stop = true,
        } });
        std.debug.assert(plan.send);
        self.boundary(&.{});
    }

    /// Sends the next hook operation before the turn's first call: SessionStart, once a session,
    /// then UserPromptSubmit. Returns whether one went out. A resumed turn sends none, since its
    /// stored prompt holds what their hooks added.
    fn turnHook(self: *Engine) bool {
        if (self.requests.items[self.inbox.running].resumed) return false;
        // A cancel can end the run before the SessionStart hooks answer. The next turn asks them
        // again, so their context is not lost.
        if (!self.session_started and self.hooked(.session_start))
            return self.sendTurnHook(.session_start);
        self.session_started = true;
        if (self.hooked(.user_prompt_submit)) return self.sendTurnHook(.user_prompt_submit);
        return false;
    }

    /// Sends the hook operation of `event`, which the run waits for in the `hooking` phase.
    fn sendTurnHook(self: *Engine, event: hooks.Event) bool {
        self.writeTurnHook(event) catch {
            self.fail("out of memory for a hook", .{});
            return true;
        };
        self.phase = .hooking;
        self.hooking = event;
        self.waiting = self.nextId();
        const header: OpHeader = .{
            .id = self.waiting,
            .node = 0,
            .stream = 0,
            .hand = 0,
            .kind = .hook,
            .flags = 0,
            .len = @intCast(self.segment.items.len),
            .limit = 0,
        };
        self.sink.op(self.sink.ctx, &header, self.segment.items);
        return true;
    }

    /// The input of a SessionStart, UserPromptSubmit, or Stop hook, into `segment`, with Claude
    /// Code 2.1.337's fields for the event and none of the host's.
    fn writeTurnHook(self: *Engine, event: hooks.Event) error{OutOfMemory}!void {
        self.segment.clearRetainingCapacity();
        try self.segment.print(self.gpa, "{{\"hook_event_name\":\"{s}\",", .{event.name()});
        switch (event) {
            // A session whose process ended before its first prompt joined history never started: its
            // `startup` hooks' texts are not in the log.
            .session_start => try self.segment.appendSlice(
                self.gpa,
                if (self.prompts > 0) "\"source\":\"resume\"}" else "\"source\":\"startup\"}",
            ),
            .user_prompt_submit => {
                try self.segment.appendSlice(self.gpa, "\"prompt\":");
                const prompt = if (self.asked_len > 0)
                    self.requests.items[self.asked[self.asked_at]].text
                else
                    self.prompt;
                try appendJsonString(self.gpa, &self.segment, prompt);
                try self.segment.append(self.gpa, '}');
            },
            .stop => {
                try self.segment.appendSlice(
                    self.gpa,
                    if (self.state.continues > 0)
                        "\"stop_hook_active\":true,"
                    else
                        "\"stop_hook_active\":false,",
                );
                // The reply holds its text escaped, so it goes in as a JSON string's body.
                try self.segment.appendSlice(self.gpa, "\"last_assistant_message\":\"");
                for (self.reply.texts.items) |range| try self.segment.appendSlice(
                    self.gpa,
                    self.reply.text(range),
                );
                try self.segment.appendSlice(self.gpa, "\"}");
            },
            .pre_tool_use, .post_tool_use => unreachable,
        }
    }

    /// The SessionStart, UserPromptSubmit, or Stop hooks answered.
    fn onTurnHook(self: *Engine, status: u32, bytes: []const u8) void {
        self.waiting = 0;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const outcome: hooks.Outcome = if (status == 0) hooks.merge(
            arena.allocator(),
            self.hooking,
            bytes,
        ) catch return self.fail("out of memory for a hook answer", .{}) else .{};
        switch (self.hooking) {
            .session_start => {
                self.session_started = true;
                self.addSessionContexts(
                    outcome.contexts,
                ) catch return self.fail("out of memory for a hook answer", .{});
                if (self.asked_len > 0) return self.askSteer();
                if (self.hooked(.user_prompt_submit)) {
                    _ = self.sendTurnHook(.user_prompt_submit);
                    return;
                }
                self.beginPrompt();
            },
            .user_prompt_submit => {
                if (self.asked_len > 0) return self.onSteerHook(outcome);
                // Claude Code 2.1.337 sends no model call for a blocked prompt, and its result
                // reads this text before the reason.
                if (outcome.decision == .deny) return self.failWith(
                    self.blockedText(outcome.reason),
                );
                self.writeContexts(
                    &self.prompt_context,
                    "UserPromptSubmit",
                    "",
                    outcome.contexts,
                ) catch return self.fail("out of memory for a hook answer", .{});
                self.beginPrompt();
            },
            .stop => {
                const plan = self.tstep(.{ .stopped = outcome.decision == .deny });
                if (self.state.reason == .model_calls) return self.capped();
                if (!plan.send) {
                    std.debug.assert(plan.finished);
                    std.debug.assert(self.state.phase == .completed);
                    return self.finish();
                }
                // L10: the blocked stop's reason goes to the model in the next call.
                self.appendStopFeedback(
                    outcome.reason,
                ) catch return self.fail("out of memory for history", .{});
                self.takeSteers(.call);
            },
            .pre_tool_use, .post_tool_use => unreachable,
        }
    }

    /// Claude Code's text for a blocked prompt, with as much of the reason as `failure_buffer`
    /// holds, cut at a character boundary.
    fn blockedText(self: *Engine, reason: []const u8) []const u8 {
        const prefix = "UserPromptSubmit operation blocked by hook:\n";
        var n = @min(reason.len, self.failure_buffer.len - prefix.len);
        while (n < reason.len and n > 0 and reason[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(self.failure_buffer[0..prefix.len], prefix);
        @memcpy(self.failure_buffer[prefix.len..][0..n], reason[0..n]);
        return self.failure_buffer[0 .. prefix.len + n];
    }

    /// Appends `part`, escaped hook texts, to `list` after a blank line when both hold some.
    fn joinPart(self: *Engine, list: *std.ArrayList(u8), part: []const u8) error{OutOfMemory}!void {
        if (part.len == 0) return;
        if (list.items.len > 0) try list.appendSlice(self.gpa, self.hookSeparator());
        try list.appendSlice(self.gpa, part);
    }

    /// Appends each added context as one hook text to `list`, escaped, after a blank line when
    /// `list` holds one already.
    fn writeContexts(
        self: *Engine,
        list: *std.ArrayList(u8),
        event: []const u8,
        tool: []const u8,
        contexts: []const []const u8,
    ) error{OutOfMemory}!void {
        for (contexts) |context| try self.writeHookPart(list, .context, event, tool, context);
    }

    /// Keeps the SessionStart texts for the next prompt, without those that the history holds (K10).
    /// A session that opened again runs its hooks again, and often reads the same text from them.
    fn addSessionContexts(
        self: *Engine,
        contexts: []const []const u8,
    ) error{OutOfMemory}!void {
        const list = &self.session_context;
        for (contexts) |context| {
            const before = list.items.len;
            try self.writeHookPart(list, .context, "SessionStart", "", context);
            const from = before + if (before > 0) self.hookSeparator().len else 0;
            if (self.holdsSessionText(list.items[from..])) list.items.len = before;
        }
    }

    /// Appends one hook text to `list`, escaped, after a blank line when `list` holds one.
    fn writeHookPart(
        self: *Engine,
        list: *std.ArrayList(u8),
        text: claude.HookText,
        event: []const u8,
        tool: []const u8,
        value: []const u8,
    ) error{OutOfMemory}!void {
        // Escaping grows a byte to at most 6, and the captured text adds under 512 bytes.
        try list.ensureUnusedCapacity(self.gpa, (event.len + tool.len + value.len) * 6 + 512);
        var out: json.Out = .{ .buffer = list.allocatedSlice(), .len = @intCast(list.items.len) };
        if (list.items.len > 0) out.raw(self.hookSeparator()) catch unreachable;
        // Only Claude Code labels a text with its event. The others add a block's reason as they add
        // a context.
        const written = if (self.on(.claude))
            claude.writeHookText(&out, text, event, tool, value)
        else if (self.on(.codex))
            codex.writeHookText(&out, .context, value)
        else
            generic.writeHookText(&out, .context, value);
        written catch unreachable;
        list.items.len = out.len;
    }

    /// What stands between two texts of a list. Claude Code joins them in one message. Elsewhere each
    /// is a message of its own, and no escaped text holds a line feed (`codex.hookParts`).
    fn hookSeparator(self: *const Engine) []const u8 {
        return if (self.on(.claude)) claude.hook_texts.separator else "\n";
    }

    /// The start and the end of a user message that holds one escaped text, in the shape of a harness
    /// that sends zeptos's own hook texts.
    fn hookFrame(self: *const Engine) [2][]const u8 {
        std.debug.assert(!self.on(.claude));
        std.debug.assert(!self.on(.codex));
        if (self.on(.grok)) return .{ grok.user_head, "\"}]}" };
        if (self.on(.generic)) return .{ "{\"role\":\"user\",\"content\":\"", "\"}" };
        if (self.on(.gemini)) return .{
            interactions.user_head ++ "{\"type\":\"text\",\"text\":\"",
            "\"}]}",
        };
        return .{ "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"", "\"}]}" };
    }

    /// A bound on what `writeHookMessages` writes for `parts`.
    fn hookBytes(self: *const Engine, parts: []const u8) usize {
        const count = std.mem.count(u8, parts, "\n") + 1;
        return parts.len + count * (128 + self.session_id.len * 6);
    }

    /// The hook texts of `parts`, escaped, as one message each, comma-joined. The first is item `first`
    /// of its segment, which the codex harness writes into its id.
    fn writeHookMessages(
        self: *const Engine,
        out: *json.Out,
        text: codex.HookText,
        parts: []const u8,
        first: u32,
    ) json.Error!void {
        std.debug.assert(parts.len > 0);
        std.debug.assert(!self.on(.claude));
        var it = codex.hookParts(parts);
        var n = first;
        while (it.next()) |part| {
            if (n > first) try out.byte(',');
            if (self.on(.codex)) {
                const segment = self.history.items.len + self.dropped;
                try codex.writeHookMessage(out, self.codexOptions(), segment, &n, text, part);
                continue;
            }
            const frame = self.hookFrame();
            try out.raw(frame[0]);
            try out.raw(part);
            try out.raw(frame[1]);
            n += 1;
        }
    }

    /// Whether history holds the SessionStart text `part`, escaped, as a message. A quote inside a
    /// text is escaped, so `":"` begins a message's own text.
    fn holdsSessionText(self: *const Engine, part: []const u8) bool {
        std.debug.assert(part.len > 0);
        if (self.on(.claude)) return claude.holdsSessionText(self.history.items, part);
        for (self.history.items) |segment| {
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, segment, from, part)) |at| {
                if (std.mem.endsWith(u8, segment[0..at], "\":\"") and
                    std.mem.startsWith(u8, segment[at + part.len ..], "\"}")) return true;
                from = at + 1;
            }
        }
        return false;
    }

    /// Whether `segment` is the message that a Stop hook's block added.
    fn isStopFeedback(self: *const Engine, segment: []const u8) bool {
        if (self.on(.claude)) return claude.isStopFeedback(segment);
        const marker = if (self.on(.codex)) codex.stop_marker else generic.stop_marker;
        const at = std.mem.indexOf(u8, segment, marker) orelse return false;
        // The message is the segment's only one, so its text is the first.
        return std.mem.endsWith(u8, segment[0..at], "\":\"");
    }

    /// The result of a call to `tool` that a PreToolUse hook denied, as text.
    fn deniedText(
        self: *Engine,
        tool: []const u8,
        reason: []const u8,
    ) error{OutOfMemory}![]u8 {
        if (self.on(.claude)) {
            const parts = claude.hook_texts.denied.parts;
            return self.gpa.print(
                "{s}PreToolUse:{s}{s}{s}{s}",
                .{ parts[0], tool, parts[1], reason, parts[2] },
            );
        }
        if (self.on(.codex)) return codex.deniedText(self.gpa, tool, reason);
        return generic.deniedText(self.gpa, tool, reason);
    }

    /// A blocked stop's feedback into history: Claude Code's user message and system message, or one
    /// user message on another harness.
    fn appendStopFeedback(self: *Engine, reason: []const u8) error{ OutOfMemory, Full }!void {
        self.segment.clearRetainingCapacity();
        const id_bytes = self.session_id.len * 6;
        try self.segment.ensureTotalCapacity(self.gpa, reason.len * 12 + id_bytes + 2048);
        var out: json.Out = .init(self.segment.allocatedSlice());
        if (self.on(.claude)) try claude.writeStopFeedback(&out, reason) else {
            const part = try self.gpa.alloc(u8, reason.len * 6 + 256);
            defer self.gpa.free(part);
            var text: json.Out = .init(part);
            if (self.on(.codex))
                try codex.writeHookText(&text, .stop, reason)
            else
                try generic.writeHookText(&text, .stop, reason);
            try self.writeHookMessages(&out, .stop, text.written(), 0);
        }
        try self.appendSegment(out.written());
        self.appended(1, estimateTokens(out.written()));
    }

    /// Starts a model call: its first attempt, under a fresh `core.retry` state. Every attempt
    /// of the call sends the same request, and only the call counts as a turn step. With
    /// `journal` set the call's step begins first, and it acts once its records are stored.
    fn startCall(self: *Engine) void {
        // The plain harness sends no tools but the agent tools.
        self.attempt = .{
            .tools_off = self.on(.plain) and !self.agents,
            .index = self.call_index,
            .seed = self.retry_seed,
        };
        if (!self.journal_on) return self.firstAttempt();
        self.phase = .journaling;
        self.restoreContext() catch return self.fail("out of memory for history", .{});
        self.beginCall(.model, self.historyDigest());
    }

    /// Begins the journal step of a model call. An eager one goes out at once, beside its intent,
    /// unless the host asked for a yield, whose safe point needs every record stored (J11).
    fn beginCall(self: *Engine, kind: journal.Kind, input: journal.Digest) void {
        std.debug.assert(kind.call());
        std.debug.assert(self.phase == .journaling);
        self.jstate.eager = self.eager_calls and !self.yield_asked;
        const plan = journal.step(&self.jstate, .{ .begin = .{ .kind = kind, .input = input } });
        self.carryJournal(plan);
        if (!self.jstate.eager or plan != .append) return;
        if (self.stopped or self.phase != .journaling) return;
        self.carryJournal(journal.step(&self.jstate, .pump));
    }

    fn firstAttempt(self: *Engine) void {
        const plan = retry.step(&self.attempt, .start);
        std.debug.assert(plan.send == 1);
        self.send();
    }

    fn appendPrompt(self: *Engine) error{ OutOfMemory, Full }!void {
        const harness_bytes: usize = if (self.onResponses())
            16384 + self.workdir.len * 12 + self.timezone.len * 6 + self.contextBytes()
        else if (self.on(.claude))
            8192
        else
            0;
        var file_buf: [attachments.max_count]attachments.Attachment = undefined;
        // The engine wrote the blob or checked it when the journal returned it.
        const files = attachments.decode(self.prompt_files, &file_buf) catch unreachable;
        const note_bytes: u32 = if (self.interrupted) 1024 else 0;
        const hook_bytes = self.hookBytes(self.session_context.items) +
            self.hookBytes(self.prompt_context.items);
        const capacity = self.prompt.len * 6 + 64 + harness_bytes + note_bytes + hook_bytes +
            attachments.overhead(files);
        // Reserved first, so the append below cannot fail after `shrink` moved the segment.
        try self.history.ensureUnusedCapacity(self.gpa, 1);
        const segment = try self.gpa.alloc(u8, capacity);
        errdefer self.gpa.free(segment);
        var out: json.Out = .init(segment);
        // The note shares the prompt's segment, so a replay, a summary's cut, and a checkpoint
        // take both or neither.
        if (self.interrupted and (self.on(.grok) or self.on(.generic) or self.on(.gemini))) {
            const note = generic.interrupted_text;
            if (self.on(.grok))
                try grok.writeUser(&out, note, &.{})
            else if (self.on(.generic))
                try chat.writeTextMessage(&out, .user, note)
            else
                try interactions.writeUserInput(&out, note, &.{});
            try out.byte(',');
        }
        // Claude Code and Codex CLI place the hooks' texts themselves.
        const places = self.on(.claude) or self.on(.codex);
        if (!places and self.session_context.items.len > 0) {
            try self.writeHookMessages(&out, .context, self.session_context.items, 0);
            try out.byte(',');
        }
        if (self.on(.codex)) {
            var options = self.codexOptions();
            if (!self.rules_sent) options.sent = codex.sentRules(self.history.items);
            try codex.writePrompt(
                &out,
                options,
                self.history.items.len + self.dropped,
                self.prompt,
                files,
                self.prompts == 0,
            );
        } else if (self.on(.grok))
            try grok.writePrompt(
                &out,
                self.grokOptions(),
                self.prompt,
                files,
                self.prompts == 0 or self.hand_switched,
            )
        else if (self.on(.generic))
            try chat.writeUserMessage(&out, self.prompt, files)
        else if (self.on(.gemini))
            try interactions.writeUserInput(&out, self.prompt, files)
        else if (self.on(.claude))
            try claude.writePrompt(
                &out,
                self.harnessOptions(),
                self.prompt,
                files,
                if (self.prompts == 0) .first else if (self.model_switched or self.hand_switched or
                    // The first prompt of a session that opened again, maybe on another model or
                    // in another directory.
                    (!self.rules_sent and
                        claude.environmentMoved(self.history.items, self.model, self.workdir)))
                    .switched
                else
                    .later,
            )
        else
            try messages.writeUserMessage(&out, self.prompt, files);
        if (!places and self.prompt_context.items.len > 0) {
            try out.byte(',');
            try self.writeHookMessages(&out, .context, self.prompt_context.items, 0);
        }
        self.history.appendAssumeCapacity(try self.shrink(segment, out.written()));
        self.interrupted = false;
        self.model_switched = false;
        self.hand_switched = false;
        self.rules_sent = true;
        // The hooks' texts went into this prompt.
        self.session_context.clearRetainingCapacity();
        self.prompt_context.clearRetainingCapacity();
    }

    /// Fails the run for a tool result the reply could not take, naming the memory or the limit.
    fn resultFailed(self: *Engine, err: reply_mod.Error) void {
        if (err == error.OutOfMemory) return self.fail("out of memory for tool results", .{});
        self.fail("tool results exceeded {d} bytes", .{self.limits.result_bytes});
    }

    /// Leaves call `index` without a text when a replayed result does not fit, and returns whether
    /// the run goes on. The log holds each result as the tool gave it, so one that a PostToolUse
    /// hook shortened can leave no room for itself or for the results after it, and no hook is asked
    /// again. The later model call's stored history holds what the model read. After a cancel, a
    /// result past the limit reads as an empty error, as in `takeHeld`.
    fn dropResult(self: *Engine, index: u16, err: reply_mod.Error) bool {
        if (err == error.OutOfMemory or !self.settled()) {
            self.resultFailed(err);
            return false;
        }
        self.reply.calls.items[index].result = .{ .start = 0, .end = 0 };
        return true;
    }

    /// Returns `kept`, a prefix of `segment`, as its own allocation, and frees the rest.
    fn shrink(self: *Engine, segment: []u8, kept: []const u8) error{OutOfMemory}![]u8 {
        std.debug.assert(kept.ptr == segment.ptr);
        std.debug.assert(kept.len <= segment.len);
        if (self.gpa.resize(segment, kept.len)) return segment[0..kept.len];
        const exact = try self.gpa.dupe(u8, kept);
        self.gpa.free(segment);
        return exact;
    }

    fn appendSegment(self: *Engine, bytes: []const u8) error{OutOfMemory}!void {
        const copy = try self.gpa.dupe(u8, bytes);
        errdefer self.gpa.free(copy);
        try self.history.append(self.gpa, copy);
    }

    fn send(self: *Engine) void {
        self.framer = .init(self.frame_buffer);
        self.reducer = .init(self.scratch);
        self.responses_reducer = .init(self.scratch);
        if (self.on(.gemini)) self.interactions_reducer = .init(self.scratch);
        if (self.on(.generic)) self.chat_reducer = .init(
            .{ .scratch = self.scratch, .calls = self.chat_calls, .log = self.chat_log },
            .auto,
        );
        self.reply.reset();
        self.reply.drop_blank = !self.on(.generic);
        if (self.on(.gemini)) self.reply.writer = self.chatTag();
        self.error_body.clearRetainingCapacity();
        self.error_head_len = 0;
        if (self.summarizing) |*s| {
            s.block = false;
            s.tools = false;
            s.blocks = 0;
            s.in_message = false;
            self.summary_text.clearRetainingCapacity();
            self.summary_signature.clearRetainingCapacity();
        }
        // A retry sends the bytes its first attempt wrote, since history does not change while a
        // call retries, so a retried call serializes history once. Without a network the first
        // attempt goes again, and writes the same bytes again.
        if (self.attempt.attempt <= 1) self.writeRequest() catch |err| return switch (err) {
            error.OutOfMemory => self.fail("out of memory for the request", .{}),
            // Too long a request compacts here as one the provider refuses for its size does. A
            // summary request fits, since the request before this one held all it summarizes.
            error.Full => if (self.summarizing == null) self.overflow(
                .provider,
                "the request exceeded {d} bytes",
                .{self.limits.request_bytes},
            ) else self.fail("the request exceeded {d} bytes", .{self.limits.request_bytes}),
        };
        self.closeStream();
        self.stream = self.nextId();
        self.waiting = self.stream;
        const header: OpHeader = .{
            .id = self.stream,
            .node = 0,
            .stream = 0,
            .hand = 0,
            .kind = .fetch,
            .flags = 0,
            .len = @intCast(self.request.items.len),
            .limit = 0,
        };
        self.phase = .fetching;
        self.sink.op(self.sink.ctx, &header, self.request.items);
    }

    fn writeRequest(self: *Engine) error{ OutOfMemory, Full }!void {
        // Write into the retained buffer; on a full buffer double it and write again, up to the
        // limit. Requests grow with history, so this settles after the first few calls.
        while (true) {
            const capacity = @max(self.request.capacity, self.request_hint, 4096);
            try self.request.ensureTotalCapacity(self.gpa, capacity);
            // The list may allocate more than it was asked for, and the limit still holds.
            const room = self.request.allocatedSlice();
            var out: json.Out = .init(room[0..@min(room.len, self.limits.request_bytes)]);
            write: {
                const history = try self.requestHistory();
                if (self.on(.grok)) {
                    var options = self.grokOptions();
                    options.summary = self.summarizing != null;
                    out.raw(grok.head) catch break :write;
                    grok.writeBody(&out, options, history) catch break :write;
                    self.request.items.len = out.len;
                    if (self.summarizing == null) {
                        self.request_overhead = @intCast(out.len -| segmentBytes(history));
                    }
                    return;
                }
                if (self.on(.codex) or self.on(.generic) or self.on(.gemini)) {
                    if (self.on(.codex)) {
                        // The request goes to `{base}/responses`, so the host's base URL names the
                        // version, as `https://api.openai.com/v1`.
                        var options = self.codexOptions();
                        if (self.summarizing) |s| options.summary = .{
                            .remote = s.server,
                            .manual = s.mode == .manual,
                            .pre_turn = s.after == 0 and !self.round_reply,
                            .switched = s.mode == .switch_model,
                        };
                        // C18: the block's model summarizes what the current one cannot read,
                        // as Codex compacts with the previous turn's model.
                        if (self.summarizing != null and self.cstate.foreign) {
                            const known = codex.known(self.block_model);
                            options.model = self.block_model;
                            options.known = known;
                            if (!self.effort_set) options.effort =
                                if (known) |k| k.effort else "low";
                        }
                        out.raw("POST /responses\n") catch break :write;
                        codex.writeHeaders(&out, options) catch break :write;
                        // Codex CLI advertises remote compaction on every request, and zeptos on the
                        // requests that use it.
                        if (options.summary) |summary_call| if (summary_call.remote) out.raw(
                            "x-codex-beta-features: remote_compaction_v2\n",
                        ) catch break :write;
                        out.raw("\n") catch break :write;
                        codex.writeBody(&out, options, history) catch break :write;
                    } else if (self.on(.gemini)) {
                        // The host's base URL names the version, as
                        // `https://generativelanguage.googleapis.com/v1beta`.
                        out.raw(
                            "POST /interactions\ncontent-type: application/json\n" ++
                                "accept: text/event-stream\n\n",
                        ) catch break :write;
                        gemini.writeBody(&out, self.geminiOptions(), history) catch break :write;
                    } else {
                        // A post to `{base_url}/chat/completions` with these two headers.
                        out.raw(
                            "POST /chat/completions\ncontent-type: " ++
                                "application/json\naccept: text/event-stream\n\n",
                        ) catch break :write;
                        generic.writeBody(&out, self.genericOptions(), history) catch break :write;
                    }
                    self.request.items.len = out.len;
                    if (self.summarizing == null) {
                        self.request_overhead = @intCast(out.len -| segmentBytes(history));
                    }
                    return;
                }
                if (self.on(.claude) and self.plan) {
                    self.writePlanHead(&out) catch break :write;
                } else out.raw(
                    "POST /v1/messages\ncontent-type: application/json\naccept: " ++
                        "text/event-stream\nanthropic-version: 2023-06-01\n",
                ) catch break :write;
                if (self.on(.claude)) {
                    var options = self.harnessOptions();
                    if (self.summarizing) |s| {
                        options.summarize = s.server;
                        options.force_text = s.force_text;
                    }
                    // A block another model wrote goes as its text.
                    options.project_head = self.compacted and self.block_model.len > 0 and
                        !std.mem.eql(u8, self.block_model, self.model);
                    options.compacted = self.compacted and !options.project_head;
                    options.plan = self.plan;
                    out.raw("anthropic-beta: ") catch break :write;
                    out.raw(claude.betas(options)) catch break :write;
                    out.raw("\n\n") catch break :write;
                    claude.writeBody(&out, options, history) catch break :write;
                } else {
                    out.raw("\n") catch break :write;
                    messages.writeRequest(
                        &out,
                        .{
                            .model = self.model,
                            .max_tokens = self.max_tokens,
                            .system = self.system,
                            .messages = history,
                        },
                    ) catch break :write;
                    self.writePlainTools(&out) catch break :write;
                    out.byte('}') catch break :write;
                }
                self.request.items.len = out.len;
                if (self.summarizing == null) {
                    // The request buffer grows to at most `limits.request_bytes`, a u32.
                    self.request_overhead = @intCast(out.len -| segmentBytes(history));
                }
                return;
            }
            if (capacity >= self.limits.request_bytes) return error.Full;
            try self.request.ensureTotalCapacity(
                self.gpa,
                @min(capacity * 2, self.limits.request_bytes),
            );
        }
    }

    /// The agent tools of a plain request, with their leading comma. The Messages API needs them on
    /// a summary call too, whose history holds calls to them.
    fn writePlainTools(self: *const Engine, out: *json.Out) json.Error!void {
        std.debug.assert(self.on(.plain));
        std.debug.assert(out.len > 0);
        if (!self.agents) return;
        if (self.summarizing) |s| if (s.force_text)
            try out.raw(",\"tool_choice\":{\"type\":\"none\"}");
        try out.raw(",\"tools\":[");
        try claude.writeAgentTools(
            out,
            self.relative_addressing,
            self.agentFields(),
            .plain,
        );
        try out.byte(']');
    }

    /// The request line and the Claude Code headers of a subscription request. It sends no
    /// `accept-encoding`, since the host reads identity bodies only, and no `connection`, which
    /// belongs to the host's transport. The host adds the bearer token.
    fn writePlanHead(self: *const Engine, out: *json.Out) json.Error!void {
        try out.raw("POST /v1/messages?beta=true\ncontent-type: application/json\naccept: " ++
            "application/json\nanthropic-version: 2023-06-01\n" ++
            "user-agent: claude-cli/" ++ claude.claude_code_version ++ " (external, " ++
            "cli)\nx-app: cli\nx-stainless-lang: js\n" ++
            "x-stainless-runtime: node\nx-stainless-runtime-version: " ++
            "v26.3.0\nx-stainless-package-version: " ++ claude.claude_code_sdk_version ++ "\n" ++
            "x-stainless-retry-count: 0\nx-stainless-timeout: " ++
            "600\nanthropic-dangerous-direct-browser-access: true\nx-stainless-os: ");
        // The platform and architecture names Claude Code sends in `x-stainless-os` and `-arch`.
        const os = [_][2][]const u8{
            .{ "darwin", "MacOS" },
            .{ "windows", "Windows" },
            .{ "win32", "Windows" },
            .{ "linux", "Linux" },
            .{ "freebsd", "FreeBSD" },
        };
        try writeNamed(out, self.platform, &os, "Other::");
        try out.raw("\nx-stainless-arch: ");
        const arch = [_][2][]const u8{
            .{ "amd64", "x64" },
            .{ "x64", "x64" },
            .{ "arm64", "arm64" },
            .{ "aarch64", "arm64" },
            .{ "386", "x86" },
            .{ "x86", "x86" },
            .{ "ia32", "x86" },
        };
        try writeNamed(out, self.arch, &arch, "other::");
        try out.raw("\nx-claude-code-session-id: ");
        try out.raw(self.session_id);
        try out.byte('\n');
    }

    fn read(self: *Engine) void {
        self.waiting = self.nextId();
        const header: OpHeader = .{
            .id = self.waiting,
            .node = 0,
            .stream = self.stream,
            .hand = 0,
            .kind = .read,
            .flags = 0,
            .len = 0,
            .limit = self.limits.read_bytes,
        };
        self.sink.op(self.sink.ctx, &header, &.{});
    }

    /// The largest SSE event. A Responses server sends a reply's text again in the item that ends
    /// it, and once more in the event that ends the reply.
    fn mostEventBytes(self: *const Engine) u32 {
        return @intCast(@min(
            @as(u64, self.limits.event_bytes) + 2 * @as(u64, self.limits.reply_bytes),
            std.math.maxInt(u32) - self.limits.read_bytes,
        ));
    }

    /// Makes room for a read of `len` bytes after the unread input. A read past the largest event
    /// and one read leaves the buffer as it is, and the push fails.
    fn growFrame(self: *Engine, len: usize) error{OutOfMemory}!void {
        const need = @as(u64, self.framer.end - self.framer.start) + len;
        const most = self.mostEventBytes() + self.limits.read_bytes;
        if (need <= self.frame_buffer.len or need > most) return;
        const size = @min(most, @max(need, 2 * @as(u64, self.frame_buffer.len)));
        self.frame_buffer = try self.gpa.realloc(self.frame_buffer, @intCast(size));
        self.framer.buffer = self.frame_buffer;
        std.debug.assert(self.framer.end <= self.framer.buffer.len);
    }

    /// Makes room for the decoded strings of an event of `len` bytes. A decoded string is no longer
    /// than its JSON, and the list that collects it grows by half more than it needs.
    fn growScratch(self: *Engine, len: usize) error{OutOfMemory}!void {
        if (len <= self.scratch.len / 4) return;
        const size = self.limits.scratch_bytes + 2 * len;
        if (size <= self.scratch.len) return;
        self.scratch = try self.gpa.realloc(self.scratch, size);
        self.reducer.scratch = self.scratch;
        self.responses_reducer.scratch = self.scratch;
        if (self.on(.generic)) self.chat_reducer.buffers.scratch = self.scratch;
        if (self.on(.gemini)) self.interactions_reducer.scratch = self.scratch;
    }

    fn onEvent(self: *Engine, name: []const u8, data: []const u8) void {
        if (self.onResponses()) return self.onResponsesEvent(name, data);
        if (self.on(.generic) or self.on(.gemini)) return self.onChatEvent(data);
        // Each name is a comptime string of the reducer's own error set, so the build carries
        // those few names and not the table of every error name in the program.
        const output = self.reducer.accept(
            name,
            data,
        ) catch |err| return self.fail("invalid model stream: {s}", .{switch (err) {
            inline else => |e| comptime @errorName(e),
        }});
        if (self.summarizing != null) return self.onSummaryEvent(output);
        const delta = self.reply.accept(output) catch |err| return switch (err) {
            error.TooManyCalls => self.fail(
                "the reply made more than {d} tool calls",
                .{self.limits.tool_calls},
            ),
            error.TooLarge => self.fail("the reply exceeded {d} bytes", .{self.limits.reply_bytes}),
            error.InvalidStream => self.fail(
                "invalid model stream: tool input outside a tool call",
                .{},
            ),
            error.OutOfMemory => self.fail("out of memory for the reply", .{}),
        };
        if (delta) |escaped| self.emitText(.assistant_delta, &.{escaped});
        if (self.tool_input_deltas) self.toolInput(output);
        switch (output) {
            .finished => |f| self.onFinished(f.reason, f.raw, f.usage),
            .failed => |f| self.attemptFailed(
                .{ .stream_error = .{ .kind = f.raw, .message = f.message } },
                "Messages stream error {s}: {s}",
                .{ f.raw, f.message },
            ),
            else => {},
        }
    }

    /// One event of a Responses stream, as `onEvent` takes a Messages one.
    fn onResponsesEvent(self: *Engine, name: []const u8, data: []const u8) void {
        const output = self.responses_reducer.accept(
            name,
            data,
        ) catch |err| return self.fail("invalid model stream: {s}", .{switch (err) {
            inline else => |e| comptime @errorName(e),
        }});
        if (self.summarizing != null) return self.onCodexSummaryEvent(output);
        const delta = self.reply.acceptResponses(output) catch |err| return switch (err) {
            error.TooManyCalls => self.fail(
                "the reply made more than {d} tool calls",
                .{self.limits.tool_calls},
            ),
            error.TooLarge => self.fail("the reply exceeded {d} bytes", .{self.limits.reply_bytes}),
            error.InvalidStream => self.fail("invalid model stream: output outside its item", .{}),
            error.OutOfMemory => self.fail("out of memory for the reply", .{}),
        };
        if (delta) |escaped| self.emitText(.assistant_delta, &.{escaped});
        if (self.tool_input_deltas) switch (output) {
            .item_start => |item| if (item.kind != .message) self.toolInputStart(
                item.call_id,
                item.name,
            ),
            .arguments => |a| self.toolInputDelta(a.delta),
            else => {},
        };
        switch (output) {
            .finished => |f| self.onFinished(f.reason, f.raw, f.usage),
            // Codex CLI reads this code as `ContextWindowExceeded`
            // (`codex-api/src/error.rs:95-142`).
            .failed => |f| if (std.mem.eql(u8, f.code, "context_length_exceeded"))
                self.overflow(.provider, "Responses API returned an error event: {s}", .{f.event})
            else
                self.attemptFailed(
                    .{ .responses_event = f.event },
                    "Responses API returned an error event: {s}",
                    .{f.event},
                ),
            else => {},
        }
    }

    /// One data payload of a Chat Completions or an Interactions stream, whose reducers return
    /// several outputs for one payload. A Chat Completions `[DONE]` returns every tool call and
    /// the finish.
    fn onChatEvent(self: *Engine, data: []const u8) void {
        const outputs = if (self.on(.gemini)) self.interactions_reducer.accept(
            data,
        ) catch |err| return self.fail("invalid model stream: {s}", .{switch (err) {
            inline else => |e| comptime @errorName(e),
        }}) else self.chat_reducer.accept(
            data,
        ) catch |err| return self.fail("invalid model stream: {s}", .{switch (err) {
            inline else => |e| comptime @errorName(e),
        }});
        for (outputs) |output| {
            // A summary's reply reads as a Messages one does.
            if (self.summarizing != null) {
                self.onSummaryEvent(output);
                if (output == .finished or output == .failed) return;
                continue;
            }
            const accepted = if (self.on(.gemini))
                self.reply.acceptStep(output)
            else
                self.reply.accept(output);
            const delta = accepted catch |err| return switch (err) {
                error.TooManyCalls => self.fail(
                    "the reply made more than {d} tool calls",
                    .{self.limits.tool_calls},
                ),
                error.TooLarge => self.fail(
                    "the reply exceeded {d} bytes",
                    .{self.limits.reply_bytes},
                ),
                error.InvalidStream => self.fail(
                    "invalid model stream: tool input outside a tool call",
                    .{},
                ),
                error.OutOfMemory => self.fail("out of memory for the reply", .{}),
            };
            if (delta) |escaped| self.emitText(.assistant_delta, &.{escaped});
            if (self.tool_input_deltas) self.toolInput(output);
            switch (output) {
                .finished => |f| return self.onFinished(f.reason, f.raw, f.usage),
                // An `error` chunk of Chat Completions ends the turn, and is not retried.
                .failed => |f| return if (self.on(.gemini))
                    self.interactionFailed(f.raw, f.message)
                else
                    self.attemptFailed(
                        .invalid,
                        "Chat Completions stream error {s}: {s}",
                        .{ f.raw, f.message },
                    ),
                else => {},
            }
        }
    }

    fn onFinished(
        self: *Engine,
        reason: messages.StopReason,
        raw: []const u8,
        usage: messages.Usage,
    ) void {
        self.reply.close() catch |err| return if (err == error.OutOfMemory) self.fail(
            "out of memory for the reply",
            .{},
        ) else self.fail("the reply exceeded {d} bytes", .{self.limits.reply_bytes});
        // `Reply.close` wrote `{}` for an input that is no JSON object. A reply cut off in a call
        // may hold one, and a whole reply may not.
        if (reason == .tool_calls) for (self.reply.calls.items) |call| if (call.malformed)
            return self.fail("invalid model stream: a tool input is not a JSON object", .{});
        // A provider refuses history in which two calls share an id. `limits.tool_calls` bounds
        // both loops.
        for (self.reply.calls.items, 0..) |call, i| for (self.reply.calls.items[0..i]) |earlier| {
            if (std.mem.eql(u8, self.reply.text(call.id), self.reply.text(earlier.id)))
                return self.fail("invalid model stream: two tool calls share an id", .{});
        };
        if (self.on(.generic) and self.chat_reducer.hasEcho()) {
            self.reply.setEcho(&self.chat_reducer, self.chatTag()) catch |err|
                return if (err == error.OutOfMemory)
                    self.fail("out of memory for the reply", .{})
                else
                    self.fail("the reply exceeded {d} bytes", .{self.limits.reply_bytes});
        }
        if (self.journal_on) {
            // The reply is the model step's result, which rides with the next record.
            self.beginStore() catch return self.fail("out of memory for a journal record", .{});
            self.writeReply(
                reason,
                raw,
                usage,
            ) catch return self.fail("out of memory for a journal record", .{});
            // A model call is its batch's only step.
            self.storeResult(self.jstate.batch);
        }
        self.tookReply(reason, raw, usage);
    }

    /// What a model call's tokens cost in pico-dollars, 0 without a price.
    fn costOf(self: *const Engine, usage: messages.Usage) u64 {
        const price = if (self.price) |*known| known else return 0;
        return price.of(self.uncached(usage));
    }

    /// `usage` with an input that leaves out the cached tokens, as Messages counts it. OpenAI's
    /// protocols count them in the input too.
    fn uncached(self: *const Engine, usage: messages.Usage) messages.Usage {
        var apart = usage;
        if (self.onResponses() or self.on(.generic)) apart.input_tokens -|= usage.cache_read_tokens;
        return apart;
    }

    /// The context's tokens once a model call replied: its whole input and its reply, each once.
    fn contextTokens(self: *const Engine, usage: messages.Usage) u64 {
        const apart = self.uncached(usage);
        const input = apart.input_tokens +| apart.cache_read_tokens +| apart.cache_write_tokens;
        return input +| apart.output_tokens;
    }

    /// The model call's reply, received or replayed: its text event, its history segment, and
    /// what the turn does next.
    fn tookReply(
        self: *Engine,
        reason: messages.StopReason,
        raw: []const u8,
        usage: messages.Usage,
    ) void {
        self.usage.input_tokens += usage.input_tokens;
        self.usage.output_tokens += usage.output_tokens;
        self.cost +|= self.costOf(usage);
        if (self.reply.texts.items.len > 0) {
            var parts: [64][]const u8 = undefined;
            const n = @min(parts.len, self.reply.texts.items.len);
            for (self.reply.texts.items[0..n], 0..) |range, i| parts[i] = self.reply.text(range);
            self.emitText(.assistant_message, parts[0..n]);
        }
        // The codex harness's output is its last reply's text, which `text.format` made JSON.
        if (comptime serves(
            .codex,
        )) if (self.onResponses() and self.output_schema.len > 0) self.textOutput() catch return self.fail(
            "out of memory for the structured output",
            .{},
        );
        // The round starts at the reply, which a compaction keeps.
        self.round_reply = true;
        const message = if (self.on(.generic)) self.reply.hasChatMessage() else !self.reply.empty();
        if (message) {
            self.segment.clearRetainingCapacity();
            const written = if (self.onResponses()) self.reply.writeItems(
                &self.segment,
            ) else if (self.on(.gemini)) self.reply.writeSteps(
                &self.segment,
            ) else if (self.on(.generic)) self.reply.writeChatMessage(
                &self.segment,
            ) else self.reply.writeMessage(&self.segment);
            written catch return self.fail("out of memory for history", .{});
            self.appendSegment(
                self.segment.items,
            ) catch return self.fail("out of memory for history", .{});
        }
        // The estimate is the reply's tokens, and its results join it.
        _ = self.cstep(.{ .reply = .{
            .calls = @intCast(@min(self.reply.calls.items.len, std.math.maxInt(u8))),
            .tokens = self.contextTokens(usage),
            .message = message,
        } });
        // The reply segment is in the model result's payload.
        self.mark = @intCast(self.history.items.len);
        const calls: u16 = @intCast(self.reply.calls.items.len);
        const event: turn.Event = switch (reason) {
            .stop, .other => .{ .reply = 0 },
            .tool_calls => .{ .reply = calls },
            .length => .cut_off,
            .content_filter, .pause => .model_failed,
        };
        // The calls of a reply that ended for another reason never run. Each gets its result, so
        // history stays a sequence that a provider takes (T5).
        if (calls > 0 and reason != .tool_calls) self.answerUnrun() catch
            return self.fail("out of memory for history", .{});
        const plan = self.tstep(event);
        if (plan.run_tools > 0) return self.runTools();
        if (plan.hold) return self.hold();
        std.debug.assert(!plan.send);
        std.debug.assert(plan.finished);
        std.debug.assert(self.state.phase != .completed);
        self.fail("model stopped with {s}", .{raw});
    }

    /// Asks the host whether it has anything to report before the turn ends.
    fn hold(self: *Engine) void {
        std.debug.assert(self.state.phase == .holding);
        // The stream is done: release it before the host answers.
        self.closeStream();
        // J12: a turn that holds with its structured output has no step left that would find its
        // cancelling record, so it ends cancelled here.
        if (!self.replaying() and self.journaling() and self.jstate.cancelling) return self.cancel();
        self.phase = .holding;
        // A resumed turn whose log goes on had something to report at this hold: it held with
        // notices or steers, or it sent an enforcement message or a Stop hook's reason. The next
        // model step's stored history carries them.
        if (self.replaying()) {
            // The hold's notices or steers come back with the next step's stored history.
            if (tracing) self.trace_log.print(
                self.gpa,
                "{{\"core\":\"compaction\",\"e\":\"replayed\",\"len\":{d},\"clen\":{d}}}\n",
                .{ self.history.items.len, self.cstate.len },
            ) catch {};
            return self.replayHold() catch
                self.failWith("the journal holds a history the engine cannot read");
        }
        // A steer that came during the call ends the hold before it waits for background work,
        // as one that comes during the hold does (`steered`).
        if (self.inbox.pending > 0) return self.endHold();
        self.waiting = self.nextId();
        const header: OpHeader = .{
            .id = self.waiting,
            .node = 0,
            .stream = 0,
            .hand = 0,
            .kind = .hold,
            .flags = 0,
            .len = 0,
            .limit = 0,
        };
        self.sink.op(self.sink.ctx, &header, &.{});
    }

    /// Takes a hold of a resumed turn as the process before took it. The counts of L8 and L10
    /// hold for the whole turn, so the core sees the enforcement or the blocked stop again. The
    /// hooks themselves do not run again.
    fn replayHold(self: *Engine) error{Corrupt}!void {
        std.debug.assert(self.replaying());
        std.debug.assert(self.state.phase == .holding);
        const how: enum { held, enforced, blocked } = how: {
            const lacks = self.state.schema and !self.state.output and !self.state.enforced;
            const s = &self.jstate;
            const at = for (s.log[s.cursor..], s.cursor..) |r, i| {
                if (r.step == s.step) break i;
            } else break :how .held;
            if (s.log[at].type != .intent or !s.log[at].kind.call()) break :how .held;
            var reader: reply_mod.Reader = .{ .bytes = self.jpayloads[at] };
            while (reader.at < reader.bytes.len) {
                const segment = try reader.field();
                if (comptime serves(.claude)) {
                    if (lacks and claude.isEnforcement(segment)) break :how .enforced;
                }
                if (!lacks and self.state.continues < self.state.max_continues and
                    self.isStopFeedback(segment)) break :how .blocked;
            }
            break :how .held;
        };
        if (how == .held) return self.onHeld(true, &.{});
        // The turn stopped taking steers at this hold.
        if (self.inbox.pending == 0) _ = queue.step(&self.inbox, .hold);
        if (how == .enforced) return self.onHeld(false, &.{});
        const asked = self.tstep(.{ .held = false });
        std.debug.assert(asked.stop);
        const plan = self.tstep(.{ .stopped = true });
        if (self.state.reason == .model_calls) return self.capped();
        std.debug.assert(plan.send);
        self.nextCall(&.{});
    }

    /// The hold ended, answered by the host or cut short by a steer. The notices the host queued
    /// and the pending steers decide whether the turn goes on.
    fn endHold(self: *Engine) void {
        if (self.notices.items.len > 0) {
            self.appendNotices(.hold, "") catch
                return self.fail("out of memory for history", .{});
            // The turn goes on, so its steers stay open and go into the next call.
            return self.takeSteers(.held);
        }
        // K2: a steer whose hooks block it does not continue the turn, so they answer first.
        if (self.inbox.pending > 0 and self.hooked(.user_prompt_submit)) return self.takeSteers(.hold);
        // Q5: the queue core looks at the pending steers and closes acceptance in one
        // step. Steers continue the turn as a notice does (`specs/004-queue`, Decisions).
        switch (queue.step(&self.inbox, .hold)) {
            // The turn closed acceptance at an earlier hold, before its enforcement call.
            .complete, .none => self.onHeld(false, &.{}),
            // C11: hold these out of a summary's intent, as after a tool round.
            .read => |ids| self.onHeld(true, ids),
            else => unreachable,
        }
    }

    /// The host answered the hold. A notice or a steer continues the turn.
    fn onHeld(self: *Engine, notices: bool, steers: []const queue.Id) void {
        var plan = self.tstep(.{ .held = notices });
        if (self.state.reason == .model_calls) return self.capped();
        // L8: the one enforcement message goes into the next call as a user message.
        if (plan.enforce) self.appendText(
            claude.structured_output.enforce,
        ) catch return self.fail("out of memory for history", .{});
        if (plan.send) return self.nextCall(steers);
        // L9: a turn asks the Stop hooks that the host has now before it completes.
        if (plan.stop) {
            if (self.hooked(.stop)) {
                _ = self.sendTurnHook(.stop);
                return;
            }
            plan = self.tstep(.{ .stopped = false });
        }
        std.debug.assert(plan.finished);
        std.debug.assert(self.state.phase == .completed);
        self.finish();
    }

    fn runTools(self: *Engine) void {
        // The stream is done: release it before the tools run.
        self.closeStream();
        self.phase = .tools;
        const n = self.reply.calls.items.len;
        // A failure below ends the batch, which answers each of its calls (T5).
        @memset(self.calls[0..n], .{ .gated = false });
        self.tool_reply = .init(self.calls[0..n], self.parallel_tools);
        if (self.onResponses()) {
            const named = if (self.on(.grok)) self.resolveCatalog() else self.resolveNamespaces();
            named catch return self.fail("out of memory for a tool call", .{});
            self.checkArguments() catch
                return self.fail("out of memory for a tool call", .{});
        }
        const call_hooks = self.call_hooks[0..n];
        for (self.reply.calls.items, self.calls[0..n], call_hooks) |call, *state, *hook| {
            const info = self.toolInfo(self.reply.toolName(call));
            // An unknown tool is unsafe and, when asking, gated: the host decides what it does.
            const effect: claude.Effect = if (info) |i| i.effect else .external;
            hook.reset(self.gpa);
            hook.permit = (if (info) |i| i.gated else false) or
                (self.permission_mode == .ask and effect != .none);
            // T2: calls that only read share a batch without `parallel_tools`. PreToolUse hooks
            // answer in the permit's place, before it.
            state.gated = hook.permit or self.preHooked(call);
            state.safe = effect == .none;
        }
        self.keepBatches() catch return self.fail("out of memory for a tool call", .{});
        self.carryOut(tools.step(&self.tool_reply, .start));
    }

    /// Splits the safe calls that a resumed log holds as batches alone, since a record names its
    /// offset in its batch (J9). An engine before safe calls shared a batch wrote such a log. A
    /// call ends its batch when the next logged safe call of its run began one.
    fn keepBatches(self: *Engine) error{OutOfMemory}!void {
        if (!self.journal_on or self.jlog.len == 0) return;
        const calls = self.calls[0..self.reply.calls.items.len];
        std.debug.assert(calls.len > 0);
        std.debug.assert(self.jlog.len == self.jpayloads.len);
        var before: ?u16 = null;
        for (calls, 0..) |call, i| {
            if (!call.safe) {
                before = null;
                continue;
            }
            const at = try self.intentOf(@intCast(i)) orelse continue;
            if (before) |b| if (self.jlog[at].offset == 0) {
                calls[b].safe = false;
            };
            before = @intCast(i);
        }
    }

    /// Names the workspace tool each call of the grok harness's catalog runs. History keeps the
    /// name the model called.
    fn resolveCatalog(self: *Engine) error{OutOfMemory}!void {
        for (self.reply.calls.items, 0..) |call, index| {
            const tool = grok.workspaceTool(self.reply.text(call.name)) orelse continue;
            // A reply holds at most `max_calls` calls, a u16.
            try self.reply.setKey(@intCast(index), &.{tool});
            std.debug.assert(self.reply.calls.items[index].key != null);
        }
    }

    /// Names the host tool each namespaced call of the reply runs. A call no MCP tool matches runs
    /// as its namespace and name joined, which the host answers as an unknown tool, as Codex CLI
    /// answers `unsupported call: mcp__alphano_such_tool` (`tests/oracle/codex/mcp.json`).
    fn resolveNamespaces(self: *Engine) error{OutOfMemory}!void {
        for (self.reply.calls.items, 0..) |call, index| {
            const namespace = self.reply.namespaceOf(call);
            if (namespace.len == 0) continue;
            const name = self.reply.toolName(call);
            const tool: []const u8 = for (self.host_effects.items) |t| {
                if (t.namespace_len == 0) continue;
                if (std.mem.eql(
                    u8,
                    t.codex[0..t.namespace_len],
                    namespace,
                ) and std.mem.eql(u8, t.codex[t.namespace_len..], name)) break t.name;
            } else "";
            // A reply holds at most `max_calls` calls, a u16.
            try self.reply.setKey(
                @intCast(index),
                if (tool.len > 0) &.{tool} else &.{ namespace, name },
            );
            std.debug.assert(self.reply.calls.items[index].key != null);
        }
    }

    /// Marks each call whose arguments are not one JSON value. The engine answers it, and no host
    /// sees such text as JSON: `{},"name":"Bash"` would read as another tool than the one the
    /// engine asked a permit for. Messages inputs are checked with their reply (`onFinished`), and
    /// a freeform input is always a string.
    fn checkArguments(self: *Engine) error{OutOfMemory}!void {
        std.debug.assert(self.onResponses());
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(self.gpa);
        for (self.reply.calls.items) |*call| {
            std.debug.assert(!call.malformed);
            input.clearRetainingCapacity();
            try self.writeInput(call.*, &input);
            call.malformed = !try std.json.validate(self.gpa, input.items);
        }
    }

    /// Performs a `core.tools` plan: asks for permits, dispatches calls, and sends the results
    /// back once the reply is finished.
    fn carryOut(self: *Engine, plan: tools.Plan) void {
        // With `journal` set a call runs once its journal step lets it, from `pump`.
        for (plan.started_begin..plan.started_end) |i| switch (self.calls[i].phase) {
            .permitting => self.askVerdict(@intCast(i)),
            .running => if (!self.journal_on) self.dispatch(@intCast(i), .tool),
            .waiting, .done => unreachable,
        };
        if (plan.run) |i| if (!self.journal_on) self.dispatch(i, .tool);
        if (plan.finished) return self.toolsFinished();
        if (self.journal_on) self.pump();
    }

    /// Asks for call `index`'s verdict: its PreToolUse hooks, or else its permit. A resumed turn
    /// takes the verdict its log holds, since the hooks and the user answered before the crash,
    /// and another answer now would leave the log's steps.
    fn askVerdict(self: *Engine, index: u16) void {
        const hook = &self.call_hooks[index];
        hook.logged = self.verdictOf(index) catch
            return self.fail("out of memory for a tool call", .{});
        if (hook.logged != null) return;
        if (self.preHooked(self.reply.calls.items[index])) return self.askPreHook(index);
        self.dispatch(index, .permit);
    }

    /// The verdict the resumed log holds for call `index`, or null for none. A call that began
    /// has an intent, which names its input, or holds the call when a PreToolUse hook replaced the
    /// input. Calls begin in call order and a call waiting for its verdict holds back the ones
    /// after it, so a later call's intent or a later model call's without this call's means it was
    /// denied. The intent of the next call that ran holds the denial.
    fn verdictOf(self: *Engine, index: u16) error{OutOfMemory}!?Verdict {
        if (!self.journal_on or self.jlog.len == 0) return null;
        std.debug.assert(self.jlog.len == self.jpayloads.len);
        if (try self.intentOf(index)) |at| return .{ .ran = at };
        for (index + 1..self.reply.calls.items.len) |later|
            if (try self.intentOf(@intCast(later))) |at| return .{ .denied = at };
        // That call's stored history holds the denial.
        if (self.laterCall()) return .{ .denied = no_intent };
        if (!self.jstate.cancelling) return null;
        // J12: after a cancel no one answers. Its record holds the denials that no intent holds, and
        // the step of any other call finds no record and ends the turn.
        for (self.jlog, self.jpayloads, 0..) |record, stored, at| {
            if (record.type != .cancelling) continue;
            if (storedDenial(stored, index) != null) return .{ .denied = @intCast(at) };
        }
        return .{ .ran = no_intent };
    }

    /// Whether a result meets no hook. J12: a turn its log says was cancelled waits for none. Neither
    /// does a replayed result that a later model call sent, since that call's stored history holds
    /// the hooks' answer.
    fn settled(self: *const Engine) bool {
        return self.journaling() and (self.jstate.cancelling or self.laterCall());
    }

    /// Whether the resumed log holds a model call or a summary call after the step that comes next.
    fn laterCall(self: *const Engine) bool {
        for (self.jstate.log) |r| {
            if (r.type == .intent and r.kind.call() and r.step >= self.jstate.step) return true;
        }
        return false;
    }

    /// The index in a `Verdict` when no tool call's intent says more.
    const no_intent = std.math.maxInt(u32);

    /// The index in the resumed log of the intent call `index` began with, or null. Earlier steps
    /// belong to earlier replies, whose calls can have the same id.
    fn intentOf(self: *Engine, index: u16) error{OutOfMemory}!?u32 {
        try self.writeCall(self.reply.calls.items[index]);
        const digest = std.hash.Fnv1a_64.hash(self.segment.items);
        const head = self.segment.items[0..self.callHead(index)];
        for (self.jlog, self.jpayloads, 0..) |r, stored, i| {
            if (r.type != .intent or r.kind == .nested or r.kind.call()) continue;
            if (r.step < self.jstate.step) continue;
            const mine = if (stored.len > 0) std.mem.startsWith(u8, stored, head) else r.input == digest;
            if (mine) return @intCast(i);
        }
        return null;
    }

    /// How many bytes of `writeCall`'s text come before call `index`'s input.
    fn callHead(self: *const Engine, index: u16) u32 {
        const call = self.reply.calls.items[index];
        const fixed = "{\"id\":\"\",\"name\":\"\",\"input\":".len;
        // Both lie in the reply, whose size is a u32.
        return @intCast(fixed + self.reply.text(call.id).len + self.reply.toolName(call).len);
    }

    /// The next call of the batch whose verdict the log holds and `poll` has yet to take. Denied
    /// calls go first: after a cancel, the first call that ran ends the turn, and a denial not taken
    /// by then would read as interrupted.
    fn loggedCall(self: *const Engine) ?u16 {
        var ran: ?u16 = null;
        for (self.call_hooks[0..self.reply.calls.items.len], 0..) |hook, i| {
            const verdict = hook.logged orelse continue;
            if (verdict == .denied) return @intCast(i);
            if (ran == null) ran = @intCast(i);
        }
        return ran;
    }

    /// Takes the verdict the log holds for call `index`. Its events went out before the restart.
    fn takeVerdict(self: *Engine, index: u16) void {
        const hook = &self.call_hooks[index];
        const verdict = hook.logged.?;
        hook.logged = null;
        std.debug.assert(self.calls[index].phase == .permitting);
        switch (verdict) {
            .ran => |at| if (at != no_intent and self.jpayloads[at].len > 0) {
                const stored = self.jpayloads[at];
                const end = std.mem.indexOfScalar(u8, stored, 0) orelse stored.len;
                const input = stored[self.callHead(index) .. end - 1];
                hook.input = self.gpa.dupe(u8, input) catch
                    return self.fail("out of memory for a hook answer", .{});
                hook.parts.appendSlice(self.gpa, storedParts(stored)) catch
                    return self.fail("out of memory for a hook answer", .{});
            },
            .denied => |at| {
                // A journal from before records held denials has none here.
                const none: Denial = .{ .index = index };
                const denial = if (at == no_intent)
                    none
                else
                    storedDenial(self.jpayloads[at], index) orelse none;
                self.reply.setResult(index, denial.text) catch |err|
                    if (!self.dropResult(index, err)) return;
                hook.parts.appendSlice(self.gpa, denial.parts) catch
                    return self.fail("out of memory for a hook answer", .{});
            },
        }
        const allowed = verdict == .ran;
        self.carryOut(
            tools.step(&self.tool_reply, .{ .permitted = .{ .index = index, .allowed = allowed } }),
        );
    }

    /// The hook texts a call's stored intent holds, escaped. JSON holds no NUL, so one ends the
    /// call, and neither do they, so another ends them.
    fn storedParts(stored: []const u8) []const u8 {
        const call = std.mem.indexOfScalar(u8, stored, 0) orelse return "";
        const rest = stored[call + 1 ..];
        return rest[0 .. std.mem.indexOfScalar(u8, rest, 0) orelse rest.len];
    }

    /// A denied call that the intent of a later one or the cancelling record holds: its place in
    /// the reply, its result, and the hook texts it adds to the round, escaped.
    const Denial = struct { index: u32, text: []const u8 = denied_text, parts: []const u8 = "" };

    /// Reads the denials that follow the hook texts in a stored intent. In a cancelling record they
    /// follow no call and no texts.
    fn denialsIn(stored: []const u8) reply_mod.Reader {
        const parts = storedParts(stored);
        const call = std.mem.indexOfScalar(u8, stored, 0) orelse stored.len;
        // `checkPayloads` refuses a payload of 4 GiB.
        return .{ .bytes = stored, .at = @intCast(@min(call + parts.len + 2, stored.len)) };
    }

    fn readDenial(r: *reply_mod.Reader) error{Corrupt}!Denial {
        return .{ .index = try r.int(u32), .text = try r.field(), .parts = try r.field() };
    }

    /// The denial of call `index` that `stored` holds, or null.
    fn storedDenial(stored: []const u8, index: u16) ?Denial {
        var r = denialsIn(stored);
        while (r.at < r.bytes.len) {
            // `checkPayloads` read them all.
            const denial = readDenial(&r) catch unreachable;
            if (denial.index == index) return denial;
        }
        return null;
    }

    /// Writes what a restart cannot learn again into call `index`'s intent: the input a PreToolUse
    /// hook replaced, the context it added, and the denials of earlier calls that no intent holds
    /// yet. A resume asks no hook and no permit again about any of these calls.
    fn writeVerdicts(self: *Engine, index: u16) error{OutOfMemory}!void {
        const hook = &self.call_hooks[index];
        const denials = self.unstoredDenial(index);
        if (hook.input == null and hook.parts.items.len == 0 and !denials) return;
        try self.writeCall(self.reply.calls.items[index]);
        try self.store_buf.appendSlice(self.gpa, self.segment.items);
        if (hook.parts.items.len == 0 and !denials) return;
        try self.store_buf.append(self.gpa, 0);
        try self.store_buf.appendSlice(self.gpa, hook.parts.items);
        if (denials) try self.writeDenials(index);
    }

    /// Whether one of the reply's first `n` calls was denied and no record holds that yet.
    fn unstoredDenial(self: *const Engine, n: u32) bool {
        for (self.call_hooks[0..n]) |hook| if (hook.denied != null) return true;
        return false;
    }

    /// Writes the denials of the reply's first `n` calls that no record holds yet, after a NUL.
    fn writeDenials(self: *Engine, n: u32) error{OutOfMemory}!void {
        try self.store_buf.append(self.gpa, 0);
        for (self.call_hooks[0..n], 0..) |*hook, i| {
            const text = hook.denied orelse continue;
            var index: [4]u8 = undefined;
            std.mem.writeInt(u32, &index, @intCast(i), .little);
            try self.store_buf.appendSlice(self.gpa, &index);
            try self.writeBytes(text);
            try self.writeBytes(hook.parts.items);
            self.gpa.free(text);
            hook.denied = null;
        }
    }

    /// Begins the journal steps of the batch's calls that may run, in call order, so their
    /// intents go out together and the host stores them in one write. A call still waiting for
    /// its permit holds back the calls after it, so the steps keep call order whatever order the
    /// permits come back in. A replayed outcome is taken up on the next `poll`, and the calls
    /// after it begin then.
    fn pump(self: *Engine) void {
        const batch = self.tool_reply.batch_start;
        for (batch..self.tool_reply.batch_end) |i| {
            if (self.phase != .tools or self.deferred != null) return;
            switch (self.calls[i].phase) {
                .done => {},
                .running => if (self.reply.calls.items[i].step == null) {
                    // J9: the call joins the journal batch when an earlier call of its batch began
                    // a
                    // step, and otherwise starts one once the batch before has every outcome.
                    const joins = for (self.reply.calls.items[batch..i]) |c| {
                        if (c.step != null) break true;
                    } else false;
                    if (!journal.mayBegin(&self.jstate, joins)) return;
                    self.beginToolStep(@intCast(i), joins);
                },
                .waiting, .permitting => return,
            }
        }
    }

    fn beginToolStep(self: *Engine, index: u16, joins: bool) void {
        const call = &self.reply.calls.items[index];
        call.step = self.jstate.step;
        self.writeCall(call.*) catch return self.fail("out of memory for a tool call", .{});
        const info = self.toolInfo(self.reply.toolName(call.*));
        // An unknown tool is external, as admission treats it.
        const kind: journal.Kind = if (info != null and
            info.?.effect != .external) .safe else .external;
        self.carryJournal(
            journal.step(
                &self.jstate,
                .{
                    .begin = .{
                        .kind = kind,
                        .input = std.hash.Fnv1a_64.hash(self.segment.items),
                        .joins = joins,
                    },
                },
            ),
        );
    }

    /// The call of the open tool batch whose journal step is `step`.
    fn callOfStep(self: *const Engine, step: u32) u16 {
        for (self.reply.calls.items, 0..) |call, i| if (call.step == step) return @intCast(i);
        unreachable;
    }

    /// A resumed turn's log holds records of a step not begun yet, or a cancel before that step.
    fn replaying(self: *const Engine) bool {
        return self.logGoesOn(.step_or_cancel);
    }

    fn logGoesOn(self: *const Engine, by: enum { step, step_or_cancel }) bool {
        // Batches are stored in order, so only the last one's records can name such a step. They
        // interleave, since parallel calls end in any order. A cancelling record names the step
        // that comes next (J12).
        var last: ?u32 = null;
        var i = self.jstate.log.len;
        while (i > 0) : (i -= 1) {
            const r = self.jstate.log[i - 1];
            // A nested call's records name an earlier step, the one that started its cell.
            if (r.kind == .nested) continue;
            if (r.type == .cancelling) {
                if (by == .step_or_cancel and r.step >= self.jstate.step) return true;
                continue;
            }
            if (r.step >= self.jstate.step) return true;
            if (last != null and last != r.step - r.offset) return false;
            last = r.step - r.offset;
        }
        return false;
    }

    /// The call as the tool operation carries it, `{"id":...,"name":...,"input":{...}}`, into
    /// `segment`.
    fn writeCall(self: *Engine, call: reply_mod.Call) error{OutOfMemory}!void {
        self.segment.clearRetainingCapacity();
        try self.segment.print(
            self.gpa,
            "{{\"id\":\"{s}\",\"name\":\"{s}\",\"input\":",
            .{ self.reply.text(call.id), self.reply.toolName(call) },
        );
        try self.writeCallInput(call, &self.segment);
        try self.segment.append(self.gpa, '}');
    }

    /// The input the call runs with: a PreToolUse hook's replacement, or the model's.
    fn writeCallInput(
        self: *Engine,
        call: reply_mod.Call,
        out: *std.ArrayList(u8),
    ) error{OutOfMemory}!void {
        for (self.reply.calls.items, self.call_hooks[0..self.reply.calls.items.len]) |c, hook| {
            if (c.id.start != call.id.start) continue;
            if (hook.input) |input| return out.appendSlice(self.gpa, input);
            break;
        }
        try self.writeInput(call, out);
    }

    /// The call's input as a JSON value. A Responses call's arguments are a string the model
    /// filled, so they are written as the model wrote them. A freeform input goes as a string, and
    /// so do arguments that are not JSON, which only the `tool.call` event shows.
    fn writeInput(
        self: *Engine,
        call: reply_mod.Call,
        out: *std.ArrayList(u8),
    ) error{OutOfMemory}!void {
        if (!self.onResponses()) return out.appendSlice(self.gpa, self.reply.text(call.input));
        // A freeform call's input is text, which goes as a JSON string. The reply holds it
        // escaped already.
        if (call.malformed or (self.on(.codex) and self.reply.isFreeform(call))) {
            try out.append(self.gpa, '"');
            try out.appendSlice(self.gpa, self.reply.text(call.input));
            return out.append(self.gpa, '"');
        }
        const start: u32 = @intCast(out.items.len);
        self.reply.inputOf(call, out) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // `json.Out` wrote every escape, so a stored call always reads back.
            error.InvalidStream => unreachable,
        };
        if (self.isCellCall(call) and std.mem.eql(u8, self.reply.toolName(call), "exec"))
            try self.sourceOf(out, start);
    }

    /// Replaces the arguments of an `exec` function call (`codex.Known.lite`), which start at
    /// `start` of `out`, with their `code` as a JSON string. Cells, hands, and events then read
    /// one input, whichever way the model sent it. Arguments without a `code` string, or that are
    /// not JSON, become the source themselves, so the call is journaled as any other and the model
    /// reads the cell's syntax error.
    fn sourceOf(
        self: *Engine,
        out: *std.ArrayList(u8),
        start: u32,
    ) error{OutOfMemory}!void {
        std.debug.assert(start < out.items.len);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const arguments = try arena.allocator().dupe(u8, out.items[start..]);
        const Arguments = struct { code: json.String };
        const code = if (json.parse(Arguments, arena.allocator(), arguments)) |a|
            a.code.value
        else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => arguments,
        };
        out.shrinkRetainingCapacity(start);
        try appendJsonString(self.gpa, out, code);
        std.debug.assert(out.items[start] == '"');
    }

    fn dispatch(self: *Engine, index: u16, kind: OpKind) void {
        const call = &self.reply.calls.items[index];
        var flags: u16 = 0;
        if (comptime serves(
            .codex,
        ) or serves(.claude)) if (kind == .tool and self.isCellCall(call.*)) {
            if (!self.onHand(call.*)) return self.stampCellCall(index);
            flags = cell_flag;
        };
        self.writeCall(call.*) catch return self.fail("out of memory for a tool call", .{});
        call.op = self.nextId();
        if (kind == .tool) self.emitTool(call.*, .call, "", "");
        if (call.malformed) {
            call.local = true;
            return;
        }
        // The engine answers a `StructuredOutput` call and a call to a tool the plain harness never
        // offered on the next `poll`, so this plan's other calls still start.
        if (kind == .tool and
            (self.outputTool(self.reply.toolName(call.*)) or self.unoffered(call.*)))
        {
            call.local = true;
            return;
        }
        const header: OpHeader = .{
            .id = call.op,
            .node = 0,
            .stream = 0,
            .hand = 0,
            .kind = kind,
            .flags = flags,
            .len = @intCast(self.segment.items.len),
            .limit = 0,
        };
        self.sink.op(self.sink.ctx, &header, self.segment.items);
    }

    fn onToolAnswer(self: *Engine, index: u16, status: u32, bytes: []const u8) void {
        const call = self.reply.calls.items[index];
        switch (self.calls[index].phase) {
            .permitting => {
                if (status != 0)
                    return self.denyCall(index, if (bytes.len > 0) bytes else denied_text);
                self.carryOut(
                    tools.step(
                        &self.tool_reply,
                        .{ .permitted = .{ .index = index, .allowed = true } },
                    ),
                );
            },
            .running => {
                if (self.journal_on) {
                    // The tool step's result rides with the next record.
                    self.beginStore() catch return self.fail(
                        "out of memory for a journal record",
                        .{},
                    );
                    self.writeToolResult(
                        status == 0,
                        bytes,
                    ) catch return self.fail("out of memory for a journal record", .{});
                    self.storeResult(call.step.?);
                }
                self.finishCall(index, status == 0, bytes, .{});
            },
            .waiting, .done => {},
        }
    }

    /// A stored answer: whether the call succeeded, and the text the `tool.result` event shows,
    /// which is what the model reads.
    const Stored = struct { ok: bool, shown: []const u8 };

    /// Stores a direct call's answer. An MCP tool's answer is the host's envelope, framed for the
    /// harness (`cells.mcp_result`), and its result's `isError` fails the call. Any other answer
    /// is the result text.
    fn storeAnswer(
        self: *Engine,
        index: u16,
        ok: bool,
        bytes: []const u8,
    ) reply_mod.Error!Stored {
        const name = self.reply.toolName(self.reply.calls.items[index]);
        const server = if (serves_mcp and ok) self.mcpServer(name) else null;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        if (server == null) {
            if (try self.storeRead(arena.allocator(), .{ .index = index, .ok = ok, .bytes = bytes })) |stored|
                return stored;
            try self.setText(index, bytes);
            return .{ .ok = ok, .shown = bytes };
        }
        const form: cells_mod.mcp_result.Form = if (self.on(.claude)) .claude else .codex;
        const framed = cells_mod.mcp_result.frame(
            arena.allocator(),
            form,
            server.?,
            bytes,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidResult => {
                try self.reply.setResult(index, invalid_mcp_text);
                return .{ .ok = false, .shown = invalid_mcp_text };
            },
        };
        try self.reply.setRaw(index, framed.json);
        const result = self.reply.calls.items[index].result;
        std.debug.assert(self.reply.calls.items[index].raw);
        return .{
            .ok = !framed.is_error,
            .shown = self.reply.results.items[result.start..result.end],
        };
    }

    const no_room_text = "The results of this reply have no room for this file. Read it again in " ++
        "a reply of its own.";

    /// Stores a direct Read of an image, a PDF, or a notebook as blocks (`codemode.readBlocks`).
    /// Null for any other answer. The Reads of a reply share its room in equal parts, so the order
    /// they end in, which a resume may change, decides nothing. A larger file is an error the model
    /// reads. `reply_bytes` of the room stay for the other calls.
    fn storeRead(
        self: *Engine,
        arena: std.mem.Allocator,
        answer: struct { index: u16, ok: bool, bytes: []const u8 },
    ) reply_mod.Error!?Stored {
        if (!self.on(.claude) or !answer.ok) return null;
        if (!std.mem.eql(u8, self.reply.toolName(self.reply.calls.items[answer.index]), "Read"))
            return null;
        const blocks = try core.codemode.readBlocks(arena, answer.bytes) orelse return null;
        var reads: u32 = 0;
        for (self.reply.calls.items) |call|
            reads += @intFromBool(std.mem.eql(u8, self.reply.toolName(call), "Read"));
        std.debug.assert(reads > 0);
        const room = self.limits.result_bytes -| self.limits.reply_bytes;
        if (blocks.len > room / reads) {
            try self.reply.setResult(answer.index, no_room_text);
            return .{ .ok = false, .shown = no_room_text };
        }
        try self.reply.setRaw(answer.index, blocks);
        const result = self.reply.calls.items[answer.index].result;
        std.debug.assert(result.end > result.start);
        return .{ .ok = true, .shown = self.reply.results.items[result.start..result.end] };
    }

    /// Sets call `index`'s result to the text `bytes`. The codex harness records it as Codex CLI
    /// records a function output, cut in the middle past its budget (`codex.historyCut`), so a
    /// host tool's answer larger than the window still leaves room for the turn. The event the
    /// host hears keeps the whole text, as Codex's does.
    fn setText(self: *Engine, index: u16, bytes: []const u8) reply_mod.Error!void {
        if (!(comptime serves(.codex)) or !self.on(.codex)) return self.reply.setResult(index, bytes);
        const cut = codex.historyCut(self.model, bytes) orelse return self.reply.setResult(
            index,
            bytes,
        );
        std.debug.assert(cut.head <= cut.tail);
        std.debug.assert(cut.tail <= bytes.len);
        const text = try self.gpa.print("{s}\u{2026}{d} {s} truncated\u{2026}{s}", .{
            bytes[0..cut.head],
            cut.removed,
            if (cut.chars) "chars" else "tokens",
            bytes[cut.tail..],
        });
        defer self.gpa.free(text);
        return self.reply.setResult(index, text);
    }

    /// The MCP server of the host tool `name`, or null for a tool no server serves.
    fn mcpServer(self: *const Engine, name: []const u8) ?[]const u8 {
        for (self.host_effects.items) |t| if (std.mem.eql(u8, t.name, name)) {
            return if (t.server.len > 0) t.server else null;
        };
        return null;
    }

    /// Whether the host has hooks for `event`.
    fn hooked(self: *const Engine, event: hooks.Event) bool {
        return self.hook_set.has(event);
    }

    /// Whether the host's PreToolUse hooks answer for `call`. The engine answers a
    /// `StructuredOutput` call itself, so no hook sees it.
    fn preHooked(self: *const Engine, call: reply_mod.Call) bool {
        return self.hooked(.pre_tool_use) and !self.outputTool(self.reply.toolName(call));
    }

    /// Sends call `index`'s PreToolUse hook operation, in its permit's place.
    fn askPreHook(self: *Engine, index: u16) void {
        const call = &self.reply.calls.items[index];
        self.writeToolHook(
            .pre_tool_use,
            call.*,
            null,
            .{},
        ) catch return self.fail("out of memory for a hook", .{});
        call.op = self.nextId();
        self.call_hooks[index].asking = .pre;
        const header: OpHeader = .{
            .id = call.op,
            .node = 0,
            .stream = 0,
            .hand = 0,
            .kind = .hook,
            .flags = 0,
            .len = @intCast(self.segment.items.len),
            .limit = 0,
        };
        self.sink.op(self.sink.ctx, &header, self.segment.items);
    }

    /// A PreToolUse or PostToolUse hook's input, into `segment`, with Claude Code 2.1.337's fields:
    /// the tool's name and input, its result for PostToolUse, and the call's id. A PostToolUse
    /// hook sees the input the call ran with.
    fn writeToolHook(
        self: *Engine,
        event: hooks.Event,
        call: reply_mod.Call,
        result: ?[]const u8,
        how: Finish,
    ) error{OutOfMemory}!void {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(self.gpa);
        if (event == .post_tool_use) try self.writeCallInput(
            call,
            &input,
        ) else try self.writeInput(call, &input);
        self.segment.clearRetainingCapacity();
        try self.segment.print(
            self.gpa,
            "{{\"hook_event_name\":\"{s}\",\"tool_name\":\"{s}\",\"tool_input\":",
            .{ event.name(), self.reply.toolName(call) },
        );
        try self.segment.appendSlice(self.gpa, input.items);
        if (result) |bytes| {
            try self.segment.appendSlice(self.gpa, ",\"tool_response\":");
            if (how.raw) try self.segment.appendSlice(
                self.gpa,
                bytes,
            ) else try appendJsonString(self.gpa, &self.segment, bytes);
        }
        try self.segment.print(self.gpa, ",\"tool_use_id\":\"{s}\"}}", .{self.reply.text(call.id)});
    }

    /// Call `index`'s PreToolUse or PostToolUse hooks answered.
    fn onCallHook(self: *Engine, index: u16, status: u32, bytes: []const u8) void {
        const hook = &self.call_hooks[index];
        const asking = hook.asking;
        hook.asking = .none;
        const event: hooks.Event = if (asking == .pre) .pre_tool_use else .post_tool_use;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const outcome: hooks.Outcome = if (status == 0) hooks.merge(
            arena.allocator(),
            event,
            bytes,
        ) catch return self.fail("out of memory for a hook answer", .{}) else .{};
        const name = self.reply.toolName(self.reply.calls.items[index]);
        // A blocked result keeps its text, and the reason goes to the model beside it.
        if (event == .post_tool_use and outcome.decision == .deny) self.writeHookPart(
            &hook.parts,
            .blocking,
            event.name(),
            name,
            outcome.reason,
        ) catch return self.fail("out of memory for a hook answer", .{});
        self.writeContexts(
            &hook.parts,
            event.name(),
            name,
            outcome.contexts,
        ) catch return self.fail("out of memory for a hook answer", .{});
        switch (asking) {
            .pre => self.onPreOutcome(index, outcome),
            .post => self.onPostOutcome(index, outcome),
            .none => unreachable,
        }
    }

    /// A PreToolUse outcome decides in the permit's place: deny ends the call with Claude Code's
    /// text, allow runs it, ask asks for the permit, and proceed asks only when the call needs
    /// one. In `bypass` mode no one answers a permit, so ask denies with the hook's reason, as
    /// Claude Code 2.1.337 does without a permission prompt.
    fn onPreOutcome(self: *Engine, index: u16, outcome: hooks.Outcome) void {
        const hook = &self.call_hooks[index];
        if (outcome.updated_input) |input| hook.input = self.gpa.dupe(
            u8,
            input,
        ) catch return self.fail("out of memory for a hook answer", .{});
        switch (outcome.decision) {
            .deny => {
                const name = self.reply.toolName(self.reply.calls.items[index]);
                const text = self.deniedText(name, outcome.reason) catch
                    return self.fail("out of memory for a hook answer", .{});
                defer self.gpa.free(text);
                self.denyCall(index, text);
            },
            .allow => self.carryOut(
                tools.step(
                    &self.tool_reply,
                    .{ .permitted = .{ .index = index, .allowed = true } },
                ),
            ),
            .ask => if (self.permission_mode == .ask) self.dispatch(
                index,
                .permit,
            ) else self.denyCall(
                index,
                if (outcome.reason.len > 0) outcome.reason else denied_text,
            ),
            .proceed => if (hook.permit) self.dispatch(
                index,
                .permit,
            ) else self.carryOut(
                tools.step(
                    &self.tool_reply,
                    .{ .permitted = .{ .index = index, .allowed = true } },
                ),
            ),
        }
    }

    /// Call `index` does not run: `text` is its result, which the next intent holds. A resume finds
    /// malformed arguments again in the reply, so no record holds theirs.
    fn denyCall(self: *Engine, index: u16, text: []const u8) void {
        const stores = self.journal_on and !self.reply.calls.items[index].malformed;
        if (stores) self.call_hooks[index].denied = self.gpa.dupe(u8, text) catch
            return self.fail("out of memory for a tool result", .{});
        self.reply.setResult(index, text) catch |err| return self.resultFailed(err);
        self.emitTool(self.reply.calls.items[index], .result, "failed", text);
        self.carryOut(
            tools.step(&self.tool_reply, .{ .permitted = .{ .index = index, .allowed = false } }),
        );
    }

    /// How a call's result is taken: as a JSON value, a cell's, and with a `tool.result` event,
    /// which a replayed step does not send.
    const Finish = struct { raw: bool = false, emit: bool = true, replaced: bool = false };

    /// Call `index` ran. An ok result waits for the host's PostToolUse hooks, which may replace it,
    /// and then becomes the call's result.
    fn finishCall(self: *Engine, index: u16, ok: bool, bytes: []const u8, how: Finish) void {
        const call = &self.reply.calls.items[index];
        const waits = self.hooked(.post_tool_use) and !self.settled();
        if (ok and waits and !self.outputTool(self.reply.toolName(call.*))) {
            const hook = &self.call_hooks[index];
            self.writeToolHook(
                .post_tool_use,
                call.*,
                bytes,
                how,
            ) catch return self.fail("out of memory for a hook", .{});
            hook.result = self.gpa.dupe(
                u8,
                bytes,
            ) catch return self.fail("out of memory for a hook", .{});
            hook.ok = ok;
            hook.raw = how.raw;
            hook.emit = how.emit;
            hook.asking = .post;
            call.op = self.nextId();
            const header: OpHeader = .{
                .id = call.op,
                .node = 0,
                .stream = 0,
                .hand = 0,
                .kind = .hook,
                .flags = 0,
                .len = @intCast(self.segment.items.len),
                .limit = 0,
            };
            self.sink.op(self.sink.ctx, &header, self.segment.items);
            return;
        }
        self.takeResult(index, ok, bytes, how);
    }

    fn takeResult(self: *Engine, index: u16, ok: bool, bytes: []const u8, how: Finish) void {
        const stored = self.writeResult(index, ok, bytes, how) catch |err| blk: {
            if (!self.dropResult(index, err)) return;
            break :blk Stored{ .ok = false, .shown = "" };
        };
        if (how.emit) self.emitTool(
            self.reply.calls.items[index],
            .result,
            if (stored.ok) "completed" else "failed",
            stored.shown,
        );
        self.carryOut(
            tools.step(&self.tool_reply, .{ .ran = .{ .index = index, .ok = stored.ok } }),
        );
    }

    fn writeResult(
        self: *Engine,
        index: u16,
        ok: bool,
        bytes: []const u8,
        how: Finish,
    ) reply_mod.Error!Stored {
        if (how.raw) {
            try self.reply.setRaw(index, bytes);
            return .{ .ok = ok, .shown = bytes };
        }
        // A hook's replacement output is the result text, never an MCP envelope.
        if (how.replaced) {
            try self.setText(index, bytes);
            return .{ .ok = ok, .shown = bytes };
        }
        return self.storeAnswer(index, ok, bytes);
    }

    /// Takes the result of call `index` as the tool gave it, when the run ends before its
    /// PostToolUse hooks answer. Returns whether the call was ok.
    fn takeHeld(self: *Engine, index: u16) bool {
        const hook = &self.call_hooks[index];
        std.debug.assert(hook.asking == .post);
        hook.asking = .none;
        const held = hook.result.?;
        hook.result = null;
        defer self.gpa.free(held);
        // A result past its limit reads as an empty error.
        const stored = self.writeResult(index, hook.ok, held, .{ .raw = hook.raw }) catch
            return false;
        if (hook.emit) self.emitTool(
            self.reply.calls.items[index],
            .result,
            if (stored.ok) "completed" else "failed",
            stored.shown,
        );
        return stored.ok;
    }

    /// The PostToolUse outcome: a replacement output becomes the result, as text.
    fn onPostOutcome(self: *Engine, index: u16, outcome: hooks.Outcome) void {
        const hook = &self.call_hooks[index];
        const held = hook.result.?;
        hook.result = null;
        defer self.gpa.free(held);
        const how: Finish = .{
            .raw = hook.raw and outcome.updated_output == null,
            .emit = hook.emit,
            .replaced = outcome.updated_output != null,
        };
        self.takeResult(index, hook.ok, outcome.updated_output orelse held, how);
    }

    /// Answers every call of a reply that will not run.
    fn answerUnrun(self: *Engine) error{OutOfMemory}!void {
        std.debug.assert(self.reply.calls.items.len > 0);
        for (self.reply.calls.items, 0..) |*call, i| {
            // A reply near its limit leaves no room for the text, and `writeResults` fills in another.
            self.reply.setResult(@intCast(i), unrun_text) catch {};
            call.is_error = true;
        }
        return self.appendResults();
    }

    /// Writes the reply's results into history, in call order.
    fn appendResults(self: *Engine) error{OutOfMemory}!void {
        const n = self.reply.calls.items.len;
        self.segment.clearRetainingCapacity();
        if (self.onResponses())
            try self.reply.writeOutputs(
                &self.segment,
                if (self.on(.grok)) "" else self.session_id,
                @intCast(self.history.items.len + self.dropped),
            )
        else if (self.on(.generic))
            try self.reply.writeToolMessages(&self.segment)
        else if (self.on(.gemini))
            try self.reply.writeStepResults(&self.segment)
        else
            try self.reply.writeResults(&self.segment);
        try self.appendSegment(self.segment.items);
        // The results' estimate joins the reply's, counted on the batch's last result.
        const results: u8 = @intCast(@min(n, std.math.maxInt(u8)));
        for (0..results) |i| _ = self.cstep(
            .{ .result = if (i + 1 == results) estimateTokens(self.segment.items) else 0 },
        );
    }

    /// Every call is done: the results go into history in call order, and the turn goes on.
    fn toolsFinished(self: *Engine) void {
        const n = self.reply.calls.items.len;
        std.debug.assert(n <= self.calls.len);
        for (self.calls[0..n], 0..) |call, i| {
            if (call.outcome == .interrupted) {
                // A reply holds at most `self.calls.len` calls, which `open` caps at 2^16 - 1.
                const index: u16 = @intCast(i);
                self.reply.calls.items[i].result = .{ .start = 0, .end = 0 };
                // This call ran, and only its PostToolUse hooks had yet to answer.
                if (self.call_hooks[i].asking == .post) {
                    self.cancelTool(index);
                    self.reply.calls.items[i].is_error = !self.takeHeld(index);
                    continue;
                }
                // The hooks' texts go with the result they are about, which never came.
                self.call_hooks[i].parts.clearRetainingCapacity();
                // A running call's own answer may have arrived, but cancel made it unknown.
                self.reply.setResult(index, interrupted_text) catch {};
                self.emitTool(self.reply.calls.items[i], .result, "cancelled", interrupted_text);
                if (self.reply.calls.items[i].op != 0) self.cancelTool(index);
            }
            self.reply.calls.items[i].is_error = call.outcome != .ok;
        }
        self.appendResults() catch return self.fail("out of memory for history", .{});
        // L2: the turn core decides whether the round goes on, so a cancelled or failed turn
        // stops here, and its notices end with it.
        var plan: turn.Plan = .{};
        for (0..n) |_| plan = self.tstep(.tool_done);
        // The round's hook texts, in call order and then the cells' nested calls', go before its
        // notices in one system message, as Claude Code's do after the results. They stay in history
        // when the turn stops here, since Claude Code 2.1.337 sends them with the next prompt.
        const goes_on = plan.send or plan.hold;
        var parts: std.ArrayList(u8) = .empty;
        defer parts.deinit(self.gpa);
        for (self.call_hooks[0..n]) |hook| {
            self.joinPart(
                &parts,
                hook.parts.items,
            ) catch return self.fail("out of memory for history", .{});
        }
        self.joinPart(
            &parts,
            self.nest_parts.items,
        ) catch return self.fail("out of memory for history", .{});
        self.nest_parts.clearRetainingCapacity();
        if (!goes_on) self.clearNotices();
        if (self.notices.items.len > 0 or parts.items.len > 0) {
            self.appendNotices(
                .round,
                parts.items,
            ) catch return self.fail("out of memory for history", .{});
        }
        if (self.state.reason == .model_calls) return self.capped();
        if (!goes_on) return;
        // L7: a round that brought the structured output holds instead of calling the model.
        if (plan.hold) return self.hold();
        if (plan.send) self.takeSteers(.call);
    }

    /// A Code Mode `exec` or `wait` call, which the engine runs with the turn's cells.
    fn isCellCall(self: *const Engine, call: reply_mod.Call) bool {
        if (!self.code_mode or !(self.on(.codex) or self.on(.claude))) return false;
        const name = self.reply.toolName(call);
        // A claude top-level call to a nested tool, the host's included, gets the refusal from
        // `onCellCall`. The codex harness runs a top-level call to one as a direct call.
        return std.mem.eql(
            u8,
            name,
            "exec",
        ) or std.mem.eql(
            u8,
            name,
            "wait",
        ) or (self.on(.claude) and ((self.harness_tools and nestedTool(true, self.agents, name)) or
            self.isHostTool(name)));
    }

    fn isHostTool(self: *const Engine, name: []const u8) bool {
        for (self.host_names) |known| if (std.mem.eql(u8, known, name)) return true;
        return false;
    }

    /// Whether `exec` or `wait` call `call` runs on the session's hand. Its calls to the host's
    /// tools come back to the host as callbacks while the call waits (`src/hand/cells.zig`).
    fn onHand(self: *const Engine, call: reply_mod.Call) bool {
        if (!self.hand_cells) return false;
        const name = self.reply.toolName(call);
        return std.mem.eql(u8, name, "exec") or std.mem.eql(u8, name, "wait");
    }

    /// A failed result of call `index` as text, a JSON string.
    fn textResult(self: *Engine, index: u16, text: []const u8) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        appendJsonString(
            self.gpa,
            &out,
            text,
        ) catch return self.fail("out of memory for a cell", .{});
        self.cellResult(index, false, out.items);
    }

    /// Starts `exec` or `wait` call `index` with a 0 ms `wait`, whose answer stamps its start
    /// with the host's clock. The call runs when the stamp comes back, outside the tool core's
    /// plan, so a result it gets at once never lands inside `carryOut`.
    fn stampCellCall(self: *Engine, index: u16) void {
        const call = &self.reply.calls.items[index];
        self.emitTool(call.*, .call, "", "");
        call.op = self.sendTimer(0);
    }

    /// Sends a `wait` of `ms` milliseconds and returns its operation.
    fn sendTimer(self: *Engine, ms: u64) u64 {
        var buffer: [20]u8 = undefined;
        const payload = std.fmt.bufPrint(&buffer, "{d}", .{ms}) catch unreachable;
        const id = self.nextId();
        const header: OpHeader = .{
            .id = id,
            .node = 0,
            .stream = 0,
            .hand = 0,
            .kind = .wait,
            .flags = 0,
            .len = @intCast(payload.len),
            .limit = 0,
        };
        self.sink.op(self.sink.ctx, &header, payload);
        return id;
    }

    /// Runs `exec` or `wait` call `index`, which started at `now` on the host's clock, in the cell
    /// loop.
    fn onCellCall(self: *Engine, index: u16, now: u64) void {
        const call = self.reply.calls.items[index];
        self.segment.clearRetainingCapacity();
        self.writeCallInput(
            call,
            &self.segment,
        ) catch return self.fail("out of memory for a cell", .{});
        self.configureCells();
        self.cell_loop.call(
            index,
            self.reply.toolName(call),
            self.reply.text(call.id),
            self.segment.items,
            now,
        ) catch return self.fail("out of memory for a cell", .{});
    }

    /// Sets the cell loop's harness, tools, and snapshots from the session before a cell starts.
    fn configureCells(self: *Engine) void {
        self.cell_loop.hand = self.cell_scope.items;
        self.cell_loop.claude = self.on(.claude);
        self.cell_loop.agents = self.agents;
        self.cell_loop.harness_tools = self.harness_tools;
        self.cell_loop.host_names = self.host_names;
        self.cell_loop.host_servers = self.host_servers;
        self.cell_loop.host_waits = self.host_waits;
        self.cell_loop.frame = if (serves_mcp) &cells_mod.mcp_result.frame else null;
        self.cell_loop.all_tools = if (self.on(.codex)) self.host_all_tools else "";
        // J10: a journaled cell's waits carry snapshots, which a restart thaws. A hand's cells
        // live outside the journal.
        self.cell_loop.snapshots = self.journal_on and !self.hand_cells;
    }

    /// The cell loop's `Sink.send`: a `cell`, nested `tool`, `wait`, or `cancel` operation.
    fn cellSend(ctx: *anyopaque, kind: cells_mod.Kind, stream: u64, payload: []const u8) u64 {
        // Only the codex and claude harnesses run cells, so a build without them links neither
        // sink function's body.
        if (comptime !(serves(.codex) or serves(.claude))) unreachable;
        const self: *Engine = @ptrCast(@alignCast(ctx));
        const id = self.nextId();
        if (self.stopped) return id;
        // J4, J10: a thawed cell's call whose intent the log holds never runs or meets its
        // PreToolUse hooks again. The log answers it at the next poll, once the loop knows its
        // operation, and its PostToolUse hooks run again on the stored result, as a replayed
        // direct call's do.
        if (kind == .tool and self.journaling()) if (self.storedNest(@intCast(stream), payload) catch {
            self.storeFailed("the cell's pending call differs from its journal intent");
            return id;
        }) |at| {
            // The stored operation holds a PreToolUse hook's replacement input.
            var fields: reply_mod.Reader = .{ .bytes = self.jpayloads[at] };
            _ = fields.field() catch unreachable;
            const stored = fields.field() catch unreachable;
            const owned = self.gpa.dupe(u8, stored) catch {
                self.fail("out of memory for a hook", .{});
                return id;
            };
            self.nest_hooks.append(
                self.gpa,
                .{
                    .op = id,
                    .slot = @intCast(stream),
                    .stage = .running,
                    .logged = true,
                    .payload = owned,
                },
            ) catch {
                self.gpa.free(owned);
                self.fail("out of memory for a hook", .{});
                return id;
            };
            self.nest_replays.append(
                self.gpa,
                .{ .op = id, .at = at },
            ) catch self.fail("out of memory for a cell", .{});
            return id;
        };
        // A nested call meets the same hooks as a direct one, as Claude Code's Code Mode calls do.
        switch (kind) {
            .tool => {
                self.holdNest(id, @intCast(stream), payload);
                return id;
            },
            .cancel => if (self.cancelNestHook(stream)) return id,
            .cell, .wait => {},
        }
        self.sendCellOp(id, kind, stream, payload);
        return id;
    }

    /// Nested call `op` of slot `slot`'s cell, with payload `payload`, as it waits for a nest
    /// slot. J10: the first nested call of a wait carries the cell's snapshot, the output the cell
    /// sent before it, which a thaw cannot print again, and the replay that stands in when the
    /// snapshot does not thaw. They count toward the turn's budget, the snapshot goes first when
    /// they do not fit, and no new action runs without its replay data.
    fn heldNest(
        self: *Engine,
        slot: u8,
        op: u64,
        payload: []const u8,
    ) error{ OutOfMemory, LimitExceeded }!HeldNest {
        var held: HeldNest = .{
            .op = op,
            .cell = self.cell_loop.state.slots[slot].id,
            .step = self.cell_steps[slot],
            .payload = try self.gpa.dupe(u8, payload),
        };
        errdefer self.gpa.free(held.payload);
        errdefer held.freeReplay(self.gpa);
        held.snapshot = self.cell_loop.takeSnapshot(slot);
        const taken = try self.cell_loop.takeReplay(slot);
        held.answers = taken.answers;
        held.start = taken.start;
        const first = held.snapshot.len > 0 or held.answers.len > 0 or held.start.len > 0;
        if (first) held.output = try self.cell_loop.pendingOutput(slot);
        const rest = held.output.len + held.answers.len + held.start.len;
        if (self.snapshot_bytes + held.snapshot.len + rest > max_snapshot_bytes) {
            self.gpa.free(held.snapshot);
            held.snapshot = &.{};
        }
        if (self.snapshot_bytes + rest > max_snapshot_bytes) return error.LimitExceeded;
        self.snapshot_bytes += held.snapshot.len + held.output.len + held.answers.len +
            held.start.len;
        std.debug.assert(self.snapshot_bytes <= max_snapshot_bytes);
        std.debug.assert(held.payload.len > 0);
        return held;
    }

    /// Sends a cell operation the cell loop made, as its id.
    fn sendCellOp(
        self: *Engine,
        id: u64,
        kind: cells_mod.Kind,
        stream: u64,
        payload: []const u8,
    ) void {
        if (self.journaling()) switch (kind) {
            .tool => {
                // J3: a nested call runs only once its intent is stored.
                const held = self.heldNest(@intCast(stream), id, payload) catch |err| {
                    return self.storeFailed(switch (err) {
                        error.LimitExceeded => "the cell replay exceeds the turn's journal budget",
                        error.OutOfMemory => "out of memory for a cell",
                    });
                };
                self.held_nests.append(self.gpa, held) catch {
                    self.gpa.free(held.payload);
                    held.freeReplay(self.gpa);
                    return self.fail("out of memory for a cell", .{});
                };
                return self.beginNests();
            },
            .cancel => if (self.cancelNest(stream)) return,
            .cell, .wait => {},
        };
        const header: OpHeader = .{ .id = id, .node = 0, .stream = if (kind == .tool) 0 else stream, .hand = 0, .kind = switch (kind) {
            .cell => .cell,
            .tool => .tool,
            .wait => .wait,
            .cancel => .cancel,
        }, .flags = if (kind == .tool) nested_flag else 0, .len = @intCast(
            payload.len,
        ), .limit = 0 };
        if (kind == .tool) self.emitNestedCall(payload);
        self.sink.op(self.sink.ctx, &header, payload);
    }

    /// Holds nested call `op` behind its PreToolUse hooks, or sends it when only PostToolUse
    /// hooks wait for it.
    fn holdNest(self: *Engine, op: u64, slot: u8, payload: []const u8) void {
        const owned = self.gpa.dupe(
            u8,
            payload,
        ) catch return self.fail("out of memory for a hook", .{});
        self.nest_hooks.append(self.gpa, .{ .op = op, .slot = slot, .payload = owned }) catch {
            self.gpa.free(owned);
            return self.fail("out of memory for a hook", .{});
        };
        // Each entry owns a payload allocation, so the list never reaches 2^32 entries.
        const index = @as(u32, @intCast(self.nest_hooks.items.len - 1));
        if (!self.hooked(.pre_tool_use)) return self.runNestHooked(index);
        self.sendNestHook(index, .pre_tool_use, null);
    }

    /// Sends nested call `index`'s hook operation for `event`, with its result for PostToolUse.
    fn sendNestHook(self: *Engine, index: u32, event: hooks.Event, result: ?[]const u8) void {
        const n = &self.nest_hooks.items[index];
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const nested = json.parse(
            Nested,
            arena.allocator(),
            n.payload,
        ) catch |err| return self.nestUnread(err);
        self.segment.clearRetainingCapacity();
        self.writeNestHook(
            event,
            nested.name.value,
            nested.input.bytes,
            result,
            nested.id.value,
        ) catch return self.fail("out of memory for a hook", .{});
        n.hook = self.nextId();
        const header: OpHeader = .{
            .id = n.hook,
            .node = 0,
            .stream = 0,
            .hand = 0,
            .kind = .hook,
            .flags = nested_flag,
            .len = @intCast(self.segment.items.len),
            .limit = 0,
        };
        self.sink.op(self.sink.ctx, &header, self.segment.items);
    }

    fn nestUnread(self: *Engine, err: json.ParseError) void {
        if (err == error.OutOfMemory) return self.fail("out of memory for a nested call", .{});
        self.fail("the cell sent a nested call the engine cannot read", .{});
    }

    fn writeNestHook(
        self: *Engine,
        event: hooks.Event,
        name: []const u8,
        input: []const u8,
        result: ?[]const u8,
        id: []const u8,
    ) error{OutOfMemory}!void {
        try self.segment.print(
            self.gpa,
            "{{\"hook_event_name\":\"{s}\",\"tool_name\":",
            .{event.name()},
        );
        try appendJsonString(self.gpa, &self.segment, name);
        try self.segment.appendSlice(self.gpa, ",\"tool_input\":");
        try self.segment.appendSlice(self.gpa, input);
        if (result) |bytes| {
            try self.segment.appendSlice(self.gpa, ",\"tool_response\":");
            try appendJsonString(self.gpa, &self.segment, bytes);
        }
        try self.segment.appendSlice(self.gpa, ",\"tool_use_id\":");
        try appendJsonString(self.gpa, &self.segment, id);
        try self.segment.append(self.gpa, '}');
    }

    /// Nested call `index` runs: its tool operation goes out, through the journal when it is on.
    /// The engine keeps the call until it ends, since the host can add a PostToolUse hook meanwhile.
    fn runNestHooked(self: *Engine, index: u32) void {
        const n = &self.nest_hooks.items[index];
        n.stage = .running;
        n.hook = 0;
        self.sendCellOp(n.op, .tool, n.slot, n.payload);
    }

    /// Ends nested call `index` with `text` as its result, which the cell reads.
    fn endNest(self: *Engine, index: u32, status: u32, text: []const u8) void {
        const n = self.nest_hooks.swapRemove(index);
        defer {
            self.gpa.free(n.payload);
            self.gpa.free(n.result);
        }
        if (n.logged) self.nest_logged = n.op;
        defer self.nest_logged = 0;
        _ = self.cell_loop.answer(
            n.op,
            status,
            text,
        ) catch return self.fail("out of memory for a cell", .{});
    }

    /// A nested call's hooks or permit answered. Returns false when `id` is no such operation.
    fn onNestHook(self: *Engine, id: u64, status: u32, bytes: []const u8) bool {
        const index = for (self.nest_hooks.items, 0..) |n, i| {
            if (n.hook == id and n.hook != 0) break @as(u32, @intCast(i));
        } else return false;
        const n = &self.nest_hooks.items[index];
        n.hook = 0;
        if (n.stage == .permit) {
            if (status == 0) {
                self.runNestHooked(index);
                return true;
            }
            self.endNest(index, 1, if (bytes.len > 0) bytes else denied_text);
            return true;
        }
        const event: hooks.Event = if (n.stage == .pre) .pre_tool_use else .post_tool_use;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const outcome: hooks.Outcome = if (status == 0) hooks.merge(a, event, bytes) catch {
            self.fail("out of memory for a hook answer", .{});
            return true;
        } else .{};
        const nested = json.parse(Nested, a, n.payload) catch |err| {
            self.nestUnread(err);
            return true;
        };
        const name = nested.name.value;
        self.nestTexts(event, name, outcome) catch {
            self.fail("out of memory for a hook answer", .{});
            return true;
        };
        if (event == .post_tool_use) {
            const result = n.result;
            n.result = &.{};
            defer self.gpa.free(result);
            self.endNest(index, 0, outcome.updated_output orelse result);
            return true;
        }
        if (outcome.updated_input) |input| self.rewriteNest(
            index,
            nested,
            input,
        ) catch {
            self.fail("out of memory for a hook answer", .{});
            return true;
        };
        self.onNestPre(index, name, outcome);
        return true;
    }

    /// A nested call's PreToolUse outcome decides as a direct call's does (`onPreOutcome`): deny
    /// ends it with Claude Code's text, ask sends its permit or denies in `bypass` mode, and allow
    /// or proceed runs it.
    fn onNestPre(self: *Engine, index: u32, name: []const u8, outcome: hooks.Outcome) void {
        std.debug.assert(index < self.nest_hooks.items.len);
        std.debug.assert(self.nest_hooks.items[index].stage == .pre);
        switch (outcome.decision) {
            .deny => {
                const text = self.deniedText(name, outcome.reason) catch
                    return self.fail("out of memory for a hook answer", .{});
                defer self.gpa.free(text);
                self.endNest(index, 1, text);
            },
            .ask => if (self.permission_mode == .ask) {
                const c = &self.nest_hooks.items[index];
                c.stage = .permit;
                c.hook = self.nextId();
                const header: OpHeader = .{
                    .id = c.hook,
                    .node = 0,
                    .stream = 0,
                    .hand = 0,
                    .kind = .permit,
                    .flags = nested_flag,
                    .len = @intCast(c.payload.len),
                    .limit = 0,
                };
                self.sink.op(self.sink.ctx, &header, c.payload);
            } else self.endNest(
                index,
                1,
                if (outcome.reason.len > 0) outcome.reason else denied_text,
            ),
            .allow, .proceed => self.runNestHooked(index),
        }
    }

    /// A nested call's hook texts, for the next round's system message.
    fn nestTexts(
        self: *Engine,
        event: hooks.Event,
        name: []const u8,
        outcome: hooks.Outcome,
    ) error{OutOfMemory}!void {
        if (event == .post_tool_use and outcome.decision == .deny) try self.writeHookPart(
            &self.nest_parts,
            .blocking,
            event.name(),
            name,
            outcome.reason,
        );
        try self.writeContexts(&self.nest_parts, event.name(), name, outcome.contexts);
    }

    /// Nested call `index` runs with a PreToolUse hook's replacement input.
    fn rewriteNest(
        self: *Engine,
        index: u32,
        nested: Nested,
        input: []const u8,
    ) error{OutOfMemory}!void {
        var payload: std.ArrayList(u8) = .empty;
        errdefer payload.deinit(self.gpa);
        try payload.appendSlice(self.gpa, "{\"id\":");
        try appendJsonString(self.gpa, &payload, nested.id.value);
        try payload.appendSlice(self.gpa, ",\"name\":");
        try appendJsonString(self.gpa, &payload, nested.name.value);
        if (nested.operation_id) |op| {
            try payload.appendSlice(self.gpa, ",\"operation_id\":");
            try appendJsonString(self.gpa, &payload, op.value);
        }
        try payload.appendSlice(self.gpa, ",\"original\":");
        try appendJsonString(self.gpa, &payload, nested.input.bytes);
        try payload.print(self.gpa, ",\"input\":{s}}}", .{input});
        const owned = try payload.toOwnedSlice(self.gpa);
        self.gpa.free(self.nest_hooks.items[index].payload);
        self.nest_hooks.items[index].payload = owned;
    }

    /// A nested call's answer reaches its cell, after the host's PostToolUse hooks for an ok
    /// result. Returns whether `id` was a cell's operation.
    fn answerNested(self: *Engine, id: u64, status: u32, bytes: []const u8) cells_mod.Error!bool {
        const index = for (self.nest_hooks.items, 0..) |n, i| {
            if (n.op == id and n.stage == .running) break @as(u32, @intCast(i));
        } else return self.cell_loop.answer(id, status, bytes);
        if (status != 0 or !self.hooked(.post_tool_use)) {
            self.endNest(index, status, bytes);
            return true;
        }
        const n = &self.nest_hooks.items[index];
        n.result = try self.gpa.dupe(u8, bytes);
        n.stage = .post;
        self.sendNestHook(index, .post_tool_use, bytes);
        return true;
    }

    /// The cell loop stops nested call `stream`. One that waits on its hooks or permit never went
    /// out, or already ran, so the host is told to drop the hook operation instead. Returns
    /// whether the cancel ends here.
    fn cancelNestHook(self: *Engine, stream: u64) bool {
        const index = for (self.nest_hooks.items, 0..) |n, i| {
            if (n.op == stream) break i;
        } else return false;
        const n = self.nest_hooks.swapRemove(index);
        defer {
            self.gpa.free(n.payload);
            self.gpa.free(n.result);
        }
        if (n.stage == .running) return false;
        const header: OpHeader = .{
            .id = self.nextId(),
            .node = 0,
            .stream = n.hook,
            .hand = 0,
            .kind = .cancel,
            .flags = 0,
            .len = 0,
            .limit = 0,
        };
        self.sink.op(self.sink.ctx, &header, &.{});
        return true;
    }

    /// The turn's end drops every nested call its hooks held.
    fn dropNestHooks(self: *Engine) void {
        for (self.nest_hooks.items) |n| {
            self.gpa.free(n.payload);
            self.gpa.free(n.result);
        }
        self.nest_hooks.clearRetainingCapacity();
        self.nest_parts.clearRetainingCapacity();
    }

    /// The cell loop's `Sink.result`.
    fn cellLoopResult(ctx: *anyopaque, index: u16, ok: bool, out: []const u8) void {
        if (comptime !(serves(.codex) or serves(.claude))) unreachable;
        const self: *Engine = @ptrCast(@alignCast(ctx));
        self.cellResult(index, ok, out);
    }

    /// The cell loop's `Sink.ended`: a nested call's `tool.result`. One the log answers sent its
    /// own before the restart, or in `openJournal`.
    fn nestEnded(ctx: *anyopaque, call: cells_mod.Ended) void {
        if (comptime !(serves(.codex) or serves(.claude))) unreachable;
        const self: *Engine = @ptrCast(@alignCast(ctx));
        if (!self.nested_events or self.stopped) return;
        if (call.op == self.nest_logged) return;
        for (self.nest_replays.items) |r| if (r.op == call.op) return;
        for (self.nest_hooks.items) |n| if (n.op == call.op and n.logged) return;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const id = a.print("{s}/code-{d}", .{ call.call_id, call.n }) catch return;
        const result = switch (call.status) {
            .cancelled => interrupted_text,
            // A delegated command's reply also carries the files it changed, which the sandbox
            // takes. The cell reads the rest.
            .completed => if (std.mem.eql(u8, call.name, delegated_name)) landed: {
                const Reply = struct {
                    status: json.Uint(u8) = .{ .value = 0 },
                    stdout: json.String = .{ .value = "" },
                    stderr: json.String = .{ .value = "" },
                };
                const reply = json.parse(Reply, a, call.result) catch break :landed call.result;
                break :landed a.print("{{\"status\":{d},\"stdout\":{f},\"stderr\":{f}}}", .{
                    reply.status.value,
                    std.json.fmt(reply.stdout.value, .{}),
                    std.json.fmt(reply.stderr.value, .{}),
                }) catch return;
            } else call.result,
            .failed => call.result,
        };
        self.emitNested(id, call.name, .{ .result = .{
            .status = @tagName(call.status),
            .text = result,
        } });
    }

    /// Nested call `payload` starts: its `tool.call`, with the input it runs with.
    fn emitNestedCall(self: *Engine, payload: []const u8) void {
        if (comptime !(serves(.codex) or serves(.claude))) return;
        if (!self.nested_events) return;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const nested = json.parse(Nested, arena.allocator(), payload) catch return;
        self.emitNested(nested.id.value, nested.name.value, .{ .call = nested.input.bytes });
    }

    /// The nested call whose intent is number `nest` of the log had no outcome when the host
    /// crashed: its `tool.result`, as a direct call's.
    fn emitCutNest(self: *Engine, nest: u64) void {
        if (!self.nested_events) return;
        const payload = for (self.jlog, self.jpayloads) |r, payload| {
            if (r.kind == .nested and r.type == .intent and r.input == nest) break payload;
        } else unreachable;
        var fields: reply_mod.Reader = .{ .bytes = payload };
        _ = fields.field() catch unreachable;
        const op = fields.field() catch unreachable;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const nested = json.parse(Nested, arena.allocator(), op) catch
            return self.storeFailed("invalid nested call in the journal");
        self.emitNested(nested.id.value, nested.name.value, .{ .result = .{
            .status = "cancelled",
            .text = crash_text,
        } });
    }

    /// An `exec` that started a cell, at once or after it waited for a slot, names the step its
    /// nested calls' records belong to.
    fn cellStarted(ctx: *anyopaque, slot: u8, index: u16) void {
        if (comptime !(serves(.codex) or serves(.claude))) unreachable;
        const self: *Engine = @ptrCast(@alignCast(ctx));
        std.debug.assert(index < self.reply.calls.items.len);
        if (self.reply.calls.items[index].step) |k| self.cell_steps[slot] = k;
    }

    /// A cell can finish between observers. Journal its writes at settlement, before any result
    /// or dependent action, instead of waiting for a `wait` that might never come.
    fn cellWrites(ctx: *anyopaque, entries: []const cells_mod.Stored) void {
        if (comptime !(serves(.codex) or serves(.claude))) unreachable;
        const self: *Engine = @ptrCast(@alignCast(ctx));
        if (!self.journaling()) return;
        std.debug.assert(entries.len > 0);
        self.beginStore() catch return self.storeFailed("out of memory for cell writes");
        self.request_stores.ensureUnusedCapacity(self.gpa, 1) catch
            return self.storeFailed("out of memory for cell writes");
        self.writeValues(entries) catch return self.storeFailed("out of memory for cell writes");
        self.store_buf.items[12] = values_record;
        const id = self.nextId();
        self.request_stores.appendAssumeCapacity(.{ .id = id, .ends = null });
        self.sendStoreBuf(id, self.store_buf.items);
    }

    fn writeValues(self: *Engine, entries: []const cells_mod.Stored) error{OutOfMemory}!void {
        for (entries) |entry| {
            try self.writeBytes(entry.hand);
            try self.writeBytes(entry.key);
            try self.writeBytes(entry.value);
        }
    }

    fn restoreValues(self: *Engine, bytes: []const u8) Error!void {
        if (comptime !(serves(.codex) or serves(.claude))) return error.Unsupported;
        if (bytes.len == 0) return error.Corrupt;
        var r: reply_mod.Reader = .{ .bytes = bytes };
        while (r.at < bytes.len) {
            const hand = try r.field();
            const key = try r.field();
            const value = try r.field();
            if (!std.unicode.utf8ValidateSlice(hand) or !std.unicode.utf8ValidateSlice(key))
                return error.Corrupt;
            if (!(std.json.validate(self.gpa, value) catch return error.OutOfMemory))
                return error.Corrupt;
            try self.cell_loop.merge(hand, key, value);
        }
    }

    /// The result of `exec` or `wait` call `index`, a JSON string or array.
    fn cellResult(self: *Engine, index: u16, ok: bool, out: []const u8) void {
        if (self.journal_on) {
            self.beginStore() catch return self.fail("out of memory for a journal record", .{});
            self.writeToolResult(
                ok,
                out,
            ) catch return self.fail("out of memory for a journal record", .{});
            self.writeNestTexts() catch
                return self.fail("out of memory for a journal record", .{});
            self.storeResult(self.reply.calls.items[index].step.?);
        }
        self.finishCall(index, ok, out, .{ .raw = true });
    }

    /// Writes the hook texts of the round's nested calls after a cell call's result. No hook is
    /// asked again about a nested call once its cell's result is stored, so a restart reads them
    /// here. The result is JSON, which holds no NUL, so one ends it.
    fn writeNestTexts(self: *Engine) error{OutOfMemory}!void {
        if (self.nest_parts.items.len == 0) return;
        std.debug.assert(self.store_buf.items.len > 16);
        std.debug.assert(std.mem.indexOfScalar(u8, self.store_buf.items[17..], 0) == null);
        try self.store_buf.append(self.gpa, 0);
        try self.store_buf.appendSlice(self.gpa, self.nest_parts.items);
    }

    /// Takes the hook texts that `writeNestTexts` stored after a cell call's result. Each record
    /// holds the texts of the round so far, so the longest holds them all.
    fn takeNestTexts(self: *Engine, stored: []const u8) error{OutOfMemory}!void {
        const texts = storedParts(stored);
        if (texts.len <= self.nest_parts.items.len) return;
        self.nest_parts.clearRetainingCapacity();
        try self.nest_parts.appendSlice(self.gpa, texts);
        std.debug.assert(self.nest_parts.items.len == texts.len);
    }

    /// Routes an answer to the cell loop. Returns false when no live cell sent operation `id`.
    fn onCellOp(self: *Engine, id: u64, status: u32, bytes: []const u8) bool {
        if (!self.code_mode) return false;
        if (self.journaling()) for (self.nest_ops, 0..) |n, slot| {
            if (n.op != id or self.jnests[slot].phase != .act) continue;
            self.saveReceipt(@intCast(slot), status, bytes) catch
                self.storeFailed("out of memory for a nested result");
            return true;
        };
        return self.answerNested(id, status, bytes) catch blk: {
            self.fail("out of memory for a cell", .{});
            break :blk true;
        };
    }

    /// J4: neither a hook nor the VM may observe an answer that recovery cannot reproduce.
    fn saveReceipt(self: *Engine, slot: u16, status: u32, bytes: []const u8) !void {
        const op = self.nest_ops[slot].op;
        std.debug.assert(op != 0);
        std.debug.assert(self.jnests[slot].phase == .act);
        try self.beginStore();
        try self.writeToolResult(status == 0, bytes);
        try self.receipts.ensureUnusedCapacity(self.gpa, 1);
        const result = try self.gpa.dupe(u8, self.store_buf.items[16..]);
        const id = self.nextId();
        self.receipts.appendAssumeCapacity(.{ .store = id, .op = op, .result = result });
        self.nest_ops[slot] = .{};
        const record = journal.step(&self.jstate, .{ .nest_result = slot }).append;
        encodeRecord(record, self.store_buf.items[0..16]);
        self.sendRecord(id, self.store_buf.items, op);
        self.beginNests();
    }

    /// C7: the turn's end drops every cell.
    fn endCells(self: *Engine) void {
        self.cell_loop.end();
        self.dropNestHooks();
        self.thaws.clearRetainingCapacity();
        self.nest_replays.clearRetainingCapacity();
    }

    /// Whether the turn journals its cells' nested calls: the journal is on and still appends.
    fn journaling(self: *const Engine) bool {
        return self.journal_on and self.broken == null and self.jstate.phase == .running;
    }

    /// Begins the held nested calls that may begin now, oldest first: each stores its intent,
    /// whose payload is the cell's id in decimal, the call's operation, and the snapshot of the
    /// cell's wait as base64 when the call is the wait's first, and runs once it is stored.
    fn beginNests(self: *Engine) void {
        while (self.held_nests.items.len > 0) {
            const held = self.held_nests.items[0];
            const slot = journal.mayNest(&self.jstate, held.step) orelse return;
            self.beginStore() catch return self.storeFailed("out of memory for a journal record");
            var id: [10]u8 = undefined;
            self.writeBytes(
                std.fmt.bufPrint(&id, "{d}", .{held.cell}) catch unreachable,
            ) catch return self.storeFailed("out of memory for a journal record");
            self.writeBytes(
                held.payload,
            ) catch return self.storeFailed("out of memory for a journal record");
            // A replay writes all four fields, each possibly empty, so the reader finds each in
            // place. Without one, an empty snapshot or output writes nothing.
            const replays = held.answers.len > 0 or held.start.len > 0;
            const fields = [_][]const u8{ held.snapshot, held.output, held.answers, held.start };
            for (fields, 0..) |field, i| {
                if (!replays and (i >= 2 or field.len == 0)) continue;
                self.writeBytes(field) catch
                    return self.storeFailed("out of memory for a journal record");
            }
            held.freeReplay(self.gpa);
            _ = self.held_nests.orderedRemove(0);
            self.nest_ops[slot] = .{ .op = held.op, .payload = held.payload };
            self.sendStore(
                journal.step(
                    &self.jstate,
                    .{ .nest = .{ .slot = slot, .step = held.step } },
                ).append,
            );
        }
    }

    /// A nested call's intent is stored: its tool operation goes out.
    fn runNest(self: *Engine, slot: u16) void {
        const n = &self.nest_ops[slot];
        const header: OpHeader = .{
            .id = n.op,
            .node = 0,
            .stream = 0,
            .hand = 0,
            .kind = .tool,
            .flags = nested_flag,
            .len = @intCast(n.payload.len),
            .limit = 0,
        };
        self.emitNestedCall(n.payload);
        self.sink.op(self.sink.ctx, &header, n.payload);
        self.gpa.free(n.payload);
        n.payload = &.{};
    }

    /// The cell loop stops nested call `op`. A held call never began, and drops. A begun one
    /// ends interrupted (J4), and the host is told to stop it only if it went out. Returns
    /// whether `op` was a journaled nested call that never went out, so no cancel goes to the
    /// host.
    fn cancelNest(self: *Engine, op: u64) bool {
        for (self.receipts.items, 0..) |r, i| if (r.op == op) {
            self.gpa.free(self.receipts.orderedRemove(i).result);
            return true;
        };
        for (self.nest_replays.items, 0..) |r, i| if (r.op == op) {
            _ = self.nest_replays.orderedRemove(i);
            return true;
        };
        for (self.held_nests.items, 0..) |held, i| if (held.op == op) {
            const removed = self.held_nests.orderedRemove(i);
            self.gpa.free(removed.payload);
            removed.freeReplay(self.gpa);
            return true;
        };
        const slot = for (self.nest_ops, 0..) |n, s| {
            if (n.op == op and self.jnests[s].phase != .done) break s;
        } else return false;
        const went_out = self.jnests[slot].phase == .act;
        self.beginStore() catch {
            // The cell loop asks for this while it walks the cell's calls, so the run must not end here.
            self.storeFailed("out of memory for a journal record");
            return true;
        };
        self.sendStore(journal.step(&self.jstate, .{ .nest_cancel = @intCast(slot) }).append);
        self.gpa.free(self.nest_ops[slot].payload);
        self.nest_ops[slot] = .{};
        self.beginNests();
        return !went_out;
    }

    /// Starts the turn's journal state: a fresh one, or the stored log folded. J10: a cell a
    /// crash cut off is gone, so each nested call it left without an outcome ends interrupted
    /// before any step begins, and a later `wait` on it reads that it was lost.
    fn openJournal(self: *Engine, resumed: bool) void {
        @memset(&self.jnests, .{});
        self.snapshot_bytes = 0;
        if (!resumed) {
            self.jstate = .{ .slots = self.jslots, .nests = &self.jnests };
            return;
        }
        self.jstate = journal.fold(self.jlog, self.jslots, &self.jnests).state;
        defer if (self.crashed_out and !self.stopped) self.storeCancel();
        // Only a cell makes nested calls, so only a build with Code Mode recovers them.
        if (comptime !(serves(.codex) or serves(.claude))) return;
        while (true) switch (journal.step(&self.jstate, .recover)) {
            .append => |r| {
                self.beginStore() catch
                    return self.storeFailed("out of memory for a journal record");
                self.sendStore(r);
                self.emitCutNest(r.input);
            },
            else => break,
        };
        // Cell ids count up in a session: the next one follows every id the turn's records name.
        var top: u32 = 0;
        for (self.jlog, self.jpayloads) |r, payload| {
            if (r.kind == .nested and r.type == .intent) top = @max(
                top,
                nestCell(payload) orelse 0,
            );
            if (r.kind != .external and r.kind != .safe or r.type != .result) continue;
            top = @max(top, topCell(payload));
        }
        self.cell_loop.lost_below = @max(self.cell_loop.lost_below, top + 1);
        self.cell_loop.state.next_id = @max(self.cell_loop.state.next_id, top + 1);
        self.collectThaws() catch
            return self.storeFailed("out of memory for a cell");
    }

    /// The text of `exec` or `wait` call `index`, which a crash cut off (J10): the crash text,
    /// whether its cell thawed and runs on, then each nested call its cell made with its stored
    /// result, or as interrupted.
    fn lostCellText(self: *Engine, out: *std.ArrayList(u8), index: u16) error{OutOfMemory}!void {
        const call = self.reply.calls.items[index];
        try out.appendSlice(self.gpa, crash_text);
        // An `exec` names its cell by its step, and a `wait` by the cell's id.
        const waited = std.mem.eql(u8, self.reply.toolName(call), "wait");
        const cell: ?u32 = if (waited) (try self.waitedCell(call) orelse return) else null;
        const live: ?u32 = for (self.cell_loop.state.slots, 0..) |slot, s| {
            if (slot.id == 0) continue;
            if (if (cell) |id| slot.id == id else self.cell_steps[s] == call.step.?) break slot.id;
        } else null;
        // Zeptos's own text: Codex CLI has no journal, so no cell of its resumes.
        if (live) |id| try out.print(
            self.gpa,
            " Its cell resumed from its last snapshot and runs on as exec cell {d}: read it " ++
                "with wait. Each nested call below without a result failed in the cell with " ++
                "this text.",
            .{id},
        );
        var listed = false;
        for (self.jlog, self.jpayloads, 0..) |r, payload, i| {
            if (r.kind != .nested or r.type != .intent) continue;
            if (if (cell) |id| nestCell(payload) != id else r.step != call.step) continue;
            if (!listed) try out.appendSlice(self.gpa, if (live != null)
                " The nested calls it made before the crash:"
            else
                " Its cell is gone and does not run again. The nested calls it made:");
            listed = true;
            const Named = struct { name: json.String };
            var buffer: [256]u8 = undefined;
            var fba: std.heap.FixedBufferAllocator = .init(&buffer);
            var fields: reply_mod.Reader = .{ .bytes = payload };
            _ = fields.field() catch unreachable;
            const op = fields.field() catch unreachable;
            const name = if (json.parse(
                Named,
                fba.allocator(),
                op,
            )) |named| named.name.value else |_| "a tool";
            const result = self.nestOutcome(@intCast(i)) orelse {
                try out.print(
                    self.gpa,
                    "\n- {s} was interrupted, so its outcome is unknown.",
                    .{name},
                );
                continue;
            };
            const text = result[1..];
            var cut = @min(text.len, lost_result_bytes);
            while (cut < text.len and cut > 0 and text[cut] & 0xc0 == 0x80) cut -= 1;
            try out.print(
                self.gpa,
                "\n- {s} {s}:\n{s}",
                .{ name, if (result[0] == 0) "returned" else "failed", text[0..cut] },
            );
            if (cut < text.len) try out.print(self.gpa, "\n[{d} more bytes]", .{text.len - cut});
        }
    }

    /// The cell id `wait` call `call` names, or null when its input names none.
    fn waitedCell(self: *Engine, call: reply_mod.Call) error{OutOfMemory}!?u32 {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        self.segment.clearRetainingCapacity();
        try self.writeInput(call, &self.segment);
        var message: []const u8 = "";
        const arguments = core.codemode.parseWait(
            arena.allocator(),
            self.segment.items,
            &message,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused => return null,
        };
        return std.math.cast(u32, arguments.id);
    }

    /// The stored outcome of the nested call whose intent is record `at`: a result's payload, or
    /// null when the log holds none or an interrupted record.
    fn nestOutcome(self: *const Engine, at: u32) ?[]const u8 {
        return self.jpayloads[self.nestResultAt(at) orelse return null];
    }

    /// The record of the stored result of the nested call whose intent is record `at`, or null
    /// when the log holds none or an interrupted record.
    fn nestResultAt(self: *const Engine, at: u32) ?u32 {
        const intent = self.jlog[at];
        std.debug.assert(intent.kind == .nested);
        std.debug.assert(intent.type == .intent);
        for (self.jlog[at + 1 ..], at + 1..) |o, i| {
            if (o.kind == .nested and o.input == intent.input) return if (o.type == .result)
                @intCast(i)
            else
                null;
        }
        return null;
    }

    /// The thawed nested call the log answers next: the one whose result the log stored first,
    /// so a race the cell ran before the crash settles as it did, then each a crash cut off.
    fn nextReplay(self: *const Engine) usize {
        std.debug.assert(self.nest_replays.items.len > 0);
        var best: usize = 0;
        var best_at: u32 = std.math.maxInt(u32);
        for (self.nest_replays.items, 0..) |r, i| {
            const at = self.nestResultAt(r.at) orelse std.math.maxInt(u32);
            if (at >= best_at) continue;
            best = i;
            best_at = at;
        }
        std.debug.assert(best < self.nest_replays.items.len);
        return best;
    }

    /// J10: the cells of a restarted turn that thaw, each from the snapshot in its latest
    /// nested intent that carries one.
    fn collectThaws(self: *Engine) error{OutOfMemory}!void {
        self.thaws.clearRetainingCapacity();
        // A session that resumes without Code Mode routes no cell answers, and a hand's cells
        // store no snapshots.
        if (!self.code_mode or self.hand_cells) return;
        // J12: a turn that is cancelled, or that crashed too often, runs nothing more, so its cells
        // stay lost.
        if (self.jstate.cancelling or self.crashed_out) return;
        for (self.jlog, self.jpayloads, 0..) |r, payload, i| {
            if (r.kind != .nested or r.type != .intent) continue;
            // The turn's stored snapshots, outputs, and replays count toward its budget, so a
            // restart adds none past it. An intent with only empty fields resumes nothing.
            var stored: u64 = (intentField(payload, .snapshot) orelse continue).len;
            for ([_]IntentField{ .output, .answers, .start }) |which| {
                if (intentField(payload, which)) |field| stored += field.len;
            }
            self.snapshot_bytes += stored;
            if (stored == 0) continue;
            const cell = nestCell(payload) orelse continue;
            const entry: Thaw = .{ .cell = cell, .step = r.step, .at = @intCast(i) };
            for (self.thaws.items) |*t| {
                if (t.cell != cell) continue;
                t.* = entry;
                break;
            } else try self.thaws.append(self.gpa, entry);
        }
        std.debug.assert(self.thaws.items.len <= self.jlog.len);
    }

    /// A stored result of `exec` or `wait` call `index` that took its cell's end means the
    /// cell does not thaw: its end reached the model before the crash.
    fn dropTakenThaw(self: *Engine, index: u16, text: []const u8) void {
        if (self.thaws.items.len == 0) return;
        std.debug.assert(index < self.reply.calls.items.len);
        std.debug.assert(self.thaws.items.len <= self.jlog.len);
        const call = self.reply.calls.items[index];
        const name = self.reply.toolName(call);
        const waited = std.mem.eql(u8, name, "wait");
        if (!waited and !std.mem.eql(u8, name, "exec")) return;
        if (leavesCellRunning(text)) return;
        const cell: ?u32 = if (waited)
            (self.waitedCell(call) catch return self.fail("out of memory for a cell", .{}))
        else
            null;
        for (self.thaws.items, 0..) |t, i| {
            if (if (cell) |id| t.cell != id else t.step != call.step) continue;
            _ = self.thaws.orderedRemove(i);
            return;
        }
    }

    /// Whether a stored `exec` or `wait` result after thaw `t`'s snapshot read its cell's output
    /// as the running status, so the output it held at the snapshot reached the model.
    fn outputRead(self: *const Engine, t: Thaw) bool {
        std.debug.assert(t.at < self.jlog.len);
        var buffer: [48]u8 = undefined;
        const status = std.fmt.bufPrint(
            &buffer,
            "Script running with cell ID {d}\\n",
            .{t.cell},
        ) catch unreachable;
        for (self.jlog[t.at + 1 ..], self.jpayloads[t.at + 1 ..]) |r, payload| {
            if (r.type != .result or (r.kind != .external and r.kind != .safe)) continue;
            if (payload.len == 0) continue;
            const first = statusText(payload[1..]) orelse continue;
            if (std.mem.startsWith(u8, first, status)) return true;
        }
        return false;
    }

    /// J10: thaws each cell the restarted turn cut off whose starting step began again, at the
    /// first step past the stored ones, so the cell runs on beside the turn.
    fn thawCells(self: *Engine) void {
        std.debug.assert(self.thaws.items.len > 0);
        std.debug.assert(self.thaws.items.len <= self.jlog.len);
        self.configureCells();
        // A cell thaws once the step that started it begins again. A later call of the batch
        // may have a stored result that took its cell's end, which it reads when it replays.
        var kept: usize = 0;
        for (self.thaws.items) |t| {
            if (t.step >= self.jstate.step) {
                self.thaws.items[kept] = t;
                kept += 1;
                continue;
            }
            var fields: reply_mod.Reader = .{ .bytes = self.jpayloads[t.at] };
            _ = fields.field() catch unreachable;
            const op = fields.field() catch unreachable;
            const snapshot = fields.field() catch unreachable;
            const output = if (fields.at == fields.bytes.len)
                ""
            else if (self.outputRead(t))
                ""
            else
                fields.field() catch unreachable;
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const nested = json.parse(Nested, arena.allocator(), op) catch
                return self.storeFailed("invalid nested call in the journal");
            const id = nested.id.value;
            const slash = std.mem.lastIndexOf(u8, id, "/code-") orelse
                return self.storeFailed("invalid nested call id in the journal");
            const cut = self.replayOf(t) catch return self.fail("out of memory for a cell", .{});
            defer self.gpa.free(cut.answers);
            if (snapshot.len == 0 and cut.start.len == 0) continue;
            const slot = (self.cell_loop.thaw(.{
                .id = t.cell,
                .call_id = id[0..slash],
                .snapshot = snapshot,
                .start = cut.start,
                .answers = cut.answers,
                .output = output,
            }) catch return self.fail("out of memory for a cell", .{})) orelse continue;
            self.cell_steps[slot] = t.step;
        }
        self.thaws.shrinkRetainingCapacity(kept);
        std.debug.assert(self.thaws.items.len == kept);
    }

    /// The replay of thaw `t`'s cell up to its intent (J10): the start its first intent carries,
    /// borrowed from the log, or empty, and the answers each of its intents carries, in order, as
    /// one JSON array, owned, or empty.
    fn replayOf(
        self: *Engine,
        t: Thaw,
    ) error{OutOfMemory}!struct { start: []const u8, answers: []u8 } {
        std.debug.assert(t.at < self.jlog.len);
        std.debug.assert(self.jlog.len == self.jpayloads.len);
        var start: []const u8 = "";
        var answers: std.ArrayList(u8) = .empty;
        errdefer answers.deinit(self.gpa);
        for (self.jlog[0 .. t.at + 1], self.jpayloads[0 .. t.at + 1]) |r, payload| {
            if (r.kind != .nested or r.type != .intent or r.step != t.step) continue;
            if (nestCell(payload) != t.cell) continue;
            if (start.len == 0) start = intentField(payload, .start) orelse "";
            const items = intentField(payload, .answers) orelse continue;
            if (items.len <= 2) continue;
            try answers.append(self.gpa, if (answers.items.len == 0) '[' else ',');
            try answers.appendSlice(self.gpa, items[1 .. items.len - 1]);
        }
        if (answers.items.len > 0) try answers.append(self.gpa, ']');
        return .{ .start = start, .answers = try answers.toOwnedSlice(self.gpa) };
    }

    /// Only the original step and cell can claim a receipt. Providers may reuse an exec id.
    fn storedNest(self: *const Engine, slot: u8, payload: []const u8) error{Diverged}!?u32 {
        if (self.jlog.len == 0) return null;
        // The loop writes each call's id first, including the ordinal within its cell.
        const end = std.mem.indexOf(u8, payload, ",\"name\":") orelse return null;
        const key = payload[0 .. end + 1];
        std.debug.assert(key.len > 0);
        std.debug.assert(self.jlog.len == self.jpayloads.len);
        for (self.jlog, self.jpayloads, 0..) |r, stored, i| {
            if (r.kind != .nested or r.type != .intent) continue;
            if (r.step != self.cell_steps[slot]) continue;
            if (nestCell(stored) != self.cell_loop.state.slots[slot].id) continue;
            var fields: reply_mod.Reader = .{ .bytes = stored };
            _ = fields.field() catch continue;
            const op = fields.field() catch continue;
            if (!std.mem.startsWith(u8, op, key)) continue;
            if (!std.mem.eql(u8, op, payload)) {
                // PreToolUse can change the input. Older intents carry no Zembed operation id.
                var arena: std.heap.ArenaAllocator = .init(self.gpa);
                defer arena.deinit();
                const a = arena.allocator();
                const saved = json.parse(Nested, a, op) catch return error.Diverged;
                const actual = json.parse(Nested, a, payload) catch return error.Diverged;
                const original = if (saved.original) |s| s.value else saved.input.bytes;
                if (!std.mem.eql(u8, withoutBase(original), withoutBase(actual.input.bytes))) {
                    return error.Diverged;
                }
                if (!std.mem.eql(u8, saved.name.value, actual.name.value)) return error.Diverged;
                if (saved.operation_id) |expected| {
                    const got = actual.operation_id orelse return error.Diverged;
                    if (!std.mem.eql(u8, expected.value, got.value)) return error.Diverged;
                }
            }
            return @intCast(i);
        }
        return null;
    }

    /// A delegated command's input without the `base` and `mount` the brain's sandbox appends
    /// (`src/sdk/sandbox.zig`). A cell that thaws from a later snapshot writes the files as they
    /// stand then, and the log answers the call, so only the sandbox's own input names it.
    fn withoutBase(input: []const u8) []const u8 {
        const at = std.mem.lastIndexOf(u8, input, ",\"base\":{") orelse return input;
        std.debug.assert(at > 0);
        std.debug.assert(std.mem.endsWith(u8, input, "}"));
        return input[0..at];
    }

    /// Answers thawed nested call `r` from the log: its stored result, or the crash text as a
    /// failure when a crash cut it off (J4).
    fn replayNest(self: *Engine, r: NestReplay) void {
        std.debug.assert(r.op != 0);
        std.debug.assert(r.at < self.jlog.len);
        const outcome = self.nestOutcome(r.at);
        const status: u32 = if (outcome) |p| p[0] else 1;
        const bytes = if (outcome) |p| p[1..] else crash_text;
        self.nest_logged = r.op;
        defer self.nest_logged = 0;
        _ = self.answerNested(r.op, status, bytes) catch
            return self.fail("out of memory for a cell", .{});
    }

    fn cancelOp(self: *Engine, op: u64) void {
        const header: OpHeader = .{
            .id = self.nextId(),
            .node = 0,
            .stream = op,
            .hand = 0,
            .kind = .cancel,
            .flags = 0,
            .len = 0,
            .limit = 0,
        };
        self.sink.op(self.sink.ctx, &header, &.{});
    }

    fn cancelTool(self: *Engine, index: u16) void {
        const call = &self.reply.calls.items[index];
        const header: OpHeader = .{
            .id = self.nextId(),
            .node = 0,
            .stream = call.op,
            .hand = 0,
            .kind = .cancel,
            .flags = 0,
            .len = 0,
            .limit = 0,
        };
        call.op = 0;
        self.sink.op(self.sink.ctx, &header, &.{});
    }

    /// Reads the body of a response with an error status. Its end, or a failed read, ends the
    /// attempt, classified on the status, the retry headers, and the body read so far.
    fn errorBody(self: *Engine, status: u32, bytes: []const u8) void {
        if (status == 0 and bytes.len > 0) {
            // Keep at most 4 KiB of an error body.
            const room = 4096 -| self.error_body.items.len;
            self.error_body.appendSlice(self.gpa, bytes[0..@min(room, bytes.len)]) catch {};
            return self.read();
        }
        const head = self.error_head[0..self.error_head_len];
        const body = self.error_body.items;
        // A summary request refused for its size goes again without its oldest segment and that
        // segment's results, as Codex CLI does while something is left
        // (`history.remove_first_item()` in `codex-rs/core/src/compact.rs` and
        // `context_manager/history.rs` at rust-v0.174.0). A provider's block falls back to the
        // local summary first (C16), since the provider refused the request a block summarizes.
        if (self.summarizing) |sum| if (contextOverflow(self.http_status, body)) {
            if (sum.server) return self.fallback();
            if (self.trimmedFrom()) |from| return self.trimSummary(from);
        };
        // A request refused for its size compacts and goes again, and a summary request that is
        // refused with one segment left fails as any refusal does.
        if (self.summarizing == null and contextOverflow(self.http_status, body)) {
            if (self.onResponses()) return self.overflow(
                .provider,
                "Responses HTTPS request was rejected with HTTP {d}: {s}",
                .{ self.http_status, body },
            );
            if (self.on(.generic)) return self.overflow(
                .provider,
                "Chat Completions HTTP {d}: {s}",
                .{ self.http_status, body },
            );
            if (self.on(.gemini)) return self.overflow(
                .provider,
                "Interactions HTTP {d}: {s}",
                .{ self.http_status, body },
            );
            return self.overflow(.provider, "Messages HTTP {d}: {s}", .{ self.http_status, body });
        }
        if (self.on(.generic)) return self.attemptFailed(.{ .chat_http = .{
            .status = self.http_status,
            .body = body,
            .retry_after_ms = headerValue(head, "retry-after-ms"),
            .retry_after = headerValue(head, "retry-after"),
        } }, "Chat Completions HTTP {d}: {s}", .{ self.http_status, body });
        if (self.on(.gemini)) return self.attemptFailed(.{ .interactions_http = .{
            .status = self.http_status,
            .body = body,
            .retry_after = headerValue(head, "retry-after"),
        } }, "Interactions HTTP {d}: {s}", .{ self.http_status, body });
        // The API refuses a server summary
        // as an invalid request, so `compact.md` asks for one, and from then on when it names
        // compaction.
        const invalid = std.mem.indexOf(u8, body, "invalid_request_error") != null;
        const refused = self.on(.claude) and self.http_status == 400 and invalid;
        if (self.summarizing) |sum| if (refused and sum.server) {
            if (std.mem.indexOf(u8, body, "compaction") != null) self.summary_refused = true;
            return self.fallback();
        };
        if (self.onResponses()) return self.attemptFailed(.{ .responses_http = .{
            .status = self.http_status,
            .body = body,
            .should_retry = headerValue(head, "x-should-retry"),
            .retry_after_ms = headerValue(head, "retry-after-ms"),
            .retry_after = headerValue(head, "retry-after"),
        } }, "Responses HTTPS request was rejected with HTTP {d}: {s}", .{
            self.http_status,
            body,
        });
        self.attemptFailed(.{ .http = .{
            .status = self.http_status,
            .body = body,
            .should_retry = headerValue(head, "x-should-retry"),
            .retry_after_ms = headerValue(head, "retry-after-ms"),
            .retry_after = headerValue(head, "retry-after"),
        } }, "Messages HTTP {d}: {s}", .{ self.http_status, body });
    }

    /// A transport failure: the `transport` text for Messages, and for Responses Codex CLI's
    /// `HttpRequest` text.
    fn transportFailed(self: *Engine, cause: retry.Cause, bytes: []const u8) void {
        std.debug.assert(cause == .transport or cause == .offline);
        if (self.onResponses()) return self.attemptFailed(
            cause,
            "Responses HTTPS request failed: {s}",
            .{bytes},
        );
        if (self.on(.generic)) return self.attemptFailed(
            cause,
            "Chat Completions transport: {s}",
            .{bytes},
        );
        if (self.on(.gemini)) return self.attemptFailed(
            cause,
            "Interactions transport: {s}",
            .{bytes},
        );
        self.attemptFailed(cause, "Messages transport: {s}", .{bytes});
    }

    /// An Interactions `error` event, or an interaction that ended as failed or cancelled.
    fn interactionFailed(self: *Engine, code: []const u8, message: []const u8) void {
        std.debug.assert(self.on(.gemini));
        self.attemptFailed(
            .{ .interactions_error = code },
            "Interactions stream error {s}: {s}",
            .{ code, message },
        );
    }

    /// One attempt of the model call failed. `core.retry` decides whether the engine waits and
    /// sends the same request again or the call fails. The text names `cause`, and a
    /// text longer than `attempt_error` is cut.
    fn attemptFailed(
        self: *Engine,
        cause: retry.Cause,
        comptime format: []const u8,
        args: anytype,
    ) void {
        const twice = ", twice in a row";
        var w: std.Io.Writer = .fixed(self.attempt_error[0 .. self.attempt_error.len - twice.len]);
        w.print(format, args) catch {};
        var len = w.end;
        switch (retry.step(&self.attempt, .{ .failed = classify(cause) })) {
            .wait => |wait| {
                // R6: the host sees the retrying event before the wait starts.
                self.emit(.{ .model_attempt_retrying = .{
                    .model_call_index = self.call_index,
                    .error_class = errorClass(cause, self.onResponses()),
                    .attempt = wait.attempt,
                    .next_attempt = wait.next_attempt,
                    .max_attempts = wait.max_attempts,
                    .delay_ns = wait.delay_ms * std.time.ns_per_ms,
                    .server_requested_delay = wait.server_requested_delay,
                    .throttled = wait.throttled,
                    .message = self.attempt_error[0..len],
                } });
                self.backoff(wait.delay_ms);
            },
            .end => |end| {
                std.debug.assert(end.phase == .failed);
                // C16: a block the provider failed to write falls back to the local summary.
                const asked = self.cstate.asking == .provider;
                if (self.summarizing != null and asked) return self.fallback();
                // A second stall adds this to the transport error's detail,
                // which ends the text.
                if (end.reason == .stalled_twice) {
                    @memcpy(self.attempt_error[len..][0..twice.len], twice);
                    len += twice.len;
                }
                self.failWith(self.attempt_error[0..len]);
            },
            .none, .send => unreachable,
        }
    }

    /// The provider refused the model call for its size, or it passed `request_bytes`, which counts
    /// as the provider's refusal. The compaction core compacts the turn and
    /// the call goes again, or a second refusal in the turn fails it with the refusal's text (C9).
    /// With `journal` set the model step's result is `2`, which a resume replays as this refusal.
    fn overflow(
        self: *Engine,
        from: enum { provider, journal },
        comptime format: []const u8,
        args: anytype,
    ) void {
        std.debug.assert(self.summarizing == null);
        self.closeStream();
        if (self.journal_on and from == .provider) {
            self.beginStore() catch return self.fail("out of memory for a journal record", .{});
            self.store_buf.append(self.gpa, 2) catch return self.fail(
                "out of memory for a journal record",
                .{},
            );
            self.storeResult(self.jstate.batch);
        }
        switch (self.cstep(.overflow)) {
            .compact => |start| {
                self.held_len = 0;
                self.startSummary(start);
            },
            .fail => self.fail(format, args),
            else => unreachable,
        }
    }

    /// Releases the failed attempt's stream and asks the host to wait `delay_ms` before the next.
    fn backoff(self: *Engine, delay_ms: u64) void {
        std.debug.assert(self.attempt.phase == .waiting);
        self.closeStream();
        self.phase = .retrying;
        self.waiting = self.nextId();
        var digits: [20]u8 = undefined;
        const payload = std.fmt.bufPrint(&digits, "{d}", .{delay_ms}) catch unreachable;
        const header: OpHeader = .{
            .id = self.waiting,
            .node = 0,
            .stream = 0,
            .hand = 0,
            .kind = .wait,
            .flags = 0,
            .len = @intCast(payload.len),
            .limit = 0,
        };
        self.sink.op(self.sink.ctx, &header, payload);
    }

    fn finish(self: *Engine) void {
        self.endRun(
            .{
                .run_completed = .{
                    .status = .completed,
                    .model = self.model,
                    .input_tokens = self.usage.input_tokens,
                    .output_tokens = self.usage.output_tokens,
                    .cost = if (self.price == null) null else self.cost,
                    .output = self.output.items,
                },
            },
            .completed,
        );
    }

    /// Whether `name` is the `StructuredOutput` tool of a claude session with a schema.
    fn outputTool(self: *const Engine, name: []const u8) bool {
        return self.on(
            .claude,
        ) and self.output_schema.len > 0 and std.mem.eql(u8, name, "StructuredOutput");
    }

    /// The first `StructuredOutput` call of the batch the engine has yet to answer.
    fn localCall(self: *const Engine) ?u16 {
        for (self.reply.calls.items, 0..) |call, i| if (call.local) return @intCast(i);
        return null;
    }

    /// Whether a plain session with agent tools never offered the tool `call` names. The host would
    /// run a `Bash` call the model made up, or a call to a plugin's tool.
    fn unoffered(self: *const Engine, call: reply_mod.Call) bool {
        if (!self.agents or !self.on(.plain)) return false;
        return self.toolInfo(self.reply.toolName(call)) == null;
    }

    /// The result of a call to a tool the session never offered.
    fn unofferedText(self: *Engine, index: u16) error{OutOfMemory}![]u8 {
        const name = self.reply.toolName(self.reply.calls.items[index]);
        std.debug.assert(self.unoffered(self.reply.calls.items[index]));
        return self.gpa.print("No tool named {s} is available.", .{name});
    }

    /// Answers a call that no host gets: malformed arguments, a tool the session never offered, or
    /// a `StructuredOutput` call.
    fn answerLocal(self: *Engine, index: u16) void {
        std.debug.assert(self.phase == .tools);
        std.debug.assert(self.reply.calls.items[index].local);
        const call = &self.reply.calls.items[index];
        if (!call.malformed and self.unoffered(call.*)) {
            const text = self.unofferedText(index) catch
                return self.fail("out of memory for a tool result", .{});
            defer self.gpa.free(text);
            call.local = false;
            return self.onToolAnswer(index, 1, text);
        }
        if (comptime serves(.claude)) if (!call.malformed) return self.answerOutput(index);
        std.debug.assert(call.malformed);
        call.local = false;
        call.op = 0;
        self.onToolAnswer(index, 1, "The tool call was not valid JSON.");
    }

    /// Answers a `StructuredOutput` call as a tool would.
    fn answerOutput(self: *Engine, index: u16) void {
        const call = &self.reply.calls.items[index];
        std.debug.assert(call.local);
        std.debug.assert(call.op != 0);
        call.local = false;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const answer = self.checkOutput(arena.allocator(), index) catch
            return self.fail("out of memory for the structured output", .{});
        self.onToolAnswer(index, if (answer.ok) 0 else 1, answer.shown);
    }

    /// Answers a `StructuredOutput` call that a crash cut off. The answer follows from the call's
    /// input and the schema, so the resumed turn takes it as if the process had stored it.
    fn answerCutOutput(self: *Engine, index: u16) void {
        std.debug.assert(self.journal_on);
        std.debug.assert(!self.reply.calls.items[index].local);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const answer = self.checkOutput(arena.allocator(), index) catch
            return self.fail("out of memory for the structured output", .{});
        self.takeResult(index, answer.ok, answer.shown, .{});
    }

    /// Checks a `StructuredOutput` call's input against the schema: a valid input is the turn's
    /// output (L7), and an invalid one gets Claude Code's error text, so the model may call again.
    fn checkOutput(
        self: *Engine,
        arena: std.mem.Allocator,
        index: u16,
    ) error{OutOfMemory}!Stored {
        var errors: std.ArrayList(u8) = .empty;
        const input = self.reply.text(self.reply.calls.items[index].input);
        if (try self.validOutput(arena, if (input.len == 0) "{}" else input, &errors)) {
            try self.tookOutput(index);
            return .{ .ok = true, .shown = claude.structured_output.accepted };
        }
        const parts = [_][]const u8{ claude.structured_output.mismatch, errors.items };
        return .{ .ok = false, .shown = try std.mem.concat(arena, u8, &parts) };
    }

    /// Whether `input` meets the output schema. Writes what it breaks to `errors`.
    fn validOutput(
        self: *const Engine,
        arena: std.mem.Allocator,
        input: []const u8,
        errors: *std.ArrayList(u8),
    ) error{OutOfMemory}!bool {
        std.debug.assert(input.len > 0);
        std.debug.assert(self.output_schema.len > 0);
        const broken = if (json_schema.validate(
            arena,
            self.output_schema,
            input,
            errors,
        )) |valid| return valid else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The schema passed `schema.check` when it was set.
            error.InvalidSchema => unreachable,
            error.InvalidValue => "root: must be object",
            error.TooComplex => "root: the schema is too complex to check",
        };
        try errors.appendSlice(arena, broken);
        return false;
    }

    /// The call's input becomes the turn's output, and the turn learns it has one (L7).
    fn tookOutput(self: *Engine, index: u16) error{OutOfMemory}!void {
        const input = self.reply.text(self.reply.calls.items[index].input);
        self.output.clearRetainingCapacity();
        try self.output.appendSlice(self.gpa, if (input.len == 0) "{}" else input);
        _ = self.tstep(.output);
        std.debug.assert(self.state.output);
    }

    /// Takes the reply's text as the output when it is one JSON value, and clears it otherwise.
    fn textOutput(self: *Engine) error{OutOfMemory}!void {
        self.output.clearRetainingCapacity();
        var escaped: std.ArrayList(u8) = .empty;
        defer escaped.deinit(self.gpa);
        try escaped.append(self.gpa, '"');
        for (self.reply.texts.items) |range| try escaped.appendSlice(
            self.gpa,
            self.reply.text(range),
        );
        try escaped.append(self.gpa, '"');
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        // The reply holds its text escaped, as a JSON string's body. `json.String` reads it
        // without std.json's f128 number parser, which a `[]const u8` parse links.
        const text = (std.json.parseFromSliceLeaky(
            json.String,
            arena.allocator(),
            escaped.items,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        }).value;
        const value = std.mem.trim(u8, text, " \n\r\t");
        if (value.len == 0 or !(std.json.validate(arena.allocator(), value) catch false)) return;
        try self.output.appendSlice(self.gpa, value);
    }

    /// Appends a user text message to history, for the next call to carry.
    fn appendText(self: *Engine, text: []const u8) error{ OutOfMemory, Full }!void {
        self.segment.clearRetainingCapacity();
        const capacity = text.len * 6 + 64;
        try self.segment.ensureTotalCapacity(self.gpa, capacity);
        var out: json.Out = .init(self.segment.allocatedSlice());
        try messages.writeTextMessage(&out, .user, text);
        try self.appendSegment(out.written());
        self.appended(1, estimateTokens(out.written()));
    }

    fn fail(self: *Engine, comptime format: []const u8, args: anytype) void {
        // A run that ended keeps the message its end reports.
        if (self.phase == .closing) return;
        self.failWith(std.fmt.bufPrint(&self.failure_buffer, format, args) catch format);
    }

    fn failWith(self: *Engine, message: []const u8) void {
        if (self.phase == .closing) return;
        // T5: a run that fails during a batch, as on results past their limit, ends the batch as a
        // cancel does. Each call gets its result, so history stays a sequence that a provider takes.
        if (self.phase == .tools and !self.tool_reply.finished) {
            _ = self.tstep(.cancel);
            self.carryOut(tools.step(&self.tool_reply, .cancel));
            // Without memory for the results, the run failed there and is over.
            if (self.phase != .tools) return;
        }
        // A run that fails before its turn starts, such as on a refused store, has no turn to end.
        if (self.state.phase != .queued and !self.state.terminal()) _ = self.tstep(.model_failed);
        self.endRun(
            .{ .run_failed = .{ .status = .failed, .model = self.model, .message = message } },
            .failed,
        );
    }

    /// L4: the turn planned a model call past `Limits.model_calls`, so it fails with that code.
    fn capped(self: *Engine) void {
        std.debug.assert(self.state.phase == .failed);
        std.debug.assert(self.state.reason == .model_calls);
        if (self.phase == .closing) return;
        const message = std.fmt.bufPrint(
            &self.failure_buffer,
            capped_format,
            .{self.limits.model_calls},
        ) catch unreachable;
        self.endRun(.{ .run_failed = .{
            .status = .failed,
            .model = self.model,
            .message = message,
            .code = "model_calls",
        } }, .failed);
    }

    fn cancel(self: *Engine) void {
        // The run already ended and waits for its finished record.
        if (self.phase == .closing) return;
        // J12: the cancelling record is the cancel's commit point, made before anything else
        // the cancel stores, so a restart that finds it ends the turn cancelled. A turn with no
        // record yet has nothing a restart would resume.
        const journaled = self.journal_on and self.broken == null and self.phase != .queued;
        if (journaled and self.jstate.phase == .running and self.jstate.made > 0) {
            self.storeCancel();
            if (self.stopped) return;
            // A log that goes on with the cancel alone leaves no step to replay, so the turn ends.
            if (self.phase != .selecting and self.logGoesOn(.step)) return self.cancelReplay();
        }
        // A run cancelled before its prompt joined history leaves nothing to go back to, and a
        // manual compaction is no turn. Until `begin`, `state` is still the last turn's.
        const prompted = !self.manual and self.phase != .queued and self.state.phase != .queued;
        _ = self.tstep(.cancel);
        // R5: no attempt of the model call starts after cancel.
        _ = retry.step(&self.attempt, .cancel);
        // Unfinished tool calls get the interrupted result, so history stays a valid
        // sequence of tool_use and tool_result.
        if (self.phase == .tools and !self.tool_reply.finished) self.carryOut(tools.step(&self.tool_reply, .cancel));
        // The host stops waiting for background work or a retry's timer, and `release` drops
        // its late answer.
        if (self.phase == .holding or self.phase == .retrying or self.phase == .hooking or
            self.phase == .selecting)
        {
            const header: OpHeader = .{
                .id = self.nextId(),
                .node = 0,
                .stream = self.waiting,
                .hand = 0,
                .kind = .cancel,
                .flags = 0,
                .len = 0,
                .limit = 0,
            };
            self.sink.op(self.sink.ctx, &header, &.{});
        }
        if (self.crashed_out) return self.endCrashed();
        if (prompted) self.interrupted = self.cancel_note;
        self.endRun(
            .{
                .run_failed = .{
                    .status = .cancelled,
                    .model = self.model,
                    .message = "cancelled",
                },
            },
            .cancelled,
        );
    }

    /// Whether the prompt after the turn in `records` says that it was cancelled, if it was. The
    /// `input` of a cancelling record is 1 for a cancel without the note. It was 0 before.
    fn noted(records: []const journal.Record) bool {
        for (records) |record| if (record.type == .cancelling) return record.input == 0;
        return true;
    }

    /// Makes the cancelling record of the running turn, unless the turn has one.
    fn storeCancel(self: *Engine) void {
        std.debug.assert(self.jstate.phase == .running);
        std.debug.assert(self.jstate.made > 0);
        switch (journal.step(&self.jstate, .cancel)) {
            .append => |made| {
                var r = made;
                // J12: a restart reads the decision here, and no fold reads this record's input.
                r.input = @intFromBool(!self.cancel_note);
                self.beginStore() catch
                    return self.storeFailed("out of memory for a journal record");
                self.writeCancelled() catch
                    return self.storeFailed("out of memory for a journal record");
                self.sendStore(r);
                self.cancel_mark = self.jstate.made;
            },
            .none => {},
            else => unreachable,
        }
    }

    /// Ends the run that stopped its process `max_crashes` times in a row.
    fn endCrashed(self: *Engine) void {
        std.debug.assert(self.crashed_out);
        self.endRun(.{ .run_failed = .{
            .status = .failed,
            .model = self.model,
            .message = crashed_text,
            .code = "crashes",
        } }, .failed);
    }

    /// Writes the denials of the last batch that no intent holds into the cancelling record, since a
    /// restart from it asks no one again. A round that brought the structured output has no model
    /// call after it, so its denials are also due while the turn holds or its Stop hooks answer.
    fn writeCancelled(self: *Engine) error{OutOfMemory}!void {
        const n: u32 = @intCast(self.reply.calls.items.len);
        const due = self.phase == .tools or self.phase == .holding or self.phase == .hooking;
        if (!due or !self.unstoredDenial(n)) return;
        try self.store_buf.append(self.gpa, 0);
        try self.writeDenials(n);
    }

    /// J12: a cancel during a replay. The cancelling record is made, so the turn takes the outcomes
    /// its log holds without waiting for a hook, and ends cancelled at its first step without one.
    /// A call the log holds no verdict for gets none, so the host stops asking at once.
    fn cancelReplay(self: *Engine) void {
        std.debug.assert(self.jstate.cancelling);
        for (self.calls[0..self.reply.calls.items.len], 0..) |call, i| {
            if (call.phase != .permitting or self.reply.calls.items[i].op == 0) continue;
            self.call_hooks[i].asking = .none;
            self.cancelTool(@intCast(i));
        }
        for (0..self.reply.calls.items.len) |i| {
            if (self.phase != .tools) return;
            if (self.call_hooks[i].asking != .post) continue;
            const index: u16 = @intCast(i);
            self.call_hooks[i].asking = .none;
            self.cancelTool(index);
            self.onPostOutcome(index, .{});
        }
    }

    /// Reports the run's end. With `journal` set, the step that acts gets the outcome the run
    /// has, the turn gets its finished record, and the end goes out once both are stored (J7).
    fn endRun(self: *Engine, payload: events.Payload, outcome: queue.Outcome) void {
        // A failed attach cannot close a cut turn whose steps have not replayed. Leave its
        // journal intact for a host with that hand and refuse later turns on this engine.
        if (self.phase == .selecting and self.jlog.len != 0)
            self.broken = "the interrupted turn needs its original hand";
        self.leaveLog();
        if (comptime serves(.codex) or serves(.claude)) self.endCells();
        self.endCompaction(payload);
        const journaled = self.journal_on and self.broken == null;
        // A run cancelled before the `poll` that begins it has no turn in the journal yet.
        const unrecorded = journaled and
            (self.jstate.phase != .running or self.phase == .queued);
        // J16: a request that waited has a queued record. A run that ends before its turn stores
        // a record, cancelled or blocked by a hook, stores the request's end before reporting
        // it, since a turn with no intent names no request.
        const waited = journaled and !self.manual and self.inbox.turn != .idle and
            self.requests.items[self.inbox.running].announced and
            (unrecorded or self.jstate.made == 0);
        if (!journaled or (unrecorded and !waited)) {
            if (!self.manual) self.emit(payload);
            return self.release(outcome, false);
        }
        if (waited) self.storeRunEnd(payload, unrecorded);
        if (self.broken != null) return;
        self.ending = .{ .payload = payload, .outcome = outcome };
        // The run's operations are over, and their late answers are dropped.
        self.closeStream();
        self.waiting = 0;
        self.asked_len = 0;
        for (self.reply.calls.items) |*call| call.op = 0;
        self.deferred = null;
        self.clearNotices();
        self.phase = .closing;
        // With no turn in the journal, the end record alone carries the run's end.
        if (waited and unrecorded) return;
        // J12: a cancel's outcomes wait for its cancelling record.
        if (self.cancel_mark) |m| {
            if (self.jstate.stored < m) return;
            self.cancel_mark = null;
        }
        self.abandonActing();
    }

    /// The run ends while the resumed log holds steps it has not begun. A turn that failed in its
    /// last tool batch gives the batch's other steps their outcomes, and its finished record
    /// follows them (J7). A failure before a later model call has no history for that call, so the
    /// log stays as it is, for a process that can replay it, and this engine takes no more turns.
    fn leaveLog(self: *Engine) void {
        if (!self.journaling() or journal.replayed(&self.jstate)) return;
        if (self.laterCall()) {
            self.broken = "the interrupted turn ended before its stored steps replayed. Open the " ++
                "session again to go on";
            return;
        }
        const plan = journal.step(&self.jstate, .skip);
        std.debug.assert(plan == .none);
    }

    /// Stores the end record of the running request, which waited and ends before its turn
    /// stores a record, as a dequeued request's. A restart then knows it ended and runs it no
    /// more, and why when it failed. With `run` set, the run's end goes out once the record is
    /// stored. Otherwise the turn's finished record, stored after it, carries the end.
    fn storeRunEnd(self: *Engine, payload: events.Payload, run: bool) void {
        const request = &self.requests.items[self.inbox.running];
        std.debug.assert(request.state == .started);
        std.debug.assert(request.announced);
        self.beginStore() catch return self.storeFailed("out of memory for a journal record");
        self.request_stores.ensureUnusedCapacity(
            self.gpa,
            1,
        ) catch return self.storeFailed("out of memory for a journal record");
        self.writeKey(.{ .id = request.id, .hand = request.hand }) catch
            return self.storeFailed("out of memory for a journal record");
        self.writeBytes(
            request.text,
        ) catch return self.storeFailed("out of memory for a journal record");
        const failure = if (payload == .run_failed and payload.run_failed.status == .failed)
            payload.run_failed.message
        else
            "";
        // Files follow the text only when the prompt has some, so a record without them reads
        // as before. A failed request's record always has them, since its reason follows.
        if (request.files.len > 0 or failure.len > 0) self.writeBytes(request.files) catch
            return self.storeFailed("out of memory for a journal record");
        if (failure.len > 0) self.writeBytes(failure) catch
            return self.storeFailed("out of memory for a journal record");
        self.store_buf.items[12] = request_record;
        self.store_buf.items[13] = if (failure.len > 0) 3 else 1;
        const id = self.nextId();
        self.request_stores.appendAssumeCapacity(.{ .id = id, .ends = null, .run = run });
        self.sendStoreBuf(id, self.store_buf.items);
    }

    /// Gives every step that acts the outcome the run has, then appends the finished record once
    /// every step has one.
    fn abandonActing(self: *Engine) void {
        // J3: a step's outcome follows its intent, so a step whose intent is not stored yet gets
        // its outcome from `onStored`. So does a model call of a resumed turn that waits for the
        // records this process made before it.
        const s = &self.jstate;
        for (0..s.step - s.batch) |i| {
            if (s.slots[i].phase != .act or s.stored < s.slots[i].barrier) continue;
            self.abandon(s.batch + @as(u32, @intCast(i)));
            if (self.phase != .closing) return;
        }
        if (journal.mayFinish(s)) self.closeJournal();
    }

    /// The outcome of step `k`, which acts, when the run ended: no reply, or the interrupted text.
    fn abandon(self: *Engine, k: u32) void {
        self.beginStore() catch return self.storeFailed("out of memory for a journal record");
        switch (self.jstate.slots[k - self.jstate.batch].kind) {
            .model, .compact => self.store_buf.append(
                self.gpa,
                0,
            ) catch return self.storeFailed("out of memory for a journal record"),
            .external, .safe => self.writeToolResult(
                false,
                interrupted_text,
            ) catch return self.storeFailed("out of memory for a journal record"),
            // A nest slot is no step's.
            .nested => unreachable,
        }
        self.storeResult(k);
    }

    /// Appends the finished record, with the history segments added since the last record.
    fn closeJournal(self: *Engine) void {
        self.beginStore() catch return self.storeFailed("out of memory for a journal record");
        self.writeSegments(
            self.history.items[self.mark..],
        ) catch return self.storeFailed("out of memory for a journal record");
        const plan = journal.step(&self.jstate, .finish);
        var record = plan.append;
        // J15: replies do not show every failure, and no fold reads this record's input.
        record.input = @backingInt(StoredEnd.Failure.of(self.ending.?.payload));
        self.sendStore(record);
        self.mark = @intCast(self.history.items.len);
    }

    /// Ends the run. The open stream is closed and the engine is idle at once: a late answer
    /// to the run's last operation is dropped by `complete`. Then the next queued request
    /// starts, which begins on the next `poll`.
    fn release(self: *Engine, outcome: queue.Outcome, finished: bool) void {
        self.closeStream();
        self.waiting = 0;
        self.asked_len = 0;
        for (self.reply.calls.items) |*call| call.op = 0;
        // A notice belongs to the run that queued it, so one left by a failed or cancelled run
        // never reaches the next.
        self.clearNotices();
        self.deferred = null;
        // A resumed turn's stored log is done with.
        self.freeLog();
        self.cancel_mark = null;
        self.crashed_out = false;
        self.phase = .idle;
        // The run sends nothing more, and the next call writes its request again. The hint keeps
        // the longest request, at most `limits.request_bytes`, a u32. The capacity would compound:
        // `ensureTotalCapacity` adds half again to the hint on each turn.
        self.request_hint = @intCast(@max(self.request_hint, self.request.items.len));
        self.request.clearAndFree(self.gpa);
        // A manual compaction ran outside the queue, which then starts what waited behind it.
        if (self.manual) {
            self.manual = false;
            const forgot = self.retire();
            if (finished or forgot) self.checkpoint(forgot);
            return self.startNext();
        }
        // Q5, Q8: unread steers end with the turn, and the next request may start.
        if (outcome == .cancelled) self.requests.items[self.inbox.running].state = .dequeued;
        _ = queue.step(&self.inbox, .{ .end = outcome });
        const forgot = self.retire();
        // J1: the checkpoint goes out before the next request starts, so it holds no turn.
        if (finished or forgot) self.checkpoint(forgot);
        // A yield asked during the run starts nothing after it.
        if (self.yield_asked) return self.stopIfDone();
        self.startNext();
    }

    /// Frees the prompts of requests that ended, and forgets the oldest of them once more than
    /// twice `request_window` lie before every request that waits or runs (Q9).
    fn retire(self: *Engine) bool {
        self.forgetEnd();
        self.prompt = &.{};
        self.prompt_files = &.{};
        for (self.requests.items) |*request| if (request.state != .queued and request.text.len > 0) {
            self.gpa.free(request.text);
            request.text = &.{};
            self.gpa.free(request.files);
            request.files = &.{};
            self.gpa.free(request.meta);
            request.meta = &.{};
            self.gpa.free(request.context);
            request.context = &.{};
        };
        // The table holds fewer than `2 * request_window` requests past the oldest one in use,
        // and ids are `queue.Id`s, so its length fits a `u32`.
        var oldest: u32 = @intCast(self.requests.items.len);
        for (self.inbox.queue[0..self.inbox.queued]) |id| oldest = @min(oldest, id);
        for (self.inbox.steers[0..self.inbox.pending]) |id| oldest = @min(oldest, id);
        if (self.inbox.turn != .idle) oldest = @min(oldest, self.inbox.running);
        for (self.request_stores.items) |pending| if (pending.ends) |known| {
            oldest = @min(oldest, known);
        };
        if (oldest < 2 * request_window) return false;
        const k: queue.Id = @intCast(oldest - request_window);
        for (self.requests.items[0..k]) |request| {
            std.debug.assert(request.state != .queued);
            self.gpa.free(request.id);
            self.gpa.free(request.hand);
            self.gpa.free(request.failure);
        }
        const rest = self.requests.items.len - k;
        @memmove(self.requests.items[0..rest], self.requests.items[k..]);
        self.requests.shrinkRetainingCapacity(rest);
        for (self.inbox.queue[0..self.inbox.queued]) |*id| id.* -= k;
        for (self.inbox.steers[0..self.inbox.pending]) |*id| id.* -= k;
        if (self.inbox.running >= k) self.inbox.running -= k;
        for (self.request_stores.items) |*pending| if (pending.ends) |*known| {
            known.* -= k;
        };
        var kept: u32 = 0;
        for (self.edits.items) |edit| if (edit.request < k) self.gpa.free(edit.id) else {
            self.edits.items[kept] = .{ .request = edit.request - k, .id = edit.id, .digest = edit.digest };
            kept += 1;
        };
        self.edits.shrinkRetainingCapacity(kept);
        // The ended run's id may be gone, and the next start sets it again.
        self.request_id = &.{};
        return true;
    }

    /// J1: stores a checkpoint, the session as every earlier record left it, once the records
    /// since the last one outweigh it. A host may then drop the records before it, and a resume
    /// reads only the checkpoint and what follows it. Called between turns, when the journal
    /// holds no open turn. With `forgot` set, the request window just forgot ids, and the
    /// checkpoint goes out whatever its size, so no stored checkpoint holds an id a later
    /// request may take again.
    fn checkpoint(self: *Engine, forgot: bool) void {
        if (!self.journal_on or self.broken != null) return;
        var size: u64 = 64 + self.block_model.len;
        for (self.history.items) |segment| size += 4 + segment.len;
        for (self.cell_loop.stored.items) |entry| {
            size += 12 + entry.hand.len + entry.key.len + entry.value.len;
        }
        for (self.requests.items) |request| {
            size += 22 + request.id.len + request.text.len + request.files.len;
            if (request.meta.len != 0) size += 24 + request.meta.len;
            if (request.hand.len != 0) size += 8 + request.hand.len;
            if (request.state == .queued and self.resource_id.len > 0)
                size += 16 + self.resource_id.len;
        }
        if (!forgot and self.jbytes < @max(size, checkpoint_min_bytes)) return;
        self.writeCheckpoint(size) catch
            return self.storeFailed("out of memory for a journal record");
        self.jbytes = 0;
    }

    fn writeCheckpoint(self: *Engine, size: u64) error{OutOfMemory}!void {
        try self.beginStore();
        try self.request_stores.ensureUnusedCapacity(self.gpa, 1);
        try self.checkpoints.ensureUnusedCapacity(self.gpa, 1);
        // `size` bounds the record, so it is written without growing and copying history.
        const capacity = std.math.cast(usize, 16 + size) orelse return error.OutOfMemory;
        try self.store_buf.ensureTotalCapacity(self.gpa, capacity);
        var head: [31]u8 = undefined;
        std.mem.writeInt(u64, head[0..8], self.dropped, .little);
        std.mem.writeInt(u32, head[8..12], self.prompts, .little);
        head[12] = @intFromBool(self.compacted);
        head[13] = @intFromBool(self.cstate.summary);
        std.mem.writeInt(u64, head[14..22], self.cstate.estimate, .little);
        std.mem.writeInt(u32, head[22..26], @intCast(self.requests.items.len), .little);
        std.mem.writeInt(u32, head[26..30], @intCast(self.history.items.len), .little);
        head[30] = @backingInt(self.harness);
        try self.writeBytes(&head);
        try self.writeBytes(self.block_model);
        // Use the oldest format that can represent all of the session's state.
        const values = self.cell_loop.stored.items;
        const files = self.interrupted or values.len != 0 or for (self.requests.items) |request| {
            if (request.files.len > 0) break true;
        } else false;
        for (self.requests.items) |request| {
            var fixed: [10]u8 = undefined;
            fixed[0] = @backingInt(request.state);
            fixed[1] = @intFromBool(request.announced);
            std.mem.writeInt(u64, fixed[2..10], request.digest, .little);
            try self.writeBytes(&fixed);
            try self.writeKey(.{
                .id = request.id,
                .hand = request.hand,
                .scope = if (request.state == .queued) self.resource_id else "",
                .meta = if (request.state == .queued) request.meta else "",
            });
            try self.writeBytes(request.text);
            if (files) try self.writeBytes(request.files);
        }
        try self.writeSegments(self.history.items);
        try self.writeValues(values);
        self.store_buf.items[12] = checkpoint_record;
        self.store_buf.items[13] = if (self.interrupted)
            checkpoint_version
        else if (values.len != 0) 4 else if (files) 3 else 2;
        const id = self.nextId();
        self.request_stores.appendAssumeCapacity(.{ .id = id, .ends = null });
        // The host borrows the record, which holds all of history, until its store answers.
        // Later records are a reply or a result at most and start a fresh buffer.
        self.checkpoints.appendAssumeCapacity(.{ .id = id, .bytes = self.store_buf });
        self.store_buf = .empty;
        self.sendStoreBuf(id, self.checkpoints.items[self.checkpoints.items.len - 1].bytes.items);
        // The checkpoint holds requests in send order. A queue a move reordered goes again after
        // it, so a restart reads the moved order (J16).
        const queued = self.inbox.queue[0..self.inbox.queued];
        if (!std.sort.isSorted(queue.Id, queued, {}, std.sort.asc(queue.Id))) self.storeQueue();
    }

    /// The host answered the oldest `store` operation.
    fn onStored(self: *Engine, status: u32, bytes: []const u8) void {
        const id = self.stores.orderedRemove(0);
        if (self.checkpoints.items.len > 0 and self.checkpoints.items[0].id == id) {
            var done = self.checkpoints.orderedRemove(0);
            done.bytes.deinit(self.gpa);
        }
        if (status != 0) return self.storeFailed(bytes);
        if (self.request_stores.items.len > 0 and self.request_stores.items[0].id == id) {
            const done = self.request_stores.orderedRemove(0);
            // J7: a request that ended outside a turn reports its end once its record is
            // durable, so a resumed session that queues it again never ends it twice.
            if (done.ends) |known| self.reportEnd(known);
            if (done.run) {
                const ending = self.ending.?;
                self.ending = null;
                self.emit(ending.payload);
                return self.release(ending.outcome, false);
            }
            return self.stopIfDone();
        }
        // A turn that ended without its finished record, and left its log to another process, took
        // its journal state with it. Its cancelling record may still have been on its way.
        if (self.broken != null) return;
        const plan = journal.step(&self.jstate, .stored);
        if (comptime serves(.codex) or serves(.claude)) {
            if (self.receipts.items.len != 0 and self.receipts.items[0].store == id) {
                const r = self.receipts.orderedRemove(0);
                defer self.gpa.free(r.result);
                if (self.phase != .closing) {
                    _ = self.answerNested(r.op, r.result[0], r.result[1..]) catch
                        return self.storeFailed("out of memory for a nested result");
                }
            }
        }
        if (self.phase != .closing) {
            self.carryJournal(plan);
            // One acknowledgement can let a model call sent again and a thawed cell's nested
            // call act together, so each goes out (J10).
            var more = plan;
            while (more != .none and !self.stopped and self.phase != .closing) {
                more = journal.step(&self.jstate, .pump);
                self.carryJournal(more);
            }
            return;
        }
        if (self.cancel_mark) |m| {
            if (self.jstate.stored < m) return;
            // J12: the cancelling record is stored, so the cancel holds, and its outcomes follow.
            self.cancel_mark = null;
            return self.abandonActing();
        }
        switch (plan) {
            .none => self.abandonActing(),
            // A step's intent is stored: its outcome, then, once every step of the batch has one,
            // the finished record.
            .run => |k| {
                self.abandon(k);
                if (self.phase == .closing and journal.mayFinish(&self.jstate)) self.closeJournal();
            },
            .end => self.ended(),
            else => unreachable,
        }
    }

    /// Carries out a journal plan outside the run's end.
    fn carryJournal(self: *Engine, plan: journal.Plan) void {
        // J10: cut-off cells thaw at the first step past the stored ones, so a stored result
        // that took a cell's end is read first.
        if (comptime serves(.codex) or serves(.claude)) if (self.thaws.items.len > 0) {
            switch (plan) {
                .none, .replay => {},
                else => self.thawCells(),
            }
        };
        switch (plan) {
            .none => {},
            // Only a begin appends here: the intent, which a model call's history rides with. The
            // step has begun, so an intent that cannot be staged stops the engine as a failed
            // store does: a run that ended now would wait for that intent forever.
            .append => |r| {
                std.debug.assert(r.type == .intent);
                self.beginStore() catch return self.storeFailed(
                    "out of memory for a journal record",
                );
                if (r.kind.call()) {
                    // The first step also carries the request, which a resume starts again.
                    if (r.step == 0) {
                        const running = if (self.manual)
                            null
                        else
                            &self.requests.items[self.inbox.running];
                        self.writeKey(.{
                            .id = self.request_id,
                            .hand = if (running) |q| q.hand else "",
                            .scope = if (running == null) "" else self.cell_scope.items,
                            .meta = if (running) |q| q.meta else "",
                        }) catch return self.storeFailed("out of memory for a journal record");
                        self.writeBytes(
                            self.prompt,
                        ) catch return self.storeFailed("out of memory for a journal record");
                    }
                    self.writeSegments(
                        self.history.items[self.mark..],
                    ) catch return self.storeFailed("out of memory for a journal record");
                    self.mark = @intCast(self.history.items.len);
                } else if (self.phase == .tools) {
                    self.writeVerdicts(self.callOfStep(r.step)) catch
                        return self.storeFailed("out of memory for a journal record");
                }
                self.sendStore(r);
            },
            // J3: every call of a tool batch runs once its own intent is stored.
            .run => |k| if (self.phase == .tools)
                self.dispatch(self.callOfStep(k), .tool)
            else if (self.yield_asked)
                self.yieldAt(k)
            else if (self.jlog.len != 0 and self.code_mode) {
                self.deferred = .resume_fetch;
            } else self.firstAttempt(),
            // J3: so does each nested call of a cell.
            .run_nested => |slot| self.runNest(slot),
            // J5: the step does not act.
            .replay => |o| self.deferred = switch (o.record.kind) {
                .model => .{ .model = o.at },
                .compact => .{ .compact = o.at },
                .external, .safe => if (o.record.type == .interrupted) .{
                    .interrupted = self.callOfStep(o.record.step),
                } else .{ .tool = .{ .index = self.callOfStep(o.record.step), .at = o.at } },
                // `begin` replays no nested call.
                .nested => unreachable,
            },
            // J4: a tool call a crash cut off ends interrupted and never runs, each call of a batch
            // with its own record.
            .interrupted => |r| {
                self.beginStore() catch
                    return self.storeFailed("out of memory for a journal record");
                self.sendStore(r);
                self.deferred = .{ .interrupted = self.callOfStep(r.step) };
            },
            .refuse => {
                // J6: the turn fails, and the log keeps it open, so nothing more is appended.
                self.broken = std.fmt.bufPrint(
                    &self.broken_buffer,
                    "the journal recorded step {d} of this turn for other input",
                    .{self.jstate.step},
                ) catch unreachable;
                self.failWith(self.broken.?);
            },
            // J12: the resumed turn was cancelled before this step, so it ends cancelled.
            .cancel => self.cancel(),
            .end, .yielded => unreachable,
        }
    }

    /// A stored model call has no reply, since its run ended during the call and its finished
    /// record was lost after it. The turn ends cancelled when it holds a cancel (J12).
    fn endUnreplied(self: *Engine) void {
        std.debug.assert(self.journal_on);
        std.debug.assert(self.jstate.phase == .running);
        if (self.jstate.cancelling) return self.cancel();
        self.fail(unreplied_text, .{});
    }

    /// A model call may act, and the host asked for a yield: the turn stops here if this is a
    /// safe point (J11, L11), and the call goes out otherwise.
    fn yieldAt(self: *Engine, k: u32) void {
        // Both cores must take the yield, and each changes its state when it does, so the turn
        // decides on a copy first. A compaction's reply may come before the turn's first call.
        var yielded = self.state;
        if (!turn.step(&yielded, .yield).yielded) return self.firstAttempt();
        const asked: journal.Yield = .{ .step = k, .quiet = self.quiet() };
        const plan = journal.step(&self.jstate, .{ .yield = asked });
        if (plan != .yielded) return self.firstAttempt();
        self.state = yielded;
        if (tracing) self.traceTurn(.yield);
        std.debug.assert(self.state.phase == .yielded);
        std.debug.assert(self.jstate.phase == .yielded);
        self.emit(.{ .run_yielded = .{ .model_call_index = self.call_index } });
        self.closeStream();
        self.waiting = 0;
        self.stopYielded();
    }

    /// Whether the engine holds nothing outside the journal that a stop would lose: no live
    /// Code Mode cell, unread steer, notice, or record of a request not yet stored.
    fn quiet(self: *const Engine) bool {
        if (self.request_stores.items.len > 0 or self.notices.items.len > 0) return false;
        if (self.inbox.pending > 0) return false;
        for (self.cell_loop.state.slots) |slot| if (slot.id != 0) return false;
        return true;
    }

    /// With a yield asked, stops the engine once no run is open and every record is stored.
    fn stopIfDone(self: *Engine) void {
        if (!self.yield_asked or self.phase != .idle) return;
        if (self.manual or self.stores.items.len > 0) return;
        self.stopYielded();
    }

    fn stopYielded(self: *Engine) void {
        std.debug.assert(self.stores.items.len == 0);
        self.yielded = true;
        self.stopped = true;
    }

    /// The finished record is stored: the run reports its end.
    fn ended(self: *Engine) void {
        _ = journal.step(&self.jstate, .ended);
        const ending = self.ending.?;
        self.ending = null;
        if (!self.manual) self.emit(ending.payload);
        self.release(ending.outcome, true);
    }

    /// A store failed, and the engine stops. An end reported now would come again from the
    /// session resumed from the store, which holds no finished record for it, so the request
    /// would end twice.
    fn storeFailed(self: *Engine, reason: []const u8) void {
        self.broken = std.fmt.bufPrint(
            &self.broken_buffer,
            "the journal store failed: {s}",
            .{reason[0..@min(reason.len, 200)]},
        ) catch unreachable;
        self.stores.clearRetainingCapacity();
        self.request_stores.clearRetainingCapacity();
        self.ending = null;
        self.cancel_mark = null;
        self.stopped = true;
    }

    /// Takes up a stored outcome that `carryJournal` deferred.
    fn replay(self: *Engine, deferred: Deferred) void {
        switch (deferred) {
            .resume_fetch => self.firstAttempt(),
            .model => |at| {
                const payload = self.jpayloads[at];
                var r: reply_mod.Reader = .{ .bytes = payload };
                // A run that ended during the call stored no reply. Its finished record was lost
                // after it, so the turn ends now, cancelled when a cancel ended it (J12).
                const first = r.int(u8) catch 0;
                if (first == 0) return self.endUnreplied();
                if (first == 2) return self.overflow(
                    .journal,
                    "the provider refused this model call for its size",
                    .{},
                );
                const stored = readStoredReply(&self.reply, &r) catch |err| return switch (err) {
                    error.OutOfMemory => self.fail("out of memory for the reply", .{}),
                    error.Corrupt => self.fail(
                        "the journal holds a reply the engine cannot read",
                        .{},
                    ),
                };
                self.tookReply(stored.reason, stored.raw, stored.usage);
            },
            .tool => |t| {
                const stored = self.jpayloads[t.at];
                const raw = self.isCellCall(self.reply.calls.items[t.index]);
                const payload = if (raw)
                    stored[0 .. std.mem.indexOfScalarPos(u8, stored, 1, 0) orelse stored.len]
                else
                    stored;
                if (raw) self.takeNestTexts(stored[1..]) catch
                    return self.fail("out of memory for a hook answer", .{});
                if (comptime serves(.codex) or serves(.claude)) self.dropTakenThaw(
                    t.index,
                    payload[1..],
                );
                // A valid structured output stored its acceptance, and its input is the output.
                if (payload[0] == 0 and self.outputTool(
                    self.reply.toolName(self.reply.calls.items[t.index]),
                )) self.tookOutput(
                    t.index,
                ) catch return self.fail("out of memory for the structured output", .{});
                // An `exec` or `wait` call stored its output as the JSON value it sends. Its
                // PostToolUse hooks run again, as its PreToolUse hooks and permits did.
                self.finishCall(t.index, payload[0] == 0, payload[1..], .{
                    .raw = raw,
                    .emit = false,
                });
            },
            .compact => |at| {
                var r: reply_mod.Reader = .{ .bytes = self.jpayloads[at] };
                if ((r.int(u8) catch 0) == 0) return self.endUnreplied();
                const stored = readStoredSummary(
                    &r,
                ) catch return self.failWith("the journal holds a summary the engine cannot read");
                const s = &self.summarizing.?;
                if (stored.cut != s.cut) return self.failWith(
                    "the journal holds a summary the engine cannot read",
                );
                s.usage = stored.usage;
                s.server = stored.server;
                self.applySummary(stored.message, stored.writer);
            },
            .interrupted => |index| {
                if (comptime serves(.claude)) if (self.outputTool(
                    self.reply.toolName(self.reply.calls.items[index]),
                )) return self.answerCutOutput(index);
                // The engine answers this call itself, so a crash cut nothing off.
                if (self.unoffered(self.reply.calls.items[index])) {
                    const answer = self.unofferedText(index) catch
                        return self.fail("out of memory for a tool result", .{});
                    defer self.gpa.free(answer);
                    return self.takeResult(index, false, answer, .{});
                }
                // J10: a cell call's text names the nested calls its lost cell made.
                var text: std.ArrayList(u8) = .empty;
                defer text.deinit(self.gpa);
                if (self.isCellCall(self.reply.calls.items[index])) self.lostCellText(
                    &text,
                    index,
                ) catch return self.fail(
                    "out of memory for a cell",
                    .{},
                ) else text.appendSlice(
                    self.gpa,
                    crash_text,
                ) catch return self.fail("out of memory for a cell", .{});
                self.reply.setResult(index, text.items) catch |err|
                    if (!self.dropResult(index, err)) return;
                self.emitTool(self.reply.calls.items[index], .result, "failed", text.items);
                self.carryOut(
                    tools.step(&self.tool_reply, .{ .ran = .{ .index = index, .ok = false } }),
                );
            },
        }
    }

    /// In a resumed turn, the model step's stored history replaces what this process wrote since
    /// the last record: the prompt as it was written then, and the notices and steers that came.
    fn restoreContext(self: *Engine) error{ OutOfMemory, Corrupt }!void {
        const s = &self.jstate;
        // The step's first record is its intent, after the records of the batches before it.
        const at = for (s.log[s.cursor..], s.cursor..) |r, i| {
            if (r.step == s.step) break i;
        } else return;
        const r = s.log[at];
        if (r.type != .intent or !r.kind.call()) return;
        const mark = self.mark;
        for (self.history.items[self.mark..]) |segment| self.gpa.free(segment);
        self.history.shrinkRetainingCapacity(self.mark);
        self.digest_len = 0;
        var reader: reply_mod.Reader = .{ .bytes = self.jpayloads[at] };
        if (r.step == 0) {
            _ = try readKey(&reader);
            _ = try reader.field();
        }
        while (reader.at < reader.bytes.len) try self.appendSegment(try reader.field());
        // The intent holds these segments, so a later record must not store them again.
        self.mark = @intCast(self.history.items.len);
        // A resume is the engine's (specs/005-compaction): the stored segments replace this
        // process's after `mark`, and the round's head before it stays, so only the length moves.
        self.cstate.len = @intCast(self.history.items.len);
        if (tracing) self.trace_log.print(
            self.gpa,
            "{{\"core\":\"compaction\",\"e\":\"restore\",\"mark\":{d},\"len\":{d}," ++
                "\"clen\":{d}}}\n",
            .{ mark, self.history.items.len, self.cstate.len },
        ) catch {};
    }

    /// The conversation's digest: the history segments, comma separated, as the request's
    /// `messages` holds them before the harness adds cache markers.
    fn conversationDigest(segments: []const []u8) journal.Digest {
        var hasher: std.hash.Fnv1a_64 = .init();
        hashSegments(&hasher, segments, 0);
        return hasher.final();
    }

    /// Hashes `segments[from..]` into `hasher`, with a comma before each segment but the first.
    fn hashSegments(hasher: *std.hash.Fnv1a_64, segments: []const []u8, from: usize) void {
        std.debug.assert(from <= segments.len);
        for (segments[from..], from..) |segment, i| {
            if (i > 0) hasher.update(",");
            hasher.update(segment);
        }
    }

    /// `conversationDigest` of all of history, from the hash of the segments it held at the
    /// last call. Every change other than an append resets `digest_len` where it happens.
    fn historyDigest(self: *Engine) journal.Digest {
        const segments = self.history.items;
        std.debug.assert(self.digest_len <= segments.len);
        if (self.digest_len > 0) {
            std.debug.assert(segments[self.digest_len - 1].ptr == self.digest_last);
        }
        if (self.digest_len == 0) self.digest_hasher = .init();
        hashSegments(&self.digest_hasher, segments, self.digest_len);
        // History holds fewer than 2^32 segments, as the checkpoint's u32 count states.
        self.digest_len = @intCast(segments.len);
        if (segments.len > 0) self.digest_last = segments[segments.len - 1].ptr;
        return self.digest_hasher.final();
    }

    /// Starts a record in `store_buf`: 16 bytes the record fills in, then its payload.
    fn beginStore(self: *Engine) error{OutOfMemory}!void {
        try self.stores.ensureUnusedCapacity(self.gpa, 1);
        self.store_buf.clearRetainingCapacity();
        try self.store_buf.appendNTimes(self.gpa, 0, 16);
    }

    /// Sends the record in `store_buf` as a `store` operation.
    fn sendStore(self: *Engine, record: journal.Record) void {
        encodeRecord(record, self.store_buf.items[0..16]);
        self.sendStoreBuf(self.nextId(), self.store_buf.items);
    }

    fn sendStoreBuf(self: *Engine, id: u64, bytes: []const u8) void {
        self.sendRecord(id, bytes, 0);
    }

    fn sendRecord(self: *Engine, id: u64, bytes: []const u8, receipt: u64) void {
        self.stores.appendAssumeCapacity(id);
        self.jbytes +|= bytes.len;
        const header: OpHeader = .{
            .id = id,
            .node = 0,
            .stream = receipt,
            .hand = 0,
            .kind = .store,
            .flags = 0,
            .len = @intCast(bytes.len),
            .limit = 0,
        };
        self.sink.op(self.sink.ctx, &header, bytes);
    }

    /// The result of step `k` is in `store_buf`: it is made now and stored with the next record.
    fn storeResult(self: *Engine, k: u32) void {
        const plan = journal.step(&self.jstate, .{ .result = k });
        self.sendStore(plan.append);
    }

    const RequestKey = struct {
        id: []const u8,
        hand: []const u8,
        scope: []const u8 = "",
        meta: []const u8 = "",
    };

    /// Empty fields force older readers to reject an unknown key format. A queue entry binds
    /// the application id. The first intent also binds the resolved workspace and tool contract.
    /// Three empty fields precede a key with metadata, which then holds every field.
    fn writeKey(self: *Engine, key: RequestKey) error{OutOfMemory}!void {
        std.debug.assert(key.id.len > 0);
        std.debug.assert(key.meta.len <= max_meta_bytes);
        if (key.meta.len != 0) {
            for ([_][]const u8{ "", "", "", key.meta, key.scope, key.hand }) |field|
                try self.writeBytes(field);
            return self.writeBytes(key.id);
        }
        if (key.scope.len != 0 or key.hand.len != 0) {
            try self.writeBytes("");
            if (key.scope.len != 0) {
                try self.writeBytes("");
                try self.writeBytes(key.scope);
            }
            try self.writeBytes(key.hand);
        }
        try self.writeBytes(key.id);
    }

    /// The slices borrow the record until the caller copies them into the request.
    fn readKey(r: *reply_mod.Reader) error{Corrupt}!RequestKey {
        const first = try r.field();
        if (first.len != 0) return .{ .id = first, .hand = "" };
        const second = try r.field();
        const bound = second.len == 0;
        var scope = if (bound) try r.field() else "";
        const meta = if (bound and scope.len == 0) try r.field() else "";
        if (bound and scope.len == 0) {
            if (meta.len == 0 or meta.len > max_meta_bytes or meta[0] != '{') return error.Corrupt;
            scope = try r.field();
        }
        const hand = if (bound) try r.field() else second;
        const id = try r.field();
        if (id.len == 0 or !std.unicode.utf8ValidateSlice(hand)) return error.Corrupt;
        return .{ .id = id, .hand = hand, .scope = scope, .meta = meta };
    }

    fn writeBytes(self: *Engine, bytes: []const u8) error{OutOfMemory}!void {
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(bytes.len), .little);
        try self.store_buf.appendSlice(self.gpa, &len);
        try self.store_buf.appendSlice(self.gpa, bytes);
    }

    fn writeSegments(self: *Engine, segments: []const []u8) error{OutOfMemory}!void {
        for (segments) |segment| try self.writeBytes(segment);
    }

    fn writeToolResult(self: *Engine, ok: bool, text: []const u8) error{OutOfMemory}!void {
        try self.store_buf.append(self.gpa, @intFromBool(!ok));
        try self.store_buf.appendSlice(self.gpa, text);
    }

    /// A model result's payload: 1, the stop reason, the usage (input, output, cache read, cache
    /// write), the raw reason, then the reply. A resumed turn's compaction checks need the cache
    /// tokens, which the estimate counts.
    fn writeReply(
        self: *Engine,
        reason: messages.StopReason,
        raw: []const u8,
        usage: messages.Usage,
    ) error{OutOfMemory}!void {
        var head: [34]u8 = undefined;
        head[0] = 1;
        head[1] = @backingInt(reason);
        std.mem.writeInt(u64, head[2..10], usage.input_tokens, .little);
        std.mem.writeInt(u64, head[10..18], usage.output_tokens, .little);
        std.mem.writeInt(u64, head[18..26], usage.cache_read_tokens, .little);
        std.mem.writeInt(u64, head[26..34], usage.cache_write_tokens, .little);
        try self.store_buf.appendSlice(self.gpa, &head);
        try self.writeBytes(raw);
        try self.reply.writeStored(&self.store_buf);
    }

    /// A summary step's result payload: 1, the cut, the usage (input, cache read, cache write,
    /// output), 0 for a local summary or 2 for the provider's block, then for a block its model's
    /// length as a u16 and its bytes, then the summary's history message. The model is the
    /// current one, which owns a block written across a switch (C18). A 1 is a block whose model
    /// went unrecorded, as a journal written before C18 holds.
    fn writeSummaryResult(
        self: *Engine,
        s: Summarizing,
        message: []const u8,
        shrinks: bool,
    ) error{OutOfMemory}!void {
        var head: [38]u8 = undefined;
        // 3 marks a summary that does not shrink history (C19), which `restore` leaves out.
        head[0] = if (shrinks) 1 else 3;
        std.mem.writeInt(u32, head[1..5], @intCast(s.cut), .little);
        std.mem.writeInt(u64, head[5..13], s.usage.input, .little);
        std.mem.writeInt(u64, head[13..21], s.usage.cache_read, .little);
        std.mem.writeInt(u64, head[21..29], s.usage.cache_write, .little);
        std.mem.writeInt(u64, head[29..37], s.usage.output, .little);
        // A model name too long for its length field goes unrecorded, and its block counts as
        // readable by every model.
        const named = s.server and self.model.len <= std.math.maxInt(u16);
        head[37] = if (named) 2 else @intFromBool(s.server);
        try self.store_buf.appendSlice(self.gpa, &head);
        if (named) {
            var len: [2]u8 = undefined;
            std.mem.writeInt(u16, &len, @intCast(self.model.len), .little);
            try self.store_buf.appendSlice(self.gpa, &len);
            try self.store_buf.appendSlice(self.gpa, self.model);
        }
        try self.store_buf.appendSlice(self.gpa, message);
    }

    fn freeLog(self: *Engine) void {
        if (self.jlog.len == 0) return;
        for (self.jpayloads) |p| self.gpa.free(p);
        self.gpa.free(self.jpayloads);
        self.gpa.free(self.jlog);
        self.jlog = &.{};
        self.jpayloads = &.{};
        self.jstate = .{};
    }

    /// Rebuilds the session from the records a store holds: each finished turn's history, every
    /// known request, and the unfinished turn, which starts again on the next `poll`. Every record
    /// and payload is checked before anything changes.
    fn restore(self: *Engine, arena: std.mem.Allocator, all: []const json.String) Error!void {
        // J1: a checkpoint holds every earlier record's effect, so those records stay unread.
        const entries = all[lastCheckpoint(all)..];
        var total: u64 = 0;
        for (entries) |entry| total +|= entry.value.len / 4 * 3;
        if (total > max_resume_bytes) return error.LimitExceeded;
        var records: std.ArrayList(journal.Record) = try .initCapacity(arena, entries.len);
        var payloads: std.ArrayList([]const u8) = try .initCapacity(arena, entries.len);
        // Requests that wait or ended without a turn, each as id, text, and kind byte.
        const Lone = struct {
            id: []const u8,
            hand: []const u8,
            mismatched: bool,
            text: []const u8,
            files: []const u8,
            meta: []const u8,
            failure: []const u8,
            kind: u8,
        };
        var lone: std.ArrayList(Lone) = .empty;
        var unread: u32 = 0;
        var writes: std.ArrayList([]const u8) = .empty;
        var checkpointed: ?[]const u8 = null;
        var version: u8 = 0;
        // The bytes of the records after the checkpoint, which the next one must outweigh.
        var tail: u64 = 0;
        const decoder = std.base64.standard.Decoder;
        for (entries, 0..) |entry, i| {
            const bytes = try arena.alloc(
                u8,
                decoder.calcSizeForSlice(entry.value) catch return error.Corrupt,
            );
            decoder.decode(bytes, entry.value) catch return error.Corrupt;
            if (bytes.len < 16) return error.Corrupt;
            if (bytes[12] == checkpoint_record) {
                if (i != 0 or !std.mem.allEqual(u8, bytes[0..12], 0) or
                    !std.mem.allEqual(u8, bytes[14..16], 0) or bytes[13] == 0) return error.Corrupt;
                if (bytes[13] > checkpoint_version) return error.Unsupported;
                checkpointed = bytes[16..];
                version = bytes[13];
                continue;
            }
            tail += bytes.len;
            if (bytes[12] == values_record) {
                if (!std.mem.allEqual(u8, bytes[0..12], 0) or !std.mem.allEqual(u8, bytes[13..16], 0))
                    return error.Corrupt;
                try writes.append(arena, bytes[16..]);
                continue;
            }
            if (bytes[12] == request_record) {
                if (!std.mem.allEqual(
                    u8,
                    bytes[0..12],
                    0,
                ) or bytes[13] > 3 or !std.mem.allEqual(u8, bytes[14..16], 0)) return error.Corrupt;
                var r: reply_mod.Reader = .{ .bytes = bytes[16..] };
                const key = try readKey(&r);
                const text = try r.field();
                const files = if (r.at != r.bytes.len) try r.field() else "";
                const failure = if (bytes[13] == 3) try r.field() else "";
                if (text.len == 0 or r.at != r.bytes.len) return error.Corrupt;
                if (bytes[13] == 3 and failure.len == 0) return error.Corrupt;
                try checkFiles(files);
                try lone.append(arena, .{
                    .id = key.id,
                    .hand = key.hand,
                    .mismatched = !std.mem.eql(u8, key.scope, self.resource_id),
                    .text = text,
                    .files = files,
                    .meta = key.meta,
                    .failure = failure,
                    .kind = bytes[13],
                });
                continue;
            }
            const record = decodeRecord(bytes[0..16]) orelse return error.Corrupt;
            // The next model intent carries the steers in its history. A summary does not.
            if (record.type == .finished or record.type == .cancelling or
                (record.type == .intent and record.kind == .model and record.step != 0))
                unread = @intCast(lone.items.len);
            records.appendAssumeCapacity(record);
            payloads.appendAssumeCapacity(bytes[16..]);
        }
        errdefer self.forget();
        if (checkpointed) |payload| try self.restoreCheckpoint(payload, version);
        for (writes.items) |payload| try self.restoreValues(payload);
        try self.restoreTurns(records.items, payloads.items);
        // A restored turn's request keeps the state its turn gives it. A later record of a
        // request that waits supersedes the earlier one: a steer, a dequeue, or an edit.
        try self.requests.ensureUnusedCapacity(self.gpa, lone.items.len);
        // For each request, one past the index of its last record here, or 0 when only the
        // checkpoint or a turn holds it. J16 orders the queue by it.
        var last: std.ArrayList(u32) = try .initCapacity(arena, self.requests.items.len + lone.items.len);
        last.appendNTimesAssumeCapacity(0, self.requests.items.len);
        for (lone.items, 1..) |request, at| {
            const state: @FieldType(Request, "state") = switch (request.kind) {
                0 => .steered,
                1, 3 => .dequeued,
                else => .queued,
            };
            if (self.findRequest(request.id)) |known| {
                const held = &self.requests.items[known];
                if (!std.mem.eql(u8, held.hand, request.hand)) return error.Corrupt;
                if (held.state != .queued) continue;
                last.items[known] = @intCast(at);
                const text_copy = try self.gpa.dupe(u8, if (state == .queued) request.text else "");
                errdefer self.gpa.free(text_copy);
                const files_copy = try self.gpa.dupe(u8, if (state == .queued) request.files else "");
                errdefer self.gpa.free(files_copy);
                const meta_copy = try self.gpa.dupe(u8, if (state == .queued) request.meta else "");
                errdefer self.gpa.free(meta_copy);
                const failure_copy = try self.gpa.dupe(u8, request.failure);
                self.gpa.free(held.failure);
                held.failure = failure_copy;
                self.gpa.free(held.text);
                held.text = text_copy;
                self.gpa.free(held.meta);
                held.meta = meta_copy;
                self.gpa.free(held.files);
                held.files = files_copy;
                held.digest = promptDigest(request.text, request.files);
                held.state = state;
                held.mismatched = request.mismatched;
                continue;
            }
            const id_copy = try self.gpa.dupe(u8, request.id);
            errdefer self.gpa.free(id_copy);
            const hand_copy = try self.gpa.dupe(u8, request.hand);
            errdefer self.gpa.free(hand_copy);
            const text_copy = try self.gpa.dupe(u8, if (state == .queued) request.text else "");
            errdefer self.gpa.free(text_copy);
            const files_copy = try self.gpa.dupe(u8, if (state == .queued) request.files else "");
            errdefer self.gpa.free(files_copy);
            const meta_copy = try self.gpa.dupe(u8, if (state == .queued) request.meta else "");
            errdefer self.gpa.free(meta_copy);
            const failure_copy = try self.gpa.dupe(u8, request.failure);
            self.requests.appendAssumeCapacity(.{
                .id = id_copy,
                .hand = hand_copy,
                .text = text_copy,
                .files = files_copy,
                .meta = meta_copy,
                .failure = failure_copy,
                .digest = promptDigest(request.text, request.files),
                .state = state,
                .announced = true,
                .mismatched = request.mismatched,
            });
            last.appendAssumeCapacity(@intCast(at));
        }
        // J16: the queue comes back behind the restored turn, in the host's order (Q2): the order
        // of each request's last record. A send writes one, and a move or an edit writes the
        // whole queue's again in its order. Requests only the checkpoint holds came first.
        var order: std.ArrayList(queue.Id) = .empty;
        for (self.requests.items, 0..) |request, known| {
            if (request.state != .queued) continue;
            if (request.mismatched) return error.Unsupported;
            if ((request.hand.len == 0) != (self.default_hand.len == 0)) return error.Unsupported;
            try order.append(arena, @intCast(known));
        }
        std.sort.insertion(queue.Id, order.items, last.items, struct {
            fn before(at: []const u32, a: queue.Id, b: queue.Id) bool {
                return at[a] < at[b];
            }
        }.before);
        // A hand or hook can leave one active admission plus a full waiting queue, no intent yet.
        const start = self.phase == .idle and !self.manual;
        if (order.items.len > self.inbox.limit + @as(u32, @intFromBool(start)))
            return error.LimitExceeded;
        for (order.items, 0..) |known, i| {
            const plan = queue.step(&self.inbox, .{ .send = .{ .id = known } });
            std.debug.assert(plan == .none);
            if (start and i == 0) self.startNext();
        }
        // A withdrawal ends the waiter's own life, but its steer must reach the active turn.
        if (self.inbox.turn == .accepting) for (lone.items[unread..], unread + 1..) |item, at| {
            if (item.kind != 0) continue;
            const known = self.findRequest(item.id) orelse return error.Corrupt;
            const request = &self.requests.items[known];
            if (request.state != .steered or last.items[known] != at) continue;
            if (request.mismatched) return error.Unsupported;
            if (self.inbox.taken == self.inbox.steer_limit) return error.LimitExceeded;
            const plan = queue.step(&self.inbox, .{ .send = .{ .id = known, .steer = true } });
            std.debug.assert(plan == .steered);
            request.text = try self.gpa.dupe(u8, item.text);
            request.files = try self.gpa.dupe(u8, item.files);
            request.meta = try self.gpa.dupe(u8, item.meta);
        };
        self.jbytes = tail;
    }

    /// J1: rebuilds the session a checkpoint holds, as `writeCheckpoint` wrote it.
    fn restoreCheckpoint(self: *Engine, payload: []const u8, version: u8) Error!void {
        std.debug.assert(self.history.items.len == 0);
        std.debug.assert(self.requests.items.len == 0);
        var r: reply_mod.Reader = .{ .bytes = payload };
        const fixed = try r.field();
        // Version 1 records no harness, and version 2 adds it after the head of version 1.
        // Version 3 has version 2's head and adds each request's files after its text.
        if (fixed.len != @as(u32, 29) + @min(version, 2)) return error.Corrupt;
        if (version >= 2) {
            const harness = std.enums.fromInt(Harness, fixed[30]) orelse return error.Corrupt;
            // History holds the recorded harness's wire shape, which a harness of another protocol never sends.
            if (!sharesHistory(harness, self.harness)) return error.Conflict;
        }
        var h: reply_mod.Reader = .{ .bytes = fixed };
        self.dropped = @intCast(try h.int(u64));
        self.prompts = try h.int(u32);
        const compacted = try h.int(u8);
        const summary = try h.int(u8);
        if (compacted > 1 or summary > 1) return error.Corrupt;
        self.compacted = compacted == 1;
        self.interrupted = version >= 5;
        self.cstate.summary = summary == 1;
        self.cstate.estimate = try h.int(u64);
        const count = try h.int(u32);
        const segments = try h.int(u32);
        // Each request takes three fields and each segment one, at least 4 bytes each.
        if (count > payload.len / 12 or segments > payload.len / 4) return error.Corrupt;
        try self.replace(&self.block_model, try r.field());
        try self.requests.ensureUnusedCapacity(self.gpa, count);
        for (0..count) |_| {
            const about = try r.field();
            if (about.len != 10) return error.Corrupt;
            const state = std.enums.fromInt(
                @FieldType(Request, "state"),
                about[0],
            ) orelse return error.Corrupt;
            const announced = about[1];
            const digest = std.mem.readInt(u64, about[2..10], .little);
            const key = try readKey(&r);
            const id = key.id;
            const text = try r.field();
            const files = if (version >= 3) try r.field() else "";
            // Only a request that waits keeps its prompt and its files.
            if (id.len == 0 or announced > 1) return error.Corrupt;
            if ((state == .queued) != (text.len > 0)) return error.Corrupt;
            if (state != .queued and files.len > 0) return error.Corrupt;
            try checkFiles(files);
            if (self.findRequest(id) != null) return error.Corrupt;
            const id_copy = try self.gpa.dupe(u8, id);
            errdefer self.gpa.free(id_copy);
            const hand_copy = try self.gpa.dupe(u8, key.hand);
            errdefer self.gpa.free(hand_copy);
            const text_copy = try self.gpa.dupe(u8, text);
            errdefer self.gpa.free(text_copy);
            const files_copy = try self.gpa.dupe(u8, files);
            errdefer self.gpa.free(files_copy);
            const meta_copy = try self.gpa.dupe(u8, key.meta);
            self.requests.appendAssumeCapacity(.{
                .id = id_copy,
                .hand = hand_copy,
                .text = text_copy,
                .files = files_copy,
                .meta = meta_copy,
                .digest = digest,
                .state = state,
                .announced = announced == 1,
                .mismatched = !std.mem.eql(u8, key.scope, self.resource_id),
            });
        }
        try self.history.ensureUnusedCapacity(self.gpa, segments);
        for (0..segments) |_| self.history.appendAssumeCapacity(try self.gpa.dupe(u8, try r.field()));
        // Version 4 goes out only for values. Version 5 may have none.
        if (version == 4 or (version >= 5 and r.at != r.bytes.len))
            return self.restoreValues(r.bytes[r.at..]);
        if (r.at != r.bytes.len) return error.Corrupt;
    }

    fn restoreTurns(
        self: *Engine,
        records: []const journal.Record,
        payloads: []const []const u8,
    ) Error!void {
        // A turn is the records up to and including its finished record. Only the last may have
        // none, and it starts again.
        std.debug.assert(records.len == payloads.len);
        // The engine writes one record per step, so a store with 2^32 records is not its own.
        if (records.len > std.math.maxInt(u32)) return error.Corrupt;
        var start: u32 = 0;
        while (start < records.len) {
            var end = start;
            while (end < records.len and records[end].type != .finished) end += 1;
            if (end < records.len) end += 1;
            switch (journal.fold(records[start..end], self.jslots, &self.jnests)) {
                .state => {},
                .corrupt => return error.Corrupt,
                .too_wide => return error.LimitExceeded,
            }
            try self.checkPayloads(records[start..end], payloads[start..end]);
            start = end;
        }
        errdefer self.forget();
        start = 0;
        while (start < records.len) {
            var end = start;
            while (end < records.len and records[end].type != .finished) end += 1;
            const finished = end < records.len;
            if (finished) end += 1;
            try self.restoreTurn(records[start..end], payloads[start..end], finished);
            start = end;
        }
        // The compaction core goes on from history's shape. Its estimate follows the rule of a
        // live turn, a stored reply's tokens and then the segments after it, but a summary's
        // counts only its history, without the request's other bytes.
        self.cstate.len = @intCast(self.history.items.len);
        self.cstate.anchor = self.cstate.len;
        // An id never names two cells the model reads of, so ids go on from history's highest.
        if (comptime serves(.codex) or serves(.claude)) if (self.code_mode) {
            var top: u32 = 0;
            for (self.history.items) |segment| top = @max(top, topCell(segment));
            self.cell_loop.state.next_id = @max(self.cell_loop.state.next_id, top + 1);
        };
        if (tracing) self.trace_log.print(
            self.gpa,
            "{{\"core\":\"compaction\",\"e\":\"resume\",\"len\":{d},\"summary\":{},\"block\":{}}}\n",
            .{ self.history.items.len, self.cstate.summary, self.block_model.len > 0 },
        ) catch {};
        if (self.manual_resumed) {
            self.cstate.threshold = self.compactThreshold();
            self.syncForeign();
            self.cstate.provider = self.loggedServer();
            const plan = self.cstep(.compact);
            self.cstate.provider = self.providerCompacts();
            if (plan != .compact) return error.Corrupt;
            self.manual = true;
            self.phase = .queued;
        }
    }

    /// Checks one turn's payloads: what `restoreTurn` and a resumed turn read must parse.
    fn checkPayloads(
        self: *Engine,
        records: []const journal.Record,
        payloads: []const []const u8,
    ) Error!void {
        // A turn starts with its first model call, or ends before one.
        const first = records[0];
        if (first.type != .finished and (first.type != .intent or
            !first.kind.call())) return error.Corrupt;
        for (records, payloads) |record, payload| {
            var r: reply_mod.Reader = .{ .bytes = payload };
            switch (record.type) {
                .intent, .finished => if (record.kind.call() or record.type == .finished) {
                    if (record.type == .intent and record.step == 0) {
                        // A manual compaction is a turn with no prompt, and a turn with one may
                        // compact before its first model call.
                        _ = try readKey(&r);
                        const prompt = try r.field();
                        if (prompt.len == 0 and record.kind != .compact) return error.Corrupt;
                    }
                    // No record before a checkpoint names a harness. A grok message starts with its
                    // type, so one that starts with its role is of another harness's history.
                    while (r.at < r.bytes.len) {
                        const other = std.mem.startsWith(u8, try r.field(), "{\"role\":");
                        if (self.on(.grok) and other) return error.Conflict;
                    }
                },
                .result => switch (record.kind) {
                    // 0 is no reply, 1 a reply, and 2 a refusal for the request's size.
                    .model => switch (try r.int(u8)) {
                        1 => {
                            _ = try readStoredReply(&self.reply, &r);
                            self.reply.reset();
                        },
                        0, 2 => if (payload.len != 1) return error.Corrupt,
                        else => return error.Corrupt,
                    },
                    // 0 is no reply, 1 a summary, and 3 one that does not shrink history (C19).
                    .compact => switch (try r.int(u8)) {
                        1, 3 => _ = try readStoredSummary(&r),
                        0 => if (payload.len != 1) return error.Corrupt,
                        else => return error.Corrupt,
                    },
                    .external, .safe, .nested => if (payload.len == 0 or
                        payload[0] > 1) return error.Corrupt,
                },
                .interrupted, .cancelling => {},
            }
            // The denials that `writeVerdicts` and `writeCancelled` wrote.
            if (record.type == .cancelling or
                (record.type == .intent and !record.kind.call() and record.kind != .nested))
            {
                if (payload.len > std.math.maxInt(u32)) return error.Corrupt;
                var denials = denialsIn(payload);
                while (denials.at < denials.bytes.len) _ = try readDenial(&denials);
            }
            // A nested call's intent holds its cell's id, then its tool operation.
            if (record.kind == .nested and record.type == .intent) {
                if (comptime !(serves(.codex) or serves(.claude))) return error.Corrupt;
                if ((nestCell(payload) orelse 0) == 0) return error.Corrupt;
                _ = try r.field();
                _ = try r.field();
                try checkIntentFields(&r);
            }
        }
    }

    /// Restores one turn whose payloads `checkPayloads` accepted.
    fn restoreTurn(
        self: *Engine,
        records: []const journal.Record,
        payloads: []const []const u8,
        finished: bool,
    ) Error!void {
        // A turn that ended before its first model call left nothing to restore.
        if (records[0].type == .finished) return;
        var head: reply_mod.Reader = .{ .bytes = payloads[0] };
        const key = try readKey(&head);
        const id = key.id;
        const text = head.field() catch return error.Corrupt;
        if (text.len == 0 and key.hand.len != 0) return error.Corrupt;
        if (!finished and text.len != 0 and (key.hand.len == 0) != (self.default_hand.len == 0))
            return error.Unsupported;
        if (!finished and text.len != 0 and key.hand.len == 0 and
            !std.mem.eql(u8, key.scope, self.cell_scope.items)) return error.Unsupported;
        // A request a checkpoint holds as waiting has its turn here. An id is sent once, so any
        // other request with it means a corrupt store.
        const held: ?queue.Id = if (text.len == 0) null else self.findRequest(id);
        if (held) |known| {
            const prior = self.requests.items[known];
            if (prior.state != .queued or !std.mem.eql(u8, prior.hand, key.hand)) return error.Corrupt;
        }
        try self.requests.ensureUnusedCapacity(self.gpa, 1);
        const hand_copy = try self.gpa.dupe(u8, key.hand);
        errdefer self.gpa.free(hand_copy);
        const id_copy = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(id_copy);
        const text_copy = try self.gpa.dupe(u8, if (finished) "" else text);
        errdefer self.gpa.free(text_copy);
        const meta_copy = try self.gpa.dupe(u8, if (finished) "" else key.meta);
        errdefer self.gpa.free(meta_copy);
        const digest = std.hash.Fnv1a_64.hash(text);
        if (text.len == 0 and !finished) {
            // An unfinished manual compaction starts again under the folded log.
            const log = try self.gpa.dupe(journal.Record, records);
            errdefer self.gpa.free(log);
            const copies = try self.gpa.alloc([]u8, payloads.len);
            for (copies) |*c| c.* = &.{};
            errdefer {
                for (copies) |c| self.gpa.free(c);
                self.gpa.free(copies);
            }
            for (copies, payloads) |*c, p| c.* = try self.gpa.dupe(u8, p);
            try self.manual_id.resize(self.gpa, id.len);
            errdefer comptime unreachable;
            @memcpy(self.manual_id.items, id);
            self.gpa.free(id_copy);
            self.gpa.free(text_copy);
            self.gpa.free(meta_copy);
            self.jlog = log;
            self.jpayloads = copies;
            self.manual_resumed = true;
            return;
        }
        if (!finished) {
            // The turn starts again from its first step, under the folded log.
            const log = try self.gpa.dupe(journal.Record, records);
            errdefer self.gpa.free(log);
            const copies = try self.gpa.alloc([]u8, payloads.len);
            for (copies) |*c| c.* = &.{};
            errdefer {
                for (copies) |c| self.gpa.free(c);
                self.gpa.free(copies);
            }
            for (copies, payloads) |*c, p| c.* = try self.gpa.dupe(u8, p);
            const known: queue.Id = held orelse @intCast(self.requests.items.len);
            if (queue.step(
                &self.inbox,
                .{ .send = .{ .id = known } },
            ) != .none) return error.Corrupt;
            errdefer comptime unreachable;
            self.jlog = log;
            self.jpayloads = copies;
            self.cancel_note = noted(log);
            const request: Request = .{
                .id = id_copy,
                .hand = hand_copy,
                .text = text_copy,
                .meta = meta_copy,
                .digest = digest,
                .state = .queued,
                .announced = true,
                .resumed = true,
            };
            if (held) |k| {
                self.gpa.free(self.requests.items[k].id);
                self.gpa.free(self.requests.items[k].hand);
                self.gpa.free(self.requests.items[k].text);
                self.gpa.free(self.requests.items[k].files);
                self.gpa.free(self.requests.items[k].meta);
                self.requests.items[k] = request;
            } else self.requests.appendAssumeCapacity(request);
            return self.startNext();
        }
        if (text.len == 0) {
            // A manual compaction is no request.
            self.gpa.free(id_copy);
            self.gpa.free(text_copy);
            self.gpa.free(meta_copy);
        } else {
            // A finished cancellation can reach the journal before the host logs run.failed.
            const crashed = @backingInt(StoredEnd.Failure.crashed);
            const cancelled = for (records) |record| {
                if (record.type == .cancelling) break records[records.len - 1].input != crashed;
            } else false;
            const request: Request = .{
                .id = id_copy,
                .hand = hand_copy,
                .text = text_copy,
                .meta = meta_copy,
                .digest = digest,
                .state = if (cancelled) .dequeued else .started,
            };
            if (held) |k| {
                self.gpa.free(self.requests.items[k].id);
                self.gpa.free(self.requests.items[k].hand);
                self.gpa.free(self.requests.items[k].text);
                self.gpa.free(self.requests.items[k].files);
                self.gpa.free(self.requests.items[k].meta);
                self.requests.items[k] = request;
            } else self.requests.appendAssumeCapacity(request);
            self.prompts += 1;
            self.interrupted = cancelled and noted(records);
            self.forgetEnd();
            self.last_end = .{
                .known = held orelse @intCast(self.requests.items.len - 1),
                .cancelled = cancelled,
            };
        }
        for (records, payloads) |record, payload| {
            if (self.last_end) |*end| if (text.len > 0) try end.take(self, record, payload);
            var r: reply_mod.Reader = .{ .bytes = payload };
            switch (record.type) {
                .intent, .finished => if (record.kind.call() or record.type == .finished) {
                    if (record.type == .intent and record.step == 0) {
                        _ = try readKey(&r);
                        _ = r.field() catch return error.Corrupt;
                    }
                    while (r.at < r.bytes.len) {
                        const segment = r.field() catch return error.Corrupt;
                        try self.appendSegment(segment);
                        self.cstate.estimate +|= estimateTokens(segment);
                    }
                },
                .result => if (record.kind == .compact and payload[0] == 1) {
                    _ = r.int(u8) catch return error.Corrupt;
                    const stored = readStoredSummary(&r) catch return error.Corrupt;
                    if (stored.cut > self.history.items.len) return error.Corrupt;
                    const summary = try self.gpa.dupe(u8, stored.message);
                    for (self.history.items[0..stored.cut]) |segment| self.gpa.free(segment);
                    self.digest_len = 0;
                    self.history.items.len = compaction.pack(
                        []u8,
                        self.history.items,
                        @intCast(stored.cut),
                        summary,
                    ).len;
                    self.dropped += stored.cut;
                    self.compacted = stored.server and self.on(.claude);
                    try self.replace(&self.block_model, stored.writer);
                    self.cstate.summary = true;
                    self.cstate.estimate = 0;
                    for (self.history.items) |segment| self.cstate.estimate +|= estimateTokens(
                        segment,
                    );
                } else if (record.kind == .model and payload[0] == 1) {
                    _ = r.int(u8) catch return error.Corrupt;
                    const stored = readStoredReply(&self.reply, &r) catch return error.Corrupt;
                    defer self.reply.reset();
                    self.cstate.estimate = self.contextTokens(stored.usage);
                    if (if (self.on(
                        .generic,
                    )) !self.reply.hasChatMessage() else self.reply.empty()) continue;
                    self.segment.clearRetainingCapacity();
                    try if (self.onResponses()) self.reply.writeItems(
                        &self.segment,
                    ) else if (self.on(.gemini)) self.reply.writeSteps(
                        &self.segment,
                    ) else if (self.on(.generic)) self.reply.writeChatMessage(
                        &self.segment,
                    ) else self.reply.writeMessage(&self.segment);
                    try self.appendSegment(self.segment.items);
                },
                .interrupted, .cancelling => {},
            }
        }
    }

    /// Drops what a failed `restore` added.
    fn forget(self: *Engine) void {
        self.forgetEnd();
        self.cell_loop.clearStored();
        for (self.history.items) |segment| self.gpa.free(segment);
        self.history.clearRetainingCapacity();
        self.digest_len = 0;
        for (self.requests.items) |request| {
            self.gpa.free(request.id);
            self.gpa.free(request.hand);
            self.gpa.free(request.text);
            self.gpa.free(request.files);
            self.gpa.free(request.meta);
            self.gpa.free(request.failure);
            self.gpa.free(request.context);
        }
        self.requests.clearRetainingCapacity();
        self.inbox = .{ .limit = self.inbox.limit };
        self.freeLog();
        self.prompts = 0;
        self.dropped = 0;
        self.cstate = .{};
        self.compacted = false;
        self.interrupted = false;
        self.gpa.free(self.block_model);
        self.block_model = &.{};
        self.manual_resumed = false;
        // A restored turn that started borrowed the freed strings, so it is undone too.
        self.phase = .idle;
        self.prompt = &.{};
        self.prompt_files = &.{};
        self.request_id = &.{};
    }

    fn closeStream(self: *Engine) void {
        if (self.stream == 0) return;
        const header: OpHeader = .{
            .id = self.nextId(),
            .node = 0,
            .stream = self.stream,
            .hand = 0,
            .kind = .close,
            .flags = 0,
            .len = 0,
            .limit = 0,
        };
        self.stream = 0;
        self.sink.op(self.sink.ctx, &header, &.{});
    }

    fn nextId(self: *Engine) u64 {
        defer self.next_op += 1;
        return self.next_op;
    }

    /// A Messages or Chat Completions output that starts a tool call or carries its input.
    fn toolInput(self: *Engine, output: messages.Output) void {
        switch (output) {
            .tool_start => |t| self.toolInputStart(t.id, t.name),
            .tool_input => |t| self.toolInputDelta(t.partial_json),
            else => {},
        }
    }

    fn toolInputStart(self: *Engine, call_id: []const u8, tool: []const u8) void {
        self.delta_call_id.clearRetainingCapacity();
        self.delta_tool.clearRetainingCapacity();
        self.delta_call_id.appendSlice(
            self.gpa,
            call_id,
        ) catch return self.fail("out of memory for an event", .{});
        self.delta_tool.appendSlice(
            self.gpa,
            tool,
        ) catch return self.fail("out of memory for an event", .{});
    }

    /// A piece of a tool call's input as `tool.input.delta`. An empty piece emits nothing.
    fn toolInputDelta(self: *Engine, text: []const u8) void {
        if (text.len == 0) return;
        self.emit(
            .{
                .tool_input_delta = .{
                    .model_call_index = self.call_index,
                    .call_id = self.delta_call_id.items,
                    .tool = self.delta_tool.items,
                    .text = text,
                },
            },
        );
    }

    fn emit(self: *Engine, payload: events.Payload) void {
        self.emitFor(self.request_id, payload);
    }

    /// An event of request `request_id`, which need not be the running one.
    fn emitFor(self: *Engine, request_id: []const u8, payload: events.Payload) void {
        while (true) {
            var out: json.Out = .init(self.event.allocatedSlice());
            const live = self.live_deltas and payload == .tool_input_delta;
            if (events.write(&out, request_id, if (live) 0 else self.seq, payload)) |_| {
                if (!live) self.seq += 1;
                return self.sink.emit(self.sink.ctx, out.written());
            } else |_| {}
            // Grow and retry. Only failure messages, prompts, and tool results reach here.
            self.event.ensureTotalCapacity(self.gpa, self.event.capacity * 2) catch return;
        }
    }

    /// An assistant event whose text parts are already escaped, copied into the event as is.
    fn emitText(
        self: *Engine,
        kind: enum { assistant_delta, assistant_message },
        escaped: []const []const u8,
    ) void {
        // The parts lie in the scratch or reply buffer, each sized by a u32 limit.
        var total: u32 = 0;
        for (escaped) |part| total += @intCast(part.len);
        const need = total + 256 + self.request_id.len * 6;
        if (need > self.event.capacity) self.event.ensureTotalCapacity(
            self.gpa,
            need,
        ) catch return self.fail("out of memory for an event", .{});
        var out: json.Out = .init(self.event.allocatedSlice());
        // A placeholder text is escape-free, so it is replaced by the raw escaped bytes below.
        const payload: events.Payload = switch (kind) {
            .assistant_delta => .{
                .assistant_delta = .{ .model_call_index = self.call_index, .text = "" },
            },
            .assistant_message => .{
                .assistant_message = .{ .model_call_index = self.call_index, .text = "" },
            },
        };
        const live = self.live_deltas and kind == .assistant_delta;
        events.write(&out, self.request_id, if (live) 0 else self.seq, payload) catch unreachable;
        // The event ends with `"text":""}}`. Splice the escaped text between the quotes.
        const tail = "\"}}";
        std.debug.assert(std.mem.endsWith(u8, out.written(), tail));
        out.len -= tail.len;
        for (escaped) |part| out.raw(part) catch unreachable;
        out.raw(tail) catch unreachable;
        if (!live) self.seq += 1;
        self.sink.emit(self.sink.ctx, out.written());
    }

    /// `tool.call` or `tool.result`. Their strings are already escaped (id, name, input) or raw
    /// (status, result), so the event is written by hand here.
    fn emitTool(
        self: *Engine,
        call: reply_mod.Call,
        kind: enum { call, result },
        status: []const u8,
        result: []const u8,
    ) void {
        const id = self.reply.text(call.id);
        const name = self.reply.toolName(call);
        self.event.clearRetainingCapacity();
        const w = &self.event;
        const gpa = self.gpa;
        w.print(gpa, "{{\"protocol_version\":1,\"request_id\":", .{}) catch return;
        appendJsonString(gpa, w, self.request_id) catch return;
        switch (kind) {
            .call => {
                w.print(
                    gpa,
                    ",\"seq\":{d},\"type\":\"tool.call\",\"payload\":{{\"call_id\":\"{s}\",\"too" ++
                        "l\":\"{s}\",\"arguments\":",
                    .{ self.seq, id, name },
                ) catch return;
                self.writeCallInput(call, w) catch return;
                w.print(gpa, ",\"model_call_index\":{d}}}}}", .{self.call_index}) catch return;
            },
            .result => {
                w.print(
                    gpa,
                    ",\"seq\":{d},\"type\":\"tool.result\",\"payload\":{{\"call_id\":\"{s}\",\"t" ++
                        "ool\":\"{s}\",\"status\":\"{s}\",\"result\":",
                    .{ self.seq, id, name, status },
                ) catch return;
                appendJsonString(gpa, w, result) catch return;
                w.appendSlice(gpa, "}}") catch return;
            },
        }
        self.seq += 1;
        self.sink.emit(self.sink.ctx, w.items);
    }

    const NestedEvent = union(enum) {
        /// The input, JSON.
        call: []const u8,
        result: struct { status: []const u8, text: []const u8 },
    };

    /// `tool.call` or `tool.result` of nested call `id`, which starts with its `exec` call's id.
    /// Without memory the event is lost, as `emitFor`'s: ending the run here would free the cell
    /// under the loop that reports it.
    fn emitNested(self: *Engine, id: []const u8, name: []const u8, event: NestedEvent) void {
        std.debug.assert(self.nested_events);
        self.writeNestedEvent(id, name, event) catch return;
        self.seq += 1;
        self.sink.emit(self.sink.ctx, self.event.items);
    }

    fn writeNestedEvent(
        self: *Engine,
        id: []const u8,
        name: []const u8,
        event: NestedEvent,
    ) error{OutOfMemory}!void {
        const parent = id[0 .. std.mem.lastIndexOf(u8, id, "/code-") orelse id.len];
        self.event.clearRetainingCapacity();
        const w = &self.event;
        const gpa = self.gpa;
        try w.appendSlice(gpa, "{\"protocol_version\":1,\"request_id\":");
        try appendJsonString(gpa, w, self.request_id);
        try w.print(gpa, ",\"seq\":{d},\"type\":\"tool.{s}\",\"payload\":{{\"call_id\":", .{
            self.seq,
            @tagName(event),
        });
        try appendJsonString(gpa, w, id);
        try w.appendSlice(gpa, ",\"parent_call_id\":");
        try appendJsonString(gpa, w, parent);
        try w.appendSlice(gpa, ",\"tool\":");
        try appendJsonString(gpa, w, name);
        switch (event) {
            .call => |input| {
                // A delegated command's input ends in the sandbox's files, which its cell did
                // not write.
                const own = if (std.mem.eql(u8, name, delegated_name)) withoutBase(input) else input;
                try w.print(gpa, ",\"arguments\":{s}{s},\"model_call_index\":{d}}}}}", .{
                    own,
                    if (own.len < input.len) "}" else "",
                    self.call_index,
                });
            },
            .result => |r| {
                try w.print(gpa, ",\"status\":\"{s}\",\"result\":", .{r.status});
                try appendJsonString(gpa, w, r.text);
                try w.appendSlice(gpa, "}}");
            },
        }
    }
};

/// The type byte of a record that names a request which waits or ended without a turn. Its
/// payload is the request's id and text, then its files when it has some, and its kind byte is 0
/// when the request was steered, 1 when dequeued, 2 when it waits, and 3 when it failed before its
/// turn stored a record, which adds the reason after the files. A later record of the same id
/// supersedes it. The journal core never sees it: `decodeRecord` rejects it.
const request_record: u8 = 4;

/// The type byte of a checkpoint record, whose kind byte is `checkpoint_version` and whose
/// first 12 bytes are 0 (`src/host/journal.zig` reads them). Its payload is fields, each a u32
/// length and its bytes, as `writeBytes`: a 31-byte head (the dropped segment count u64, the
/// prompt count u32, `compacted` and the compaction core's `summary` as a byte each, its
/// estimate u64, the request count u32, the history segment count u32, and the harness whose
/// wire shape history holds, as its `Harness` value), the block model,
/// three fields per request (its state, whether it was announced, and its digest u64 in 10
/// bytes, its id, and its text), and each history segment. Version 3 adds a fourth field per
/// request, its files. Version 4 appends the session's cell values as in `values_record`.
/// Version 5 has version 4's shape, and the last turn before it was cancelled.
const checkpoint_record: u8 = 6;

/// One settled cell's writes, each a hand, key and JSON value as length-prefixed fields.
const values_record: u8 = 7;

/// The newest checkpoint format this engine writes and reads. A later one refuses with
/// `Unsupported`.
const checkpoint_version: u8 = 5;

/// The records since the last checkpoint must reach this many bytes before the next, so a short
/// session writes none.
const checkpoint_min_bytes: u64 = 16 << 10;

/// The most snapshot bytes one turn's nested intents carry (J10), an eighth of
/// `max_resume_bytes`. Past it a wait stores no snapshot, so a thaw starts from the last one
/// stored, and the log answers each later call by its id.
const max_snapshot_bytes: u64 = 32 << 20;

/// The most bytes a `resume` decodes from the last checkpoint on. The host's file cap matches it
/// (`max_bytes` in `src/host/journal.zig`).
pub const max_resume_bytes: u64 = 256 << 20;

/// The ended requests the engine keeps, each as its id and digest, so a resend of one queues
/// nothing (Q9).
const request_window: u32 = 1024;
const capped_format = "the turn reached its model call limit ({d})";
const unreplied_text = "the turn ended before this model call replied";
/// The holders in a row that a turn may stop before the next one ends it.
const max_crashes: u32 = 6;
const crashed_text = "the turn stopped its process 6 times in a row, so it does not run again";
const lost_text = "the turn failed, and its reason was lost with the process that ran it";

/// A record as the `store` operation carries it, little endian: input u64, step u32, type u8,
/// kind u8, and the step's offset in its batch, u16.
fn encodeRecord(record: journal.Record, out: *[16]u8) void {
    std.mem.writeInt(u64, out[0..8], record.input, .little);
    std.mem.writeInt(u32, out[8..12], record.step, .little);
    out[12] = @backingInt(record.type);
    out[13] = @backingInt(record.kind);
    std.mem.writeInt(u16, out[14..16], record.offset, .little);
}

/// The end of a finished turn, read back from its records. The finished record holds only whether
/// the turn failed, so a failure whose text no other record holds reads as `lost_text`.
const StoredEnd = struct {
    /// The `input` of a finished record, which was 0 for every end before it held this.
    const Failure = enum(u64) {
        none = 0,
        failed = 1,
        /// The turn reached its limit of model calls.
        capped = 2,
        /// The turn stopped its process `max_crashes` times in a row. Its log holds a cancelling
        /// record too.
        crashed = 3,
        _,

        fn of(payload: events.Payload) Failure {
            if (payload != .run_failed or payload.run_failed.status != .failed) return .none;
            const code = payload.run_failed.code orelse return .failed;
            if (std.mem.eql(u8, code, "crashes")) return .crashed;
            return if (std.mem.eql(u8, code, "model_calls")) .capped else .failed;
        }
    };

    known: queue.Id,
    cancelled: bool,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    /// At the engine's price, in pico-dollars.
    cost: u64 = 0,
    calls: u32 = 0,
    last: enum { completed, tools, stopped, unreplied, failed, capped, crashed } = .unreplied,
    /// The failure that the last reply gave the turn, if it gave one.
    message: std.ArrayList(u8) = .empty,
    output: std.ArrayList(u8) = .empty,
    /// The structured outputs the last reply's calls offered, each with its call's step.
    offers: std.ArrayList(struct { step: u32, input: []u8 }) = .empty,

    fn deinit(end: *StoredEnd, gpa: std.mem.Allocator) void {
        end.message.deinit(gpa);
        end.output.deinit(gpa);
        end.dropOffers(gpa);
        end.offers.deinit(gpa);
    }

    fn dropOffers(end: *StoredEnd, gpa: std.mem.Allocator) void {
        for (end.offers.items) |offer| gpa.free(offer.input);
        end.offers.clearRetainingCapacity();
    }

    /// Follows one record of the turn, whose payload `checkPayloads` accepted.
    fn take(
        end: *StoredEnd,
        engine: *Engine,
        record: journal.Record,
        payload: []const u8,
    ) Error!void {
        if (record.type == .finished) return end.takeFailure(engine, @fromBackingInt(record.input));
        if (record.type == .interrupted) {
            if (comptime serves(.claude)) try end.takeCut(engine, record.step);
            return;
        }
        if (record.type != .result) return;
        switch (record.kind) {
            .model => {
                end.last = .unreplied;
                end.dropOffers(engine.gpa);
                if (payload[0] == 1) try end.takeReply(engine, record.step, payload[1..]);
            },
            .compact => {
                end.last = .unreplied;
                if (payload[0] == 0) return;
                var r: reply_mod.Reader = .{ .bytes = payload[1..] };
                const summary = readStoredSummary(&r) catch return error.Corrupt;
                end.input_tokens +|= summary.usage.input;
                end.output_tokens +|= summary.usage.output;
                end.cost +|= engine.costOf(summaryTokens(summary.usage));
            },
            .external, .safe => for (end.offers.items) |offer| {
                if (offer.step == record.step and payload[0] == 0)
                    try end.takeOutput(engine.gpa, offer.input);
            },
            .nested => {},
        }
    }

    /// The restart after the crash that cut a call off checked its input itself, as
    /// `answerCutOutput` does, and no record holds that answer.
    fn takeCut(end: *StoredEnd, engine: *Engine, step: u32) Error!void {
        for (end.offers.items) |offer| {
            if (offer.step != step) continue;
            var arena: std.heap.ArenaAllocator = .init(engine.gpa);
            defer arena.deinit();
            var errors: std.ArrayList(u8) = .empty;
            if (try engine.validOutput(arena.allocator(), offer.input, &errors))
                try end.takeOutput(engine.gpa, offer.input);
        }
    }

    /// L7: the round that brought the output is the turn's last.
    fn takeOutput(
        end: *StoredEnd,
        gpa: std.mem.Allocator,
        input: []const u8,
    ) error{OutOfMemory}!void {
        std.debug.assert(input.len > 0);
        end.output.clearRetainingCapacity();
        try end.output.appendSlice(gpa, input);
        end.last = .completed;
    }

    fn takeFailure(end: *StoredEnd, engine: *Engine, failure: Failure) Error!void {
        if (failure == .crashed) {
            end.last = .crashed;
            return;
        }
        // Older records do not name a limit that the turn's last tool calls reached.
        const capped = failure == .capped or
            (failure == .none and end.last == .tools and end.calls >= engine.limits.model_calls);
        if (capped) {
            end.message.clearRetainingCapacity();
            try end.message.print(engine.gpa, capped_format, .{end.calls});
            end.last = .capped;
        } else if (failure != .none and end.last == .completed) end.last = .failed;
    }

    fn takeReply(end: *StoredEnd, engine: *Engine, step: u32, payload: []const u8) Error!void {
        const gpa = engine.gpa;
        const reply = &engine.reply;
        var r: reply_mod.Reader = .{ .bytes = payload };
        const stored = readStoredReply(reply, &r) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt => error.Corrupt,
        };
        defer reply.reset();
        end.input_tokens +|= stored.usage.input_tokens;
        end.output_tokens +|= stored.usage.output_tokens;
        end.cost +|= engine.costOf(stored.usage);
        end.calls += 1;
        end.last = switch (stored.reason) {
            .stop, .other => .completed,
            .tool_calls => if (reply.calls.items.len == 0) .completed else .tools,
            .length, .content_filter, .pause => .stopped,
        };
        end.message.clearRetainingCapacity();
        if (end.last == .stopped)
            try end.message.print(gpa, "model stopped with {s}", .{stored.raw});
        if (engine.onResponses() and engine.output_schema.len > 0) {
            try engine.textOutput();
            end.output.clearRetainingCapacity();
            try end.output.appendSlice(gpa, engine.output.items);
        }
        for (reply.calls.items, 1..) |call, i| {
            if (end.last != .tools or !engine.outputTool(reply.toolName(call))) continue;
            const input = reply.text(call.input);
            const copy = try gpa.dupe(u8, if (input.len == 0) "{}" else input);
            errdefer gpa.free(copy);
            try end.offers.append(gpa, .{ .step = step + @as(u32, @intCast(i)), .input = copy });
        }
    }

    fn report(end: *const StoredEnd, model: []const u8, priced: bool) events.Payload {
        if (end.cancelled) return .{ .run_failed = .{
            .status = .cancelled,
            .model = model,
            .message = "cancelled",
        } };
        if (end.last == .completed) return .{ .run_completed = .{
            .status = .completed,
            .model = model,
            .input_tokens = end.input_tokens,
            .output_tokens = end.output_tokens,
            .cost = if (priced) end.cost else null,
            .output = end.output.items,
        } };
        return .{ .run_failed = .{
            .status = .failed,
            .model = model,
            .message = switch (end.last) {
                .stopped, .capped => end.message.items,
                .tools, .unreplied => unreplied_text,
                .crashed => crashed_text,
                .completed, .failed => lost_text,
            },
            .code = switch (end.last) {
                .capped => "model_calls",
                .crashed => "crashes",
                else => null,
            },
        } };
    }
};

/// The index of the last checkpoint record among `entries`, each a record as base64, or 0. The
/// first 24 characters hold the record's 16-byte head.
fn lastCheckpoint(entries: []const json.String) u32 {
    var i = entries.len;
    while (i > 0) : (i -= 1) {
        const text = entries[i - 1].value;
        if (text.len < 24) continue;
        var head: [18]u8 = undefined;
        std.base64.standard.Decoder.decode(head[0 .. std.base64.standard.Decoder.calcSizeForSlice(
            text[0..24],
        ) catch continue], text[0..24]) catch continue;
        // The store addresses rows with `u32`, so an entry's index fits one.
        if (head[12] == checkpoint_record and std.mem.allEqual(u8, head[0..12], 0)) return @intCast(i - 1);
    }
    return 0;
}

/// The record `encodeRecord` wrote, or null for bytes it never writes.
fn decodeRecord(bytes: *const [16]u8) ?journal.Record {
    return .{
        .input = std.mem.readInt(u64, bytes[0..8], .little),
        .step = std.mem.readInt(u32, bytes[8..12], .little),
        .type = std.enums.fromInt(journal.Type, bytes[12]) orelse return null,
        .kind = std.enums.fromInt(journal.Kind, bytes[13]) orelse return null,
        .offset = std.mem.readInt(u16, bytes[14..16], .little),
    };
}

const StoredReply = struct { reason: messages.StopReason, raw: []const u8, usage: messages.Usage };

/// Reads a model result's payload after its first byte, as `writeReply` wrote it, into `reply`.
fn readStoredReply(
    reply: *reply_mod.Reply,
    r: *reply_mod.Reader,
) error{ Corrupt, OutOfMemory }!StoredReply {
    const reason = std.enums.fromInt(
        messages.StopReason,
        try r.int(u8),
    ) orelse return error.Corrupt;
    const usage: messages.Usage = .{
        .input_tokens = try r.int(u64),
        .output_tokens = try r.int(u64),
        .cache_read_tokens = try r.int(u64),
        .cache_write_tokens = try r.int(u64),
    };
    const raw = try r.field();
    try reply.readStored(r.bytes[r.at..]);
    return .{ .reason = reason, .raw = raw, .usage = usage };
}

const StoredSummary = struct {
    cut: u32,
    usage: compaction.Usage,
    server: bool,
    /// The block's model, or empty for a local summary or an unrecorded model.
    writer: []const u8,
    message: []const u8,
};

/// Reads a summary result's payload after its leading 1 (`writeSummaryResult`).
fn readStoredSummary(r: *reply_mod.Reader) error{Corrupt}!StoredSummary {
    const cut = try r.int(u32);
    const usage: compaction.Usage = .{
        .input = try r.int(u64),
        .cache_read = try r.int(u64),
        .cache_write = try r.int(u64),
        .output = try r.int(u64),
    };
    const server = try r.int(u8);
    if (server > 2) return error.Corrupt;
    const writer: []const u8 = if (server == 2) writer: {
        const len = try r.int(u16);
        if (len == 0 or r.bytes.len - r.at < len) return error.Corrupt;
        r.at += len;
        break :writer r.bytes[r.at - len .. r.at];
    } else "";
    // C1: a summary replaces at least one segment, and its message is never empty.
    if (cut == 0 or r.at == r.bytes.len) return error.Corrupt;
    return .{
        .cut = cut,
        .usage = usage,
        .server = server != 0,
        .writer = writer,
        .message = r.bytes[r.at..],
    };
}

/// The value of header `name` in `name: value` lines, matched without case, or null.
fn headerValue(head: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, head, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOf(u8, line, ": ") orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return line[colon + 2 ..];
    }
    return null;
}

/// `retry.classify`, through only the rules of the families this build links.
fn classify(cause: retry.Cause) retry.Failure {
    return switch (cause) {
        .responses_http => |http| if (serves(.codex)) retry.classifyResponsesHttp(
            http,
        ) else unreachable,
        .responses_event => |event| if (serves(.codex)) retry.classifyResponsesEvent(
            event,
        ) else unreachable,
        .chat_http => |http| if (serves(.generic)) retry.classifyChatHttp(http) else unreachable,
        .interactions_http => |http| if (serves(.gemini)) retry.classifyInteractionsHttp(
            http,
        ) else unreachable,
        .interactions_error => |code| if (serves(.gemini)) retry.classifyInteractionsError(
            code,
        ) else unreachable,
        .http, .stream_error => if (serves(.claude)) retry.classifyMessages(cause) else unreachable,
        .transport, .offline, .incomplete, .invalid => retry.classifyMessages(cause),
    };
}

/// The `error_class` of the retrying event for `cause`.
fn errorClass(cause: retry.Cause, responses_lane: bool) []const u8 {
    // The codex lane's transport classes are Codex CLI's `HttpRequest` and `UnexpectedEnd` ones.
    if (serves(.codex) and responses_lane) switch (cause) {
        .transport => |transport| return if (transport.timeout) "https_timeout" else "https_transport",
        .incomplete => return "premature_close",
        else => {},
    };
    return switch (cause) {
        .http => |http| switch (http.status) {
            429 => "http_rate_limit",
            529 => "http_overloaded",
            500...528, 530...599 => "http_server",
            else => "http",
        },
        .transport => |transport| if (transport.timeout) "transport_timeout" else "transport",
        .stream_error => |stream| {
            const classes = [_][2][]const u8{
                .{
                    "overloaded_error",
                    "stream_overloaded",
                },
                .{ "rate_limit_error", "stream_rate_limit" },
                .{ "timeout_error", "stream_timeout" },
                .{ "api_error", "stream_api_error" },
            };
            for (classes) |c| if (std.mem.eql(u8, stream.kind, c[0])) return c[1];
            return "stream";
        },
        .offline => "offline",
        .incomplete => "incomplete_stream",
        .invalid => "protocol",
        // Codex CLI's Responses retry classes.
        .responses_http => |http| switch (http.status) {
            429 => "https_rate_limit",
            500...599 => "https_server",
            else => "https_rejected",
        },
        .responses_event => |event| if (serves(.codex)) retry.responsesEventClass(
            event,
        ) orelse "api_failed" else unreachable,
        // The recovery causes for a retried HTTP failure.
        .chat_http, .interactions_http => |http| if (http.status == 429)
            "rate_limited"
        else
            "provider_unavailable",
        .interactions_error => "stream_error",
    };
}

/// The bytes of the history segments a request carries.
fn segmentBytes(history: []const []const u8) u64 {
    var bytes: u64 = 0;
    for (history) |segment| bytes += segment.len;
    return bytes;
}

/// Whether a refusal says the request does not fit the context window: a 413, or a 400 whose
/// body holds one of the phrases in `contextOverflow` in any case. OpenAI and Codex CLI name the
/// code `context_length_exceeded`, and Anthropic and others send only a text.
/// Whether a history segment holds tool results: a Messages user message of `tool_result`
/// blocks, Responses call outputs, or Chat Completions tool messages, as `Reply` writes them.
fn resultsSegment(segment: []const u8) bool {
    const prefixes = [_][]const u8{
        "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\"",
        "{\"type\":\"function_call_output\"",
        "{\"type\":\"custom_tool_call_output\"",
        "{\"role\":\"tool\"",
        "{\"type\":\"function_result\"",
    };
    for (prefixes) |prefix| if (std.mem.startsWith(u8, segment, prefix)) return true;
    return false;
}

/// A command's `price`, null when it is empty.
fn readPrice(text: []const u8) error{InvalidCommand}!?core.price.Price {
    if (text.len == 0) return null;
    return core.price.Price.parse(text) orelse error.InvalidCommand;
}

/// A summary call's tokens in the terms of a model call's.
fn summaryTokens(usage: compaction.Usage) messages.Usage {
    return .{
        .input_tokens = usage.input,
        .output_tokens = usage.output,
        .cache_read_tokens = usage.cache_read,
        .cache_write_tokens = usage.cache_write,
    };
}

fn contextOverflow(status: u16, body: []const u8) bool {
    if (status == 413) return true;
    if (status != 400) return false;
    const phrases = [_][]const u8{
        "context_length_exceeded", "exceeds the context window",
        "exceeded the context " ++
            "window",
        "maximum context length",  "maximum prompt length",
        "input is too long",       "prompt is too long",
        "too many input tokens",
        // Gemini's `generateContent` text: "The input token count (N) exceeds the maximum number
        // of tokens allowed (M)". The Interactions documents give none.
          "exceeds the maximum number of tokens",
    };
    for (phrases) |phrase| if (std.ascii.findIgnoreCase(body, phrase) != null) return true;
    return false;
}

/// What an image or a PDF counts in an estimate, whatever its size: about the 1,600 tokens of the
/// largest image the Messages API keeps at full size.
const media_tokens = 2000;

/// The token estimate of a text, UTF-16 code units divided by 4 and rounded up. Each byte that
/// starts a UTF-8 sequence is one unit, and a four-byte sequence is two. The base64 of an image or a
/// PDF counts `media_tokens`.
fn estimateTokens(bytes: []const u8) u64 {
    var tokens: u64 = 0;
    var units: u64 = 0;
    var rest = bytes;
    while (std.mem.find(u8, rest, "\"base64\",\"media_type\":\"")) |at| {
        const data = std.mem.findPos(u8, rest, at, "\"data\":\"") orelse break;
        const start = data + "\"data\":\"".len;
        const end = std.mem.findScalarPos(u8, rest, start, '"') orelse break;
        units += unitsOf(rest[0..start]);
        tokens += media_tokens;
        rest = rest[end..];
    }
    return tokens + (units + unitsOf(rest) + 3) / 4;
}

fn unitsOf(bytes: []const u8) u64 {
    var units: u64 = 0;
    for (bytes) |b| units += @as(u64, @intFromBool(b & 0xc0 != 0x80)) + @intFromBool(b >= 0xf0);
    return units;
}

noinline fn appendJsonString(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),
    text: []const u8,
) error{OutOfMemory}!void {
    try list.ensureUnusedCapacity(gpa, text.len * 6 + 2);
    var out: json.Out = .{ .buffer = list.allocatedSlice(), .len = @intCast(list.items.len) };
    out.string(text) catch unreachable;
    list.items.len = out.len;
}

const testing = std.testing;

/// A host for tests: records operations and events, and answers fetches with canned bodies.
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

/// Counts allocations so a test can assert none happen on the streaming path.
const Counting = struct {
    child: std.mem.Allocator,
    count: u32 = 0,

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
        };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.count += 1;
        return self.child.rawAlloc(len, alignment, ra);
    }
    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ra: usize,
    ) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) self.count += 1;
        return self.child.rawResize(memory, alignment, new_len, ra);
    }
    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ra: usize,
    ) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) self.count += 1;
        return self.child.rawRemap(memory, alignment, new_len, ra);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ra);
    }
};

/// A reply of `tokens` text deltas of "tok", as SSE.
fn longReply(gpa: std.mem.Allocator, tokens: u32) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(gpa);
    try body.appendSlice(
        gpa,
        "event: message_start\ndata: " ++
            "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":3}}}\n\n",
    );
    try body.appendSlice(
        gpa,
        "event: content_block_start\ndata: " ++
            "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\"," ++
            "\"text\":\"\"}}\n\n",
    );
    for (0..tokens) |_| try body.appendSlice(
        gpa,
        "event: content_block_delta\ndata: " ++
            "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"" ++
            "text\":\"tok\"}}\n\n",
    );
    try body.appendSlice(
        gpa,
        "event: content_block_stop\ndata: " ++
            "{\"type\":\"content_block_stop\",\"index\":0}\n\nevent: message_delta\ndata: " ++
            "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"o" ++
            "utput_tokens\":10000}}\n\nevent: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
    );
    return body.toOwnedSlice(gpa);
}

test "a streamed token allocates nothing once buffers have reached the reply's size" {
    const body = try longReply(testing.allocator, 10_000);
    defer testing.allocator.free(body);
    // The host's own bookkeeping uses an arena so only the engine's allocations are counted.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var host: TestHost = .{ .gpa = arena.allocator() };
    var counting: Counting = .{ .child = testing.allocator };
    const engine = try Engine.open(counting.allocator(), .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"warm\"}");
    try host.serve(engine, 200, body, 4096);
    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"measure\"}");
    _ = engine.poll(); // admission and the request write may allocate: history grows per turn
    const before = counting.count;
    // Stream all 10,000 tokens of the second reply. Only the final history append may allocate.
    const tokens_end = std.mem.lastIndexOf(u8, body, "event: content_block_stop").?;
    host.ops.clearRetainingCapacity();
    // Re-serve from the fetch the poll above issued.
    const fetch = engine.waiting;
    try engine.complete(fetch, 200, &.{});
    var offset: u32 = 0;
    while (offset < tokens_end) {
        const read = engine.waiting;
        const n = @min(4096, tokens_end - offset);
        try engine.complete(read, 0, body[offset..][0..n]);
        offset += n;
    }
    try testing.expectEqual(before, counting.count);
    // The first run emitted 10,004 events and the second 2 plus one delta per token.
    try testing.expectEqual(@as(u32, 10_004 + 2 + 10_000), host.events.items.len);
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
    // Found by `src/sim/engine.zig` (seed 63): the finished record stored the segments the model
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
        // The direct catalog's answers, as `src/workspace/workspace.zig` writes them.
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

test "a streamed Responses token allocates nothing once buffers have reached the reply's size" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try body.appendSlice(
        testing.allocator,
        "data: " ++
            "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"me" ++
            "ssage\",\"id\":\"m\"}}\n\n",
    );
    for (0..10_000) |_| try body.appendSlice(
        testing.allocator,
        "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"tok \"}\n\n",
    );
    const tokens_end = body.items.len;
    try body.appendSlice(
        testing.allocator,
        "data: " ++
            "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"mes" ++
            "sage\",\"id\":\"m\"}}\n\ndata: {\"type\":\"response.completed\",\"response\":{}}\n\n",
    );
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var host: TestHost = .{ .gpa = arena.allocator() };
    var counting: Counting = .{ .child = testing.allocator };
    const engine = try Engine.open(counting.allocator(), .{}, host.sink());
    defer engine.close();
    try engine.command("{\"type\":\"settings\",\"harness\":\"codex\",\"model\":\"custom-gpt\"}");
    try engine.command("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"warm\"}");
    try host.serve(engine, 200, body.items, 4096);
    try engine.command("{\"type\":\"send\",\"request_id\":\"r2\",\"text\":\"measure\"}");
    _ = engine.poll();
    const before = counting.count;
    try engine.complete(engine.waiting, 200, &.{});
    var offset: u32 = 0;
    while (offset < tokens_end) {
        const n = @min(4096, tokens_end - offset);
        try engine.complete(engine.waiting, 0, body.items[offset..][0..n]);
        offset += n;
    }
    try testing.expectEqual(before, counting.count);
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

test "a transcript keeps prompts, text, calls, results, and readable summaries, and nothing else" {
    const gpa = testing.allocator;
    const intro_end = "offered now.\n\n<transcript>\n";
    // Messages: a reminder, thinking with its signature, an image, and a system message drop,
    // and a compaction block's summary stays.
    const messages_history = [_][]const u8{
        "{\"role\":\"user\",\"content\":[{\"type\":\"compaction\",\"content\":\"Earlier work.\"}]}",
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"<system-reminder>\\nx\"}," ++
            "{\"type\":\"image\",\"source\":{}},{\"type\":\"text\",\"text\":\"look\"}]},{\"role\"" ++
            ":\"system\",\"content\":[{\"type\":\"text\",\"text\":\"# Environment\"}]}",
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"hmm\",\"sign" ++
            "ature\":\"sig\"},{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Read\",\"input\":" ++
            "{\"file_path\":\"/a\"}}]}",
        "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t1\",\"conte" ++
            "nt\":[{\"type\":\"text\",\"text\":\"missing\"}],\"is_error\":true}]}",
    };
    // Responses: developer items, the environment, reasoning, and an encrypted compaction drop.
    const responses_history = [_][]const u8{
        "{\"type\":\"compaction\",\"id\":\"c\",\"encrypted_content\":\"x\"},{\"type\":\"message\"" ++
            ",\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":\"rules\"}]},{\"t" ++
            "ype\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"<env" ++
            "ironment_context>\\n</environment_context>\"}]},{\"type\":\"message\",\"role\":\"user\"" ++
            ",\"content\":[{\"type\":\"input_text\",\"text\":\"patch it\"}]}",
        "{\"type\":\"reasoning\",\"encrypted_content\":\"e\"},{\"type\":\"custom_tool_call\",\"name\"" ++
            ":\"apply_patch\",\"input\":\"*** Begin Patch\"},{\"type\":\"custom_tool_call_output\",\"" ++
            "output\":\"ok\"},{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"o" ++
            "utput_text\",\"text\":\"Patched.\"}]}",
    };
    // Chat: the system message drops.
    const chat_history = [_][]const u8{
        "{\"role\":\"system\",\"content\":\"rules\"},{\"role\":\"user\",\"content\":\"run\"}",
        "{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"c1\",\"type\":\"func" ++
            "tion\",\"function\":{\"name\":\"shell\",\"arguments\":\"{}\"}}]},{\"role\":\"tool\",\"c" ++
            "ontent\":\"done\",\"tool_call_id\":\"c1\"}",
    };
    const Case = struct { protocol: transcript.Protocol, history: []const []const u8, entries: []const u8 };
    for ([_]Case{
        .{
            .protocol = .messages,
            .history = &messages_history,
            .entries = "Summary: Earlier work.\n\nUser: look\n\nTool call Read: {\"file_path\":\"/a\"}\n\n" ++
                "Tool error: missing\n\n",
        },
        .{
            .protocol = .responses,
            .history = &responses_history,
            .entries = "User: patch it\n\nTool call apply_patch: *** Begin Patch\n\nTool result: " ++
                "ok\n\nAssistant: Patched.\n\n",
        },
        .{
            .protocol = .chat,
            .history = &chat_history,
            .entries = "User: run\n\nTool call shell: {}\n\nTool result: done\n\n",
        },
    }) |case| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try transcript.write(gpa, &out, case.protocol, case.history, 1 << 20);
        const at = std.mem.indexOf(u8, out.items, intro_end).? + intro_end.len;
        try testing.expectEqualStrings(case.entries, out.items[at .. out.items.len - "</transcript>".len]);
    }

    // A result keeps its first and last 2,000 bytes, and a budget keeps the newest entries.
    var long: [5000]u8 = undefined;
    @memset(long[0..2000], 'a');
    @memset(long[2000..3000], 'b');
    @memset(long[3000..], 'c');
    var segment: std.ArrayList(u8) = .empty;
    defer segment.deinit(gpa);
    try segment.print(gpa, "{{\"role\":\"user\",\"content\":\"first\"}},{{\"role\":\"tool\",\"content\":\"{s}\"}}", .{long});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try transcript.write(gpa, &out, .chat, &.{segment.items}, 4040);
    try testing.expect(std.mem.indexOf(u8, out.items, " The 1 oldest entries are left out") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "User: first") == null);
    const kept = try std.mem.concat(gpa, u8, &.{
        "Tool result: ",
        long[0..2000],
        "\n[1000 bytes left out]\n",
        long[3000..],
        "\n\n</transcript>",
    });
    defer gpa.free(kept);
    try testing.expect(std.mem.endsWith(u8, out.items, kept));
}
