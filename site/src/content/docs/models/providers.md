# Providers

A provider holds a vendor's base URL and credentials, so the engine never holds a token. `zeptos/providers` has a function for each of more than 300 vendors, and a bundler keeps only those an application imports. The [provider list](/models/provider-list) names each one with the variable of its key, and says how far zeptos has checked it. `Provider.define` adds any other vendor as data:

```ts
// A vendor from the index, and one the index does not list.
import { Client, Provider } from 'zeptos'
import { groq } from 'zeptos/providers'

const acme = Provider.define({
  baseUrl: 'https://api.acme.example/v1',
  id: 'acme',
  models: { 'acme-large': { contextWindow: 200_000 } },
})

const client = Client.create({
  providers: [
    groq({ apiKey: process.env.GROQ_API_KEY }),
    acme({ apiKey: process.env.ACME_API_KEY }),
  ],
})
const session = await client.session.create({ model: 'openai/gpt-oss-120b', provider: 'groq' })
```

The model picks its protocol, and the protocol picks the harness: Messages runs `claude`, Claude Code's prompt and tools, Responses runs `codex`, Codex CLI's, and Chat Completions runs `generic`, Codex CLI's prompt and tools for any other model. A session's `harness` option overrides the choice where the vendor serves that harness's protocol: `harness: 'codex'` runs `deepseek-flash` or `deepseek-v4-pro` over DeepSeek's Responses API, and `harness: 'gemini'` on `google()` runs zeptos's own prompt and shell tool over Google's Interactions API. A session compacts at the context window the vendor lists for the model. A `generic` session sends a model the reasoning it wrote, and never sends it to another model or provider.

The command line reads the key from the vendor's variable, or from the file `zeptos login` saved for that vendor. `zeptos login openai --key` and `zeptos login anthropic --key` save a key, since those names alone sign in to a subscription. A turn prints one line on stderr when nobody has completed one there with zeptos:

```sh
# Each provider's id, how far zeptos has checked it, and the variable of its key
zeptos providers

# Save Groq's key in ~/.zeptos/keys/groq, read from one line of stdin, and run a request on it
zeptos login groq
zeptos exec --provider groq -m openai/gpt-oss-120b 'Fix the failing test'

# Run Gemini over Interactions with the key in GEMINI_API_KEY
zeptos exec --harness gemini -m gemini-3.8-flash 'Fix the failing test'
```

`~/.zeptos/providers.json` adds providers to the command line, by id, each with the fields of `Provider.define`. `ACME_API_KEY` or `zeptos login acme` holds this one's key:

```json
{
  "acme": {
    "baseUrl": "https://api.acme.example/v1",
    "keyEnv": ["ACME_API_KEY"],
    "models": { "acme-large": { "contextWindow": 200000 } }
  }
}
```

Examples: [`vendors.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/vendors.ts), [`vendors.zig`](https://github.com/wevm/zeptos/blob/main/examples/vendors.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Vendors/main.swift).

## Costs

A finished request's usage holds what it cost in dollars, at the vendor's list price for each of its model calls, summaries and cached tokens included. It is left out when the price is unknown, and on a subscription. The index holds the prices of [models.dev](https://models.dev), and `models: { 'acme-large': { price: '4/20/0.2/5' } }` sets one: input, output, cache reads and cache writes, for a million tokens.

```ts
// Print what a request cost.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})
const session = await client.session.create({ model: 'claude-opus-5-5' })

const finished = await session.wait(await session.send({ prompt: 'ping' }))
if (finished.result?.ok) {
  const { message, usage } = finished.result.ok
  process.stdout.write(`${message}\n$${usage.costUsd}\n`)
}
```

Examples: [`cost.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/cost.ts), [`cost.zig`](https://github.com/wevm/zeptos/blob/main/examples/cost.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Cost/main.swift).

## Custom endpoints

`anthropic()`, `openai()`, `openaiCompatible()`, and `ollama()` take options of their own. A session that names no harness runs `claude` on `anthropic()`, `codex` on `openai()`, and `generic` on the other two. `xai()` runs `grok`, zeptos's own harness on xAI's Responses API, which keeps the model's reasoning across tool calls. No live turn has checked it yet, and a session that names `generic` stays on Chat Completions. The `plain` harness sends only a `system` prompt. `Provider.from` sets each part of a provider, and `http({ fetch })` sends requests through another `fetch`:

```ts
// Six providers on one client, and a session on any of them.
import { Client, Provider } from 'zeptos'
import { anthropic, google, ollama, openai, openaiCompatible, xai } from 'zeptos/providers'
import { http } from 'zeptos/transports'

const client = Client.create({
  providers: [
    anthropic({ apiKey: process.env.ANTHROPIC_API_KEY }),
    openai({ apiKey: process.env.OPENAI_API_KEY }),
    google({ apiKey: process.env.GEMINI_API_KEY }),
    // Any server that speaks Chat Completions, such as vLLM or llama.cpp.
    openaiCompatible({ baseUrl: 'http://localhost:8080/v1' }),
    ollama(),
    xai({ apiKey: process.env.XAI_API_KEY }),
    // A gateway in front of Anthropic, with its own credential.
    Provider.from({
      baseUrl: 'https://gateway.example',
      headers: () => ({ 'x-api-key': process.env.GATEWAY_API_KEY ?? '' }),
      id: 'gateway',
      transport: http(),
    }),
  ],
})
```

Examples: [`providers.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/providers.ts), [`providers.zig`](https://github.com/wevm/zeptos/blob/main/examples/providers.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Providers/main.swift).
