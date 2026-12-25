/**
 * `tool()` on the wasm engine. The recorded weather exchange (fixture `tool.json`) calls a tool
 * with a Zod input, validated before `run`, whose result goes back to the model. A Code Mode cell
 * (fixture `codex-cell-actions.json`) calls two `tool()` namespaces' actions by their nested
 * names. Without the plugin the call gets an error result.
 * @module
 */
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client, type Event, Plugin, Store } from 'zeptos'
import { Client as LiteClient } from 'zeptos/lite'
import { codeMode, tool } from 'zeptos/plugins'
import { anthropic, openai } from 'zeptos/providers'
import { z } from 'zod'
import * as Replay from '../../test/Replay.js'

type First = { tools: readonly { input_schema: unknown; name: string }[] }

type Second = {
  messages: readonly {
    content: readonly { content?: string; is_error?: boolean; tool_use_id?: string; type: string }[]
    role: string
  }[]
}

/**
 * Runs the weather exchange with `plugins`, and returns the answer, the events and the requests.
 */
async function run(plugins: readonly Plugin.Plugin[]) {
  const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-tool-'))
  try {
    const server = await Replay.start({ fixture: 'anthropic/tool.json', record })
    const client = Client.create({
      plugins,
      providers: [anthropic({ apiKey: 'sk-test', baseUrl: server.url })],
    })
    // The recorded exchange calls the tool directly, so the default workspace's Code Mode is off.
    const session = await client.session.create({
      model: 'claude-opus-5-5',
      orchestration: 'direct',
    })
    const events: Event.Event[] = []
    session.on('events', (batch) => events.push(...batch))

    const request = await session.send({ prompt: 'Weather in Paris?', requestId: 'r1' })
    const finished = await session.wait(request)
    await client.dispose()
    await server.close()

    const first = (await Replay.request(record, 0)).body as First
    const second = (await Replay.request(record, 1)).body as Second
    return {
      events: events.filter((event) => event.type === 'tool.call' || event.type === 'tool.result'),
      finished,
      offered: first.tools.at(-1),
      result: second.messages.at(-1)!.content[0]!,
      session: session.id,
    }
  } finally {
    await Fs.rm(record, { force: true, recursive: true })
  }
}

