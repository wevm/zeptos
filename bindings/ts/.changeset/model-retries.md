---
'zeptos': patch
---

Sessions retried a failed model call, waiting the planned delay before each new attempt, published a `model.attempt.retrying` event for each retry, and failed a request whose model call gave up with the provider's error text, such as `Messages HTTP 400: {…}`.
