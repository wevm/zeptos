/**
 * Calls of a model's reply, a history's transcript and its summary, `zr_*`: the recorded and the generated
 * streams of `probe_protocol.ts` as replies with results, damaged journal payloads, and histories of each
 * protocol.
 * @module
 */
import * as Path from 'node:path'

import type * as Module from './internal/Module.ts'
import type * as Random from './internal/Random.ts'
import * as Protocol from './probe_protocol.ts'

export const fields = []
export const prefix = 'zr'

const encoder = new TextEncoder()

export function* calls(random: Random.Random): Iterable<Module.Call> {
  const replies = Protocol.recorded(Path.resolve(import.meta.dirname, '../../tests/fixtures')).filter(
    (reply) => reply.body.length < 30_000,
  )
  const made = Protocol.generators(random)
  const some = <item>(most: number, item: (at: number) => item) =>
    Array.from({ length: random.below(most + 1) }, (_, at) => item(at))
  const list = (most: number, item: () => string) => `[${some(most, item).join(',')}]`
  const object = (...entries: readonly (readonly [string, string] | false)[]) =>
    `{${entries.flatMap((entry) => (entry === false ? [] : [`${JSON.stringify(entry[0])}:${entry[1]}`])).join(',')}}`
  const maybe = (rate: number, name: string, value: () => string) =>
    random.chance(rate) ? ([name, value()] as const) : (false as const)
  const given = (text: string, rate = 8) => {
    const bytes = encoder.encode(text)
    return random.chance(rate) ? random.damage(bytes) : bytes
  }

  // Results and replies.
  // Every character that JavaScript's `trim` drops, and one that it keeps.
  const blanks = ' \n\r\t\f\v\u00a0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000\ufeff'
  const shown = ['', blanks, blanks, '\u200b', 'done', 'a "b"\n\u0001', 'é'] as const
  const result = () => {
    const flags = random.below(4)
    const text = flags & 2 ? random.pick(['"x"', '""', '[]', '[{"type":"text","text":"a"}]', '" \\n"']) : random.pick(shown)
    return String.fromCharCode(flags) + text
  }
  const bound = () => (random.chance(6) ? random.below(500) : 1 << 20)
  const reply = () => {
    const recorded = random.chance(4) ? random.pick(replies) : undefined
    const protocol = recorded?.protocol ?? random.below(4)
    const body = recorded?.body ?? Protocol.bodyOf(made[protocol]!())
    const cut = random.chance(4) ? body.subarray(0, body.indexOf(10, random.below(body.length)) + 2) : body
    const results = encoder.encode(some(6, result).join('\0'))
    const most = random.chance(8) ? random.below(3) : 128
    return [protocol, bound(), random.chance(6) ? random.below(20) : 1 << 20, most, cut, results]
  }

  // Journal payloads: words of little-endian order, then the content.
  const stored = () => {
    const content = encoder.encode('{"type":"text","text":"a"}'.slice(random.below(9)))
    const near = () => (random.chance(12) ? random.pick([0xffffffff, 0x20000000, 99]) : random.below(content.length + 1))
    const range = () => {
      const [a, b] = [near(), near()]
      return random.chance(20) ? [a, b] : [Math.min(a, b), Math.max(a, b)]
    }
    const texts = some(3, range)
    const made = some(3, () => [...range(), ...range(), ...range()])
    const count = (n: number) => (random.chance(15) ? near() : n)
    const words = Uint32Array.from([random.below(3), count(texts.length), ...texts.flat(), count(made.length), ...made.flat()])
    const bytes = new Uint8Array([...new Uint8Array(words.buffer), ...content])
    return random.chance(6) ? random.damage(bytes) : bytes
  }

  // Histories.
  const quoted = (...texts: readonly string[]) => () => random.quote(random.chance(5) ? random.text() : random.pick(texts))
  const long = `${'0123456789'.repeat(199)}aé€😀${'x'.repeat(3)}${'é'.repeat(1001)}`
  const words = quoted('hello', '', ' \n', 'two\nlines', '<system-reminder>x', '<environment_context>', '<hook_prompt a>', '# AGENTS.md instructions', 'done', long)
  const wrong = (value: () => string, rate = 60) => (random.chance(rate) ? random.json(1) : value())
  const role = (...roles: readonly string[]) => ['role', wrong(quoted(...roles), 90)] as const
  const part = () =>
    object(
      ['type', wrong(quoted('text', 'text', 'input_text', 'image', 'tool_use', 'tool_use', 'tool_result', 'tool_result', 'compaction', 'thinking'))],
      maybe(1, 'text', () => wrong(words)),
      maybe(2, 'name', quoted('Bash', 'Read')),
      maybe(2, 'input', () => random.json(2)),
      maybe(2, 'content', () => (random.chance(2) ? words() : list(3, () => object(['type', '"text"'], maybe(1, 'text', words))))),
      maybe(3, 'is_error', () => wrong(() => random.pick(['true', 'false', 'null']), 20)),
    )
  const content = () => wrong(() => random.pick([words, words, () => list(3, part), () => 'null'])(), 40)
  const call = (rate: number) =>
    object(
      ['id', '"c"'],
      random.chance(rate) ? false : ['function', object(random.chance(rate) ? false : ['name', quoted('bash', 'read')()], random.chance(rate) ? false : ['arguments', input()])],
    )
  const input = () =>
    random.chance(5) ? words() : random.quote(random.chance(3) ? random.json(6) : JSON.stringify({ path: 'src/a b.zig', deep: { in: [['x\ty', [['lost']]]] }, n: 1 }))
  const segments = [
    () => object(role('user', 'assistant', 'assistant', 'system'), ['content', content()]),
    () =>
      random.chance(2)
        ? object(maybe(2, 'type', quoted('message')), role('user', 'assistant', 'developer'), ['content', content()])
        : object(
            ['type', wrong(quoted('function_call', 'custom_tool_call', 'function_call_output', 'custom_tool_call_output', 'reasoning'))],
            ['name', quoted('bash')()],
            ['arguments', wrong(input, 9)],
            ['input', wrong(words, 9)],
            ['output', content()],
          ),
    () => object(role('user', 'assistant', 'assistant', 'tool', 'system'), ['content', content()], maybe(3, 'tool_calls', () => list(3, () => call(60)))),
    () =>
      object(
        ['type', wrong(quoted('user_input', 'model_output', 'function_call', 'function_result', 'thought'))],
        ['content', content()],
        ['name', quoted('bash')()],
        ['arguments', wrong(input, 9)],
        ['result', content()],
        maybe(3, 'is_error', () => random.pick(['true', 'false'])),
      ),
  ] as const
  const tagged = (text: string) => (random.chance(6) ? `\u0001${text.slice(0, -1)}\u0003${'0'.repeat(16)},"x":1\u0004}` : text)
  const history = (segment: () => string) =>
    some(7, () => tagged(random.chance(5) ? `${segment()},${segment()}` : segment())).join('\0')
  const turn = () => {
    const who = random.pick(['user', 'assistant', 'assistant', 'tool'])
    return object(
      random.chance(150) ? false : ['role', JSON.stringify(who)],
      ['content', random.chance(90) ? random.json(1) : random.pick([words, words, () => 'null'])()],
      who === 'assistant' && random.chance(2) && ['tool_calls', random.chance(20) ? 'null' : list(4, () => call(200))],
    )
  }

  while (true) {
    const kind = random.below(14)
    if (kind < 7) yield { name: 'reply', returns: 'result', values: reply() }
    else if (kind === 7)
      yield {
        name: 'stored',
        returns: 'result',
        values: [random.chance(9) ? 9 : 1 << 20, random.chance(9) ? 1 : 64, stored()],
      }
    else if (kind < 12) {
      const protocol = random.below(4)
      const budget = random.chance(3) ? random.below(400) : 1 << 20
      yield { name: 'transcript', returns: 'result', values: [protocol, budget, given(history(segments[protocol]!), 30)] }
    } else {
      const turns = random.chance(60) ? Array.from({ length: 300 }, turn).join('\0') : history(turn)
      yield { name: 'summary', returns: 'result', values: [encoder.encode(random.text()), given(turns, 30)] }
    }
  }
}
