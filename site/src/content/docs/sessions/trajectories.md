# Trajectories

The `trajectory()` plugin folds a session into the [Harbor](https://harborframework.com) ATIF trajectory that `zeptos exec --trajectory` writes, with each agent embedded:

```ts
// A session as one Harbor ATIF trajectory.
import { Client } from 'zeptos'
import { trajectory } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  plugins: [trajectory()],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// The trajectory shows each direct tool call, so Code Mode is off.
const session = await client.session.create({ id: 'main', orchestration: 'direct' })

await session.wait(await session.send({ prompt: 'Run both checks' }))

const document = await session.trajectory.get({ version: '1.0.0' })
```

In Zig, `plugins.trajectory()` adds `session.trajectory()`, whose `write` prints the document. In Swift, `session.actions("trajectory", as: Trajectory.Actions.self)` returns it as `JSON`. Examples: [`trajectory.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/trajectory.ts), [`trajectory.zig`](https://github.com/wevm/zeptos/blob/main/examples/trajectory.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/SessionTrajectory/main.swift).
