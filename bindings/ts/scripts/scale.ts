/**
 * Measures how the TypeScript package scales, each probe in a fresh Node process against a local
 * server that answers with recorded replies: N sessions on one client (N = 10, 100, 500), each
 * running one turn, with RSS and the engine's wasm linear memory before, after the turns, and after
 * every session is disposed. It also resumes a session whose journal holds about 10 MB, and times
 * warm turns on a `:memory:` SQLite store against a file-backed one.
 *
 * Usage: `pnpm bench:scale [--journal-mb N]`. Each probe runs with `--expose-gc` in a temporary
 * directory.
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

/** What a probe reports: named numbers. */
type Report = Record<string, number>

const root = Path.resolve(import.meta.dirname, '..')
const option = (name: string) => {
  const index = process.argv.indexOf(name)
  return index === -1 ? undefined : process.argv[index + 1]
}
const mb = (bytes: number) => bytes / 2 ** 20

if (process.argv.includes('--probe')) {
  // Every engine's linear memory, found as the package instantiates its modules.
  const memories: WebAssembly.Memory[] = []
  const instantiate = WebAssembly.instantiate.bind(WebAssembly)
  WebAssembly.instantiate = (async (...args: Parameters<typeof instantiate>) => {
    const made = (await instantiate(...args)) as WebAssembly.Instance
    const memory = made.exports.memory
    if (memory instanceof WebAssembly.Memory) memories.push(memory)
    return made
  }) as typeof instantiate

  const { Client, Plugin, Store } = (await import(
    Url.pathToFileURL(Path.join(root, 'src/index.ts')).href
  )) as typeof Index
  const { anthropic } = (await import(
    Url.pathToFileURL(Path.join(root, 'src/providers/index.ts')).href
  )) as typeof Providers
  const gc = (globalThis as { gc?: () => void }).gc
  if (!gc) throw new Error('Run with --expose-gc.')
  const url = option('--url') ?? ''
  const kind = option('--probe')
  const file = option('--file') ?? ':memory:'
  const wasm = () => mb(memories.reduce((sum, memory) => sum + memory.buffer.byteLength, 0))
  const rss = () => {
    gc()
    return mb(process.memoryUsage().rss)
  }
  // The `tool` probe's tool returns about 1 MB, which the journal keeps.
  const result = 'x'.repeat(2 ** 20)
  const client = Client.create({
    plugins: [
      Plugin.from({
        config: () => ({
          tools: [
            {
              description: 'Returns the weather in a city.',
              effect: 'external',
              inputSchema: { properties: { city: { type: 'string' } }, type: 'object' },
              name: 'weather',
            },
          ],
        }),
        id: 'weather',
        ops: { tool: () => result },
      }),
    ],
    providers: [anthropic({ apiKey: 'sk-bench', baseUrl: `${url}/${kind}` })],
    store: Store.sqlite(new Sqlite.DatabaseSync(file)),
  })
  const create = (id?: string) =>
    client.session.create({ id, model: 'claude-opus-5-5', orchestration: 'direct' })
  const report = await (async (): Promise<Report> => {
    if (kind === 'sessions') {
      const count = Number(option('--count'))
      // The first session compiles the engine, which every later one shares.
      await (await create()).dispose()
      const before = { rss: rss(), wasm: wasm() }
      const sessions = await Promise.all(Array.from({ length: count }, () => create()))
      await Promise.all(
        sessions.map(async (session) => session.wait(await session.send({ prompt: 'ping' }))),
      )
      const open = { rss: rss(), wasm: wasm() }
      await Promise.all(sessions.map((session) => session.dispose()))
      const disposed = { rss: rss(), wasm: wasm() }
      return {
        disposedRssMb: disposed.rss - before.rss,
        disposedWasmMb: disposed.wasm,
        openRssMb: open.rss - before.rss,
        openWasmMb: open.wasm,
        startRssMb: before.rss,
        startWasmMb: before.wasm,
      }
    }
    if (kind === 'tool') {
      // The journal grows by about 1 MB a turn.
      const session = await create('big')
      for (let turn = 0; turn < Number(option('--turns')); turn++)
        await session.wait(await session.send({ prompt: `turn ${turn}` }))
      await session.dispose()
      const rows = await client.store.read('journal/big', 0, 1e6)
      return { journalMb: mb(rows.reduce((sum, row) => sum + row.length, 0)) }
    }
    if (kind === 'resume') {
      // The store's read alone, which the resume repeats, apart from the engine's restore.
      const reading = performance.now()
      await client.store.read('journal/big', 0, 1e6)
      const readMs = performance.now() - reading
      const start = performance.now()
      const session = await create('big')
      const resumeMs = performance.now() - start
      const used = { rss: rss(), wasm: wasm() }
      await session.dispose()
      return {
        peakRssMb: process.resourceUsage().maxRSS / 1024,
        readMs,
        resumeMs,
        rssMb: used.rss,
        wasmMb: used.wasm,
      }
    }
    // Warm turns on the store `--file` names.
    const session = await create()
    await session.wait(await session.send({ prompt: 'ping' }))
    const times: number[] = []
    for (let turn = 0; turn < 20; turn++) {
      const start = performance.now()
      await session.wait(await session.send({ prompt: 'ping' }))
      times.push(performance.now() - start)
    }
    return { turnMs: times.sort((a, b) => a - b)[times.length >> 1]! }
  })()
  await client.dispose()
  process.stdout.write(`${JSON.stringify(report)}\n`)
  process.exit(0)
}

