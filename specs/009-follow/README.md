# 009. Shared sessions

**A shared session runs on several devices over one remote store.
Each device keeps its input and a copy of the log, and one process at a time runs the turns.**

## Motivation

A session opened on a laptop and a phone has two places that accept input and one conversation. The
network between them fails often, and an app closes at any moment. Input must appear at once,
survive a restart and run exactly once, in the order in which the user wrote it.

These demands pull apart. To show input at once, a device must act before the remote store has it.
To lose nothing, it must send again after an unclear failure. To run nothing twice, the second
attempt must find the first.

## Design

### Devices, the brain and the store

A **device** is one place with its own disk, such as a phone or a browser profile. It may run
several processes on that disk. The **remote store** holds the truth in three logs. Each append
names the length that the writer expects, and the store refuses any other.

The **brain** is the process that holds the session's [lease](../008-inbox/README.md) and runs its
turns. It is a device with model providers, or the **fallback**, a brain that the server starts.
Every other device **follows**.

```text
device's own store                    remote store
  pending/<id>  unsettled inputs        inbox/<id>    messages, the lease
  log/<id>      copy of the event log   journal/<id>  what a brain resumes
  inbox/pending/<id>  device's lease    log/<id>      events to show
  file/<id>/<sha256>  a prompt's file   file/<id>/<sha256>  the same rows

  file:   file/<id>/<sha256> --> file/<id>/<sha256> --> brain, and any device that shows it
  input:  pending/<id> --> inbox/<id> --> brain --> journal/<id>
  output: brain --> log/<id> --> copy --> screen
```

Any device may append to the inbox. Only the brain appends to the journal and the event log. Both
stores need `append_fenced`, which checks in the same transaction that the writer's lease row is
still the last one. A session does not open on a store without it.

### The life of an input

```mermaid
stateDiagram-v2
    [*] --> pending: stored, then shown
    [*] --> full: 64 inputs pending
    pending --> sent: message in the inbox
    sent --> pending: the claimer's term ended
    sent --> refused: the brain refuses
    pending --> refused: never sent, and refused for good
    pending --> withdrawn: never sent, and taken back
    sent --> admitted: the journal holds it
    pending --> admitted: this device is the brain
    admitted --> dropped: the copy shows it
```

The device writes an input to `pending/<id>` before it shows it. The network takes no part in that
step. At most `limits.pending` inputs wait, 64 by default. The next one fails with `pending-full`.
An input over 16 MiB fails with `too-large`. No server takes one, and it would hold back every
input after it.

The list holds a request once. When two processes of a device keep the same request at once, the
second append conflicts, and its writer finds the request in the list.

**One input is on its way at a time.** The next one leaves once the brain answered the one before.
That answer follows a journal append, not the end of a turn, so three inputs take three round trips
and may queue behind one running turn.

**A lost input goes again.** If the brain claimed a message and its term ended without an answer, nobody
will answer. The device sends the input again under its request id. A journal that holds the id
answers `existing`, so the resend runs nothing twice.

**A device that is the brain skips the inbox.** It admits its own oldest input into the journal, unless
that input is already on its way as a message.

### Files

A prompt's files go up ahead of it, so a large one delays no row of the inbox, and a device reads a
file only when it shows it. A command names each file by its SHA-256 and its size.

The device cuts a file's base64 every 512 KiB into the rows of `file/<session>/<sha256>` in its own
store. Its sync appends the same rows to the remote store, one at a time, and reads new rows between
two of them. A row either lands at its place or conflicts, so an upload that stopped goes on from
the scope's length. The device finds that length with a binary search.

The device writes the input's `try` row only once the remote store holds every row of its files. A
later process therefore trusts that row and uploads nothing again. Until then the user may still
take back the input.

The brain joins the rows, checks them against the digest, and gives the engine the data. It answers
`invalid-command` for a file that is missing or differs. It reads only its own session's files, so a
prompt cannot name another session's. Uploads need the server's leave to `append` to a scope of
`file/<session>/`.

The files of one prompt hold at most 22 MiB, which is 29 MiB in base64. Anthropic's Messages API
takes requests of 32 MiB. A brain on a device answers `too-large` once a prompt and its files pass
about 9 MiB, since the server takes 16 MiB for one row of its journal, and that row holds both.
Nothing deletes a file's rows.

### Agents and the model

