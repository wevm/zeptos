-------------------------------- MODULE Queue --------------------------------
(***************************************************************************)
(* A session's prompt queue (the `queue` core, written before its code)   *)
(* and the world around it. A prompt sent while a request runs waits in   *)
(* the queue and runs after the requests before it, oldest first. A       *)
(* queued request may instead be steered into the running turn, which     *)
(* reads it at its next step boundary. The module decides and the engine  *)
(* acts. Each reaction is folded into the world action that triggers it.  *)
(*                                                                         *)
(* The world: the host sends requests 1..N in any order, moves, steers,   *)
(* or cancels queued ones, and cancels the running one. A running turn       *)
(* makes up to MaxSteps model calls: a reply with tool calls leads to the *)
(* next call, a reply without them holds the turn (specs/001-turn L6), and a   *)
(* call may fail. A hold with no steer unread closes the turn, which may  *)
(* still make calls that enforce an output or follow a Stop hook, and     *)
(* then ends. A turn takes at most MaxSteers steers, so a host that   *)
(* keeps steering cannot hold a turn open. Bug selects one planted defect,*)
(* and check.tsv names the law that must catch it.                        *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS N, Cap, MaxSteps, MaxSteers, Bug

Bugs == {"none", "start_while_running", "newest_first", "resend_enqueues",
         "steer_and_run", "complete_with_pending", "run_cancelled", "no_cap",
         "stuck_after_finish", "no_steer_cap", "steer_after_close"}

ASSUME /\ N \in 1..8 /\ Cap \in 1..N /\ MaxSteps \in 1..4 /\ MaxSteers \in 1..N
       /\ Bug \in Bugs

Ids    == 1..N
States == {"absent", "queued", "running", "completed", "failed", "cancelled"}
Ended  == {"completed", "failed", "cancelled"}

Range(s) == {s[x] : x \in DOMAIN s}
Without(s, i) == SelectSeq(s, LAMBDA x : x # i)

VARIABLES
    state,     \* [Ids -> States]
    queue,     \* the queued requests in the order they start
    rank,      \* [Ids -> 0..N] each request's place in the host's order: when it was first
               \* sent, swapped with its neighbour's by a move, 0 before
    clock,     \* the next send's number
    turn,      \* the running request, 0 when none runs
    accepting, \* the running turn still takes steers. A running turn that does not is closing
    pending,   \* steers the running turn accepted and has not read, in order
    taken,     \* steers the running turn accepted, read or not
    steps,     \* model calls the running turn made
    into,      \* [Ids -> 0..N] the turn a steered request went into, 0 when not steered
    reads,     \* [Ids -> Nat] how often each request's prompt reached the model (history)
    withdrawn, \* [Ids -> BOOLEAN] cancelled while queued (history)
    slotless,  \* a send with steer went into the turn past a full queue (history)
    stuck      \* planted stuck_after_finish: the drive guard was not released

vars == <<state, queue, rank, clock, turn, accepting, pending, taken, steps, into, reads,
          withdrawn, slotless, stuck>>

Init == /\ state = [i \in Ids |-> "absent"] /\ queue = <<>> /\ rank = [i \in Ids |-> 0]
        /\ clock = 1 /\ turn = 0 /\ accepting = FALSE /\ pending = <<>> /\ taken = 0
        /\ steps = 0 /\ into = [i \in Ids |-> 0] /\ reads = [i \in Ids |-> 0]
        /\ withdrawn = [i \in Ids |-> FALSE] /\ slotless = FALSE /\ stuck = FALSE

\* The host sends request i. A new id joins the back of the queue unless the queue is full,
\* which refuses it with queue-full and changes nothing. A known id returns that request,
\* or a conflict for other text, and changes nothing. Planted no_cap ignores the cap, and
\* planted resend_enqueues queues a known queued id again.
Send(i) ==
    \/ /\ state[i] = "absent"
       /\ Len(queue) < Cap \/ Bug = "no_cap"
       /\ state' = [state EXCEPT ![i] = "queued"] /\ queue' = Append(queue, i)
       /\ rank' = [rank EXCEPT ![i] = clock] /\ clock' = clock + 1
       /\ UNCHANGED <<turn, accepting, pending, taken, steps, into, reads, withdrawn, slotless,
                      stuck>>
    \/ /\ Bug = "resend_enqueues" /\ state[i] = "queued" /\ Len(queue) < Cap
       /\ queue' = Append(queue, i)
       /\ UNCHANGED <<state, rank, clock, turn, accepting, pending, taken, steps, into, reads,
                      withdrawn, slotless, stuck>>

\* Whether the running turn takes another steer. Planted no_steer_cap ignores the cap, and planted
\* steer_after_close ignores that the turn is closing.
Takes == /\ turn # 0
         /\ accepting \/ Bug = "steer_after_close"
         /\ taken < MaxSteers \/ Bug = "no_steer_cap"

\* The host sends request i with steer, and a running turn that still takes steers takes it
\* at once: it needs no queue slot and ends cancelled with steered. A turn that takes no more
\* steers leaves it to Send, which queues it to run on its own.
SendSteer(i) ==
    /\ state[i] = "absent" /\ Takes
    /\ state' = [state EXCEPT ![i] = "cancelled"]
    /\ rank' = [rank EXCEPT ![i] = clock] /\ clock' = clock + 1
    /\ pending' = Append(pending, i) /\ taken' = taken + 1
    /\ into' = [into EXCEPT ![i] = turn]
    /\ slotless' = (slotless \/ Len(queue) = Cap)
    /\ UNCHANGED <<queue, turn, accepting, steps, reads, withdrawn, stuck>>

\* The turn reads its pending steers before a model call. Each steered prompt reaches the
\* model once, in the order the steers were accepted.
Read(p) == [x \in Ids |-> IF x \in Range(p) THEN reads[x] + 1 ELSE reads[x]]

\* With no request running, the first queued request starts and sends its first call.
\* Planted start_while_running ignores the running one, planted newest_first takes the back
\* of the queue, and planted stuck_after_finish leaves the drive guard held after a turn ends.
Start ==
    /\ queue # <<>>
    /\ turn = 0 \/ Bug = "start_while_running"
    /\ ~stuck
    /\ LET i == IF Bug = "newest_first" THEN queue[Len(queue)] ELSE Head(queue)
       IN /\ state' = [state EXCEPT ![i] = "running"]
          /\ queue' = Without(queue, i)
          /\ reads' = [reads EXCEPT ![i] = reads[i] + 1]
          /\ turn' = i
    /\ accepting' = TRUE /\ pending' = <<>> /\ taken' = 0 /\ steps' = 1
    /\ UNCHANGED <<rank, clock, into, withdrawn, slotless, stuck>>

\* The host steers queued request i. A running turn that still takes steers accepts it, and
\* the request ends cancelled with steered. Otherwise, or once the turn took MaxSteers steers
\* (Q9), it stays queued (not-running). Planted steer_and_run leaves the steered request in the
\* queue as well.
Steer(i) ==
    /\ state[i] = "queued" /\ Takes
    /\ pending' = Append(pending, i) /\ taken' = taken + 1
    /\ into' = [into EXCEPT ![i] = turn]
    /\ IF Bug = "steer_and_run"
       THEN UNCHANGED <<state, queue>>
       ELSE /\ state' = [state EXCEPT ![i] = "cancelled"]
            /\ queue' = Without(queue, i)
    /\ UNCHANGED <<rank, clock, turn, accepting, steps, reads, withdrawn, slotless, stuck>>

\* The host moves queued request i ahead of the one before it, and the two swap places in the
\* host's order. A move by more places is several of these, and a move toward the back is this
\* move of the request behind.
MoveUp(i) ==
    /\ state[i] = "queued"
    /\ \E k \in 2..Len(queue) :
        /\ queue[k] = i
        /\ queue' = [queue EXCEPT ![k - 1] = i, ![k] = queue[k - 1]]
        /\ rank' = [rank EXCEPT ![i] = rank[queue[k - 1]], ![queue[k - 1]] = rank[i]]
    /\ UNCHANGED <<state, clock, turn, accepting, pending, taken, steps, into, reads, withdrawn,
                   slotless, stuck>>

\* The host cancels queued request i: it ends cancelled without running. Planted
\* run_cancelled acknowledges the cancel and leaves the request queued, so it runs later.
CancelQueued(i) ==
    /\ state[i] = "queued"
    /\ withdrawn' = [withdrawn EXCEPT ![i] = TRUE]
    /\ IF Bug = "run_cancelled"
       THEN UNCHANGED <<state, queue>>
       ELSE /\ state' = [state EXCEPT ![i] = "cancelled"]
            /\ queue' = Without(queue, i)
    /\ UNCHANGED <<rank, clock, turn, accepting, pending, taken, steps, into, reads, slotless,
                   stuck>>

\* The running turn ends. Steers it accepted and never read end with it.
Finish(outcome) ==
    /\ state' = [state EXCEPT ![turn] = outcome]
    /\ turn' = 0 /\ accepting' = FALSE /\ pending' = <<>> /\ taken' = 0 /\ steps' = 0
    /\ stuck' = (Bug = "stuck_after_finish")
    /\ UNCHANGED <<queue, rank, clock, into, reads, withdrawn, slotless>>

\* A reply with tool calls: the next call reads the pending steers.
Round ==
    /\ turn # 0 /\ accepting /\ steps < MaxSteps
    /\ reads' = Read(pending) /\ pending' = <<>> /\ steps' = steps + 1
    /\ UNCHANGED <<state, queue, rank, clock, turn, accepting, taken, into, withdrawn,
                   slotless, stuck>>

\* A reply without tool calls holds the turn. Pending steers send the next call, which
\* reads them. With none pending the turn closes and stops taking steers, in one step,
\* so a steer either lands before and is read or lands after and stays queued. A turn has no
\* step limit, so `steps` stops counting at MaxSteps, which bounds only the world's replies
\* with tool calls. Planted complete_with_pending closes without looking.
Hold ==
    /\ turn # 0 /\ accepting
    /\ IF pending = <<>> \/ Bug = "complete_with_pending"
       THEN /\ accepting' = FALSE
            /\ UNCHANGED <<state, queue, rank, clock, turn, pending, taken, steps, into, reads,
                           withdrawn, slotless, stuck>>
       ELSE /\ reads' = Read(pending) /\ pending' = <<>>
            /\ steps' = IF steps < MaxSteps THEN steps + 1 ELSE steps
            /\ UNCHANGED <<state, queue, rank, clock, turn, accepting, taken, into, withdrawn,
                           slotless, stuck>>

\* A closing turn makes one more call: it enforces an output, follows a Stop hook, or answers a
\* tool call of such a call. It reads no steer.
Extra ==
    /\ turn # 0 /\ ~accepting /\ steps < MaxSteps
    /\ steps' = steps + 1
    /\ UNCHANGED <<state, queue, rank, clock, turn, accepting, pending, taken, into, reads,
                   withdrawn, slotless, stuck>>

\* A closing turn ends completed.
End == turn # 0 /\ ~accepting /\ Finish("completed")

\* A model call fails after its retries, or the host cancels the running request.
Fail   == turn # 0 /\ Finish("failed")
Cancel == turn # 0 /\ Finish("cancelled")

\* Nothing left to do. Without this TLC reports the end of every behavior as a deadlock.
Idle == /\ turn = 0 /\ (queue = <<>> \/ stuck) /\ UNCHANGED vars

Next == \/ \E i \in Ids : Send(i) \/ SendSteer(i) \/ Steer(i) \/ MoveUp(i) \/ CancelQueued(i)
        \/ Start \/ Round \/ Hold \/ Extra \/ End \/ Fail \/ Cancel \/ Idle

\* The engine starts queued work, a running turn keeps replying until it holds, and a closing turn
\* ends.
Fairness == WF_vars(Start) /\ WF_vars(Hold) /\ WF_vars(End)

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK == /\ state \in [Ids -> States] /\ queue \in Seq(Ids) /\ rank \in [Ids -> 0..N]
          /\ clock \in 1..(N + 1) /\ turn \in 0..N /\ accepting \in BOOLEAN
          /\ pending \in Seq(Ids) /\ taken \in 0..N /\ steps \in 0..MaxSteps
          /\ into \in [Ids -> 0..N] /\ reads \in [Ids -> Nat] /\ withdrawn \in [Ids -> BOOLEAN]
          /\ slotless \in BOOLEAN /\ stuck \in BOOLEAN

\* Q1. At most one request runs.
OneRunning == Cardinality({i \in Ids : state[i] = "running"}) <= 1

\* Q2. Requests start in the host's order, the order they were sent unless the host moved one:
\* nothing ranked before the running request is still queued.
StartsInOrder == turn # 0 => \A i \in Range(queue) : rank[i] > rank[turn]

\* Q3. A request id names one request: the queue holds each queued request once and nothing
\* else.
OneSlotPerId == /\ Range(queue) = {i \in Ids : state[i] = "queued"}
                /\ Len(queue) = Cardinality(Range(queue))

\* Q4. A prompt reaches the model at most once: it runs on its own or is read as a steer.
PromptReadOnce == \A i \in Ids : reads[i] <= 1

\* Q5. A steer is never lost while its turn goes on: a steered prompt is read, or still
\* pending in its running turn, or its turn ended failed or cancelled.
NoLostSteer == \A i \in Ids :
    into[i] # 0 => \/ reads[i] = 1
                   \/ (turn = into[i] /\ i \in Range(pending))
                   \/ state[into[i]] \in {"failed", "cancelled"}

\* Q6. A request cancelled while queued never runs.
CancelledNeverRuns == \A i \in Ids : withdrawn[i] => state[i] = "cancelled"

\* Q7. The queue holds at most Cap requests.
QueueBounded == Len(queue) <= Cap

\* Q8. Every request sent ends.
EveryRequestEnds == \A i \in Ids : (state[i] \in {"queued", "running"}) ~> (state[i] \in Ended)

\* Q9. A turn takes at most MaxSteers steers, so each hold that a steer extends counts toward
\* a bound and Q8 needs no fairness of the host's steers.
SteersBounded == taken <= MaxSteers

\* Witnesses: each must be violated, which shows the design config reaches the path.
\* A steered prompt is read by the turn it went into.
WitnessSteerRead == ~\E i \in Ids : into[i] # 0 /\ reads[i] = 1
\* The queue fills to its cap, so a further send is refused.
WitnessQueueFull == Len(queue) < Cap
\* A steer waits queued while its turn runs, since the turn took MaxSteers steers.
WitnessSteerCap == ~(turn # 0 /\ accepting /\ taken = MaxSteers /\ queue # <<>>)
\* A request waits while its running turn closes and makes one more call.
WitnessExtraCall == ~(turn # 0 /\ ~accepting /\ steps = MaxSteps /\ queue # <<>>)
\* A send with steer goes into the turn while the queue is full.
WitnessSteerPastFullQueue == ~slotless
=============================================================================
