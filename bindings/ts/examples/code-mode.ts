/**
 * Code Mode, the default: the codex harness offers the model its `exec` and `wait`, and the model
 * calls its tools from a JavaScript cell, which runs in a Zembed sandbox, as in `zeptos exec`. The
 * default workspace runs each harness tool a cell calls, and the host's own
 * tools join them: `exec`'s description declares `weather`, and a cell calls it as
 * `tools.weather(input)`. A session with `orchestration: 'direct'` offers each tool itself
 * instead. Prints each `weather` call the host runs, each tool call's status, and the answer.
 * @module
 */
// A codex session whose model calls the host's weather tool from a JavaScript cell.
import { Client } from 'zeptos'
import { tool } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'
import { z } from 'zod'

const client = Client.create({
  plugins: [
    tool({
      description: 'Returns the weather in a city.',
      effect: 'none',
      input: z.object({ city: z.string() }),
      name: 'weather',
      // A real host would look the city up.
      run: (input) => {
        process.stdout.write(`weather ${input.city}\n`)
        return 'Sunny, 21 °C'
      },
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

const session = await client.session.create({ harness: 'codex', model: 'custom-gpt' })

// A cell is one `exec` call. Each call it makes sends events too, with the `exec` call's id as
// `parentCallId`.
session.on('events', (events) => {
  for (const event of events)
    if (event.type === 'tool.result')
      process.stdout.write(`${event.payload.tool} ${event.payload.status}\n`)
})

const finished = await session.wait(await session.send({ prompt: 'What is the weather in Paris?' }))
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
