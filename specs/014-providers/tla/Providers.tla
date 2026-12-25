----------------------------- MODULE Providers -----------------------------
(***************************************************************************)
(* One session that changes its provider and model between requests: what   *)
(* each model call carries, and to whom. The engine holds the provider and  *)
(* model it writes requests for, the host holds the connection with its    *)
(* address and key, and the history holds each reply with the pair that    *)
(* wrote it (src/core/protocol/openai_chat.zig, `Tag`).                     *)
(*                                                                         *)
(* The world: a call answers with text, with tool calls, or with a stream   *)
(* that is cut after a tool call began. The caller switches the model at    *)
(* any time, which the next request takes, and the provider only while no   *)
(* request runs. A process may stop at any point and resume on another      *)
(* model, which rebuilds the history from the journal. Bug selects one      *)
(* planted defect, and check.tsv names the law that must catch it.          *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Vendors, Models, MaxReplies, Bug

Bugs == {"none", "key_of_the_first", "echo_to_all", "echo_by_model", "echo_dropped_on_resume",
         "switch_while_running", "run_a_cut_call"}

ASSUME /\ Vendors # {} /\ Models # {} /\ MaxReplies \in 1..4 /\ Bug \in Bugs

Pairs == [vendor: Vendors, model: Models]
None  == [vendor |-> "", model |-> ""]

VARIABLES
    phase,    \* idle, calling, or tools
    target,   \* the provider and model the engine writes requests for
    next,     \* the model that the next request takes
    host,     \* the address and the key's owner on the connection
    history,  \* the replies, each with the pair that wrote it and whether its echo is whole
    call,     \* the last model call: its pair, address, key, and the replies whose echo it holds
    ranCut    \* a tool ran from a reply that did not end (history variable)

vars == <<phase, target, next, host, history, call, ranCut>>

NoCall == [pair |-> None, address |-> "", key |-> "", echoes |-> {}, replies |-> 0]

Init == \E v \in Vendors, m \in Models :
    /\ phase = "idle" /\ target = [vendor |-> v, model |-> m] /\ next = m
    /\ host = [address |-> v, key |-> v] /\ history = <<>> /\ call = NoCall /\ ranCut = FALSE

\* Whether the request for `pair` holds the echo of `reply`.
Holds(pair, reply) ==
    /\ reply.whole
    /\ CASE Bug = "echo_to_all"   -> TRUE
         [] Bug = "echo_by_model" -> reply.pair.model = pair.model
         [] OTHER                 -> reply.pair = pair

\* The engine writes one request for `pair`, and the host adds its address and key.
Send(pair) ==
    /\ phase' = "calling" /\ target' = pair
    /\ call' = [pair |-> pair, address |-> host.address, key |-> host.key,
                echoes |-> {i \in DOMAIN history : Holds(pair, history[i])},
                replies |-> Len(history)]

Prompt ==
    /\ phase = "idle" /\ Len(history) < MaxReplies
    /\ Send([target EXCEPT !.model = next])
    /\ UNCHANGED <<next, host, history, ranCut>>

Reply(kind) ==
    /\ phase = "calling"
    /\ history' = Append(history, [pair |-> target, whole |-> TRUE])
    /\ phase' = IF kind = "calls" THEN "tools" ELSE "idle"
    /\ UNCHANGED <<target, next, host, call, ranCut>>

\* The stream ends inside a tool call. The reply is refused, and none of its calls run.
Cut ==
    /\ phase = "calling"
    /\ IF Bug = "run_a_cut_call"
         THEN /\ history' = Append(history, [pair |-> target, whole |-> TRUE])
              /\ phase' = "tools" /\ ranCut' = TRUE
         ELSE UNCHANGED <<history, ranCut>> /\ phase' = "idle"
    /\ UNCHANGED <<target, next, host, call>>

ToolsDone ==
    /\ phase = "tools"
    /\ IF Len(history) < MaxReplies
         THEN Send(target)
         ELSE phase' = "idle" /\ UNCHANGED <<target, call>>
    /\ UNCHANGED <<next, host, history, ranCut>>

SwitchModel(m) ==
    /\ m # next /\ next' = m
    /\ UNCHANGED <<phase, target, host, history, call, ranCut>>

SwitchVendor(v, m) ==
    /\ phase = "idle" \/ Bug = "switch_while_running"
    /\ v # target.vendor
    /\ host' = [address |-> v, key |-> IF Bug = "key_of_the_first" THEN host.key ELSE v]
    /\ next' = m
    \* A turn that runs keeps the pair it started on, so only an idle session moves at once.
    /\ target' = IF phase = "idle" THEN [vendor |-> v, model |-> m] ELSE target
    /\ UNCHANGED <<phase, history, call, ranCut>>

\* The process stops, and another reads the journal and opens the session on any pair. A turn cut
\* here is over, as a session whose limits end it.
Resume(v, m) ==
    /\ phase' = "idle" /\ target' = [vendor |-> v, model |-> m] /\ next' = m
    /\ host' = [address |-> v, key |-> v]
    /\ history' = IF Bug = "echo_dropped_on_resume"
                    THEN [i \in DOMAIN history |-> [history[i] EXCEPT !.whole = FALSE]]
                    ELSE history
    /\ UNCHANGED <<call, ranCut>>

Next ==
    \/ Prompt
    \/ \E kind \in {"text", "calls"} : Reply(kind)
    \/ Cut
    \/ ToolsDone
    \/ \E m \in Models : SwitchModel(m)
    \/ \E v \in Vendors, m \in Models : SwitchVendor(v, m) \/ Resume(v, m)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"idle", "calling", "tools"} /\ target \in Pairs /\ next \in Models
    /\ host \in [address: Vendors, key: Vendors]
    /\ Len(history) <= MaxReplies
    /\ \A i \in DOMAIN history : history[i] \in [pair: Pairs, whole: BOOLEAN]
    /\ ranCut \in BOOLEAN

\* V1.
KeyToItsVendor == call.key = call.address

\* V2. The address counts, not only the pair the engine wrote the request for.
EchoToItsWriter ==
    \A i \in call.echoes :
        history[i].pair = call.pair /\ history[i].pair.vendor = call.address

\* V3.
EchoReturns ==
    \A i \in 1..call.replies : history[i].pair = call.pair => i \in call.echoes

\* V4.
WholeCallsRun == ~ranCut
=============================================================================
