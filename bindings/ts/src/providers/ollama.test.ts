/**
 * The Ollama provider: the generic harness's Chat Completions requests go to its `baseUrl` with no
 * credentials, on the exchange recorded from a real Ollama server.
 * @module
 */
import { Client } from 'zeptos'
import { ollama } from 'zeptos/providers'
import { http } from 'zeptos/transports'
import * as Replay from '../../test/Replay.js'

describe('ollama', () => {
  test('replays the recorded Ollama exchange at `baseUrl` with no credentials', async () => {
    const server = await Replay.start({ fixture: 'ollama/ping.json' })
    const sent: [string, string | null, string | null][] = []
    const provider = ollama({
      baseUrl: `${server.url}/v1`,
      transport: http({
        fetch: (input, init) => {
          const headers = new Headers(init.headers)
          sent.push([input, headers.get('authorization'), headers.get('x-api-key')])
          return fetch(input, init)
        },
      }),
    })
    expect(provider.id).toBe('ollama')
    const client = Client.create({ providers: [provider] })
    const session = await client.session.create({ harness: 'generic', model: 'qwen2.5:0.5b' })

    const finished = await session.wait(
      await session.send({ prompt: 'Reply with the single word pong.' }),
    )

    // `tests/fixtures/ollama/ping.json` holds Ollama 0.40.16's answer.
    expect(finished.result?.ok?.message).toBe('PONG!')
    expect(sent).toStrictEqual([[`${server.url}/v1/chat/completions`, null, null]])
    await client.dispose()
  })

  test('defaults to the local Ollama server', () => {
    expect(ollama().baseUrl).toBe('http://localhost:11434/v1')
  })
})
