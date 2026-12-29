/**
 * Custom providers: a provider built with `Provider.from` serves the sessions that name it, with
 * its own base URL, headers, and transport. A provider from `Provider.define` also picks each
 * model's harness, base URL, and key header.
 * @module
 */
import { Client, Provider } from 'zeptos'
import { ollama } from 'zeptos/providers'
import { http } from 'zeptos/transports'
import * as Replay from '../test/Replay.js'

/** A provider with Chat Completions, Messages, and Responses, each at a base URL of its own. */
const acme = Provider.define({
  baseUrl: 'https://acme.test/openai/v1',
  endpoints: {
    'anthropic-messages': 'https://acme.test/anthropic',
    'openai-responses': 'https://responses.acme.test/v1',
  },
  id: 'acme',
  models: {
    'acme-claude': { contextWindow: 200_000, protocol: 'anthropic-messages' },
    'acme-gpt': { protocol: 'openai-responses' },
    'acme-large': { contextWindow: 128_000 },
  },
})

/** The same provider with its models one a line, as `zeptos/providers` writes them. */
const lines = Provider.define({
  baseUrl: 'https://acme.test/openai/v1',
  endpoints: {
    'anthropic-messages': 'https://acme.test/anthropic',
    'openai-responses': 'https://responses.acme.test/v1',
  },
  id: 'lines',
  models: 'first 200000 messages\nlast 128000 responses',
})

/** Runs `ping` on `model` of `acme`, or of `lines`, and returns each request's URL and key headers. */
async function run(options: {
  baseUrl?: string
  define?: typeof acme | typeof lines
  fixture: string
  model: string
}) {
  // A script answers at any path, and the URLs are what the tests compare.
  const server = await Replay.start({ fixture: options.fixture, mode: 'script' })
  const sent: { bearer: string | null; key: string | null; url: string }[] = []
  const provider = (options.define ?? acme)({
    apiKey: () => 'sk-acme',
    baseUrl: options.baseUrl,
    transport: http({
      fetch: (input, init) => {
        const headers = new Headers(init.headers)
        sent.push({
          bearer: headers.get('authorization'),
          key: headers.get('x-api-key'),
          url: input,
        })
        return fetch(server.url + new URL(input).pathname, init)
      },
    }),
  })
  const client = Client.create({ providers: [provider] })
  const session = await client.session.create({ model: options.model })
  const finished = await session.wait(await session.send({ prompt: 'ping' }))
  expect(finished.result?.ok).toBeDefined()
  await client.dispose()
  return sent
}

describe('define', () => {
  test('a model runs on the protocol, base URL, and key header its provider names', async () => {
    expect([
      await run({ fixture: 'zeptos/generic-ping.json', model: 'acme-large' }),
      await run({ fixture: 'anthropic/hello.json', model: 'acme-claude' }),
      await run({ fixture: 'zeptos/codex-ping.json', model: 'acme-gpt' }),
      await run({ fixture: 'zeptos/generic-ping.json', model: 'a-model-added-later' }),
    ]).toStrictEqual([
      [
        {
          bearer: 'Bearer sk-acme',
          key: null,
          url: 'https://acme.test/openai/v1/chat/completions',
        },
      ],
      [{ bearer: null, key: 'sk-acme', url: 'https://acme.test/anthropic/v1/messages' }],
      [
        {
          bearer: 'Bearer sk-acme',
          key: null,
          url: 'https://responses.acme.test/v1/responses',
        },
      ],
      [
        {
          bearer: 'Bearer sk-acme',
          key: null,
          url: 'https://acme.test/openai/v1/chat/completions',
        },
      ],
    ])
  })

  test('`baseUrl` moves every protocol to the caller’s server, and the key goes nowhere else', async () => {
    const urls = async (baseUrl: string) => {
      const sent = [
        await run({ baseUrl, fixture: 'zeptos/generic-ping.json', model: 'acme-large' }),
        await run({ baseUrl, fixture: 'anthropic/hello.json', model: 'acme-claude' }),
        await run({ baseUrl, fixture: 'zeptos/codex-ping.json', model: 'acme-gpt' }),
      ]
      return sent.flat().map((request) => request.url)
    }

    // The proxy mirrors the vendor's paths.
    expect(await urls('http://proxy.test/openai/v1')).toStrictEqual([
      'http://proxy.test/openai/v1/chat/completions',
      'http://proxy.test/anthropic/v1/messages',
      'http://proxy.test/openai/v1/responses',
    ])
    // A server of another shape serves every protocol at one base URL.
    expect(await urls('http://proxy.test/gateway')).toStrictEqual([
      'http://proxy.test/gateway/chat/completions',
      'http://proxy.test/gateway/v1/messages',
      'http://proxy.test/gateway/responses',
    ])
  })

  test('the first and the last model of a string need no line break around them', async () => {
    const [first] = await run({ define: lines, fixture: 'anthropic/hello.json', model: 'first' })
    const [last] = await run({ define: lines, fixture: 'zeptos/codex-ping.json', model: 'last' })

    expect([first?.url, last?.url]).toStrictEqual([
      'https://acme.test/anthropic/v1/messages',
      'https://responses.acme.test/v1/responses',
    ])
  })

  test('a session needs a model, and a harness whose protocol the provider serves', async () => {
    const chat = Provider.define({ baseUrl: 'https://chat.test/v1', id: 'chat' })
    const client = Client.create({ providers: [chat()] })

    await expect(client.session.create()).rejects.toThrowErrorMatchingInlineSnapshot(
      `[Session.InvalidOptionError: The option \`model\` needs to name a model of the \`chat\` provider.]`,
    )
    await expect(
      client.session.create({ harness: 'codex', model: 'any' }),
    ).rejects.toThrowErrorMatchingInlineSnapshot(
      `[Session.InvalidOptionError: The option \`harness\` names a harness that the \`chat\` provider does not serve.]`,
    )
    await client.dispose()
  })

  test('codex and grok share a protocol, and a provider serves the one its definition names', async () => {
    const urls = {
      baseUrl: 'https://api.test/v1',
      endpoints: { 'openai-responses': 'https://api.test/responses/v1' },
    } as const
    const codex = Provider.define({ ...urls, id: 'codex' })()
    const grok = Provider.define({ ...urls, id: 'grok', responsesHarness: 'grok' })()
    const routed = [codex, grok].flatMap((provider) =>
      ([undefined, 'codex', 'grok'] as const).map((harness) => {
        const route = provider.route?.({ harness, model: 'any' })
        return route && `${route.harness} ${route.baseUrl}`
      }),
    )

    expect(routed).toStrictEqual([
      'generic https://api.test/v1',
      'codex https://api.test/responses/v1',
      undefined,
      'generic https://api.test/v1',
      undefined,
      'grok https://api.test/responses/v1',
    ])
  })
})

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

    expect(finished.result?.ok?.message).toBe('pong')
    expect(sent).toStrictEqual([[`${server.url}/v1/chat/completions`, 'Bearer gateway-token']])
    await client.dispose()
  })
})
