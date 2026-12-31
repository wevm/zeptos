/**
 * A turn that the host ends itself. The host stops the first reply once it has read enough and
 * sends the prompt that follows. With `note: false`, the model does not read that its turn was
 * interrupted. `examples/stop.zig` is the same program on the Zig SDK.
 *
 * Usage: `pnpm example examples/stop.ts`
 * @module
 */
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})
const session = await client.session.create()

const { requestId } = await session.send({ prompt: 'Which database should I use?' })
// The host has read enough once the reply begins.
for await (const event of session.events({ requestId })) if (event.type === 'assistant.delta') break
await session.cancel({ note: false, requestId })
const stopped = await session.wait({ requestId })
process.stdout.write(`first: ${stopped.status}\n`)

const done = await session.wait(await session.send({ prompt: 'Use Postgres.' }))
process.stdout.write(`second: ${done.result?.ok?.message}\n`)

await client.dispose()
