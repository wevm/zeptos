# 003. Retries

**A model call is a bounded series of attempts.
The kind of each failure decides whether the engine waits, for how long and when the call ends.**

## Motivation

Every turn depends on a provider that throttles, overloads and cuts streams. Most of those faults
pass, and a turn that fails on the first one discards the work before it. An invalid request never
passes.

Retries can also harm the service they wait for. Sessions refused together return together, unless
something separates them. A client that returns before the time the server asked for meets the same
refusal.

A stream can hang without an error, or send bytes that carry no content. Each attempt needs an end
that the provider cannot postpone.

## Design

### Attempts and failures

An **attempt** is one request and its reply. A **call** is the series of attempts that answers one
question of the [turn](../001-turn/README.md). The turn observes only the call's end.

The [core](../../src/core/retry/retry.blood) keeps the attempt number $n$, the time $W$ waited so far and
whether an attempt has timed out. The engine classifies a failure into one of seven kinds, and the
core decides from the kind.

| Kind | Cause, for the Messages protocol | Attempts |
| --- | --- | --- |
| `rejected` | Any other status, a malformed request or reply, an authentication error | Ends the call |
| `server` | HTTP 408, 409, 500 to 599 except those below. A lost connection, a stream that ends early, an `api_error` or `timeout_error` event. | 11 |
| `unavailable` | HTTP 502, 503, 504 | 11 |
| `throttled` | HTTP 429, 529 | 10 |
| `stream_throttled` | A `rate_limit_error` or `overloaded_error` event after the stream opened | 10 |
| `timeout` | A missed head, stall or attempt deadline | 11, and the second one ends the call |
| `offline` | The machine has no network, so the request never left it | None used, for an hour of waits |

`unavailable` and `throttled` are **patient**: the server refused the work before it began, so a
longer wait is likely to help. `throttled` and `stream_throttled` are the throttled kinds.

The attempt limit $A$ belongs to the failure at hand. A tenth attempt that fails with a 429 ends the
call, and one that fails with a 500 leads to an eleventh. The `plain` harness sends no tools unless
its session has agent tools. Without them it allows 3 attempts, and none of its failures is patient
or throttled.

### Classification

The header `x-should-retry` decides first when it is `true` or `false`. Next, a body that names an
upstream client error, such as `400: {"code":400}`, rejects the call. The status decides the rest.
HTTP 402 counts as `server` when the body names a payment problem that can pass.

The other protocols share the kinds and the waits, with these differences:

- **Responses.** HTTP 529 is `server`. A body or event with a terminal code, such as `insufficient_quota` or `invalid_prompt`, rejects the call. A rate limit or overload event is `stream_throttled`, and its own delay is not read.
- **Chat Completions.** Of the statuses, only 429 and 500 to 599 without 501 and 505 are transient. HTTP 529 is `server`, and `insufficient_quota` rejects. An error chunk, or a stream that ends before `[DONE]`, ends the call. `x-should-retry` is not read.

A refusal for the size of the request never reaches this core.
[Compaction](../005-compaction/README.md) handles it.

### The wait

The wait $w_n$ after attempt $n$ is the largest of three terms in milliseconds. They are the backoff
$b_n$, the server's request $h_n$ and a share $p_n$ of the patience left. A percentage $j_n$ spreads
each.

$$
w_n = \max\left(\frac{b_n\thinspace j_n}{100},\thinspace h_n,\thinspace p_n\right),
\qquad b_n = \min\left(500 \cdot 2^{\thinspace n-1},\thinspace 32{,}000\right)
$$

Let $r$ be the server's Retry-After, or 0 without one. The spread goes above the server's value and
never below it. For a failure that is not patient, the spread stops at 60 s:

$$
h_n = \begin{cases}
r\thinspace j_n / 100 & \text{patient} \\
\min\left(r\thinspace j_n / 100,\thinspace \max(r,\thinspace 60{,}000)\right) & \text{otherwise}
\end{cases}
$$

