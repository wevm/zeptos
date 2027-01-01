/**
 * Scripts that hold the frame of a journal record, whole, short or with unknown types, and the
 * segments of a conversation.
 * @module
 */
import type * as Random from '../Random.ts'
import * as Script from './Script.ts'

/** Writes one script. */
export function script(random: Random.Random): Uint8Array {
  const frame = [
    ...Script.int(BigInt(random.below(2 ** 32)) * BigInt(random.below(2 ** 32)), 8),
    ...Script.int(random.below(2 ** 32), 4),
    random.below(random.chance(9) ? 256 : 6),
    random.below(random.chance(9) ? 256 : 5),
    ...Script.int(random.below(65_536), 2),
    ...Array.from({ length: random.chance(4) ? 3 : 0 }, () => 1),
  ]
  const held = random.chance(9) ? frame.slice(0, random.below(16)) : frame
  const segments = Array.from({ length: random.below(4) }, () => Script.text(random.json(1)))
  return Uint8Array.from([...Script.text(Uint8Array.from(held)), ...segments.flat()])
}
