/**
 * Calls of the voice, `zv_*`: whole conversations of each dialect on one handle, with the thread so far,
 * transcripts, delegations, routes and their results in any order, cancels, errors and closes, and the
 * same events damaged. The session configs follow in between.
 * @module
 */
import type * as Module from './internal/Module.ts'
import type * as Random from './internal/Random.ts'

export const fields = []
export const prefix = 'zv'

const encoder = new TextEncoder()
const voice = { handle: 'voice' } as const

export function* calls(random: Random.Random): Generator<Module.Call, void, Module.Answer> {
  const quote = random.quote
  const words = () => {
    if (random.chance(12)) return random.pick(['', ' ', '\n\n', ' \t\r\n'])
    // No space or line break in the last bytes of an append, so the cut falls in or beside a character.
    if (random.chance(15)) return 'x'.repeat(random.below(4)) + random.pick(['漢', '🙂', 'é', 'a漢']).repeat(random.below(1500))
    const word = () => random.pick(['fix', 'the', 'café', '漢字', '🙂', 'main.zig', ' ', '\n', '\n\n', '"', random.text()])
    // A long text crosses the bounds of an append and of the thread so far, with and without a space.
    const joint = random.pick([' ', ' ', '', '\n', '\n\n'])
    const count = random.chance(8) ? random.below(2500) : random.below(7)
    return Array.from({ length: count }, word).join(joint)
  }
  /** A text as JSON: a string, or now and then a value of another type. */
  const text = (value: string) => {
    if (random.chance(150)) return `[${[...encoder.encode(value)].slice(0, 700).join(random.chance(9) ? ',256,' : ',')}]`
    if (random.chance(200)) return random.pick(['[255,104]', '[1.0,"65",2e1]', '[-1]', '["x"]', '{}', '7', 'null', 'true'])
    return quote(value)
  }
  const time = () => {
    if (random.chance(40))
      return random.pick(['1.5', '2e1', '"7"', '"-3"', '"+4"', '"1_0"', '"_1"', '1.20e1', '-0', '-0.0', '0e99', '1e99', '25e-1', '50e-1', '9223372036854775807', '9223372036854775808', '-9223372036854775808', '-9223372036854775809', '9.223372036854775807e18', 'null', '""', '"x"', '"1.0"', '"."', '"1e"', '[]'])
    return `${random.below(60) - 5}`
  }
  const object = (members: readonly (readonly [string, string])[]) => {
    const all = [...members]
    // A member the voice does not read, one that repeats, and one that is absent.
    if (random.chance(6)) all.splice(random.below(all.length + 1), 0, [random.text(), random.json(2)])
    if (random.chance(90) && all.length > 0) all.push(random.pick(all))
    if (random.chance(60)) all.splice(random.below(all.length + 1), 1)
    return `{${all.map(([name, value]) => `${random.chance(30) ? quote(name) : JSON.stringify(name)}:${value}`).join(',')}}`
  }
  const maybe = (name: string, value: string): (readonly [string, string])[] => (random.chance(5) ? [] : [[name, value]])

  while (true) {
    const gemini = random.chance(2)
    yield { name: 'open', returns: voice, values: [random.chance(200) ? 2 : gemini ? 1 : 0] }

    const ids = Array.from({ length: 1 + random.below(5) }, (_, i) => `d${i}${random.chance(20) ? random.text() : ''}`)
    const requests = ['r0', 'r1', 'r2', 'v"é']
    const id = () => random.pick(ids)
    const request = () => random.pick(requests)
    const routes: string[] = []

    const gptLive = () => {
      const kind = random.below(20)
      if (kind < 9)
        return object([
          ['type', quote(random.chance(3) ? 'session.output_transcript.delta' : 'session.input_transcript.delta')],
          ...maybe('delta', text(words())),
          ...maybe('start_ms', time()),
        ])
      if (kind < 15)
        return object([
          ['type', '"session.delegation.created"'],
          ...maybe('offset_ms', time()),
          ['delegation', random.chance(20) ? random.pick(['null', '{}', '7', '[]']) : object([['id', random.chance(30) ? 'null' : text(id())], ...(random.chance(2) ? [['target', quote(random.chance(9) ? 'responses' : 'client')] as const] : [])])],
        ])
      if (kind < 17) return object([['type', '"session.started"'], ['session', random.json(1)]])
      if (kind === 17)
        return object([
          ['type', '"error"'],
          ...maybe('code', random.pick(['null', '"c"', '7'])),
          ...maybe('message', text(words())),
          ...(random.chance(2) ? [['error', random.chance(5) ? 'null' : object([...maybe('code', random.pick(['null', text('x')])), ...maybe('message', text('bad'))])] as const] : []),
        ])
      if (kind === 18) return random.chance(6) ? object([['type', '"session.closed"'], ...maybe('reason', text('close_requested'))]) : object([['type', '"session.usage"']])
      return random.json(3)
    }
    const transcription = () => (random.chance(20) ? random.pick(['null', '{}', '[]']) : object([['text', text(words())]]))
    const server = () => {
      const kind = random.below(20)
      if (kind < 7)
        return object([
          ['serverContent', object([...(random.chance(4) ? [] : [['inputTranscription', transcription()] as const]), ...(random.chance(3) ? [['outputTranscription', transcription()] as const] : [])])],
          ...(random.chance(20) ? [['setupComplete', random.pick(['{}', 'null', '[]', '{"a":1}'])] as const] : []),
        ])
      if (kind < 12)
        return object([
          ['toolCall', object([['functionCalls', random.chance(40) ? random.pick(['7', 'null', '{}', '[]']) : `[${Array.from({ length: 1 + random.below(3) }, () => object([...(random.chance(20) ? [] : [['id', text(id())] as const]), ['name', quote(random.chance(15) ? 'other' : 'delegate')], ...(random.chance(3) ? [] : [['args', random.chance(9) ? 'null' : object([...maybe('request', text(words()))])] as const])])).join(',')}]`]])],
        ])
      if (kind < 15) return object([['toolCallCancellation', object([['ids', random.chance(30) ? random.pick(['7', 'null', '"d0"']) : `[${Array.from({ length: random.below(3) }, () => text(id())).join(',')}]`]])]])
      if (kind < 18) return object([['setupComplete', '{}']])
      return random.json(3)
    }
    const event = (): (readonly [string, string])[] => {
      const kind = random.pick(['prompt', 'steered', 'started', 'message', 'message', 'tool', 'completed', 'completed', 'completed', 'failed', 'other'])
      return [
        ['kind', JSON.stringify(kind)],
        ['request_id', text(request())],
        ...(kind === 'prompt' || kind === 'message' ? [['text', text(words())] as const] : []),
        ...(kind === 'steered' ? [['from', text(request())] as const] : []),
        ...(kind === 'tool' ? [['tool', text(random.pick(['Bash', 'é']))] as const] : []),
        ...(kind === 'failed' ? [['reason', text(words())] as const] : []),
      ]
    }

    // The thread so far comes first, as a host sends it.
    const history = random.below(4)
    const length = 5 + random.below(70)
    for (let i = 0; i < length; i++) {
      const kind = i < history ? 0 : random.below(40)
      const input =
        kind === 0
          ? object([['type', '"history"'], ...event()])
          : kind < 18
            ? object([['type', '"live"'], ['json', text(gemini === random.chance(60) ? gptLive() : server())]])
            : kind < 28
              ? object([['type', '"event"'], ...event()])
              : kind < 38
                ? object([
                    ['type', '"routed"'],
                    ['id', text(random.chance(20) ? id() : (routes.shift() ?? id()))],
                    random.chance(6) ? ['failed', text(words())] : ['request_id', text(request())],
                  ])
                : kind === 38 && random.chance(3)
                  ? object([['type', random.chance(3) ? '"disconnected"' : '"close"'], ...maybe('reason', text(words()))])
                  : object([['type', quote(random.text())], ...event()])
      const bytes = encoder.encode(input)
      const { shown: result } = yield {
        name: 'step',
        returns: 'result',
        values: [voice, random.chance(80) ? random.damage(bytes) : bytes],
      }
      routes.push(...[...result.matchAll(/\{"type":"route","id":"(d\d)/g)].map((match) => match[1] ?? ''))
      if (result.includes('{"type":"ended"') && random.chance(2)) break
    }
    yield { name: 'close', returns: 'nothing', values: [voice] }

    yield {
      name: 'session_config',
      returns: 'result',
      values: [
        encoder.encode(
          object([
            ...maybe('dialect', quote(random.chance(9) ? 'other' : random.pick(['gpt-live', 'gemini']))),
            ...maybe('model', random.chance(3) ? 'null' : text(random.pick(['models/x', 'gemini-4-live', 'm"é', random.text()]))),
            ...maybe('voice', random.chance(3) ? 'null' : text(random.text())),
            ...maybe('instructions', random.chance(3) ? 'null' : text(words())),
          ]),
        ),
      ],
    }
  }
}
