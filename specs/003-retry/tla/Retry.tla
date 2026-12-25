-------------------------------- MODULE Retry --------------------------------
(***************************************************************************)
(* The attempts of one model call (the `retry` core, written before its   *)
(* code) and the world around it. The engine sends a call, and on a       *)
(* failure decides from the failure, the attempt, and the time already    *)
(* waited whether to wait and send again or give up. The module decides   *)
(* and the engine acts: a wait is a host timer, so the core reads no      *)
(* clock. Each reaction is folded into the world action that triggers it. *)
(*                                                                         *)
(* The world: an attempt in flight completes or fails with one failure    *)
(* kind and, for an HTTP failure, a Retry-After in milliseconds (0 when   *)
(* absent). A wait ends when its timer fires. The user may cancel at any  *)
(* time. The provider may never answer, or send bytes without content     *)
(* (Ping), so the world's answers are not fair: only the host's timers    *)
(* are. The attempt deadline (Deadline) fails an attempt as a timeout     *)
(* however often the stream sent bytes. Bug selects one planted defect,   *)
(* and check.tsv names the law that must catch it.                        *)
(*                                                                         *)
(* Failure kinds, as classify in src/core/retry.zig names them:           *)
(*   rejected          not transient: 400, 401, 403, 404, x-should-retry  *)
(*                     false, an unreadable body. Fails at once.          *)
(*   server            transient: 408, 409, 500, 501, 505..599, a         *)
(*                     retryable transport error, an api_error or         *)
(*                     timeout_error stream event, a stream cut short.    *)
(*   unavailable       502, 503, 504 before the stream opened: patient.   *)
(*   throttled         429, 529 before the stream opened: patient and     *)
(*                     throttled.                                         *)
(*   stream_throttled  rate_limit_error or overloaded_error after the     *)
(*                     stream opened: throttled, not patient.             *)
(*   stall             a timeout: the response head or a read of the      *)
(*                     stream missed its deadline, or the attempt missed  *)
(*                     its total deadline.                                *)
(* With ToolsOff (tools disabled) nothing is patient or                   *)
(* throttled and a call has 3 attempts instead of 11.                     *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS ToolsOff, Index, Seed, Kinds, RetryAfters, Bug

Bugs == {"none", "off_by_one_attempts", "retry_rejected", "ignore_retry_after",
         "unbounded_wait", "attempt_after_cancel", "silent_retry", "stall_forgotten",
         "retry_after_success", "lost_timer", "deadline_resets"}

\* The engine's constants, as src/core/retry.zig holds them.
BaseMs            == 500
CapMs             == 32000
JitterPercent     == 25
ThrottledAttempts == 10
ThrottledWaitMs   == 180000
PatienceMs        == 600000
LongestWaitMs     == 60000
MaxAttempts       == IF ToolsOff THEN 3 ELSE 11

\* Kinds is the world's choice of failure kinds for one config, so each config stays small.
HttpKinds   == {"rejected", "server", "unavailable", "throttled"}
StreamKinds == {"stream_throttled", "stall"}
Failures    == {[kind |-> k, ra |-> r] : k \in Kinds \cap HttpKinds, r \in RetryAfters}
               \cup {[kind |-> k, ra |-> 0] : k \in Kinds \cap StreamKinds}

ASSUME /\ ToolsOff \in BOOLEAN /\ Index \in 0..3 /\ Seed \in 0..25 /\ Kinds \subseteq HttpKinds \cup StreamKinds
       /\ RetryAfters \subseteq Nat
       /\ 0 \in RetryAfters /\ Bug \in Bugs

Phases   == {"sending", "waiting", "completed", "failed", "cancelled"}
Active   == {"sending", "waiting"}
Terminal == Phases \ Active

Min(a, b)   == IF a < b THEN a ELSE b
Max(a, b)   == IF a > b THEN a ELSE b
Monus(a, b) == IF a > b THEN a - b ELSE 0
Pow2[n \in 0..16] == IF n = 0 THEN 1 ELSE 2 * Pow2[n - 1]

Transient(k) == k # "rejected"
Throttled(k) == k \in {"throttled", "stream_throttled"} /\ ~ToolsOff
Patient(k)   == k \in {"unavailable", "throttled"} /\ ~ToolsOff
Stall(k)     == k = "stall"
Attempts(k)  == IF Throttled(k) THEN ThrottledAttempts ELSE MaxAttempts

\* The jitter is a function of the session's seed, the call index, and the attempt, so the core
\* reads no entropy itself.
Jitter(n)  == 100 + ((Seed + Index * 31 + n * 17) % (JitterPercent + 1))
Backoff(n) == (Min(BaseMs * Pow2[n - 1], CapMs) * Jitter(n)) \div 100
\* A Retry-After with the jitter above it. A plain wait's jitter stops at the 60 s ceiling, or at
\* the server's own value past it.
Hinted(k, ra, n) == LET spread == (ra * Jitter(n)) \div 100
                    IN IF Patient(k) THEN spread ELSE Min(spread, Max(ra, LongestWaitMs))
\* A patient wait takes at least an even share of the patience left, halved for each attempt
\* still to come, with the backoff's jitter above it.
Share(w, k, n) == ((Monus(PatienceMs, w) \div Pow2[Monus(Attempts(k), n)]) * Jitter(n)) \div 100

\* The wait the law requires after failure (k, ra) at attempt n with w already waited.
ExpectedDelay(k, ra, n, w) ==
    LET base == IF ra = 0 THEN Backoff(n) ELSE Max(Hinted(k, ra, n), Backoff(n))
    IN IF Patient(k) THEN Max(base, Share(w, k, n)) ELSE base

\* The wait the module computes. Planted ignore_retry_after drops the server's hint.
Delay(k, ra, n, w) ==
    IF Bug = "ignore_retry_after"
    THEN IF Patient(k) THEN Max(Backoff(n), Share(w, k, n)) ELSE Backoff(n)
    ELSE ExpectedDelay(k, ra, n, w)

VARIABLES
    phase,      \* the call's phase
    attempt,    \* the attempt in flight or just failed, from 1
    waited,     \* milliseconds of retry waits so far
    stalled,    \* an earlier attempt of this call timed out
    stalls,     \* timeouts so far (history variable)
    last,       \* the latest failure: its kind, its Retry-After, and the wait chosen
    announced,  \* the host saw a retrying event for the current wait
    cancelled,  \* the user cancelled (world fact, for the law)
    sentAfterCancel, \* an attempt started after cancel (history variable)
    pinged      \* the attempt in flight received bytes without content

vars == <<phase, attempt, waited, stalled, stalls, last, announced, cancelled, sentAfterCancel,
          pinged>>

NoFailure == [kind |-> "none", ra |-> 0, delay |-> 0]

Init == /\ phase = "sending" /\ attempt = 1 /\ waited = 0 /\ stalled = FALSE /\ stalls = 0
        /\ last = NoFailure /\ announced = FALSE /\ cancelled = FALSE
        /\ sentAfterCancel = FALSE /\ pinged = FALSE

\* Planted off_by_one_attempts allows one attempt more, and planted
\* unbounded_wait drops the 60 s ceiling and the throttled budget.
Off == IF Bug = "off_by_one_attempts" THEN 1 ELSE 0
Exhausted(k, n, w, d) ==
    IF Patient(k)
    THEN n >= Attempts(k) + Off \/ w + d > PatienceMs
    ELSE \/ n >= Attempts(k) + Off
         \/ (Bug # "unbounded_wait" /\ d > LongestWaitMs)
         \/ (Bug # "unbounded_wait" /\ Throttled(k) /\ w + d > ThrottledWaitMs)
         \/ (Stall(k) /\ stalled)

Succeed == /\ phase = "sending" /\ phase' = "completed"
           /\ UNCHANGED <<attempt, waited, stalled, stalls, last, announced, cancelled, sentAfterCancel>>
           /\ UNCHANGED pinged

\* An attempt fails. The module gives up, or announces the retry and starts the timer.
Fail(f) ==
    LET k   == f.kind
        d   == Delay(k, f.ra, attempt, waited)
        out == Exhausted(k, attempt, waited, d) \/ (~Transient(k) /\ Bug # "retry_rejected")
    IN /\ phase = "sending"
       /\ stalled' = IF Bug = "stall_forgotten" THEN Stall(k) ELSE stalled \/ Stall(k)
       /\ stalls' = Min(stalls + (IF Stall(k) THEN 1 ELSE 0), 2)
       /\ last' = [kind |-> k, ra |-> f.ra, delay |-> d]
       /\ IF out
          THEN phase' = "failed" /\ UNCHANGED <<waited, announced>>
          ELSE /\ phase' = "waiting" /\ waited' = waited + d
               /\ announced' = (Bug # "silent_retry")
       /\ UNCHANGED <<attempt, cancelled, sentAfterCancel, pinged>>

\* The stream sends bytes without content, such as a ping.
Ping == /\ phase = "sending" /\ ~pinged /\ pinged' = TRUE
        /\ UNCHANGED <<phase, attempt, waited, stalled, stalls, last, announced, cancelled,
                       sentAfterCancel>>

\* The host's attempt deadline passes: the attempt fails as a timeout. Planted deadline_resets
\* restarts the deadline on every read, as a stall timer does, so a stream that pings never ends.
Deadline == /\ phase = "sending" /\ (Bug # "deadline_resets" \/ ~pinged)
            /\ Fail([kind |-> "stall", ra |-> 0])

\* The timer fires and the next attempt starts. Planted lost_timer never fires, and planted
\* attempt_after_cancel sends even though the user cancelled during the wait.
Wake == /\ phase = "waiting" /\ Bug # "lost_timer"
        /\ (~cancelled \/ Bug = "attempt_after_cancel")
        /\ phase' = "sending" /\ attempt' = attempt + 1 /\ announced' = FALSE
        /\ sentAfterCancel' = (sentAfterCancel \/ cancelled) /\ pinged' = FALSE
        /\ UNCHANGED <<waited, stalled, stalls, last, cancelled>>

\* Cancel ends an attempt in flight or a wait.
Cancel == /\ ~cancelled
          /\ cancelled' = TRUE
          /\ IF phase \in Active /\ ~(Bug = "attempt_after_cancel" /\ phase = "waiting")
             THEN phase' = "cancelled"
             ELSE UNCHANGED phase
          /\ UNCHANGED <<attempt, waited, stalled, stalls, last, announced, sentAfterCancel>>
          /\ UNCHANGED pinged

\* Planted: a completed call sends again.
Reopen == /\ Bug = "retry_after_success" /\ phase = "completed" /\ ~cancelled
          /\ attempt < MaxAttempts
          /\ phase' = "sending" /\ attempt' = attempt + 1
          /\ UNCHANGED <<waited, stalled, stalls, last, announced, cancelled, sentAfterCancel>>
          /\ UNCHANGED pinged

\* A finished call stays finished. Without this TLC reports every end as a deadlock.
Done == phase \in Terminal /\ UNCHANGED vars

Next == \/ Succeed
        \/ \E f \in Failures : Fail(f)
        \/ Ping
        \/ Deadline
        \/ Wake
        \/ Cancel
        \/ Reopen
        \/ Done

\* Only the host's timers are fair: each wait's timer fires, and each attempt's deadline passes.
\* The provider may never answer.
Fairness == /\ WF_vars(Deadline)
            /\ WF_vars(Wake)

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK == /\ phase \in Phases /\ attempt \in 1..(MaxAttempts + 1) /\ waited \in Nat
          /\ stalled \in BOOLEAN /\ stalls \in 0..2
          /\ last \in [kind : HttpKinds \cup StreamKinds \cup {"none"}, ra : Nat, delay : Nat]
          /\ announced \in BOOLEAN /\ cancelled \in BOOLEAN /\ sentAfterCancel \in BOOLEAN
          /\ pinged \in BOOLEAN

\* R1. A call makes at most 11 attempts, 3 with tools off.
AttemptsBounded == attempt <= MaxAttempts

\* R2. Only a transient failure waits for another attempt.
OnlyTransientRetries == phase = "waiting" => Transient(last.kind)

\* R3. Each wait is the schedule's: the larger of Retry-After and the jittered backoff, and
\* for a patient failure at least its jittered share of the patience left. The wait was added to
\* waited when it started, so waited - last.delay is what had been waited before it.
DelayFollowsSchedule ==
    phase = "waiting" =>
        last.delay = ExpectedDelay(last.kind, last.ra, attempt, waited - last.delay)

\* R4. A plain wait is at most 60 s, throttled waits total at most 180 s, and patient waits
\* total at most 600 s.
WaitBudget ==
    phase = "waiting" =>
        IF Patient(last.kind)
        THEN waited <= PatienceMs
        ELSE /\ last.delay <= LongestWaitMs
             /\ (Throttled(last.kind) => waited <= ThrottledWaitMs)

\* R5. No attempt starts after cancel.
NoAttemptAfterCancel == ~sentAfterCancel

\* R6. The host hears of every retry before its wait starts.
RetryAnnounced == phase = "waiting" => announced

\* R7. A second timeout in one call ends it.
SecondStallEnds == stalls >= 2 => phase \in Terminal

\* R8. An ended call stays ended.
EndsAreFinal == [][(phase \in Terminal) => (phase' = phase)]_vars

\* R9, R10. Every call ends, though the provider may never answer and its stream may ping.
CallEnds == <>(phase \in Terminal)

\* Witnesses: each must be violated, which shows the design configs reach the path.
\* The last attempt is reached.
WitnessLastAttempt == attempt < MaxAttempts
\* A patient wait passes the 60 s ceiling that a plain wait may not.
WitnessLongPatientWait == ~(phase = "waiting" /\ Patient(last.kind) /\ last.delay > LongestWaitMs)
=============================================================================
