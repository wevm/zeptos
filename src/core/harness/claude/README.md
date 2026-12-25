# Claude Code's prompt and tool definitions

Claude Code's source is not public, so these files come from what Claude Code 2.1.337 sends. `zig build capture` (`tools/capture.zig`) installs the `@anthropic-ai/claude-code` linux-x64 package pinned in `oracle.lock`, checks its sha512 integrity, and runs `claude -p` headless against `zeptos-mock` with an API key.

`zig build capture` then writes the captured files from the requests Claude Code sent. `upstream.json` records the package, the executable's sha256, and each captured file's sha256, and a test in `../claude.zig` checks each embedded file against it.

| File | Source |
| --- | --- |
| `claude-code-system.json` | The system blocks after the billing block |
| `tools.json` | The tool definitions, without `tool_search` |
| `bash-first.json` | The bypass permissions steer that Claude Code sends to models it steers to Bash, and the dedicated-tools line it drops for them |
| `compact.md` | The last user message of the first `/compact` request, without its final newline |
| `structured-output.json` | With `--json-schema`: the `StructuredOutput` tool's description, the enforcement message, the prefix of an invalid call's result, and a valid call's result |
| `mcp.json` | With two `zeptos-mock mcp` servers: the heading, server line, and join of the server instructions section, and the texts of a resource link, an embedded resource, and an unknown MCP tool. `tests/oracle/claude-code/mcp.json` holds the same run's MCP tool definitions and results |
| `hooks.json` | Over the SDK control protocol with callback hooks against `bash-echo.json`: the context, blocking, and deny texts with their `{label}` and value placeholders, the Stop label, the Stop feedback reminder, and the separator between a round's hook texts |

The `claude` harness edits the captured system prompt and Bash description for headless runs. `editSystem` and `editTool` in `../claude.zig` list each edit, and they are zeptos's choices.

These files are zeptos's own:

- **`agents.json`**: the agent tree tools, offered when a session may have children.
- **`code_mode.md`**: the system block of a Code Mode request.
- **`code-tools.json`**: Code Mode's `exec` and `wait`. It follows Codex CLI's Code Mode template in `../codex/code-tools.json`. The header states zeptos's cell defaults, and each nested tool section holds a Claude Code tool from `tools.json`, rendered as Codex renders a declaration (`codex-rs/code-mode-protocol/src/json_schema_types.rs` at `rust-v0.169.1`).

To move to a newer Claude Code, change the `claude-code` row of `oracle.lock` and run `zig build capture`. Then rebuild `code-tools.json` from the new captures, review the diff, and re-record the replay goldens.
