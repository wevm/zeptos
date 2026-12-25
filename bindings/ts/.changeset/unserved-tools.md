---
'zeptos': patch
---

Removed `WebFetch` and `WebSearch` from the claude harness's direct tools, and `write_stdin`, `view_image`, `job_start`, `job_wait`, and `job_kill` from the codex harness's tools, since no host served them and each call failed.
