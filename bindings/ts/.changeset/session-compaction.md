---
'zeptos': patch
---

Sessions compacted their history at a threshold below the context window with a summary call, stored it in the journal so a restarted session resumed the compacted history, and published `model.compaction.started`, `model.compaction.completed`, and `model.compaction.failed` events. Added `Session.compact`, which compacted between requests and returned `busy` while one was queued or running, and the `compaction: { windowTokens }` option on `Client.create` and `Session.create`.
