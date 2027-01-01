# Fallback execution on a session server

Several devices may share one session, and any of them can run its turns. When none of them does,
the server that keeps the session's rows runs the turns itself.

This paper describes how such a server decides when to run a session. It shows that every message
that reaches the server runs, also when a device dies or the store fails. It then applies the same
idea to a caller whose access an application removes.

## Introduction

A **session** is a conversation with a model. Its rows live in a **store**: an inbox of messages, a
journal, and a log of events. A **brain** is a process that runs the session's turns. A brain first
takes the session's **lease**, a row in the inbox that names the process and the end of its term.
Another process may take the lease only after that end. A brain that has nothing left to run writes a
**release**, a lease row without a term.

The server hears the rows that pass through it. It runs a **fallback brain** when no device runs one.
The simplest rule starts it when a message arrives without a running term, and again when a term
ends without a release:

```text
phone    sends a message, then closes
server   starts a brain
store    refuses the brain's lease row, then recovers
server   knows of no term, so nothing starts another brain
```

The message is stored, and no process will ever look at it. The rule ties the next look to the end of
a term, and here no term began.

## The entry of a session

The server keeps an **entry** for a session while it has a reason to look again. An entry holds a
time. When that time comes, the server removes the entry and starts a brain.

| What the server learned last | Entry |
| --- | --- |
| The session was released | none |
| A term runs | the end of the term, plus 250 ms |
| The brain or the store call failed | 2 s from now |

One rule covers the table: the server removes its reason to look only when a new brain takes it over
or the store reports a release. An error reports nothing about the session, so the reason stays.

A term may also belong to a device that writes to the store without this server. The server learns of
that term when its own brain finds the lease held, and keeps the term's end as an entry.

**Proposition 1.** Suppose that store calls fail a finite number of times, that each holder of the lease
releases it, renews it or lets it end, and that the server keeps running. Then a brain claims every
message that reaches the server.

*Proof.* Consider a message that no brain claimed. When it arrived, the server either started a
brain or had an entry for the term that ran. While a term runs, its holder may claim the message. If
it does not, the term ends or the holder releases the lease, and a holder never releases while a
message waits. So the entry comes due, and the server starts a brain.

That brain claims the message, finds the lease held, or fails. The last two leave an entry again. Only
a finite number of failures occur, and each held lease ends. Some brain therefore takes the lease and
reads the inbox to its end. ∎

The message from the introduction takes this path:

```text
time     event                                    entry
0.0 s    the message arrives, a brain starts      none
0.1 s    the store refuses the lease row          2.1 s
0.1 s    the brain ends
2.1 s    the entry comes due, a brain starts      none
2.2 s    the brain takes the lease                the end of its term
2.3 s    the brain claims the message
9.0 s    the turn ends, the brain releases        none
```

An open turn needs no argument of its own. A holder that stops in the middle of a turn writes no
release, so its term leaves an entry in the same way.

**Proposition 2.** A session at rest costs the server nothing.

*Proof.* The last brain of the session wrote a release. The server removes the entry when it hears
the release. If a device wrote it past the server, the entry comes due once. The brain that it starts
finds nothing to run, releases the lease, and leaves no entry. ∎

An entry is only a hint. A brain that starts without need reads the inbox and writes at most two
lease rows. The store's order of rows still decides which process runs the session.

## Removing a caller

A device reads new rows over a **stream**, a response that stays open. An application admits each
caller in its `authorize` function. To remove a caller, it withdraws the grant and then calls `close`,
which ends the caller's streams.

A request may be admitted just before the grant goes, and open its stream just after `close` ran:

```text
request   authorize admits it                   the stream opens
app                            grant withdrawn, close ends the open streams
```

The server therefore counts the calls of `close`. A stream notes the count before `authorize` runs.
Once `close` can find the stream, the server compares the counts, and asks `authorize` again if they
differ.

**Proposition 3.** No row that lands after `close` reaches a caller whose grant was withdrawn before it.

*Proof.* If the stream was open to `close`, that call ended it. Otherwise it became visible after
`close`, so the counts differ or `authorize` ran after `close`. Either way `authorize` runs after the
grant was withdrawn, and refuses the caller before the stream sends a row. ∎

## Alternatives

**Read every session on a timer.** The server would need no entries, and it would also find messages
that arrived past it. Each round costs a read for every session ever stored, at rest or not.

**Keep a brain for each session.** A brain that never ends needs no reason to start. It holds the
session's memory and renews a lease every 10 s, also at rest.

**Store the entries.** Entries would then survive a restart. Each one would cost a write, and the lease
rows already hold the same times. A new server reads those instead, for the namespaces that its
application lists.

**Hold a lock from `authorize` until the stream opens.** `close` would then find every stream. An
application may ask a database in `authorize`, so one slow answer would hold up every other caller.

## Limits

**Unlisted namespaces.** A new server looks only at the namespaces its application lists. In any other,
a session that an earlier server left waits for a device or for its next message.

**Lasting failures.** The server asks a store that stays away every 2 s for each waiting session. A turn
that stops its process each time starts again each time. Nothing bounds either one.

**Clocks.** Proposition 1 assumes that the clocks of the server and the holders agree to within the lease's
margin. The chapter on [shared sessions](../../009-follow/README.md#clocks-and-side-effects) covers
clocks that do not.

**One server.** The propositions cover one session on one server. Two servers on one
store keep separate entries, and the inbox decides between their brains.

## Evidence

[Server.tla](../tla/Server.tla) states Propositions 1 and 2 as laws B3, B4 and B5. TLC checks them with up to
three messages, three other holders, two failed calls and two restarts, over 418,030 states.
[Stream.tla](../tla/Stream.tla) states Proposition 3 as B7, over 5,273 states. These are bounded checks and
not proofs.

Fifteen planted faults each change one part of these designs, such as the entry after a failed brain or
the second question to `authorize`. Each breaks the law that the part serves.

Six of the faults were in the Zig or TypeScript server before this chapter. Tests against the real
servers reproduce five of them in [Zig](../../../bindings/zig/sdk/test.zig) and
[TypeScript](../../../bindings/ts/src/plugins/server.test.ts).

No measurement covers a server with many waiting sessions. The costs above count calls.

[Session server](../README.md)