The third term is 0 unless the failure is patient. Its divisor halves with each attempt, so early
retries stay quick and the last ones take most of the time:

$$
p_n = \frac{600{,}000 - W}{2^{\thinspace A-n}} \cdot \frac{j_n}{100} .
$$

`retry-after-ms` wins over `retry-after`. The host turns an HTTP date into `retry-after-ms`, since
the core reads no clock. The native host reads the one date form that RFC 9110 lets a sender write,
and TypeScript every form its `Date` parses.

### Jitter

**Jitter** is a percentage from 100 to 125. The host draws a seed $s$ once per session. The core
combines it with the call's index $i$ in the turn, from 0, and the attempt:

$$
j_n = 100 + \big((s + 31\thinspace i + 17\thinspace n) \bmod 26\big) .
$$

17 and 26 share no factor, so the attempts of one call all draw different percentages. Two sessions
separate at every attempt when their seeds differ modulo 26. A fixed seed repeats every wait, and
`retrySeed`, `retry_seed` or `ZEPTOS_RETRY_SEED` sets one for a test.

```text
503 at every attempt, seed 0, call 0, no Retry-After

attempt   1    2    3    4    5     6     7     8      9      10    11
wait       .7  1.3  2.9  5.4  9.9  22.5  40.1  68.5  138.0  177.2 s
total      .7  1.9  4.9 10.3 20.1  42.6  82.7 151.2  289.2  466.4 s
```

### A machine without a network

A laptop that sleeps or loses its connection fails every request at once. Those failures cost the
provider nothing and end when the network returns, so they use up no attempt. The call sends the
same attempt again after a wait of its own, until its **offline waits** total one hour.

The $m$-th offline wait of a call is $b_m\thinspace j_m / 100$, at most 40 s, and the last one is
cut to end with the hour. The core counts these waits in $W_{\text{off}}$, apart from $W$, and they
change no other budget. About 106 waits fill an hour. They apply with tools off too.

The host decides that a request never left the machine:

| Host | Offline |
| --- | --- |
| Zig | The name server did not answer. A name did not resolve, or the network or the host was unreachable, and the machine has no route to the internet. |
| Node, Bun | The same codes, and no interface has an address other than loopback and link-local IPv6 |
| Browsers | `navigator.onLine` is false |
| Swift | The connection has no path, or a custom `fetch` throws `notConnectedToInternet` |

macOS reports a wrong name and a missing network with the same error, so the host looks for a route.
A refused connection, a wrong name on a connected machine and a provider that is down keep the
limits above. Deno names no cause, so a call there keeps them as well.

A machine that never has a network, such as a sealed build container, fails after an hour rather
than after eleven attempts.

### Limits on the wait

The call ends with the last failure's text when one of these holds:

| Failure | Ends the call |
| --- | --- |
| Any | $n \ge A$, or `rejected` |
| Patient | $W + w_n > 600$ s |
| Not patient | $w_n > 60$ s |
| `stream_throttled` | $W + w_n > 180$ s as well |
| `timeout` | An earlier attempt of the call timed out |

$W$ counts every earlier wait of the call, whatever failure caused it. A patient wait can therefore
use up the 180 s of a later `stream_throttled` failure.

### The worst total wait

A patient wait ends with $W \le 600$ s, and every other wait adds at most 60 s. A call has at most
ten waits. The total is largest when the first wait is patient and uses the whole 600 s:

$$
W_{\max} = 600 + 9 \cdot 60 = 1{,}140 \text{ s} = 19 \text{ min} .
$$

The offline waits add at most 3,600 s to it. Only a server's Retry-After can stretch the waits that
far. Ten waits of plain backoff take at most
$1.25 \sum_{n=1}^{10} b_n = 1.25 \cdot 159.5 \approx 199$ s.

Without a Retry-After, a call that fails only with one patient kind waits its share each time. Let
$j$ be the jitter of the attempt with $k = A - n$ retries left. Each wait removes the fraction
$j / (100 \cdot 2^{k})$ of the patience left:

