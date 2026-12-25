---
'zeptos': patch
---

Batched a session's event log rows into one append per store round trip, set `busy_timeout` to 5,000 ms in `Store.sqlite`, ran `Store.postgres` appends under READ COMMITTED, kept the agent tree's later rows after one failed append, and ended a resent request whose outcome the log lost as `failed`.
