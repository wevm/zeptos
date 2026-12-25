---
'zeptos': patch
---

Capped a turn at 64 steers, after which a steer stays queued with `not-running`, and let a `send` with `steer` that the running turn takes go in when the queue is full.
