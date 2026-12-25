# journal

A session's journal: the append-only record a turn writes as it runs, and resumes from after a crash. `src/core/journal.zig` is the pure `step` and the `fold` of stored records at a restart, and `Journal.tla` is its model.

`src/engine.zig` runs a step for every model call and tool call when its settings turn the journal on. It emits each record as a `store` op and resumes from stored records with the `resume` command. A host keeps the records, in a file per session in `src/host/journal.zig`.

Status: approved by jxom on {{date:2026-11-18}}, J9 with the batch model. J3, J4, J9, and J10 for Code Mode cells approved by jxom on {{date:2026-11-22}}. J11 to J13 approved by jxom on {{date:2026-12-06}}. J10 with the thawed cell approved by jxom on {{date:2026-12-10}}. J10 with the replay from stored answers approved by jxom on {{date:2026-12-16}}. A machine checks each law, and a change to a law reopens its spec, code, and mutations.

## The behavior this core follows

- **One append-only log.** A session's records include a queued request and the intent and result of a model call or a tool call. They also include the interrupted outcome of a call a crash cut off, and a turn's finished record.
- **The fold.** `fold` rebuilds state from the records. It refuses a log that breaks its rules, such as records out of order or a record after a turn finished.
- **Steps begin, then complete.** A step begins with an intent record written before the step acts. When a stored step has a different kind or input, the core refuses the turn. A completed step returns its stored result to replay, and a step with only an intent counts as interrupted.
- **What an interrupted step does.** The engine sends a model call with no reply again, and a tool call with no result ends with `The host crashed while this tool call ran, so its outcome is unknown. Check what it did before you run it again.`
- **Every tool call stores an intent.** An external or safe tool call runs only after the store holds its intent. So after a crash every open tool call is an unknown one.
- **Direct results ride with the next write.** The engine can append a direct result with the next step's intent. A nested action waits for its own result to reach the store before the cell continues.
- **Resume.** At open, an interrupted turn resumes before any queued request, and only turns that are not finished come back.
- **Nested calls of a cell.** The brain runs Code Mode, even with a remote workspace. Each nested action stores an intent before dispatch. The brain commits the result before it acks the hand or resumes the cell. Legacy whole-cell hand calls retain only their outer step.
- **After a crash.** Each nested call the cell left without an outcome ends interrupted. A cell whose nested intent the store holds thaws from the snapshot in its latest one and runs on. It never repeats a nested call: the log answers a call whose intent it holds, with the stored result or as failed with the crash text. The `exec` or `wait` call that observed the cell ends interrupted, with a text that names every nested call it made and the cell id it runs on as.

## What Claude Code does

- **Claude Code.** No vendored Claude Code bytes show how it stores or resumes a session, so this packet makes no claim about it.

## The model

A turn is a fixed list of steps (`TurnKinds`: a model call, an external tool, a safe tool, and the closing model call). Steps run in batches.

A batch is a maximal run of steps that may share one (`TurnShare`), as `specs/002-tools` groups calls. A step that may not share is a batch alone, as every model call is. In `TurnShare` the two tools share one batch.

A batch's steps begin in call order, each with its own phase. The step after a batch begins only when every step of the batch has an outcome.

The core makes records in order. An intent comes before every step acts, and a result follows each step, in any order within a batch. An interrupted outcome follows each tool call a crash cut off, and a finished record ends the turn.

The store acknowledges records one at a time in that order. A step acts once the store holds its own intent and every record made before it.

With `Eager` a model call goes out beside its intent, before the store holds any record made before it. `journal-eager.cfg` checks every law with it, a cancel, a yield, and two crashes. A crash may then send that call twice, which no law forbids, and `WitnessEager` shows the config reaches it. The engine sets it with `eager_calls`, for a store across a network, and leaves it off while the host asks for a yield (J11).

The process may crash and lose every record not yet stored. A restart begins the turn again from its first step and replays from the stored records. With `Drift` a restart may present a step with other input.

`journal.cfg` allows two crashes with the same input, and `journal-drift.cfg` one crash with any input. The lab also walks `journal-wide.cfg`, with two crashes and any input after each.

With `Nested` above 0 the external tool, `CellStep`, starts a Code Mode cell when it acts. It observes the cell until an `Observe` step makes its result, as the cell's end or yield does.

