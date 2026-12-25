---
'zeptos': patch
---

Added default plugins: a client from `zeptos` gave each session `defaults()` of `zeptos/plugins`, a workspace in the current directory on a host that read files, unless its own plugins replaced it, and `zeptos/lite` gave none. A client that relied on having no workspace passed `defaults: []` or imported `zeptos/lite`:

```diff
-import { Client } from 'zeptos'
+import { Client } from 'zeptos/lite'
```
