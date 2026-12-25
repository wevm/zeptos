# 000. Kernel overview

**The kernel is a set of pure state machines that decide what an agent session does next.
A host is the program that does it.**

## Motivation

An agent session outlives the parts that run it. Its provider throttles, its tools change the
world, its process dies and its user changes devices. Each fault lands between a decision and the
effect that decision asked for, and a wrong guess there repeats a command or loses a prompt.

The same session must also run as a native process, inside a browser page, on a Worker and in a
phone application. Those places share no socket, file or process API. Logic tied to one of them
needs a second implementation for the next, with a second set of races.

## Design

### Decisions and effects

The **engine** composes the cores that one session needs. It opens no socket, reads no clock and
draws no entropy. It asks for an **operation**, and the **host** performs it and reports the
outcome. An **event** reports what happened to the application and needs no answer.

```text
 application
     |  send, steer, cancel, compact              events
     v                                              ^
+------------------------------ host -------------------------------+
| credentials   sockets   files   processes   timers   entropy      |
|                                                                   |
|   command(bytes)            +-----------+                         |
|   ------------------------> |           |  op(id, kind, payload)  |
|   complete(id, status, ..)  |  engine   | ----------------------> |
|   ------------------------> |           |  emit(event)            |
|   poll()                    |  7 cores  | ----------------------> |
|   ------------------------> +-----------+                         |
+-------------------------------------------------------------------+
     |                |                  |                 |
  provider          store              tools             hands
```

Three calls drive a session: `command` submits work, `complete` answers an operation and `poll`
runs until no progress is possible. With `open`, `close` and `allocate` they are the whole
[boundary](../../src/abi.zig). The host's two callbacks only queue, so the engine never reenters itself.

An operation carries an ID, and its answer names that ID. The host may answer in any order, except
that stores land in the order the engine sent them. An answer to an operation the engine cancelled
changes nothing.

### Pure cores

A **core** owns the decisions of one protocol. It is a state type $S$, an event type $E$, a plan
type $P$ and one total function:

$$
\mathit{step} : S \times E \to S \times P
$$

The caller reports an event, stores the new state and carries out the plan. A core never calls its
caller back. Its behavior is therefore the set of paths through a graph, which a model checker can
enumerate and a test can replay.

| Runs in | Cores |
| --- | --- |
| The engine | [turn](../001-turn/README.md), [tools](../002-tools/README.md), [retry](../003-retry/README.md), [queue](../004-queue/README.md), [compaction](../005-compaction/README.md), [journal](../006-journal/README.md), [cells](../007-cells/README.md) |
| The host, beside the engine | [inbox](../008-inbox/README.md), [follow](../009-follow/README.md), [tree](../010-tree/README.md), [hands](../011-hands/README.md), [delegate](../012-delegate/README.md), [login](../013-login/README.md), [providers](../014-providers/README.md) |

### One request, end to end

A **request** is one prompt with an ID. A **turn** is the work that answers it. The cores divide the
turn by question: whether to call the model, which tool may start, when to try again and what a
restart may assume.

```mermaid
sequenceDiagram
    participant A as Application
    participant E as Engine
    participant H as Host
    A->>E: send(request)
    Note over E: queue starts the request
    E->>H: store(model intent)
    H-->>E: durable
    E->>H: fetch(model call)
    H-->>E: reply with tool calls
    Note over E: tools orders the batch
    E->>H: store(tool intent)
    H-->>E: durable
    E->>H: tool(call)
    H-->>E: result
    E->>H: fetch(next model call)
    H-->>E: reply without tool calls
    Note over E: turn holds, then completes
    E->>A: result(request)
```

### What survives

| State | Holder | Survives |
| --- | --- | --- |
| Core state, open operations, streamed text | The engine's memory | Nothing. A crash discards it. |
| Requests, intents, outcomes, summaries | The [journal](../006-journal/README.md) | A crash of the process |
| Messages from other processes, the lease | The [inbox](../008-inbox/README.md) | A crash of either side |
| Unsent input, the copy of the log | Each [device](../009-follow/README.md) | A lost network |
| Kept replies of remote calls | The [hand](../011-hands/README.md) | A lost connection, not the hand's restart |

A restart opens a new engine and passes it the journal's records. The engine rebuilds the cores from
those records and continues the interrupted turn. It repeats a decision only when the record shows
that no effect could have followed.

### Bounds

