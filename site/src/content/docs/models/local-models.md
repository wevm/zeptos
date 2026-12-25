# Local models

`zeptos-sim forward` sends each model call to a local server such as Ollama, so a session costs nothing. Exchanges posted to `/zeptos-sim/queue` answer the next calls first, which scripts a reply or a fault into a run ([`tools/mock/README.md`](https://github.com/wevm/zeptos/blob/main/tools/mock/README.md)):

```ts
// A session on a local model through zeptos-sim, which forwards each model call to Ollama.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

// The forwarder runs first:
// `zeptos-sim forward http://127.0.0.1:11434 --model qwen3:1.7b --port 7373`.
const client = Client.create({ providers: [anthropic({ baseUrl: 'http://localhost:7373' })] })

const session = await client.session.create()
```

Examples: [`local.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/local.ts), [`local.zig`](https://github.com/wevm/zeptos/blob/main/examples/local.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/LocalModel/main.swift).
