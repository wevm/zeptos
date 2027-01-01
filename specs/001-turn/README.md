# 001. Turns

**A turn is the loop that answers one request.
It calls the model, runs the tools the reply asks for and repeats until a reply asks for nothing.**

## Motivation

The model decides how many rounds a request takes, and it can ask for tools in every reply. The loop
must end although nothing in the conversation forces it to. It must also wait for each tool result,
since the provider rejects a history with an open tool call.

A reply without tool calls does not settle the request either. A background command may have
finished, the user may have steered, or a hook may refuse to let the turn stop. The loop needs one
place that asks these questions, in one order, before it reports an end.

## Design

### Phases

The [core](../../src/core/turn/turn.blood) holds a phase, the count $p$ of tool calls without a result and
the count $s$ of model calls sent. The engine reports an event and receives a plan. The plan may send
a model call, run tools, hold, ask the Stop hooks or report the end.

```mermaid
stateDiagram-v2
    [*] --> queued
    queued --> calling: start
    calling --> tools: reply, n > 0 calls
    calling --> holding: reply, no calls
    tools --> calling: last result
    tools --> holding: last result, output reported
    holding --> calling: notice, or enforcement
    holding --> stopping: nothing to report, Stop hooks
    holding --> completed: nothing to report
    stopping --> calling: blocked
    stopping --> completed: allowed, or past the cap
    calling --> yielded: yield
    calling --> failed: cut off, call failed, or call cap
```

`completed`, `failed` and `cancelled` are terminal. A cancel moves any active phase to `cancelled`.
Results that arrive after it only lower $p$.

One function plans every model call. It is the only place that raises $s$ or enters `calling`, so
the cap below cannot miss a path.

### The hold

A reply without tool calls **holds** the turn. The host answers with or without **notices**, the
reports of background work that the model has not read. A notice sends the next call. An empty answer
lets the turn end.

The order of the questions is part of the contract, since each answer can add a model call:

```text
reply without tool calls
   |
   v
 notices or steers? -------- yes --> next call carries them
   | no
   v
 output missing, not asked?  yes --> next call carries the enforcement
   | no
   v
 Stop hook blocks, cap left? yes --> next call carries the hook's reason
   | no
   v
 completed
```

### Structured output

A request may ask for an answer that fits a JSON Schema. The harness then offers a tool whose input
is that schema. The engine reports `output` when a call's input validates, before the call's own
result.

A tool round that produced the output holds instead of calling the model again. A notice or a steer
still sends the next call, since the [queue](../004-queue/README.md) forbids a turn to complete with a
steer unread.

A turn that would complete without its output sends one enforcement message. The next empty hold
completes the turn, with or without the output.

### Stop hooks

A host may register hooks that run where a turn would complete. A hook that blocks sends its reason
to the model, and the turn goes on. The core counts these continuations up to 8 per turn. The block
past the cap completes the turn.

A host may add a hook while the turn runs, so the engine starts each turn as one that asks. If the
host has no hook when the turn would complete, the engine answers in its place that none blocks.

### The call cap

A turn sends at most $M$ model calls, where $M$ is `Limits.model_calls`, 500 by default. The call past
the cap fails the turn with the code `model_calls`.

The cap makes the length of a turn a function of its limits. Let a reply carry at most $T$ tool
calls. Between two sends the core accepts at most one reply, $T$ results, one hold answer and one
hook answer. The number of accepted events $e$ therefore obeys

$$
e \le 1 + M\thinspace(T + 3) .
$$

The leading 1 counts `start`. An output report can add one event per turn, and a cancel or a yield
one more. With the defaults that is 33,503 events, however the model behaves.

### Yield

A host with a deadline asks the turn to **yield**. The [journal](../006-journal/README.md) decides when
a planned call is a safe point. The turn then stops before that call goes out, reports no end and
sends nothing more in this process. A restart continues it from the journal.

### Failure and restart

The engine reports `model_failed` only after the [retry core](../003-retry/README.md) stops. A reply cut off by the
output limit fails the turn at once, since its tool calls may be incomplete.

