/**
 * Runs a session on a local model through `zeptos-sim`, for free, and scripts a fault into it first: a
 * queued HTTP 429 answers the first model call, the session retries, and the model answers the
 * retry. A UI or test harness queues replies and faults the same way, at `/zeptos-sim/queue`.
 *
 * Start `zeptos-sim forward http://127.0.0.1:11434 --model qwen3:1.7b --port 7373` first.
 *
 * @module
 */
// A session on a local model through zeptos-sim, which forwards each model call to Ollama.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

// The forwarder runs first:
// `zeptos-sim forward http://127.0.0.1:11434 --model qwen3:1.7b --port 7373`.
const client = Client.create({ providers: [anthropic({ baseUrl: 'http://localhost:7373' })] })

const session = await client.session.create()

// One recorded exchange in `zeptos-mock`'s fixture format: a rate limit with a 100 ms retry delay.
const queued = await fetch('http://localhost:7373/zeptos-sim/queue', {
  body: JSON.stringify([
    {
      request: { method: 'POST', path: '/v1/messages' },
      response: {
        body: JSON.stringify({
          error: { message: 'queued by zeptos-sim', type: 'rate_limit_error' },
          type: 'error',
        }),
        headers: { 'content-type': 'application/json', 'retry-after-ms': '100' },
        status: 429,
      },
    },
  ]),
  headers: { 'content-type': 'application/json' },
  method: 'POST',
})
if (!queued.ok) throw new Error(`zeptos-sim answered ${queued.status} to the queued fault.`)

const request = await session.send({ prompt: 'ping' })
for await (const event of session.events(request))
  if (event.type === 'model.attempt.retrying') {
    const retry = event.payload
    process.stdout.write(
      `${retry.errorClass}: attempt ${retry.nextAttempt} of ${retry.maxAttempts}\n`,
    )
  }
const finished = await session.wait(request)
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
