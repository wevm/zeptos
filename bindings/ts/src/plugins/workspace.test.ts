/**
 * The `workspace()` plugin against native `zeptos exec`: every case in `evals/workspace/cases.json`,
 * a Bash command whose output passes the stream cap, and three background Bash cases (a task
 * that ends during a round, a command moved to the background that the hold waits for, and
 * TaskStop) replay their recorded model answers twice, once through the TypeScript host on the
 * wasm engine and workspace module, and once through the native binary. Both must send identical
 * requests, every tool result and notice included, and leave identical files behind, task files
 * included. A model call that fails with HTTP 500 is retried on both hosts, after the wait the
 * engine asks for, with the same requests. The codex and generic tool fixtures run the same way
 * on those harnesses, with each measured time and random chunk id named on both sides.
 *
 * The background cases draw counted task ids (`b11111111`, `b22222222`, ...) on both hosts, since
 * the TaskStop fixture names one and notices show them: natively through `zig-out/bin/zeptos-counted`,
 * and on wasm through `zig-out/bin/zeptos-workspace-counted.wasm`, the workspace module built
 * with `counted_task_ids` (`src/workspace/wasm.zig`).
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client, type Event } from 'zeptos'
import { workspace } from 'zeptos/plugins'
import { anthropic, openai, openaiCompatible } from 'zeptos/providers'
import * as Replay from '../../test/Replay.js'

type Case = {
  /** Draw counted task ids on both hosts. */
  counted?: boolean | undefined
  files?: Record<string, string> | undefined
  fixture: string
  id: string
  prompt: string
  /** The task files the requests name, in order of their first mention. */
  tasks?: readonly string[] | undefined
}

const root = new URL('../../../../', import.meta.url)
const bin = (name: string) => Path.join(root.pathname, 'zig-out/bin', name)
const casesPath = new URL('evals/workspace/cases.json', root).pathname
const cases = JSON.parse(await Fs.readFile(casesPath, 'utf8')) as readonly Case[]

/** A Bash task file a tool result names: `{tmp}/zeptos/{session}/tasks/{id}.output`. */
const taskFile = /\/[^"\\\s]*\/zeptos\/[^/"\\\s]+\/tasks\/b[0-9a-z]{8}\.output/g
/**
 * The cwd marker in the label of a command moved to the background,
 * `{tmp}/zeptos-{session}-{id}-cwd`, which names the session as replay's `<marker>` does.
 */