The counts live in memory, and the [journal](../006-journal/README.md) does not store them. A
restarted turn takes its stored replies through the core again, which restores $s$. The engine reads
from the stored history whether a hold sent the enforcement message or a Stop hook's reason, so L8
and L10 hold for the whole turn. No hook runs twice for one stop.

A call whose reply no record holds goes out again. Each restart can therefore add one call to the
$M$ that the core counts.

## Laws and invariants

`L` names the laws of the **loop**. L1 and L11 also constrain transitions. L5 promises progress, and
the rest are state invariants.

- **L1. A turn reaches exactly one terminal state, and stays there.** Inv `TerminalAbsorbing`. Mutation `spec:reopen`, `code:reopen_after_finish`. Test `lab:turn`.
- **L2. A turn sends no model call after cancel.** Inv `NoSendAfterCancel`. Mutation `spec:send_after_cancel`, `code:send_after_cancel`. Test `sim:engine`.
- **L3. A turn sends a model call only when no call is in flight and no tool call is pending.** Inv `OneCallAtATime`. Mutation `spec:send_with_pending_tools`, `code:send_on_first_tool_result`. Test `scenario:bash-parallel-order`.
- **L4. A turn sends at most `MaxCalls` model calls, and the call past the cap fails the turn.** Inv `BoundedCalls`. Mutation `spec:unbounded_calls`, `code:model_calls_ignored`. Test `scenario:turn-model-calls`.
- **L5. Every active turn can still finish, though the model calls tools in every reply.** Property `CanFinish` under weak fairness of the world's replies, tool results, and hold answers. Mutation `spec:lost_tool_result`, `code:drop_pending_count`. Test `scenario:structured-output`.
- **L6. A turn completes only after the host answers its hold with nothing to report, and a notice sends the next call.** Inv `CompletesAfterHold`. Mutation `spec:complete_without_hold`, `code:complete_without_hold`. Test `scenario:hello`.
- **L7. Once a tool call reported a valid structured output, its tool round sends no model call. The turn holds, and only a hold answer with notices or steers sends another.** Inv `NoCallAfterOutput`. Mutation `spec:call_after_output`, `code:call_after_output`. Test `scenario:structured-output`.
- **L8. A turn sends at most one enforcement message, only when it asks for structured output and has none.** Inv `OneEnforcement`. Mutation `spec:enforce_forever`, `code:enforce_forever`. Test `scenario:structured-output-enforce`.
- **L9. A turn whose host has Stop hooks completes only after they answer.** Inv `CompletesAfterStop`. Mutation `spec:complete_without_stop`, `code:complete_without_stop`. Test `scenario:hook-stop`.
- **L10. Stop hooks that block keep a turn going at most `MaxContinues` times, and the block past the cap completes it.** Inv `BoundedContinues`. Mutation `spec:continue_forever`, `code:continue_forever`. Test `scenario:hook-stop-cap`.
- **L11. A turn yields only at a planned model call after its first, with no call in flight and no tool call pending, and a yielded turn stays yielded and sends nothing.** Inv `YieldedQuiet`, and Property `YieldedStays`. Mutation `spec:yield_with_tools`, `code:yield_ignored`. Test `scenario:yield-resume`.

L5 assumes that every model call, tool call, hold and hook eventually answers. The host's deadlines
make that true: the [retry chapter](../003-retry/README.md) bounds the call, and the
[tools chapter](../002-tools/README.md) the rest.

## Alternatives

**Finish on the first reply without tool calls.** The loop needs no hold. A background command that
ends during that reply then reports to nobody until the user writes again. A steer sent in the same
moment is lost or needs a second mechanism.

**Leave the loop unbounded.** Claude Code and Codex CLI set no cap by default. A model that repeats a
failing command then runs until the user stops it. A cap costs one comparison per call and turns
that case into a typed error.

**Count tool rounds instead of model calls.** Notices, enforcement and hooks also send calls. A cap
on rounds would miss them.

