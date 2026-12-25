# Model switching

`settings` sets the model for the requests that start after it. A running request keeps its model:

```ts
// Run the second request on another model, with the whole conversation.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create({ model: 'claude-opus-5-5' })

const first = await session.send({ prompt: 'Run the slow check', requestId: 'first' })

// Once the first request runs a tool, switch the model and queue the second.
for await (const event of session.events(first)) if (event.type === 'tool.call') break

await session.settings({ model: 'claude-sonnet-5-5' })
const second = await session.send({ prompt: 'Then summarize it', requestId: 'second' })
```

`zeptos exec --resume ID -m MODEL` does the same. Examples: [`switch.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/switch.ts), [`switch.zig`](https://github.com/wevm/zeptos/blob/main/examples/switch.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/ModelSwitch/main.swift).
