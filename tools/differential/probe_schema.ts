/**
 * Calls of the schema checker, `zs_*`: schemas with every keyword, some of them damaged, and values near
 * them.
 * @module
 */
import type * as Module from './internal/Module.ts'
import type * as Random from './internal/Random.ts'

export const fields = []
export const prefix = 'zs'

const encoder = new TextEncoder()

export function* calls(random: Random.Random): Iterable<Module.Call> {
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

  // Schemas, and values near them.
  const names = ['a', 'b', 'c/d', 'e~f', 'long'.repeat(25), 'é'] as const
  const number = () => random.pick(['0', '1', '2', '-1', '1.5', '2.0', '1e2', '100', '0.1e1', '1e20', '1e21', '1e-7', '123456789012345678901234', '-0', '1e400', '0.000001', '1.25e30', '5E+3'])
  const limit = () => (random.chance(15) ? random.pick(['-1', '1.5', '"1"', '1e30']) : `${random.below(4)}`)
  const plain = (depth: number): string => {
    const kind = random.below(depth === 0 ? 5 : 7)
    if (kind === 0) return number()
    if (kind === 1) return random.pick(['true', 'false', 'null'])
    if (kind < 5) return random.quote(random.pick(['', 'a', 'x', 'é€', 'a longer text', random.text()]))
    if (kind === 5) return list(4, () => plain(depth - 1))
    return object(...some(4, () => [random.pick(names), plain(depth - 1)] as const))
  }
  const type = () => JSON.stringify(random.pick(['null', 'boolean', 'object', 'object', 'array', 'number', 'integer', 'string']))
  const ref = () =>
    JSON.stringify(random.pick(['#', '#/$defs/a', '#/$defs/b', '#/properties/a', '#/properties/c~1d', '#/anyOf/0', '#/anyOf/+1', '#/anyOf/0_0', '#/anyOf/-0', '#/title', 'x', '#a', '#/$defs/none', '#/']))
  const schema = (depth: number): string => {
    if (random.chance(12)) return random.pick(['true', 'false'])
    if (random.chance(90)) return random.json(1)
    const sub = () => schema(depth - 1)
    const nested = depth > 0
    const entries = [
      maybe(2, 'type', () => (random.chance(5) ? list(3, type) : type())),
      maybe(12, '$ref', ref),
      maybe(14, 'const', () => plain(2)),
      maybe(12, 'enum', () => `[${some(30, () => plain(1)).join(',')}]`),
      nested && maybe(8, 'anyOf', () => `[${[sub(), ...some(2, sub)].join(',')}]`),
      nested && maybe(8, 'oneOf', () => `[${[sub(), ...some(2, sub)].join(',')}]`),
      nested && maybe(10, 'allOf', () => `[${[sub(), ...some(2, sub)].join(',')}]`),
      ...(['maximum', 'minimum', 'exclusiveMaximum', 'exclusiveMinimum'] as const).map((name) => maybe(10, name, number)),
      ...(['maxLength', 'minLength', 'maxItems', 'minItems', 'maxProperties', 'minProperties'] as const).map((name) => maybe(10, name, limit)),
      nested && maybe(5, 'items', sub),
      maybe(5, 'required', () => list(3, () => JSON.stringify(random.pick(names)))),
      nested && maybe(5, 'additionalProperties', () => (random.chance(2) ? 'false' : sub())),
      nested && maybe(2, 'properties', () => object(...some(4, () => [random.pick(names), sub()] as const))),
      nested && maybe(6, '$defs', () => object(...some(3, () => [random.pick(names), sub()] as const))),
      maybe(12, 'format', () => '"date"'),
      maybe(12, 'title', () => random.pick(['"t"', '{"type":"null"}'])),
      maybe(150, 'pattern', () => '"a"'),
    ]
    return object(...entries.sort(() => random.below(3) - 1))
  }
  const deep = (size: number) => `${'['.repeat(size)}${']'.repeat(size)}`

  while (true) {
    if (random.chance(5)) {
      const text = random.chance(40) ? deep(63 + random.below(4)) : schema(3)
      yield { name: 'check', returns: 'result', values: [given(text)] }
      continue
    }
    const value = random.chance(200) ? deep(63 + random.below(4)) : plain(3)
    yield { name: 'validate', returns: 'result', values: [encoder.encode(schema(3)), given(value, 25)] }
  }
}
