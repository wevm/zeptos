# queue

A session's prompt queue. A prompt sent while a request runs waits and runs after the requests before it. A steer instead moves it into the running turn, which reads it at its next step. The host may also move a waiting prompt ahead of another or to the back.

`src/core/queue.zig` is the pure `step`, and `Queue.tla` is its model. `src/engine.zig` calls it for every send, steer, cancel, start, model call, hold, and end.

Status: approved by jxom on {{date:2026-11-18}}. A machine checks each law, and a change to a law reopens its spec, code, and mutations.

## The behavior this core follows

- **One request runs at a time, first in the queue first.** A session holds a busy flag, resumes an interrupted turn first, and otherwise starts the first pending request. Pending requests come back in send order unless the host moved one.
- **Move of a queued request.** The host puts a queued request right before another queued one, or at the back. The others keep their order around it. A move to where the request already is changes nothing, so the same move twice is one move, and a move of a request or before a request that is not queued returns `not-queued` and changes nothing.
- **A request id names one request.** Sending a known id returns the request when its prompt digest matches and a conflict when it does not, and neither writes a row.
- **Cancel of a queued request.** It ends `cancelled` without running.
- **Steer.** A steer moves a queued request's prompt to the running turn. The turn accepts it while it takes steers, and the request then ends `cancelled` with `steered: true`. A turn that no longer takes steers refuses it, and the request stays queued and returns `not-running`.
- **A repeated steer id.** A steer with an id the turn already holds is a no-op for the same prompt and an error for another.
- **The turn reads steers at step boundaries.** Before each model call, the turn moves every pending steer, in order, into the next request. A hold ends early when any steer waits.
- **The turn closes acceptance and checks in one step.** After its last hold, the turn checks its pending steers. With none, it stops accepting and ends. With some, it reads them and sends another call. The turn reads a steer before the check, and one after it stays queued.
- **Unread steers end with their turn.** Suppose a turn accepts a steer after its last step boundary, then fails or ends cancelled. That steer never reaches the model, and its request already ended `cancelled` with `steered`.

## What Claude Code does

- **Claude Code.** No vendored Claude Code bytes show how it queues or steers prompts, so this packet makes no claim about it.

## The model

Requests `1..N` are each `absent`, `queued`, `running`, or ended as `completed`, `failed`, or `cancelled`. The host sends, moves, steers, or cancels any request in any order and cancels the running one. A move is `MoveUp`, which swaps a queued request with the one ahead of it and swaps their ranks, the ghost order `StartsInOrder` reads. A move by more places is several of these, and a move toward the back is this move of the request behind, so the model checks every order the code reaches.

A running turn makes up to `MaxSteps` model calls. A reply with tool calls leads to the next call, which reads pending steers. A reply without them holds the turn (`specs/001-turn` L6), and any call may fail.

`queue.cfg` checks three requests, a queue of two, and two calls per turn. The lab also walks `queue-tight.cfg`, with a queue of one and one call per turn. It also walks `queue-wide.cfg`, with four requests, a queue of three, and three calls per turn.

## Laws

- **Q1. At most one request runs.** Inv `OneRunning`. Mutation `spec:start_while_running`, `code:start_while_running`. Test `lab:queue`.
- **Q2. Requests start in the host's order: the order they were sent, unless the host moved one.** Inv `StartsInOrder`. Mutation `spec:newest_first`, `code:newest_first`. Test `scenario:queue-full`.
- **Q3. A request id names one request: sending it again queues nothing.** Inv `OneSlotPerId`. Mutation `spec:resend_enqueues`, `code:resend_enqueues`. Test `sim:engine`.
- **Q4. A prompt reaches the model at most once, as its own request or as a steer.** Inv `PromptReadOnce`. Mutation `spec:steer_and_run`, `code:steer_and_run`. Test `scenario:queue-steer`.
- **Q5. A steer is not lost while its turn goes on: the turn reads it, it stays pending there, or the turn ended failed or cancelled.** Inv `NoLostSteer`. Mutation `spec:complete_with_pending`, `code:complete_with_pending`. Test `sim:engine`.
- **Q6. A request cancelled while queued stays cancelled and never runs.** Inv `CancelledNeverRuns`. Mutation `spec:run_cancelled`, `code:run_cancelled`. Test `sim:engine`.
- **Q7. The queue holds at most `limits.queue` requests, and the engine refuses a send past it with `queue-full`. A send with steer that the running turn takes needs no slot.** Inv `QueueBounded`. Mutation `spec:no_cap`, `code:no_cap`, and `code:steer_needs_slot`. Test `scenario:queue-full`.
- **Q8. Every request sent ends.** Property `EveryRequestEnds` under weak fairness of starting queued work and of the running turn's holds. Mutation `spec:stuck_after_finish`, `code:stuck_after_finish`. Test `scenario:two-turns`.
- **Q9. A turn takes at most 64 steers, read or not, and a steer past that stays queued to run on its own.** Inv `SteersBounded`. Mutation `spec:no_steer_cap`, `code:no_steer_cap`. Test `scenario:queue-steer-cap`.

