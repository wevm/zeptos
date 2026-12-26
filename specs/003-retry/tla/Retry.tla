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
(*   offline           the machine has no network, so the request never    *)
(*                     left it. It is no attempt and has its own waits.    *)
(* A lane is a provider's protocol, and it fixes which errors are          *)
(* transient. With Lane "any" the world picks a kind outright. With a     *)
(* named lane it picks an HTTP status, the x-should-retry header and      *)
(* whether the body names a used-up quota, and KindOf maps them to a      *)
(* kind, as the lane's classify function does. The provider may also hold  *)
(* an error body until the attempt's deadline. The engine then has the     *)
(* status, so the failure keeps the error's kind (LateBody).              *)
(*                                                                         *)
(* With ToolsOff (tools disabled) nothing is patient or                   *)
(* throttled and a call has 3 attempts instead of 11.                     *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS ToolsOff, Index, Seed, Kinds, RetryAfters, Lane, LateBodies, Bug

Bugs == {"none", "off_by_one_attempts", "retry_rejected", "ignore_retry_after",
         "unbounded_wait", "attempt_after_cancel", "silent_retry", "stall_forgotten",
         "retry_after_success", "lost_timer", "deadline_resets", "chat_reads_header",
         "retry_quota", "late_body_stalls", "offline_counts", "offline_forever"}

\* The engine's constants, as src/core/retry.zig holds them.
BaseMs            == 500
CapMs             == 32000
JitterPercent     == 25
ThrottledAttempts == 10
ThrottledWaitMs   == 180000
PatienceMs        == 600000
LongestWaitMs     == 60000
OfflineMs         == 3600000
MaxAttempts       == IF ToolsOff THEN 3 ELSE 11

\* Kinds is the world's choice of failure kinds for one config, so each config stays small.
HttpKinds   == {"rejected", "server", "unavailable", "throttled"}
StreamKinds == {"stream_throttled", "stall"}

\* An HTTP error as the lanes read it. Status 500 stands for each server error the lanes agree
\* on, 404 for each client error, and 503 for 502 and 504 as well.
Lanes    == {"any", "messages", "responses", "chat"}
Statuses == {404, 408, 409, 429, 500, 501, 503, 505, 529}
Headers  == {"absent", "true", "false"}
Causes   == [status : Statuses, header : Headers, quota : BOOLEAN]

\* The lane's rule. The Messages and Responses lanes read the header first. The Chat Completions
\* lane never reads it, and Responses and Chat Completions end the call on a used-up quota.
\* Planted chat_reads_header reads it there too, and retry_quota ignores the quota.
ChatRetries(c)  == /\ c.status \in {429, 500, 503, 529}
                   /\ ~(c.status = 429 /\ c.quota /\ Bug # "retry_quota")
OtherRetries(c) == /\ c.status \in Statuses \ {404}
                   /\ ~(Lane = "responses" /\ c.quota /\ Bug # "retry_quota")
Retries(c) ==
    IF Lane = "chat" /\ Bug # "chat_reads_header" THEN ChatRetries(c)
    ELSE CASE c.header = "true" -> TRUE
           [] c.header = "false" -> FALSE
           [] OTHER -> IF Lane = "chat" THEN ChatRetries(c) ELSE OtherRetries(c)
KindOf(c) == CASE ~Retries(c) -> "rejected"
               [] c.status = 429 \/ (Lane = "messages" /\ c.status = 529) -> "throttled"
               [] c.status = 503 -> "unavailable"
               [] OTHER -> "server"

Failures == {[kind |-> k, ra |-> r] : k \in IF Lane = "any" THEN Kinds \cap HttpKinds ELSE {},
                                      r \in RetryAfters}
            \cup {[kind |-> k, ra |-> 0] : k \in Kinds \cap StreamKinds}

ASSUME /\ ToolsOff \in BOOLEAN /\ Index \in 0..3 /\ Seed \in 0..25
       /\ Kinds \subseteq HttpKinds \cup StreamKinds \cup {"offline"}
       /\ RetryAfters \subseteq Nat
       /\ 0 \in RetryAfters /\ Lane \in Lanes /\ LateBodies \in BOOLEAN /\ Bug \in Bugs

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
Backoff(n) == (Min(BaseMs * Pow2[Min(n - 1, 16)], CapMs) * Jitter(n)) \div 100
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

\* The wait number m for a network, which ends with the call's hour.
OfflineDelay(m, ms) == Min(Backoff(m), OfflineMs - ms)

VARIABLES
    phase,      \* the call's phase
    attempt,    \* the attempt in flight or just failed, from 1
    waited,     \* milliseconds of retry waits so far
    stalled,    \* an earlier attempt of this call timed out
    stalls,     \* timeouts so far (history variable)
    last,       \* the latest failure: its kind, its Retry-After, and the wait chosen
    cause,      \* the latest failure's HTTP error and whether its body missed the attempt's
                \* deadline, or <<>> for a failure whose kind the world picked
    announced,  \* the host saw a retrying event for the current wait
    cancelled,  \* the user cancelled (world fact, for the law)
    sentAfterCancel, \* an attempt started after cancel (history variable)
    pinged,     \* the attempt in flight received bytes without content
    offline,    \* the waits for a network: how many, and their milliseconds in all
    counted     \* failed attempts whose request left the machine (history variable)

vars == <<phase, attempt, waited, stalled, stalls, last, cause, announced, cancelled,
          sentAfterCancel, pinged, offline, counted>>

NoFailure == [kind |-> "none", ra |-> 0, delay |-> 0]

Init == /\ phase = "sending" /\ attempt = 1 /\ waited = 0 /\ stalled = FALSE /\ stalls = 0
        /\ last = NoFailure /\ cause = <<>> /\ announced = FALSE /\ cancelled = FALSE
        /\ sentAfterCancel = FALSE /\ pinged = FALSE /\ offline = [waits |-> 0, ms |-> 0]
        /\ counted = 0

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
           /\ UNCHANGED <<attempt, waited, stalled, stalls, last, cause, announced, cancelled,
                          sentAfterCancel>>
           /\ UNCHANGED <<pinged, offline, counted>>

\* An attempt fails. The module gives up, or announces the retry and starts the timer.
React(f) ==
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
       /\ counted' = counted + 1
       /\ UNCHANGED <<attempt, cancelled, sentAfterCancel, pinged, offline>>

Fail(f) == React(f) /\ cause' = <<>>

\* The machine has no network. The request goes again under the same number after its own wait, and
\* the call ends once those waits took an hour. Planted offline_counts uses the attempt up, and
\* planted offline_forever drops the hour.
Offline ==
    LET m == offline.waits + 1
        d == IF Bug = "offline_forever" THEN Backoff(m) ELSE OfflineDelay(m, offline.ms)
    IN /\ phase = "sending" /\ ~pinged /\ "offline" \in Kinds
       /\ IF offline.ms >= OfflineMs /\ Bug # "offline_forever"
          THEN /\ phase' = "failed" /\ last' = [kind |-> "offline", ra |-> 0, delay |-> 0]
               /\ UNCHANGED <<attempt, offline, announced>>
          ELSE /\ phase' = "waiting" /\ last' = [kind |-> "offline", ra |-> 0, delay |-> d]
               /\ attempt' = IF Bug = "offline_counts" THEN attempt ELSE attempt - 1
               /\ offline' = [waits |-> m, ms |-> offline.ms + d]
               /\ announced' = TRUE
       /\ cause' = <<>>
       /\ UNCHANGED <<waited, stalled, stalls, cancelled, sentAfterCancel, pinged, counted>>

\* An HTTP error in a named lane.
Refuse(c, ra) == React([kind |-> KindOf(c), ra |-> ra]) /\ cause' = <<c, FALSE>>

\* The attempt's deadline passes while the engine reads an error body, so the body names no quota.
\* Planted late_body_stalls counts it as a timeout, so a second one would end a call that may
\* still retry.
LateBody(c, ra) ==
    /\ LateBodies /\ ~c.quota
    /\ React(IF Bug = "late_body_stalls" THEN [kind |-> "stall", ra |-> 0]
             ELSE [kind |-> KindOf(c), ra |-> ra])
    /\ cause' = <<c, TRUE>>

\* The stream sends bytes without content, such as a ping.
Ping == /\ phase = "sending" /\ ~pinged /\ pinged' = TRUE
        /\ UNCHANGED <<phase, attempt, waited, stalled, stalls, last, cause, announced, cancelled,
                       sentAfterCancel, offline, counted>>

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
        /\ UNCHANGED <<waited, stalled, stalls, last, cause, cancelled, offline, counted>>

\* Cancel ends an attempt in flight or a wait.
Cancel == /\ ~cancelled
          /\ cancelled' = TRUE
          /\ IF phase \in Active /\ ~(Bug = "attempt_after_cancel" /\ phase = "waiting")
             THEN phase' = "cancelled"
             ELSE UNCHANGED phase
          /\ UNCHANGED <<attempt, waited, stalled, stalls, last, cause, announced, sentAfterCancel>>
          /\ UNCHANGED <<pinged, offline, counted>>

\* Planted: a completed call sends again.
Reopen == /\ Bug = "retry_after_success" /\ phase = "completed" /\ ~cancelled
          /\ attempt < MaxAttempts
          /\ phase' = "sending" /\ attempt' = attempt + 1
          /\ UNCHANGED <<waited, stalled, stalls, last, cause, announced, cancelled,
                         sentAfterCancel>>
          /\ UNCHANGED <<pinged, offline, counted>>

\* A finished call stays finished. Without this TLC reports every end as a deadlock.
Done == phase \in Terminal /\ UNCHANGED vars

Next == \/ Succeed
        \/ \E f \in Failures : Fail(f)
        \/ \E c \in IF Lane = "any" THEN {} ELSE Causes, ra \in RetryAfters :
               Refuse(c, ra) \/ LateBody(c, ra)
        \/ Offline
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

TypeOK == /\ phase \in Phases /\ attempt \in 0..(MaxAttempts + 1) /\ waited \in Nat
          /\ stalled \in BOOLEAN /\ stalls \in 0..2
          /\ last \in [kind : HttpKinds \cup StreamKinds \cup {"none", "offline"}, ra : Nat,
                       delay : Nat]
          /\ cause = <<>> \/ cause \in Causes \X BOOLEAN
          /\ announced \in BOOLEAN /\ cancelled \in BOOLEAN /\ sentAfterCancel \in BOOLEAN
          /\ pinged \in BOOLEAN /\ offline \in [waits : Nat, ms : Nat] /\ counted \in Nat

\* R1. A call makes at most 11 attempts, 3 with tools off.
AttemptsBounded == attempt <= MaxAttempts

\* R2. Only a transient failure waits for another attempt.
OnlyTransientRetries == phase = "waiting" => Transient(last.kind)

\* R3. Each wait is the schedule's: the larger of Retry-After and the jittered backoff, and
\* for a patient failure at least its jittered share of the patience left. The wait was added to
\* waited when it started, so waited - last.delay is what had been waited before it.
DelayFollowsSchedule ==
    phase = "waiting" /\ last.kind # "offline" =>
        last.delay = ExpectedDelay(last.kind, last.ra, attempt, waited - last.delay)

\* R4. A plain wait is at most 60 s, throttled waits total at most 180 s, and patient waits
\* total at most 600 s.
WaitBudget ==
    phase = "waiting" /\ last.kind # "offline" =>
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

\* R11. The lane's protocol decides which errors are transient, stated as the errors that are not.
\* Only the Messages and Responses lanes obey the server's x-should-retry.
LaneDecides ==
    cause # <<>> =>
        LET c        == cause[1]
            obeys    == Lane # "chat" /\ c.header # "absent"
            terminal == \/ c.status = 404
                        \/ Lane = "chat" /\ c.status \in {408, 409, 501, 505}
                        \/ Lane = "chat" /\ c.quota /\ c.status = 429
                        \/ Lane = "responses" /\ c.quota
        IN /\ (last.kind = "rejected") = (IF obeys THEN c.header = "false" ELSE terminal)
           /\ last.kind = "throttled" => c.status \in {429, 529}
           /\ last.kind = "unavailable" => c.status = 503

\* R12. A deadline missed in an error body is no timeout: the failure keeps its error's kind.
LateBodyKeepsKind == cause # <<>> => last.kind \in HttpKinds

\* R13. A request that cannot leave the machine is not an attempt. Its waits follow the backoff, at
\* most 40 s each, total at most an hour, and the call fails only once they have.
OfflineWaits ==
    /\ phase = "waiting" => attempt = counted
    /\ phase = "sending" => attempt = counted + 1
    /\ offline.ms <= OfflineMs
    /\ last.kind = "offline" =>
           /\ phase = "waiting" =>
                  /\ last.delay = OfflineDelay(offline.waits, offline.ms - last.delay)
                  /\ last.delay \in 1..40000
           /\ phase = "failed" => offline.ms = OfflineMs

\* R8. An ended call stays ended.
EndsAreFinal == [][(phase \in Terminal) => (phase' = phase)]_vars

\* R9, R10. Every call ends, though the provider may never answer and its stream may ping.
CallEnds == <>(phase \in Terminal)

\* Witnesses: each must be violated, which shows the design configs reach the path.
\* The last attempt is reached.
WitnessLastAttempt == attempt < MaxAttempts
\* A call retries after an error body that missed the deadline.
WitnessLateBody == ~(phase = "waiting" /\ cause # <<>> /\ cause[2])
\* A call waits a whole hour for a network, after its last attempt but one failed otherwise.
WitnessOfflineHour == ~(offline.ms = OfflineMs /\ attempt = MaxAttempts)
\* A patient wait passes the 60 s ceiling that a plain wait may not.
WitnessLongPatientWait == ~(phase = "waiting" /\ Patient(last.kind) /\ last.delay > LongestWaitMs)
=============================================================================
