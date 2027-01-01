# 005. Compaction

**Compaction replaces the older part of a session's history with a summary.
It keeps the next request inside the model's context window without a break in the turn.**

## Motivation

Every model call sends the whole history, and the model accepts a fixed number of tokens. A long turn
therefore reaches a request that the provider refuses. The session must shorten its history before
that point.

Not every cut is valid. A provider rejects a tool result without its call. A steer that arrives
during the cut must not disappear. The summary comes from a model call, which can fail, overflow or
return more text than it replaces.

## Design

### History and its unit

**History** is the list of messages that the next request sends. Its unit is the **segment**, one
owned entry of the engine's list. A prompt, a reply, a steer and a notice are one segment each. All
results of one tool batch share a segment, since they join history together.

The current **round** starts at the last reply, or at the prompt before a turn's first reply. The
**cut** $c$ is the number of segments before the round. A compaction summarizes those and keeps the
rest word for word.

```text
index     0        1         2          3          4         5
before  [prompt] [reply 1] [results] | [reply 2] [results] [notice]
         \________ summarized ______/   \______ the round ________/
                                     ^
                                  cut c = 3

after   [summary] [reply 2] [results] [notice] [steer]
         index 0   \____ kept unchanged _____/   read at the boundary
```

The cut always falls before a reply or a prompt, so each reply stays with its results.

### States

The [core](../../src/core/compaction/compaction.blood) keeps the shape of history in 56 bytes: its length, the
start of the round, the token estimate and a few counters. The engine owns the segments.

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> tools: prompt
    tools --> call: boundary, nothing due
    call --> tools: reply, then results
    tools --> compacting: boundary, due or switched
    call --> compacting: provider refused the size
    idle --> compacting: manual
    compacting --> compacting: block failed, ask locally
    compacting --> tools: commit or discard
    compacting --> idle: failed, cancelled or manual done
    tools --> idle: turn ended
    call --> idle: turn ended
