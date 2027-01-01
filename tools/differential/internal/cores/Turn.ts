/**
 * Scripts for the turn loop: caps, a start, then replies, tool results, holds and Stop hooks.
 * @module
 */
import type * as Random from '../Random.ts'
import * as Script from './Script.ts'

/** Writes one script. */
export function script(random: Random.Random): Uint8Array {
  const flag = () => random.below(2)
  return Uint8Array.from([
    random.below(4),
    random.below(12),
    ...(random.chance(20) ? [] : [0, flag(), flag()]),
    ...Script.events(random, 40, [
      [1, () => [0, flag(), flag()]],
      [6, () => [1, ...Script.int(random.chance(20) ? random.below(65_536) : random.below(4), 2)]],
      [6, () => [2]],
      [random.below(2), () => [3]],
      [random.below(2), () => [4]],
      [12, () => [5]],
      [3, () => [6]],
      [6, () => [7, flag()]],
      [6, () => [8, random.chance(3) ? 0 : 1]],
      [random.below(3), () => [9]],
      [random.below(3), () => [10]],
    ]),
  ])
}
