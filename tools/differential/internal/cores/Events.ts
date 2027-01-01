/**
 * Scripts that hold the fields of one event.
 * @module
 */
import type * as Random from '../Random.ts'
import * as Attachments from './Attachments.ts'
import * as Script from './Script.ts'

/** Writes one script. */
export function script(random: Random.Random): Uint8Array {
  const text = () => random.text()
  const long = () => Script.int(BigInt(random.below(2 ** 32)) * BigInt(random.pick([1, 1_000, 2 ** 32 - 1])), 8)
  return Uint8Array.from([
    ...Script.text(text()),
    ...long(),
    random.below(17),
    ...Script.text(text()),
    ...Script.text(text()),
    ...Script.maybe(random.chance(2) ? text() : undefined),
    ...Script.int(random.below(2 ** 32), 4),
    ...long(),
    ...long(),
    ...(random.chance(3) ? [0] : [1, ...long()]),
    random.below(2),
    random.below(100),
    random.below(3),
    ...(random.chance(2) ? Attachments.files(random) : [0]),
  ])
}
