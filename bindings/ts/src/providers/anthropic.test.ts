/**
 * The Anthropic provider: model requests go to its `baseUrl` with its key, through its transport,
 * and with `plan` in Claude Code's shape, as native `zeptos` sends them on a saved Claude login.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Crypto from 'node:crypto'
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client } from 'zeptos'
import { workspace } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { http } from 'zeptos/transports'
import * as Replay from '../../test/Replay.js'

const root = new URL('../../../../', import.meta.url)

/** Headers each transport adds on its own: `std.http`'s and `fetch`'s. */
const transportHeaders = [
  'accept-encoding',
  'accept-language',
  'connection',
  'content-length',
  'host',
  'sec-fetch-mode',
  'user-agent',
]

/**
 * Runs `fn` against `zeptos-mock` on the hello fixture, and returns each request it recorded, the
 * transport's headers left out. The date, the working directory, and the session id, which native
 * `zeptos` writes as 32 hex digits and the TypeScript host as a UUID, are replaced, and so are the device
 * id derived from it, as `src/core/harness/claude.zig` derives it, and the body checksum `cch`,
 * which covers both. Native replay checks `cch` against the goldens.
 */
async function run(fn: (options: { baseUrl: string; work: string }) => Promise<void>) {
  const work = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-anthropic-')))
  const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-anthropic-rec-'))
  try {
    const server = await Replay.start({ fixture: 'anthropic/hello.json', record })
    await fn({ baseUrl: server.url, work })
    await server.close()
    const names = (await Fs.readdir(record)).sort(
      (a, b) => Number(a.slice(4, -5)) - Number(b.slice(4, -5)),
    )
    return await Promise.all(
      names.map(async (name) => {
        const entry = JSON.parse(await Fs.readFile(Path.join(record, name), 'utf8')) as {
          body: string
          headers: Record<string, string>
        }
        const session = entry.headers['x-claude-code-session-id'] ?? '<none>'
        const headers = Object.fromEntries(
          Object.entries(entry.headers)
            .filter((header) => !transportHeaders.includes(header[0]))
            .map((header) => [header[0], header[1].replaceAll(session, '<session>')]),
        )
        const device = Crypto.createHash('sha256')
          .update(`omp-claude-device-id-v1:${session}`)
          .digest('hex')
        const body = Replay.undated(entry.body)
          .replaceAll(work, '<workdir>')
          .replaceAll(session, '<session>')
          .replaceAll(device, '<device>')
          .replace(/cch=[0-9a-f]{5};/, 'cch=<cch>;')
        return { body, headers }
      }),
    )
  } finally {
    await Fs.rm(work, { force: true, recursive: true })
    await Fs.rm(record, { force: true, recursive: true })
  }
}

describe('anthropic', () => {
  test('sends the key from `apiKey` as `x-api-key` to `baseUrl`, through `transport`', async () => {
    const server = await Replay.start({ fixture: 'anthropic/hello.json' })
    const sent: [string, string | null][] = []
    const provider = anthropic({
      apiKey: async () => 'sk-rotated',
      baseUrl: server.url,
      transport: http({
        fetch: (input, init) => {
          sent.push([input, new Headers(init.headers).get('x-api-key')])
          return fetch(input, init)
        },
      }),
    })
    const client = Client.create({ providers: [provider] })
    const session = await client.session.create()

    const finished = await session.wait(await session.send({ prompt: 'ping' }))

    expect(finished.result?.ok?.message).toBe('Hello from zeptos.')
    expect(sent).toStrictEqual([[`${server.url}/v1/messages`, 'sk-rotated']])
    await client.dispose()
  })

  test('with `plan`, sends the requests native zeptos sends on a saved Claude login', async () => {
    const native = await run(async (options) => {
      const home = `${options.work}-home`
      await Fs.mkdir(home)
      await Fs.writeFile(
        Path.join(home, 'claude.json'),
        '{"version":1,"access_token":"access-1","refresh_token":"refresh-1",' +
          '"expires_at_ms":9999999999999,"account_id":null}',
      )
      const env: NodeJS.ProcessEnv = { ...process.env, ZEPTOS_ANTHROPIC_BASE_URL: options.baseUrl }
      for (const name of ['ANTHROPIC_API_KEY', 'ZEPTOS_ANTHROPIC_API_KEY']) delete env[name]
      const result = ChildProcess.spawnSync(
        Path.join(root.pathname, 'zig-out/bin/zeptos'),
        ['exec', '--orchestration', 'direct', '--ephemeral', '--home', home, 'ping'],
        { cwd: options.work, encoding: 'utf8', env },
      )
      await Fs.rm(home, { force: true, recursive: true })
      expect(result.status, result.stderr).toBe(0)
      expect(result.stdout).toBe('Hello from zeptos.\n')
    })

    const wasm = await run(async (options) => {
      const client = Client.create({
        plugins: [workspace({ root: options.work })],
        providers: [anthropic({ baseUrl: options.baseUrl, plan: async () => 'access-1' })],
      })
      const session = await client.session.create({ orchestration: 'direct' })
      const finished = await session.wait(await session.send({ prompt: 'ping' }))
      expect(finished.result?.ok?.message).toBe('Hello from zeptos.')
      await client.dispose()
    })

    expect(native).toHaveLength(1)
    expect(wasm).toStrictEqual(native)
    // `zeptos-mock` records a credential as `<redacted>`. A plan sends no `x-api-key`.
    expect(native[0]!.headers).toMatchObject({ authorization: '<redacted>' })
    expect(native[0]!.headers['x-api-key']).toBeUndefined()
  })
})
