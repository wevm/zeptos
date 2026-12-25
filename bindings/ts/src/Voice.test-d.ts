/**
 * Type tests for voices, checked by `pnpm check:types`: `connect` takes and returns what the
 * voice's provider speaks, from the voice's own provider or the plugin's default.
 * @module
 */
import { Client } from 'zeptos'
import { voice } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { gemini, gptLive } from 'zeptos/voices'

test('a GPT-Live voice takes an SDP offer and returns an answer', async () => {
  const client = Client.create({ plugins: [voice()], providers: [anthropic()] })
  const session = await client.session.create()
  const live = await session.voice.create({ provider: gptLive() })

  expectTypeOf(live.connect).returns.resolves.toEqualTypeOf<{ sdp: string }>()
  // @ts-expect-error GPT-Live needs the browser's offer.
  void live.connect()
})

test('a Gemini voice takes no offer and returns the socket, from its own or the default', async () => {
  const client = Client.create({
    plugins: [voice({ provider: gemini() })],
    providers: [anthropic()],
  })
  const session = await client.session.create()
  const own = await session.voice.create({ provider: gemini() })
  const fallback = await session.voice.create()

  type Socket = { setup: string; token: string; url: string }
  expectTypeOf(own.connect).returns.resolves.toEqualTypeOf<Socket>()
  expectTypeOf(fallback.connect).returns.resolves.toEqualTypeOf<Socket>()
  // @ts-expect-error Gemini takes no SDP offer.
  void own.connect({ sdp: 'v=0' })
})
