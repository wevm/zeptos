/**
 * A lead that picks the provider of its agents: with two providers on the client, `spawn_agent`
 * lists both with their models, and the Claude lead starts an agent on GPT, which spends on
 * OpenAI's key. Prints the lead's answer, and where the agent runs.
 * @module
 */
// Claude may start agents on each provider of the client, here GPT.
import { Client } from 'zeptos'
import { anthropic, openai } from 'zeptos/providers'

const client = Client.create({
  providers: [
    anthropic({ apiKey: process.env.ANTHROPIC_API_KEY }),
    openai({ apiKey: process.env.OPENAI_API_KEY }),
  ],
})

const session = await client.session.create({ maxDepth: 1 })

session.on('request', (request) => {
  if (request.result?.ok) process.stdout.write(`${request.result.ok.message}\n`)
})

// The model reads the providers and their models from its `spawn_agent` tool.
await session.send({ prompt: 'Have GPT say hello' })
await session.settle()

for (const { harness, id, model, provider } of session.child.list())
  process.stdout.write(`agent ${id}: ${model} from ${provider} on ${harness}\n`)

await client.dispose()
