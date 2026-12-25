# A waiting script needs an observed script ahead of it

One reply asks for nine scripts, and a turn may hold eight. The first eight start, run past their yield
time and go on without an observer. The ninth waits for a slot.

No slot can free. A yielded cell keeps its slot until a `wait` call, and the model cannot send one before
the ninth call returns. Every part follows its own rule, and the turn still stops forever.

```text
 Wait for any slot                      Wait while a cell has an observer

 call 1..8  start, yield at 11 s        call 1..8  start, yield at 11 s
 call 9     waits for a slot            call 9     waits for a slot
              |                                      |
              v                                      v  last observer yields
            slot needs a `wait`                    no observer is left
              |                                      |
              v                                      v
            `wait` needs a new reply               refused with a reason
              |                                      |
              v                                      v
            reply needs call 9  --+                reply 1 is complete
              ^                   |                model sends `wait` or
              +-------------------+                `terminate` in reply 2
```

## A slot has two kinds of holder

An observed cell holds its slot for a bounded time. Its script ends, and the slot is free, or its timer
fires, and the observer leaves. Both events come without help from the model.

An unobserved cell holds its slot until the model acts. During a reply's batch the model cannot act. A slot
held this way is equal to no slot at all for the calls of the same batch.

The rule reads directly from that split. A call may wait while an observed cell exists, and it is refused
when the last one is gone. Each step of the argument uses only timers and reports, which the host supplies.

## One trace with a limit of two

```text
 time   slot 1        slot 2        line          event
 0 s    A observed    B observed    C D           reply asks for A B C D
 2 s    C observed    B observed    D             A ends, C takes its slot
 11 s   C observed    B alone       D             B yields
 13 s   C alone       B alone       D             C yields
 13 s   C alone       B alone       -             D is refused
```

D waited 13 s although its own script never ran. C received a full yield time, since its timer started with
its slot at 2 s. The oldest call always moves first, so a late short call cannot overtake a call that
waited longer.

The refusal is a result that the model can use. It names the limit and the remedy, and the model can
decide which of B and C to stop.

## The price of the line

A refusal at once is cheaper for the host and dearer for the model. The model must read the refusals and
send the calls again, which costs a model call per round of eight.

The line hides that cost inside one batch and shifts it to latency. The [bound](../README.md#the-line) on a
wait is loose, since it assumes that each start waits a full yield time. Short scripts drain the line at the
speed of their work.

A dynamic limit could follow the free memory of the host. It would also make the same reply succeed on one
machine and fail on another, and a replay from the journal would meet a different line.

## What would change the design

If the model could send a `wait` while a batch is open, an unobserved cell would hold its slot no longer
than an observed one. The refusal would then be unnecessary.

If a script cost a few kilobytes instead of a heap of up to 64 MiB, the limit could exceed the width of any
reply. The line would remain correct and stay empty.

## Evidence

### The progress law rejects the endless wait

The planted fault `wait_forever` removes the refusal. TLC reports a behavior in which a waiting call never
returns, which violates C10. The fault `newest_first` offers a slot to the youngest call and violates C11. A
witness confirms that the smallest config reaches a call in the line.

```sh
# Each row expects a violation. The build fails if TLC finds none.
zig build spec -Dtla2tools="$TLA2TOOLS_JAR" \
  -Drows=cells-mutation-wait-forever,cells-mutation-newest-first,cells-witness-queued
```

### Sixty-four scripts in one reply

On 2026-12-11 a reply with 64 `exec` calls ran on the native host. With the immediate refusal and parallel
tools, 56 of the 64 calls were refused, all but the first eight. With the line, all 64 ran.

The control ran the same 64 calls one after another on the version before the change. Its median was
347.0 ms, and the median with the line was 143.7 ms. The number of syncs fell from 136 to 73.

The comparison has a confounder. The same change also made snapshots cheaper and let stores share syncs, so
the times do not isolate the line. The refusals do, since they depend on the limit alone.

The scenario `claude-cells-queue` checks both sides of the rule on every binding. Ten calls in one reply
all run, eight at a time. In a later turn eight cells yield, and the ninth call is refused.

```sh
# Run the scenario on the Zig SDK against the recorded transcript.
zig build scenarios -Dscenario=claude-cells-queue
```

### What remains open

No measurement supports 8 as the best limit. It bounds the memory of a turn and has no other
justification. The model has no clock, so TLC proves that a wait ends within its bounds and not how soon.
