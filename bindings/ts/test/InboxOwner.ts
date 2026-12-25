/**
 * A process that holds a session's inbox lease on a SQLite store, for `src/Inbox.test.ts`: it
 * creates session `s1` with `inbox` on the database at the first argument, with the lease the
 * second argument names in ms, against the replay server at `REPLAY_URL`, prints `ready`, and
 * serves until it is killed.
 * @module
 */
import { DatabaseSync } from 'node:sqlite'
import { Client, Store } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const database = new DatabaseSync(process.argv[2]!)
const client = Client.create({
  providers: [anthropic({ apiKey: 'fixture', baseUrl: process.env.REPLAY_URL! })],
  store: Store.sqlite(database),
})
await client.session.create({ id: 's1', inbox: true, leaseMs: Number(process.argv[3]) })
process.stdout.write('ready\n')
