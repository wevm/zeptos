# Session ownership with unreliable clocks

Several machines can open the same agent session, but only one of them should run it. A lease with
an end time selects that machine. Clocks differ between machines, and a machine can sleep past the
end of its lease without noticing.

This paper separates what the lease guarantees from what the storage guarantees. The session keeps
a single history under any clock error. Two machines run tools at the same time only if the clock
error exceeds a stated margin.

## Introduction

A session is stored in a database that many machines can reach. Its **journal** is a log of
records, and a machine that holds the log can continue the session. The **owner** is the machine
that runs it.

A **lease** makes one machine the owner until a **deadline**. The owner renews the lease while it
runs. If the owner fails, another machine takes the lease once the deadline has passed.

Consider a laptop A that owns a session and goes to sleep during a model call. Machine B takes
over. A then wakes with a finished reply and still believes that it owns the session. The journal
holds 7 records when A falls asleep:

```text
A checks only its clock
  A  check: valid |..... asleep .....|        write -> stored
  B                  takes the lease, reads 7 records, writes record 8
  journal: 7 records, then B's, then A's      two histories in one log

A's write names the length of the log
  A  check: valid |..... asleep .....|        write after 7 -> refused
  B                  takes the lease, writes after 7 -> record 8
  journal: 7 records, then B's                one history
```

A check of the clock cannot prevent the first case. A machine can always stop between the check and
the write.

## A single history

The store offers one conditional operation. An append names the length that the writer expects, and
the store refuses it if the log has another length. This is a **compare-and-set**.

**Proposition 1.** Suppose that each writer names the number of records that it has read. Then the
writer of every record had read all earlier records, whatever the clocks show.

*Proof.* The store accepts record $n + 1$ only from an append that names length $n$. Its writer had
read
$n$ records, and the log changes only by appends. Those are the $n$ records before it. ∎

Clocks do not occur in the proof. The history therefore stays single even if the lease fails
completely. However, a machine learns that it lost only at its next append. By then, it may have
paid for a model call or run a command.

A second condition closes a related gap. If A writes before B has added a record, A's append names
the right length. A store that supports it therefore also checks that the last lease names the
writer.

## A single active machine

The lease prevents duplicate work, and it depends on time. Let $T$ be the **term** of the lease, 30
s by default. The owner stops work once its last renewal is $\tfrac{3}{4}T$ old. It measures this
age on a clock that never jumps and that also counts sleep.

Another machine compares the deadline with its own clock. Let $s$ be the time by which that clock
runs ahead of the owner's. Let $g$ be the longest time that work can continue after the owner's
last check.

**Proposition 2.** If $s + g \le \tfrac{1}{4}T$, then the owner's work ends before another machine
can take the lease.

*Proof.* Measure time from the last renewal. The other machine considers the lease free at $T - s$.
The owner's last check passes no later than $\tfrac{3}{4}T$, so its work ends by
$\tfrac{3}{4}T + g$. The condition implies $\tfrac{3}{4}T + g \le T - s$. ∎

With the default term, the clocks may differ by 7.5 s less $g$. For example, let the other clock
run 7 s ahead. It considers the lease free after 23 s. Work admitted at 22.4 s must then end within
0.6 s, and a tool call that checks every 0.1 s can do so.

## The choice of the margin

A larger margin tolerates a larger clock error. It also makes the owner stop sooner when the
database is unreachable. The owner first renews at $\tfrac{1}{3}T$, so it survives an outage
between that time and its stop:

| The owner stops at | Tolerated $s + g$ | Longest outage |
| --- | --- | --- |
| $\tfrac{2}{3}T$ | 10 s | 10 s |
| $\tfrac{3}{4}T$, chosen | 7.5 s | 12.5 s |
| $\tfrac{9}{10}T$ | 3 s | 17 s |

## Alternatives

**The conditional append alone.** Two machines could then both call the model and run tools, and
the store would refuse one of them afterwards. The history stays correct, and the side effects
happen twice.

**Waiting on the local clock.** Leader election in Kubernetes compares no clocks between machines.
A machine observes the current lease and waits a full term on its own clock, so $s$ disappears from
the condition.

A machine that starts fresh has observed nothing and always waits a full term, even if the owner
failed an hour ago. A session is opened far more often than a controller, so zeptos accepts the
dependence on clocks.

**A lock of the operating system.** On a single machine, the native program uses a file lock. The
system releases it when the process ends, so no clock takes part. It does not work across machines.

## Limits

**Side effects.** Past the margin, a tool can run on two machines at once. A tool that accepts the
number of the lease and rejects an old one would close this gap. Shell commands do not.

**Real clocks.** Nobody has measured the clock error of the machines that run zeptos.

**The database.** Both propositions rely on the store. A database that accepts two appends for the
same length breaks the first one.

## Evidence

Two simulations run the real code of the inbox on simulated machines: `inbox` on files and
`inbox_log` on a store.

**Files.** On 2026-11-21, the first simulation found two faults in released code. A sender that
crashed while it wrote a sequence number blocked every later sender. A sender could also report an
answered message as lost. Both faults remain as planted bugs.

**The margin.** On 2026-12-07, the second simulation gained tool calls that hold the lease. Two
planted faults each let two calls run at once. In one, the owner trusts itself after a pause. In
the other, it continues while the store is unreachable.

**Seeds.** On 2026-12-24, a faster sender changed which seeds catch the second fault, and none of
the first 200 did. The check now runs 1,000 seeds.

**Release of the lease.** On the same day, a load test ran 1,000 sessions in each round. In 4 of 12
rounds, a turn waited a full term of 30 s, because an owner had not released its lease. After the
repair, the slowest turn in 16 rounds took 3.7 s.

```sh
# Run both simulations, then require each planted fault to fail its simulation.
zig build sim -Dsim=inbox,inbox_log
zig build mutate -Dpackets=sim-inbox,sim-inbox_log -Dtla2tools="$TLA2TOOLS_JAR"
```
