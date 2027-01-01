# 011. Remote hands

**A hand is a process that runs a session's tool calls, often on another machine.
The brain keeps a ledger of the requests it sent, so a lost connection never makes a call run twice.**

## Motivation

A tool call that crosses a network can fail between its effect and its answer. The hand may have run
the command, may still run it or may never have received it. A wrong guess repeats a change to the
machine or reports work that never happened.

Both sides can also restart, and the hand cannot keep replies forever. The protocol must separate
"never received" from "no longer remembered" and bound what the hand stores.

The machine that runs commands is also the least trusted part of a session. The keys that pay for
model calls must stay away from it.

## Design

### Brain, hand and request

The **brain** is the host that runs the engine and holds the session's log. A **hand** holds a
workspace and runs calls on it. A **request** carries one tool call to the hand under a numeric ID,
and a **reply** carries its result back.

The **ledger** is the brain's table of requests in memory. The [core](../../src/core/hands/hands.blood)
decides each move from it. The hand has its own rules for what to run and what to
[remember](../../src/hand/memory.blood).

```text
        brain                                             hand
+----------------------+                         +----------------------+
| provider keys        |   catalog, runtime ID   | workspace            |
| journal              | <---------------------- | runtime ID           |
| ledger, in memory    |   request, ack, resume  | running calls        |
|   id -> phase        | ----------------------> | kept replies by      |
|   id -> connection   |   reply                 |   session and id     |
|   id -> runtime      | <---------------------- |                      |
+----------------------+                         +----------------------+
```

The hand opens each connection with a **catalog** of its tools, its directory and its **runtime ID**.
A hand draws that ID at random when its process starts. A changed ID therefore means that the hand
restarted and lost what it held.

The brain refuses a catalog without a runtime ID. A restarted hand would otherwise pass for the old
one, and its `NOT_RECEIVED` would report a call that ran as one that did not.

### The ledger

The ledger stays in memory. The [journal](../006-journal/README.md) is the durable record and stores
the call's intent before the request goes out (J3). After a brain dies, the restarted turn reports the
call as interrupted and never sends it again (J4).

```mermaid
stateDiagram-v2
    [*] --> admitted: call reaches the host
    admitted --> recorded: request row written
    recorded --> sent: request frame
    sent --> sent: reconnected, same runtime, resume frame
    sent --> stored: reply row written
    stored --> acked: ack frame
    sent --> unknown: new runtime, or no answer in time
    acked --> done: value, or not dispatched
    unknown --> done: unknown
```

A request goes out once, on the connection that its row names. After a drop, the brain sends
`resume` with the ID on the next connection, and never the request again.

An **ack** permits the hand to free a reply. For a call inside a [cell](../007-cells/README.md), the
brain acks after the journal stores the result. For a direct call it acks once it reads the reply.

A brain that dies between that ack and the journal append reports the call as interrupted.

### Outcomes

| What the brain learns | Outcome | Text the model reads |
| --- | --- | --- |
| `NOT_RECEIVED`, from the same runtime | Not dispatched | `The hand's connection dropped before the hand received this call, so it did not run.` |
| A new runtime ID (HAND_RESTARTED), or no answer in time (NOT_ANSWERED) | Unknown | `The hand's connection failed while it held this call, so its outcome is unknown and it was not retried.` |
| Any other reply | Value | The tool's output, or the hand's error |

The ledger counts every reply except `NOT_RECEIVED` as a value. That includes a refusal and
`not_kept` below, whose text states whether the call ran. After a frame that it cannot read, the
brain marks every open request unknown, since the frame may have answered any of them.

### Lost connections

A dropped WebSocket is dialed again every 500 ms while less than $g = 30$ s has passed. Each dial has
a deadline of $h = 40$ s for the upgrade and the catalog. The last dial starts before $g$, so a
request without a hand becomes unknown after

$$
T < g + h = 70\ \text{s} .
$$

The native brain leaves the name lookup and the TCP connect outside $h$, and the system bounds them.
The Swift brain cuts the last handshake short, so its $T$ is about $g$.