```

A **boundary** is the point before a model call where no call is in flight and every tool call has
its result. Automatic compaction starts only there.

### The estimate

The engine has no tokenizer. It corrects an estimate with the counts that the provider returns. For
a text $s$ with $u(s)$ UTF-16 code units, the engine counts

$$
\varepsilon(s) = \left\lceil \frac{u(s)}{4} \right\rceil .
$$

A reply sets the estimate $e$ of the next request to its own usage: input, cache reads, cache writes
and output, each token once. Messages counts cached tokens beside the input, and the Responses API and
Chat Completions count them in it. The engine then adds $\varepsilon$ of each segment that joins after
it. The guess covers only the text since the last reply, and the next reply replaces it.

### The threshold

A compaction is **due** when $e \ge T$ at a boundary. The threshold $T$ follows from the context
window $W$, an optional limit $L$ and the harness:

| Harness | $L$ is set | $L$ is not set |
| --- | --- | --- |
| Claude, plain | $\min(L, W)$ | $W - 33{,}000$ if $W > 33{,}000$, else $\lfloor 95W/100 \rfloor$ |
| Codex, Gemini | $\min(L, \lfloor 9W/10 \rfloor)$ | $\lfloor 9W/10 \rfloor$ |
| Generic | $\min(L, W)$ | $\lfloor 80W/100 \rfloor$ |

Every entry is at most $W$, as C10 requires. The first two rows follow Claude Code and Codex CLI. The
gemini harness takes the second by zeptos's choice, since Google publishes no threshold. The generic
harness keeps more free, since the engine has no output limit for its models.

The first row jumps at its own edge. A window of 33,000 tokens yields 31,350, and one of 33,001
yields 1. A host should not name a window near that size.

A host sets $W$ with `windowTokens`, or `window_tokens` in Zig. Without it, only the Claude harness
has a window: 1,000,000 tokens for nine named models and 200,000 for the rest. Their thresholds are
967,000 and 167,000.

Other harnesses without a window compact only on a refusal, a switch or a command. The engine's
settings also accept $L$ as `auto_compact_token_limit`, which no binding exposes. With $L$ and no
window, $T = L$.

### The summary

A **block** is a summary that the provider writes, sometimes in an encrypted form. A **local
summary** is text that the model writes for a prompt of the harness. A compaction asks for a block
when the provider offers one, and otherwise for a local summary.

| Harness | Block | Local summary | Kept from before the cut |
| --- | --- | --- | --- |
| Claude | Known Claude models | `compact.md` | Nothing |
| Plain | None | `compact.md` | Nothing |
| Codex | Always | `compact-prompt.md` | The newest user prompts: 64,000 tokens with a block, 20,000 without |
| Gemini | None | `gemini/compact.md` | The newest user prompts: 20,000 tokens |
| Generic | None | Notes request in [summary.blood](../../src/reply/summary.blood) | Every user message and final reply |

A local summary must end normally and hold text. The Claude and plain harnesses disable the tools
and ask once more if the reply calls one. They remove its `<analysis>` part. The gemini harness sends
`tool_choice` `none`, and a reply that calls a tool anyway fails. Codex replaces an empty
summary with `(no summary available)`.

The generic request reads at most 256 turns and 1,024 tool calls. A longer history fails the
compaction.

The codex and gemini budget runs from the newest prompt back. The first prompt that does not fit ends it, so an
older and shorter one is dropped too.

A block that fails leads to a local summary over the same cut. If a Claude refusal names compaction,
or a reply holds no block, the session asks for no more blocks.

### The commit

History changes in one step, after the summary arrived. Until then a failure or a cancel leaves every
segment in place. The engine then replaces the $c$ segments with one, and adds the steers it read at
the boundary. The call that was due goes out next.

A summary must also earn its place. Let $S$ be the summary and $h_i$ the segments. A local summary
commits only if

$$
\varepsilon(S) < \sum_{i < c} \varepsilon(h_i) .
$$

The rest of the request is the same on both paths, so this holds exactly when the estimate of the
next request falls. An automatic compaction **discards** any other summary and goes on with history
whole. A manual or recovery compaction fails.

Two kinds are exempt. The bytes of a block do not show its tokens, and a switch must replace a block
that the new model cannot read.

After a commit no reply has counted the new history. With $O$ the bytes of the last request outside
history and $p_j$ the steers, the estimate is

$$
e' = \varepsilon(S) + \left\lfloor \frac{O}{4} \right\rfloor +
\sum_{i \ge c} \varepsilon(h_i) + \sum_j \varepsilon(p_j) .
$$

A smaller history can still be over the threshold. The call goes out anyway, and a refusal by the
provider starts the recovery below.

### Limits on repeats

A round larger than $T$ would make every boundary due, so two rules stop the loop. After a compaction,
none starts automatically before the next reply. After two automatic compactions fewer than three
replies apart, the next one waits until three replies passed.

Let $m$ be the automatic commits in $n$ replies, with no other kind between them. Two successive gaps
cannot both be shorter than three replies, and no gap is zero. Any two successive gaps therefore
total at least four replies, and

$$
m \le \frac{n + 3}{2} .
$$

A recovery counts as the first of the two. A manual or switch compaction resets the count, and so
does a restart. A discard does not count, so a session whose summaries never shrink can ask for one
after every reply.

### Recovery from a refusal

An estimate can be wrong, and a host may name no window. A provider then refuses the request for its
size. The engine recognizes a status 413, a status 400 with one of eight known phrases, and the
Responses code `context_length_exceeded`. It refuses a request past its own `request_bytes`, 32 MiB
by default, the same way: images and PDFs fill that long before their tokens reach a threshold.

A **recovery** compacts by a local summary and sends the request again. It asks for no block, since
the provider refused a request of that size. Each turn recovers once. The second refusal fails the
turn with the provider's text, as does a refusal with nothing before the cut.

The summary request can itself be too large. The engine then drops its oldest segment, together with
the results that follow a reply, and asks again. That takes at most $c$ attempts, and the last
refusal fails the compaction. The dropped segment can be an earlier summary.

A Messages reply that stops with `model_context_window_exceeded` fails the turn without a recovery.

### Model switches

A block belongs to the model that wrote it, and another model may not read it. Codex models declare a
compaction hash. If the hashes of the writer and the new model differ, the next turn compacts before
its first call. The writer summarizes, and the new model owns the result.

A model of another vendor whose API ignores a block, such as DeepSeek's, has no hash. A switch to one
always compacts first, and its own summaries are text. Any other model without a hash never triggers
this, and neither does the Claude harness. It sends the text of a foreign block, and history keeps
the block for its own model. A switch to another harness turns the whole history into a transcript,
which later compactions treat as a summary.

### Manual compaction

The `compact` command summarizes the whole history between requests and keeps no round. It returns
`busy` while a request runs or waits. With nothing except an earlier summary in history, it changes
nothing and reports `compacted`.

### Journal, events and memory

A summary call is a journal step of kind `compact`. Its result holds the cut, the usage and the new
segment, so one record commits it. A restart applies the stored result, or asks again if none exists.
It skips the record of a discarded summary. The [journal chapter](../006-journal/README.md) owns that
replay.

A resumed turn repeats the choice that its log holds at each boundary: a model call or a summary. The
estimate that made the choice is not stored, and the host may have changed the window since. A stored
summary also keeps its kind, so the size rule applies to a local one again.

The session emits `model.compaction.started`, `model.compaction.completed` and
`model.compaction.failed`. The completed event carries the token usage, which also counts toward the
run. No event carries a duration, since the engine reads no clock. Summary calls do not count toward
the turn's cap on model calls.

A commit frees the segments it replaces, so compaction also bounds the memory of a session. The
journal keeps its earlier records until a checkpoint replaces them.

## Laws and invariants

`C` names the laws of **compaction**. C15 promises progress, and the rest are invariants. Five numbers
are retired. C5 and C6 covered replay, which J5 and J6 of the journal now state. C12 to C14 covered
totals of usage and cost.

- **C1. A compaction starts only at a step boundary of a non-empty history: no model call in flight, every tool call of the last reply answered.** Inv `StartsAtBoundary`. Mutation `spec:start_mid_batch`, `code:start_mid_batch`. Test `lab:compaction`.
- **C2. The request after a compaction contains the summary and every later message, in order.** Inv `SummaryThenLater`. Mutation `spec:drop_kept`, `code:drop_kept`, and `spec:reorder_kept`, `code:reorder_kept`. Test `scenario:compact-auto`.
- **C3. The cut never separates a tool call from its result: the kept part starts at a user message or the reply whose results it keeps.** Inv `CutKeepsPairs`. Mutation `spec:split_pair`, `code:split_pair`, and `code:count_each_result`. Test `scenario:compact-auto`.
- **C4. A compaction that fails or ends cancelled leaves every history message unchanged.** Inv `FailureKeepsHistory`. Mutation `spec:replace_before_summary`, `code:replace_before_summary`. Test `scenario:compact-refused`.
- **C7. A compaction runs at most once per trigger: after one, no automatic compaction starts before the next model reply.** Inv `OncePerTrigger`. Mutation `spec:compact_twice`, `code:compact_twice`, and `spec:discard_rearms`, `code:discard_not_fresh`. Test `scenario:compact-discard`.
- **C8. Automatic compactions less than three rounds apart come at most two in a row.** Inv `RapidCompactionsCapped`. Mutation `spec:no_rapid_cap`, `code:no_rapid_cap`. Test `scenario:compact-rapid`.
- **C9. A turn recovers from a context overflow at most once, and a second overflow fails it.** Inv `RecoveryOnce`. Mutation `spec:recover_twice`, `code:recover_twice`. Test `scenario:codex-overflow-twice`.
- **C10. No model call goes out with the estimate at or above the threshold unless C7 or C8 holds compaction back, or nothing but an earlier summary lies before the cut. The threshold never exceeds the context window.** Inv `CompactsWhenDue`. Mutation `spec:skip_due`, `code:skip_due`, and `code:reserve_off_by_one`. Test `scenario:compact-due`.
- **C11. A steer read at the boundary where a compaction runs reaches the model after the summary.** Inv `SteerSurvivesCompaction`. Mutation `spec:drop_steer`, `code:drop_steer`. Test `scenario:compact-steer`.
- **C15. Every compaction that starts ends committed, failed, or cancelled.** Property `CompactionEnds` under weak fairness of the summary reply and the store. Mutation `spec:stuck_summarizing`, `code:stuck_summarizing`. Test `scenario:compact-auto`.
- **C16. A failed provider block falls back to the local summary over the same cut. Only a failed local summary fails the turn.** Inv `FallbackOnFailure`. Mutation `spec:no_fallback`, `code:no_fallback`. Test `scenario:codex-compact-fallback`.
- **C17. A recovery compaction asks for the local summary, never the provider's block.** Inv `RecoveryLocal`. Mutation `spec:recovery_asks_provider`, `code:recovery_asks_provider`. Test `scenario:codex-overflow`.
- **C18. No model call sends a block at history's head that its model cannot read, so a switch compacts first.** Inv `ReadableHead`. Mutation `spec:skip_switch`, `code:skip_switch`, `code:logged_switch_forgotten`. Test `scenario:codex-switch-compaction`, `scenario:codex-switch-restart`.
- **C19. A local summary outside a switch replaces history only when it is smaller than the messages it replaces. Otherwise an automatic compaction goes on with history whole, and a recovery or manual one fails.** Inv `CommitShrinks`. Mutation `spec:commit_any`, `code:always_shrinks`, and `code:replayed_fallback_commits`. Test `scenario:generic-overflow`.
- **C20. The results of a reply come right after it, whether the reply was cut off, its turn failed or its turn was cancelled. No other message holds results.** Inv `ResultsFollowCalls`. Mutation `spec:stop_mid_batch`, `code:unrun_calls_unanswered`. Test `scenario:tool-unrun`.

C15 assumes that every summary call returns and that the store acknowledges every record. The model
states this as weak fairness of `SummaryOk`, `SummaryNoShrink` and `Land`. The
[retry chapter](../003-retry/README.md) bounds the calls.

## Alternatives

**Cut at a token budget.** Codex CLI keeps the newest prompts within a budget and drops the current
round. The model then repeats tool calls whose results it lost. A cut at the round keeps them. It
costs a longer request.

**Fail when a provider block fails.** Codex CLI ends the turn when its remote compaction fails. A
local summary needs only an ordinary model call, so zeptos tries that before it fails the turn.

**Ask for a block during recovery.** Codex CLI does so. The provider already refused that history, and
a block request sends it again.

**Continue without a summary when an automatic compaction fails.** The next request may still fit,
since the threshold lies below the window. The turn would then hide a fault that returns at each
boundary.

**Accept every summary.** The generic summary repeats all prompts and replies, so it can exceed what
it replaces. A recovery would then send a request no smaller than the one refused.

**Compact Claude sessions on a model switch.** Another summary call costs tokens. The block already
holds readable text, which costs no call.

**Cancel the running request for a manual compaction.** The command would never return `busy`. It
would also discard work that the user asked for.

## Verification

[Compaction.tla](tla/Compaction.tla) models a history of abstract messages. The world replies with
tool calls, refuses requests, steers, adds notices, fails summaries and switches models.

| Config | Bounds | Distinct states |
| --- | --- | --- |
| `compaction` | 5 messages, 2 calls per reply, limit 3, 4 replies, 2 turns | 84,815 |
| `compaction-tight` | 3 messages, 1 call, limit 3, 3 replies, 2 turns, no options | 234 |
| `compaction-wide` | 7 messages, 3 calls, limit 3, 2 replies, 2 turns, manual | 370,982 |
| `compaction-deep`, deep | As `compaction-wide` with 3 turns | 1,947,529 |

All except `compaction-tight` include refusals, blocks, switches, one steer and one notice. TLC finds
no violation in any row. Seventeen planted faults in the model each violate their law. Nine witnesses
show that the model reaches the paths that the laws describe.

The [lab](../../tests/labs/compaction/walk.blood) walks the core along every edge of the first three
graphs and rebuilds history from its plans. Of 18 planted faults in the core, 17 fail the lab. The
last one changes the threshold formula, which the lab does not call. All except one fail a scenario:
no host starts a compaction inside a batch. Three more faults, in the engine, leave the calls of a
cut-off reply without results, ask for a logged summary by the wrong settings, and forget the switch
that a logged summary answered.

[Compaction.lean](lean/Compaction.lean) proves C1 to C4, C7 to C11 and C15 to C20 for every history,
every limit and every run. It also proves bounds that no law states:

- With $n$ replies, a session commits at most $(n + 3) / 2$ automatic compactions, and four replies reach three.
- Each compaction asks for a summary at most twice, first the provider and then the model.
- Summaries that never shrink history cost at most one call for each reply.
- The threshold formulas round once and fit a `u64` for every window that does.

The proof speaks about a Lean copy of `step`, `threshold` and `pack`. The
[differential lab](../../tests/labs/compaction/model.blood) gives 5,000 seeded sessions, 1,692
thresholds and every cut of 12 messages to the copy and to the core. It requires equal states and
plans. Twenty-three planted faults in the copy each break a proof.

[TraceCompaction.tla](tla/TraceCompaction.tla) reads the events that the real engine sent in the
scenarios and the engine simulation. It accepts a session only if they are a behavior of the model.
Three planted faults in the engine fail this check. Two leave a segment uncounted, and one changes how
the core asks for a summary without an event.

The model leaves these parts out:

- **Tokens.** Each message counts as one. The proof covers the formulas, and scenarios check the estimate that the engine feeds them. The trace check omits C10 and C19 for the same reason.
- **The window.** The model assumes that the limit fits the window, which the proof shows.
- **The trimmed summary request.** The scenarios `compact-summary-trimmed` and `compact-summary-trimmed-hook` cover it.
- **A crash.** Scenarios that fail a store and resume cover it, such as `compact-auto-resume`.
- **The quality of a summary.** No check states that the text holds what the model needs.

```sh
# Model-check the chapter, walk its lab and plant its bugs.
zig build spec lab trace mutate -Dpackets=compaction -Dtla2tools="$TLA2TOOLS_JAR"

