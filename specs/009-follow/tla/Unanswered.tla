----------------------------- MODULE Unanswered -----------------------------
(***************************************************************************)
(* One input of a device whose messages may get no answer. Follow.tla      *)
(* lands a message in the step that sends it, and loses the answer only    *)
(* with the process. Here the process runs on, and the message lands at    *)
(* any later time or never. The device may send again meanwhile, or take   *)
(* the session's lease and admit the input itself.                         *)
(*                                                                         *)
(* A server looks for the request past the position that the device had    *)
(* read, and queues it only if none is there. No step waits for time. Bug  *)
(* selects one planted defect, and check.tsv names the law that must catch *)
(* it.                                                                     *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Sends,    \* the attempts to send
    Refusals, \* how many refusals the brain and the server make
    Bug

Bugs == {"none", "forget_sent", "forget_resent", "blind_server"}
ASSUME Sends \in Nat /\ Refusals \in Nat /\ Bug \in Bugs

VARIABLES
    input,    \* {"open", "done", "refused"} what the device shows
    fresh,    \* no attempt to send or admit the input can have worked
    sending,  \* this process sent a message that it has not found in the inbox
    sent,     \* the position of the message it waits for, 0 for none
    seen,     \* the position it read the inbox to
    leads,    \* the device is the session's brain
    air,      \* the messages on their way, each as the position its sender had read
    box,      \* the inbox: a sequence of "queued", "admitted" and "refused"
    journal,  \* the journal holds the request
    sends, refusals
vars == <<input, fresh, sending, sent, seen, leads, air, box, journal, sends, refusals>>

Init == /\ input = "open" /\ fresh = TRUE /\ sending = FALSE /\ sent = 0 /\ seen = 0
        /\ leads = FALSE /\ air = <<>> /\ box = <<>> /\ journal = FALSE
        /\ sends = 0 /\ refusals = 0

\* The device sends. An attempt before this one had no answer, so it may still land and the input
\* is no longer fresh. Planted forget_resent keeps it fresh.
Send ==
    /\ input = "open" /\ ~leads /\ sent = 0 /\ seen = Len(box) /\ sends < Sends
    /\ sends' = sends + 1 /\ sending' = TRUE
    /\ fresh' = IF sending /\ Bug # "forget_resent" THEN FALSE ELSE fresh
    /\ air' = Append(air, seen)
    /\ UNCHANGED <<input, sent, seen, leads, box, journal, refusals>>

\* A message lands. Planted blind_server queues it beside another one of the same attempt.
Land(i) ==
    /\ air' = [k \in 1..(Len(air) - 1) |-> IF k < i THEN air[k] ELSE air[k + 1]]
    /\ box' = IF Len(box) > air[i] /\ Bug # "blind_server" THEN box ELSE Append(box, "queued")
    /\ UNCHANGED <<input, fresh, sending, sent, seen, leads, journal, sends, refusals>>

\* The device reads the inbox. It finds its own message, but trusts none after it stopped waiting
\* for one.
Read ==
    /\ seen < Len(box) /\ seen' = seen + 1
    /\ IF sending /\ input = "open" THEN sent' = seen + 1 /\ sending' = FALSE /\ fresh' = FALSE
       ELSE UNCHANGED <<sent, sending, fresh>>
    /\ UNCHANGED <<input, leads, air, box, journal, sends, refusals>>

\* The device reads the answer to its message.
Settle ==
    /\ input = "open" /\ sent # 0 /\ box[sent] # "queued"
    /\ input' = IF box[sent] = "refused" THEN "refused" ELSE "done"
    /\ UNCHANGED <<fresh, sending, sent, seen, leads, air, box, journal, sends, refusals>>

\* The server answers the last attempt with a refusal for good, and that message never lands. An
\* input that is not fresh stays, since an earlier message may run it.
Deny ==
    /\ input = "open" /\ sending /\ air # <<>> /\ air[Len(air)] = seen /\ refusals < Refusals
    /\ refusals' = refusals + 1 /\ air' = SubSeq(air, 1, Len(air) - 1)
    /\ input' = IF fresh THEN "refused" ELSE input
    /\ UNCHANGED <<fresh, sending, sent, seen, leads, box, journal, sends>>

\* The device takes the lease once it read the inbox, or loses it.
Lead == /\ (leads \/ seen = Len(box)) /\ leads' = ~leads
        /\ UNCHANGED <<input, fresh, sending, sent, seen, air, box, journal, sends, refusals>>

\* The device is the brain, and admits its input or refuses it, as with `queue-full`. A message
\* without an answer may still land. Planted forget_sent takes the input for fresh.
Admit ==
    /\ input = "open" /\ leads /\ sent = 0
    /\ fresh' = IF sending /\ Bug # "forget_sent" THEN FALSE ELSE fresh
    /\ \/ journal' = TRUE /\ input' = "done" /\ UNCHANGED refusals
       \/ /\ ~journal /\ refusals < Refusals /\ refusals' = refusals + 1
          /\ input' = (IF fresh' THEN "refused" ELSE input) /\ UNCHANGED journal
    /\ UNCHANGED <<sending, sent, seen, leads, air, box, sends>>

\* The brain, on this device or another, takes the oldest message. It never refuses a request that
\* the journal holds.
Handle ==
    /\ \E m \in 1..Len(box) :
        /\ box[m] = "queued" /\ \A k \in 1..(m - 1) : box[k] # "queued"
        /\ \/ box' = [box EXCEPT ![m] = "admitted"] /\ journal' = TRUE /\ UNCHANGED refusals
           \/ /\ ~journal /\ refusals < Refusals /\ refusals' = refusals + 1
              /\ box' = [box EXCEPT ![m] = "refused"] /\ UNCHANGED journal
    /\ UNCHANGED <<input, fresh, sending, sent, seen, leads, air, sends>>

Next == \/ Send \/ Read \/ Settle \/ Deny \/ Lead \/ Admit \/ Handle
        \/ \E i \in 1..Len(air) : Land(i)
Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
TypeOK == /\ input \in {"open", "done", "refused"} /\ seen <= Len(box) /\ sent <= seen
          /\ Len(air) <= Sends /\ refusals \in 0..Refusals

\* F5.
NothingLost == input = "done" => journal
\* F7.
RefusedNeverRuns == input = "refused" => ~journal

\* Witness: the brain refused the input while a message of it was on its way, and it stayed.
WitnessLate == ~(leads /\ input = "open" /\ refusals > 0 /\ air # <<>> /\ box = <<>>)
=============================================================================
