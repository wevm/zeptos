/**
 * Keeps sessions in a SQLite database with `Store.sqlite`, so a session opened by a later client,
 * here after the first is disposed, resumes with the history the database holds.
 *
 * Usage: `pnpm example examples/sqlite.ts [FILE]`, where FILE defaults to `agent.db`
 * @module
 */
// Sessions in a SQLite file, which a later client resumes.
import { DatabaseSync } from 'node:sqlite'
import { Client, Store } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const database = new DatabaseSync(process.argv[2] ?? 'agent.db')
const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
  store: Store.sqlite(database),
})

const session = await client.session.create({ id: 'main' })

const hello = await session.wait(await session.send({ prompt: 'Say hello' }))

const log = await client.store.read('log/main', 0, 100) // the events as the engine wrote them
process.stdout.write(`${hello.result?.ok?.message}\nlogged: ${log.length}\n`)
await client.dispose()

// A new client on the same database: the session goes on where it stopped.
const later = Client.create({ providers: client.providers, store: Store.sqlite(database) })
const resumed = await later.session.create({ id: 'main' })
const again = await resumed.wait(await resumed.send({ prompt: 'Say it again' }))
process.stdout.write(`${again.result?.ok?.message}\n`)
await later.dispose()
