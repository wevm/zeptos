# Remote hands

The `hand()` plugin runs the tool calls of any harness but `plain` on a hand, over a command's stdio or a WebSocket. A cell on the hand calls the session's host tools back through the session.

A Claude session with `maxDepth` runs its cells beside the session, which serves the agent tools, and every agent's tool calls on the hand, as `zeptos exec --max-depth N --hand COMMAND` does:

```ts
// Run the codex harness's tool calls on a hand over stdio, and a host tool beside them.
import { Client } from 'zeptos'
import { hand, tool } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'
import { z } from 'zod'

const client = Client.create({
  plugins: [
    hand({ command: 'zeptos hand --stdio' }),
    tool({
      description: 'Returns the weather in a city.',
      effect: 'none',
      input: z.object({ city: z.string() }),
      name: 'weather',
      // A real host would look the city up.
      run: (input) => {
      process.stdout.write(`weather ${input.city}\n`)
      return 'Sunny, 21 °C'
    },
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

const session = await client.session.create({ harness: 'codex', model: 'gpt-6.1-sol' })
await session.wait(await session.send({ prompt: 'What is the weather in Paris?' }))
await client.dispose()
```

`HandServer` from `zeptos/hand` serves a hand from Node, as `zeptos hand` does. Swift's `HandServer.create(.init(listen:name:token:))` serves one from macOS:

```ts
// Serve a hand on a loopback port, and run a session whose tool calls execute there.
import { Client } from 'zeptos'
import { HandServer } from 'zeptos/hand'
import { hand } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

const server = await HandServer.create({ listen: '127.0.0.1:0', name: 'h1', token: 'secret' })

const client = Client.create({
  plugins: [hand({ token: 'secret', url: `ws://127.0.0.1:${server.address?.port}` })],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

const session = await client.session.create({
  harness: 'codex',
  model: 'gpt-6.1-sol',
  orchestration: 'direct',
})

const request = await session.send({ prompt: 'Say hi from the hand' })
await session.wait(request)
await client.dispose()
await server.close()
```

A hand at a `wss://` or `ws://` URL needs `zeptos hand --listen` behind it. Where the address signs callers in by `authorization`, pass that header in `headers`, and the hand's `token` travels in `x-zeptos-hand-token`:

```ts
// Run tool calls on a hand at an address that signs callers in, such as a cloud sandbox's.
import { Client } from 'zeptos'
import { hand } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

const client = Client.create({
  plugins: [
    hand({
      // The address checks this header, and the hand its own token.
      headers: { authorization: `Bearer ${process.env.SANDBOX_TOKEN}` },
      token: process.env.HAND_TOKEN!,
      // For example wss://build.example.com, in front of `zeptos hand --listen 0.0.0.0:8080`.
      url: process.env.HAND_URL!,
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})
```

A dropped link is dialed again and the call in flight keeps its result, while the hand's process lives. After a restart of the hand, that call's outcome is unknown, and it does not run again.

To change workspaces without opening another session, [choose a hand per turn](/docs/tools/named-hands).

Examples: [`hand.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/hand.ts), [`hand-listen.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/hand-listen.ts), [`hand.zig`](https://github.com/wevm/zeptos/blob/main/examples/hand.zig), [`hand-server.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/hand-server.ts), a hand server on stdio or a port, and the Swift [`HandStdio`](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/HandStdio/main.swift), [`HandListen`](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/HandListen/main.swift), and [`HandServe`](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/HandServe/main.swift).
