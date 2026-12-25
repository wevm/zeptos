# Reasoning effort

`effort` sets the reasoning effort the model spends, as Claude Code's `--effort` and Codex CLI's `model_reasoning_effort` do, for a model of any provider. The provider decides which levels a model takes, and refuses the others:

```ts
// A session whose model spends high effort.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// Opus 5.5 spends medium effort by default.
const session = await client.session.create({ effort: 'high', model: 'claude-opus-5-5' })
```

`zeptos exec --effort high` does the same. Examples: [`effort.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/effort.ts), [`effort.zig`](https://github.com/wevm/zeptos/blob/main/examples/effort.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Effort/main.swift).
