/**
 * The Google provider: the gemini harness's Interactions requests go to the version its `baseUrl`
 * names, with its key as `x-goog-api-key`, on an exchange written from Google's documents.
 * @module
 */
import { Client } from 'zeptos'
import { google } from 'zeptos/providers'
import { http } from 'zeptos/transports'
import * as Replay from '../../test/Replay.js'

describe('google', () => {
  test.each([
    { baseUrl: '/v1beta' },
    // The default's path, which Interactions requests leave for `/v1beta`.
    { baseUrl: '/v1beta/openai' },
  ])('sends `/v1beta/interactions` and the key for `$baseUrl`', async (options) => {
    const server = await Replay.start({ fixture: 'zeptos/gemini-ping.json' })
    const sent: [string, string | null, string | null][] = []
    const provider = google({
      apiKey: async () => 'google-key',
      baseUrl: `${server.url}${options.baseUrl}`,
      transport: http({
        fetch: (input, init) => {
          const headers = new Headers(init.headers)
          sent.push([input, headers.get('x-goog-api-key'), headers.get('authorization')])
          return fetch(input, init)
        },
      }),
    })
    expect(provider.id).toBe('google')
    const client = Client.create({ providers: [provider] })
    const session = await client.session.create({ harness: 'gemini', model: 'gemini-3.8-flash' })

    const finished = await session.wait(await session.send({ prompt: 'ping' }))

    // `tests/fixtures/zeptos/gemini-ping.json` holds this answer.
    expect(finished.result?.ok?.message).toBe('pong')
    expect(sent).toStrictEqual([[`${server.url}/v1beta/interactions`, 'google-key', null]])
    await client.dispose()
  })

  test('tells the model the time zone of the host', async () => {
    const server = await Replay.start({ fixture: 'zeptos/gemini-ping.json' })
    let body = ''
    const provider = google({
      apiKey: 'google-key',
      baseUrl: `${server.url}/v1beta`,
      transport: http({
        fetch: async (input, init) => {
          body = await new Response(init.body).text()
          return fetch(input, init)
        },
      }),
    })
    const zone = process.env.TZ
    // The engine's own default is `Etc/UTC`, which a missing zone would read as.
    process.env.TZ = 'Asia/Tokyo'
    const client = Client.create({ providers: [provider] })
    try {
      const session = await client.session.create({ harness: 'gemini', model: 'gemini-3.8-flash' })
      await session.wait(await session.send({ prompt: 'ping' }))
    } finally {
      if (zone === undefined) delete process.env.TZ
      else process.env.TZ = zone
      await client.dispose()
    }
    const sent = JSON.parse(body) as { system_instruction: string }
    expect(sent.system_instruction).toContain('- Time zone: Asia/Tokyo\n')
  })
})
