/**
 * Switches models: `settings` names the model for the requests that start after it. A request that
 * runs keeps its model to its end, and one queued behind it starts on the new model with the whole
 * conversation. Prints each request's model and answer.
 * @module
 */
// Run the second request on another model, with the whole conversation.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create({ model: 'claude-opus-5-5' })

const first = await session.send({ prompt: 'Run the slow check', requestId: 'first' })

// Once the first request runs a tool, switch the model and queue the second.
for await (const event of session.events(first)) if (event.type === 'tool.call') break

await session.settings({ model: 'claude-sonnet-5-5' })
const second = await session.send({ prompt: 'Then summarize it', requestId: 'second' })

for (const request of [first, second]) {
  const finished = await session.wait(request)
  process.stdout.write(
    `${finished.requestId}: ${finished.result?.ok?.model}: ${finished.result?.ok?.message}\n`,
  )
}

await client.dispose()
