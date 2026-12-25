---
'zeptos': patch
---

Added `Session.replace`, which replaced a queued request's prompt once per `editId` and returned `conflict` for the same `editId` with another prompt and `not-queued` for a request that was not queued.