A hand serves one brain at a time. It lets the calls of a dropped connection finish before it sends
the next catalog. A call that runs more than $h$ past the drop therefore reads as unknown, although
the hand finishes it. With the Swift brain that limit is $g$.

The hand sends a ping every 20 s and drops a brain that stayed silent for a whole period. The brain
has no such timer. If the network fails without an error, a brain waits until the system reports
the loss or the user cancels.

### What the hand remembers

The hand keys each reply by the session its request names and by the request ID. A request asks for
this with the flag `resumable`, which the brain sets when the catalog offers it.

```text
 resumable IDs that ran and were never acked, oldest to newest

   ranges of old IDs        dropped IDs           kept replies
   at most 4,096            at most 4,096         at most 256, 16 MiB
 +------------------------+---------------------+---------------------+
 | [first..last] [..] [..]| id  id  id  id  id  | id: reply  id: reply|
 +------------------------+---------------------+---------------------+
   not_kept                 not_kept              the same reply again

 any other ID:  a request runs, and a resume answers NOT_RECEIVED
```

Past 256 replies or 16 MiB, the hand **drops** the oldest reply and keeps only its ID. The newest
reply always stays. A dropped ID answers `not_kept`, an error that calls the outcome unknown and
states that the operation did not run again.

At most $256 + 4{,}096 = 4{,}352$ IDs keep an entry of their own. Older ones join ranges of adjacent
IDs. When the ranges fill, the hand closes the smallest gap between two of them. That can refuse a
fresh ID in the gap, and never runs an old one again.

| State of the ID | Repeated request | Resume |
| --- | --- | --- |
| Reply kept | The reply | The reply |
| Call still runs | The reply, at its end | The reply, at its end |
| Reply dropped | `not_kept` | `not_kept` |
| Ran without `resumable` | Runs again | An error, outcome unknown |
| Never received | Runs | `NOT_RECEIVED` |

A `resume` names IDs without a session. The hand answers `not_kept` when two sessions hold a reply
under that ID, and for any unknown ID at or below a **high-water mark**. The mark is the highest ID
that left the dropped list.

An ack also names IDs only, and frees them in every session. An acked ID leaves no trace, so a brain
must never name an ID after its ack.

### Files the model read

A Claude Write over a file fails until the model has read it, unless the session is new. The hand
knows only the reads that its own process served. The brain therefore sets the flag `fresh` on a
`Write` when both hold:

- **No past.** The session, or the agent that calls, started in this process of the brain.
- **One hand process.** The catalog still has the `runtime_id` of the first connection.

Without the flag, the hand asks for a Read of any file that it never served. An older brain sends no
flag, and an older hand ignores it.

### Tools per harness

A hand serves the claude and codex catalogs at once. A request from the generic, gemini or grok
harness therefore names the tools of its harness in `selected_tools`, and the hand refuses any other.
The grok harness calls `Bash`, `Read` and `Edit` under its own names.

A selection without `TaskStop` belongs to a model that cannot stop a background command. The hand
then ends each Bash command at its timeout. The plain harness has no tools and takes no hand.

### Request IDs

Replies outlive a connection, so two brains that count from 1 would read each other's replies. Each
attachment draws its first ID at random from 1 to $2^{52}$ and counts up. JavaScript reads integers
exactly up to $2^{53}$.

Two attachments that send $m$ and $n$ requests overlap with probability at most

$$
\frac{m + n - 1}{2^{52}} ,
$$

which is below $4.5 \times 10^{-10}$ for a million requests each.

### Concurrency and frames

Calls to one hand go out side by side, at most 64 on a connection of the native brain. A session and
a hand each run at most 16 at once. The hand runs the Claude tools and `sh.command` one at a time.
`exec_command` and `apply_patch` wait for none of them, so an agent on another harness works while its
lead's Bash runs.

`CancelTurn` waits for the requests before it in TypeScript and Swift, whose sessions do not wait for
its reply. The native session waits for the reply, so it sends `CancelTurn` beside the calls of other
agents.

The brain runs [cells](../007-cells/README.md) itself and sends each nested call as its own request,
even to a hand that offers cells. A hand still accepts `Execute` and `Wait` from older brains.

