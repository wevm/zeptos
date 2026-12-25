/**
 * An agent tree: with `maxDepth` above 0 the model gets the agent tools and starts agents,
 * each an engine of its own in the same workspace. A child's completion starts its parent's next
 * request, and the host lists and closes children with `session.child`. The tree is saved in
 * the store, so a session created again with the same id gets its agents back. Prints each
 * request's answer, the tree, and the restored tree.
 * @module
 */
// The model may start agents one level deep, each a session of its own.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create({ maxDepth: 1 })

session.on('request', (request) => {
  if (request.result?.ok) process.stdout.write(`${request.result.ok.message}\n`)
})

await session.send({ prompt: 'Have a helper say hello' })

// `settle` resolves once no agent runs, so each completion's request has ended.
await session.settle()

for (const child of session.child.list()) {
  if (child.status === 'completed') await session.child.retain(child)
  process.stdout.write(`agent ${child.id} (${child.mode}, depth ${child.depth}): ${child.status}\n`)
}

await client.dispose()

// Another client on the same store resumes the session with its tree, and sends nothing.
const again = Client.create({ providers: client.providers, store: client.store })
const resumed = await again.session.create({ id: session.id, maxDepth: 1 })
for (const child of resumed.child.list())
  process.stdout.write(`restored agent ${child.id} (${child.mode}): ${child.status}\n`)
await again.dispose()
