# 015. Hooks

**A hook is a listener of the host that the engine asks at a fixed point of a turn. Its answer can
add text for the model, change a call or its result, and stop or continue the turn.**

## Motivation

A host wants to act inside a turn without a change to the engine. It may add a project's conventions
to the first prompt, refuse a command, format a file after an edit, or keep a turn going until the
tests pass.

Each of these answers changes what the model reads or what runs. A hook is also slow, may fail, and
may have effects of its own. The engine must therefore fix three things: when it asks, how it combines
several answers, and what a cancel or a restart does to an answer.

## Design

### The five events

A session has five events, on every harness. The engine asks each as one operation, and the host asks
its listeners and returns their answers in one array. The plain harness offers no tool of its own, so
its tool events come from agent tools and the host's own tools. The engine names the events and fields
as Claude Code does.

| Event | Asked | Accepts |
| --- | --- | --- |
| `SessionStart` | Once in a process, before the first new prompt | `additionalContext` |
| `UserPromptSubmit` | Before the first model call of each turn | block, `additionalContext` |
| `PreToolUse` | Before each call that the host runs | allow, ask, deny, `updatedInput`, `additionalContext` |
| `PostToolUse` | After each call that succeeded | block, `updatedToolOutput`, `additionalContext` |
| `Stop` | Where the turn would complete | block |

```mermaid
stateDiagram-v2
    [*] --> SessionStart: first prompt
    SessionStart --> UserPromptSubmit
    [*] --> UserPromptSubmit: later prompts
    UserPromptSubmit --> [*]: blocked, the turn fails
    UserPromptSubmit --> model
    model --> PreToolUse: each call
    PreToolUse --> tool: allowed
    PreToolUse --> model: denied
    tool --> PostToolUse: ok
    tool --> model: failed
    PostToolUse --> model
    model --> Stop: no calls
    Stop --> model: blocked, at most 8 times
    Stop --> [*]
```

An event without listeners costs nothing, since the engine asks only for the events that the host
names. A `hooks` command replaces those names at once, also during a turn. The Zig hosts send none,
since the engine reads their events at each answer. A call that has not begun follows the change, so a
guard added during a turn answers for the calls still to come. No stored verdict depends on the names,
since a restart may open the session with others.

### Listeners

The SDKs give the events names and answers of their own, and turn them into the operation's shape.
`client.on('tool.call', listener)` adds a listener in TypeScript, and the other SDKs mirror it.

| Listener event | Operation | An answer's fields |
| --- | --- | --- |
| `session.start` | `SessionStart` | `context` |
| `prompt.submit` | `UserPromptSubmit` | `context`, `deny` |
| `tool.call` | `PreToolUse` | `context`, `decision`, `deny`, `input` |
| `tool.result` | `PostToolUse` | `context`, `result` |
| `turn.end` | `Stop` | `continue` |

The host asks the listeners of an event one at a time, in the order it added them. Each reads the input
or the result that the ones before it changed, so the last change counts. The first `deny` or
`continue` ends the round. The host drops the earlier changes, since the merge below takes the first.

The lead's listeners also answer for the agents of its [tree](../010-tree/README.md). An agent asks
about its tool calls alone, and each question names the agent. The other three events steer the lead's
conversation with its user, which an agent does not have.

### How answers merge

Let $a_1, \dots, a_n$ be the answers in the host's order, and let the decisions be ordered
$\text{proceed} < \text{allow} < \text{ask} < \text{deny}$. A block counts as deny. The
[merge](../../src/core/hooks/hooks.blood) takes

- the strictest decision, with the reason of the first answer that made it
- the first `updatedInput`, unless the decision is deny
- the first `updatedToolOutput`
- every `additionalContext`, in order

A field that the event does not accept is dropped. An answer that is no JSON object, or that names
another event, counts as a failed hook.

### A call and its permit

The decision of PreToolUse stands in the permit's place.

| Decision | `ask` mode | `bypass` mode |
| --- | --- | --- |
| deny | The call ends with the hook's reason | The same |
| ask | The permit decides | Denied, since nobody can answer a permit |
| allow | The call runs | The call runs |
| proceed | The permit decides if the tool needs one | The call runs |

A PostToolUse block does not undo the call. Its reason joins the round's texts beside the result.

### What the model reads

