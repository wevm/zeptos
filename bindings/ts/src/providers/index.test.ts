/**
 * The generated provider index: each function's provider completes a turn on every protocol it
 * serves, at its vendor's URL and with its own key.
 * @module
 */
import * as Fs from 'node:fs'
import { Client, type Provider } from 'zeptos'
import * as providers from 'zeptos/providers'
import { http } from 'zeptos/transports'
import * as Replay from '../../test/Replay.js'

/** Each harness with the path the engine adds, the header of the key, and a fixture. */
const harnesses = [
  {
    fixture: 'zeptos/generic-ping.json',
    harness: 'generic',
    header: 'authorization',
    path: '/chat/completions',
    prefix: 'Bearer ',
  },
  {
    fixture: 'anthropic/hello.json',
    harness: 'claude',
    header: 'x-api-key',
    path: '/v1/messages',
    prefix: '',
  },
  {
    fixture: 'zeptos/codex-ping.json',
    harness: 'codex',
    header: 'authorization',
    path: '/responses',
    prefix: 'Bearer ',
  },
  {
    fixture: 'zeptos/grok-ping.json',
    harness: 'grok',
    header: 'authorization',
    path: '/responses',
    prefix: 'Bearer ',
  },
] as const

/** The functions `Provider.define` made, by the name an application imports. */
const defined = Object.entries(providers).filter(
  ([, provider]) => 'keyEnv' in provider,
) as unknown as readonly (readonly [string, Provider.Definition])[]

/**
 * The hosts of `tests/fixtures/providers` that the index has no Chat Completions address for: Azure
 * signs in another way, and `openai()` speaks Responses.
 */
const unlisted = ['api.openai.com', 'openai.azure.com', 'services.ai.azure.com']

describe('index', () => {
  test('each host with a recorded reply is listed at the address that sent it', () => {
    const root = new URL('../../../../tests/fixtures/providers/', import.meta.url)
    const hosts = Fs.readdirSync(root).filter((name) => name !== 'README.md')
    const listed = new Set(
      defined.flatMap(([, define]) => {
        const route = define().route?.({ harness: 'generic', model: 'any-model' })
        return route
          ? [`${route.baseUrl.replaceAll(/\$\{\w+\}/g, '{account}')}/chat/completions`]
          : []
      }),
    )
    const recorded = hosts
      .filter((host) => !unlisted.includes(host))
      .flatMap((host) =>
        Fs.readdirSync(new URL(`${host}/`, root)).flatMap((file) => {
          const text = Fs.readFileSync(new URL(`${host}/${file}`, root), 'utf8')
          const exchanges = JSON.parse(text) as readonly { request: { path: string } }[]
          return exchanges.map((exchange) => `https://${host}${exchange.request.path}`)
        }),
      )

    expect(hosts.length).toBe(21)
    expect([...new Set(recorded)].filter((url) => !listed.has(url))).toStrictEqual([])
  })

  test('each provider completes a turn on every protocol it serves, with only its own key', async () => {
    const wrong: unknown[] = []
    let turns = 0
    for (const spec of harnesses) {
      const server = await Replay.start({ fixture: spec.fixture, mode: 'script' })

      const turn = async (name: string, define: Provider.Definition) => {
        // An account's value stands in for each `${NAME}`.
        const baseUrl = define.baseUrl
          .replace(/^\$\{\w+\}/, 'https://account.test')
          .replaceAll(/\$\{\w+\}/g, 'account')
        const sent: string[] = []
        const provider = define({
          apiKey: `key-of-${name}`,
          ...(baseUrl === define.baseUrl ? {} : { baseUrl }),
          transport: http({
            fetch: (input, init) => {
              sent.push(input, new Headers(init.headers).get(spec.header) ?? '')
              return fetch(server.url + new URL(input).pathname, init)
            },
          }),
        })
        const route = provider.route?.({ harness: spec.harness, model: 'any-model' })
        if (!route) return

        const client = Client.create({ providers: [provider] })
        const session = await client.session.create({ harness: spec.harness, model: 'any-model' })
        const finished = await session.wait(await session.send({ prompt: 'ping' }))
        await client.dispose()
        turns++
        const expected = [route.baseUrl + spec.path, `${spec.prefix}key-of-${name}`]
        const secure = /^https:|^http:\/\/(127\.0\.0\.1|localhost)[:/]/.test(route.baseUrl)
        if (!finished.result?.ok || String(sent) !== String(expected) || !secure)
          wrong.push({ expected, name, sent })
      }
      for (let at = 0; at < defined.length; at += 16)
        await Promise.all(defined.slice(at, at + 16).map((entry) => turn(...entry)))
    }

    expect(wrong).toStrictEqual([])
    expect(defined.length).toBeGreaterThan(300)
    // Every provider serves one protocol or more.
    expect(turns).toBeGreaterThan(defined.length)
  }, 60_000)
})
