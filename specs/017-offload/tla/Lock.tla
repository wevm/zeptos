--------------------------------- MODULE Lock ---------------------------------
(***************************************************************************)
(* The lock of a workspace that takes `run_on_hand` calls (`lock` in       *)
(* src/core/offload.sh). Each call is a shell process that may die at any *)
(* step, and only files join the calls. One action is one command of the  *)
(* script.                                                                 *)
(*                                                                         *)
(* `lock` names the call that holds the workspace. A call that finds the  *)
(* lock of a dead one links itself as that call's heir (Link). The heir   *)
(* checks that the lock still names the dead call it read first (Recheck) *)
(* and renames its own file over it (Replace). A dead heir has an heir    *)
(* too, so a call follows the heirs to the last one (Follow).             *)
(*                                                                         *)
(* A key names one call and a start time names one process, so a dead     *)
(* call never reads as alive. Each planted defect is selected by one Bug  *)
(* constant, named after the law's mutation in the chapter.               *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS Calls, MaxKills, Bug

Bugs == {"none", "take_away", "skip_recheck", "stop_at_heir", "clean_first"}

ASSUME /\ MaxKills \in Nat /\ Bug \in Bugs

None == "none"
Steps == {"try", "read", "judge", "link", "follow", "recheck", "back", "replace", "clean",
          "hold", "done", "dead", "take", "putback"}

VARIABLES
    pc,      \* each call's next command
    lock,    \* the call that `lock` names
    heir,    \* the call that each call's `heir` file names
    first,   \* the call that the lock named when the call read it
    held,    \* the call whose process it looks at
    passed,  \* the calls whose heir files it found on its way
    kills

vars == <<pc, lock, heir, first, held, passed, kills>>

TypeOK ==
    /\ pc \in [Calls -> Steps]
    /\ lock \in Calls \cup {None}
    /\ heir \in [Calls -> Calls \cup {None}]
    /\ first \in [Calls -> Calls \cup {None}]
    /\ held \in [Calls -> Calls \cup {None}]
    /\ passed \in [Calls -> SUBSET Calls]
    /\ kills \in 0..MaxKills

Init ==
    /\ pc = [c \in Calls |-> "try"]
    /\ lock = None
    /\ heir = [c \in Calls |-> None]
    /\ first = [c \in Calls |-> None]
    /\ held = [c \in Calls |-> None]
    /\ passed = [c \in Calls |-> {}]
    /\ kills = 0

Goto(c, step) == pc' = [pc EXCEPT ![c] = step]
Ended(c) == pc[c] \in {"done", "dead"}

\* `ln "$call.lock" "$dir/lock"`
Try(c) ==
    /\ pc[c] = "try"
    /\ IF lock = None
          THEN lock' = c /\ Goto(c, "hold")
          ELSE Goto(c, "read") /\ UNCHANGED lock
    /\ UNCHANGED <<heir, first, held, passed, kills>>

Read(c) ==
    /\ pc[c] = "read"
    /\ first' = [first EXCEPT ![c] = lock]
    /\ held' = [held EXCEPT ![c] = lock]
    /\ passed' = [passed EXCEPT ![c] = {}]
    /\ Goto(c, IF lock = None THEN "try" ELSE "judge")
    /\ UNCHANGED <<lock, heir, kills>>

\* `dead "$held"`. A live call holds the workspace or will replace the lock, so this one waits.
Judge(c) ==
    /\ pc[c] = "judge"
    /\ Goto(c, IF ~Ended(held[c]) THEN "try"
               ELSE IF Bug = "take_away" THEN "take"
               ELSE "link")
    /\ UNCHANGED <<lock, heir, first, held, passed, kills>>

\* `ln "$call.lock" "$dir/$heir.heir"`: one call at most becomes the heir.
Link(c) ==
    /\ pc[c] = "link"
    /\ passed' = [passed EXCEPT ![c] = @ \cup {held[c]}]
    /\ IF heir[held[c]] = None
          THEN /\ heir' = [heir EXCEPT ![held[c]] = c]
               /\ Goto(c, IF Bug = "skip_recheck" THEN "replace"
                          ELSE IF Bug = "clean_first" THEN "clean"
                          ELSE "recheck")
          ELSE Goto(c, "follow") /\ UNCHANGED heir
    /\ UNCHANGED <<lock, first, held, kills>>

Follow(c) ==
    /\ pc[c] = "follow"
    /\ held' = [held EXCEPT ![c] = heir[held[c]]]
    /\ Goto(c, IF heir[held[c]] = None \/ Bug = "stop_at_heir" THEN "try" ELSE "judge")
    /\ UNCHANGED <<lock, heir, first, passed, kills>>

Recheck(c) ==
    /\ pc[c] = "recheck"
    /\ Goto(c, IF lock = first[c] THEN "replace" ELSE "back")
    /\ UNCHANGED <<lock, heir, first, held, passed, kills>>

Back(c) ==
    /\ pc[c] = "back"
    /\ heir' = [heir EXCEPT ![held[c]] = None]
    /\ Goto(c, "try")
    /\ UNCHANGED <<lock, first, held, passed, kills>>

\* `mv -f "$call.next" "$dir/lock"`: a rename replaces the file in one step.
Replace(c) ==
    /\ pc[c] = "replace"
    /\ lock' = c
    /\ Goto(c, IF passed[c] = {} THEN "hold" ELSE "clean")
    /\ UNCHANGED <<heir, first, held, passed, kills>>

\* The dead calls' heir files go one at a time.
Clean(c) ==
    /\ pc[c] = "clean"
    /\ \E d \in passed[c] :
          /\ heir' = [heir EXCEPT ![d] = None]
          /\ passed' = [passed EXCEPT ![c] = @ \ {d}]
          /\ Goto(c, IF passed[c] /= {d} THEN "clean"
                     ELSE IF Bug = "clean_first" THEN "replace"
                     ELSE "hold")
    /\ UNCHANGED <<lock, first, held, kills>>

\* The earlier script: rename the dead lock away, and put back a live one taken by mistake.
Take(c) ==
    /\ pc[c] = "take"
    /\ lock' = None
    /\ held' = [held EXCEPT ![c] = lock]
    /\ Goto(c, IF lock \in {None, held[c]} THEN "try" ELSE "putback")
    /\ UNCHANGED <<heir, first, passed, kills>>

PutBack(c) ==
    /\ pc[c] = "putback"
    /\ lock' = IF lock = None THEN held[c] ELSE lock
    /\ Goto(c, "try")
    /\ UNCHANGED <<heir, first, held, passed, kills>>

\* The step ends and its exit removes the lock.
Release(c) ==
    /\ pc[c] = "hold"
    /\ lock' = None
    /\ Goto(c, "done")
    /\ UNCHANGED <<heir, first, held, passed, kills>>

Kill(c) ==
    /\ ~Ended(c)
    /\ kills < MaxKills
    /\ kills' = kills + 1
    /\ Goto(c, "dead")
    /\ UNCHANGED <<lock, heir, first, held, passed>>

Move(c) == Try(c) \/ Read(c) \/ Judge(c) \/ Link(c) \/ Follow(c) \/ Recheck(c) \/ Back(c)
           \/ Replace(c) \/ Clean(c) \/ Take(c) \/ PutBack(c) \/ Release(c)

Next == \E c \in Calls : Move(c) \/ Kill(c)

Spec == Init /\ [][Next]_vars /\ \A c \in Calls : WF_vars(Move(c))

Holds(c) == pc[c] = "hold" \/ (pc[c] = "clean" /\ Bug /= "clean_first")

\* O1: one call at a time holds the workspace, since the lock names each one that does.
OneHolder == \A c \in Calls : Holds(c) => lock = c

\* O2: every call that lives gets the workspace, whichever calls died before it.
Served == \A c \in Calls : <>(Ended(c))

WitnessHeirOfHeir == \A c \in Calls : ~(pc[c] = "hold" /\ kills >= 2 /\ first[c] /= None
                                        /\ held[c] /= first[c])
WitnessLateHeir == \A c \in Calls : pc[c] /= "back"
=============================================================================
