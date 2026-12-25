---
'zeptos': patch
---

Sized each model request's buffer to the session's history, where the buffer grew 1.5 times per turn and the engine ran out of memory after about 300 turns.
