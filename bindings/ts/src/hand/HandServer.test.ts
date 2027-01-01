/**
 * The TypeScript hand server against `zeptos hand` and the recorded hand exchanges: native
 * `zeptos exec --runner-connect` and `zeptos exec --hand` drive it as they drive `zeptos hand`, and must send
 * the model the same requests, and the probes of `tests/golden/hand-*` must get the replies
 * the golden holds, after naming the workspace, tasks, and machine facts, as the native
 * test in `bindings/zig/host/hand_server.zig` names them.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import { once } from 'node:events'
import * as Fs from 'node:fs/promises'
import * as Net from 'node:net'
import * as Os from 'node:os'
import * as Path from 'node:path'
import * as Readline from 'node:readline'
import { HandServer } from 'zeptos/hand'
import * as Replay from '../../test/Replay.js'

const root = new URL('../../../../', import.meta.url)
const repository = await Fs.realpath(root.pathname)
const zeptos = Path.join(repository, 'zig-out/bin/zeptos')
const oracle = (name: string) => Path.join(repository, 'tests/golden', name)

/** Every request in `record`, with the session, the directories, and machine facts named. */
async function sent(record: string, dirs: Record<string, string>) {
  const names = (await Fs.readdir(record)).sort(
    (a, b) => Number(a.slice(4, -5)) - Number(b.slice(4, -5)),
  )
  return Promise.all(
    names.map(async (name) => {
      const entry = JSON.parse(await Fs.readFile(Path.join(record, name), 'utf8')) as {
        body: string
      }
      const session = (JSON.parse(entry.body) as { prompt_cache_key: string }).prompt_cache_key
      // The directories go first, since the random end of one can hold a short id such as `s1`.
      let body = Replay.undated(entry.body)
      for (const [label, dir] of Object.entries(dirs)) body = body.replaceAll(dir, label)
      body = body.replaceAll(session, '<session>')
      return body
        .replace(/<timezone>[^<]*<\/timezone>/, '<timezone><tz></timezone>')
        .replace(/Chunk ID: [0-9a-f]+/g, 'Chunk ID: <chunk>')
        .replace(/Wall time: [0-9.]+ seconds/g, 'Wall time: <seconds> seconds')
    }),
  )
}

/**
 * Runs native `zeptos exec` with `args` on the codex `exec_command` fixture, or on the grok
 * harness's timeout fixture, with a fresh hand directory.
 */
async function brain(
  args: (handDir: string) => Promise<readonly string[]>,
  options: brain.Options = {},
) {
  const work = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-brain-')))
  const handDir = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hand-')))
  const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hand-rec-'))
  try {
    const server = await Replay.start({
      fixture: options.grok ? 'zeptos/hand-grok-timeout.json' : 'zeptos/codex-exec-echo.json',
      record,
    })
    const env: NodeJS.ProcessEnv = {
      ...process.env,
      ZEPTOS_OPENAI_API_KEY: 'sk-test',
      ZEPTOS_OPENAI_BASE_URL: server.url,
      ZEPTOS_RUNNER_TOKEN: 't',
      ZEPTOS_XAI_API_KEY: 'xai-test',
      ZEPTOS_XAI_BASE_URL: `${server.url}/v1`,
    }
    delete env.ZEPTOS_ANTHROPIC_BASE_URL
    // Not `spawnSync`, since a hand server in this process must keep serving meanwhile.
    const child = ChildProcess.spawn(
      zeptos,
      [
        'exec',
        '--orchestration',
        'direct',
        '--ephemeral',
        ...(options.grok ? ['--harness', 'grok', '-m', 'grok-4.7'] : ['-m', 'custom-gpt']),
        ...(await args(handDir)),
        'say hi',
      ],
      { cwd: work, env, stdio: ['ignore', 'pipe', 'pipe'] },
    )
    let stdout = ''
    let stderr = ''
    child.stdout.on('data', (chunk: Buffer) => (stdout += chunk))
    child.stderr.on('data', (chunk: Buffer) => (stderr += chunk))
    const [code] = (await once(child, 'exit')) as [number | null]
    await options.stop?.()
    // The `stderr` text holds zeptos's tool lines, such as `· exec_command`.
    expect({ code, stdout }, stderr).toStrictEqual({ code: 0, stdout: 'Done.\n' })
    await server.close()
    return await sent(record, { '<hand-workdir>': handDir, '<workdir>': work })
  } finally {
    await Promise.all(
      [work, handDir, record].map((dir) => Fs.rm(dir, { force: true, recursive: true })),
    )
  }
}

