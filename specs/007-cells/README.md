# cells

The live Code Mode cells of a turn. An `exec` call starts a cell and observes it. The observer takes the cell's result or, once its yield timer fires, the running status. A later `wait` call takes over a cell that runs on.

`src/core/cells.zig` is the pure `step`, and `Cells.tla` is its model. `src/engine.zig` calls it for every `exec` and `wait` call, every cell report, every settled nested call, every fired timer, and the turn's end.

Status: approved by jxom on {{date:2026-11-22}}, with the design choices below as written. A machine check covers each law, and a change to a law reopens its spec, code, and mutations.

## The behavior this core follows

- **An exec call starts and observes a cell.** An `exec` call takes the next cell id from a session counter and registers the cell as live. The cap, its line, and its refusal are zeptos's own (Design choices). It observes the cell with a yield time from the cell's pragma or the harness default.
- **The codex harness sets a default yield.** Its default is 30 s, and a yield of 10 s or more receives 1 s of grace.
- **The observer takes the result or the running status.** The observer returns `Script completed`, `Script failed`, or `Script terminated` when the cell ends, and `Script running with cell ID N` when the yield deadline passes first. A yielded cell runs on with no observer, and its output buffers for the next one.
- **A wait call names a cell.** A `wait` call answers `exec cell N not found` for a cell that does not live. It answers `exec cell N already has an active observer` for a cell that has one. Otherwise it observes the cell: with `terminate` it stops the cell, else until its own yield time, held up to 5 s while no report arrives.
- **The first wait takes an ended cell's result.** An ended cell's buffered result goes to the first wait, which removes the cell.
- **One update at a time reaches the cell.** One settled nested call goes back to the cell per cell operation.
- **The turn's end terminates its cells.** A turn that ends terminates every cell of the turn.
- **A restart thaws a cell.** A journaled turn that restarts thaws a cell a crash cut off from its snapshot (`specs/006-journal` J10), under the id it had, before the turn's first call. It runs on unobserved, with the thaw as its one operation, and counts against `limit` as a started cell does.

## What Claude Code does

- **Claude Code.** No vendored Claude Code bytes show how it runs cells, so this packet makes no claim about it.

## The model

Cells `1..K` are each `none`, `running`, `ended`, or `closed`. The model sends calls `1..M` in order, each an `exec` or a `wait` with or without `terminate` on any cell. The host answers each cell operation with a report: the cell ended, or waits on up to `MaxNested` new nested calls, and may carry printed output.

Nested calls return in any order, timers fire, and the turn may end at any time. An exec past `Cap` waits, and `Pump` offers the oldest waiting call a slot before any other event, as the engine does after each one. Before the first call, `Thaw` may start an unobserved cell with its operation in flight, as a restart's thaw does. `cells.cfg` checks two cells, four calls, one live cell, and two nested calls. The lab also walks `cells-wide.cfg`, with three cells, five calls, two live cells, and one nested call each.

## Laws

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

Three witnesses show the design config is not vacuous: an ended cell waits unobserved for a wait (`WitnessEndedWaits`), a wait observer holds past its yield (`WitnessHold`), and an exec waits for a slot (`WitnessQueued`). Two more spec mutations guard C10 and C11: `wait_forever` never refuses a waiting call, which breaks `EveryCallAnswered`, and `newest_first` offers the newest waiting call a slot first, which breaks `QueueFair`.

## What the engine and the host do with it

- **Timers are `wait` operations.** The engine sends a `wait` with the yield time in milliseconds for each observer, and a `cancel` once the cell ends first. Every `wait` answer carries the host's monotonic clock in milliseconds. A `wait` of 0 ms stamps the start of each `exec` and `wait` call.
- **The engine reads no clock.** The `wait` answers let it format wall times and how long a nested call ran.
- **Cell reports carry the clock too.** The host adds `"now"` to each report, which times the nested calls a report starts and the cell's end.
- **The native host runs timers beside tool calls.** The drive loop keeps armed timers and waits for the first of a finished command and the earliest deadline. So a nested command and its cell's yield overlap. The TypeScript host runs timers concurrently.

## Design choices

- **A count cap with a line.** zeptos caps a turn at `limit` live cells, 8, since every engine buffer has a bound (AGENTS.md, Memory). An `exec` past it waits in a line the engine keeps, which a reply's calls bound, and the engine offers the oldest waiting call a slot after every event. So a reply of 64 `exec` calls under parallel tools runs them all, 8 at a time.
- **A refusal only when nothing can free a slot.** Only an observed cell's end frees a slot before the next reply: a cell that yielded or ended unobserved keeps its slot until a `wait` call, which the model sends only after the batch. So a waiting call is refused once no live cell has an observer, and it never waits on a cell no call watches. Its wait is bounded by the observers' yield timers.
- **A waiting call's yield starts with its cell.** Its yield timer starts when it takes a slot, and its wall time counts from the call, so the time it waited shows in its result.
- **Cells end with every turn.** A turn that fails drops its cells too, so no later turn waits on them.
- **No preemption.** A steer or a background notice does not yield an observed cell early.
- **A busy cell does not yield.** A cell that computes without awaiting holds its host until it suspends, so its timer fires after. The script is not interrupted.
- **The interrupt budget carries the liveness of C10.** The model assumes that a busy cell suspends. Otherwise zembed stops it after its fuel budget runs out. With `max_checks` at zero, a busy cell can hold its call forever.
- **An observation buffers at most 1 MiB.** `Observation` in `src/core/codemode.zig` keeps up to `max_output_bytes` of text and image items between two observers. The rest drops, and the call's result ends with zeptos's own item `Output truncated: the script printed N more bytes past the 1024 KiB cap.` The cap and its text are zeptos's own.
