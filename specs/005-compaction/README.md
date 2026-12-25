# compaction

A session's context compaction. When the conversation nears the model's context window, a summary request replaces the older part of history with one summary message. The turn goes on from the summary and the messages after it.

`src/core/compaction.zig` is the pure `step`, and `Compaction.tla` is its model. The core decides when a compaction may start, where it cuts, and when its result replaces history. `src/engine.zig` builds the summary request, sends it as a model call, and swaps history segments when the core commits.

Status: approved by jxom on {{date:2026-11-18}}, with every recommendation below as written, and the `Stop` action on {{date:2026-12-07}}. A machine checks each law, and a change to a law reopens its spec, code, and mutations.

Reopened on {{date:2026-12-06}} for the codex and generic harnesses and overflow recovery. jxom approved C16, C17, and the new test of C9 on {{date:2026-12-06}}.

Reopened again on {{date:2026-12-06}} for a provider block across a model switch. jxom approved C18 and its three recommendations on {{date:2026-12-06}}.

## The behavior this core follows

- **The threshold.** On the claude harness the engine clamps a configured `auto_compact_token_limit` to the context window. Without one the threshold is the window less 33,000 reserved tokens, or 95% of a window of 33,000 tokens or fewer.
- **The window.** The window is 1,000,000 tokens for the 5.x Claude models and 200,000 for the rest. A session's `compaction.windowTokens` replaces the window, so 100,000 yields a limit of 67,000.
- **The codex threshold.** The codex harness compacts at 90% of the window, or at a set limit below it. Codex CLI rust-v0.174.0 does the same (`codex-rs/protocol/src/openai_models.rs:575-586`).
- **The generic threshold.** The generic harness compacts at a set limit within the window, or else at 80% of it.
- **Their windows.** The codex and generic harnesses compact only when the host names a window, since the engine holds no catalog for their models.
- **The estimate.** After each reply the turn sets its estimate to the reply's input, cache read, cache write, and output tokens. It adds an estimate of the tool results appended after the reply. The estimate of text is UTF-16 code units divided by 4, rounded up.
- **When automatic compaction starts.** Before the first call, when the estimate plus the new prompt reaches the threshold. Then at each later round's head, after the last round's tool results joined history, before the next model call. So no compaction starts inside a tool batch or on an empty history.
- **Recovery compactions.** On every harness, a request the provider refuses as too large compacts by the local summary. The engine then sends it again once (C9, C17).
- **What a refusal is.** A refusal is a 413, or a 400 whose body holds one of the overflow phrases `contextOverflow` in `src/engine.zig` matches. A Responses `response.failed` with code `context_length_exceeded` is one too.
- **A second refusal.** A second refusal in the turn fails it with the refusal's text. A Messages reply that stops with `model_context_window_exceeded` ends the turn as `length` and does not recover.
- **The cap on repeats.** No automatic compaction starts right after any compaction until the next reply. None starts either once two automatic compactions came less than three rounds apart, until three rounds pass. A manual compaction resets the count to 0, and a recovery sets it to 1.
- **The codex summary request.** The codex harness first asks the Responses API for its compaction item. Codex CLI does so for a provider with `remote_compaction` (`codex-rs/core/src/tasks/compact.rs:64`). The request sends the history before the cut, then a `compaction_trigger` item, with the header `x-codex-beta-features: remote_compaction_v2`.
- **The codex block.** A reply with exactly one `compaction` item becomes the head of history. The session's context and the user prompts that fit 64,000 tokens come before it.
- **The codex fallback.** Anything else falls back to Codex's local prompt, `codex/compact-prompt.md`, sent as the last user message with no tools (C16). Its text follows `codex/summary-prefix.md`, after the prompts that fit 20,000 tokens.
- **The generic summary request.** The generic harness sends its compaction notes request over the history before the cut (`src/summary.zig`). The reply's text becomes one `<compacted_conversation>` user message. It must stop with `stop`, call no tools, and hold non-empty text.
- **The claude summary request.** For a Claude model of the claude harness, the turn first asks the API to summarize. The request carries `compaction: {"type":"summarize"}`. A reply with a `compaction` block and stop reason `compaction` becomes the new first user message. `tests/fixtures/anthropic/compact.json` is that exchange.
- **The summary prompt.** A refusal, or any other model, falls back to a prompt. The prompt path sends the history before the cut with placeholders in place of media, then `compact.md` as the last user message. The request declares tools and disables them.
- **The summary reply.** If the reply calls tools, the engine asks again with text forced. The reply must end with `end_turn` and hold non-empty text. The summary drops the `<analysis>` block and turns `<summary>` into `Summary:`.
- **How history changes.** In the middle of a turn, the current round stays verbatim after the summary. That round is the part from the last assistant message on, which holds the round's tool calls and results.
- **A turn's start.** Before a turn's first call nothing stays, and the new prompt follows the summary.
- **One commit.** The engine replaces history at one commit, only after the summary arrived.
- **Failure and cancel.** A failed provider block falls back to the local summary over the same cut (C16). A failed local summary, or a cancel, fails the turn. History keeps its messages, since the swap never ran.
- **A summary request that overflows.** When the provider refuses a local summary request for its size, the engine drops the oldest segment before the cut, with that segment's results, and asks again, as Codex CLI's `remove_first_item` does (`codex-rs/core/src/compact.rs`, rust-v0.174.0). With one segment left, the refusal fails the compaction. The core sees none of it, since the cut stays.
- **A summary that does not shrink (C19).** The codex and generic summaries keep user messages, and the generic one keeps final replies verbatim, so a cut with only prompts before it yields a summary larger than what it replaces. The engine compares the estimates, and the core discards such a summary in an automatic compaction, or fails a recovery or manual one, instead of retrying the same overflow.
- **A codex switch.** A block belongs to the model that wrote it. Codex CLI compacts with the previous model before a turn whose model declares another compaction hash (`maybe_run_previous_model_inline_compact`, `codex-rs/core/src/session/turn.rs` at rust-v0.174.0).
- **Its compaction.** The codex harness does the same before the turn's first call (C18). The summary request names the block's model, with metadata reason `comp_hash_changed`. Its result belongs to the new model, as Codex's comment says: "the current model owns its replacement".
- **Which hashes.** `codex.compHash` holds `comp_hash` from `codex-rs/models-manager/models.json`: `2911` for `gpt-5.5` and `3000` for the rest. A model without a hash never compacts for a switch, as Codex decides.
- **A claude switch.** The claude harness sends another model's `compaction` block as text after Claude Code's `COMPACT_CONTINUED`, without the compaction beta. History keeps the block.
- **The writer survives a restart.** The summary result records the block's model, and a resume reads it back. A block from a journal written before C18 has no model, and every model reads it.
- **Manual compaction.** A `compact` command compacts an idle session and returns `Busy` otherwise, so `Session.compact` returns `busy` while a request waits in the queue or runs.
- **Steers.** The loop head reads pending steers before it checks the threshold. A steer read at a compacting round boundary rides the request after the summary (C11). zeptos's recorded requests in `tests/golden/claude-tui-compact-steer` cover a steer typed during a tool round past the limit.
- **The session log.** The summary call is a durable model step, so a stored summary replays after a crash. A manual compaction is its own turn of one step.
- **Events.** Three of the wire format's kinds are compaction. `model.compaction.started` carries `after_model_call_index`, `active_context_tokens`, and `auto_compact_token_limit`. `model.compaction.completed` carries the index, attempt, status, and the summary's `usage`. `model.compaction.failed` carries the index and `error`.