declare namespace brain {
  type Options = {
    /** Runs the grok harness, whose first command outlives its timeout. */
    grok?: boolean | undefined
    /** Stops the hand once the brain ended. */
    stop?: (() => unknown) | undefined
  }
}

/** Starts `zeptos hand --listen` in `dir` with bearer `t`, and returns its URL and a stop. */
async function nativeHand(dir: string) {
  const child = ChildProcess.spawn(
    zeptos,
    ['hand', '--listen', '127.0.0.1:0', '--name', 'h1', '--token', 't', '-C', dir],
    { stdio: ['ignore', 'ignore', 'pipe'] },
  )
  const line = (
    await Readline.createInterface({ input: child.stderr })[Symbol.asyncIterator]().next()
  ).value as string
  return { stop: () => child.kill(), url: `ws://${/listening on (\S+)/.exec(line)?.[1]}` }
}

/**
 * A connection to the hand at `url` that sends half an upgrade request and then nothing, open
 * until the caller destroys it.
 */
async function idle(url: string) {
  const at = new URL(url)
  const socket = Net.connect({ host: at.hostname, port: Number(at.port) })
  await once(socket, 'connect')
  socket.write('GET / HTTP/1.1\r\n')
  return socket
}

/** Names a background task's directory and id in a reply's text, as `nameTasks` does. */
function nameTasks(text: string) {
  let named = text
    .replaceAll('/tmp/zeptos/local/tasks/', '<tasks>/')
    // The hand's tasks directory takes its name, as `zeptos hand` sets the workspace's session, under
    // `os.tmpdir()`, which is `/var/folders/...` on macOS.
    .replaceAll(`${Path.join(Os.tmpdir(), 'zeptos', 'h1', 'tasks')}/`, '<tasks>/')
  for (const marker of ['with ID: ', '<tasks>/', '<task-id>']) {
    let at = 0
    for (let i = named.indexOf(marker, at); i >= 0; i = named.indexOf(marker, at)) {
      const from = i + marker.length
      if (from + 9 > named.length) break
      named = `${named.slice(0, from)}<task>${named.slice(from + 9)}`
      at = from
    }
  }
  return named
}

/** Names the elapsed times a cell's text states, as `nameTimes` does. */
function nameTimes(text: string) {
  let named = text
  for (const [open, close] of [
    ['Wall time ', ' seconds'],
    ['running for ', ' s'],
  ] as const) {
    let at = 0
    for (let i = named.indexOf(open, at); i >= 0; i = named.indexOf(open, at)) {
      const from = i + open.length
      const end = named.indexOf(close, from)
      if (end < 0) break
      named = `${named.slice(0, from)}<t>${named.slice(end)}`
      at = from
    }
  }
  return named
}

/** Names the machine facts of a reply value, as `nameFacts` does. Arrays are left as they are. */
function nameFacts(value: unknown): unknown {
  if (typeof value !== 'object' || value === null || Array.isArray(value)) return value
  const named: Record<string, unknown> = {}
  for (const [key, v] of Object.entries(value)) {
    if (key === 'structured_result' && typeof v === 'object' && v !== null && 'stdout' in v)
      named[key] = null
    else if (key === 'wall_time_seconds') named[key] = '<seconds>'
    else if (key === 'chunk_id') named[key] = '<chunk>'
    else if (key === 'Err' && typeof v === 'string' && v.startsWith('remote frame of '))
      named[key] = `remote frame of <n>${v.slice(v.indexOf(' bytes exceeds'))}`
    else if (
      (key === 'output_prefix' || key === 'output') &&
      typeof v === 'string' &&
      v.startsWith('Chunk ID: ')
    ) {
      const second = v.indexOf('\n', v.indexOf('\n') + 1)
      named[key] = `Chunk ID: <chunk>\nWall time: <seconds> seconds${v.slice(second)}`
    } else named[key] = nameFacts(v)
  }
  return named
}

