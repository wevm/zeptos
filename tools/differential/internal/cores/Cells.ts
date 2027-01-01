/**
 * Scripts for the Code Mode cells of a turn: starts past the limit, nested calls, timers that hold,
 * waits and terminations.
 * @module
 */
import type * as Random from '../Random.ts'
import * as Script from './Script.ts'

/** Writes one script. */
export function script(random: Random.Random): Uint8Array {
  const limit = random.chance(8) ? random.below(9) : 1 + random.below(3)
  const at = () => (random.chance(9) ? random.below(8) : random.below(Math.max(limit, 1)))
  const any = () => random.below(256)
  // A report that ends its cell is rare enough for a cell to make nested calls first.
  const report = () => (random.chance(5) ? any() : 4 * random.below(64) + 1 + random.below(3))
  return Uint8Array.from([
    limit,
    ...Script.events(random, 90, [
      [6, () => [0, 0, any()]],
      [3, () => [1, 0, any()]],
      [1, () => [2, at(), 0]],
      [16, () => [3, at(), report()]],
      [14, () => [4, at(), 0]],
      [8, () => [5, at(), any()]],
      [6, () => [6, at(), any()]],
      [2, () => [7, at(), any()]],
      [random.below(2), () => [8, 0, 0]],
    ]),
  ])
}