The cell makes up to `Nested` nested calls in order, each an intent and then a result or an interrupted outcome. They belong to no batch: a nested call may begin, act, or end while later steps run.

The turn's end cancels a nested call that still runs. A restart appends the interrupted record of every nested call a crash cut off before any step begins. A cell makes nested calls only when its step acted in this process, or when the restart thawed it (`resumed`): the store holds one of its nested intents, and the restart began `CellStep` again. A thawed cell begins only the nested calls whose intent no log holds, and `renest` records one that did.

`journal-cells.cfg` checks two nested calls with two crashes. The lab walks `journal-cells-lab.cfg`, the same with one crash (283,767 states, 523,273 edges).

## Laws

- **J1. The store only grows: a record once stored is never changed or removed. A checkpoint is the one exception: it holds the state of every finished turn before it, and the host may then drop those turns.** Property `AppendOnly`. Mutation `spec:truncate_on_resume`, `code:truncate_on_resume`. Test `scenario:store-fails-resume`.
- **J2. The store holds records in the order the core made them.** Inv `InOrder`. Mutation `spec:land_out_of_order`, `code:accept_out_of_order`. Test `zig:src/core/journal.zig#a log out of order is refused`.
- **J3. A tool call, external or safe, top-level or nested in a cell, runs only after the store holds its intent.** Inv `IntentBeforeEffect`. Mutation `spec:safe_without_intent`, `code:safe_without_intent`, and `spec:act_before_intent`, `code:act_before_intent`, and `spec:eager_tool`, `code:eager_tool`, and `spec:nested_without_intent`, `code:nested_without_intent`. Test `scenario:tool-ask-none`.
- **J4. A tool call, external or safe, top-level or nested, runs at most once across every crash and takeover, and one a crash cut off ends interrupted.** Inv `ToolAtMostOnce`. Mutation `spec:rerun_external`, `code:rerun_external`, and `spec:nested_no_interrupt`, `code:nested_no_interrupt`, and `spec:takeover_running` with the SDK fence's mutations in `specs/008-inbox/dst/inbox_log_owner.mutations.json`. Test `scenario:store-fails-log-resume`.
- **J5. The core replays a step whose outcome the store holds, never runs it again, so a stored reply reaches the turn without another model call.** Inv `StoredOutcomeReplayed`. Mutation `spec:rerun_completed`, `code:rerun_completed`. Test `scenario:journal-fails-parallel`.
- **J6. The core replays a record only for the input it records, and other input refuses the turn. A model call with no reply is the exception: the engine sends it again with the new input.** Inv `ChangedStepRefused`. Mutation `spec:replay_changed_input`, `code:replay_changed_input`. Test `lab:journal`.
- **J7. A turn has one finished record, the last one.** Inv `FinishedIsLast`. Mutation `spec:finish_twice`, `code:finish_twice`. Test `lab:journal`.
- **J8. Every turn ends, finished or refused, whatever crashes it meets.** Property `TurnEnds` under weak fairness of the store, the running process, and restarts. Mutation `spec:resume_stuck`, `code:resume_stuck`. Test `scenario:store-fails-log-resume`.
- **J9. A batch's steps begin in call order, and a step after a batch begins only when every step of the batch has an outcome. A cell's nested calls belong to no batch, and hold back no step, only the finished record.** Inv `BatchInOrder`. Mutation `spec:interrupt_once`, `code:interrupt_once`, and `spec:next_batch_early`, `code:next_batch_early`. Test `scenario:journal-fails-parallel`.
- **J10. A cell a crash cut off thaws from the snapshot its latest stored nested intent carries, or replays its stored start with its stored answers when that snapshot is missing or does not thaw, and never repeats a nested call: its calls without an outcome end interrupted before any step of the restarted turn, and the log answers each call whose intent it holds. So the call that observed the cell names every nested call's outcome.** Inv `CellNotRerun`. Mutation `spec:rerun_cell`, `code:rerun_cell`, and `spec:nested_late`, `code:nested_late`, and `code:thaw_reruns_stored`, `code:thaw_cut_call_returns`, `code:no_thaw`, `code:no_replay`, and `code:thaw_taken_cell`. Test `scenario:journal-fails-cell-resume-4`.


Five witnesses show the design config is not vacuous. A tool call a crash cut off ends interrupted (`WitnessInterrupted`), and a safe one does too (`WitnessSafeInterrupted`). A turn finishes after a crash (`WitnessFinishAfterCrash`).

