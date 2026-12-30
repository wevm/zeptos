/**
 * The OpenAI provider: the codex harness's Responses requests go to its `baseUrl` with its key as
 * a bearer token, and the wasm engine sends the requests native `zeptos exec` sends on the same
 * fixture.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client } from 'zeptos'
import { workspace } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'
import { http } from 'zeptos/transports'
import * as Replay from '../../test/Replay.js'

const root = new URL('../../../../', import.meta.url)

/** The headers the engine writes for a Responses request, from a zeptos-mock record. */
const engineHeaders = [
  'accept',
  'content-type',
  'session-id',
  'thread-id',
  'x-client-request-id',
  'x-openai-internal-codex-responses-lite',
] as const

/**
 * Every request in `record` as text, with the date, the working directory, the session, and the
 * time zone replaced, and the engine's headers. The session names item ids too, so ids need no other
 * normalization between two zeptos hosts.
 */
async function sent(
  record: string,
  options: { extra?: readonly string[] | undefined; work: string },
) {
  const extra = options.extra ?? []
  const work = options.work
  const names = (await Fs.readdir(record)).sort(
    (a, b) => Number(a.slice(4, -5)) - Number(b.slice(4, -5)),
  )
  return Promise.all(
    names.map(async (name) => {
      const entry = JSON.parse(await Fs.readFile(Path.join(record, name), 'utf8')) as {
        body: string
        headers: Record<string, string>
      }
      const session = (JSON.parse(entry.body) as { prompt_cache_key: string }).prompt_cache_key
      const body = Replay.undated(entry.body)
        .replaceAll(work, '<workdir>')
        .replaceAll(session, '<session>')
        .replace(/<timezone>[^<]*<\/timezone>/, '<timezone><tz></timezone>')
      const headers = Object.fromEntries(
        [...engineHeaders, ...extra].map((key) => [
          key,
          entry.headers[key]?.replaceAll(session, '<session>'),
        ]),
      )
      return { body, headers }
    }),
  )
}

/**
 * Runs `fn` against `zeptos-mock` on the codex ping fixture, and returns what it sent with the
 * `extra` headers. `script` mode answers any Responses path, such as ChatGPT's.
 */
async function run(
  fn: (options: { baseUrl: string; work: string }) => Promise<void>,
  options: { extra?: readonly string[]; mode?: 'script' } = {},
) {
  const work = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-openai-')))
  const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-openai-rec-'))
  try {
    const server = await Replay.start({
      fixture: 'zeptos/codex-ping.json',
      mode: options.mode,
      record,
    })
    await fn({ baseUrl: server.url, work })
    await server.close()
    return await sent(record, { extra: options.extra, work })
  } finally {
    await Fs.rm(work, { force: true, recursive: true })
    await Fs.rm(record, { force: true, recursive: true })
  }
}

