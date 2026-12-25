/**
 * Asks for an answer that follows a JSON Schema, as Claude Code's `--json-schema` and Codex CLI's
 * `--output-schema` do, and reads it as `output`.
 *
 * Usage: `pnpm example examples/structured-output.ts PROMPT`
 * @module
 */
// A session whose answers follow a JSON Schema.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// The model answers with a StructuredOutput call that the engine checks against the schema.
const session = await client.session.create({
  model: 'claude-opus-5-5',
  outputSchema: {
    additionalProperties: false,
    properties: { city: { type: 'string' }, population: { type: 'integer' } },
    required: ['city', 'population'],
    type: 'object',
  },
})

const request = await session.send({ prompt: process.argv[2] ?? 'Capital of France?' })
const finished = await session.wait(request)
process.stdout.write(`${JSON.stringify(finished.result?.ok?.output)}\n`)

await client.dispose()
