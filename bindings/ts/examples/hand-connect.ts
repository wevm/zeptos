/**
 * A hand behind a router: the machine dials in to the brain, since the brain cannot reach it, and
 * `hand({ connect })` returns the WebSocket the machine opened. The machine joins that WebSocket
 * to its own hand's once the brain speaks, however long after it dialed in. `connect` works the same for a container a Durable Object reaches. Both ends
 * run in this process here. Prints the call's status and the answer.
 * @module
 */
// Run a session's tool calls on a machine that dialed in.
import { WebSocket, WebSocketServer } from 'ws'
import { Client } from 'zeptos'
import { HandServer } from 'zeptos/hand'
import { hand } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

// The brain's side: machines that wait for a session. A real server authenticates each one.
const listener = new WebSocketServer({ host: '127.0.0.1', port: 0 })
const machine = Promise.withResolvers<globalThis.WebSocket>()
listener.on('connection', (socket) => machine.resolve(socket as unknown as globalThis.WebSocket))
await new Promise((resolve) => listener.once('listening', resolve))
const { port } = listener.address() as { port: number }

// The machine's side: a hand, joined to a WebSocket the machine opens.
const server = await HandServer.create({ listen: '127.0.0.1:0', name: 'mac', token: 'secret' })
const outward = new WebSocket(`ws://127.0.0.1:${port}`)
// A hand sends its tools as soon as it is connected, so the machine connects to its hand on the
// first message from the brain, which reads the answer.
outward.once('message', (first) => {
  const inward = new WebSocket(`ws://127.0.0.1:${server.address?.port}`, {
    headers: { authorization: 'Bearer secret' },
  })
  const open = new Promise<void>((resolve) => inward.once('open', () => resolve()))
  const forward = (data: unknown) => void open.then(() => inward.send(String(data)))
  forward(first)
  outward.on('message', forward)
  outward.on('close', () => inward.close())
  inward.on('message', (data) => outward.send(String(data)))
  inward.on('close', () => outward.close())
})

// The machine waits here, for as long as it takes until someone opens a session.
await machine.promise

const client = Client.create({
  plugins: [hand({ connect: () => machine.promise })],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})
const session = await client.session.create({
  harness: 'codex',
  model: 'gpt-6.1-sol',
  orchestration: 'direct',
})

const request = await session.send({ prompt: 'Say hi from the hand' })
for await (const event of session.events(request))
  if (event.type === 'tool.result')
    process.stdout.write(`${event.payload.tool} ${event.payload.status}\n`)
const finished = await session.wait(request)
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
await server.close()
listener.close()
