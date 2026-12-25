------------------------------- MODULE Journal -------------------------------
(***************************************************************************)
(* A session's journal (the `journal` core, written before its code): the *)
(* append-only record one turn writes as it runs and resumes from after a *)
(* crash. Each step of a turn is journaled in one append-only log. The    *)
(* module decides what to write and what to do with what it reads back,   *)
(* and the host stores the bytes. Each reaction is folded into the world  *)
(* action that triggers it.                                               *)
(*                                                                         *)
(* A turn is a fixed list of steps, Kinds. A model step journals an       *)
(* intent before it sends and its reply after. A tool, external or safe   *)
(* (effect class idempotent or none), journals an intent before it runs   *)
(* and its result after, so a safe tool a crash cut off reads             *)
(* interrupted.                                                           *)
(*                                                                         *)
(* Steps run in batches. A batch is a maximal run of steps that may share *)
(* one, as specs/002-tools groups calls, and a step that may not share is a    *)
(* batch alone, as every model call is. Share says which steps may share. *)
(* The steps of a batch begin in call order and act together, and each    *)
(* has its own phase. A step acts once its own intent and every record    *)
(* made before it are stored, results come in any order, and the step     *)
(* after a batch begins only when every step of the batch has an outcome. *)
(* Records reach the store in the order the module makes them. A result   *)
(* needs no wait: it rides with the next record.                          *)
(*                                                                         *)
(* With Eager a model call goes out beside its intent, before any record  *)
(* it follows is stored. A crash may then send it twice. A tool call      *)
(* waits as before.                                                       *)
(*                                                                         *)
(* The world: the store acknowledges records one at a time, the process   *)
(* crashes at most MaxCrashes times and loses every record not yet        *)
(* stored, and a restart resumes the turn from the stored records, where  *)
(* each step of a batch a crash cut off gets its own interrupted record.  *)
(* With Drift a restart may present a step with other input, as when the  *)
(* conversation or the tool call differs. Bug selects one planted defect, *)
(* and check.tsv names the law that must catch it.                        *)
(*                                                                         *)
(* With Nested > 0, step CellStep starts a Code Mode cell when it acts,   *)
(* and the cell may make up to Nested nested calls. Each nested call      *)
(* journals an intent before it runs and its result after, as a tool     *)
(* call does, but belongs to no batch: it may begin while later steps     *)
(* run, since a yielded cell runs on. The turn's end cancels a nested     *)
(* call still running, which then ends interrupted. After a crash a     *)
(* restart first gives every nested call a crash cut off its interrupted  *)
(* record, before any step begins. Every nested intent carries the cell's *)
(* snapshot or its replay, so when the log holds one the cell resumes and *)
(* runs on once the restart begins CellStep again, and it begins only    *)
(* the nested calls whose intent no log holds.                            *)
(*                                                                         *)
(* With Cancels the host may cancel the turn once: a cancelling record     *)
(* goes out at once, no step acts after it, each step that acts gets an   *)
(* outcome once the record is stored, and the turn finishes. A process    *)
(* cancelled while it still replays first takes what is stored. A restart *)
(* that reads the record replays what is stored, ends each tool call a    *)
(* crash cut off interrupted, gives a model call with no reply the       *)
(* outcome of no reply, and begins no other step. With MaxYields > 0 the  *)
(* host may stop the process at a safe point, before a model call after   *)
(* one that replied in this process acts, with every record stored and    *)
(* nothing else open. A restart then continues the turn.                  *)
(*                                                                         *)
(* With Fails a process may give up the turn, as when the provider        *)
(* refuses a call or the host lowered a limit. Each step the log holds    *)
(* then gets its outcome and the turn finishes. While the log holds a     *)
(* later model call the process stops instead, as it has no history for   *)
(* that call.                                                             *)
(*                                                                         *)
(* With Turns > 1 the host may send up to Turns - 1 more requests while a *)
(* turn runs. Each writes a queued record, and each runs as a turn of its *)
(* own after the turns before it, in one log. A turn reports its end once *)
(* its finished record is stored, and the next turn begins after that. A  *)
(* restart splits the stored log at its finished records, resumes the     *)
(* first turn without one, and then runs every queued request it holds.   *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Kinds, Share, MaxCrashes, Drift, Bug, Nested, Cancels, MaxYields, Turns, Eager, Fails

\* The turn the configs check, as `Kinds <- TurnKinds` and `Share <- TurnShare`, since a
\* config cannot write a sequence: a model call, an external tool and a safe tool that share
\* one batch, and the closing model call.
TurnKinds == <<"model", "external", "safe", "model">>
TurnShare == <<FALSE, TRUE, TRUE, FALSE>>
\* A turn whose last batch holds two safe tools after the external one, so no model call
\* follows the batch: the finished record alone must wait for every outcome.
FinalKinds == <<"model", "external", "safe", "safe">>
FinalShare == <<FALSE, TRUE, TRUE, TRUE>>
\* A short turn for the configs with several turns: a model call, then an external tool.
ShortKinds == <<"model", "external">>
ShortShare == <<FALSE, FALSE>>

Bugs == {"none", "truncate_on_resume", "land_out_of_order", "act_before_intent",
         "rerun_external", "rerun_completed", "replay_changed_input", "finish_twice",
         "resume_stuck", "safe_without_intent", "next_batch_early", "interrupt_once",
         "nested_without_intent", "nested_no_interrupt", "rerun_cell", "nested_late",
         "yield_unsafe", "yield_first", "resume_after_cancel", "takeover_running",
         "next_turn_early", "forget_queued", "eager_tool", "finish_unreplayed",
         "fail_unreplayed", "skip_outcomes"}

ASSUME /\ Kinds \in Seq({"model", "external", "safe"}) /\ Len(Kinds) \in 1..4
       /\ Share \in Seq(BOOLEAN) /\ Len(Share) = Len(Kinds)
       /\ \A k \in 1..Len(Kinds) : Kinds[k] = "model" => ~Share[k]
       /\ MaxCrashes \in 0..3 /\ Drift \in BOOLEAN /\ Bug \in Bugs /\ Nested \in 0..2
       /\ Cancels \in BOOLEAN /\ MaxYields \in 0..2 /\ Turns \in 1..3 /\ Eager \in BOOLEAN
       /\ Fails \in BOOLEAN
       \* Several turns are checked without cells, cancels, yields, or failures, which are per
       \* turn.
       /\ Turns > 1 => Nested = 0 /\ ~Cancels /\ MaxYields = 0 /\ ~Fails

S       == Len(Kinds)
Steps   == 1..S
Inputs  == 1..2
Types   == {"intent", "result", "interrupted", "finished", "cancelling", "queued"}
\* `nest` is 0 for a step's record, and n for the record of the cell's nth nested call, whose
\* `step` is CellStep.
Records == [step : 1..(S + 1), type : Types, input : Inputs, nest : 0..Nested]
Nests   == 1..Nested
\* The step that starts the cell: the external tool, which shares its batch with the safe one.
CellStep == 2
\* A config whose cell starts in the safe tool, the last step of its batch, as
\* `CellStep <- LateCell`: its nested calls may write their records before the step before it has
\* its outcome.
LateCell == 3
Phases  == {"running", "finished", "refused"}
Stages  == {"steps", "close"}
\* A step's phase in this process: not begun, begun and acting once its records are stored, the
\* cell step observing the cell it started, or with its outcome made.
StepPhases == {"wait", "act", "watch", "done"}

Range(s) == {s[x] : x \in DOMAIN s}
IsPrefix(a, b) == Len(a) <= Len(b) /\ SubSeq(b, 1, Len(a)) = a

\* How many finished records a log holds, and the index of its jth one, or 0 for j = 0.
NFinished(log) == Len(SelectSeq(log, LAMBDA r : r.type = "finished"))
FinAt(log, j) == IF j = 0 THEN 0
                 ELSE CHOOSE i \in DOMAIN log : log[i].type = "finished"
                                                /\ NFinished(SubSeq(log, 1, i)) = j
\* The records of turn t: those after turn t - 1's finished record, through turn t's own.
TurnLog(log, t) == SubSeq(log, FinAt(log, t - 1) + 1,
                           IF NFinished(log) >= t THEN FinAt(log, t) ELSE Len(log))
\* The requests a log holds: the first, and one per queued record.
Requests(log) == 1 + Len(SelectSeq(log, LAMBDA r : r.type = "queued"))
\* The records of the turns alone, without queued records.
Main(log) == SelectSeq(log, LAMBDA r : r.type # "queued")

\* Step k shares the batch of step k - 1: both may share.
Joins(k) == k > 1 /\ Share[k] /\ Share[k - 1]
\* The first step of step k's batch.
First(k) == CHOOSE j \in 1..k : (\A i \in (j + 1)..k : Joins(i)) /\ ~Joins(j)

VARIABLES
    alive,    \* the process runs
    phase,    \* the turn's phase
    next,     \* the step the turn begins next, S + 1 once every step has begun
    sp,       \* [Steps -> StepPhases] each step's phase in this process
    bar,      \* [Steps -> Nat] how many records must be stored before an acting step acts
    stage,    \* "close" once the finished record is made
    made,     \* the records this process made, the stored ones first
    stored,   \* the store's records
    input,    \* [Steps -> Inputs] the input the world gives each step now
    runs,     \* [Steps -> Nat] how often each step acted (history)
    rerun,    \* [Steps -> BOOLEAN] a step acted with its outcome already stored (history)
    changed,  \* a step was replayed or resumed from a record for other input (history)
    crashes,
    ns,       \* [Nests -> StepPhases] each nested call's phase in this process
    nbar,     \* [Nests -> Nat] how many records must be stored before a nested call runs
    nruns,    \* [Nests -> Nat] how often each nested call ran (history)
    cell,     \* the cell step acted in this process, so its cell runs here
    resumed,  \* this process thawed the cell from the snapshot of a stored nested intent
    renest,   \* a nested call began while the log held its intent (history)
    replied,  \* a model step acted in this process
    stop,     \* why this process begins no new steps: "no", "cancel", or "fail"
    yields,
    early,    \* a process yielded before a model step of its own replied (history)
    cut,      \* a restart gave a call the interrupted outcome (history)
    late,     \* a step acted after the turn's cancel (history)
    stray,    \* a call ran in a process after another took the session over (history)
    turn,     \* the turn this process runs, from 1
    reports   \* [1..Turns -> Nat] how often each turn reported its end (history)

vars == <<alive, phase, next, sp, bar, stage, made, stored, input, runs, rerun, changed, crashes,
          ns, nbar, nruns, cell, resumed, renest, replied, stop, yields, early, cut, late, stray,
          turn, reports>>
nvars == <<ns, nbar, nruns, cell, resumed, renest, replied, stop, yields, early, cut, late, stray,
           turn, reports>>

\* The records of the turn this process runs. A single turn is the whole log.
TL(log) == IF Turns = 1 THEN log ELSE TurnLog(log, turn)

\* What the log holds for step k: its outcome (a result or the interrupted outcome), or
\* else its intent, or nothing.
Outcome(log, k) == {r \in Range(TL(log)) : r.nest = 0 /\ r.step = k
                                           /\ r.type \in {"result", "interrupted"}}
Intent(log, k)  == {r \in Range(TL(log)) : r.nest = 0 /\ r.step = k /\ r.type = "intent"}
\* The same for nested call n.
NOutcome(log, n) == {r \in Range(TL(log)) : r.nest = n /\ r.type \in {"result", "interrupted"}}
NIntent(log, n)  == {r \in Range(TL(log)) : r.nest = n /\ r.type = "intent"}
\* A nested call a crash cut off: its intent and no outcome.
Open(log, n) == NIntent(log, n) # {} /\ NOutcome(log, n) = {}
\* The log holds the turn's cancelling record.
Cancelling(log) == \E i \in DOMAIN log : log[i].type = "cancelling"


Init == /\ alive = TRUE /\ phase = "running" /\ next = 1
        /\ sp = [k \in Steps |-> "wait"] /\ bar = [k \in Steps |-> 0] /\ stage = "steps"
        /\ made = <<>> /\ stored = <<>> /\ input = [k \in Steps |-> 1]
        /\ runs = [k \in Steps |-> 0] /\ rerun = [k \in Steps |-> FALSE] /\ changed = FALSE
        /\ crashes = 0
        /\ ns = [n \in Nests |-> "wait"] /\ nbar = [n \in Nests |-> 0]
        /\ nruns = [n \in Nests |-> 0] /\ cell = FALSE /\ resumed = FALSE /\ renest = FALSE
        /\ replied = FALSE /\ stop = "no" /\ yields = 0 /\ early = FALSE /\ cut = FALSE
        /\ late = FALSE /\ stray = FALSE /\ turn = 1 /\ reports = [t \in 1..Turns |-> 0]

Rec(k, t) == [step |-> k, type |-> t, input |-> IF k <= S THEN input[k] ELSE 1, nest |-> 0]
NRec(n, t) == [step |-> CellStep, type |-> t, input |-> 1, nest |-> n]
\* The interrupted records a restart writes first, one per nested call a crash cut off, in order.
Interrupts(log) == SelectSeq([n \in Nests |-> NRec(n, "interrupted")], LAMBDA r : Open(log, r.nest))
Write(r) == made' = Append(made, r)
AllStored == Len(stored) = Len(made)
AllDone == \A j \in Steps : j < next => sp[j] = "done"

\* The store acknowledges the next record. Planted land_out_of_order stores the newest
\* record ahead of an older one.
Land == /\ alive /\ Len(stored) < Len(made)
        /\ stored' = IF Bug = "land_out_of_order" /\ Len(made) - Len(stored) >= 2
                     THEN Append(stored, made[Len(made)])
                     ELSE Append(stored, made[Len(stored) + 1])
        /\ UNCHANGED <<alive, phase, next, sp, bar, stage, made, input, runs, rerun, changed,
                       crashes>> /\ UNCHANGED nvars

\* This process began every step the log holds a record of.
BegunAll == \A k \in Steps : k >= next => Intent(made, k) = {} /\ Outcome(made, k) = {}

\* The turn begins step `next`, which joins the open batch, or else starts a new batch once
\* every step before it has its outcome. Planted next_batch_early starts the new batch at once.
\*
\* What it holds decides. A stored outcome for the same input is replayed without acting. An
\* outcome or an intent for other input refuses the turn, except that a model step without a
\* reply is sent again with the new input. An external intent without a result ends the step
\* with the interrupted outcome, and so does a safe intent. A model intent without a reply
\* sends again. Every step with nothing stored writes its intent first,
\* and acts once that intent and every record before it are stored. Planted
\* replay_changed_input replays or resumes a record for other input, planted rerun_completed
\* acts again on a stored outcome, planted rerun_external runs an interrupted tool call again,
\* planted resume_stuck waits on it forever, planted interrupt_once gives a batch only one
\* interrupted record, and planted safe_without_intent runs a safe tool with no intent, so a
\* crash runs it again.
\*
\* A cancel stops new steps alone: a process that still replays begins the steps its log holds.
Begin ==
    LET k   == next
        out == Outcome(made, k)
        int == Intent(made, k)
        Settle  == sp' = [sp EXCEPT ![k] = "done"] /\ next' = k + 1 /\ UNCHANGED bar
        Refuse  == phase' = "refused" /\ UNCHANGED <<next, sp, bar, made>>
        \* With Eager a model call waits for no record. Planted eager_tool lets a tool call go too.
        ActAt(n) == /\ sp' = [sp EXCEPT ![k] = "act"]
                    /\ bar' = [bar EXCEPT ![k] = IF Eager /\ (Kinds[k] = "model" \/ Bug = "eager_tool")
                                                 THEN 0 ELSE n]
                    /\ next' = k + 1
        \* After a cancel nothing acts: a model call with no reply takes its place without
        \* acting, and a step with nothing stored does not begin.
        Held == Cancelling(made) /\ out = {} /\ Bug # "resume_after_cancel"
                /\ (int = {} \/ Kinds[k] = "model")
    IN /\ alive /\ phase = "running" /\ stage = "steps" /\ k <= S
       /\ stop = "no" \/ (stop = "cancel" /\ ~BegunAll)
       /\ Joins(k) \/ AllDone \/ Bug = "next_batch_early"
       /\ int # {} \/ ~Held
       /\ IF Held
          THEN /\ sp' = [sp EXCEPT ![k] = "act"] /\ bar' = [bar EXCEPT ![k] = Len(made)]
               /\ next' = k + 1 /\ UNCHANGED <<made, phase, changed>>
          ELSE IF out # {}
          THEN LET r == CHOOSE x \in out : TRUE IN
               IF r.input # input[k] /\ Bug # "replay_changed_input"
               THEN Refuse /\ UNCHANGED changed
               ELSE /\ changed' = (changed \/ r.input # input[k])
                    /\ UNCHANGED phase
                    /\ IF Bug = "rerun_completed" /\ Kinds[k] = "model"
                       THEN ActAt(Len(made)) /\ UNCHANGED made
                       ELSE Settle /\ UNCHANGED made
          ELSE IF int # {}
          THEN LET r == CHOOSE x \in int : TRUE IN
               IF r.input # input[k] /\ Kinds[k] # "model" /\ Bug # "replay_changed_input"
               THEN Refuse /\ UNCHANGED changed
               ELSE /\ changed' = (changed \/ (r.input # input[k] /\ Kinds[k] # "model"))
                    /\ UNCHANGED phase
                    /\ IF Kinds[k] = "model" \/ Bug = "rerun_external"
                       THEN ActAt(Len(made)) /\ UNCHANGED made
                       ELSE IF Bug = "resume_stuck"
                       THEN UNCHANGED <<next, sp, bar, made>>
                       ELSE IF Bug = "interrupt_once" /\ Joins(k)
                               /\ \E i \in DOMAIN made : made[i].step = k - 1
                                                         /\ made[i].type = "interrupted"
                       THEN Settle /\ UNCHANGED made
                       ELSE Write(Rec(k, "interrupted")) /\ Settle
          ELSE /\ UNCHANGED <<phase, changed>>
               /\ IF Kinds[k] = "safe" /\ Bug = "safe_without_intent"
                  THEN ActAt(Len(made)) /\ UNCHANGED made
                  ELSE Write(Rec(k, "intent")) /\ ActAt(Len(made) + 1)
       /\ cut' = (cut \/ (Len(made') > Len(made) /\ made'[Len(made')].type = "interrupted"))
       /\ UNCHANGED <<alive, stage, stored, input, runs, rerun, crashes>>
       /\ UNCHANGED <<ns, nbar, nruns, cell, resumed, renest, replied, stop, yields, early, late,
                      stray, turn,
                       reports>>

