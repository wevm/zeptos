# Parallel tools

Tool calls that only read, such as `Read` and a plugin's tools with `effect: 'none'`, run beside each other when a reply asks for several in a row. With `parallelTools`, every call of a reply does, commands and edits included. Their results reach the model in call order:

```ts
// Run the tool calls of one reply beside each other.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  parallelTools: true,
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// `parallelTools` runs a reply's direct calls together, so the session opts out of Code Mode.
const session = await client.session.create({ orchestration: 'direct' })
```

`zeptos exec --parallel-tools` does the same. Examples: [`parallel.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/parallel.ts), [`parallel.zig`](https://github.com/wevm/zeptos/blob/main/examples/parallel.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Parallel/main.swift).
