# Parallel tool calls with a durable record

A model can ask for several tool calls in one reply, and independent calls finish sooner side by
side. A session that survives crashes must also record each call before it starts. A simple form of
that record forces the calls to run one after another.

This paper describes how zeptos records a whole group of calls at once. Calls then overlap, and a
restart still never runs a started call again.

## Introduction

The tool calls that may overlap form a **batch**. Each session chooses whether a reply becomes one
batch or a sequence of single calls. The model receives all results in one message, in the order in
which it asked.

The [journal](../../006-journal/README.md) is the durable log of a session. An **intent** is a
record that a call is about to act, and a **result** records how it ended.

After a crash, a call with an intent and no result has an unknown outcome. The restart reports that
to the model and does not run the call.

The diagram compares two ways to write the intents of two commands that each take one second:

```text
one open intent at a time             all intents of the batch at once

call 1  i|== run ==|r                 call 1  i|== run ==|r
call 2              i|== run ==|r     call 2  i|== run ==|r
time     0         1 s        2 s     time     0         1 s

i  the intent is stored               r  the result is stored
```

## Admission and dispatch

Two conditions decide when a call may act. The [tools core](../../../src/core/tools/tools.blood) **admits**
every call of a batch in one step. The journal then **dispatches** a call once its intent is
stored. On the left, the core admits both calls, but the intent of call 2 waits for the result of
call 1.

Intents need an order among themselves, since a restart matches them to the calls by position.
Results need none. The engine therefore writes all intents of a batch in call order, in one append
to the log. Each call starts when its intent is stored, and results arrive as the commands end.

**Proposition 1.** Suppose that the store keeps every record that it confirmed. If a crash occurs
during a batch, the restart runs no call that had already started.

*Proof.* A call starts only after the store confirmed its intent. If the call started before the
crash, the log therefore holds its intent. The restart finds either a result, which it reuses, or
the intent alone, which it reports as an unknown outcome. It runs only calls without an intent. ∎

The converse does not hold. A crash can occur after the intents are stored and before a command
starts. The restart then reports an unknown outcome for a command that never ran. In a batch, every
open call is exposed to this case, while a serial session exposes one.

## Permits within a batch

Some calls need the user's permission first. Suppose that call 2 waits for a permit while calls 1
and 3 are ready. If call 3 stored its intent first, it would take the position of call 2, and the
restart would match the record to the wrong call.

The engine therefore holds call 3 until call 2 is decided. A denied call needs no intent, so it
releases the later calls at once. The cost is time: call 3 waits at most as long as the host's
permit deadline.

This cost is small under the default permission mode, which asks for no permits.

## Tests for overlap

A test could assert that two commands of half a second finish within a second. It would measure the
machine as well as the engine. A busy machine fails it although the calls overlap.

The test uses a **rendezvous** instead. Each command creates a file and then waits, up to a limit,
for the file of the other.

**Proposition 2.** If both commands find the other's file, then their runs overlapped.

*Proof.* Let $a$ be the command that ends first. It found the file of $b$, so $b$ had started
before
$a$ ended. Since $b$ ends later, both commands ran at the moment when $a$ ended. ∎

A slow machine can only make the test fail, by exhausting the limit. It cannot make a serial engine
pass.

## Alternatives

**An intent that names its call.** The restart could match records by name, and a permit would no
longer hold back later calls. Each record would grow, and the reply already fixes the order. This
becomes worthwhile when sessions often mix calls with and without permits.

**A log of results only.** Calls could overlap without any order in the log. After a crash, a call
that never ran would look the same as a call that ran and lost its result.

**Detection of conflicts.** The engine could overlap only calls that touch different files. A shell
command names its files through variables and other programs, so the engine cannot determine them.
The session's setting decides instead.

## Limits

The engine does not detect calls that conflict. Two commands that edit one file can overlap if the
session allows parallel calls. Serial execution is the default for that reason.

The measurements below come from one machine and from commands that share nothing. They do not show
how often a model asks for calls that conflict.

## Evidence

### Overlap with a journal

A ReleaseSafe build of the native host ran two `sleep 1` calls from one scripted reply on
2026-11-18. The first two rows are the controls:

| Session | Wall time |
| --- | --- |
| No journal, one call at a time | 2.02 s |
| No journal, parallel | 1.02 s |
| Journal with one open intent, parallel | 2.03 s |
| Journal with all intents at once, parallel | 1.02 s |

The second and fourth rows repeated their times in three runs. A process killed during two
`sleep 30` calls then resumed with both outcomes unknown, as Proposition 1 requires.

### Sixty-four short commands

On 2026-12-08, a reply with 64 `printf` commands took 290 ms one at a time and 110 ms as one batch.
Each call cost about 3.5 ms of processor time in both cases. Overlap saves waiting and no work.

### Timing in tests

Two tests failed on busy machines before the rendezvous replaced them. On 2026-11-20, two commands
with equal sleeps ended in the opposite order. On 2026-11-22, two overlapping calls missed a time
limit. As a control, the native host limited to one call at a time fails the rendezvous.

```sh
# Run a batch whose second call ends first, and compare both requests with the golden.
zig build scenarios -Dscenario=bash-parallel-order

# Run the rendezvous with and without a journal, among the host tests.
zig build test

# Time two half-second commands with the journal. Drop --parallel-tools for the control.
zig build
sleep 60 | ./zig-out/bin/zeptos-mock replay tests/fixtures/zeptos/bash-parallel.json --port 7400 &
time ZEPTOS_ANTHROPIC_BASE_URL=http://127.0.0.1:7400 ./zig-out/bin/zeptos exec \
  --orchestration direct --parallel-tools -m custom-claude go
```
