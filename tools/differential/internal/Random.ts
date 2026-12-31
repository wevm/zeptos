/**
 * Seeded inputs: numbers, texts, JSON values with the shapes that readers trip on, and damaged copies.
 * @module
 */

/** A source of inputs that one seed determines. */
export type Random = {
  /** True once in `n` calls. */
  chance: (n: number) => boolean
  /** `text` with up to three bytes changed, removed or repeated. */
  damage: (text: Uint8Array) => Uint8Array
  /** JSON text, whose strings and numbers come in every form the grammar has. */
  json: (depth?: number) => string
  /** A number below `n`. */
  below: (n: number) => number
  /** One of `items`. */
  pick: <const item>(items: readonly item[]) => item
  /** A JSON string of `text`, whose characters are escaped at random. */
  quote: (text: string) => string
  /** A short text of any characters. */
  text: () => string
}

const pieces = [
  'a', 'B', '0', ' ', '_', '-', '.', '/', '"', '\\', '\n', '\r', '\t', '\b', '\u0000', '\u001f',
  '\u007f', 'é', '€', '😀', '\u2028', 'x-', '=?base64?', '?=', '${', '{}', 'data: ', '\n\n',
] as const
const numbers = [
  '0', '-0', '1', '-1', '1.5', '1e3', '1E-3', '-0.0e+10', '4294967295', '4294967296',
  '9223372036854775807', '9223372036854775808', '-9223372036854775808', '18446744073709551616',
  '01', '1.', '.5', '+1', '1e', '-',
] as const

/** Starts a source from `seed`. */
export function create(seed: number): Random {
  let state = seed >>> 0
  // Mulberry32, so a seed gives the same inputs on each engine.
  const next = () => {
    state = (state + 0x6d2b79f5) >>> 0
    let mixed = Math.imul(state ^ (state >>> 15), state | 1)
    mixed ^= mixed + Math.imul(mixed ^ (mixed >>> 7), mixed | 61)
    return (mixed ^ (mixed >>> 14)) >>> 0
  }

  const random: Random = {
    below: (n) => next() % n,
    chance: (n) => next() % n === 0,
    damage(text) {
      const bytes = [...text]
      for (let left = 1 + random.below(3); left > 0; left--) {
        const at = random.below(bytes.length + 1)
        const kind = random.below(4)
        if (kind === 0) bytes.splice(at, 1)
        else if (kind === 1) bytes.splice(at, 0, random.below(256))
        else if (kind === 2) bytes.splice(at, 0, ...bytes.slice(at, at + random.below(12)))
        else bytes.length = at
      }
      return Uint8Array.from(bytes)
    },
    json(depth = 3) {
      const space = random.chance(6) ? random.pick([' ', '\n', '\t', '\r ']) : ''
      const kind = random.below(depth === 0 ? 5 : 8)
      if (kind === 0) return space + random.pick(['null', 'true', 'false'])
      if (kind === 1) return random.chance(8) ? random.pick(numbers) : `${random.below(1000)}`
      if (kind < 5) return space + random.quote(random.text())
      const items = Array.from({ length: random.below(4) }, () => random.json(depth - 1))
      if (kind === 5) return `[${items.join(',')}${space}]`
      return `{${items.map((item) => `${random.quote(random.text())}${space}:${item}`).join(',')}}`
    },
    pick: (items) => items[next() % items.length] as (typeof items)[number],
    quote(text) {
      if (random.chance(2)) return JSON.stringify(text)
      const units = text.split('').map((unit) => {
        if (random.chance(4)) return `\\u${unit.charCodeAt(0).toString(16).padStart(4, '0')}`
        return JSON.stringify(unit).slice(1, -1)
      })
      // A pair split between its two forms is no character, which a reader must refuse.
      return `"${units.join('')}"`
    },
    text: () => Array.from({ length: random.below(6) }, () => random.pick(pieces)).join(''),
  }
  return random
}