$$
W = 600 \left(1 - \prod_{k=1}^{A-1}\Big(1 - \frac{j}{100 \cdot 2^{k}}\Big)\right) \text{ s},
\qquad 426 \lesssim W \lesssim 489 .
$$

### Deadlines

The host ends an attempt that does not end by itself.

| Deadline | Default | Covers | The failure |
| --- | --- | --- | --- |
| Connect, native host only | 30 s | The connection and its TLS handshake | `server` |
| Head | 600 s | From the request to the response head | `timeout` |
| Stall | 300 s | One read of the body | `timeout` |
| Attempt | 1,800 s | The whole attempt | `timeout` |

Each read restarts the stall deadline, so a stream that sends a ping every 299 s passes it forever.
No byte moves the attempt deadline. Its default leaves room for 64,000 output tokens at 40 tokens
per second, which take 1,600 s.

Two timeouts end the call, even with another failure between them, and the error ends with
`, twice in a row`. A provider that never answers thus costs two head deadlines and one wait, about
20 minutes. A deadline missed inside the body of an error response does not count, since the HTTP
status decides there. The cut body names no quota and no payment problem.

No attempt outlasts its deadline $D$, so the attempts and waits of a call end within

$$
T \le 11 D + W_{\max} + 3{,}600 = 11 \cdot 1{,}800 + 1{,}140 + 3{,}600 = 24{,}540 \text{ s} .
$$

That is 6.8 hours, for attempts that each fail another way moments before the deadline, and an hour
without a network. The requests that fail offline end at once and add nothing. In the
native host, a limiter's hold falls outside $D$, and a login refresh after a 401 starts a new $D$.

### Announcements, output and cancel

Before each wait the engine emits `model.attempt.retrying`. The event carries the attempt, the next
attempt, $A$, the delay, whether the server asked for it and the error's text. After an offline
failure the next attempt has the same number, and the error class is `offline`. The engine then asks
the host for a `wait` operation, and the host's answer starts the next attempt.

Every attempt sends the same bytes. After a cut stream the next attempt streams a whole reply again,
so the event also signals that shown text may repeat.

A cancel ends an attempt or a wait at once, and the engine drops the timer's late answer. A host
that cannot start a timer answers the `wait` with an error, which fails the run rather than retry at
once. The native host holds 16 timers.

### The shared limiter

The core serves one session. A **limiter** in the host holds requests that no refusal has reached
yet. A 429 or 529 with a Retry-After of $r$ holds every later request of that provider for
$\min(r, 60 \text{ s})$.

Each held request adds a random share of up to a quarter of its wait, so a hold lasts at most 75 s.

A client keeps one limiter per provider, and an application may share one across clients. A session
and the agents of its tree share it, in `zeptos exec` too. Processes share none. A request reads the hold once, so a later refusal does not extend it. In TypeScript
and Swift the hold counts toward the attempt deadline.

### Restart

The [journal](../006-journal/README.md) records a call and not its attempts. After a crash, a call
without a stored reply starts again at attempt 1, with $W = W_{\text{off}} = 0$ and a new seed. The
bounds hold for each process that runs the call.

## Laws and invariants

`R` names the laws of **retries**. R1 to R7 and R11 to R13 are state invariants. R5 and R7 read
history variables. R8 constrains transitions. R9 and R10 promise progress.