## The model

History is a sequence of abstract messages, with at most one summary or provider block at its head. The others are user prompts, assistant replies with up to `MaxCalls` tool calls, tool results, and steers.

A turn alternates model calls and tool batches as `specs/001-turn` does, and each reply adds an amount of tokens to the estimate. At a step boundary with the estimate at or above `Limit`, and the cap not holding it back, the core starts a compaction.

The core picks a cut and sends a summary call, whose reply may succeed, fail, or meet a cancel. The commit replaces the messages before the cut with one summary. Overflow may refuse any request as too large, which starts a recovery compaction.

With `Provider` on, a compaction outside a recovery asks the provider for its block first. With `Switches` on, the host switches between turns to a model that cannot read the block at history's head. The next boundary then compacts before any model call.

The journal stores each step's intent and result as `specs/006-journal` does. Every call acts once the journal holds the records before it. A resume after a crash is the engine's, which rebuilds history from the journal (`specs/006-journal` J5, J6), so the model has no crash.

The world stops calling tools by the `MaxSteps`-th reply of a turn, so every turn can end.

Every config but `compaction-tight.cfg` sets `Provider` and `Switches`. `compaction.cfg` checks five messages, batches of up to two calls, a limit of three, and four calls per turn. It also checks two turns, the cap at two compactions per three rounds, overflow on, and one steer.

The lab also walks `compaction-tight.cfg`, with three messages, batches of one call, and no overflow or steer. It also walks `compaction-wide.cfg`, with seven messages, batches of three calls, and two calls per turn. That config adds overflow, a steer, and manual compaction between turns.

## Laws

