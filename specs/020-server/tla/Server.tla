------------------------------- MODULE Server -------------------------------
(***************************************************************************)
(* One session, the store server's fallback brain, and the holders the     *)
(* server competes with. The server hears a row only when it lands through *)
(* it. `known` is all that it remembers of a session without a brain: when *)
(* to look again. Every law says that this one entry is enough.            *)
(*                                                                         *)
(* A holder is a device whose rows land through this server (heard), or a  *)
(* process that appends to the store elsewhere (unheard). Time is one bit: *)
(* a lease runs until Lapse, which needs a holder that stopped renewing.   *)
(* The inbox orders the rows (chapter 008), so a message lands, a lease is *)
(* taken and an inbox is released each in one step.                        *)
(*                                                                         *)
(* Faults are finite: a store call that fails, a server or a holder that   *)
(* dies. The laws promise progress once they end. A sick turn is the       *)
(* exception. It kills every process that runs it, however often another   *)
(* starts, so only a count in the store ends it. Bug selects one planted   *)
(* defect, and check.tsv names the law that must catch it.                 *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Messages, \* prompts that land
    Holders,  \* how often another process takes the lease
    Faults,   \* store calls that fail
    Restarts, \* times the server dies and another starts
    Recalls,  \* the server recalls the session's namespace as it starts
    Sick,     \* how many turns kill each process that runs them
    Limit,    \* holders that may stop in the middle of one turn
    Bug

Bugs == {"none", "forget_cut", "forget_failed", "forget_held", "drop_again", "second_task",
         "recall_once", "early_release", "keep_entry", "ignore_lapse",
         "no_limit", "forget_count", "count_from_input", "late_end", "carry_count", "clear_own",
         "count_close", "close_forgets", "release_unopened"}
ASSUME /\ Messages \in Nat /\ Holders \in Nat /\ Faults \in Nat /\ Restarts \in Nat
       /\ Sick \in Nat /\ Limit \in Nat \ {0} /\ Recalls \in BOOLEAN /\ Bug \in Bugs

VARIABLES
    left,     \* messages in the inbox that nobody claimed
    turn,     \* a turn is open
    lease,    \* [by, runs]: who took it last ("none" once released), and whether its term runs
    cut,      \* the last term ran out, which no row of its holder ended
    stops,    \* the count in the lease row: holders whose term ran out since a release
    sick,     \* the open turn kills each process that runs it
    alive,    \* the holder that took the lease last still acts
    known,    \* what the server remembers: "none", "live", "ended", or "retry"
    tasks,    \* the server's brain tasks of this session
    phase,    \* of the brain: "off", "opening", "serving", or "leaving"
    again,    \* a brain was asked for while one ran
    up,       \* the server runs
    recalled, \* the server read what an earlier one left
    landed, holders, faults, restarts,
    sicks,    \* sick turns so far
    runs,     \* ghost: holders that ran this turn, without those that closed in its middle
    cuts,     \* ghost: holders whose term ran out in the middle of this turn
    wronged   \* ghost: the limit ended a turn before its time
count == <<cut, stops, sick, sicks, runs, cuts, wronged>>
vars == <<left, turn, lease, alive, known, tasks, phase, again, up, recalled,
          landed, holders, faults, restarts, count>>

Init == /\ left = 0 /\ turn = FALSE /\ lease = [by |-> "none", runs |-> FALSE] /\ alive = FALSE
        /\ known = "none" /\ tasks = 0 /\ phase = "off" /\ again = FALSE
        /\ up = TRUE /\ recalled = TRUE
        /\ landed = 0 /\ holders = 0 /\ faults = 0 /\ restarts = 0
        /\ cut = FALSE /\ stops = 0 /\ sick = FALSE /\ sicks = 0
        /\ runs = 0 /\ cuts = 0 /\ wronged = FALSE

Others == {"device", "elsewhere"}

\* The server starts a brain, or notes that the running one must look again. Planted second_task
\* starts another beside it.
Wake ==
    IF tasks = 0 THEN /\ tasks' = 1 /\ phase' = "opening" /\ UNCHANGED again
    ELSE IF Bug = "second_task" THEN tasks' = tasks + 1 /\ UNCHANGED <<phase, again>>
    ELSE /\ again' = (Bug # "drop_again") /\ UNCHANGED <<tasks, phase>>
Idle == UNCHANGED <<tasks, phase, again>>

-----------------------------------------------------------------------------
\* The count of holders that stopped in the middle of a turn.

Least(a, b) == IF a < b THEN a ELSE b

\* The holder must end the turn instead of running it. Planted no_limit never does.
Spent == turn /\ stops >= Limit /\ Bug # "no_limit"

\* The count that a holder's first row carries: one more if the last term ran out, the same if its
\* holder closed, and zero after a release. The row cannot tell whether a turn is open. Planted
\* count_close counts a close too, and close_forgets starts again after one.
Carried ==
    IF lease.by = "none" THEN 0
    ELSE IF cut \/ Bug = "count_close" THEN Least(stops + 1, Limit)
    ELSE IF Bug = "close_forgets" THEN 0 ELSE stops

\* A holder takes the lease. Planted late_end runs the turn once more before it looks.
Count ==
    LET next == Carried
        ends == next >= Limit /\ ~(Bug = "late_end" /\ stops < Limit) /\ Bug # "no_limit"
    IN /\ stops' = next /\ cut' = FALSE
       /\ runs' = IF ~turn THEN 0 ELSE IF ends THEN runs ELSE Least(runs + 1, Limit + 1)
       /\ UNCHANGED <<sick, sicks, cuts, wronged>>

\* The holder writes its lease row without a count once no turn is open. The turn may have ended
\* under an earlier holder, which stopped before it wrote the row. Planted clear_own clears only
\* the count of a turn that this holder ended.
Clear ==
    /\ ~turn /\ stops > 0 /\ stops' = 0 /\ UNCHANGED <<left, turn>>
    /\ UNCHANGED <<cut, sick, sicks, runs, cuts, wronged>>
Cleared == stops = 0 \/ Bug = "carry_count" \/ (Bug = "clear_own" /\ runs = 0)

\* The holder claims a message once its lease row has no count. Any turn may be sick. Planted
\* carry_count claims before it clears the row.
Claim ==
    /\ ~turn /\ Cleared /\ left > 0 /\ left' = left - 1 /\ turn' = TRUE
    /\ \/ sicks < Sick /\ sick' = TRUE /\ sicks' = sicks + 1
       \/ sick' = FALSE /\ UNCHANGED sicks
    /\ runs' = 1 /\ cuts' = 0 /\ UNCHANGED <<cut, stops, wronged>>

\* The turn ends by itself, or with an error once its holders are spent.
Finish ==
    /\ turn /\ (Spent \/ ~sick) /\ turn' = FALSE /\ sick' = FALSE /\ UNCHANGED left
    /\ wronged' = (wronged \/ (Spent /\ cuts < Limit))
    /\ UNCHANGED <<cut, stops, sicks, runs, cuts>>

\* A release ends the count.
Ended == cut' = FALSE /\ runs' = 0 /\ cuts' = 0 /\ UNCHANGED <<stops, sick, sicks, wronged>>

\* A holder closes and its row ends the term. It did not stop in the turn, and the count stays.
Closed ==
    /\ cut' = FALSE /\ runs' = IF turn /\ ~Spent /\ runs > 0 THEN runs - 1 ELSE runs
    /\ UNCHANGED <<stops, sick, sicks, cuts, wronged>>

-----------------------------------------------------------------------------
\* The world around the server.

\* A message lands through the server, which wakes a brain unless it knows of a running term. A
\* message is one more reason to look, so the entry of an ended term goes.
Land ==
    /\ up /\ landed < Messages /\ landed' = landed + 1 /\ left' = left + 1
    /\ IF known = "live" THEN UNCHANGED known /\ Idle ELSE known' = "none" /\ Wake
    \* Planted count_from_input starts the count again, though the same turn runs next.
    /\ stops' = IF Bug = "count_from_input" THEN 0 ELSE stops
    /\ UNCHANGED <<turn, lease, alive, up, recalled, holders, faults, restarts,
                   cut, sick, sicks, runs, cuts, wronged>>

Take(h) ==
    /\ holders < Holders /\ holders' = holders + 1 /\ ~lease.runs /\ (h = "device" => up)
    /\ lease' = [by |-> h, runs |-> TRUE] /\ alive' = TRUE
    /\ known' = IF h = "device" THEN "live" ELSE known
    /\ Count /\ Idle /\ UNCHANGED <<left, turn, up, recalled, landed, faults, restarts>>

\* The holder claims a message or ends its turn. A holder without the server's network still
\* reaches the store, or its term lapses.
Work ==
    /\ alive /\ lease.runs /\ lease.by \in Others /\ (Finish \/ Clear \/ Claim)
    /\ Idle /\ UNCHANGED <<lease, alive, known, up, recalled, landed, holders, faults, restarts>>

\* A holder with nothing left releases. The row is the promise that no turn is open.
Release ==
    /\ alive /\ lease.by \in Others /\ lease.runs /\ left = 0 /\ ~turn
    /\ lease' = [by |-> "none", runs |-> FALSE] /\ alive' = FALSE
    /\ known' = IF lease.by = "device" /\ up THEN "none" ELSE known
    /\ Ended /\ Idle /\ UNCHANGED <<left, turn, up, recalled, landed, holders, faults, restarts>>

\* A holder closes in the middle of a turn, or with messages left. Its row ends the term now, and
\* is no release. Planted forget_cut takes it for one.
Close ==
    /\ alive /\ lease.by \in Others /\ lease.runs
    /\ lease' = [lease EXCEPT !.runs = FALSE] /\ alive' = FALSE
    /\ known' = IF lease.by = "device" /\ up
                THEN IF Bug = "forget_cut" THEN "none" ELSE "ended" ELSE known
    /\ Closed /\ Idle /\ UNCHANGED <<left, turn, up, recalled, landed, holders, faults, restarts>>

\* A holder dies, or loses its network for good. Nothing tells the server.
Die ==
    /\ alive /\ lease.by \in Others /\ alive' = FALSE
    /\ Idle /\ UNCHANGED <<left, turn, lease, known, up, recalled, landed, holders, faults,
                           restarts, count>>

\* A sick turn kills the holder that runs it.
Sicken == turn /\ sick /\ ~Spent /\ lease.runs /\ Die

\* The term of a holder that stopped renewing ends on every clock, also the server's.
Lapse ==
    /\ lease.runs /\ ~alive /\ lease' = [lease EXCEPT !.runs = FALSE]
    /\ known' = IF known = "live" /\ Bug # "ignore_lapse" THEN "ended" ELSE known
    /\ cut' = TRUE /\ cuts' = IF turn THEN Least(cuts + 1, Limit) ELSE cuts
    /\ UNCHANGED <<stops, sick, sicks, runs, wronged>>
    /\ Idle /\ UNCHANGED <<left, turn, alive, up, recalled, landed, holders, faults, restarts>>

\* The deadline that the server remembers passes, though the holder released where the server did
\* not hear it.
Pass ==
    /\ known = "live" /\ ~lease.runs /\ Bug # "ignore_lapse" /\ known' = "ended"
    /\ Idle /\ UNCHANGED <<left, turn, lease, alive, up, recalled, landed, holders, faults,
                           restarts, count>>

-----------------------------------------------------------------------------
\* The server.

\* `watch` finds an entry whose time came: 250 ms after the term, or 2 s after a failure.
Watch ==
    /\ up /\ known \in {"ended", "retry"} /\ known' = "none" /\ Wake
    /\ UNCHANGED <<left, turn, lease, alive, up, recalled, landed, holders, faults, restarts,
                   count>>

\* The server that starts reads the last lease of each session in the index. A store that fails
\* leaves the namespace for later. Planted recall_once does not.
Recall ==
    /\ up /\ ~recalled
    /\ \/ /\ faults < Faults /\ faults' = faults + 1
          /\ recalled' = (Bug = "recall_once") /\ UNCHANGED known /\ Idle
       \/ /\ recalled' = TRUE /\ UNCHANGED faults
          /\ IF lease.by = "none" /\ left = 0 THEN UNCHANGED known /\ Idle
             ELSE /\ known' = IF known # "none" THEN known
                              ELSE IF lease.runs THEN "live" ELSE "ended"
                  /\ Wake
    /\ UNCHANGED <<left, turn, lease, alive, up, landed, holders, restarts, count>>

\* The task ends, or runs once more if a brain was asked for.
Settle == IF again THEN phase' = "opening" /\ again' = FALSE /\ UNCHANGED tasks
          ELSE phase' = "off" /\ tasks' = tasks - 1 /\ UNCHANGED again

\* What a brain that failed leaves. It may have failed before it had a lease, so the server looks
\* again without one. Planted forget_failed trusts the lease to end.
Later(k) == IF k # "none" \/ Bug = "forget_failed" THEN k ELSE "retry"

\* The brain opens the session. Another holder's term sends it away, and the server keeps that
\* term's end, which it may never have heard. Planted forget_held keeps nothing. A brain that has
\* the lease can still fail to open the session, and its last row says that a turn may be open.
\* Planted release_unopened releases instead.
Open ==
    /\ up /\ phase = "opening"
    /\ \/ /\ faults < Faults /\ faults' = faults + 1 /\ known' = Later(known)
          /\ Settle /\ UNCHANGED <<lease, alive, count>>
       \/ /\ ~lease.runs /\ faults < Faults /\ faults' = faults + 1 /\ known' = "ended"
          /\ lease' = [by |-> IF Bug = "release_unopened" THEN "none" ELSE "server", runs |-> FALSE]
          /\ alive' = FALSE /\ stops' = Carried /\ cut' = FALSE /\ Settle
          /\ UNCHANGED <<sick, sicks, runs, cuts, wronged>>
       \/ /\ lease.runs /\ UNCHANGED <<faults, lease, alive, count>>
          /\ known' = IF known = "none" /\ Bug # "forget_held" THEN "live" ELSE known
          /\ Settle
       \/ /\ ~lease.runs /\ lease' = [by |-> "server", runs |-> TRUE] /\ alive' = TRUE
          /\ known' = "live" /\ phase' = "serving" /\ Count /\ UNCHANGED <<faults, tasks, again>>
    /\ UNCHANGED <<left, turn, up, recalled, landed, holders, restarts>>

Serve ==
    /\ up /\ phase = "serving" /\ (Finish \/ Clear \/ Claim)
    /\ Idle /\ UNCHANGED <<lease, alive, known, up, recalled, landed, holders, faults, restarts>>

\* The brain has nothing left and releases. A message that lands before its task ends finds the
\* task running and asks for one more look. Planted early_release leaves an open turn, and
\* keep_entry forgets to drop the entry.
Retire ==
    /\ up /\ phase = "serving" /\ left = 0 /\ (~turn \/ Bug = "early_release")
    /\ lease' = [by |-> "none", runs |-> FALSE] /\ alive' = FALSE /\ phase' = "leaving"
    /\ known' = IF Bug = "keep_entry" THEN "ended" ELSE "none"
    /\ Ended
    /\ UNCHANGED <<left, turn, tasks, again, up, recalled, landed, holders, faults, restarts>>

Leave ==
    /\ up /\ phase = "leaving" /\ Settle
    /\ UNCHANGED <<left, turn, lease, alive, known, up, recalled, landed, holders, faults,
                   restarts, count>>

\* A brain fails in the middle: its last row ends the term, or that row fails too and the term
\* lapses.
Fail ==
    /\ up /\ phase = "serving" /\ faults < Faults /\ faults' = faults + 1 /\ alive' = FALSE
    /\ \E written \in BOOLEAN :
        /\ lease' = [lease EXCEPT !.runs = ~written]
        /\ known' = IF written THEN "ended" ELSE known
        /\ IF written THEN Closed ELSE UNCHANGED count
    /\ Settle /\ UNCHANGED <<left, turn, up, recalled, landed, holders, restarts>>

\* The server dies with all that it remembers, and another starts. Planted forget_count kept the
\* count there.
Down ==
    /\ up /\ up' = FALSE
    /\ known' = "none" /\ tasks' = 0 /\ phase' = "off" /\ again' = FALSE
    /\ alive' = (alive /\ lease.by # "server")
    /\ stops' = IF Bug = "forget_count" THEN 0 ELSE stops
    /\ UNCHANGED <<left, turn, lease, recalled, landed, holders, faults,
                   cut, sick, sicks, runs, cuts, wronged>>
Crash == restarts < Restarts /\ restarts' = restarts + 1 /\ Down
\* A sick turn kills the server that runs it, with no bound but the limit.
Kill == phase = "serving" /\ turn /\ sick /\ ~Spent /\ Down /\ UNCHANGED restarts
Start ==
    /\ ~up /\ up' = TRUE /\ recalled' = ~Recalls
    \* A device that renews through the new server is heard again.
    /\ known' = IF alive /\ lease.by = "device" /\ lease.runs THEN "live" ELSE "none"
    /\ Idle /\ UNCHANGED <<left, turn, lease, alive, landed, holders, faults, restarts, count>>

Next == \/ Land \/ (\E h \in Others : Take(h)) \/ Work \/ Release \/ Close \/ Die \/ Lapse
        \/ Pass \/ Watch \/ Recall \/ Open \/ Serve \/ Retire \/ Leave \/ Fail \/ Crash
        \/ Sicken \/ Kill \/ Start

\* No fault, no arrival, and no holder's end is owed. A holder that acts works.
Fairness == /\ WF_vars(Work) /\ WF_vars(Lapse) /\ WF_vars(Pass)
            /\ WF_vars(Watch) /\ WF_vars(Recall) /\ WF_vars(Open) /\ WF_vars(Serve)
            /\ WF_vars(Retire) /\ WF_vars(Leave) /\ WF_vars(Start)
            /\ WF_vars(Sicken) /\ WF_vars(Kill)
Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
TypeOK == /\ left \in 0..Messages /\ turn \in BOOLEAN /\ alive \in BOOLEAN /\ again \in BOOLEAN
          /\ lease \in [by : {"none", "server"} \cup Others, runs : BOOLEAN]
          /\ known \in {"none", "live", "ended", "retry"}
          /\ tasks \in Nat /\ phase \in {"off", "opening", "serving", "leaving"}
          /\ (tasks = 0) = (phase = "off") /\ (~up => tasks = 0 /\ known = "none")
          /\ (phase = "serving" => lease = [by |-> "server", runs |-> TRUE] /\ alive)
          /\ cut \in BOOLEAN /\ stops \in 0..Limit /\ sick \in BOOLEAN /\ sicks \in 0..Sick
          /\ (sick => turn) /\ runs \in 0..Limit + 1 /\ cuts \in 0..Limit /\ wronged \in BOOLEAN

\* B1.
OneBrain == tasks <= 1
\* B2. A released session hides nothing: no turn is open.
ReleaseIsDone == lease.by = "none" => ~turn
\* B3.
EveryPromptRuns == <>[](left = 0)
\* B4.
EveryTurnEnds == <>[](~turn)
\* B5. The server keeps an entry only for a term that another process may still run.
RestCostsNothing == <>[](tasks = 0 /\ (known = "none" \/ (lease.runs /\ alive)))

\* B11. At most Limit holders stop in a turn that runs, and no other turn ends for it.
RunsAreBounded == runs <= Limit
OnlyStopsEnd == ~wronged

\* Witnesses: each must be violated, which shows the config reaches the path.
\* A prompt lands while the brain that released is on its way out.
WitnessAgain == ~(phase = "leaving" /\ again)
\* A brain finds the lease held by a process that the server never heard.
WitnessUnheard == ~(known = "live" /\ lease.by = "elsewhere")
\* The limit is reached while another message waits, and one stop short of it a run succeeds.
WitnessSpent == ~(Spent /\ sick /\ left > 0)
WitnessSaved == ~(turn /\ ~sick /\ phase = "serving" /\ stops = Limit - 1)
=============================================================================
