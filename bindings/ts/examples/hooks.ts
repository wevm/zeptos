/**
 * Hooks: listeners that a client asks around a turn, on every harness. A `tool.call` listener reads
 * each `weather` call before it runs and adds context the model reads, and a `tool.result` listener
 * replaces its result. A listener may also deny a call, block a prompt, or keep a turn going at its
 * end.
 *
 * Usage: `pnpm example examples/hooks.ts PROMPT`
 * @module
 */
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

const session = await client.session.create()

const request = await session.send({ prompt: 'What is the weather in Paris?' })
for await (const event of session.events(request))
  if (event.type === 'tool.result')
    process.stdout.write(`${event.payload.tool}: ${event.payload.result}\n`)
const finished = await session.wait(request)
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
