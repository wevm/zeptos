/**
 * Scripts for one reply's tool calls: gated and safe calls, permits and results in any order.
 * @module
 */
import type * as Random from '../Random.ts'
import * as Script from './Script.ts'

/** Writes one script. */
export function script(random: Random.Random): Uint8Array {
  const flag = () => random.below(2)
  const count = random.below(8)
  // Now and then an index past the calls.
  const index = () => random.below(count + 2)
  return Uint8Array.from([
    random.chance(4) ? 1 : 0,
    count,
    ...Array.from({ length: 2 * (count + 1) }, flag),
    ...(random.chance(20) ? [] : [0]),
    ...Script.events(random, 60, [
      [1, () => [0]],
      [20, () => [1, index(), random.chance(4) ? 0 : 1]],
      [20, () => [3, index(), flag()]],
      [random.below(2), () => [5]],
    ]),
  ])
}
