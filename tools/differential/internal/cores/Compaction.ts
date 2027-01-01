/**
 * Scripts for a session's compaction: windows, turns, overflows, summaries of every size and
 * switches of the model.
 * @module
 */
import type * as Random from '../Random.ts'
import * as Script from './Script.ts'

/** Writes one script. */
export function script(random: Random.Random): Uint8Array {
  const flag = () => random.below(2)
  // Round numbers meet the threshold exactly.
  const round = random.chance(3)
  const size = () =>
    round ? 1_000 * (1 + random.below(40)) : random.pick([random.below(60_000), 33_000, 200_000, 1_000_000, 2n ** 64n - 1n, 99, random.below(2 ** 32)] as const)
  const tokens = () => round ? Script.int(1_000 * random.below(9), 2) : Script.int(random.chance(4) ? random.below(65_536) : random.below(9_000), 2)
  const count = () => random.below(4)
  return Uint8Array.from([
    random.below(3),
    ...Script.int(size(), 8),
    ...(flag() ? [1, ...Script.int(size(), 8)] : [0]),
    random.below(6),
    flag(),
    random.chance(4) ? 0 : 1,
    flag(),
    random.below(6),
    ...Script.events(random, 80, [
      [4, () => [0, ...tokens(), 0]],
      [12, () => [1, ...tokens(), count()]],
      [14, () => [2, ...tokens(), 0]],
      [2, () => [3, ...tokens(), count()]],
      [14, () => [4, ...tokens(), random.chance(3) ? count() : 0]],
      [1, () => [5, ...tokens(), count()]],
      [2, () => [6, 0, 0, 0]],
      [10, () => [7, ...tokens(), count()]],
      [2, () => [8, flag(), 0, 0]],
      [2, () => [9, 0, 0, 0]],
      [2, () => [10, 0, 0, 0]],
      [16, () => [11, 0, 0, 0]],
      [2, () => [12, 0, 0, count()]],
    ]),
  ])
}
