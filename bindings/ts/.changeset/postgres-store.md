---
'zeptos': patch
---

Added `Store.postgres(pool)`, which keeps every session log in one Postgres table through a pool shaped like node-postgres's `Pool`.
