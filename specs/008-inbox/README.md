# 008. Session inbox

**The inbox lets any process send a command to a session that another process runs.
A lease names the one process that acts on those commands.**

## Motivation

A saved session is a [journal](../006-journal/README.md) that any process with access can open. Two
processes that open it at once would both call the model and both run its tools. The journal can
refuse the second record, but it cannot undo the second shell command.

Exclusion alone is not enough. A steer or a cancel often comes from another process than the one
that runs the session. That process needs a way to deliver the command, and an answer that stays
correct when either side crashes.

## Design

### Owner, sender and lease

A **lease** is the right to run one session. The process that holds it is the **owner**. Every other
process that wants something from the session is a **sender**.

A sender writes a **message** into the inbox: one engine command, such as `send`, `steer`, `cancel`,
`replace` or `move`. The owner **claims** the message, runs the command and writes one **answer**.
Each message has a sequence number `seq`, and the owner claims the lowest first.

The [core](../../src/core/inbox/inbox.blood) decides for one process: take the role of owner, queue, claim,
withdraw, answer or release. The host carries the decision out on files or on a store. Two hosts
exist, because a lock on one machine and a lease between machines fail in different ways.

### The life of a message

```mermaid
stateDiagram-v2
    [*] --> queued: sender appends
    [*] --> refused: inbox full
    queued --> claimed: owner claims
    queued --> withdrawn: lease is free, sender withdraws
    claimed --> answered: owner answers
    claimed --> lost: claimer gone, no answer
    lost --> queued: another owner holds the lease
```

The claim and the withdrawal compete, and the first one decides. A sender can therefore take back a
message that nobody claimed, and it can never take back one that an owner may have run.

**Lost** means that the owner claimed the message and stopped before it answered. The command may or
may not have reached the journal. The sender sends it again under the same request id. If the
journal holds that id, the new owner answers `existing` and admits nothing.

The sender does not have to wait for the lease. A second process may take it first and keep it for
as long as it runs. Its takeover ends every claim of the old owner without an answer, so the sender
queues its message again at once.

A successful answer follows the journal append. After `queued`, a crash of
the owner cannot remove the request.

At most `limits.inbox` messages wait unclaimed, 64 by default. The next one fails with `inbox-full`.

### Quiet release

An owner releases the lease only when it has answered every claim and no message waits. A sender can
still add a message between that check and the release.

In a store, the release names the length of the log that the owner read. The new message makes it
fail, and the owner serves on. On files the release lands, and the waiting sender takes the free
lease, withdraws its message and serves it itself.

### The native host: files and a lock

`zeptos` keeps the inbox beside the journal, in `~/.zeptos/sessions`:

```text
<id>.owner            exclusive flock, held while a process owns the session
<id>.inbox/
  lock                short flock around taking a number
  next                the next sequence number
  7.tmp               a message before its rename
  7.msg               queued
  7.claimed           the owner renamed it, so no sender can withdraw it.
                      A sender that finds neither 7.msg, 7.claimed nor 7.answer
                      queues its message again
  7.answer            one word, such as queued or not-running
  7.withdrawn         the sender renamed it, so no owner can claim it
```

A rename is atomic, so a message is claimed or withdrawn, never both. The kernel frees a `flock`
when its process ends, so this lease needs no term and no renewal.

- **Local storage only.** NFS and SMB can grant one lock to two clients or lose it in silence, so the sessions directory must be on a local file system.
- **Message size.** A message holds at most 16 MiB. A larger one fails with `TooLarge`.
- **Latency.** The owner lists the inbox at most every 100 ms, also while it waits for a tool or for the model.
- **Bad messages.** A claim that the owner cannot read is answered `unreadable`. A failed rename or answer frees its slot, so one bad file never keeps the lease held. A claim without an answer is deleted, so its sender does not wait.
- **Cleanup.** A new owner deletes old claims, withdrawn messages, temporary files older than 60 s and unread answers older than 600 s.

