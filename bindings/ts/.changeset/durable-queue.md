---
'zeptos': patch
---

Kept a session's queued requests across a restart, wrote journal checkpoints so a resume read only the records after the last one, and added the `limit-exceeded` and `unsupported` command error codes for a journal that needed higher limits or a later format.
