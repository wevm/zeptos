/**
 * Scripts that hold a seed and two texts, whose lengths cross the blocks of both digests.
 * @module
 */
import type * as Random from '../Random.ts'
import * as Script from './Script.ts'

/** Writes one script. */
export function script(random: Random.Random): Uint8Array {
  const text = () => {
    const length = random.below(random.pick([8, 70, 300]))
    return Script.text(Uint8Array.from({ length }, () => random.below(256)))
  }
  return Uint8Array.from([...Script.int(BigInt(random.below(2 ** 32)) << 31n, 8), ...text(), ...text()])
}
