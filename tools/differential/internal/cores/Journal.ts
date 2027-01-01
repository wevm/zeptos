/**
 * Scripts for the journal: steps in batches, nested calls, acknowledgements, cancels, yields, and
 * crashes that cut the log at any record the store may lack.
 * @module
 */
import type * as Random from '../Random.ts'
import * as Script from './Script.ts'

/** Writes one script. */
export function script(random: Random.Random): Uint8Array {
  const pick = () => random.below(256)
  const crashes = random.below(3)
  // Events that a resumed turn needs most: its steps again, results and acknowledgements.
  return Uint8Array.from([
    random.below(4),
    random.below(4),
    ...Script.events(random, random.chance(4) ? 160 : 60, [
      [20, () => [0, pick()]],
      [1, () => [1, pick()]],
      [16, () => [2, pick()]],
      [2, () => [3, 0]],
      [random.below(2), () => [4, 0]],
      [24, () => [5, 0]],
      [6, () => [7, 0]],
      [1, () => [8, 0]],
      [8, () => [9, pick()]],
      [7, () => [10, pick()]],
      [2, () => [11, pick()]],
      [8, () => [12, 0]],
      [random.below(2), () => [13, 0]],
      [random.below(2), () => [14, pick()]],
      [crashes, () => crashed(random)],
    ]),
  ])
}

/** A crash: what the store kept, then now and then another width and a damaged record. */
function crashed(random: Random.Random): readonly number[] {
  const width = random.chance(8)
  const damage = random.chance(6)
  return [
    15,
    random.below(256),
    ...(width ? [0, random.below(4)] : [1]),
    ...(damage ? [0, random.below(256), random.below(5), random.below(5)] : [1]),
  ]
}
