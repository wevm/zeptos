/**
 * Writes the scripts that `Script` of tools/differential/oracle/probe_cores.zig reads.
 * @module
 */
import type * as Random from '../Random.ts'

const encoder = new TextEncoder()

/** A little-endian number of `size` bytes. */
export function int(value: bigint | number, size: number): readonly number[] {
  return Array.from({ length: size }, (_, i) => Number((BigInt(value) >> BigInt(8 * i)) & 255n))
}

/** A text after its length. */
export function text(value: Uint8Array | string): readonly number[] {
  const bytes = typeof value === 'string' ? encoder.encode(value) : value
  return [...int(bytes.length, 4), ...bytes]
}

/** A text that may be absent, after a flag. */
export function maybe(value: Uint8Array | string | undefined): readonly number[] {
  return value === undefined ? [0] : [1, ...text(value)]
}

/** Up to `most` events, each from one of `makers`, whose weight leads it. */
export function events(
  random: Random.Random,
  most: number,
  makers: readonly (readonly [number, () => readonly number[]])[],
): readonly number[] {
  const total = makers.reduce((sum, maker) => sum + maker[0], 0)
  return Array.from({ length: random.below(most) + 1 }, () => {
    let left = random.below(total)
    for (const [weight, make] of makers) {
      if (left < weight) return make()
      left -= weight
    }
    return []
  }).flat()
}
