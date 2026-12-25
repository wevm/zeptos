/**
 * A hand at a private address: `HAND_URL` names it, `SANDBOX_TOKEN` signs in at the address, and
 * `HAND_TOKEN` is the hand's own. Prints the call's status and the answer.
 * @module
 */
// Run tool calls on a hand at an address that signs callers in, such as a cloud sandbox's.
import { Client } from 'zeptos'
import { hand } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

const client = Client.create({
  plugins: [
    hand({
      // The address checks this header, and the hand its own token.
      headers: { authorization: `Bearer ${process.env.SANDBOX_TOKEN}` },
      token: process.env.HAND_TOKEN!,
      // For example wss://build.example.com, in front of `zeptos hand --listen 0.0.0.0:8080`.
      url: process.env.HAND_URL!,
    }),
  ],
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
