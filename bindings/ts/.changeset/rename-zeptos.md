---
'zeptos': patch
---

Renamed the package from `zeptocode` to `zeptos`, with its subpaths, its wasm files, and its SQL table `zeptos_rows`.

```diff
- import { Client } from 'zeptocode'
+ import { Client } from 'zeptos'
```
