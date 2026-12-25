# Session logs

Save a session in SQLite to resume it from another process. The default TypeScript store keeps events in memory only.

## Save a turn

```ts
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
```

## Choose a store

[TypeScript](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/sqlite.ts), [Zig](https://github.com/wevm/zeptos/blob/main/examples/sqlite.zig) and [Swift](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/SQLiteStore/main.swift) share the SQLite format. [TypeScript](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/postgres.ts), [Zig](https://github.com/wevm/zeptos/blob/main/examples/server.zig) and [Swift](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/PostgresStore/main.swift) also support Postgres. TypeScript offers `Store.durableObject` for Workers.

Built-in stores check the [inbox](/docs/sessions/inbox) owner in the same transaction as each leased write. Custom stores need `appendFenced` (`append_fenced` in Zig) for that guarantee. A takeover cannot undo a tool call that already started.

Use [history](/docs/sessions/history) to read committed events without taking the lease.
