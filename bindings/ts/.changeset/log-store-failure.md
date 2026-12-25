---
'zeptos': patch
---

Changed a session whose event log append throws to close, as one whose journal append throws does, where its waits hung and the rejection went unhandled.
