# Compaction

A session summarizes its history before a model call once it nears the context window, and `compact` does it on demand between requests. Each harness summarizes as its oracle does, and a request refused as too large compacts and goes again once:

```ts
// A smaller context window, and a summary on demand.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  // Compaction is due at the window less 33,000 tokens.
  compaction: { windowTokens: 200_000 },
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const request = await session.send({ prompt: 'Say hello' })

process.stdout.write(`while running: ${await session.compact()}\n`)
```

Examples: [`compact.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/compact.ts), [`compact.zig`](https://github.com/wevm/zeptos/blob/main/examples/compact.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Compact/main.swift).
