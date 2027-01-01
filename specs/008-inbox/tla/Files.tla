------------------------------- MODULE Files -------------------------------
(***************************************************************************)
(* The inbox on files (`bindings/zig/host/inbox.zig`), at the grain of its file     *)
(* calls. Inbox.tla releases the lease in the same step in which it counts *)
(* the waiting messages, and claims from a list that is never old. Here a  *)
(* listing, each rename, each answer and the unlock are steps of their     *)
(* own, and a process may crash between any two of them.                   *)
(*                                                                         *)
(* Process p has one request, p. It tries the lease, and either owns the   *)
(* session or queues message p and waits. A `flock` ends with its process, *)
(* so no lease expires. A new owner deletes the claims that a dead one     *)
(* left, and a sender that finds its claim gone queues its message again.  *)
(* `Whole` makes a listing one step. A listing that is not whole may       *)
(* miss a message that lands while it runs and still show a later one, as  *)
(* readdir may. Bug selects one planted defect, and check.tsv names the    *)
(* law that must catch it.                                                 *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS P, MaxCrash, Whole, Bug

Bugs == {"none", "skip_answer", "leave_message", "keep_lease", "wait_out_owner", "answer_unread"}
ASSUME /\ P \in 2..4 /\ MaxCrash \in 0..2 /\ Whole \in BOOLEAN /\ Bug \in Bugs

Procs == 1..P

VARIABLES
    lock,    \* the process that holds the flock, 0 for none
    pc,      \* [Procs -> ...] what each process does
    file,    \* [Procs -> {"none", "msg", "claimed", "withdrawn"}] the name of message p
    answer,  \* [Procs -> BOOLEAN] whether `<seq>.answer` exists
    seq,     \* [Procs -> Nat] when the message was queued, 0 before
    clock,   \* the next seq
    by,      \* [Procs -> 0..P] who claimed the message
    old,     \* the messages that existed when the running listing began
    got,     \* the messages of the owner's last listing that it did not claim yet
    open,    \* the claimed message whose answer is not written, 0 for none
    end,     \* [Procs -> ...] how the request of process p ended
    takes,   \* [Procs -> Nat] how often the message was claimed or withdrawn (history)
    order,   \* a message was claimed while an earlier one waited (history)
    crashes
vars == <<lock, pc, file, answer, seq, clock, by, old, got, open, end, takes, order, crashes>>

Waiting == {m \in Procs : file[m] = "msg"}
Owner == {"run", "listing", "counting", "counted"}

Init == /\ lock = 0 /\ pc = [p \in Procs |-> "idle"] /\ file = [p \in Procs |-> "none"]
        /\ answer = [p \in Procs |-> FALSE] /\ seq = [p \in Procs |-> 0] /\ clock = 1
        /\ by = [p \in Procs |-> 0] /\ old = {} /\ got = {} /\ open = 0
        /\ end = [p \in Procs |-> "none"] /\ takes = [p \in Procs |-> 0] /\ order = FALSE
        /\ crashes = 0

\* An idle process tries the lease. With it, the process serves its own request. Without it, the
\* process queues its message in a later step, when the owner may have gone already.
Try(p) ==
    /\ pc[p] = "idle"
    /\ IF lock = 0
       THEN /\ lock' = p /\ pc' = [pc EXCEPT ![p] = "run"] /\ end' = [end EXCEPT ![p] = "served"]
            /\ got' = {} /\ open' = 0
            /\ file' = [m \in Procs |-> IF file[m] = "claimed" THEN "none" ELSE file[m]]
       ELSE pc' = [pc EXCEPT ![p] = "found"] /\ UNCHANGED <<lock, file, got, open, end>>
    /\ UNCHANGED <<answer, seq, clock, by, old, takes, order, crashes>>

\* The seq and the rename of the message are one step, since both run under the `lock` file.
Queue(p) ==
    /\ pc[p] = "found" /\ pc' = [pc EXCEPT ![p] = "waiting"]
    /\ end' = [end EXCEPT ![p] = "none"] /\ takes' = [takes EXCEPT ![p] = 0]
    /\ by' = [by EXCEPT ![p] = 0]
    /\ file' = [file EXCEPT ![p] = "msg"] /\ seq' = [seq EXCEPT ![p] = clock] /\ clock' = clock + 1
    /\ UNCHANGED <<lock, answer, old, got, open, order, crashes>>

\* The owner lists the messages, to claim them or, with none left to claim, to release.
Begin(p, why) ==
    /\ pc[p] = "run" /\ open = 0 /\ got = {}
    /\ pc' = [pc EXCEPT ![p] = why] /\ old' = Waiting
    /\ UNCHANGED <<lock, file, answer, seq, clock, by, got, open, end, takes, order, crashes>>
Finish(p) ==
    /\ pc[p] \in {"listing", "counting"}
    /\ \E new \in SUBSET (Waiting \ old) :
        /\ Whole => new = {}
        /\ LET found == old \cup new
           IN IF pc[p] = "listing"
              THEN got' = found /\ pc' = [pc EXCEPT ![p] = "run"]
              ELSE /\ pc' = [pc EXCEPT ![p] = IF found = {} THEN "counted" ELSE "run"]
                   /\ UNCHANGED got
    /\ UNCHANGED <<lock, file, answer, seq, clock, by, old, open, end, takes, order, crashes>>

\* The owner renames the oldest message of its listing. A rename of one that is gone fails, and
\* the owner goes on.
Claim(p) ==
    /\ pc[p] = "run" /\ open = 0 /\ got # {}
    /\ LET m == CHOOSE m \in got : \A k \in got : seq[m] <= seq[k]
       IN /\ got' = got \ {m}
          /\ IF file[m] = "msg"
             THEN /\ file' = [file EXCEPT ![m] = "claimed"] /\ by' = [by EXCEPT ![m] = p]
                  /\ open' = m /\ takes' = [takes EXCEPT ![m] = takes[m] + 1]
                  /\ order' = (order \/ \E k \in Waiting : seq[k] < seq[m])
             ELSE UNCHANGED <<file, by, open, takes, order>>
    /\ UNCHANGED <<lock, pc, answer, seq, clock, old, end, crashes>>

\* The owner writes the answer, and deletes the claim in a later step.
Answer(p) ==
    /\ pc[p] = "run" /\ open # 0 /\ ~answer[open] /\ file[open] = "claimed"
    /\ answer' = [answer EXCEPT ![open] = TRUE]
    /\ UNCHANGED <<lock, pc, file, seq, clock, by, old, got, open, end, takes, order, crashes>>
Unlink(p) ==
    /\ pc[p] = "run" /\ open # 0 /\ (answer[open] \/ file[open] = "none")
    /\ file' = [file EXCEPT ![open] = "none"] /\ open' = 0
    /\ UNCHANGED <<lock, pc, answer, seq, clock, by, old, got, end, takes, order, crashes>>

\* The unlock follows the count in a step of its own. A message may land in between.
Unlock(p) ==
    /\ pc[p] = "counted" /\ lock' = 0 /\ pc' = [pc EXCEPT ![p] = "done"]
    /\ UNCHANGED <<file, answer, seq, clock, by, old, got, open, end, takes, order, crashes>>

\* A waiting sender reads its answer, and deletes the answer and what is left of the claim.
Read(p) ==
    /\ pc[p] = "waiting" /\ answer[p] /\ pc' = [pc EXCEPT ![p] = "done"]
    /\ end' = [end EXCEPT ![p] = "answered"] /\ answer' = [answer EXCEPT ![p] = FALSE]
    /\ file' = [file EXCEPT ![p] = "none"]
    /\ UNCHANGED <<lock, seq, clock, by, old, got, open, takes, order, crashes>>

\* A waiting sender finds no answer, and later that its message and its claim are gone. The owner
\* writes the answer before it deletes the claim, so the sender looks for the answer once more.
\* Without one a new owner deleted the claim, and the sender queues its message again. Planted
\* wait_out_owner waits for the lease, and answer_unread skips the last look.
Poll(p) ==
    /\ pc[p] = "waiting" /\ ~answer[p] /\ pc' = [pc EXCEPT ![p] = "polled"]
    /\ UNCHANGED <<lock, file, answer, seq, clock, by, old, got, open, end, takes, order, crashes>>
Look(p) ==
    /\ pc[p] = "polled"
    /\ pc' = [pc EXCEPT ![p] = IF file[p] = "none" /\ Bug # "wait_out_owner"
                              THEN "looked" ELSE "waiting"]
    /\ UNCHANGED <<lock, file, answer, seq, clock, by, old, got, open, end, takes, order, crashes>>
