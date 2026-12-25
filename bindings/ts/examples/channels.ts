/**
 * Presence between a user's devices, with `shared-server.ts` behind `https://brain.example.com`:
 * the app says that Ana is typing, and every device on the session shows it, this one too. No
 * store keeps such a message, and a channel may lose one, so the app repeats it while it holds.
 * @module
 */
// app.ts: show who is typing on every device.
import { Client, Store } from 'zeptos'
import { relay } from 'zeptos/channels'

const access = {
  headers: { authorization: `Bearer ${process.env.BRAIN_TOKEN}` },
  url: 'https://brain.example.com',
}
const channel = relay(access)
const client = Client.create({
  channel, // also carries each reply as the model writes it
  providers: [],
  remote: Store.remote(access),
  store: Store.memory(),
})

const shown = Promise.withResolvers<string>()
const stop = channel.subscribe('sessions/main/typing', (name) => shown.resolve(name))

const typing = setInterval(() => void channel.publish('sessions/main/typing', 'ana'), 500)
process.stdout.write(`${await shown.promise} is typing\n`)

clearInterval(typing)
stop()
await client.dispose()
