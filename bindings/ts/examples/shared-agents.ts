/**
 * A device switches the model of a session that a server runs, and prompts one of its agents. The
 * device follows the agent as a session of its own, with `inbox: false`. The program lists the
 * agents on a route of its own. One process holds the program and the device here, and `loopback`
 * takes the place of the network.
 *
 * Usage: `pnpm example examples/shared-agents.ts`
 * @module
 */
import { loopback } from 'zeptos/transports'
import { Client, Store } from 'zeptos'
import { server } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

// server.ts: run each session with agents, and list them on a route.
let agents: readonly { id: number; sessionId: string }[] = []
const brain = Client.create({
  plugins: [
    server({
      authorize: () => ({ caller: 'phone' }),
      host: {
        open: () => ({ maxDepth: 1, model: 'claude-opus-5-5', orchestration: 'direct' }),
        // An agent starts, ends and closes without an event of the session.
        rest: ({ session }) => void (agents = session.child.list()),
      },
      path: '/sync',
    }),
  ],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
  store: Store.memory(),
})
const app = {
  async fetch(request: Request) {
    if (new URL(request.url).pathname !== '/agents') return brain.server.fetch(request)
    return Response.json(agents.map(({ id, sessionId }) => ({ id, sessionId })))
  },
}

// Switch the model from a device, then prompt an agent and follow its turn.
const device = Client.create({
  providers: [],
  remote: Store.remote({
    transport: loopback({ server: app }),
    url: 'https://app.example.com/sync',
  }),
  store: Store.memory(),
})
const session = await device.session.create({ id: 'main' })
await session.settings({ model: 'claude-sonnet-5-5' })

const first = await session.wait(await session.send({ prompt: 'Have a helper say hello' }))
process.stdout.write(`${first.result?.ok?.model}: ${first.result?.ok?.message}\n`)

const listed = await app.fetch(new Request('https://app.example.com/agents'))
const [helper] = (await listed.json()) as { id: number; sessionId: string }[]
const agent = await device.session.create({ id: helper!.sessionId, inbox: false })

const ended = new Promise<string>((resolve) => {
  agent.on('request', ({ requestId, result }) => {
    if (requestId === 'bye' && result?.ok) resolve(result.ok.message)
  })
})
await session.child.send({ id: helper!.id, prompt: 'Now say bye.', requestId: 'bye' })
process.stdout.write(`agent ${helper!.id}: ${await ended}\n`)

await device.dispose()
await brain.dispose()
