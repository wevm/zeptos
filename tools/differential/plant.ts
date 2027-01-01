/**
 * Plants each recorded bug of a module in a copy of the tree, builds its Wasm module, and requires
 * the differential calls to find it: `node tools/differential/plant.ts MODULE ZIG.wasm [NAME | I/N]`. `I/N`
 * plants every Nth bug from the Ith.
 *
 * `tools/differential/MODULE.plants.json` lists the bugs. `find` must match once in `file`.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs'
import * as Os from 'node:os'
import * as Path from 'node:path'

/** One bug: the text of `file` that `replace` takes the place of. */
type Plant = { file: string; find: string; name: string; replace: string }

const [name, zig, only] = process.argv.slice(2)
if (!name || !zig) throw new Error('usage: plant.ts MODULE ZIG.wasm [NAME | I/N]')

const shard = /^(\d+)\/(\d+)$/.exec(only ?? '')
const root = Path.resolve(import.meta.dirname, '../..')
const plants = JSON.parse(
  Fs.readFileSync(Path.join(import.meta.dirname, `${name}.plants.json`), 'utf8'),
) as readonly Plant[]
const work = Fs.mkdtempSync(Path.join(Os.tmpdir(), 'zeptos-plant-'))
let missed = 0
try {
  for (const [at, plant] of plants.entries()) {
    if (shard ? at % Number(shard[2]) !== Number(shard[1]) : only && plant.name !== only) continue

    const tree = Path.join(work, plant.name)
    for (const part of ['src', 'tests/labs', 'tools/differential/probes', 'tools/wasm', 'workspace.blood', 'package.lock'])
      Fs.cpSync(Path.join(root, part), Path.join(tree, part), { recursive: true })
    const file = Path.join(tree, plant.file)
    const parts = Fs.readFileSync(file, 'utf8').split(plant.find)
    if (parts.length !== 2) throw new Error(`${plant.name} matches ${parts.length - 1} times`)
    Fs.writeFileSync(file, parts.join(plant.replace))

    const module = Path.join(work, `${plant.name}.wasm`)
    // Each copy builds in a directory of its own, so plants of one module can build at once.
    const env = { ...process.env, TMPDIR: tree }
    const built = ChildProcess.spawnSync(
      Path.join(tree, 'tools/wasm/build.sh'),
      [name, module],
      { encoding: 'utf8', env },
    )
    if (built.status !== 0) throw new Error(`${plant.name} does not build\n${built.stderr}`)

    const run = ChildProcess.spawnSync(
      process.execPath,
      [Path.join(import.meta.dirname, 'main.ts'), name, zig, module, '100000'],
      { encoding: 'utf8' },
    )
    const caught = run.status === 1 && /^call \d+: /.test(run.stdout)
    if (!caught) missed++
    console.log(caught ? `caught ${plant.name}: ${run.stdout.split('\n')[0]}` : `MISSED ${plant.name}`)
    Fs.rmSync(tree, { recursive: true })
  }
} finally {
  Fs.rmSync(work, { force: true, recursive: true })
}
if (missed > 0) process.exit(1)
