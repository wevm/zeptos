# Delivery of offline input to a shared session

A user can type on a phone without a network, and the text should appear at once. The phone keeps
it until the server has it. If the phone deletes its copy too early, a crash elsewhere loses the
input. If it sends the input again, the input may run twice.

This paper describes when the phone may delete its copy. It needs two independent confirmations,
and with both the input runs once and stays visible throughout.

## Introduction

A session can be open on several **devices**. One process at a time runs the session, and this
process is the **brain**. The other devices send their input to the brain and show the
conversation.

The server keeps two logs. The **journal** holds what a brain needs to resume the session. The
**event log** holds what the devices show. Each device also stores a copy of the event log and a
list of its **pending** inputs, which it still has to deliver.

For each input, the brain writes a row to the event log, then a record to the journal, and then
answers the device. The device could treat the row or the answer as permission to delete its copy:

```text
       row in event log      record in journal      answer
-------------|--------------------|-------------------|--------> time

delete on the row
  The device reads the row and deletes. The brain crashes before the record.
  The screen shows an input that no brain will ever run.

delete on the answer
  The device reads the answer and deletes. Its copy has no row yet.
  The input vanishes from the screen and returns later.

delete on both
  The device reads the row and keeps the input. The brain crashes.
  The device sends the input again, and the next brain runs it.
```

## Two confirmations

The row and the answer establish different facts. The answer follows the record, so it shows that
the journal holds the input. The row in the device's copy shows that the user can see it.

**Proposition 1.** Suppose that a device deletes an input only after both facts. Then no crash of a
brain loses the input, and it never vanishes from the device's screen.

*Proof.* Before the deletion, the pending list holds the input on the device's own disk. The device
shows it from there and can send it again. At the deletion, the journal holds the input, so every
later brain finds it. The device's copy holds the row for the screen. ∎

The brain writes the row first so that every device shows an input without delay. In the opposite
order, the row would imply the record, and one confirmation would suffice. Each screen would then
wait for one more write to the database.

## Repeated delivery

A device that receives no answer sends its input again. Every input carries a **request id**, which
stays the same.

**Proposition 2.** If each brain checks the journal for the request id before it accepts an input,
then the input enters the journal at most once.

*Proof.* Records enter the journal in one order, and the store refuses an append from a brain that
has not read the latest record. Suppose that a second record with the same id were accepted. Its
brain would have read the first one, so its check would have found the id. ∎

The check must use the journal and not the event log. The event log can name an input whose brain
crashed before the record. A check against it would answer that the input is known, and nobody
would run it.

## Example with a crash

The phone holds an input with the id `r5`. Brain A writes the row and then crashes. Brain B takes
over later:

| Step | Pending on the phone | Journal | Event log |
| --- | --- | --- | --- |
| The phone stores and sends the input | `r5` | | |
| A writes the row | `r5`, visible | | `r5` |
| A crashes | `r5`, visible | | `r5` |
| The phone sends it again | `r5`, visible | | `r5` |
| B writes the record and answers | `r5`, visible, answered | `r5` | `r5` |
| The phone deletes its copy | | `r5` | `r5` |

If A had crashed after the record, B would find `r5` in the journal and answer `existing`. The
phone acts the same in both cases.

## Refused inputs

A brain can also refuse an input, for example because its queue is full. The device then reports
the refusal and deletes the input. This requires care after a restart.

Suppose that a first attempt was refused, the phone's app stopped, and a second attempt succeeded.
An app that starts again and reads the first answer would report a refusal for an input that ran. A
device therefore believes only answers to messages that its present process sent.

The cost is one more message after a restart, which the brain answers with `existing`.

## Alternatives

**Display after delivery.** The device could show an input once the server has it. It would then
need no pending list. A phone without a network would accept nothing.

**One transaction for both logs.** The row would then imply the record. The
[store interface](../../../bindings/zig/sdk/store.zig) covers one log per append, so that files, databases,
and remote servers can all implement it.

**Several inputs at once.** The device sends its inputs one at a time. A faster scheme could
deliver them out of order after a crash, and the journal would need sequence numbers to detect
that.

## Limits

**Side effects.** Proposition 2 concerns the journal. A brain that sleeps past its lease can still
leave a tool running while another brain resumes the turn. The
[inbox paper](../../008-inbox/research/README.md) describes that case.

**Time.** The simulation shortens a turn to one wait and two rows. It does not measure how long a
user waits.

**Storage.** The simulated store lives in memory and never loses a confirmed row.

## Evidence

**Old answers.** On 2026-12-23, one of 60,000 simulated runs read an old refusal after a restart,
for an input that had run. Devices now ignore answers to an earlier process. The model and the core
each keep the fault as a planted bug.

**Two processes on one device.** On the same day, runs with two processes per device found four
faults in the released code. The formal model has one process per device and could not find them.
The [planted bugs](../dst/follow_device.mutations.json) keep faults of the same kind.

**The wrong log.** Until 2026-12-23, brains in TypeScript and Swift checked the event log for known
ids and so lost a repeated input. The scenario `inbox-resend-unjournaled` failed on that code and
now runs on every binding.

```sh
# The two early deletions, the wrong log and the old refusal each violate a law.
zig build spec -Dtla2tools="$TLA2TOOLS_JAR" -Drows=follow-mutation-drop-on-row,\
follow-mutation-drop-on-answer,follow-mutation-existing-from-log,follow-mutation-trust-old

# Run the simulation, then require each planted fault to fail it.
zig build sim -Dsim=follow
zig build mutate -Dpackets=sim-follow -Dtla2tools="$TLA2TOOLS_JAR"
```
