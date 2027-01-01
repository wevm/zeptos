# The hand tool definitions

`zeptos hand` and the Node hand server send these definitions in the `catalog` frame `server.zig` writes, and `zig build tidy` checks the sha256 below.

| File here | Content | sha256 |
| --- | --- | --- |
| `tools.json` | the twelve definitions, comma-joined without the outer brackets: `apply_patch` from `src/core/harness/codex/apply-patch.json`, `exec_command`, `view_image`, and `write_stdin` as Codex CLI defines them, the job tools from `src/core/harness/codex/jobs.json`, and `Read`, `Edit`, `Write`, `Bash`, and `TaskStop` from `src/core/harness/claude/tools.json` with the result schemas of `src/core/harness/claude/code-tools.json` | `7765e4e98eff6fcfcfe3dd1605cf162cd7e8e0cb62bca237e8573a67b1afdd85` |

The hand offers all twelve, in a fixed order, so a brain's cells read the whole tool list. zeptos's workspace runs seven of them: `apply_patch`, `exec_command`, `Read`, `Edit`, `Write`, `Bash`, and `TaskStop`. The other five, `view_image`, `write_stdin`, `job_start`, `job_wait`, and `job_kill`, answer `unsupported call` with `success` false.

## Cells

A hand whose host runs cells leaves `tools_only` out of its catalog. Such a host is `zeptos hand` or the Node hand server. The hand runs a brain's Code Mode `exec` and `wait` calls as `Execute` and `Wait` requests (`cells.zig`).

The cell's nested calls run on the same tools as `Call` requests, with no round trip to the brain. The reply is `{"Ok":{"output":R,"success":B}}`, where `R` is the call's result as the brain's engine writes it.

A request's `host_tools` names the brain's host tools. A cell's call to one goes to the brain as a `callback` frame, which the brain answers with `callback_result`. A cell that ends first sends `callback_cancel`.

A session's stored values live on the hand. Every cell of a connection ends when it closes, and a `CancelTurn` or `Cancel` ends the session's cells.

A brain can also keep the cell loop and send each of its operations as a `CellStep` (`bindings/zig/host/cell_steps.zig`). Those cells outlive a connection. `zeptos hand` runs them, and the Node hand server refuses them.
