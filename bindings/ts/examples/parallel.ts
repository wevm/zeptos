/**
 * Runs a reply's tool calls beside each other with `parallelTools`: two `sleep 0.5` Bash calls of
 * one reply finish in about half a second, where one after the other takes a second. Prints each
 * result in the order the reply called them, since they end in either order, then the answer,
 * and whether the batch took under 900 ms.
 *
 * Usage: `pnpm example examples/parallel.ts PROMPT`
 * @module
 */
// Run the tool calls of one reply beside each other.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  parallelTools: true,
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// `parallelTools` runs a reply's direct calls together, so the session opts out of Code Mode.
const session = await client.session.create({ orchestration: 'direct' })

const started = Date.now()
const request = await session.send({ prompt: 'Run both checks' })
const calls: string[] = []
const results = new Map<string, string>()
let answer = ''
for await (const event of session.events(request)) {
  if (event.type === 'tool.call') calls.push(event.payload.callId)
  if (event.type === 'tool.result')
    results.set(event.payload.callId, event.payload.result.trimEnd())
  if (event.type === 'assistant.message') answer = event.payload.text
}
for (const id of calls) process.stdout.write(`${results.get(id)}\n`)
process.stdout.write(`${answer}\n`)
process.stdout.write(`together: ${Date.now() - started < 900}\n`)

await client.dispose()
