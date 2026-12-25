# Model graphs, recorded traces and planted bugs as evidence for one kernel

A model can satisfy every law while the code does something else. The code can follow the model while
the engine sends it events the model never admits. A test can pass because it checks nothing. Which
evidence closes each of these gaps, and what remains open after all of it?

One transition shows the three questions. A model call replied with one tool call, and that call now
reports.

```text
            model                 core                   engine
            Turn.tla              core/turn.zig          engine.zig

state       tools, pending 1      .tools, pending 1      call answered
               |                     |                      |
step        ToolDone              step(tool_done)        records the event
               |                     |                      |
state       calling, pending 0    .calling, pending 0    sends a fetch

lab         model -----------> core      walks each edge, compares states
trace                 model <--------------- engine   accepts each record

wrong core: sends with pending 1  ->  the lab stops at this edge
wrong engine: reports a result twice  ->  the trace has no matching edge
```

## Check the graph, not samples of it

A core is a finite graph once its counters have bounds. TLC writes that graph while it checks the
laws. The lab replays the shortest path to each edge, applies the edge to the Zig core and compares
the two states. No schedule inside the bounds is left to chance.

The comparison needs a mapping from the core's fields to the model's variables. Some variables have no
counterpart, such as a flag that records whether a send followed a cancel. The laws read those. The
mapping therefore states which part of the model the code implements.

The lab costs memory in proportion to the graph. The largest journal walk reads 1.2 GB and peaks at
2.5 GB. A wider bound soon pays more for less, so the gate walks small graphs, and the main
branch walks the deep ones.

## Ask the engine for its trace

The lab never runs the engine. An engine that reports events in the wrong order can drive a correct
core into a wrong session. A trace build records each step, and TLC then searches for a path through
the model that matches the record.

This check rejects in both directions. A record without a path means that the engine broke the
contract or that the model omits something the engine may do. The first runs found both.

## Plant the fault before trusting the check

Every law names a fault in the model and a fault in the code. The model's fault shows that the
invariant can fail. The code's fault must fail the lab, and then a test that drives a real host.

A fault that breaks every run is worthless here, since any test catches it. The useful fault breaks
one path. It shows that some test walks that path and looks at the result.

## What stays open

No single model covers two cores. The journal's model abstracts the turn to a list of steps, and the
inbox's model abstracts the journal to one append.

The simulations run the real code of several cores together, over sampled schedules rather than all
of them. A fault that needs an unusual schedule across two cores can escape every check here.

The hosts also trust their platform. A file system that reports a sync it did not finish breaks the
journal, and no model describes one. A composed model of two cores is worth its cost once a fault
reaches a release through the gap between them.

## Evidence

### Trace validation found gaps in both artifacts

The first trace runs recorded every scenario and 300 seeds of the engine simulation, on 2026-12-07.
They ended with 992 accepted compaction traces and 613 accepted turn traces. Three disagreements
came first:

- The compaction model had no step for a cancel or a failure during a call. The model gained `Stop`.
- The engine reported a model switch to the compaction core after the prompt had joined history. The report now comes first.
- The engine reported a failure to a turn core that had never started. The engine now skips it.

[Three planted engine bugs](../../../tests/traces/mutations.json) fail only the trace check. The labs and
the scenarios accept them.

```sh
# Record the traces, check them, then plant the engine bugs.
zig build traces -Dtla2tools="$TLA2TOOLS_JAR"
zig build mutants -Dpackets=traces -Dtla2tools="$TLA2TOOLS_JAR"
```

### A simulation needs a clock that can stop

The simulated `std.Io` charges no time for a file call. Two processes therefore never overlapped inside
one, and the [login simulation](../../../src/sim/login.zig) missed a login that a process saved in
place. A seeded stall on file calls made the overlap reachable, and the planted bug then failed.

### Faults that broke every run

A review on 2026-12-07 replaced six planted bugs that broke every run of their core. Each replacement
breaks one path, and both its lab and its named test catch it. The [turn paper](../../001-turn/research/README.md#faults-that-broke-every-run-proved-little)
shows one of them.
