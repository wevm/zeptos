# Plugins

A plugin adds a typed namespace to each session with `actions`, to the client with `clientActions`, and tools or a workspace to the agent with `config`. The built-in plugins use the same shape:

```ts
// A plugin with a namespace on the client and on each session.
import { Client, Plugin } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const notes = Plugin.from({
  actions: (context) => ({ title: () => `Session ${context.session.id}` }),
  clientActions: (context) => ({ open: () => context.client.sessions.size }),
  id: 'notes',
})

const client = Client.create({
  plugins: [notes],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create({ id: 'main' })

process.stdout.write(`${session.notes.title()}, ${client.notes.open()} open\n`)
```

Two plugins cannot share an `id`, and an `id` cannot name a built-in member. Zig plugins add no namespaces, so `Client` and `Session` methods take their place, and a plugin's own state sits behind its `run` context. Examples: [`plugin.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/plugin.ts), [`plugin.zig`](https://github.com/wevm/zeptos/blob/main/examples/plugin.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/NotesPlugin/main.swift).
