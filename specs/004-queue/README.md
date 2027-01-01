# 004. Prompt queue

**The queue decides which request of a session runs next.
It also decides which new prompts the running turn reads before it ends.**

## Motivation

A session has one history, so only one request may add to it at a time. Prompts still arrive while a
turn runs: from the user, from a second device, or from a child agent that finished. Each must wait,
join the running turn or fail with a reason.

Two of these paths can lose input. A prompt can arrive while the turn decides that it is over. A
sender that lost its connection can send the same prompt twice. The queue must settle both without a
clock and within fixed memory.

## Design

### Requests

A **request** is one prompt with an ID that the sender chooses. The engine numbers requests in the
order they arrive, and the [core](../../src/core/queue/queue.blood) sees only those numbers. A request that
cannot start waits in the **queue**.

A **steer** is a prompt that joins the running turn. The turn adds it to its next model call as a
user message. The steered request never runs by itself, so it ends `cancelled` with `steered` set.

```text
                    front                       back
 queue (limit 16)   [ r4 ][ r5 ][ r6 ] <------------ send
                       |            \
                 start |             \ steer
                       v              v
 turn slot          [ r3 ]        unread steers [ r7 ]
                       |                              |
                       +------ next model call <------+
                               reads all, in order
```

The state holds two arrays of 64 numbers, a few counters and the phase of the turn slot. It takes
524 bytes per session and never allocates.

### The turn slot

The slot is `idle`, `accepting` or `closing`. An accepting turn takes steers. A closing turn has
decided how it ends and takes none.

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> accepting: start, the queue has a request
    accepting --> accepting: next call or hold, reads the steers
    accepting --> closing: hold, no steer is unread
    accepting --> idle: failed or cancelled
    closing --> idle: the turn ended
