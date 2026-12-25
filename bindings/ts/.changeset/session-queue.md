---
'zeptos': patch
---

Queued a request sent while another ran instead of throwing `busy`, added `steer` to `Session.send` and `Session.steer`, also `session.steer`, which wrote a queued prompt into the running request's next model call, let `Session.cancel` take a queued request out of the queue and cancel every queued and running request without options, threw `Session.CommandError` with code `queue-full` once 16 requests waited, and published the `queued`, `running`, `result`, and `run.steered` events.
