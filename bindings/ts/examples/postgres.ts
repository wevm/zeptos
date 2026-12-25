/**
 * Keeps sessions in Postgres with `Store.postgres` over a `pg` pool, so a session opened by a later
 * client, here after the first is disposed, resumes with the history the database holds.
 *
 * Usage: `pnpm example examples/postgres.ts DATABASE_URL`
 * @module
 */
import { Client, Store } from 'zeptos'
import { anthropic } from 'zeptos/providers'
import { Pool } from 'pg'

const pool = new Pool({ connectionString: process.argv[2] ?? process.env.DATABASE_URL })
const providers = [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })]
const id = crypto.randomUUID()

const first = Client.create({ providers, store: Store.postgres(pool) })
const session = await first.session.create({ id })
const hello = await session.wait(await session.send({ prompt: 'Say hello' }))
process.stdout.write(`${hello.result?.ok?.message}\n`)
await first.dispose()

// A new client on the same database: the session goes on where it stopped.
const second = Client.create({ providers, store: Store.postgres(pool) })
const resumed = await second.session.create({ id })
const again = await resumed.wait(await resumed.send({ prompt: 'Say it again' }))
process.stdout.write(`${again.result?.ok?.message}\n`)
await second.dispose()
await pool.end()
