----------------------------- MODULE Compaction -----------------------------
(***************************************************************************)
(* A session's context compaction (the `compaction` core) and the world   *)
(* around it. When the estimate of the next request reaches the threshold *)
(* at a step boundary, at the head of a round, a summary call replaces    *)
(* the messages before the current round with one summary and keeps the   *)
(* round it cut at. A request the provider refuses as too large compacts  *)
(* once per turn. The module decides and the engine acts. Each reaction   *)
(* is folded into the world action that triggers it. When Provider holds  *)
(* the provider can compact: a compaction asks it for a block "B" first,  *)
(* falls back to the local summary "S" when the block fails, and a        *)
(* recovery asks locally only. When Switches holds the host switches to  *)
(* a model that cannot read the block at history's head, and the next    *)
(* boundary compacts by the block's writer before any model call.        *)
(*                                                                         *)
(* History is a sequence of messages: "p" a prompt, "aN" a reply with N   *)
(* tool calls, "r" the results of a reply's calls, which join as one      *)
(* message with the last of them, "s" a steer, "n" a notice the engine    *)
(* adds at a step boundary, and "S" the summary at its head, or the      *)
(* provider's block "B" there. A message is one of the engine's history   *)
(* segments, so a cut indexes the engine's history. Every message counts  *)
(* one token, so the estimate is Len(hist).                                *)
(* A history of Msgs messages leaves no room for a reply, and the next    *)
(* request overflows.                                                     *)
(*                                                                         *)
(* The journal stores records in the order the module makes them: "p",    *)
(* "a", "r", and "s" add a message, "i" is the summary step's intent, "c" *)
(* its stored reply, which commits, and "e" ends a turn. The summary call *)
(* and every model call act only once every earlier record is stored, as  *)
(* J3 of specs/006-journal requires. A resume after a crash is the engine's,   *)
(* which rebuilds history from the journal (specs/006-journal J5, J6), so the  *)
(* core and this model have no crash.                                     *)
(*                                                                         *)
(* The world: the host sends Turns prompts, the model replies with up to  *)
(* MaxCalls calls, or overflows when Overflow holds, and stops calling    *)
(* tools by the MaxSteps-th reply of a turn, the summary call not         *)
(* counted, so every turn can end. The host steers Steers times and       *)
(* compacts by hand between turns when Manual holds, and the engine adds  *)
(* Notices notices at step boundaries. Bug selects one                     *)
(* planted defect, and check.tsv names the law that must catch it.        *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Msgs, MaxCalls, Limit, MaxSteps, Turns, Overflow, Steers, Manual, Provider, Switches,
          Notices, Bug

Bugs == {"none", "start_mid_batch", "drop_kept", "reorder_kept", "split_pair",
         "replace_before_summary", "compact_twice", "no_rapid_cap", "recover_twice",
         "skip_due", "drop_steer", "stuck_summarizing", "no_fallback",
         "recovery_asks_provider", "skip_switch", "commit_any", "discard_rearms",
         "stop_mid_batch"}

\* The bounds have no upper limit, so TraceCompaction.tla checks a real session's trace, whose
\* history and turns outgrow any bound a full model check affords.
ASSUME /\ Msgs \in Nat /\ Msgs >= 3 /\ MaxCalls \in Nat /\ MaxCalls >= 1 /\ Limit \in 2..Msgs
       /\ MaxSteps \in Nat /\ MaxSteps >= 1 /\ Turns \in Nat /\ Turns >= 1 /\ Overflow \in BOOLEAN
       /\ Steers \in Nat /\ Manual \in BOOLEAN /\ Provider \in BOOLEAN /\ Switches \in BOOLEAN
       /\ Notices \in Nat /\ Bug \in Bugs

VARIABLES
    ph,        \* the turn's phase: idle, tools (a step boundary once open = 0), call, compacting
    hist,      \* the history the next request sends
    open,      \* tool calls of the last reply not yet answered
    steps,     \* model calls the turn made
    fresh,     \* a compaction committed and no reply came since (C7)
    rapid,     \* automatic compactions in a row fewer than Rapid rounds apart (C8)
    rounds,    \* replies since the last compaction, up to Rapid
    recovered, \* the turn compacted after an overflow (C9)
    ccut,      \* the running compaction's cut
    mode,      \* the running compaction's mode
    asking,    \* how the running compaction asks: the provider's block, or the local summary
    foreign,   \* the model switched to one that cannot read the block at history's head (C18)
    held,      \* steers read at the boundary where the running compaction started
    pending,   \* steers sent and not yet read
    unstored,  \* the records the module made that the store does not hold yet, oldest first
    run,       \* stored automatic commits in a row fewer than Rapid stored replies apart (history)
    gap,       \* stored replies since the last stored commit, up to Rapid (history)
    want,      \* the summary and the kept messages of the last commit until a reply (history)
    hs,        \* the steers held at the last commit until a reply (history)
    pre,       \* the history when the running compaction started (history)
    recov,     \* recovery intents this turn made (history)
    failed,    \* the turn ended at a failed summary (history)
    failedby,  \* how the failed summary asked (history)
    settled,   \* a compaction committed or was discarded and no reply came since (history)
    grew,      \* a local commit outside a switch left the request no smaller (history)
    turns,     \* prompts sent
    steered,   \* steers sent
    noticed    \* notices the engine added

\* Automatic compactions fewer than Rapid rounds apart are rapid, and two in a row hold the
\* next one back until Rapid rounds pass.
Rapid == 3
Phases  == {"idle", "tools", "call", "compacting"}
Modes   == {"auto", "recovery", "manual", "switch"}
Replies == {"a0", "a1", "a2", "a3"}
Heads   == Replies \cup {"p"}
Msg     == Heads \cup {"r", "s", "n", "S", "B"}
Askings == {"provider", "local"}

AMsg(n) == CASE n = 0 -> "a0" [] n = 1 -> "a1" [] n = 2 -> "a2" [] OTHER -> "a3"
Sat(x) == IF x > Rapid THEN Rapid ELSE x
Last(h) == h[Len(h)]
IsPrefix(a, b) == Len(a) <= Len(b) /\ SubSeq(b, 1, Len(a)) = a
Steered(k) == [i \in 1..k |-> "s"]
Reverse(s) == [i \in 1..Len(s) |-> s[Len(s) + 1 - i]]

\* The cut: the number of messages before the current round, which starts at the round's
\* reply, or at the turn's prompt before the turn's first reply.
Cut(h) == IF \E i \in DOMAIN h : h[i] \in Heads
          THEN (CHOOSE i \in DOMAIN h : h[i] \in Heads /\ \A j \in DOMAIN h : j > i => h[j] \notin Heads) - 1
          ELSE 0
\* A compaction needs a message before the cut other than an earlier summary the model can read
\* (an empty history is never compacted).
Floor(h) == IF h # <<>> /\ (h[1] = "S" \/ (h[1] = "B" /\ ~foreign)) THEN 1 ELSE 0
Summarizable(c, h) == c > Floor(h)
\* The commit: the summary, every message from the cut on, then the steers read at the
\* boundary where the compaction started.
Pack(h, c, k) == <<"S">> \o SubSeq(h, c + 1, Len(h)) \o Steered(k)
\* C19: a summary counts one token and replaces the ccut messages before the cut, so a local
\* summary shrinks history when it replaces more than one message. A provider's block is
\* opaque, and a switch replaces the block its model cannot read whatever its size.
Shrinks == asking = "provider" \/ mode = "switch" \/ ccut > 1
\* The cap after a commit: a recovery counts one, a manual or switch compaction none.
NextRapid(m, rp, rd) == CASE m = "auto" -> IF rd < Rapid THEN rp + 1 ELSE 1
                          [] m = "recovery" -> 1
                          [] OTHER -> 0
\* Records: <<"p">>, <<"a", calls>>, <<"r">>, <<"s">>, <<"i", cut, mode, steers>>,
\* <<"c", cut, steers, mode>>, and <<"e">>.

turn == <<ph, hist, open, steps, fresh, rapid, rounds, recovered, ccut, mode, asking, foreign, held,
         pending>>
ghost == <<run, gap, want, hs, pre, recov, failed, failedby, settled, grew>>
world == <<turns, steered, noticed>>
vars == <<turn, unstored, ghost, world>>

Init == /\ ph = "idle" /\ hist = <<>> /\ open = 0 /\ steps = 0
        /\ fresh = FALSE /\ rapid = 0 /\ rounds = Rapid /\ recovered = FALSE /\ ccut = 0
        /\ mode = "auto" /\ asking = "local" /\ foreign = FALSE /\ held = 0 /\ pending = 0
        /\ unstored = <<>>
        /\ run = 0 /\ gap = Rapid /\ want = <<>> /\ hs = 0 /\ pre = <<>>
        /\ recov = 0 /\ failed = FALSE /\ failedby = "local" /\ turns = 0 /\ steered = 0
        /\ noticed = 0 /\ grew = FALSE /\ settled = FALSE

AllStored == unstored = <<>>
Make(r) == unstored' = Append(unstored, r)

\* The turn ends: completed at a hold, failed, or cancelled. Its finished
\* record follows (specs/006-journal J7), and unread steers end with it (specs/004-queue).
EndTurn == /\ ph' = "idle" /\ open' = 0 /\ held' = 0 /\ pending' = 0 /\ pre' = <<>>
           /\ UNCHANGED hist /\ Make(<<"e">>)
           /\ UNCHANGED <<steps, fresh, rapid, rounds, recovered, ccut, mode, asking, foreign,
                          recov>>

\* How a compaction of mode m asks for its summary (C17), and whether the estimate with k steers
\* is due (C10). Every message counts one token. TraceCompaction.tla replaces both with what a
\* real session's records hold, since a real estimate counts tokens.
Asks(m) == IF Provider /\ (m # "recovery" \/ Bug = "recovery_asks_provider")
           THEN "provider" ELSE "local"
Due(k) == Len(hist) + k >= Limit

\* A compaction starts: it stores its intent and leaves history alone until the commit (C4).
\* Planted replace_before_summary swaps history now. A provider that can compact writes the
\* block, except in a recovery (C17), which planted recovery_asks_provider asks it for anyway.
StartCompaction(m, c, k) ==
    /\ ph' = "compacting" /\ mode' = m /\ ccut' = c /\ held' = k /\ pending' = 0 /\ pre' = hist
    /\ asking' = Asks(m)
    /\ hist' = IF Bug = "replace_before_summary" THEN Pack(hist, c, k) ELSE hist
    /\ Make(<<"i", c, m, k>>)
    /\ recovered' = (recovered \/ m = "recovery")
    /\ recov' = recov + (IF m = "recovery" THEN 1 ELSE 0)
    /\ UNCHANGED <<open, steps, fresh, rapid, rounds, foreign>>

\* The host sends a prompt: a turn starts at a step boundary.
Prompt ==
    /\ ph = "idle" /\ turns < Turns
    /\ hist' = Append(hist, "p") /\ Make(<<"p">>)
    /\ ph' = "tools" /\ open' = 0 /\ steps' = 0 /\ recovered' = FALSE /\ turns' = turns + 1
    /\ recov' = 0 /\ failed' = FALSE /\ failedby' = "local"
    /\ UNCHANGED <<fresh, rapid, rounds, ccut, mode, asking, foreign, held, pending, run, gap,
                   settled, grew, want, hs, pre, steered, noticed>>

\* At a step boundary the turn reads its pending steers, then compacts when the estimate with
\* them is at or above the limit, no compaction came since the last reply (C7), the cap allows
\* (C8), and there is something to summarize (C1). Otherwise the steers join history and the
\* call goes out. Planted start_mid_batch decides before the batch's last result, split_pair
\* cuts after the round's reply, skip_due needs the estimate above the limit, compact_twice
\* ignores C7, and no_rapid_cap ignores C8.
Decide ==
    LET c       == IF Bug = "split_pair" THEN Cut(hist) + 1 ELSE Cut(hist)
        due     == IF Bug = "skip_due" THEN Len(hist) + pending > Limit
                   ELSE Due(pending)
        allowed == /\ ~fresh \/ Bug = "compact_twice"
                   /\ ~(rapid >= 2 /\ rounds < Rapid) \/ Bug = "no_rapid_cap"
    IN /\ ph = "tools" /\ (open = 0 \/ Bug = "start_mid_batch")
       /\ Last(hist) # "a0" \/ pending > 0
       /\ IF foreign /\ Bug # "skip_switch"
          THEN StartCompaction("switch", Cut(hist), pending)
          ELSE IF due /\ allowed /\ Summarizable(Cut(hist), hist)
          THEN StartCompaction("auto", c, pending)
          ELSE /\ ph' = "call" /\ hist' = hist \o Steered(pending) /\ pending' = 0
               /\ IF pending > 0 THEN Make(<<"s">>) ELSE UNCHANGED unstored
               /\ UNCHANGED <<open, steps, fresh, rapid, rounds, recovered, ccut, mode, asking,
                              foreign, held, pre, recov>>
       /\ UNCHANGED <<failed, failedby, run, gap, settled, grew, want, hs, world>>

\* A reply without tool calls and no steer pending: the turn completes.
Hold ==
    /\ ph = "tools" /\ open = 0 /\ Last(hist) = "a0" /\ pending = 0
    /\ EndTurn
    /\ UNCHANGED <<failed, failedby, run, gap, settled, grew, want, hs, world>>

\* The model replies with n tool calls, once its request went out. A reply re-arms automatic
\* compaction (advance_boundary). The world stops calling tools by the MaxSteps-th reply.
Reply(n) ==
    /\ ph = "call" /\ AllStored /\ Len(hist) + 1 + n <= Msgs
    /\ n = 0 \/ steps + 1 < MaxSteps
    /\ hist' = Append(hist, AMsg(n)) /\ Make(<<"a", n>>)
    /\ ph' = "tools" /\ open' = n /\ steps' = steps + 1 /\ fresh' = FALSE
    /\ rounds' = Sat(rounds + 1) /\ want' = <<>> /\ hs' = 0 /\ settled' = FALSE
    /\ UNCHANGED <<rapid, recovered, ccut, mode, asking, foreign, held, pending, recov, failed,
                   failedby, run, gap, grew, pre, world>>

\* A tool result arrives, and a batch's results join history as one message with its last one,
\* as the engine writes them into one segment.
Result ==
    /\ ph = "tools" /\ open > 0
    /\ hist' = IF open = 1 THEN Append(hist, "r") ELSE hist
    /\ Make(<<"r">>) /\ open' = open - 1
    /\ UNCHANGED <<ph, steps, fresh, rapid, rounds, recovered, ccut, mode, asking, foreign, held,
                   pending, recov, failed, failedby, run, gap, settled, grew, want, hs, pre, world>>

\* The provider refuses the request as too large, always when history leaves no room for a
\* reply. The turn compacts once and sends it again, and a second overflow in the
\* turn fails it. Planted recover_twice recovers again.
Refused ==
    /\ ph = "call" /\ AllStored /\ (Overflow \/ Len(hist) + 1 > Msgs)
    /\ IF (~recovered \/ Bug = "recover_twice") /\ Summarizable(Cut(hist), hist)
       THEN StartCompaction("recovery", Cut(hist), 0)
       ELSE EndTurn
    /\ UNCHANGED <<failed, failedby, run, gap, settled, grew, want, hs, world>>

\* The summary arrives once its intent and every record before it are stored, and commits in
\* one record: the provider's block when it asked the provider, else the local summary. Planted
\* drop_kept loses the last kept message, reorder_kept reverses them, drop_steer loses the held
\* steers, and stuck_summarizing ignores the reply.
SummaryOk ==
    LET kept0 == SubSeq(hist, ccut + 1, Len(hist))
        kept  == CASE Bug = "drop_kept" -> SubSeq(kept0, 1, Len(kept0) - 1)
                   [] Bug = "reorder_kept" -> Reverse(kept0)
                   [] OTHER -> kept0
        k     == IF Bug = "drop_steer" THEN 0 ELSE held
        head  == IF asking = "provider" THEN "B" ELSE "S"
    IN /\ ph = "compacting" /\ Bug # "stuck_summarizing" /\ AllStored
       /\ Shrinks \/ Bug = "commit_any"
       /\ hist' = IF Bug = "replace_before_summary" THEN hist ELSE <<head>> \o kept \o Steered(k)
       /\ Make(<<"c", ccut, held, mode>>)
       /\ ph' = IF mode = "manual" THEN "idle" ELSE "tools"
       /\ fresh' = TRUE /\ rapid' = NextRapid(mode, rapid, rounds) /\ rounds' = 0
       /\ foreign' = FALSE
       /\ held' = 0 /\ pre' = <<>> /\ want' = <<head>> \o kept0 /\ hs' = held
       /\ settled' = TRUE
       /\ grew' = (grew \/ (asking = "local" /\ mode # "switch"
                            /\ Len(hist') >= Len(hist) + held))
       /\ UNCHANGED <<open, steps, recovered, ccut, mode, asking, pending, recov, failed, failedby,
                      run, gap, world>>

\* C19: the summary of a local compaction outside a switch is no smaller than the messages it
\* replaces. Its size depends on the text, not on how many messages it replaces, so this step
\* is enabled at any cut, while a commit needs `Shrinks`. Planted commit_any never discards, and
\* discard_rearms lets the next boundary compact again. An automatic compaction goes on without it: history keeps every message and the
\* steers held join it, and no automatic compaction starts before the next reply. A recovery
\* or a manual compaction fails, and history keeps every message (C4). The step's result is
\* stored as a commit is.
SummaryNoShrink ==
    /\ ph = "compacting" /\ AllStored /\ asking = "local" /\ mode # "switch"
    /\ Bug # "commit_any"
    /\ IF mode = "auto"
       THEN /\ ph' = "tools" /\ hist' = hist \o Steered(held) /\ held' = 0 /\ pre' = <<>>
            /\ fresh' = (fresh \/ Bug # "discard_rearms") /\ settled' = TRUE /\ Make(<<"d">>)
            /\ UNCHANGED <<open, steps, rapid, rounds, recovered, ccut, mode, asking, foreign,
                           pending, recov, failed, failedby>>
       ELSE /\ EndTurn /\ failed' = TRUE /\ failedby' = asking /\ UNCHANGED settled
    /\ UNCHANGED <<run, gap, want, hs, grew, world>>

\* The summary call fails after its retries, or the provider writes no block. A failed block
\* falls back to the local summary over the same cut (C16), which planted no_fallback skips.
\* A failed local summary keeps every history message, and the turn fails
\* (specs/005-compaction/README.md, Decisions). The host may cancel the turn instead.
SummaryFail ==
    /\ ph = "compacting" /\ AllStored
    /\ IF asking = "provider" /\ Bug # "no_fallback"
       THEN /\ asking' = "local"
            /\ UNCHANGED <<ph, hist, open, steps, fresh, rapid, rounds, recovered, ccut, mode, held,
                           foreign, pending, unstored, pre, recov, failed, failedby>>
       ELSE /\ EndTurn /\ failed' = TRUE /\ failedby' = asking
    /\ UNCHANGED <<run, gap, settled, grew, want, hs, world>>
SummaryCancel ==
    /\ ph = "compacting"
    /\ EndTurn
    /\ UNCHANGED <<failed, failedby, run, gap, settled, grew, want, hs, world>>

\* The host cancels the turn, or its model call or a tool fails, during a model call or a tool
\* batch. The engine gives every open call its result first, which the Result steps are (T5 of
\* specs/002-tools), so the next turn's request holds each call's result. Planted stop_mid_batch
\* ends the turn with calls open. The core's `end` event serves it as it serves a hold.
Stop ==
    /\ ph \in {"call", "tools"} /\ (open = 0 \/ Bug = "stop_mid_batch")
    /\ EndTurn
    /\ UNCHANGED <<failed, failedby, run, gap, settled, grew, want, hs, world>>

\* Between turns the host compacts by hand, which keeps nothing after the summary. Like a turn,
\* it starts once the records before it are stored.
ManualCompact ==
    /\ Manual /\ ph = "idle" /\ AllStored /\ Summarizable(Len(hist), hist)
    /\ StartCompaction("manual", Len(hist), 0)
    /\ UNCHANGED <<failed, failedby, run, gap, settled, grew, want, hs, world>>

\* At a step boundary the engine adds a notice: the round's notices and hook texts after a
\* batch, or at a hold the host's notices, the steers read there, a blocked stop's feedback, or
\* the output enforcement's text. It rides in the next model call, so it makes no record.
Notice ==
    /\ ph = "tools" /\ open = 0 /\ noticed < Notices /\ Len(hist) + 1 <= Msgs
    /\ hist' = Append(hist, "n") /\ noticed' = noticed + 1
    /\ UNCHANGED <<ph, open, steps, fresh, rapid, rounds, recovered, ccut, mode, asking, foreign,
                   held, pending, unstored, ghost, turns, steered>>

\* The host steers the running turn. A steer sent during a model call or a tool batch is read
\* at the same boundary as one sent just before it, so only those two points are modeled: at a
\* step boundary, and during an automatic or recovery compaction.
Steer ==
    /\ steered < Steers /\ pending = 0
    /\ \/ ph = "tools" /\ open = 0
       \/ ph = "compacting" /\ mode # "manual"
    /\ pending' = 1 /\ steered' = steered + 1
    /\ UNCHANGED <<ph, hist, open, steps, fresh, rapid, rounds, recovered, ccut, mode, asking,
                   foreign, held, unstored, ghost, turns, noticed>>

\* Between turns the host switches to a model that cannot read the block at history's head.
\* The next boundary compacts by the block's writer before any model call, and the commit's
\* summary belongs to the new model (codex-rs/core/src/session/turn.rs at rust-v0.174.0).
\* Planted skip_switch sends the call with the block.
Switch ==
    /\ Switches /\ ph = "idle" /\ hist # <<>> /\ hist[1] = "B" /\ ~foreign
    /\ foreign' = TRUE
    /\ UNCHANGED <<ph, hist, open, steps, fresh, rapid, rounds, recovered, ccut, mode, asking,
                   held, pending, unstored, ghost, world>>

\* The store acknowledges the oldest record.
Land ==
    LET r == Head(unstored) IN
    /\ unstored # <<>> /\ unstored' = Tail(unstored)
    /\ gap' = CASE r[1] = "a" -> Sat(gap + 1)
                [] r[1] = "c" -> 0
                [] OTHER -> gap
    /\ run' = IF r[1] = "c" THEN NextRapid(r[4], run, gap) ELSE run
    /\ UNCHANGED <<turn, want, hs, pre, recov, failed, failedby, settled, grew, world>>

\* Nothing left to do. Without this TLC reports the end of every behavior as a deadlock.
Done == ph = "idle" /\ turns = Turns /\ AllStored /\ UNCHANGED vars


Next == \/ Prompt \/ Decide \/ Hold \/ Result \/ Refused \/ Notice
        \/ \E n \in 0..MaxCalls : Reply(n)
        \/ SummaryOk \/ SummaryNoShrink \/ SummaryFail \/ SummaryCancel \/ Stop \/ ManualCompact
        \/ Steer \/ Switch
        \/ Land \/ Done

\* The summary call keeps replying, and the store keeps acknowledging.
Fairness == WF_vars(SummaryOk) /\ WF_vars(SummaryNoShrink) /\ WF_vars(Land)

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK == /\ ph \in Phases /\ hist \in Seq(Msg)
          /\ Len(hist) <= Msgs + 2 /\ open \in 0..MaxCalls
          /\ steps \in 0..(MaxSteps + Steers + Notices)
          /\ fresh \in BOOLEAN /\ rapid \in 0..3 /\ rounds \in 0..Rapid
          /\ recovered \in BOOLEAN /\ ccut \in Nat /\ mode \in Modes /\ asking \in Askings
          /\ held \in 0..1 /\ failedby \in Askings /\ foreign \in BOOLEAN
          /\ pending \in 0..1 /\ recov \in Nat /\ failed \in BOOLEAN /\ run \in Nat
          /\ gap \in 0..Rapid /\ hs \in 0..1 /\ turns \in 0..Turns /\ steered \in 0..Steers
          /\ noticed \in 0..Notices /\ grew \in BOOLEAN /\ settled \in BOOLEAN

\* C1. A compaction starts only at a step boundary of a non-empty history.
StartsAtBoundary == ph = "compacting" => open = 0 /\ Summarizable(ccut, pre)

\* C2. The request after a compaction holds the summary and every later message, in order.
SummaryThenLater == IsPrefix(want, hist)

\* C3. The kept part starts at a user message or at the reply whose results it keeps. Only a
\* manual compaction keeps nothing.
CutKeepsPairs ==
    ph = "compacting" => \/ mode = "manual" /\ ccut = Len(pre)
                         \/ Len(pre) > ccut /\ pre[ccut + 1] \in Heads

\* C4. A compaction leaves history as it was until its commit, so a failure or a cancel
\* leaves every message.
FailureKeepsHistory == ph = "compacting" => hist = pre

\* C7. No automatic compaction starts before the reply after the last compaction.
OncePerTrigger == ph = "compacting" /\ mode = "auto" => ~settled

\* C8. Automatic compactions fewer than Rapid rounds apart come at most two in a row. A row is
\* counted over the stored commits: a recovery ends it and counts one, and a manual compaction
\* ends it and counts none.
RapidCompactionsCapped == run <= 2

\* C9. A turn recovers from an overflow at most once.
RecoveryOnce == recov <= 1

\* C10. No model call goes out with the estimate at or above the limit unless C7 or C8 holds
\* compaction back or nothing is left to summarize.
CompactsWhenDue ==
    ph = "call" => ~(/\ Len(hist) >= Limit /\ ~fresh /\ ~(rapid >= 2 /\ rounds < Rapid)
                     /\ Summarizable(Cut(hist), hist))

\* C11. A steer read at the boundary where a compaction runs follows the kept messages.
SteerSurvivesCompaction ==
    want # <<>> => \A j \in 1..hs : Len(hist) >= Len(want) + j /\ hist[Len(want) + j] = "s"

\* C16. A failed block falls back to the local summary, so only a failed local summary fails the
\* turn.
FallbackOnFailure == failed => failedby = "local"

\* C17. A recovery never asks the provider for a block.
RecoveryLocal == ph = "compacting" /\ mode = "recovery" => asking = "local"

\* C18. No model call sends a block at history's head that its model cannot read.
ReadableHead == ph = "call" => ~foreign

\* C19. A local summary outside a switch replaces history only when the request shrinks.
CommitShrinks == ~grew

\* C20. The results of a reply come right after it, and no other message holds results. Only the
\* last reply may wait for its own, while the turn runs its batch.
ResultsFollowCalls ==
    /\ \A i \in DOMAIN hist :
          /\ hist[i] = "r" => i > 1 /\ hist[i - 1] \in {"a1", "a2", "a3"}
          /\ hist[i] \in {"a1", "a2", "a3"} =>
                 IF i < Len(hist) THEN hist[i + 1] = "r" ELSE open > 0
    /\ ph \in {"idle", "call", "compacting"} => open = 0

\* C15. Every compaction that starts ends committed, failed, or cancelled.
CompactionEnds == (ph = "compacting") ~> (ph # "compacting")

\* Witnesses: each must be violated, which shows the design config reaches the path.
\* A compaction in the middle of a turn keeps the round it cut at.
WitnessKeptRound == ~(Len(want) >= 2 /\ want[2] \in Replies)
\* A failed summary fails the turn and leaves history whole.
WitnessFailedSummary ==
    ~(ph = "idle" /\ failed)
\* The cap holds a due compaction back, and the call goes out.
WitnessCapHolds ==
    ~(ph = "call" /\ Len(hist) >= Limit /\ ~fresh /\ rapid >= 2 /\ rounds < Rapid
      /\ Summarizable(Cut(hist), hist))
\* A provider's block commits and leads history.
WitnessBlock == ~(hist # <<>> /\ hist[1] = "B")
\* A failed block falls back, and the local summary is asked outside a recovery.
WitnessFallback == ~(ph = "compacting" /\ Provider /\ mode # "recovery" /\ asking = "local")
\* A switch compacts by the block's writer before the turn's first call.
WitnessSwitch == ~(ph = "compacting" /\ mode = "switch")
\* A compaction keeps a notice the engine added in the round it cut at.
WitnessNoticeKept == ~(\E i \in DOMAIN want : want[i] = "n")
\* A summary no smaller than what it replaces is discarded, and the call goes out at the limit.
WitnessDiscard == ~(ph = "call" /\ fresh /\ hist[1] = "p" /\ Len(hist) >= Limit)
\* A steer sent during a compaction rides the request after the summary.
WitnessSteerAfterSummary ==
    ~(ph = "call" /\ fresh /\ Len(hist) >= 2 /\ hist[1] = "S" /\ Last(hist) = "s" /\ hs = 0)
=============================================================================
