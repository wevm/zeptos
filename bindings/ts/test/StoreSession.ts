/**
 * One request of a session kept in a database, for `src/Store.test.ts`, as
 * `zig-out/bin/zeptos-store-session` runs it on the Zig SDK: it opens session SESSION on FILE with
 * `Store.sqlite`, or with `Store.postgres` when FILE is a `postgres` URL, and the workspace plugin
 * at the working directory, against the replay server at `ZEPTOS_ANTHROPIC_BASE_URL`. It sends PROMPT
 * as REQUEST, which returns the request the store already holds, and runs until the session
 * settles, with `--max-depth` until no agent runs either. It prints each of the session's tool
 * results as `tool <status>: <result>` and each request that ends as `<status> <message>`.
 *
 * Usage: `StoreSession.ts [--max-depth N] FILE SESSION REQUEST PROMPT`
 * @module
 */
import { DatabaseSync } from 'node:sqlite'
import { Pool } from 'pg'
import { Client, Event, Store } from 'zeptos'
import { workspace } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const all = process.argv.slice(2)
const maxDepth = all[0] === '--max-depth' ? Number(all[1]) : 0
const [file, id, requestId, prompt] = (maxDepth > 0 ? all.slice(2) : all) as [
  string,
  string,
  string,
  string,
]
const pool = file.startsWith('postgres') ? new Pool({ connectionString: file }) : undefined
const store = pool ? Store.postgres(pool) : Store.sqlite(new DatabaseSync(file))
// The log rows of earlier processes, which this one does not print.
const before = (await store.read(`log/${id}`, 0, Number.MAX_SAFE_INTEGER)).length
const client = Client.create({
  plugins: [workspace({ root: process.cwd() })],
  providers: [anthropic({ apiKey: 'fixture', baseUrl: process.env.ZEPTOS_ANTHROPIC_BASE_URL! })],
  store,
})
const session = await client.session.create({
  id,
  model: 'custom-claude',
  orchestration: 'direct',
  ...(maxDepth > 0 ? { maxDepth } : {}),
})
await session.send({ prompt, requestId })
await session.settle()
// The log holds what the session published since it opened, a resumed turn's events included,
// which `create` emits before a listener could attach.
for (const row of await store.read(`log/${id}`, before, Number.MAX_SAFE_INTEGER)) {
  const event = Event.fromWire(JSON.parse(row) as Event.Wire)
  if (event.type === 'tool.result')
    process.stdout.write(`tool ${event.payload.status}: ${event.payload.result}\n`)
  if (event.type === 'run.completed' || event.type === 'run.failed' || event.type === 'result') {
    const request = (await session.get({ requestId: event.requestId }))!
    process.stdout.write(
      `${request.status} ${request.result?.ok?.message ?? request.result?.error ?? ''}\n`,
    )
  }
}
await client.dispose()
await pool?.end()
