---
'zeptos': patch
---

Fixed a reply of more than 16 tool calls with `parallelTools`, whose calls past the cap were dropped and then ran after a cancel, and released the lease of a session whose plugin configuration threw.