const marker = /\/[^"\\\s']*\/zeptos-[^/"\\\s']+-b[0-9a-z]{8}-cwd/g

/** A fresh directory holding the case's files, resolved as the hosts report it. */
async function directory(files: Record<string, string>): Promise<string> {
  const dir = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-ws-')))
  for (const [name, text] of Object.entries(files)) {
    await Fs.mkdir(Path.dirname(Path.join(dir, name)), { recursive: true })
    await Fs.writeFile(Path.join(dir, name), text)
  }
  return dir
}

/**
 * Every request body in `record`, with the directory, the session ids, and the task file paths
 * replaced, and the paths of the task files they name.
 */
async function bodies(
  record: string,
  work: string,
): Promise<{ bodies: readonly unknown[]; tasks: readonly string[] }> {
  const names = (await Fs.readdir(record)).sort(
    (a, b) => Number(a.slice(4, -5)) - Number(b.slice(4, -5)),
  )
  const texts = await Promise.all(
    names.map(async (name) => {
      const entry = JSON.parse(await Fs.readFile(Path.join(record, name), 'utf8')) as {
        body: string
      }
      return entry.body
    }),
  )
  return {
    bodies: texts.map((text) => {
      const body = JSON.parse(
        text
          .replaceAll(work, '<workdir>')
          .replaceAll(taskFile, '<tasks>/<task>.output')
          .replaceAll(marker, '<marker>'),
      ) as { metadata?: { user_id?: string } }
      delete body.metadata?.user_id
      return body
    }),
    tasks: [...new Set(texts.flatMap((text) => text.match(taskFile) ?? []))],
  }
}

/** Every file under `dir` and its contents, without Python's bytecode caches. */
async function tree(dir: string): Promise<Record<string, string>> {
  const entries = await Fs.readdir(dir, { recursive: true, withFileTypes: true })
  const files = entries.filter(
    (entry) => entry.isFile() && !entry.parentPath.includes('__pycache__'),
  )
  return Object.fromEntries(
    await Promise.all(
      files.map(async (entry) => [
        Path.relative(dir, Path.join(entry.parentPath, entry.name)),
        await Fs.readFile(Path.join(entry.parentPath, entry.name), 'utf8'),
      ]),
    ),
  )
}

/**
 * One run of the case through `fn`, returning its requests, the files it left, and the contents
 * of the task files its requests name, which it then deletes.
 */
async function run(entry: Case, fn: (options: { baseUrl: string; work: string }) => Promise<void>) {
  const work = await directory(entry.files ?? {})
  const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-rec-'))
  try {
    const server = await Replay.start({
      fixture: Path.resolve(Path.dirname(casesPath), entry.fixture),
      record,
    })
    await fn({ baseUrl: server.url, work })
    await server.close()
    const sent = await bodies(record, work)
    const tasks = await Promise.all(sent.tasks.map((path) => Fs.readFile(path, 'utf8')))
    // One removal per session: on macOS, two at once on one directory can fail with `EPERM`.
    const sessions = new Set(sent.tasks.map((path) => Path.dirname(Path.dirname(path))))
    await Promise.all([...sessions].map((path) => Fs.rm(path, { force: true, recursive: true })))
    return { bodies: sent.bodies, files: await tree(work), tasks }
  } finally {
    await Fs.rm(work, { force: true, recursive: true })
    await Fs.rm(record, { force: true, recursive: true })
  }
}

/** `seq 1 20000` prints 108,894 bytes, past the 30,000-byte stream cap. */
const seq = Array.from({ length: 20_000 }, (_, i) => `${i + 1}\n`).join('')
const persisted: Case = {
  fixture: new URL('tests/fixtures/zeptos/bash-persisted.json', root).pathname,
  id: 'bash-persisted',
  prompt: 'go',
  tasks: [seq],
}

/**
 * The background fixtures of `tests/fixtures/zeptos`, with the task files their commands leave, each
 * ending in its exit line.
 */
const background: readonly Case[] = [
  {
    // `sleep 1; echo bg; exit 3` ends during the foreground `sleep 3; echo fg`, whose file goes.
    fixture: 'bash-background-round.json',
    id: 'bash-background-round',
    tasks: ['bg\n\n[exited with code 3]\n'],
  },
  {
    // `echo start; sleep 5; echo end` moves after 1 s, and the hold waits for its end.
    fixture: 'bash-moved.json',
    id: 'bash-moved',
    tasks: ['start\nend\n\n[exited with code 0]\n'],
  },
  {
    // TaskStop of `sleep 20` (b11111111), then `sleep 4` (b22222222), which the hold waits for.
    fixture: 'task-stop.json',
    id: 'task-stop',
    tasks: ['\n[killed]\n', '\n[exited with code 0]\n'],
  },
].map((entry) => ({
  ...entry,
  counted: true,
  fixture: new URL(`tests/fixtures/zeptos/${entry.fixture}`, root).pathname,
  prompt: 'go',
}))

/**
 * The workspace module that `zig build` writes with counted task ids, as `zeptos-counted` draws them.
 */
async function countedModule() {
  const url = new URL('zig-out/bin/zeptos-workspace-counted.wasm', root)
  return WebAssembly.compile(await Fs.readFile(url))
}

/** Runs `entry` through native `zeptos exec`, which must exit 0. */
function native(entry: Case) {
  return run(entry, async (options) => {
    const result = ChildProcess.spawnSync(
      bin(entry.counted ? 'zeptos-counted' : 'zeptos'),
      ['exec', '--orchestration', 'direct', '-m', 'claude-opus-5-5', entry.prompt],
      {
        cwd: options.work,
        encoding: 'utf8',
        env: {
          ...process.env,
          ZEPTOS_ANTHROPIC_API_KEY: 'sk-test',
          ZEPTOS_ANTHROPIC_BASE_URL: options.baseUrl,
        },
      },
    )
    expect(result.status, result.stderr).toBe(0)
  })
}

/** A codex or generic fixture of `tests/fixtures/zeptos` that calls the harness's own tools. */
type HarnessCase = {
  /** Text a request must carry, from outside the code under test. */
  expected?: string | undefined
  files?: Record<string, string> | undefined
  fixture: string
  harness: 'codex' | 'generic'
  model: string
  prompt: string
}

const harnessCases: readonly HarnessCase[] = [
  // `exec_command` of `echo hi`.
  { fixture: 'codex-exec-echo', harness: 'codex', model: 'custom-gpt', prompt: 'say hi' },
  // An `apply_patch` heredoc inside `exec_command`, which deletes nothing, then `cat`.
  {
    files: { 'notes.txt': 'old line\n' },
    fixture: 'codex-apply-patch',
    harness: 'codex',
    model: 'custom-gpt',
    prompt: 'fix notes',
  },
  // An unquoted heredoc whose body Bash would expand, refused before anything runs.
  {
    expected:
      'apply_patch heredoc may require shell expansion; quote the delimiter or use the ' +
      'apply_patch tool with the intended literal patch',
    files: { 'notes.txt': 'old line\n' },
    fixture: 'codex-heredoc-refused',
    harness: 'codex',
    model: 'custom-gpt',
    prompt: 'fix notes',
  },
  // `Bash`, which the catalog lacks, a failing heredoc, and stderr with exit 3.
  { fixture: 'codex-errors', harness: 'codex', model: 'custom-gpt', prompt: 'go' },
  // A known model's freeform `apply_patch`.
  {
    files: { 'notes.txt': 'old line\n' },
    fixture: 'codex-known-apply-patch',
    harness: 'codex',
    model: 'gpt-6.1-sol',
    prompt: 'fix notes',
  },
  // The `shell` and file tools of the generic harness, and their failures, modes, and paging.
  { fixture: 'generic-tools', harness: 'generic', model: 'custom-chat', prompt: 'do it' },
  { fixture: 'generic-tool-edges', harness: 'generic', model: 'custom-chat', prompt: 'do it' },
]

/**
 * Every request body in `record` as text, with the directory, the session, and the measured
 * values replaced: a codex result's chunk id and wall time and a generic result's `duration_ms`.
 */
async function harnessBodies(record: string, work: string): Promise<readonly string[]> {
  const names = (await Fs.readdir(record)).sort(
    (a, b) => Number(a.slice(4, -5)) - Number(b.slice(4, -5)),
  )
  return Promise.all(
    names.map(async (name) => {
      const entry = JSON.parse(await Fs.readFile(Path.join(record, name), 'utf8')) as {
        body: string
      }
      const body = JSON.parse(entry.body) as {
        client_metadata?: { session_id?: string }
        prompt_cache_key?: string
      }
      // A known model's item ids name the session, and its cache key is another id.
      let text = entry.body
      for (const id of [body.client_metadata?.session_id, body.prompt_cache_key])
        if (id) text = text.replaceAll(id, '<session>')
      return text
        .replaceAll(work, '<workdir>')
        .replace(/<timezone>[^<]*<\/timezone>/, '<timezone><tz></timezone>')
        .replace(/Chunk ID: [0-9a-f]{6}/g, 'Chunk ID: <chunk>')
        .replace(/Wall time: \d+\.\d{4} seconds/g, 'Wall time: <t> seconds')
        .replace(/duration_ms\\":\d+/g, 'duration_ms\\":<ms>')
    }),
  )
}

/** One run of a harness case through `fn`, returning its requests and the files it left. */
async function harnessRun(
  entry: HarnessCase,
  fn: (options: { baseUrl: string; work: string }) => Promise<void>,
) {
  const work = await directory(entry.files ?? {})
  const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-rec-'))
  try {
    const server = await Replay.start({
      fixture: `zeptos/${entry.fixture}.json`,
      mode: 'script',
      record,
    })
    await fn({ baseUrl: server.url, work })
    await server.close()
    return { bodies: await harnessBodies(record, work), files: await tree(work) }
  } finally {
    await Fs.rm(work, { force: true, recursive: true })
    await Fs.rm(record, { force: true, recursive: true })
  }
}

describe('workspace', () => {
  test.each([...cases, persisted, ...background])(
    '$id sends what native zeptos sends and leaves the same files',
    async (entry) => {
      const zeptos = await native(entry)

      const module = entry.counted ? await countedModule() : undefined
      const wasm = await run(entry, async (options) => {
        const client = Client.create({
          plugins: [workspace({ module, root: options.work })],
          providers: [anthropic({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
        })
        const session = await client.session.create({
          model: 'claude-opus-5-5',
          orchestration: 'direct',
        })
        const finished = await session.wait(await session.send({ prompt: entry.prompt }))
        expect(finished.status, finished.result?.error).toBe('completed')
        await client.dispose()
      })

      expect(wasm).toStrictEqual(zeptos)
      expect(zeptos.tasks).toStrictEqual(entry.tasks ?? [])
    },
  )

  test.each(harnessCases)(
    '$fixture runs the $harness catalog as native zeptos does and leaves the same files',
    async (entry) => {
      const zeptos = await harnessRun(entry, async (options) => {
        const env: NodeJS.ProcessEnv = { ...process.env }
        for (const name of [
          'OPENAI_API_KEY',
          'ZEPTOS_ANTHROPIC_BASE_URL',
          'ZEPTOS_OPENAI_BASE_URL',
        ])
          delete env[name]
        if (entry.harness === 'codex') {
          env.ZEPTOS_OPENAI_API_KEY = 'sk-replay'
          env.ZEPTOS_OPENAI_BASE_URL = options.baseUrl
        } else {
          env.ZEPTOS_CHAT_API_KEY = 'test-key'
          env.ZEPTOS_CHAT_BASE_URL = `${options.baseUrl}/v1`
        }
        const result = ChildProcess.spawnSync(
          bin('zeptos'),
          ['exec', '--orchestration', 'direct', '--ephemeral', '-m', entry.model, entry.prompt],
          { cwd: options.work, encoding: 'utf8', env },
        )
        expect(result.status, result.stderr).toBe(0)
        expect(result.stdout).toBe('Done.\n')
      })

      const wasm = await harnessRun(entry, async (options) => {
        const client = Client.create({
          plugins: [workspace({ root: options.work })],
          providers: [
            entry.harness === 'codex'
              ? openai({ apiKey: 'sk-test', baseUrl: options.baseUrl })
              : openaiCompatible({ apiKey: 'sk-test', baseUrl: `${options.baseUrl}/v1` }),
          ],
        })
        const session = await client.session.create({
          harness: entry.harness,
          model: entry.model,
          orchestration: 'direct',
        })
        const finished = await session.wait(await session.send({ prompt: entry.prompt }))
        expect(finished.result?.ok?.message).toBe('Done.')
        await client.dispose()
      })

      expect(wasm).toStrictEqual(zeptos)
      // Every call reached a tool of the catalog: no claude workspace text.
      expect(zeptos.bodies.join('')).not.toContain('No such tool available')
      if (entry.expected) expect(wasm.bodies.join('')).toContain(entry.expected)
    },
  )

  test('runs consecutive Reads together without parallelTools', async () => {
    // One reply with three Read calls, which only read and so share a batch.
    const entry = cases.find((entry) => entry.id === 'parallel-signature')!
    const zeptos = await native(entry)
    const order: string[] = []
    const sent = await run(entry, async (options) => {
      const client = Client.create({
        plugins: [workspace({ root: options.work })],
        providers: [anthropic({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
      })
      const session = await client.session.create({
        model: 'claude-opus-5-5',
        orchestration: 'direct',
      })
      session.on('events', (events) => {
        for (const event of events) {
          if (event.type !== 'tool.call' && event.type !== 'tool.result') continue
          if (event.payload.tool === 'Read') order.push(`${event.type} ${event.payload.callId}`)
        }
      })
      const finished = await session.wait(await session.send({ prompt: entry.prompt }))
      expect(finished.status, finished.result?.error).toBe('completed')
      await client.dispose()
    })

    expect(order.slice(0, 3)).toStrictEqual([
      'tool.call toolu_01',
      'tool.call toolu_02',
      'tool.call toolu_03',
    ])
    expect(order).toHaveLength(6)
    // The batches change when calls run, not what the model reads.
    expect(sent).toStrictEqual(zeptos)
  })

  test('reads files until a reply is full, and compacts once a request is', async () => {
    // The PDF is 3.5 MB in base64. A reply holds two of them, and a request nine.
    const files = { 'scan.pdf': `%PDF-1.4\n<</Type/Pages/Count 1>>\n${' '.repeat(2_600_000)}` }
    const work = await directory(files)
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-read-'))
    const mock = await Replay.start({ fixture: 'zeptos/read-media-full.json', record })
    const client = Client.create({
      plugins: [workspace({ root: work })],
      providers: [anthropic({ apiKey: 'sk-test', baseUrl: mock.url })],
    })
    const session = await client.session.create({
      model: 'custom-claude',
      orchestration: 'direct',
    })
    const seen: string[] = []
    session.on('events', (events) => {
      for (const event of events) {
        if (event.type === 'tool.result')
          seen.push(`${event.payload.callId} ${event.payload.status}`)
        if (event.type === 'model.compaction.started') seen.push('compaction')
      }
    })
    const finished = await session.wait(await session.send({ prompt: 'read it' }))
    expect(finished.status, finished.result?.error).toBe('completed')
    // A round's two Reads overlap, so either may end first.
    expect(seen.slice(0, 3).sort()).toStrictEqual([
      'toolu_01A failed',
      'toolu_01B failed',
      'toolu_01C failed',
    ])
    expect(seen.slice(3, 13).every((entry) => entry.endsWith('completed'))).toBe(true)
    expect(seen.slice(13)).toStrictEqual(['compaction'])
    // The last request holds the summary and the round after it.
    const last = JSON.stringify((await Replay.request(record, 7)).body)
    expect(last.split('"type":"document"').length - 1).toBe(2)
    await client.dispose()
  })

  test('retries an HTTP 500 after its wait and sends what native zeptos sends', async () => {
    // HTTP 500 `api_error`, then `Done.`, as the golden claude-direct-retry-500 records.
    const entry: Case = {
      fixture: new URL('tests/fixtures/zeptos/retry-500.json', root).pathname,
      id: 'retry-500',
      prompt: 'go',
    }
    const zeptos = await native(entry)

    const retries: Event.Payloads['model.attempt.retrying'][] = []
    let retried = 0
    let waited = 0
    const wasm = await run(entry, async (options) => {
      const client = Client.create({
        plugins: [workspace({ root: options.work })],
        providers: [anthropic({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
        // Seed 0 pins the jitter at 117%.
        retrySeed: 0,
      })
      const session = await client.session.create({
        model: 'claude-opus-5-5',
        orchestration: 'direct',
      })
      session.on('events', (events) => {
        for (const event of events) {
          if (event.type === 'model.attempt.retrying') {
            retries.push(event.payload)
            retried = Date.now()
          }
          if (event.type === 'assistant.delta' && waited === 0) waited = Date.now() - retried
        }
      })
      const finished = await session.wait(await session.send({ prompt: entry.prompt }))
      expect(finished.status, finished.result?.error).toBe('completed')
      await client.dispose()
    })

    // Attempt 1 of call 0 waits 500 ms * 117 / 100, the backoff with seed 0's jitter.
    expect(retries).toStrictEqual([
      {
        attempt: 1,
        delayNs: 585_000_000,
        error:
          'Messages HTTP 500: {"type":"error","error":{"type":"api_error","message":"Internal ' +
          'server error"},"request_id":"req_zc"}',
        errorClass: 'http_server',
        maxAttempts: 11,
        modelCallIndex: 0,
        nextAttempt: 2,
        serverRequestedDelay: false,
        throttled: false,
      },
    ])
    // The timer held the second attempt for the delay.
    expect(waited).toBeGreaterThanOrEqual(585)
    expect(wasm.bodies).toHaveLength(2)
    expect(wasm.bodies[1]).toStrictEqual(wasm.bodies[0])
    expect(wasm).toStrictEqual(zeptos)
  })
})
