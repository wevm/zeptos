---
'zeptos': patch
---

Changed the codex harness so that a Responses `error` event with a code that is not terminal retried the model call as Codex CLI does, where it failed the turn before.
