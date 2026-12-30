/**
 * An agent on another provider than its parent's: a Claude session starts an agent on GPT, which
 * runs Codex CLI's prompt and tools with OpenAI's key. Prints the session's answer to the agent's
 * result, and where each agent runs.
 * @module
 */
// A Claude session whose agent runs on GPT, with that provider's own key.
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

await session.child.create({ model: 'gpt-6.1-sol', prompt: 'Say hello.', provider: 'openai' })

// The agent's result starts a request of the session, which answers it.
await session.settle()

for (const { harness, id, model, provider } of session.child.list())
  process.stdout.write(`agent ${id}: ${model} from ${provider} on ${harness}\n`)

await client.dispose()