\* An acting step acts: the model call goes out or the tool runs, once its own intent and every
\* record made before it are stored (a barrier per step), so the steps of a batch act in any
\* order. Its result is made at once and stored later. Planted act_before_intent runs an
\* external call before its intent is stored. Step CellStep starts the cell, whose nested calls
\* may run on after the step's result, as after a yield.
Act == \E k \in Steps :
       /\ alive /\ phase = "running" /\ sp[k] = "act" /\ stop # "fail"
       /\ ~Cancelling(made) \/ Bug = "resume_after_cancel"
       /\ Len(stored) >= bar[k] \/ (Bug = "act_before_intent" /\ Kinds[k] = "external")
       /\ replied' = (replied \/ Kinds[k] = "model") /\ late' = (late \/ Cancelling(made))
       /\ runs' = [runs EXCEPT ![k] = runs[k] + 1]
       /\ rerun' = [rerun EXCEPT ![k] = rerun[k] \/ Outcome(stored, k) # {}]
       /\ IF k = CellStep /\ Nested > 0
          THEN sp' = [sp EXCEPT ![k] = "watch"] /\ cell' = TRUE /\ UNCHANGED made
          ELSE Write(Rec(k, "result")) /\ sp' = [sp EXCEPT ![k] = "done"] /\ UNCHANGED cell
       /\ UNCHANGED <<alive, phase, next, bar, stage, stored, input, changed, crashes>>
       /\ UNCHANGED <<ns, nbar, nruns, resumed, renest, stop, yields, early, cut, stray, turn,
                      reports>>