`zeptos send ID PROMPT [--steer]` tries the lease first. With it, the command runs the prompt
itself. Without it, the command queues the message, prints the answer and exits with 0 for `queued`,
`steered`, `existing` or `sent`. `zeptos exec -r ID` refuses a session that another process owns.

### The SDK host: rows in a store

The SDKs share sessions through a [`Store`](../../bindings/zig/sdk/store.zig), such as a database that many
machines reach. Its `append` is a **compare-and-set**: it names the length that the writer expects,
and the store refuses any other. Appends to one scope therefore have one order.

The inbox is the scope `inbox/<id>`, a log of five kinds of row:

```text
position  row                                                   effect
0         {"lease":A,"until":30000,"host":H,"pid":9,"open":[]}  A owns
1         {"msg":{"type":"send","request_id":"r1",..}}          seq 2 waits
2         {"claim":2}                                           A claims it
3         {"answer":2,"text":"queued"}                          answered
4         {"lease":A,"until":40000,..,"open":[]}                A renews
5         {"lease":A,"until":0,..,"open":[]}                    A releases
```

A message's `seq` is its position plus one. Rows `{"claim":N}` and `{"withdraw":N}` compete through
the order of the log. `open` lists the messages that wait, so a reader starts at the last lease row
and never reads the whole log.

