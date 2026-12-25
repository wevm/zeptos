# One term without jitter put a fleet back in lockstep

One provider refuses eight sessions with the same 429. Each session has its own random seed, and the
seed spreads both the backoff and the server's Retry-After. All eight still retried within milliseconds
of each other. The largest of three terms sets the wait, and the third had no jitter.

```text
one 429 with retry-after-ms: 1, first of ten attempts

               seed 0    seed 5    seed 13   seed 22
jitter          117 %     122 %     104 %     113 %

backoff           585       610       520       565 ms    jittered
Retry-After         1         1         1         1 ms    jittered
patient share    1171      1171      1171      1171 ms    bare
                 ----      ----      ----      ----
wait = max       1171      1171      1171      1171 ms    lockstep

patient share    1370      1428      1217      1323 ms    jittered
wait = max       1370      1428      1217      1323 ms    spread

arrivals, 1171 to 1463 ms
  bare           |####                                    |
  jittered       |      #             #      #       #    |
```

## A maximum hides the spread of its smaller terms

The [wait](../README.md#the-wait) after a refusal is $\max(b, h, p)$. The patient share $p$ keeps a
call alive through a long outage. At the first of ten attempts it is $600{,}000 / 2^9 = 1{,}171$ ms.

The jittered backoff reaches at most 625 ms there. A jittered Retry-After exceeds the share only
when the server asks for more than $1{,}171 / 1.25 \approx 937$ ms. Below that value every session
waits the bare share, whatever its seed. A 429 without a Retry-After meets the same fate.

A test with a Retry-After of 1,200 ms passed, because the jittered term won there. The input that
failed was the one where the bare term wins. Every term of a maximum therefore needs its own case.

The fix multiplies the share by the attempt's jitter. A patient wait is now the jitter times the
largest bare term, apart from rounding, so no input remains where the seed drops out.

## How far 26 steps go

The jitter has 26 values. Let $N$ sessions draw their seeds independently. The expected number of
distinct waits after one refusal is

$$
26 \left(1 - \left(\tfrac{25}{26}\right)^{N}\right),
$$

which is 7.0 for 8 sessions and 18.6 for 32. A thousand sessions fill all 26 steps with about 38
each. At a wait near 1.2 s the steps lie 12 ms apart, and the whole spread covers 0.3 s.

Two sessions that share a step also share the next one, since the seed enters only through its
remainder. They stay together until a reply, a different failure or another call index separates
them.

The [limiter](../README.md#the-shared-limiter) covers part of that gap. It holds requests that no
refusal has reached, and it draws a fine random share for each. It works within one client and never
across processes.

## What a pure schedule buys

A fresh random draw for each attempt would part such pairs. It would also move entropy into the
core.

The seed instead makes each wait a function of the core's state and the failure. A golden can hold
the wait, and a person can compute it by hand. The lab compares it with the model to the
millisecond.

Revisit the 26 steps when hundreds of sessions share one provider and one refusal. A generator
seeded per session could then feed the core a wider value for each attempt without a clock or a
random source inside it.

## Evidence

### Eight processes

A [bench row](../../../bench/metrics.zig) starts eight processes against
[zeptos-mock](../../../tools/mock/README.md) and refuses each once with a Retry-After of 1 ms. It
requires their retries to span 100 ms.

The row failed for the native program and the Zig SDK from its first run on 2026-12-07. With the
jittered share, it passed for both and for the TypeScript package on 2026-12-08.

### Thirty-two engines

The [simulation](../../../src/sim/retry.zig) gained a second case with that same header. The
unchanged core failed it at seed 0 with too few distinct waits. The first case, with 1,200 ms, had
passed.

| Core, 2026-12-08 | Retry-After 1,200 ms | Retry-After 1 ms |
| --- | --- | --- |
| Bare share | Passes | Fails at the first seed |
| Jittered share | Passes | Passes |

With the fix, 100 seeds passed. Each case averaged 18 distinct waits among 32 sessions, near the
expected 18.6, and a span of 287 ms.

### The seed itself

Before 2026-12-07 the jitter depended on the call index and the attempt alone, so every session drew
the same one. The audit that found this also found a Retry-After without any jitter. The planted bug
`seed_ignored` restores the first fault, and `share_unjittered` the fault of this paper.

```sh
# Refuse 32 engines at once in both cases.
zig build sim -Dsim=retry

# Remove the seed, then the share's jitter. Both must fail.
zig build mutate -Dpackets=sim-retry
zig build mutate mutants -Dpackets=retry -Dtla2tools="$TLA2TOOLS_JAR"
```

The simulation reads the waits that the engines ask for. It measures neither the arrivals at a real
provider nor how much sooner one recovers, and no run had more than 32 sessions.
