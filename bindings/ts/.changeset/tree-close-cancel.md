---
'zeptos': patch
---

Changed closing a running agent so that its turn ended on a cancel before its engine closed, which journaled the interrupted tool result as `zeptos` does.
