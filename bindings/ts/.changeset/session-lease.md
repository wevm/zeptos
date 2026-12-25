---
'zeptos': minor
---

Took the session lease by default on a client with its own `store`, closed a session before its next operation once another process took its lease, and freed the lease on `dispose` only after every journal record landed.

```diff
- const session = await client.session.create({ id: 'main' })
+ const session = await client.session.create({ id: 'main', inbox: false }) // to share the id without a lease
```
