------------------------------- MODULE Offload --------------------------------
(***************************************************************************)
(* `run_on_hand` calls that share one workspace, `there` (src/core/       *)
(* offload.zig and the steps of offload.sh). Each call has a workspace of *)
(* its own, `here`, with the same files at first. One action is one       *)
(* change that a crash can leave behind.                                  *)
(*                                                                         *)
(* A call snapshots `here`. It then takes the lock, checks `there` for    *)
(* changes that no call made (Check), marks the workspace (Mark), writes  *)
(* its files one at a time (Write), records them (Ref), runs its command  *)
(* (Run), takes what it left (Take), clears the mark (Unmark) and lets go *)
(* (Release). Its changes then land in `here`, path by path (Land).       *)
(*                                                                         *)
(* The host may kill a call at any step. `Lock.tla` checks the lock, so   *)
(* here the lock of a dead call frees itself. The user may edit `here`    *)
(* while the call is out, and `there` while no call holds it.             *)
(*                                                                         *)
(* Each planted defect is selected by one Bug constant, named after the   *)
(* law's mutation in the chapter.                                          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS Calls, MaxKills, Bug

Bugs == {"none", "skip_check", "skip_mark", "skip_write", "unmark_early", "land_over", "land_part"}

ASSUME /\ MaxKills \in Nat /\ Bug \in Bugs

None == "none"
Paths == {"p", "q"}
\* A file's content: the first commit's, a call's, the user's edit here or the one there.
Contents == {"base", "mine", "own"} \cup Calls
Trees == [Paths -> Contents]
Base == [x \in Paths |-> "base"]
Steps == {"snap", "lock", "check", "mark", "write", "ref", "run", "take", "unmark", "release",
          "land", "done", "refused", "dead"}

VARIABLES
    pc,
    here,     \* each call's own workspace
    tree,     \* what the call copied
    saw,      \* the files its command ran on
    result,   \* what the command left
    runs,
    edited,   \* the path that the user edited in `here` while the call was out
    there,
    todo,     \* the paths that the holder has not written
    holder,
    synced,   \* the files that the last call recorded, or none before the first
    marked,   \* a call began to write and has not finished
    own,      \* the path that the user edited in `there`
    kills

vars == <<pc, here, tree, saw, result, runs, edited, there, todo, holder, synced, marked, own,
          kills>>

TypeOK ==
    /\ pc \in [Calls -> Steps]
    /\ here \in [Calls -> Trees]
    /\ tree \in [Calls -> Trees]
    /\ saw \in [Calls -> Trees \cup {<<>>}]
    /\ result \in [Calls -> Trees]
    /\ runs \in [Calls -> 0..2]
    /\ edited \in [Calls -> Paths \cup {None}]
    /\ there \in Trees
    /\ todo \subseteq Paths
    /\ holder \in Calls \cup {None}
    /\ synced \in Trees
    /\ marked \in BOOLEAN
    /\ own \in Paths \cup {None}
    /\ kills \in 0..MaxKills

Init ==
    /\ pc = [c \in Calls |-> "snap"]
    /\ here = [c \in Calls |-> Base]
    /\ tree = [c \in Calls |-> Base]
    /\ saw = [c \in Calls |-> <<>>]
    /\ result = [c \in Calls |-> Base]
    /\ runs = [c \in Calls |-> 0]
    /\ edited = [c \in Calls |-> None]
    /\ there = Base
    /\ todo = {}
    /\ holder = None
    /\ synced = Base
    /\ marked = FALSE
    /\ own = None
    /\ kills = 0

Goto(c, step) == pc' = [pc EXCEPT ![c] = step]

\* The call's own workspace may already differ: it holds `mine` at p in one of two runs.
Snap(c) ==
    /\ pc[c] = "snap"
    /\ \E start \in {Base, [Base EXCEPT !["p"] = "mine"]} :
          /\ here' = [here EXCEPT ![c] = start]
          /\ tree' = [tree EXCEPT ![c] = start]
    /\ Goto(c, "lock")
    /\ UNCHANGED <<saw, result, runs, edited, there, todo, holder, synced, marked, own, kills>>

Lock(c) ==
    /\ pc[c] = "lock"
    /\ holder = None
    /\ holder' = c
    /\ Goto(c, "check")
    /\ UNCHANGED <<here, tree, saw, result, runs, edited, there, todo, synced, marked, own, kills>>

\* A workspace that no cut call marked must hold what the last call recorded.
Check(c) ==
    /\ pc[c] = "check"
    /\ IF ~marked /\ there /= synced /\ Bug /= "skip_check"
          THEN Goto(c, "refused") /\ holder' = None
          ELSE Goto(c, "mark") /\ UNCHANGED holder
    /\ UNCHANGED <<here, tree, saw, result, runs, edited, there, todo, synced, marked, own, kills>>

Mark(c) ==
    /\ pc[c] = "mark"
    /\ marked' = (Bug /= "skip_mark")
    /\ todo' = IF Bug = "skip_write" THEN {} ELSE Paths
    /\ Goto(c, "write")
    /\ UNCHANGED <<here, tree, saw, result, runs, edited, there, holder, synced, own, kills>>

Write(c) ==
    /\ pc[c] = "write"
    /\ IF todo = {}
          THEN Goto(c, "ref") /\ UNCHANGED <<there, todo>>
          ELSE \E x \in todo :
                  /\ there' = [there EXCEPT ![x] = tree[c][x]]
                  /\ todo' = todo \ {x}
                  /\ UNCHANGED pc
    /\ UNCHANGED <<here, tree, saw, result, runs, edited, holder, synced, marked, own, kills>>

Ref(c) ==
    /\ pc[c] = "ref"
    /\ synced' = tree[c]
    /\ marked' = (marked /\ Bug /= "unmark_early")
    /\ Goto(c, "run")
    /\ UNCHANGED <<here, tree, saw, result, runs, edited, there, todo, holder, own, kills>>

\* The command writes one path or both.
Run(c) ==
    /\ pc[c] = "run"
    /\ runs' = [runs EXCEPT ![c] = @ + 1]
    /\ saw' = [saw EXCEPT ![c] = there]
    /\ \E W \in {{"p"}, Paths} : there' = [x \in Paths |-> IF x \in W THEN c ELSE there[x]]
    /\ Goto(c, "take")
    /\ UNCHANGED <<here, tree, result, edited, todo, holder, synced, marked, own, kills>>

Take(c) ==
    /\ pc[c] = "take"
    /\ result' = [result EXCEPT ![c] = there]
    /\ synced' = there
    /\ Goto(c, "unmark")
    /\ UNCHANGED <<here, tree, saw, runs, edited, there, todo, holder, marked, own, kills>>

Unmark(c) ==
    /\ pc[c] = "unmark"
    /\ marked' = FALSE
    /\ Goto(c, "release")
    /\ UNCHANGED <<here, tree, saw, result, runs, edited, there, todo, holder, synced, own, kills>>

Release(c) ==
    /\ pc[c] = "release"
    /\ holder' = None
    /\ Goto(c, "land")
    /\ UNCHANGED <<here, tree, saw, result, runs, edited, there, todo, synced, marked, own, kills>>

\* A path that changed here too keeps its version, and the others take the command's.
Land(c) ==
    /\ pc[c] = "land"
    /\ here' = [here EXCEPT ![c] = [x \in Paths |->
          IF result[c][x] = tree[c][x] THEN here[c][x]
          ELSE IF here[c][x] /= tree[c][x] /\ Bug /= "land_over" THEN here[c][x]
          ELSE IF Bug = "land_part" /\ edited[c] /= None THEN here[c][x]
          ELSE result[c][x]]]
    /\ Goto(c, "done")
    /\ UNCHANGED <<tree, saw, result, runs, edited, there, todo, holder, synced, marked, own, kills>>

