/**
 * Custom providers: a provider built with `Provider.from` serves the sessions that name it, with
 * its own base URL, headers, and transport.
 * @module
 */
import { Client, Provider } from 'zeptos'
import { ollama } from 'zeptos/providers'
import { http } from 'zeptos/transports'
import * as Replay from '../test/Replay.js'

describe('from', () => {
  test('a session naming the provider sends its requests to `baseUrl` with its headers', async () => {
    const server = await Replay.start({ fixture: 'ollama/ping.json' })
    const sent: [string, string | null][] = []
    const definition = {
      baseUrl: `${server.url}/v1`,
      headers: () => ({ authorization: 'Bearer gateway-token' }),
      id: 'gateway',
      transport: http({
        fetch: (input, init) => {
          sent.push([input, new Headers(init.headers).get('authorization')])
          return fetch(input, init)
        },
      }),
    } as const
    const gateway = Provider.from(definition)
    expect(gateway).toBe(definition)
    const client = Client.create({ providers: [ollama(), gateway] })
    const session = await client.session.create({
      harness: 'generic',
      model: 'qwen2.5:0.5b',
      provider: 'gateway',
    })

    const finished = await session.wait(
      await session.send({ prompt: 'Reply with the single word pong.' }),
    )

    expect(finished.result?.ok?.message).toBe('PONG!')
    expect(sent).toStrictEqual([[`${server.url}/v1/chat/completions`, 'Bearer gateway-token']])
    await client.dispose()
  })
})
