---
'zeptos': patch
---

Fixed the retry of a Chat Completions `429`, which ignored a `retry-after-ms` header and a `retry-after` date.