The contexts of `SessionStart` and `UserPromptSubmit` go into the turn's first request behind the
prompt. A process that resumes the session runs its `SessionStart` hooks again, and the next prompt
takes only the texts that history lacks, as in Claude Code 2.1.337. A text that a compaction
summarized away is added again.

A `Stop` block adds one user message with its reason. The texts of `PreToolUse` and
`PostToolUse` wait for the round to end, and follow its results in call order.

Each harness sends the texts in a shape of its own. The first two follow the client that the harness
reproduces, and zeptos wrote the third.

| Harness | An added context | A `Stop` reason | A denied call's result |
| --- | --- | --- | --- |
| claude | Part of one system message, labeled with its event | Claude Code's feedback message | `PreToolUse:Bash hook error: ...` |
| codex | A developer message without a label | A user message in a `hook_prompt` element | `Command blocked by PreToolUse hook: ...` |
| grok, generic, gemini, plain | A user message in a `system-reminder` element | The same, with a request to keep working | `The application blocked this Bash call: ...` |

Codex CLI 0.178.0 records a call's contexts before the call's output. zeptos sends them after the
round's results on every harness, so a result always follows its call. A summary keeps the user's
prompts and drops these messages.

A switch to another harness turns history into a transcript, which leaves the hooks' texts out. The
`SessionStart` hooks therefore answer again before the next prompt.

### Failure

An answer that the engine cannot read adds nothing and denies nothing, as in Claude Code. The host
decides what a listener that broke means, since it alone sees the error.

A listener fails when it throws, returns something that its event does not accept, or misses
`deadlines.hookMs`. Zig has no such deadline, since it cannot stop a call. A `tool.call` listener that
fails denies its call: it may be a guard, and a broken guard must not approve. In the other events a
failure adds nothing. Each failure reaches the client's `error` listeners, and the model reads only
that a listener failed.

### Cancel

A cancel waits for no hook. The host learns that the open operation ended, and the engine drops a late
answer. A call whose tool already answered keeps that result.

The texts that hooks added about a call with a result stay, and the next prompt's request carries
them after the prompt. The texts about a call that the cancel cut off go with it, since its result
never came. Claude Code 2.1.337 does both, as a run that was interrupted during its second call
shows. The hooks around a cell's nested calls share one text for the round, and that text stays
whole.

### A prompt sent during a turn

A steer joins the running turn at its next model call. Its UserPromptSubmit hooks answer there, once
the round's results are in, one prompt after another. Claude Code 2.1.337 asks at the same point, as a
run that sent a prompt during a Bash call shows. A block drops the prompt, and the turn goes on
without it. A steer that ended a hold and is blocked leaves the turn to hold again. What the hooks add
follows the prompt in a system message.

The steered request ended when the turn took it, before any hook answered. The block therefore shows
in the turn's own events: `input.blocked` names the request and holds the hook's reason. A crash
before the next model call asks the hook again, so the log can hold that event twice.

A steer that comes while a hook answers is asked about in the same wait. The next intent counts every
steer stored before it as read, so one left out would be lost in a crash. A process that resumed the
turn asks its SessionStart hooks first.

### Restart

The [journal](../006-journal/README.md) stores no record of a hook's answer. It stores what the answer
caused, and the engine reads the verdict from there:

| The log holds | Verdict of the call |
| --- | --- |
| Its intent | It was allowed. The intent also holds the input that a hook rewrote and the context that it added |
| No intent, but one of a later call | It was denied. The later intent holds the reason and the context of the hooks |
| No intent, but a later model call | It was denied, and that call's history holds the reason |
| Neither | Unknown, so the hooks and the permit are asked again |

The second row relies on order: an allowed call's intent never lands after a later call's. Each
intent therefore holds the denials that no earlier record holds. The record of a cancel holds the
rest, since nobody answers after a cancel. A result
whose PostToolUse hooks had answered is asked about again only while no model call holds that answer.

A [cell](../007-cells/README.md) does not run again once its result is stored, so no hook of its nested
calls is asked again either. The stored result of an `exec` or `wait` call therefore holds the texts that
the hooks of the round's nested calls added so far. A crash that cuts the cell off loses the texts of
the nested calls before it.