EditHere(c) ==
    /\ pc[c] \notin {"snap", "done", "refused", "dead"}
    /\ edited[c] = None
    /\ \E x \in Paths :
          /\ here[c][x] = "base"
          /\ here' = [here EXCEPT ![c][x] = "mine"]
          /\ edited' = [edited EXCEPT ![c] = x]
    /\ UNCHANGED <<pc, tree, saw, result, runs, there, todo, holder, synced, marked, own, kills>>

\* The user edits `there` while no call holds it and none left it half written.
EditThere ==
    /\ holder = None
    /\ ~marked
    /\ own = None
    /\ \E x \in Paths :
          /\ there' = [there EXCEPT ![x] = "own"]
          /\ own' = x
    /\ UNCHANGED <<pc, here, tree, saw, result, runs, edited, todo, holder, synced, marked, kills>>

Kill(c) ==
    /\ pc[c] \notin {"done", "refused", "dead"}
    /\ kills < MaxKills
    /\ kills' = kills + 1
    /\ Goto(c, "dead")
    /\ holder' = IF holder = c THEN None ELSE holder
    /\ UNCHANGED <<here, tree, saw, result, runs, edited, there, todo, synced, marked, own>>

Move(c) == Snap(c) \/ Lock(c) \/ Check(c) \/ Mark(c) \/ Write(c) \/ Ref(c) \/ Run(c) \/ Take(c)
           \/ Unmark(c) \/ Release(c) \/ Land(c)

Next == EditThere \/ \E c \in Calls : Move(c) \/ EditHere(c) \/ Kill(c)

Spec == Init /\ [][Next]_vars /\ \A c \in Calls : SF_vars(Move(c))

\* O2: every call that lives ends.
Served == \A c \in Calls : <>(pc[c] \in {"done", "refused", "dead"})

\* O3: a workspace that a dead call left half written takes the next call.
NotBlocked == \A c \in Calls : pc[c] = "refused" => own /= None

\* O4: a command runs at most once, on the files that its call copied.
RightFiles == \A c \in Calls : runs[c] <= 1 /\ (runs[c] = 1 => saw[c] = tree[c])

\* O5: a call never overwrites the user's change of its workspace.
OwnKept == own /= None => there[own] = "own"

\* O6: a path that changed here keeps its version, and every other change of the command lands.
Landed == \A c \in Calls :
    /\ edited[c] /= None => here[c][edited[c]] = "mine"
    /\ pc[c] = "done" => \A x \in Paths \ {edited[c]} : here[c][x] = result[c][x]

WitnessHalfWritten == \A c \in Calls : ~(pc[c] = "done" /\ kills > 0 /\ own = None
                                         /\ \E d \in Calls : pc[d] = "dead" /\ saw[d] /= <<>>)
WitnessRefused == \A c \in Calls : pc[c] /= "refused"
WitnessKept == \A c \in Calls : ~(pc[c] = "done" /\ edited[c] /= None
                                  /\ result[c][edited[c]] = c)
=============================================================================
