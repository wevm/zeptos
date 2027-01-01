/**
 * Runs one Wasm module of the Zig engine and its Blood port on the same calls, and stops at the first
 * call whose results differ. The Zig module is the oracle (tools/reference.sh):
 * `node tools/differential/main.ts MODULE ZIG.wasm BLOOD.wasm [CALLS] [SEED]`.
 *
 * Each module's calls come from `tools/differential/MODULE.ts`, which exports `calls`. `TRAIL=N`
 * prints the last N calls before a difference too.
 * @module
 */
import * as Crypto from 'node:crypto'
import * as Fs from 'node:fs'
import * as Path from 'node:path'

import * as Module from './internal/Module.ts'
import * as Random from './internal/Random.ts'

const [name, zig, blood, count = '20000', seed = '1'] = process.argv.slice(2)
if (!name || !zig || !blood) throw new Error('usage: main.ts MODULE ZIG.wasm BLOOD.wasm [CALLS] [SEED]')

const suite = (await import(Path.join(import.meta.dirname, `${name}.ts`))) as Module.Suite
const oracle = Module.load(Fs.readFileSync(zig), suite)
const port = Module.load(Fs.readFileSync(blood), suite)
const random = Random.create(Number(seed))

const results = new Map<string, Set<string>>()
const words = new Map<string, number>()
let made = 0
const calls = suite.calls(random)[Symbol.iterator]()
// The calls before this one, for a failure that an earlier call led to.
const trail: Module.Call[] = []
let next = calls.next()
while (!next.done && made < Number(count)) {
  const call = next.value
  made++
  trail.push(call)
  if (trail.length > Number(process.env['TRAIL'] ?? 0)) trail.shift()

  const [wanted, got] = [oracle.run(call), port.run(call)]
  if (wanted.shown !== got.shown) {
    for (const past of trail) console.log('after', past.name, ...past.values.map(Module.show))
    console.log(`call ${made}: ${call.name}`)
    for (const value of call.values) console.log('  ', Module.show(value))
    console.log('zig  ', wanted.shown)
    console.log('blood', got.shown)
    process.exit(1)
  }

  const seen = results.get(call.name) ?? new Set()
  // A digest stands for each result, since whole requests would fill the memory.
  results.set(call.name, seen.add(Crypto.hash('sha1', wanted.shown)))
  if (suite.words)
    for (const [word] of wanted.shown.matchAll(suite.words)) {
      const key = `${call.name} ${word}`
      words.set(key, (words.get(key) ?? 0) + 1)
    }
  next = calls.next(wanted)
}

console.log(`${made} equal calls, seed ${seed}`)
for (const [call, seen] of [...results].sort()) console.log(`  ${call}: ${seen.size} different results`)
for (const [word, count] of [...words].sort()) console.log(`  ${word}: ${count}`)
