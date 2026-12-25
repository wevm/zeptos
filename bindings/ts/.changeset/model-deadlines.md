---
'zeptos': patch
---

Model requests waited at most 600 s for a response head and 300 s between two reads of its body, set with `Client.create({ deadlines: { firstByteMs, stallMs } })`, and a missed deadline was a timeout the engine retried.