describe('openai', () => {
  test('sends the key from `apiKey` as a bearer token to `baseUrl`, through `transport`', async () => {
    const server = await Replay.start({ fixture: 'zeptos/codex-ping.json' })
    const seen: [string, string | null][] = []
    const provider = openai({
      apiKey: async () => 'sk-rotated',
      baseUrl: server.url,
      transport: http({
        fetch: (input, init) => {
          seen.push([input, new Headers(init.headers).get('authorization')])
          return fetch(input, init)
        },
      }),
    })
    const client = Client.create({ providers: [provider] })
    const session = await client.session.create({ harness: 'codex', model: 'custom-gpt' })

    const finished = await session.wait(await session.send({ prompt: 'ping' }))

    expect(finished.result?.ok?.message).toBe('pong')
    expect(seen).toStrictEqual([[`${server.url}/responses`, 'Bearer sk-rotated']])
    await client.dispose()
  })

  test('the wasm engine sends the Responses requests native zeptos sends', async () => {
    const native = await run(async (options) => {
      const env: NodeJS.ProcessEnv = {
        ...process.env,
        ZEPTOS_OPENAI_API_KEY: 'sk-test',
        ZEPTOS_OPENAI_BASE_URL: options.baseUrl,
      }
      delete env.ZEPTOS_ANTHROPIC_BASE_URL
      const result = ChildProcess.spawnSync(
        Path.join(root.pathname, 'zig-out/bin/zeptos'),
        ['exec', '--orchestration', 'direct', '--ephemeral', '-m', 'custom-gpt', 'ping'],
        { cwd: options.work, encoding: 'utf8', env },
      )
      expect(result.status, result.stderr).toBe(0)
      expect(result.stdout).toBe('pong\n')
    })

    const wasm = await run(async (options) => {
      const client = Client.create({
        plugins: [workspace({ root: options.work })],
        providers: [openai({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
      })
      const session = await client.session.create({
        harness: 'codex',
        model: 'custom-gpt',
        orchestration: 'direct',
      })
      const finished = await session.wait(await session.send({ prompt: 'ping' }))
      expect(finished.result?.ok?.message).toBe('pong')
      await client.dispose()
    })

    expect(native).toHaveLength(1)
    expect(wasm).toStrictEqual(native)
    // The engine's own head, as the golden records it (tests/golden/codex-direct-ping): a custom
    // model's body is not lite, so it carries no lite marker.
    expect(native[0]!.headers).toStrictEqual({
      accept: 'text/event-stream',
      'content-type': 'application/json',
      'session-id': '<session>',
      'thread-id': '<session>',
      'x-client-request-id': '<session>',
      'x-openai-internal-codex-responses-lite': undefined,
    })
  })

  test('with `plan`, sends the ChatGPT requests native zeptos sends on a saved ChatGPT login', async () => {
    const extra = ['authorization', 'chatgpt-account-id', 'content-encoding'] as const
    const native = await run(
      async (options) => {
        const home = Path.join(options.work, '..', `${Path.basename(options.work)}-home`)
        await Fs.mkdir(home)
        await Fs.writeFile(
          Path.join(home, 'chatgpt.json'),
          '{"version":1,"access_token":"access-1","refresh_token":"refresh-1",' +
            '"expires_at_ms":9999999999999,"account_id":"acct-1"}',
        )
        const env: NodeJS.ProcessEnv = {
          ...process.env,
          ZEPTOS_CHATGPT_BASE_URL: `${options.baseUrl}/backend-api/codex`,
        }
        for (const name of ['OPENAI_API_KEY', 'ZEPTOS_ANTHROPIC_BASE_URL', 'ZEPTOS_OPENAI_API_KEY'])
          delete env[name]
        const result = ChildProcess.spawnSync(
          Path.join(root.pathname, 'zig-out/bin/zeptos'),
          [
            'exec',
            '--orchestration',
            'direct',
            '--ephemeral',
            '--home',
            home,
            '--harness',
            'codex',
            '-m',
            'custom-gpt',
            'ping',
          ],
          { cwd: options.work, encoding: 'utf8', env },
        )
        await Fs.rm(home, { force: true, recursive: true })
        expect(result.status, result.stderr).toBe(0)
        expect(result.stdout).toBe('pong\n')
      },
      { extra, mode: 'script' },
    )

    const wasm = await run(
      async (options) => {
        const client = Client.create({
          plugins: [workspace({ root: options.work })],
          providers: [
            openai({
              baseUrl: `${options.baseUrl}/backend-api/codex`,
              plan: async () => ({ accessToken: 'access-1', accountId: 'acct-1' }),
            }),
          ],
        })
        const session = await client.session.create({
          harness: 'codex',
          model: 'custom-gpt',
          orchestration: 'direct',
        })
        const finished = await session.wait(await session.send({ prompt: 'ping' }))
        expect(finished.result?.ok?.message).toBe('pong')
        await client.dispose()
      },
      { extra, mode: 'script' },
    )

    expect(native).toHaveLength(1)
    expect(wasm).toStrictEqual(native)
    // `zeptos-mock` records a credential as `<redacted>`, and decoded each zstd frame to the body
    // above.
    expect(native[0]!.headers).toMatchObject({
      authorization: '<redacted>',
      'chatgpt-account-id': 'acct-1',
      'content-encoding': 'zstd',
    })
  })
})
