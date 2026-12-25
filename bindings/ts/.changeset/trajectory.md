---
'zeptos': patch
---

Added the `trajectory()` plugin, whose `session.trajectory.get({ version })` folded the session's log into the Harbor ATIF-v1.8 trajectory that `zeptos exec --trajectory` wrote, with each agent's events embedded as `agent-N`.
