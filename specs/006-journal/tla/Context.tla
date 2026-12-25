------------------------------- MODULE Context -------------------------------
(***************************************************************************)
(* What the model reads across a crash. Journal.tla checks the order of a *)
(* turn's records. This module checks the text around them that the       *)
(* engine writes: hook contexts, steers, a summary and a cell's nested    *)
(* results.                                                                *)
(*                                                                         *)
(* One turn makes a model call, runs a cell with two nested calls, may    *)
(* write a summary, and makes a second model call. Each steer that        *)
(* arrives after a reply adds one more call. The intent of a call holds   *)
(* every text that joined the history since the last record that held     *)
(* one. A steer writes a record of its own when it arrives.               *)
(*                                                                         *)
(* A hook, a summary call or a nested call answers with other text each   *)
(* time it runs. The model gives each such text the number of the process *)
(* that made it, so a text that came back from the log differs from one   *)
(* that a later process made again.                                       *)
(*                                                                         *)
(* The store takes any group of the oldest records at once. A crash loses *)
(* the rest and all memory, and the next process runs the turn again from *)
(* its first step on what the log holds. With Eager a model call goes out *)
(* beside its intent. Bug selects one planted defect.                     *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS MaxCrashes, MaxSteers, Summary, Eager, Bug

Bugs == {"none", "rebuild_context", "start_as_resume", "steer_again", "steer_before_summary_lost",
         "steer_before_mark", "nested_unstored", "summary_again", "group_out_of_order"}

ASSUME /\ MaxCrashes \in 0..3 /\ MaxSteers \in 0..2
       /\ Summary \in BOOLEAN /\ Eager \in BOOLEAN /\ Bug \in Bugs

Nests  == 1..2
Steers == 1..MaxSteers
Calls  == 1..(2 + MaxSteers)

VARIABLES
    pc,       \* where the process is in the turn
    call,     \* the model call it makes or makes next
    nest,     \* the nested call it makes or makes next
    hist,     \* the conversation in memory
    mark,     \* how many of its texts a record of this log holds
    made,     \* the records this process made, the stored ones first
    stored,   \* the store's records
    bar,      \* how many records must be stored before the process goes on
    pend,     \* the steers no call has read
    steers,   \* how many steers arrived (the sender counts them)
    crashes,
    sent,     \* [Calls -> Seq] the conversation each call sent first (history)
    differs,  \* a call was sent again with another conversation (history)
    seen,     \* the nested results that a hook, a hand or the cell acted on (history)
    asked     \* a summary was asked for while the log held one (history)

vars == <<pc, call, nest, hist, mark, made, stored, bar, pend, steers, crashes, sent, differs, seen,
          asked>>

Range(s) == {s[i] : i \in DOMAIN s}
IsPrefix(a, b) == Len(a) <= Len(b) /\ SubSeq(b, 1, Len(a)) = a
Max(X) == CHOOSE x \in X : \A y \in X : y <= x

\* The number of the process, which every text that it makes carries.
Now == crashes + 1
Text(t, v) == [text |-> t, by |-> v]

\* A record: its type, the number of its call, nested call or steer, and the texts it holds.
Rec(t, n, texts) == [type |-> t, n |-> n, texts |-> texts]
Has(log, t, n) == \E i \in DOMAIN log : log[i].type = t /\ log[i].n = n
Of(log, t, n) == CHOOSE r \in Range(log) : r.type = t /\ r.n = n

\* The steers a restart holds for the next call: those after the last model call's intent, since
\* a call reads every steer that waits. Planted steer_again holds every steer, and planted
\* steer_before_summary_lost counts a summary's intent as a call that read them.
Waiting(log) ==
    LET reads(r) == r.type = "intent" \/ (Bug = "steer_before_summary_lost" /\ r.type = "ask")
        last == IF Bug = "steer_again" THEN 0 ELSE Max({0} \cup {i \in DOMAIN log : reads(log[i])})
        after == SubSeq(log, last + 1, Len(log))
    IN [i \in 1..Len(SelectSeq(after, LAMBDA r : r.type = "steer")) |->
            SelectSeq(after, LAMBDA r : r.type = "steer")[i].n]

Request == Rec("request", 0, <<Text("prompt", 0)>>)

Init == /\ pc = "start" /\ call = 1 /\ nest = 1 /\ hist = <<>> /\ mark = 0
        /\ made = <<Request>> /\ stored = <<>> /\ bar = 0 /\ pend = <<>> /\ steers = 0
        /\ crashes = 0 /\ sent = [c \in Calls |-> <<>>] /\ differs = FALSE /\ seen = {}
        /\ asked = FALSE

\* The store takes a group of the oldest records it lacks. Planted group_out_of_order takes one
\* without the records before it.
Land == /\ pc # "crashed" /\ Len(stored) < Len(made)
        /\ \/ \E n \in (Len(stored) + 1)..Len(made) : stored' = SubSeq(made, 1, n)
           \/ /\ Bug = "group_out_of_order" /\ Len(made) > Len(stored) + 1
              /\ stored' = Append(stored, made[Len(made)])
        /\ UNCHANGED <<pc, call, nest, hist, mark, made, bar, pend, steers, crashes, sent, differs,
                       seen, asked>>

Write(records) == made' = made \o records
History(texts) == hist' = hist \o texts
Quiet == UNCHANGED <<stored, steers, crashes, seen, asked, sent, differs>>

\* The turn's first step. If no call of the session was recorded, the hooks of a new session run and
\* add their context. Planted start_as_resume runs those of a resumed session once the log holds the
\* request, and they add none. A turn whose first intent is stored reads its texts from there.
Start == /\ pc = "start" /\ pc' = "begin" /\ call' = 1
         /\ History(<<Text("prompt", 0)>> \o
                    IF Bug = "start_as_resume" /\ stored # <<>> THEN <<>>
                    ELSE <<Text("start", Now)>>)
         /\ UNCHANGED <<nest, mark, made, bar, pend>> /\ Quiet

\* The process takes `texts` as what a record adds to the history. A record that the log holds gives
\* back its own. Planted rebuild_context keeps what this process made in its place.
Restored(type) ==
    IF Has(stored, type, call) /\ Bug # "rebuild_context"
    THEN SubSeq(hist, 1, mark) \o Of(stored, type, call).texts
    ELSE hist

Fresh(from) == SubSeq(from, mark + 1, Len(from))

\* A model call begins: a stored intent keeps its texts and reads no steer. A new one reads every
\* steer that waits.
Begin == /\ pc = "begin"
         /\ IF Has(stored, "intent", call)
            THEN /\ hist' = Restored("intent") /\ UNCHANGED <<made, pend>>
            ELSE LET all == hist \o [i \in DOMAIN pend |-> Text("steer", pend[i])]
                 IN /\ hist' = all /\ pend' = <<>>
                    /\ Write(<<Rec("intent", call, Fresh(all))>>)
         /\ mark' = Len(hist') /\ bar' = Len(made') /\ pc' = "send"
         /\ UNCHANGED <<call, nest>> /\ Quiet

\* After the first reply comes the cell, and after a later one the hold.
Next(c) == IF c = 1 THEN "cell" ELSE "hold"

\* The call goes out once its intent is stored, or at once with Eager. A stored reply takes its place.
Send == /\ pc = "send"
        /\ IF Has(stored, "reply", call)
           THEN /\ History(Of(stored, "reply", call).texts)
                /\ UNCHANGED <<made, sent, differs>>
           ELSE /\ Len(stored) >= bar \/ Eager
                /\ sent' = [sent EXCEPT ![call] = IF @ = <<>> THEN hist ELSE @]
                /\ differs' = (differs \/ sent[call] \notin {<<>>, hist})
                /\ Write(<<Rec("reply", call, <<Text("reply", Now)>>)>>)
                /\ History(<<Text("reply", Now)>>)
        /\ mark' = Len(hist') /\ pc' = Next(call) /\ call' = call + 1
        /\ UNCHANGED <<nest, bar, pend, stored, steers, crashes, seen, asked>>

