/**
 * Scripts that hold a price's text in every form that parses and near misses, and the usage of calls
 * at the edges of its tiers.
 * @module
 */
import type * as Random from '../Random.ts'
import * as Script from './Script.ts'

/** Writes one script. */
export function script(random: Random.Random): Uint8Array {
  const rate = () =>
    random.chance(15)
      ? random.pick(['', '.', '1.', '.5', '-1', '+1', '-0', '1_0', '_1', '1000000', '1000000.000001', '4294967296', '0.1234567', '1e3', ' 1'])
      : `${random.below(random.pick([3, 30, 2000]))}${random.chance(2) ? `.${random.below(1_000_000)}` : ''}`
  const rates = () =>
    Array.from({ length: random.chance(15) ? random.below(6) : 2 + random.below(3) }, () => (random.chance(15) ? '' : rate())).join('/')
  let above = 0
  const tier = () => {
    above += random.chance(15) ? 0 : random.below(300_000)
    return `>${random.chance(20) ? rate() : above}${random.chance(20) ? '' : ':'}${rates()}`
  }
  const count = () => Script.int(random.chance(9) ? BigInt(random.below(2 ** 32)) << 32n : random.chance(3) ? above + random.below(2) : random.below(400_000), 8)
  // A context that meets the last tier's bound or passes it by one token, in two parts.
  const edge = () => {
    const read = random.below(above + 1)
    return [...Script.int(above - read + random.below(2), 8), ...count(), ...Script.int(read, 8), ...Script.int(0, 8)]
  }
  const text = `${rates()}${Array.from({ length: random.chance(2) ? 0 : random.below(5) }, tier).join('')}`
  return Uint8Array.from([
    ...Script.text(text),
    ...Script.int(random.chance(4) ? BigInt(random.below(40)) * 10n ** BigInt(random.below(19)) : BigInt(random.below(2 ** 32)) << BigInt(random.below(33)), 8),
    ...Array.from({ length: random.below(5) }, () =>
      random.chance(3) ? edge() : [...count(), ...count(), ...count(), ...count()],
    ).flat(),
  ])
}
