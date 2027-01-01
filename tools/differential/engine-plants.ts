/**
 * Plants each bug of `engine.plants.json` in the engine and requires the check that caught it in the Zig
 * engine: `node tools/differential/engine-plants.ts [ID,...]`.
 *
 * One build holds every bug. In a copy of the tree, the function that a bug changes gets a second form with the
 * bug, and the first line of the function picks the form by a number in the engine's limits. The C half takes
 * that number from `ZEPTOS_PLANT` when a host opens an engine. So a bug costs one run of a built program, and a
 * run without a number is the control, which must pass first. The checks run through the Zig host, linked with
 * the library of the copy.
 *
 * With the module of the Zig engine in `ZEPTOS_ORACLE` (tools/reference.sh), the run also makes the checks named
 * `differential`: sessions of `engine.ts` against a module that holds the bugs. `--shard=I/N` plants every Nth bug
 * from the Ith.
 *
 * `--all` runs every scenario for a bug that its own check misses, and names the first that fails. `--keep`
 * uses the programs of the last run, and `--tree` only writes the copy. `ZEPTOS_TREE` names another tree to
 * take the Blood source from, and `ZEPTOS_WORK` the folder of the copy.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs'
import * as Os from 'node:os'
import * as Path from 'node:path'

/** One bug: the text of `file` that `replace` takes the place of, and the check that must fail. */
type Plant = {
  breaks: string
  check: readonly string[]
  file: string
  find: string
  id: string
  replace: string
  table: string
}

/** A function of a source file: its lines, and the parts of its first line. */
type Function = {
  file: string
  name: string
  params: readonly string[]
  /** What the signature holds after the parameters, up to the body. */
  rest: string
  text: string
}

/** The command of a program that the build ran. */
type Program = { args: readonly string[]; file: string }

const flags = process.argv.slice(2).filter((arg) => arg.startsWith('--'))
const only = process.argv.slice(2).find((arg) => !arg.startsWith('--'))?.split(',')
const root = Path.resolve(import.meta.dirname, '../..')
const work = process.env.ZEPTOS_WORK ?? Path.join(Os.tmpdir(), 'zeptos-engine-plants')
const tree = Path.join(work, 'tree')
const library = Path.join(work, 'libzeptos.a')
const plants = JSON.parse(
  Fs.readFileSync(Path.join(import.meta.dirname, 'engine.plants.json'), 'utf8'),
) as readonly Plant[]

/** Where the closing parenthesis of the one at `open` is. */
function closing(text: string, open: number): number {
  let depth = 0
  for (let at = open; at < text.length; at++) {
    if (text[at] === '(') depth++
    if (text[at] === ')' && --depth === 0) return at
  }
  throw new Error(`no end: ${text.slice(open, open + 80)}`)
}

/** Splits a parameter list at the commas outside every bracket. */
function parameters(list: string): readonly string[] {
  const out: string[] = ['']
  let depth = 0
  for (const char of list.replaceAll('->', '→')) {
    if ('(<[{'.includes(char)) depth++
    if (')>]}'.includes(char)) depth--
    if (char === ',' && depth === 0) out.push('')
    else out[out.length - 1] += char
  }
  return out.map((part) => part.trim()).filter((part) => part !== '')
}

