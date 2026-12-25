---
'zeptos': patch
---

Removed `wait_agent` from every agent of a tree: a child's completion steered into its parent's running turn or started a turn of an idle parent, and `Tree.Policy` lost its `wait` rule:

```diff
- await client.session.create({ maxDepth: 2, policy: { wait: { maxUp: 1 } } })
+ await client.session.create({ maxDepth: 2, policy: { close: { maxUp: 1 } } })
```
