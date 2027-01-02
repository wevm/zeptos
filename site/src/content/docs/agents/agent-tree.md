# Agent tree

Let the model delegate a task to a child with its own session. The parent can keep working while the child runs. The tree resumes with the root.

## Enable delegation

Use a workspace and set `maxDepth` above zero. Node supplies a workspace by default. Zig needs `plugins.workspace`. A session deadline cannot run alongside an agent tree.

```ts
// The model may start agents one level deep, each a session of its own.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create({ maxDepth: 1 })

session.on('request', (request) => {
  if (request.result?.ok) process.stdout.write(`${request.result.ok.message}\n`)
})

await session.send({ prompt: 'Have a helper say hello' })

// `settle` resolves once no agent runs, so each completion's request has ended.
await session.settle()

for (const child of session.child.list()) {
  if (child.status === 'completed') await session.child.retain(child)
  process.stdout.write(`agent ${child.id} (${child.mode}, depth ${child.depth}): ${child.status}\n`)
}

await client.dispose()
```

## Delegate or coordinate

Claude uses the same tools directly and in [Code Mode](/docs/tools/code-mode). `spawn_agent` returns `agent_id`, `session_id`, `mode` and `status`.

- **Delegate:** `spawn_agent({ prompt: 'Check the build' })` starts a background task. Only background tasks accept `output_contract`.
- **Pick a provider:** `spawn_agent({ prompt, provider: 'openai', model: 'gpt-6.1-sol' })` runs the agent [on another provider](/docs/agents/child-sessions#let-the-model-pick-the-provider) of the client.
- **Say what kind it is:** `spawn_agent({ prompt, label: 'helper' })` gives the agent one of the session's [agentLabels](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/labels.ts), which `session.child.list()` returns.
- **Open a conversation:** `spawn_agent({ mode: 'foreground' })` waits without a model call. Add `prompt` to start work immediately.
- **Follow up:** `send_agent_message({ agent_id: 1, prompt: 'Summarize', completion: 'parent' })` asks a direct child to [report back](/docs/agents/completion-routing).
- **Coordinate:** `send_agent_message({ agent_id: 1, message: 'I found the log' })` sends a note across the tree. Omit `prompt` and `completion`.

For existing integrations, replace `role` and `task` with `prompt`. Host-created [child sessions](/docs/agents/child-sessions) use `background` and `foreground` in place of `assignment` and `conversation`.

## Share the host's tools

An agent can also call the plugins' tools, and `sessionId` then names the agent. In Zig, agents run on threads of their own, so each tool opts in with `agents = true`. In ask mode, `permit` also answers for agents, and several of them can ask at once. See [host tools](/docs/tools/host-tools-and-permissions).

## Limit concurrent work

Set [maxDrives](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/drives.ts) to cap concurrent agents. Enable [relativeAddressing](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/relatives.ts) to message `"parent"` or list agents by kinship. The [CLI](/docs/reference/command-line) runs the same tree.

Full examples: [TypeScript](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/agents.ts), [Zig](https://github.com/wevm/zeptos/blob/main/examples/agents.zig) and [Swift](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Agents/main.swift).
