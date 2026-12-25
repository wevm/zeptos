---
'zeptos': patch
---

Ran workspace commands with `Bun.spawn` on Bun, which took a cold tool call from 13.7 ms to 11.0 ms, and prepared the SQLite store's statements once per store instead of on every append.
