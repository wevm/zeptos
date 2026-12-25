# Messages that arrive as a turn ends

A user can send a correction while the model works, and the running turn should read it. If the
message arrives as the turn ends, a careless design accepts it and never reads it.

This paper describes a rule that settles the question in one step. Every message then reaches the
model in the running turn, or stays queued as a request of its own.

## Introduction

A **turn** answers one request of the user, with as many model calls as it needs. Other requests
wait in a **queue**. A **steer** is a message for the running turn. The turn adds it to its next
model call.

After a reply without tool calls, the turn **holds**: it checks whether anything is left to do
before it ends. The acceptance of a steer is a promise that the turn will read it. The difficulty
lies in the last moment when the promise can still be kept:

```text
check, then close                     check and close in one step

turn     sender                       turn     sender
----     ------                       ----     ------
hold                                  hold
unread steers? none                        <-- steer A
     <-- steer                             --> accepted
     --> accepted                     unread steers? A
close                                 next call carries A
turn ends                             hold
                                      unread steers? none, so close
                                           <-- steer B
the steer was accepted,                    --> refused
and no call carries it                turn ends
                                      B runs as its own request
```

## A single step for the check and the close

The queue is a state machine that handles one event at a time. At a hold, it receives a single
event. If a steer is unread, it returns all unread steers, and the turn sends another model call.
Otherwise it marks the turn as **closing**, and a closing turn accepts no steer.

A refused steer changes nothing. Its request keeps its place in the queue, so the sender needs no
second command.

**Proposition 1.** Every accepted steer is read by its turn, unless the turn fails or is cancelled.

*Proof.* The queue accepts a steer only while the turn is not closing. Consider the first event at
which the turn reads its steers or closes. If this is a model call after tool results, the call
carries every unread steer.

If it is a hold, the steer is unread, so the queue returns it and does not close the turn. A turn
that neither fails nor is cancelled reaches one of these events before it ends. ∎

**Proposition 2.** No message reaches the model twice.

*Proof.* An accepted steer leaves the queue, so its request never starts a turn. A refused steer
stays in the queue and joins no turn. The state machine handles one event at a time, so no message
takes both paths. ∎

## Closing turns

A closing turn may still work. It can ask once for a missing structured answer, or a hook can send
it back to the model. Both cases lead to further model calls that could carry a steer.

The queue does not reopen the turn for them. Otherwise a steer could extend a turn after its hooks
had already agreed to stop. A steer that arrives in this interval waits for its own turn, which
costs time and loses nothing.

## The number of steers

Each hold that returns a steer leads to one more model call. A sender that steers at every hold
could keep a turn alive forever, while other requests wait. A turn therefore accepts at most 64
steers, and the next one stays in the queue.

It follows that steers extend a turn by at most 64 holds. The number balances two costs. A parent
agent with more than 64 children that finish together reads their reports over several turns. A
larger number would enlarge a fixed array in every session.

## Alternatives

**A separate check and close.** The two steps are easier to place in an engine. The left side of
the diagram shows the message that they lose.

**Return unread steers to the queue when a turn fails.** The message would then run without the
work that it refers to. Its request has also already reported an end. zeptos drops such a steer
with its turn.

**A steer that must join this turn or fail.** The present command falls back to the queue. That
suits a message, and not an instruction such as "stop after this step", which would need a command
of its own.

## Limits

**Failed turns.** Proposition 1 excludes a turn that fails or that the user cancels. The sender of
a steer has then received an acceptance for a message that no model read.

**Replies in progress.** A steer waits for the end of the current model call. A provider that
accepts new input during a reply would move the last moment past the hold.

**Restarts.** A restarted turn counts its steers from the unread ones, so it can accept more than
64 across several processes.

## Evidence

### The lost message

The planted fault `complete_with_pending` ends a turn at a hold without a look at its steers. TLC
rejects it in the model. The same fault in the code fails the lab and the engine simulation.

```sh
# The row expects a violation. The build fails if TLC finds none.
zig build spec -Drows=queue-mutation-complete-with-pending -Dtla2tools="$TLA2TOOLS_JAR"
```

### The bound on steers

An audit on 2026-12-07 found that steers could hold a turn open without limit. The law that every
request ends had still passed, since the model sends finitely many messages. A separate law now
states the bound. The fault `no_steer_cap` breaks it, and also fails a scenario that sends 65
steers.

```sh
# The turn takes 64 steers, and the last runs as its own request.
zig build scenarios -Dscenario=queue-steer-cap
```

### A steer during a background command

A steer should also end a hold that waits for a background command. Until 2026-12-16 the engine did
not do so: a steer sent during `sleep 30` waited for the command. The turn now reads it after about
2 seconds. The model could not show this fault, since it has no background work.

### Restarts at chosen points

On 2026-12-18, a test killed the owner of a session around each write of a queue decision. All 56
runs, on SQLite and PostgreSQL, ended with the same requests as an orderly close. The runs cover
only those points.
