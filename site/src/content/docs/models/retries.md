# Retries

The engine retries transient failures such as HTTP 429, HTTP 500 or a cut stream. Listen for `model.attempt.retrying` to follow each retry.

Each session adds its own jitter to spread retries, including long waits. Deadlines bound each attempt, tool call and permit. `limits.modelCalls` bounds the turn.

```ts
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
```

Examples: [`retries.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/retries.ts), [`retries.zig`](https://github.com/wevm/zeptos/blob/main/examples/retries.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Retries/main.swift).
