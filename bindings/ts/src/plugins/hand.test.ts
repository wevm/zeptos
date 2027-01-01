/**
 * The `hand()` plugin against native `zeptos exec`: the codex fixture's `exec_command` call runs on a
 * real `zeptos hand`, over a WebSocket to `zeptos hand --listen` and over the stdio of `zeptos hand --stdio`,
 * once through the TypeScript host on the wasm engine and once through `zeptos exec --runner-connect`
 * or `--hand`. Both must send identical model requests: the hands summary with the hand's
 * name, workspace, and tool count, the hand's workspace as `cwd`, and the hand's reply as the
 * call's output.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import { once } from 'node:events'
import * as Fs from 'node:fs/promises'
import * as Net from 'node:net'
import * as Os from 'node:os'
import * as Path from 'node:path'
import * as Readline from 'node:readline'
import * as Tls from 'node:tls'
import { WebSocket, WebSocketServer } from 'ws'
import { Client, type Plugin, Session, Store } from 'zeptos'
import { HandServer } from 'zeptos/hand'
import { hand, sandbox } from 'zeptos/plugins'
import { anthropic, openai } from 'zeptos/providers'
import { http } from 'zeptos/transports'
import * as Certificate from '../../test/Certificate.js'
import * as Replay from '../../test/Replay.js'
import { tools } from '../../test/Tools.js'

const root = new URL('../../../../', import.meta.url)
const zeptos = Path.join(root.pathname, 'zig-out/bin/zeptos')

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
      // A Responses request names the session in its cache key, and a Messages one in its metadata.
      const parsed = JSON.parse(entry.body) as {
        metadata?: { user_id: string }
        prompt_cache_key?: string
      }
      const session =
        parsed.prompt_cache_key ??
        (JSON.parse(parsed.metadata!.user_id) as { session_id: string }).session_id
      // The directories go first, since the random end of one can hold a short id such as `s1`.
      let body = Replay.undated(entry.body)
      for (const [label, dir] of Object.entries(dirs)) body = body.replaceAll(dir, label)
      body = body.replaceAll(session, '<session>')
      return (
        body
          .replace(/<timezone>[^<]*<\/timezone>/, '<timezone><tz></timezone>')
          .replace(/Chunk ID: [0-9a-f]+/g, 'Chunk ID: <chunk>')
          .replace(/Wall time: [0-9.]+ seconds/g, 'Wall time: <seconds> seconds')
          // A cell's header and its running calls state times its clock measured.
          .replace(/Wall time [0-9.]+ seconds/g, 'Wall time <seconds> seconds')
          .replace(/running for [0-9.]+ s/g, 'running for <seconds> s')
      )
    }),
  )
}

/** Starts `zeptos hand --listen` in `dir` with bearer `t`, and returns its URL and a stop. */
async function listen(dir: string) {
  const child = ChildProcess.spawn(
    zeptos,
    ['hand', '--listen', '127.0.0.1:0', '--name', 'h1', '--token', 't', '-C', dir],
    { stdio: ['ignore', 'ignore', 'pipe'] },
  )
  const line = (
    await Readline.createInterface({ input: child.stderr })[Symbol.asyncIterator]().next()
  ).value as string
  const at = /listening on (\S+)/.exec(line)?.[1]
  if (!at) throw new Error(`zeptos hand printed ${line}`)
  return {
    stop: () => child.kill(),
    url: `ws://${at}`,
  }
}

/**
 * A TCP proxy to the hand on the port `target` returns, which ends every connection once
 * `dir/started` exists, as a network that drops would, and then calls `dropped`.
 */
async function proxy(dir: string, options: { dropped: () => void; target: () => number }) {
  const { dropped, target } = options
  const open = new Set<Net.Socket>()
  let done = false
  const server = Net.createServer((client) => {
    const up = Net.connect({ host: '127.0.0.1', port: target() })
    for (const socket of [client, up]) {
      open.add(socket)
      socket.on('error', () => {})
      socket.on('close', () => {
        open.delete(socket)
        client.destroy()
        up.destroy()
      })
    }
    client.pipe(up)
    up.pipe(client)
  })
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
  // The proxy watches the directory, so the drop follows the file's creation without a poll.
  const watching = new AbortController()
  const drop = () => {
    if (done) return
    done = true
    dropped()
    for (const socket of open) socket.destroy()
  }
  void (async () => {
    try {
      for await (const change of Fs.watch(dir, { signal: watching.signal }))
        if (change.filename === 'started') return drop()
    } catch (error) {
      if ((error as Error).name !== 'AbortError') throw error
    }
  })()
  return {
    close() {
      watching.abort()
      for (const socket of open) socket.destroy()
      server.close()
    },
    url: `ws://127.0.0.1:${(server.address() as Net.AddressInfo).port}`,
  }
}

/**
 * A TLS server on `localhost` in front of the server at `target`, as a host's private address is.
 * It answers 401 without `authorization: Bearer org`, and passes the header on. It counts the
 * upgrades it let through.
 */
async function gateway(target: string, options: { cert: string; key: string }) {
  const open = new Set<Net.Socket>()
  let upgrades = 0
  const server = Tls.createServer(options, (client) => {
    let head = Buffer.alloc(0)
    open.add(client)
    client.on('error', () => {})
    client.on('close', () => open.delete(client))
    client.on('data', function read(chunk: Buffer) {
      head = Buffer.concat([head, chunk])
      if (!head.includes('\r\n\r\n')) return
      client.off('data', read)
      if (!/^authorization: Bearer org\r$/im.test(head.toString('latin1')))
        return client.end('HTTP/1.1 401 Unauthorized\r\ncontent-length: 0\r\n\r\n')
      upgrades++
      const up = Net.connect({ host: '127.0.0.1', port: Number(new URL(target).port) })
      up.on('error', () => {})
      up.on('close', () => client.destroy())
      client.on('close', () => up.destroy())
      up.write(head)
      client.pipe(up)
      up.pipe(client)
    })
  })
  server.on('tlsClientError', () => {})
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
  return {
    close() {
      for (const socket of open) socket.destroy()
      server.close()
    },
    upgrades: () => upgrades,
    url: `wss://localhost:${(server.address() as Net.AddressInfo).port}/hand`,
  }
}

/**
 * Runs `fn` against `zeptos-mock` on `fixture`, the codex `exec_command` one by default, with a fresh
 * hand directory unless `shared` names one the caller keeps.
 */
