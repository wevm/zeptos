# A history cut in the wrong unit

A model asks for two shell commands in one reply. The turn later crosses its threshold, and the
engine asks for a summary of the messages before the cut. The provider refuses with a status 400,
since that request ends in a tool call without a result.

The core counted messages, and the engine indexed segments. Each number was right in its own unit.
The diagram follows one cut through both counts.

```text
one prompt, a reply with 2 calls, then a reply that starts the round

engine's segments   [prompt] [reply: a, b] [results a, b] | [reply 2]
index                  0           1              2       |     3
                                                      true cut = 3

core that counts each result
  prompt 1 + reply 1 + result a 1 + result b 1  = cut 4
  summary request: segments 0 to 3, so it ends in reply 2
  the call of reply 2 has no result there       -> refused

core that counts each segment
  prompt 1 + reply 1 + results 1                = cut 3
  summary request: segments 0 to 2              -> accepted
  next request: [summary] [reply 2] [results 2] -> accepted
```

## One call hides the error

The two counts agree while every reply carries one call. Each further call in a batch moves the core
ahead by one, so a short example never shows the error. Notices and hook texts moved the engine
ahead instead, since the core received no event for them.

Both sides had passed their checks. The model used messages for everything, and the lab rebuilt
history from the core's plans in the same unit. Neither contained the engine's list. A check that
uses the core's own vocabulary cannot find a wrong translation into it.

The repair has three parts. The core adds one to its length when the last result of a batch arrives.
The engine reports every other segment that it appends. It also asserts at each boundary that both
lengths agree.

## A trace carries the missing unit

An assertion guards the places that someone thought of. The trace check covers the rest. The engine
records each event with the true number of segments and the plan it received. A specification then
asks whether the sequence is a behavior of the model with those lengths.

This reverses the direction of the lab. The lab asks if the core follows the model. The trace asks if
the engine follows the core. A segment that the engine adds without a report leaves the core one
short, and the next record contradicts the model.

## A summary can be too long

A correct cut can still fail to help. The generic summary repeats every prompt and final reply word
for word, and adds headings and notes. If the cut covers one prompt and one short answer, the result
is longer than the original.

After a refusal, the request with that summary would be no smaller than the one refused. The size
rule compares the two estimates first. A recovery then fails with a reason that names the cause, and
saves a call that had little chance.

Both sides use the same guess of four characters per token, so its error mostly cancels. A summary in
another script than its source can still be misjudged.

## What would change the design

A provider that reports the tokens of each message would replace the estimate in the size rule. One
that accepts a call without its result would allow any cut.

zeptos keeps the current round word for word. One result near the size of the window therefore leaves
nothing useful to cut. A rule that shortens a single result belongs to
the [tools](../../002-tools/README.md).

## Evidence

### The failure by batch size

Runs on 2026-12-06 used one batch before the reply that made a compaction due. With one call the
turn completed. With two, the mock provider refused the summary request, since a call had no result.

With five, the cut passed the end of history, and an assertion stopped the native process. The
WebAssembly build has no assertions, and it sliced past the end.

The scenario `compact-after-batch` now holds the case with two calls. Its estimate is 170,047 against
a threshold of 167,000. The summary request has five messages, and the request after it has three.
The planted fault `count_each_result` restores the old count and fails it.

```sh
# Two calls in one batch, then a compaction that cuts after them.
zig build scenarios -Dscenario=compact-after-batch
```

### The traces

On 2026-12-07 the trace check rejected nine recorded sessions of the engine before the repair and
none after it. It then accepted 1,006 traces with 9,567 records, from 186 scenarios and 300 seeds of
the engine simulation.

As a control, one planted fault leaves a notice uncounted. All 175 scenarios of that date passed with
it, and two traces failed.

```sh
# Accept every recorded session, or report the first record that no behavior explains.
zig build traces -Dpackets=compaction -Dtla2tools="$TLA2TOOLS_JAR"
```

The traces cover only what the scenarios and seeds reach. They compare the shape of history and its
cut, and neither text nor the size rule.

### The summary that cannot shrink

`generic-overflow` refuses the second request of a short session. Before the size rule the engine
committed the summary and sent a request that was no smaller. Now the turn fails with the reason
`the summary is no smaller than the history it replaces`. The planted fault `always_shrinks` removes
the rule and fails the scenario.
