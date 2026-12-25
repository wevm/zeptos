# Waiting for a free script slot

A model can start scripts that run on after the call that started them. Each running script holds
memory, so a turn limits their number. A call that finds no free slot could wait for one, but some
waits can never end.

This paper describes which calls may wait. It shows that every waiting call returns within a
bounded time, and that a simpler rule would block a turn forever.

## Introduction

In **Code Mode**, the model writes a script that calls tools. A running script is a **cell**. The
model starts a cell with the call `exec`. If the script runs longer than a set **yield time**, the
call returns and the cell runs on. A later `wait` call returns the rest.

A call that currently waits for a cell's output is the **observer** of that cell. A cell without an
observer still holds its slot. A turn has 8 slots.

All calls of one reply must return before the model can send another reply. Consider a reply that
starts nine cells, and let the first eight run past their yield time:

```text
wait for any slot                     wait only while a cell has an observer

calls 1..8  start, yield at 11 s      calls 1..8  start, yield at 11 s
call 9      waits for a slot          call 9      waits for a slot
              |                                     |
              v                                     v
            a slot needs a `wait`                 no observer is left
              |                                     |
              v                                     v
            `wait` needs a new reply              call 9 is refused
              |                                     |
              v                                     v
            the reply needs call 9 -+             the reply is complete, and
              ^                     |             the model can send `wait`
              +---------------------+
```

On the left, each part waits for the next, and the turn never continues.

## The waiting rule

The two kinds of cells release their slots differently. A cell with an observer does so without the
model: its script ends, or a timer ends the observation. A cell without an observer keeps its slot
until the model acts, and the model cannot act while the reply is open.

A call therefore waits only while some cell has an observer. When the last observer leaves, the
waiting calls are refused, with a message that names the limit and the remedy. A free slot always
goes to the call that waited longest.

Let $y$ be the longest time that an observer may stay with its cell.

**Proposition 1.** A call with $q$ waiting calls ahead of it starts or is refused within
$(q + 1)y$.

*Proof.* Consider the call at the head of the line. Every other call of the reply has started or
stands behind it, so no new observer can appear before it moves. Each present observer leaves
within $y$.

If the script of one of them ends, a slot is free and the first call starts. Otherwise no observer
is left, and the call is refused. The head of the line therefore moves within $y$. After $q$ moves
the given call is the head. ∎

A reply with 64 calls starts 8 at once and leaves 55 ahead of the last one. With a yield time of 10
s and 1 s of grace, the last call waits at most $56 \cdot 11 = 616$ s. Short scripts free their
slots much sooner.

## Example

Suppose that a turn has two slots and a reply starts four cells. Script A ends after 2 s, and the
others run for minutes:

```text
time    slot 1        slot 2        waiting   event
0 s     A observed    B observed    C, D      the reply starts A, B, C, D
2 s     C observed    B observed    D         A ends, and C takes its slot
11 s    C observed    B alone       D         B yields
13 s    C alone       B alone       none      C yields, and D is refused
```

C receives its full yield time, which starts with its slot. D is refused after 13 s, within the
bound of 22 s for a call with one call ahead of it. The model then decides whether to stop B or C.

## Alternatives

**Refusal at once.** Every call past the limit could be refused immediately. This was the first
design. The model must then send the refused calls again, which costs one more model call for each
group of eight.

**No limit.** Each cell may use 64 MiB of heap. The memory of a turn would then follow the number
of calls in a reply.

**A limit from free memory.** The host could admit more cells when memory allows. The same reply
would then behave differently on two machines, and a replay after a crash could meet another line.

## Limits

**The number 8.** No measurement supports 8 as the best limit. It bounds the memory of a turn to
512 MiB of heap, and has no other justification.

**Timers.** Proposition 1 assumes that timers fire on time. A script that computes without a pause
holds its host and delays them. Each script has a budget of compute steps, which bounds that delay.

**The model.** TLC checks that every waiting call returns. The model has no clock, so the time in
Proposition 1 rests on the proof alone.

## Evidence

### Planted faults

The fault `wait_forever` removes the refusal, and TLC finds a call that never returns. The fault
`newest_first` offers a slot to the latest call and breaks the order of the line. A third config
confirms that the model reaches a waiting call at all.

```sh
# Each row expects a violation. The build fails if TLC finds none.
zig build spec -Dtla2tools="$TLA2TOOLS_JAR" \
  -Drows=cells-mutation-wait-forever,cells-mutation-newest-first,cells-witness-queued
```

### Sixty-four scripts in one reply

On 2026-12-11, a reply with 64 `exec` calls ran on the native host. With refusal at once, 56 of the
64 calls were refused. With the line, all 64 ran.

The earlier version ran the same calls one after another in a median of 347.0 ms. The version with
the line took 143.7 ms. It also made snapshots cheaper, so the times do not isolate the effect of
the line.

The scenario `claude-cells-queue` covers both outcomes on every binding. Ten calls in one reply all
run, eight at a time. In a later turn, eight cells yield and the ninth call is refused.

```sh
# Run the scenario on the Zig SDK against the recorded transcript.
zig build scenarios -Dscenario=claude-cells-queue
```