/** A WebSocket to `url` with the bearer as a subprotocol, and its text messages in order. */
async function connect(url: string) {
  const socket = new WebSocket(url, ['bearer', 't'])
  const ready: string[] = []
  const waiting: ((text: string) => void)[] = []
  socket.addEventListener('message', (event) => {
    const waiter = waiting.shift()
    if (waiter) waiter(event.data as string)
    else ready.push(event.data as string)
  })
  await new Promise((resolve, reject) => {
    socket.addEventListener('open', resolve)
    socket.addEventListener('error', reject)
  })
  return {
    close: () => socket.close(),
    next: () =>
      ready.length > 0
        ? Promise.resolve(ready.shift()!)
        : new Promise<string>((resolve) => waiting.push(resolve)),
    send: (text: string) => socket.send(text),
  }
}

/** Orders reply frames by their request id, which each starts with as `{"type":"reply","id":N`. */
function byReplyId(a: string, b: string) {
  const id = (text: string) => Number(/"id":(\d+)/.exec(text)?.[1] ?? 0)
  return id(a) - id(b)
}

/**
 * Sends a probe's steps to a TypeScript hand server in `dir` and compares each reply, charge
 * included, with the one the golden holds, as `probe` in `bindings/zig/host/hand_server.zig` does.
 */
async function probe(options: { dir: string; name: string; pricing?: string; workspace: string }) {
  const steps = (
    await Fs.readFile(Path.join(oracle(options.dir), `${options.name}.steps.jsonl`), 'utf8')
  )
    .trimEnd()
    .split('\n')
    .map((line) => JSON.parse(line) as { send: unknown; wait?: number })
  const replies = (
    await Fs.readFile(Path.join(oracle(options.dir), `${options.name}.replies.jsonl`), 'utf8')
  )
    .trimEnd()
    .split('\n')
  const server = await HandServer.create({
    listen: '127.0.0.1:0',
    name: 'h1',
    pricing: options.pricing,
    root: options.workspace,
    token: 't',
  })
  const hand = await connect(`ws://127.0.0.1:${server.address!.port}/`)
  try {
    const got: string[] = []
    const want: string[] = []
    let read = 0
    for (const step of steps) {
      hand.send(JSON.stringify(step.send))
      const replied: string[] = []
      for (let n = 0; n < (step.wait ?? 1); n++)
        for (;;) {
          const text = await hand.next()
          // A cell's callbacks to the brain's host tools go out as the replies do.
          if (text.includes('"type":"reply"') || text.includes('"type":"callback')) {
            replied.push(text)
            break
          }
        }
      // The replies a step waits for come in the order their calls end, which concurrent calls
      // race for, so both sides are compared in id order, as `probe` in `hand_server.zig` does.
      got.push(...replied.sort(byReplyId))
      want.push(...replies.slice(read, read + replied.length).sort(byReplyId))
      read += replied.length
    }
    const normal = (text: string, dir: string) =>
      JSON.stringify(nameFacts(JSON.parse(nameTimes(nameTasks(text.replaceAll(dir, '<w>'))))))
    // A charge is compared as bytes, since its number is written as serde_json writes it.
    const charge = (text: string) => {
      const at = text.indexOf(',"charge":')
      return at < 0 ? '' : text.slice(at)
    }
    expect(read).toBe(replies.length)
    expect(got.map((text) => [normal(text, options.workspace), charge(text)])).toStrictEqual(
      want.map((text) => [normal(text, '/tmp/selhw'), charge(text)]),
    )
  } finally {
    hand.close()
    await server.close()
  }
}

