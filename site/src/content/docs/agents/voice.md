# Voice

The `voice()` plugin puts a voice in front of a session. The voice names its own vendor from `zeptos/voices`, apart from the agent's providers, `live.connect` creates its realtime session, and each request the user speaks goes to the agent:

```ts
// A GPT-Live voice in front of a session.
import { Client } from 'zeptos'
import { voice } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { gptLive } from 'zeptos/voices'

// The agent runs on Anthropic, and each voice on GPT-Live with its own key.
const client = Client.create({
  plugins: [voice({ provider: gptLive({ apiKey: process.env.OPENAI_API_KEY }) })],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const live = await session.voice.create({ voice: 'marin' })

// Trades the browser's SDP offer for GPT-Live's answer, with the voice provider's key.
const offer = 'v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
await live.connect({ sdp: offer })
```

`session.voice.create({ provider })` overrides the plugin's vendor for one voice, and `gptLive()` without a key uses the client's `openai` provider. `live.wait({ id })` resolves with an answer, and `live.close()` with the end. The Zig form is `session.voice(.{ .provider })`, and the Swift form is `session.actions("voice", as: VoicePlugin.Actions.self)`. Examples: [`voice.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/voice.ts), [`voice.zig`](https://github.com/wevm/zeptos/blob/main/examples/voice.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/LiveVoice/main.swift).

`gemini()` speaks Gemini Live instead. Its `connect` mints a one-use ephemeral token, so the browser opens Gemini's WebSocket without the key:

```ts
import { Client } from 'zeptos'
import { voice } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { gemini } from 'zeptos/voices'

// The agent runs on Anthropic, and each voice on Gemini Live with its own key.
const client = Client.create({
  plugins: [voice({ provider: gemini({ apiKey: process.env.GEMINI_API_KEY }) })],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const live = await session.voice.create({ voice: 'Kore' })

// Mints the ephemeral token. The browser opens `url` and sends `setup` first.
const { token } = await live.connect()
```

The host passes a closed socket to `live.disconnected({ reason })`. Examples: [`voice-gemini.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/voice-gemini.ts), [`voice_gemini.zig`](https://github.com/wevm/zeptos/blob/main/examples/voice_gemini.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/GeminiVoice/main.swift).
