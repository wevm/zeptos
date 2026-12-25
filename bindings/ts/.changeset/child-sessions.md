---
'zeptos': minor
---

Unified SDK and model child creation and sends with foreground and background modes, completion recipients, retention, model and hand selection, read-only history and indexed recovery.

```diff
 // Use the same child modes in model tools and the playground.
-spawn_agent({ role, task })
+spawn_agent({ prompt: task })
-start_session({ prompt })
+spawn_agent({ mode: 'foreground', prompt })
-send_session_message({ agent_id, message })
+send_agent_message({ agent_id, prompt: message })
 // Use prompts for both actions and await the request receipt.
-await session.child.create({ parentId: 0, requestId, role, task })
+await session.child.create({ prompt: task, requestId })
-await session.child.submit({ id, prompt, requestId })
+await session.child.send({ id, prompt, requestId })
-session.child.send({ id, prompt })
+const request = await session.child.send({ id, prompt })
 // Use the node's session id from the owning tree.
-const node = { id, parentId, depth, role, task, status }
+const node = { id, parentId, depth, mode, prompt, status, sessionId }
```