```

A turn has two **step boundaries** where it reads steers. One follows a tool round, before the next
model call. The other is the [hold](../001-turn/README.md#the-hold), after a reply without tool
calls.

At a hold the core looks for unread steers and closes the slot in one step. A steer that arrives
before that step joins the next call. A steer that arrives after it finds a closing turn and stays in
the queue. No third case exists.

A closing turn can still send calls that enforce structured output or follow a Stop hook. A steer
sent during them waits for its own turn.

A hold can wait for a background command. A steer ends that wait at once, so its delay does not
depend on the command.

### Commands

| Command | Effect | Refusal |
| --- | --- | --- |
| `send` | A new request joins the back, or starts if nothing runs | `queue-full` |
| `send` with `steer` | An accepting turn takes the prompt directly, otherwise as `send` | `queue-full` |
| `steer` | A queued request joins the running turn | `not-queued`, `not-running` |
| `move` | A queued request goes right before a named one, or to the back | `not-queued` |
| `replace` | A queued request takes a new text, once per edit ID | `not-queued`, `conflict` |
| `cancel` | A queued request ends without a run, and a running one stops its turn | `not-queued` |

A refused command changes nothing. A refused steer leaves its request in the queue, so the prompt
still runs. The refusals cross the [ABI](../../src/abi.golden) as the statuses $-7$ to $-10$.

A move names its neighbor. The same move sent twice puts the request in the same place, so a sender
that lost an answer can repeat it.

An edit changes the text and leaves the order alone. The engine keeps each edit ID with a digest, so
the same edit twice is one edit. Those receipts do not survive a restart.

### Known IDs

The engine keeps the ID of each request with a 64-bit FNV-1a digest of its text and files. A resend
with the same digest returns the request it already has. A resend with another prompt returns
`conflict`. So does one for another [hand](../011-hands/README.md), or a steer into a turn on
another hand.

A steer that joined a turn has left the queue. The engine answers its resend from its own record, and
the sender again receives `steered`.

At a turn's end the engine counts the ended requests that precede every one in use. Once 2,048
exist, it forgets all but the newest 1,024 of them. An older ID then counts as new. This is the
**request window**.

### Bounds

`limits.queue` sets the most requests that wait, from 1 to 64, and 16 by default. A turn takes at
most 64 steers, read or not. A steer that it takes needs no slot in the queue, so a full queue does
not refuse it.

Let $M$ be the cap on model calls in a [turn](../001-turn/README.md#the-call-cap). If no request
moves ahead, the request at place $k$ starts after at most $k$ turn ends: the running turn and the
$k - 1$ before it. It waits for $w$ model calls, where

$$
w \le k\thinspace M \le 64\thinspace M .
$$

With both defaults the last of 16 requests waits for at most 8,000 calls. The steer cap bounds the
holds too. Each hold that a steer extends reads at least one, so steers extend at most 64.

### Failure and restart

A turn can fail, or its user can cancel it, between a steer's arrival and the next step boundary.
That steer never reaches the model. Its request already ended as `steered`, so the engine drops the
prompt and starts the next request.

The queue survives a restart through the [journal](../006-journal/README.md). The engine stores a
record at each send, and a host accepts the send only once the record is durable. A move or an edit
stores the waiting requests again in their new order.

A restarted turn puts its unread steers back and counts from them. It can therefore take more than 64
steers across several processes, and at most 64 in each.

## Laws and invariants

`Q` names the laws of the **queue**. Q8 promises progress, and the rest are state invariants.

- **Q1. At most one request runs.** Inv `OneRunning`. Mutation `spec:start_while_running`, `code:start_while_running`. Test `lab:queue`.
- **Q2. Requests start in the host's order: the order they were sent, unless the host moved one.** Inv `StartsInOrder`. Mutation `spec:newest_first`, `code:newest_first`. Test `scenario:queue-full`.
- **Q3. A request id names one request: sending it again queues nothing.** Inv `OneSlotPerId`. Mutation `spec:resend_enqueues`, `code:resend_enqueues`. Test `sim:engine`.
- **Q4. A prompt reaches the model at most once, as its own request or as a steer.** Inv `PromptReadOnce`. Mutation `spec:steer_and_run`, `code:steer_and_run`. Test `scenario:queue-steer`.
- **Q5. A steer is not lost while its turn goes on: the turn reads it, it stays pending there, or the turn ended failed or cancelled.** Inv `NoLostSteer`. Mutation `spec:complete_with_pending`, `code:complete_with_pending`, `spec:steer_after_close`, and `code:steer_after_close`. Test `sim:engine`, `scenario:queue-closing`.
- **Q6. A request cancelled while queued stays cancelled and never runs.** Inv `CancelledNeverRuns`. Mutation `spec:run_cancelled`, `code:run_cancelled`. Test `sim:engine`.
- **Q7. The queue holds at most `limits.queue` requests, and the engine refuses a send past it with `queue-full`. A send with steer that the running turn takes needs no slot.** Inv `QueueBounded`. Mutation `spec:no_cap`, `code:no_cap`, and `code:steer_needs_slot`. Test `scenario:queue-full`.
- **Q8. Every request sent ends.** Property `EveryRequestEnds` under weak fairness of starting queued work and of the running turn's holds. Mutation `spec:stuck_after_finish`, `code:stuck_after_finish`. Test `scenario:two-turns`.
- **Q9. A turn takes at most 64 steers, read or not, and a steer past that stays queued to run on its own.** Inv `SteersBounded`. Mutation `spec:no_steer_cap`, `code:no_steer_cap`. Test `scenario:queue-steer-cap`.

Q3 and Q6 hold for the IDs that the request window keeps, which include the newest 1,024 requests
that ended.

Q8 assumes weak fairness of two actions: a queued request starts while the slot stays idle, and a
running turn reaches a hold. The [turn chapter](../001-turn/README.md) checks the second in its own
model. Q8 also assumes finitely many requests. A sender that forever moves new requests ahead can
starve one.

## Alternatives

**Check for steers, then close the turn.** Two steps are easier to place in an engine. A steer that
lands between them is accepted and never read.

**Drop the oldest request when the queue is full.** The newest prompt then always enters. The sender
of the dropped one already has its acceptance. A refusal reaches a sender who can act on it.

**Leave the steers of a turn unbounded.** A parent agent receives a steer for each child that
finishes. A steady stream of them can hold one turn open while queued requests wait. The cap adds no setting
and no status.

**Move a request by a number of places.** The command is shorter. Sent twice after a lost answer, it
moves the request twice.

**Return an unread steer to the queue when its turn fails.** The prompt would run without the work it
refers to. Its request also already reported an end, and it cannot report a second one.

### Decisions

- **The cap refuses.** `limits.queue` is 16 by default, and a full queue refuses a new request.
- **Unread steers end with their turn.** A failed or cancelled turn drops them, as Q5 states.
- **A steer continues a hold as a notice does.** The turn sends its next call with the steer in it.

## Verification

[Queue.tla](tla/Queue.tla) models requests that a host sends, moves, steers and cancels in any order.
A turn makes a bounded number of calls with tools, and any call may fail. A turn that closed may make
more calls before it ends. A move in the model swaps two neighbors, and a longer move is several
swaps.

| Config | Requests | Queue | Calls with tools | Steers per turn | Distinct states |
| --- | --- | --- | --- | --- | --- |
| `queue` | 3 | 2 | 2 | 1 | 2,422 |
| `queue-tight` | 3 | 1 | 1 | 1 | 1,786 |
| `queue-big` | 4 | 4 | 3 | 1 | 82,965 |
| `queue-wide`, deep | 4 | 3 | 3 | 2 | 94,821 |
| `queue-deep`, deep | 5 | 5 | 2 | 1 | 2,255,466 |

TLC finds no violation in any row. Ten planted faults in the model each violate their law. Five
witnesses show that the model reaches a read steer, a full queue, a turn at its steer cap, a steer
past a full queue and a call after the turn closed.

[Queue.lean](lean/Queue.lean) proves the laws for every capacity, every steer cap and any sequence of
commands. `step_balances` keeps a ledger: a request enters once and leaves once, at every event.
`ends_once` and `all_end` follow from it. `steers_balance` keeps the same ledger for steers, and
`fifo` proves the order of starts.

`waits_bounded` proves the bound under [Bounds](#bounds): without a move, a request with $k$ ahead of
it waits for at most $k$ starts. Twelve planted faults in the proof each break it.

The proof speaks about a Lean copy of `step`. The [differential lab](../../tests/labs/queue/model.blood)
gives 41,416 event sequences to the copy and to the core, and requires equal plans and states.

The [lab](../../tests/labs/queue/walk.blood) walks the core along every edge of the `queue` and
`queue-tight` graphs, and of `queue-wide` in the full run. At each state it also sends the events that
the model does not allow there. Each must return a refusal that changes nothing.

Eleven planted faults in the core fail the lab and the differential lab. Ten of them also fail the
scenario or simulation that their law names. No host reaches the eleventh, a start while a turn runs,
since the engine asks only when it is idle.

The [engine simulation](../../bindings/zig/sim/engine.zig) sends random commands to the real engine and
crashes it between them. It runs 300 seeds on each change and 1,000 in the full run. The scenarios
`queue-restart` and `queue-blocked-restart` cover the queue across a restart on every binding.

The model leaves these parts out:

- **Prompt text.** Digests, conflicts and edits belong to the engine, and scenarios check them.
- **The request window.** Every ID of the model stays known.
- **A crash.** The [journal chapter](../006-journal/README.md) owns the stored order.

No check compares recorded engine traces with this model.

```sh
# Model-check the chapter, walk its lab and plant its bugs.
zig build spec lab trace mutate -Dpackets=queue -Dtla2tools="$TLA2TOOLS_JAR"

