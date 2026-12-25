---
'zeptos': patch
---

Stopped a session from writing journal records or event log rows after its store refused a journal append, where a session resumed on the same store refused the journal as `corrupt`.
