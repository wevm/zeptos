/**
 * Sends a provider's requests through a transport the host writes. This one prints each request's
 * method and path, then sends it on with `fetch`, as a proxy or a bridge to another process would
 * answer it.
 *
 * Usage: `pnpm example examples/transport.ts PROMPT`
 * @module
 */
// A transport that prints each request, then sends it on with `fetch`.
import { Client, Transport } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const transport = Transport.from({
  request(request) {
    process.stdout.write(`transport: ${request.method} ${new URL(request.url).pathname}\n`)
    return fetch(request.url, {
      body: request.body,
      headers: request.headers,
      method: request.method,
      redirect: 'manual',
      signal: request.signal,
    })
  },
  type: 'http',
})

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY, transport })],
})

const session = await client.session.create()
const finished = await session.wait(await session.send({ prompt: process.argv[2] ?? 'ping' }))
if (finished.result?.ok) process.stdout.write(`${finished.result.ok.message}\n`)
else {
  process.stderr.write(`zeptos: ${finished.result?.error}\n`)
  process.exitCode = 1
}

await client.dispose()
