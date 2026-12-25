# History

Read a page of committed events without starting another turn. A store can serve the transcript even after the session closes.

## Read a transcript

```ts
// Continue from a committed cursor after the client closes.
import { Client, Store } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const store = Store.memory()
const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
  store,
})
const session = await client.session.create()
await session.wait(await session.send({ prompt: 'Say hello.' }))
const first = await session.history({ limit: 1 })
const sessionId = session.id
await client.dispose()

let page = first
while (page.hasMore) {
  page = await Store.history(store, { after: page.next, sessionId })
}
process.stdout.write(`${page.next} committed events\n`)
```

`after` starts at zero. Each page holds up to 100 events by default. Set `limit` from 1 to 500. A `partial` page signals missing earlier history from an older journal.

## Follow live work

Subscribe to `history` before reading the first page. Keep a cursor per session ID. Read until `next` reaches the notice’s `through`. Both count committed rows. Zig uses `on_history` and needs a store.

Use `session.child.history({ id })` for a [child](/docs/agents/child-sessions). `Store.history` takes the stable session ID and needs no lease. For recovery across processes, choose a [persistent store](/docs/sessions/session-logs).