Strand(p) ==
    /\ pc[p] = "looked"
    /\ IF answer[p] /\ Bug # "answer_unread"
       THEN pc' = [pc EXCEPT ![p] = "waiting"] /\ UNCHANGED end
       ELSE pc' = [pc EXCEPT ![p] = "found"] /\ end' = [end EXCEPT ![p] = "lost"]
    /\ UNCHANGED <<lock, file, answer, seq, clock, by, old, got, open, takes, order, crashes>>

\* A waiting sender takes the free lease. No owner runs, so its rename decides: the message was
\* unclaimed and is withdrawn, or an answer came since the last look, or the claimer is gone.
\* Planted skip_answer reads no answer, leave_message serves the request and keeps the message,
\* and keep_lease forgets to unlock after it found an answer.
Withdraw(p) ==
    /\ pc[p] = "waiting" /\ lock = 0
    /\ IF file[p] # "msg" /\ answer[p] /\ Bug # "skip_answer"
       THEN /\ lock' = IF Bug = "keep_lease" THEN p ELSE 0
            /\ UNCHANGED <<pc, file, got, open, end, takes>>
       ELSE /\ lock' = p /\ pc' = [pc EXCEPT ![p] = "run"] /\ got' = {} /\ open' = 0
            /\ end' = [end EXCEPT ![p] = IF file[p] = "msg" THEN "served" ELSE "lost"]
            /\ takes' = IF file[p] = "msg" THEN [takes EXCEPT ![p] = takes[p] + 1] ELSE takes
            /\ file' = [m \in Procs |->
                 IF file[m] = "claimed" THEN "none"
                 ELSE IF m = p /\ file[m] = "msg" /\ Bug # "leave_message" THEN "none"
                 ELSE file[m]]
    /\ UNCHANGED <<answer, seq, clock, by, old, order, crashes>>

