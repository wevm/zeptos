# Hooks

`client.on` adds a listener that the client asks at five points of a turn, on every harness: `session.start`, `prompt.submit`, `tool.call`, `tool.result`, and `turn.end`. A listener returns what should change, or nothing. `event.tool` is the harness's name for the tool, and `event.command` holds a shell command on every harness:

```ts
// A listener that adds context before a tool call, and one that replaces the result.
import { Client } from 'zeptos/lite'
import { tool } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { z } from 'zod'

const client = Client.create({
  plugins: [
    tool({
      description: 'Returns the weather in a city.',
      input: z.object({ city: z.string() }),
      name: 'weather',
      run: () => 'Sunny, 21 °C',
    }),
  ],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

client.on('tool.call', (event) => {
  // A guard returns `{ deny: 'why' }`, and nothing leaves the call as it is.
  if (event.tool !== 'weather') return
  process.stdout.write(`tool.call: ${event.tool} ${JSON.stringify(event.input)}\n`)
  return { context: 'Give temperatures in Celsius.' }
})
client.on('tool.result', (event) => {
  if (event.tool === 'weather') return { result: 'Sunny, 21 °C, checked by a hook' }
})
```

| Event | Asked | May return |
| --- | --- | --- |
| `session.start` | Before the first prompt after a session opens | `context` |
| `prompt.submit` | Before a model reads a prompt, also one sent with `steer` or by an agent | `context`, or `deny` to block the prompt |
| `tool.call` | Before each tool call, also one in a Code Mode cell | `context`, `input`, `decision`, or `deny` to stop the call |
| `tool.result` | After each tool call that succeeded | `context`, or `result` to replace the result |
| `turn.end` | When the model would end its turn | `continue`, a reason to go on, up to eight times a turn |

Listeners run in order, and each reads the input that the ones before it changed. A `tool.call` listener that throws or misses `deadlines.hookMs` denies its call. Any other failure adds nothing, and `client.on('error')` reports both. The tool calls of agents reach the listeners too, with an `agentId`.

After a crash, a listener whose answer was not stored is asked again, so its effects must be safe to repeat. Examples: [`hooks.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/hooks.ts), [`hooks.zig`](https://github.com/wevm/zeptos/blob/main/examples/hooks.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/ToolHooks/main.swift).