async function run(
  fn: (options: { baseUrl: string; handDir: string; work: string }) => Promise<void>,
  options: {
    /** The fixture `zeptos-mock` replays. @default 'zeptos/codex-exec-echo.json' */
    fixture?: string | undefined
    /** A hand directory the caller keeps, instead of a fresh one. */
    shared?: string | undefined
  } = {},
) {
  const fixture = options.fixture ?? 'zeptos/codex-exec-echo.json'
  const shared = options.shared
  const work = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-brain-')))
  const handDir =
    shared ?? (await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hand-'))))
  const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hand-rec-'))
  try {
    const server = await Replay.start({ fixture, record })
    await fn({ baseUrl: server.url, handDir, work })
    await server.close()
    return await sent(record, { '<hand-workdir>': handDir, '<workdir>': work })
  } finally {
    await Promise.all(
      [work, ...(shared ? [] : [handDir]), record].map((dir) =>
        Fs.rm(dir, { force: true, recursive: true }),
      ),
    )
  }
}

/**
 * Where a link ends: at frame `frame` from `from`, counted from 0 after the upgrade, of which
 * `bytes` still pass. A negative count leaves that many bytes out. None pass by default.
 */
type Cut = { bytes?: number; frame: number; from: 'brain' | 'hand' }

/**
 * A TCP proxy to the hand at `port` that ends connection `n` at `cuts[n]`, as a network that drops
 * there would. Later connections pass every frame.
 */
async function cutAt(port: number, cuts: readonly Cut[]) {
  const open = new Set<Net.Socket>()
  let connections = 0
  const server = Net.createServer((client) => {
    const up = Net.connect({ host: '127.0.0.1', port })
    for (const socket of [client, up]) {
      open.add(socket)
      socket.on('error', () => {})
      socket.on('close', () => {
        open.delete(socket)
        client.destroy()
        up.destroy()
      })
    }
    const cut = cuts[connections++]
    for (const [from, to, side] of [
      [client, up, 'brain'],
      [up, client, 'hand'],
    ] as const) {
      // The upgrade head, then whole frames, each counted before it goes on.
      let input = Buffer.alloc(0)
      let upgraded = false
      let index = 0
      from.on('data', (chunk: Buffer) => {
        input = Buffer.concat([input, chunk])
        if (!upgraded) {
          const end = input.indexOf('\r\n\r\n')
          if (end < 0) return
          to.write(input.subarray(0, end + 4))
          input = input.subarray(end + 4)
          upgraded = true
        }
        for (;;) {
          if (input.length < 2) return
          const short = input[1]! & 0x7f
          const masked = (input[1]! & 0x80) !== 0
          const at = (() => {
            if (short === 126) return 4
            return short === 127 ? 10 : 2
          })()
          if (input.length < at) return
          const length = (() => {
            if (short === 126) return input.readUInt16BE(2)
            return short === 127 ? Number(input.readBigUInt64BE(2)) : short
          })()
          const size = at + (masked ? 4 : 0) + length
          if (input.length < size) return
          const frame = input.subarray(0, size)
          input = input.subarray(size)
          if (side === cut?.from && index === cut.frame) {
            // The bytes that pass leave before the end, which `destroy` would overtake.
            to.write(frame.subarray(0, cut.bytes ?? 0), () => {
              client.destroy()
              up.destroy()
            })
            return
          }
          index++
          to.write(frame)
        }
      })
    }
  })
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
  return {
    close() {
      for (const socket of open) socket.destroy()
      server.close()
    },
    url: `ws://127.0.0.1:${(server.address() as Net.AddressInfo).port}`,
  }
}

/**
 * `zeptos exec` with `args` in `work`, which must print the fixture's answer and exit 0. Direct calls
 * by default, as the first cases compare them.
 */
function native(
  args: readonly string[],
  options: {
    baseUrl: string
    harness?: 'claude' | undefined
    orchestration?: string
    work: string
  },
) {
  const env: NodeJS.ProcessEnv = {
    ...process.env,
    ZEPTOS_OPENAI_API_KEY: 'sk-test',
    ZEPTOS_OPENAI_BASE_URL: options.baseUrl,
    ZEPTOS_RUNNER_TOKEN: 't',
  }
  delete env.ZEPTOS_ANTHROPIC_BASE_URL
  const claude = options.harness === 'claude'
  if (claude) {
    delete env.ZEPTOS_OPENAI_BASE_URL
    env.ZEPTOS_ANTHROPIC_API_KEY = 'sk-test'
    env.ZEPTOS_ANTHROPIC_BASE_URL = options.baseUrl
  }
  const result = ChildProcess.spawnSync(
    zeptos,
    [
      'exec',
      '--orchestration',
      options.orchestration ?? 'direct',
      '--ephemeral',
      ...(claude ? ['--harness', 'claude', '-m', 'custom-claude'] : ['-m', 'custom-gpt']),
      ...args,
      'say hi',
    ],
    { cwd: options.work, encoding: 'utf8', env },
  )
  expect(result.status, result.stderr).toBe(0)
  expect(result.stdout).toBe('Done.\n')
}

/**
 * `native` without blocking, so a proxy in this process forwards the hand's frames while `zeptos`
 * runs.
 */
async function nativeAsync(args: readonly string[], options: { baseUrl: string; work: string }) {
  const env: NodeJS.ProcessEnv = {
    ...process.env,
    ZEPTOS_OPENAI_API_KEY: '[REDACTED:api-key]',
    ZEPTOS_OPENAI_BASE_URL: options.baseUrl,
    ZEPTOS_RUNNER_TOKEN: 't',
  }
  delete env.ZEPTOS_ANTHROPIC_BASE_URL
  const child = ChildProcess.spawn(
    zeptos,
    ['exec', '--orchestration', 'direct', '--ephemeral', '-m', 'custom-gpt', ...args, 'say hi'],
    { cwd: options.work, env },
  )
  let stdout = ''
  let stderr = ''
  child.stdout.on('data', (chunk: Buffer) => (stdout += chunk))
  child.stderr.on('data', (chunk: Buffer) => (stderr += chunk))
  const status = await new Promise<number | null>((resolve) => child.on('close', resolve))
  expect(status, stderr).toBe(0)
  expect(stdout).toBe('Done.\n')
}

/**
 * One TypeScript session with `plugins` that sends the prompt and must complete, with direct
 * calls unless `orchestration` says otherwise.
 */
async function typescript(
  options: Pick<Client.create.Options, 'defaults' | 'plugins'> & {
    harness?: 'claude' | undefined
    orchestration?: 'code-mode' | undefined
  },
  baseUrl: string,
) {
  const claude = options.harness === 'claude'
  const client = Client.create({
    ...(options.defaults ? { defaults: options.defaults } : {}),
    ...(options.plugins ? { plugins: options.plugins } : {}),
    providers: [
      claude ? anthropic({ apiKey: 'sk-test', baseUrl }) : openai({ apiKey: 'sk-test', baseUrl }),
    ],
  })
  const session = await client.session.create({
    harness: claude ? 'claude' : 'codex',
    model: claude ? 'custom-claude' : 'custom-gpt',
    orchestration: options.orchestration ?? 'direct',
  })
  const finished = await session.wait(await session.send({ prompt: 'say hi' }))
  expect(finished.status, finished.result?.error).toBe('completed')
  await client.dispose()
}

describe('hand', () => {
  test.each(['active', 'cancel'])(
    'runs calls beside each other, and holds the next turn behind them: %s',
    async (mode) => {
      await run(
        async (options) => {
          const { handDir, work } = options
          const file = `${work}/frames`
          const command = `tee ${file} | ${zeptos} hand --stdio -C ${handDir}`
          const store = Store.memory()
          ChildProcess.execFileSync('mkfifo', [`${handDir}/gate`])
          const client = Client.create({
            plugins: [hand({ command, root: work })],
            providers: [openai({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
            store,
          })
          const actions = () => Fs.readFile(`${handDir}/actions`, 'utf8').catch(() => '')
          try {
            const session = await client.session.create({ harness: 'codex', model: 'custom-gpt' })
            const request = await session.send({ prompt: 'go' })
            // The gate still holds A, so B ran beside it.
            await expect.poll(async () => (await actions()).split('\n').sort()).toContain('B')
            await expect.poll(async () => (await actions()).split('\n').sort()).toContain('A')
            if (mode === 'cancel') {
              await session.cancel(request)
              await session.wait(request)
              // The next turn's call waits for the first turn's end on the hand, which waits for A.
              const next = await session.send({ prompt: 'again' })
              const intents = async () => {
                const rows = await store.read(`journal/${session.id}`, 0, 64)
                return rows.filter((row) => {
                  const header = Buffer.from(row, 'base64')
                  return header[12] === 0 && header[13] === 4
                }).length
              }
              await expect.poll(intents).toBe(3)
              await session.cancel(next)
              await session.wait(next)
            }
            await Fs.writeFile(`${handDir}/gate`, 'go\n')
            await session.wait(request)
            const ends = async () =>
              (await Fs.readFile(file, 'utf8')).split('"CancelTurn"').length - 1
            await expect.poll(ends).toBe(mode === 'active' ? 1 : 2)
            // A call canceled before the hand could take it never goes out.
            const frames = await Fs.readFile(file, 'utf8')
            expect(frames.match(/"operation":\{"Call"/g)).toHaveLength(mode === 'active' ? 3 : 2)
            expect((await actions()).includes('C')).toBe(mode === 'active')
          } finally {
            await client.dispose()
          }
        },
        { fixture: 'zeptos/cell-hand-queue.json' },
      )
    },
  )

  test('queues cloud, local, then the cloud default on one session', async () => {
    const requests = await run(
      async (options) => {
        const command = (dir: string) =>
          `echo start >> ${dir}/starts; tee -a ${dir}/frames | ${zeptos} hand --stdio -C ${dir}`
        const client = Client.create({
          plugins: [
            hand({ command: command(options.handDir), id: 'cloud' }),
            hand({ command: command(options.work), id: 'local' }),
          ],
          providers: [openai({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
        })
        try {
          const session = await client.session.create({
            hand: 'cloud',
            harness: 'codex',
            model: 'custom-gpt',
            orchestration: 'direct',
          })
          for (const dir of [options.handDir, options.work])
            expect(await Fs.readdir(dir)).toStrictEqual([])

          const turns = await Promise.all([
            session.send({ prompt: 'first' }),
            session.send({ hand: 'local', prompt: 'second' }),
            session.send({ prompt: 'third' }),
          ])
          for (const turn of turns) {
            const finished = await session.wait(turn)
            expect(finished.status, finished.result?.error).toBe('completed')
          }
          for (const dir of [options.handDir, options.work])
            expect(await Fs.readFile(Path.join(dir, 'starts'), 'utf8')).toBe('start\n')
          const frames = await Fs.readFile(Path.join(options.handDir, 'frames'), 'utf8')
          // Only the first turn ends on cloud before its second call.
          expect(frames.split('call_zcEcho3')[0]!.match(/CancelTurn/g)).toHaveLength(1)
        } finally {
          await client.dispose()
        }
      },
      { fixture: 'zeptos/hand-turns.json' },
    )

    expect(requests).toHaveLength(6)
    for (const [turn, dir] of ['<hand-workdir>', '<workdir>', '<hand-workdir>'].entries()) {
      for (const request of requests.slice(turn * 2, turn * 2 + 2)) {
        expect(request.match(/<cwd>.*?<\/cwd>/g)?.at(-1)).toBe(`<cwd>${dir}</cwd>`)
        expect(request.match(/Selected hand: \w+/g)?.at(-1)).toBe(
          turn === 1 ? 'Selected hand: local' : 'Selected hand: cloud',
        )
      }
      expect(requests[turn * 2 + 1]).toContain(`${dir}\\nvisit\\n${turn === 2 ? 'visit\\n' : ''}`)
    }
  })

  test('cancels a pending handshake and never falls back after an attach failure', async () => {
    const requests = await run(async (options) => {
      const client = Client.create({
        plugins: [
          hand({ command: `${zeptos} hand --stdio -C ${options.handDir}`, id: 'local' }),
          hand({ command: `touch ${options.work}/waiting; cat >/dev/null`, id: 'slow' }),
          hand({ command: 'exit 1', id: 'broken' }),
        ],
        providers: [openai({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
      })
      try {
        const session = await client.session.create({
          hand: 'local',
          harness: 'codex',
          model: 'custom-gpt',
          orchestration: 'direct',
        })
        const pending = await session.send({ hand: 'slow', prompt: 'cancel' })
        await expect.poll(() => Fs.readdir(options.work)).toContain('waiting')
        await session.cancel(pending)
        expect((await session.wait(pending)).status).toBe('cancelled')

        const failed = await session.send({ hand: 'broken', prompt: 'no fallback' })
        expect((await session.wait(failed)).status).toBe('failed')
        const local = await session.send({ prompt: 'say hi' })
        expect((await session.wait(local)).status).toBe('completed')
      } finally {
        await client.dispose()
      }
    })
    expect(requests).toHaveLength(2)
    expect(requests[0]).toContain('<cwd><hand-workdir></cwd>')
    expect(requests[0]).not.toContain('no fallback')
  })

  test('rejects ambiguous, unknown, and incompatible hand choices before attachment', async () => {
    const command = `${zeptos} hand --stdio`
    const cloud = hand({ command, id: 'cloud' })
    const local = hand({ command, id: 'local' })
    const providers = [openai({ apiKey: 'sk-test' })]
    expect(() => Client.create({ plugins: [cloud, cloud], providers })).toThrow('hand:cloud')
    expect(() => Client.create({ plugins: [cloud, hand({ command })], providers })).toThrow(
      'a description on each hand',
    )

    // An untyped caller can supply selectors the literal types exclude.
    const client: Client.Client = Client.create({ plugins: [cloud, local], providers })
    try {
      await expect(client.session.create()).rejects.toThrow('default')
      await expect(client.session.create({ hand: 'other' })).rejects.toThrow('names no hand')
      await expect(
        client.session.create({ hand: 'local', harness: 'plain', maxDepth: 1 }),
      ).rejects.toThrow('with the hand plugin')
      await expect(client.session.create({ deadline: 1, hand: 'local' })).rejects.toThrow(
        'deadline',
      )
      const session = await client.session.create({ hand: 'cloud' })
      await expect(session.send({ hand: 'other', prompt: 'pwd' })).rejects.toThrow('names no hand')
    } finally {
      await client.dispose()
    }
  })

  test('over a WebSocket, sends what zeptos exec --runner-connect sends', async () => {
    const zeptosSent = await run(async (options) => {
      const listener = await listen(options.handDir)
      try {
        native(['--runner-connect', listener.url], options)
      } finally {
        listener.stop()
      }
    })
    const tsSent = await run(async (options) => {
      const listener = await listen(options.handDir)
      try {
        // The hand replaces the default workspace, so the requests match zeptos's.
        await typescript(
          { plugins: [hand({ root: options.work, token: 't', url: listener.url })] },
          options.baseUrl,
        )
      } finally {
        listener.stop()
      }
    })

    expect(tsSent).toStrictEqual(zeptosSent)
    expect(tsSent[0]).toContain(
      'Hands ready for this session: h1 (workspace <hand-workdir>, 12 tools).',
    )
    expect(tsSent[1]).toContain('Process exited with code 0')
  })

  test('over stdio, sends what zeptos exec --hand sends', async () => {
    const command = (dir: string) => `${zeptos} hand --stdio --name h1 -C ${dir}`
    const zeptosSent = await run(async (options) =>
      native(['--hand', command(options.handDir)], options),
    )
    const tsSent = await run(async (options) =>
      typescript(
        { plugins: [hand({ command: command(options.handDir), root: options.work })] },
        options.baseUrl,
      ),
    )

    expect(tsSent).toStrictEqual(zeptosSent)
  })

  test.each([{ allowedTools: [] }, { allowedTools: ['bash'] }])(
    'denies direct Bash locally with $allowedTools',
    async (policy) => {
      const requests = await run(
        async (options) => {
          const { baseUrl, handDir, work } = options
          const command = `tee ${work}/frames | ${zeptos} hand --stdio -C ${handDir}`
          await typescript(
            { harness: 'claude', plugins: [hand({ ...policy, command, root: work })] },
            baseUrl,
          )
          expect(await Fs.readFile(`${work}/frames`, 'utf8')).not.toContain('{"Call":{')
        },
        { fixture: 'zeptos/bash-echo.json' },
      )
      expect(requests[1]).toContain('Tool not allowed by this hand.')
      expect(requests[1]).toContain('"is_error":true')
    },
  )

  test.each([undefined, 'cloud'])(
    'checks each nested call before dispatch to a restricted hand (id %s)',
    async (id) => {
      const requests = await run(
        async (options) => {
          const { baseUrl, handDir, work } = options
          const command = `tee ${work}/frames | ${zeptos} hand --stdio -C ${handDir}`
          const allowedTools = ['Bash', 'exec', 'wait', 'write']
          await typescript(
            {
              harness: 'claude',
              orchestration: 'code-mode',
              plugins: [hand({ allowedTools, command, id, root: work })],
            },
            baseUrl,
          )
          const frames = await Fs.readFile(`${work}/frames`, 'utf8')
          expect(frames).not.toContain('{"Execute":{')
          expect(frames).not.toContain('{"Wait":{')
          expect(frames).toContain('{"Call":{"name":"Bash"')
          expect(frames).not.toMatch(/"name":"(Write|Edit|Read)"/)
          expect(await Fs.readdir(handDir)).not.toContain('notes.txt')
        },
        { fixture: 'zeptos/claude-cell.json' },
      )
      expect(requests[1]).toContain('Tool not allowed by this hand.')
    },
  )

  test('keeps Code Mode on the brain even when the hand can run cells', async () => {
    const command = (dir: string) =>
      `tee -a ${dir}.frames | ${zeptos} hand --stdio --name h1 -C ${dir}`
    const frames: string[] = []
    const keep = async (dir: string) => {
      frames.push(await Fs.readFile(`${dir}.frames`, 'utf8'))
      await Fs.rm(`${dir}.frames`)
    }
    const fixture = 'zeptos/codex-cell-wait.json'
    const zeptosSent = await run(
      async (options) => {
        native(['--hand', command(options.handDir)], {
          ...options,
          orchestration: 'code-mode',
        })
        await keep(options.handDir)
      },
      { fixture: fixture },
    )
    const tsSent = await run(
      async (options) => {
        await typescript(
          {
            orchestration: 'code-mode',
            plugins: [hand({ command: command(options.handDir), root: options.work })],
          },
          options.baseUrl,
        )
        await keep(options.handDir)
      },
      { fixture: fixture },
    )

    expect(tsSent).toStrictEqual(zeptosSent)
    for (const sent of frames) {
      expect(sent).not.toContain('{"Execute":{')
      expect(sent).not.toContain('{"Wait":{')
      expect(sent).toContain('{"Call":{"name":"exec_command"')
      expect(sent).toMatch(/"call_id":"zeptos\/code-[0-9a-f-]+\/1"/)
      const id = sent.match(/"id":(\d+),"operation":\{"Call"/)?.[1]
      expect(sent).toContain(`{"type":"ack","ids":[${id}]}`)
    }
  })

  test("with `cells: 'hand'`, sends the model what cells on the brain send", async () => {
    const frames: string[] = []
    const sentWith = (cells: 'brain' | 'hand') =>
      run(
        async (options) => {
          const { handDir } = options
          const command = `tee -a ${handDir}.frames | ${zeptos} hand --stdio --name h1 -C ${handDir}`
          await typescript(
            { orchestration: 'code-mode', plugins: [hand({ cells, command, root: options.work })] },
            options.baseUrl,
          )
          frames.push(await Fs.readFile(`${handDir}.frames`, 'utf8'))
          await Fs.rm(`${handDir}.frames`)
        },
        { fixture: 'zeptos/codex-cell-wait.json' },
      )
    const brain = await sentWith('brain')
    const onHand = await sentWith('hand')

    expect(onHand).toStrictEqual(brain)
    expect(frames[0]).not.toContain('{"CellStep":{')
    expect(frames[1]).toContain('{"CellStep":{')
    // The script's calls still come back to the brain, which sends each as any other call.
    expect(frames[1]).toMatch(/"call_id":"zeptos\/code-[0-9a-f-]+\/1"/)
  })

  test('answers a message while a script computes on the hand, and drops the script', async () => {
    const work = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hand-')))
    // The script is `while (true) {}`, which runs until its fuel ends or the hand does.
    const server = await Replay.start({ fixture: 'zeptos/hand-cell-busy.json', mode: 'script' })
    const client = Client.create({
      plugins: [
        hand({
          cells: 'hand',
          command: `tee -a ${work}/frames | ${zeptos} hand --stdio -C ${work}`,
          root: work,
        }),
      ],
      providers: [anthropic({ apiKey: 'sk-test', baseUrl: server.url })],
    })
    try {
      const session = await client.session.create({ model: 'custom-claude' })
      const frames = () => Fs.readFile(`${work}/frames`, 'utf8')
      await session.send({ prompt: 'start', requestId: 'r1' })
      await expect.poll(frames).toContain('{"CellStep":{')
      await session.send({ prompt: 'what are you doing', requestId: 'r2', steer: true })
      // `Done.` would answer a script that ended first.
      expect((await session.wait({ requestId: 'r1' })).result?.ok?.message).toBe('Steered.')
      // It names no operation, so the next turn's script does not wait behind this one.
      await expect.poll(frames).toMatch(/\{"CellDrop":\{"session_id":"[^"]+","run":\d+\}\}/)
      // The turn's end reaches the hand too, so the next turn does not wait for the script.
      await expect.poll(frames).toContain('"CancelTurn"')
      expect((await frames()).match(/\{"CellStep":/g)).toHaveLength(1)
    } finally {
      await client.dispose()
      await server.close()
      await Fs.rm(work, { force: true, recursive: true })
    }
  })

  test('thaws a script on another hand from a snapshot longer than a frame', async () => {
    // The script fills 1,200,000 bytes with random numbers, and waits on `sleep 30`.
    const work = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hand-')))
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hand-rec-'))
    const server = await Replay.start({
      fixture: 'zeptos/hand-cell-thaw.json',
      mode: 'script',
      record,
    })
    const store = Store.memory()
    const open = () =>
      Client.create({
        plugins: [
          hand({
            cells: 'hand',
            command: `tee -a ${work}/frames | ${zeptos} hand --stdio -C ${work}`,
            root: work,
          }),
        ],
        providers: [anthropic({ apiKey: 'sk-test', baseUrl: server.url })],
        store,
      })
    const first = open()
    const second = open()
    try {
      const session = await first.session.create({ id: 's1', model: 'custom-claude' })
      const called = new Promise<void>((resolve) =>
        session.on('events', (events) => {
          if (events.some((event) => event.type === 'tool.call' && event.payload.tool === 'Bash'))
            resolve()
        }),
      )
      await session.send({ prompt: 'go', requestId: 'r1' })
      await called
      await first.dispose()

      const again = await second.session.create({ id: 's1', model: 'custom-claude' })
      expect((await again.wait({ requestId: 'r1' })).result?.ok?.message).toBe('Done.')
      const last = (await sent(record, {})).at(-1)
      // The Park-Miller generator from seed 1 reaches 1,323,815,419 at step 300,000.
      expect(last).toContain('state 300000 1323815419 48271 cut')
      expect(await Fs.readFile(`${work}/frames`, 'utf8')).toContain('"more":true')
      // The command never ran a second time.
      const runs = await Fs.readFile(`${work}/runs`, 'utf8').catch(() => '')
      expect(runs.length).toBeLessThanOrEqual('run\n'.length)
    } finally {
      await first.dispose()
      await second.dispose()
      await server.close()
      for (const dir of [work, record]) await Fs.rm(dir, { force: true, recursive: true })
    }
  })

  test('fails a script on an older hand, and never runs it on the brain', async () => {
    const sent = await run(
      async ({ baseUrl, handDir, work }) => {
        // The renamed operation is one the hand does not know, as `CellStep` is to an older one.
        const command = `sed -u 's/"CellStep"/"Unheard"/' | ${zeptos} hand --stdio -C ${handDir}`
        await typescript(
          { orchestration: 'code-mode', plugins: [hand({ cells: 'hand', command, root: work })] },
          baseUrl,
        )
      },
      { fixture: 'zeptos/codex-cell-pwd.json' },
    )
    expect(sent).toHaveLength(2)
    expect(sent[1]).toContain('Update zeptos on the hand.')
  })

  test('fails a script on a Node hand, which has no sandbox for it', async () => {
    const requests = await run(
      async ({ baseUrl, handDir, work }) => {
        const server = await HandServer.create({
          cells: true,
          listen: '127.0.0.1:0',
          name: 'h1',
          root: handDir,
          token: 't',
        })
        try {
          const url = `ws://127.0.0.1:${server.address!.port}`
          const plugins = [hand({ cells: 'hand', root: work, token: 't', url })]
          await typescript({ orchestration: 'code-mode', plugins }, baseUrl)
        } finally {
          await server.close()
        }
      },
      { fixture: 'zeptos/codex-cell-pwd.json' },
    )
    expect(requests).toHaveLength(2)
    expect(requests[1]).toContain('this hand has no sandbox')
  })

  test('a hand drops cells before the next step, and with every step slot taken', async () => {
    const work = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hand-')))
    const child = ChildProcess.spawn(zeptos, ['hand', '--stdio', '-C', work], {
      stdio: ['pipe', 'pipe', 'ignore'],
    })
    const replies = new Map<number, string>()
    Readline.createInterface({ input: child.stdout }).on('line', (line) => {
      const frame = JSON.parse(line) as { id?: number; type: string }
      if (frame.type === 'reply') replies.set(frame.id!, line)
    })
    const tell = (id: number, operation: unknown) =>
      child.stdin.write(`${JSON.stringify({ id, operation, type: 'request' })}\n`)
    const step = (id: number, session: string, payload: unknown) =>
      tell(id, {
        CellStep: {
          at: 0,
          data: Buffer.from(JSON.stringify(payload)).toString('base64'),
          max_checks: 1_000_000,
          memory_bytes: 64 << 20,
          op: id,
          run: 1,
          session_id: session,
        },
      })
    const drop = (id: number, session: string) =>
      tell(id, { CellDrop: { run: 1, session_id: session } })
    /** The report in the reply to request `id`, or the reply's error. */
    const answer = async (id: number) => {
      await expect.poll(() => replies.has(id), { interval: 1, timeout: 20_000 }).toBe(true)
      const { result } = JSON.parse(replies.get(id)!) as {
        result: { Err?: string; Ok?: { data: string } }
      }
      return result.Err ?? Buffer.from(result.Ok!.data, 'base64').toString()
    }
    const waits = { slot: '0', source: 'text(await tools.weather({}))' }
    try {
      child.stdin.write('{"type":"ack","ids":[]}\n')
      // One turn's end drops its cells, and the next turn's step follows in the same write.
      for (let id = 1; id < 200; id += 4) {
        step(id, 'idle', waits)
        drop(id + 1, 'idle')
        step(id + 2, 'idle', waits)
        await answer(id + 2)
        step(id + 3, 'idle', { call: 1, failed: false, slot: '0', value: 'sun' })
        expect(await answer(id + 3)).toContain('{"text":"sun"}')
      }
      // This script still waits for its tool, so only the drop can end it.
      step(299, 'idle', waits)
      await answer(299)
      drop(300, 'idle')
      step(301, 'idle', { call: 1, failed: false, slot: '0', value: 'sun' })
      expect(await answer(301)).toContain('the cell is not running')
      // A ninth upload that never ends takes the place of the first, since a session has 8 cells.
      const upload = (id: number, at: number, data: string, more: boolean) =>
        tell(id, {
          CellStep: {
            at,
            data: Buffer.from(data).toString('base64'),
            max_checks: 1_000_000,
            memory_bytes: 64 << 20,
            more,
            op: 400 + (id % 10),
            run: 1,
            session_id: 'uploads',
          },
        })
      for (let id = 400; id < 409; id++) {
        upload(id, 0, '{"slot":"0",', true)
        await answer(id)
      }
      upload(410, 12, '"source":"text(1)"}', false)
      expect(await answer(410)).toContain('a piece of this cell operation is missing')
      upload(411, 12, '"source":"text(1)"}', false)
      expect(await answer(411)).toContain('{"text":"1"}')
      // Two scripts compute, and the steps behind them hold the other 62 slots.
      for (let i = 0; i < 64; i++)
        step(1000 + i, `busy-${i % 2}`, { slot: String(i), source: 'while (true) {}' })
      step(2000, 'idle', waits)
      expect(await answer(2000)).toContain('the hand runs too many scripts')
      drop(2001, 'idle')
      await expect.poll(() => replies.has(2001)).toBe(true)
      expect(JSON.parse(replies.get(2001)!).result).toEqual({ Ok: null })
      expect(replies.has(1000)).toBe(false)
    } finally {
      child.kill('SIGKILL')
      await Fs.rm(work, { force: true, recursive: true })
    }
  })

  test('a hand that prices cells charges for each step that runs, and refuses one without a limit', async () => {
    const work = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hand-')))
    const rules = Path.join(work, 'rules.json')
    const payee = '0x00000000000000000000000000000000000000aa'
    await Fs.writeFile(rules, JSON.stringify({ payee, rules: [{ ops: ['cell'], usd: 0.5 }] }))
    const source = Buffer.from('{"slot":"0","source":"text(1)"}').toString('base64')
    const step = (
      id: number,
      data: string,
      options: { at?: number; max?: number; more?: true },
    ) => ({
      id,
      ...(options.max === undefined ? {} : { max_usd: options.max }),
      operation: {
        CellStep: {
          at: options.at ?? 0,
          data,
          max_checks: 1_000_000,
          memory_bytes: 64 << 20,
          ...(options.more ? { more: true } : {}),
          op: id < 3 ? id : 3,
          run: 1,
          session_id: 's',
        },
      },
      type: 'request',
    })
    const requests = [
      step(1, source, {}),
      step(2, source, { max: 1 }),
      // 12 bytes of the payload are 16 characters of its base64.
      step(3, source.slice(0, 16), { more: true }),
      step(4, source.slice(16), { at: 12, max: 1 }),
    ]
    const child = ChildProcess.spawn(zeptos, ['hand', '--stdio', '-C', work, '--pricing', rules], {
      stdio: ['pipe', 'pipe', 'ignore'],
    })
    try {
      const lines = Readline.createInterface({ input: child.stdout })[Symbol.asyncIterator]()
      await lines.next()
      const replies: { charge?: { usd: number }; result: { Err?: string } }[] = []
      for (const request of requests) {
        child.stdin.write(`${JSON.stringify(request)}\n`)
        replies.push(JSON.parse((await lines.next()).value as string))
      }
      expect(replies[0]?.result.Err).toContain('this hand charges $0.5 for this operation')
      expect(replies.map((reply) => reply.charge?.usd)).toEqual([undefined, 0.5, undefined, 0.5])
      expect(replies.slice(1).map((reply) => reply.result.Err)).toEqual([
        undefined,
        undefined,
        undefined,
      ])
    } finally {
      child.kill('SIGKILL')
      await Fs.rm(work, { force: true, recursive: true })
    }
  })

  // Frame 0 of the brain is its `ack`, and frame 0 of the hand its catalog. A cut at the brain's
  // step keeps it from the hand, and a cut at the hand's reply loses a report that the hand holds.
  test.each([
    { frame: 1, from: 'brain' },
    { frame: 1, from: 'hand' },
    { frame: 2, from: 'hand' },
    { frame: 3, from: 'hand' },
  ] as const)(
    'a script goes on after its link drops at frame $frame from the $from',
    async (cut) => {
      const requests = await run(
        async ({ baseUrl, handDir, work }) => {
          const target = await listen(handDir)
          const link = await cutAt(Number(new URL(target.url).port), [cut])
          try {
            const plugins = [hand({ cells: 'hand', root: work, token: 't', url: link.url })]
            await typescript({ orchestration: 'code-mode', plugins }, baseUrl)
          } finally {
            link.close()
            target.stop()
          }
        },
        { fixture: 'zeptos/codex-cell-pwd.json' },
      )
      expect(requests).toHaveLength(2)
      expect(requests[1]).toContain('Script completed')
      expect(requests[1]).toContain('<hand-workdir>')
    },
  )

  test('refuses hands that place cells apart, and seeded files on a hand', async () => {
    const create = (plugins: Client.create.Options['plugins'], id?: string) => {
      const client = Client.create({ plugins, providers: [openai({ apiKey: 'sk-test' })] })
      return client.session.create({
        harness: 'codex',
        model: 'custom-gpt',
        ...(id ? { hand: id } : {}),
      })
    }
    const command = 'exit 1'
    await expect(
      create([hand({ cells: 'hand', command, id: 'a' }), hand({ command, id: 'b' })], 'a'),
    ).rejects.toThrow('needs the same `cells` on every hand of the client')
    await expect(
      create([
        hand({ cells: 'hand', command, workspace: '/w' }),
        sandbox({ files: { '/workspace/a': 'a' } }),
      ]),
    ).rejects.toThrow("takes no `files` or `image` with `cells: 'hand'`")
  })

  test('leaves a remote reply unacknowledged if the receipt conflicts', async () => {
    await run(
      async (options) => {
        const file = Path.join(options.work, 'frames')
        const command = `tee ${file} | ${zeptos} hand --stdio -C ${options.handDir}`
        const store = Store.memory()
        const client = Client.create({
          plugins: [hand({ command, root: options.work })],
          providers: [openai({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
          store: Store.from({
            async append(scope, expected, rows) {
              // A competing writer takes the next position just as the nested result arrives.
              if (
                scope.startsWith('journal/') &&
                rows.some((row) => {
                  const bytes = Buffer.from(row, 'base64')
                  return bytes[12] === 1 && bytes[13] === 4
                })
              )
                await store.append(scope, expected, ['conflict'])
              await store.append(scope, expected, rows)
            },
            read: store.read,
          }),
        })
        try {
          const session = await client.session.create({ harness: 'codex', model: 'custom-gpt' })
          const request = await session.send({ prompt: 'say hi' })
          await expect(session.wait(request)).rejects.toBeInstanceOf(Session.ClosedError)
        } finally {
          await client.dispose()
        }
        const sent = await Fs.readFile(file, 'utf8')
        expect(sent).toContain('{"Call":{"name":"exec_command"')
        expect(sent).not.toMatch(/"type":"ack","ids":\[\d/)
      },
      { fixture: 'zeptos/codex-cell.json' },
    )
  })

  test.each([undefined, 'cloud'])(
    'sends only the Claude cell’s workspace calls to the hand (id %s)',
    async (id) => {
      const command = (dir: string) =>
        `tee -a ${dir}.frames | ${zeptos} hand --stdio --name h1 -C ${dir}`
      const frames: string[] = []
      const keep = async (dir: string) => {
        frames.push(await Fs.readFile(`${dir}.frames`, 'utf8'))
        await Fs.rm(`${dir}.frames`)
      }
      const fixture = 'zeptos/claude-cell.json'
      const zeptosSent = await run(
        async (options) => {
          native(['--hand', command(options.handDir)], {
            ...options,
            harness: 'claude',
            orchestration: 'code-mode',
          })
          await keep(options.handDir)
        },
        { fixture: fixture },
      )
      const tsSent = await run(
        async (options) => {
          await typescript(
            {
              harness: 'claude',
              orchestration: 'code-mode',
              plugins: [hand({ command: command(options.handDir), id, root: options.work })],
            },
            options.baseUrl,
          )
          await keep(options.handDir)
        },
        { fixture: fixture },
      )

      expect(tsSent).toStrictEqual(zeptosSent)
      // The cell's `pwd` printed the hand's workspace, where it wrote notes.txt.
      expect(tsSent[1]).toContain('<hand-workdir>/notes.txt')
      for (const sent of frames) {
        expect(sent).not.toContain('{"Execute":{')
        for (const name of ['Bash', 'Write', 'Edit', 'Read'])
          expect(sent).toContain(`{"Call":{"name":"${name}"`)
        // The Claude tools keep their own caps, so the hand cuts nothing.
        expect(sent).toContain('"output_token_budget":18446744073709551615')
        expect(sent).not.toContain('"output_token_budget":2500')
      }
    },
  )

  test.each([false, true])(
    "runs a tree's cells here and calls on its hand (named: %s)",
    async (named) => {
      // The `cell-agents-drives-bound.json` fixture: two agents' cells run Bash. Agent 1 holds the
      // file `a-busy` for 5 s, and agent 2 submits `PAR1ALLEL` when it finds it 0.5 s in, else
      // `SER1IAL`. The hand runs the Claude tools one at a time, so agent 2's check waits for agent
      // 1's sleep.
      const work = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-brain-')))
      const handDir = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hand-')))
      const server = await Replay.start({
        fixture: 'zeptos/cell-agents-drives-bound.json',
        mode: 'script',
      })
      const client = Client.create({
        plugins: [
          ...(named ? [hand({ command: `${zeptos} hand --stdio -C ${work}`, id: 'cloud' })] : []),
          hand({
            allowedTools: named ? ['Bash'] : undefined,
            command: `tee -a ${handDir}.frames | ${zeptos} hand --stdio --name h1 -C ${handDir}`,
            id: named ? 'local' : undefined,
            root: work,
          }),
        ],
        providers: [anthropic({ apiKey: 'sk-test', baseUrl: server.url })],
      })
      try {
        const session = await client.session.create({
          hand: named ? 'cloud' : undefined,
          maxDepth: 2,
          model: 'custom-claude',
        })
        const messages: string[] = []
        session.on('request', (request) => {
          if (request.result?.ok) messages.push(request.result.ok.message)
        })
        const texts: string[] = []
        let steers = 0
        session.on('events', (events) => {
          for (const event of events) {
            if (event.type === 'assistant.message') texts.push(event.payload.text)
            if (event.type === 'run.steered') steers++
          }
        })
        await session.send({ hand: named ? 'local' : undefined, prompt: 'ping', requestId: 'r1' })
        await session.settle()
        const frames = await Fs.readFile(`${handDir}.frames`, 'utf8')

        // Each completion starts a turn of the root, or joins the one that runs. The two arrive in
        // either order. The root answers `Serial.` only to agent 2's `SER1IAL`.
        expect(messages.length + steers).toBe(3)
        expect(texts).toContain('Serial.')
        expect(texts).not.toContain('Parallel.')
        // The cells call the agent tools, which only the brain serves, so none ran on the hand.
        expect(frames).not.toContain('{"Execute":{')
        expect(frames.split('{"Call":{"name":"Bash"').length - 1).toBe(2)
        expect(frames).not.toContain('"output_token_budget":2500')
        expect(
          session
            .tree()
            .nodes.slice(1)
            .map((node) => [node.prompt, node.status]),
        ).toStrictEqual([
          ['Task A.', 'completed'],
          ['Task B.', 'completed'],
        ])
      } finally {
        await client.dispose()
        await server.close()
        await Promise.all(
          [work, handDir, `${handDir}.frames`].map((dir) =>
            Fs.rm(dir, { force: true, recursive: true }),
          ),
        )
      }
    },
  )

  test.each(['brain', 'hand'] as const)(
    "gives each agent a hand of its own, whose command reads the agent's session, with cells on the %s",
    async (cells) => {
      // The same fixture. Two hands in one folder run the agents' calls side by side, so agent 2 finds
      // `a-busy` and submits `PAR1ALLEL`.
      const work = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hand-')))
      const server = await Replay.start({
        fixture: 'zeptos/cell-agents-drives-bound.json',
        mode: 'script',
      })
      const client = Client.create({
        plugins: [
          hand({
            cells,
            command:
              `echo "agent=\${ZEPTOS_AGENT_SESSION-root} $$" >> ${work}.started; ` +
              `exec ${zeptos} hand --stdio -C ${work}`,
            idleMs: 20,
            root: work,
            scope: 'isolate',
            workspace: work,
          }),
        ],
        providers: [anthropic({ apiKey: 'sk-test', baseUrl: server.url })],
      })
      try {
        const session = await client.session.create({ maxDepth: 2, model: 'custom-claude' })
        const texts: string[] = []
        session.on('events', (events) => {
          for (const event of events)
            if (event.type === 'assistant.message') texts.push(event.payload.text)
        })
        await session.send({ prompt: 'ping', requestId: 'r1' })
        await session.settle()

        expect(texts).toContain('Parallel.')
        expect(texts).not.toContain('Serial.')
        // Only the agents call Bash, so the root's hand starts only for its scripts.
        const started = (await Fs.readFile(`${work}.started`, 'utf8')).trim().split('\n')
        expect(started.map((line) => line.split(' ')[0]).sort()).toStrictEqual(
          session
            .tree()
            .nodes.slice(cells === 'hand' ? 0 : 1)
            .map((node) => `agent=${node.id === 0 ? 'root' : node.sessionId}`)
            .sort(),
        )
        // Each agent's hand ends after its idle turn, while the session stays open.
        for (const line of started)
          await expect.poll(() => alive(Number(line.split(' ')[1])), { timeout: 5000 }).toBe(false)
      } finally {
        await client.dispose()
        await server.close()
        await Promise.all(
          [work, `${work}.started`].map((dir) => Fs.rm(dir, { force: true, recursive: true })),
        )
      }
    },
  )

  test("an agent saved without a second hand runs a command there, with its own hand's files", async () => {
    // `hand-offload-agents.json`, as the test of this name in `bindings/zig/sdk/test.zig`.
    const dir = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hands-')))
    ChildProcess.execFileSync('sh', [
      '-c',
      `cd ${dir} && git init -q work && cd work && ` +
        'git -c user.name=a -c user.email=a@b commit -q --allow-empty -m one && ' +
        'git clone -q . ../mac',
    ])
    const server = await Replay.start({
      fixture: 'zeptos/hand-offload-agents.json',
      mode: 'script',
    })
    const store = Store.memory()
    const open = (plugins: Plugin.Plugin[]) =>
      Client.create({
        plugins,
        providers: [anthropic({ apiKey: 'sk-test', baseUrl: server.url })],
        store,
      })
    const own = hand({
      command:
        `echo "agent=\${ZEPTOS_AGENT_SESSION-root}" >> ${dir}/started; ` +
        `exec ${zeptos} hand --stdio -C ${dir}/work`,
      root: dir,
      scope: 'isolate',
      workspace: `${dir}/work`,
    })
    const mac = hand({
      command: `echo $$ >> ${dir}/mac-started; exec ${zeptos} hand --stdio -C ${dir}/mac`,
      description: 'A Mac with Xcode.',
      id: 'mac',
      idleMs: 20,
      root: dir,
      workspace: `${dir}/mac`,
    })
    const options = { id: 's1', maxDepth: 2, model: 'custom-claude' }
    const first = open([own])
    // The order of the two hands does not matter.
    const second = open([mac, own])
    try {
      const saved = await first.session.create(options)
      await saved.send({ prompt: 'start', requestId: 'r1' })
      await saved.settle()
      await first.dispose()

      const session = await second.session.create(options)
      // No turn runs on a hand that only takes commands.
      await expect(session.send({ hand: 'mac', prompt: 'x' })).rejects.toMatchObject({
        name: 'Session.InvalidOptionError',
      })
      // The command outlives the session's own turn.
      await session.wait(await session.send({ prompt: 'build it', requestId: 'r2' }))
      await Fs.writeFile(`${dir}/release`, '')
      await session.settle()

      for (const file of ['mac/draft', 'mac/built', 'work/built'])
        expect(await Fs.readFile(`${dir}/${file}`, 'utf8')).toBe('words\n')
      // Only the agent's own hand gave the files, once in each process of the session.
      const line = `agent=${session.tree().nodes[1]!.sessionId}\n`
      expect(await Fs.readFile(`${dir}/started`, 'utf8')).toBe(line + line)
      // The second hand ends after its idle time, with no turn of the session to end it.
      // Its steps pause longer than that, so a hand that rested between them would start again.
      const pids = (await Fs.readFile(`${dir}/mac-started`, 'utf8')).trim().split('\n')
      expect(pids).toHaveLength(1)
      await expect.poll(() => alive(Number(pids[0])), { timeout: 5000 }).toBe(false)
    } finally {
      await Promise.all([first.dispose(), second.dispose()])
      await server.close()
      await Fs.rm(dir, { force: true, recursive: true })
    }
  })

  test("sends the recorded frames to a hand that plays the golden's hand side", async () => {
    // The golden's brain frames, with machine facts named (`tests/golden/README.md`). The close
    // frame is the WebSocket's, which the stdio transport does not send.
    const golden = await Fs.readFile(
      new URL('tests/golden/hand-direct-exec/frames.jsonl', root),
      'utf8',
    )
    const want = golden
      .trimEnd()
      .split('\n')
      .map((line) => JSON.parse(line) as { frame?: unknown; from: string })
      .filter((line) => line.from === 'brain' && line.frame)
      .map((line) => JSON.stringify(line.frame))

    const peer = new URL('test/HandPeer.ts', new URL('bindings/ts/', root)).pathname
    const lines: string[] = []
    let session = ''
    await run(async (options) => {
      const out = Path.join(options.work, 'brain.jsonl')
      const client = Client.create({
        plugins: [hand({ command: `node ${peer} ${out}`, root: options.work })],
        providers: [openai({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
      })
      const opened = await client.session.create({
        harness: 'codex',
        model: 'custom-gpt',
        orchestration: 'direct',
      })
      session = opened.id
      const finished = await opened.wait(await opened.send({ prompt: 'say hi' }))
      expect(finished.status, finished.result?.error).toBe('completed')
      await client.dispose()
      // Disposal queues the hand's close. The peer publishes the whole transcript at EOF.
      await expect.poll(() => Fs.readdir(options.work), { timeout: 6000 }).toContain('brain.jsonl')
      lines.push(...(await Fs.readFile(out, 'utf8')).trimEnd().split('\n'))
    })
    const hostContext = /"host_context":"([^"]+)"/.exec(lines[1]!)?.[1] ?? ''
    // The golden holds each frame parsed and written again, so each frame here is
    // too: the brain sends the model's input bytes as they came, `{"cmd": "echo hi"}`. Request
    // ids count up from a random first id, named `<id-N>` in order.
    const ids = lines.flatMap((line) => /^\{"type":"request","id":(\d+),/.exec(line)?.[1] ?? [])
    expect(ids.map((id) => BigInt(id) - BigInt(ids[0]!))).toStrictEqual([0n, 1n])
    const got = lines.map((line) =>
      JSON.stringify(JSON.parse(line))
        .replaceAll(session, '<session_id-1>')
        .replaceAll(hostContext, '<host_context-1>')
        .replace(/"id":(\d+),/, (_, id: string) => `"id":"<id-${ids.indexOf(id) + 1}>",`)
        .replace(/"ids":\[(\d+)\]/, (_, id: string) => `"ids":["<id-${ids.indexOf(id) + 1}>"]`),
    )
    expect(got).toStrictEqual(want)
  })

  test('a second turn runs its call on the hand after the first turn ended there', async () => {
    const requests = await run(
      async (options) => {
        const listener = await listen(options.handDir)
        try {
          const client = Client.create({
            plugins: [hand({ root: options.work, token: 't', url: listener.url })],
            providers: [openai({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
          })
          const session = await client.session.create({
            harness: 'codex',
            model: 'custom-gpt',
            orchestration: 'direct',
          })
          // The plugin's listener comes first, so once this one sees a turn end, the plugin has
          // queued its `CancelTurn`.
          let ended = 0
          const ends: (() => void)[] = []
          session.on('events', (events) => {
            for (const event of events) if (event.type === 'run.completed') ended++
            for (const resolve of ends.splice(0)) resolve()
          })
          for (const [i, prompt] of ['say hi', 'say hi again'].entries()) {
            const finished = await session.wait(await session.send({ prompt }))
            expect(finished.status, finished.result?.error).toBe('completed')
            while (ended <= i) await new Promise<void>((resolve) => ends.push(resolve))
          }
          await client.dispose()
        } finally {
          listener.stop()
        }
      },
      { fixture: 'zeptos/codex-exec-twice.json' },
    )
    // The second turn's call came back from the hand, after the first turn's `CancelTurn`.
    expect(requests).toHaveLength(4)
    // Its output is the hand's, as the first turn's was: the last request holds both.
    const outputs = (body: string) => body.split('hi\\n').length - 1
    expect(requests[3]).toContain('call_zcEcho2')
    expect(outputs(requests[3]!)).toBe(2 * outputs(requests[1]!))
  })

  for (const restart of [false, true])
    test(
      'a connection that drops mid-call ' +
        (restart
          ? 'to a hand that restarted leaves the call unknown'
          : 'is dialed again and the call resumed') +
        ', as zeptos exec does',
      async () => {
        /**
         * One brain through a proxy that drops once the call started, with the call's run count.
         */
        async function dropped(
          brain: (url: string, options: { baseUrl: string; work: string }) => Promise<void>,
        ) {
          let runs = ''
          const requests = await run(
            async (options) => {
              const first = await listen(options.handDir)
              let second: Awaited<ReturnType<typeof listen>> | undefined
              let port = Number(first.url.split(':').pop())
              // A restarted hand is another process on the same directory, with its own runtime.
              if (restart) second = await listen(options.handDir)
              const relay = await proxy(options.handDir, {
                dropped: () => {
                  if (second) port = Number(second.url.split(':').pop())
                },
                target: () => port,
              })
              try {
                await brain(relay.url, options)
                runs = await Fs.readFile(Path.join(options.handDir, 'runs'), 'utf8')
              } finally {
                relay.close()
                first.stop()
                second?.stop()
              }
            },
            { fixture: 'zeptos/codex-exec-drop.json' },
          )
          return { requests, runs }
        }

        const zeptosRun = await dropped((url, options) =>
          nativeAsync(['--runner-connect', url], options),
        )
        const tsRun = await dropped((url, options) =>
          typescript({ plugins: [hand({ root: options.work, token: 't', url })] }, options.baseUrl),
        )

        expect(tsRun).toStrictEqual(zeptosRun)
        // The call ran once, and its outcome is its output, or unknown on a restarted hand.
        expect(zeptosRun.runs).toBe('run\n')
        expect(zeptosRun.requests[1]).toContain(
          restart ? 'its outcome is unknown and it was not retried' : 'done\\n',
        )
      },
    )

  test(
    'a hand behind a private wss:// address takes its token from its own header, and a dropped ' +
      'link resumes the call, as zeptos exec does',
    async () => {
      /** One brain through the address, whose link drops once the call started. */
      async function through(
        brain: (
          address: { ca: string; url: string },
          options: { baseUrl: string; work: string },
        ) => Promise<void>,
      ) {
        let runs = ''
        let upgrades = 0
        const dir = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-cert-'))
        const certificate = await Certificate.create(dir)
        const requests = await run(
          async (options) => {
            const listener = await listen(options.handDir)
            const relay = await proxy(options.handDir, {
              dropped: () => {},
              target: () => Number(new URL(listener.url).port),
            })
            const front = await gateway(relay.url, certificate.pem)
            try {
              await brain({ ca: certificate.file, url: front.url }, options)
              runs = await Fs.readFile(Path.join(options.handDir, 'runs'), 'utf8')
              upgrades = front.upgrades()
            } finally {
              front.close()
              relay.close()
              listener.stop()
            }
          },
          { fixture: 'zeptos/codex-exec-drop.json' },
        )
        await Fs.rm(dir, { force: true, recursive: true })
        return { requests, runs, upgrades }
      }

      const zeptosRun = await through((address, options) =>
        nativeAsync(
          [
            '--runner-connect',
            address.url,
            '--runner-ca',
            address.ca,
            '--runner-header',
            'Authorization: Bearer org',
          ],
          options,
        ),
      )
      const tsRun = await through((address, options) =>
        typescript(
          {
            plugins: [
              hand({
                caFile: address.ca,
                headers: { authorization: 'Bearer org' },
                root: options.work,
                token: 't',
                url: address.url,
              }),
            ],
          },
          options.baseUrl,
        ),
      )

      expect(tsRun).toStrictEqual(zeptosRun)
      // The call ran once, and the second link brought its output.
      expect(zeptosRun.upgrades).toBe(2)
      expect(zeptosRun.runs).toBe('run\n')
      expect(zeptosRun.requests[1]).toContain('done\\n')
    },
  )

  test('refuses an unknown certificate, a wrong token, and a header it sets, as zeptos does', async () => {
    const dir = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hand-')))
    const certificate = await Certificate.create(dir)
    const listener = await listen(dir)
    const front = await gateway(listener.url, certificate.pem)
    /** Why each host cannot attach. */
    async function refused(options: {
      authorization?: string
      ca?: string
      token?: string
      url?: string
    }) {
      const { authorization = 'Bearer org', ca, token = 't', url = front.url } = options
      const child = ChildProcess.spawn(zeptos, [
        'exec',
        '--ephemeral',
        '-m',
        'custom-gpt',
        '--runner-connect',
        url,
        '--runner-header',
        `Authorization: ${authorization}`,
        '--runner-token',
        token,
        ...(ca ? ['--runner-ca', ca] : []),
        'say hi',
      ])
      let stderr = ''
      child.stderr.on('data', (chunk: Buffer) => (stderr += chunk))
      await once(child, 'close')
      const client = Client.create({
        plugins: [hand({ caFile: ca, headers: { authorization }, token, url })],
        providers: [openai({ apiKey: 'sk-test', baseUrl: 'http://127.0.0.1:9' })],
      })
      const reason = await client.session.create({ harness: 'codex' }).then(
        () => 'attached',
        (error: { reason: string }) => error.reason,
      )
      await client.dispose()
      return [stderr.replace(url, '<url>').trim(), reason]
    }
    try {
      const refusal = ['zeptos: cannot attach the hand at <url>: Refused', 'refused']
      const ca = certificate.file
      expect(await refused({})).toStrictEqual(refusal)
      expect(await refused({ authorization: 'Bearer other', ca })).toStrictEqual(refusal)
      expect(front.upgrades()).toBe(0)
      // The hand reads its own header, so the address's sign-in is no token of the hand.
      expect(await refused({ ca, token: 'org-not-hand' })).toStrictEqual(refusal)
      expect(front.upgrades()).toBe(2)
      // The certificate names `localhost`, not its address.
      const address = front.url.replace('localhost', '127.0.0.1')
      expect(await refused({ ca, url: address })).toStrictEqual(refusal)
      for (const url of ['https://localhost', 'wss://', 'wss://a:0', 'wss://a b', 'ws://a/#b'])
        expect(await refused({ url })).toStrictEqual([
          'zeptos: cannot attach the hand at <url>: InvalidUrl',
          'invalid-url',
        ])
      for (const headers of [{ Host: 'x' }, { 'x-zeptos-hand-token': 't' }, { a: 'b\nc: d' }])
        expect(() => hand({ headers, token: 't', url: front.url })).toThrow(TypeError)
    } finally {
      front.close()
      listener.stop()
      await Fs.rm(dir, { force: true, recursive: true })
    }
  })

  test('runs calls over a WebSocket the host opens, and opens another after a drop', async () => {
    const requests = await run(
      async (options) => {
        const listener = await listen(options.handDir)
        const seen: string[] = []
        const sockets: WebSocket[] = []
        try {
          const client = Client.create({
            plugins: [
              hand({
                connect({ sessionId }) {
                  seen.push(sessionId)
                  const socket = new WebSocket(listener.url, {
                    headers: { authorization: 'Bearer t' },
                  })
                  sockets.push(socket)
                  return socket as unknown as globalThis.WebSocket
                },
              }),
            ],
            providers: [openai({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
          })
          const session = await client.session.create({
            harness: 'codex',
            model: 'custom-gpt',
            orchestration: 'direct',
          })
          const request = await session.send({ prompt: 'say hi' })
          await expect.poll(() => Fs.readdir(options.handDir)).toContain('started')
          sockets[0]!.terminate()
          const finished = await session.wait(request)
          expect(finished.status, finished.result?.error).toBe('completed')
          expect(seen).toStrictEqual([session.id, session.id])
          expect(await Fs.readFile(Path.join(options.handDir, 'runs'), 'utf8')).toBe('run\n')
          await client.dispose()
          await expect.poll(() => sockets[1]!.readyState).toBe(WebSocket.CLOSED)
        } finally {
          listener.stop()
        }
      },
      { fixture: 'zeptos/codex-exec-drop.json' },
    )
    // The hand's workspace names the turn's directory, and the resumed call its output.
    expect(requests[0]).toContain('<cwd><hand-workdir></cwd>')
    expect(requests[1]).toContain('done\\n')
  })

  test('wakes a machine with the first call, and leaves it after an idle turn', async () => {
    const connects: string[] = []
    let requestsAtWake: number | undefined
    const requests = await run(
      async ({ baseUrl, handDir }) => {
        const machine: { current?: Awaited<ReturnType<typeof listen>> } = {}
        let model = 0
        const client = Client.create({
          plugins: [
            hand({
              async connect({ sessionId }) {
                connects.push(sessionId)
                requestsAtWake ??= model
                // The machine is off when the call comes, and a try finds it only once it is up.
                if (!machine.current) {
                  machine.current = await listen(handDir)
                  throw new Error('booting')
                }
                return new WebSocket(machine.current.url, {
                  headers: { authorization: 'Bearer t' },
                }) as unknown as globalThis.WebSocket
              },
              idleMs: 20,
              workspace: handDir,
            }),
          ],
          providers: [
            openai({
              apiKey: 'sk-test',
              baseUrl,
              transport: http({
                fetch: (input, init) => {
                  model++
                  return fetch(input, init)
                },
              }),
            }),
          ],
        })
        try {
          const session = await client.session.create({
            harness: 'codex',
            id: 's1',
            model: 'custom-gpt',
            orchestration: 'direct',
          })
          expect(connects).toStrictEqual([])
          await session.wait(await session.send({ prompt: 'one' }))
          // The first try, and the one that found the machine.
          expect(connects).toStrictEqual(['s1', 's1'])
          await new Promise((resolve) => setTimeout(resolve, 200))
          await session.wait(await session.send({ prompt: 'two' }))
          expect(connects).toStrictEqual(['s1', 's1', 's1'])
        } finally {
          await client.dispose()
          machine.current?.stop()
        }
      },
      { fixture: 'zeptos/hand-turns.json' },
    )
    // The model's first request went out before the machine was asked for.
    expect(requestsAtWake).toBe(1)
    expect(requests[0]).toContain('<cwd><hand-workdir></cwd>')
    expect(requests[1]).toContain('visit\\n')
    expect(requests[3]).toContain('visit\\nvisit\\n')
  })

  test('refuses an idle time without a workspace, and the plain harness', async () => {
    expect(() => hand({ command: 'true', idleMs: 1 })).toThrowErrorMatchingInlineSnapshot(
      `[TypeError: A hand needs \`workspace\` and at least 0 ms for \`idleMs\`.]`,
    )
    // Without `workspace`, the hands could work in different directories, which the model never sees.
    expect(() => hand({ command: 'true', scope: 'isolate' })).toThrowErrorMatchingInlineSnapshot(
      `[TypeError: The scope \`isolate\` needs \`workspace\`, and excludes \`id\` and \`url\`.]`,
    )
    const client = Client.create({
      plugins: [hand({ command: 'true', workspace: '/w' })],
      providers: [openai({ apiKey: 'sk-test' })],
    })
    await expect(
      client.session.create({ harness: 'plain', model: 'custom-gpt' }),
    ).rejects.toMatchObject({ name: 'Session.InvalidOptionError' })
    await client.dispose()
  })

  test('refuses a hand that nothing could reach beside one without an id', () => {
    const create = (...plugins: Plugin.Plugin[]) =>
      Client.create({ plugins, providers: [openai({ apiKey: 'sk-test' })] })
    const own = hand({ command: 'true' })
    expect(() => create(own, own)).toThrowErrorMatchingInlineSnapshot(
      `[Session.InvalidOptionError: The option \`hand\` needs an id on each hand but one.]`,
    )
    expect(() =>
      create(own, hand({ command: 'true', id: 'mac' })),
    ).toThrowErrorMatchingInlineSnapshot(
      `[Session.InvalidOptionError: The option \`hand\` needs a description on each hand beside one without an id.]`,
    )
  })

  test('fails to attach when the host opens no connection', async () => {
    const client = Client.create({
      plugins: [hand({ connect: () => Promise.reject(new Error('asleep')) })],
      providers: [openai({ apiKey: 'sk-test' })],
    })
    await expect(
      client.session.create({ harness: 'codex', model: 'custom-gpt' }),
    ).rejects.toMatchObject({ name: 'Hand.AttachError', reason: 'connect-failed' })
    await client.dispose()
  })

  test('fails to attach at once over a connection that already ended', async () => {
    const listener = new WebSocketServer({ host: '127.0.0.1', port: 0 })
    await once(listener, 'listening')
    listener.on('connection', (socket) => socket.close())
    const { port } = listener.address() as Net.AddressInfo
    const gone = new globalThis.WebSocket(`ws://127.0.0.1:${port}`)
    await new Promise((resolve) => gone.addEventListener('close', resolve))
    const client = Client.create({
      plugins: [hand({ connect: () => gone })],
      providers: [openai({ apiKey: 'sk-test' })],
    })
    try {
      // The deadline is 40 s, past the test's own.
      await expect(
        client.session.create({ harness: 'codex', model: 'custom-gpt' }),
      ).rejects.toMatchObject({ name: 'Hand.AttachError', reason: 'connect-failed' })
    } finally {
      await client.dispose()
      listener.close()
    }
  })

  // The brain sends the opening `ack`, then the request, then the reply's `ack`, and the hand
  // sends the catalog, then the reply. The outcome of each cut follows from what reached the hand.
  for (const [cut, outcome] of [
    [{ frame: 1, from: 'brain' }, 'not-dispatched'],
    [{ bytes: 100, frame: 1, from: 'brain' }, 'not-dispatched'],
    [{ frame: 1, from: 'hand' }, 'value'],
    [{ bytes: 100, frame: 1, from: 'hand' }, 'value'],
    [{ frame: 2, from: 'brain' }, 'value'],
  ] as const)
    test(
      `a link cut at ${cut.from} frame ${cut.frame}${'bytes' in cut ? ` after ${cut.bytes} bytes` : ''} ends ` +
        `the call ${outcome}, as zeptos exec does`,
      async () => {
        /** One brain through the cut, with the call's run count. */
        async function cutRun(
          brain: (url: string, options: { baseUrl: string; work: string }) => Promise<void>,
        ) {
          let runs = ''
          const requests = await run(
            async (options) => {
              const listener = await listen(options.handDir)
              const relay = await cutAt(Number(listener.url.split(':').pop()), [cut])
              try {
                await brain(relay.url, options)
                runs = await Fs.readFile(Path.join(options.handDir, 'runs'), 'utf8').catch(() => '')
              } finally {
                relay.close()
                listener.stop()
              }
            },
            { fixture: 'zeptos/codex-exec-drop.json' },
          )
          return { requests, runs }
        }

        const zeptosRun = await cutRun((url, options) =>
          nativeAsync(['--runner-connect', url], options),
        )
        const tsRun = await cutRun((url, options) =>
          typescript({ plugins: [hand({ root: options.work, token: 't', url })] }, options.baseUrl),
        )

        expect(tsRun).toStrictEqual(zeptosRun)
        if (outcome === 'value') {
          expect(zeptosRun.runs).toBe('run\n')
          expect(zeptosRun.requests[1]).toContain('done\\n')
        } else {
          expect(zeptosRun.runs).toBe('')
          expect(zeptosRun.requests[1]).toContain('so it did not run')
        }
      },
    )

  test('a link cut inside any part of a frame, twice in a row, runs a call at most once', async () => {
    // A frame starts with two bytes, two of its length and, from the brain, four of its mask.
    const inside = [1, 2, 3, 4, 7, 8, 9, -1]
    const request = { frame: 1, from: 'brain' } as const
    const reply = { frame: 1, from: 'hand' } as const
    const sent = { ...request, bytes: Infinity }
    const cases: readonly (readonly [cuts: readonly Cut[], ran: boolean])[] = [
      ...inside.map((bytes) => [[{ ...request, bytes }], false] as const),
      ...inside.map((bytes) => [[{ ...reply, bytes }], true] as const),
      [[sent], true],
      [[{ ...reply, bytes: Infinity }], true],
      // The second connection ends in its catalog, in the `resume`, or in the reply to it.
      [[sent, { bytes: 1000, frame: 0, from: 'hand' }], true],
      ...[0, 1, -1, Infinity].map((bytes) => [[sent, { ...request, bytes }], true] as const),
      ...[0, 1, -1].map((bytes) => [[sent, { ...reply, bytes }], true] as const),
      // Neither connection brought the hand the whole request, which goes out only once.
      [[{ ...request, bytes: -1 }, request], false],
    ]

    const ends = await Promise.all(
      cases.map(async ([cuts, ran]) => {
        let runs = ''
        const requests = await run(
          async (options) => {
            const listener = await listen(options.handDir)
            const relay = await cutAt(Number(listener.url.split(':').pop()), cuts)
            try {
              const plugins = [hand({ root: options.work, token: 't', url: relay.url })]
              await typescript({ plugins }, options.baseUrl)
              runs = await Fs.readFile(Path.join(options.handDir, 'runs'), 'utf8').catch(() => '')
            } finally {
              relay.close()
              listener.stop()
            }
          },
          { fixture: 'zeptos/codex-exec-drop.json' },
        )
        const read = ['done\\n', 'so it did not run', 'its outcome is unknown'].filter((text) =>
          requests[1]!.includes(text),
        )
        return { cuts, ran, read, runs }
      }),
    )

    expect(ends).toStrictEqual(
      cases.map(([cuts, ran]) => ({
        cuts,
        ran,
        read: [ran ? 'done\\n' : 'so it did not run'],
        runs: ran ? 'run\n' : '',
      })),
    )
  }, 60_000)

  test(
    "a brain that dials the hand after another lost an ack reads its own call's reply, as zeptos " +
      'exec does',
    async () => {
      /**
       * Two brains, one after the other, on one hand: the first loses its ack, the second runs a
       * new call.
       */
      async function twice(
        brain: (url: string, options: { baseUrl: string; work: string }) => Promise<void>,
      ) {
        const handDir = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hand-')))
        const listener = await listen(handDir)
        // The brain's frames are the opening `ack`, the request, and the reply's `ack`.
        const relay = await cutAt(Number(listener.url.split(':').pop()), [
          { frame: 2, from: 'brain' },
        ])
        try {
          const first = await run((options) => brain(relay.url, options), {
            fixture: 'zeptos/codex-exec-drop.json',
            shared: handDir,
          })
          const second = await run((options) => brain(listener.url, options), {
            fixture: 'zeptos/codex-exec-echo.json',
            shared: handDir,
          })
          return { first, runs: await Fs.readFile(Path.join(handDir, 'runs'), 'utf8'), second }
        } finally {
          relay.close()
          listener.stop()
          await Fs.rm(handDir, { force: true, recursive: true })
        }
      }

      const zeptosRun = await twice((url, options) =>
        nativeAsync(['--runner-connect', url], options),
      )
      const tsRun = await twice((url, options) =>
        typescript({ plugins: [hand({ root: options.work, token: 't', url })] }, options.baseUrl),
      )

      expect(tsRun).toStrictEqual(zeptosRun)
      // The first call ran once and its output reached the model. The second brain's call read
      // its own output, not the reply the hand still keeps for the first.
      expect(zeptosRun.runs).toBe('run\n')
      expect(zeptosRun.first[1]).toContain('done\\n')
      expect(zeptosRun.second[1]).toContain('hi\\n')
      expect(zeptosRun.second[1]).not.toContain('done\\n')
    },
  )

  test(
    "a cell's call to a plugin tool that runs longer than the hand's heartbeat gets its " +
      "answer, as zeptos's brain does",
    async () => {
      const requests = await run(
        async (options) => {
          // Four heartbeat periods pass while the tool runs, and the brain answers each ping.
          const server = await HandServer.create({
            cells: true,
            heartbeatMs: 150,
            listen: '127.0.0.1:0',
            name: 'h1',
            root: options.handDir,
            token: 't',
          })
          try {
            await typescript(
              {
                orchestration: 'code-mode',
                plugins: [
                  hand({
                    root: options.work,
                    token: 't',
                    url: `ws://127.0.0.1:${server.address!.port}`,
                  }),
                  tools({
                    // The tool itself runs for 600 ms, four heartbeat periods.
                    call: async () => {
                      const runs = AbortSignal.timeout(600)
                      await new Promise((resolve) => runs.addEventListener('abort', resolve))
                      return 'Sunny, 21 C'
                    },
                    definitions: [
                      {
                        description: 'Returns the weather in a city.',
                        effect: 'none',
                        inputSchema: { properties: { city: { type: 'string' } }, type: 'object' },
                        name: 'weather',
                      },
                    ],
                  }),
                ],
              },
              options.baseUrl,
            )
          } finally {
            await server.close()
          }
        },
        { fixture: 'zeptos/codex-cell-tool.json' },
      )
      // A dropped connection would have ended the cell with CALL_CANCELLED instead.
      expect(requests[1]).toContain('Sunny, 21 C')
    },
  )

  test('without the plugin, the session names no hand and the call has no tool', async () => {
    const tsSent = await run(async (options) => typescript({ defaults: [] }, options.baseUrl))

    expect(tsSent[0]).not.toContain('Hands ready')
    expect(tsSent[1]).toContain('No tool named exec_command is available.')
  })

  test(
    'refuses the plain harness, a hand that refuses the bearer, and a ' +
      'catalog without runtime_id',
    async () => {
      const handDir = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hand-')))
      const listener = await listen(handDir)
      try {
        const client = Client.create({
          plugins: [hand({ token: 't', url: listener.url })],
          providers: [openai({ apiKey: 'sk-test', baseUrl: 'http://127.0.0.1:9' })],
        })
        await expect(
          client.session.create({ harness: 'plain', model: 'custom' }),
        ).rejects.toThrowErrorMatchingInlineSnapshot(
          `[Session.InvalidOptionError: The option \`harness\` cannot be \`plain\` with the hand plugin.]`,
        )
        // The refused session closed its connection, so the hand serves the next brain.
        const session = await client.session.create({ harness: 'codex', model: 'custom-gpt' })
        await client.dispose()
        expect(session.status).toBe('closed')

        const wrong = Client.create({
          plugins: [hand({ token: 'wrong', url: listener.url })],
          providers: [openai({ apiKey: 'sk-test', baseUrl: 'http://127.0.0.1:9' })],
        })
        await expect(wrong.session.create({ harness: 'codex' })).rejects.toMatchObject({
          name: 'Hand.AttachError',
          reason: 'refused',
        })

        // A catalog without `runtime_id` could not show that the hand restarted (H3).
        const catalog = '{"type":"catalog","definitions":[],"name":"h","resumable":true}'
        const nameless = Client.create({
          plugins: [
            hand({ command: `printf '%s\\n' '${catalog}'; cat >/dev/null`, root: handDir }),
          ],
          providers: [openai({ apiKey: 'sk-test', baseUrl: 'http://127.0.0.1:9' })],
        })
        await expect(nameless.session.create({ harness: 'codex' })).rejects.toMatchObject({
          name: 'Hand.AttachError',
          reason: 'bad-frame',
        })
      } finally {
        listener.stop()
        await Fs.rm(handDir, { force: true, recursive: true })
      }
    },
  )
})

/** Whether the process `pid` runs. */
function alive(pid: number): boolean {
  try {
    return process.kill(pid, 0)
  } catch {
    return false
  }
}
