---
'zeptos': patch
---

Added `client.inbox.cancel({ sessionId, requestId })` and `client.inbox.steer({ sessionId, requestId })`, also `Inbox.cancel` and `Inbox.steer`, which cancelled or steered a request of the session another process held through the store and returned its owner's answer.