Four witnesses show the design config is not vacuous. The turn reads a steered prompt (`WitnessSteerRead`), and the queue fills (`WitnessQueueFull`). A steer waits queued once its turn took its steers (`WitnessSteerCap`), and a send with steer enters the turn past a full queue (`WitnessSteerPastFullQueue`, with four requests).

## What the engine and the host do with it

- **`send` during a run queues.** The engine numbers the request, records its id and prompt digest, and emits `queued`. A resend of a known id with the same prompt queues nothing. With another prompt, the engine refuses it with `conflict`. Both hosts return the request as `queued`.
- **New commands.** `steer`, `send` with `steer`, and `cancel` with a `request_id` are engine commands. Their refusals cross the ABI as the statuses `queue_full`, `not_queued`, `not_running`, and `conflict`, so `src/abi.golden`, the wasm host, and the native host changed together, and `Limits` gained `queue`.
- **Each read steer is one user text message.** It follows the round's results and notices, as zeptos's recorded requests in `tests/golden/claude-tui-steer` show, and emits `run.steered`.
- **The queue survives a restart through the journal.** A queued request's record goes to the journal at send, and the engine reads the queue back at open (`specs/006-journal` J16). The `journal` packet owns that, so this model has no crash.
- **The engine keeps a window of ended requests.** It keeps each request's id and prompt digest, and a prompt only while its request waits or runs. At a turn's end, once 2,048 requests lie before every request that waits or runs, it forgets all but the newest 1,024 of them (`request_window` in `src/engine.zig`). So Q3 and Q6 hold for a resend of any of the newest 1,024 ended requests, and an older id counts as new. The model has no window: at its bound of four requests every id stays known. Status: pending jxom approval.

## Design choices

- **A count cap.** zeptos caps the queue at `limits.queue` and refuses past it with `queue-full`, since every engine buffer has a bound (AGENTS.md, Memory).
- **A steer cap per turn (Q9).** Each steer read at a hold sends another call, so a host that keeps steering, such as child completions routed into a parent, held a turn open while queued requests waited. Q8 held only because the model sends each id once. The cap is the core's array size, so it needs no new limit or status. A resumed turn counts its steers from zero.
- **A move names the request it goes before.** A move by a count of places would move twice when an inbox message is sent again after `lost`. A move before a named request, or to the back, lands in the same place however often it is sent. The journal keeps the order: a move stores every queued request's record again in the new order, and a restart reads the queue in the order of each request's last record (`specs/006-journal` J16). Status: pending jxom approval.
- **No edits in the model.** `Session.replace` replaces a queued request's text. The engine applies it to the request's text and keeps its edit receipts. The queue's state does not change, so the model leaves edits out.

## Decisions (jxom, {{date:2026-11-18}})

- **Unread steers.** If a turn accepts a steer and then fails or ends cancelled, the engine drops the steer (Q5).
- **The cap.** `limits.queue` defaults to 16, and a full queue refuses a new request with queue-full (Q7). Dropping the oldest would lose user input without telling anyone.

## Decisions (jxom, {{date:2026-12-07}})

- **The steer cap and the slotless steer.** jxom approved Q9 and the change to Q7 as written.