Every buffer, queue and loop has a limit, and the limit has a typed error. A host sets the engine's
limits when it opens a session, and the [ABI golden](../../src/abi.golden) pins the defaults.

The defaults admit 64 tool calls per reply, 16 waiting requests, 500 model calls per turn and 32 MiB
per request.

## Laws and invariants

These rules hold for every chapter. Each chapter states its own as numbered laws.

- **Purity.** A core reads its state and its event, and nothing else. The [layering check](../../tools/tidy.zig) rejects a clock, a file or an entropy source under `src/core`.
- **Intent first.** A session with a journal stores an intent before each effect that a crash could leave half done.
- **No silent replay.** After a crash, an effect without a recorded outcome reads as unknown. The kernel reports it and never runs it again on its own.
- **One end.** Each request, call and attempt reaches one terminal state and stays there.
- **Cancellation.** A cancel stops new work at once. It neither undoes a completed effect nor claims that a running one stopped.
- **Progress.** Every chapter that promises an end names the answers it needs from the host. No core can make a host answer.

## Alternatives

An engine with callbacks for each effect would read more directly. It would also suspend inside a
callback. A suspended native stack cannot move to another process, and WebAssembly cannot suspend one
without a second scheduler. Explicit operations leave the pause in data.

One state machine for the whole session would avoid the composition. Its state graph would multiply
the graphs of its parts, and no checker could finish it. Separate cores keep each graph small, at
the price of checking their composition by simulation and recorded sessions.

A workflow service could own the journal and the retries. It would add a network dependency to a
session that otherwise needs one file. The [journal](../006-journal/README.md) keeps the same discipline
of intent and outcome inside the session's own store.

## Verification

Each chapter carries its evidence beside its text, and each kind of evidence covers a gap that the
others leave.

```text
README.md laws ---- names ----> tla/*.tla invariants
     |                               |
     |                          TLC checks every state within bounds
     |                               |
     |                               v
     |                          state graph
     |                               |
     |                          the lab walks src/core along every edge
     v                               |
planted bugs ---- must fail ---------+-----> scenario, replay or simulation
```

| Evidence | What it establishes | What it leaves open |
| --- | --- | --- |
| Model (`tla/`) | The laws hold in every state within the configured bounds | Larger bounds, and the code |
| [Lab](../../tests/labs) | The Zig core agrees with the model on every edge of the graph | The engine's use of the core |
| Trace check | The events the engine sent were behaviors of the model | Traces no run produced |
| [Simulation](../../src/sim) (`dst/` holds its planted bugs) | Real host code keeps the laws under seeded faults | Schedules outside the seeds |
| [Scenarios](../../tests/scenarios) and [replay](../../tests/replay) | The bindings send the same bytes and report the same events | Behavior no fixture reaches |
| Planted bugs | Each check can fail | Bugs no table lists |

The [traceability check](../../tools/trace.zig) fails when a law lacks an invariant, a planted bug
or a test that a host can run.

```sh
# Check every chapter's laws, models and labs, then the simulations.
zig build trace
zig build spec lab -Dtla2tools="$TLA2TOOLS_JAR" -Djava="$(command -v java)"
zig build sim
```

## References

- [Engine](../../src/engine.zig), [boundary](../../src/abi.zig) and [layers](../../AGENTS.md#layers)
- Hosts: [native](../../src/host/drive.zig), [TypeScript](../../bindings/ts/src/internal/Engine.ts) and [Swift](../../bindings/swift/Sources/Zeptos)

### Prior art

- [Sans-I/O protocol design](https://sans-io.readthedocs.io/how-to-sans-io.html) keeps a protocol's state machine free of sockets, which is the split between a core and its host.
- [Davis, Hirschhorn and Schvimer, eXtreme Modelling in Practice](https://arxiv.org/abs/2006.00915) generates tests from a TLA+ state graph, as each lab walks the graph of its model.
- [Cirstea et al., Validating Traces of Distributed Programs Against TLA+ Specifications](https://arxiv.org/abs/2404.16075) checks recorded runs against a specification, the opposite direction from the labs.
- [Newcombe et al., How Amazon Web Services Uses Formal Methods](https://dl.acm.org/doi/10.1145/2699417) reports which faults bounded model checking finds in protocols that tests had passed.

### Research

[Model graphs, recorded traces and planted bugs as evidence for one kernel](research/README.md)

[Specs](../README.md)
