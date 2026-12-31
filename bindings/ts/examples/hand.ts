/**
 * A hand: the codex harness's tool calls run on a hand, such as `zeptos hand`, in place of a local
 * workspace, as `zeptos exec --hand` runs them. Here the hand is `zeptos hand --stdio`, which speaks one
 * JSON frame a line on its stdin and stdout. With `cells: 'hand'`, each Code Mode script runs there
 * too, and its call to the session's `weather` tool comes back here, where the session runs it.
 * Prints each `weather` call, each tool call's status, and the answer.
 * @module
 */
// Run the codex harness's tool calls on a hand over stdio, and a host tool beside them.
import { Client } from 'zeptos'
import { hand, tool } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'
import { z } from 'zod'

const client = Client.create({
  plugins: [
    hand({ cells: 'hand', command: 'zeptos hand --stdio' }),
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
session.on('events', (events) => {
  for (const event of events)
    if (event.type === 'tool.result')
      process.stdout.write(`${event.payload.tool} ${event.payload.status}\n`)
})

const finished = await session.wait(await session.send({ prompt: 'What is the weather in Paris?' }))
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