**Fail the turn when a hook blocks past its cap.** The work is done at that point, and only the
hook disagrees. Completing keeps the answer. Claude Code behaves the same way.

## Verification

[Turn.tla](tla/Turn.tla) models the loop and a world that may call tools in every reply and have
notices at every hold. The counters saturate one past their caps, so the state space is finite
without a constraint that could hide an endless loop.

| Config | Bounds | Result |
| --- | --- | --- |
| `turn` | 2 tool calls per reply, 5 calls, 2 continuations, 1 yield | 924 states, no violation |
| `turn-big` | 64 tool calls per reply, 8 calls, 8 continuations, 1 yield | 23,946 states, no violation |

[Turn.lean](lean/Turn.lean) proves the laws with no bound: any caps, any $T$ and any run. Its `rank`
counts the events that a turn can still accept, and each accepted event lowers it.
`accepted_bounded` concludes that $e \le 1 + M\thinspace(T + 3) + 2$. The 2 stands for an output
report and a cancel or yield.

`answer_moves` shows that every active phase has an answer that the core accepts. A turn whose world
keeps answering therefore ends.

The proof speaks about a Lean copy of `step`. The [differential lab](../../tests/labs/turn/model.blood)
gives 10,913 event sequences to the copy and to the core, and requires equal plans and states. Twelve
planted faults in the copy each break a proof.

Twelve planted faults in the model each violate their law. The [lab](../../tests/labs/turn/walk.blood)
walks the core along every edge of the `turn` graph and compares nine fields after each step. It also
gives [every event to every state](../../tests/labs/turn/laws.blood) that it reaches.

Eleven planted faults in the core fail the lab. All of them also fail the differential lab, and ten
fail the scenario or simulation that the law names. No host reaches the eleventh, a finished turn
that starts again.

[TraceTurn.tla](tla/TraceTurn.tla) checks the other direction. It accepts a recorded session only if
the events that the engine sent are a behavior of the model.

The model has one process and one turn. It checks neither the resumed count of calls nor the text of
a notice, a reason or an enforcement message. The [scenarios](../../tests/scenarios/scenarios.json) compare that text on every binding.

```sh
# Model-check the chapter, walk its lab and plant its bugs.
zig build spec lab trace mutate -Dpackets=turn -Dtla2tools="$TLA2TOOLS_JAR"

# Check the Lean proof, compare its model with the core and plant bugs in both.
zig build proofs -Dpackets=turn -Dlean="$LEAN"

# Run each planted bug against the scenario or simulation its law names.
zig build mutants -Dpackets=turn

# Record engine traces and check them against the model.
zig build traces -Dpackets=turn -Dtla2tools="$TLA2TOOLS_JAR"
```

## References

- [Core](../../src/core/turn/turn.blood): `State`, `Event`, `Plan`, `step`
- [Tool calls](../002-tools/README.md), [retries](../003-retry/README.md), [prompt queue](../004-queue/README.md) and [journal](../006-journal/README.md)
- [Model verdicts](tla/check.tsv), planted bugs [in the core](tla/mutations.json) and [in the proof](lean/mutations.json)

jxom approved L1 to L3 and L5 to L8 by 2026-12-05, L9 to L11 on 2026-12-06 and L4 on 2026-12-07.
A change to a law reopens its model, its code and its planted bugs.

### Prior art

- [Yao et al., ReAct](https://arxiv.org/abs/2210.03629) interleaves model output with tool observations, the alternation that `calling` and `tools` enforce.
- [Claude Code's hooks](https://code.claude.com/docs/en/hooks) define a Stop hook that blocks and feeds its reason back. A run of the pinned binary supplied the cap of 8.
- [Alpern and Schneider, Defining Liveness](https://www.cs.cornell.edu/fbs/publications/DefLiveness.pdf) separates what must never happen from what must eventually happen. L5 needs its own fault, since no safety law can catch a lost result.

### Research

[Termination of an agent turn](research/README.md)

[Specs](../README.md)
