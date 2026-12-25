---
'zeptos': minor
---

Added `deadlines.attemptMs`, `deadlines.toolMs`, `deadlines.permitMs`, `limits.modelCalls`, `retrySeed`, and a per-provider `limiter`, so a turn, an attempt, a tool call, and a permit each end within a bound and sessions retry a 429 at spread times.
