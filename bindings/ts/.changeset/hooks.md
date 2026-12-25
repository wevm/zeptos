---
'zeptos': patch
---

Added `Client.create({ hooks })`, Claude Code's hook callbacks for `PreToolUse`, `PostToolUse`, `UserPromptSubmit`, `Stop`, and `SessionStart`, which blocked, rewrote, or added context on the claude harness.
