# Jitter for retries across many sessions

When a provider refuses many sessions at once, their retries should not all return at the same
moment. Each session therefore adds a random part, the **jitter**, to its wait. This works only if
the jitter reaches the part of the formula that decides the wait.

This paper derives when two sessions wait for different times. It also calculates how far the
jitter of zeptos spreads a group of sessions, and where it does not.

## Introduction

A provider limits the requests that it accepts, and it refuses the rest with HTTP status 429. A
refusal may carry a `Retry-After` header that names the shortest wait. The client then waits and
sends the request again.

zeptos computes three terms for the wait after a refusal and takes the largest:

- The **backoff** $b$ doubles with each attempt, from 500 ms up to 32 s.
- The **server's term** $r$ is the value of `Retry-After`.
- The **patience term** $p$ is a share of the 600 s that a call may wait in total. It stretches the
  later waits so that a call survives a long outage.

Each session draws a random seed. The seed determines the jitter $j$, a percentage from 100 to 125.
The diagram follows four sessions that receive the same refusal with a `Retry-After` of 1 ms. The
patience term is largest here, and the upper half leaves it without jitter:

```text
session           A       B       C       D
jitter          117 %   122 %   104 %   113 %

backoff           585     610     520     565 ms
server's term       1       1       1       1 ms
patience term    1171    1171    1171    1171 ms   without jitter
wait             1171    1171    1171    1171 ms   all return together

patience term    1370    1428    1217    1323 ms   with jitter
wait             1370    1428    1217    1323 ms   spread over 0.2 s
```

## The largest of three terms

Consider first a rule that applies jitter to $b$ and $r$ only. The wait is
$\max(b\thinspace j / 100,\thinspace r\thinspace j / 100,\thinspace p)$. If $p$ exceeds 1.25 times both
other terms, every session waits exactly $p$, whatever its seed.

This case is common. At the first of ten attempts, $p$ is
$600{,}000 / 2^9 \approx 1{,}171$ ms and $b$ is 500 ms. The patience term decides unless the server
asks for more than about 937 ms.

zeptos applies the jitter to all three terms.

**Proposition 1.** Let two sessions share the terms $b$, $r$, and $p$ of a refusal, and let their
jitters differ. Apart from rounding to milliseconds, their waits differ.

*Proof.* The jitter is positive, so it moves out of the maximum:

$$
\max\left(\frac{b\thinspace j}{100},\thinspace \frac{r\thinspace j}{100},\thinspace
\frac{p\thinspace j}{100}\right) = \frac{j}{100}\thinspace \max(b, r, p) .
$$

The largest term is at least 500 ms, so the right side strictly increases with $j$. ∎

The general lesson concerns any wait that is a maximum. One term without jitter is enough to remove
the spread, and a test shows it only where that term is the largest.

## The number of distinct waits

The jitter takes 26 values, one for each percentage. Suppose that $N$ sessions draw their seeds
independently. A given percentage stays unused with probability $(25/26)^N$, so the expected number
of distinct waits is

$$
26 \left(1 - \left(\frac{25}{26}\right)^{N}\right) .
$$

This is 7.0 for 8 sessions and 18.6 for 32. A thousand sessions use all 26 values, with about 38
sessions each. For a wait near 1.2 s, neighboring values lie 12 ms apart, and the whole spread
covers 0.3 s.

Two sessions with the same percentage at one attempt also share the next one, since both follow
from the same remainder of the seed. They stay together until a reply or another failure separates
them.

## Alternatives

**A new random number for each attempt.** It would separate two sessions that once collided. The
core would then need a source of randomness. With a seed, the wait is a function of the core's
state, and a test can compare it with the model to the millisecond.

**A random wait between zero and the backoff.** This spreads the sessions more widely. It can also
return before the time that the server asked for, so zeptos only lengthens a wait.

**A limiter shared by all sessions.** The host already has a
[limiter](../README.md#the-shared-limiter) that delays requests after a refusal, with a finer
random share. It covers the sessions of one client. Separate processes share none.

## Limits

**Large groups.** With hundreds of sessions, 26 values are few. A generator seeded once per session
could supply a finer jitter for each attempt, still without a random source in the core.

**Capped waits.** Some failures are not refusals, such as HTTP 500. For those, the server's term
stops at 60 s. A `Retry-After` between 48 and 60 s then leads several sessions to the same wait,
and Proposition 1 does not apply.

**Recovery.** The checks read the waits that the engines ask for. They do not measure arrivals at a
real provider, or how much sooner one recovers.

## Evidence

### Eight processes

A [benchmark](../../../bench/metrics.zig) starts eight processes against
[zeptos-mock](../../../tools/mock/README.md) and refuses each one once, with a `Retry-After` of 1
ms. It requires their retries to spread over at least 100 ms.

It failed for the native program and the Zig SDK on 2026-12-07, when the patience term had no
jitter. With the jitter, it passed for both and for the TypeScript package on 2026-12-08.

### Thirty-two engines

The [simulation](../../../bindings/zig/sim/retry.zig) refuses 32 engines at once. An earlier version used
only a `Retry-After` of 1,200 ms, where the server's term is the largest, and it missed the fault:

| Patience term, 2026-12-08 | `Retry-After` 1,200 ms | `Retry-After` 1 ms |
| --- | --- | --- |
| Without jitter | Passes | Fails at the first seed |
| With jitter | Passes | Passes |

Over 100 seeds, 32 sessions had 18 distinct waits on average, near the expected 18.6. The waits
spread over 287 ms.

### Planted faults

Before 2026-12-07, the jitter ignored the session's seed, so every session drew the same one. The
planted fault `seed_ignored` restores that state, and `share_unjittered` removes the jitter of the
patience term.

```sh
# Refuse 32 engines at once in both cases.
zig build sim -Dsim=retry

# Remove the seed, then the jitter of the patience term. Both must fail.
zig build mutate -Dpackets=sim-retry
zig build mutate mutants -Dpackets=retry -Dtla2tools="$TLA2TOOLS_JAR"
```
