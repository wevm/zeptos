---
'zeptos': patch
---

Changed a second `dispose` of a session to settle with the first, where it returned at once and a `session.create` of the same id could return the closing session.
