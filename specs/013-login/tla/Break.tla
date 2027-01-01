------------------------------- MODULE Break -------------------------------
(***************************************************************************)
(* The lock file of a shared login at the grain of its file calls          *)
(* (`takeLock`, `breakStale`, `owns` and `unlock` in `bindings/zig/host/login.zig`, *)
(* and the same steps in TypeScript and Swift). Login.tla breaks a stale   *)
(* lock and takes it in one step. Here a waiter reads the lock's age,      *)
(* renames the file aside, reads the age of what it moved, and links a     *)
(* fresh one back or deletes a stale one, each in a step of its own.       *)
(*                                                                         *)
(* A holder died and left a stale lock, or it sleeps inside `unlock`, past *)
(* its look at the lock file, until its lease is over. Native processes also hold a       *)
(* `flock` from before they look at the lock file until they let it go,    *)
(* which the kernel ends with the process and nobody can break. Node and   *)
(* Swift processes hold only the lock file. No waiter is paused, so no     *)
(* lock of a waiter goes stale, and G6 allows no two of them at the issuer *)
(* at once. Bug selects one planted defect, and check.tsv names the law    *)
(* that must catch it.                                                     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    P,       \* waiters
    Native,  \* the waiters that take the `flock` first
    Frozen,  \* the dead holder is a native process that only sleeps, so its `flock` stands
    Wakes,   \* that holder wakes and lets its lock go
    Bug

Bugs == {"none", "keep_moved", "delete_fresh", "break_fresh", "delete_by_name"}
ASSUME /\ P \in 1..4 /\ Native \subseteq 1..P /\ Frozen \in BOOLEAN /\ Bug \in Bugs
       /\ Wakes \in BOOLEAN

Procs == 1..P
Dead == 0
None == 99

VARIABLES
    file,   \* whose token the lock file holds: Dead for the stale one, or None
    aside,  \* [0..P -> ...] the file each process renamed aside, or None. 0 is the first holder
    flock,  \* the native process that holds the `flock`, Dead for the frozen one, or None
    pc,
    holder, \* the first holder: "asleep", "judging", or "gone"
    spent,  \* how often a process redeemed the refresh token that was saved at the start
    moved   \* a waiter renamed a fresh lock aside (history)
vars == <<file, aside, flock, pc, holder, spent, moved>>

Pcs == {"start", "waiting", "moving", "judging", "locked", "posting", "saved", "leaving", "end",
        "timeout"}

Init == /\ file = Dead /\ aside = [p \in 0..P |-> None]
        /\ flock = IF Frozen THEN Dead ELSE None
        /\ pc = [p \in Procs |-> IF p \in Native THEN "start" ELSE "waiting"]
        /\ holder = IF Wakes THEN "asleep" ELSE "gone"
        /\ spent = 0 /\ moved = FALSE

\* A native process takes the `flock`, or gives up after 30 s while a live process keeps it.
Flock(p) ==
    /\ pc[p] = "start"
    /\ \/ flock = None /\ flock' = p /\ pc' = [pc EXCEPT ![p] = "waiting"]
       \/ flock # None /\ pc' = [pc EXCEPT ![p] = "timeout"] /\ UNCHANGED flock
    /\ UNCHANGED <<file, aside, spent, moved, holder>>

Create(p) ==
    /\ pc[p] = "waiting" /\ file = None
    /\ file' = p /\ pc' = [pc EXCEPT ![p] = "locked"]
    /\ UNCHANGED <<aside, flock, spent, moved, holder>>

\* The waiter finds the lock older than its lease. Planted break_fresh reads no age.
Stat(p) ==
    /\ pc[p] = "waiting" /\ (file = Dead \/ (Bug = "break_fresh" /\ file # None))
    /\ pc' = [pc EXCEPT ![p] = "moving"]
    /\ UNCHANGED <<file, aside, flock, spent, moved, holder>>

\* The waiter renames whatever has the lock's name now.
Move(p) ==
    /\ pc[p] = "moving"
    /\ IF file = None
       THEN pc' = [pc EXCEPT ![p] = "waiting"] /\ UNCHANGED <<file, aside, moved>>
       ELSE /\ aside' = [aside EXCEPT ![p] = file] /\ file' = None
            /\ moved' = (moved \/ file # Dead) /\ pc' = [pc EXCEPT ![p] = "judging"]
    /\ UNCHANGED <<flock, spent, holder>>

\* It links a fresh lock back, which fails once another waiter created one, and deletes its own
\* name for the file. Planted delete_fresh links nothing back, and keep_moved links the stale
\* one back too.
Judge(p) ==
    /\ pc[p] = "judging" /\ pc' = [pc EXCEPT ![p] = "waiting"]
    /\ LET back == \/ aside[p] # Dead /\ Bug # "delete_fresh"
                   \/ Bug = "keep_moved"
       IN file' = IF back /\ file = None THEN aside[p] ELSE file
    /\ aside' = [aside EXCEPT ![p] = None] /\ UNCHANGED <<flock, spent, moved, holder>>

\* The holder reads the saved login. It adopts one that another process rotated, and otherwise
\* checks that the lock still names it and goes to the issuer, or ends without the issuer.
Check(p) ==
    /\ pc[p] = "locked"
    /\ pc' = [pc EXCEPT ![p] = IF spent = 0 /\ file = p THEN "posting" ELSE "saved"]
    /\ UNCHANGED <<file, aside, flock, spent, moved, holder>>
Redeem(p) ==
    /\ pc[p] = "posting" /\ spent' = spent + 1 /\ pc' = [pc EXCEPT ![p] = "saved"]
    /\ UNCHANGED <<file, aside, flock, moved, holder>>

\* The holder lets go: it reads the lock file, and in a later step deletes it by name. The hosts
\* move it aside first, as Wake does, so the model loses a lock that they link back.
Look(p) ==
    /\ pc[p] = "saved" /\ pc' = [pc EXCEPT ![p] = IF file = p THEN "leaving" ELSE "end"]
    /\ flock' = IF file # p /\ flock = p THEN None ELSE flock
    /\ UNCHANGED <<file, aside, spent, moved, holder>>
Delete(p) ==
    /\ pc[p] = "leaving" /\ file' = None /\ pc' = [pc EXCEPT ![p] = "end"]
    /\ flock' = IF flock = p THEN None ELSE flock
    /\ UNCHANGED <<aside, spent, moved, holder>>

\* The first holder wakes. Its look at the lock file is as old as its sleep, so it renames whatever
\* has the name now, and links back a lock that is not its own. Its `flock` goes last. Planted
\* delete_by_name deletes the lock file by its name.
Wake ==
    /\ holder = "asleep" /\ file' = None
    /\ IF file = None \/ Bug = "delete_by_name"
       THEN holder' = "gone" /\ flock' = (IF flock = Dead THEN None ELSE flock) /\ UNCHANGED aside
       ELSE holder' = "judging" /\ aside' = [aside EXCEPT ![Dead] = file] /\ UNCHANGED flock
    /\ UNCHANGED <<pc, spent, moved>>
Return ==
    /\ holder = "judging" /\ holder' = "gone"
    /\ file' = IF aside[Dead] # Dead /\ file = None THEN aside[Dead] ELSE file
    /\ aside' = [aside EXCEPT ![Dead] = None]
    /\ flock' = (IF flock = Dead THEN None ELSE flock) /\ UNCHANGED <<pc, spent, moved>>

\* A lock that was linked back after its holder ended has no owner, and goes stale in its turn.
Age == /\ file \in Procs /\ pc[file] \in {"end", "timeout"} /\ file' = Dead
       /\ UNCHANGED <<aside, flock, pc, spent, moved, holder>>

Settled == holder = "gone" /\ \A p \in Procs : pc[p] \in {"end", "timeout"}
Idle == Settled /\ UNCHANGED vars
Act(p) == \/ Flock(p) \/ Create(p) \/ Stat(p) \/ Move(p) \/ Judge(p) \/ Check(p) \/ Redeem(p)
          \/ Look(p) \/ Delete(p)
Next == (\E p \in Procs : Act(p)) \/ Age \/ Wake \/ Return \/ Idle
Spec == Init /\ [][Next]_vars /\ WF_vars(Age) /\ WF_vars(Wake) /\ WF_vars(Return)
        /\ \A p \in Procs : SF_vars(Act(p))

-----------------------------------------------------------------------------
TypeOK == /\ file \in Procs \cup {Dead, None} /\ flock \in Procs \cup {Dead, None}
          /\ pc \in [Procs -> Pcs] /\ aside \in [0..P -> Procs \cup {Dead, None}]
          /\ spent \in 0..P /\ moved \in BOOLEAN
          /\ holder \in {"asleep", "judging", "gone"}

\* G6, with no paused process that could excuse a second one.
ExclusiveRedeem == Cardinality({p \in Procs : pc[p] = "posting"}) <= 1
\* G3. The issuer receives the saved refresh token once.
NoSpentRefresh == spent <= 1
\* G5. Every process ends.
Settles == <>Settled

\* Witnesses: each must be violated, which shows the config reaches the path.
\* A waiter renames a fresh lock aside and links it back, and one process still redeems.
WitnessBack == ~(moved /\ Settled /\ spent = 1)
\* A lock without an owner, which a waiter linked back after its holder ended.
WitnessOrphan == ~(file \in Procs /\ pc[file] = "end")
\* A native process gives up behind a process that sleeps with the `flock`.
WitnessFrozen == ~(\E p \in Procs : pc[p] = "timeout")
=============================================================================
