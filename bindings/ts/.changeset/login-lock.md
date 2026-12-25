---
'zeptos': patch
---

Changed `zeptos/login` so that its refresh and `zeptos`'s excluded each other through a `<name>.node-lock` file that named its owner and backed off with jitter, and a refused or unsaved refresh deleted only the login it spent.
