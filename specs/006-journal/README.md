# 006. Journal

**A journal is the append-only record of a session.
It stores the intent of each step before the step acts, so a restart repeats no tool call.**

## Motivation

A turn is a chain of effects outside the process. A model call costs money, and a tool call may
delete a file or push a branch. The process can die between any two instructions, and then its memory
is gone while the effects remain.

A restart must continue the turn without a second run of a command that already ran. It cannot ask the
command, since a shell command carries no key that identifies an earlier run. It must decide from the
disk alone, although a crash can leave the last write half done.

Durable storage costs a sync per write, and a turn can hold hundreds of steps. The journal needs the
fewest syncs that still order each effect after the record that announces it.

## Design

### Records

A turn runs as a sequence of **steps**, numbered from 0. A step is one model call or one tool call. The
[core](../../src/core/journal/journal.blood) makes **records** about steps, and the host stores them in order. A
record is **stored** once the host acknowledges it, which the native host does after a sync.

Three records carry most of the design. An **intent** states that a step is about to act. An
**outcome** states how it ended: a `result`, or `interrupted` for a call that a crash cut off. A
`finished` record ends the turn.

Each record starts with a 16-byte head, little endian:

```text
 0                8         12     13     14       16
 +----------------+---------+------+------+--------+---------------------+
 | input digest   | step    | type | kind | offset | payload             |
 | u64            | u32     | u8   | u8   | u16    | length set by entry |
 +----------------+---------+------+------+--------+---------------------+
   hash of what     order     what   which  place in   the reply, the tool
   the step reads   in turn   it is  effect its batch  result, the prompt
```

| Type | Record | Payload |
| --- | --- | --- |
| 0 | `intent` | For a model call, the new history. Step 0 adds the request key and the prompt. For a tool call, empty, or the call with what its [hooks](../015-hooks/README.md) changed and the denials before it. |
| 1 | `result` | The reply, or a status byte and the tool's text |
| 2 | `interrupted` | Empty |
| 3 | `finished` | The last history of the turn |
<<<<<<< HEAD
| 4 | Request | A request that was steered, dequeued or queued, or that failed before its first step, with the reason |
| 5 | `cancelling` | Empty |
=======
| 4 | Request | A request that was steered, dequeued or queued |
| 5 | `cancelling` | Empty, or the denials that no intent holds |
>>>>>>> 3df5054 (deny one)
| 6 | Checkpoint | The state of the session, with the format version in the `kind` byte |
| 7 | Cell values | Triples of hand, key and JSON value from a script |

The kinds are `model` 0, `external` tool 1, `safe` tool 2, summary call 3 and nested call 4. Types 4, 6
and 7 never reach the core. The [engine](../../src/engine) writes and reads them around it.

### Intent before effect

A step passes through three phases. It **waits** until the store holds its intent and every record
made before it. It then **acts**. It is **done** once its outcome exists.

```mermaid
stateDiagram-v2
    [*] --> waiting: no record, append the intent
    [*] --> acting: model intent alone, send again
    [*] --> done: stored outcome, replay it
    [*] --> done: tool intent alone, append interrupted
    [*] --> refused: record for other input
    waiting --> acting: intent stored
    acting --> done: append the result
    done --> [*]
    refused --> [*]
```

The entry arrows are the whole recovery rule. After a restart the turn begins again at step 0, and the
log answers each step that it holds. New work starts at a step without a record or at a model call
without a reply.

A crash falls into one of three windows, and the log shows which:

```text
 step   begins      intent stored    acts      returns    result stored
          |               |            |          |             |
 ---------+---------------+------------+----------+-------------+------->
          |<-- window 1 ->|<-------- window 2 ----------------->|<- 3 --

 log      no record        intent alone                          intent,
 holds                                                           result

 restart  runs the step    tool call: interrupted, never rerun   replays
          for the first    model call: sent again                the
          time                                                   result
```

Window 2 is the hard one. The log looks the same whether the command never started, half finished or
succeeded. The core therefore reports the call as interrupted, and the model reads this text:

```text
The host crashed while this tool call ran, so its outcome is unknown. Check
what it did before you run it again.
```

The rule covers a tool that the [tools chapter](../002-tools/README.md) marks as safe, such as a file read.
It has one exception. The engine answers a `StructuredOutput` call itself, and the answer follows from
the call's input and the schema. A resumed turn finds the call cut off, checks the input again and takes
the same answer. The record is still `interrupted`.

A model call changes nothing outside the provider, so the engine sends it again. The provider may bill
it twice.

### Input digests

Each step hashes its input into the digest of its records. A restart that presents another input for a
stored step refuses the turn, which fails with `the journal recorded step N of this turn for other
input`. The session then stops its journal. A model call without a reply is the exception, since the
engine sends it again in any case.

### Batches

A **batch** is a run of tool calls that may overlap. A model call is a batch alone. The steps of a batch
begin in call order and act together, and their results arrive in any order.

The next batch begins once every step of this one has an outcome. Each call that a crash cut off needs an
`interrupted` record of its own.

The offset in the record head is the step's place in its batch. A restart must form the same
batches as the first run, and a step stored at another offset refuses the turn.

### The cost of an append

One append is one write and one sync, and it can carry several records. Let a turn make $m$ model calls
and $t$ tool calls, one after the other. Each step waits for its own intent, and the finished record
follows the last outcome. The number of appends $a$ obeys

$$
a \ge m + t + 1 .
$$