/** The recorded replies, by name. */
const replies = (name: string) =>
  (
    JSON.parse(
      Fs.readFileSync(Path.join(root, `../../tests/fixtures/anthropic/${name}.json`), 'utf8'),
    ) as readonly { response: { body: string; headers: Record<string, string> } }[]
  ).map((exchange) => exchange.response)
const hello = replies('hello')
const tool = replies('tool')
/** A reply of 300 text deltas, as a long answer streams, in the shape of the recorded ones. */
const many = {
  body: [
    {
      message: {
        content: [],
        id: 'msg_many',
        model: 'claude-opus-5-5',
        role: 'assistant',
        stop_reason: null,
        stop_sequence: null,
        type: 'message',
        usage: { input_tokens: 10, output_tokens: 1 },
      },
      type: 'message_start',
    },
    { content_block: { text: '', type: 'text' }, index: 0, type: 'content_block_start' },
    ...Array.from({ length: 300 }, () => ({
      delta: { text: 'word ', type: 'text_delta' },
      index: 0,
      type: 'content_block_delta',
    })),
    { index: 0, type: 'content_block_stop' },
    {
      delta: { stop_reason: 'end_turn', stop_sequence: null },
      type: 'message_delta',
      usage: { output_tokens: 300 },
    },
    { type: 'message_stop' },
  ]
    .map((event) => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`)
    .join(''),
  headers: hello[0]!.headers,
}
let toolCalls = 0
const server = Http.createServer((request, response) => {
  // A `tool` session alternates between the tool call and the answer, and the others say hello.
  const reply = (() => {
    if (request.url?.startsWith('/tool/')) return tool[toolCalls++ % 2]!
    if (request.url?.startsWith('/many/')) return many
    return hello[0]!
  })()
  request.resume()
  request.on('end', () => {
    response.writeHead(200, reply.headers)
    response.end(reply.body)
  })
})
server.listen(0, '127.0.0.1')
await once(server, 'listening')
const url = `http://127.0.0.1:${(server.address() as { port: number }).port}`
const cwd = Fs.mkdtempSync(Path.join(Os.tmpdir(), 'zeptos-scale-'))

/** Runs one probe in its own process and returns its report. */
async function probe(args: readonly string[]): Promise<Report> {
  const child = ChildProcess.spawn(
    process.execPath,
    [
      '--expose-gc',
      '--import',
      Path.join(root, 'scripts/internal/resolve.ts'),
      import.meta.filename,
      '--url',
      url,
      ...args,
    ],
    { cwd, stdio: ['ignore', 'pipe', 'inherit'] },
  )
  let output = ''
  child.stdout.on('data', (chunk: Buffer) => (output += chunk.toString()))
  const [code] = (await once(child, 'exit')) as [number | null]
  if (code !== 0) throw new Error(`The probe ${args.join(' ')} exited with ${code}.`)
  return JSON.parse(output) as Report
}

const lines = ['| row | value |', '| --- | --- |']
const row = (name: string, value: number, digits = 1) =>
  lines.push(`| ${name} | ${value.toFixed(digits)} |`)
for (const count of [10, 100, 500]) {
  const report = await probe(['--probe', 'sessions', '--count', String(count)])
  row(`${count} sessions: RSS before (MB)`, report.startRssMb!)
  row(`${count} sessions: RSS added with one turn each (MB)`, report.openRssMb!)
  row(`${count} sessions: RSS added after dispose (MB)`, report.disposedRssMb!)
  row(`${count} sessions: wasm memory before (MB)`, report.startWasmMb!)
  row(`${count} sessions: wasm memory with one turn each (MB)`, report.openWasmMb!)
  row(`${count} sessions: wasm memory after dispose (MB)`, report.disposedWasmMb!)
}

const file = Path.join(cwd, 'scale.db')
const journalMb = Number(option('--journal-mb') ?? '10')
const built = await probe(['--probe', 'tool', '--file', file, '--turns', String(journalMb)])
row('journal of the resumed session (MB)', built.journalMb!)
const resumed = await probe(['--probe', 'resume', '--file', file])
row('store read of that journal alone (ms)', resumed.readMs!)
row('resume of that session (ms)', resumed.resumeMs!)
row('RSS after the resume (MB)', resumed.rssMb!)
row('peak RSS of the resuming process (MB)', resumed.peakRssMb!)
row('wasm memory after the resume (MB)', resumed.wasmMb!)

const memoryTurn = await probe(['--probe', 'hello'])
const fileTurn = await probe(['--probe', 'hello', '--file', Path.join(cwd, 'turns.db')])
row('warm turn, :memory: SQLite (ms)', memoryTurn.turnMs!, 2)
row('warm turn, file-backed SQLite (ms)', fileTurn.turnMs!, 2)
const manyTurn = await probe(['--probe', 'many', '--file', Path.join(cwd, 'many.db')])
row('warm turn of 300 deltas, file-backed SQLite (ms)', manyTurn.turnMs!, 2)

server.close()
Fs.rmSync(cwd, { force: true, recursive: true })
process.stdout.write(`${lines.join('\n')}\n`)