describe('create', () => {
  test('over a WebSocket, zeptos exec --runner-connect sends what it sends with zeptos hand', async () => {
    // Each hand first takes a connection that never finishes its upgrade request, which must not
    // hold the brain back.
    let stalled: Net.Socket | undefined
    let listener: Awaited<ReturnType<typeof nativeHand>> | undefined
    const zeptosSent = await brain(
      async (handDir) => {
        listener = await nativeHand(handDir)
        stalled = await idle(listener.url)
        return ['--runner-connect', listener.url]
      },
      {
        stop: () => {
          stalled?.destroy()
          listener?.stop()
        },
      },
    )
    let server: HandServer.HandServer | undefined
    const tsSent = await brain(
      async (handDir) => {
        server = await HandServer.create({
          listen: '127.0.0.1:0',
          name: 'h1',
          root: handDir,
          token: 't',
        })
        const url = `ws://127.0.0.1:${server.address!.port}`
        stalled = await idle(url)
        return ['--runner-connect', url]
      },
      {
        stop: () => {
          stalled?.destroy()
          return server?.close()
        },
      },
    )

    expect(tsSent).toStrictEqual(zeptosSent)
    expect(tsSent[0]).toContain(
      'Hands ready for this session: h1 (workspace <hand-workdir>, 12 tools).',
    )
    expect(tsSent[1]).toContain('Process exited with code 0')
  })

  test('over stdio, zeptos exec --hand sends what it sends with zeptos hand --stdio', async () => {
    const example = Path.join(repository, 'bindings/ts/examples/hand-server.ts')
    const resolve = Path.join(repository, 'bindings/ts/scripts/internal/resolve.ts')
    const zeptosSent = await brain(async (handDir) => [
      '--hand',
      `${zeptos} hand --stdio --name zeptos -C ${handDir}`,
    ])
    const tsSent = await brain(async (handDir) => [
      '--hand',
      `cd ${handDir} && ${process.execPath} --import ${resolve} ${example}`,
    ])

    expect(tsSent).toStrictEqual(zeptosSent)
    expect(tsSent[0]).toContain('Hands ready for this session: zeptos (workspace')
  })

  test('ends a command of the grok harness at its timeout, as zeptos hand does', async () => {
    let listener: Awaited<ReturnType<typeof nativeHand>> | undefined
    const zeptosSent = await brain(
      async (handDir) => {
        listener = await nativeHand(handDir)
        return ['--runner-connect', listener.url]
      },
      { grok: true, stop: () => listener?.stop() },
    )
    let server: HandServer.HandServer | undefined
    const tsSent = await brain(
      async (handDir) => {
        const options = { listen: '127.0.0.1:0', name: 'h1', root: handDir, token: 't' }
        server = await HandServer.create(options)
        return ['--runner-connect', `ws://127.0.0.1:${server.address!.port}`]
      },
      { grok: true, stop: () => server?.close() },
    )

    expect(tsSent).toStrictEqual(zeptosSent)
    // The harness offers no tool that stops a background command.
    expect(tsSent[1]).toContain('Command timed out after')
  })

  test(
    'selected tools, job notices, the frame limit, output cuts, Read room, reply forms, and ' +
      'the kept reply bound answer as the goldens record',
    async () => {
      for (const [dir, name] of [
        ['hand-selected-tools', 'idle'],
        ['hand-selected-tools', 'busy'],
        ['hand-job-notices', 'wait'],
        ['hand-job-notices', 'join'],
        ['hand-frame-limit', 'big'],
        ['hand-exec-cut', 'cut'],
        ['hand-read-room', 'read'],
        ['hand-exec-forms', 'forms'],
        ['hand-kept-bound', 'bound'],
        ['hand-kept-bound', 'session'],
      ] as const)
        await probe({ dir, name, workspace: repository })
    },
  )

  test('pricing charges as the golden records', async () => {
    // The pricing probe writes files its rules name, so it runs in a directory of its own.
    const dir = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-priced-')))
    try {
      await probe({
        dir: 'hand-pricing',
        name: 'pricing',
        pricing: await Fs.readFile(Path.join(oracle('hand-pricing'), 'rules.json'), 'utf8'),
        workspace: dir,
      })
    } finally {
      await Fs.rm(dir, { force: true, recursive: true })
    }
  })

  test('reports the paths a call wrote as the golden records', async () => {
    // The probe writes and deletes files, so it runs in a directory of its own.
    const dir = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-written-')))
    try {
      await probe({ dir: 'hand-written', name: 'written', workspace: dir })
    } finally {
      await Fs.rm(dir, { force: true, recursive: true })
    }
  })

  test(
    'runs exec and wait as cells, with nested calls, the store, cancels, and refusals, as ' +
      'the goldens record',
    async () => {
      // The cells write files, so they run in a directory of their own.
      const dir = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-cells-')))
      try {
        for (const name of ['run', 'cancel', 'callback', 'cap', 'background'])
          await probe({ dir: 'hand-cells', name, workspace: dir })
      } finally {
        await Fs.rm(dir, { force: true, recursive: true })
      }
    },
  )

  test('refuses a wrong credential as the golden records', async () => {
    const server = await HandServer.create({ listen: '127.0.0.1:0', token: 't' })
    const outcomes: HandServer.Outcome[] = []
    server.on('session', (session) => outcomes.push(session.outcome))
    const upgrade = (header: string) =>
      new Promise<string>((resolve) => {
        const socket = Net.connect({ host: '127.0.0.1', port: server.address!.port })
        let got = Buffer.alloc(0)
        socket.on('data', (chunk) => (got = Buffer.concat([got, chunk])))
        socket.on('close', () => resolve(got.toString('latin1')))
        socket.write(
          `GET / HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: ` +
            `websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: ` +
            `dGhlIHNhbXBsZSBub25jZQ==\r\n${header}\r\n`,
        )
      })

    expect(await upgrade('Authorization: Bearer wrong\r\n')).toBe(
      'HTTP/1.1 401 Unauthorized\r\ncontent-length: 25\r\n\r\ninvalid runner credential',
    )
    expect(await upgrade('Sec-WebSocket-Protocol: bearer, wrong\r\n')).toBe(
      'HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: ' +
        'websocket\r\nSec-WebSocket-Accept: ' +
        's3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\nSec-WebSocket-Protocol: ' +
        'bearer\r\n\r\n\x88\x1b\x03\xf0invalid runner credential',
    )
    await server.close()
    expect(outcomes).toStrictEqual(['refused', 'refused'])
  })

  test('closes a connection while maxUpgrades upgraded brains wait, as zeptos hand bounds its queue', async () => {
    const server = await HandServer.create({ listen: '127.0.0.1:0', token: 't' })
    const url = `ws://127.0.0.1:${server.address!.port}/`
    // One brain is served, and eight wait for it.
    const brains = []
    for (let i = 0; i < 9; i++) brains.push(await connect(url))
    const refused = new WebSocket(url, ['bearer', 't'])
    const opened = await new Promise<boolean>((resolve) => {
      refused.addEventListener('open', () => resolve(true))
      refused.addEventListener('close', () => resolve(false))
    })
    expect(opened).toBe(false)
    for (const brain of brains) brain.close()
    await server.close()
  })

  test('refuses the options zeptos hand refuses', async () => {
    const reasons = await Promise.all(
      (
        [
          {},
          { listen: '127.0.0.1:0', stdio: true, token: 't' },
          { listen: '127.0.0.1:0' },
          { listen: 'localhost:7000', token: 't' },
          { listen: '10.0.0.1:7000', token: 't' },
          { listen: '127.0.0.1:0', pricing: '{', token: 't' },
        ] as const
      ).map((options) =>
        HandServer.create(options).then(
          () => 'started',
          (error: HandServer.InvalidOptionError) => error.reason,
        ),
      ),
    )
    expect(reasons).toStrictEqual([
      'listen-or-stdio',
      'listen-or-stdio',
      'token',
      'address',
      'not-loopback',
      'pricing',
    ])
  })
})