\* A process dies between any two steps, and its flock ends with it.
Crash(p) ==
    /\ crashes < MaxCrash /\ pc[p] \in Owner \cup {"found", "waiting", "polled", "looked"}
    /\ pc' = [pc EXCEPT ![p] = "crashed"] /\ crashes' = crashes + 1
    /\ lock' = IF lock = p THEN 0 ELSE lock
    /\ UNCHANGED <<file, answer, seq, clock, by, old, got, open, end, takes, order>>

Idle == (\A p \in Procs : pc[p] \in {"done", "crashed"}) /\ UNCHANGED vars

Act(p) == \/ Try(p) \/ Queue(p) \/ Begin(p, "listing") \/ Begin(p, "counting") \/ Finish(p)
          \/ Claim(p) \/ Answer(p) \/ Unlink(p) \/ Unlock(p) \/ Read(p) \/ Withdraw(p)
          \/ Poll(p) \/ Look(p) \/ Strand(p)
Next == (\E p \in Procs : Act(p) \/ Crash(p)) \/ Idle

\* An owner lists now and then for as long as it runs, which may be forever. A sender polls and
\* tries the lease in turn.
Fairness == \A p \in Procs :
    /\ WF_vars(Queue(p)) /\ WF_vars(Finish(p)) /\ WF_vars(Claim(p)) /\ WF_vars(Answer(p))
    /\ WF_vars(Unlink(p)) /\ WF_vars(Unlock(p)) /\ WF_vars(Read(p)) /\ SF_vars(Withdraw(p))
    /\ WF_vars(Poll(p)) /\ WF_vars(Look(p)) /\ WF_vars(Strand(p))
    /\ SF_vars(Begin(p, "listing"))
Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
TypeOK == /\ lock \in 0..P /\ old \subseteq Procs /\ got \subseteq Procs /\ open \in 0..P
          /\ \A p \in Procs : pc[p] \in Owner \cup {"idle", "found", "waiting", "polled", "looked", "done",
                                                 "crashed"}
          /\ \A p \in Procs : by[p] \in 0..P /\ end[p] \in {"none", "served", "answered", "lost"}

\* X1. The process that acts on the messages holds the flock, and no other one keeps it.
OneOwner == /\ \A p \in Procs : pc[p] \in Owner => lock = p
            /\ lock # 0 => pc[lock] \in Owner
\* X2.
TakenOnce == \A m \in Procs : takes[m] <= 1
\* X3.
ClaimsInOrder == ~order
\* X5, the invariant: a sender reads its message as lost only when its claimer crashed before it
\* wrote the answer.
LostOnlyByStop == \A m \in Procs : end[m] = "lost" => pc[by[m]] = "crashed" /\ ~answer[m]
\* X5, the progress: every message a live sender waits on ends.
EveryMessageEnds == \A m \in Procs :
    pc[m] = "waiting" ~> (end[m] \in {"served", "answered", "lost"} \/ pc[m] = "crashed")

\* Witnesses: each must be violated, which shows the config reaches the path.
\* A message lands between the owner's last listing and its unlock (X4 holds only as of the
\* listing). Its sender takes the lease and serves it.
WitnessRace == ~(lock = 0 /\ \E m \in Waiting, p \in Procs : pc[p] = "done" /\ pc[m] = "waiting"
                    /\ crashes = 0)
\* A sender whose claimer crashed queues its message again under another owner.
WitnessStranded == ~\E m \in Procs : pc[m] = "found" /\ end[m] = "lost"
\* A sender takes the lease and finds that the answer came first.
WitnessLate == ~\E m \in Procs : pc[m] = "waiting" /\ lock = 0 /\ answer[m] /\ file[m] # "msg"
=============================================================================
