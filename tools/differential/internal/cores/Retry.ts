/**
 * Scripts for the attempts of one model call: failures of every kind, waits and timers.
 * @module
 */
import type * as Random from '../Random.ts'
import * as Script from './Script.ts'

/** Writes one script. */
export function script(random: Random.Random): Uint8Array {
  const flag = () => random.below(2)
  const waits = [0, 1, 99, 100, 101, 500, 20_000, 47_999, 48_000, 59_999, 60_000, 60_001, 180_000, 600_000, 600_001, 2n ** 64n - 1n] as const
  // A call often fails the same way again, which reaches the ends of the budgets.
  const usual = random.below(7)
  const wait = () =>
    random.chance(3) ? [1, ...Script.int(random.chance(2) ? random.pick(waits) : random.below(70_000), 8)] : [0]
  const fail = (kind: number) => [2, kind, ...wait(), random.chance(3) ? 1 : 0]
  return Uint8Array.from([
    random.chance(5) ? 1 : 0,
    ...Script.int(random.below(30), 4),
    ...Script.int(random.below(2 ** 32), 4),
    0,
    ...Script.events(random, usual === 6 ? 260 : 30, [
      [1, () => [0]],
      [random.below(2), () => [1]],
      [20, () => [...fail(random.chance(8) ? random.below(7) : usual), 3]],
      [4, () => fail(random.below(7))],
      [2, () => [3]],
      [random.below(2), () => [4]],
    ]),
  ])
}
