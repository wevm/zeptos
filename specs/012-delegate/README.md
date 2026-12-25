# The delegate core

A command the brain's Zembed sandbox delegates to a hand. The brain owns one sandbox with Code Mode, files, the shell, and Python. A command the sandbox cannot run, `sh.command`, goes to the workspace or a hand with the sandbox's files as its `base`. The hand's changes come back through `fs.apply(mount, changes, { base })`. `src/core/delegate.zig` is the pure `step` of the brain's phase of one such call, and `Delegate.tla` its model.

Status: G1 to G5 approved by jxom on {{date:2026-12-22}}. A machine check covers each law, and a change to a law reopens its spec, code, and mutations.

## The behavior this core follows

- **A pass writes each delegated call with its base.** The base is the sandbox's edits to its read-only `/workspace` mount, which starts empty, as the wire form of Zembed's `fs.changes`. Every delegated call of one pass shares one base (`writeBase` in `src/sdk/sandbox.zig`, `Cell.ts`, `Cell.swift`).
- **The journal stores the call's intent before it goes out.** The intent carries the cell's checkpoint (`specs/006-journal`, J3, J10). A crash before that store restores an earlier checkpoint, and the cell stops on the call again.
- **The hand runs the command once over a scratch tree.** `src/workspace/delegate.zig` writes the base into `{temp}/zeptos/{session}/sh-{random}/tree`, runs the command on real programs, and reads the tree back. It replies with the exit code, the output, the base as sent, and the tree's changes.
- **The cell reads only a saved answer.** The engine answers a nested call after the store acknowledges its result (`saveReceipt` in `src/engine.zig`). A call with an intent and no result ends interrupted after a crash, and the cell reads an unknown outcome (J4).
- **`fs.apply` lands the changes all or none against the base the hand echoes.** A path the command left as the base keeps the cell's newer edit (Zembed D4). A path both changed refuses every change, and the cell's call rejects with the paths (Zembed D3).
- **A restart past the saved result lands it again from the log.** The restored checkpoint predates the landing unless a later nested intent stored a newer one. A thawed call carries the base of the restored files, so the engine compares its input without `base` and `mount` (`withoutBase` in `src/engine.zig`).

## Zembed's laws this core rests on

The packet cites Zembed v0.38.1 (`120e9579`), `specs/core/009-durability` and `specs/core/011-budget`:

- **Zembed D1** runs each Hand operation, and applies each backend change, at most once across kills. G1 adds the brain's half: the journal never sends a cut-off call again.
- **Zembed D2** makes a reported step durable with its files, and its checkpoint resumes over them. The restart rules of G2 and G5 need it.
- **Zembed D3** leaves the old files or the new files after a kill during an apply. G3 needs it, since the brain answers the cell only after `apply` returns.
- **Zembed D4** keeps a Brain edit made after the Hand's base, and every Hand edit. G4 needs it.
- **Zembed B1 and B2** bound a call tree's fuel by its root's and its depth by 16 levels, so a JavaScript cell and its nested shell and Python share one budget (X3).

Zembed checks D1 to D4 with TLC and its durability simulation (`tests/sim/durability.zig`), and B1 and B2 with its budget simulation. Neither packet has a Lean proof: Zembed's `models` table sets `lean = false` for both. Zeptos takes these laws as given and checks its own composition.

## The model

`Delegate.tla` checks one delegated call against a brain that dies at any point, up to two times. The hand outlives the brain, so a call sent before a crash still runs. The cell may edit `keep`, a file of the base, once the call is out, and a later nested intent may store a newer checkpoint. `Touch` says whether the command also writes `keep`.

The model's sandbox holds only what the laws read: `keep`, whether the cell edited it, the hand's file, and whether the call settled before the checkpoint. A crash restores the latest stored checkpoint.

## Configs

`delegate.cfg` checks G1 to G5 with a command that leaves `keep` alone and two crashes (63 distinct states). `delegate-touch.cfg` checks them with a command that writes `keep` (69 distinct states). The three witness configs show that the configs reach a conflict, a saved result landed again after a restart, and an unknown outcome for a call the hand ran.

## Laws

- **G1. A delegated command runs at most once on its hand, across every crash of the brain.** Inv `Once`. Mutation `spec:resend`, `code:resend_thawed`. Test `sim:delegate`.
- **G2. The cell reads an outcome only once the journal holds it: the result, or the interrupted record a restart stores first.** Inv `SavedFirst`. Mutation `spec:ack_unsaved`, `code:unknown_as_success`. Test `sim:delegate`.
- **G3. The hand's changes are in the sandbox exactly when the cell read success, and a conflict leaves none of them.** Inv `Whole`. Mutation `spec:partial`, `code:settle_conflict_ok`. Test `sim:delegate`.
- **G4. The cell's edit after the base survives every landing.** Inv `NewerKept`. Mutation `spec:rebase`, `code:rebase_at_land`. Test `sim:delegate`.
- **G5. Every delegated call ends: the cell reads its outcome, whichever checkpoint a restart thaws.** Property `Settles` under weak fairness of the brain and the hand. Mutation `spec:stall_thaw`, `code:compare_base`. Test `sim:delegate`.

## What the simulation adds

`src/sim/delegate.zig` runs the real engine, journal, sandbox runtime, and hand server, with the hand's commands as real `python3` processes. Its seeds cut the brain at each boundary of one call: before dispatch, after the intent, after the send, before the result is saved, after it is saved, before `fs.apply`, and after it. Its lanes send the call from JavaScript, from the middle of a shell script that runs on after the answer, and after the sandbox's Python wrote a file the command reads. A lane whose command edits the file the cell edits checks the conflict.

- **A restart may settle the call before the cell's timer.** No one saw the order of the cut run, so the conflict lane may land after a restart past the saved result. G4 holds either way.
- **A checkpoint from another Zembed holds the sandbox's files, which the journal's answers cannot rebuild.** Such a cell fails its replay as diverged and reads no outcome. G1 still holds.
- **Zembed yields `py.command` only for a script `py.spawn` starts,** which Code Mode never does, so the Python lane delegates through the shell.
- **An answer the engine sends before the result's store ack leaves no trace.** Every effect a cell makes after it, a nested call or its output, needs a later store, and the journal stores in order (J2). The sim cannot tell such a bug from the design, so G2's code mutation is a restart that answers a cut-off call as a success.
- **The default image has no sync tool,** so no cell in Zeptos pauses at a sync guest call. A shell script paused at its delegated command is the nearest case, and the sh lane covers it.
