/**
 * Sets the reasoning effort a session's model spends, as Claude Code's `--effort` and Codex CLI's
 * `model_reasoning_effort` do, in place of the harness's default for the model.
 *
 * Usage: `pnpm example examples/effort.ts PROMPT`
 * @module
 */
// A session whose model spends high effort.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// Opus 5.5 spends medium effort by default.
const session = await client.session.create({ effort: 'high', model: 'claude-opus-5-5' })

const request = await session.send({
  prompt: process.argv[2] ?? 'Prove that there are infinitely many primes',
})
const finished = await session.wait(request)
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
