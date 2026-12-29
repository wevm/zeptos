# 020. Session server

**A session server lends one store to many devices over HTTP, and finishes the sessions that no
device finishes.**

## Motivation

A device closes, sleeps or loses its network in the middle of a turn. The store keeps every row, but
a store runs nothing. Some process must notice that a session needs a brain, and it must notice
without a read of every session every second.

The same process carries the devices' streams. A stream must deliver each row once, end when the app
revokes its caller, and never hold up a server that stops.

## Design

### The server and its store

The server answers each route for one **namespace**, the part of the store that `authorize` returned
for the caller. Without one, the caller reaches the whole store, whose rows sit where a client
without a server keeps them. The server decides no order: the store refuses an append at any position but the end, and the
[inbox](../008-inbox/README.md) decides who runs a session.

```text
device --- append, read, send ---> server ---> store
device <-- follow, subscribe ----- server
                                     |
                                     +--- fallback brain: one task for each session that needs it
```

The **fallback brain** opens the session as any other process would. It takes the lease, runs what
waits, and releases the lease once nothing arrived for `idle_ms`, 1 s by default.

### The program around the server

A program with its own routes mounts the server beside them. TypeScript passes a request to
`server.fetch`. Zig calls `start`, then `handle` for each request, then `stop`.

A `host` connects the program to the sessions that the server runs. Without one, each session runs
on the server's client.

| Call | When | What it is for |
| --- | --- | --- |
| `open` | before the server opens a session | names the client and the options |
| `event` | for each event, stored and live, also of an agent | shows a session outside its devices |
| `rest` | once open, after its events, and at least once a second | reads what changes without an event |
| `close` | once for each `open` that returned options | frees what `open` made |

The session uses the providers, plugins and hooks of the client that `open` names. Its rows still go
to the store of the server's client, so each device follows it.

`open` may decline, such as without a key for the model. The session then rests with its messages in
the inbox. The next message, a device's `wake`, or the program's `run` asks again. No timer does,
since only the program knows when the answer changes.

