-------------------------------- MODULE Hands --------------------------------
(***************************************************************************)
(* A brain's ledger of hand requests (the `hands` core) and its world:    *)
(* calls of S sessions go to one hand, which may restart as a new runtime *)
(* and lose what it held, and the connection may drop and lose the frames *)
(* in flight. The host attaches the hand before the first call and starts *)
(* each brain with an empty ledger, so the model has no provisioning and  *)
(* no brain restart.                                                      *)
(*                                                                         *)
(* The brain admits a call with a durable step, records a request row,   *)
(* sends the request on the connection it recorded on, stores the reply   *)
(* row, acks it, and commits the outcome with a second durable step. A    *)
(* request whose connection dropped is resumed on the next connection to  *)
(* the same runtime, and answered `unknown` when the hand restarted       *)
(* (HAND_RESTARTED) or the operation deadline passed (NOT_ANSWERED). The  *)
(* hand runs a request once, keeps each reply until it is acked, sends it *)
(* again on `resume`, and answers `resume` for an id it never received   *)
(* with NOT_RECEIVED, which commits `not dispatched`.                     *)
(*                                                                         *)
(* A value names the call it answers and the runtime that ran it, so a    *)
(* reply stored for the wrong call or session is visible. Each planted    *)
(* defect is selected by one Bug constant, named after the law's mutation *)
(* in specs/011-hands/README.md.                                               *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS S, C, MaxEnv, Bug

Bugs == {"none", "leak_key", "resend_unknown", "cross_replies", "skip_record", "ack_before_store",
         "forget_pending", "mangle_runtime"}

ASSUME /\ S \in 1..2 /\ C \in 1..3 /\ MaxEnv \in 0..3 /\ Bug \in Bugs

X == (1..S) \X (1..C)
MaxRt == MaxEnv
Rts == 0..MaxRt
MaxConn == 2 * MaxEnv + 1
NR == [call |-> <<0, 0>>, rt |-> 98]
Values == [call : X, rt : Rts]
None == [call |-> <<0, 0>>, rt |-> 99]

\* The call whose row a planted defect stores a reply under.
Other(x) == <<x[1], IF x[2] = C THEN 1 ELSE x[2] + 1>>
Partner(x) == <<IF x[1] = S THEN 1 ELSE x[1] + 1, x[2]>>
StoreAt(x) == CASE Bug = "cross_replies" -> Other(x)
                [] Bug = "mangle_runtime" -> Partner(x)
                [] OTHER -> x

Phases == {"new", "admitted", "recorded", "sent", "replied", "stored", "acked", "unknown", "done"}

VARIABLES
    step,       \* the durable log step of each call: none, admitted, or answered
    row,        \* each call's request row: none, request, or reply
    rowRt,      \* the runtime a request row was recorded for
    rowVal,     \* the reply a row stores: a value, or NR
    rowFrom,    \* the call whose reply a row stores
    outcome,    \* the committed outcome: none, value, not_dispatched, or unknown
    outVal,     \* the committed value
    bpc,        \* the brain's phase of each call
    recConn,    \* the connection a call's request was recorded on
    got,        \* the reply the brain read for a call, before storing it
    gotFrom,    \* the call that reply answered
    conn,       \* the connection number, raised by each connect
    up,         \* a connection is up
    hrt,        \* the hand's runtime
    hrun,       \* calls the hand runs
    hret,       \* the reply the hand keeps for each call until it is acked, or None
    runs,       \* how many times each call ran on the hand
    runRt,      \* the runtime of a call's last run
    toHand,     \* frames in flight to the hand
    toBrain,    \* frames in flight to the brain
    exposed,    \* the hand restarted while the call was uncommitted
    late,       \* the operation deadline passed for the call
    folded,     \* every request reached the hand after its row
    ackEarly,   \* the hand saw an ack before the reply's row
    viaResume,  \* calls whose kept reply the hand sent again on resume
    envUsed

vars == <<step, row, rowRt, rowVal, rowFrom, outcome, outVal, bpc, recConn, got, gotFrom, conn, up,
          hrt, hrun, hret, runs, runRt, toHand, toBrain, exposed, late, folded, ackEarly,
          viaResume, envUsed>>

log == <<step, row, rowRt, rowVal, rowFrom, outcome, outVal>>
hand == <<hrt, hrun, hret, runs, runRt>>
env == <<exposed, late, viaResume, envUsed>>

TypeOK ==
    /\ step \in [X -> {"none", "admitted", "answered"}]
    /\ row \in [X -> {"none", "request", "reply"}]
    /\ rowRt \in [X -> Rts] /\ rowVal \in [X -> Values \cup {NR, None}]
    /\ outcome \in [X -> {"none", "value", "not_dispatched", "unknown"}]
    /\ bpc \in [X -> Phases] /\ recConn \in [X -> 0..MaxConn] /\ conn \in 0..MaxConn
    /\ up \in BOOLEAN /\ hrt \in Rts /\ hrun \subseteq X
    /\ hret \in [X -> Values \cup {None}] /\ runs \in [X -> Nat]
    /\ viaResume \subseteq X

Init ==
    /\ step = [x \in X |-> "none"] /\ row = [x \in X |-> "none"] /\ rowRt = [x \in X |-> 0]
    /\ rowVal = [x \in X |-> None] /\ rowFrom = [x \in X |-> x]
    /\ outcome = [x \in X |-> "none"] /\ outVal = [x \in X |-> None]
    /\ bpc = [x \in X |-> "new"] /\ recConn = [x \in X |-> 0]
    /\ got = [x \in X |-> None] /\ gotFrom = [x \in X |-> x]
    /\ conn = 0 /\ up = FALSE
    /\ hrt = 0 /\ hrun = {} /\ hret = [x \in X |-> None] /\ runs = [x \in X |-> 0]
    /\ runRt = [x \in X |-> 0] /\ toHand = {} /\ toBrain = {}
    /\ exposed = [x \in X |-> FALSE] /\ late = [x \in X |-> FALSE]
    /\ folded = TRUE /\ ackEarly = FALSE /\ viaResume = {}
    /\ envUsed = 0

\* The brain reaches a hand operation: the step that admits it is durable.
Admit(x) ==
    /\ bpc[x] = "new"
    /\ step' = [step EXCEPT ![x] = "admitted"] /\ bpc' = [bpc EXCEPT ![x] = "admitted"]
    /\ UNCHANGED <<row, rowRt, rowVal, rowFrom, outcome, outVal, recConn, got, gotFrom, conn, up,
                   hand, toHand, toBrain, env, folded, ackEarly>>

\* The hand connects and sends its catalog, which names its runtime.
Connect ==
    /\ ~up /\ conn < MaxConn
    /\ up' = TRUE /\ conn' = conn + 1 /\ toHand' = {} /\ toBrain' = {}
    /\ UNCHANGED <<log, bpc, recConn, got, gotFrom, hand, env, folded, ackEarly>>

\* The brain records the request row for the live runtime. Planted skip_record sends the request
\* without one.
Record(x) ==
    /\ bpc[x] = "admitted" /\ up
    /\ IF Bug = "skip_record"
         THEN /\ toHand' = toHand \cup {<<"request", x, FALSE>>}
              /\ bpc' = [bpc EXCEPT ![x] = "sent"] /\ UNCHANGED <<row, rowRt>>
         ELSE /\ row' = [row EXCEPT ![x] = "request"] /\ rowRt' = [rowRt EXCEPT ![x] = hrt]
              /\ bpc' = [bpc EXCEPT ![x] = "recorded"] /\ UNCHANGED toHand
    /\ recConn' = [recConn EXCEPT ![x] = conn]
    /\ UNCHANGED <<step, rowVal, rowFrom, outcome, outVal, got, gotFrom, conn, up,
                   hand, toBrain, env, folded, ackEarly>>

\* The brain sends the request on the connection it recorded on. Planted leak_key adds the
\* brain's credential to the frame.
Send(x) ==
    /\ bpc[x] = "recorded" /\ up /\ recConn[x] = conn
    /\ toHand' = toHand \cup {<<"request", x, Bug = "leak_key">>}
    /\ bpc' = [bpc EXCEPT ![x] = "sent"]
    /\ UNCHANGED <<log, recConn, got, gotFrom, conn, up, hand, toBrain, env, folded, ackEarly>>

\* After a reconnect, a request recorded on an older connection is resumed on the same runtime,
\* or answered unknown when the hand restarted (HAND_RESTARTED). Planted resend_unknown sends it
\* again to the new runtime. Planted forget_pending never resumes it.
Recover(x) ==
    /\ Bug # "forget_pending"
    /\ bpc[x] \in {"recorded", "sent"} /\ up /\ recConn[x] # conn
    /\ recConn' = [recConn EXCEPT ![x] = conn]
    /\ IF rowRt[x] = hrt
         THEN /\ toHand' = toHand \cup {<<"resume", x, FALSE>>}
              /\ bpc' = [bpc EXCEPT ![x] = "sent"] /\ UNCHANGED rowRt
         ELSE IF Bug = "resend_unknown"
           THEN /\ toHand' = toHand \cup {<<"request", x, FALSE>>}
                /\ rowRt' = [rowRt EXCEPT ![x] = hrt]
                /\ bpc' = [bpc EXCEPT ![x] = "sent"]
           ELSE /\ bpc' = [bpc EXCEPT ![x] = "unknown"] /\ UNCHANGED <<toHand, rowRt>>
    /\ UNCHANGED <<step, row, rowVal, rowFrom, outcome, outVal, got, gotFrom, conn, up,
                   hand, toBrain, env, folded, ackEarly>>

\* The brain reads a reply. Planted ack_before_store acks it before the row is stored.
Receive(x) ==
    /\ \E f \in toBrain :
         /\ f[1] = x /\ bpc[x] = "sent" /\ up
         /\ got' = [got EXCEPT ![x] = f[2]] /\ gotFrom' = [gotFrom EXCEPT ![x] = x]
         /\ toBrain' = toBrain \ {f}
         /\ toHand' = IF Bug = "ack_before_store" THEN toHand \cup {<<"ack", x, FALSE>>} ELSE toHand
         /\ bpc' = [bpc EXCEPT ![x] = "replied"]
    /\ UNCHANGED <<log, recConn, conn, up, hand, env, folded,
                   ackEarly>>

\* The brain stores the reply row. Planted cross_replies and mangle_runtime store it under
\* another call's row.
Store(x) ==
    /\ bpc[x] = "replied"
    /\ LET at == StoreAt(x) IN
         /\ row' = [row EXCEPT ![at] = "reply"] /\ rowVal' = [rowVal EXCEPT ![at] = got[x]]
         /\ rowFrom' = [rowFrom EXCEPT ![at] = x]
    /\ bpc' = [bpc EXCEPT ![x] = IF Bug = "ack_before_store" THEN "acked" ELSE "stored"]
    /\ UNCHANGED <<step, rowRt, outcome, outVal, recConn, got, gotFrom, conn, up,
                   hand, toHand, toBrain, env, folded, ackEarly>>

\* The brain acks a stored reply.
Ack(x) ==
    /\ bpc[x] = "stored" /\ up
    /\ toHand' = toHand \cup {<<"ack", x, FALSE>>} /\ bpc' = [bpc EXCEPT ![x] = "acked"]
    /\ UNCHANGED <<log, recConn, got, gotFrom, conn, up, hand, toBrain, env, folded, ackEarly>>

\* The brain commits the outcome its row holds, or unknown, with the step that answers the call.
Commit(x) ==
    /\ bpc[x] \in {"acked", "unknown"}
    /\ step' = [step EXCEPT ![x] = "answered"] /\ bpc' = [bpc EXCEPT ![x] = "done"]
    /\ CASE bpc[x] = "unknown" ->
              outcome' = [outcome EXCEPT ![x] = "unknown"] /\ UNCHANGED outVal
         [] rowVal[x] = NR ->
              outcome' = [outcome EXCEPT ![x] = "not_dispatched"] /\ UNCHANGED outVal
         [] row[x] = "reply" ->
              /\ outcome' = [outcome EXCEPT ![x] = "value"]
              /\ outVal' = [outVal EXCEPT ![x] = rowVal[x]]
         \* A defect stored this call's reply under another row: commit what this row holds.
         [] OTHER -> outcome' = [outcome EXCEPT ![x] = "unknown"] /\ UNCHANGED outVal
    /\ UNCHANGED <<row, rowRt, rowVal, rowFrom, recConn, got, gotFrom, conn, up,
                   hand, toHand, toBrain, env, folded, ackEarly>>

Brain(x) == Admit(x) \/ Record(x) \/ Send(x) \/ Recover(x) \/ Receive(x) \/ Store(x) \/ Ack(x)
            \/ Commit(x)

\* The hand reads a request: a kept reply is sent again, a running one is left, and a new one
\* runs once.
ReadRequest(f) ==
    LET x == f[2] IN
    /\ f[1] = "request" /\ up
    /\ toHand' = toHand \ {f}
    /\ folded' = (folded /\ row[x] # "none")
    /\ CASE hret[x] # None ->
              toBrain' = toBrain \cup {<<x, hret[x]>>} /\ UNCHANGED <<hrun, runs, runRt>>
         [] x \in hrun -> UNCHANGED <<toBrain, hrun, runs, runRt>>
         [] OTHER ->
              /\ hrun' = hrun \cup {x} /\ runs' = [runs EXCEPT ![x] = runs[x] + 1]
              /\ runRt' = [runRt EXCEPT ![x] = hrt] /\ UNCHANGED toBrain
    /\ UNCHANGED <<log, bpc, recConn, got, gotFrom, conn, up, hrt, hret, env, ackEarly>>

ReadAck(f) ==
    /\ f[1] = "ack" /\ up
    /\ toHand' = toHand \ {f} /\ hret' = [hret EXCEPT ![f[2]] = None]
    /\ ackEarly' = (ackEarly \/ row[f[2]] # "reply")
    /\ UNCHANGED <<log, bpc, recConn, got, gotFrom, conn, up, hrt, hrun, runs, runRt,
                   toBrain, env, folded>>

ReadResume(f) ==
    LET x == f[2] IN
    /\ f[1] = "resume" /\ up
    /\ toHand' = toHand \ {f}
    /\ CASE hret[x] # None ->
              toBrain' = toBrain \cup {<<x, hret[x]>>} /\ viaResume' = viaResume \cup {x}
         [] x \in hrun -> UNCHANGED <<toBrain, viaResume>>
         [] OTHER -> toBrain' = toBrain \cup {<<x, NR>>} /\ UNCHANGED viaResume
    /\ UNCHANGED <<log, bpc, recConn, got, gotFrom, conn, up, hand, exposed, late,
                   envUsed, folded, ackEarly>>

\* A running call finishes: the hand keeps the reply and sends it.
Finish(x) ==
    /\ x \in hrun /\ up
    /\ hrun' = hrun \ {x} /\ hret' = [hret EXCEPT ![x] = [call |-> x, rt |-> hrt]]
    /\ toBrain' = toBrain \cup {<<x, [call |-> x, rt |-> hrt]>>}
    /\ UNCHANGED <<log, bpc, recConn, got, gotFrom, conn, up, hrt, runs, runRt, toHand,
                   env, folded, ackEarly>>

\* One frame per call and kind, named by the call so TLC labels each step with it.
HandRequest(x) == \E c \in BOOLEAN : <<"request", x, c>> \in toHand /\ ReadRequest(<<"request", x, c>>)
HandAck(x) == <<"ack", x, FALSE>> \in toHand /\ ReadAck(<<"ack", x, FALSE>>)
HandResume(x) == <<"resume", x, FALSE>> \in toHand /\ ReadResume(<<"resume", x, FALSE>>)

Hand == \E x \in X : HandRequest(x) \/ HandAck(x) \/ HandResume(x) \/ Finish(x)

EnvOk == envUsed < MaxEnv

\* The connection drops and the frames in flight are lost.
Drop ==
    /\ EnvOk /\ up
    /\ up' = FALSE /\ toHand' = {} /\ toBrain' = {} /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<log, bpc, recConn, got, gotFrom, conn, hand, exposed, late, viaResume, folded, ackEarly>>

\* The hand restarts as a new runtime and loses what it ran and kept.
Restart ==
    /\ EnvOk /\ hrt < MaxRt
    /\ hrt' = hrt + 1 /\ hrun' = {} /\ hret' = [x \in X |-> None]
    /\ up' = FALSE /\ toHand' = {} /\ toBrain' = {} /\ envUsed' = envUsed + 1
    /\ exposed' = [x \in X |-> exposed[x] \/ outcome[x] = "none"]
    /\ UNCHANGED <<log, bpc, recConn, got, gotFrom, conn, runs, runRt, late, viaResume, folded, ackEarly>>

\* A sent request passes its operation deadline (NOT_ANSWERED).
Deadline(x) ==
    /\ EnvOk /\ bpc[x] = "sent"
    /\ bpc' = [bpc EXCEPT ![x] = "unknown"] /\ late' = [late EXCEPT ![x] = TRUE]
    /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<log, recConn, got, gotFrom, conn, up, hand, toHand, toBrain,
                   exposed, viaResume, folded, ackEarly>>

Settled == \A x \in X : outcome[x] # "none"

Idle == Settled /\ UNCHANGED vars

Next ==
    \/ \E x \in X : Admit(x) \/ Record(x) \/ Send(x) \/ Recover(x) \/ Receive(x) \/ Store(x)
                     \/ Ack(x) \/ Commit(x) \/ Deadline(x)
    \/ \E x \in X : HandRequest(x) \/ HandAck(x) \/ HandResume(x) \/ Finish(x)
    \/ Connect
    \/ Drop \/ Restart
    \/ Idle

Spec == Init /\ [][Next]_vars
        /\ \A x \in X : WF_vars(Brain(x))
        /\ WF_vars(Connect) /\ WF_vars(Hand)

\* H1. No frame to a hand carries a credential.
NoCredential == \A f \in toHand : ~f[3]

\* H2. A call runs at most once on its hand.
Once == \A x \in X : runs[x] <= 1

\* H3. A committed outcome is what happened.
Honest == \A x \in X :
    /\ outcome[x] = "value" => (runs[x] = 1 /\ outVal[x] = [call |-> x, rt |-> runRt[x]])
    /\ outcome[x] = "not_dispatched" => runs[x] = 0
    /\ outcome[x] = "unknown" => (exposed[x] \/ late[x])

\* H4. A hand receives a request only after its step and its request row are durable.
Folded == folded

\* H5. The brain acks a reply only after it is stored.
AckAfterStore == ~ackEarly

\* H6. Every call ends with a stored reply, a stored unknown outcome, or a cancel.
Settles == <>Settled

\* H9. A reply is stored only for the session it answers.
Routed == \A x \in X : row[x] = "reply" => rowFrom[x][1] = x[1]

\* Witnesses: each must be violated, which shows the design config reaches the path. A reply
\* recovered by resume, a call answered not dispatched, and a call answered unknown.
WitnessResumed == ~(\E x \in X : outcome[x] = "value" /\ x \in viaResume)
WitnessNotDispatched == ~(\E x \in X : outcome[x] = "not_dispatched")
WitnessUnknown == ~(\E x \in X : outcome[x] = "unknown")
=============================================================================
