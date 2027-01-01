# 007. Code Mode cells

**A cell is a script that one tool call starts and that later calls can observe.
Each call returns within a bounded time, while the script may run on until its turn ends.**

## Motivation

In **Code Mode** the model writes a script that calls tools, in place of one tool call at a time. The script
can loop, branch and overlap its calls without a model call between them. Its run time has no natural
bound, since a tool that it awaits may take minutes.

A tool call must end before the model can speak again. If the script lived only as long as its call, a slow
script would block the turn or lose its work. The script and the call that started it therefore need
separate lifetimes.

Two lifetimes raise three problems. Results must reach exactly one call. A call must not wait on a script
that nobody watches. Live scripts hold memory, so their number needs a limit that cannot block a turn.

## Design

### Cells, calls and observers

An `exec` call starts a cell and becomes its **observer**, the one call that receives what the cell
reports next. A `wait` call names a cell by its id and becomes the observer of a cell without one.

The [core](../../src/core/cells/cells.blood) keeps one slot per **live** cell. A cell is live from its start until a
call takes its end or the turn ends. It runs, or it has ended and its result waits.

```mermaid
stateDiagram-v2
    [*] --> observed: exec, slot free
    [*] --> alone: thaw after a restart
    observed --> alone: yield
    alone --> observed: wait
    observed --> [*]: script ends, observer takes the result
    alone --> ended: script ends
    ended --> [*]: wait takes the result
    alone --> [*]: wait with terminate
```

The end of the turn closes a cell from any state. Ids count up through the session, so an id never
names two cells. A process that opens the session again goes on after the highest id the history says
runs on.

| Call | State of the cell | Result |
| --- | --- | --- |
| `exec` or `wait` | Ends while observed | `Script completed` or `Script failed`, with output |
| `exec` or `wait` | Runs past the yield time | `Script running with cell ID N`, with output so far |
| `wait` | Ended before the call | The result that waited |
| `wait` with `terminate` | Runs without an observer | `Script terminated`, with output so far |
| `wait` | Has an observer | `exec cell N already has an active observer` |
| `wait` | Does not live | `exec cell N not found` |

### Yields

A **yield** ends the observation and leaves the script alone. Output that the script prints afterward waits in
a buffer for the next observer.

```text
 call    exec                      wait id 1
          |                         |
 observer +=========+               +=======+
          |         |               |       |
 cell 1   +---------+---------------+-------+  script runs
          0 s       31 s            50 s    57 s
                    |                       |
 result     "running with cell ID 1"   "completed", output since 31 s
```

The yield time comes from the call or from the harness:

| Call | Default | How a call sets it |
| --- | --- | --- |
| `exec`, `codex` harness | 30 s | First line `// @exec: {"yield_time_ms": N}` |
| `exec`, `claude` harness | 10 s | The same line |
| `wait` | 10 s | Argument `yield_time_ms` |

A yield time of 10 s or more receives 1 s of grace, so a script that ends right at its limit still returns
its result.

A `wait` below 5 s with nothing to report **holds** until a report arrives or 5 s pass. A model that polls
in a tight loop then costs fewer model calls.

A script can also yield by itself through `yield_control()`. A steer from the user yields every observed
cell at once, so the next model call can carry it. A notice from a background command does not.

