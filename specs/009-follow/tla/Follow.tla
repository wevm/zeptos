------------------------------- MODULE Follow -------------------------------
(***************************************************************************)
(* A session shared by devices through one remote store (the `follow`     *)
(* core) and the processes around it. A device keeps each input it sends  *)
(* in a local pending list until its own copy of the session's log shows  *)
(* it. Whichever process holds the lease is the brain: a device with      *)
(* providers, or the server's fallback brain. It claims messages from the *)
(* inbox, admits each into the journal, and publishes events to the log.  *)
(*                                                                         *)
(* specs/008-inbox models the claims, answers, and the lease of one message    *)
(* per process. This model keeps that contract (one ordered inbox, a      *)
(* fence of one lease row, claims in order) and adds what a follower      *)
(* does: it sends one input at a time, takes one back only before its     *)
(* first attempt, sends a lost one again under the same request id,       *)
(* copies the log, and wakes the fallback brain.                          *)
(*                                                                         *)
(* A slow network, an offline device, and a paused process are any delay  *)
(* between two steps, so they need no action of their own. A crash        *)
(* forgets what a device holds in memory (`at`, `ack`), which also covers *)
(* an append that landed and whose reply was lost with the process.       *)
(* Expire ends a lease while its holder still runs, as a laptop that      *)
(* sleeps does. Bug selects one planted defect, and check.tsv names the   *)
(* law that must catch it.                                                *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS D, N, Brains, Cap, PendCap, MaxCrash, MaxExpire, MaxRefuse, Bug

Bugs == {"none", "never_resend", "never_nudge", "never_rescue", "admit_again", "unfenced",
         "send_ahead", "direct_overtakes", "drop_on_answer", "drop_on_row",
         "existing_from_log", "copy_first", "trust_old", "deny_sent", "withdraw_sent", "refuse_known",
         "no_cap"}

ASSUME /\ D \in 1..3 /\ N \in 1..4 /\ Brains \subseteq 1..D /\ Cap \in 1..N /\ PendCap \in 1..N
       /\ Bug \in Bugs

Devices == 1..D
Fallback == D + 1
Procs == 1..(D + 1)
Entries == 1..N
\* Entry e belongs to one device, which submits its entries in ascending order.
Dev(e) == ((e - 1) % D) + 1
EntStates == {"none", "pending", "done", "refused", "full"}
MsgStates == {"queued", "claimed", "admitted", "answered", "refused"}

VARIABLES
    ent,      \* [Entries -> EntStates] each input, durable on its device
    at,       \* [Entries -> Nat] the inbox position its device sent it at, 0 for none, in memory
    fresh,    \* [Entries -> BOOLEAN] its device never sent it or admitted it, durable
    ack,      \* [Entries -> BOOLEAN] its device knows the journal holds it, in memory
    copy,     \* [Devices -> Seq(Entries)] each device's copy of the log, durable
    open,     \* [Devices -> BOOLEAN] whether the device's process runs
    box,      \* the inbox: a sequence of [e, st, by], where `by` is the claiming term
    journal,  \* the requests the journal admitted, in order
    log,      \* the requests the event log names, in order
    ran,      \* how many of the journal's requests, from the first, ended their turn
    term,     \* the latest lease row's term, which fences appends
    live,     \* that lease has not ended
    clean,    \* its holder released it, or no process ever held one
    mine,     \* [Procs -> Nat] the term each process believes it holds, 0 for none
    woken,    \* the server was asked to start the fallback brain
    crashes, expires, refuses

vars == <<ent, at, fresh, ack, copy, open, box, journal, log, ran, term, live, clean, mine, woken,
          crashes, expires, refuses>>
local == <<ent, at, fresh, ack, copy, open>>
remote == <<box, journal, log, ran>>
lease == <<term, live, clean, mine>>
faults == <<crashes, expires, refuses>>

Range(s) == {s[i] : i \in 1..Len(s)}
Queued == {m \in 1..Len(box) : box[m].st = "queued"}
Fenced(p) == mine[p] # 0 /\ mine[p] = term
\* The message p claimed and has not answered.
Mine(p) == {m \in 1..Len(box) : box[m].by = mine[p] /\ box[m].st \in {"claimed", "admitted"}}
Earlier(e) == {f \in Entries : f < e /\ Dev(f) = Dev(e)}

Init == /\ ent = [e \in Entries |-> "none"] /\ at = [e \in Entries |-> 0]
        /\ fresh = [e \in Entries |-> FALSE]
        /\ ack = [e \in Entries |-> FALSE] /\ copy = [d \in Devices |-> <<>>]
        /\ open = [d \in Devices |-> TRUE] /\ box = <<>> /\ journal = <<>> /\ log = <<>>
        /\ ran = 0 /\ term = 0 /\ live = FALSE /\ clean = TRUE /\ mine = [p \in Procs |-> 0]
        /\ woken = FALSE
        /\ crashes = 0 /\ expires = 0 /\ refuses = 0

-----------------------------------------------------------------------------
\* The device.

\* The user sends an input. It joins the durable pending list at once, or is refused with
\* `pending-full` past the cap. Planted no_cap ignores the cap.
Submit(e) ==
    /\ open[Dev(e)] /\ ent[e] = "none" /\ \A f \in Earlier(e) : ent[f] # "none"
    /\ LET waiting == {f \in Entries : Dev(f) = Dev(e) /\ ent[f] = "pending"}
       IN ent' = [ent EXCEPT ![e] =
              IF Cardinality(waiting) < PendCap \/ Bug = "no_cap" THEN "pending" ELSE "full"]
    /\ fresh' = [fresh EXCEPT ![e] = TRUE]
    /\ UNCHANGED <<at, ack, copy, open, woken>> /\ UNCHANGED <<remote, lease, faults>>

\* The oldest input of its device that the journal is not known to hold. Only it may be on its
\* way, so a lost one is sent again before any later one. Planted send_ahead skips this.
Oldest(e) == /\ ent[e] = "pending" /\ ~ack[e]
             /\ \/ \A f \in Earlier(e) : ent[f] # "pending" \/ ack[f]
                \/ Bug = "send_ahead"

\* A follower appends its message. A row that lands while no lease is live wakes the fallback.
CanSend(e) == /\ open[Dev(e)] /\ Oldest(e) /\ at[e] = 0 /\ mine[Dev(e)] = 0
              /\ Cardinality(Queued) < Cap
Send(e) ==
    /\ CanSend(e)
    /\ box' = Append(box, [e |-> e, st |-> "queued", by |-> 0])
    /\ at' = [at EXCEPT ![e] = Len(box) + 1] /\ fresh' = [fresh EXCEPT ![e] = FALSE]
    /\ woken' = (woken \/ ~live)
    /\ UNCHANGED <<ent, ack, copy, open, journal, log, ran>> /\ UNCHANGED <<lease, faults>>

\* The server refuses the append of the input's message for good, such as for a caller without
\* the right, or the device refuses its own input as the brain. An input that was sent or
\* admitted before may be in the journal, so the device keeps that one. Planted deny_sent
\* refuses it. A host may
\* lose the knowledge that it never sent an input, which only takes this step away.
Deny(e) ==
    /\ open[Dev(e)] /\ Oldest(e) /\ at[e] = 0 /\ (fresh[e] \/ Bug = "deny_sent")
    /\ refuses < MaxRefuse /\ refuses' = refuses + 1
    /\ ent' = [ent EXCEPT ![e] = "refused"]
    /\ UNCHANGED <<at, fresh, ack, copy, open, woken, crashes, expires>>
    /\ UNCHANGED <<remote, lease>>

\* The user takes an input back. Only one that was never sent or admitted leaves, so its place in
\* the list does not matter. Planted withdraw_sent takes back one that a message carried.
Withdraw(e) ==
    /\ open[Dev(e)] /\ ent[e] = "pending" /\ (fresh[e] \/ Bug = "withdraw_sent")
    /\ ent' = [ent EXCEPT ![e] = "refused"]
    /\ UNCHANGED <<at, fresh, ack, copy, open, woken>> /\ UNCHANGED <<remote, lease, faults>>

\* The device reads the answer to its message.
ReadAnswer(e) ==
    /\ open[Dev(e)] /\ ent[e] = "pending" /\ ~ack[e] /\ at[e] # 0
    /\ \/ /\ box[at[e]].st = "answered" /\ ack' = [ack EXCEPT ![e] = TRUE] /\ UNCHANGED ent
       \/ /\ box[at[e]].st = "refused" /\ ent' = [ent EXCEPT ![e] = "refused"] /\ UNCHANGED ack
    /\ UNCHANGED <<at, fresh, copy, open, woken>> /\ UNCHANGED <<remote, lease, faults>>

\* A holder claimed the message and stopped before it answered: its term ended. The device
\* sends the input again under the same id. Planted never_resend waits for the answer.
Lost(e) ==
    /\ open[Dev(e)] /\ ent[e] = "pending" /\ ~ack[e] /\ at[e] # 0 /\ Bug # "never_resend"
    /\ box[at[e]].st \in {"claimed", "admitted"} /\ (box[at[e]].by # term \/ ~live)
    /\ at' = [at EXCEPT ![e] = 0]
    /\ UNCHANGED <<ent, fresh, ack, copy, open, woken>> /\ UNCHANGED <<remote, lease, faults>>

\* Planted trust_old: a device takes a message that an earlier process of it sent as its own.
\* The design ignores one, since the input may have run after that message was refused.
Found(e) ==
    /\ Bug = "trust_old" /\ open[Dev(e)] /\ ent[e] = "pending" /\ ~ack[e] /\ at[e] = 0
    /\ \E m \in 1..Len(box) : box[m].e = e /\ at' = [at EXCEPT ![e] = m]
    /\ UNCHANGED <<ent, fresh, ack, copy, open, woken>> /\ UNCHANGED <<remote, lease, faults>>

\* The device appends the log's next row to its copy.
Copy(d) ==
    /\ open[d] /\ Len(copy[d]) < Len(log)
    /\ copy' = [copy EXCEPT ![d] = Append(copy[d], log[Len(copy[d]) + 1])]
    /\ UNCHANGED <<ent, at, fresh, ack, open, woken>> /\ UNCHANGED <<remote, lease, faults>>

\* An input leaves the pending list once the device knows the journal holds it and its own copy
\* shows it. The log can name a request the journal does not hold yet, so neither suffices
\* alone. Planted drop_on_answer and drop_on_row each use one.
Drop(e) ==
    /\ open[Dev(e)] /\ ent[e] = "pending"
    /\ ack[e] \/ (Bug = "drop_on_row" /\ e \in Range(copy[Dev(e)]))
    /\ e \in Range(copy[Dev(e)]) \/ Bug = "drop_on_answer"
    /\ ent' = [ent EXCEPT ![e] = "done"]
    /\ UNCHANGED <<at, fresh, ack, copy, open, woken>> /\ UNCHANGED <<remote, lease, faults>>

\* A device asks the server to start the fallback brain when no lease is live and either its own
\* input cannot move (its message waits, or the inbox is full) or the last holder stopped
\* without a release, which may leave a turn that no device waits for. A device that can send
\* does so instead, which wakes it too. Planted never_nudge relies on rows alone, and
\* never_rescue asks only for the device's own inputs.
Stuck(e) == /\ ent[e] = "pending" /\ copy[Dev(e)] = log
            /\ \/ at[e] # 0 /\ box[at[e]].st = "queued"
               \/ Oldest(e) /\ at[e] = 0 /\ Cardinality(Queued) >= Cap
Nudge(d) ==
    /\ open[d] /\ ~live /\ ~woken /\ mine[d] = 0 /\ Bug # "never_nudge"
    /\ \A e \in Entries : Dev(e) = d => ~CanSend(e)
    /\ \/ ~clean /\ Bug # "never_rescue"
       \/ \E e \in Entries : Dev(e) = d /\ Stuck(e)
    /\ woken' = TRUE
    /\ UNCHANGED <<local, remote, lease, faults>>

-----------------------------------------------------------------------------
\* The brain: a device with providers, or the fallback.

\* Takes a lease that ended. The fallback starts only when it was woken.
Acquire(p) ==
    /\ ~live /\ mine[p] = 0
    /\ IF p = Fallback THEN woken ELSE p \in Brains /\ open[p]
    /\ term' = term + 1 /\ live' = TRUE /\ clean' = FALSE /\ mine' = [mine EXCEPT ![p] = term + 1]
    /\ woken' = FALSE
    /\ UNCHANGED <<local, remote, faults>>

\* Claims the oldest message (specs/008-inbox X3), one at a time. A holder checks its own term
\* before each claim (`Owner.poll`). Without that check, one that runs on past its deadline claims
\* each message the device sends again after the one before read as lost, without end.
Claim(p) ==
    /\ Fenced(p) /\ live /\ Mine(p) = {} /\ Queued # {}
    /\ LET m == CHOOSE m \in Queued : \A k \in Queued : m <= k
       IN box' = [box EXCEPT ![m].st = "claimed", ![m].by = mine[p]]
    /\ UNCHANGED <<journal, log, ran, woken>> /\ UNCHANGED <<local, lease, faults>>

\* What the holder takes for a request it already admitted. The journal decides. Planted
\* existing_from_log also counts one that only the event log names.
Known(e) == e \in Range(journal) \/ (Bug = "existing_from_log" /\ e \in Range(log))

\* The holder admits the claimed message into the journal, unless the journal holds it. The
\* store refuses the append of a holder whose lease row is not the latest. Planted unfenced
\* lands it, on what the stale holder read before. Planted admit_again ignores the journal.
Admit(p) ==
    /\ Fenced(p) \/ (Bug = "unfenced" /\ mine[p] # 0)
    /\ \E m \in Mine(p) :
        /\ box[m].st = "claimed" /\ box' = [box EXCEPT ![m].st = "admitted"]
        /\ journal' = IF Known(box[m].e) /\ Fenced(p) /\ Bug # "admit_again"
                      THEN journal ELSE Append(journal, box[m].e)
    /\ UNCHANGED <<log, ran, woken>> /\ UNCHANGED <<local, lease, faults>>

\* The holder answers once the journal holds the request.
Answer(p) ==
    /\ Fenced(p)
    /\ \E m \in Mine(p) : box[m].st = "admitted" /\ box' = [box EXCEPT ![m].st = "answered"]
    /\ UNCHANGED <<journal, log, ran, woken>> /\ UNCHANGED <<local, lease, faults>>

\* The engine refuses the request, as with `queue-full`. One the journal holds is never
\* refused. Planted refuse_known refuses that too.
Refuse(p) ==
    /\ Fenced(p) /\ refuses < MaxRefuse
    /\ \E m \in Mine(p) : /\ box[m].st = "claimed"
                          /\ ~Known(box[m].e) \/ Bug = "refuse_known"
                          /\ box' = [box EXCEPT ![m].st = "refused"]
    /\ refuses' = refuses + 1
    /\ UNCHANGED <<journal, log, ran, woken, crashes, expires>> /\ UNCHANGED <<local, lease>>

\* A device that is the brain admits its own input without the inbox, but only when none of
\* its earlier inputs is on its way. A message it sent before it took the lease goes through
\* the inbox. Planted direct_overtakes admits a later input at once.
CanDirect(d, e) == /\ Dev(e) = d /\ open[d] /\ ent[e] = "pending" /\ ~ack[e] /\ at[e] = 0
                   /\ Oldest(e) \/ Bug = "direct_overtakes"
Direct(d, e) ==
    /\ Fenced(d) /\ CanDirect(d, e)
    /\ journal' = IF Known(e) THEN journal ELSE Append(journal, e)
    /\ ack' = [ack EXCEPT ![e] = TRUE] /\ fresh' = [fresh EXCEPT ![e] = FALSE]
    /\ UNCHANGED <<ent, at, copy, open, box, log, ran, woken>> /\ UNCHANGED <<lease, faults>>

\* The holder appends a request's first event to the log. The engine emits it before the
\* journal record lands, so the row may name a request the journal does not hold yet.
Publish(p, e) ==
    /\ Fenced(p) /\ e \notin Range(log)
    /\ \/ e \in Range(journal)
       \/ \E m \in Mine(p) : box[m].e = e /\ box[m].st = "claimed"
       \/ p # Fallback /\ CanDirect(p, e)
    /\ log' = Append(log, e)
    /\ UNCHANGED <<box, journal, ran, woken>> /\ UNCHANGED <<local, lease, faults>>

\* The holder ends the turn of the oldest request that has none, once the log names it. A new
\* holder resumes the turn its predecessor left.
Run(p) ==
    /\ Fenced(p) /\ ran < Len(journal) /\ journal[ran + 1] \in Range(log)
    /\ ran' = ran + 1
    /\ UNCHANGED <<box, journal, log, woken>> /\ UNCHANGED <<local, lease, faults>>

\* Planted copy_first: the holder writes its own copy before the remote log has the row.
CopyFirst(d) ==
    /\ Bug = "copy_first" /\ mine[d] # 0 /\ open[d]
    /\ \E e \in Range(journal) \ Range(copy[d]) : copy' = [copy EXCEPT ![d] = Append(copy[d], e)]
    /\ UNCHANGED <<ent, at, fresh, ack, open, woken>> /\ UNCHANGED <<remote, lease, faults>>

\* The fallback releases once quiet (specs/008-inbox X4). A device keeps the lease while it is open.
Release ==
    /\ Fenced(Fallback) /\ live /\ Queued = {} /\ Mine(Fallback) = {}
    /\ Range(journal) \subseteq Range(log) /\ ran = Len(journal)
    /\ live' = FALSE /\ clean' = TRUE /\ mine' = [mine EXCEPT ![Fallback] = 0]
    /\ UNCHANGED <<term, woken>> /\ UNCHANGED <<local, remote, faults>>

-----------------------------------------------------------------------------
\* Faults and time.

\* A process ends, and with it all it held in memory. Closing an app is the same step.
CrashDevice(d) ==
    /\ crashes < MaxCrash /\ open[d]
    /\ open' = [open EXCEPT ![d] = FALSE] /\ mine' = [mine EXCEPT ![d] = 0]
    /\ at' = [e \in Entries |-> IF Dev(e) = d THEN 0 ELSE at[e]]
    /\ ack' = [e \in Entries |-> IF Dev(e) = d THEN FALSE ELSE ack[e]]
    /\ crashes' = crashes + 1
    /\ UNCHANGED <<ent, fresh, copy, term, live, clean, woken, expires, refuses>>
    /\ UNCHANGED remote
CrashFallback ==
    /\ crashes < MaxCrash /\ (mine[Fallback] # 0 \/ woken)
    /\ mine' = [mine EXCEPT ![Fallback] = 0] /\ woken' = FALSE /\ crashes' = crashes + 1
    /\ UNCHANGED <<term, live, clean, expires, refuses>> /\ UNCHANGED <<local, remote>>
Restart(d) ==
    /\ ~open[d] /\ open' = [open EXCEPT ![d] = TRUE]
    /\ UNCHANGED <<ent, at, fresh, ack, copy, woken>> /\ UNCHANGED <<remote, lease, faults>>

\* The lease of a holder that ended reaches its deadline.
Lapse == /\ live /\ \A p \in Procs : mine[p] # term
         /\ live' = FALSE
         /\ UNCHANGED <<term, clean, mine, woken>> /\ UNCHANGED <<local, remote, faults>>
\* The lease reaches its deadline while its holder still runs.
Expire(p) == /\ expires < MaxExpire /\ live /\ Fenced(p)
             /\ live' = FALSE /\ expires' = expires + 1
             /\ UNCHANGED <<term, clean, mine, woken, crashes, refuses>>
             /\ UNCHANGED <<local, remote>>
\* A holder reads that its lease ended and stops. A device follows from then on.
Notice(p) == /\ mine[p] # 0 /\ (mine[p] # term \/ ~live)
             /\ mine' = [mine EXCEPT ![p] = 0]
             /\ UNCHANGED <<term, live, clean, woken>> /\ UNCHANGED <<local, remote, faults>>

\* Nothing left to do. Under the planted liveness defects an input waits forever, which is the
\* liveness failure, not a deadlock.
Idle == /\ \/ \A e \in Entries : ent[e] # "pending"
           \/ Bug \in {"never_resend", "never_nudge", "never_rescue"}
        /\ UNCHANGED vars

Next == \/ \E e \in Entries : \/ Submit(e) \/ Send(e) \/ Deny(e) \/ Withdraw(e)
                              \/ ReadAnswer(e) \/ Lost(e) \/ Drop(e) \/ Found(e)
        \/ \E d \in Devices : \/ Copy(d) \/ Nudge(d) \/ CrashDevice(d) \/ Restart(d)
                              \/ CopyFirst(d) \/ \E e \in Entries : Direct(d, e)
        \/ \E p \in Procs : \/ Acquire(p) \/ Claim(p) \/ Admit(p) \/ Answer(p) \/ Refuse(p)
                            \/ Run(p) \/ Expire(p) \/ Notice(p) \/ \E e \in Entries : Publish(p, e)
        \/ Release \/ CrashFallback \/ Lapse \/ Idle

Fairness ==
    /\ \A e \in Entries : /\ SF_vars(Send(e)) /\ WF_vars(ReadAnswer(e)) /\ WF_vars(Lost(e))
                          /\ WF_vars(Drop(e))
    /\ \A d \in Devices : /\ WF_vars(Copy(d)) /\ WF_vars(Nudge(d)) /\ WF_vars(Restart(d))
                          /\ \A e \in Entries : WF_vars(Direct(d, e))
    /\ \A p \in Procs : /\ WF_vars(Acquire(p)) /\ WF_vars(Claim(p)) /\ WF_vars(Admit(p))
                        /\ WF_vars(Answer(p)) /\ WF_vars(Notice(p)) /\ WF_vars(Run(p))
                        /\ \A e \in Entries : WF_vars(Publish(p, e))
    /\ WF_vars(Release) /\ WF_vars(Lapse)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
Prefix(a, b) == Len(a) <= Len(b) /\ \A i \in 1..Len(a) : a[i] = b[i]
At(e) == CHOOSE i \in 1..Len(journal) : journal[i] = e

TypeOK == /\ ent \in [Entries -> EntStates] /\ at \in [Entries -> Nat]
          /\ ack \in [Entries -> BOOLEAN] /\ fresh \in [Entries -> BOOLEAN]
          /\ open \in [Devices -> BOOLEAN]
          /\ \A m \in 1..Len(box) : box[m].e \in Entries /\ box[m].st \in MsgStates
          /\ ran \in 0..Len(journal) /\ clean \in BOOLEAN
          /\ term \in Nat /\ live \in BOOLEAN /\ mine \in [Procs -> 0..term]
          /\ woken \in BOOLEAN /\ crashes \in 0..MaxCrash /\ expires \in 0..MaxExpire
          /\ refuses \in 0..MaxRefuse

\* F1. Every input a device keeps ends: the device sees it admitted, or refused.
EveryInputEnds == \A e \in Entries : (ent[e] = "pending") ~> (ent[e] \in {"done", "refused"})

\* F2. The journal admits an input at most once.
AdmittedOnce == \A i, j \in 1..Len(journal) : journal[i] = journal[j] => i = j

\* F3. The journal admits one device's inputs in the order the device sent them.
InOrder == \A e \in Range(journal) : \A f \in Earlier(e) :
    \/ ent[f] \in {"refused", "full"}
    \/ f \in Range(journal) /\ At(f) < At(e)

\* F4. An input leaves the pending list only for a copy that shows it.
NoGap == \A e \in Entries : ent[e] = "done" => e \in Range(copy[Dev(e)])

\* F5. An input a device dropped as done is in the journal, so a later brain runs it.
NothingLost == \A e \in Entries : ent[e] = "done" => e \in Range(journal)

\* F6. A device's copy is a prefix of the remote log.
CopyIsPrefix == \A d \in Devices : Prefix(copy[d], log)

\* F7. An input reported as refused never runs.
RefusedNeverRuns == \A e \in Entries : ent[e] \in {"refused", "full"} => e \notin Range(journal)

\* F8. A device keeps at most PendCap pending inputs.
PendingBounded == \A d \in Devices :
    Cardinality({e \in Entries : Dev(e) = d /\ ent[e] = "pending"}) <= PendCap

\* F9. Every turn the journal admits ends, also one whose brain stopped after every device
\* saw its request.
TurnsEnd == \A i \in Entries : (Len(journal) >= i) ~> (ran >= i)

\* Witnesses: each must be violated, which shows the design config reaches the path.
\* A resent input finds the request its first message already admitted.
WitnessExisting == ~\E m, k \in 1..Len(box) : m < k /\ box[m].e = box[k].e
                       /\ box[m].st = "admitted" /\ box[k].st = "answered"
\* The log names a request whose holder died before the journal held it.
WitnessEarlyRow == ~\E e \in Range(log) \ Range(journal) : e \in Range(copy[Dev(e)]) /\ ~live
\* The brain moved from a device to the fallback, or back, with an input open.
WitnessMove == ~(term >= 2 /\ mine[Fallback] # 0 /\ \E m \in 1..Len(box) :
                    box[m].by # 0 /\ box[m].by < term /\ ent[box[m].e] = "pending")
\* A device admitted its own input as the brain.
WitnessDirect == ~\E e \in Range(journal) : \A m \in 1..Len(box) : box[m].e # e
=============================================================================
