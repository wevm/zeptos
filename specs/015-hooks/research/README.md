# Hook and permit verdicts across restarts

An agent runs commands that a model chose. Before each one, a hook of the host or its user can refuse
it. If the process ends afterward, the next process must continue with the same answers, although the
log of a session holds no record of a refusal.

This paper describes how zeptos recovers those answers from the records it has. It shows that a call
that began is never asked about again, and that a refused call stays refused once a later call began.

## Introduction

One model reply can hold several tool calls, which this paper calls a **batch**. For each call, the
engine asks the PreToolUse hooks, and then the user if the permission mode requires it. The combined
answer is the call's **verdict**: the call may run, perhaps with other input, or it is **denied** and
the model reads why.

The engine writes to a log before it acts. The **intent** of a call is the record that says it will
run. The **result** is the record of what the tool returned. After a crash, a new process **resumes**
the turn: it reads the log, takes every stored result, and continues from there.

A verdict has no record of its own. Asking again is not safe, for two reasons:

- **The answer can differ.** A hook can read the clock or a file, and a user can change their mind. The new verdicts then contradict the log.
- **The question has a cost.** A user who approved a deployment sees the same question again.

This example shows the first reason. A hook denies the first of two calls, and the second one runs:

```text
first process                    resume that asks again       resume that reads the log

call 1: denied                   call 1: allowed              no intent for call 1,
call 2: allowed                  intent of call 1             but one for call 2
intent of call 2                 the log holds call 2 there   call 1 was denied
call 2 runs, then a crash        the turn cannot continue     call 2 was allowed
```

## Verdicts from the order of intents

The engine keeps the order of the batch in the log. It appends the intent of a call only when every
earlier call of the batch has its verdict and each allowed one has its intent. A call whose verdict
arrives early waits.

Let $c_1, \dots, c_n$ be the calls of a batch, and let $I_i$ be the intent of $c_i$. A resumed process
reads the verdict of $c_i$ from the log $L$ of the batch as follows:

$$
v(c_i) = \begin{cases}
\text{allowed} & I_i \in L \\
\text{denied} & I_i \notin L \text{ and } I_j \in L \text{ for some } j > i \\
\text{unknown} & \text{otherwise}
\end{cases}
$$

The engine asks only when the verdict is unknown.

**Proposition 1.** If the log keeps the order in which the engine appends, then $v(c_i)$ equals the
verdict of the first process whenever it is not unknown.

*Proof.* If $I_i$ is in the log, the first process appended it, which it does only for an allowed call.

Suppose instead that $I_i$ is missing and $I_j$ is present with $j > i$. When the first process appended
$I_j$, the call $c_i$ had its verdict. An allowed call would have had its intent appended before $I_j$,
and the log would hold it. The verdict was therefore "denied". ∎

An unknown verdict belongs to a call after the last intent of the batch. Neither that call nor a later
one began, so a new answer contradicts nothing.

## Matching a call with its intent

A resumed process finds the intent of a call by the call's id and its input. Some servers number the
calls of each reply from the start, so two replies of one turn can hold the same id with the same
input. The search therefore covers only the records from the current step of the turn onward.

A hook can also replace the input of a call and add context for the model to read with the result.
The hook does not run again, so the intent stores both. The result record holds what the tool
returned, before any PostToolUse hook changed it.

## Hooks after a tool

PostToolUse hooks run when a tool has answered, and they can replace its result. Their effect reaches
the log with the next model call, whose intent stores the history that the model reads.

The engine runs these hooks again only while no later intent exists. A crash between the hook's answer
and that intent therefore runs it a second time. A hook that sends a message or uploads a file must
accept that.

A cancel can arrive while such a hook runs. The result of the tool is in the log by then, and the
history keeps it. The hook's answer no longer counts.

## Example

A reply holds four calls. The hook denies the first, replaces the input of the second, and adds context
to the third. The process ends while the hook looks at the fourth:

```text
call   first process               log            resumed process           asked again

1      denied                      nothing        a later intent: denied    no
2      allowed, input replaced     intent         allowed, stored input     no
3      allowed, context added      intent         allowed, stored context   no
4      no answer yet               nothing        no later intent: unknown  yes
```

If the first process had also stored the result of call 2, the resumed process takes that result. Call 3
has an intent and no result, so the model reads that its outcome is unknown. Call 4 waits for the new
answer.

## Alternatives

**A record for each verdict.** This removes the unknown case after an answer and keeps the reason of a
denial. It costs one append for each call, and the tool must wait for it. The order of the intents
gives the same verdicts without that delay.

**A record for each denial only.** Allowed calls then cost nothing more. This is the better choice if
hosts come to depend on the reason surviving a restart.

**Asking again after every restart.** This is the simplest design, and it is safe for hooks that depend
only on their input. The engine cannot check that a hook does, and a user's answer never
does.

## Limits

**Reasons.** The log shows that a call was denied, but not why. After a restart that comes before the
next model call, the model reads a general text instead of the hook's reason.

**The end of a batch.** A denied call after the last intent is asked about again, since the log cannot
distinguish it from an unanswered one. A user can see such a question twice.

**Context after a cancel.** When a cancel ends a round of tool calls, the next prompt holds their
results but not the context that their hooks added.

## Evidence

- **Model.** [Hooks.tla](../tla/Hooks.tla) checks that no question repeats once the log answers it, with a crash possible at every step. As a control, a model that asks again must fail, and it does.
- **Engine against the model.** The [lab](../../../tests/labs/hooks_lab.zig) drives the engine along all 275,046 edges of the model's graphs. After each one it compares the questions that the engine waits for.
- **Crash at each record.** The scenarios `hook-restart-2` to `hook-restart-7` refuse each append of one batch in turn. `hook-post-restart` and `hook-context-restart` cover the hooks after a tool and the stored context.
- **Random sessions.** The [engine simulation](../../../bindings/zig/sim/engine.zig) draws hooks, answers and crashes from a seed, and compares each question with its own account of the answers.

```sh
# Check the model, walk the engine along it, and run the crash scenarios.
zig build spec lab -Dpackets=hooks -Dtla2tools="$TLA2TOOLS_JAR"
zig build scenarios
```
