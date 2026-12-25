---
'zeptos': patch
---

Journaled every session in the store's `journal/<id>`, and `Session.create` with the id of a session in the store resumed it: the conversation came back, a request a crash cut off ran again from its stored steps without calling a tool twice, a tool call the crash cut off ended with the `Tool execution interrupted by a host crash; outcome unknown.` result, and a journal the engine did not write threw `Session.CommandError` with code `corrupt`. A resumed session held the requests its log ended, so `send` of one of their ids returned it as it ended, and a journal append that failed closed the session without ending its request, which the next resume ended once.
