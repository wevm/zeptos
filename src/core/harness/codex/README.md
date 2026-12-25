# Codex CLI's prompts and tool definitions

These files are what Codex CLI 0.178.0 sends, captured from the client itself. `zig build capture` (`tools/capture.zig`) installs the `@openai/codex` linux-x64 package pinned in `oracle.lock`, checks its sha512 integrity, and runs `codex exec` headless against `zeptos-mock`.

`zig build capture` then writes these files from the requests Codex sent. `upstream.json` records the package, the executable's sha256, and each file's sha256, and a test in `../codex.zig` checks each embedded file against it.

| File | Source |
| --- | --- |
| `codex-unknown-model.md` | The first developer message Codex sends for a model missing from its model list |
| `known-<model>.md` | The base prompt Codex sends for each known model. Models with the same prompt share the file that `models.json` names |
| `models.json` | Each known model's prompt file and the reasoning effort and summary Codex sent for it |
| `tools.json` | `exec_command` from the unknown-model request, with only the parameters the workspace serves. Codex also sends `write_stdin` and `view_image`, which the workspace does not serve |
| `code-tools.json` | Code Mode's `exec` and `wait` from a known model's request, with only the nested tool sections of `exec` that zeptos serves |
| `apply-patch.json` | Codex's freeform `apply_patch`: its description from `exec`, and `codex-rs/core/assets/tools/apply_patch.lark` from openai/codex at `rust-v0.178.0` |
| `danger_full_access.md`, `never.md` | `codex-rs/prompts/templates/permissions/` from openai/codex at `rust-v0.178.0` |
| `mcp.json` | With two `zeptos-mock mcp` servers: the header of a direct MCP call's output, the text for an unknown MCP tool, and how an `ALL_TOOLS` entry joins a tool's description, its server's instructions, and its declaration. `tests/oracle/codex/mcp.json` holds the same runs' namespace tools and outputs, direct and in a Code Mode cell |
| `compact-prompt.md` | The prompt that ends Codex's local summary request, from a `codex exec` run that compacts in the middle of its turn (`tests/fixtures/zeptos/capture-codex-compact.json`) |
| `summary-prefix.md` | The text before the summary in the summary message of the request after that compaction |

`jobs.json` is not captured. It holds the `job_start`, `job_wait`, and `job_kill` definitions of the hand catalog (`src/hand/README.md`). Its texts are zeptos's own, and the harness does not send them, since no workspace serves them.

To move to a newer Codex CLI, change the `codex` row of `oracle.lock` and run `zig build capture`. Then review the diff and re-record the replay goldens.