No record can rule out that a hook runs twice. The process can end after the listener ran and before
the store holds what its answer caused, and the resumed turn then asks again. A listener must
therefore be safe to repeat. The hooks that open a turn can run before the store holds its prompt. For the two
tool events, `tool_use_id` names the call it already handled.

A resumed turn counts its earlier `Stop` blocks from the stored history. It knows each by the start of
the message that its harness writes.

A stored prompt holds the contexts of both turn hooks, so a resumed turn asks neither. The next new
prompt asks `SessionStart` with the source `resume`. If the process ended before the first prompt was
stored, the source is still `startup`.

## Laws and invariants

`K` names the laws of **hooks**. K9 promises progress, K12 is about one
step, and the others are state invariants.

- **K1. SessionStart hooks answer at most once in a process on one harness, before the first new prompt there goes on, and a cancel before their answer leaves them due.** Inv `SessionOnce`. Mutation `spec:session_every_turn`, `code:session_every_turn`, `code:session_hook_lost`. Test `scenario:hook-prompt`, `zig:bindings/zig/sdk/test.zig#a cancel before the session_start listener answers leaves it due for the next prompt`.
- **K2. UserPromptSubmit hooks answer for each prompt before a model reads it, also for one sent during a turn, and a prompt they block reaches no model.** Inv `PromptPasses`. Mutation `spec:blocked_prompt_sent`, `spec:blocked_steer_sent`, `spec:steer_unasked`, `code:blocked_prompt_sent`, `code:prompt_hook_skipped`, `code:steer_hook_skipped`, `code:steer_block_silent`, `code:steer_context_lost`. Test `scenario:hook-prompt-block`, `scenario:hook-prompt`, `scenario:hook-steer`, `scenario:hook-steer-block`.
- **K3. A call runs only when its hooks allowed it, or left it to a permit that allowed it or that the mode does not ask for.** Inv `HookDecides`. Mutation `spec:allow_skips_permit`, `code:ask_runs_in_bypass`, `code:nested_ask_runs`, `code:nested_permit_ignored`, `code:waiting_call_unasked`. Test `scenario:hook-pre-ask-bypass`, `scenario:hook-added`, `scenario:hook-cell-ask-bypass`, `scenario:hook-cell-ask`.
- **K4. No hook and no permit is asked again about a call whose verdict the log holds.** Inv `AskedOnce`. Mutation `spec:verdict_asked_again`, `code:verdict_asked_again`, `code:resume_forgets_denial`, `code:post_asked_again`, `code:verdict_of_earlier_reply`, `code:context_not_stored`, `code:nested_texts_not_stored`. Test `scenario:hook-restart-4`, `scenario:hook-post-restart`, `scenario:hook-context-restart`, `scenario:journal-fails-hook-codex-cell`, `zig:bindings/zig/sdk/test.zig#a resumed turn asks about a call that has the id and the input of an earlier one`.
- **K5. PostToolUse hooks run only on a call that succeeded.** Inv `PostAfterOk`. Mutation `spec:post_after_error`, `code:post_after_error`. Test `scenario:hook-post-failed-tool`.
- **K6. Stop hooks keep a turn going at most 8 times, and as often as they block until then.** Inv `StopsCapped`. Mutation `spec:stop_uncapped`, `code:stop_blocks_once`, `code:stop_fixed_at_start`. Test `scenario:hook-stop-cap`, `scenario:hook-added`.
- **K7. An answer that the engine cannot read denies nothing and adds nothing.** Inv `FailedIsSilent`. Mutation `spec:failed_hook_denies`, `code:failed_hook_denies`. Test `scenario:hook-fails`.
- **K8. A cancel ends the turn whichever hook it waits for, and a call whose tool answered keeps its result.** Inv `CancelEnds`. Mutation `spec:cancel_waits_for_hook`, `code:cancel_waits_for_hook`, `code:hook_cancel_unsent`, `code:held_result_lost`, `code:cancelled_replay_ends`. Test `zig:bindings/zig/sdk/test.zig#a cancel before the session_start listener answers leaves it due for the next prompt`, `zig:bindings/zig/sdk/test.zig#a cancel while a tool_result listener answers keeps the result the tool gave`, `zig:bindings/zig/sdk/test.zig#a turn cancelled while it takes its results from its log keeps them for the next prompt`.
- **K9. Every turn ends.** Property `TurnEnds` under weak fairness of the host's answers. Mutation `spec:lost_stop_answer`, `code:lost_stop_answer`. Test `scenario:hook-fails`.
- **K10. The model reads a SessionStart text once, however many processes add it.** Inv `SessionReadOnce`. Mutation `spec:session_context_again`, `code:session_context_again`. Test `scenario:hook-prompt-reopen`.
- **K11. A denial that the log shows keeps its result and the context that its hooks added.** Inv `DenialKept`. Mutation `spec:denial_reason_lost`, `code:denial_not_stored`, `code:denial_context_lost`, `code:denial_lost_at_cancel`, `code:denial_lost_at_hold`. Test `scenario:hook-restart-3`, `scenario:hook-deny-restart`, `zig:bindings/zig/sdk/test.zig#a denial keeps its reason when the process ends after the cancelling record`, `zig:bindings/zig/sdk/test.zig#a denial beside the structured output keeps its reason when a cancel ends the held turn`.
- **K12. A cancel keeps the hook texts of each call that has a result, and drops those of a call it cut off.** Property `TextsKept`. Mutation `spec:cancel_loses_texts`, `code:cancel_loses_texts`, `code:cancel_loses_nested_texts`, `code:cut_call_keeps_texts`. Test `zig:bindings/zig/sdk/test.zig#a cancel keeps the hook texts of the calls that finished for the next prompt`, `zig:bindings/zig/sdk/test.zig#a cancel while the hook of a nested call answers ends the turn, its cell and its later calls`.

