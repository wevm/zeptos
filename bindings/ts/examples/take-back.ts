/**
 * A prompt taken back on a device without a network. The device never tried to send it, so it ends
 * at once and never runs. A prompt that may be on its way is canceled on the server instead.
 *
 * Usage: `pnpm example examples/take-back.ts [URL]`, where URL is the server of `shared-server.ts`
 * @module
 */
import { Client, Store } from 'zeptos'

const client = Client.create({
  providers: [],
  remote: Store.remote({ url: process.argv[2] ?? 'https://brain.example.com' }),
  store: Store.memory(),
})
const session = await client.session.create({ id: 'main' })

// No server answers, so the prompt waits on this device.
const request = await session.send({ prompt: 'wrong' })
process.stdout.write(`${request.status}, ${session.pending().length} unsent\n`)

await session.cancel(request)
const ended = await session.wait(request)
process.stdout.write(`${ended.status}, ${session.pending().length} unsent\n`)

await client.dispose()
