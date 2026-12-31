/**
 * A program with routes of its own serves its users' sessions beside them. The program names the
 * client and the model of each session, and hears what the session does. One process holds the
 * program and a device here, and `loopback` takes the place of the network.
 *
 * Usage: `pnpm example examples/mount.ts`
 * @module
 */
import { loopback } from 'zeptos/transports'

// server.ts: serve sessions beside the program's own routes.
import { Client, Store } from 'zeptos'
import { server } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

// Each project has its own key, plugins, and listeners.
const project = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})
let turns = 0

const client = Client.create({
  plugins: [
    server({
      // Check the app's own login here. The server writes the author to each prompt.
      authorize: () => ({ author: 'ana', caller: 'phone' }),
      host: {
        event({ event }) {
          if (event.type === 'run.started') turns++
        },
        open: () => ({ client: project, model: 'claude-opus-5-5' }),
      },
      path: '/sync',
    }),
  ],
  providers: [],
  store: Store.memory(),
})

const app = {
  async fetch(request: Request) {
    if (new URL(request.url).pathname === '/turns') return Response.json({ turns })
    return client.server.fetch(request)
  },
}

const device = Client.create({
  providers: [],
  remote: Store.remote({
    transport: loopback({ server: app }),
    url: 'https://app.example.com/sync',
  }),
  store: Store.memory(),
})
const session = await device.session.create({ id: 'main' })
const request = await session.send({ prompt: 'ping' })
for await (const event of session.events(request)) {
  if (event.type === 'input.accepted')
    process.stdout.write(`${event.payload.meta?.by}: ${event.payload.input}\n`)
  if (event.type === 'assistant.message') process.stdout.write(`${event.payload.text}\n`)
}
const answer = await app.fetch(new Request('https://app.example.com/turns'))
process.stdout.write(`${await answer.text()}\n`)

await Promise.all([device.dispose(), client.dispose()])