The core makes the result of a batch's later step first (`WitnessResultsAnyOrder`). Both steps of a batch a crash cut off receive their own interrupted record (`WitnessBatchInterrupted`).

Four more show the same for `journal-cells.cfg`. A nested call a crash cut off ends interrupted (`WitnessNestedInterrupted`). A nested call runs after its cell's step has its result (`WitnessNestedAfterYield`). The cell's step ends interrupted after a crash cut off one of its nested calls (`WitnessCellInterrupted`). A thawed cell begins a nested call whose intent no log held (`WitnessCellThawed`).

`journal-mutation-nested-no-interrupt.cfg` leaves out `CellNotRerun`, since it catches the same defect on a shorter trace. So the config shows that J4 alone catches a nested call left open at the turn's end.

## Several turns

Status: J14 to J16 approved by jxom on {{date:2026-12-07}}.

With `Turns` above 1 the host may send up to `Turns - 1` more requests while a turn runs. Each writes a queued record at once, and runs as a turn of its own after the turns before it, in the same log. A turn reports its end once its finished record is stored, and only then does the next turn begin.

A restart splits the stored log at its finished records. Each turn with a finished record ends from the log, the first turn without one resumes, and then every queued request the log holds runs. `journal-turns.cfg` checks `ShortKinds`, a model call and an external tool, with three requests and two crashes (66,032 states).

`journal-batch-final.cfg` checks `FinalKinds`, whose last batch holds the external tool and two safe tools, so no model call follows the batch (9,000 states). There the finished record alone must wait for every outcome, which J9 does not state.

- **J14. A turn writes its finished record only once every step with an intent has its outcome.** Inv `OutcomeBeforeFinish`. Mutation `spec:outcome_before_finish`, `code:finish_open`. Test `lab:journal`.
- **J15. Each turn reports its end once: the next turn begins only after the finished record of the turn before is stored.** Inv `TurnsInOrder`. Mutation `spec:next_turn_early`, `code:next_turn_early`. Test `scenario:two-turns`.
- **J16. A request whose queued record the store holds runs as a turn, whatever crashes follow.** Property `QueuedRuns`. Mutation `spec:forget_queued`, `code:forget_queued`, and `code:replay_blocked`. Test `scenario:queue-restart`.

`journal-mutation-outcome-before-finish.cfg` plants `interrupt_once` on `FinalKinds`. Every earlier law passes it, and `OutcomeBeforeFinish` rejects it. A witness shows `journal-turns.cfg` is not vacuous: every request runs as a turn after a crash (`WitnessTurnsAfterCrash`).

`code:next_turn_early` and `code:forget_queued` live in `src/engine.zig`, which ends a run and rebuilds the queue, so the lab cannot reach them and only their scenarios check them. The lab walks only one-turn configs. No host reaches `code:finish_open`: the engine closes a turn only once every call has an outcome.

## Cancel and yield

Status: approved by jxom on {{date:2026-12-06}}.

With `Cancels` the host may cancel the turn once, after this process began every step the log holds a record of, as the engine does within its resume command. The cancel writes a cancelling record at once, ahead of everything else it stores, and the process then begins and acts on no step. Once that record is stored, each step that acts gets an outcome without acting: no reply for a model call, the interrupted text for a tool call. A restart that finds the record replays stored outcomes, ends a tool call a crash cut off interrupted, gives a model call with no reply the outcome of no reply, and begins no other step, so the turn ends cancelled.

With `MaxYields` the host may stop the process at a safe point: a model call may act, a model call of this process replied, every record is stored, and no other step, cell, or nested call is open. Nothing is lost, and a restart continues the turn. `journal-cancel.cfg` checks a cancel with two crashes (8,115 states), `journal-cancel-cells.cfg` a cancel with a cell and one crash (37,368 states), and `journal-yield.cfg` two yields with a cell (1,743 states). The lab walks all three.

- **J11. A yield cuts nothing: without a crash, every step runs at most once and no call ends interrupted, whatever yields come between.** Inv `YieldCutsNothing`. Mutation `spec:yield_unsafe`, `code:yield_unsafe`. Test `scenario:yield-cell`.
- **J12. No step acts after the turn's cancel, in this process or after a restart, and a restart that finds the cancelling record ends the turn.** Inv `CancelHolds`. Mutation `spec:resume_after_cancel`, `code:resume_after_cancel`. Test `scenario:cancel-store-fails`.
- **J13. A process yields only after a model call of its own replied, so each yield moves the turn on.** Inv `YieldMovesOn`. Mutation `spec:yield_first`, `code:yield_first`. Test `scenario:yield-resume`.