- **R1. A call makes at most 11 attempts, 3 with tools off.** Inv `AttemptsBounded`. Mutation `spec:off_by_one_attempts`, `code:off_by_one_attempts`. Test `scenario:retry-attempts`.
- **R2. Only a transient failure waits for another attempt, and any other failure ends the call at once.** Inv `OnlyTransientRetries`. Mutation `spec:retry_rejected`, `code:retry_rejected`. Test `scenario:invalid`.
- **R3. Each wait is the larger of the jittered Retry-After and the jittered backoff, and a patient wait is also at least its jittered share of the patience left.** Inv `DelayFollowsSchedule`. Mutation `spec:ignore_retry_after`, `code:ignore_retry_after`. Test `scenario:retry-429`.
- **R4. A plain wait is at most 60 s, throttled waits after the stream opened total at most 180 s, and patient waits total at most 600 s.** Inv `WaitBudget`. Mutation `spec:unbounded_wait`, `code:unbounded_wait`. Test `scenario:retry-long-wait`.
- **R5. No attempt starts after cancel, and cancel ends a wait at once.** Inv `NoAttemptAfterCancel`. Mutation `spec:attempt_after_cancel`, `code:attempt_after_cancel`. Test `lab:retry`.
- **R6. The host receives a retrying event for every retry before its wait starts.** Inv `RetryAnnounced`. Mutation `spec:silent_retry`, `code:silent_retry`. Test `scenario:rate-limit`.
- **R7. A second timeout in one call ends it, whatever failed between the two.** Inv `SecondStallEnds`. Mutation `spec:stall_forgotten`, `code:stall_forgotten`. Test `scenario:retry-stall-twice`.
- **R8. An ended call stays ended.** Property `EndsAreFinal`. Mutation `spec:retry_after_success`, `code:retry_after_success`. Test `blood:src/core/retry/retry_tests.blood#a call keeps its laws for every order of plain failures`.
- **R9. Every call ends.** Property `CallEnds` under weak fairness of the host's timers only. Mutation `spec:lost_timer`, `code:lost_timer`. Test `scenario:rate-limit`.
- **R10. An attempt ends by the host's attempt deadline however often its stream sends bytes, and a missed deadline counts as a timeout, before the head as after it.** Property `CallEnds`. Mutation `spec:deadline_resets`, `code:head_timeout_uncounted`. Test `scenario:retry-deadline`.
- **R11. The provider's protocol decides which HTTP errors are transient: the Messages and Responses lanes obey `x-should-retry` first, Chat Completions never reads it, and Responses and Chat Completions end the call on a used-up quota.** Inv `LaneDecides`. Mutation `spec:chat_reads_header`, `spec:retry_quota`, `code:server_verdict_ignored`, `code:responses_quota_retries`, `code:chat_quota_retries`, `code:chat_retries_conflict`. Test `scenario:retry-server-decides`, `scenario:codex-quota`, `scenario:generic-quota`, `scenario:generic-conflict`.
- **R12. A deadline missed inside an error body keeps the kind of its HTTP status and counts as no timeout.** Inv `LateBodyKeepsKind`. Mutation `spec:late_body_stalls`, `code:late_body_stalls`. Test `scenario:retry-error-body-stall`.
- **R13. A request that cannot leave the machine is not an attempt. The call tries again after its jittered backoff, at most 40 s each time, until its offline waits total one hour, and then it fails.** Inv `OfflineWaits`. Mutation `spec:offline_counts`, `spec:offline_forever`, `code:offline_counts`, `code:offline_limit`. Test `scenario:retry-offline`, `sim:retry`.

In R4, each total is the call's whole waiting time $W$ when the wait starts. The waits of R13 are
not in $W$, and R3 and R4 speak of the others.

R9 and R10 assume weak fairness of the host's timers alone: a wait's timer fires, and the attempt
deadline passes. The provider may stay silent or send pings forever.

## Alternatives

**Draw the whole wait at random.** Full jitter picks uniformly between zero and the backoff, and it
spreads a fleet better than 26 steps do. It can also return before the time the server asked for.
The core adds at most a quarter instead.

**Draw a new random number for each attempt.** Two sessions with one remainder modulo 26 would then
separate at the next attempt. The core would need entropy, and the lab could no longer compare its
waits with the model.

**Count only consecutive timeouts.** A stall, a 500 and a stall would continue the call. Each
timeout already cost minutes, and an unrelated failure between two is no sign of recovery.

**Retry without end.** A session would outlast any outage. It would also hide a fault that needs the
user. jxom kept the limits, and the one exception is a machine without a network, for an hour.

**Wait for the system to report a network.** The call would go again the moment the network returns,
rather than up to 40 s later. Each system reports it another way, and a browser's or a container's
report can be wrong. A timer works the same in every host.

