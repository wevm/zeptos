# Structured output

`outputSchema` asks for answers that follow a JSON Schema, as Claude Code's `--json-schema` and Codex CLI's `--output-schema` do. The answer arrives as `output` in each request's result:

```ts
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
```

`zeptos exec --output-schema schema.json` does the same and prints the output on its own line. Examples: [`structured-output.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/structured-output.ts), [`structured_output.zig`](https://github.com/wevm/zeptos/blob/main/examples/structured_output.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/StructuredOutput/main.swift).