\* The cell step's observation ends, at the cell's end or its yield, and makes the step's result.
\* The cell may run on.
Observe == /\ alive /\ phase = "running" /\ sp[CellStep] = "watch" /\ stop = "no"
           /\ Write(Rec(CellStep, "result")) /\ sp' = [sp EXCEPT ![CellStep] = "done"]
           /\ UNCHANGED <<alive, phase, next, bar, stage, stored, input, runs, rerun, changed,
                          crashes>> /\ UNCHANGED nvars

\* The cell makes nested call n, which writes its intent and runs once that intent and every
\* record before it are stored. Nested calls begin in order, so n is the call's ordinal plus
\* one. Only a cell that runs in this process makes one: one whose cell step acted here, or one
\* thawed once the restart began CellStep again, which begins only calls whose intent no log
\* holds. Planted nested_without_intent runs it with no intent, and planted rerun_cell lets the
\* thawed cell begin a call whose intent the log holds.
NBegin == \E n \in Nests :
          /\ alive /\ phase = "running" /\ stage = "steps" /\ ns[n] = "wait"
          /\ stop = "no"
          /\ \A m \in 1..(n - 1) : ns[m] # "wait" \/ NIntent(made, m) # {}
          /\ cell \/ (resumed /\ next > CellStep)
          /\ NIntent(made, n) = {} \/ Bug = "rerun_cell"
          /\ renest' = (renest \/ NIntent(made, n) # {})
          /\ IF Bug = "nested_without_intent"
             THEN ns' = [ns EXCEPT ![n] = "act"] /\ nbar' = [nbar EXCEPT ![n] = Len(made)]
                  /\ UNCHANGED made
             ELSE /\ Write(NRec(n, "intent")) /\ ns' = [ns EXCEPT ![n] = "act"]
                  /\ nbar' = [nbar EXCEPT ![n] = Len(made) + 1]
          /\ UNCHANGED <<alive, phase, next, sp, bar, stage, stored, input, runs, rerun, changed,
                         crashes, nruns, cell, resumed, replied, stop, yields, early, cut, late,
                         stray, turn,
                         reports>>

