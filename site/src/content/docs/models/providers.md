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

The model picks its protocol, and the protocol picks the harness: Messages runs `claude`, Claude Code's prompt and tools, Responses runs `codex`, Codex CLI's, and Chat Completions runs `generic`, a prompt and tools for any other model. A session's `harness` option overrides the choice. A session compacts at the context window the vendor lists for the model. A `generic` session sends a model the reasoning it wrote, and never sends it to another model or provider.

The command line reads the key from the vendor's variable, or from the file `zeptos login` saved for that vendor. `zeptos login openai --key` and `zeptos login anthropic --key` save a key, since those names alone sign in to a subscription. A turn prints one line on stderr when nobody has completed one there with zeptos:

```sh
# Each provider's id, how far zeptos has checked it, and the variable of its key
zeptos providers

# Save Groq's key in ~/.zeptos/keys/groq, read from one line of stdin, and run a request on it
zeptos login groq
zeptos exec --provider groq -m openai/gpt-oss-120b 'Fix the failing test'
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

## Custom endpoints

`anthropic()`, `openai()`, `openaiCompatible()`, and `ollama()` take options of their own, and a session on the last three names its harness. The `plain` harness sends only a `system` prompt. `Provider.from` sets each part of a provider, and `http({ fetch })` sends requests through another `fetch`:

```ts
// Five providers on one client, and a session on any of them.
import { Client, Provider } from 'zeptos'
import { anthropic, ollama, openai, openaiCompatible } from 'zeptos/providers'
import { http } from 'zeptos/transports'

const client = Client.create({
  providers: [
    anthropic({ apiKey: process.env.ANTHROPIC_API_KEY }),
    openai({ apiKey: process.env.OPENAI_API_KEY }),
    // Any server that speaks Chat Completions, such as vLLM or llama.cpp.
    openaiCompatible({ baseUrl: 'http://localhost:8080/v1' }),
    ollama(),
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