**Count every failed connection as offline.** A call would then outlast a wrong base URL or a local
server that is not running by an hour, and hide it from the user.

**Hedge with a second request.** It shortens the slowest replies, adds load when the provider has
the least room and can pay for two replies.

**Announce the attempt in a request header.** Anthropic's SDK sends `x-stainless-retry-count`. jxom
chose to send none with an API key, as in the recorded requests. A subscription request keeps the
constant 0 that Claude Code sends on a first attempt.

**Put the limiter in the engine.** An engine serves one session and reads no clock, so it can
neither observe the other sessions nor time the hold.

The pinned captures of Claude Code show no retry schedule, so none of these waits claims to match
it.

## Verification

[Retry.tla](tla/Retry.tla) models one call and a world that picks a failure for each attempt. It
uses the engine's own constants in milliseconds. Each config picks some kinds and Retry-After
values, since every distinct sum of waits is a new state.

| Config | Bounds | Result |
| --- | --- | --- |
| `retry` | All kinds but `offline`, no Retry-After, index 0, seed 0 | 4,388,560 states, no violation |
| `retry-hint` | No throttled kind, Retry-After 0 or 90 s, index 1, seed 13 | 1,141,604 states, no violation |
| `retry-throttled` | `rejected`, `server` and both throttled kinds, Retry-After 0 or 90 s, index 2, seed 0 | 2,814,160 states, no violation |
| `retry-throttled-lab` | The two throttled kinds, otherwise the same | 545,216 states, no violation |
| `retry-lab` | `retry` without the throttled kinds | 106,000 states, no violation |
| `retry-offline` | `server`, `timeout` and `offline` | 65,110 states, no violation |
| `retry-tools-off` | 3 attempts, all kinds, Retry-After 0 or 90 s | 320 states, no violation |
| `retry-lane-messages` | 3 attempts, one lane's 54 HTTP errors, late error bodies | 2,888 states, no violation |
| `retry-lane-responses` | The same for Responses | 2,696 states, no violation |
| `retry-lane-chat` | The same for Chat Completions | 2,456 states, no violation |

An HTTP error is one of nine statuses, an absent, `true` or `false` `x-should-retry`, and a body
that names a used-up quota or none.

A Retry-After of 90 s ends a call that is not patient and lets a patient one wait. Four witnesses
show that the graph reaches the eleventh attempt, a patient wait above 60 s, a retry after a late
body and a whole hour offline.

Fifteen planted faults in the model each violate their law. The
[lab](../../tests/labs/retry/walk.blood) walks the core along every edge of `retry-throttled-lab`,
`retry-lab`, `retry-tools-off`, `retry-hint` and `retry-offline`. It compares each wait to the
millisecond.

[Retry.lean](lean/Retry.lean) proves R1 to R5, R7 to R9 and R13 for every seed, call index, failure
and Retry-After that fits a `u64`. It also proves what the model only checks at its bounds:

- A call waits at most 1,140 s in total, and one sequence of failures reaches exactly that wait.
- A call takes at most 260 events that change it, so it ends once its timers fire and its attempts end.
- At most 119 waits for a network fit in the hour, and none of them changes the attempts left.
- No sum or product in the core overflows a `u64`.
- Two seeds that differ modulo 26 separate at every attempt.
- A status that no lane retries ends the call, and the lanes agree on every status but five.

The proof speaks about a Lean copy of `step` and `classify`. The
[differential lab](../../tests/labs/retry/model.blood) gives 267,769 cases to the copy and to the
core, and requires equal plans, states and classes. Eighteen planted faults in the copy each break a
proof.

Seventeen planted faults in the core fail a lab, which for R8 sends every event to each ended call. Fifteen
also fail the scenario or simulation in their row. An eighteenth sits in the engine and fails its
scenario.

No host reaches those of R5 and R8, since the engine drops a stale timer first. A planted fault in
that guard fails the engine simulation.