/** The functions of a file, each of which starts at the left margin and ends there or on its first line. */
function functions(file: string, source: string): readonly Function[] {
  const out: Function[] = []
  const lines = source.split('\n')
  for (let at = 0; at < lines.length; at++) {
    const head = /^(?:pub )?fn ([\w.]+)\(/.exec(lines[at]!)
    if (!head) continue

    const first = at
    if (!lines[at]!.endsWith('}')) while (lines[at] !== '}') at++
    const text = lines.slice(first, at + 1).join('\n')
    const open = text.indexOf('(')
    const close = closing(text, open)
    const rest = /^(?: ->(?:(?! from \{| fails \{| \{).)+)?(?: from \{[^}]*\})?(?: fails \{[^}]*\})?/.exec(text.slice(close + 1))
    out.push({
      file,
      name: head[1]!,
      params: parameters(text.slice(open + 1, close)),
      rest: rest![0],
      text,
    })
  }
  return out
}

/** Writes the copy of the tree whose functions hold every bug. */
function plantAll() {
  Fs.rmSync(tree, { force: true, recursive: true })
  const from = process.env.ZEPTOS_TREE ?? root
  for (const part of ['src', 'package.lock', 'workspace.blood'])
    Fs.cpSync(Path.join(from, part), Path.join(tree, part), { dereference: true, recursive: true })
  Fs.cpSync(Path.join(root, 'tools'), Path.join(tree, 'tools'), { recursive: true })

  const names = Fs.readdirSync(Path.join(tree, 'src/engine')).filter((name) => name.endsWith('.blood'))
  const sources = new Map(
    names.map((name) => {
      const file = `src/engine/${name}`
      return [file, Fs.readFileSync(Path.join(tree, file), 'utf8')] as const
    }),
  )
  const all = [...sources].flatMap(([file, source]) => functions(file, source))
  const switches = new Map<Function, string[]>()
  const added = new Map<string, string[]>()

  for (const [index, plant] of plants.entries()) {
    const number = index + 1
    const source = sources.get(plant.file)
    const count = source?.split(plant.find).length ?? 1
    if (count !== 2) throw new Error(`${plant.id} matches ${count - 1} times`)
    const home = all.find((f) => f.file === plant.file && f.text.includes(plant.find))
    if (!home) throw new Error(`${plant.id} changes no function`)

    // A function without an engine cannot read the number, so its callers get a second form too.
    const pending = [{ from: home, text: home.text.replace(plant.find, () => plant.replace) }]
    const done = new Set<Function>()
    while (pending.length > 0) {
      const { from: f, text } = pending.pop()!
      if (done.has(f)) throw new Error(`${plant.id} reaches ${f.name} twice`)
      done.add(f)
      const name = `${f.name}_planted_${number}`
      added.set(f.file, [...(added.get(f.file) ?? []), text.replace(`fn ${f.name}(`, () => `fn ${name}(`)])

      const receiver = /^(?:mut )?(\w+): Engine$/.exec(f.params[0] ?? '')
      if (receiver) {
        const args = f.params.slice(1).map((param) => param.slice(0, param.indexOf(':')))
        const call = `${receiver[1]}.${name.slice(name.indexOf('.') + 1)}(${args.join(', ')})`
        const check = `if ${receiver[1]}.limits.plant == ${number} { return ${call}${f.rest.includes(' fails ') ? '?' : ''} }`
        switches.set(f, [...(switches.get(f) ?? []), check])
        continue
      }
      if (f.name.includes('.')) throw new Error(`${plant.id} needs an engine in ${f.name}`)
      const call = new RegExp(`(?<![\\w.])${f.name}\\(`, 'g')
      const callers = all.filter((caller) => caller !== f && call.test(caller.text) | (call.lastIndex = 0))
      if (callers.length === 0) throw new Error(`nothing calls ${f.name}`)
      for (const caller of callers) pending.push({ from: caller, text: caller.text.replace(call, `${name}(`) })
    }
  }

  for (const [file, source] of sources) {
    let text = source
    for (const [f, checks] of switches) {
      if (f.file !== file) continue
      const body = closing(f.text, f.text.indexOf('(')) + 1 + f.rest.length + ' {'.length
      text = text.replace(f.text, () => `${f.text.slice(0, body)}\n${checks.map((check) => `    ${check}\n`).join('')}${f.text.slice(body)}`)
    }
    Fs.writeFileSync(Path.join(tree, file), [text, ...(added.get(file) ?? [])].join('\n'))
  }

  edit('src/engine/state.blood', 'pub struct Limits {\n', 'pub struct Limits {\n    pub plant: u32 = 0\n')
  edit('src/capi/engine.blood', ' queue, model_calls }', ' queue: queue & 65_535, model_calls, plant: queue >> 16 }')
  edit('src/capi/engine.c', ' l->queue,', ' l->queue | planted() << 16,')
  edit(
    'src/capi/engine.c',
    '// Opens an engine.',
    `#if defined(__wasm__)
static uint32_t plant;
void EXPORT(zeptos_plant)(uint32_t number) { plant = number; }
static uint32_t planted(void) { return plant; }
#else
#include <stdlib.h>
static uint32_t planted(void) {
  const char *number = getenv("ZEPTOS_PLANT");
  return number == NULL ? 0 : (uint32_t)strtoul(number, NULL, 10);
}
#endif

// Opens an engine.`,
  )
}

/** Replaces the one `find` in a file of the copy. */
function edit(name: string, find: string, replace: string) {
  const file = Path.join(tree, name)
  const parts = Fs.readFileSync(file, 'utf8').split(find)
  if (parts.length !== 2) throw new Error(`${name} holds ${parts.length - 1} times: ${find}`)
  Fs.writeFileSync(file, parts.join(replace))
}

/** Runs a command of the build, and returns what it wrote. */
function build(command: string, args: readonly string[], cwd: string): string {
  const run = ChildProcess.spawnSync(command, args, { cwd, encoding: 'utf8', maxBuffer: 2 ** 30 })
  if (run.status !== 0) {
    // `--verbose` writes the environment of each command, which may hold a secret.
    const log = (run.stdout + run.stderr).split('\n').filter((line) => !line.startsWith('info(verbose)'))
    throw new Error(`${command} failed\n${log.join('\n')}`)
  }
  return run.stdout + run.stderr
}

/** Where the differential finds its two modules. */
const oracle = Path.resolve(process.env.ZEPTOS_ORACLE ?? 'no oracle')
const planted = Path.join(work, 'engine.wasm')

/** The `-D` arguments of `name` across the checks, each once. */
function values(name: string): readonly string[] {
  const all = plants.flatMap((plant) => plant.check.filter((arg) => arg.startsWith(`-D${name}=`)))
  return [...new Set(all.map((arg) => arg.slice(arg.indexOf('=') + 1)))]
}

/** Builds the library and the programs of the checks, whose steps also run without a bug. */
function programs(): Record<string, Program> {
  const saved = Path.join(work, 'programs.json')
  if (flags.includes('--keep')) return JSON.parse(Fs.readFileSync(saved, 'utf8')) as Record<string, Program>

  plantAll()
  if (flags.includes('--tree')) process.exit(0)
  console.log(build(Path.join(tree, 'tools/library.sh'), ['x86_64-linux-gnu', library], tree).trim())
  if (Fs.existsSync(oracle)) build(Path.join(tree, 'tools/wasm/build.sh'), ['engine', planted], tree)
  const sims = values('sim').map((name) => `${name}_sim`)
  const wanted = ['scenarios', 'test', ...sims]
  const log = build(
    'zig',
    [
      'build',
      'scenarios',
      'sdk',
      'sim',
      `-Dscenario=${values('scenario').join(',')}`,
      `-Dsdk-filter=${values('sdk-filter').join('|')}`,
      `-Dsim=${values('sim').join(',')}`,
      `-Dlibrary=${library}`,
      '--summary',
      'none',
      '--verbose',
    ],
    root,
  )
  const out: Record<string, Program> = {}
  for (const line of log.split('\n')) {
    // The environment of the command stands before the program.
    const words = line.split(' ')
    const at = words.findIndex((word) => /\.zig-cache\/o\/\w+\/\w+$/.test(word) && wanted.includes(Path.basename(word)))
    if (at < 0) continue
    out[Path.basename(words[at]!)] ??= { args: words.slice(at + 1), file: Path.resolve(root, words[at]!) }
  }
  for (const name of wanted) if (!out[name]) throw new Error(`the build ran no ${name}`)
  Fs.writeFileSync(saved, JSON.stringify(out, null, 2))
  return out
}

/** The seeds that catch each bug of simulation `name`, as build.zig lists them. */
function seeds(name: string): string {
  const row = new RegExp(`\\.name = "${name}", .*?\\.mutate_seeds = (\\d+)`).exec(
    Fs.readFileSync(Path.join(root, 'build.zig'), 'utf8'),
  )
  if (!row) throw new Error(`build.zig lists no simulation ${name}`)
  return row[1]!
}

/** Runs one check with bug `number`, or none for 0. Returns what shows the failure, or undefined. */
function fails(check: readonly string[], number: number): string | undefined {
  const [step, option] = check as readonly [string, string]
  const value = option.slice(option.indexOf('=') + 1)
  const [file, args] = (() => {
    if (step === 'differential')
      return [process.execPath, [Path.join(import.meta.dirname, 'engine.ts'), oracle, planted, option]] as const

    const name = step === 'sim' ? `${value}_sim` : step === 'sdk' ? 'test' : 'scenarios'
    const program = built[name]!
    if (step === 'sim') return [program.file, ['0', seeds(value)]] as const
    if (step === 'sdk') return [program.file, []] as const
    return [program.file, [...program.args.slice(0, 3), ...(value === '' ? [] : [value])]] as const
  })()
  const run = ChildProcess.spawnSync(file, args, {
    cwd: root,
    encoding: 'utf8',
    env: { ...process.env, ZEPTOS_PLANT: String(number), ZEPTOS_SCENARIO_FIRST_FAIL: '1' },
    maxBuffer: 2 ** 30,
    timeout: value === '' ? 1_800_000 : 300_000,
  })
  if (run.status === 0) return undefined
  const lines = (run.stdout + run.stderr).replaceAll('\0', '').split('\n').filter((line) => line.trim() !== '')
  if (run.error) lines.push(`ended by the time limit: ${run.error.message}`)
  else if (run.signal) lines.push(`ended by ${run.signal}`)
  // The failure of another SDK test does not show that the named one catches the bug.
  // A test writes its errors between its name and its verdict, and a trap leaves it without one.
  if (step === 'sdk') {
    const named = lines.slice(Math.max(0, lines.findIndex((line) => line.includes(value))))
    const verdict = named.find((line) => /(?:^|\.\.\.)(?:OK|SKIP|FAIL)\b/.test(line)) ?? 'it ended without a verdict'
    return /OK|SKIP/.test(verdict) ? undefined : `${named[0]}: ${verdict}`
  }
  const shown = [/^FAIL|failed|panic|trap|assert/, /^(?:trap )?seed|ended by/].map((says) => lines.find((line) => says.test(line)))
  return shown.find((line) => line !== undefined) ?? lines[0] ?? `exit ${run.status}`
}

const built = programs()
/** Whether this run can make the check of a bug. */
const runs = (plant: Plant) => plant.check[0] !== 'differential' || Fs.existsSync(oracle)
const [part, parts] = (flags.find((flag) => flag.startsWith('--shard='))?.slice(8) ?? '0/1').split('/').map(Number)
const wanted = plants.filter((plant, at) => (!only || only.includes(plant.id)) && at % parts! === part)

const every = ['scenarios', '-Dscenario=']
const checks = new Map(
  [...wanted.filter(runs).map((plant) => plant.check), ...(flags.includes('--all') ? [every] : [])].map(
    (check) => [check.join(' '), check] as const,
  ),
)
let missed = 0
for (const [name, check] of checks) {
  const wrong = fails(check, 0)
  if (!wrong) continue
  missed++
  checks.delete(name)
  console.log(`the engine without a bug fails ${name}: ${wrong.slice(0, 160)}`)
}
console.log(`the engine without a bug passes ${checks.size} checks`)

for (const plant of wanted) {
  if (!runs(plant)) {
    console.log(`skipped ${plant.id}, which needs ZEPTOS_ORACLE`)
    continue
  }
  // A check that fails without a bug shows nothing.
  const number = plants.indexOf(plant) + 1
  const shown = checks.has(plant.check.join(' ')) ? fails(plant.check, number) : undefined
  if (shown) {
    console.log(`caught ${plant.id} (${plant.check.join(' ')}): ${shown.slice(0, 160)}`)
    continue
  }
  missed++
  const other = checks.has(every.join(' ')) ? fails(every, number) : undefined
  console.log(`MISSED ${plant.id}${other ? `, which another scenario catches: ${other.slice(0, 160)}` : ''}`)
}
if (missed > 0) process.exit(1)
