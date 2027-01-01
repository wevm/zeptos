/**
 * Runs `engine.ts` over a range of seeds in processes with a time limit:
 * `node tools/differential/sessions.ts ORACLE PORT SESSIONS [SEED] [HARNESS,...]`.
 *
 * The Zig engine never returns from some damaged sessions, which would stop `engine.ts` for good. A range
 * that outlasts its limit splits down to the seed, and that seed counts as Zig's alone when Zig hangs on it
 * beside itself and the port does not. A seed where the port hangs fails the run, as a difference does.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Path from 'node:path'

const [oracle, port, count = '1000', first = '1', ...harnesses] = process.argv.slice(2)
if (!oracle || !port) throw new Error('usage: sessions.ts ORACLE PORT SESSIONS [SEED] [HARNESS,...]')

/** Runs `sessions` from `seed` on two engines. Returns undefined when they outlast the limit. */
function run(a: string, b: string, seed: number, sessions: number) {
  const file = Path.join(import.meta.dirname, 'engine.ts')
  const args = [file, a, b, String(sessions), String(seed), ...harnesses]
  const limits = { maxBuffer: 2 ** 28, timeout: 20_000 + sessions * 500 }
  const ended = ChildProcess.spawnSync(process.execPath, args, { encoding: 'utf8', ...limits })
  if (ended.error && 'code' in ended.error && ended.error.code === 'ETIMEDOUT') return undefined
  return { failed: ended.status !== 0, out: ended.stdout + ended.stderr }
}

const end = Number(first) + Number(count)
const ranges: { seed: number; sessions: number }[] = []
for (let seed = Number(first); seed < end; seed += 100) ranges.push({ seed, sessions: Math.min(100, end - seed) })

let equal = 0
let failed = 0
const hung: number[] = []
for (let range = ranges.shift(); range; range = ranges.shift()) {
  const { seed, sessions } = range
  const result = run(oracle, port, seed, sessions)
  if (result?.failed) {
    failed++
    console.log(result.out)
  } else if (result) equal += sessions
  else if (sessions > 1) {
    const part = Math.ceil(sessions / 5)
    for (let at = seed; at < seed + sessions; at += part)
      ranges.push({ seed: at, sessions: Math.min(part, seed + sessions - at) })
  } else if (!run(oracle, oracle, seed, 1) && run(port, port, seed, 1)) hung.push(seed)
  else {
    failed++
    console.log(`seed ${seed}: the port does not return`)
  }
}
console.log(`${equal} equal sessions from seed ${first}, ${failed} ranges differ`)
if (hung.length > 0) console.log(`Zig alone hangs on the seeds ${hung.join(', ')}`)
if (equal === 0 || failed > 0) process.exit(1)
