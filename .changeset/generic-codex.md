---
'zeptos': minor
---

Changed the `generic` harness, which runs every model routed to Chat Completions, to send Codex CLI's prompt, permission texts, environment, and `exec_command`, which the workspace runs as for `codex`, in place of its former prompt and six file tools.
