/**
 * Scripts for the prompt queue: small and full limits, sends, steers, moves and ends of turns.
 * @module
 */
import type * as Random from '../Random.ts'
import * as Script from './Script.ts'

/** Writes one script. */
export function script(random: Random.Random): Uint8Array {
  const flag = () => random.below(2)
  const small = random.chance(3)
  const id = () => random.below(small ? 6 : 80)
  const limit = () => (random.chance(4) ? random.below(64) : random.below(5))
  return Uint8Array.from([
    limit(),
    limit(),
    ...Script.events(random, random.chance(10) ? 200 : 50, [
      [8, () => [0, id(), flag()]],
      [3, () => [1, id(), flag()]],
      [3, () => [2, id()]],
      [4, () => [3, id(), ...(flag() ? [1, id()] : [0])]],
      [2, () => [4, id()]],
      [4, () => [5, 0]],
      [2, () => [6, 0]],
      [2, () => [7, 0]],
      [2, () => [8, 0, random.below(3)]],
    ]),
  ])
}