\* Nested call n runs and makes its result, stored later with the next record.
NAct == \E n \in Nests :
        /\ alive /\ phase = "running" /\ ns[n] = "act" /\ Len(stored) >= nbar[n]
        /\ stop = "no"
        /\ nruns' = [nruns EXCEPT ![n] = nruns[n] + 1]
        /\ Write(NRec(n, "result")) /\ ns' = [ns EXCEPT ![n] = "done"]
        /\ UNCHANGED <<alive, phase, next, sp, bar, stage, stored, input, runs, rerun, changed,
                       crashes, nbar, cell, resumed, renest, replied, stop, yields, early, cut,
                       late, stray, turn,
                       reports>>

\* Once every step has its outcome, the turn's end cancels a nested call that still runs, which
\* ends interrupted, since it may or may not have run.
NCancel == \E n \in Nests :
           /\ alive /\ phase = "running" /\ stage = "steps"
           /\ (next = S + 1 /\ AllDone) \/ stop # "no"
           /\ ns[n] = "act"
           /\ Write(NRec(n, "interrupted")) /\ ns' = [ns EXCEPT ![n] = "done"]
           /\ UNCHANGED <<alive, phase, next, sp, bar, stage, stored, input, runs, rerun, changed,
                          crashes, nbar, nruns, cell, resumed, renest, replied, stop, yields,
                          early, cut, late,
                          stray, turn, reports>>