The results add nothing. A direct result shares the append of the next intent, since nothing acts between
them. The native host uses one append more, since the turn [holds](../001-turn/README.md#the-hold)
between its last reply and its finished record.

A batch of $n$ calls needs one append for all its intents. Before each sync, the native host also collects
answers that are ready, up to 1,024, so parallel scripts share syncs.

### The native file

The native host keeps one file per session. Each append is one checksummed frame, so a crash leaves an
append whole or absent. The [journal file chapter](../016-checkpoints/README.md) specifies its frames,
its syncs and how an open tells a torn append from a damaged one.

### Checkpoints

A log that only grows makes every resume slower. Between turns the engine may store a **checkpoint**: the
history, the request table, the cell values, the compaction state and whether the last turn was
cancelled. A resume reads the last checkpoint and the records after it.

The engine waits until the records since the last checkpoint outweigh the state. All checkpoints of a
session together then take no more bytes than its records, as the
[journal file chapter](../016-checkpoints/README.md#checkpoints) proves. The native host starts its file
again from each checkpoint.

### Nested calls

A [cell](../007-cells/README.md) is a script that a tool call starts and that calls tools itself. Each
**nested call** has an intent and an outcome of its own. It names the step that started its cell. It
belongs to no batch, since a cell may run on while later steps run.

A nested result must reach the store before the cell reads it, since the script can act on it without
a model call between them. A serial script with $c$ nested calls therefore adds at least $2c$ appends.

The same barrier holds before the engine runs a hook on the result or acknowledges it to a
[remote hand](../011-hands/README.md).

The engine holds 32 slots for nested calls. A later call waits for a free slot. If its cell ends first, the
call never began and leaves no record.

### The thaw

A restart does not run a script again from its first line against live tools. It **thaws** the cell and
answers the calls that the log holds:

- **Snapshot.** The first nested intent after each wait carries the cell's state: a `ZC01` envelope
  with a count of outputs and a Zembed checkpoint. It also carries output that no call read.
- **Replay.** If the snapshot is missing or does not thaw, the cell starts from its stored source, seed
  and time. The stored answers then bring it to the same point.

The log answers each call whose intent it holds, in the order it stored the results. Calls without an
outcome come last and fail with the crash text. A call that the log does not hold is a new nested call.

Recovery matches the step, the cell, the call id, the name, the input and the operation id, since a
provider may reuse a call id. A cell does not thaw if a stored result already took its end.

One turn may store 32 MiB of this data. The engine drops a snapshot first. If the rest does not fit, the
nested call never runs. A snapshot past 8 MiB is not stored.

The tool call that observed the cell ends interrupted. After the crash text, it reads `Its cell resumed
from its last snapshot and runs on as exec cell N: read it with wait.` Every nested call follows, with up
to 2,000 bytes of its result. If no cell thawed, a later `wait` reads `exec cell N was lost when the host
restarted, and it does not run again`.

### Several turns

A session is one log. A request that arrives while a turn runs stores a **queued** record at once. A turn
reports its end only after its finished record is stored, and then the next turn begins.

A restart splits the log at its finished records. Finished turns end from the log, the first open turn
resumes and the queued requests follow. The order is that of each request's last record, so a move or
an edit in the [queue](../004-queue/README.md) stores every waiting request again.

A steered or withdrawn request also stores a record before its sender reads a result. A restart
therefore never runs a request that already ended.

The event log gets a turn's end after the finished record, so a crash between the two leaves a turn
that ended in the journal and never ended in the log. Every reader of the log would wait for it. On
an open, the host looks up each end that the journal holds, and asks the engine to `report` the ones
the log lacks. The log of a [child agent](../010-tree/README.md) gets the same. The engine reads the end back from the turn's stored replies and results: the
outcome, the tokens and the structured output. A failure that no record explains reads `the turn
ended before this model call replied`.

A checkpoint drops the records that an end is read back from. A host therefore sends the journal's
next record only once the log holds every end before it.

### Cancel and yield

A **cancel** decides how the turn ends, and a crash must not undo that decision. The `cancelling` record
goes out ahead of everything else. The calls then stop, and each open step receives an outcome without
new work. A restart that finds the record ends the turn cancelled.

Without a word on the cancel, the model reads the cancelled prompt as open work. On every harness but
`plain`, the next prompt therefore starts with a note that the turn before it was interrupted. The note
shares the prompt's segment, so the prompt's intent stores both, and a summary cuts history at the same
places. A restart between the cancel and the prompt reads the need for a note from the `cancelling`
record or from the checkpoint. A run cancelled before its prompt joined history needs none.

A host that ends a turn itself cancels with `note` false, and the next prompt then holds no note. For
example, the next prompt answers a question that the turn asked. The `input` of the `cancelling` record
is 1 for such a cancel and 0 for any other. An earlier version ignores this value and adds the note.

A turn that [stopped six processes](../020-server/README.md#the-limit-of-crashes) ends the
same way: the seventh stores the `cancelling` record first and acts on nothing after it. The turn then
fails with the code `crashes`. The `finished` record names that reason, so an end that a crash kept
out of the event log reads back as this failure and not as a cancel.

The turn can also end while a restart still replays it. A `finished` record would then name a step
before the last stored one, and no open could read the log. A cancel therefore takes the stored outcomes
first and ends the turn at the first step without one. A failure in the turn's last tool batch begins the
batch's other steps without acting, so each has its outcome before the finished record.

A failure before a later model call, as when the host allows fewer calls, has no history for that call.
The engine leaves the turn open and refuses more work until the next open, which goes on from the log.

A **yield** stops the process and leaves the turn open for a later one. It waits for a **safe point**,
where a model call may go out and all of these hold:

- This process already received a reply, so each yield moves the turn on.
- The store holds every record.
- No other step, live cell, steer or notice is open.

A yield stores nothing, since a restart from that point continues the turn anyway.

The command line yields on `--deadline MS` or SIGTERM and exits with code 3. The engine refuses a yield
with `InvalidCommand` without a journal, with an agent tree or with cells that run on a hand.

### Eager model calls

A store across a network can take longer to answer than a disk. With `eager_calls` (`eagerCalls` in
TypeScript and Swift) a model call goes out beside its intent. A crash may then send and bill
that call twice. A tool call still waits.

In the Zig host, the hooks that open a turn also answer before the store holds the prompt, since the
call waits for them. This applies to a session with a lease. The call and the append then cross the
network at once. The hooks of a prompt sent during a turn still wait for the store. In TypeScript and
Swift the opening hooks run beside the append, and their answer waits for the store.

The option is off by default and on for [shared sessions](../009-follow/README.md). The engine ignores it
while a yield is pending.

### Hosts and stores

The command line uses the file. The Zig, TypeScript and Swift packages write to a store that the
application supplies, under the scope `journal/<id>`. Each append states how many rows it expects, and
the store refuses it if the count differs. That comparison is the fence between two owners.

The Zig host runs a cell to its next wait before it takes another operation. TypeScript and Swift answer
operations concurrently, so they order them by the engine's sequence number. A cell, hook or tool then
answers only after every earlier store lands. The Zig host makes one exception, for the hooks
that open a turn with an [eager model call](#eager-model-calls).

In every host a failed append stops the engine without a reported end. The next open resumes the turn.

| Limit | Value | At the limit |
| --- | --- | --- |
| Journal file at open | 256 MiB | `TooLarge` |
| Records after the last checkpoint | 256 MiB | `limit_exceeded` |
| Calls in one batch | `tool_calls` | `limit_exceeded`, so a host can resume with a higher limit |
| Nested calls at once | 32 | The next one waits |
| Replay data per turn | 32 MiB | Snapshot dropped, then the call stops |

## Laws and invariants

`J` names the laws of the **journal**. J1 constrains transitions, and J8 and J16 promise progress. The
rest are invariants, some over the history of the session. Several laws name more than one planted bug,
since a law can fail along separate paths.

- **J1. The store only grows: a record once stored is never changed or removed. A checkpoint is the one exception: it holds the state of every finished turn before it, and the host may then drop those turns.** Property `AppendOnly`. Mutation `spec:truncate_on_resume`, `code:truncate_on_resume`. Test `scenario:store-fails-resume`.
- **J2. The store holds records in the order the core made them.** Inv `InOrder`. Mutation `spec:land_out_of_order`, `code:accept_out_of_order`. Test `blood:src/core/journal/journal_tests.blood#a log out of order is refused`.
- **J3. A tool call, external or safe, top-level or nested in a cell, runs only after the store holds its intent.** Inv `IntentBeforeEffect`. Mutation `spec:safe_without_intent`, `code:safe_without_intent`, and `spec:act_before_intent`, `code:act_before_intent`, and `spec:eager_tool`, `code:eager_tool`, and `spec:nested_without_intent`, `code:nested_without_intent`. Test `scenario:tool-ask-none`.
- **J4. A tool call, external or safe, top-level or nested, runs at most once across every crash and takeover, and one a crash cut off ends interrupted. The engine answers a cut `StructuredOutput` call again.** Inv `ToolAtMostOnce`. Mutation `spec:rerun_external`, `code:rerun_external`, and `spec:nested_no_interrupt`, `code:nested_no_interrupt`, and `spec:takeover_running` with the SDK fence's mutations in `specs/008-inbox/dst/inbox_log_owner.mutations.json`, and `code:cut_output_lost`. Test `scenario:store-fails-log-resume`, `scenario:journal-fails-output-valid`.
- **J5. The core replays a step whose outcome the store holds, never runs it again, so a stored reply reaches the turn without another model call.** Inv `StoredOutcomeReplayed`. Mutation `spec:rerun_completed`, `code:rerun_completed`, `spec:skip_outcomes`, `code:skip_outcomes`, and `code:nested_hides_outcome`. Test `scenario:journal-fails-parallel`.
- **J6. The core replays a record only for the input it records, and other input refuses the turn. A model call with no reply is the exception: the engine sends it again with the new input.** Inv `ChangedStepRefused`. Mutation `spec:replay_changed_input`, `code:replay_changed_input`. Test `lab:journal`.
- **J7. A turn has one finished record, the last one.** Inv `FinishedIsLast`. Mutation `spec:finish_twice`, `code:finish_twice`. Test `lab:journal`.
- **J8. Every turn ends, finished or refused, whatever crashes it meets.** Property `TurnEnds` under weak fairness of the store, the running process, and restarts. Mutation `spec:resume_stuck`, `code:resume_stuck`. Test `scenario:store-fails-log-resume`.
- **J9. A batch's steps begin in call order, and a step after a batch begins only when every step of the batch has an outcome. A cell's nested calls belong to no batch, and hold back no step, only the finished record.** Inv `BatchInOrder`. Mutation `spec:interrupt_once`, `code:interrupt_once`, and `spec:next_batch_early`, `code:next_batch_early`. Test `scenario:journal-fails-parallel`.
- **J10. A cell a crash cut off thaws from the snapshot its latest stored nested intent carries, or replays its stored start with its stored answers when that snapshot is missing or does not thaw, and never repeats a nested call: its calls without an outcome end interrupted before any step of the restarted turn, and the log answers each call whose intent it holds. So the call that observed the cell names every nested call's outcome.** Inv `CellNotRerun`. Mutation `spec:rerun_cell`, `code:rerun_cell`, and `spec:nested_late`, `code:nested_late`, and `code:thaw_reruns_stored`, `code:thaw_cut_call_returns`, `code:no_thaw`, `code:no_replay`, and `code:thaw_taken_cell`. Test `scenario:journal-fails-cell-resume-4`.
- **J11. A yield cuts nothing: without a crash, every step runs at most once and no call ends interrupted, whatever yields come between.** Inv `YieldCutsNothing`. Mutation `spec:yield_unsafe`, `code:yield_unsafe`. Test `scenario:yield-cell`.
- **J12. No step acts after the turn's cancel, in this process or after a restart, and a restart that finds the cancelling record ends the turn.** Inv `CancelHolds`. Mutation `spec:resume_after_cancel`, `code:resume_after_cancel`. Test `scenario:cancel-store-fails`.
- **J13. A process yields only after a model call of its own replied, so each yield moves the turn on.** Inv `YieldMovesOn`. Mutation `spec:yield_first`, `code:yield_first`. Test `scenario:yield-resume`.
- **J14. A turn writes its finished record only once every step with an intent has its outcome.** A turn that ends while a restart still replays its stored steps first gives each of them its outcome. While the log holds a later model call it writes none, and the next open goes on with the turn. Inv `OutcomeBeforeFinish`. Mutation `spec:outcome_before_finish`, `code:finish_open`, `spec:finish_unreplayed`, `code:finish_unreplayed`, and `spec:fail_unreplayed`, `code:skip_none`. Test `lab:journal`.
- **J15. Each turn reports its end once: the next turn begins only after the finished record of the turn before is stored.** Inv `TurnsInOrder`. Mutation `spec:next_turn_early`, `code:next_turn_early`. Test `scenario:two-turns`.
- **J16. A request whose queued record the store holds runs as a turn, whatever crashes follow.** Property `QueuedRuns`. Mutation `spec:forget_queued`, `code:forget_queued`, and `code:replay_blocked`. Test `scenario:queue-restart`.
- **J17. The event log ends each turn that the journal finished, once and in turn order, whatever crash comes between the two. Until it does, the journal keeps the turn's records.** Inv `EndRecoverable`, `EndsInOrder`, Property `EveryEndLogged`. Mutation `spec:no_report`, `code:no_report`, `code:forget_failure`, `code:blocked_as_cancelled`, and `spec:report_every`, `spec:record_early`, `spec:unfenced`. Test `scenario:store-fails-log-lost-end`, `scenario:queue-blocked-lost-end`.

J18 to J22 cover the text around the records.

- **J18. Every send of one model call holds the same conversation. Once its intent is stored, a restart reads the call's texts from it, and a hook that would answer otherwise this time changes nothing. A call sent beside its intent is outside this law.** Inv `SameConversation`. Mutation `spec:rebuild_context`, `code:rebuild_context`, and `spec:steer_before_mark`, `code:steer_before_mark`. Test `scenario:journal-fails-hook-context`.
- **J19. A hook, a hand and the cell act on a nested result only once the store holds it.** Inv `NestedSeenStored`. Mutation `spec:nested_unstored`, `code:nested_unstored`. Test `scenario:journal-fails-cell-two-3`.
- **J20. A steer whose record the store holds reaches one model call of its turn, whatever crashes follow, also when a summary call comes between.** Inv `SteersRead`. Mutation `spec:steer_again`, `code:steer_again`, and `spec:steer_before_summary_lost`, `code:steer_before_summary_lost`. Test `scenario:journal-fails-steer`.
- **J21. The engine never asks for a summary that the store holds.** Inv `SummaryAskedOnce`. Mutation `spec:summary_again`, `code:rerun_summary`. Test `scenario:journal-fails-auto-4`.
- **J22. The first model call reads what the hooks of a new session add, whatever crashes come before it.** Inv `StartHooksRead`. Mutation `spec:start_as_resume`, `code:start_as_resume`. Test `scenario:hook-prompt-crash`.

J8 and J16 assume weak fairness: an action that stays possible eventually happens. The store
acknowledges records, and a running process begins, acts, observes its cell and finishes. A crashed process
restarts. The model bounds the number of crashes, so neither law covers a process that crashes forever.

J1's exception covers the native file, which drops the turns before a checkpoint. J4 covers a takeover
by a second owner only outside a tool call. The owner renews its lease during a call, as the
[inbox chapter](../008-inbox/README.md) specifies.

## Alternatives

**Store results without intents.** Half the records disappear. A restart then cannot separate a command that
never ran from one that ran without a stored result. It must repeat both or trust neither.

**Save the whole session after each step.** Each save costs the size of the history, so a turn of $n$
steps writes $O(n^2)$ bytes. The log appends only what is new, and a checkpoint folds it between turns.

**Replay every cell from its source.** The fallback works this way and needs no snapshot. Its cost grows
with everything the script computed. A snapshot bounds the work to the part after the last wait.

**Frame each record alone.** Version 0 did. A torn append could then return some of its records
without the others. One frame makes an append whole or absent.

### Decisions

jxom decided these rules on 2026-11-18.

**Interrupt safe tools after a crash.** A repeated read is often harmless, but an application supplies its
own tools and the engine cannot verify the label. One rule for every tool also keeps the law short.

**Let a direct result ride with the next write.** An immediate sync per result would double the cost of
a serial tool call. A crash before that write loses the result, and the call reads interrupted. A
nested result is the exception, as [above](#nested-calls).

**Fail a turn whose input changed.** A fresh start without the log could run its tool calls again. A failed
turn leaves the choice to the user.

**Run a batch in parallel.** One step at a time needs a simpler model and makes a batch as slow as the sum
of its calls. The batch model costs an offset per record and J9.

## Verification

[Journal.tla](tla/Journal.tla) models a session, its store and a process that may crash between any two
actions. A crash loses every record that is not stored. A takeover by another owner has the same effect.

Most configs run a turn of four steps: a model call, an external and a safe tool in one batch, and a
closing model call.

| Config | Bounds | Distinct states |
| --- | --- | --- |
| `journal` | 2 crashes, same input | 2,461 |
| `journal-drift` | 1 crash, any input after it | 4,593 |
| `journal-wide` | 2 crashes, any input after each | 64,077 |
| `journal-deep` | 3 crashes, any input after each | 350,016 |
| `journal-cells` | 2 nested calls, 2 crashes | 1,113,683 |
| `journal-cells-lab` | 2 nested calls, 1 crash | 283,767 |
| `journal-cells-late` | 1 nested call of the batch's last step, 2 crashes | 29,117 |
| `journal-batch-final` | Last batch of 3 tools, 2 crashes | 9,000 |
| `journal-turns` | 3 requests of 2 steps, 2 crashes | 66,032 |
| `journal-cancel` | 1 cancel, 2 crashes | 15,779 |
| `journal-cancel-big` | 1 cancel, 3 crashes | 49,955 |
| `journal-cancel-cells` | 1 cancel, 1 nested call, 1 crash | 56,950 |
| `journal-fail` | A failure in each process, 1 cancel, 2 crashes | 45,460 |
| `journal-fail-cells` | A failure in each process, 1 nested call, 2 crashes | 133,103 |
| `journal-yield` | 2 yields, 1 nested call, no crash | 1,743 |
| `journal-eager` | 1 cancel, 1 yield, 2 crashes, eager calls | 26,134 |
| `journal-eager-turns` | 3 turns, 2 crashes, eager calls | 71,164 |

No config violates a law. `journal-eager` leaves out J11 to J13, and it has one turn and no cell.

The verdict table has 80 rows: 16 of these configs, 26 planted faults and 15 witnesses, and 23
rows of the next two models. A witness is a state that TLC must reach, so a config cannot pass because nothing
happens in it. `journal-cells-lab` has no row and serves only the lab.

### Text around the records

[Context.tla](tla/Context.tla) models what `Journal.tla` leaves out: hook contexts, steers, a summary, a
nested result that others act on, and appends that hold several records. Each hook answer, summary and
nested result carries the number of the process that made it. A text that came back from the log thus
differs from one that a later process made again.

| Config | Bounds | Distinct states |
| --- | --- | --- |
| `context` | A summary, 1 steer, 2 crashes | 23,313 |
| `context-plain` | 2 steers, 2 crashes | 89,328 |
| `context-eager` | A summary, 1 steer, 2 crashes, eager calls | 51,573 |
| `context-deep` | A summary, 2 steers, 3 crashes | 718,929 |

Eight planted faults each break the law they name, and four witnesses show the paths that matter. One of
them shows the price of eager calls: such a call can go out twice, with other hook text the second time.

[Ended.tla](tla/Ended.tla) puts the event log beside the journal. A process may die between the
finished record and the end event, and an append it sent may land after its death. `ended` checks J17
over 633 states with three turns and three crashes. Four planted faults each violate it: a process that reports
no lost end, one that reports every end again, one that stores the next record too early, and a log
that takes an append at any row.

### Core and engine

The [lab](../../tests/labs/journal/walk.blood) drives the real core along every edge of ten graphs, plus
1,000 random walks each. It also offers events that the model forbids, such as a log with two records
swapped or without one of its steps, and requires a refusal.

The [bug table](tla/mutations.json) holds 52 planted bugs: 26 in the core and 26 in the engine. The lab
catches each core bug. Host tests catch 41 of the 52. No host reaches the
other eleven, and the table states why for each.

The `journal-fails-*` [scenarios](../../tests/scenarios/scenarios.json) refuse one chosen append, reopen
the session and compare every later request. Every binding must produce the same transcript.

The [crash sweep](../../tests/scenarios/sweep.zig) needs no golden. It runs a shared scenario once, then
again for each append to its store, with the process dead at that append. The append is lost in one run
and landed in the next. A new session opens on the same store, and the client sends its requests again.

Each run must end every request as the first run did, run no command or tool more often, and send the
same model calls. The module comment names what a crash may change. Main runs a quarter of the crashes on
each push.

### Proof

The model stops at four steps and three crashes. [Journal.lean](lean/Journal.lean) proves J3, J4, J5, J7,
J9, J12 and J14 for every number of steps, every batch size and any sequence of crashes. A crash there
keeps any records past the acknowledged ones, as a torn group of appends does.

`restart_reads` proves one more property: a restart can read every log that the core wrote, wherever a
crash cuts it. The proof holds a second copy of the reader and shows that each new record keeps the
log readable.

The proof speaks about a Lean copy of `step` and `fold`. The
[differential lab](../../tests/labs/journal/model.blood) gives 49,148 cases to the copy and to the
core: event sequences with crashes, and whole and damaged logs. The plans and states must be equal. All
26 bugs of the core fail it, and 19 planted faults in the proof each break it.

Of J10 the proof covers the core's part: a restart ends each nested call a crash cut off before any step
begins. It covers no refusal of changed input, no yield law and no progress. Those stay with the model.

### Sandbox

The [sandbox simulation](../../bindings/zig/sim/sandbox.zig) kills two brains in a row inside one script. Its 64
seeds cover the 16 pairs of cuts around two nested calls and the 4 choices of usable snapshots.

### What the model leaves out

- **Files.** The [journal file chapter](../016-checkpoints/README.md) checks frames, syncs, checkpoints and salvage.
- **Verdicts.** A restart reads whether a call may run from the records around it: a call that began has an
  intent, and one without was denied when a later step has one. Neither model covers this rule, which the
  `hook-restart-*` scenarios test. No record holds a denial's reason, so after a crash the model can read
  a general text.
- **What the model read.** The journal holds no digest of a file that the model read. After a restart a
  Write over a file fails until the model reads that file again, as scenario `write-after-restart` shows.
- **Time.** A modeled act is instant, so a crash inside a command appears as a crash right after it.
- **A cell that runs on.** `Journal.tla` lets the cell go on before its nested result is stored, and
  `Context.tla` ends a cut cell. The sandbox simulation and the cell scenarios run both together.
- **Groups in the lab.** The lab stores one record at a time and hosts store groups, which hides three of
  the eleven unreachable bugs.

```sh
# Model-check the chapter, walk its lab and plant its bugs.
zig build spec lab trace mutate -Dpackets=journal -Dtla2tools="$TLA2TOOLS_JAR"

# Add the deep configs.
zig build spec lab -Dpackets=journal -Dfull -Dtla2tools="$TLA2TOOLS_JAR"

# Run each planted bug against the scenario or simulation its law names.
zig build mutants -Dpackets=journal

# Check the Lean proof, compare its model with the core and plant bugs in both.
zig build proofs -Dpackets=journal -Dlean="$LEAN"

# Crash one scenario at each end of every append, or all of them at every 50th.
zig build sweep -Dscenario=codex-cells -Dsweep=0/1
zig build sweep -Dsweep=0/50

# Simulate the twice-crashed cell.
zig build sim -Dsim=sandbox
```

## References

- [Core](../../src/core/journal/journal.blood): `Record`, `State`, `Event`, `Plan`, `fold`, `step`
- [Native file](../../bindings/zig/host/journal.zig): `Journal.open`, `Journal.append`, `Store`
- [Engine](../../src/engine): `restore_turns`, `recover_cells`, `close_journal`
- [Turns](../001-turn/README.md), [tool calls](../002-tools/README.md), [prompt queue](../004-queue/README.md), [compaction](../005-compaction/README.md), [cells](../007-cells/README.md) and [session inbox](../008-inbox/README.md)
- [Model verdicts](tla/check.tsv), planted bugs [in the core](tla/mutations.json) and [in the proof](lean/mutations.json)

jxom approved J1 to J9 on 2026-11-18, J10 and the nested calls on 2026-11-22, and J11 to J13 on 2026-12-06.
J14 to J16 and the takeover in J4 followed on 2026-12-07, the thaw on 2026-12-10 and the replay on
2026-12-16. He approved J17 to J22 on 2026-12-25.

A change to a law reopens its model, its code and its planted bugs.

### Prior art

- [SQLite's WAL format](https://sqlite.org/walformat.html) ends recovery at the first frame with an invalid checksum. The journal adds a look past that frame, so damage in the middle is an error.
- [PostgreSQL's WAL configuration](https://www.postgresql.org/docs/current/wal-configuration.html) describes group commit, where one flush serves several transactions. Parallel intents and ready answers share a sync for the same reason.
- [Pillai et al., All File Systems Are Not Created Equal](https://www.usenix.org/conference/osdi14/technical-sessions/presentation/pillai) shows that applications depend on write orders that file systems do not promise. The store simulation therefore drops pages one by one.
- [RFC 9110, section 9.2.2](https://www.rfc-editor.org/rfc/rfc9110.html) advises against automatic retries of non-idempotent methods unless the client can detect that the first attempt had no effect. An interrupted tool call follows that rule.
- [Temporal's workflow definition](https://docs.temporal.io/workflow-definition) requires deterministic code so that history can replay it. The fallback replay of a cell stores the seed and the time for that reason.

### Research

[Recovery of tool calls after a crash](research/README.md)

[Specs](../README.md)
