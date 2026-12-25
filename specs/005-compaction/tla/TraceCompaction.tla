-------------------------- MODULE TraceCompaction --------------------------
(***************************************************************************)
(* Trace validation of the compaction core as the engine drives it, after *)
(* Cirstea, Kuppe, Loillier, Merz, and Rogers, "Validating Traces of      *)
(* Distributed Programs Against TLA+ Specifications" (2024). A trace build *)
(* of the engine records each event it feeds the core, the core's plan,   *)
(* and the length of the engine's history once it carried the plan out    *)
(* (`traceCompaction` in src/engine.zig). tools/tracecheck.zig writes the  *)
(* records of many sessions into TraceData.tla, and TLC walks Compaction's *)
(* actions along each trace. A trace is accepted when every record matches *)
(* a step of the model, so the events the engine feeds the core are a      *)
(* behavior of the model, which the lab alone never shows.                *)
(*                                                                         *)
(* Each model message stands for some number of the engine's history      *)
(* segments, in w: a prompt, a reply that joined, a batch's results, and  *)
(* a summary are one each, and a steer or a notice stands for as many as *)
(* the boundary read or the engine appended. Every step requires the core *)
(* to count Sum(w) messages, the engine's history to hold as many, and,  *)
(* while a batch's results arrive, the batch's one segment more. Every    *)
(* compaction must cut the engine's history at Segs(ccut), the segment    *)
(* where the model's cut falls. A count in the wrong unit, or a segment   *)
(* that no model message stands for, fails the trace at the record that   *)
(* shows it.                                                              *)
(*                                                                         *)
(* Three choices of the model come from the trace: whether a boundary is  *)
(* due (Due) and whether a summary shrinks history (Shrinks), since the   *)
(* engine estimates tokens where the model counts messages, and how a     *)
(* compaction asks (Asks), since the engine's provider can stop writing   *)
(* blocks during a session. The rest is Compaction's own actions and      *)
(* invariants. A resumed session starts from the history its journal      *)
(* rebuilt, which the model leaves to the engine.                         *)
(***************************************************************************)
EXTENDS Compaction, TLC, TraceData

ASSUME \A i \in DOMAIN Traces : TLCSet(i, 0)

VARIABLES
    t, \* the trace this behavior follows
    l, \* the index of its next record
    w  \* the engine segments each model message stands for

Trace == Traces[t]
E == Trace[l]
Sum(s) == LET f[i \in 0..Len(s)] == IF i = 0 THEN 0 ELSE f[i - 1] + s[i] IN f[Len(s)]
Segs(n) == Sum(SubSeq(w, 1, n))

TraceDue(k) == E.plan = "compact"
TraceAsks(m) == E.asking
\* The engine weighs a summary by its text's tokens, where the model counts one per message.
TraceShrinks == E.plan = "commit"

\* The core counts the segments w' stands for, and the engine holds them, with a batch's segment
\* from its first result on.
Seen(nw) == /\ w' = nw /\ Sum(nw) = E.clen
            /\ E.len = E.clen + (IF E.e = "result" /\ open' > 0 THEN 1 ELSE 0)
Still == UNCHANGED <<vars, w>>

\* The next record matched: tools/tracecheck.zig reads each trace's longest match from TLCGet.
Advance == /\ l' = l + 1 /\ UNCHANGED t
           /\ TLCSet(t, IF l > TLCGet(t) THEN l ELSE TLCGet(t))

\* A compaction's start, in the engine's terms: its mode, how it asks, and where it cuts.
Started(m) == /\ ph' = "compacting" /\ mode' = m /\ asking' = E.asking /\ E.mode = m
              /\ Segs(ccut') = E.cut /\ Seen(w)

Resumed ==
    /\ l = 1 /\ E.e = "resume"
    /\ hist' = [i \in 1..E.len |-> CASE i = 1 /\ E.block -> "B"
                                    [] i = 1 /\ E.summary -> "S"
                                    [] OTHER -> "r"]
    /\ w' = [i \in 1..E.len |-> 1]
    /\ UNCHANGED <<ph, open, steps, fresh, rapid, rounds, recovered, ccut, mode, asking, foreign,
                   held, pending, unstored, ghost, world>>

\* A resumed turn replays its log. At a hold the turn goes on, as the original did, and the
\* hold's notices or steers come back with the next step's stored history, so the notice stands
\* for no segment yet.
Replayed == E.e = "replayed" /\ Notice /\ Seen(Append(w, 0))

\* Before a replayed step acts, the engine puts back that step's stored history after the
\* round's head, `mark` segments in, in place of what this process appended. A compaction starts
\* before its step acts. The notices the first process had read by then come back with the step's
\* history, and never before the cut, so the call summarizes the same messages. The history that
\* a failure would leave (C4) is then the restored one. What comes back begins as what this process
\* appended did, so a prompt stays one, and a later cut can fall before it (C3).
Restored ==
    /\ E.e = "restore"
    /\ \E i \in 0..Len(hist) :
          /\ Segs(i) = E.mark /\ (ph = "compacting" => i >= ccut)
          /\ hist' = SubSeq(hist, 1, i) \o
                [j \in 1..(E.len - E.mark) |->
                    IF i + j <= Len(hist) THEN hist[i + j] ELSE "r"]
          /\ w' = SubSeq(w, 1, i) \o [j \in 1..(E.len - E.mark) |-> 1]
    /\ E.clen = E.len
    /\ pre' = IF ph = "compacting" THEN hist' ELSE pre
    /\ UNCHANGED <<ph, open, steps, fresh, rapid, rounds, recovered, ccut, mode, asking, foreign,
                   held, pending, unstored, run, gap, want, hs, recov, failed, failedby, settled, grew,
                   world>>

RestoredHead == E.e = "restore" /\ ph = "compacting" /\ E.mark <= E.len /\ Still /\ Seen(w)

Prompted == E.e = "prompt" /\ Prompt /\ Seen(Append(w, 1))

Replied == E.e = "reply" /\ Reply(E.n) /\ Seen(Append(w, E.m))

Resulted == E.e = "result" /\ Result /\ Seen(IF open = 1 THEN Append(w, 1) ELSE w)

Appended == E.e = "appended" /\ Notice /\ Seen(Append(w, E.n))

Bounded ==
    /\ E.e = "boundary" /\ pending = IF E.n > 0 THEN 1 ELSE 0
    /\ \/ E.plan = "none" /\ ~(ph = "tools" /\ open = 0) /\ Still
       \/ E.plan = "call" /\ Decide /\ ph' = "call"
          /\ Seen(IF E.n > 0 THEN Append(w, E.n) ELSE w)
       \/ E.plan = "compact" /\ Decide /\ Started(E.mode) /\ E.steers = E.n

\* A boundary that reads steers finds them pending, as the model's Steer leaves them.
SteerFirst == E.e = "boundary" /\ E.n > 0 /\ pending = 0 /\ Steer /\ UNCHANGED <<t, l, w>>

Overflowed ==
    /\ E.e = "overflow" /\ Refused
    /\ \/ E.plan = "compact" /\ Started("recovery")
       \/ E.plan = "fail" /\ ph' = "idle" /\ Seen(w)

Summarized ==
    /\ E.e = "summarized"
    /\ \/ E.plan = "none" /\ ph # "compacting" /\ Still
       \/ E.plan = "commit" /\ SummaryOk /\ E.cut = Segs(ccut) /\ E.asking = asking
          /\ (E.steers > 0) = (held > 0)
          /\ Seen(<<1>> \o SubSeq(w, ccut + 1, Len(w)) \o (IF held > 0 THEN <<E.steers>> ELSE <<>>))
       \/ E.plan = "discard" /\ SummaryNoShrink /\ mode = "auto" /\ (E.steers > 0) = (held > 0)
          /\ Seen(w \o (IF held > 0 THEN <<E.steers>> ELSE <<>>))
       \/ E.plan = "fail" /\ SummaryNoShrink /\ mode # "auto" /\ Seen(w)

Failed ==
    /\ E.e = "failed"
    /\ \/ E.plan = "none" /\ ph # "compacting" /\ Still
       \/ E.plan = "local" /\ SummaryFail /\ asking' = "local" /\ ph' = "compacting" /\ Seen(w)
       \/ E.plan = "fail" /\ SummaryFail /\ ph' = "idle" /\ Seen(w)

Cancelled ==
    /\ E.e = "cancelled"
    /\ \/ E.plan = "none" /\ ph # "compacting" /\ Still
       \/ E.plan = "fail" /\ SummaryCancel /\ Seen(w)

Compacted ==
    /\ E.e = "compact"
    /\ \/ E.plan = "busy" /\ ph # "idle" /\ Still
       \/ E.plan = "none" /\ ph = "idle" /\ ~Summarizable(Len(hist), hist) /\ Still
       \/ E.plan = "compact" /\ ManualCompact /\ Started("manual")

Ended == E.e = "end" /\ (Hold \/ Stop) /\ Seen(w)

Switched ==
    /\ E.e = "switched"
    /\ \/ E.n = 1 /\ Switch /\ Seen(w)
       \/ E.n = 1 /\ foreign /\ Still
       \/ E.n = 0 /\ ~foreign /\ Still

Step == Resumed \/ Replayed \/ Restored \/ RestoredHead \/ Prompted \/ Replied \/ Resulted
        \/ Appended \/ Bounded \/ Overflowed \/ Summarized \/ Failed \/ Cancelled \/ Compacted
        \/ Ended \/ Switched

TraceInit == Init /\ t \in DOMAIN Traces /\ l = 1 /\ w = <<>>

TraceNext == /\ l <= Len(Trace)
             /\ \/ Land /\ UNCHANGED <<t, l, w>>
                \/ SteerFirst
                \/ Step /\ Advance

TraceSpec == TraceInit /\ [][TraceNext]_<<vars, t, l, w>>

\* Prints each trace's longest match, which tools/tracecheck.zig compares with its length.
Matched == \A i \in DOMAIN Traces : PrintT(<<"trace", i, TLCGet(i), Len(Traces[i])>>)
=============================================================================
