/**
 * A drive bound: `maxDrives` caps how many agents run their turns at once. The rest wait in
 * arrival order, and an agent gives its drive up when its turn ends. Prints each request's
 * answer.
 * @module
 */
import { Client } from 'zeptos'
import { workspace } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  plugins: [workspace({ root: '.' })],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})
// One agent at a time: the second agent starts once the first has finished.
const session = await client.session.create({ maxDepth: 1, maxDrives: 1 })
session.on('request', (request) => {
  if (request.result?.ok) process.stdout.write(`${request.result.ok.message}\n`)
})

await session.send({ prompt: process.argv[2] ?? 'Start two helpers at once' })
await session.settle()

await client.dispose()
