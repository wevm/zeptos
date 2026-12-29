# Child sessions

Start a background task when the parent needs a result. Open a foreground conversation when the host will guide the work one prompt at a time.

## Follow up on a task

Use the claude, codex, grok, generic, or gemini harness with a workspace and `maxDepth` above zero. The root has ID 0. Pass `parentId` to create a child under another agent.

```ts
// Ask the same agent a follow-up after its parent receives the first result.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})
const session = await client.session.create({ maxDepth: 1 })
const child = await session.child.create({ prompt: 'Say hello.', requestId: 'greeting' })
await session.settle()

await session.child.retain({ id: child.id })
const target = { id: child.id, requestId: 'farewell' }
await session.child.send({ ...target, prompt: 'Now say bye.' })
const answer = await session.child.wait(target)
if (answer.result?.ok) process.stdout.write(answer.result.ok.message)
await client.dispose()
```

`create` defaults to `background` and requires a prompt. Use `session.child.create({ mode: 'foreground' })` to open an empty conversation without a model call. Either mode accepts follow-ups. Only the host can promote an agent with `retain`.

## Keep the same identity

`retain` keeps the child’s ID, parent, transcript and [completion route](/docs/agents/completion-routing). Numeric IDs belong to one tree. Use `sessionId` for [history](/docs/sessions/history) and check both session IDs before relaying text across trees.

Retry `create` or `send` with the same `requestId` and options. Use `get`, `wait` or `cancel` with the child ID and request ID. `close` stops a whole subtree, descendants first. Its history stays readable.

## Browse a large tree

Pass the last node ID as `after` to `child.list`. Set `limit` to 1–500 or omit it for all matches. Idle host-created children release their places under `maxAgents`. New prompts compete with new tasks for those places.

The [TypeScript](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/messages.ts), [Zig](https://github.com/wevm/zeptos/blob/main/examples/messages.zig) and [Swift](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Messages/main.swift) examples follow up on a task and relay a notice between trees.
