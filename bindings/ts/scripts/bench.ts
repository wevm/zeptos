/**
 * Measures the wasm path of a TypeScript agent package, round by round, each round in a fresh
 * Node process: the time from `Client.create` to an open session, which compiles and instantiates
 * the engine, the time of a warm turn and how much of it the package adds over one `fetch` of the
 * same reply, and the memory each idle session holds. Every model call goes to a local server that
 * answers with the recorded reply of `tests/fixtures/anthropic/hello.json`.
 *
 * `--package DIR` names the package root, whose `src/index.ts` and `src/providers/index.ts` export
 * `Client`, `Store.sqlite`, and `anthropic` with this package's shapes, so the same rounds run
 * another build of it. The default is this package.
 *
 * `--libfx DIR` instead runs libfx installed in `DIR/node_modules`, on the `wasm` or `native`
 * backend that `--backend` names, against the recorded Chat Completions reply of
 * `tests/fixtures/zeptos/generic-ping.json`, through a custom provider and an agent session with
 * `durability: memory()`.
 * A libfx session loads nothing until its first turn, so its idle row is not measured.
 *
 * Usage: `pnpm bench [--package DIR | --libfx DIR [--backend wasm|native]] [--rounds N]`. Each
 * probe runs with `--expose-gc` in a temporary directory.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import { once } from 'node:events'
import * as Fs from 'node:fs'
import * as Http from 'node:http'
import * as Os from 'node:os'
import * as Path from 'node:path'
import * as Sqlite from 'node:sqlite'
import * as Url from 'node:url'
import type * as Index from '../src/index.ts'
import type * as Providers from '../src/providers/index.ts'

/** What one round measured. */
type Round = { fetchMs: number; idleBytes: number; openMs: number; turnMs: number }

const root = Path.resolve(import.meta.dirname, '..')
const option = (name: string) => {
  const index = process.argv.indexOf(name)
  return index === -1 ? undefined : process.argv[index + 1]
}
const directory = Path.resolve(option('--package') ?? root)
const libfx = option('--libfx')
const backend = option('--backend') ?? 'wasm'
// Turns per round after one warm-up turn, and sessions opened for the idle measurement.
const turns = 20
const idle = 500

if (process.argv.includes('--probe') && libfx) {
  type Agent = {
    close(): Promise<void>
    session(): { prompt(input: string): { result: Promise<{ stopReason: string }> } }
  }
  const { createFxAgent, memory } = (await import(
    Url.pathToFileURL(Path.join(Path.resolve(libfx), 'node_modules/libfx/node.js')).href
  )) as { createFxAgent(options: Record<string, unknown>): Agent; memory(): unknown }
  const url = (option('--url') ?? '').replace('127.0.0.1', 'localhost')
  const median = (values: number[]) => values.sort((a, b) => a - b)[values.length >> 1]!

  const started = performance.now()
  const agent = createFxAgent({
    backend,
    // In memory, as the other packages' `:memory:` SQLite store.
    durability: memory(),
    model: 'custom-chat',
    provider: {
      baseUrl: url,
      models: { 'custom-chat': { contextWindow: 128_000, supportsToolUse: true } },
      name: 'local',
    },
  })
  const session = agent.session()
  // `libfx` loads its engine at a session's first turn, so the cold row includes that turn.
  const first = await session.prompt('ping').result
  if (first.stopReason !== 'end_turn') throw new Error(`libfx ended ${first.stopReason}.`)
  const openMs = performance.now() - started

  const turnTimes: number[] = []
  for (let turn = 0; turn < turns; turn++) {
    const start = performance.now()
    await session.prompt('ping').result
    turnTimes.push(performance.now() - start)
  }
  const fetchTimes: number[] = []
  for (let turn = 0; turn < turns; turn++) {
    const start = performance.now()
    await (await fetch(`${url}/chat/completions`, { body: '{}', method: 'POST' })).text()
    fetchTimes.push(performance.now() - start)
  }
  await agent.close()
  const round: Round = {
    fetchMs: median(fetchTimes),
    idleBytes: Number.NaN,
    openMs,
    turnMs: median(turnTimes),
  }
  process.stdout.write(`${JSON.stringify(round)}\n`)
  process.exit(0)
}