An agent's status can change without an event, as when it closes. A program that shows agents
therefore reads the session's tree in `rest`. That tree also names each agent's session id, which a
device opens to [follow the agent](../009-follow/README.md#agents-and-the-model).

An agent's rows and live text sit on the routes of the agent's own session id. For those requests
`authorize` receives that id, so an app that admits a caller session by session looks up the lead. A
prompt to an agent comes as a `send` on the lead's session, whose command names the agent's id. A
switch of the model is a `send` too, and its command names the model.

`authorize` may also name the **author** of a prompt. The server writes it to `meta.by` over what
the device sent, and keeps the rest of `meta`. A caller that may `append` writes its rows itself, so
an app that trusts the author refuses that action, except on a scope of `file/<session>/`. A device
puts the [files of its prompts](../009-follow/README.md#files) there, and each scope sits on its own
session's route. The answer 404 hides that a session exists.

A prompt without a `hand` runs on the session's default one, whoever sent it. In a session of several
people with hands of their own, `authorize` therefore refuses a `send` that names no hand of its
caller. The engine refuses to steer a turn from a prompt that names another hand. Such an app also
refuses every other `append`, and a `replace` or an `agent` that touches the work of somebody else,
since that work keeps its hand. A hand with a `description` is open to every turn through `run_on_hand`.

### What the server remembers of a session

The server hears a row only if it lands through it. For a session without a brain it keeps at most
one entry, which says when to look again:

| Entry | Set by | Looks again |
| --- | --- | --- |
| none | a release, or nothing heard | at the next message or `wake` |
| live | a lease row, or a brain that found the session held | 250 ms after the term ends |
| ended | a row that ends the term without a release | within 500 ms |
| retry | a brain that failed | after 2 s |

```mermaid
stateDiagram-v2
    [*] --> none
    none --> brain: a message or a wake
    brain --> none: released
    brain --> live: another process holds the lease
    brain --> retry: a store call failed
    none --> live: a lease row
    live --> live: renewed
    live --> none: released
    live --> ended: cut, or the term passed
    ended --> brain: the timer
    retry --> brain: the timer
```

To look again is to start a brain, never to guess. The brain reads the inbox, and the store's order
decides. A look that was not needed costs one read and one lease, so a doubtful entry is always safe
and a missing one never is.

### One task for each session

A wake that finds a brain running sets `again`, and the task looks once more before it ends. Without
that flag, a message that lands between the release and the end of the task starts nothing.

### A server that starts

`namespaces` names the parts whose sessions a new server looks after. It reads the index and the
last lease of each session, and wakes those that are not at rest. If the store fails, it reads that
namespace again after 2 s.

Without `namespaces`, a session that an earlier server left waits for a device or for its next
message.

### The life of a stream

1. `authorize` admits the caller. The server notes how often `close` had run before it asked.
2. The stream joins the listeners of its scope or topic.
3. If `close` ran since step 1, the server asks `authorize` again and refuses a revoked caller.
4. The stream forgets its news, reads the scope, and checks that nobody ended it.
5. It sends what it read. With nothing to send, it waits for news, for its end, or for 1 s.

An app that revokes a caller removes the grant and then calls `close`. Each stream either joined
before the `close`, which ends it, or finds in step 3 that `close` ran.

The 1 s bound finds rows of a process that appends to the store without this server. A topic holds
no rows. A reader of a topic that falls behind keeps the last 1,024 messages, and at most 1 MiB of
them unless the last one alone is longer.

The Zig server keeps the text that a fallback brain writes until the log holds it. In step 2 a new
reader of a topic first receives that text from its start. The TypeScript server keeps none, and
neither server keeps text that another process publishes. Such a reader waits for the finished
message. So does one that comes after a retry of a reply that had begun.

### Bounds

| What | Zig | TypeScript |
| --- | --- | --- |
| Open connections | 1,024, or `max_connections` | the host's |
| Time for the head of a request | 60 s, or `head_ms` | the host's |
| Time for a body, and for an answer or one event | five times that | the host's |
| Messages that wait in one inbox | 64 | 64 |
| Rows of one answer or event | 256, and 1 MiB past the first row | 256, and 1 MiB past the first row |
| Entries | one for each session with a holder or a failed brain | the same |
| Live text | the unfinished reply of each session that a fallback brain runs | none |

### Assumptions of a host

- The store keeps each `append` and refuses a stale one ([shared sessions](../009-follow/README.md)).
- The clocks of the server and the holders agree to within the lease's margin.
- The app removes a grant before it calls `close`.
- `open` returns options for each session that needs a brain. B3 and B4 hold for no session that it
  declines, until the program calls `run`.
- Store calls fail a finite number of times, and the server restarts a finite number of times.

The last one hides a cost. A turn that kills its process on each run starts again with each server,
up to [the limit below](#the-limit-of-crashes). A store that stays away is asked every 2 s for each
session, without a limit. A turn that waits for a provider ends by the [retry limits](../003-retry/README.md).

### The limit of crashes

A turn can stop the process that runs it, such as a command that takes all memory. Each of its
runs may cost a model call. After six holders stopped in one turn, the next one ends the turn:
`run.failed` with the code `crashes`. That holder replays the journal, sends no model call and runs
no tool. The [cancelling record](../006-journal/README.md) (J12) makes the end durable, and the
finished record names the reason. The next queued message then runs.

The lease row holds the count, so several servers on one store share it:

- A holder that finds a lease that ran out adds one to its count. The new lease row carries the sum.
- A holder that closes with the turn open, as a server does on a normal exit, ends its term early. It
  adds nothing, and the count stays. The next holder can then end a turn whose end was cut short.
- A release ends the count. A session that fails to open releases nothing, since a turn may be open.
- The first record of a new turn ends the count. The holder writes its lease row again before it
  stores that record, so a crash between a turn's end and the next turn does not count against
  the next one. If the store refuses the row, the record does not land either.

An open turn of a sub-agent ends with the same count, since the root's lease covers its agents. A
message that stops the process before its turn's first record, such as in a hook, has no
turn to end. It starts again with each server and costs no model call.

A fixed limit was chosen over two others. No limit costs a model call per crash, forever. A wait
that grows between runs keeps the promise that a turn is never given up, at a lower cost that still
has no bound.

## Laws and invariants

`B` names the laws of the **session server**. B1, B2, B6, B7, B10 and B11 hold at every step. The others
promise progress, under weak fairness of every step but a fault, an arrival or a revocation.

- **B1. A server runs at most one brain of a session at a time.** Inv `OneBrain`. Mutation `spec:second_task`.
- **B2. A session that anyone released has no open turn.** Inv `ReleaseIsDone`. Mutation `spec:early_release`.
- **B3. Every message that lands through the server is claimed, whoever holds the lease and whatever fails.** Property `EveryPromptRuns`. Mutation `spec:forget_failed`.
- **B4. Every turn ends, also with every device closed for good.** Property `EveryTurnEnds`. Mutation `spec:forget_cut`.
- **B5. A session at rest costs the server no task and no entry.** Property `RestCostsNothing`. Mutation `spec:keep_entry`.
- **B6. A stream delivers the rows of its scope in order, each once.** Inv `RowsInOrder`. Mutation `spec:skip_unread`.
- **B7. No row that lands after `close` reaches a caller whose grant the app removed first.** Inv `NoRowAfterClose`. Mutation `spec:ask_once`.
- **B8. Every row reaches each open stream of its scope, also a row that another process appended.** Property `RowsArrive`. Mutation `spec:late_forget`.
- **B9. Every stream ends once its caller is closed or the server stops.** Property `StreamsEnd`. Mutation `spec:deaf_wait`.
- **B10. A server lists each space that a call, a brain or a timer works in, so `dispose` stops every brain.** Inv `WorkIsListed`, `DisposeStopsAll`. Mutation `spec:timer_first`.
- **B11. A turn that six of its holders stopped in ends with an error before another run, and no other turn ends for that reason.** Inv `RunsAreBounded`, `OnlyStopsEnd`. Mutation `spec:late_end`. Test `scenario:crashes-end`, `scenario:crashes-below`, `scenario:crashes-count-refused`, `scenario:crashes-end-closed`.

B3 and B4 across a restart need `namespaces`.

## Alternatives

**Read every session on a timer.** No entry could be wrong. The cost grows with every session ever
opened, and a server with 100,000 of them would read 100,000 inboxes for each round.

**Let the devices ask.** A `wake` from a device is enough while one is open. Nothing asks once the
last device closed, which is the case that the server exists for.

**Keep a brain open for each session.** The brain hears every row and needs no entry. Each costs a
lease that renews every 10 s and the session's memory, also at rest.

**Hold a lock from `authorize` to the listener.** `close` could then find every stream. An app's
`authorize` may ask a database, so one slow answer would hold up every other caller.

## Verification

[Server.tla](tla/Server.tla) models one session, its brain, a holder that the server hears and one
that it does not. [Stream.tla](tla/Stream.tla) models one stream beside a writer and an
app. [Space.tla](tla/Space.tla) models the spaces that the TypeScript server opens for a call and drops
once nothing holds them.

| Config | Bounds | Distinct states |
| --- | --- | --- |
| `server` | 2 messages, 2 holders, 2 failed calls | 14,844 |
| `server-restart` | 2 messages, 1 holder, 2 failed calls, 1 restart | 26,525 |
| `server-wide` | 3 messages, 3 holders, 2 failed calls, 2 restarts | 418,030 |
| `server-sick` | 2 messages, 1 turn that kills its process, a limit of 3 stops | 30,461 |
| `server-sick-six` | 3 messages, 2 such turns, the limit of 6 stops | 33,746 |
| `stream` | 3 rows, 2 closes | 5,273 |
| `space` | 3 spaces, 3 failed brains | 98 |

Twenty-six planted faults each violate their law, and six witnesses reach the hard paths. The
rows `server-forgotten` and `server-forgotten-turn` keep one gap visible: a restart without
`namespaces` breaks B3 and B4.

Three of the planted faults were in both servers until this chapter. The host tests reproduce them
in [Zig](../../src/sdk/test.zig) and [TypeScript](../../bindings/ts/src/plugins/server.test.ts):

- `forget_failed`: a brain whose lease row the store refused left its message waiting for good.
- `forget_held`: a message under a lease that the server never heard waited for good once the holder died.
- `recall_once`: a namespace whose first read failed was never read again.

`forget_cut` was in the Zig server, and `ask_once` and `check_first` in both. The same files hold
their tests, except for `check_first`, whose window no test can hold open. `timer_first` was in the
TypeScript server, where a brain that started again ran on after `dispose`. The Zig server keeps its
spaces and cannot drop one.

A **sick turn** in the model kills each process that runs it, and another process always starts. B4
then depends on the count alone. Eight of the planted faults break the count. `clear_own` is the
least obvious: a holder ends the turn and stops before it clears the count, and the next holder
finds no open turn and leaves the count. The next message then ends for the stops of the turn before.
`carry_count` stood in all three SDKs until this model: when the store refused the row without a
count, the next turn's first record landed all the same. The crash sweep of the shared scenarios
found `close_forgets` and `release_unopened` there. A seventh holder that closed or failed to open
let the turn run again.

What the checks leave out:

- **The code.** The server has no pure core, so no lab walks it. The models and the host tests are two readings of one design.
- **Many sessions.** A model holds one. The server's maps hold each session alone, and only their bounds are shared.
- **A reader that stops reading.** The write blocks until the server ends the connection. No committed test waits that long. A run by hand ended such a stream after 16.5 s with `head_ms` at 50.

```sh
# Model-check the chapter and check its laws.
zig build spec trace -Dpackets=server -Dtla2tools="$TLA2TOOLS_JAR"

# Run the host tests.
zig build sdk
cd bindings/ts && pnpm test --run src/plugins/server.test.ts
```

## References

- Servers in [Zig](../../src/sdk/server.zig) (`Server.hear`, `watch`, `runBrain`, `stream`) and [TypeScript](../../bindings/ts/src/internal/Space.ts) (`watch`, `wake`, `recall`) with its [routes](../../bindings/ts/src/plugins/server.ts)
- [Routes and scope rules](../../src/remote/rules.zig), and the command [`zeptos serve`](../../src/cli/serve.zig)
- [Session inbox](../008-inbox/README.md) and [shared sessions](../009-follow/README.md), whose F9 rests on B4
- [Model verdicts](tla/check.tsv)

jxom approved B1 to B10 on 2026-12-25, and B11 on 2026-12-26. A change to a law reopens its model,
its code and its planted bugs.

### Prior art

- [Gray and Cheriton, Leases](https://www.cs.cmu.edu/~15712/papers/gray89.pdf) lets a server act alone once a term ends. The live entry is that deadline.
- [Lampson, Hints for computer system design](https://www.microsoft.com/en-us/research/publication/hints-for-computer-system-design/) separates a hint, which may be wrong and is checked, from the truth. An entry is a hint, and the inbox is the truth.
- [The WHATWG standard for server-sent events](https://html.spec.whatwg.org/multipage/server-sent-events.html) defines the stream format and leaves the position after a reconnect to the reader, as a follower's `from` does.

### Research

[Fallback execution on a session server](research/README.md)

[Specs](../README.md)