# Check the Lean proof, compare its model with the core and plant bugs in both.
zig build proofs -Dpackets=compaction -Dlean="$LEAN"

# Run each planted bug against the scenario its law names.
zig build mutants -Dpackets=compaction

# Record engine traces and check them against the model.
zig build traces -Dpackets=compaction -Dtla2tools="$TLA2TOOLS_JAR"
```

## References

- [Core](../../src/core/compaction/compaction.blood): `State`, `Event`, `Plan`, `step`, `threshold`, `shrinks`, `pack`
- [Engine](../../src/engine): `compact_threshold`, `start_summary`, `commit_summary`, `summary_estimate`, `trim_summary`, `is_overflow`
- [Claude harness](../../src/core/harness/claude/models.blood): `default_window`, `known_model`. Codex harness: [models](../../src/core/harness/codex/models.blood) with `comp_hash`, and [requests](../../src/core/harness/codex/body.blood) with `push_summary`
- [Turns](../001-turn/README.md), [retries](../003-retry/README.md), [prompt queue](../004-queue/README.md) and [journal](../006-journal/README.md)
- [Model verdicts](tla/check.tsv), planted bugs [in the core](tla/mutations.json) and [in the proof](lean/mutations.json), and [engine faults](../../tests/traces/mutations.json)

jxom approved the first laws on 2026-11-18, C16 to C19 with the test of C9 on 2026-12-06, and C20
with the exception in C10 on 2026-12-25. A change to a law reopens its model, its code and its
planted bugs.

### Prior art

- [Claude API, compaction on demand](https://platform.claude.com/docs/en/build-with-claude/compaction-on-demand) returns a block that replaces the messages it covers, and no block when the call ends in another way. That case leads to the local summary.
- [Claude API, tool results](https://platform.claude.com/docs/en/agents-and-tools/tool-use/handle-tool-calls) requires each result right after its call. C3 keeps the pair on one side of the cut.
- [OpenAI, compaction](https://developers.openai.com/api/docs/guides/compaction) returns an opaque encrypted item. The size rule exempts blocks for that reason.
- [Codex CLI, compact.rs](https://github.com/openai/codex/blob/rust-v0.174.0/codex-rs/core/src/compact.rs) removes the oldest item when its summary request overflows. The trimmed request follows it.
- [Codex CLI, turn.rs](https://github.com/openai/codex/blob/rust-v0.174.0/codex-rs/core/src/session/turn.rs) compacts with the previous model when the compaction hash changes. C18 states that rule as a law.

### Research

[Cutting a conversation history for a summary](research/README.md)

[Specs](../README.md)
