---
'zeptos': patch
---

Retried a local compaction summary without its oldest messages when the provider refused it as too long, and kept history whole instead of committing a summary no smaller than what it replaced.
