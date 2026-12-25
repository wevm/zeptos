-------------------------------- MODULE Turn --------------------------------
(***************************************************************************)
(* One request's agent loop (src/core/turn.zig) and the world around it.  *)
(* The module is a pure state machine: the engine reports an event, step  *)
(* answers with a plan, and the engine acts. Each reaction is folded into *)
(* the world action that triggers it, because step does no I/O.           *)
(*                                                                         *)
(* The world: a model call in flight replies with 0..MaxTools tool calls, *)
(* is cut off, or fails. Each pending tool call reports once. A reply with *)
(* no tool calls holds the turn, and the host answers the hold with or     *)
(* without notices. The user may cancel at any time. The model may call  *)
(* tools in every reply, and the host may have notices at every hold, so  *)
(* only the turn's cap of MaxCalls model calls ends an endless loop. The  *)
(* counters saturate one past their caps, so a planted defect that drops a *)
(* cap shows as a lasso, with no state constraint to hide it. A turn may  *)
(* for structured output, and one of its tool calls may then report a     *)
(* valid output. A host may have Stop hooks, which the turn asks before  *)
(* it completes: a hook that blocks the stop sends the next call, at most *)
(* MaxContinues times. With MaxYields > 0 the host may ask the turn to    *)
(* yield: the journal stops it before a planned model call after its      *)
(* first acts, and the turn then sends nothing and reports no end in this *)
(* process. Bug selects one planted defect, and check.tsv names the law   *)
(* that must catch it.                                                     *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS MaxTools, MaxCalls, MaxContinues, Bug, MaxYields

Bugs == {"none", "reopen", "send_after_cancel", "send_with_pending_tools",
         "lost_tool_result", "complete_without_hold", "call_after_output",
         "enforce_forever", "complete_without_stop", "continue_forever", "yield_with_tools",
         "unbounded_calls"}

\* MaxTools and MaxContinues reach the engine's limits, 64 calls and `turn.max_continues`, and
\* trace validation (TraceTurn.tla) sets MaxCalls past any session's calls.
ASSUME /\ MaxTools \in 1..64 /\ MaxCalls \in Nat \ {0} /\ MaxContinues \in 1..8
       /\ Bug \in Bugs /\ MaxYields \in 0..1

Phases   == {"queued", "calling", "holding", "stopping", "tools", "completed", "failed",
             "cancelled", "yielded"}
Terminal == {"completed", "failed", "cancelled"}
\* The turn's part in this process is over: a terminal phase, or a yield.
Ended    == Terminal \cup {"yielded"}

VARIABLES
    phase,      \* the module's phase
    pending,    \* tool calls not yet reported
    sent,       \* model calls the module has sent, saturated at MaxCalls + 1
    inflight,   \* a model call is on the wire
    schema,     \* the turn asks for structured output
    output,     \* a tool call reported a valid structured output
    enforced,   \* the turn sent its one enforcement message
    stop,       \* the host has Stop hooks
    continues,  \* model calls Stop hooks sent by blocking the stop
    cancelled,  \* the user cancelled (world fact, for the law)
    sentAfterCancel, \* a send happened after cancel (history variable)
    heldEmpty,  \* the host answered a hold with nothing to report (history variable)
    callAfterOutput, \* a tool round sent a call after the output (history variable)
    enforcements, \* enforcement messages sent (history variable)
    stopEnded,  \* the Stop hooks' answer completed the turn (history variable)
    yields      \* yields the host asked for and the turn took

vars == <<phase, pending, sent, inflight, schema, output, enforced, stop, continues,
          cancelled, sentAfterCancel, heldEmpty, callAfterOutput, enforcements, stopEnded, yields>>

\* The variables only structured output changes, and the yields, which only Yield changes.
so == <<schema, output, enforced, callAfterOutput, enforcements, yields>>

\* The variables only Stop hooks change.
sh == <<stop, continues, stopEnded>>

Init == /\ phase = "queued" /\ pending = 0 /\ sent = 0 /\ inflight = FALSE
        /\ schema = FALSE /\ output = FALSE /\ enforced = FALSE
        /\ cancelled = FALSE /\ sentAfterCancel = FALSE /\ heldEmpty = FALSE
        /\ callAfterOutput = FALSE /\ enforcements = 0
        /\ stop = FALSE /\ continues = 0 /\ stopEnded = FALSE /\ yields = 0

Min(a, b) == IF a < b THEN a ELSE b

\* The module sends one call.
Send == /\ sent' = Min(sent + 1, MaxCalls + 1)
        /\ inflight' = TRUE
        /\ sentAfterCancel' = (sentAfterCancel \/ cancelled)
        /\ UNCHANGED heldEmpty

\* The module plans the next call, folded into every action that plans one. Below the cap it sends
\* it, and at the cap the turn fails instead (L4). Planted unbounded_calls ignores the cap.
Call == IF sent < MaxCalls \/ Bug = "unbounded_calls"
        THEN phase' = "calling" /\ Send
        ELSE /\ phase' = "failed" /\ inflight' = FALSE
             /\ UNCHANGED <<sent, sentAfterCancel, heldEmpty>>

\* The host starts the turn, with or without a schema for structured output, and with or without
\* Stop hooks.
Start(s, h) == /\ phase = "queued"
               /\ pending' = 0 /\ schema' = s /\ stop' = h
               /\ UNCHANGED cancelled
               /\ UNCHANGED <<output, enforced, callAfterOutput, enforcements, continues, stopEnded>>
               /\ UNCHANGED yields
               /\ Call

\* A reply with n tool calls. n = 0 holds the turn. Planted complete_without_hold completes it.
Reply(n) ==
    /\ phase = "calling" /\ inflight
    /\ inflight' = FALSE
    /\ IF n = 0
       THEN /\ phase' = IF Bug = "complete_without_hold" THEN "completed" ELSE "holding"
            /\ pending' = 0
            /\ UNCHANGED <<sent, cancelled, sentAfterCancel, heldEmpty>> /\ UNCHANGED so
            /\ UNCHANGED sh
       ELSE /\ phase' = "tools" /\ pending' = n
            /\ UNCHANGED <<sent, cancelled, sentAfterCancel, heldEmpty>> /\ UNCHANGED so
            /\ UNCHANGED sh

\* Cut off by the output limit, or failed after recovery gave up.
ModelFailed ==
    /\ phase = "calling" /\ inflight
    /\ phase' = "failed" /\ inflight' = FALSE /\ pending' = 0
    /\ UNCHANGED <<sent, cancelled, sentAfterCancel, heldEmpty>> /\ UNCHANGED so
    /\ UNCHANGED sh

\* A pending call of a turn with a schema checked out as a valid structured output. The engine
\* reports it before that call's own result.
Output ==
    /\ phase = "tools" /\ pending > 0 /\ schema /\ ~output
    /\ output' = TRUE
    /\ UNCHANGED <<phase, pending, sent, inflight, schema, enforced, cancelled,
                   sentAfterCancel, heldEmpty, callAfterOutput, enforcements, yields>>
    /\ UNCHANGED sh

\* The host answers the hold. b means it has notices, which need the next call to reach the
\* model. An empty answer to a turn that asks
\* for structured output and has none sends one enforcement message instead of completing. A turn
\* that would complete asks its Stop hooks first. Planted complete_without_stop skips them.
Held(b) ==
    /\ phase = "holding"
    /\ IF b
       THEN /\ pending' = 0 /\ UNCHANGED cancelled /\ UNCHANGED so
            /\ UNCHANGED sh
            /\ Call
       ELSE IF schema /\ ~output /\ (~enforced \/ Bug = "enforce_forever")
            THEN /\ pending' = 0 /\ UNCHANGED cancelled
                 /\ enforced' = TRUE /\ enforcements' = Min(enforcements + 1, 2)
                 /\ UNCHANGED <<schema, output, callAfterOutput, yields>>
                 /\ UNCHANGED sh
                 /\ Call
            ELSE /\ phase' = IF stop /\ Bug # "complete_without_stop" THEN "stopping" ELSE "completed"
                 /\ heldEmpty' = TRUE
                 /\ UNCHANGED <<pending, sent, inflight, cancelled, sentAfterCancel>>
                 /\ UNCHANGED so
                 /\ UNCHANGED sh

\* The Stop hooks answer. b means one blocked the stop: the turn sends the next call, which
\* carries the hook's reason, up to MaxContinues times. Any other answer completes the turn.
\* Planted continue_forever ignores the cap.
Stopped(b) ==
    /\ phase = "stopping"
    /\ IF b /\ (continues < MaxContinues \/ Bug = "continue_forever")
       THEN /\ pending' = 0 /\ continues' = Min(continues + 1, MaxContinues + 1)
            /\ UNCHANGED <<cancelled, stop, stopEnded>> /\ UNCHANGED so
            /\ Call
       ELSE /\ phase' = "completed" /\ stopEnded' = TRUE
            /\ UNCHANGED <<pending, sent, inflight, cancelled, sentAfterCancel, heldEmpty>>
            /\ UNCHANGED <<stop, continues>> /\ UNCHANGED so

\* One pending tool call reports. The last one sends the next model call, or holds the turn once
\* it has its structured output.
ToolDone ==
    /\ pending > 0
    /\ UNCHANGED sh
    /\ IF phase = "tools"
       THEN IF pending = 1 \/ Bug = "send_with_pending_tools"
            THEN IF Bug = "lost_tool_result" /\ pending = 1
                 THEN \* Planted: the count is lost, so the turn waits forever.
                      /\ pending' = 0
                      /\ UNCHANGED <<phase, sent, inflight, cancelled, sentAfterCancel, heldEmpty>>
                      /\ UNCHANGED so
                 ELSE IF output /\ pending = 1 /\ Bug # "call_after_output"
                 THEN /\ pending' = 0 /\ phase' = "holding"
                      /\ UNCHANGED <<sent, inflight, cancelled, sentAfterCancel, heldEmpty>>
                      /\ UNCHANGED so
                 ELSE /\ pending' = pending - 1
                      /\ UNCHANGED cancelled
                      /\ callAfterOutput' = (callAfterOutput \/ output)
                      /\ UNCHANGED <<schema, output, enforced, enforcements, yields>>
                      /\ Call
            ELSE /\ pending' = pending - 1
                 /\ UNCHANGED <<phase, sent, inflight, cancelled, sentAfterCancel, heldEmpty>>
                 /\ UNCHANGED so
       ELSE \* A late result after the turn ended is dropped.
            /\ pending' = pending - 1
            /\ UNCHANGED so
            /\ IF Bug = "send_after_cancel" /\ phase = "cancelled" /\ pending = 1
               THEN /\ UNCHANGED cancelled /\ Call
               ELSE UNCHANGED <<phase, sent, inflight, cancelled, sentAfterCancel, heldEmpty>>

Cancel ==
    /\ ~cancelled
    /\ cancelled' = TRUE
    /\ UNCHANGED so
    /\ UNCHANGED sh
    /\ IF phase \in Ended
       THEN UNCHANGED <<phase, pending, sent, inflight, sentAfterCancel, heldEmpty>>
       ELSE /\ phase' = "cancelled" /\ inflight' = FALSE
            /\ UNCHANGED <<pending, sent, sentAfterCancel, heldEmpty>>

\* Planted: a finished turn starts again. Guarded by ~cancelled so it breaks only L1, not L2.
Reopen == /\ Bug = "reopen" /\ phase = "completed" /\ ~cancelled
          /\ UNCHANGED cancelled /\ pending' = 0 /\ UNCHANGED so
          /\ UNCHANGED sh
          /\ Call

\* The journal stops the turn at a safe point, before the planned model call after its first
\* acts: the call is withdrawn and never on the wire. Planted yield_with_tools also yields while
\* tool calls are pending.
Yield == /\ yields < MaxYields
         /\ \/ phase = "calling" /\ inflight /\ sent >= 2
            \/ Bug = "yield_with_tools" /\ phase = "tools"
         /\ phase' = "yielded" /\ inflight' = FALSE /\ yields' = yields + 1
         /\ UNCHANGED <<pending, sent, schema, output, enforced, cancelled, sentAfterCancel,
                        heldEmpty, callAfterOutput, enforcements>>
         /\ UNCHANGED sh

\* A finished or yielded turn with no late tool results left stays so. Without this TLC reports
\* the end of every behavior as a deadlock.
Done == /\ phase \in Ended /\ pending = 0 /\ UNCHANGED vars

Next == \/ \E s, h \in BOOLEAN : Start(s, h)
        \/ Done
        \/ \E n \in 0..MaxTools : Reply(n)
        \/ ModelFailed
        \/ Output
        \/ ToolDone
        \/ \E b \in BOOLEAN : Held(b)
        \/ \E b \in BOOLEAN : Stopped(b)
        \/ Cancel
        \/ Reopen
        \/ Yield

\* The world keeps answering: replies, tool results, hold answers, and Stop hook answers arrive
\* eventually.
Fairness == /\ WF_vars(\E s, h \in BOOLEAN : Start(s, h))
            /\ WF_vars(\E n \in 0..MaxTools : Reply(n))
            /\ WF_vars(ToolDone)
            /\ WF_vars(\E b \in BOOLEAN : Held(b))
            /\ WF_vars(\E b \in BOOLEAN : Stopped(b))

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK == /\ phase \in Phases /\ pending \in 0..MaxTools /\ sent \in 0..(MaxCalls + 1)
          /\ inflight \in BOOLEAN /\ schema \in BOOLEAN /\ output \in BOOLEAN
          /\ enforced \in BOOLEAN /\ cancelled \in BOOLEAN /\ sentAfterCancel \in BOOLEAN
          /\ heldEmpty \in BOOLEAN /\ callAfterOutput \in BOOLEAN /\ enforcements \in Nat
          /\ stop \in BOOLEAN /\ continues \in Nat /\ stopEnded \in BOOLEAN
          /\ yields \in 0..MaxYields

\* L1. Terminal phases are absorbing.
TerminalAbsorbing == [][(phase \in Terminal) => (phase' = phase)]_vars

\* L2. Nothing is sent after cancel.
NoSendAfterCancel == ~sentAfterCancel

\* L3. A call is in flight only in "calling", and never with tools pending.
OneCallAtATime == inflight => (phase = "calling" /\ pending = 0)

\* L4. A turn sends at most MaxCalls model calls.
BoundedCalls == sent <= MaxCalls

\* L5. Every turn finishes, though the model calls tools in every reply.
CanFinish == <>(phase \in Ended)

\* L6. A turn completes only after the host answers its hold with nothing to report. That a
\* notice sends the next call is checked by the lab, which walks every Held(TRUE) edge.
CompletesAfterHold == phase = "completed" => heldEmpty

\* L7. Once a tool call reported a valid structured output, the tool round sends no model call:
\* the turn holds, and only a hold answer with notices sends another.
NoCallAfterOutput == ~callAfterOutput

\* L8. A turn sends at most one enforcement message, and only when it asks for structured output.
OneEnforcement == /\ enforcements <= 1
                  /\ (enforcements > 0 => schema)

\* L9. A turn whose host has Stop hooks completes only from the Stop hooks' answer. That a blocked
\* stop sends the next call is checked by the lab, which walks every Stopped(TRUE) edge.
CompletesAfterStop == (phase = "completed" /\ stop) => stopEnded

\* L10. Stop hooks send at most MaxContinues calls in one turn, and only a turn that has them.
BoundedContinues == /\ continues <= MaxContinues
                    /\ (continues > 0 => stop)

\* L11. A yielded turn has no tool call pending and no model call in flight, and it stays yielded.
YieldedQuiet == phase = "yielded" => (pending = 0 /\ ~inflight)
YieldedStays == [][(phase = "yielded") => (phase' = "yielded")]_vars

=============================================================================
