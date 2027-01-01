# Verification of an agent kernel

zeptos keeps the decisions of an agent session in small state machines written in Zig. Each one has
a formal model, and a model checker tests the model against the rules of the design. This leaves a
question: what does a checked model establish about the program that ships?

This paper describes three checks that connect the model to the program. It states what each one
establishes, and which faults can still pass all of them.

## Introduction

A **core** is a state machine that owns the decisions of one protocol, such as a turn or a retry.
It performs no I/O. The **engine** combines the cores and exchanges operations with the program
that hosts it. A **law** is a rule that every run must obey.

Each core has a **model** in TLA+. The checker TLC explores every state that the model can reach
within chosen bounds, and reports any state that breaks a law. The model and the core are separate
texts, so one can be right while the other is wrong.

Three gaps follow. The core may differ from its model. The engine may use a correct core wrongly. A
check may pass because it could never fail. The diagram follows one step, the last tool result of a
turn, through all three artifacts:

```text
            model                 core                   engine
            Turn.tla              core/turn.zig          engine.zig

state       tools, 1 pending      tools, 1 pending       last call answered
step        ToolDone              step(tool_done)        reports the event
state       calling, 0 pending    calling, 0 pending     sends a request

            <------- lab ------->
            <------------------- trace check ------------------>

core sends with 1 pending        the lab fails at this edge
engine reports the result twice  the trace check fails at this record
```

## Agreement between a core and its model

With its counters bounded, a core has finitely many states. TLC writes the graph of all of them
while it checks the laws. An edge of the graph is one event in one state.

The **lab** reads this graph. For each edge, it drives the real core along the shortest path to the
edge's source and then applies the edge. It compares the core's state with the model's after each
step. The comparison covers the variables that both sides have.

**Proposition 1.** Suppose that the lab passes on every edge, and that the compared variables
determine how the core reacts to an event. Then the core agrees with the model after every sequence
of events that the graph contains.

*Proof.* By induction on the length of the sequence. The lab compares the initial states. Suppose
that the core agrees with the model in state $s$ after $n$ events, and let the next event lead to
$t$.

The lab also reached $s$, by its own path, and then compared this event. The compared variables
have the same values in both runs, so the core reacts in the same way. It therefore agrees with
$t$. ∎

The second assumption is a property of the comparison. The lab of the turn compares every field
that changes during a turn, so it holds there. Other labs add random walks, which would expose a
hidden field that changes a later step.

## Agreement between the engine and the model

The lab never runs the engine, and an engine can drive a correct core into a wrong session. For
example, it can report two events in the wrong order. The **trace check** covers this gap.

A special build of the engine records every event that it sends to a core. TLC then searches the
model for a run that matches the record.

A record without a match has one of two causes. The engine broke the rules of the core, or the
model lacks something that the engine may do.

This check covers recorded runs only. The lab covers every edge, but only the core. The two checks
therefore complement each other.

## Planted faults

A check that cannot fail establishes nothing. Each law therefore names a fault for the model and
one for the code. The fault in the model must break the law. The fault in the code must fail the
lab, and also a test through a real host if one can reach it.

The choice of fault matters. A fault that breaks every run fails any test, and shows little about
the one that caught it. A useful fault breaks a single path. If the test fails, then it both
reaches that path and inspects its result.

## Alternatives

**Tests alone.** Tests need no second language, and they run the shipped program. They cover the
schedules that somebody chose. The model covers every schedule within its bounds, including the
unusual ones where concurrency faults occur.

**Code generated from the model.** Generation would remove the gap between model and core. The
generated code would need its own review for speed and memory, and the generator would join the
trusted parts.

**One proof about the Zig code.** Such a proof would have no bounds. The project has no tool that
proves properties of Zig code. The [turn proof](../../001-turn/README.md#verification) therefore
covers a copy of the core in Lean, and a differential test compares the two.

## Limits

**Several cores at once.** Each model covers one core and simplifies its neighbors. Simulations run
the real code of several cores together, but only over sampled schedules. A fault that needs a rare
schedule across two cores can pass every check.

**Bounds.** Proposition 1 covers the graph that TLC wrote. A larger bound costs memory: the largest
walk, of the journal, reads a graph of 1.2 GB and peaks at 2.5 GB. Pull requests therefore walk
small graphs, and the main branch walks the deep ones.

**The platform.** The hosts trust the operating system. A disk that confirms a write and then loses
it breaks the journal, and no model describes such a disk.

## Evidence

### Trace checks

The first run of the trace check covered every scenario and 300 seeds of the engine simulation, on
2026-12-07. It ended with 992 accepted traces of the compaction core and 613 of the turn core.
Three disagreements came first:

- The compaction model had no step for a cancel or a failure during a call. The model gained one.
- The engine reported a model switch before the prompt had joined history. It now reports the
  switch afterwards.
- The engine reported a failure to a turn that had never started. It now skips that report.

[Three planted faults](../../../tests/traces/mutations.json) in the engine serve as controls. The
labs and the scenarios accept all three, and the trace check rejects each one.

```sh
# Record the traces, check them, then plant the engine faults.
zig build traces -Dtla2tools="$TLA2TOOLS_JAR"
zig build mutants -Dpackets=traces -Dtla2tools="$TLA2TOOLS_JAR"
```

### Time in simulations

The simulated I/O layer charged no time for a file call, so two simulated processes never
overlapped inside one. The [login simulation](../../../bindings/zig/sim/login.zig) missed a planted fault
for that reason. A random delay on file calls made the overlap possible, and the simulation then
caught the fault.

### Replaced faults

A review on 2026-12-07 found six planted faults that broke every run of their core. Each
replacement breaks one path, and both its lab and its named test catch it. The
[turn paper](../../001-turn/research/README.md#planted-faults) describes one of them.
