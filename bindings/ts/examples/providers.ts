/**
 * Sends one prompt on any provider the package ships, each with the harness its protocol runs:
 * `anthropic` with the Claude Code harness, `plain` on Anthropic with a system prompt and no
 * tools, `openai` with the Codex harness over Responses, `compatible` with the generic harness,
 * Codex's prompt and tools over Chat Completions, `ollama` with the same harness on a local
 * server, `google` with the gemini harness over Interactions, `xai` with the grok harness, and
 * `gateway`, a provider built with `Provider.from`.
 *
 * Usage: `pnpm example examples/providers.ts PROVIDER MODEL PROMPT`
 * @module
 */
// Six providers on one client, and a session on any of them.
import { Client, Provider } from 'zeptos'
import { anthropic, google, ollama, openai, openaiCompatible, xai } from 'zeptos/providers'
import { http } from 'zeptos/transports'

const client = Client.create({
  providers: [
    anthropic({ apiKey: process.env.ANTHROPIC_API_KEY }),
    openai({ apiKey: process.env.OPENAI_API_KEY }),
    google({ apiKey: process.env.GEMINI_API_KEY }),
    // Any server that speaks Chat Completions, such as vLLM or llama.cpp.
    openaiCompatible({ baseUrl: 'http://localhost:8080/v1' }),
    ollama(),
    xai({ apiKey: process.env.XAI_API_KEY }),
    // A gateway in front of Anthropic, with its own credential.
    Provider.from({
      baseUrl: 'https://gateway.example',
      headers: () => ({ 'x-api-key': process.env.GATEWAY_API_KEY ?? '' }),
      id: 'gateway',
      transport: http(),
    }),
  ],
})
const claude = await client.session.create() // the first provider, on the claude harness
const codex = await client.session.create({
  harness: 'codex',
  model: 'gpt-6.1-sol',
  provider: 'openai',
})

const [name = 'anthropic', model = 'claude-opus-5-5', prompt = 'ping'] = process.argv.slice(2)
const session = await (() => {
  if (name === 'anthropic') return claude
  if (name === 'plain')
    return client.session.create({ harness: 'plain', model, system: 'Answer in one line.' })
  if (name === 'openai')
    return model === 'gpt-6.1-sol'
      ? codex
      : client.session.create({ harness: 'codex', model, provider: 'openai' })
  if (name === 'compatible')
    return client.session.create({ harness: 'generic', model, provider: 'openaiCompatible' })
  if (name === 'ollama')
    return client.session.create({ harness: 'generic', model, provider: 'ollama' })
  if (name === 'xai') return client.session.create({ harness: 'grok', model, provider: 'xai' })
  if (name === 'google')
    return client.session.create({ harness: 'gemini', model, provider: 'google' })
  if (name === 'gateway') return client.session.create({ model, provider: 'gateway' })
  throw new Error(`unknown provider ${name}`)
})()

const finished = await session.wait(await session.send({ prompt }))
if (finished.result?.ok) process.stdout.write(`${finished.result.ok.message}\n`)
else {
  process.stderr.write(`zeptos: ${finished.result?.error}\n`)
  process.exitCode = 1
}

await client.dispose()
