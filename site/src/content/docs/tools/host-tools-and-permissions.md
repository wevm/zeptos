# Host tools and permissions

The `tool()` plugin offers the model a tool the host runs. With `permissionMode: 'ask'`, `permit` runs before each call of a tool whose `effect` is not `none`. It returns nothing to allow the call, or the reason to deny it:

```ts
// A host tool the model may call, and a permit that allows only it.
import { Client } from 'zeptos/lite'
import { tool } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { z } from 'zod'

// `zeptos/lite` adds no default workspace, so harness tools such as Bash have nothing to run
// them.
const client = Client.create({
  permissionMode: 'ask',
  permit: (call) => (call.name === 'weather' ? undefined : 'Only the weather tool is allowed.'),
  plugins: [
    tool({
      description: 'Returns the weather in a city.',
      effect: 'external', // asks for a permit in ask mode, where 'none' never does
      input: z.object({ city: z.string() }),
      name: 'weather',
      // A real host would look the city up.
      run: () => 'Sunny, 21 °C',
      waits: true, // the call lasts until `run` ends, past any deadline
    }),
  ],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()
```

Each call receives a `signal`, which aborts when the host cancels the request. A tool with `waits: true` suits work of any length, such as a clone. No deadline ends its call, and a Code Mode script that awaits it does not yield. Examples: [`tools.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/tools.ts), [`tools.zig`](https://github.com/wevm/zeptos/blob/main/examples/tools.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/HostTools/main.swift).
