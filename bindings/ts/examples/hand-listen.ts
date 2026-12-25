/**
 * A brain and its hand in one process: `HandServer` listens on a loopback port as `zeptos hand
 * --listen` does, and a session with the `hand()` plugin attaches to it with the token, so its
 * `exec_command` call runs on the hand. Prints the call's status and the answer.
 * @module
 */
// Serve a hand on a loopback port, and run a session whose tool calls execute there.
import { Client } from 'zeptos'
import { HandServer } from 'zeptos/hand'
import { hand } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

const server = await HandServer.create({ listen: '127.0.0.1:0', name: 'h1', token: 'secret' })

const client = Client.create({
  plugins: [hand({ token: 'secret', url: `ws://127.0.0.1:${server.address?.port}` })],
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
