# 002. Tool calls

**A reply's tool calls run in batches.
Every call reaches one outcome, and the outcomes return to the model together, in call order.**

## Motivation

One reply can ask for many tool calls. The provider accepts the next request only when it holds a
result for each of them. A failed, denied or interrupted call therefore still needs a result.

The calls also act on one workspace. Two commands can touch the same file, and the engine cannot
read that from their text. Two reads never conflict, and a model often asks for several at once.
The user may have to approve a call before it acts.

A cancel must take effect at once, although it cannot undo a command or establish where one stopped.

## Design

### Calls, batches and permits

A reply holds $n$ calls in the order the model wrote them, with $1 \le n \le 64$ by default. The
[core](../../src/core/tools/tools.blood) keeps two things for each call besides two fixed flags: its
**phase** and, at the end, its **outcome**.

- A **batch** is a run of consecutive calls that may overlap.
- A **permit** is the host's answer to whether a call may run.
- A **gated** call asks for a permit first. The flag never changes during the reply.
- A **safe** call only reads: its tool's effect class is `none`. Its flag never changes either.

The flags fix the batches. By default, consecutive safe calls are one batch, and every other call is
a batch alone. With the session's `parallel` flag on, the whole reply is one batch, commands and
edits included.

`Read` and a host's tool that declares `none` are safe. Bash and `exec_command` are not, whatever
their command.

```mermaid
stateDiagram-v2
    [*] --> waiting
    waiting --> permitting: batch starts, gated
    waiting --> running: batch starts, not gated
    permitting --> running: allowed
    permitting --> done: denied
    running --> done: ok or failed
    waiting --> done: cancel, interrupted
    permitting --> done: cancel, interrupted
    running --> done: cancel, interrupted
```

The core accepts four events: `start`, a permit's answer, a call's report and `cancel`. Its **plan**
names the calls that left `waiting`, the call that received its permit and whether the reply
finished. A second report for a call and a report after a cancel change nothing.

### Three orders

Calls start in one order, end in another and report in the first.

```text
calls 1, 2 and 3 in one reply, and call 2 is gated

parallel off   1  |== run ==|
               2            |- permit -|== run ==|
               3                                 |== run ==|

parallel off,  1  |== run ==|
1 and 2 safe   2  |== run ==|
               3            |== run ==|

parallel on    1  |== run ==|
               2  |- permit -|== run ==|
               3  |== run ==|

parallel on    1  |== run ==|
with a journal 2  |- permit -|== run ==|
               3  |  held    |== run ==|

each time, when the last call is done: results 1, 2, 3 in one message
```

The next batch starts when every call of the current one is done. The reply finishes when no batch
is left. The [engine](../../src/engine) keeps each result at its call's position, so the message
holds them in call order. It emits `tool.call` when a call starts and `tool.result` when it ends.

The last row shows what the [journal](../006-journal/README.md) adds. Its records of one batch must
begin in call order. A call that waits for a permit thus holds back every later call of its batch,
gated or not. The core has already admitted those calls, and only their dispatch waits in `pump`.

### Gates

The session's permission mode decides which calls are gated. `bypass`, the default, gates none.
`ask` gates every tool whose effect class is `external` or `idempotent`, and leaves `none` alone. A
tool that the harness does not define counts as `external`.

PreToolUse hooks gate every call that the host runs. The hook then answers in
the permit's place. It may deny the call, allow it, or pass it to the host as an ordinary permit. A
hook that asks for a permit in `bypass` mode denies the call.

### Outcomes

| Outcome | Result the model reads | Status in `tool.result` |
| --- | --- | --- |
| `ok` | The tool's answer | `completed` |
| `failed` | The tool's answer, marked as an error | `failed` |
| `denied` | The reason, or `The user denied this tool call.` | `failed` |
| `interrupted` | `This tool call was interrupted, so its outcome is unknown. Check what it did before you run it again.` | `cancelled` |

A failed or denied call ends only itself. The calls after it still run, since the model reads every
result before it decides again.

A reply with more than `Limits.tool_calls` calls, 64 by default, fails the turn before any call
starts. So do results past `Limits.result_bytes`, 8 MiB across the reply, once they arrive.

A reply that ends for another reason than its calls, such as the output limit, fails the turn and
runs none of them. Every complete call still receives a result, `This tool call did not run, since
the reply that asked for it ended early.` A provider refuses a request that leaves a call without
one. For the same reason, a turn that fails during a batch first interrupts its open calls.

### Cancellation

A cancel moves every call that is not done to `interrupted` and finishes the reply in the same step.
The core waits for nobody. The engine sends the host a `cancel` operation for each call with an open
operation, and it drops an answer that arrives later.

A call that still waited has done nothing, and it receives the same text. The error is on the safe
side: the model may check a call that never ran, and never assumes that a running one stopped.

A call whose tool already answered keeps that result, although its PostToolUse hooks still run. The
engine then takes the result without what the hooks would add.

A crash is different. No core survives it, and the [journal](../006-journal/README.md) decides which
calls read as interrupted.