# Add the deep rows and the deep lab walk.
zig build spec lab -Dfull -Dpackets=queue -Dtla2tools="$TLA2TOOLS_JAR"

# Check the Lean proof, compare its model with the core and plant bugs in both.
zig build proofs -Dpackets=queue -Dlean="$LEAN"

# Run each planted bug against the scenario or simulation its law names.
zig build mutants -Dpackets=queue

# Run the engine simulation over its gate seeds.
zig build sim -Dsim=engine
```

## References

- [Core](../../src/core/queue/queue.blood): `State`, `Event`, `Plan`, `step`, `MAX_LIMIT`, `DEFAULT_LIMIT`
- [Engine](../../src/engine): `Request`, `retire`, `REQUEST_WINDOW`
- [Turns](../001-turn/README.md), [journal](../006-journal/README.md) and [session inbox](../008-inbox/README.md)
- [Model verdicts](tla/check.tsv), planted bugs [in the core](tla/mutations.json) and [in the proof](lean/mutations.json)

jxom approved the laws on 2026-11-18, and Q9 with the slotless steer of Q7 on 2026-12-07. He approved
the request window and the stored order on 2026-12-26. A change to a law reopens its model, its code
and its planted bugs.

### Prior art

- [POSIX, pthread_cond_wait](https://pubs.opengroup.org/onlinepubs/9799919799/functions/pthread_cond_wait.html) releases a mutex and blocks as one atomic step, so no wakeup falls between them. Q5 closes a turn by the same rule.
- [Claude Code, interactive mode](https://code.claude.com/docs/en/interactive-mode) passes a waiting message to the model after the running tool calls, within the same turn. A steer reads at that boundary.
- [IETF draft, Idempotency-Key](https://www.ietf.org/archive/id/draft-ietf-httpapi-idempotency-key-header-07.txt) forbids one key for two payloads and suggests a fingerprint to detect it. Known IDs carry a digest for that reason.
- [TigerBeetle, Tiger Style](https://github.com/tigerbeetle/tigerbeetle/blob/a2a3c7064519e08233abe26c54a43fca2f9ad9bc/docs/TIGER_STYLE.md) puts a fixed upper bound on every loop and queue. Q7 and Q9 follow it.

### Research

[Messages that arrive as a turn ends](research/README.md)

[Specs](../README.md)
