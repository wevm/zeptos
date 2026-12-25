/**
 * An app on one of a user's devices, with `shared-server.ts` behind `https://brain.example.com`.
 * The app has no API key. Its prompt shows at once, also offline, and runs on the server. Each
 * other device that opens the session shows the same turn.
 *
 * Usage: `pnpm example examples/shared.ts [FILE]`, where FILE defaults to `sessions.db`
 * @module
 */
// app.ts: the same sessions on every device, each with its own copy.
import { DatabaseSync } from 'node:sqlite'
import { Client, Store } from 'zeptos'
import { relay } from 'zeptos/channels'

const access = {
  headers: { authorization: `Bearer ${process.env.BRAIN_TOKEN}` },
  url: 'https://brain.example.com',
}
const client = Client.create({
  channel: relay(access),
  providers: [],
  remote: Store.remote(access),
  store: Store.sqlite(new DatabaseSync(process.argv[2] ?? 'sessions.db')),
})

const session = await client.session.create({ id: 'main' })

const request = await session.send({ meta: { by: 'ana' }, prompt: 'ping' })
process.stdout.write(`${request.status}: ${session.pending()[0]?.prompt}\n`)

for await (const event of session.events(request)) {
  if (event.type === 'input.accepted')
    process.stdout.write(`${event.payload.meta?.by}: ${event.payload.input}\n`)
  if (event.type === 'assistant.message') process.stdout.write(`${event.payload.text}\n`)
}

await client.dispose()
