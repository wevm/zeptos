---
'zeptos': patch
---

Moved Code Mode's limits to a new `sandbox()` plugin that takes a Zembed image, gave each session its own sandbox, and made `codeMode()` and `sandbox()` default plugins.

```diff
- codeMode({ interruptChecks, memoryBytes, module })
+ codeMode(), sandbox({ image, interruptChecks, memoryBytes, module })
- import cell from 'zembed/zembed-core.wasm'
+ import cell from 'zembed/zembed-core-py.wasm'
```
