# Two durable facts before a device forgets an input

A user types on a phone and the text appears at once. It lives only on the phone until the remote
store has it. At some moment the phone must delete its own copy, or it would send the text forever.

Delete too early and a crash elsewhere loses the input, or it vanishes from the screen. Two signals
look like permission: the row in the shared log, and the brain's answer. Each is a different fact,
and neither includes the other.

```text
The brain publishes the row, appends to the journal, then answers.

        row in log          journal append        answer
-----------|--------------------|-------------------|---------> time
           |   crash here:      |                   |
           |   row, no journal  |                   |

Drop on the row
  phone  sees row, drops.  Brain crashes before the journal append.
  result: the screen shows an input that no brain will ever run.   LOST

Drop on the answer, while the log's stream is behind
  phone  reads answer, drops.  Its copy has no row yet.
  result: the input disappears, and comes back later.              GAP

Drop on both
  phone  sees row, keeps.  Brain crashes.  No answer comes.
  phone  sends again.  New brain: not in the journal, admits, answers.
  result: runs once, and stays on the screen throughout.           OK
```

## The row runs ahead of the journal on purpose

The log could wait for the journal. The row would then prove both facts, and one signal would do.

The engine emits the event when it accepts the input, and the host makes the journal record durable
before it answers. An event that waited would delay each screen by one durable write. It would also
couple two scopes that a store commits one at a time.

A row ahead of the journal costs one more flag per pending input. The device already waits for the
answer, because the answer releases the next input.

## A trace with a crash at the worst point

The phone holds input 5 with request id `r5`. Brain A holds the lease with term 1, and the fallback
B runs later with term 2.

| Step | Pending list | Inbox | Journal | Log |
| --- | --- | --- | --- | --- |
| Phone stores and sends | `r5` | message 9 | | |
| A claims, publishes the row | `r5`, shown | 9 claimed by term 1 | | `r5` |
| A crashes, its term ends | `r5`, shown | 9 claimed, term 1 over | | `r5` |
| Phone sends again | `r5`, shown | message 10, wakes B | | `r5` |
| B admits and answers | `r5`, shown, answered | 10 answered | `r5` | `r5` |
| Phone drops | empty | | `r5` | `r5` |

If A crashed after the journal append, B finds `r5` in the journal and answers `existing`. The phone
acts the same in both cases.

The trace depends on B's question. B asks the journal whether it knows `r5`. A brain that asked the
log would answer `existing` in this trace, and the phone would drop an input that never ran.

## A refusal has an age

A refusal ends an input too, and it also needs the right evidence. Suppose message 9 was refused
because the queue was full, and the phone's process stopped before it read that. Another process of
the phone sent `r5` again as message 10, and it ran.

A third process that starts from the disk and finds message 9 reads a refusal for an input that
already ran. The device therefore believes only messages that
the present process sent and read back.

The price is one extra message after a restart, which the journal answers with `existing`. The
alternative is a list of all attempts on the disk, in the order of the inbox.

## What would change the recommendation

A store with one transaction over the journal and the log would let the row prove both facts. The
[`Store`](../../../src/sdk/store.zig) contract asks for one scope per append, so that a file, a
database and a remote server can all implement it.

## Evidence

**An old refusal.** On 2026-12-23, seed 7,196 of a run over 60,000 seeds read an old refusal after a
restart, for an input that had run. The device now ignores messages of an earlier process. The model
plants that fault as `trust_old` and the core as `old_message`, and both violate F7.

**Two processes on one device.** On the same day, seeds with two processes per device found four
faults in the shipped follower. That fault class is outside the model, which has one process per
device. The [planted table](../dst/follow_device.mutations.json) keeps faults of the same class.

**The log is not the journal.** Until 2026-12-23, owners in TypeScript and Swift answered `existing`
from the event log and so lost a resent prompt. The scenario `inbox-resend-unjournaled` failed on
that code and now runs on every binding. The model plants the fault as `existing_from_log`.

```sh
# The two early drops, the log as evidence and the old refusal each violate a law.
zig build spec -Dtla2tools="$TLA2TOOLS_JAR" -Drows=follow-mutation-drop-on-row,\
follow-mutation-drop-on-answer,follow-mutation-existing-from-log,follow-mutation-trust-old

# Run the simulation, then require each planted fault to fail it.
zig build sim -Dsim=follow
zig build mutate -Dpackets=sim-follow -Dtla2tools="$TLA2TOOLS_JAR"
```

The simulated turn is a wait and two rows, and the store lives in memory. The evidence covers the
order of rows and crashes. It does not cover the time that a user waits, or a store that loses a row
it acknowledged.
