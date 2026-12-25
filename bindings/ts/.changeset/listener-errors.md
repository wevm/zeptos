---
'zeptos': patch
---

Isolated a session listener that threw, which the session reported on its new `error` event while it delivered on to the next listener.