if (process.argv.includes('--probe')) {
  const url = option('--url') ?? ''
  const { Client, Store } = (await import(
    Url.pathToFileURL(Path.join(directory, 'src/index.ts')).href
  )) as typeof Index
  const { anthropic } = (await import(
    Url.pathToFileURL(Path.join(directory, 'src/providers/index.ts')).href
  )) as typeof Providers
  const gc = (globalThis as { gc?: () => void }).gc
  if (!gc) throw new Error('Run with --expose-gc.')
  const median = (values: number[]) => values.sort((a, b) => a - b)[values.length >> 1]!

  const started = performance.now()
  const client = Client.create({
    providers: [anthropic({ apiKey: 'sk-bench', baseUrl: url })],
    // Both packages keep logs in SQLite, so the stores match.
    store: Store.sqlite(new Sqlite.DatabaseSync(':memory:')),
  })
  const session = await client.session.create({ model: 'claude-opus-5-5' })
  const openMs = performance.now() - started

  await session.wait(await session.send({ prompt: 'ping' }))
  const turnTimes: number[] = []
  for (let turn = 0; turn < turns; turn++) {
    const start = performance.now()
    await session.wait(await session.send({ prompt: 'ping' }))
    turnTimes.push(performance.now() - start)
  }
  const fetchTimes: number[] = []
  for (let turn = 0; turn < turns; turn++) {
    const start = performance.now()
    await (await fetch(`${url}/v1/messages`, { body: '{}', method: 'POST' })).text()
    fetchTimes.push(performance.now() - start)
  }

  // The JavaScript heap plus memory outside it, which holds every wasm linear memory, is steadier
  // than RSS, which a collection can shrink below its starting point.
  const used = () => {
    const usage = process.memoryUsage()
    return usage.heapUsed + usage.external
  }
  gc()
  const before = used()
  const sessions = []
  for (let index = 0; index < idle; index++)
    sessions.push(await client.session.create({ model: 'claude-opus-5-5' }))
  gc()
  const idleBytes = (used() - before) / idle

  await client.dispose()
  const round: Round = {
    fetchMs: median(fetchTimes),
    idleBytes,
    openMs,
    turnMs: median(turnTimes),
  }
  process.stdout.write(`${JSON.stringify(round)}\n`)
  process.exit(0)
}

const fixture = JSON.parse(
  Fs.readFileSync(Path.join(root, '../../tests/fixtures/anthropic/hello.json'), 'utf8'),
) as readonly { response: { body: string; headers: Record<string, string> } }[]
const chat = JSON.parse(
  Fs.readFileSync(Path.join(root, '../../tests/fixtures/zeptos/generic-ping.json'), 'utf8'),
) as typeof fixture
const server = Http.createServer((request, response) => {
  const reply = (request.url ?? '').endsWith('/chat/completions')
    ? chat[0]!.response
    : fixture[0]!.response
  request.resume()
  request.on('end', () => {
    response.writeHead(200, reply.headers)
    response.end(reply.body)
  })
})
server.listen(0, '127.0.0.1')
await once(server, 'listening')
const address = server.address() as { port: number }

const rounds: Round[] = []
const count = Number(option('--rounds') ?? '10')
for (let index = 0; index < count; index++) {
  // A store that writes files, such as libfx's default, writes them here.
  const cwd = Fs.mkdtempSync(Path.join(Os.tmpdir(), 'zeptos-bench-'))
  const child = ChildProcess.spawn(
    process.execPath,
    [
      '--expose-gc',
      '--import',
      Path.join(root, 'scripts/internal/resolve.ts'),
      import.meta.filename,
      '--probe',
      '--package',
      directory,
      ...(libfx ? ['--libfx', Path.resolve(libfx), '--backend', backend] : []),
      '--url',
      `http://127.0.0.1:${address.port}`,
    ],
    { cwd, stdio: ['ignore', 'pipe', 'inherit'] },
  )
  let output = ''
  child.stdout.on('data', (chunk: Buffer) => (output += chunk.toString()))
  const [code] = (await once(child, 'exit')) as [number | null]
  if (code !== 0) throw new Error(`The probe exited with ${code}.`)
  Fs.rmSync(cwd, { force: true, recursive: true })
  rounds.push(JSON.parse(output) as Round)
}
server.close()

const median = (key: keyof Round) =>
  rounds.map((round) => round[key]).sort((a, b) => a - b)[rounds.length >> 1]!
const name = libfx
  ? `libfx ${backend}`
  : (JSON.parse(Fs.readFileSync(Path.join(directory, 'package.json'), 'utf8')) as { name: string })
      .name
process.stdout.write(
  [
    `| ${name} | median of ${count} |`,
    '| --- | --- |',
    `| open a session, cold (ms) | ${median('openMs').toFixed(1)} |`,
    `| warm turn (ms) | ${median('turnMs').toFixed(2)} |`,
    `| one fetch of the reply (ms) | ${median('fetchMs').toFixed(2)} |`,
    `| turn overhead over fetch (ms) | ${(median('turnMs') - median('fetchMs')).toFixed(2)} |`,
    `| bytes per idle session | ${libfx ? 'not measured' : Math.round(median('idleBytes'))} |`,
  ].join('\n') + '\n',
)