While a cell awaits a [tool that waits](../002-tools/README.md#slots-and-deadlines), its yield timer starts
again each time it ends, and the observation goes on. The model then receives the tool's result from
the first call, and never polls for it.

### Operations and nested calls

The host runs a cell in **operations**. An operation starts the script or delivers one answer, and it
ends when the script ends or waits. Its **report** lists the output and the **nested calls**, the tool calls
that the script now awaits.

At most one operation per cell is in flight. An answer that arrives meanwhile is **settled**: it
waits in the slot and goes out with the next operation. The [VM's cell protocol](https://github.com/wevm/zembed/blob/main/specs/javascript/018-cells/README.md)
defines what one operation does to the script.

The sandbox runs in the host's process, or on the session's [hand](../011-hands/README.md#scripts-on-the-hand).
The engine sees the same reports from both.

When a cell ends, the core cancels its remaining nested calls and its timer. The result counts the
abandoned calls by name.

### The line

A turn holds at most 8 live cells. An `exec` past the limit waits in a line, and the engine offers the oldest
waiting call a slot after every event.

The line has one danger. A reply's calls must all return before the model can send another reply. A cell
without an observer keeps its slot until a `wait`, which only a later reply can carry. A call that needs
such a slot never returns.

A call therefore waits only while some live cell has an observer. If none has, the engine refuses it:

```text
this turn already runs 8 exec cells; end one with `wait` and
`terminate: true` first
```

This rule bounds the wait. Let $y$ be the longest time that any observer may hold its cell, grace included.
Take the oldest waiting call. Within $y$, one observed cell ends and frees a slot, or every observer
yields and the call is refused.

A call with $q$ calls ahead of it therefore waits

$$
W \le (q + 1)\thinspace y .
$$

A reply with 64 `exec` calls starts 8 at once. The last one has $q = 55$ ahead of it. With the 11 s of the
`claude` harness, it waits at most $56 \cdot 11 = 616$ seconds. The bound assumes that timers fire on time.
A script that computes without a pause can delay them.

A waiting call's yield timer starts with its slot. Its reported wall time starts with the call, so the
wait shows in the result.

### Time

The engine reads no clock. Each observer's timer is a `wait` operation that the host answers after the
given milliseconds, and the engine cancels it if the cell ends first. Each answer and each report carries
the host's monotonic clock. The engine derives wall times and call durations from those values.

The native host arms its timers beside its running commands and wakes for whichever comes first. The
TypeScript host runs them concurrently.

### Limits of a script

Each cell runs in a [Zembed](https://github.com/wevm/zembed) sandbox. A script that computes without a wait
holds its host, and its yield timer fires only afterward. **Fuel** bounds that time. It counts
engine steps, and a cell that spends its budget fails.

The sandbox option `interruptChecks` (`interrupt_checks` in Zig) sets the budget. Each check costs 10,000
fuel after the first 10,000, so for $k$ checks the fuel is

$$
F = \min\left(10^4\thinspace(k + 1),\ 10^{10}\right).
$$

The default of 1,000,000 checks reaches the ceiling, and 0 selects the ceiling directly.

| Limit | Value | Past the limit |
| --- | --- | --- |
| Live cells per turn | 8 | The call waits or is refused |
| Fuel per cell | $10^{10}$ by default | The script fails |
| Heap per cell | 64 MiB by default | The script fails |
| Output between two observers | 1 MiB | The rest drops, and the result states how many bytes |
| Output of one nested call in a summary | 16 KiB | The last 16 KiB remain |
| Values stored by scripts in a session | 1,048,576 UTF-16 units | `store` throws a `TypeError` |

Eight cells can therefore hold up to 512 MiB of heap and 8 MiB of buffered output.

### Failure and restart

Every cell ends with its turn, whether the turn completes, fails or is cancelled. No later turn waits on a
script that it did not start.

If the process dies, the [journal](../006-journal/README.md#the-thaw) thaws each cell that it cut off. The
cell keeps its id and runs without an observer, with the thaw as its one operation. It counts against
the limit. New ids start after every id that the log names.

## Laws and invariants

`C` names the laws of **cells**. C10 promises progress, and the rest are state invariants. The VM has laws
with the same letter in its own repository, and the two sets are independent.

- **C1. Each open call observes exactly one cell, and a cell has at most one observer.** Inv `OneObserver`. Mutation `spec:observe_twice`, `code:observe_twice`. Test `scenario:codex-cells`.
- **C2. At most one cell operation per cell is in flight.** Inv `OneOperation`. Mutation `spec:resolve_while_busy`, `code:resolve_while_busy`. Test `lab:cells`.
- **C3. A cell's end goes to at most one call.** Inv `EndTakenOnce`. Mutation `spec:take_twice`, `code:take_twice`. Test `scenario:codex-cells`.
- **C4. The running status goes only to the observer of a running cell.** Inv `YieldsRunning`. Mutation `spec:ended_as_running`, `code:ended_as_running`. Test `scenario:codex-cells`.
- **C5. An ended cell's result is not dropped while the turn goes on: it waits for a wait call.** Inv `EndKept`. Mutation `spec:drop_ended`, `code:drop_ended`. Test `scenario:codex-cells`.
- **C6. A cell that does not run has no operation, nested call, timer, or observer.** Inv `EndedQuiet`. Mutation `spec:keep_nested`, `code:keep_nested`. Test `lab:cells`.
- **C7. When the turn ends, no cell lives.** Inv `TurnEndCloses`. Mutation `spec:end_keeps_cells`, `code:end_keeps_cells`. Test `scenario:codex-cells`.
- **C8. A turn holds at most `limit` live cells.** Inv `CellsBounded`. Mutation `spec:no_cap`, `code:no_cap`. Test `scenario:claude-cells-queue`.
- **C9. A settled nested call waits only behind an operation in flight.** Inv `ResolvePumped`. Mutation `spec:no_pump`, `code:no_pump`. Test `lab:cells`.
- **C10. Every exec or wait call receives its result, or the turn ends.** Property `EveryCallAnswered` under weak fairness of reports, returning nested calls, timers, and the engine's offer of a slot to a waiting call. Mutation `spec:forget_timer`, `code:forget_timer`. Test `scenario:codex-cells`.
- **C11. An exec past the limit waits, in call order, while an observed cell can free a slot, and the engine refuses it only when none can.** Inv `QueueFair`. Mutation `spec:no_queue`, `code:no_queue`. Test `scenario:claude-cells-queue`.

C10 assumes weak fairness: reports arrive, nested calls return, timers fire and the engine offers the line
a slot. Fuel makes the first assumption true of a script that never waits. The deadlines of the
[tools chapter](../002-tools/README.md) bound a nested call.

## Alternatives

**End the script with its call.** The protocol then needs no ids and no `wait`. A slow script loses its
work at the deadline, and a second run repeats every nested call that already took effect.

**Refuse every call past the limit.** This was the first design. It is safe, but a reply cannot know how many
slots are free, so a wide batch loses most of its calls to refusals.

**Wait for any slot.** The call then also waits on cells without observers. Eight yielded cells block the
turn forever, as the planted fault `wait_forever` shows.

**Set no limit.** The memory of a turn would grow with the number of calls in a reply, at up to 64 MiB of
heap each.

**Keep cells across turns.** A script could then serve a later request. It would also change files while
no turn runs, and a cancel would no longer stop everything that the turn began.

**Yield on a background notice.** A notice waits for the next model call without harm. A user who steers is
present, and an early yield shortens that wait.

## Verification

[Cells.tla](tla/Cells.tla) models a turn's cells and a world without order. The model may send any `exec` or
`wait`, reports and nested results arrive in any order, and timers may fire at any moment. An early yield
from a steer or `yield_control()` is therefore one of the modeled timers.

| Config | Bounds | Distinct states |
| --- | --- | --- |
| `cells` | 2 cells, 4 calls, limit 1, 2 nested calls per cell | 3,112 |
| `cells-wide` | 3 cells, 5 calls, limit 2, 1 nested call per cell | 100,184 |
| `cells-deep` | 3 cells, 6 calls, limit 2, 1 nested call per cell | 206,934 |

No config violates a law. The verdict table has 19 rows: these 3, 13 planted faults and 3 witnesses. The
witnesses show that an ended cell waits, a `wait` holds and an `exec` stands in the line.

The [lab](../../tests/labs/cells/walk.blood) drives the core along every edge of the `cells` and `cells-wide`
graphs, plus 1,000 random walks each. At each state it also sends a `wait` for a cell that never lived and
requires a refusal without a change.

All 11 planted bugs in the core fail the lab, and 8 also fail the [scenario](../../tests/scenarios/scenarios.json)
that the law names. No host reaches the other three. Both hosts answer an operation within one call, so no
answer can settle during it, and the engine forgets the id of a cancelled nested call.

[Cells.lean](lean/Cells.lean) proves C1 to C9 for every limit, any number of calls and any order of
answers. It includes cells that a restart thaws, which the model leaves out.

C10 and C11 also take the line of waiting calls and the time after the reply. New calls join the end of
the line, and the calls that leave it are the oldest (`no_overtaking`, `line_in_order`). Once the reply's
calls are out, each one gets its result (`every_call_answered`). The proof asks one thing of the host: a
timer that runs fires, unless it stops first. It holds for any number of cells, calls and slots.

The [differential lab](../../tests/labs/cells/model.blood) gives 60,122 cases to the Lean copy of `step`
and to the core, and requires equal plans and states. All 11 bugs of the core fail it, and 19 planted
faults in the proof each break it. The lab does not compare the line, which the cell loop keeps in
`pump`. `claude-cells-queue` checks that.

The model leaves out texts, durations, output limits, stored values and fuel. Scenarios such as `codex-cells`
compare the texts on every binding. The model also has no clock, so the bound on $W$ follows from the
derivation above and not from TLC.

```sh
# Model-check the chapter, walk its lab and plant its bugs.
zig build spec lab trace mutate -Dpackets=cells -Dtla2tools="$TLA2TOOLS_JAR"

# Add the two larger configs.
zig build spec lab -Dpackets=cells -Dfull -Dtla2tools="$TLA2TOOLS_JAR"

# Run each planted bug against the scenario its law names.
zig build mutants -Dpackets=cells

# Check the Lean proof, compare its model with the core and plant bugs in both.
zig build proofs -Dpackets=cells -Dlean="$LEAN"

# Run the scenario that fills the line.
zig build scenarios -Dscenario=claude-cells-queue
```

## References

- [Core](../../src/core/cells/cells.blood): `Slot`, `State`, `Event`, `Plan`, `step`, `MAX_CELLS`
- [Cell loop](../../src/cells/cells.blood): `Cells`, which the engine and a [hand](../011-hands/README.md) share
- [Result texts](../../src/cells/observation.blood) and [arguments](../../src/cells/arguments.blood): `Observation`, `parse_source`, `parse_wait`, `MAX_OUTPUT_BYTES`
- [Sandbox host](../../bindings/zig/host/cell.zig): `Cells.Limits`, `Runtime`
- [Journal](../006-journal/README.md), [turns](../001-turn/README.md) and [tool calls](../002-tools/README.md)
- [Model verdicts](tla/check.tsv), planted bugs [in the core](tla/mutations.json) and [in the proof](lean/mutations.json)

jxom approved C1 to C10 on 2026-11-22. C11 and the narrower C8 landed on 2026-12-11 under his standing
approval. A change to a law reopens its model, its code and its planted bugs.

### Prior art

- [Codex CLI's Code Mode description](https://github.com/openai/codex/blob/rust-v0.178.0/codex-rs/code-mode-protocol/src/description.rs) defines `exec`, `wait`, `yield_time_ms`, `terminate` and `yield_control()`. The chapter keeps that contract, so a model meets the interface it already uses.
- [Codex CLI's wait handler](https://github.com/openai/codex/blob/rust-v0.178.0/codex-rs/core/src/tools/code_mode/wait_handler.rs) passes a preempt signal into each observation. The early yield on a steer follows it.
- [Cloudflare's Code Mode](https://blog.cloudflare.com/code-mode/) presents tools as an API and runs the model's code in an isolate without network access. A cell likewise reaches the world only through nested calls.
- [Wang et al., CodeAct](https://arxiv.org/abs/2402.01030) uses executable code as the action space of an agent, which removes a model call between composed tools.
- [ECMA-262, section 9.5](https://tc39.es/ecma262/multipage/executable-code-and-execution-contexts.html) requires a job to run to completion before the next one starts. A yield timer therefore cannot interrupt a busy script, and fuel must bound it.

### Research

[Waiting for a free script slot](research/README.md)

[Specs](../README.md)
