---
'zeptos': patch
---

Fixed `exec_command` results to show each byte that is not UTF-8 as U+FFFD, as Codex CLI does, where the next request body was not JSON and the provider refused it.
