-------------------------------- MODULE Tools --------------------------------
(***************************************************************************)
(* One reply's tool calls (src/core/tools.zig) and the world around them. *)
(* The module is a pure state machine: the engine reports an event, step  *)
(* answers with a plan, and the engine acts. Each reaction is folded into *)
(* the world action that triggers it, because step does no I/O.           *)
(*                                                                         *)
(* The calls are split, in order, into batches. With parallel on the      *)
(* whole reply is one batch. With it off, consecutive safe calls are one   *)
(* batch, and every other call is a batch alone. Batches run one after     *)
(* another. A gated call asks for a permit before it runs. Cancel          *)
(* interrupts every call without a result.                                 *)
(*                                                                         *)
(* The world: the engine starts the reply once, the host answers each     *)
(* permit and may answer it again, each running call reports once and may *)
(* report again late, and the user may cancel at any time. parallel,      *)
(* gated and safe are chosen in Init and never change, so one run covers   *)
(* every reply shape.                                                      *)
(* Bug selects one planted defect, and check.tsv names the law that must  *)
(* catch it.                                                               *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS N, Bug

Bugs == {"none", "start_next_batch_early", "unsafe_in_batch", "run_without_permit",
         "run_twice", "start_after_cancel", "finish_early", "lost_permit_answer",
         "deny_after_run"}

ASSUME /\ N \in 1..8 /\ Bug \in Bugs

Calls    == 1..N
Phases   == {"waiting", "permitting", "running", "done"}
Outcomes == {"none", "ok", "failed", "denied", "interrupted"}
Active   == {"permitting", "running"}

VARIABLES
    parallel,   \* the reply's parallel flag (fixed)
    gated,      \* gated[i]: call i needs a permit (fixed)
    safe,       \* safe[i]: call i only reads (fixed)
    phase,      \* phase[i]: waiting, permitting, running, or done
    outcome,    \* outcome[i]: none until done
    started,    \* the start event arrived
    cancelled,  \* the user cancelled
    finished,   \* the reply finished (every call done)
    permits,    \* permits[i]: times a permit was asked for call i, saturated at 2 (history)
    runs,       \* runs[i]: times call i was started running, saturated at 2 (history)
    granted,    \* granted[i]: an allowed permit answer was applied to call i (history)
    startedAfterCancel  \* some call was asked a permit or started after cancel (history)

vars == <<parallel, gated, safe, phase, outcome, started, cancelled, finished,
          permits, runs, granted, startedAfterCancel>>

\* The counters saturate one past the law's bound, so only run_twice reaches 2 and the state space
\* stays finite with no constraint to hide a liveness violation.
Cap(n) == IF n > 2 THEN 2 ELSE n

-----------------------------------------------------------------------------
(* Batches, as the chapter defines them. The laws use these.                *)

Lo(i, j) == IF i <= j THEN i ELSE j
Hi(i, j) == IF i <= j THEN j ELSE i

\* A call may share a batch when parallel is on, or when it only reads.
Shareable(i) == parallel \/ safe[i]

\* Calls i and j share a batch: the same call, or two calls with only shareable calls from one to
\* the other.
Same(i, j) == i = j \/ \A k \in Lo(i, j)..Hi(i, j) : Shareable(k)

Batch(i) == {j \in Calls : Same(i, j)}

\* The calls of every batch before the batch of i.
Earlier(i) == {j \in Calls : j < i /\ ~Same(i, j)}

\* An unsafe call is one that is not shareable and so must run alone.
Unsafe(i) == ~Shareable(i)

-----------------------------------------------------------------------------
(* The module's own batching and batch start.                             *)

\* The module's batch relation. Planted unsafe_in_batch lets an ungated call join the call just
\* before it, so it runs at once beside that call and every bad state breaks T2 (see tools.cfg
\* for why T1 is listed after T2). With parallel on no call is unsafe, so this bug shows only
\* with parallel off and one of the two calls unsafe.
MSame(i, j) ==
    IF Bug = "unsafe_in_batch"
    THEN Same(i, j) \/ (Hi(i, j) = Lo(i, j) + 1 /\ ~gated[Hi(i, j)])
    ELSE Same(i, j)

MBatch(i) == {j \in Calls : MSame(i, j)}

Waiting(ph) == {i \in Calls : ph[i] = "waiting"}

FirstWaiting(ph) == CHOOSE i \in Waiting(ph) : \A j \in Waiting(ph) : i <= j

\* The next batch may start: some call waits, the reply is not cancelled, and no call of the
\* current batch is permitting or running.
Ready(ph) ==
    /\ Waiting(ph) # {}
    /\ ~cancelled
    /\ \A j \in Calls : ph[j] \notin Active

\* The call whose batch starts next: the first waiting call. Planted start_next_batch_early
\* starts the call after the first waiting one, with parallel off. The skipped call waits until
\* that one is done and then runs alone, so this breaks T1 and not T2.
Target(ph) ==
    LET f == FirstWaiting(ph)
    IN IF /\ Bug = "start_next_batch_early"
          /\ f < N /\ ~parallel /\ ph[f + 1] = "waiting"
       THEN f + 1
       ELSE f

\* Start the next batch: each of its waiting calls asks for a permit if it is gated, else runs.
\* Planted run_without_permit runs a gated call without asking.
Launch(ph) ==
    [i \in Calls |->
        IF i \in MBatch(Target(ph)) /\ ph[i] = "waiting"
        THEN IF gated[i] /\ Bug # "run_without_permit" THEN "permitting" ELSE "running"
        ELSE ph[i]]

Advance(ph) == IF Ready(ph) THEN Launch(ph) ELSE ph

\* The reply finishes when every call is done. Planted finish_early finishes when the last call
\* by position is done, which a batch of several calls can reach before an earlier call.
AllDone(ph) == IF Bug = "finish_early" THEN ph[N] = "done" ELSE \A i \in Calls : ph[i] = "done"

\* The module's reaction to a call changing to ph1 with outcomes out: start the next batch if
\* the current one is done, count every new permit request and run, and finish if all are done.
Settle(ph1, out) ==
    LET ph2  == Advance(ph1)
        newP == {i \in Calls : ph2[i] = "permitting" /\ phase[i] # "permitting"}
        newR == {i \in Calls : ph2[i] = "running" /\ phase[i] # "running"}
    IN /\ phase' = ph2
       /\ outcome' = out
       /\ permits' = [i \in Calls |-> Cap(permits[i] + (IF i \in newP THEN 1 ELSE 0))]
       /\ runs' = [i \in Calls |-> Cap(runs[i] + (IF i \in newR THEN 1 ELSE 0))]
       /\ finished' = (finished \/ AllDone(ph2))
       /\ startedAfterCancel' = (startedAfterCancel \/ (cancelled /\ (newP \cup newR) # {}))

Fixed == UNCHANGED <<parallel, gated, safe>>

-----------------------------------------------------------------------------
(* The world's actions, each with the module's reaction folded in.        *)

\* With parallel on safe changes nothing, so one choice of it covers them all.
Init == /\ parallel \in BOOLEAN
        /\ gated \in [Calls -> BOOLEAN]
        /\ safe \in IF parallel THEN {[i \in Calls |-> FALSE]} ELSE [Calls -> BOOLEAN]
        /\ phase = [i \in Calls |-> "waiting"]
        /\ outcome = [i \in Calls |-> "none"]
        /\ started = FALSE /\ cancelled = FALSE /\ finished = FALSE
        /\ permits = [i \in Calls |-> 0]
        /\ runs = [i \in Calls |-> 0]
        /\ granted = [i \in Calls |-> FALSE]
        /\ startedAfterCancel = FALSE

\* The engine starts the reply. The module starts the first batch.
Start == /\ ~started /\ ~cancelled
         /\ started' = TRUE
         /\ Fixed /\ UNCHANGED <<cancelled, granted>>
         /\ Settle(phase, outcome)

\* The host answers call i's permit. Allowed runs the call. Denied makes it done as denied, and
\* if that ends the batch the next batch starts. Planted lost_permit_answer drops an allowed
\* answer and forgets the call, so it waits forever. It fires only when no other call is active,
\* so nothing else starts the batch again.
Permitted(i, allowed) ==
    /\ phase[i] = "permitting"
    /\ Fixed /\ UNCHANGED <<started, cancelled>>
    /\ IF allowed
       THEN IF Bug = "lost_permit_answer" /\ \A j \in Calls \ {i} : phase[j] \notin Active
            THEN /\ phase' = [phase EXCEPT ![i] = "waiting"]
                 /\ UNCHANGED <<outcome, finished, permits, runs, granted, startedAfterCancel>>
            ELSE /\ granted' = [granted EXCEPT ![i] = TRUE]
                 /\ Settle([phase EXCEPT ![i] = "running"], outcome)
       ELSE /\ UNCHANGED granted
            /\ Settle([phase EXCEPT ![i] = "done"], [outcome EXCEPT ![i] = "denied"])

\* Running call i reports. It is done as ok or failed, and if that ends the batch the next
\* batch starts.
Ran(i, ok) ==
    /\ phase[i] = "running"
    /\ Fixed /\ UNCHANGED <<started, cancelled, granted>>
    /\ Settle([phase EXCEPT ![i] = "done"], [outcome EXCEPT ![i] = IF ok THEN "ok" ELSE "failed"])

\* The user cancels, once, before the reply finished. Every call that is not done is done as
\* interrupted, nothing new starts, and the reply finished. Planted start_after_cancel first
\* starts the next batch, then interrupts it, so the engine dispatches calls after cancel.
Cancel ==
    /\ ~cancelled /\ ~finished
    /\ LET ph1  == IF Bug = "start_after_cancel" /\ started /\ Waiting(phase) # {}
                   THEN Launch(phase) ELSE phase
           newP == {i \in Calls : ph1[i] = "permitting" /\ phase[i] # "permitting"}
           newR == {i \in Calls : ph1[i] = "running" /\ phase[i] # "running"}
       IN /\ cancelled' = TRUE
          /\ phase' = [i \in Calls |-> "done"]
          /\ outcome' = [i \in Calls |-> IF phase[i] = "done" THEN outcome[i] ELSE "interrupted"]
          /\ finished' = TRUE
          /\ permits' = [i \in Calls |-> Cap(permits[i] + (IF i \in newP THEN 1 ELSE 0))]
          /\ runs' = [i \in Calls |-> Cap(runs[i] + (IF i \in newR THEN 1 ELSE 0))]
          /\ startedAfterCancel' = (startedAfterCancel \/ (newP \cup newR) # {})
    /\ Fixed /\ UNCHANGED <<started, granted>>

\* The world reports Ran again for call i, which is already done (also every call after
\* cancel). Nothing changes. Planted run_twice runs a call that already ran again. It fires
\* only while the call's batch is the current one and not finished, so it breaks only T4.
Late(i) ==
    /\ phase[i] = "done"
    /\ IF /\ Bug = "run_twice"
          /\ outcome[i] \in {"ok", "failed"}
          /\ ~cancelled /\ ~finished
          /\ \A j \in Calls : (j > i /\ ~Same(i, j)) => phase[j] = "waiting"
       THEN /\ Fixed /\ UNCHANGED <<started, cancelled, granted>>
            /\ Settle([phase EXCEPT ![i] = "running"], [outcome EXCEPT ![i] = "none"])
       ELSE UNCHANGED vars

\* The host answers call i's permit again, the other way. The first answer stands: a call that was
\* allowed runs or is done, and a call that was denied is done. Planted deny_after_run takes the
\* second answer, so a call that ran ends as denied.
LatePermit(i) ==
    /\ gated[i]
    /\ phase[i] \in {"running", "done"}
    /\ IF Bug = "deny_after_run" /\ phase[i] = "running"
       THEN /\ Fixed /\ UNCHANGED <<started, cancelled, granted>>
            /\ Settle([phase EXCEPT ![i] = "done"], [outcome EXCEPT ![i] = "denied"])
       ELSE UNCHANGED vars

\* A finished reply stays finished. Without this TLC may report the end of a behavior as a
\* deadlock.
Done == /\ finished /\ UNCHANGED vars

Next == \/ Start
        \/ \E i \in Calls, allowed \in BOOLEAN : Permitted(i, allowed)
        \/ \E i \in Calls, ok \in BOOLEAN : Ran(i, ok)
        \/ Cancel
        \/ \E i \in Calls : Late(i)
        \/ \E i \in Calls : LatePermit(i)
        \/ Done

\* The world keeps answering: the reply starts, and every permit and run is answered.
Fairness == /\ WF_vars(Start)
            /\ \A i \in Calls : WF_vars(\E allowed \in BOOLEAN : Permitted(i, allowed))
            /\ \A i \in Calls : WF_vars(\E ok \in BOOLEAN : Ran(i, ok))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* The laws.                                                               *)

TypeOK == /\ parallel \in BOOLEAN
          /\ gated \in [Calls -> BOOLEAN]
          /\ safe \in [Calls -> BOOLEAN]
          /\ phase \in [Calls -> Phases]
          /\ outcome \in [Calls -> Outcomes]
          /\ started \in BOOLEAN /\ cancelled \in BOOLEAN /\ finished \in BOOLEAN
          /\ permits \in [Calls -> 0..2]
          /\ runs \in [Calls -> 0..2]
          /\ granted \in [Calls -> BOOLEAN]
          /\ startedAfterCancel \in BOOLEAN

\* T1. A call is permitting or running only when every call of every earlier batch is done.
BatchesInOrder ==
    \A i \in Calls : phase[i] \in Active => \A j \in Earlier(i) : phase[j] = "done"

\* T2. While a call that is not shareable runs, no other call is permitting or running.
UnsafeRunsAlone ==
    \A i \in Calls : (Unsafe(i) /\ phase[i] = "running") =>
        \A j \in Calls \ {i} : phase[j] \notin Active

\* T3. A gated call runs only after an allowed permit, and a denied call never runs.
PermitBeforeRun ==
    \A i \in Calls : /\ (gated[i] /\ runs[i] > 0) => granted[i]
                     /\ outcome[i] = "denied" => runs[i] = 0

\* T4. Each call is asked for a permit at most once and run at most once.
AtMostOnce == \A i \in Calls : permits[i] <= 1 /\ runs[i] <= 1

\* T5. After cancel nothing new starts, and every call is done.
NothingStartsAfterCancel ==
    /\ ~startedAfterCancel
    /\ cancelled => \A i \in Calls : phase[i] = "done"

\* T6. The reply is finished exactly when every call is done.
FinishedIffAllDone == finished <=> \A i \in Calls : phase[i] = "done"

\* T7. Every reply finishes.
EventuallyFinished == <>finished

=============================================================================
