---
'zeptos': patch
---

Added `client.inbox.send({ sessionId, prompt })`, also `Inbox.send(client, options)`, which queued a prompt for the session another process held through the store and returned its answer, and the `inbox` and `leaseMs` session options, which held that lease and threw `Session.LeaseHeldError` when another holder had it.
