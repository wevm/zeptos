---
'zeptos': patch
---

Added `session.yield()` and the `deadline` option, which stop a running turn at a safe point so a session created later on the same store continues it, and made a cancel hold across a crash.