- **C1. A compaction starts only at a step boundary of a non-empty history: no model call in flight, every tool call of the last reply answered.** Inv `StartsAtBoundary`. Mutation `spec:start_mid_batch`, `code:start_mid_batch`. Test `lab:compaction`.
- **C2. The request after a compaction contains the summary and every later message, in order.** Inv `SummaryThenLater`. Mutation `spec:drop_kept`, `code:drop_kept`, and `spec:reorder_kept`, `code:reorder_kept`. Test `scenario:compact-auto`.
- **C3. The cut never separates a tool call from its result: the kept part starts at a user message or the reply whose results it keeps.** Inv `CutKeepsPairs`. Mutation `spec:split_pair`, `code:split_pair`, and `code:count_each_result`. Test `scenario:compact-auto`.
- **C4. A compaction that fails or ends cancelled leaves every history message unchanged.** Inv `FailureKeepsHistory`. Mutation `spec:replace_before_summary`, `code:replace_before_summary`. Test `scenario:compact-refused`.
- **C7. A compaction runs at most once per trigger: after one, no automatic compaction starts before the next model reply.** Inv `OncePerTrigger`. Mutation `spec:compact_twice`, `code:compact_twice`. Test `lab:compaction`.
- **C8. Automatic compactions less than three rounds apart come at most two in a row.** Inv `RapidCompactionsCapped`. Mutation `spec:no_rapid_cap`, `code:no_rapid_cap`. Test `scenario:compact-rapid`.
- **C9. A turn recovers from a context overflow at most once, and a second overflow fails it.** Inv `RecoveryOnce`. Mutation `spec:recover_twice`, `code:recover_twice`. Test `scenario:codex-overflow-twice`.
- **C10. No model call goes out with the estimate at or above the threshold unless C7 or C8 holds compaction back. The threshold never exceeds the context window.** Inv `CompactsWhenDue`. Mutation `spec:skip_due`, `code:skip_due`, and `code:reserve_off_by_one`. Test `scenario:compact-due`.
- **C11. A steer read at the boundary where a compaction runs reaches the model after the summary.** Inv `SteerSurvivesCompaction`. Mutation `spec:drop_steer`, `code:drop_steer`. Test `scenario:compact-steer`.
- **C15. Every compaction that starts ends committed, failed, or cancelled.** Property `CompactionEnds` under weak fairness of the summary reply and the store. Mutation `spec:stuck_summarizing`, `code:stuck_summarizing`. Test `scenario:compact-auto`.
- **C16. A failed provider block falls back to the local summary over the same cut. Only a failed local summary fails the turn.** Inv `FallbackOnFailure`. Mutation `spec:no_fallback`, `code:no_fallback`. Test `scenario:codex-compact-fallback`.
- **C17. A recovery compaction asks for the local summary, never the provider's block.** Inv `RecoveryLocal`. Mutation `spec:recovery_asks_provider`, `code:recovery_asks_provider`. Test `scenario:codex-overflow`.
- **C18. No model call sends a block at history's head that its model cannot read, so a switch compacts first.** Inv `ReadableHead`. Mutation `spec:skip_switch`, `code:skip_switch`. Test `scenario:codex-switch-compaction`.
- **C19. A local summary outside a switch replaces history only when it is smaller than the messages it replaces. Otherwise an automatic compaction goes on with history whole, and a recovery or manual one fails.** Inv `CommitShrinks`. Mutation `spec:commit_any`, `code:always_shrinks`. Test `scenario:generic-overflow`.

Seven witnesses show the design config is not vacuous. A compaction in the middle of a turn keeps the round it cut at (`WitnessKeptRound`). A failed summary leaves the turn failed and history whole (`WitnessFailedSummary`).

The cap holds a due compaction back (`WitnessCapHolds`), and a steer arrives during a compaction (`WitnessSteerAfterSummary`). A provider block commits (`WitnessBlock`), and a failed block falls back (`WitnessFallback`). A switch compacts before the turn's first call (`WitnessSwitch`).

## What the engine and the host do with it

- **History segments.** History is a list of owned segments (`src/engine.zig`, `history`). A commit frees the segments before the cut and puts one summary segment in their place. So compaction bounds memory, which `request_bytes` bounds today.
- **The summary call is a model call.** It runs `core.retry` like any call and stores a journal step, so J3, J5, and J6 apply to it. A new `Kind` value `compact` names it.
- **Its digest and result.** Its input digest covers the segments before the cut and the cut. Its result payload holds the summary, the cut, and the reply's usage. A resume applies a compaction when it reads that result, so one stored record switches history.
- **Manual compaction as a turn.** A manual compaction is a turn of one `compact` step and a finished record (J7).
- **The turn core.** A summary call is not a round of `specs/001-turn`: it does not advance `model_call_index`.
- **Settings and commands.** `settings` gains `context_window_tokens` and `auto_compact_token_limit`, and the host supplies them from its catalog. A `compact` command compacts an idle session and returns `Busy` otherwise.
- **Events.** The engine emits `model.compaction.started`, `completed`, and `failed` without durations, since the engine reads no clock. `run.completed` reports cache read and cache write tokens beside input and output, which `tookReply` drops today (`src/engine.zig`, `self.usage`), and counts the summary calls of the run.
- **The store keeps growing.** J1 keeps every record, so a resume reads the records before the last compaction too. Trimming a host's store is not this packet's.

