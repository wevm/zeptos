----------------------------- MODULE Successor -----------------------------
(***************************************************************************)
(* Two or more processes of one device around one remote inbox. Follow.tla *)
(* gives a device one process that syncs. Here a clock step or a sleep     *)
(* ends the device's lease while its holder still runs, so an older        *)
(* process and its successor both act on the device's list of inputs.      *)
(*                                                                         *)
(* A process reads the inbox to position n, checks the device's lease, and *)
(* sends past n. The three are steps of their own, so a successor may take *)
(* the lease between any two of them. The list lives in the device's own   *)
(* store, whose writes the lease fences.                                   *)
(*                                                                         *)
(* The brain handles messages in order. It answers a request the journal   *)
(* holds, and admits or refuses any other. A process that is also the      *)
(* session's brain admits an input without a message (`Late` leaves the    *)
(* admission to a step after the check, as a brain on its own thread does).*)
(*                                                                         *)
(* No step waits for time, so the laws hold for any skew. Bug selects one  *)
(* planted defect, and check.tsv names the law that must catch it.         *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    N,        \* inputs of the device, in the order the user sent them
    P,        \* processes of the device, each the successor of the one before
    Refusals, \* how many refusals the brain and the server make
    MaxBox,   \* the longest inbox
    Server,   \* a server appends messages and looks for the request past n first
    Fence,    \* the device's store checks the lease in each write (`append_fenced`)
    Leads,    \* the processes that are the session's brain for as long as they run
    Late,     \* an admission lands in a step after the lease was checked
    Bug

Bugs == {"none", "unconfirmed", "confirm_first", "blind_server", "unmarked", "unread",
         "unplaced"}
ASSUME /\ N \in 1..3 /\ P \in 1..3 /\ Refusals \in Nat /\ MaxBox \in Nat
       /\ Server \in BOOLEAN /\ Fence \in BOOLEAN /\ Leads \subseteq 1..P /\ Late \in BOOLEAN
       /\ Bug \in Bugs

Inputs == 1..N
Procs == 1..P

VARIABLES
    list,     \* [Inputs -> {"fresh", "tried", "done", "refused"}] the device's durable rows
    lease,    \* the process that took the device's lease last
    mem,      \* [Procs -> [Inputs -> ...]] the list as each process holds it
    seen,     \* [Procs -> Nat] the position each process read the inbox to
    sent,     \* [Procs -> [Inputs -> Nat]] where the process sent each input, 0 for nowhere
    plan,     \* [Procs -> 0..N] the input whose attempt passed the check, 0 for none
    current,  \* the processes that read the inbox to its end since they took the lease
    gone,     \* the processes that learned that they lost the lease
    box,      \* the inbox: a sequence of [e, st]
    journal,  \* the requests the journal admitted, in order
    refusals
vars == <<list, lease, mem, seen, sent, plan, current, gone, box, journal, refusals>>

Range(s) == {s[i] : i \in 1..Len(s)}
Open == {"fresh", "tried"}

Init == /\ list = [e \in Inputs |-> "fresh"] /\ lease = 1
        /\ mem = [p \in Procs |-> [e \in Inputs |-> "fresh"]]
        /\ seen = [p \in Procs |-> 0] /\ sent = [p \in Procs |-> [e \in Inputs |-> 0]]
        /\ plan = [p \in Procs |-> 0] /\ current = {}
        /\ gone = {} /\ box = <<>> /\ journal = <<>> /\ refusals = 0

\* A process acts once it took the lease, and until it learns that it lost it.
Runs(p) == p <= lease /\ p \notin gone

\* The next process takes the lease, which its clock shows as ended, and starts from the stored
\* rows. It has read nothing of the inbox and trusts no message of an earlier process.
Succeed ==
    /\ lease < P /\ lease' = lease + 1
    /\ mem' = [mem EXCEPT ![lease + 1] = list]
    /\ UNCHANGED <<list, seen, sent, plan, current, gone, box, journal, refusals>>

\* A process reads the inbox to its end. Its plan is made at that position, so a new read drops
\* an attempt. Planted confirm_first keeps the attempt that an earlier check allowed.
Read(p) ==
    /\ Runs(p) /\ (seen[p] < Len(box) \/ p \notin current) /\ current' = current \cup {p}
    /\ seen' = [seen EXCEPT ![p] = Len(box)]
    /\ plan' = IF Bug = "confirm_first" THEN plan ELSE [plan EXCEPT ![p] = 0]
    /\ UNCHANGED <<list, lease, mem, sent, gone, box, journal, refusals>>

\* A write of the device's store by p: its row lands, or the fence refuses it and p stops.
Write(p, e, to) ==
    IF lease = p \/ ~Fence
    THEN /\ list' = [list EXCEPT ![e] = to] /\ mem' = [mem EXCEPT ![p][e] = to] /\ UNCHANGED gone
    ELSE /\ gone' = gone \cup {p} /\ UNCHANGED <<list, mem>>

\* The oldest input that p has no answer for. Only it may be on its way.
Oldest(p, e) == /\ mem[p][e] \in Open /\ \A f \in Inputs : f < e => mem[p][f] \notin Open

\* The device's store learns that the input is on its way before the first attempt. Planted
\* unmarked leaves the row out.
Mark(p, e) ==
    /\ Runs(p) /\ Oldest(p, e) /\ mem[p][e] = "fresh" /\ plan[p] = 0
    /\ IF Bug = "unmarked"
       THEN mem' = [mem EXCEPT ![p][e] = "tried"] /\ UNCHANGED <<list, gone>>
       ELSE Write(p, e, "tried")
    /\ UNCHANGED <<lease, seen, sent, plan, current, box, journal, refusals>>

\* The process reads the lease. It plans no attempt before it read the inbox to its end, or a
\* server would find the message of an earlier process in the rows that it never read, which may
\* hold a refusal that a later message overtook. Planted unread plans one at once. Planted
\* unconfirmed goes on whatever the row says.
Confirm(p, e) ==
    /\ Runs(p) /\ Oldest(p, e) /\ mem[p][e] = "tried" /\ sent[p][e] = 0 /\ plan[p] = 0
    /\ p \in current \/ Bug = "unread"
    /\ IF lease = p \/ Bug = "unconfirmed"
       THEN plan' = [plan EXCEPT ![p] = e] /\ UNCHANGED gone
       ELSE gone' = gone \cup {p} /\ UNCHANGED plan
    /\ UNCHANGED <<list, lease, mem, seen, sent, current, box, journal, refusals>>

\* The message lands. A store refuses an append at a position that is not its end, and the
\* process reads again. A server looks past n for the request, and queues it only if none is
\* there. Planted blind_server queues it whatever it finds. A process may die instead of
\* sending, which is the same as never taking this step.
Send(p) ==
    /\ p \notin Leads /\ plan[p] # 0
    /\ LET e == plan[p]
           past == {m \in (seen[p] + 1)..Len(box) : box[m].e = e}
           lands == Append(box, [e |-> e, st |-> "queued"])
       IN IF Server
          THEN IF past # {} /\ Bug # "blind_server"
               THEN /\ sent' = [sent EXCEPT ![p][e] = CHOOSE m \in past : \A k \in past : m <= k]
                    /\ UNCHANGED <<box, seen>>
               ELSE /\ Len(box) < MaxBox /\ box' = lands
                    /\ sent' = [sent EXCEPT ![p][e] = Len(box) + 1] /\ UNCHANGED seen
          ELSE IF seen[p] = Len(box)
               THEN /\ Len(box) < MaxBox /\ box' = lands
                    /\ sent' = [sent EXCEPT ![p][e] = Len(box) + 1]
                    /\ seen' = [seen EXCEPT ![p] = Len(box) + 1]
               ELSE UNCHANGED <<box, sent, seen>>
    /\ plan' = [plan EXCEPT ![p] = 0]
    /\ UNCHANGED <<list, lease, mem, current, gone, journal, refusals>>

\* The process reads the answer to its message, and writes the row that ends the input.
Settle(p, e) ==
    /\ Runs(p) /\ sent[p][e] # 0 /\ sent[p][e] <= seen[p] /\ mem[p][e] \in Open
    /\ box[sent[p][e]].st # "queued"
    /\ Write(p, e, IF box[sent[p][e]].st = "refused" THEN "refused" ELSE "done")
    /\ UNCHANGED <<lease, seen, sent, plan, current, box, journal, refusals>>

\* The server refuses an input for good that no process ever sent, as for a caller without the
\* right.
Deny(p, e) ==
    /\ Runs(p) /\ Oldest(p, e) /\ mem[p][e] = "fresh" /\ refusals < Refusals
    /\ Write(p, e, "refused") /\ refusals' = refusals + 1
    /\ UNCHANGED <<lease, seen, sent, plan, current, box, journal>>

\* The brain takes the oldest message.
Handle ==
    /\ \E m \in 1..Len(box) :
        /\ box[m].st = "queued" /\ \A k \in 1..(m - 1) : box[k].st # "queued"
        /\ \/ /\ box' = [box EXCEPT ![m].st = "admitted"] /\ UNCHANGED refusals
              /\ journal' = IF box[m].e \in Range(journal) THEN journal
                            ELSE Append(journal, box[m].e)
           \/ /\ box[m].e \notin Range(journal) /\ refusals < Refusals
              /\ box' = [box EXCEPT ![m].st = "refused"] /\ refusals' = refusals + 1
              /\ UNCHANGED journal
    /\ UNCHANGED <<list, lease, mem, seen, sent, plan, current, gone>>

\* A process that is the brain admits its input. The lease check and the admission are one step
\* unless Late. A late admission carries the position that its process had read, and the brain
\* drops it once it claimed a message past that position. The process then checks again. Planted
\* unplaced admits it whatever the brain claimed.
Admit(p) ==
    /\ p \in Leads /\ plan[p] # 0 /\ (Late \/ lease = p \/ Bug = "unconfirmed")
    /\ IF Late /\ Bug # "unplaced" /\ \E m \in (seen[p] + 1)..Len(box) : box[m].st # "queued"
       THEN UNCHANGED <<list, mem, gone, journal>>
       ELSE /\ journal' = IF plan[p] \in Range(journal) THEN journal ELSE Append(journal, plan[p])
            /\ Write(p, plan[p], "done")
    /\ plan' = [plan EXCEPT ![p] = 0]
    /\ UNCHANGED <<lease, seen, sent, current, box, refusals>>

Next == \/ Succeed \/ Handle
        \/ \E p \in Procs : \/ Read(p) \/ Send(p) \/ Admit(p)
                            \/ \E e \in Inputs : \/ Mark(p, e) \/ Confirm(p, e) \/ Settle(p, e)
                                                 \/ Deny(p, e)
Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
At(e) == CHOOSE i \in 1..Len(journal) : journal[i] = e

TypeOK == /\ lease \in Procs /\ gone \subseteq Procs /\ current \subseteq Procs
          /\ plan \in [Procs -> 0..N]
          /\ \A p \in Procs : seen[p] <= Len(box)
          /\ \A e \in Inputs : list[e] \in Open \cup {"done", "refused"}
          /\ refusals \in 0..Refusals /\ Len(box) <= MaxBox

\* F2.
AdmittedOnce == \A i, j \in 1..Len(journal) : journal[i] = journal[j] => i = j
\* F3.
InOrder == \A e \in Range(journal) : \A f \in Inputs :
    f < e => list[f] = "refused" \/ (f \in Range(journal) /\ At(f) < At(e))
\* F5.
NothingLost == \A e \in Inputs : list[e] = "done" => e \in Range(journal)
\* F7.
RefusedNeverRuns == \A e \in Inputs : list[e] = "refused" => e \notin Range(journal)

\* Witnesses: each must be violated, which shows the config reaches the path.
\* Both processes sent one input, and the brain refused one message and admitted the other.
WitnessBoth == ~\E m, k \in 1..Len(box) : /\ box[m].e = box[k].e
                                          /\ box[m].st = "refused" /\ box[k].st = "admitted"
\* An older process learned that it lost the lease only at the check before an attempt.
WitnessStopped == ~\E p \in gone : p < lease /\ \E e \in Inputs : list[e] = "refused"
=============================================================================
