/**
 * Offers the model a tool the host defines and runs, and answers a permit
 * before each call: `permissionMode: 'ask'` asks before every call of a tool whose effect is not
 * `none`, and the permit allows only `weather`. The client comes from `zeptos/lite`, which gives
 * no default plugins, so the model's only tools to run are the host's.
 *
 * Usage: `pnpm example examples/tools.ts PROMPT`
 * @module
 */
// A host tool the model may call, and a permit that allows only it.
import { Client } from 'zeptos/lite'
import { tool } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { z } from 'zod'

// `zeptos/lite` adds no default workspace, so the harness offers none of its own tools.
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

const request = await session.send({ prompt: 'What is the weather in Paris?' })
for await (const event of session.events(request))
  if (event.type === 'tool.result')
    process.stdout.write(`${event.payload.tool}: ${event.payload.result}\n`)
const finished = await session.wait(request)
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
