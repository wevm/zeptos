---
'zeptos': patch
---

Fixed a Zig server on macOS that crashed in a Debug build, or lost a connection in a release build, when a late cancel signal interrupted a connect.