\* After the last step has its outcome the turn writes its finished record, and reports the
\* end only once that record is stored, and only once no nested call runs. Planted finish_twice
\* can write it again. Planted nested_late writes the interrupted record of a nested call a crash
\* cut off here, instead of at the restart. Planted finish_unreplayed writes the finished record
\* of a cancelled turn before this process began every step the log holds.
Finish == /\ alive /\ phase = "running" /\ stage = "steps" /\ AllDone
          /\ \/ next = S + 1
             \/ Cancelling(made) /\ (BegunAll \/ Bug = "finish_unreplayed")
             \/ stop = "fail"
          /\ Cancelling(made) => Cancelling(stored)
          /\ \A n \in Nests : ns[n] # "act"
          /\ IF Bug = "nested_late" /\ Interrupts(made) # <<>>
             THEN Write(Head(Interrupts(made))) /\ UNCHANGED stage
             ELSE /\ Write([step |-> next, type |-> "finished", input |-> 1, nest |-> 0])
                  /\ stage' = IF Bug = "finish_twice" THEN "steps" ELSE "close"
          /\ UNCHANGED <<alive, phase, next, sp, bar, stored, input, runs, rerun, changed,
                         crashes>> /\ UNCHANGED nvars

\* The turn reports its end once its finished record is stored. Then the next request the log
\* holds begins as the next turn, or the session is done. Planted next_turn_early reports the
\* end, and begins the next turn, before that record is stored.
Close == /\ alive /\ phase = "running" /\ (AllStored \/ Bug = "next_turn_early")
         /\ IF Turns = 1 THEN made # <<>> /\ made[Len(made)].type = "finished"
            ELSE NFinished(made) >= turn
         /\ reports' = [reports EXCEPT ![turn] = @ + 1]
         /\ IF turn < Requests(made)
            THEN /\ next' = 1 /\ stage' = "steps" /\ turn' = turn + 1
                 /\ sp' = [k \in Steps |-> "wait"] /\ bar' = [k \in Steps |-> 0]
                 /\ runs' = [k \in Steps |-> 0] /\ rerun' = [k \in Steps |-> FALSE]
                 /\ UNCHANGED phase
            ELSE /\ phase' = "finished"
                 /\ UNCHANGED <<next, sp, bar, stage, runs, rerun, turn>>
         /\ UNCHANGED <<alive, made, stored, input, changed, crashes>>
         /\ UNCHANGED <<ns, nbar, nruns, cell, resumed, renest, replied, stop, yields, early, cut,
                        late, stray>>

\* The host sends another request while a turn runs, and it writes its queued record.
Send == /\ alive /\ phase = "running" /\ Requests(made) < Turns
        /\ Write([step |-> S + 1, type |-> "queued", input |-> 1, nest |-> 0])
        /\ UNCHANGED <<alive, phase, next, sp, bar, stage, stored, input, runs, rerun, changed,
                       crashes>> /\ UNCHANGED nvars

\* The process dies. Records not yet stored are lost.
Crash == /\ alive /\ phase = "running" /\ crashes < MaxCrashes
         /\ alive' = FALSE /\ crashes' = crashes + 1
         /\ UNCHANGED <<phase, next, sp, bar, stage, made, stored, input, runs, rerun, changed>>
         /\ UNCHANGED nvars

\* Another process takes the session over while this one runs, as when this one's lease ended.
\* This one stops before its next operation, and the store's compare-and-set refuses its records
\* not yet stored, so for the turn a takeover is a crash. It holds only while no tool call runs,
\* since a live owner renews its lease during a call and checks it after each append. Planted
\* takeover_running takes over during a call, which the old process then runs.
Takeover == /\ alive /\ phase = "running" /\ crashes < MaxCrashes
            /\ LET running == {k \in Steps : /\ sp[k] = "act" /\ Kinds[k] # "model"
                                              /\ Len(stored) >= bar[k]}
               IN /\ running = {} \/ Bug = "takeover_running"
                  /\ stray' = (running # {})
            /\ alive' = FALSE /\ crashes' = crashes + 1
            /\ UNCHANGED <<phase, next, sp, bar, stage, made, stored, input, runs, rerun, changed>>
            /\ UNCHANGED <<ns, nbar, nruns, cell, resumed, renest, replied, stop, yields, early,
                           cut, late, turn,
                           reports>>

\* The host cancels the turn once the turn holds a record. After a restart the cancel may come
\* before this process began every step the log holds a record of, as when the host cancels
\* while a replayed step waits for a permit or a hook. The cancelling record goes out at once,
\* and this process begins and acts on no more steps.
Cancel == /\ Cancels /\ alive /\ phase = "running" /\ stage = "steps" /\ made # <<>>
          /\ ~Cancelling(made) /\ stop = "no"
          /\ Write([step |-> next, type |-> "cancelling", input |-> 1, nest |-> 0])
          /\ stop' = "cancel"
          /\ UNCHANGED <<alive, phase, next, sp, bar, stage, stored, input, runs, rerun, changed,
                         crashes, ns, nbar, nruns, cell, resumed, renest, replied, yields, early,
                         cut, late, stray,
                         turn, reports>>

