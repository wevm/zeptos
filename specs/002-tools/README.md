# tools

This core runs one reply's tool calls. It decides which calls may start, when to ask for a permit, what cancel does, and when the results go back to the model. `src/core/tools.zig` is the pure `step`, and `Tools.tla` is its model. The `turn` core reads the whole reply as one `tool_done` per call.

Status: approved by jxom on {{date:2026-11-18}}. A machine check covers each law, and a change to a law reopens its spec, code, and mutations.

## How a reply's calls run

The engine splits a reply's calls, in order, into batches. With the session's `parallel` flag on the whole reply is one batch, and with it off each call forms its own batch. The oracle also lets consecutive tools of a parallel-safe set share a batch, and zeptos's set is empty.

Batches run one after another, and the calls of a batch run together. The engine stores each result at its call's position, so the results go back in call order whatever order they finish in.

On cancel no new batch starts, and every call without a result receives a result with the text `This tool call was interrupted, so its outcome is unknown. Check what it did before you run it again.` Effect classes are `external`, `idempotent`, and `none`.

A call whose tool needs permission asks the host with a `permit` operation before it runs, and a denied call never runs.

## The state, which the model and the code share

A reply has `n` calls, `1 <= n <= max_calls`. Each call has a fixed flag and a phase:

- `gated`: the tool needs a permit.
- `phase`: `waiting`, `permitting`, `running`, or `done`.
- `outcome`, once `done`: `ok`, `failed`, `denied`, or `interrupted`.

The reply has `cancelled`, a flag, and `finished`, set once when every call reaches `done`. Events are `start`, `permitted(i, allowed)`, `ran(i, ok)`, and `cancel`. A plan lists the calls to permit and the calls to run, each at most once, and reports when the reply finished.

A call is shareable when `parallel` is on, and then the whole reply is one batch. A call that is not shareable is a batch alone. On {{date:2026-11-25}} jxom dropped the per-call `safe` flag, which the engine always set false.

## Laws

- **T1. Batches run in order: a call starts only when every call of every earlier batch is `done`.** Inv `BatchesInOrder`. Mutation `spec:start_next_batch_early`, `code:start_next_batch_early`. Test `scenario:bash-parallel-order`.
- **T2. With `parallel` off a call runs alone: while it runs, no other call holds the `permitting` or `running` phase.** Inv `UnsafeRunsAlone`. Mutation `spec:unsafe_in_batch`, `code:unsafe_joins_batch`. Test `scenario:generic-tools`.
- **T3. A gated call runs only after an allowed permit, and a denied call never runs.** Inv `PermitBeforeRun`. Mutation `spec:run_without_permit`, `code:skip_permit`. Test `scenario:tool-ask-denied`.
- **T4. The engine permits each call at most once and runs each call at most once.** Inv `AtMostOnce`. Mutation `spec:run_twice`, `code:rerun_on_duplicate_report`. Test `lab:tools`.
- **T5. After cancel nothing new starts, and every call that had not finished ends as interrupted.** Inv `NothingStartsAfterCancel`. Mutation `spec:start_after_cancel`, `code:start_after_cancel`. Test `scenario:cancel-sequential`.
- **T6. The reply finishes exactly once, and only when every call is `done`.** Inv `FinishedIffAllDone`. Mutation `spec:finish_early`, `code:finish_with_running_call`. Test `scenario:bash-parallel-order`.
- **T7. Every reply finishes.** Property `EventuallyFinished` under weak fairness of the host's answers. Mutation `spec:lost_permit_answer`, `code:drop_permit_on_allow`. Test `scenario:tool-ask-allowed`.

## What the host and the engine do with it

- The engine emits `tool.call` when a call starts running and `tool.result` when it finishes. It writes one `tool_result` block per call, in call order, in the next user message.
- Cancel finishes the reply at once, and a `running` call that reports after cancel keeps its `interrupted` outcome. The engine does not wait for them, so a stuck tool cannot hold a cancelled run open. The host receives a `cancel` operation for each call that still runs.
- With the journal on, a call waiting for its permit holds back the calls after it in its batch, ungated ones too, since journal steps keep call order (`pump` in `src/engine.zig`, `specs/006-journal` J9). The core admits those calls, and only their start waits. So a slow permit delays the calls behind it, and the host's permit deadline bounds that delay.
- T7 assumes the host answers each permit and each call. The hosts' deadlines make that hold: the TypeScript host answers a permit past `deadlines.permitMs` as denied and a call past `deadlines.toolMs` as an error, and `zeptos` denies a permit at once, stops a Bash command at its timeout, and stops an MCP call past its deadline.
- Both hosts run at most 16 calls at once (`max_running` in `src/host/drive.zig`, `maxRunning` in `bindings/ts/src/internal/Engine.ts`). A batch's later calls start as earlier ones end, which the core allows, since it waits for every call of a batch whatever order they end in.
- `permits` and `runs` saturate at 2, one past T4's bound, so the state space stays finite without a `CONSTRAINT`, which could hide a violation of T7.
- Effect classes do not change admission here. The journal writes an intent before every tool call, external or safe, so a safe call a crash cut off reads interrupted (`specs/006-journal` J4).
