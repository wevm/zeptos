------------------------------ MODULE TraceTurn ------------------------------
(***************************************************************************)
(* Trace validation of the turn core (tools/tracecheck.zig). A trace     *)
(* build of the engine records each event it feeds `turn.step` and the    *)
(* core's phase, pending calls, and sent calls after it. This spec walks  *)
(* Turn's actions along each recorded trace, one record per step, so what *)
(* the engine feeds the core must be a behavior of the model, the         *)
(* direction the lab never checks.                                        *)
(*                                                                         *)
(* A trace is one session, so it holds every turn of it. The next turn's *)
(* start follows a turn that ended in this process, and the model starts  *)
(* over from Init. A cancel can also end the next turn before its start,  *)
(* while a SessionStart or UserPromptSubmit hook answers. A cancel the    *)
(* user repeats after the first is a no-op, as Cancel happens once in the *)
(* model, and so is a second output of one reply, as Output does.         *)
(***************************************************************************)
EXTENDS Turn, Sequences, TLC, TraceData

ASSUME \A i \in DOMAIN Traces : TLCSet(i, 0)

VARIABLES
    t, \* the trace this behavior follows
    l  \* the index of its next record

Trace == Traces[t]
E == Trace[l]

\* The next record matched: tools/tracecheck.zig reads each trace's longest match from TLCGet.
Advance == /\ l' = l + 1 /\ UNCHANGED t
           /\ TLCSet(t, IF l > TLCGet(t) THEN l ELSE TLCGet(t))

\* The core's state after the step equals the model's.
Agrees == /\ phase' = E.phase /\ pending' = E.pending /\ sent' = E.sent

\* The session's next turn, after one that ended in this process.
Restarted ==
    /\ phase \in Ended
    /\ phase' = "calling" /\ pending' = 0 /\ sent' = 1 /\ inflight' = TRUE
    /\ schema' = (E.n = 1) /\ stop' = (E.h = 1)
    /\ output' = FALSE /\ enforced' = FALSE /\ cancelled' = FALSE /\ sentAfterCancel' = FALSE
    /\ heldEmpty' = FALSE /\ callAfterOutput' = FALSE /\ enforcements' = 0
    /\ continues' = 0 /\ stopEnded' = FALSE /\ yields' = 0

\* The session's next turn, cancelled before its start: Cancel in Init.
CancelledEarly ==
    /\ phase \in Ended
    /\ phase' = "cancelled" /\ pending' = 0 /\ sent' = 0 /\ inflight' = FALSE
    /\ schema' = FALSE /\ stop' = FALSE
    /\ output' = FALSE /\ enforced' = FALSE /\ cancelled' = TRUE /\ sentAfterCancel' = FALSE
    /\ heldEmpty' = FALSE /\ callAfterOutput' = FALSE /\ enforcements' = 0
    /\ continues' = 0 /\ stopEnded' = FALSE /\ yields' = 0

\* The engine's cap on model calls is a session's limit, so whether a call fails the turn at the
\* cap (L4) comes from the record.
TraceCall == IF E.phase = "failed"
             THEN /\ phase' = "failed" /\ inflight' = FALSE
                  /\ UNCHANGED <<sent, sentAfterCancel, heldEmpty>>
             ELSE phase' = "calling" /\ Send

Started == E.e = "start" /\ (Start(E.n = 1, E.h = 1) \/ Restarted)

Replied == E.e = "reply" /\ Reply(E.n)

Failed == E.e \in {"cut_off", "model_failed"} /\ ModelFailed

Reported == E.e = "output" /\ (Output \/ (phase = "tools" /\ pending > 0 /\ output /\ UNCHANGED vars))

Answered == E.e = "held" /\ Held(E.n = 1)

Stops == E.e = "stopped" /\ Stopped(E.n = 1)

Reports == E.e = "tool_done" /\ ToolDone

Cancels == E.e = "cancel" /\ (Cancel \/ CancelledEarly \/ (cancelled /\ UNCHANGED vars))

Yields == E.e = "yield" /\ Yield

TraceInit == Init /\ t \in DOMAIN Traces /\ l = 1

TraceNext ==
    /\ l <= Len(Trace)
    /\ \/ Started \/ Replied \/ Failed \/ Reported \/ Answered \/ Stops \/ Reports
       \/ Cancels \/ Yields
    /\ Agrees
    /\ Advance

TraceSpec == TraceInit /\ [][TraceNext]_<<vars, t, l>>

\* Prints each trace's longest match, which tools/tracecheck.zig compares with its length.
Matched == \A i \in DOMAIN Traces : PrintT(<<"trace", i, TLCGet(i), Len(Traces[i])>>)
=============================================================================
