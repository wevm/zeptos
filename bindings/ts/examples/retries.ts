/**
 * Retries a model call that fails with a transient error, such as HTTP 500 or an overloaded
 * stream, after a wait, within the same request. Each retry prints as its
 * `model.attempt.retrying` event announces it, then the answer. Each session jitters its waits
 * with its own seed, and the sessions of a provider share one limiter.
 *
 * Usage: `pnpm example examples/retries.ts PROMPT`
 * @module
 */
// Print each retry of a failed model call.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  // How long an attempt, a tool call, and a permit may take before they fail.
  deadlines: { attemptMs: 1_800_000, permitMs: 1_800_000, toolMs: 900_000 },
  // The most model calls one turn sends before it fails with the `model_calls` code.
  limits: { modelCalls: 500 },
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
  // A fixed seed repeats each retry's jitter, for a test. Without one each session draws one.
  retrySeed: process.env.ZEPTOS_RETRY_SEED ? Number(process.env.ZEPTOS_RETRY_SEED) : undefined,
})

const session = await client.session.create()

const request = await session.send({ prompt: 'ping' })
for await (const event of session.events(request))
  if (event.type === 'model.attempt.retrying') {
    const retry = event.payload
    const ms = retry.delayNs / 1_000_000
    process.stdout.write(
      `${retry.errorClass}: attempt ${retry.nextAttempt} of ${retry.maxAttempts} in ${ms} ms\n`,
    )
  }
const finished = await session.wait(request)
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
