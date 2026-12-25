# retry

The attempts of one model call: when the engine sends a failed attempt again, how long it waits first, and when it stops.

`src/core/retry.zig` is the pure `step`, and `Retry.tla` is its model. `classify` in the same file turns an HTTP status with its headers and body, a transport error, or a stream error into the failure kinds below.

Status: approved by jxom on {{date:2026-11-18}}. A machine checks each law, and a change to a law reopens its spec, code, and mutations.

## The behavior this core follows

- **Attempts.** A call has 11 attempts, or 3 when tools are off. A throttled failure caps the call at 10.
- **Transient or not.** HTTP 408, 409, 429, and 500 to 599 are transient, unless `x-should-retry` overrides it or the body names an upstream 4xx. A failure that is not transient fails the call at once.
- **Other transient failures.** A retryable transport error, a timeout, a stream cut short, and the `overloaded_error`, `api_error`, `rate_limit_error`, and `timeout_error` stream events are transient. JSON, protocol, and auth errors are not.
- **Backoff.** The wait after attempt `n` is `min(500 ms * 2^(n-1), 32 s) * jitter / 100`, with `jitter = 100 + (seed + 31 * index + 17 * n) mod 26` for the call's index in the turn. Each host draws the session's `seed` from its entropy, so the core reads none and stays pure.
- **Retry-After.** The wait is the larger of the backoff and the server's `retry-after-ms` or `retry-after` times the same jitter, which never waits less than the server asked. A plain wait's jittered Retry-After stops at 60 s, or at the server's own value past it. Each host turns an HTTP-date `retry-after` into `retry-after-ms` from its clock before the engine reads it.
- **Patient failures.** HTTP 429, 502, 503, 504, and 529 before the stream opened, with tools on, are patient. A patient wait is at least `(600 s - waited) / 2^(attempts left)` times the same jitter, and the call stops when the next wait would pass 600 s of waiting in all.
- **Ceilings.** A wait that is not patient ends the call above 60 s. A throttled wait that is not patient, which is throttling after the stream opened, ends it when waiting would pass 180 s in all. A 429 or 529 before the stream opened is patient, so the 600 s patience bounds it instead. Throttled means HTTP 429 or 529, or a `rate_limit_error` or `overloaded_error` stream event, with tools on.
- **Timeouts.** A missed head deadline, a read of the stream that stalls, and a missed attempt deadline are timeouts. A second timeout in the same call ends it, with "twice in a row" added to the error.
- **Attempt deadline.** Each host ends an attempt that has not finished within its attempt deadline, 1,800 s by default, however often its stream sent bytes. The stall deadline restarts on every read, so a stream that sends a ping every 299 s passes it forever, and only the attempt deadline ends that stream.
- **Announcement and cancel.** Before each wait the engine emits `model.attempt.retrying` with the attempt, the next attempt, the attempt limit, the delay, and whether the server asked for it. Cancel ends a wait at once, and the loop checks cancel before every attempt.

## What Claude Code does

- **Claude Code** reaches this repository only as vendored bytes. Those bytes show that Claude Code 2.1.325 sends `x-stainless-retry-count: 0` on a first attempt. No vendored bytes show Claude Code's retry schedule, so this packet makes no claim about it.

## The model

A call is `sending` (an attempt in flight), `waiting` (a timer set), or ended as `completed`, `failed`, or `cancelled`. The world answers each attempt with success or one failure kind.

The kinds are `rejected`, `server`, `unavailable` (patient), `throttled` (patient and throttled), `stream_throttled` (throttled after the stream opened), and `stall`, any timeout. An HTTP failure carries a Retry-After or none.

The provider may never answer, and `Ping` sends bytes without content, so no world action is fair. Only the host's timers are: `Wake`, a wait's timer, and `Deadline`, the attempt deadline, which fails the attempt as a timeout. So R9 holds because of the host's deadline and not because the provider answers. Planted `deadline_resets` restarts the deadline on every read, and TLC finds the stream that pings forever.

Each config picks a subset of kinds and Retry-After values, which keeps the count of wait sums small. `retry.cfg` has every kind without Retry-After. `retry-hint.cfg` has a 90 s Retry-After with the rejected, server, unavailable, and stall kinds, at index 1 with seed 13. `retry-throttled.cfg` has the rejected, server, throttled, and stream-throttled kinds with a 90 s Retry-After at index 2, and `retry-throttled-lab.cfg` is its lab's smaller walk. `retry-lab.cfg` is the lab's walk of `retry.cfg` without the throttled kinds, which keeps its graph under the lab's 1 GiB read. `retry-tools-off.cfg` checks the 3 attempt budget. The constants are the engine's, not scaled down.

## Laws

