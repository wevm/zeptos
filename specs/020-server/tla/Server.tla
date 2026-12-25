------------------------------- MODULE Server -------------------------------
(***************************************************************************)
(* One session, the store server's fallback brain, and the holders the     *)
(* server competes with. The server hears a row only when it lands through *)
(* it. `known` is all that it remembers of a session without a brain: when *)
(* to look again. Every law says that this one entry is enough.            *)
(*                                                                         *)
(* A holder is a device whose rows land through this server (heard), or a  *)
(* process that appends to the store elsewhere (unheard). Time is one bit: *)
(* a lease runs until Lapse, which needs a holder that stopped renewing.   *)
(* The inbox orders the rows (chapter 008), so a message lands, a lease is *)
(* taken and an inbox is released each in one step.                        *)
(*                                                                         *)
(* Faults are finite: a store call that fails, a server or a holder that   *)
(* dies. The laws promise progress once they end. Bug selects one planted  *)
(* defect, and check.tsv names the law that must catch it.                 *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Messages, \* prompts that land
    Holders,  \* how often another process takes the lease
    Faults,   \* store calls that fail
    Restarts, \* times the server dies and another starts
    Recalls,  \* the server recalls the session's namespace as it starts
    Bug

Bugs == {"none", "forget_cut", "forget_failed", "forget_held", "drop_again", "second_task",
         "recall_once", "early_release", "keep_entry", "ignore_lapse"}
ASSUME /\ Messages \in Nat /\ Holders \in Nat /\ Faults \in Nat /\ Restarts \in Nat
       /\ Recalls \in BOOLEAN /\ Bug \in Bugs

VARIABLES
    left,     \* messages in the inbox that nobody claimed
    turn,     \* a turn is open
    lease,    \* [by, runs]: who took it last ("none" once released), and whether its term runs
    alive,    \* the holder that took the lease last still acts
    known,    \* what the server remembers: "none", "live", "ended", or "retry"
    tasks,    \* the server's brain tasks of this session
    phase,    \* of the brain: "off", "opening", "serving", or "leaving"
    again,    \* a brain was asked for while one ran
    up,       \* the server runs
    recalled, \* the server read what an earlier one left
    landed, holders, faults, restarts
vars == <<left, turn, lease, alive, known, tasks, phase, again, up, recalled,
          landed, holders, faults, restarts>>

Init == /\ left = 0 /\ turn = FALSE /\ lease = [by |-> "none", runs |-> FALSE] /\ alive = FALSE
        /\ known = "none" /\ tasks = 0 /\ phase = "off" /\ again = FALSE
        /\ up = TRUE /\ recalled = TRUE
        /\ landed = 0 /\ holders = 0 /\ faults = 0 /\ restarts = 0

Others == {"device", "elsewhere"}

\* The server starts a brain, or notes that the running one must look again. Planted second_task
\* starts another beside it.
Wake ==
    IF tasks = 0 THEN /\ tasks' = 1 /\ phase' = "opening" /\ UNCHANGED again
    ELSE IF Bug = "second_task" THEN tasks' = tasks + 1 /\ UNCHANGED <<phase, again>>
    ELSE /\ again' = (Bug # "drop_again") /\ UNCHANGED <<tasks, phase>>
Idle == UNCHANGED <<tasks, phase, again>>

-----------------------------------------------------------------------------
\* The world around the server.

\* A message lands through the server, which wakes a brain unless it knows of a running term. A
\* message is one more reason to look, so the entry of an ended term goes.
Land ==
    /\ up /\ landed < Messages /\ landed' = landed + 1 /\ left' = left + 1
    /\ IF known = "live" THEN UNCHANGED known /\ Idle ELSE known' = "none" /\ Wake
    /\ UNCHANGED <<turn, lease, alive, up, recalled, holders, faults, restarts>>

Take(h) ==
    /\ holders < Holders /\ holders' = holders + 1 /\ ~lease.runs /\ (h = "device" => up)
    /\ lease' = [by |-> h, runs |-> TRUE] /\ alive' = TRUE
    /\ known' = IF h = "device" THEN "live" ELSE known
    /\ Idle /\ UNCHANGED <<left, turn, up, recalled, landed, faults, restarts>>

\* The holder claims a message or ends its turn. A holder without the server's network still
\* reaches the store, or its term lapses.
Work ==
    /\ alive /\ lease.runs /\ lease.by \in Others
    /\ \/ turn /\ turn' = FALSE /\ UNCHANGED left
       \/ ~turn /\ left > 0 /\ left' = left - 1 /\ turn' = TRUE
    /\ Idle /\ UNCHANGED <<lease, alive, known, up, recalled, landed, holders, faults, restarts>>

\* A holder with nothing left releases. The row is the promise that no turn is open.
Release ==
    /\ alive /\ lease.by \in Others /\ lease.runs /\ left = 0 /\ ~turn
    /\ lease' = [by |-> "none", runs |-> FALSE] /\ alive' = FALSE
    /\ known' = IF lease.by = "device" /\ up THEN "none" ELSE known
    /\ Idle /\ UNCHANGED <<left, turn, up, recalled, landed, holders, faults, restarts>>

\* A holder closes in the middle of a turn, or with messages left. Its row ends the term now, and
\* is no release. Planted forget_cut takes it for one.
Close ==
    /\ alive /\ lease.by \in Others /\ lease.runs
    /\ lease' = [lease EXCEPT !.runs = FALSE] /\ alive' = FALSE
    /\ known' = IF lease.by = "device" /\ up
                THEN IF Bug = "forget_cut" THEN "none" ELSE "ended" ELSE known
    /\ Idle /\ UNCHANGED <<left, turn, up, recalled, landed, holders, faults, restarts>>

\* A holder dies, or loses its network for good. Nothing tells the server.
Die ==
    /\ alive /\ lease.by \in Others /\ alive' = FALSE
    /\ Idle /\ UNCHANGED <<left, turn, lease, known, up, recalled, landed, holders, faults,
                           restarts>>

\* The term of a holder that stopped renewing ends on every clock, also the server's.
Lapse ==
    /\ lease.runs /\ ~alive /\ lease' = [lease EXCEPT !.runs = FALSE]
    /\ known' = IF known = "live" /\ Bug # "ignore_lapse" THEN "ended" ELSE known
    /\ Idle /\ UNCHANGED <<left, turn, alive, up, recalled, landed, holders, faults, restarts>>

\* The deadline that the server remembers passes, though the holder released where the server did
\* not hear it.
Pass ==
    /\ known = "live" /\ ~lease.runs /\ Bug # "ignore_lapse" /\ known' = "ended"
    /\ Idle /\ UNCHANGED <<left, turn, lease, alive, up, recalled, landed, holders, faults,
                           restarts>>

-----------------------------------------------------------------------------
\* The server.

\* `watch` finds an entry whose time came: 250 ms after the term, or 2 s after a failure.
Watch ==
    /\ up /\ known \in {"ended", "retry"} /\ known' = "none" /\ Wake
    /\ UNCHANGED <<left, turn, lease, alive, up, recalled, landed, holders, faults, restarts>>

\* The server that starts reads the last lease of each session in the index. A store that fails
\* leaves the namespace for later. Planted recall_once does not.
Recall ==
    /\ up /\ ~recalled
    /\ \/ /\ faults < Faults /\ faults' = faults + 1
          /\ recalled' = (Bug = "recall_once") /\ UNCHANGED known /\ Idle
       \/ /\ recalled' = TRUE /\ UNCHANGED faults
          /\ IF lease.by = "none" /\ left = 0 THEN UNCHANGED known /\ Idle
             ELSE /\ known' = IF known # "none" THEN known
                              ELSE IF lease.runs THEN "live" ELSE "ended"
                  /\ Wake
    /\ UNCHANGED <<left, turn, lease, alive, up, landed, holders, restarts>>

\* The task ends, or runs once more if a brain was asked for.
Settle == IF again THEN phase' = "opening" /\ again' = FALSE /\ UNCHANGED tasks
          ELSE phase' = "off" /\ tasks' = tasks - 1 /\ UNCHANGED again

\* What a brain that failed leaves. It may have failed before it had a lease, so the server looks
\* again without one. Planted forget_failed trusts the lease to end.
Later(k) == IF k # "none" \/ Bug = "forget_failed" THEN k ELSE "retry"

\* The brain opens the session. Another holder's term sends it away, and the server keeps that
\* term's end, which it may never have heard. Planted forget_held keeps nothing.
Open ==
    /\ up /\ phase = "opening"
    /\ \/ /\ faults < Faults /\ faults' = faults + 1 /\ known' = Later(known)
          /\ Settle /\ UNCHANGED <<lease, alive>>
       \/ /\ lease.runs /\ UNCHANGED <<faults, lease, alive>>
          /\ known' = IF known = "none" /\ Bug # "forget_held" THEN "live" ELSE known
          /\ Settle
       \/ /\ ~lease.runs /\ lease' = [by |-> "server", runs |-> TRUE] /\ alive' = TRUE
          /\ known' = "live" /\ phase' = "serving" /\ UNCHANGED <<faults, tasks, again>>
    /\ UNCHANGED <<left, turn, up, recalled, landed, holders, restarts>>

Serve ==
    /\ up /\ phase = "serving"
    /\ \/ turn /\ turn' = FALSE /\ UNCHANGED left
       \/ ~turn /\ left > 0 /\ left' = left - 1 /\ turn' = TRUE
    /\ Idle /\ UNCHANGED <<lease, alive, known, up, recalled, landed, holders, faults, restarts>>

\* The brain has nothing left and releases. A message that lands before its task ends finds the
\* task running and asks for one more look. Planted early_release leaves an open turn, and
\* keep_entry forgets to drop the entry.
Retire ==
    /\ up /\ phase = "serving" /\ left = 0 /\ (~turn \/ Bug = "early_release")
    /\ lease' = [by |-> "none", runs |-> FALSE] /\ alive' = FALSE /\ phase' = "leaving"
    /\ known' = IF Bug = "keep_entry" THEN "ended" ELSE "none"
    /\ UNCHANGED <<left, turn, tasks, again, up, recalled, landed, holders, faults, restarts>>

Leave ==
    /\ up /\ phase = "leaving" /\ Settle
    /\ UNCHANGED <<left, turn, lease, alive, known, up, recalled, landed, holders, faults,
                   restarts>>

\* A brain fails in the middle: its last row ends the term, or that row fails too and the term
\* lapses.
Fail ==
    /\ up /\ phase = "serving" /\ faults < Faults /\ faults' = faults + 1 /\ alive' = FALSE
    /\ \E written \in BOOLEAN :
        /\ lease' = [lease EXCEPT !.runs = ~written]
        /\ known' = IF written THEN "ended" ELSE known
    /\ Settle /\ UNCHANGED <<left, turn, up, recalled, landed, holders, restarts>>

\* The server dies with all that it remembers, and another starts.
Crash ==
    /\ up /\ restarts < Restarts /\ restarts' = restarts + 1 /\ up' = FALSE
    /\ known' = "none" /\ tasks' = 0 /\ phase' = "off" /\ again' = FALSE
    /\ alive' = (alive /\ lease.by # "server")
    /\ UNCHANGED <<left, turn, lease, recalled, landed, holders, faults>>
Start ==
    /\ ~up /\ up' = TRUE /\ recalled' = ~Recalls
    \* A device that renews through the new server is heard again.
    /\ known' = IF alive /\ lease.by = "device" /\ lease.runs THEN "live" ELSE "none"
    /\ Idle /\ UNCHANGED <<left, turn, lease, alive, landed, holders, faults, restarts>>

Next == \/ Land \/ (\E h \in Others : Take(h)) \/ Work \/ Release \/ Close \/ Die \/ Lapse
        \/ Pass \/ Watch \/ Recall \/ Open \/ Serve \/ Retire \/ Leave \/ Fail \/ Crash \/ Start

\* No fault, no arrival, and no holder's end is owed. A holder that acts works.
Fairness == /\ WF_vars(Work) /\ WF_vars(Lapse) /\ WF_vars(Pass)
            /\ WF_vars(Watch) /\ WF_vars(Recall) /\ WF_vars(Open) /\ WF_vars(Serve)
            /\ WF_vars(Retire) /\ WF_vars(Leave) /\ WF_vars(Start)
Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
TypeOK == /\ left \in 0..Messages /\ turn \in BOOLEAN /\ alive \in BOOLEAN /\ again \in BOOLEAN
          /\ lease \in [by : {"none", "server"} \cup Others, runs : BOOLEAN]
          /\ known \in {"none", "live", "ended", "retry"}
          /\ tasks \in Nat /\ phase \in {"off", "opening", "serving", "leaving"}
          /\ (tasks = 0) = (phase = "off") /\ (~up => tasks = 0 /\ known = "none")
          /\ (phase = "serving" => lease = [by |-> "server", runs |-> TRUE] /\ alive)

\* S1.
OneBrain == tasks <= 1
\* S2. A released session hides nothing: no turn is open.
ReleaseIsDone == lease.by = "none" => ~turn
\* S3.
EveryPromptRuns == <>[](left = 0)
\* S4.
EveryTurnEnds == <>[](~turn)
\* S5. The server keeps an entry only for a term that another process may still run.
RestCostsNothing == <>[](tasks = 0 /\ (known = "none" \/ (lease.runs /\ alive)))

\* Witnesses: each must be violated, which shows the config reaches the path.
\* A prompt lands while the brain that released is on its way out.
WitnessAgain == ~(phase = "leaving" /\ again)
\* A brain finds the lease held by a process that the server never heard.
WitnessUnheard == ~(known = "live" /\ lease.by = "elsewhere")
=============================================================================
