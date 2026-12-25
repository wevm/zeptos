/**
 * Creates a client and a session, sends one prompt, and prints the answer as it streams.
 * @module
 */
// One session on Anthropic, and one request with its answer streamed to stdout.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const request = await session.send({ prompt: 'Explain what a monad is' })
for await (const event of session.events(request))
  if (event.type === 'assistant.delta') process.stdout.write(event.payload.text)

process.stdout.write('\n')
await client.dispose()
