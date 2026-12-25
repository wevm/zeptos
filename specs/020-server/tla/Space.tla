------------------------------- MODULE Space -------------------------------
(***************************************************************************)
(* The space of one namespace on a server whose host opens it for a        *)
(* request, as the TypeScript server does. The server lists the space,     *)
(* and drops it once nothing holds it. A call holds it, and so do a brain  *)
(* and the timer that starts a brain again. Server.tla keeps every entry,  *)
(* as the Zig server keeps its spaces.                                     *)
(*                                                                         *)
(* `dispose` stops the brains of the listed space and starts no other. Bug *)
(* selects one planted defect, and check.tsv names the law that must       *)
(* catch it.                                                               *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Spaces, \* how many spaces the server opens
    Faults, \* how many brains fail
    Bug

Bugs == {"none", "timer_first", "brain_unheld"}
ASSUME Spaces \in Nat /\ Faults \in Nat /\ Bug \in Bugs

VARIABLES
    listed, \* the space that the server lists, 0 for none
    opened, \* how many spaces it opened
    holds,  \* what holds each space: "call", "brain" and "timer"
    works,  \* the spaces that run a brain
    up,     \* the server is not disposed
    faults
vars == <<listed, opened, holds, works, up, faults>>

Ids == 1..Spaces
Init == /\ listed = 0 /\ opened = 0 /\ holds = [s \in Ids |-> {}] /\ works = {} /\ up = TRUE
        /\ faults = 0

\* What `s` is listed as once `held` is all that holds it.
After(s, held) == IF held = {} /\ listed = s THEN 0 ELSE listed

\* A request opens the listed space, or another one.
Call ==
    /\ up
    /\ LET s == IF listed # 0 THEN listed ELSE opened + 1 IN
       /\ s \in Ids /\ "call" \notin holds[s]
       /\ holds' = [holds EXCEPT ![s] = @ \cup {"call"}]
       /\ listed' = s /\ opened' = IF listed = 0 THEN s ELSE opened
    /\ UNCHANGED <<works, up, faults>>

Return(s) ==
    /\ "call" \in holds[s] /\ holds' = [holds EXCEPT ![s] = @ \ {"call"}]
    /\ listed' = After(s, holds'[s]) /\ UNCHANGED <<opened, works, up, faults>>

\* A message of the call starts a brain. Planted brain_unheld lets it run without a hold.
Wake(s) ==
    /\ up /\ "call" \in holds[s] /\ s \notin works /\ works' = works \cup {s}
    /\ holds' = IF Bug = "brain_unheld" THEN holds ELSE [holds EXCEPT ![s] = @ \cup {"brain"}]
    /\ UNCHANGED <<listed, opened, up, faults>>

\* The brain ends, or fails and leaves a timer, which takes its hold first.
End(s) ==
    /\ s \in works /\ works' = works \ {s}
    /\ \/ UNCHANGED faults /\ holds' = [holds EXCEPT ![s] = @ \ {"brain"}]
       \/ /\ up /\ faults < Faults /\ faults' = faults + 1
          /\ holds' = [holds EXCEPT ![s] = (@ \cup {"timer"}) \ {"brain"}]
    /\ listed' = After(s, holds'[s]) /\ UNCHANGED <<opened, up>>

\* The timer starts a brain. Planted timer_first lets go of the space before the brain holds it.
Fire(s) ==
    /\ up /\ "timer" \in holds[s] /\ works' = works \cup {s}
    /\ holds' = [holds EXCEPT ![s] = (@ \ {"timer"}) \cup {"brain"}]
    /\ listed' = IF Bug = "timer_first" THEN After(s, holds[s] \ {"timer"}) ELSE listed
    /\ UNCHANGED <<opened, up, faults>>

Dispose ==
    /\ up /\ up' = FALSE /\ works' = works \ {listed}
    /\ holds' = [s \in Ids |-> IF s = listed THEN {} ELSE holds[s]] /\ listed' = 0
    /\ UNCHANGED <<opened, faults>>

Next == Call \/ Dispose \/ \E s \in Ids : Return(s) \/ Wake(s) \/ End(s) \/ Fire(s)
Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
TypeOK == /\ listed \in 0..opened /\ opened \in 0..Spaces /\ works \subseteq Ids
          /\ faults \in 0..Faults

\* S10. The server lists each space that anything works in, so there is one of them.
WorkIsListed == \A s \in Ids : (holds[s] # {} \/ s \in works) => listed = s
\* S10. No brain runs once the server is disposed.
DisposeStopsAll == ~up => works = {}

\* Witness: a timer started a brain with no call open.
WitnessAlone == ~(faults > 0 /\ \E s \in works : holds[s] = {"brain"})
=============================================================================
