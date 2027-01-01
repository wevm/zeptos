/**
 * Scripts that hold the files of a prompt, with valid and broken base64, and damage to the stored blob.
 * @module
 */
import type * as Random from '../Random.ts'
import * as Script from './Script.ts'

const types = ['image/png', 'image/jpeg', 'image/gif', 'image/webp', 'application/pdf'] as const

/** Writes up to four files: a media type, a name and base64 for each. */
export function files(random: Random.Random): readonly number[] {
  const count = random.below(5)
  const file = () => {
    const length = random.chance(9) ? 760 + random.below(20) : random.below(20)
    const data = Buffer.from(Uint8Array.from({ length }, () => random.below(256))).toString('base64')
    const broken = random.pick([data.slice(1), `${data}=`, data.replace(/.$/, '_'), data.replace(/[^=](=*)$/, 'x$1'), `=${data}`])
    return [
      ...Script.text(random.chance(15) ? random.text() : random.pick(types)),
      ...Script.text(random.text()),
      ...Script.text(random.chance(6) ? broken : data),
    ]
  }
  return [count, ...Array.from({ length: count }, file).flat()]
}

/** Writes one script. */
export function script(random: Random.Random): Uint8Array {
  // Small values hit the kinds and lengths of the blob more often than any byte does.
  const change = () => [...Script.int(random.chance(2) ? random.below(60) : random.below(5000), 4), random.below(random.chance(2) ? 8 : 256)]
  return Uint8Array.from([
    ...files(random),
    ...Array.from({ length: random.chance(2) ? random.below(3) : 0 }, change).flat(),
  ])
}
