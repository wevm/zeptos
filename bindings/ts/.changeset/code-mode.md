---
'zeptos': patch
---

Ran sessions in Code Mode by default on the claude and codex harnesses, with each `exec` cell in `zeptos-cell.wasm`, added the `orchestration` session option that turned it off with `'direct'`, kept the `codeMode()` plugin for cell limits and explicit requests, added the `cellModule` client option, and let cells call the tools a plugin declares as `tools.<name>(input)`, so a session with plugin tools runs Code Mode by default too. A session that relied on direct tool calls sets the option:

```diff
- const session = await client.session.create()
+ const session = await client.session.create({ orchestration: 'direct' })
```
