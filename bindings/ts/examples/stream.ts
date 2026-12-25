/**
 * Streams the session's deltas live with the `stream()` plugin: assistant text and each tool
 * call's input reach `live` listeners as the model writes them, with seq 0, and the log keeps only
 * the finished messages and calls.
 *
 * Usage: `pnpm example examples/stream.ts PROMPT`
 * @module
 */
// Print each piece of text and tool input as the model writes it.
import { Client } from 'zeptos'
import { stream, tool } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { z } from 'zod'

const client = Client.create({
  plugins: [
    tool({
      description: 'Returns the weather in a city.',
      effect: 'none',
      input: z.object({ city: z.string() }),
      name: 'weather',
      // A real host would look the city up.
      run: () => 'Sunny, 21 °C',
    }),
    stream({ toolInput: true }),
  ],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

// Live pieces print as they arrive. The log keeps the rest.
session.on('live', (events) => {
  for (const event of events)
    if (event.type === 'tool.input.delta') process.stdout.write(`input: ${event.payload.text}\n`)
    else if (event.type === 'assistant.delta') process.stdout.write(`text: ${event.payload.text}\n`)
})

const request = await session.send({ prompt: 'What is the weather in Paris?' })
await session.wait(request)
await session.settle()
const log = await client.store.read(`log/${session.id}`, 0, 100)
process.stdout.write(`logged: ${log.length}\n`)

await client.dispose()
