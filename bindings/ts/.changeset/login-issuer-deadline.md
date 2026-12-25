---
'zeptos': patch
---

Changed `zeptos/login` so that an issuer call that takes longer than 20 s failed with `issuer-unreachable` and released the login lock, as `zeptos` does.
