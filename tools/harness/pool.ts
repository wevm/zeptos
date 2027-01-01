/**
 * Packs the fixed texts of one harness into one string, where a stretch that two texts share is
 * stored once, and writes them as Blood constants. Each text is a run of spans of that string.
 * @module
 */

/** The fewest bytes a shared stretch needs. A span costs 4, and a match splits one in two. */
const shortest = 20
/** A span packs its start into 18 bits and its length into 14. */
const longest = 2 ** 14 - 1

/** Texts by name. An array becomes a constant array, whose texts keep their order. */
export type Texts = Record<string, { doc: string; text: string | readonly string[] }>

/** Renders the constants of `texts`, which `core.harness.push_text` reads. */
export function render(texts: Texts): string {
  const encoder = new TextEncoder()
  const pool: number[] = []
  const starts = new Map<string, number[]>()
  const spans: number[] = []

  const append = (bytes: Uint8Array) => {
    const at = pool.length
    pool.push(...bytes)
    for (let i = Math.max(0, at - shortest + 1); i + shortest <= pool.length; i++) {
      const key = pool.slice(i, i + shortest).join()
      starts.set(key, [...(starts.get(key) ?? []), i])
    }
    return at
  }
  const follows = (byte: number | undefined) => byte !== undefined && (byte & 0xc0) === 0x80
  const match = (bytes: Uint8Array, at: number) => {
    if (follows(bytes[at])) return { at: 0, length: 0 }
    const found = starts.get(bytes.slice(at, at + shortest).join()) ?? []
    let best = { at: 0, length: 0 }
    for (const start of found) {
      let length = shortest
      while (at + length < bytes.length && pool[start + length] === bytes[at + length]) length++
      // A stretch ends between two characters, so the string stays UTF-8.
      while (length > 0 && follows(bytes[at + length])) length--
      if (length > best.length) best = { at: start, length }
    }
    return best
  }
  const span = (from: number, length: number) => {
    for (let done = 0; done < length; done += longest)
      spans.push((from + done) * (longest + 1) + Math.min(longest, length - done))
  }
  const pack = (text: string) => {
    const bytes = encoder.encode(text)
    const from = spans.length
    let fresh = 0
    let at = 0
    const flush = (to: number) => {
      if (to > fresh) span(append(bytes.slice(fresh, to)), to - fresh)
    }
    while (at < bytes.length) {
      const shared = match(bytes, at)
      if (shared.length === 0) {
        at++
        continue
      }
      flush(at)
      span(shared.at, shared.length)
      at += shared.length
      fresh = at
    }
    flush(bytes.length)
    return `core.harness.Text { from: ${from}, to: ${spans.length} }`
  }

  // The longest text goes first, so a shorter one that it holds is a few long stretches of it.
  const packed = new Map<string, string>()
  const all = Object.values(texts).flatMap((entry) => entry.text)
  for (const text of all.toSorted((a, b) => b.length - a.length))
    if (!packed.has(text)) packed.set(text, pack(text))

  const constants = Object.entries(texts).map(([name, entry]) => {
    const head = `/// ${entry.doc}\nconst ${name}: `
    if (typeof entry.text === 'string')
      return `${head}core.harness.Text = ${packed.get(entry.text)}`
    const list = entry.text.map((text) => `    ${packed.get(text)},\n`).join('')
    return `${head}[core.harness.Text; ${entry.text.length}] = [\n${list}]`
  })
  if (pool.length > 2 ** 18) throw new Error('the texts pass the 18 bits of a span')

  const lines = Array.from(
    { length: Math.ceil(spans.length / 9) },
    (_, i) => `    ${spans.slice(i * 9, i * 9 + 9).join(', ')},\n`,
  )
  return [
    `/// The bytes of every text, JSON-escaped.\nconst POOL: str = ${literal(new TextDecoder('utf-8', { fatal: true }).decode(Uint8Array.from(pool)))}`,
    `/// Where each stretch of a text starts in \`POOL\`, times 16,384, plus its length.\nconst SPANS: [u32; ${spans.length}] = [\n${lines.join('')}]`,
    ...constants,
    '',
  ].join('\n\n')
}

/** `text` as a raw Blood string. */
export function literal(text: string): string {
  if (/[\n\r]/.test(text)) throw new Error('a raw string holds one line')
  let marks = ''
  while (text.includes(`"${marks}`)) marks += '#'
  return `r${marks}"${text}"${marks}`
}
