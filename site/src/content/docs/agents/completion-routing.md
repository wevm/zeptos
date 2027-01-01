# Completion routing

A prompt at creation reports to the parent by default. Later prompts report to the host alone, even the first prompt sent to an empty conversation.

## Notify two agents

For example, a reviewer can send its findings to both the root and a writer. Set `completion` on `child.create` or `child.send`. Claude can use the same routes with `spawn_agent` and the prompt form of `send_agent_message`.

```ts
// Keep the writer idle until the reviewer reports.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})
const session = await client.session.create({ maxDepth: 1 })
const writer = await session.child.create({ mode: 'foreground' })
const reviewer = await session.child.create({ mode: 'foreground' })
await session.child.send({
  id: reviewer.id,
  prompt: 'Suggest a clearer title for the README.',
  completion: ['parent', writer.id],
})
await session.settle()
await client.dispose()
```

In [Zig](https://github.com/wevm/zeptos/blob/main/bindings/zig/sdk/tree.zig), use `.{ .many = &.{ .parent, .{ .node = writer.id } } }`. In [Swift](https://github.com/wevm/zeptos/blob/main/bindings/swift/Sources/Zeptos/Tree.swift), use `[.parent, .node(writer.id)]`.

## Choose a destination

- **Host:** `host` starts no other agent turn. A steer joins the current turn without changing its route. Steers and empty creations accept only `host`.
- **Parent:** `parent` names the child’s immediate parent. A completion can steer a running parent or start a turn on an idle one.
- **Peers:** Use numeric IDs of open nodes in the same tree. A route accepts one recipient or a list of 1–16 entries. Duplicate IDs receive one result.

Recovery checks each recipient’s journal before redelivery. Routes do not authorize access to other trees. For a host relay, follow the [child session examples](/docs/agents/child-sessions).