### Slots and deadlines

The core admits a whole batch, and the host runs at most $m = 16$ calls of it at once. A later call
starts when an earlier one ends. The core needs an answer to each call and each permit, so the hosts
set deadlines.

| Host | Overlaps | A call ends by | A permit ends by |
| --- | --- | --- | --- |
| [TypeScript](../../bindings/ts/src/internal/Engine.ts), [Swift](../../bindings/swift/Sources/Zeptos/Engine.swift) | Every call | `toolMs`, 900 s, then an error. A tool that waits has no deadline | `permitMs`, 1,800 s, then denied |
| [Native loop](../../bindings/zig/host/drive.zig) | Bash commands and calls on a hand | The command's timeout, 120 s by default and 600 s at most. An MCP call ends by 900 s. | Denied at once, since nobody can answer |
| Zig SDK | Bash commands, calls on a hand, and tools that wait | As the native loop. A plugin's own tool has no deadline. | No deadline: `permit` is a Zig call |

A Zig program cannot stop its own function from outside, so an application on the Zig SDK must
return from its tools and permits.

A tool that **waits** (`Tool.waits`) declares that its call lasts until its work ends, as a clone does. A
host runs the call beside the session, so a cancel, a new prompt and the lease's renewal go on. A cancel
stops the call. The bounds below hold for a round without such a call.

The other two rows bound a tool round. Let every call end within $D$ and every permit within $P$.
One call at a time takes at most

$$
W_{\text{one}} \le n\thinspace(P + D) .
$$

In one batch, every permit is answered by $P$. After that, while a call waits for a slot, all $m$
slots are busy, and each ends a call within $D$. So each further $D$ ends at least $m$ calls, or no
call waits any more:

$$
W_{\text{batch}} \le P + \left\lceil \frac{n}{m} \right\rceil D .
$$

With $n = 64$ and the TypeScript defaults, that is 172,800 s against
$1{,}800 + 4 \cdot 900 = 5{,}400$ s. Both leave out hooks and
[Code Mode cells](../007-cells/README.md), which have their own limits.

## Laws and invariants

`T` names the laws of **tool calls**. T1 to T6 are state invariants. T3, T4 and T5 read history
variables that count permits, runs and starts after a cancel. T7 promises progress.

- **T1. Batches run in order: a call starts only when every call of every earlier batch is `done`.** Inv `BatchesInOrder`. Mutation `spec:start_next_batch_early`, `code:start_next_batch_early`. Test `scenario:bash-parallel-order`.
- **T2. With `parallel` off a call that is not safe runs alone: while it runs, no other call holds the `permitting` or `running` phase.** Inv `UnsafeRunsAlone`. Mutation `spec:unsafe_in_batch`, `code:unsafe_joins_batch`, `code:safe_batch_starts_unsafe`. Test `scenario:read-batches`.
- **T3. A gated call runs only after an allowed permit, and a denied call never runs.** Inv `PermitBeforeRun`. Mutation `spec:run_without_permit`, `code:skip_permit`. Test `scenario:tool-ask-denied`.
- **T4. The engine permits each call at most once and runs each call at most once.** Inv `AtMostOnce`. Mutation `spec:run_twice`, `code:rerun_on_duplicate_report`. Test `lab:tools`.
- **T5. After cancel nothing new starts, and every call that had not finished ends as interrupted.** Inv `NothingStartsAfterCancel`. Mutation `spec:start_after_cancel`, `code:start_after_cancel`. Test `scenario:cancel-sequential`.
- **T6. The reply finishes exactly once, and only when every call is `done`.** Inv `FinishedIffAllDone`. Mutation `spec:finish_early`, `code:finish_with_running_call`. Test `scenario:bash-parallel-order`.
- **T7. Every reply finishes.** Property `EventuallyFinished` under weak fairness of the host's answers. Mutation `spec:lost_permit_answer`, `code:drop_permit_on_allow`. Test `scenario:tool-ask-allowed`.

T7 assumes weak fairness: the engine starts the reply, and the host answers each permit and each
call that stays open. The deadlines above supply those answers, except for a permit or plugin tool
on the Zig SDK. A cancel finishes the reply without them.

## Alternatives

**One flag per session, and no difference between tools.** That is one rule, and the engine had it
until December 2026. Several reads in one reply then waited for each other, although no order of them
changes a result. The effect class already names the tools that only read, so the safe flag asks a
host for nothing new.

**Run a safe call beside commands too.** Codex CLI does so for tools marked parallel until one that
is not takes the lock. A read next to a command that writes the same file would return either
version. Batches keep the order the model wrote.

**Infer conflicts from the inputs.** Two reads could then overlap and two writes to one file could
not. A shell command names its files through variables, globs and other programs. A wrong guess
corrupts a file without a sign, so the engine makes none.

**Wait for running calls at a cancel.** Each result would then be the real one. A command that
ignores its signal would keep the cancelled turn open and block the next one.

