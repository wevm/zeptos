---
'zeptos': patch
---

The `workspace()` plugin kept the whole output of a Bash command past the 30,000-byte stream cap in a task file and returned a `<persisted-output>` preview for one that exited 0, and `Plugin.Workspace.run` received the call's `callId` and `sessionId`.
