-------------------------------- MODULE Inbox --------------------------------
(***************************************************************************)
(* A session's inbox (the `inbox` core) and the processes around it. One  *)
(* process at a time holds the session's lease. Each other process that   *)
(* has a request for the session queues a message, and the holder claims  *)
(* messages in order and answers each. A sender that                      *)
(* takes the lease while its message is still unclaimed withdraws it and  *)
(* serves it itself, and one whose message was claimed by a holder that   *)
(* crashed reads it as lost and serves it again under the same request    *)
(* id, which the journal admits once (specs/004-queue Q3). When another    *)
(* process took the lease first, the sender queues its message again.      *)
(*                                                                         *)
(* Process p has one request, p. It either takes the lease and serves the *)
(* request itself, or queues message p while another process holds the    *)
(* lease. Any owning or waiting process may crash, at most MaxCrash times *)
(* in all. A lease ends by release or crash, as a flock ends with its      *)
(* process, or with MaxExpire > 0 by its deadline while its holder still  *)
(* runs (Expire), as a store lease does when its owner stalls. The holder *)
(* then acts on nothing more and stops once it reads that the lease went  *)
(* (Notice), and another process may take it over (Acquire). A holder     *)
(* runs a claimed message in two steps, as a session does: it reads the   *)
(* journal and decides (Handle), and its append lands later (Persist),    *)
(* only when nothing changed the journal since it read it, as the store's *)
(* compare-and-set allows. Bug selects one planted defect, and check.tsv   *)
(* names the law that must catch it.                                      *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS P, Cap, MaxCrash, MaxExpire, Bug

Bugs == {"none", "ignore_lease", "withdraw_claimed", "newest_first", "release_busy",
         "release_queued", "admit_again", "no_cap", "never_acquire", "act_after_expiry",
         "unfenced_persist", "wait_out_owner"}

ASSUME /\ P \in 2..4 /\ Cap \in 1..P /\ MaxCrash \in 0..2 /\ MaxExpire \in 0..2
       /\ Bug \in Bugs

Procs == 1..P
\* A message's states. `handled`: claimed, and its request admitted, but not yet answered.
MsgStates == {"absent", "queued", "claimed", "handled", "answered", "served", "lost", "refused"}
Pcs == {"idle", "waiting", "owning", "done", "crashed"}
Ends == {"answered", "served", "lost", "refused"}

VARIABLES
    lease,     \* the holder, 0 when free
    pc,        \* [Procs -> Pcs]
    msg,       \* [Procs -> MsgStates] process p's message, for request p
    seq,       \* [Procs -> Nat] when each message was queued, 0 before
    clock,     \* the next queued message's number
    by,        \* [Procs -> 0..P] the holder that claimed each message, 0 before
    journal,   \* the requests the session's journal holds
    admitted,  \* [Procs -> Nat] how often each request was admitted (history)
    takes,     \* [Procs -> Nat] how often each queued message was taken: claimed or withdrawn
    badRelease,\* a holder released the lease with work left (history)
    crashes,   \* crashes so far
    expired,   \* the processes whose lease ended by its deadline while they ran
    pending,   \* [Procs -> 0..P] the claimed message each holder decided and has not persisted
    known,     \* [Procs -> BOOLEAN] whether the journal held that message's request when read
    seen,      \* [Procs -> Nat] the journal's version when the holder read it
    version,   \* how often the journal changed
    badAct     \* a process claimed or answered while another held the lease (history)

vars == <<lease, pc, msg, seq, clock, by, journal, admitted, takes, badRelease, crashes, expired,
          pending, known, seen, version, badAct>>

Queued == {m \in Procs : msg[m] = "queued"}
Claimed == {m \in Procs : msg[m] \in {"claimed", "handled"}}

Init == /\ lease = 0 /\ pc = [p \in Procs |-> "idle"] /\ msg = [p \in Procs |-> "absent"]
        /\ seq = [p \in Procs |-> 0] /\ clock = 1 /\ by = [p \in Procs |-> 0]
        /\ journal = {} /\ admitted = [p \in Procs |-> 0] /\ takes = [p \in Procs |-> 0]
        /\ badRelease = FALSE /\ crashes = 0 /\ expired = {} /\ pending = [p \in Procs |-> 0]
        /\ known = [p \in Procs |-> FALSE] /\ seen = [p \in Procs |-> 0] /\ version = 0
        /\ badAct = FALSE

\* A holder whose lease has not ended, which alone may act on the session.
Holds(p) == lease = p /\ pc[p] = "owning"
\* What a stale holder's actions leave alone.
Quiet == <<expired, pending, known, seen, version, badAct>>

\* Admits request r into the journal, unless the journal already holds it, which answers with
\* the request it holds (specs/004-queue Q3). Planted admit_again ignores the journal.
Admit(r) == /\ journal' = journal \cup {r}
            /\ admitted' = IF r \in journal /\ Bug # "admit_again"
                           THEN admitted ELSE [admitted EXCEPT ![r] = admitted[r] + 1]
            /\ version' = IF r \in journal THEN version ELSE version + 1

\* Process p takes the free lease. An idle process becomes the owner and serves its own request.
\* A waiting one withdraws its message if no holder claimed it, and serves it itself. If a
\* holder claimed it and crashed before answering, it reads the message as lost
\* (App.ts:797-822). Planted ignore_lease takes a held lease, and planted withdraw_claimed
\* withdraws a claimed message too. Planted never_acquire leaves a waiting sender waiting.
Acquire(p) ==
    /\ lease = 0 \/ Bug = "ignore_lease"
    /\ \/ pc[p] = "idle"
       \/ pc[p] = "waiting" /\ msg[p] \in {"queued", "claimed", "handled"} /\ Bug # "never_acquire"
    /\ lease' = p /\ pc' = [pc EXCEPT ![p] = "owning"]
    /\ CASE pc[p] = "idle" ->
              /\ msg' = [msg EXCEPT ![p] = "served"] /\ Admit(p)
              /\ UNCHANGED takes
         [] msg[p] = "queued" \/ (Bug = "withdraw_claimed" /\ msg[p] \in {"claimed", "handled"}) ->
              /\ msg' = [msg EXCEPT ![p] = "served"] /\ Admit(p)
              /\ takes' = [takes EXCEPT ![p] = takes[p] + 1]
         [] OTHER ->
              /\ msg' = [msg EXCEPT ![p] = "lost"]
              /\ UNCHANGED <<journal, admitted, takes, version>>
    /\ UNCHANGED <<seq, clock, by, badRelease, crashes, expired, pending, known, seen, badAct>>

\* A waiting sender finds another holder than the one that claimed its message. That one stopped and
\* answers no more, so the sender reads its message as lost and starts again: it queues the message
\* or, once the lease is free, serves it. Planted wait_out_owner waits for the free lease alone.
Strand(p) ==
    /\ pc[p] = "waiting" /\ msg[p] \in {"claimed", "handled"} /\ lease \notin {0, by[p]}
    /\ Bug # "wait_out_owner"
    /\ msg' = [msg EXCEPT ![p] = "lost"] /\ pc' = [pc EXCEPT ![p] = "idle"]
    /\ UNCHANGED <<lease, seq, clock, by, journal, admitted, takes, badRelease, crashes>>
    /\ UNCHANGED Quiet

\* A process that read its message as lost serves its request again as the owner.
ServeLost(p) ==
    /\ Holds(p) /\ msg[p] = "lost" /\ pending[p] = 0
    /\ msg' = [msg EXCEPT ![p] = "served"] /\ Admit(p)
    /\ UNCHANGED <<lease, pc, seq, clock, by, takes, badRelease, crashes, expired, pending, known,
                   seen, badAct>>

\* An idle process finds the lease held and queues its message, unless Cap messages wait
\* unclaimed, which refuses it with inbox-full. A message queued again is a new message, which
\* nobody took. Planted no_cap ignores the cap.
Send(p) ==
    /\ pc[p] = "idle" /\ lease # 0 /\ lease # p
    /\ IF Cardinality(Queued) < Cap \/ Bug = "no_cap"
       THEN /\ msg' = [msg EXCEPT ![p] = "queued"] /\ seq' = [seq EXCEPT ![p] = clock]
            /\ clock' = clock + 1 /\ pc' = [pc EXCEPT ![p] = "waiting"]
            /\ by' = [by EXCEPT ![p] = 0] /\ takes' = [takes EXCEPT ![p] = 0]
       ELSE /\ msg' = [msg EXCEPT ![p] = "refused"] /\ pc' = [pc EXCEPT ![p] = "done"]
            /\ UNCHANGED <<seq, clock, by, takes>>
    /\ UNCHANGED <<lease, journal, admitted, badRelease, crashes>> /\ UNCHANGED Quiet

\* The holder claims the oldest queued message (App.ts:389-395). Planted newest_first claims the
\* newest. Planted act_after_expiry lets a holder whose lease ended claim before it notices.
Claim(p) ==
    /\ Holds(p) \/ (Bug = "act_after_expiry" /\ p \in expired /\ pc[p] = "owning")
    /\ Queued # {}
    /\ LET oldest == CHOOSE m \in Queued : \A k \in Queued : seq[m] <= seq[k]
           newest == CHOOSE m \in Queued : \A k \in Queued : seq[m] >= seq[k]
           m == IF Bug = "newest_first" THEN newest ELSE oldest
       IN /\ msg' = [msg EXCEPT ![m] = "claimed"] /\ by' = [by EXCEPT ![m] = p]
          /\ takes' = [takes EXCEPT ![m] = takes[m] + 1]
    /\ badAct' = (badAct \/ lease # p)
    /\ UNCHANGED <<lease, pc, seq, clock, journal, admitted, badRelease, crashes, expired, pending,
                   known, seen, version>>

\* The holder reads the journal and decides a claimed message: answered with the request the
\* journal holds, or admitted by the append it makes next.
Handle(p, m) ==
    /\ Holds(p) /\ msg[m] = "claimed" /\ by[m] = p /\ pending[p] = 0
    /\ pending' = [pending EXCEPT ![p] = m] /\ known' = [known EXCEPT ![p] = m \in journal]
    /\ seen' = [seen EXCEPT ![p] = version]
    /\ UNCHANGED <<lease, pc, msg, seq, clock, by, journal, admitted, takes, badRelease, crashes,
                   expired, version, badAct>>

\* The decided append lands, even from a holder whose lease ended meanwhile, but only when the
\* journal has not changed since the holder read it (the store's compare-and-set). A refused one
\* closes the holder's session, which stops as a crash does and frees a lease it still holds. A
\* message its sender already read as lost stays lost, and its
\* sender finds the request in the journal. Planted unfenced_persist lands the append whatever
\* changed.
Persist(p) ==
    /\ pc[p] = "owning" /\ pending[p] # 0
    /\ LET m == pending[p] IN
       IF seen[p] = version \/ Bug = "unfenced_persist"
       THEN /\ msg' = IF msg[m] = "claimed" /\ by[m] = p THEN [msg EXCEPT ![m] = "handled"] ELSE msg
            /\ journal' = journal \cup {m}
            /\ admitted' = IF known[p] /\ Bug # "admit_again"
                           THEN admitted ELSE [admitted EXCEPT ![m] = admitted[m] + 1]
            /\ version' = IF known[p] THEN version ELSE version + 1
            /\ UNCHANGED <<pc, lease>>
       ELSE /\ pc' = [pc EXCEPT ![p] = "crashed"]
            /\ lease' = IF lease = p THEN 0 ELSE lease
            /\ UNCHANGED <<msg, journal, admitted, version>>
    /\ pending' = [pending EXCEPT ![p] = 0]
    /\ UNCHANGED <<seq, clock, by, takes, badRelease, crashes, expired, known, seen,
                   badAct>>

\* The holder writes the answer (App.ts:474-500). Planted act_after_expiry lets a holder whose
\* lease ended answer before it notices.
Answer(p, m) ==
    /\ Holds(p) \/ (Bug = "act_after_expiry" /\ p \in expired /\ pc[p] = "owning")
    /\ msg[m] = "handled" /\ by[m] = p
    /\ msg' = [msg EXCEPT ![m] = "answered"]
    /\ badAct' = (badAct \/ lease # p)
    /\ UNCHANGED <<lease, pc, seq, clock, by, journal, admitted, takes, badRelease, crashes, expired,
                   pending, known, seen, version>>

\* A waiting sender reads its answer and ends (App.ts:792-795).
Receive(p) ==
    /\ pc[p] = "waiting" /\ msg[p] = "answered"
    /\ pc' = [pc EXCEPT ![p] = "done"]
    /\ UNCHANGED <<lease, msg, seq, clock, by, journal, admitted, takes, badRelease, crashes>>
    /\ UNCHANGED Quiet

\* The holder releases the lease when its own request is served, every message it claimed is
\* answered, and none waits unclaimed, checked in the same step (App.ts:405-424). Planted
\* release_busy skips the claimed check, and release_queued the queued one.
Release(p) ==
    /\ Holds(p) /\ msg[p] = "served" /\ pending[p] = 0
    /\ (~\E m \in Claimed : by[m] = p) \/ Bug = "release_busy"
    /\ Queued = {} \/ Bug = "release_queued"
    /\ badRelease' = (badRelease \/ (\E m \in Claimed : by[m] = p) \/ Queued # {})
    /\ lease' = 0 /\ pc' = [pc EXCEPT ![p] = "done"]
    /\ UNCHANGED <<msg, seq, clock, by, journal, admitted, takes, crashes>> /\ UNCHANGED Quiet

\* An owning or waiting process crashes. Its lease ends, and messages it claimed stay claimed.
Crash(p) ==
    /\ crashes < MaxCrash /\ pc[p] \in {"owning", "waiting"}
    /\ pc' = [pc EXCEPT ![p] = "crashed"] /\ crashes' = crashes + 1
    /\ lease' = IF lease = p THEN 0 ELSE lease
    /\ pending' = [pending EXCEPT ![p] = 0]
    /\ UNCHANGED <<msg, seq, clock, by, journal, admitted, takes, badRelease, expired, known, seen,
                   version, badAct>>

\* The holder's lease ends by its deadline while it still runs, as when it stalls past its term.
Expire(p) ==
    /\ Cardinality(expired) < MaxExpire /\ Holds(p) /\ p \notin expired
    /\ lease' = 0 /\ expired' = expired \cup {p}
    /\ UNCHANGED <<pc, msg, seq, clock, by, journal, admitted, takes, badRelease, crashes, pending,
                   known, seen, version, badAct>>

\* A holder whose lease ended reads so at its next renewal and stops: its session closes, and
\* the messages it claimed and did not answer stay claimed, so their senders read them as lost.
Notice(p) ==
    /\ p \in expired /\ pc[p] = "owning" /\ lease # p /\ pending[p] = 0
    /\ pc' = [pc EXCEPT ![p] = "done"]
    /\ UNCHANGED <<lease, msg, seq, clock, by, journal, admitted, takes, badRelease, crashes>>
    /\ UNCHANGED Quiet

\* Nothing left to do. Without this TLC reports the end of every behavior as a deadlock. Under
\* planted never_acquire a sender waits forever, which is the liveness failure, not a deadlock.
Idle == /\ (\A p \in Procs : pc[p] \in {"done", "crashed"}) \/ Bug = "never_acquire"
        /\ UNCHANGED vars

Next == \/ \E p \in Procs : \/ Acquire(p) \/ ServeLost(p) \/ Send(p) \/ Claim(p)
                            \/ Receive(p) \/ Release(p) \/ Crash(p) \/ Persist(p)
                            \/ Expire(p) \/ Notice(p) \/ Strand(p)
                            \/ \E m \in Procs : Handle(p, m) \/ Answer(p, m)
        \/ Idle

\* Every process keeps taking a free lease, claiming, handling, answering, and reading answers and
\* losses. No owner has to release: a session may run for as long as its process does.
Fairness == \A p \in Procs : /\ WF_vars(Acquire(p)) /\ WF_vars(ServeLost(p)) /\ WF_vars(Claim(p))
                             /\ WF_vars(Receive(p)) /\ WF_vars(Strand(p))
                             /\ WF_vars(Persist(p)) /\ WF_vars(Notice(p))
                             /\ \A m \in Procs : WF_vars(Handle(p, m)) /\ WF_vars(Answer(p, m))

Spec == Init /\ [][Next]_vars /\ Fairness

\* A stop strands at most every message, and each one is then queued again.
Queues == P * (1 + MaxCrash + MaxExpire)
TypeOK == /\ lease \in 0..P /\ pc \in [Procs -> Pcs] /\ msg \in [Procs -> MsgStates]
          /\ seq \in [Procs -> 0..Queues] /\ clock \in 1..(Queues + 1) /\ by \in [Procs -> 0..P]
          /\ journal \subseteq Procs /\ admitted \in [Procs -> Nat] /\ takes \in [Procs -> Nat]
          /\ badRelease \in BOOLEAN /\ crashes \in 0..MaxCrash /\ expired \subseteq Procs
          /\ pending \in [Procs -> 0..P] /\ known \in [Procs -> BOOLEAN]
          /\ seen \in [Procs -> Nat] /\ version \in Nat /\ badAct \in BOOLEAN

\* X1. At most one process holds the lease, and only the holder acts on the session: every owning
\* process whose lease did not end is the holder, and no process claims or answers while another
\* holds the lease. A holder's journal append that lands after its lease ended takes effect only
\* when nothing changed the journal since it read it (Persist), which X6 checks.
OneOwner == /\ \A p \in Procs : pc[p] = "owning" /\ p \notin expired => lease = p
            /\ ~badAct

\* X2. A message is answered at most once: it is claimed by one holder or withdrawn by its
\* sender, never both.
TakenOnce == \A m \in Procs : takes[m] <= 1

\* X3. Messages are claimed in the order they were queued: every message still queued was
\* queued after every message claimed.
ClaimsInOrder == \A m \in Procs : \A k \in Queued :
    (msg[m] \in {"claimed", "handled", "answered"} \/ (msg[m] = "lost" /\ by[m] # 0)) => seq[k] > seq[m]

\* X4. A holder releases the lease only with no claimed message unanswered and none queued.
QuietRelease == ~badRelease

\* X5. Every message a live sender waits on ends: answered, served by its sender, or lost
\* because its holder stopped. A message is lost only after its holder crashed or its lease
\* ended while it ran.
EveryMessageEnds == \A m \in Procs :
    (msg[m] \in {"queued", "claimed", "handled"} /\ pc[m] = "waiting")
        ~> (msg[m] \in Ends \/ pc[m] = "crashed")
LostOnlyByStop == \A m \in Procs : msg[m] = "lost" => pc[by[m]] = "crashed" \/ by[m] \in expired

\* X6. A request is admitted at most once, across a loss and its resend, and across a holder
\* whose lease ended while its append was on its way.
AdmittedOnce == \A r \in Procs : admitted[r] <= 1

\* X7. The inbox holds at most Cap unclaimed messages.
InboxBounded == Cardinality(Queued) <= Cap

\* Witnesses: each must be violated, which shows the design config reaches the path.
\* A sender reads its message as lost and serves it again.
WitnessLost == ~\E m \in Procs : msg[m] = "lost"
\* A sender reads its message as lost while another process holds the lease.
WitnessStranded == ~\E m \in Procs : msg[m] = "lost" /\ pc[m] = "idle"
\* A sender withdraws its queued message and serves it itself.
WitnessWithdraw == ~\E m \in Procs : msg[m] = "served" /\ seq[m] # 0 /\ by[m] = 0
\* A send is refused because the inbox is full.
WitnessFull == ~\E m \in Procs : msg[m] = "refused"
\* A holder whose lease ended has its late append refused, and another process serves the message
\* it claimed as lost.
WitnessTakeover == ~\E p, m \in Procs : p \in expired /\ pc[p] = "done" /\ msg[m] = "served"
                                        /\ by[m] = p
=============================================================================
