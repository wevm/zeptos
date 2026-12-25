------------------------------- MODULE Delegate -------------------------------
(***************************************************************************)
(* One command the brain's Zembed sandbox delegates to a hand (the         *)
(* `delegate` core) and its world: the journal, the hand, the sandbox's   *)
(* files, and crashes of the brain at any point.                           *)
(*                                                                         *)
(* A cell's pass writes the call with its base, the sandbox's files as    *)
(* they stand (Base). The journal stores the call's intent, which carries *)
(* the cell's checkpoint, and the brain sends the call (Intent). The hand *)
(* runs it once and replies, and the brain may die before or after it    *)
(* hears (Run). The journal stores the result (Save). The cell reads the  *)
(* answer, and Zembed's `fs.apply` lands the hand's changes against the   *)
(* base, all or none (Land, Zembed D3 and D4). The cell may edit `keep`,  *)
(* a file of the base, once the call is out (Edit), and a later nested    *)
(* intent may store a newer checkpoint (Mark).                             *)
(*                                                                         *)
(* A crash restores the files of the latest stored checkpoint. A call     *)
(* with no intent starts again from its pass. One with an intent and no   *)
(* result ends interrupted, and the cell reads unknown (specs/006-journal J4,  *)
(* J10). One with a result lands again from the log, unless the newer     *)
(* checkpoint already holds its landing. The hand outlives the brain, so  *)
(* a call sent before a crash still runs.                                  *)
(*                                                                         *)
(* The cell deleted a file of the mount before the call. The command       *)
(* starts without it, so its changes must name the deletion (Land).        *)
(*                                                                         *)
(* `Touch` says whether the command also writes `keep`. Each planted      *)
(* defect is selected by one Bug constant, named after the law's mutation *)
(* in specs/012-delegate/README.md.                                             *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS Touch, MaxCrash, Bug

Bugs == {"none", "resend", "ack_unsaved", "partial", "rebase", "stall_thaw", "show_seed"}

ASSUME /\ Touch \in BOOLEAN /\ MaxCrash \in 0..3 /\ Bug \in Bugs

Phases == {"idle", "based", "sent", "ran", "saved", "landed", "unknown", "stuck"}
Outcomes == {"none", "ok", "conflict", "unknown"}
Records == {"none", "intent", "result", "interrupted"}
Keeps == {"base", "newer", "hand"}
Files == [keep : Keeps, seed : BOOLEAN, edited : BOOLEAN, hand : BOOLEAN, settled : BOOLEAN,
          outcome : Outcomes]

VARIABLES
    phase,      \* the brain's phase of the call
    outcome,    \* what the cell read
    stored,     \* the journal's records of the call
    runs,       \* how often the hand ran the command
    inflight,   \* the hand holds the request and has not run it
    files,      \* the sandbox: `keep`, whether the cell edited it, whether a file of the mount
                \* that the cell deleted shows, the hand's file, the call
    snap,       \* the files of the latest stored checkpoint
    crashes

vars == <<phase, outcome, stored, runs, inflight, files, snap, crashes>>

Initial == [keep |-> "base", seed |-> FALSE, edited |-> FALSE, hand |-> FALSE, settled |-> FALSE,
            outcome |-> "none"]

TypeOK ==
    /\ phase \in Phases
    /\ outcome \in Outcomes
    /\ stored \in Records
    /\ runs \in 0..3
    /\ inflight \in BOOLEAN
    /\ files \in Files
    /\ snap \in Files
    /\ crashes \in 0..MaxCrash

Init ==
    /\ phase = "idle"
    /\ outcome = "none"
    /\ stored = "none"
    /\ runs = 0
    /\ inflight = FALSE
    /\ files = Initial
    /\ snap = Initial
    /\ crashes = 0

\* The cell stops on the call, and the pass writes it with the files as its base.
Base ==
    /\ phase = "idle"
    /\ phase' = "based"
    /\ UNCHANGED <<outcome, stored, runs, inflight, files, snap, crashes>>

\* The journal stores the intent with the cell's checkpoint, then the brain sends the call.
Intent ==
    /\ phase = "based"
    /\ phase' = "sent"
    /\ stored' = "intent"
    /\ snap' = files
    /\ inflight' = TRUE
    /\ UNCHANGED <<outcome, runs, files, crashes>>

\* The hand runs the request. Its reply reaches only a brain still waiting for it.
Run ==
    /\ inflight
    /\ inflight' = FALSE
    /\ runs' = runs + 1
    /\ phase' = IF phase = "sent" THEN "ran" ELSE phase
    /\ UNCHANGED <<outcome, stored, files, snap, crashes>>

Save ==
    /\ phase = "ran"
    /\ phase' = "saved"
    /\ stored' = "result"
    /\ UNCHANGED <<outcome, runs, inflight, files, snap, crashes>>

\* The cell edits `keep` after the base, while it runs on.
Edit ==
    /\ phase \in {"sent", "ran", "saved", "landed", "unknown"}
    /\ ~files.edited
    /\ files' = [files EXCEPT !.keep = "newer", !.edited = TRUE]
    /\ UNCHANGED <<phase, outcome, stored, runs, inflight, snap, crashes>>

\* A later nested intent stores a newer checkpoint.
Mark ==
    /\ phase \in {"sent", "ran", "saved", "landed", "unknown"}
    /\ snap /= files
    /\ snap' = files
    /\ UNCHANGED <<phase, outcome, stored, runs, inflight, files, crashes>>

\* The cell reads the answer, and `fs.apply` lands the changes against the base: a path the
\* command left as the base keeps the cell's newer edit, and a path both changed refuses all.
Conflicts == Touch /\ files.keep /= "base"

Land ==
    /\ \/ phase = "saved"
       \/ Bug = "ack_unsaved" /\ phase = "ran"
    /\ phase' = "landed"
    /\ IF Conflicts /\ Bug /= "rebase"
          THEN /\ outcome' = "conflict"
               /\ files' = [files EXCEPT !.hand = (Bug = "partial"), !.settled = TRUE,
                                         !.outcome = "conflict"]
          ELSE /\ outcome' = "ok"
               /\ files' = [files EXCEPT !.hand = TRUE, !.settled = TRUE, !.outcome = "ok",
                                         !.seed = Bug = "show_seed",
                                         !.keep = IF Touch \/ Bug = "rebase" THEN "hand"
                                                  ELSE files.keep]
    /\ UNCHANGED <<stored, runs, inflight, snap, crashes>>

\* A restart: the files of the latest checkpoint, and the call's place from its records.
Crash ==
    /\ crashes < MaxCrash
    /\ phase /= "stuck"
    /\ crashes' = crashes + 1
    /\ files' = snap
    /\ CASE stored = "none" ->
              /\ phase' = "idle"
              /\ outcome' = "none"
              /\ UNCHANGED stored
         [] stored = "intent" /\ Bug = "resend" ->
              /\ phase' = "based"
              /\ outcome' = "none"
              /\ UNCHANGED stored
         [] stored \in {"intent", "interrupted"} ->
              /\ phase' = "unknown"
              /\ outcome' = "unknown"
              /\ stored' = "interrupted"
         [] snap.settled ->
              /\ phase' = "landed"
              /\ outcome' = snap.outcome
              /\ UNCHANGED stored
         [] Bug = "stall_thaw" /\ snap.edited ->
              /\ phase' = "stuck"
              /\ outcome' = "none"
              /\ UNCHANGED stored
         [] OTHER ->
              /\ phase' = "saved"
              /\ outcome' = "none"
              /\ UNCHANGED stored
    /\ UNCHANGED <<runs, inflight, snap>>

Next == Base \/ Intent \/ Run \/ Save \/ Edit \/ Mark \/ Land \/ Crash

\* The brain and the hand act. A stuck call has no step left, which `Settles` reports.
Fairness == WF_vars(Base) /\ WF_vars(Intent) /\ WF_vars(Run) /\ WF_vars(Save) /\ WF_vars(Land)

Spec == Init /\ [][Next]_vars /\ Fairness

\* G1: the command runs at most once, across every crash.
Once == runs <= 1

\* G2: the cell reads an outcome only once the journal holds it: a result, or the interrupted
\* record that a restart stores first.
SavedFirst ==
    /\ outcome \in {"ok", "conflict"} => stored = "result"
    /\ outcome = "unknown" => stored = "interrupted"

\* G3: the hand's changes are in the sandbox exactly when the cell read success.
Whole == files.hand <=> outcome = "ok"

\* G4: the cell's edit after the base survives every landing.
NewerKept == files.edited => files.keep = "newer"

\* G6: a file of the mount that the cell deleted before the call stays deleted, although the
\* command, which never saw it, left nothing at its path.
BaseKept == ~files.seed

\* G5: every call ends: the cell reads an outcome.
Settles == <>(phase \in {"landed", "unknown"})

\* Witnesses that the design config reaches each case.
WitnessConflict == outcome /= "conflict"
WitnessRelanded == ~(crashes > 0 /\ stored = "result" /\ phase = "landed" /\ ~snap.settled)
WitnessUnknownRan == ~(outcome = "unknown" /\ runs = 1)
=============================================================================
