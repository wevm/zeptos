---
'zeptos': patch
---

The `workspace()` plugin ran Bash commands in the background, with `run_in_background` and for a foreground command past its timeout, served `TaskStop`, sent each ended or stalled task's notice to the model, held a turn while a task ran, and stopped what still ran when a request ended. `Plugin.Workspace` gained the optional `idle`, `notices`, and `reap` members that a workspace with background work gives the session.
