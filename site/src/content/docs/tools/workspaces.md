# Workspaces

The `workspace()` plugin runs the harness's Read, Write, Edit, and Bash tools in a directory, through `zeptos-workspace.wasm`, the Zig code `zeptos` runs. A client from `zeptos` has one in the current directory by default, and `defaults: []` removes it. Read also returns PNG, JPEG, GIF and WebP images of up to 2,000 pixels a side, PDFs of up to 10 pages, and Jupyter notebooks with their outputs. Bash starts commands in the background, and the model reads a notice when one ends:

```ts
// The model starts a command in the background, and each tool result and message prints.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

// The default plugins give each session a workspace in the current directory.
const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// The model starts the background job with a direct Bash call, so Code Mode is off.
const session = await client.session.create({ orchestration: 'direct' })

const request = await session.send({ prompt: 'Run the slow check in the background' })
for await (const event of session.events(request)) {
  if (event.type === 'tool.result')
    process.stdout.write(`${event.payload.tool} ${event.payload.status}\n`)
  if (event.type === 'assistant.message') process.stdout.write(`${event.payload.text}\n`)
}
```

Examples: [`background.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/background.ts), [`background.zig`](https://github.com/wevm/zeptos/blob/main/examples/background.zig), the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Background/main.swift), and [`basic.zig`](https://github.com/wevm/zeptos/blob/main/examples/basic.zig) and the Swift [`Basic`](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Basic/main.swift) for a whole agent.
