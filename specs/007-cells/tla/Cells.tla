-------------------------------- MODULE Cells --------------------------------
(***************************************************************************)
(* The live Code Mode cells of a turn (the `cells` core) and the world     *)
(* around it. An `exec` call starts a cell and observes it. The observer   *)
(* gets the cell's result when it ends, or the running status once its     *)
(* yield timer fires, and the cell runs on unobserved. A `wait` call names *)
(* a cell: it takes an ended cell's result, terminates it, or observes it  *)
(* until its own timer. The module decides and the engine acts. Each       *)
(* reaction is folded into the world action that triggers it.              *)
(*                                                                         *)
(* The world: the model sends calls 1..M in order, each an exec or a wait  *)
(* on any cell. The host answers each cell operation with a report: the    *)
(* cell ended, or waits on new nested calls, and may have printed. Nested  *)
(* calls return in any order, timers fire, and the turn may end at any     *)
(* time. An exec past the cap waits, and the engine offers the oldest     *)
(* waiting call a slot before it takes any other event (Pump). Bug selects *)
(* one planted defect, and check.tsv names the law that must catch it.     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS K, M, Cap, MaxNested, Bug

Bugs == {"none", "observe_twice", "resolve_while_busy", "take_twice", "ended_as_running",
         "drop_ended", "keep_nested", "end_keeps_cells", "no_cap", "no_pump", "forget_timer",
         "no_queue", "newest_first", "wait_forever"}

ASSUME /\ K \in 1..8 /\ M \in 1..8 /\ Cap \in 1..K /\ MaxNested \in 1..2 /\ Bug \in Bugs

Cells  == 1..K
Calls  == 1..M
Phases == {"none", "running", "ended", "closed"}

VARIABLES
    phase,    \* [Cells -> Phases]
    obs,      \* [Cells -> 0..M] the observing call, 0 when none
    busy,     \* [Cells -> 0..2] cell operations in flight
    timer,    \* [Cells -> BOOLEAN] the observer's timer runs
    holding,  \* [Cells -> BOOLEAN] past the yield, held for something to report
    nested,   \* [Cells -> 0..MaxNested] nested calls that run
    settled,  \* [Cells -> 0..MaxNested] settled calls not sent to the cell yet
    issued,   \* [Cells -> 0..MaxNested] nested calls the cell started, which bounds the model
    call,     \* [Calls -> {"none", "open", "queued", "done", "cut"}]
    takes,    \* [Cells -> 0..2] how often the cell's end went to a call (history)
    badYield, \* the running status went to a cell that does not run (history)
    nextCell, \* the next cell's id
    nextCall, \* the next call
    turn,     \* "on" or "off"
    badRefuse,\* an exec was refused while a slot was free or an observed cell ran (history)
    lastStart \* the latest call that started a cell (history)

vars == <<phase, obs, busy, timer, holding, nested, settled, issued, call, takes, badYield,
          nextCell, nextCall, turn, badRefuse, lastStart>>

Live == {c \in Cells : phase[c] \in {"running", "ended"}}

\* A live cell has an observer, whose end can free a slot before the next reply.
Observed == \E c \in Cells : obs[c] # 0

Queued == {k \in Calls : call[k] = "queued"}

\* The call the engine offers a slot next: the oldest, or with newest_first the newest.
Head == IF Bug = "newest_first" THEN CHOOSE k \in Queued : \A j \in Queued : j <= k
        ELSE CHOOSE k \in Queued : \A j \in Queued : k <= j

\* The engine has a waiting call to start or refuse, which it does before any other event.
CanPump == Queued # {} /\ (Cardinality(Live) < Cap \/ (~Observed /\ Bug # "wait_forever"))

Init == /\ phase = [c \in Cells |-> "none"] /\ obs = [c \in Cells |-> 0]
        /\ busy = [c \in Cells |-> 0] /\ timer = [c \in Cells |-> FALSE]
        /\ holding = [c \in Cells |-> FALSE] /\ nested = [c \in Cells |-> 0]
        /\ settled = [c \in Cells |-> 0] /\ issued = [c \in Cells |-> 0]
        /\ call = [k \in Calls |-> "none"] /\ takes = [c \in Cells |-> 0]
        /\ badYield = FALSE /\ nextCell = 1 /\ nextCall = 1 /\ turn = "on"
        /\ badRefuse = FALSE /\ lastStart = 0

\* Call k gets its result.
Answer(k) == call' = [call EXCEPT ![k] = "done"]

\* The model sends the next call, which gets its result at once.
AnsweredAtOnce == /\ Answer(nextCall) /\ nextCall' = nextCall + 1

\* Cell c is gone, and its end went to a call when `taken`.
Close(c, taken) ==
    /\ phase' = [phase EXCEPT ![c] = "closed"] /\ obs' = [obs EXCEPT ![c] = 0]
    /\ busy' = [busy EXCEPT ![c] = 0] /\ timer' = [timer EXCEPT ![c] = FALSE]
    /\ holding' = [holding EXCEPT ![c] = FALSE] /\ nested' = [nested EXCEPT ![c] = 0]
    /\ settled' = [settled EXCEPT ![c] = 0]
    /\ takes' = IF taken THEN [takes EXCEPT ![c] = takes[c] + 1] ELSE takes

\* Call k observes a new cell, with its first operation and its timer (C1, C2, C10).
StartCell(k) ==
    /\ nextCell <= K
    /\ phase' = [phase EXCEPT ![nextCell] = "running"]
    /\ obs' = [obs EXCEPT ![nextCell] = k]
    /\ busy' = [busy EXCEPT ![nextCell] = 1]
    /\ timer' = [timer EXCEPT ![nextCell] = TRUE]
    /\ call' = [call EXCEPT ![k] = "open"]
    /\ nextCell' = nextCell + 1 /\ lastStart' = k

\* An exec call starts a cell. A turn at Cap live cells holds at most Cap (C8): the call waits
\* while an observed cell runs, and is refused otherwise (C11). Planted no_cap ignores the cap,
\* and no_queue refuses at the cap.
Exec ==
    /\ turn = "on" /\ nextCall <= M /\ ~CanPump
    /\ nextCall' = nextCall + 1
    /\ \/ /\ Cardinality(Live) < Cap \/ Bug = "no_cap"
          /\ StartCell(nextCall)
          /\ UNCHANGED <<holding, nested, settled, issued, takes, badYield, turn, badRefuse>>
       \/ /\ Cardinality(Live) >= Cap /\ Bug # "no_cap" /\ Observed /\ Bug # "no_queue"
          \* The model's bound: a cell id is left for every waiting call.
          /\ nextCell + Cardinality(Queued) <= K
          /\ call' = [call EXCEPT ![nextCall] = "queued"]
          /\ UNCHANGED <<phase, obs, busy, timer, holding, nested, settled, issued, takes,
                         badYield, nextCell, turn, badRefuse, lastStart>>
       \/ /\ Cardinality(Live) >= Cap /\ Bug # "no_cap" /\ (~Observed \/ Bug = "no_queue")
          /\ Answer(nextCall)
          /\ badRefuse' = (badRefuse \/ Observed)
          /\ UNCHANGED <<phase, obs, busy, timer, holding, nested, settled, issued, takes,
                         badYield, nextCell, turn, lastStart>>

\* The engine offers the head waiting call a slot (C11): it starts a cell in a free slot, or is
\* refused once no observed cell can free one. Planted wait_forever never refuses it, and
\* newest_first offers the newest call first.
Pump ==
    /\ CanPump
    /\ \/ /\ Cardinality(Live) < Cap
          /\ StartCell(Head)
          /\ UNCHANGED <<holding, nested, settled, issued, takes, badYield, nextCall, turn,
                         badRefuse>>
       \/ /\ Cardinality(Live) >= Cap
          /\ Answer(Head)
          /\ UNCHANGED <<phase, obs, busy, timer, holding, nested, settled, issued, takes,
                         badYield, nextCell, nextCall, turn, badRefuse, lastStart>>

\* A restart thaws a cell from its snapshot before the turn's first call: it runs unobserved,
\* with the thaw as its one operation (C2, C6). A turn at Cap live cells leaves it lost (C8).
\* Planted no_cap ignores the cap.
Thaw ==
    /\ turn = "on" /\ nextCall = 1 /\ nextCell <= K
    /\ Cardinality(Live) < Cap \/ Bug = "no_cap"
    /\ UNCHANGED <<badRefuse, lastStart>>
    /\ phase' = [phase EXCEPT ![nextCell] = "running"]
    /\ busy' = [busy EXCEPT ![nextCell] = 1]
    /\ nextCell' = nextCell + 1
    /\ UNCHANGED <<obs, timer, holding, nested, settled, issued, call, takes, badYield, nextCall,
                   turn>>

\* A wait call on cell c. A cell that does not live is not found, and a cell with an observer
\* refuses a second one (C1). An ended cell's result goes to the call and the cell closes (C3,
\* C5). Terminate stops the cell and its nested calls (C6). Otherwise the call observes it with
\* its own timer (C10). Planted observe_twice replaces the observer, take_twice leaves an ended
\* cell after its end was taken, ended_as_running answers an ended cell with the running status,
\* and forget_timer observes without a timer.
Wait(c, terminate) ==
    /\ turn = "on" /\ nextCall <= M /\ ~CanPump
    /\ UNCHANGED <<badRefuse, lastStart>>
    /\ \/ /\ phase[c] \in {"none", "closed"}
          /\ AnsweredAtOnce
          /\ UNCHANGED <<phase, obs, busy, timer, holding, nested, settled, issued, takes,
                         badYield, nextCell, turn>>
       \/ /\ phase[c] = "running" /\ obs[c] # 0 /\ Bug # "observe_twice"
          /\ AnsweredAtOnce
          /\ UNCHANGED <<phase, obs, busy, timer, holding, nested, settled, issued, takes,
                         badYield, nextCell, turn>>
       \/ /\ phase[c] = "ended"
          /\ AnsweredAtOnce
          /\ IF Bug = "take_twice"
             THEN /\ takes' = [takes EXCEPT ![c] = takes[c] + 1]
                  /\ UNCHANGED <<phase, obs, busy, timer, holding, nested, settled>>
             ELSE Close(c, TRUE)
          /\ badYield' = (badYield \/ Bug = "ended_as_running")
          /\ UNCHANGED <<issued, nextCell, turn>>
       \/ /\ phase[c] = "running" /\ terminate /\ (obs[c] = 0 \/ Bug = "observe_twice")
          /\ AnsweredAtOnce
          /\ Close(c, TRUE)
          /\ UNCHANGED <<issued, badYield, nextCell, turn>>
       \/ /\ phase[c] = "running" /\ ~terminate /\ (obs[c] = 0 \/ Bug = "observe_twice")
          /\ obs' = [obs EXCEPT ![c] = nextCall]
          /\ timer' = [timer EXCEPT ![c] = Bug # "forget_timer"]
          /\ holding' = [holding EXCEPT ![c] = FALSE]
          /\ call' = [call EXCEPT ![nextCall] = "open"] /\ nextCall' = nextCall + 1
          /\ UNCHANGED <<phase, busy, nested, settled, issued, takes, badYield, nextCell, turn>>

\* Cell c's observer takes the running status, and the cell runs on unobserved (C4).
YieldTo(c) ==
    /\ Answer(obs[c])
    /\ obs' = [obs EXCEPT ![c] = 0] /\ holding' = [holding EXCEPT ![c] = FALSE]
    /\ badYield' = (badYield \/ phase[c] # "running")

\* The host answers cell c's operation. An ended cell runs nothing more (C6): its result goes
\* to its observer and the cell closes, or it waits for a wait (C5). A cell that waits on k new
\* nested calls takes the oldest settled call next (C9), and a report that printed yields to a
\* held observer. Planted drop_ended closes an unobserved ended cell, keep_nested leaves its
\* nested calls running, and no_pump sends no settled call.
Report(c, ended, k, printed) ==
    /\ phase[c] = "running" /\ busy[c] > 0 /\ ~CanPump
    /\ UNCHANGED <<badRefuse, lastStart>>
    /\ IF ended
       THEN /\ IF obs[c] # 0
               THEN /\ Answer(obs[c]) /\ Close(c, TRUE)
               ELSE IF Bug = "drop_ended"
               THEN /\ Close(c, FALSE) /\ UNCHANGED call
               ELSE /\ phase' = [phase EXCEPT ![c] = "ended"]
                    /\ busy' = [busy EXCEPT ![c] = 0]
                    /\ timer' = [timer EXCEPT ![c] = FALSE]
                    /\ holding' = [holding EXCEPT ![c] = FALSE]
                    /\ nested' = [nested EXCEPT ![c] = IF Bug = "keep_nested" THEN nested[c] ELSE 0]
                    /\ settled' = [settled EXCEPT ![c] = 0]
                    /\ UNCHANGED <<obs, call, takes>>
            /\ UNCHANGED <<issued, badYield, nextCell, nextCall, turn>>
       ELSE /\ issued[c] + k <= MaxNested
            /\ issued' = [issued EXCEPT ![c] = issued[c] + k]
            /\ nested' = [nested EXCEPT ![c] = nested[c] + k]
            /\ IF settled[c] > 0 /\ Bug # "no_pump"
               THEN /\ settled' = [settled EXCEPT ![c] = settled[c] - 1]
                    /\ busy' = [busy EXCEPT ![c] = busy[c]]
               ELSE /\ busy' = [busy EXCEPT ![c] = busy[c] - 1]
                    /\ UNCHANGED settled
            /\ IF printed /\ holding[c]
               THEN /\ YieldTo(c) /\ timer' = [timer EXCEPT ![c] = FALSE]
               ELSE UNCHANGED <<call, obs, holding, badYield, timer>>
            /\ UNCHANGED <<phase, takes, nextCell, nextCall, turn>>

\* One of cell c's nested calls returns. It goes to the cell when no operation is in flight,
\* and waits otherwise (C2, C9). A returned call yields to a held observer. Planted
\* resolve_while_busy sends it at once.
Settle(c) ==
    /\ phase[c] = "running" /\ nested[c] > 0 /\ ~CanPump
    /\ UNCHANGED <<badRefuse, lastStart>>
    /\ nested' = [nested EXCEPT ![c] = nested[c] - 1]
    /\ IF busy[c] = 0 \/ Bug = "resolve_while_busy"
       THEN /\ busy' = [busy EXCEPT ![c] = busy[c] + 1] /\ UNCHANGED settled
       ELSE /\ settled' = [settled EXCEPT ![c] = settled[c] + 1] /\ UNCHANGED busy
    /\ IF holding[c]
       THEN /\ YieldTo(c) /\ timer' = [timer EXCEPT ![c] = FALSE]
       ELSE UNCHANGED <<call, obs, holding, badYield, timer>>
    /\ UNCHANGED <<phase, issued, takes, nextCell, nextCall, turn>>

\* Cell c's observer timer fires: the observer takes the running status, or, with nothing to
\* report and quiet time left, holds once more (`quiet_until`).
Fire(c) ==
    /\ timer[c] /\ phase[c] = "running" /\ ~CanPump
    /\ UNCHANGED <<badRefuse, lastStart>>
    /\ \/ /\ ~holding[c]
          /\ holding' = [holding EXCEPT ![c] = TRUE]
          /\ UNCHANGED <<call, obs, badYield, timer>>
       \/ /\ YieldTo(c) /\ timer' = [timer EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<phase, busy, nested, settled, issued, takes, nextCell, nextCall, turn>>

\* The turn ends: every cell closes and every open call is cut (C7). Planted end_keeps_cells
\* forgets the observers and leaves the cells running.
EndTurn ==
    /\ turn = "on" /\ ~CanPump
    /\ turn' = "off"
    /\ call' = [k \in Calls |-> IF call[k] \in {"open", "queued"} THEN "cut" ELSE call[k]]
    /\ UNCHANGED <<badRefuse, lastStart>>
    /\ obs' = [c \in Cells |-> 0] /\ timer' = [c \in Cells |-> FALSE]
    /\ holding' = [c \in Cells |-> FALSE]
    /\ IF Bug = "end_keeps_cells"
       THEN UNCHANGED <<phase, busy, nested, settled>>
       ELSE /\ phase' = [c \in Cells |-> IF phase[c] = "none" THEN "none" ELSE "closed"]
            /\ busy' = [c \in Cells |-> 0] /\ nested' = [c \in Cells |-> 0]
            /\ settled' = [c \in Cells |-> 0]
    /\ UNCHANGED <<issued, takes, badYield, nextCell, nextCall>>

\* Nothing left to do. Without this TLC reports the end of every behavior as a deadlock.
Idle == turn = "off" /\ UNCHANGED vars

Next == \/ Exec \/ Pump \/ Thaw \/ EndTurn \/ Idle
        \/ \E c \in Cells : \/ Settle(c) \/ Fire(c)
                            \/ \E t \in BOOLEAN : Wait(c, t)
                            \/ \E e \in BOOLEAN, k \in 0..MaxNested, p \in BOOLEAN : Report(c, e, k, p)

\* The host answers cell operations, nested calls return, and timers fire.
Fairness == /\ \A c \in Cells : WF_vars(\E e \in BOOLEAN, k \in 0..MaxNested, p \in BOOLEAN : Report(c, e, k, p))
            /\ \A c \in Cells : WF_vars(Settle(c))
            /\ \A c \in Cells : WF_vars(Fire(c))
            /\ WF_vars(Pump)

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK == /\ phase \in [Cells -> Phases] /\ obs \in [Cells -> 0..M]
          /\ busy \in [Cells -> 0..2] /\ timer \in [Cells -> BOOLEAN]
          /\ holding \in [Cells -> BOOLEAN] /\ nested \in [Cells -> 0..MaxNested]
          /\ settled \in [Cells -> 0..MaxNested] /\ issued \in [Cells -> 0..MaxNested]
          /\ call \in [Calls -> {"none", "open", "queued", "done", "cut"}]
          /\ takes \in [Cells -> 0..2] /\ badRefuse \in BOOLEAN /\ lastStart \in 0..M
          /\ badYield \in BOOLEAN /\ nextCell \in 1..(K + 1) /\ nextCall \in 1..(M + 1)
          /\ turn \in {"on", "off"}

\* C1. Each open call observes exactly one cell, and no other call observes one.
OneObserver == \A k \in Calls :
    Cardinality({c \in Cells : obs[c] = k}) = IF call[k] = "open" THEN 1 ELSE 0

\* C2. At most one cell operation per cell is in flight.
OneOperation == \A c \in Cells : busy[c] <= 1

\* C3. A cell's end goes to at most one call.
EndTakenOnce == \A c \in Cells : takes[c] <= 1

\* C4. The running status goes only to the observer of a running cell.
YieldsRunning == ~badYield

\* C5. An ended cell's result is never dropped while the turn goes on: a closed cell's end went
\* to a call, or the turn ended.
EndKept == \A c \in Cells : phase[c] = "closed" => takes[c] >= 1 \/ turn = "off"

\* C6. A cell that does not run has no operation, nested call, timer, or observer.
EndedQuiet == \A c \in Cells :
    phase[c] # "running" => /\ busy[c] = 0 /\ nested[c] = 0 /\ settled[c] = 0
                            /\ ~timer[c] /\ obs[c] = 0

\* C7. When the turn ends, no cell lives.
TurnEndCloses == turn = "off" => Live = {}

\* C8. A turn holds at most Cap live cells.
CellsBounded == Cardinality(Live) <= Cap

\* C9. A settled call waits only behind an operation in flight.
ResolvePumped == \A c \in Cells : settled[c] > 0 => busy[c] > 0

\* C10. Every exec or wait call gets its result, or the turn ends.
EveryCallAnswered == \A k \in Calls :
    (call[k] \in {"open", "queued"}) ~> (call[k] \in {"done", "cut"})

\* C11. An exec is refused only when no slot is free and no observed cell runs, and waiting
\* calls start in call order: every waiting call came after the latest call that started a cell.
QueueFair == /\ ~badRefuse
             /\ \A k \in Queued : k > lastStart

\* Witnesses: each must be violated, which shows the design config reaches the path.
\* An ended cell waits, unobserved, for a wait to take its end.
WitnessEndedWaits == ~\E c \in Cells : phase[c] = "ended"
\* A wait observer holds past its yield.
WitnessHold == ~\E c \in Cells : holding[c]
\* An exec waits for a slot.
WitnessQueued == Queued = {}
=============================================================================
