---
'zeptos': patch
---

Added the `stream()` plugin, which sent `assistant.delta` and, with `toolInput`, `tool.input.delta` to `live` listeners with seq 0 and kept them out of the log.