\* The run fails: the provider refuses a call for good, or a result passes a limit the host lowered
\* since the last process. Each step the log holds past `next` begins without acting: one with a
\* stored outcome is done, and one without gets its outcome from `Abandon`. The finished record
\* then follows them all.
\*
\* A later model call in the log is different, since no process has its history before it replays
\* the steps ahead of it. A finished record would name a step before the last stored one, and no
\* restart could read the log. The process stops instead, which the model counts as a crash. The
\* next one goes on with the turn.
\*
\* Planted fail_unreplayed finishes with the log's steps left out, and planted skip_outcomes gives
\* a second outcome to a step that has one.
Fail ==
    LET held  == {k \in Steps : k >= next /\ Intent(made, k) # {}}
        later == \E k \in held : Kinds[k] = "model"
    IN /\ Fails /\ alive /\ phase = "running" /\ stage = "steps" /\ made # <<>> /\ stop # "fail"
       /\ ~(next = S + 1 /\ AllDone)
       /\ IF Bug = "fail_unreplayed"
          THEN stop' = "fail" /\ UNCHANGED <<alive, next, sp, bar, crashes>>
          ELSE IF later
          THEN /\ crashes < MaxCrashes /\ crashes' = crashes + 1 /\ alive' = FALSE
               /\ UNCHANGED <<next, sp, bar, stop>>
          ELSE /\ stop' = "fail" /\ next' = next + Cardinality(held)
               /\ sp' = [k \in Steps |-> IF k \notin held THEN sp[k]
                                        ELSE IF Outcome(made, k) = {} \/ Bug = "skip_outcomes"
                                        THEN "act" ELSE "done"]
               /\ bar' = [k \in Steps |-> IF k \in held THEN 0 ELSE bar[k]]
               /\ UNCHANGED <<alive, crashes>>
       /\ UNCHANGED <<phase, stage, made, stored, input, runs, rerun, changed>>
       /\ UNCHANGED <<ns, nbar, nruns, cell, resumed, renest, replied, yields, early, cut, late,
                      stray, turn, reports>>

\* Once the cancelling record is stored, or the run failed, a step whose intent is stored and that
\* acts, or observes its cell, gets an outcome without acting: no reply for a model call, the
\* interrupted text as a tool call's result. The module counts a failed model call as a reply. No
\* step begins after it, so no yield reads the count.
Abandon == \E k \in Steps :
           /\ alive /\ phase = "running" /\ sp[k] \in {"act", "watch"}
           /\ Cancelling(stored) \/ (stop = "fail" /\ ~Cancelling(made))
           /\ Len(stored) >= bar[k] /\ (stop # "no" \/ Kinds[k] = "model")
           /\ Write(Rec(k, "result")) /\ sp' = [sp EXCEPT ![k] = "done"]
           /\ UNCHANGED <<alive, phase, next, bar, stage, stored, input, runs, rerun, changed,
                          crashes>>
           /\ replied' = (replied \/ (Kinds[k] = "model" /\ ~Cancelling(made)))
           /\ UNCHANGED <<ns, nbar, nruns, cell, resumed, renest, stop, yields, early, cut, late,
                          stray, turn, reports>>

\* The host stops the process at a safe point: model step k may act, a model step replied in
\* this process, every record is stored, no other step acts or observes its cell, no nested call
\* runs, and a cell that ran here made all its calls. Nothing is lost. Planted yield_unsafe
\* drops every condition but the reply, and planted yield_first the reply.
Yield == \E k \in Steps :
         /\ alive /\ phase = "running" /\ stage = "steps" /\ yields < MaxYields
         /\ Kinds[k] = "model" /\ sp[k] = "act" /\ Len(stored) >= bar[k]
         /\ replied \/ Bug = "yield_first"
         /\ \/ Bug = "yield_unsafe"
            \/ /\ AllStored /\ ~Cancelling(made)
               /\ \A j \in Steps : j # k => sp[j] \notin {"act", "watch"}
               /\ \A n \in Nests : ns[n] # "act"
               /\ cell => \A n \in Nests : ns[n] = "done"
               /\ resumed => \A n \in Nests : NOutcome(made, n) # {}
         /\ alive' = FALSE /\ yields' = yields + 1 /\ early' = (early \/ ~replied)
         /\ UNCHANGED <<phase, next, sp, bar, stage, made, stored, input, runs, rerun, changed,
                        crashes, ns, nbar, nruns, cell, resumed, renest, replied, stop, cut, late,
                        stray, turn, reports>>

\* A new process reads the stored records and splits them at their finished records. A turn
\* with a stored finished record ends from the log, since only turns that are not finished
\* resume and a record after a finish is refused. The first turn without one begins again from
\* its first step, after an interrupted record for each nested call a crash cut off. A cell with
\* a stored nested intent thaws from its snapshot (J10). Once every turn is finished, the next
\* queued request the log holds begins as a turn, or the session is done. With Drift the world
\* may now present other input. Planted
\* truncate_on_resume drops the last stored record, planted nested_no_interrupt and nested_late
\* write no interrupted record here, and planted forget_queued reads no queued record.
Resume == /\ ~alive
          /\ alive' = TRUE /\ next' = 1 /\ stage' = "steps"
          /\ sp' = [k \in Steps |-> "wait"] /\ bar' = [k \in Steps |-> 0]
          /\ LET kept == IF Bug = "truncate_on_resume" /\ stored # <<>>
                         THEN SubSeq(stored, 1, Len(stored) - 1)
                         ELSE stored
                 fin  == NFinished(kept)
                 ended == IF Turns = 1 THEN fin > 0
                          ELSE Main(kept) # <<>> /\ Main(kept)[Len(Main(kept))].type = "finished"
                 asks == IF Bug = "forget_queued" THEN 1 ELSE Requests(kept)
                 done == ended /\ fin >= asks
             IN /\ made' = IF ended \/ Bug \in {"nested_no_interrupt", "nested_late"} THEN kept
                           ELSE kept \o Interrupts(kept)
                /\ stored' = kept
                /\ phase' = IF done THEN "finished" ELSE phase
                /\ turn' = IF done THEN turn ELSE fin + 1
          /\ runs' = IF turn' = turn THEN runs ELSE [k \in Steps |-> 0]
          /\ rerun' = IF turn' = turn THEN rerun ELSE [k \in Steps |-> FALSE]
          /\ IF Drift THEN input' \in [Steps -> Inputs] ELSE UNCHANGED input
          /\ ns' = [n \in Nests |-> "wait"] /\ nbar' = [n \in Nests |-> 0] /\ cell' = FALSE
          \* J10: every nested intent carries the cell's snapshot or its replay, so a stored one
          \* resumes the cell.
          /\ resumed' = \E n \in Nests : NIntent(stored', n) # {}
          /\ replied' = FALSE /\ stop' = "no"
          /\ cut' = (cut \/ \E i \in (Len(stored') + 1)..Len(made') : made'[i].type = "interrupted")
          /\ UNCHANGED <<changed, crashes, nruns, renest, yields, early, late, stray, reports>>

