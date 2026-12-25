/**
 * The metrics driver for TypeScript agent packages: one process runs one scenario of
 * `zig build metrics` the way `zeptos exec` runs it, so the runner times every harness the same way
 * from outside. The answer streams to stdout, each tool call writes `· <Tool>` to stderr, and the
 * last stderr line is `metrics {"turnUs":[...]}` with each turn's wall time in microseconds.
 *
 * The driver runs this package, or with `--libfx DIR` libfx from `DIR/node_modules` over Chat
 * Completions.
 *
 * With `--store FILE` the session keeps its journal in SQLite under `--session ID`, so a second
 * process with the same flags resumes the request a killed one left running before it sends its
 * prompt, as `zeptos exec -r ID` does.
 *
 * Usage: `node --import ./scripts/internal/resolve.ts scripts/metrics.ts [--libfx DIR]
 * [--turns N] [--store FILE --session ID] PROMPT`, with `METRICS_BASE_URL` naming the
 * provider origin.
 * @module
 */
import * as Fs from 'node:fs'
import * as Path from 'node:path'
import * as Sqlite from 'node:sqlite'
import type * as Index from '../src/index.ts'
import type * as Plugins from '../src/plugins/index.ts'
import type * as Providers from '../src/providers/index.ts'

const option = (name: string) => {
  const index = process.argv.indexOf(name)
  return index === -1 ? undefined : process.argv[index + 1]
}
const prompt = process.argv.at(-1) ?? 'ping'
const turns = Number(option('--turns') ?? '1')
// Several turns number their prompts, so the mock routes each turn's replies.
const turnPrompt = (turn: number) => (turns === 1 ? prompt : `${prompt} ${turn + 1}`)
const baseUrl = process.env.METRICS_BASE_URL ?? ''
const libfx = option('--libfx')
const directory = Path.join(import.meta.dirname, '..')
const store = option('--store')
const sessionId = option('--session')
const turnUs: number[] = []
// Built with `tsc`, as `zile` builds the published package, the driver imports the built package.
// It imports by absolute path, which Node and Bun resolve as a file URL, since `node:url` costs
// Bun 1.3 ms to load.
const extension = Path.extname(import.meta.filename)
// Bun builds `process.stdout` and `process.stderr` as Node streams on first use, which costs 7 to
// 10 ms, so the driver writes to the descriptors directly, as `zeptos` does.
const write = (text: string) => Fs.writeSync(1, text)
const note = (text: string) => Fs.writeSync(2, text)

const timed = async (run: () => Promise<void>) => {
  const start = process.hrtime.bigint()
  await run()
  turnUs.push(Number((process.hrtime.bigint() - start) / 1000n))
}

if (libfx) {
  type Turn = AsyncIterable<{ delta?: string; name?: string; type: string }> & {
    result: Promise<{ stopReason: string }>
  }
  type Agent = { close(): Promise<void>; session(): { prompt(input: string): Turn } }
  const { createFxAgent, memory } = (await import(
    Path.join(Path.resolve(libfx), 'node_modules/libfx/node.js')
  )) as { createFxAgent(options: Record<string, unknown>): Agent; memory(): unknown }

  const agent = createFxAgent({
    durability: memory(),
    model: 'custom-chat',
    provider: {
      // `libfx` accepts plain HTTP only on localhost by name.
      baseUrl: `${baseUrl.replace('127.0.0.1', 'localhost')}/v1`,
      models: { 'custom-chat': { contextWindow: 128_000, supportsToolUse: true } },
      name: 'local',
    },
  })
  const session = agent.session()
  for (let turn = 0; turn < turns; turn++)
    await timed(async () => {
      const running = session.prompt(turnPrompt(turn))
      for await (const event of running) {
        if (event.type === 'text_delta') write(event.delta ?? '')
        if (event.type === 'tool_start') note(`· ${event.name}\n`)
      }
      const result = await running.result
      write('\n')
      if (result.stopReason !== 'end_turn')
        throw new Error(`libfx ended: ${JSON.stringify(result)}`)
    })
  await agent.close()
} else {
  const { Client, Session, Store } = (await import(
    Path.join(directory, `src/index${extension}`)
  )) as typeof Index
  const { anthropic } = (await import(
    Path.join(directory, `src/providers/index${extension}`)
  )) as typeof Providers
  const { workspace } = (await import(
    Path.join(directory, `src/plugins/index${extension}`)
  )) as typeof Plugins

  const client = Client.create({
    // A reply's calls run side by side, as `zeptos exec --parallel-tools` runs them.
    parallelTools: true,
    plugins: [workspace({ root: process.cwd() })],
    providers: [anthropic({ apiKey: process.env.METRICS_API_KEY ?? 'sk-metrics', baseUrl })],
    // The log lives in SQLite, in memory unless a file is named, as scripts/bench.ts runs it.
    store: Store.sqlite(new Sqlite.DatabaseSync(store ?? ':memory:')),
  })
  const session = await client.session.create({
    model: 'claude-haiku-5-5',
    // Direct calls, as zeptos's harness runs them: Code Mode would offer `exec`, and the runner tells
    // the main agent's requests by their `Bash` tool.
    orchestration: 'direct',
    ...(sessionId ? { id: sessionId } : {}),
  })
  // A resumed session runs the request its last process left open before it takes a prompt.
  if (store) await Session.settle(session)

  for (let turn = 0; turn < turns; turn++)
    await timed(async () => {
      const request = await session.send({ prompt: turnPrompt(turn) })
      for await (const event of session.events(request)) {
        if (event.type === 'assistant.delta') write(event.payload.text)
        if (event.type === 'tool.call') note(`· ${event.payload?.tool}\n`)
        if (event.type === 'run.failed') throw new Error(event.payload?.error?.message)
      }
      write('\n')
    })
  await client.dispose()
}

note(`metrics ${JSON.stringify({ turnUs })}\n`)
