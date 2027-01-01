/**
 * Measures how fast two probes write a request body over a long history:
 * `node tools/differential/measure.ts PROBE ZIG.wasm BLOOD.wasm [MEGABYTES]`. It writes the body once and
 * then twenty-one times, so the time of reading the input drops out.
 * @module
 */
import * as Fs from 'node:fs'
import * as Path from 'node:path'

import * as Harness from './internal/Harness.ts'
import * as Module from './internal/Module.ts'

const [name, zig, blood, size = '30'] = process.argv.slice(2)
if (!name || !zig || !blood)
  throw new Error('usage: measure.ts PROBE ZIG.wasm BLOOD.wasm [MEGABYTES]')

const suite = (await import(Path.join(import.meta.dirname, `${name}.ts`))) as Module.Suite & {
  long: (bytes: number) => object
}
const input = suite.long(Number(size) * 1e6)
for (const [side, file] of Object.entries({ blood, zig })) {
  const module = Module.load(Fs.readFileSync(file), suite)
  const time = (times: number) => {
    const call = Harness.call('body', { ...input, times })
    const start = performance.now()
    const result = module.run(call).shown
    if (result === 'trap' || result === 'none') throw new Error(`${side} answered ${result}`)
    return [performance.now() - start, result.length] as const
  }
  // The least of several runs, since other work on the machine only adds time.
  const least = { once: Infinity, many: Infinity }
  let length = 0
  for (let run = 0; run < 7; run++) {
    const once = time(1)
    length = once[1]
    least.once = Math.min(least.once, once[0])
    least.many = Math.min(least.many, time(21)[0])
  }
  console.log(
    `${side}: ${((least.many - least.once) / 20).toFixed(2)} ms for a body of ${length} bytes`,
  )
}