Another process may also send `{"type":"switch","model":M}`. The owner changes the model for the
requests that start later, stores the [switch](../009-follow/README.md#agents-and-the-model), and
answers `switched`.

A session takes the lease before it resumes its journal whenever its client has a store. It fails
with `LeaseHeld` when another process holds it. `inbox: false` opts out.

**A store call may fail, or land and lose its reply.** The owner reads the log back before it
decides. A claim row that it wrote and then finds there is its own claim, so it runs the message. An
answer that did not land goes again at the next poll. The owner releases the lease after neither.

An SDK sender never takes the lease. It returns `unowned`, `withdrawn` or `lost`, and its caller
opens the session.

**A lease row of another process ends the claims before it.** Each later append of the old owner
names a length that has passed, so its answer can no longer land. The sender that reads the row
appends its message again, under a new `seq` and the same request id. A message without a request
id would run twice, so its sender returns `lost`. A sender that queued twice returns `lost` in place
of `unowned` or `withdrawn`, since the first owner may have run the request.

### Lease timing

A lease in a store ends by time, because no kernel reports the owner's crash. Let $T$ be the term:
`leaseMs` in TypeScript, `lease_ms` in Zig, 30,000 ms by default and at least 3 ms. The owner writes
a **deadline**, which other processes compare with their own wall clocks.

The owner itself measures the **age** of its last renewal on a monotonic clock that counts suspended
time. The age starts before the append, so a slow store makes the lease look older, never younger.

```text
age of the last renewal that landed, T = 30 s
0         10 s                    22.5 s            30 s
|---------|-----------------------|-----------------|------------>
 no work   renew, retry while      owner stops       deadline: others
 needed    the store is down       (margin 7.5 s)    may take the lease
```

The owner renews from age $\lfloor T/3 \rfloor$ and stops at age $T - \lfloor T/4 \rfloor$. Three
numbers follow from the default:

- An owner rides out a store outage of $\tfrac{3}{4}T - \tfrac{1}{3}T = \tfrac{5}{12}T$, which is 12.5 s, counted from the first renewal that fails.
- After a crash the lease ends between $\tfrac{2}{3}T$ and $T$ later, so 20 to 30 s, as other clocks read it.
- One day of ownership writes $86{,}400 / 10 = 8{,}640$ lease rows, which stay in the store.

**Safety margin.** Let $t_0$ be the true time of the last renewal. Let the owner's wall clock run
$\delta_o$ ahead of true time and the challenger's $\delta_c$ ahead. The owner writes the deadline
$t_0 + \delta_o + T$. The challenger reads the lease as free from the true time

$$
t_{\text{free}} = t_0 + T - s, \qquad s = \delta_c - \delta_o .
$$

The owner admits no work after age $T - \lfloor T/4 \rfloor$. Let $g$ bound the time from a passed
check to the end of the work it admitted. No overlap occurs when the owner's last work ends before
$t_{\text{free}}$:

$$
T - \lfloor T/4 \rfloor + g \thinspace\le\thinspace T - s
\quad\Longleftrightarrow\quad
s + g \thinspace\le\thinspace \lfloor T/4 \rfloor .
$$

The tolerated skew is a quarter of the term **less $g$**, so 7.5 s less $g$ by default. During a
tool call the owner checks every 100 ms, so $g$ is about 100 ms plus the time to stop the call. A
challenger that runs behind takes over later.

A check may wait for the store, and a network that swallows packets may hold that call for longer
than the term. So a session ends each store call at the margin while a tool call runs, and stops the
tool call. The row may land all the same, as after a lost reply. A check that starts past the margin,
as after a machine slept, waits for the store for at most $\lfloor T/4 \rfloor$.

**Sources of skew.** The owner reads its wall clock once, when it takes the lease. Later deadlines
add monotonic time, so no later step of that clock moves them.

Drift still adds to $s$: 50 parts per million over one day are 4.32 s.

**A healthy owner tolerates more.** An owner that lands each renewal by age $T/3 + h$ loses its lease
only to $s > \tfrac{2}{3}T - h$, about 20 s. Between 7.5 s and 20 s, only an owner that also stalls
or loses its store can overlap.

### What survives a larger skew

The clock decides when another process may append its lease row. It decides nothing about what the
store accepts afterwards. Past the margin, the guarantees split:

| Guarantee | Skew past the margin |
| --- | --- |
| One latest lease row, and no claim or answer from an owner after another process's lease row (X1) | Holds: the append names a length that has passed |
| One answer per message, claims in order, quiet release, the cap (X2, X3, X4, X7) | Hold: the order of the rows decides |
| One admission per request id (X6) | Holds: the journal refuses an append at an old length |
| Every message ends (X5) | Holds, up to $\lvert s \rvert$ later when the reader's clock runs behind |
| One process runs tool and model calls at a time | **Lost.** Two owners may run calls at once |
| `lost` and `withdrawn` mean that the owner stopped | **Lost.** A sender with a fast clock may report either while its owner still runs |

A healthy old owner learns of the takeover at its next renewal, at most about $T/3$ later, or at the
first append that the store refuses. The side effects of a tool call may happen twice in that
window.

### The fence

Compare-and-set refuses the old owner only once the new one has appended to the same scope. A store
with `append_fenced` closes that gap. In the transaction of the append, it checks that the last
lease row names the writer and has a nonzero `until`. It reads no clock.

The owner also checks the lease before and after each journal append, and on loss it closes the
session.

### Takeover on one machine

A lease row names the host and the process id. A process on the same machine that finds the holder's
process gone takes the lease at once. A sender still waits for the deadline.

On Linux the host is the boot id with the pid namespace, which separates containers. Elsewhere, and
always in Swift, it is the host name. Two such machines that share a host name can probe the wrong
process and take a live lease.

### Differences between hosts

| | Native files | Zig SDK | TypeScript and Swift |
| --- | --- | --- | --- |
| Lease | `flock`, ends with the process | Term, renewed inside `next` and `wait` | Term, renewed on a timer |
| Age of the lease | None | `Clock.boot` | The larger of monotonic and wall time elapsed |
| Free lease | The sender serves its own message | The sender returns to its caller | The sender returns to its caller |
| Inbox read by the owner | Every 100 ms | Every 100 ms | Every 100 ms, or 5 s when the store reports rows |

A Zig owner left idle past the term lets its lease lapse. Its next call takes the lease back if no
other process took it, and otherwise closes the session. A waiting sender polls after 1 ms, then
doubles the wait up to 100 ms.

### Agent mail

An `agent` command sends a message to one agent of the session's [tree](../010-tree/README.md). With
a `request_id`, the SDK owner records the prompt and the steer flag under `child/<child>` before
delivery. A repeat with different input returns `conflict`. Mail without an id is not tracked.

The answer confirms admission only. After a crash the SDK reports an uncertain outcome until the
engine confirms the request, and never dispatches from an admission alone. This extension of X6 is
outside the model.

## Laws and invariants

`X` names the laws of **exclusion** between processes. X1 to X4, X6 and X7 are invariants. X5
promises progress, and its second half is an invariant on `lost`.

- **X1. At most one process holds the lease, and only the holder claims or answers. A holder whose lease ended acts on nothing more once it reads so.** Inv `OneOwner`. Mutation `spec:ignore_lease`, `code:ignore_lease`. Test `sim:inbox`.
- **X2. Each message has at most one answer: one owner claims it or its sender withdraws it, never both.** Inv `TakenOnce`. Mutation `spec:withdraw_claimed`, `code:withdraw_claimed`. Test `sim:inbox`.
- **X3. Owners claim messages in the order senders queued them.** Inv `ClaimsInOrder`. Mutation `spec:newest_first`, `code:newest_first`. Test `sim:inbox`.
- **X4. An owner releases the lease only with no claimed message unanswered and no queued message unclaimed.** Inv `QuietRelease`. Mutation `spec:release_busy`, `code:release_busy`. Test `lab:inbox`.
- **X5. Every message ends: answered by an owner, served by its own sender after a withdrawal, or `lost` because the owner that claimed it crashed or lost its lease before answering. No message waits for an owner to release the lease.** Property `EveryMessageEnds` under weak fairness of taking a free lease, claiming, and answering, and Inv `LostOnlyByStop`. Mutation `spec:wait_out_owner`, `spec:never_acquire`, `code:wait_out_owner`, `code:never_acquire`. Test `sim:inbox`, `lab:inbox`.
- **X6. The engine admits a `send` resent after `lost` under the same request id only once, even when the old holder's append lands after the takeover.** The journal holds the request's id, so a resend finds it ([`specs/004-queue`](../004-queue/README.md) Q3), and the store's compare-and-set refuses an append made on a journal that changed since its holder read it. Inv `AdmittedOnce`. Mutation `spec:admit_again`, `code:admit_again`. Test `scenario:inbox-existing`.
- **X7. The inbox holds at most `limits.inbox` unclaimed messages, and a send past it fails with `inbox-full`.** Inv `InboxBounded`. Mutation `spec:no_cap`, `code:no_cap`. Test `sim:inbox`.

X5 assumes weak fairness: a free lease is taken, and a live owner claims, handles, stores, answers
and notices a lost lease. It assumes nothing about crashes, and it does not assume that an owner
ever releases the lease.

## Alternatives

**Let each process open the session and rely on the journal.** Compare-and-set already refuses the
second record. The model call and the tool call behind that record have run by then. The lease
avoids the work, and the journal guards the history when the lease fails.

**Use the renewed lease on files too.** A `flock` ends with its process, so a crash frees the
session at once and no clock takes part. A term would add a wait of up to 30 s after each crash.

**Let the challenger time the lease from its own first observation.** This removes $s$ from the
inequality, since each side uses one clock. Every process that starts fresh then waits a full term,
also for a lease that ended long ago. The [research paper](research/README.md) compares the two.

**Let SDK senders serve their own message.** A sender holds only a client. A session needs tools,
providers and plugins that only the caller can supply, so the sender reports the free lease instead.

### Decisions

jxom decided these on 2026-11-19 for the native host:

- A sender that finds no owner serves its message itself, so `zeptos send` works with or without a process that runs the session.
- `limits.inbox` defaults to 64, the same as the tree's `limits.unread`.
- `zeptos send` prints the answer and exits. It does not stream the request's events.

## Verification

[Inbox.tla](tla/Inbox.tla) models processes that each have one request. Any process may crash. The
model reads no clock: a lease may end at any step while its owner runs. One such expiry stands for
any skew or stall that frees the lease early.

| Config | Processes | Unclaimed cap | Crashes | Expiries | Distinct states |
| --- | --- | --- | --- | --- | --- |
| `inbox-tight` | 3 | 1 | 1 | 1 | 42,002 |
| `inbox-crashy` | 3 | 2 | 2 | 1 | 76,631 |
| `inbox-big` | 4 | 3 | 1 | 0 | 389,012 |
| `inbox` | 4 | 2 | 1 | 0 | 401,084 |
| `inbox-expiry` | 4 | 2 | 0 | 1 | 1,504,192 |

`inbox-tight` and `inbox-crashy` check all seven laws. The rows with four processes leave out the
progress of X5, which takes minutes there and held for `inbox` on 2026-12-25. `inbox-expiry` runs only
with `-Dfull`. Eleven planted faults in
the model each violate their law. Five witnesses show that the model reaches a loss, a loss under
another owner, a withdrawal, a full inbox and a takeover whose old owner appends late.

[Files.tla](tla/Files.tla) models the native host at the grain of its file calls. A listing, each
rename, each answer and the unlock are steps of their own, with a possible crash between any two.

| Config | Processes | Crashes | Distinct states |
| --- | --- | --- | --- |
| `files` | 3 | 1 | 10,733 |
| `files-crashy` | 3 | 2 | 14,747 |
| `files-big` | 4 | 1 | 487,570 |

`files-big` checks the invariants alone. Five planted faults and three
witnesses hold the model to its purpose. The race between the listing and the unlock breaks no law:
the sender that the owner missed takes the free lease, withdraws its message and serves itself.

`files-torn` is a known gap. A listing that misses a new message and shows a later one lets the
owner claim out of order. POSIX leaves open whether a directory read shows a file that appears while
it runs, so X3 on files assumes that it does not skip an older name for a newer one.

Two proofs in Lean hold without a bound on processes, messages or time:

- [Inbox.lean](lean/Inbox.lean) proves one process's side of X1 to X7, and the [margin](#lease-timing). The owner's last work ends before the lease is free whenever $s + g \le T/4$, also after drift, and one more millisecond of skew breaks it.
- [Inbox_log.lean](lean/Inbox_log.lean) proves X1, X2, X3 and X7 for every log that the append rule admits, whatever each writer's clock says. It also proves that a reader may start at the last lease row. For X5 it proves that no process may answer a message that its sender reads as `lost` under another owner, so the sender misses nothing.

Each proof speaks about a Lean copy of the code. The differential labs for the
[core](../../tests/labs/inbox/model.blood) and the [rows](../../tests/labs/inbox/rows.blood)
give the same inputs to both and require equal results. Twenty-two planted faults in the copies each
break a proof, and the planted faults in the code each fail a lab.

The [lab](../../tests/labs/inbox/walk.blood) walks the core along every edge of the graphs of `inbox-tight` and `inbox-crashy`
and along 1,000 random walks. Nine planted faults in the core fail it. Six of them also fail a
simulation or scenario. The hosts decide the other three a second time, so no host reaches those
faults.

Two simulations run the shipped host code under a seeded scheduler, and a third runs the store of
`zeptos serve` on a model of a drive:

| Simulation | Code under test | Faults | Seeds | Planted faults |
| --- | --- | --- | --- | --- |
| [`inbox`](../../bindings/zig/sim/inbox.zig) | Native files and `flock` | A crash at any file call, failed reads and writes, owners that never release | 2,000 | 14 |
| [`inbox_log`](../../bindings/zig/sim/inbox_log.zig) | Zig SDK on a store in memory | A crash at any store wait, stalls past the term, skew of $\pm T/8$ per process, owner clocks stepped back by up to 1 h, partitions up to $2T$, store calls that fail and rows that land without a reply, owners that serve on after either, clocks past the margin, wrong process probes | 1,000 | 13 |
| [`files`](../../bindings/zig/sim/files.zig) | The row files of `zeptos serve` | A crash at any file call, failed syncs, a full disk, flipped bits, files from before the checksums, and power losses that keep any pages of a write and any unsynced name | 2,000 | 26 |

In one seed of eight, the clocks of `inbox_log` differ by more than the margin. The laws about rows
hold there, and the run checks no overlap of calls. In another eighth, a process believes that a
live holder on its own machine is gone, as two machines with one host name would.

The model leaves out:

- **Time.** The models read no clock. The Lean proof covers the margin, for the constants as the code computes them.
- **`lost` by a fast clock.** The model marks a message `lost` only after the lease ended for everyone. An SDK sender decides by its own clock.
- **Paused owners in a call.** The simulation never stalls an owner during a tool call. SIGSTOP, a suspended laptop or a hidden browser tab can carry a call past the lease and repeat its side effects.
- **Agent mail and the process probe.** Neither is in the model.
- **The TypeScript and Swift loops.** They run the same rows and core, but no simulation drives their timers.

```sh
# Model-check the chapter, walk its lab and plant its bugs. -Dfull adds inbox-expiry.
zig build spec lab trace mutate -Dpackets=inbox -Dtla2tools="$TLA2TOOLS_JAR"

# Run each planted bug against the scenario or simulation its law names.
zig build mutants -Dpackets=inbox

# Check the Lean proofs, compare their models with the code and plant bugs in both.
zig build proofs -Dpackets=inbox -Dlean="$LEAN"

# Run the simulations, then plant their bugs.
zig build sim -Dsim=inbox,inbox_log,files
zig build mutate -Dpackets=sim-inbox,sim-inbox_log,sim-files -Dtla2tools="$TLA2TOOLS_JAR"
```

## References

- [Core](../../src/core/inbox/inbox.blood): `State`, `Event`, `Plan`, `step`
- [Native host](../../bindings/zig/host/inbox.zig): `Inbox`, `tryLease`, `queue`, `poll`, `serve`, `release`
- [Rows](../../src/inbox/log.blood): `Log`, `holder`, `may_lease`, `probe`, `lease_row`
- [Zig SDK](../../bindings/zig/sdk/inbox.zig): `send`, `Owner`, `acquire`, `hold`, `quit`, and in TypeScript [`Inbox`](../../bindings/ts/src/Inbox.ts)
- [Prompt queue](../004-queue/README.md), [journal](../006-journal/README.md), [shared sessions](../009-follow/README.md) and [agent tree](../010-tree/README.md)
- [Model verdicts](tla/check.tsv), planted bugs in the [core](tla/mutations.json), the [files](dst/inbox.mutations.json), the [log](dst/inbox_log.mutations.json), the [owner](dst/inbox_log_owner.mutations.json) and the [store server's files](dst/files.mutations.json)

jxom approved X1 to X7 on 2026-11-19. The expiry, the takeover and the fenced append changed X1, X5
and X6, and jxom approved them on 2026-12-07. He approved the present X5 and the agent mail on
2026-12-26. A change to a law reopens its model, its code and its planted bugs.

### Prior art

- [Gray and Cheriton, Leases](https://www.cs.cmu.edu/~15712/papers/gray89.pdf) defines a lease with a term and an allowance for clock uncertainty. It informs the owner's early stop.
- [Burrows, The Chubby lock service](https://static.usenix.org/events/osdi06/tech/full_papers/burrows/burrows_html) passes a sequencer with each request so a server can reject an old holder. The fenced append is that check.
- [Kleppmann, How to do distributed locking](https://martin.kleppmann.com/2016/02/08/how-to-do-distributed-locking.html) shows a paused holder that writes after its lock expired. It informs the rule that the store, not the clock, protects the journal.
- [Kubernetes leader election](https://pkg.go.dev/k8s.io/client-go/tools/leaderelection) times a lease from local observation and states that it tolerates skew but not differences in clock rate. It is the alternative above.
- [flock(2)](https://man7.org/linux/man-pages/man2/flock.2.html) ties a lock to an open file description and documents its behavior on NFS and SMB. It informs the limit to local storage.

### Research

[Session ownership with unreliable clocks](research/README.md)

[Specs](../README.md)
