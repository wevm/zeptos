# Yield

`yield()` stops a session's running turn before its next model call, with every record stored, and the `deadline` option does it at a set time. A session created later on the store continues the turn, with no repeated model call and no cut tool call:

```ts
// A session stops at a safe point, and the next process continues its request
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// Yield on its own a minute before a five-minute time limit.
const first = await client.session.create({ deadline: Date.now() + 4 * 60_000, id: 'main' })
await first.send({ prompt: 'Run the job', requestId: 'job' })

// Stop at the next safe point now. The session disposes.
await first.yield()
```

`zeptos exec --deadline MS` yields once MS ms have passed, and so does a SIGTERM. Either exits 3, and `zeptos exec --resume ID` without a prompt continues the turn:

```sh
# Stop at the next safe point after four minutes, then continue in the next process
zeptos exec --deadline 240000 'Run the job'
zeptos exec --resume SESSION
```

Examples: [`yield.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/yield.ts), [`yield.zig`](https://github.com/wevm/zeptos/blob/main/examples/yield.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/YieldSession/main.swift).
