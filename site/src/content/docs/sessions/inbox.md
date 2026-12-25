# Inbox

A session holds a lease in the store when created with `inbox: true` or on a client with its own store, and `inbox: false` opts out. `client.inbox.send` from any process on the same store queues a prompt for it and returns the answer, as `zeptos send` does, or `unowned` when no process holds the lease. A session whose lease another process took closes before its next operation:

```ts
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
```

`client.inbox.cancel({ requestId, sessionId })` cancels a request on the owner as `session.cancel` does, `client.inbox.steer` steers a queued one into its running turn, and `client.inbox.move({ requestId, before, sessionId })` moves a queued one as `session.move` does. Each returns the owner's answer, such as `cancelled` or `not-queued`, or `unowned` when no process holds the lease.

The Zig form is `client.inbox().send(.{ ... })`, with `cancel`, `steer`, and `move` beside it. Examples: [`inbox.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/inbox.ts), [`inbox.zig`](https://github.com/wevm/zeptos/blob/main/examples/inbox.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/InboxSend/main.swift).
