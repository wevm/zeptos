---
'zeptos': patch
---

Refused a hand whose catalog names no `runtime_id`, kept each `HandServer` reply by its session and id, so a `resume` never reads another session's reply or a false `NOT_RECEIVED`, and capped open agents at 16 per depth of the tree by default.
