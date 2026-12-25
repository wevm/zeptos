/**
 * A plugin of the host's own: `actions` adds a namespace to each session and `clientActions` one
 * to the client, both typed under the plugin's `id`. Prints both, then the answer to one request.
 * @module
 */
// A plugin with a namespace on the client and on each session.
import { Client, Plugin } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const notes = Plugin.from({
  actions: (context) => ({ title: () => `Session ${context.session.id}` }),
  clientActions: (context) => ({ open: () => context.client.sessions.size }),
  id: 'notes',
})

const client = Client.create({
  plugins: [notes],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create({ id: 'main' })

process.stdout.write(`${session.notes.title()}, ${client.notes.open()} open\n`)

const finished = await session.wait(await session.send({ prompt: 'ping' }))
process.stdout.write(`${finished.result?.ok?.message}\n`)
await client.dispose()
