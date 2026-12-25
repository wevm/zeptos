# An intent record separates a call that never ran from one with an unknown outcome

A process dies while a turn runs `git push`. The next process finds a reply that asks for the push and
no result. Did the push happen? No record written after the push can settle this, because the crash may
fall between the push and that record.

A record written before the push cannot settle it either. It does settle a narrower question: whether the
push can have started at all.

```text
 Log of results only                    Log with intents first

 reply asks for push   stored           reply asks for push   stored
                                        intent: push          stored
 push runs             x crash          push runs             x crash

 log after restart:                     log after restart:
   reply                                  reply, intent
   the same log as a crash                a crash before the push started
   before the push started                may leave no intent

 restart must pick for both:            restart picks per case:
   rerun  -> may push twice               no intent -> run it
   skip   -> may never push               intent    -> report "unknown"
```

## The unknown outcome cannot be removed

Consider the last instant before a tool returns. The effect exists, and the log holds only the intent.
Move the crash one instant earlier, before the effect, and the log is the same. A restart that reads
only the log must treat both alike.

A protocol with the tool could split the cases. The caller would send a key, and the tool would answer a
repeated key with its first result. A shell command accepts no such key, so the journal reports what it
can prove.

The model is the right reader for that report. It can run `git log origin/main` and learn which case holds.
The restart itself has no command that answers the question for every tool.

## One trace through a batch

A reply asks for two calls, `a` and `b`, that may overlap. The process dies after `a` returns.

```text
 store   | reply  intent a  intent b |            | interrupted a
         |       one append          |            | interrupted b
         +---------------------------+            +----------------
 run         a acts ----> returns                    neither acts
             b acts ------------- x crash
                          ^
                          result a waits for the next append
```

The restart interrupts both, although `a` succeeded. The host had its result and had not yet stored it. A
sync per result would save `a` here, and would charge every serial tool call a second sync.

The balance shifts inside a script. A cell can read the result of `a` and call `b` with it at once. If the
log then lacked the result of `a`, the restarted script could not reach the same call to `b`. A nested
result is therefore stored before the cell reads it.

## The end of a turn needs the same care

A finished record is also an outcome, and its report is an effect. The process stores the
record, then reports the end. A crash between the two leaves a log that ends in `finished` and a sender
without an answer.

The restart ends that turn from the log. It must not begin the steps again, even as a replay, since a
replay would write a second finished record.

## What would change the design

Tools that accept an operation id and answer a repeated one would let the restart ask for the outcome.
[Remote hands](../../011-hands/README.md) work this way while the hand process lives.

A store with cheap syncs would favor a sync per result. The window of lost results would shrink to the
time of one append. The window of unknown outcomes would stay.

## Evidence

### TLC found a second finished record

The first draft of the model began every open session again from step 0. On 2026-11-18 TLC returned a
trace that stored a finished record, crashed before the report, replayed the steps and finished again. J7
rejects it. The fault stays planted as `finish_twice`.

### Every earlier law passed a turn with a missing outcome

The planted fault `interrupt_once` records only one interruption when a crash cuts off several calls. J9
caught it because a model call followed the batch and waited. With the batch last, all laws of
2026-12-06 passed. J14 closed the gap on 2026-12-07, and the config `journal-batch-final` keeps that
shape.

```sh
# Both rows expect a violation: J9 with a closing model call, J14 without one.
zig build spec -Drows=journal-mutation-interrupt-once,journal-mutation-outcome-before-finish \
  -Dtla2tools="$TLA2TOOLS_JAR"
```

### The lab found two defects in the core

On 2026-12-06 the core refused a valid log that held a cancel before the first step of a
restart. On 2026-12-10 a walk of the thaw showed that one acknowledgement can free two waiting actions.
The engine now asks the core for more work until none is ready.

### Simulations found what the model leaves out

On 2026-11-21 the store simulation showed that a torn tail left in place made a later open fail. The next
append landed after the bad frame and turned it into apparent corruption. The host now truncates the
tail.

On 2026-12-18 the sandbox simulation killed two brains inside one script that appends A, B, C and D to a
file. It caught a call without a stored result that returned success to the script.

Seed 9 now shows the two unknown cases side by side. The first crash falls before B runs, and the second
after C runs. The script reads `A??D`, and the file holds A, C and D once each.

```sh
# Replay the seed with two missing results, then all 64 choices of cuts and snapshots.
zig build sim -Dsim=sandbox -Dseed=9
zig build sim -Dsim=sandbox
```

These runs show agreement within their bounds. They do not show how often a real crash falls into the
window, nor how well a model recovers from the word "unknown".
