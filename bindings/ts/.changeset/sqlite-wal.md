---
'zeptos': patch
---

Switched `Store.sqlite`'s file to WAL mode, so a process that commits in a loop no longer starves another process's open or append past the 5,000 ms busy timeout.