\* The cell begins. One that a crash cut off ends interrupted, after its nested calls.
Cell == /\ pc = "cell" /\ nest' = 1
        /\ IF Has(stored, "cellres", 0)
           THEN /\ History(Of(stored, "cellres", 0).texts) /\ pc' = "post" /\ UNCHANGED <<made, bar>>
           ELSE IF Has(stored, "cell", 0)
           THEN /\ Write(SelectSeq([n \in Nests |-> Rec("nestres", n, <<Text("cut", 0)>>)],
                                   LAMBDA r : Has(stored, "nest", r.n)
                                              /\ ~Has(stored, "nestres", r.n))
                         \o <<Rec("cellres", 0, <<Text("cut", 0)>>)>>)
                /\ History(<<Text("cut", 0)>>) /\ pc' = "post" /\ UNCHANGED bar
           ELSE /\ Write(<<Rec("cell", 0, <<>>), Rec("nest", 1, <<>>)>>) /\ bar' = Len(made')
                /\ pc' = "nest" /\ UNCHANGED hist
        /\ UNCHANGED <<call, mark, pend>> /\ Quiet

\* A nested call runs once its intent is stored.
Nest == /\ pc = "nest" /\ Len(stored) >= bar
        /\ Write(<<Rec("nestres", nest, <<Text("nested", Now)>>)>>) /\ bar' = Len(made')
        /\ pc' = "nested" /\ UNCHANGED <<call, nest, hist, mark, pend>> /\ Quiet

