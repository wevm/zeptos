# Cutting a conversation history for a summary

A model reads a limited amount of text, and a long conversation outgrows that limit. At that point
zeptos replaces the older part of the history with a summary. The cut between the two parts must
not separate a tool call from its result, since a provider refuses such a history.

This paper describes where the cut lies and why it is safe there. It also shows how two parts of
the engine that count the history in different units would move the cut to a wrong place.

## Introduction

The **history** is the list of messages that each request sends to the model. The **context
window** is the most text that the model accepts, measured in tokens. **Compaction** replaces the
start of the history with a summary and keeps the rest unchanged.

The engine stores the history as a list of **segments**. A prompt is one segment, and so is a
reply. All tool results that answer one reply share a segment. The **round** is the last reply with
everything after it.

A state machine, the **core**, decides when to compact and where to cut. It holds only the number
of segments, and the engine holds the segments. The diagram shows a history whose first reply asked
for two tool calls, `a` and `b`:

```text
segment   0         1               2                 3
          [prompt]  [reply: a, b]   [results: a, b] | [reply 2]  [results 2]
           \__________ summarized ______________/   |  \____ the round ___/
                                                  cut = 3

next request   [summary]  [reply 2]  [results 2]
```

## The position of the cut

The cut lies directly before the round. The summary covers every earlier segment, and the round
stays as it is. The model therefore keeps its most recent work in full.

**Proposition 1.** Suppose that every tool call before the round has its result. Then the request
for the summary and the request after the compaction each hold a tool call together with its
result.

*Proof.* The results of a reply form the segment that follows the tool calls. They join the history
before the next reply does. For a reply before the round, both segments therefore lie before the
cut. For the last reply, both lie after it. ∎

The assumption holds because the turn sends no model call while a tool call is open. The core
starts an automatic compaction only at such a point.

## Agreement on the number of segments

The proof uses the engine's list. The core holds only a count, so the count must agree with the
list. Suppose instead that the core adds one for each tool result. Let the replies before the cut
have
$n_1, \dots, n_k$ tool calls, each at least one. The core then exceeds the list by

$$
\sum_{i=1}^{k} (n_i - 1) .
$$

The excess is zero as long as every reply has a single call. In the diagram it is one, so the cut
moves from 3 to 4. The summary request then ends with reply 2, whose calls have no results, and the
provider refuses it.

The error can also have the other sign. If the engine adds a segment without a report to the core,
such as the text of a hook, then the core falls behind.

zeptos avoids both errors in three ways. The core adds one when the last result of a batch arrives.
The engine reports each other segment that it adds. It also asserts at every cut that both lengths
agree.

## The size of the summary

A summary can be longer than the text that it replaces. The generic summary repeats every prompt
and every final reply. For one short prompt and one short answer, its headings alone exceed the
original.

This matters after a refusal. If the provider refused a request for its size, a larger one has
little chance.

The engine estimates the tokens of both texts as a quarter of their characters. It
accepts a summary only if its estimate is smaller. Two kinds are exempt: a summary that the
provider wrote, and one that a change of model requires.

The request outside the summarized part is equal in both cases. A summary that passes the rule
therefore always lowers the estimate of the next request. The estimate is rough, but the same rule
measures both sides.

## Alternatives

**A cut by token budget.** Codex CLI keeps the newest prompts up to a budget and drops the current
round. The request is shorter. The model may then repeat tool calls whose results it lost.

**Exact token counts.** A tokenizer for each model would replace the estimate. It adds a large
table for every model family, and providers change their tokenizers without notice.

**A shared list.** The core could own the segments, and no count could disagree. The core would
then hold text and allocate memory, which its small fixed state avoids.

## Limits

**Large rounds.** The round stays word for word. A single tool result near the size of the window
leaves nothing useful to cut. A limit on one result belongs to the
[tools](../../002-tools/README.md).

**Text in other scripts.** A quarter of a token per character is a poor estimate for some
languages. A summary in another script than its source can be accepted or refused wrongly.

**Quality.** No check covers whether the summary holds what the model needs.

## Evidence

### Batches of several calls

The engine once counted each tool result, as in the example above. On 2026-12-06, runs with one
batch before the cut showed the effect:

| Calls in the batch | Result |
| --- | --- |
| 1 | The turn completes |
| 2 | The mock provider refuses the summary request |
| 5 | The cut passes the end of the history, and an assertion stops the program |

The scenario `compact-after-batch` now covers two calls. The planted fault `count_each_result`
restores the old count and fails it.

```sh
# Two calls in one batch, then a compaction that cuts after them.
zig build scenarios -Dscenario=compact-after-batch
```

### Recorded traces

The model of the core and the test of the core both used the core's own count, so neither found the
error. The
[trace check](../../000-overview/research/README.md#agreement-between-the-engine-and-the-model)
compares the engine's list with the count at every event.

On 2026-12-07, it rejected nine recorded sessions before the repair and none after it. It then
accepted 1,006 traces with 9,567 records. As a control, a planted fault leaves one notice
uncounted. All 175 scenarios of that date passed with it, and two traces failed.

```sh
# Accept every recorded session, or report the first record that no behavior explains.
zig build traces -Dpackets=compaction -Dtla2tools="$TLA2TOOLS_JAR"
```

### A summary that does not shrink

The scenario `generic-overflow` refuses the second request of a short session. The turn fails with
the reason `the summary is no smaller than the history it replaces`. The planted fault
`always_shrinks` removes the comparison and fails the scenario.
