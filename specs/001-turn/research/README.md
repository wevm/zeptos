# Termination of an agent turn

A turn alternates model calls with tool calls until the model stops asking for tools. The model may
never stop, so zeptos limits the model calls of a turn. This paper derives a bound on the whole
turn from that limit.

The paper also explains how the model checker can confirm that a turn ends. The obvious way to keep
the check finite hides exactly the endless loops that it should find.

## Introduction

A **turn** answers one request of the user. It sends the conversation to a model, runs the tool
calls of the reply, and sends the results back. It **completes** once a reply asks for no tools and
nothing else is left to report.

Two questions decide how a turn ends. The first is what stops a model that asks for tools in every
reply. The second is when a reply without tool calls is the last one. A command in the
background may finish at that moment, or the user may add a message.

The diagram shows a turn in which both questions arise. The first reply starts a slow test run in
the background:

```text
model    "Tests are running."            "2 tests failed."
            |                               ^
            v                               |
turn     holding --- notice: exit 1 ---> calling ---> holding ---> completed
            ^                                            ^
            |                                            |
host     command still runs, so wait             nothing left to report
```

The program that runs the turn is its **host**. After a reply without tool calls, the turn
**holds** and asks the host for news. A **notice** reports background work, and it leads to another
model call.

## The end of a turn

A turn could instead complete on the first reply without tool calls. In the example, the test
result would then wait for a request that may never come. The hold costs one exchange with the host
and closes that gap.

Every other reason to continue uses the same point. The user may have sent a message, or a hook may
block the end. The turn asks these questions in one fixed [order](../README.md#the-hold). Without
the hold, each would need its own rule for the last moment of a turn.

## A bound on the length

Let $M$ be the most model calls that a turn may send, 500 by default. A call past this limit fails
the turn. Let $T$ be the most tool calls in one reply, 64 by default. An **event** is anything
reported to the turn, such as a tool result.

**Proposition 1.** A turn accepts at most $1 + M\thinspace(T + 3) + 2$ events, whatever the model
replies.

*Proof.* One event starts the turn. After each model call, the turn accepts at most one reply, then
$T$ tool results, one answer to a hold, and one answer from the hooks. Any further event of these
kinds requires another model call, and there are at most $M$.

Two kinds of events fall outside this count. A report of structured output occurs at most once in a
turn. A cancel or a request to yield ends it. ∎

With the defaults, the bound is 33,503 events. A turn therefore ends if its host answers each call,
tool, and hold in finite time. The hosts set deadlines for this, which the chapters on
[retries](../../003-retry/README.md) and [tool calls](../../002-tools/README.md) define.

## Checking termination

The model of a turn counts model calls, and the count makes its state space infinite. A checker
needs a finite one. The usual remedy is a **constraint**, which stops the exploration at a bound.

A constraint is safe for a rule about single states, since a violation inside the bound still
shows. It is unsafe for a rule that something eventually happens. The checker disproves such a rule
with an endless cycle, and the constraint can remove the states that close it:

```text
faulty core without its limit, and a model that always asks for tools

constraint sent <= 8
  sent  1 -> 2 -> ... -> 8 -> 9    not explored further
                                   no cycle, so the fault passes

counter stops at M + 1 = 6
  sent  1 -> 2 -> ... -> 5 -> 6 --+
                              ^   |  call, tools, call, tools, ...
                              +---+
                                   an endless cycle, so the fault fails
```

The second version **saturates** the counter: it stops one past the limit. This keeps the graph
finite and leaves every step of the turn in it.

**Proposition 2.** If the saturated model never reaches $M + 1$ calls, then it has exactly the same
runs as the model with an unlimited counter.

*Proof.* The two models differ only in a step that raises the counter from $M + 1$. Consider any
run of the unlimited model, and suppose it reaches $M + 1$. Up to that point, the saturated model
can take the same steps, so it reaches $M + 1$ too. This contradicts the assumption. ∎

TLC checks the assumption as a law of its own. A correct core therefore loses nothing by
saturation. A faulty core runs into the cycle, where TLC reports it.

## Alternatives

**No limit on model calls.** Claude Code and Codex CLI set none by default. A long task then never
fails at an arbitrary number. A model that repeats a failing command also runs until the user stops
it.

**A limit on tool rounds.** Notices, hooks, and structured output also cause model calls. A limit
on rounds would miss a loop made of those.

**A time limit.** It bounds the cost to the user more directly. The core reads no clock, so the
host would have to enforce it, and the same turn could end differently on a slower machine.

## Limits

**Restarts.** The counters live in memory. After a crash, the turn restores its count from the
stored replies, but a call without a stored reply goes out again. Each restart can add one call to
$M$.

**Waiting for the host.** Proposition 1 counts events and not seconds. A host that never answers a
hold keeps the turn open until somebody cancels it.

**Open tool calls.** The turn waits for every tool result, since providers refuse a history with an
open call. A provider without that rule would allow an earlier model call.

## Evidence

### Proofs

[Turn.lean](../lean/Turn.lean) proves Proposition 1 for any $M$ and $T$, as `accepted_bounded`. The
proof covers a copy of the core in Lean. A [differential
lab](../../../tests/labs/turn_model_lab.zig) compares the copy with the Zig code on 10,913 event
sequences.

### The constraint

The first model of the turn used the constraint `sent <= 8` and accepted a core without its limit.
The core had in fact lost its limit twelve days earlier, since no host set one.

With the saturated counter, TLC reports the cycle. A second config shows that the rule on single
states also catches the fault.

```sh
# Both rows expect a violation. The build fails if TLC finds none.
zig build spec -Drows=turn-mutation-unbounded-calls,turn-mutation-unbounded-calls-live \
  -Dtla2tools="$TLA2TOOLS_JAR"
```

### Behavior of Claude Code

Two details follow recorded runs of Claude Code against
[zeptos-mock](../../../tools/mock/README.md). In version 2.1.337, a hook that always blocks led to
nine hook calls and nine model calls. The turn then ended, so zeptos allows eight continuations.

In version 2.1.325, a valid structured answer ended the turn without another model call. An invalid
one received the errors of the schema, and the turn went on. A missing one led to a single
reminder.

### Planted faults

The first planted fault for termination dropped the count of open tool calls everywhere. Every
scenario with a tool failed, so the result showed little. The present one, `drop_pending_count`,
drops the count only after a structured answer. Only the scenario `structured-output` reaches that
path, and it fails.
