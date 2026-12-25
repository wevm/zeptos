/**
 * The stream plugin on the wasm engine: the recorded weather exchange (fixture `tool.json`) streams
 * its deltas to `live` listeners instead of the log. Without the plugin the log keeps every delta
 * and nothing is live.
 * @module
 */
import { Client, Event, type Plugin } from 'zeptos'
import { stream } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import * as Replay from '../../test/Replay.js'
import { tools } from '../../test/Tools.js'

const weather = tools({
  call: () => 'Sunny, 21C',
  definitions: [
    {
      description: 'Returns the weather in a city.',
      effect: 'none',
      inputSchema: { properties: { city: { type: 'string' } }, type: 'object' },
      name: 'weather',
    },
  ],
})

/** Each event as its seq and type, with a delta's text. */
function lines(events: readonly Event.Event[]) {
  return events.map((event) =>
    event.type === 'assistant.delta' || event.type === 'tool.input.delta'
      ? `${event.seq} ${event.type} ${event.payload.text}`
      : `${event.seq} ${event.type}`,
  )
}

/** Runs one turn of the weather exchange, and returns the live events, the others, and the log. */
async function run(plugins: readonly Plugin.Plugin[]) {
  const server = await Replay.start({ fixture: 'anthropic/tool.json' })
  const client = Client.create({
    plugins,
    providers: [anthropic({ apiKey: 'sk-test', baseUrl: server.url })],
  })
  const session = await client.session.create({ model: 'claude-opus-5-5' })
  const committed: Event.Event[] = []
  const live: Event.Event[] = []
  session.on('events', (batch) => committed.push(...batch))
  session.on('live', (batch) => live.push(...batch))

  const finished = await session.wait(
    await session.send({ prompt: 'Weather in Paris?', requestId: 't1' }),
  )
  await session.settle()
  const log = await client.store.read(`log/${session.id}`, 0, 100)
  await client.dispose()
  await server.close()

  expect(finished.result?.ok?.message).toBe('It is sunny in Paris.')
  expect(live.every((event) => event.requestId === 't1')).toBe(true)
  return {
    committed: lines(committed),
    live: lines(live),
    log: lines(log.map((row) => JSON.parse(row) as Event.Wire).map(Event.fromWire)),
  }
}

describe('stream', () => {
  test('behavior: deltas reach `live` listeners, and the log keeps the finished messages', async () => {
    const { committed, live, log } = await run([weather, stream()])

    expect(live).toStrictEqual(['0 assistant.delta It is sunny in Paris.'])
    expect(committed).toStrictEqual([
      '0 input.accepted',
      '1 run.started',
      '2 tool.call',
      '3 tool.result',
      '4 assistant.message',
      '5 run.completed',
    ])
    expect(log).toStrictEqual(committed)
  })

  test('behavior: `toolInput` streams each tool call’s input', async () => {
    const { committed, live } = await run([weather, stream({ toolInput: true })])

    expect(live).toStrictEqual([
      '0 tool.input.delta {"city": ',
      '0 tool.input.delta "Paris"}',
      '0 assistant.delta It is sunny in Paris.',
    ])
    expect(committed).toStrictEqual([
      '0 input.accepted',
      '1 run.started',
      '2 tool.call',
      '3 tool.result',
      '4 assistant.message',
      '5 run.completed',
    ])
  })

  test('behavior: without the plugin, the log keeps every delta and nothing is live', async () => {
    const { committed, live, log } = await run([weather])

    expect(live).toStrictEqual([])
    expect(committed).toStrictEqual([
      '0 input.accepted',
      '1 run.started',
      '2 tool.call',
      '3 tool.result',
      '4 assistant.delta It is sunny in Paris.',
      '5 assistant.message',
      '6 run.completed',
    ])
    expect(log).toStrictEqual(committed)
  })
})
