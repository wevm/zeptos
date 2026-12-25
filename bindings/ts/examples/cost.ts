/**
 * Prints an answer and what it cost at the provider's list price.
 *
 * Usage: `pnpm example examples/cost.ts`
 * @module
 */
// Print what a request cost.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})
const session = await client.session.create({ model: 'claude-opus-5-5' })

const finished = await session.wait(await session.send({ prompt: 'ping' }))
if (finished.result?.ok) {
  const { message, usage } = finished.result.ok
  process.stdout.write(`${message}\n$${usage.costUsd}\n`)
}

await client.dispose()