\* A hook, a hand and the cell act on the nested result once it is stored. Planted nested_unstored
\* does not wait. The cell then makes its next call or ends.
Nested == /\ pc = "nested"
          /\ Len(stored) >= bar \/ Bug = "nested_unstored"
          /\ seen' = seen \cup {<<nest, Now>>}
          /\ IF nest < 2
             THEN /\ nest' = nest + 1 /\ Write(<<Rec("nest", nest + 1, <<>>)>>)
                  /\ bar' = Len(made') /\ pc' = "nest" /\ UNCHANGED hist
             ELSE /\ Write(<<Rec("cellres", 0, <<Text("cell", Now)>>)>>)
                  /\ History(<<Text("cell", Now)>>) /\ pc' = "post" /\ UNCHANGED <<nest, bar>>
          /\ UNCHANGED <<call, mark, pend, stored, steers, crashes, asked, sent, differs>>

\* The hooks after a tool call run on each process, also on a stored result, and add their context.
\* The engine leaves them out once the next call's intent is stored. The model allows both, since the
\* intent's texts replace theirs.
Post == /\ pc = "post" /\ History(<<Text("post", Now)>>)
        /\ pc' = (IF Summary THEN "ask" ELSE "begin")
        /\ UNCHANGED <<call, nest, mark, made, bar, pend>> /\ Quiet

\* The summary call begins. Its intent holds the texts so far, as a model call's does, and it reads
\* no steer.
Ask == /\ pc = "ask"
       /\ hist' = Restored("ask") /\ mark' = Len(hist')
       /\ IF Has(stored, "ask", call)
          THEN UNCHANGED made
          ELSE Write(<<Rec("ask", call, Fresh(hist))>>)
       /\ bar' = Len(made') /\ pc' = "sum" /\ UNCHANGED <<call, nest, pend>> /\ Quiet

\* The first call's reply ends what the summary replaces.
Cut == CHOOSE i \in DOMAIN hist : hist[i].text = "reply"
\* The summary takes the place of the texts up to the cut. A stored one is not asked for again,
\* which planted summary_again does. The texts after the summary are in earlier records, so the mark
\* moves to the end, and steers join after it. Planted steer_before_mark joins them before it.
Sum == /\ pc = "sum"
       /\ LET held == Has(stored, "summary", call) /\ Bug # "summary_again"
              text == IF held THEN Of(stored, "summary", call).texts ELSE <<Text("summary", Now)>>
              late == IF Bug = "steer_before_mark" /\ ~Has(stored, "intent", call)
                      THEN [i \in DOMAIN pend |-> Text("steer", pend[i])] ELSE <<>>
          IN /\ held \/ Len(stored) >= bar
             /\ IF held THEN UNCHANGED made ELSE Write(<<Rec("summary", call, text)>>)
             /\ asked' = (asked \/ (~held /\ Has(stored, "summary", call)))
             /\ hist' = text \o SubSeq(hist, Cut + 1, Len(hist)) \o late
             /\ pend' = (IF late = <<>> THEN pend ELSE <<>>)
       /\ mark' = Len(hist') /\ pc' = "begin"
       /\ UNCHANGED <<call, nest, bar, stored, steers, crashes, seen, sent, differs>>

