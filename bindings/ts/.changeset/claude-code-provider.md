---
'zeptos': minor
---

Added `claudeCode()` in `zeptos/providers`, which runs each turn in the installed, signed-in `claude` over stream-json on the login Claude Code holds, with Claude Code's own tools off and the session's tools offered as `mcp__zeptos__NAME`, and `claudeCode.probe()`, which reports whether `claude` is installed and signed in without a model call.