A device follows an agent as a session of its own: it opens the agent's session id with
`inbox: false`. The agent's log syncs as any log does. The brain publishes the agent's deltas on
`sessions/<agent's session id>/live`.

A prompt to an agent and a switch of the model go to the brain at once, as a cancel does. The device
keeps neither, so both fail without a network. The brain runs the agents of its session, so the
device sends an agent's prompt under the lead's session.

A session that holds a lease stores each switch as a row of `model/<id>`:

```text
{"model":"claude-sonnet-5-5","over":"claude-opus-5-5"}
```

`over` is the model that the host's options named. A later process opens the session on `model` while
its options still name `over`. When they name another model, the host's choice wins, and a row
records it. The old switch then stays gone when the host names its first model again.

### Two facts before an input leaves the list

The brain publishes `input.accepted` to the event log before the journal record lands. A crash
between the two leaves a row in the log for a request that no journal holds. The row and the answer
therefore prove different things:

| Fact | What it proves | Result of a drop on it alone |
| --- | --- | --- |
| The brain answered | The journal holds the input, so no crash loses it | The input vanishes from the screen until its row arrives |
| The copy names it | The user sees it in the conversation | A crash of the brain loses it |

The device drops an input only with both. The two facts arrive in either order.

### Refusals

A device reports an input as refused in two cases. The brain refused the message that is on its way,
or the server refused an input that was never sent. An input whose earlier attempt has an unknown
outcome may already run, so the device keeps it.

The user takes back an input under the same rule. One that no process tried to send ends at once as
`cancelled`, also offline, and never runs. A cancel of any other waits until a brain holds the input,
and then names it there. The laws count an input that was taken back as refused.

After a restart, the device ignores messages that an earlier process sent, and sends the input
again. An old message may carry a refusal although a later one with the same id ran.

`pending/<id>` records what a new process needs to decide this:

| Row | Meaning |
| --- | --- |
| `{"add":COMMAND}` | The user sent this input. Its id is the row's position plus one. `"tried":true` marks one sent at once |
| `{"try":ID}` | The device is about to send or admit the input for the first time |
| `{"drop":ID}` | The input is done |
| `{"refuse":ID,"code":WORD}` | The input was refused with this code. `withdrawn` marks one the user took back |

`"empty":true` on a `drop` or a `refuse` marks that nothing waits after it, so a reader may start
there. When another process of the device writes first, the writer reads its rows and decides again.
The input may have left the list, and a new one may wait.

### The copy

A device appends to its copy only the row that follows the last one it holds. It skips repeats, and
it reads again from its own length when a row is missing. Pushed rows may arrive twice,
late or never. The device of the brain fills its copy the same way.

### Processes of one device

One process of a device syncs at a time, under a lease of 10 s in the device's own store. Rows of
the copy and rows that end an input land only under that lease. The others read both scopes, add
inputs, and take back those that no process tried to send.

A withdrawal needs no lease, because the list itself orders it against the first attempt. Before that
attempt, the device appends the input's `try` row, and each append names the length it expects. If
the `try` row lands first, the withdrawal conflicts, and its writer reads the row and gives up. If the
withdrawal lands first, the attempt finds no input.