K9 assumes that the host answers every hook, permit and call. A hook's deadline in the host turns a
listener that hangs into a failed one.

## Alternatives

**Store a record for each verdict.** Each gated call would cost one more append before it could run.
The next intent settles who was asked, and it can hold the denials before it for no extra append. A
denial with no intent after it is asked again, which repeats a question and loses nothing.

**Let a call run when its listener fails.** Claude Code does so, and one bug in a logging listener then
stops no tool. A guard that throws would also approve every call, without a sign of it. A denied call
shows at once, and a listener that only logs can catch its own errors.

**Let the engine deny on an unreadable answer.** Every host would then share the rule. The engine
cannot tell a guard that broke from a host that had nothing to say.

**Give each listener a `next` function, as middleware has.** A listener could then act around a call.
The engine would wait inside the listener while the tool runs, and a restart could not resume there.

**Run the hooks in the engine.** The engine would need processes, clocks and matchers for each
platform. The host already owns all three.

**Let a cancel wait for the hooks.** Their texts would survive. A user who cancels a slow turn would
wait for the slowest listener.

**Drop a round's hook texts on a cancel.** The model would then read a result without what a hook said
about it. A block's reason would be lost although its result stayed.

## Verification

[Hooks.tla](tla/Hooks.tla) models one session: its prompts, replies, calls, hooks and permits, with a
cancel and a crash at every step. The world answers each hook in every way its event accepts.

| Config | Bounds | Result |
| --- | --- | --- |
| `hooks` | Every set of the three turn hooks, 2 prompts, 1 plain call, 1 block, 1 crash | 33,522 states, no violation |
| `hooks-calls` | Every set of the two tool hooks, both modes, both batch orders, 2 calls, 1 crash | 66,430 states, no violation |
| `hooks-stop` | A Stop hook that may block 9 times, 1 crash | 101 states, no violation |
| `hooks-steer` | Five sets of hooks, 2 prompts sent during 1 turn, 1 call, 1 block, 1 crash | 33,706 states, no violation |

Six witnesses show that the graphs reach a denial that a restart reads from the log, a result whose
hooks are asked again, a call held back behind another's verdict, the eighth block, a
SessionStart text that a second process adds, and a turn that ends once a hook blocked the prompt that
ended its hold. Fourteen planted
faults in the model each violate their law.

No core owns this chapter, so the [lab](../../tests/labs/hooks_lab.zig) drives the whole engine as a
host does. It walks every edge of the four graphs, 342,395 in all. After each step it compares the
operations that the engine waits for with the model's phases. Each request must hold the model's texts
in the model's order, with the system messages between two replies after the user messages there.

Thirty-four planted faults in the engine each fail the integration test that their check names. The lab
also fails for those that the model can show.

[Hooks.lean](lean/Hooks.lean) proves the merge for every number of answers:

