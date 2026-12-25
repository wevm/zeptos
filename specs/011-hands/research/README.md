# A bounded reply cache needs a third answer to a resumed call

A brain sends a command to a hand, and the connection drops. The brain dials again and asks for the
reply. If the hand holds none under that ID, two histories fit. The request died on the wire, or it
ran and the hand discarded its reply to save memory.

The first history permits the brain to report that nothing happened. The second forbids it. A hand
with one answer for both misleads the brain in one of them.

```text
 hand's memory of ID 7       resume 7            brain reports
 --------------------------------------------------------------------------
 two answers
   reply kept                the reply           the value         true
   never received            NOT_RECEIVED        did not run       true
   ran, reply discarded      NOT_RECEIVED        did not run       FALSE
                                                 the model runs it twice

 three answers
   reply kept                the reply           the value         true
   never received            NOT_RECEIVED        did not run       true
   ran, reply discarded      not_kept            outcome unknown   true
```

## Forget the reply before the ID

A reply can hold 1 MiB, and an ID holds 8 bytes beside a hash of its session. The two need
different limits. The hand keeps 256 replies and then 4,096 IDs without replies.

Trace ID 7, whose ack was lost. After 256 later replies, the hand discards the reply to 7 and keeps
the ID. After 4,096 more, the ID leaves its own entry and joins a range. A repeated request for 7
still finds the range and does not run.

Ranges stay few because an attachment counts its IDs up from one random start. Even an endless list
of ranges would grow, so that list has a limit as well. At the limit the hand joins the two
nearest ranges.

That last step accepts an error. The gap may contain a fresh ID, whose request the hand then refuses.
The caller reads an unknown outcome for a call that never ran. The opposite error runs a command
twice, and no message can undo it.

## A restart erases the whole memory

A restarted hand holds nothing, so `NOT_RECEIVED` would be its answer to every ID. No rule inside the
hand can prevent that. The brain must detect the restart instead.

The runtime ID in the catalog does so. The brain compares it before it sends `resume`, and marks each
open call unknown when it differs. The hand's truthful answer about its own life never reaches a call
from an earlier life.

## What would change the design

A slot table, as in [NFSv4.1](https://www.rfc-editor.org/rfc/rfc8881.html), removes eviction. The client numbers its slots, and the next request in a
slot frees the reply before it. The bound then follows from the number of slots. It needs a session
that outlives the client's restart, and a new brain here has no such state.

A hand that wrote its replies to disk could answer after a restart. It would sync before each reply,
and one file system would hold both the command's effect and its record. That cost is worthwhile
when hands restart often under long calls.

## Evidence

### Two brains that counted from one

Until 2026-11-26 the brains numbered requests from 1 on each attachment. After a crash or a lost
ack, the next brain read an old reply as its own, and its command never ran.

Each attachment now draws a random first ID. The planted fault `ids_from_one` restores the old count,
and the simulation rejects it.

### A repeat past every limit

A check on 2026-12-18 sent ID 1 again after 4,353 requests, one more than the hand remembers singly.
The edit it carried ran once.

A host test keeps that case. It pushes an ID out of the 4,096 entries, repeats it and requires
`not_kept`. As a control, a lower ID that the hand never saw still runs.

### The simulation

The [simulation](../../../src/sim/hands.zig) cuts the link between a real brain and a real hand, at
seeded bytes. It fails if a call ran twice, or if a call that read `NOT_RECEIVED` ran at all. On
2026-12-23 all 2,000 seeds passed, with up to four callers on one connection.

```sh
# Run the simulation, then plant its bugs. Each must fail within 100 seeds.
zig build sim -Dsim=hands -Dfull
zig build mutate -Dpackets=sim-hands -Dtla2tools="$TLA2TOOLS_JAR"

# Replay the recorded probes, which include the limit on kept replies.
zig build replay
```

### What this does not establish

TLC checks a hand that keeps every reply until its ack. No model covers a hand that forgets, so the
third answer rests on the probes and the host test. The simulation makes at most 16 edits per seed and
never reaches either limit.
