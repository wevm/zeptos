# Child sessions

Start a background task when the parent needs a result. Open a foreground conversation when the host will guide the work one prompt at a time.

## Follow up on a task

Use a workspace and set `maxDepth` above zero. The root has ID 0. Pass `parentId` to create a child under another agent.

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

## Run an agent on another provider

Set `provider` to the id of any provider of the client, and `model` to one that it serves. The agent sends its requests with that provider's key, on the harness that the provider names for the model.

```ts
// A Claude session whose agent runs on GPT, with that provider's own key.
import { Client } from 'zeptos'
import { anthropic, openai } from 'zeptos/providers'

const client = Client.create({
  providers: [
    anthropic({ apiKey: process.env.ANTHROPIC_API_KEY }),
    openai({ apiKey: process.env.OPENAI_API_KEY }),
  ],
})

const session = await client.session.create({ maxDepth: 1 })

session.on('request', (request) => {
  if (request.result?.ok) process.stdout.write(`${request.result.ok.message}\n`)
})

await session.child.create({ model: 'gpt-6.1-sol', prompt: 'Say hello.', provider: 'openai' })

// The agent's result starts a request of the session, which answers it.
await session.settle()

for (const { harness, id, model, provider } of session.child.list())
  process.stdout.write(`agent ${id}: ${model} from ${provider} on ${harness}\n`)
```

Agents exchange only prompts and results, never private reasoning. A restart brings each agent back on its own provider. If the client no longer has that provider, only that agent fails.

## Let the model pick the provider

With two or more providers on the client, `spawn_agent` lists each one with its models, and the model may name one in `provider`. Such an agent spends on that provider's key, and the provider receives the prompt and the files the agent reads. To keep a provider from agents, leave it out of the client.

```ts
// Claude may start agents on each provider of the client, here GPT.
import { Client } from 'zeptos'
import { anthropic, openai } from 'zeptos/providers'

const client = Client.create({
  providers: [
    anthropic({ apiKey: process.env.ANTHROPIC_API_KEY }),
    openai({ apiKey: process.env.OPENAI_API_KEY }),
  ],
})

const session = await client.session.create({ maxDepth: 1 })

session.on('request', (request) => {
  if (request.result?.ok) process.stdout.write(`${request.result.ok.message}\n`)
})

// The model reads the providers and their models from its `spawn_agent` tool.
await session.send({ prompt: 'Have GPT say hello' })
await session.settle()

for (const { harness, id, model, provider } of session.child.list())
  process.stdout.write(`agent ${id}: ${model} from ${provider} on ${harness}\n`)
```

A call that names another provider needs a `model` of it. `spawn_agent` refuses an unknown provider, and a model that belongs to a provider the call does not name.

## Keep the same identity

`retain` keeps the child’s ID, parent, transcript and [completion route](/docs/agents/completion-routing). Numeric IDs belong to one tree. Use `sessionId` for [history](/docs/sessions/history) and check both session IDs before relaying text across trees.

Retry `create` or `send` with the same `requestId` and options. Use `get`, `wait` or `cancel` with the child ID and request ID. `close` stops a whole subtree, descendants first. Its history stays readable.

## Browse a large tree

Pass the last node ID as `after` to `child.list`. Set `limit` to 1–500 or omit it for all matches. Idle host-created children release their places under `maxAgents`. New prompts compete with new tasks for those places.

The [TypeScript](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/messages.ts), [Zig](https://github.com/wevm/zeptos/blob/main/examples/messages.zig) and [Swift](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Messages/main.swift) examples follow up on a task and relay a notice between trees.