A process that takes over starts the core from the stored rows, as after a restart. Both processes
read one wall clock, so the [skew](../008-inbox/README.md#lease-timing) $s$ is 0. The whole margin,
$\lfloor 10{,}000/4 \rfloor = 2{,}500$ ms, covers late work.

A clock step can still let a successor take the lease while the older process runs. The successor
may then report an input as refused that the older one is about to send. So a process reads the
device's lease again before each attempt that may run an input:

1. It reads the inbox to position $n$ and plans a send or an admission.
2. It reads the device's lease. If another process took it, the attempt ends here.
3. It sends the message past position $n$, or queues the input for its own brain with $n$.

A successor that takes the lease after step 2 appends its own message at $n$ or later. The older
process's append then conflicts, or the server finds the successor's message and queues no second
one.

The brain of the older process may refuse the successor's message while the input still waits in its
queue. So it admits a queued input only if it claimed no message at $n$ or later. Otherwise it drops
the input, and the process starts again at step 1. No claim comes between the check and the
admission, so a later message finds the input in the journal.

### The fallback

The server runs a brain for a session that no device runs. Three events start it:

1. A message lands while nobody holds the lease.
2. A device asks with `wake`.
3. A lease reaches its deadline without a release, and 250 ms pass.

A **release** promises that every admitted turn has ended. A brain that stops earlier writes none,
so a turn may be open. A device asks for the fallback in that case, or when its own input cannot
move without a brain. The fallback waits 1 s for another input and then releases.

The third event finishes a turn with every device closed. The Zig server checks deadlines every 250
ms. With equal clocks and term $T$, the fallback starts within $T + 250 + 250$ ms of the last
renewal, 30.5 s by default.

Swift has devices and no server. A server requires a store with `append_fenced`.

### Clocks and side effects

Past the lease's margin, two brains may run at once. F2 to F8 follow from the order of rows and hold
for any skew. F1 and F9 hold once the clocks agree again to within the margin.

Two effects escape the rows. A brain that sleeps past its lease may leave a tool call running while
another resumes the turn, so its side effects may happen twice. The copy may also show an input that
the brain then refuses.

### Duties of a host

The core decides from what a host reports, so the laws depend on these rules:

- **Report `sent` from the inbox.** An append may land after its reply is lost. The row, read back, is the proof.
- **Ask for `next` only at the inbox's end.** Otherwise the device resends an input that an unread row already carries.
- **Read the answer and the claimer's lease together.** A claim is lost only once the term that wrote it ended.
- **Check the term before each claim.** A brain that skips this can claim every resend forever.
- **Release only once every turn ended.** An early release hides an open turn from every device.
- **Ask the journal whether a request is known.** The log may name one that never ran.
- **Wake the fallback on a message, on request and on a timer.** Without the timer, a cut turn waits for a device to open.

Without a stream, a device reads the remote logs every second. It asks for a wake at most every 5 s,
and retries to become the brain after 0.5 to 1 s, chosen at random.

## Laws and invariants

`F` names the laws of a **follower**. F2 to F8 are state invariants, so they hold at every step of
every crash and resend. F1 and F9 promise progress.

- **F1. Every input a device keeps ends: its copy shows it admitted, or it is refused.** Property `EveryInputEnds` under strong fairness of `Send` and weak fairness of each other step but a fault. Mutation `spec:never_resend`, `code:never_resend`. Test `sim:follow`.
- **F2. The journal admits an input at most once, whatever is sent again and whoever is the brain.** Inv `AdmittedOnce`. Mutation `spec:admit_again`, `code:admit_again`. Test `sim:follow`.
- **F3. The journal admits one device's inputs in the order the user sent them.** Inv `InOrder`. Mutation `spec:send_ahead`, `code:send_ahead`. Test `sim:follow`.
- **F4. An input leaves the pending list only once the device's copy shows it, so it never disappears.** Inv `NoGap`. Mutation `spec:drop_on_answer`, `code:drop_on_answer`. Test `sim:follow`.
- **F5. An input leaves the pending list as done only once the journal holds it, so no crash loses it.** Inv `NothingLost`. Mutation `spec:drop_on_row`, `code:drop_on_row`. Test `sim:follow`.
- **F6. A device's copy is a prefix of the remote log.** Inv `CopyIsPrefix`. Mutation `spec:copy_first`, `code:copy_past_gap`. Test `sim:follow`.
- **F7. An input reported as refused never runs.** Inv `RefusedNeverRuns`. Mutation `spec:trust_old`, `code:old_message`. Test `sim:follow`.
- **F8. A device keeps at most `limits.pending` inputs, and refuses the next one with `pending-full`.** Inv `PendingBounded`. Mutation `spec:no_cap`, `code:no_cap`. Test `lab:follow`.
- **F9. Every turn the journal admits ends, also when its brain stops after every device saw the request.** Property `TurnsEnd` under the fairness of F1. Mutation `spec:never_rescue`, `code:never_rescue`. Test `sim:follow`.
- **F10. An input leaves a device only once the server holds every row of its files.** Inv `FilesFirst`. Mutation `spec:mark_first`, `code:files_behind`. Test `sim:follow`.

The model checks F1 and F9 under weak fairness of every protocol step, with strong fairness of
`Send`. Devices share an inbox with a cap, so one may find room and lose it again and again. Strong
fairness states that it wins at some point. Submissions and faults carry no assumption.

Both laws also assume that some device opens again, so each closed device restarts in the model.
With every device closed for good, only the server's timer can finish an open turn, as B4 of the
[session server](../020-server/README.md) promises.

## Alternatives

**Show an input once the remote store has it.** The device then needs no pending list. A phone
without a network accepts nothing, and each input appears one round trip late.

**Drop on the answer, or on the row.** One fact would save a state. The [research
paper](research/README.md) traces the crash that each choice fails.

**Send every pending input at once.** An early message can be lost while a later one is admitted,
and the resend then lands out of order. One input at a time costs a round trip per input and needs
no sequence check in the journal.

**Answer `existing` from the event log.** The log names requests that the journal never held. The
input would leave the list and never run.

**Trust the messages of an earlier process.** A restart could then skip one resend. Such a message
can hold a refusal that a later attempt has overtaken. The device would then report an input that
ran as refused.

**Merge concurrent histories.** A data type that merges needs no brain. Two brains that both ran a
tool have two real effects, and no merge of their logs removes one.

## Verification

[Follow.tla](tla/Follow.tla) models devices, a brain, the store and the fallback. A slow network or
a paused process is a delay between two steps and needs no action of its own.

| Config | Devices, those that may be the brain | Inputs | Crashes | Expiries | Refusals | Laws | Distinct states |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `follow` | 1, 1 | 2 | 1 | 1 | 0 | Safety | 726,745 |
| `follow-server` | 1, 0 | 2 | 2 | 0 | 0 | All | 103,590 |
| `follow-lab` | 1, 1 | 2 | 1 | 0 | 1 | All | 51,497 |
| `follow-tight` | 1, 1 | 2 | 0 | 1 | 0 | All | 8,851 |
| `follow-pair` | 2, 1 | 2 | 0 | 0 | 0 | All | 5,642 |
| `follow-brains` | 2, 2 | 2 | 1 | 0 | 0 | Safety | 672,457 |
| `follow-single` | 1, 1 | 1 | 1 | 1 | 1 | All | 29,457 |
| `follow-faults` | 1, 1 | 2 | 1 | 1 | 1 | Safety | 1,450,723 |
| `follow-pair-crash` | 2, 1 | 2 | 1 | 0 | 0 | All | 295,249 |
| `follow-wide` | 2, 1 | 3 | 1 | 0 | 0 | Safety | 13,692,314 |

Inputs count all devices together, so each device in `follow-pair` has one. Safety means F2 to F8.
The last three rows run only with `-Dfull`.

[Successor.tla](tla/Successor.tla) gives one device two or three processes that both act on its list,
as after a clock step. A read, the lease check and the attempt are steps of their own.

| Config | Attempts | Inputs | Processes | Distinct states |
| --- | --- | --- | --- | --- |
| `successor` | Messages to a store | 3 | 3 | 204,288 |
| `successor-server` | Messages through a server | 3 | 3 | 448,337 |
| `successor-brain` | Admissions beside a successor's messages | 3 | 3 | 229,702 |
| `successor-late` | Admissions that land after the check | 2 | 2 | 736 |

All four check F2, F3, F5 and F7. Seven planted faults each violate F7, and two witnesses show both
processes at work. One fault, `successor-mutation-fenceless`, takes `append_fenced` from the device's
own store. The older process can then still write that list.

[Unanswered.tla](tla/Unanswered.tla) follows one input whose messages get no answer and land at any
later time, while the device sends again or becomes the brain. `unanswered` checks F5 and F7 over 516
states with three attempts and two refusals. Three planted faults each violate F7: a device that
forgets the message once it is the brain, one that forgets it on a resend, and a server that queues
one attempt twice.

[Files.tla](tla/Files.tla) follows one file of three rows that two processes of a device upload.
Appends land late, or land without an answer, and processes crash. `files` checks F10 over 6,127
states with seven attempts and two crashes. Three planted faults each violate it: a device that marks
the input first, one that counts a row without an answer, and a store that takes a row at any place.
A witness reaches an upload that goes on after a crash.

[Follow.lean](lean/Follow.lean) proves the device's side of F3 to F8 for every number of inputs and
every order of rows: an input leaves only after those before it, a drop needs both facts, a refusal
needs its cause, and the copy is a prefix of the log. A [differential
lab](../../tests/labs/follow/model.blood) compares its copy of `step` with the core. Fifteen
planted faults in the copy each break a proof.

Sixteen planted faults in [Follow.tla](tla/Follow.tla) each violate their law. Four witnesses reach the hard paths: a
resend answered `existing`, a log row ahead of the journal, a moved brain and a direct admission.

The [lab](../../tests/labs/follow/walk.blood) walks the core along every edge of `follow-lab`,
`follow-tight` and `follow-pair`, and along 1,000 random walks. Fifteen planted faults in the core
fail it. Twelve of them also fail the simulation. The hosts never reach the other three, and the
planted table records why.

The [simulation](../../bindings/zig/sim/follow.zig) runs one to three devices and the fallback on the shipped
follower, owner and store in memory. It covers 1,000 seeds, or 8,000 with `-Dfull`, and goes past
the model:

- Appends land late, also after their writer crashed, or land and lose their reply.
- In every eighth seed a device's message lands a term or more after the device sent it, often once its own brain admitted the input.
- Pushed rows arrive twice, out of order or never.
- Processes crash between any two store calls, and two of them may share one device.
- Two processes of one device both believe that they sync, while the server and the brain refuse a lot.
- A user takes back inputs at random moments, from either process of a device.
- In every fourth seed inputs carry files of up to five rows. F10 is checked when a message lands and when a device admits its own input.
- Wall clocks step ahead by up to two terms or back by up to an hour, far past the margin. The clocks are corrected before F1 and F9 are checked.

Seventeen more planted faults, in the store's fence, the device rows and the follower, each fail it.

What the checks leave out:

- **The server's timer** is not in these models, and the simulated fallback starts only on a message or a wake. The [session server](../020-server/README.md) models it, and the host tests cover it.
- **Real turns.** A simulated turn is a wait and two rows. The host tests kill a brain during a tool call and cut a device's network.
- **The TypeScript and Swift loops.** They share the core and the rows, and only their own tests drive their timers and sockets.

```sh
# Model-check the chapter, walk its lab and plant its bugs. -Dfull adds the three large rows.
zig build spec lab trace mutate -Dpackets=follow -Dtla2tools="$TLA2TOOLS_JAR"

# Run each planted bug of the core against the check its law names.
zig build mutants -Dpackets=follow

# Check the Lean proof, compare its model with the core and plant bugs in both.
zig build proofs -Dpackets=follow -Dlean="$LEAN"

# Run the simulation, then plant its bugs.
zig build sim -Dsim=follow
zig build mutate -Dpackets=sim-follow -Dtla2tools="$TLA2TOOLS_JAR"
```

## References

- [Core](../../src/core/follow/follow.blood): `State`, `Event`, `Plan`, `step`
- [Device rows](../../src/remote/device.blood): `Device`, `add`, `withdraw`, `next`, `uploaded`, `rows`, `show`
- [Files](../../src/remote/files.blood): `File`, `read`, `named`, and their rows in a store in [Zig](../../bindings/zig/sdk/files.zig) and [TypeScript](../../bindings/ts/src/internal/Files.ts)
- Followers in [Zig](../../bindings/zig/sdk/follow.zig), [TypeScript](../../bindings/ts/src/internal/Follow.ts) and [Swift](../../bindings/swift/Sources/Zeptos/Follow.swift), and the servers in [Zig](../../bindings/zig/sdk/server.zig) and [TypeScript](../../bindings/ts/src/plugins/server.ts)
- [Session inbox](../008-inbox/README.md), [journal](../006-journal/README.md) and [prompt queue](../004-queue/README.md)
- [Model verdicts](tla/check.tsv), planted bugs in the [core](tla/mutations.json), the [fence](dst/follow.mutations.json), the [device rows](dst/follow_device.mutations.json) and the [follower](dst/follow_host.mutations.json)

jxom approved F1 to F9 on 2026-12-23, the fairness of F1 on 2026-12-25, and F10 on 2026-12-26.
A change to a law reopens its model, its code and its planted bugs.

### Prior art

- [Kleppmann et al., Local-first software](https://www.inkandswitch.com/local-first/) argues that the copy on the device should serve reads and writes without the network. It informs the pending list and the copy.
- [Replicache, How it works](https://doc.replicache.dev/concepts/how-it-works) applies a mutation locally, sends it to a server and removes it once the server's state includes it. A drop here needs the journal's answer too.
- [The Idempotency-Key header draft](https://datatracker.ietf.org/doc/html/draft-ietf-httpapi-idempotency-key-header) attaches one client key to every attempt of a request. The request id plays that role.
- [Gray and Cheriton, Leases](https://www.cs.cmu.edu/~15712/papers/gray89.pdf) bounds a holder's failure by a term and depends on bounded clock error, the limit stated above.

### Research

[Delivery of offline input to a shared session](research/README.md)

[Specs](../README.md)
