/**
 * The OpenAI-compatible provider: the generic harness's Chat Completions requests go to its
 * `baseUrl` with its key as a bearer token, and the wasm engine sends the requests native
 * `zeptos exec` sends on the same fixture.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client } from 'zeptos'
import { workspace } from 'zeptos/plugins'
import { openaiCompatible } from 'zeptos/providers'
import { http } from 'zeptos/transports'
import * as Replay from '../../test/Replay.js'

const root = new URL('../../../../', import.meta.url)

/** Every request in `record` with the working directory replaced, and its head. */
async function sent(record: string, work: string) {
  const names = (await Fs.readdir(record)).sort(
    (a, b) => Number(a.slice(4, -5)) - Number(b.slice(4, -5)),
  )
  return Promise.all(
    names.map(async (name) => {
      const entry = JSON.parse(await Fs.readFile(Path.join(record, name), 'utf8')) as {
        body: string
        headers: Record<string, string>
        path: string
      }
      return {
        body: entry.body.replaceAll(work, '<workdir>'),
        headers: { accept: entry.headers.accept, 'content-type': entry.headers['content-type'] },
        path: entry.path,
      }
    }),
  )
}

/** Runs `fn` against `zeptos-mock` on the generic ping fixture, and returns what it sent. */
async function run(fn: (options: { baseUrl: string; work: string }) => Promise<void>) {
  const work = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-generic-')))
  const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-generic-rec-'))
  try {
    const server = await Replay.start({ fixture: 'zeptos/generic-ping.json', record })
    await fn({ baseUrl: `${server.url}/v1`, work })
    await server.close()
    return await sent(record, work)
  } finally {
    await Fs.rm(work, { force: true, recursive: true })
    await Fs.rm(record, { force: true, recursive: true })
  }
}

describe('openaiCompatible', () => {
  test('sends the key from `apiKey` as a bearer token to `baseUrl`, through `transport`', async () => {
    const server = await Replay.start({ fixture: 'zeptos/generic-ping.json' })
    const seen: [string, string | null][] = []
    const provider = openaiCompatible({
      apiKey: async () => 'sk-rotated',
      baseUrl: `${server.url}/v1`,
      id: 'local',
      transport: http({
        fetch: (input, init) => {
          seen.push([input, new Headers(init.headers).get('authorization')])
          return fetch(input, init)
        },
      }),
    })
    expect(provider.id).toBe('local')
    const client = Client.create({ providers: [provider] })
    const session = await client.session.create({ harness: 'generic', model: 'custom-chat' })

    const finished = await session.wait(await session.send({ prompt: 'ping' }))

    expect(finished.result?.ok?.message).toBe('pong')
    expect(seen).toStrictEqual([[`${server.url}/v1/chat/completions`, 'Bearer sk-rotated']])
    await client.dispose()
  })

  test('sends no authorization header without `apiKey`', async () => {
    const server = await Replay.start({ fixture: 'zeptos/generic-ping.json' })
    const seen: (string | null)[] = []
    const provider = openaiCompatible({
      baseUrl: `${server.url}/v1`,
      transport: http({
        fetch: (input, init) => {
          seen.push(new Headers(init.headers).get('authorization'))
          return fetch(input, init)
        },
      }),
    })
    expect(provider.id).toBe('openaiCompatible')
    const client = Client.create({ providers: [provider] })
    const session = await client.session.create({ harness: 'generic', model: 'custom-chat' })
    const finished = await session.wait(await session.send({ prompt: 'ping' }))
    expect(finished.result?.ok?.message).toBe('pong')
    expect(seen).toStrictEqual([null])
    await client.dispose()
  })

  test('the wasm engine sends the Chat Completions requests native zeptos sends', async () => {
    const native = await run(async (options) => {
      const env: NodeJS.ProcessEnv = {
        ...process.env,
        ZEPTOS_CHAT_API_KEY: 'sk-test',
        ZEPTOS_CHAT_BASE_URL: options.baseUrl,
      }
      delete env.ZEPTOS_ANTHROPIC_BASE_URL
      delete env.ZEPTOS_OPENAI_BASE_URL
      const result = ChildProcess.spawnSync(
        Path.join(root.pathname, 'zig-out/bin/zeptos'),
        ['exec', '--ephemeral', '-m', 'custom-chat', 'ping'],
        { cwd: options.work, encoding: 'utf8', env },
      )
      expect(result.status, result.stderr).toBe(0)
      expect(result.stdout).toBe('pong\n')
    })

    const wasm = await run(async (options) => {
      const client = Client.create({
        plugins: [workspace({ root: options.work })],
        providers: [openaiCompatible({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
      })
      const session = await client.session.create({ harness: 'generic', model: 'custom-chat' })
      const finished = await session.wait(await session.send({ prompt: 'ping' }))
      expect(finished.result?.ok?.message).toBe('pong')
      await client.dispose()
    })

    expect(native).toHaveLength(1)
    expect(wasm).toStrictEqual(native)
    // The engine's own head, as the recorded oracle sends it (tests/oracle/fx/generic-ping).
    expect(native[0]!.path).toBe('/v1/chat/completions')
    expect(native[0]!.headers).toStrictEqual({
      accept: 'text/event-stream',
      'content-type': 'application/json',
    })
  })
})