`Takeover` lets another process take the session over while this one still runs, as when its lease ended (`specs/008-inbox`, X1). This one stops before its next operation, and the store's compare-and-set refuses its records not yet stored, so for the turn a takeover is a crash. The step holds only while no tool call runs, since a live owner renews its lease during a call and checks it after each append. J4 now also states that no call runs in a process after another took the session over, where the new owner may run it again, and planted `takeover_running` (a takeover during a call) violates it in 67 states. The design config checks it with 2,461 states. The fence lives in the SDK hosts, not in `src/core/journal.zig`, so its code mutations are `hold_trusts_itself` and `down_store_holds` in `specs/008-inbox/dst/inbox_log_owner.mutations.json`, which `zig build sim -Dsim=inbox_log` catches. J4 with the takeover is approved by jxom on {{date:2026-12-07}}.

Two witnesses show the new configs are not vacuous: a turn finishes after a crash with its cancelling record stored (`WitnessCancelAfterCrash`, `journal-cancel.cfg`), and a turn finishes after a yield (`WitnessFinishAfterYield`, `journal-yield.cfg`).

- **Why a cancel stores a record and a yield does not.** A cancel decides the turn's end, and a crash before its outcomes are stored would lose that decision, so the restart would send the cut model call again. A yield decides nothing: every record is stored at the safe point, and the restart continues as after a crash at that point.
- **A yield stops before a model call, never a tool call.** A tool call's result rides with the next write, so the save before a model call is the one point where every record is stored and nothing runs.

## What the engine and the host do with it

- **Acknowledgments.** The SDK and inbox wait for the command's append before reporting success. A running cancellation needs its stop record, not the last event. `sim:inbox` starts a fresh owner after faults stop and checks each sender's answer against completed requests.
- **Recovery.** A withdrawal or steer in the journal settles its request even if the host lost the event. The SDK consumes these results on open without appending them again. Stored model intents carry their own history, so only a new call consumes pending steers.
- **The host stores bytes.** The core makes records and decides on what it reads back. The host appends and acknowledges, through a new operation that crosses the ABI.
- **The tools core's promise.** `specs/002-tools/README.md` states that the journal writes an intent before every tool call. J3 and J4 are that promise.
- **The queue lives here too.** A request that waits stores a queued record at send. An edit or a move stores every queued request's record again, in queue order, the edited one with its new text, and so does a checkpoint written while a move left the queue out of send order. A restart rebuilds the queue (`specs/004-queue`) behind the resumed turn in the order of each request's last record, which is send order unless the host moved one (J16). A journal written before moves existed stored only the edited request again, so after a restart such an edited request runs after the others. The `result` of a steered or dequeued request goes out once its own record is stored, as a turn's end does, so a restart never queues a request that already ended. A request that waited and ends before its turn stores a record, cancelled or blocked by UserPromptSubmit, stores a dequeued record first, since a turn with no intent names no request (`scenario:queue-blocked-restart`).
- **Checkpoints.** Between turns, once the records since the last checkpoint outweigh the session's state, the engine stores a checkpoint record: the history, the request table, and the compaction state. A resume reads from the last checkpoint on, and `src/host/journal.zig` rewrites the file from it through a synced rename (J1). The checkpoint has no TLA+ model: `scenario:checkpoint-resume`, `scenario:checkpoint-queue`, and the store sim's rotation faults check it.
- **Format.** A journal file starts with the 8 bytes `zeptosJ` and a version byte, 1. A file without them is version 0 and is rewritten as version 1 at open. A checkpoint carries its own format version, and a later one refuses with `unsupported`.
- **Torn tails.** The host treats a bad frame with no valid frame after it as the tail a crash cut, and drops it. A bad frame with a valid frame after it is corruption, and `zeptos exec --resume ID --salvage` keeps the prefix before it, with a copy of the whole file beside it.
- **Limits.** A batch wider than the host's `tool_calls` limit refuses with `limit_exceeded`, not `corrupt`, so a host can resume it with a higher limit. So does a resume of more than 256 MiB after the last checkpoint.

