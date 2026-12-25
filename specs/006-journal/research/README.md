# Recovery of tool calls after a crash

A process can die while a tool call runs. The next process must decide from the disk whether to run
the call again. A wrong choice runs a command twice or skips a command that never ran.

This paper shows what a log can and cannot settle. A record before each call separates a call that
never started from one that may have. No log can separate a finished call from an unfinished one at
the last instant, so zeptos reports that case to the model.

## Introduction

An agent acts through **tool calls**, such as shell commands. Their effects lie outside the
program: a command deletes a file or pushes a branch. A crash erases the memory of the process, and
those effects remain.

The **journal** is a log on disk. A record is **stored** once the disk confirms it. An **intent**
states that a call is about to act, and a **result** states how it ended. The question is which
records a restart needs. Consider a crash during `git push`:

```text
 log of results only                    log with intents

 reply asks for the push   stored       reply asks for the push   stored
                                        intent of the push        stored
 push runs                 x crash      push runs                 x crash

 the restart finds the reply            the restart finds the reply
 and nothing else                       and the intent

 the push may have run or not           the push may have run
```

## Records before effects

With results only, both a crash before the push and a crash after it leave the same log. The
restart must treat them alike. If it runs the command, it may push twice. If it skips the command,
the push may never happen.

zeptos stores the intent before the call starts. After a crash, the restart runs a call without an
intent and reuses a stored result. A call with an intent and no result has an **unknown outcome**,
which the restart reports to the model.

**Proposition 1.** Suppose that the store keeps every record that it confirmed. Then a tool call
runs at most once, over any number of crashes and restarts.

*Proof.* Consider the first process that starts the call. It does so after the store confirmed the
intent, so every later log holds that intent. A restart runs only calls without an intent.

Within one process, the core moves a call from waiting to acting once and never back. The call
therefore starts at most once in total. ∎

## The unknown outcome

The intent does not reveal whether the call finished. A stronger record cannot repair this.

**Proposition 2.** Suppose that the tool offers no way to query an earlier call. Then no rule that
reads only the log can determine, after every crash, whether the call took effect.

*Proof.* The effect comes before the record of the result. Compare a crash immediately before the
effect with one immediately after it. Neither run stored a record since the intent, so both leave
the same log. Any rule answers both alike, and one answer is wrong. ∎

The argument does not depend on the format of the log. A way out must involve the tool. If a tool
accepted a key with each call and returned the first result for a repeated key, the restart could
ask it. Shell commands accept no such key.

The restart therefore reports what it can establish: the call may have run. The model can
investigate further, for example with `git log origin/main`. No single command would answer the
question for every tool.

## The time of a result

A result could be stored as soon as the call returns. That costs one more write to disk for each
call. zeptos instead stores a direct result together with the next record. In this example, two
calls overlap, and the process dies after the first one returns:

```text
 store   | reply  intent a  intent b |           | unknown a
         |       one write           |           | unknown b
         +---------------------------+           +-----------
 run         a runs ----> returns                  no call runs
             b runs ------------- x crash
                          ^
                          the result of a waits for the next write
```

The restart reports both outcomes as unknown, although `a` succeeded. Proposition 1 still holds.
The session loses a result and saves one write for every serial call.

A script that calls tools itself needs a different choice, since it can act on the result of `a` at
once. If the log then lacked that result, the restarted script could not repeat the same path. The
result of such a **nested call** is therefore stored before the script reads it.

## Alternatives

**A key for each call.** This would resolve the unknown outcome for tools that support it.
[Remote hands](../../011-hands/README.md) work this way while their process lives.

**A write for each result.** The window in which a result can be lost would shrink to one write. It
would never close, by Proposition 2. A disk with cheap writes would favor this choice.

**A copy of the session after each step.** A restart could load the last copy. Each copy costs the
size of the whole history, and an unknown outcome remains.

## Limits

**The disk.** Both propositions assume that a confirmed record survives. Some drives confirm a
write that they later lose, and no check covers that.

**Two processes.** Proposition 1 assumes that one process owns the session at a time. The
[inbox](../../008-inbox/README.md) ensures that, within its own limits.

**The model's reaction.** No measurement shows how well a model recovers from an unknown outcome,
or how often a real crash falls into that window.

## Evidence

### The end of a turn

The first draft of the model started an interrupted turn again from its first step. On 2026-11-18,
TLC found a run that stored the end of a turn and crashed before the report. The restart then
stored a second end.

The restart now reads the end from the log and repeats no step. The planted fault `finish_twice`
restores the draft.

### Interrupted batches

The planted fault `interrupt_once` reports only one unknown outcome when a crash cuts off several
calls. A law caught it only when a model call followed the batch. On 2026-12-07, a further law and
the config `journal-batch-final` covered a batch at the end of a turn.

```sh
# Both rows expect a violation, one with a closing model call and one without.
zig build spec -Drows=journal-mutation-interrupt-once,journal-mutation-outcome-before-finish \
  -Dtla2tools="$TLA2TOOLS_JAR"
```

### Agreement with the code

The lab drives the real core along the model's state graph. It found two faults. On 2026-12-06, the
core refused a valid log with a cancel before the first step of a restart. On 2026-12-10, one
confirmation released two actions, and the engine started only one.

### Simulated crashes

The store simulation showed on 2026-11-21 that a half-written record at the end of the file made a
later open fail. The host now removes it.

The sandbox simulation kills two processes in a row inside one script that appends A, B, C, and D
to a file. With seed 9, the first crash falls before B runs and the second after C runs.

The script reads `A??D`, and the file holds A, C, and D once each. One unknown outcome is thus a
call that never ran, and the other a call that did.

```sh
# Replay that seed, then all 64 choices of crashes and snapshots.
zig build sim -Dsim=sandbox -Dseed=9
zig build sim -Dsim=sandbox
```