\* An ended turn stays ended. Without this TLC reports every end as a deadlock.
Done == phase \in {"finished", "refused"} /\ UNCHANGED vars

Next == Land \/ Begin \/ Act \/ Observe \/ NBegin \/ NAct \/ NCancel \/ Finish \/ Close \/ Crash \/ Resume
        \/ Takeover \/ Cancel \/ Fail \/ Abandon \/ Yield \/ Send \/ Done

\* The store keeps acknowledging, a running process keeps stepping, and a crashed one
\* restarts.
Fairness == /\ WF_vars(Land) /\ WF_vars(Begin) /\ WF_vars(Act) /\ WF_vars(Finish)
            /\ WF_vars(Close) /\ WF_vars(Resume) /\ WF_vars(NAct) /\ WF_vars(NCancel)
            /\ WF_vars(Observe) /\ WF_vars(Abandon)

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK == /\ alive \in BOOLEAN /\ phase \in Phases /\ next \in 1..(S + 1)
          /\ sp \in [Steps -> StepPhases] /\ bar \in [Steps -> Nat] /\ stage \in Stages
          /\ made \in Seq(Records) /\ stored \in Seq(Records) /\ input \in [Steps -> Inputs]
          /\ runs \in [Steps -> Nat] /\ rerun \in [Steps -> BOOLEAN] /\ changed \in BOOLEAN
          /\ crashes \in 0..MaxCrashes
          /\ ns \in [Nests -> StepPhases] /\ nbar \in [Nests -> Nat] /\ nruns \in [Nests -> Nat]
          /\ cell \in BOOLEAN /\ replied \in BOOLEAN /\ stop \in {"no", "cancel", "fail"}
          /\ resumed \in BOOLEAN /\ renest \in BOOLEAN
          /\ yields \in 0..MaxYields /\ early \in BOOLEAN /\ cut \in BOOLEAN /\ late \in BOOLEAN
          /\ stray \in BOOLEAN /\ turn \in 1..Turns /\ reports \in [1..Turns -> Nat]

