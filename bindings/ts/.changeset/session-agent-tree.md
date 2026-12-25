---
'zeptos': patch
---

Sessions took `maxDepth`, `maxAgents`, and `policy`, so the model started agents with the engine's agent tools on the same tree semantics `zeptos` runs, and `session.tree()`, `session.child.list()`, `session.child.close()`, `session.settle()`, `Tree.relation`, and `Tree.relatives` read and managed the tree.

A session created again with the id of a saved session restored its agent tree from the store's `tree/<id>`, and each open agent resumed from its journal.

A parent heard from each finished child once, at its latest result, a completion that a `wait_agent` already returned was not sent again, and an `interrupt_agent` whose caller was being closed stopped waiting.
