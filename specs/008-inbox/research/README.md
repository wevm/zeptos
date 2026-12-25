# Single admission when two clocks disagree about a lease

Machine A runs a session under a 30 s lease in a shared database. The user suspends A during a model
call. The lease ends, and machine B opens the session and continues it. A wakes up, holds a finished
reply in memory and still believes that it owns the session.

No clock on A can prevent the next write. A may check the time, pass, and lose the processor before
the write leaves. The store must refuse it.

```text
A owns the lease, stalls past its end, and wakes with a record to append.
The journal holds 7 rows when A stalls. "@7" names that length.

Clock check only
  A  check: valid |..... stalled .....|       write row -> lands
  B                   takes lease, reads 7 rows, writes row 8
  journal: 7 rows, B's row 8, A's row 9       two histories in one log

Compare-and-set
  A  check: valid |..... stalled .....|       append @7 -> refused
  B                   takes lease, append @7 -> row 8
  journal: 7 rows, B's row 8                  A reads B's lease and stops

Compare-and-set, A wakes before B writes a journal row
  A  check: valid |..... stalled .....|  append @7 -> row 8
  B                   takes lease, reads 7 rows,  append @7 -> refused
  journal: 7 rows, A's row 8                  one history, B starts over
```

## The clock saves work, and the length keeps the history

The length check alone keeps one history, but it acts after the model call and the tool call have
run. The clock alone avoids most double work, but it cannot exclude the stall above.

The third trace shows why one more check exists. B holds the lease and A still wins the row. The
history stays single, yet B must restart. A store with a fenced append refuses A there too, since
the last lease row names B.

The [table of guarantees](../README.md#what-survives-a-larger-skew) follows from this split.
Whatever rests on the order of rows survives any clock error. Whatever rests on time is lost past
the margin, and that is the exclusive right to cause side effects.

## A quarter of the term pays for skew and for the last check

Take the default term of 30 s and a challenger whose clock runs 7 s ahead of the owner's. The
challenger reads the lease as free 23 s after the last renewal. The owner stops at 22.5 s. Work that
passed its check at 22.4 s must end within 0.6 s.

A tool call that checks every 0.1 s fits if it also stops in time. With a clock 7.5 s ahead, nothing
fits. The margin therefore covers a sum: the skew and the tail of admitted work.

A larger margin buys more skew with less patience. The owner rides out a store outage only between
its first failed renewal and its stop:

| Stop at | Skew plus tail | Outage survived |
| --- | --- | --- |
| $\tfrac{2}{3}T$ | 10 s | 10 s |
| $\tfrac{3}{4}T$, the choice | 7.5 s | 12.5 s |
| $\tfrac{9}{10}T$ | 3 s | 17 s |

## Local observation removes skew and adds a wait

Kubernetes leader election compares no clocks between machines. A challenger notes when it first saw
the current lease record and waits a full term on its own clock. Constant skew then cancels out.

The price falls on processes that start fresh. Such a process has observed nothing, so it waits a
full term even when the owner died an hour ago. A controller that runs for weeks pays once. A
session that opens after a crash pays each time.

Zeptos accepts dependence on wall clocks, because the damage past the margin is bounded: a side
effect may repeat, and the journal stays single.

## What would change the recommendation

Tools whose side effects accept a fencing number, such as a storage service that rejects an old
lease, would extend the guarantee past the journal. A platform with a bound on its clock error could
replace the fixed quarter with that bound.

## Evidence

**The files.** On 2026-11-21 the simulation of the native inbox found two faults in shipped code. A
sender that crashed while it wrote `next` left it empty, so no later sender could queue (now planted
as `next_in_place`). A sender could also read an answered message as lost (`lost_when_answered`).

**The lease.** On 2026-12-07 the simulation of the store inbox gained tool calls that hold the
lease. Two planted faults each let two calls run at once. In `hold_trusts_itself`, an owner trusts
itself after a stall. In `down_store_holds`, it runs on while the store is down.

**The sensitivity of a seed count.** On 2026-12-24 a faster sender moved the seeds that catch
`down_store_holds` past the first 200. The check now runs 1,000 seeds.

**A refused release.** On 2026-12-24 a load test ran 1,000 sessions per round. In 4 of 12 rounds a turn
waited 30 s, one full term. The owner had marked itself done before its release row landed.
After the fix, the slowest turn in 16 rounds took 3.7 s.

```sh
# Run both simulations, then require each planted fault to fail its simulation.
zig build sim -Dsim=inbox,inbox_log
zig build mutate -Dpackets=sim-inbox,sim-inbox_log -Dtla2tools="$TLA2TOOLS_JAR"
```

The simulations establish nothing about real clocks, a paused child process or a database that
breaks its own compare-and-set. Nobody has measured the clock error of the machines that run Zeptos.
