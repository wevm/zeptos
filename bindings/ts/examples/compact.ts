/**
 * Compacts context: a session summarizes its history once a request's estimate nears the context
 * window, before the next model call, and `compact` summarizes it on demand
 * between requests. `compact` returns `busy` while a request runs.
 *
 * Usage: `pnpm example examples/compact.ts PROMPT`
 * @module
 */
// A smaller context window, and a summary on demand.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  // Compaction is due at the window less 33,000 tokens.
  compaction: { windowTokens: 200_000 },
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const request = await session.send({ prompt: 'Say hello' })

process.stdout.write(`while running: ${await session.compact()}\n`)
const finished = await session.wait(request)
process.stdout.write(`${finished.result?.ok?.message}\n`)
process.stdout.write(`after: ${await session.compact()}\n`)

await client.dispose()