### Scripts on the hand

The Zig SDK's option `cells: .hand` moves the sandbox to the hand. The brain keeps the cell loop, the
journal and the snapshots, so model-written code never runs in the brain's process. Nothing falls back
to the brain: a hand that cannot run a script fails it.

Each cell [operation](../007-cells/README.md#operations-and-nested-calls) becomes a `CellStep`, and its
report returns in the reply. A nested call in the report goes to the hand as any other request.

| Request | Effect on the hand |
| --- | --- |
| `CellStep` | Takes a piece of an operation's payload, and runs the operation at the last piece |
| `CellRead` | Returns the next piece of a report |
| `CellDrop` | Drops one cell, or every cell of the session |

A thaw or a report with a snapshot can exceed a frame, so both travel in pieces of 512 KiB. A payload
holds at most 64 MiB. A hand runs at most 64 steps at once, beside the 16 calls, so a long command never
holds up a script. It refuses a step past that, and a `CellDrop` waits for no step.

Steps run beside the brain's loop. A steer or a cancel therefore does not wait for a script that
computes. The script goes on until its step ends, and fuel bounds that time.

The cells outlive a dropped connection. A step that the hand never received goes out again. Each step
carries `run`, which the brain draws at random for each attachment. A brain that restarted has another
`run`, so the hand drops the old cells, and the brain thaws its own from the journal. If the hand
restarts, its scripts end with an error, although the brain holds their last snapshots.

A hand keeps the cells of at most 64 sessions. One more replaces the session that ran no step for the
longest time.

A message holds at most 1 MiB in each direction, and a longer one ends the connection. The hand
therefore sends no reply longer than 1 MiB less a frame header. The call that made it reads as an
error that states the size.

A brain's requests announce 64 MiB as `max_frame_bytes`, which only lowers that bound. An older brain
is safe without a change of its own.

### Transports

A brain dials a WebSocket at `ws://` or `wss://`, or starts a command and exchanges one JSON frame
per line over its stdin and stdout. The code calls the stdio form D-7. Its hand ends with the pipes,
so a drop leaves the open requests unknown.

In TypeScript and Swift a host may also pass a WebSocket that it opened. A host that declares the
hand's directory leaves the hand **parked** until the first request, and again some idle time after a
turn. A hand that reports another directory runs nothing.

### Credential separation

The engine never holds a credential. The host adds the provider's key to each model call, and no
frame has a field for one. The hand's own token travels in the WebSocket upgrade, as `authorization`
or behind a proxy as `x-zeptos-hand-token`.

`zeptos hand` listens without TLS only on a loopback address. Commands start without the variables
whose names have a part such as `KEY`, `TOKEN` or `SECRET`. They still hold every other right of the
hand's process.

## Laws and invariants

`H` names the laws of remote **hands**. H1 to H5 and H9 are state invariants, and H6 promises
progress. H7 and H8 covered a stale brain and a lazy start. jxom dropped them on 2026-11-25, since
no host used their code.

- **H1. No frame to a hand carries a credential.** Inv `NoCredential`. Mutation `spec:leak_key`, `code:leak_key`. Test `replay:the frames to the hand hold`.
- **H2. A call runs at most once on its hand, across reconnects and hand restarts.** Inv `Once`. Mutation `spec:resend_unknown`, `code:resend_unknown`. Test `zig:bindings/zig/host/hand_server.zig#a brain whose connection drops mid-call dials again and resumes it, so the call runs once`.
- **H3. A committed outcome is what happened. It holds a value the hand ran, `not dispatched` only for a call the hand never ran, and `unknown` only after the hand restarted or the deadline passed.** Inv `Honest`. Mutation `spec:cross_replies`, `code:cross_replies`. Test `sim:hands`.
- **H4. A hand receives a request only after its step is durable and its request row is in the ledger.** Inv `Folded`. Mutation `spec:skip_record`, `code:skip_record`. Test `lab:hands`.
- **H5. The brain acks a reply only after the ledger holds it, and until then the hand keeps it and sends it again on `resume`.** Inv `AckAfterStore`. Mutation `spec:ack_before_store`, `code:ack_before_store`. Test `lab:hands`.
- **H6. Every call ends with a stored reply, a stored unknown outcome, or a cancel.** Property `Settles` under weak fairness of the brain and the hand. Mutation `spec:forget_pending`, `code:forget_pending`. Test `sim:hands`.
- **H9. A call goes to the hand its route names, and the brain stores a reply only for the session and call it answers.** Inv `Routed`. Mutation `spec:mangle_runtime`, `code:mangle_runtime`. Test `sim:hands`.

H4 and H5 claim an order in memory and no durability. J3 and J4 supply the durable half.

H6 assumes that the brain takes each step it can, that a reconnect eventually succeeds and that the
hand finishes each call. It also assumes a finite number of drops, restarts and deadlines. In the
code, a limit on reconnects replaces the second assumption. Nothing bounds the third.

## Alternatives

**Journal the ledger's rows.** A restarted brain could then read the reply that the hand kept, in
place of `interrupted`. It costs two more synced appends per call and request IDs that survive the
brain. J4 already forbids the second run, so jxom kept the ledger in memory on 2026-12-07.

**Send the request again under its ID.** A hand that kept its memory would answer from it. A restarted
hand has no memory and would run the call a second time. `resume` carries no operation, so it can
never start one.

**Keep every reply until its ack.** The model does this. A brain that never returns leaves its replies
behind for the life of the hand, and nothing limits their number.

**Answer `NOT_RECEIVED` for a forgotten ID.** The hand would need no memory past its replies. The
brain would then report that a finished command did not run, and the model would repeat it.

## Verification

[Hands.tla](tla/Hands.tla) models the brain's ledger, one hand and the frames between them. The
connection may drop with every frame in flight, the hand may restart and a request may pass its
deadline. Each of those spends one environment event.

| Config | Bounds | Result |
| --- | --- | --- |
| `hands` | 1 session, 2 calls, 2 environment events | 33,994 states, no violation |
| `hands-routed` | 2 sessions, 1 call each, 2 environment events | 33,994 states, no violation |

Seven planted faults in the model each violate their law. Three witnesses show that the design
reaches a reply recovered by `resume`, a call that was not dispatched and an unknown outcome.

jxom's decision asked for two calls per session in `hands-routed`. That size did not finish in
3 minutes, and the smaller bound waits on jxom's answer.

Two Lean files prove the laws without those bounds:

- [Hands.lean](lean/Hands.lean) takes any number of calls, drops, restarts and deadlines. `hands_are_honest` joins H2 and H3, `frames_follow_rows` is H4 and H5, `reply_is_routed` is H9, and `one_outcome` gives each call one outcome. For H6, `calls_never_stick` finds a next move for every open call, and only a new connection raises its `rank`.
- [Memory.lean](lean/Memory.lean) takes any bounds on what the hand remembers and any order of requests, ends, acks and reconnects. `runs_once` is H2, `resume_is_honest` is H3, and `memory_is_bounded` holds each part to its bound.

Two labs compare the Lean copies with [the ledger](../../tests/labs/hands/model.blood) and
[the memory](../../tests/labs/hands/memory.blood) over 1,500 random runs each. Twenty-two planted
faults in the copies each break a proof, and 27 in the Blood code fail the labs.

The [lab](../../tests/labs/hands/walk.blood) walks the core along every edge of both graphs and 1,000
random walks of each. It compares each plan, phase, connection and runtime, and the bytes of each frame.

Seven planted faults in the core cover the seven laws. Five fail a replay, a host test or the
simulation. No host reaches the other two, `skip_record` and `ack_before_store`, since the host writes
a row and reads it in one step. The lab catches those.

The [simulation](../../bindings/zig/sim/hands.zig) runs the real native brain and hand through a proxy that
delays data and cuts the link at any byte. It restarts hands, some of them while they send, crashes
brains, adds a second brain and parks hands. Each call edits its own file, so a second run and a
crossed reply both show.

A pull request runs 200 seeds, and the main branch runs 2,000. Five planted faults, three in the
hand and two in the brain's connection, must fail it.

The model leaves out:

- **Forgotten replies.** The model's hand keeps every reply until its ack. `Memory.lean` proves the bounds, and the recorded probes in `hand-kept-bound` run them.
- **A restarted brain.** The model has one brain and no random IDs. The simulation covers both.
- **A cancel.** H6 names it, and the simulation covers it.
- **The step in H4.** `Folded` reads the request row. The order between the step and the request is J3's.

Known gaps in the code:

- The TypeScript and Swift brains follow the same rules in [Hand.ts](../../bindings/ts/src/internal/Hand.ts) and [Hand.swift](../../bindings/swift/Sources/Zeptos/Hand.swift) without the core. Only host tests and shared scenarios check them.
- No check fails when the native brain ignores which connection a frame was planned for.

```sh
# Model-check the chapter, walk its lab and plant its bugs.
zig build spec lab trace mutate -Dpackets=hands,sim-hands -Dtla2tools="$TLA2TOOLS_JAR"

# Check the Lean proofs, compare their models with the Blood code and plant bugs in both.
zig build proofs -Dpackets=hands -Dlean="$LEAN"

# Run each planted bug against the integration check its law names.
zig build mutants -Dpackets=hands

# Run the simulation over its seeds, then replay one seed with its trace.
zig build sim -Dsim=hands
zig build sim -Dsim=hands -Dseed=7
```

## References

- [Ledger](../../src/core/hands/hands.blood): `State`, `Event`, `Plan`, `step`, `act`, `push_request`, `push_ack`, `push_resume`
- [Frames](../../src/core/remote/read.blood) and [WebSocket framing](../../src/core/websocket/websocket.blood)
- [Native brain](../../bindings/zig/host/hand.zig): `Hand.dial`, `Hand.spawn`, `Hand.lazy`, `Hand.request`
- [Hand's decisions](../../src/hand/server.blood): `Server.receive`, its [memory](../../src/hand/memory.blood): `keep`, `acked`, `repeated`, `resumed`, and the [native server](../../bindings/zig/host/hand_server.zig) that runs them
- [Journal](../006-journal/README.md), [cells](../007-cells/README.md) and [delegated commands](../012-delegate/README.md)
- [Model verdicts](tla/check.tsv), [planted bugs in the core](tla/mutations.json), in the hand's [server](dst/hands.mutations.json) and [memory](dst/hands_memory.mutations.json), [in the connection](dst/hands_brain.mutations.json), and in the proofs of [the ledger](lean/mutations.json) and [the memory](lean/memory.mutations.json)

jxom approved the laws on 2026-11-19, and the restated H4 and H5 on 2026-12-07.
A change to a law reopens its model, its code and its planted bugs.

### Prior art

- [Birrell and Nelson, Implementing Remote Procedure Calls](https://web.eecs.umich.edu/~mosharaf/Readings/RPC.pdf) breaks a binding when the exporter restarts, as the runtime ID does. A failed call there ran once or not at all, which is the unknown outcome.
- [RFC 8881 §2.10.6.1][rfc8881] shows that a cache keyed by opaque IDs must hold every reply to be exact. A bounded hand therefore needs `not_kept`.
- [Lee et al., RIFL](https://web.stanford.edu/~ouster/cgi-bin/papers/rifl.pdf) deletes a completion record once the client acknowledges its result, as an ack frees a kept reply.
- [TigerBeetle's client sessions](https://docs.tigerbeetle.com/reference/sessions/) take a new random ID after each restart, and requests of an evicted session never execute. Random first IDs and refused old IDs make the same choice.
- [RFC 6455 §5.5.2][rfc6455] defines the ping that the hand uses to find a silent brain.

[rfc6455]: https://www.rfc-editor.org/rfc/rfc6455.html#section-5.5.2
[rfc8881]: https://www.rfc-editor.org/rfc/rfc8881.html#section-2.10.6.1

### Research

[Remembering remote calls in bounded memory](research/README.md)

[Specs](../README.md)
