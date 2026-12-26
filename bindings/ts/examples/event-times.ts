/**
 * Reads how long a turn took from the time on its stored events.
 *
 * Usage: `pnpm example examples/event-times.ts`
 * @module
 */
import { Client, Store } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
  store: Store.memory(),
})
const session = await client.session.create({ id: 'main' })
await session.wait(await session.send({ prompt: 'ping' }))

// The store keeps the time of each event, so a later process reads the same ones.
const { events } = await Store.history(client.store, { sessionId: 'main' })
const [first, last] = [events[0]?.at, events.at(-1)?.at]
if (first === undefined || last === undefined) throw new Error('An event has no time.')
process.stdout.write(`answered in under ${Math.floor((last - first) / 1000) + 1} s\n`)

await client.dispose()