**Stop the batch at the first failure.** A failed test run can be the answer the model wanted. The
provider also requires a result for the calls that never ran. The engine runs them and lets the
model judge.

## Verification

[Tools.tla](tla/Tools.tla) models one reply, every choice of `parallel` and every choice of gated
and safe calls. With `parallel` on, the safe flags change nothing, so the initial states cover the
$2^N (2^N + 1)$ shapes of a reply with $N$ calls that differ.

The history counters saturate at 2, one past the bound of T4. The graph is therefore finite without
a constraint that could hide a violation of T7.

| Config | Bounds | Result |
| --- | --- | --- |
| `tools` | 3 calls | 4,707 states, no violation |
| `tools-big` | 4 calls | 49,551 states, no violation |
| `tools-deep` | 5 calls | 516,555 states, no violation |

The world may answer a permit again after its call ran, was denied or ended, and the core ignores it.
Eight planted faults in the model each violate their law. The [lab](../../tests/labs/tools/walk.blood)
walks the core along every edge of the `tools` graph, then along 1,000 random walks. It rebuilds the
counts of permits and runs from the plans, so a plan that starts a call twice fails even when the
phases agree.

Nine planted faults in the core fail the lab, and seven also fail the scenario that the law names. No
host reaches the other two, a call that runs again after a second report and a call that takes a
second permit answer. The engine drops both answers before they reach the core.

[Tools.lean](lean/Tools.lean) proves T1 to T7 for every number of calls and every order of answers,
late and repeated ones included. T7 becomes a count: a reply with $n$ calls accepts at most $2n + 1$
events that change it, and an unfinished reply always waits for one. A host that keeps answering
therefore finishes every reply.

The proof speaks about a Lean copy of `step`. The
[differential lab](../../tests/labs/tools/model.blood) gives every sequence of 4 events for a
reply of one call and of 3 for two calls, and 4,000 seeded runs with up to 64 calls, to the copy and
to the core. It requires equal plans and states over 171,808 cases. Twelve planted faults in the copy each break a proof.

The [engine simulation](../../bindings/zig/sim/engine.zig) reports one tool call in 20 twice and leaves one
call, permit or hold in 25 without an answer. It fails if a cancel does not release that operation.
The [differential cases](../../tests/differential/cases.json) `deadline-tool`, `deadline-permit` and
`tool-wide-cancel` compare deadlines and the 16 slots between TypeScript and Swift.

The model leaves out:

- The slots, the deadlines and the journal's order. The host and [chapter 006](../006-journal/README.md) own them.
- The result's text and the 8 MiB limit. The [scenarios](../../tests/scenarios/scenarios.json) compare the text on every binding.
- More than five calls in one reply, which the proof covers.

No fixture leaves an MCP call open on the native host, so no test covers its deadline there.

```sh
# Model-check the chapter, walk its lab, check its laws and plant its bugs.
zig build spec lab trace mutate -Dpackets=tools -Dtla2tools="$TLA2TOOLS_JAR"

# Add the row with five calls.
zig build spec -Dfull -Dpackets=tools -Dtla2tools="$TLA2TOOLS_JAR"

# Check the Lean proof, compare its model with the core and plant bugs in both.
zig build proofs -Dpackets=tools -Dlean="$LEAN"

# Run each planted bug against the scenario its law names.
zig build mutants -Dpackets=tools

# Run the engine against late, repeated and missing answers.
zig build sim -Dsim=engine
```

## References

- [Core](../../src/core/tools/tools.blood): `Call`, `Reply`, `Event`, `Plan`, `step`
- [Engine](../../src/engine): `run_tools`, `carry_out`, `pump`, `tools_finished`
- [Turns](../001-turn/README.md), [journal](../006-journal/README.md), [Code Mode cells](../007-cells/README.md) and [remote hands](../011-hands/README.md)
- [Model verdicts](tla/check.tsv), planted bugs [in the core](tla/mutations.json) and [in the proof](lean/mutations.json)

jxom approved T1 to T7 on 2026-11-18, dropped a per-call flag from T2 on 2026-11-25, and asked for
one again on 2026-12-25, for tools that only read. A change to a law reopens its model, its code
and its planted bugs.

### Prior art

- [Claude, Parallel tool use](https://platform.claude.com/docs/en/agents-and-tools/tool-use/parallel-tool-use) prescribes no execution order, and requires one result per call, all in the next user message.
- [Codex CLI, `parallel.rs`](https://github.com/openai/codex/blob/rust-v0.174.0/codex-rs/core/src/tools/parallel.rs) lets tools marked parallel share a lock that every other tool takes alone. It is the second alternative above.
- [Claude Code, Permissions](https://code.claude.com/docs/en/permissions) asks before commands and file changes and not before reads. The `ask` mode draws the same line with effect classes.
- [Model Context Protocol, Tools](https://modelcontextprotocol.io/specification/2025-06-18/server/tools) asks clients to confirm sensitive operations and to set timeouts for tool calls, which are the permit and the deadline here.

### Research

[Parallel tool calls with a durable record](research/README.md)

[Specs](../README.md)