- The decision is at least as strict as every answer's, and some answer made it. The order of the hooks can change its reason and never the decision itself.
- The reason is that of the first answer with the decision. The first input and the first output count, and a denied call has no input.
- Every context counts, in order, and none is empty.
- A failed hook, or an answer for another event, changes nothing wherever it stands. That extends K7 to every answer beside it.
- SessionStart blocks nothing, only PreToolUse allows or asks, and each event drops the fields it does not accept.

The [differential lab](../../tests/labs/hooks/model.blood) gives 92,970 cases to the Lean copy and to
the core, each as the JSON a host sends. They hold every single answer at every event and 20,000
seeded lists of up to six. Twelve planted faults in the copy each break a proof, and twelve in the
core each fail the comparison.

The [engine simulation](../../bindings/zig/sim/engine.zig) draws the events, the permission mode and the answers
for each seed. It crashes at every record, gives some answers twice or never, and checks K1 to K4
and K11 against its own account of each call.

The scenarios compare every request, hook input and journal row between the Zig and TypeScript hosts.
`hook-restart-2` to `hook-restart-7` refuse each append of one batch in turn.

The model leaves out:

- A change of the events during a turn. `hook-added` adds listeners between two calls of one reply in every SDK, and a test of the Zig SDK removes them there.
- How answers merge, which the proof and its differential lab cover.
- Listeners and their deadlines, which the hosts own. `hook-fails`, `hook-pre-rewrite` and `hook-agent` compare them between the hosts, and `Client.test.ts` covers the deadline.
- The shapes that harnesses other than claude send. `hook-codex`, `hook-grok`, `hook-generic`, `hook-gemini`, `hook-plain` and `hook-codex-cell` compare them, and the crash sweep ends each at every store append.
- A switch to another harness. A test of the Zig SDK switches from gemini to claude and back, and reads the session's text once in each.
- Hooks around the nested calls of a [cell](../007-cells/README.md), whose verdicts the journal stores with the cell. `hook-cell` and `nested-events-resume-hook` cover them.
- More than one crash or two calls. The simulation crashes a session many times.

Known gaps:

- The text of a PostToolUse hook is lost when the process ends between the record of a cancel and the last record of its turn. Nobody asks the hook again after a cancel.

```sh
# Model-check the chapter, walk its lab, check its laws and plant its bugs.
zig build spec lab trace mutate -Dpackets=hooks -Dtla2tools="$TLA2TOOLS_JAR"

# Check the Lean proof of the merge, compare it with the core and plant bugs in both.
zig build proofs -Dpackets=hooks -Dlean="$LEAN"

# Run each planted bug against the scenario its law names.
zig build mutants -Dpackets=hooks

# Draw sessions with every mix of hooks.
zig build sim -Dsim=engine
```

## References

- [Merge](../../src/core/hooks/hooks.blood): `Event`, `Outcome`, `merge`
- [Turn hooks](../../src/engine/hooks.blood): `turn_hook`
- [Call verdicts](../../src/engine/calls.blood): `ask_verdict`, `verdict_of`, `finish_call`, `take_held`
- [Turns](../001-turn/README.md) own the Stop cap, and [tool calls](../002-tools/README.md) own the order of a batch
- [Model verdicts](tla/check.tsv) and planted bugs [in the engine](tla/mutations.json), [in the proof](lean/mutations.json) and [in the merge](lean/core.mutations.json)

jxom approved K1 to K12 on 2026-12-25, and on 2026-12-30 that K1 counts by harness and K7 names
unreadable answers. A change to a law reopens its model, its code and its planted bugs.

### Prior art

- [Claude Code's hooks](https://code.claude.com/docs/en/hooks) define the operation's events, the answer's fields, the order of decisions and the rule that an unreadable answer does not block.
- [Codex CLI's hooks](https://github.com/openai/codex/blob/rust-v0.178.0/codex-rs/core/src/hook_runtime.rs) give the codex harness its texts, which a run of the pinned client against zeptos-mock confirmed.
- [Write-ahead logging in ARIES](https://doi.org/10.1145/128765.128770) repeats history from the log before new work, which is why a resumed call takes its stored verdict.

### Research

[Hook and permit verdicts across restarts](research/README.md)

[Specs](../README.md)
