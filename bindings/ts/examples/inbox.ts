/**
 * A session's inbox: `client.inbox.send` queues a prompt for the process that holds the session's
 * lease in a shared store, as `zeptos send` does. Here no process holds it, so the answer is
 * `unowned`, and this process creates the session with `inbox`, holds the lease, and runs the
 * prompt itself. While it holds the lease, `client.inbox.send` from another process sharing the
 * store is answered `queued` and runs here. Processes share a store such as `Store.sqlite` on one
 * file.
 * @module
 */
// Queue a prompt for the process that runs session main, or run it here when none does.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const answer = await client.inbox.send({ prompt: 'ping', requestId: 'r1', sessionId: 'main' })
process.stdout.write(`${answer}\n`)
if (answer === 'unowned' || answer === 'withdrawn' || answer === 'lost') {
  const session = await client.session.create({ id: 'main', inbox: true })
  const finished = await session.wait(await session.send({ prompt: 'ping', requestId: 'r1' }))
  process.stdout.write(`${finished.result?.ok?.message}\n`)
}

await client.dispose()
