---
'zeptos': patch
---

Changed the codex harness's time zone to come from `TZ` or the `/etc/localtime` link before `Intl`, and a response body cut off mid-chunk to fail with `HttpChunkTruncated`, as `zeptos` reports both.
