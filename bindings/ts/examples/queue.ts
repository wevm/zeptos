/**
 * Sends a prompt while a request runs: it waits as `queued` and runs after it with the whole
 * conversation, or with `steer` goes into the running request's next model call instead. Prints
 * each request's end.
 *
 * Usage: `pnpm example examples/queue.ts follow|steer`
 * @module
 */
// Send a prompt while another runs: it waits as queued, or with steer joins the running request.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const first = await session.send({ prompt: 'Run the slow check', requestId: 'first' })
// Once the first request runs a tool, send the second beside it.
for await (const event of session.events(first)) if (event.type === 'tool.call') break

const steer = process.argv[2] === 'steer'
const second = await session.send({ prompt: 'Then summarize it', requestId: 'second', steer })

const finished = await session.wait(first) // or { requestId: 'first' }
process.stdout.write(`second: ${second.status}\n`)

for (const request of [finished, await session.wait(second)]) {
  if (request.result?.ok)
    process.stdout.write(`${request.requestId}: ${request.result.ok.message}\n`)
  else
    process.stdout.write(
      `${request.requestId}: ${request.status}${request.result?.steered ? ', steered' : ''}\n`,
    )
}

await client.dispose()