## Design choices

- **A record names its batch.** Its spare two bytes hold the step's place in its batch, so `fold` can check J9 on a stored log. A step stored in another batch refuses the turn, as changed input does, so a resume must batch calls as the run before it did.

- **One rule for every tool call.** Every tool call begins a step, as jxom decided: a safe call stores an intent, and one a crash cut off reads interrupted. An idempotent or `none` call is not run again after a crash.
- **The first draft wrote two finished records.** TLC found it: a crash between storing the finished record and reporting the end made the restart replay every step and finish again. A restart that reads a stored finished record now ends the turn from the log, since only unfinished turns resume.

## Nested calls in the engine

- **Repeated crashes.** `sim:sandbox` cuts two successive brains on either side of the intent or receipt for two actions in one Zembed cell. The hand keeps the file. A fresh brain must recover the answers from the journal and report an unknown outcome for each missing receipt (J10).
- **A nest slot per nested call.** The engine holds 32 nest slots. A nested call past them waits for one to free, so a cell that runs more at once runs them in turns, never refused. A held call that its cell stops never began and stores nothing.
- **Records.** A nested record names the step that started its cell and holds the call's ordinal among the turn's nested calls as its `input`. Its intent's payload is the cell's id, the tool operation, and for the first call after each of the cell's waits a third field, the cell's snapshot as base64. Its result's payload is the outcome byte and the text, as a tool step's.
- **Snapshots.** The optional `ZC01` envelope holds a little-endian output count and a Zembed checkpoint. The turn reserves 32 MiB for checkpoints, unread output, starts and answers. It omits a checkpoint before it drops required replay data. If the rest cannot fit, the action never runs.
- **Identity.** A durable start records a UUID, seed, time, source and context. Zembed derives an operation id per action. Recovery checks the original step, cell and call, including the name and input before a hook rewrite. A provider can reuse a call id across steps.
- **Cell values.** Record 7 stores a settled cell's writes as length-prefixed hand, key and JSON value triples. Checkpoint version 4 carries the same triples after the history. The host scenarios check this state outside the model, as for session checkpoints.
- **Pump.** A model call sent again after a restart waits for no intent of its own, so it and a thawed cell's nested call can wait for the same record. After each acknowledgement the engine asks `pump` for the next step or nested call free to act, until none is.
- **The thaw.** The restart thaws each cell at the first step past the stored ones, so a stored result that took the cell's end (any text but the running status or a second observer's refusal) keeps it from thawing. The thaw's report lists every call the cell waits on. The log answers a call whose intent it holds at the next poll, and the cell makes a call without one again, under the same id, as a new nested call (J3).
- **What the model reads.** The text of an `exec` or `wait` call a crash cut off is `crash_text`. For a thawed cell it adds `Its cell resumed from its last snapshot and runs on as exec cell N: read it with wait.` Each nested call of its cell follows, with up to 2,000 bytes of its stored result or as interrupted. A `wait` on a cell the crash took with no snapshot reads `exec cell N was lost when the host restarted, and it does not run again`.
- **Own texts and cell ids.** Both texts are zeptos's own, since Codex CLI has no journal. The next cell id follows every id the resumed turn's records name.
- **Unit tests.** jxom banned unit tests on {{date:2026-11-22}}. TLC, the lab, and the integration checks each mutation names check the laws. J2 is the exception, and its unit test stays (2026-11-23).

## Decisions (jxom, {{date:2026-11-18}})

- **Safe tools after a crash.** Report them interrupted (J4). Running idempotent calls again can come later as an opt-in. J3 and J4 name safe calls beside external ones for this reason, and `ToolAtMostOnce` replaces `ExternalAtMostOnce`.
- **When the store must hold a result.** Direct results share the next write to avoid a sync per tool call. A nested result can trigger another action without a model call, so it needs a barrier before the cell reads it.
- **Changed input.** A turn J6 refuses fails. Starting over without the journal could run again tool calls that already ran.
- **Parallel tool calls.** A durable reply's tool batch runs in parallel, one step per call. jxom approved a batch model (2026-11-18). The model, the core, and the engine now follow it, and J9 states its law.
- **The batch model.** It has per-step phases, a per-step intent barrier, results in any order within a batch, and one interrupted record per open step. It adds a new law: a batch's steps begin in call order, and the next step waits for every one of them.
