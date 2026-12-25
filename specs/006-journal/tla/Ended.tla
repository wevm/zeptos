------------------------------- MODULE Ended -------------------------------
(***************************************************************************)
(* The end of each turn in two stores that share no transaction: the       *)
(* finished record in the journal, then the end event in the event log.    *)
(* Journal.tla ends a turn at its record. Here a process may die between   *)
(* the two, and an append it sent may still land after its death.          *)
(*                                                                         *)
(* The next process reads both, and reports the last turn that only the    *)
(* journal ended. A checkpoint drops the records of earlier turns. An      *)
(* append names the row it expects, and a store refuses any other. Bug     *)
(* selects one planted defect, and check.tsv names the law that must       *)
(* catch it.                                                               *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    Turns,   \* the turns that the session runs
    Crashes, \* how many times a process dies
    Bug

Bugs == {"none", "no_report", "report_every", "record_early", "unfenced"}
ASSUME Turns \in Nat /\ Crashes \in Nat /\ Bug \in Bugs

VARIABLES
    finished, \* the last turn whose finished record the journal holds
    kept,     \* the turns whose records no checkpoint dropped
    begun,    \* the last turn that the journal holds a record of
    log,      \* the turns that the event log ended, in order
    up,       \* a process runs the session
    rows,     \* the rows of the log as this process counts them
    owed,     \* the turn whose end the process must still store, 0 for none
    mine,     \* its append of that end is on its way
    dead,     \* appends of dead processes on their way, each as its turn and the row it expects
    crashes
vars == <<finished, kept, begun, log, up, rows, owed, mine, dead, crashes>>

Init == /\ finished = 0 /\ kept = {} /\ begun = 0 /\ log = <<>> /\ up = TRUE /\ rows = 0
        /\ owed = 0 /\ mine = FALSE /\ dead = {} /\ crashes = 0

Logged(t) == \E i \in 1..Len(log) : log[i] = t
Ready == owed = 0 \/ Bug = "record_early"

\* The first record of the next turn, or a checkpoint before it, which drops the earlier turns. It
\* waits until the log holds the end before it. Planted record_early does not wait.
Begin ==
    /\ up /\ begun = finished /\ begun < Turns /\ Ready
    /\ begun' = begun + 1 /\ \E drop \in BOOLEAN : kept' = IF drop THEN {} ELSE kept
    /\ UNCHANGED <<finished, log, up, rows, owed, mine, dead, crashes>>

\* The turn ends in the journal. The process owes the log its end.
Finish ==
    /\ up /\ begun = finished + 1 /\ Ready /\ ~mine
    /\ finished' = begun /\ kept' = kept \cup {begun} /\ owed' = begun
    /\ UNCHANGED <<begun, log, up, rows, mine, dead, crashes>>

Send == /\ up /\ owed # 0 /\ ~mine /\ mine' = TRUE
        /\ UNCHANGED <<finished, kept, begun, log, up, rows, owed, dead, crashes>>

\* The process's own append lands, or conflicts with a row it has not read. A process that reads a
\* conflict stops. Planted unfenced lets each append land at any row.
Land ==
    /\ up /\ mine /\ mine' = FALSE
    /\ IF rows = Len(log) \/ Bug = "unfenced"
       THEN log' = Append(log, owed) /\ rows' = rows + 1 /\ owed' = 0 /\ up' = up
       ELSE up' = FALSE /\ owed' = 0 /\ UNCHANGED <<log, rows>>
    /\ UNCHANGED <<finished, kept, begun, dead, crashes>>

\* An append of a process that died lands late, or conflicts.
LandDead ==
    /\ \E d \in dead :
        /\ dead' = dead \ {d}
        /\ log' = IF d.row = Len(log) \/ Bug = "unfenced" THEN Append(log, d.turn) ELSE log
    /\ UNCHANGED <<finished, kept, begun, up, rows, owed, mine, crashes>>

\* The process dies. What it sent may still land.
Crash == /\ up /\ crashes < Crashes /\ crashes' = crashes + 1 /\ up' = FALSE
         /\ dead' = IF mine THEN dead \cup {[turn |-> owed, row |-> rows]} ELSE dead
         /\ owed' = 0 /\ mine' = FALSE
         /\ UNCHANGED <<finished, kept, begun, log, rows>>

\* A new process reads the log, and owes the end of the last finished turn if the log lacks it.
\* Planted no_report owes nothing, and planted report_every does not look in the log.
Open ==
    /\ ~up /\ up' = TRUE /\ rows' = Len(log)
    /\ owed' = IF /\ finished \in kept /\ Bug # "no_report"
                  /\ (~Logged(finished) \/ Bug = "report_every")
               THEN finished ELSE 0
    /\ UNCHANGED <<finished, kept, begun, log, mine, dead, crashes>>

Next == Begin \/ Finish \/ Send \/ Land \/ LandDead \/ Crash \/ Open
Spec == Init /\ [][Next]_vars /\ WF_vars(Begin) /\ WF_vars(Finish) /\ WF_vars(Send)
             /\ WF_vars(Land) /\ WF_vars(LandDead) /\ WF_vars(Open)

-----------------------------------------------------------------------------
TypeOK == /\ finished \in 0..Turns /\ begun \in finished..(finished + 1) /\ kept \subseteq 1..Turns
          /\ owed \in 0..Turns /\ rows <= Len(log) /\ crashes \in 0..Crashes

\* J17. The log ends each turn at most once, in turn order, and none that the journal did not end.
EndsInOrder ==
    /\ \A i \in 1..Len(log) : log[i] <= finished
    /\ \A i \in 1..(Len(log) - 1) : log[i] < log[i + 1]
\* J17. A turn whose end the log lacks is the last one, and the journal still holds its records.
EndRecoverable == \A t \in 1..finished : Logged(t) \/ (t = finished /\ t \in kept)
\* J17. The log ends every turn that the journal finished.
EveryEndLogged == <>[](\A t \in 1..Turns : Logged(t))

\* Witness: a process died between the two stores, and the next one stored the end.
WitnessReported == ~(crashes > 0 /\ up /\ finished = Turns /\ owed = finished /\ ~Logged(finished))
\* Witness: a dead process's append landed after the next one read the log.
WitnessLate == ~(up /\ rows < Len(log))
=============================================================================