The [retry simulation](../../bindings/zig/sim/retry.zig) refuses 32 engines with one 429 and reads the waits
they ask for. It requires at least 8 distinct waits across a tenth of the shortest one. Its first 81
seeds also answer one call with each of the 162 errors that R11 speaks about, on every lane, and
compare the engine with a table written from the providers' rules. Four planted faults in the engine
ignore its seed, a header or a body, and the simulation catches each. Each seed also runs one call
that finds no network at most of its requests, and requires the hour and the eleven attempts.

The scenarios drive every kind through the Zig, TypeScript and Swift hosts, and the three patient
statuses on each lane that waits for them. Their connects fail in process, since a test cannot take
a machine's network away. By hand, the Zig host, Node and Bun waited out a missing network on Linux
and macOS, and Swift on macOS.

The differential case `throttle-hold` checks the limiter in TypeScript and Swift. A fuzz target
compares the Retry-After parsers with the standard library's.

The model leaves out:

- The names of error events and the text of an error body. The differential lab classifies real JSON for both.
- The length of an attempt. A deadline is an event, so the bound on $T$ rests on the host's timers.
- The limiter, which only delays an attempt that the world may already delay.
- A 429 and a 503 with a Retry-After in one call, other seeds and call indices above 2.

```sh
# Model-check the chapter, walk its labs, check its laws and plant its bugs.
zig build spec lab trace mutate -Dpackets=retry -Dtla2tools="$TLA2TOOLS_JAR"

# Check the Lean proof, compare its model with the core and plant bugs in both.
zig build proofs -Dpackets=retry -Dlean="$LEAN"

# Run each planted bug against the scenario or simulation its law names.
zig build mutants -Dpackets=retry

# Refuse 32 sessions at once, then plant the ignored seed.
zig build sim -Dsim=retry
zig build mutate -Dpackets=sim-retry
```

## References

- [Core](../../src/core/retry/retry.blood): `Kind`, `Failure`, `State`, `Plan`, `step`, and [classifiers](../../src/core/retry/classify.blood): `classify`
- [Engine](../../src/engine): `attempt_failed`, `arm_wait`, `send`
- Hosts: [native deadlines and limiter](../../bindings/zig/host/net.zig), [native timers](../../bindings/zig/host/drive.zig), [TypeScript](../../bindings/ts/src/internal/Engine.ts) with its [limiter](../../bindings/ts/src/Provider.ts), and [Swift](../../bindings/swift/Sources/Zeptos/Engine.swift)
- [Turns](../001-turn/README.md), [compaction](../005-compaction/README.md) and [journal](../006-journal/README.md)
- [Model verdicts](tla/check.tsv), planted bugs [in the core](tla/mutations.json) and [in the proof](lean/mutations.json), and [planted simulation bugs](dst/retry.mutations.json)

jxom approved R1 to R9 on 2026-11-18, R10 and the changes to R3, R4, R7 and R9 on 2026-12-07,
the jittered share on 2026-12-08, and R11 to R13 on 2026-12-25. A change to a law reopens its
model, its code and its planted bugs.

### Prior art

- [RFC 9110 §10.2.3](https://www.rfc-editor.org/rfc/rfc9110.html) defines Retry-After as an HTTP date or whole seconds. The jitter goes above that value so a retry never comes early.
- [Brooker, Exponential Backoff and Jitter](https://aws.amazon.com/blogs/architecture/exponential-backoff-and-jitter/) shows that capped backoff alone leaves clients in clusters and that randomness removes them.
- [Google SRE, Addressing Cascading Failures](https://sre.google/sre-book/addressing-cascading-failures/) asks for randomized backoff and a limit on the retries of each request.
- [Anthropic's TypeScript SDK](https://github.com/anthropics/anthropic-sdk-typescript/blob/main/src/client.ts) reads `x-should-retry` and `retry-after-ms`, and shortens its backoff by up to 25 percent where this core lengthens it.

### Research

[Jitter for retries across many sessions](research/README.md)

[Specs](../README.md)
