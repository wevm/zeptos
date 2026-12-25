# Requests

A session runs one request at a time. A prompt sent while one runs waits as `queued`, and with `steer` it joins the running request's next model call. `wait`, `get`, and `cancel` take a request or its `requestId`, and sending a `requestId` again returns the request already sent:

```ts
// Send a prompt while another runs: it waits as queued, or with steer joins the running request.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const first = await session.send({ prompt: 'Run the slow check', requestId: 'first' })
// Once the first request runs a tool, send the second beside it.
for await (const event of session.events(first)) if (event.type === 'tool.call') break

const steer = process.argv[2] === 'steer'
const second = await session.send({ prompt: 'Then summarize it', requestId: 'second', steer })

const finished = await session.wait(first) // or { requestId: 'first' }
```

A queued request can be moved: `session.move({ requestId, before })` puts it right before another queued request, and without `before` at the back. It answers `moved` or `not-queued`, and the same move again changes nothing. `session.replace` edits a queued request's prompt.

Examples: [`queue.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/queue.ts), [`queue.zig`](https://github.com/wevm/zeptos/blob/main/examples/queue.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Queue/main.swift).
