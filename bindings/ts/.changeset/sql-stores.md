---
'zeptos': patch
---

Added `Store.sqlite(database)` and `Store.durableObject(storage)`, which kept every session log in one SQLite table, in a database such as `node:sqlite`'s `DatabaseSync` or in a Durable Object's storage.