\* J1. The store only grows: a record once stored is never changed or removed.
AppendOnly == [][IsPrefix(stored, stored')]_vars

\* J2. Records are stored in the order they were made.
InOrder == alive => IsPrefix(stored, made)

\* J3. A tool call, external or safe, top-level or nested in a cell, runs only after its intent
\* is stored.
IntentBeforeEffect ==
    /\ \A k \in Steps : Kinds[k] # "model" /\ runs[k] > 0 => Intent(stored, k) # {}
    /\ \A n \in Nests : nruns[n] > 0 => NIntent(stored, n) # {}

\* J4. A tool call, top-level or nested, runs at most once, across every crash and takeover, and
\* a nested call a crash cut off has its interrupted outcome by the turn's end. No call runs in a
\* process after another took the session over, where the new owner may run it again.
ToolAtMostOnce ==
    /\ \A k \in Steps : Kinds[k] # "model" => runs[k] <= 1
    /\ \A n \in Nests : nruns[n] <= 1
    /\ phase = "finished" => \A n \in Nests : ~Open(stored, n)
    /\ ~stray

\* J5. A step whose outcome is stored is replayed, never run again, so a turn's log holds one
\* outcome for each step.
StoredOutcomeReplayed ==
    \A k \in Steps : ~rerun[k] /\ Cardinality(
        {i \in DOMAIN TL(made) : /\ TL(made)[i].nest = 0 /\ TL(made)[i].step = k
                                 /\ TL(made)[i].type \in {"result", "interrupted"}}) <= 1

\* J6. A record is replayed only for the input it was made for.
ChangedStepRefused == ~changed

\* J7. A turn's finished record is its last record, and there is one: only a later turn's
\* records and queued records follow it.
FinishedIsLast ==
    LET m == Main(stored)
    IN \A i \in DOMAIN m : m[i].type = "finished" => i = Len(m) \/ NFinished(SubSeq(m, 1, i)) < turn

\* J8. Every turn ends, finished or refused, whatever crashes it meets.
TurnEnds == <>(phase \in {"finished", "refused"})

\* J9. A batch's steps begin in call order, and a step after a batch begins only when every
\* step of the batch has an outcome.
BatchInOrder ==
    \A k \in Steps : sp[k] # "wait" =>
        /\ \A j \in 1..(k - 1) : sp[j] # "wait"
        /\ \A j \in 1..(First(k) - 1) : Outcome(made, j) # {}

\* J10. A cell a crash cut off thaws from the snapshot of a stored nested intent, or replays
\* from the answers the stored intents carry, and never
\* repeats a nested call: a nested call begins only in a process whose cell step acted or that
\* thawed the cell, and never while a log holds its intent. Each nested call a crash cut off has
\* its outcome before any record of the restarted turn, so the cell step, ended interrupted,
\* names every nested call's outcome.
CellNotRerun ==
    /\ \A n \in Nests : ns[n] # "wait" => cell \/ resumed
    /\ ~renest
    /\ \A i \in DOMAIN made :
          made[i].nest = 0 /\ made[i].step = CellStep /\ made[i].type = "interrupted" =>
              \A n \in Nests : ~Open(SubSeq(made, 1, i - 1), n)

\* J11. A yield cuts nothing: with no crash, every step acts at most once, and no restart gives
\* a call the interrupted outcome.
YieldCutsNothing == crashes = 0 => (/\ \A k \in Steps : runs[k] <= 1
                                    /\ ~cut)

\* J12. Once the turn holds its cancelling record, no step acts, in this process or after a
\* restart.
CancelHolds == ~late

\* J13. A process yields only after a model call of its own replied, so each yield moves the
\* turn on.
YieldMovesOn == ~early

\* J14. A turn writes its finished record only once every step with an intent has its outcome.
OutcomeBeforeFinish ==
    NFinished(TL(made)) > 0 => \A k \in Steps : Intent(made, k) # {} => Outcome(made, k) # {}

\* J15. Each turn reports its end once: the next turn begins only after the finished record of
\* the one before is stored, so a restart never runs a turn that reported its end.
TurnsInOrder == \A t \in 1..Turns : reports[t] <= 1

\* J16. A request whose queued record the store holds runs as a turn, whatever crashes follow.
QueuedRuns == \A q \in 1..(Turns - 1) :
    [](Requests(stored) > q => <>(NFinished(stored) > q \/ phase = "refused"))

\* Several turns run in one log, after a crash between them.
WitnessTurnsAfterCrash == ~(phase = "finished" /\ crashes > 0 /\ NFinished(stored) = Turns)

\* A turn cancelled before a crash ends cancelled after it.
WitnessCancelAfterCrash == ~(phase = "finished" /\ crashes > 0 /\ Cancelling(stored))
\* A turn cancelled while it replays ends after another restart.
WitnessCancelWhileReplaying ==
    ~(phase = "finished" /\ \E i \in DOMAIN stored : /\ stored[i].type = "cancelling"
          /\ \E j \in 1..(i - 1) : stored[j].nest = 0 /\ stored[j].step >= stored[i].step)
\* A run that fails while it replays a batch gives the batch's cut off call its outcome.
WitnessFailSkips == ~(stop = "fail" /\ \E k \in Steps : k > 1 /\ sp[k] = "act" /\ bar[k] = 0)
\* A turn finishes after a yield.
WitnessFinishAfterYield == ~(phase = "finished" /\ yields > 0)

\* Witnesses: each must be violated, which shows the design config reaches the path.
\* With Eager a model call goes out before the store holds its intent.
WitnessEager ==
    \A k \in Steps : Kinds[k] = "model" /\ runs[k] > 0 => Intent(stored, k) # {}
\* A tool call cut off by a crash ends with the interrupted outcome.
WitnessInterrupted == \A i \in DOMAIN stored : stored[i].type # "interrupted"
\* A safe tool cut off by a crash ends with the interrupted outcome too.
WitnessSafeInterrupted ==
    \A i \in DOMAIN stored : stored[i].type = "interrupted" => Kinds[stored[i].step] # "safe"
\* A turn finishes after a crash, replaying what was stored.
WitnessFinishAfterCrash == ~(phase = "finished" /\ crashes > 0)
\* The later step of a batch has its result made before the earlier one's.
WitnessResultsAnyOrder ==
    ~\E i, j \in DOMAIN made : i < j /\ made[i].type = "result" /\ made[j].type = "result"
                               /\ made[i].step > made[j].step
\* Both steps of a batch a crash cut off get their own interrupted record.
WitnessBatchInterrupted ==
    ~\E i, j \in DOMAIN stored : i # j /\ stored[i].type = "interrupted"
                                 /\ stored[j].type = "interrupted"
                                 /\ First(stored[i].step) = First(stored[j].step)
\* A nested call a crash cut off ends interrupted.
WitnessNestedInterrupted ==
    ~\E i \in DOMAIN stored : stored[i].nest > 0 /\ stored[i].type = "interrupted"
\* A nested call runs after the cell step's result, as after a yield.
WitnessNestedAfterYield ==
    ~\E i, j \in DOMAIN made : i < j /\ made[i].nest = 0 /\ made[i].step = CellStep
                               /\ made[i].type = "result" /\ made[j].nest > 0
                               /\ made[j].type = "result"
\* A cell thawed after a crash begins a nested call whose intent no log held.
WitnessCellThawed == ~(resumed /\ \E n \in Nests : ns[n] # "wait")
\* The cell step ends interrupted after a crash cut off one of its nested calls.
WitnessCellInterrupted ==
    ~\E i, j \in DOMAIN stored : i < j /\ stored[i].nest > 0 /\ stored[i].type = "interrupted"
                                 /\ stored[j].nest = 0 /\ stored[j].step = CellStep
                                 /\ stored[j].type = "interrupted"
=============================================================================