\* The turn holds after a reply without calls. A steer that waits goes into one more call, and
\* otherwise the turn ends.
Hold == /\ pc = "hold"
        /\ IF pend # <<>> \/ Has(stored, "intent", call)
           THEN pc' = "begin" /\ UNCHANGED made
           ELSE pc' = "end" /\ (IF Has(stored, "finished", 0) THEN UNCHANGED made
                                ELSE Write(<<Rec("finished", 0, <<>>)>>))
        /\ UNCHANGED <<call, nest, hist, mark, bar, pend>> /\ Quiet

\* A steer arrives while the turn accepts one, from its first call to its end.
Steer == /\ pc \notin {"start", "end"} /\ (pc = "begin" => call > 1) /\ steers < MaxSteers
         /\ steers' = steers + 1 /\ pend' = Append(pend, steers + 1)
         /\ Write(<<Rec("steer", steers + 1, <<>>)>>)
         /\ UNCHANGED <<pc, call, nest, hist, mark, stored, bar, crashes, sent, differs, seen, asked>>

\* A crash keeps the store alone, and the next process begins the turn again. The client sends a
\* request or a steer that never landed again.
Crash == /\ crashes < MaxCrashes /\ ~Has(stored, "finished", 0) /\ crashes' = crashes + 1
         /\ pc' = "start" /\ call' = 1 /\ nest' = 1 /\ hist' = <<>> /\ mark' = 0 /\ bar' = 0
         /\ made' = (IF stored = <<>> THEN <<Request>> ELSE stored)
         /\ pend' = Waiting(stored)
         /\ steers' = Cardinality({r \in Range(stored) : r.type = "steer"})
         /\ UNCHANGED <<stored, sent, differs, seen, asked>>

Done == pc = "end" /\ stored = made /\ UNCHANGED vars

Step == Start \/ Begin \/ Send \/ Cell \/ Nest \/ Nested \/ Post \/ Ask \/ Sum \/ Hold
NextStep == Land \/ Step \/ Steer \/ Crash \/ Done
Spec == Init /\ [][NextStep]_vars /\ WF_vars(Land) /\ WF_vars(Step)

\* The laws.

\* J2: the store holds the records in the order the process made them.
InOrder == IsPrefix(stored, made)

\* J18: every send of one model call holds the same conversation, whatever its hooks answer now.
\* An eager call can go out before its intent is stored, so it is outside the law.
SameConversation == ~Eager => ~differs

\* J19: a hook, a hand or the cell acts only on a nested result that the store holds.
NestedSeenStored ==
    \A s \in seen : \E r \in Range(stored) :
        r.type = "nestres" /\ r.n = s[1] /\ r.texts = <<Text("nested", s[2])>>

\* J20: a call reads each steer at most once, and a turn that ended read every one.
SteersRead ==
    LET steer(i, t) == hist[i].text = "steer" /\ hist[i].by = t IN
    /\ \A t \in Steers : Cardinality({i \in DOMAIN hist : steer(i, t)}) <= 1
    /\ pc = "end" => \A t \in 1..steers : \E i \in DOMAIN hist : steer(i, t)

\* J21: the engine never asks for a summary that the log holds.
SummaryAskedOnce == ~asked

\* J22: the first call reads what the hooks of a new session add, whatever crashes came before it.
StartHooksRead == sent[1] # <<>> => \E i \in DOMAIN sent[1] : sent[1][i].text = "start"

TurnEnds == <>(pc = "end" /\ Has(stored, "finished", 0))

\* Witnesses: each must be violated, which shows that the design reaches the path.
WitnessEndsAfterCrashes == ~(pc = "end" /\ crashes = MaxCrashes)
\* A steer that only the log kept reaches a call after a summary.
WitnessSteerFromLog ==
    ~(crashes > 0 /\ pc = "send" /\ call = 2 /\ pend = <<>> /\ hist[1].text = "summary"
      /\ hist[Len(hist)].text = "steer" /\ ~Has(stored, "intent", 2) /\ Has(stored, "summary", 2))
\* An eager call goes out twice, with another hook context.
WitnessEagerDiffers == ~differs
\* One group holds the records of two steps.
WitnessGroup == ~(stored = <<>> /\ Len(made) >= 3)
=============================================================================
