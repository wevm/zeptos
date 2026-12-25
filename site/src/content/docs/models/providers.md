# Providers

A provider holds a vendor's base URL and credentials, so the engine never holds a token. Each protocol has its harness: `anthropic()` runs `claude`, Claude Code's prompt and tools, `openai()` runs `codex`, Codex CLI's, and `openaiCompatible()` and `ollama()` run `generic`, a prompt and tools over Chat Completions. A `generic` session sends a model the reasoning it wrote, and never sends it to another model or provider. The `plain` harness sends only a `system` prompt. `Provider.from` adds any other endpoint, and `http({ fetch })` sends requests through another `fetch`:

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

`zeptos exec --provider NAME -m MODEL` uses the same providers. Examples: [`providers.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/providers.ts), [`providers.zig`](https://github.com/wevm/zeptos/blob/main/examples/providers.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Providers/main.swift).
