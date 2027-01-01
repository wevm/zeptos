# Remembering remote calls in bounded memory

An agent can run its commands on another machine. If the connection breaks, the agent asks that
machine what became of a command. A wrong answer makes the agent repeat work that already happened,
or trust work that did not.

The remote machine cannot remember every command forever. This paper describes how it forgets
results and still never claims that a command did not run when it did.

## Introduction

The **brain** runs the agent, and a **hand** runs its commands on another machine. Each **request**
from the brain has a numeric **ID**.

The hand returns a **reply** and keeps a copy of it, since the connection can break before the
reply arrives. The brain confirms each reply with an **ack**, and the hand then deletes the copy.

After a broken connection, the brain connects again and sends **resume** with the ID. This message
only asks for the reply and never starts the command. Suppose that the hand has two possible
answers, the reply or "not received":

```text
state of the call          two answers         three answers

reply kept                 the reply           the reply
never received             not received        not received
ran, reply deleted         not received        no longer kept
                                |                    |
                                v                    v
                           The agent assumes    The agent treats the
                           that nothing ran     outcome as unknown
                           and runs it again.   and checks first.
```

The last row occurs when acks are lost or a brain never returns. The hand must eventually delete
old replies, and it must then answer differently than for a request that never arrived.

## What the hand keeps

A reply can take 1 MiB, and an ID takes 8 bytes with a hash of its session. The hand therefore
forgets in three stages:

```text
older                                                            newer

ranges of IDs            single IDs             replies with their IDs
at most 4,096            at most 4,096          at most 256, or 16 MiB

answer: no longer kept   answer: no longer kept answer: the reply
```

When the replies exceed their limit, the hand deletes the oldest one and keeps its ID. When the
single IDs exceed theirs, the oldest joins a range of neighboring IDs. When the ranges exceed
theirs, the hand joins the two ranges with the smallest gap between them.

**Proposition 1.** While the hand process lives, it never answers "not received" for a request that
it ran and whose reply the brain has not confirmed.

*Proof.* While the command runs, the hand holds the request and answers it at the end. It then
records the ID with the reply. A deletion of the reply moves the ID to the single IDs, and later
into a range.

A range only grows, since joining two of them covers both and the gap between. The ID therefore
always lies in one of the three stages, and none of them answers "not received". ∎

The memory is bounded as well: by the three limits, whatever the brain sends.

## The error that remains

Joining two ranges also covers the gap between them. A new request with an ID from that gap finds
its ID in a range, and the hand refuses it. The agent then reads an unknown outcome for a command
that never ran.

This error is safe. The agent checks the state and can run the command again. The opposite error
runs a command twice, and no later message can undo that.

The error is also rare. A brain numbers its requests upward from one random start, so its IDs form
few ranges. The random start lies between 1 and $2^{52}$, which makes an overlap between two brains
unlikely.

## Restarts of the hand

A restarted hand remembers nothing, and Proposition 1 no longer applies. It would answer "not
received" for every ID.

Each hand process therefore draws a random **runtime ID** and sends it at every connection. If the
runtime ID changed, the brain marks its open calls as unknown and does not ask. An answer thus
always comes from the process that received the request.

## Alternatives

**Numbered slots.** The file protocol [NFSv4.1](https://www.rfc-editor.org/rfc/rfc8881.html)
assigns each client a fixed set of slots. A new request in a slot permits the server to forget the
previous one, so no reply is forgotten early. It requires a client state that survives restarts,
which a new brain does not have.

**Replies on disk.** The hand could then answer after a restart. It would write to disk before each
reply. This is worthwhile if hands restart often during long commands.

**Deletion by age.** The hand could keep replies for an hour. The memory would then follow the
request rate, and a brain that returns later would still need the third answer.

## Limits

**The model.** The TLA+ model describes a hand that keeps every reply until its ack. The Lean proof
below covers the three stages, and no model covers them together with a restart.

**Small simulations.** The simulation sends at most 16 edits in a run and never reaches a limit.

**Lost results.** The third answer prevents a wrong claim, and it does not recover the reply. The
agent still has to find out what happened.

## Evidence

### A machine-checked proof

[Memory.lean](../lean/Memory.lean) models the three stages with the rules of the hand's code. The
theorem `resume_is_honest` is Proposition 1, for any limits above zero and any order of requests,
results, acks and broken connections.

The theorem `runs_once` adds that a request sent twice runs at most once until its ack. A
[lab](../../../tests/labs/hands/memory.blood) compares the model with the code on random runs.

### Colliding IDs

Until 2026-11-26, each brain numbered its requests from 1. After a crash, the next brain read an
old reply as its own, and its command never ran. The random start removed this. The planted fault
`ids_from_one` restores the old numbering, and the simulation rejects it.

### Requests past every limit

On 2026-12-18, a test sent the first request again after 4,353 others, one more than the hand
remembers singly. The edit in that request ran once.

A host test keeps this case. It requires the answer "no longer kept" for an ID that left the single
IDs. As a control, a lower ID that the hand never received still runs.

### Cut connections

The [simulation](../../../bindings/zig/sim/hands.zig) cuts the connection between a real brain and a real
hand at random bytes. It fails if a command ran twice, or if a command ran although the brain read
"not received". On 2026-12-23, all 2,000 seeds passed, with up to four callers on one connection.

```sh
# Run the simulation, then plant its bugs. Each must fail.
zig build sim -Dsim=hands -Dfull
zig build mutate -Dpackets=sim-hands -Dtla2tools="$TLA2TOOLS_JAR"

# Check the proof, then change its rules. Each change must fail.
zig build proofs -Dpackets=hands

# Replay the recorded probes, which include the limit on kept replies.
zig build replay
```