- **R1. A call makes at most 11 attempts, 3 with tools off.** Inv `AttemptsBounded`. Mutation `spec:off_by_one_attempts`, `code:off_by_one_attempts`. Test `scenario:retry-attempts`.
- **R2. Only a transient failure waits for another attempt, and any other failure ends the call at once.** Inv `OnlyTransientRetries`. Mutation `spec:retry_rejected`, `code:retry_rejected`. Test `scenario:invalid`.
- **R3. Each wait is the larger of the jittered Retry-After and the jittered backoff, and a patient wait is also at least its jittered share of the patience left.** Inv `DelayFollowsSchedule`. Mutation `spec:ignore_retry_after`, `code:ignore_retry_after`. Test `scenario:retry-429`.
- **R4. A plain wait is at most 60 s, throttled waits after the stream opened total at most 180 s, and patient waits total at most 600 s.** Inv `WaitBudget`. Mutation `spec:unbounded_wait`, `code:unbounded_wait`. Test `scenario:retry-long-wait`.
- **R5. No attempt starts after cancel, and cancel ends a wait at once.** Inv `NoAttemptAfterCancel`. Mutation `spec:attempt_after_cancel`, `code:attempt_after_cancel`. Test `lab:retry`.
- **R6. The host receives a retrying event for every retry before its wait starts.** Inv `RetryAnnounced`. Mutation `spec:silent_retry`, `code:silent_retry`. Test `scenario:rate-limit`.
- **R7. A second timeout in one call ends it, whatever failed between the two.** Inv `SecondStallEnds`. Mutation `spec:stall_forgotten`, `code:stall_forgotten`. Test `scenario:retry-stall-twice`.
- **R8. An ended call stays ended.** Property `EndsAreFinal`. Mutation `spec:retry_after_success`, `code:retry_after_success`. Test `zig:src/core/retry.zig#an ended call stays ended for every event`.
- **R9. Every call ends.** Property `CallEnds` under weak fairness of the host's timers only. Mutation `spec:lost_timer`, `code:lost_timer`. Test `scenario:rate-limit`.
- **R10. An attempt ends by the host's attempt deadline however often its stream sends bytes, and a missed deadline counts as a timeout, before the head as after it.** Property `CallEnds`. Mutation `spec:deadline_resets`, `code:head_timeout_uncounted`. Test `scenario:retry-deadline`.

Two witnesses show the design configs are not vacuous: a call reaches its 11th attempt (`WitnessLastAttempt`), and a patient wait passes 60 s (`WitnessLongPatientWait`).

## What the engine and the host do with it

- **The wait is a host operation.** The core reads no clock, so a wait becomes an operation the host answers when its timer fires, and cancel answers it early. This adds an `OpKind` and changes `src/abi.golden`, `bindings/ts/src/internal/Engine.ts`, and the native host together.
- **The turn observes one call.** Attempts are not turn steps. The `turn` core receives one `model_failed` when this core stops.
- **Partial output stays shown.** If a stream fails after text arrived, the engine sends the request again whole, and the new deltas keep the first message id. The retrying event is how a host learns that text it showed may repeat.

## Design choices

- **No server tools.** zeptos sends no server tools, so no failure depends on them and the model has none.
- **No message threads or hedging.** Every resend counts as an attempt, and the engine hedges no attempt.

## Deadlines and spread (pending)

Status: approved by jxom on {{date:2026-12-07}}. R3, R4, R7, R9, and R10 changed after the audit of {{date:2026-12-06}}.

- **Lockstep.** Every session had the same jitter, and a Retry-After removed it, so every session in a 429 storm retried at the same millisecond. The seed spreads them, and `src/sim/retry.zig` measures the spread over many sessions against one 429.
- **The patient share's jitter.** A 429 with a Retry-After under the patient share (1171 ms at the first of 10 attempts) waited the bare share, the same in every session, so the bench's storm row found 8 sessions on one millisecond. jxom approved jittering the share on {{date:2026-12-08}}, and the sim's short case measures it.
- **A head timeout counts.** A head timeout retried like a server error, 11 times at 600 s each, about 1.9 h for one call. Now the second timeout of any kind ends the call. A connect timeout is a transport failure a retry may fix, not a timeout.
- **The 180 s cap.** R4 said throttled waits total 180 s, which holds only for throttling after the stream opened (`retry.zig`, the plain branch of `fail`).
- **A shared limiter.** A host may pass one limiter to all the sessions of a provider. A throttled answer with a Retry-After holds every later request of that provider until it passes. The core does not model it: it delays when an attempt goes out, which the model already lets the world choose.

## Decisions (jxom, {{date:2026-11-18}})

- **Stall rule.** A second stall anywhere in a call ends it (R7), with the "twice in a row" message.
- **Retry count header.** Send none in API-key mode (zeptos's recorded requests in `tests/golden/claude-direct-retry*` carry no x-stainless header). jxom reversed the earlier answer once the recordings showed it.
- **Endless retry.** Keep the limits of R1 and R4 rather than retry forever.