## Design choices

- **Steers survive a compaction (C11).** A steer read at a compacting round boundary follows the kept messages.
- **Summary usage goes to the host.** zeptos sends the summary's usage on `completed`, and a host sums it. On {{date:2026-11-25}} jxom dropped C12 and C13 with the core's usage totals, which no host read.
- **A strict failure (C4).** zeptos changes history only at the commit.
- **One record commits.** zeptos stores a summary step whose result is the commit, and a resume rebuilds history from it. On {{date:2026-11-25}} jxom dropped C5 and C6 with the core's `fold`, which no host called. The engine's resume and `specs/006-journal` J5 and J6 keep that behavior.
- **No durations.** Events leave out `duration_ns`, `time_to_first_event_ns`, and `time_to_first_output_ns`.
- **No lifecycle hooks.** No hook runs around a compaction, and the model has none.

## Decisions (jxom, {{date:2026-11-18}})

jxom approved every recommendation as written. Each question and the decision:

- **Manual compaction while a request runs.** Cancelling running turns would let it compact at once. Decision: return `Busy` without compacting, since cancelling user work to compact loses it.
- **A failed automatic compaction.** The request may still fit under the window, so the turn could go on uncompacted. Decision: fail the turn.
- **The summary path.** The API can summarize for Claude models, and the `compact.md` prompt works for any model. The recorded fixture covers only the API path. Decision: the claude harness asks the API first and falls back to the prompt, and other harnesses use the prompt path.
- **Prompt paths without an oracle.** The codex harness's own prompt and the generic and plain harnesses have no oracle exchange yet.
- **What stays after the summary.** The summary could keep up to four newest turns verbatim. Decision: keep the current round in the middle of a turn and nothing at a turn's start, which C3 then checks.
- **Steers at a compacting boundary.** Decision: keep them (C11), as zeptos's recorded requests in `tests/golden/claude-tui-compact-steer` show.
- **The step limit.** Decision: the summary call does not count toward L4. On {{date:2026-11-25}} jxom dropped L4 with the turn's step limit, which no host set.
- **The cap's numbers.** Decision: two automatic compactions less than three rounds apart, fixed, not a setting.
- **Where the threshold comes from.** The engine holds no model catalog. Decision: the host sets `context_window_tokens` and `auto_compact_token_limit`, and with neither set the engine uses its per-model defaults for Claude and compacts nothing for other models.
- **Cost in the engine.** A per-model price table in the engine could estimate cost. Decision: the engine reports tokens, and a host prices them. On {{date:2026-11-22}} jxom dropped C14 with the cost total, so usage is tokens only.
- **Reading the store at resume.** Decision: a resume reads every record, as J1 and J2 require, and applies each compaction in order.

## Decisions (jxom, {{date:2026-12-06}})

- **Fallback after a failed block (C16).** Codex CLI fails the turn when its remote compaction fails. Decision: fall back to the local summary, since a local summary still fits the window.
- **Recovery asks locally (C17).** Codex CLI compacts remotely on `context_length_exceeded` too. Decision: ask locally, since the provider just refused a request of that size.
- **What stays after a codex summary.** Codex CLI keeps the user prompts only and drops the current round. Decision: keep the round, as C2 and C3 require on every harness, and the prompts that fit Codex's budget before the summary.
- **A provider block across a model switch.** An encrypted block belongs to the model that wrote it. Nothing compacts on a switch yet. Decision: leave it to a later change.
- **Provider compaction on the generic harness.** Decision: the generic harness uses its own notes only, until a provider reports the capability.

## Decisions on C18 (jxom, {{date:2026-12-06}})

jxom asked to handle a provider block across a model switch, then approved C18 and each recommendation as written:

- **The claude harness.** No oracle decides whether a Claude model reads another's block. Compacting again costs a call, and the text costs nothing. Decision: send the text.
- **A failed switch compaction.** Codex CLI asks the current model again. zeptos asks the block's model for the local summary (C16). Decision: keep C16.
- **A smaller window.** Codex CLI also compacts on a switch to a smaller window that history overfills. zeptos sets one window per session. Decision: leave it out for now.

## Decisions on C19 (jxom, {{date:2026-12-06}})

jxom approved C19 as written: a local summary outside a switch replaces history only when it is smaller, an automatic compaction goes on with history whole, and a recovery or manual compaction fails. A summary request the provider refuses for its size drops its oldest segment and asks again, as Codex CLI does.