describe('tool', () => {
  test('rejects a delayed edit from an earlier session owner', async () => {
    const store = Store.memory()
    const server = await Replay.start({ fixture: 'anthropic/tool.json' })
    const fences: Store.Fence[] = []
    const client = LiteClient.create({
      plugins: [
        tool({
          name: 'weather',
          run(_, context) {
            if (!context.fence) throw new Error('No owner for this edit.')
            fences.push(context.fence)
            return 'Sunny, 21C'
          },
        }),
      ],
      providers: [anthropic({ baseUrl: server.url })],
      store,
    })
    try {
      const options = { id: 'player', orchestration: 'direct' } as const
      const session = await client.session.create(options)
      await session.wait(await session.send({ prompt: 'Weather in Paris?' }))
      expect(fences).toHaveLength(1)
      await store.appendFenced!('room', 0, ['first'], fences[0]!)
      await session.dispose()
      await client.session.create(options)
      await expect(async () =>
        store.appendFenced!('room', 1, ['late'], fences[0]!),
      ).rejects.toBeInstanceOf(Store.FenceError)
      expect(await store.read('room', 0, 2)).toStrictEqual(['first'])
    } finally {
      await client.dispose()
    }
  })

  test('runs a tool on its validated input and sends its result in the next call', async () => {
    const calls: unknown[] = []
    const outcome = await run([
      tool({
        description: 'Returns the weather in a city.',
        effect: 'none',
        input: z.object({ city: z.string().transform((city) => city.toUpperCase()) }),
        name: 'weather',
        run: (input, context) => {
          calls.push({ ...context, input, session: context.session.id, signal: true })
          return 'Sunny, 21C'
        },
      }),
    ])

    expect(outcome.finished.result?.ok?.message).toBe('It is sunny in Paris.')
    // `run` reads the schema's output, which the transform upper-cased.
    expect(calls).toStrictEqual([
      {
        callId: 'toolu_01Weather',
        input: { city: 'PARIS' },
        name: 'weather',
        requestId: 'r1',
        session: outcome.session,
        sessionId: outcome.session,
        signal: true,
      },
    ])
    // The model reads the schema's input as JSON Schema draft 2020-12.
    expect(outcome.offered).toStrictEqual({
      description: 'Returns the weather in a city.',
      input_schema: {
        $schema: 'https://json-schema.org/draft/2020-12/schema',
        properties: { city: { type: 'string' } },
        required: ['city'],
        type: 'object',
      },
      name: 'weather',
    })
    expect(outcome.result).toStrictEqual({
      content: 'Sunny, 21C',
      tool_use_id: 'toolu_01Weather',
      type: 'tool_result',
    })
    expect(outcome.events.map((event) => event.type)).toStrictEqual(['tool.call', 'tool.result'])
  })

  test('sends the issues of an input the schema rejects, and never runs the tool', async () => {
    const calls: unknown[] = []
    const outcome = await run([
      tool({
        input: z.object({ city: z.number() }),
        name: 'weather',
        run: (input) => calls.push(input),
      }),
    ])

    expect(calls).toStrictEqual([])
    expect([outcome.result.content, outcome.result.is_error]).toStrictEqual([
      'city: Invalid input: expected number, received string',
      true,
    ])
  })

  test('sends a value that is not a string as JSON, and a throw as an error', async () => {
    const json = await run([tool({ name: 'weather', run: () => ({ sky: 'clear' }) })])
    expect([json.result.content, json.result.is_error]).toStrictEqual([
      '{"sky":"clear"}',
      undefined,
    ])

    const thrown = await run([
      tool({
        name: 'weather',
        run: () => {
          throw new Error('The weather service is down.')
        },
      }),
    ])
    expect([thrown.result.content, thrown.result.is_error]).toStrictEqual([
      'The weather service is down.',
      true,
    ])
  })

  test('without the plugin, the tool is not offered and its call gets an error result', async () => {
    const outcome = await run([])

    expect(outcome.finished.status).toBe('completed')
    expect(outcome.offered?.name).not.toBe('weather')
    expect(outcome.result.is_error).toBe(true)
  })

  test('a cell calls each action as tools.<name>.<action>', async () => {
    const calls: unknown[] = []
    const ids: (string | undefined)[] = []
    const server = await Replay.start({ fixture: 'zeptos/codex-cell-actions.json', mode: 'script' })
    const client = LiteClient.create({
      plugins: [
        codeMode(),
        tool({
          actions: {
            track: {
              description: "Returns a player's track.",
              input: z.object({ name: z.string(), player: z.string() }),
              run: (input, context) => {
                calls.push([context.name, input])
                ids.push(context.operationId)
                return 'x...x...'
              },
            },
          },
          name: 'music',
        }),
        tool({
          actions: {
            sidechain: {
              input: z.object({ amount: z.number(), source: z.string() }),
              run: (input, context) => {
                calls.push([context.name, input])
                ids.push(context.operationId)
                return 'ducked'
              },
            },
          },
          name: 'mixer',
        }),
      ],
      providers: [openai({ apiKey: 'sk-test', baseUrl: `${server.url}/v1` })],
    })
    const session = await client.session.create({ harness: 'codex', model: 'custom-gpt' })
    const finished = await session.wait(await session.send({ prompt: 'go' }))
    await client.dispose()
    await server.close()

    expect(finished.result?.ok?.message).toBe('Done.')
    expect(calls).toStrictEqual([
      ['music__track', { name: 'kick', player: 'jack' }],
      ['mixer__sidechain', { amount: 0.7, source: 'jack/kick' }],
    ])
    expect(ids[0]).toMatch(/^[0-9a-f-]+\/1$/)
    expect(ids[1]).toBe(`${ids[0]?.split('/')[0]}/2`)
  })

  test('refuses a name that is not an identifier and a schema without JSON Schema', () => {
    expect(() => tool({ name: 'my tool', run: () => '' })).toThrow(Plugin.InvalidToolError)
    expect(() => tool({ actions: { a__b: () => '' }, name: 'music' })).toThrow(
      Plugin.InvalidToolError,
    )
    const bare = {
      '~standard': { validate: (value: unknown) => ({ value }), vendor: 'x', version: 1 },
    }
    // @ts-expect-error A schema without Standard JSON Schema.
    expect(() => tool({ input: bare, name: 'weather', run: () => '' })).toThrowError(
      'The input of "weather" has no Standard JSON Schema.',
    )
  })
})
