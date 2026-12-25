# A state constraint hid the endless tool loop

How does a check show that a loop ends when each reply can ask for one more tool? The first model of
the turn could not. It accepted a loop that never ended, because the bound that kept the checker
finite also cut the evidence away.

The two models below run the same faulty core, which ignores its cap on model calls.

```text
Core with the cap removed, world calls a tool in every reply

First model: CONSTRAINT sent <= 8
  sent:  1 -> 2 -> .. -> 8 -> 9
                              |
                              x  TLC explores nothing past it
         no cycle in the graph -> "every turn ends" holds -> fault missed

Second model: sent saturates at MaxCalls + 1, which is 6
  sent:  1 -> 2 -> 3 -> 4 -> 5 -> 6 --+
                                 ^    |  tools, call, tools, call ..
                                 +----+
         a cycle that never ends -> "every turn ends" fails -> fault caught
```

## A finite graph needs a reason inside the design

The turn counts its model calls, and a count makes the state space infinite. A constraint is the
usual remedy: explore no state past a bound. Safety laws survive it, since a violation inside the
bound still shows.

A progress law does not. TLC looks for a cycle that the turn never leaves, and the constraint
removes the states that would close the cycle.

Saturation keeps the graph finite without removing behavior. The counter stops one past its cap. A
correct core never reaches that value. A faulty one reaches it and stays there, so its endless loop
becomes a finite cycle that TLC reports.

The change also asks a question of the design. The core had lost its cap twelve days earlier, because no
host set one. Once the modeled world could call tools in every reply, no fairness assumption could
rescue the progress law. The [call cap](../README.md#the-call-cap) is the answer.

## A hold costs one round trip and settles three questions

A turn could complete on the first reply without tool calls. The cost appears when a background
command ends during that reply. Its report then waits for a request that may never come.

Trace one request that starts a slow test run in the background.

```text
model    "Tests are running."            "2 tests failed."
            |                               ^
reply 1  no tool calls                   reply 2
            |                               |
turn     holding --- notice: exit 1 ---> calling ---> holding ---> completed
            ^                                             ^
host     command still busy, so the host waits        nothing left to report
```

The host answers the hold when a notice arrives or no background command runs. The turn needs no
knowledge of processes. Steers, enforcement and Stop hooks reuse the same point, so the order among
them is one table in the chapter rather than four special cases.

The hold makes the host part of the progress argument. A host that never answers holds the turn
open. The user can still cancel, and the native host stops a background command at its own limit.

## What would change the design

A provider that accepts a history with open tool calls would let the turn call the model early. L3
would then protect cost, not validity.

A journal that stored $s$ could bound a request across restarts. It would pay one more field per
record for a case that needs repeated crashes in one turn.

## Evidence

### The constraint and the lasso

`turn-mutation-unbounded-calls-live` removes the cap and checks only `CanFinish`. TLC reports the
cycle. The same fault passed when the model used `CONSTRAINT StateBound`. The second config,
`turn-mutation-unbounded-calls`, checks `BoundedCalls` and shows that the safety law alone also
rejects it.

```sh
# Both rows expect a violation. The build fails if TLC finds none.
zig build spec -Drows=turn-mutation-unbounded-calls,turn-mutation-unbounded-calls-live \
  -Dtla2tools="$TLA2TOOLS_JAR"
```

### The hook cap comes from a run

A hook that always blocks produced nine hook calls and nine model calls in Claude Code 2.1.337, driven
over its control protocol against [zeptos-mock](../../../tools/mock/README.md). The turn then ended.
The default of `CLAUDE_CODE_STOP_HOOK_BLOCK_CAP` is 8. The `hook-stop-cap` scenario replays that shape
on every binding.

### Structured output follows the same client

With `--json-schema`, Claude Code 2.1.325 offers a `StructuredOutput` tool. A valid call ended the turn
without another model call. An invalid call received the schema's errors, and the turn went on.
Without the call, the client sent one enforcement message and then ended.

### Faults that broke every run proved little

The first planted fault for L5 dropped every pending count, so any scenario with a tool failed.
`drop_pending_count` now drops the count only once the output arrived. It breaks one path, and only
`structured-output` reaches that path. A planted bug measures a check only when most runs survive it.
