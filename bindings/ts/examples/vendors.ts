/**
 * Sends one prompt to a vendor of `zeptos/providers`, or to one `Provider.define` adds as data.
 * The model picks its harness and its context window.
 *
 * Usage: `pnpm example examples/vendors.ts [groq|acme MODEL [PROMPT]]`
 * @module
 */
// A vendor from the index, and one the index does not list.
import { Client, Provider } from 'zeptos'
import { groq } from 'zeptos/providers'

const acme = Provider.define({
  baseUrl: 'https://api.acme.example/v1',
  id: 'acme',
  models: { 'acme-large': { contextWindow: 200_000 } },
})

const client = Client.create({
  providers: [
    groq({ apiKey: process.env.GROQ_API_KEY }),
    acme({ apiKey: process.env.ACME_API_KEY }),
  ],
})
const session = await client.session.create({ model: 'openai/gpt-oss-120b', provider: 'groq' })

// The arguments run another model in its place.
const [vendor, model, prompt = 'ping'] = process.argv.slice(2)
const provider = vendor === 'acme' ? 'acme' : 'groq'
const chosen = model ? await client.session.create({ model, provider }) : session

const finished = await chosen.wait(await chosen.send({ prompt }))
if (finished.result?.ok) process.stdout.write(`${finished.result.ok.message}\n`)
else {
  process.stderr.write(`zeptos: ${finished.result?.error}\n`)
  process.exitCode = 1
}

await client.dispose()
