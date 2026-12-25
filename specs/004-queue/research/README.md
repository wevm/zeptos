# The last steer a turn can accept

The model has answered without a tool call, so the turn is about to end. In the same moment the user
sends a correction as a steer. The answer `steered` promises that the running turn will read it.
Which steer is the last one that promise can cover?

The answer must be a point in the order of events, since the engine and the sender share no clock.
The diagram shows the same steer in a design with a gap and in the design without one.

```text
Check, then close                     Check and close in one step

turn     sender                       turn     sender
----     ------                       ----     ------
hold                                  hold
unread steers? none                        <-- steer A
     <-- steer                             --> steered
     --> steered                      unread steers? A
close                                   read A, send the next call
completed                             hold
                                      unread steers? none, so close
                                           <-- steer B
steer was accepted                         --> not-running
and no call carries it                completed
                                      B still waits in the queue
                                      B runs as its own request
```

## One event covers the question and the decision

The queue core receives one `hold` event. It either returns the unread steers or moves the slot to
`closing`. The engine is single threaded, so no command enters between the test and the change.

Take the right column. A arrives before the event, so the event returns it and the turn goes on. B
arrives after a later hold found nothing. B fails as a steer, and its request keeps its place in the
queue. Each prompt reaches the model once, by one of two routes.

The refusal matters as much as the read. A design that only closed the gap could still drop B. Since
a refused steer changes nothing, the sender needs no second command to keep the prompt.

## A closed turn is not a finished turn

A turn that closed can still work. It may ask for its structured output, or a Stop hook may send it
back to the model. Both paths make calls that could carry a steer.

The core does not reopen the slot for them. A steer could then extend a turn that already asked its
hooks to stop, and the order of the end questions would depend on arrival times. The cost is a
delay: a steer sent in that interval runs after the turn.

## The cap of 64 steers

A steer read at a hold sends another call. A sender that steers at every hold can therefore keep a
turn alive while other requests wait. The cap of 64 steers per turn ends that. The next steer waits
in the queue, as B does.

The number is a compromise. A parent with more than 64 children that finish in one turn reads the
rest in later turns, each with its own call. A smaller cap would split such work earlier. A larger
one would grow a fixed array in every session.

## What would change the design

A provider that accepts new user input during a reply would move the last point past the hold. The
turn could then add a steer to a call in flight, and the hold would no longer be a step boundary for
it.

A steer that must reach this turn or fail would need another command. The present one falls back to
the queue, which suits a prompt and not an instruction such as "stop after this step".

## Evidence

### The gap

The planted fault `complete_with_pending` completes a turn at a hold without a look at its steers.
TLC rejects it with `NoLostSteer`. The same fault in the core fails the lab and the engine
simulation.

```sh
# The row expects a violation. The build fails if TLC finds none.
zig build spec -Drows=queue-mutation-complete-with-pending -Dtla2tools="$TLA2TOOLS_JAR"
```

### A progress law that assumed too much

An audit on 2026-12-07 found that steers could hold a turn open without limit. Q8, the law that every
request ends, still passed. The model sends each ID once, so its supply of steers ran out before the
queue starved.

Q9 now states the bound itself. The fault `no_steer_cap` violates it in the model and fails a
scenario that sends 65 steers in one turn.

```sh
# The turn takes 64 steers, and the last runs as its own request.
zig build scenarios -Dscenario=queue-steer-cap
```

### A hold that ignored its steers

The design already stated that a steer ends a wait, and the engine did not do it. A steer sent while
`sleep 30` ran in the background waited for the command. The regression test allows 10 seconds, and
it failed.

Since the fix of 2026-12-16 the turn reads the steer after about 2 seconds. No model had shown the
fault, since the model has no background work.

### Restarts

On 2026-12-18 a test killed the owner of a session with SIGKILL around the writes of queue decisions.
All 56 runs on SQLite and PostgreSQL ended with the same requests as an orderly close. They cover the
chosen points only, so another point between two writes may still be unsafe.
