/**
 * Integration tests for `zeptos/login`: sign-in, refresh, and sign-out against `zeptos-mock
 * --issuer`, which rotates both tokens on every redemption and takes only the newest access
 * token, and turns that run on the saved login.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as FsSync from 'node:fs'
import * as Fs from 'node:fs/promises'
import * as Http from 'node:http'
import type * as Net from 'node:net'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client } from 'zeptos'
import { Login } from 'zeptos/login'
import { login as loginPlugin } from 'zeptos/plugins'
import { anthropic, openai } from 'zeptos/providers'
import * as Replay from '../../test/Replay.js'

afterEach(() => Replay.verify())

/** A fresh home and record directory, removed after the test. */
async function directories() {
  const base = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-login-'))
  onTestFinished(() => Fs.rm(base, { force: true, recursive: true }))
  await Fs.mkdir(Path.join(base, 'record'))
  return { home: Path.join(base, 'home'), record: Path.join(base, 'record') }
}

/** The token requests the issuer received, in order: each one's body. */
async function tokenRequests(record: string) {
  const names = (await Fs.readdir(record)).filter((name) => /^req-\d+\.json$/.test(name))
  names.sort((a, b) => Number(a.slice(4, -5)) - Number(b.slice(4, -5)))
  const entries = await Promise.all(
    names.map(
      async (name) =>
        JSON.parse(await Fs.readFile(Path.join(record, name), 'utf8')) as {
          body: string
          path?: string
          url?: string
        },
    ),
  )
  return entries.map((entry) => entry.body).filter((body) => /grant_type|"token"/.test(body))
}

/**
 * An issuer in front of `target` that runs `before` on each request, then forwards the request
 * and returns its answer, so a test acts at the moment a refresh reaches the issuer.
 */
async function forwardingIssuer(
  target: string,
  hooks: { after?: () => Promise<void>; before?: () => Promise<void> },
) {
  const issuer = Http.createServer((request, response) => {
    let body = ''
    request.on('data', (chunk: Buffer) => (body += chunk))
    request.on('end', async () => {
      await hooks.before?.()
      const answer = await fetch(target, {
        body,
        headers: { 'content-type': 'application/json' },
        method: 'POST',
      })
      await hooks.after?.()
      response.writeHead(answer.status, { 'content-type': 'application/json' })
      response.end(await answer.text())
    })
  })
  await new Promise<void>((resolve) => issuer.listen(0, '127.0.0.1', resolve))
  onTestFinished(() => new Promise<void>((resolve) => issuer.close(() => resolve())))
  return `http://127.0.0.1:${(issuer.address() as Net.AddressInfo).port}/v1/oauth/token`
}

/** Follows the authorization URL to the issuer's 302 and returns the redirect it names. */
async function authorize(url: string) {
  const response = await fetch(url, { redirect: 'manual' })
  expect(response.status).toBe(302)
  return response.headers.get('location') ?? ''
}

/** Runs one turn on a provider and returns its message. */
async function ping(
  provider: Parameters<typeof Client.create>[0]['providers'][number],
  harness?: 'codex',
) {
  const client = Client.create({ providers: [provider] })
  const session = await client.session.create(harness ? { harness, model: 'gpt-6.1-sol' } : {})
  const finished = await session.wait(await session.send({ prompt: 'ping' }))
  await client.dispose()
  return finished.result?.ok?.message ?? finished.result?.error
}

describe('signIn', () => {
  test('signs in to Claude by redirect and by pasted code, and signOut revokes', async () => {
    const { home, record } = await directories()
    const server = await Replay.start({
      fixture: 'anthropic/hello.json',
      issuer: true,
      mode: 'script',
      record,
    })
    const login = Login.create({
      authorizeUrl: `${server.url}/oauth/authorize`,
      home,
      issuer: 'claude',
      tokenUrl: `${server.url}/v1/oauth/token`,
    })

    let page = ''
    await login.signIn({
      async open(url) {
        page = await (await fetch(await authorize(url))).text()
      },
    })
    const file = Path.join(home, 'claude.json')
    const saved = JSON.parse(await Fs.readFile(file, 'utf8')) as { expires_at_ms: number }
    const mode = (await Fs.stat(file)).mode & 0o777

    expect(page).toContain('Signed in to Claude.')
    expect(await Fs.readFile(file, 'utf8')).toBe(
      `{"version":1,"access_token":"access-2","refresh_token":"refresh-2",` +
        `"expires_at_ms":${saved.expires_at_ms},"account_id":null}`,
    )
    expect(saved.expires_at_ms - Date.now()).toBeGreaterThan(3_590_000)
    expect(mode).toBe(0o600)
    expect(await ping(anthropic({ baseUrl: server.url, plan: login.plan }))).toBe(
      'Hello from zeptos.',
    )

    expect(await login.signOut()).toBe(true)
    expect(await login.read()).toBe(undefined)
    expect(await login.signOut()).toBe(false)

    // A redirect with another state saves nothing.
    const forged = login.signIn({
      async open(url) {
        const redirect = await authorize(url)
        await fetch(redirect.replace(/state=[^&]*/, 'state=forged'))
      },
    })
    await expect(forged).rejects.toMatchObject({
      code: 'invalid-callback',
      name: 'Login.LoginError',
    })
    expect(await login.read()).toBe(undefined)

    // The code the issuer's page shows, pasted as `code#state`.
    let pasted = ''
    await login.signIn({
      code: () => pasted,
      async open(url) {
        expect(url).toContain(
          'redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback',
        )
        const query = new URL(await authorize(url)).searchParams
        pasted = `${query.get('code')}#${query.get('state')}`
      },
    })
    expect((await login.read())?.accessToken).toBe('access-4')

    const tokens = await tokenRequests(record)
    expect(
      tokens.map((body) => (JSON.parse(body) as { grant_type?: string }).grant_type ?? 'revoke'),
    ).toStrictEqual(['authorization_code', 'revoke', 'authorization_code'])
    expect(tokens[1]).toBe(
      '{"token":"refresh-2","token_type_hint":"refresh_token",' +
        '"client_id":"9d1c250a-e61b-44d9-88ed-5944d1962f5e"}',
    )
  })

  test("signs in to ChatGPT with Codex CLI's URL and code exchange", async () => {
    const { home, record } = await directories()
    const server = await Replay.start({
      fixture: 'zeptos/codex-ping.json',
      issuer: true,
      mode: 'script',
      record,
    })
    const login = Login.create({
      authorizeUrl: `${server.url}/oauth/authorize`,
      home,
      issuer: 'chatgpt',
      tokenUrl: `${server.url}/v1/oauth/token`,
    })

    let authorization = ''
    let page = ''
    await login.signIn({
      async open(url) {
        authorization = url
        page = await (await fetch(await authorize(url))).text()
      },
    })
    const port = authorization.includes('localhost%3A1457') ? '1457' : '1455'
    const redirect = `http%3A%2F%2Flocalhost%3A${port}%2Fauth%2Fcallback`
    // Codex CLI's authorize URL and code exchange, written out.
    const head =
      `${server.url}/oauth/authorize?response_type=code&client_id=app_EMoamEEZ73f0CkX` +
      `aXp7hrann&redirect_uri=${redirect}&scope=openid+profile+email+offline_access+api.conne` +
      `ctors.read+api.connectors.invoke&code_challenge=`
    const exchange = (await tokenRequests(record))[0] ?? ''

    expect(page).toBe('ChatGPT login completed. You can close this window.')
    expect(authorization.startsWith(head)).toBe(true)
    expect(authorization.slice(head.length)).toMatch(
      new RegExp(
        '^[\\w-]{43}&code_challenge_method=S256&id_token_add_organizations=true' +
          '&codex_cli_simplified_flow=true&state=[\\w-]{43}&originator=codex_cli_rs$',
      ),
    )
    expect(exchange).toMatch(
      new RegExp(
        `^grant_type=authorization_code&code=code-0&redirect_uri=${redirect}&client_id=app_EMoam` +
          `EEZ73f0CkXaXp7hrann&code_verifier=[\\w-]{43}$`,
      ),
    )
    expect(await login.plan()).toStrictEqual({ accessToken: 'access-2', accountId: 'acct-1' })
    expect(
      await ping(openai({ baseUrl: `${server.url}/backend-api/codex`, plan: login.plan }), 'codex'),
    ).toBe('pong')

    // Logging out of ChatGPT revokes nothing.
    expect(await login.signOut()).toBe(true)
    expect(await tokenRequests(record)).toHaveLength(1)
    await expect(login.signIn({ code: () => 'x#y', open() {} })).rejects.toMatchObject({
      code: 'invalid-callback',
    })
  })

  test("signs in to ChatGPT by device code with Codex CLI's requests", async () => {
    const { home, record } = await directories()
    const server = await Replay.start({
      fixture: 'zeptos/codex-ping.json',
      issuer: true,
      mode: 'script',
      record,
    })
    const login = Login.create({
      deviceUrl: server.url,
      home,
      issuer: 'chatgpt',
      tokenUrl: `${server.url}/v1/oauth/token`,
    })

    let shown: Login.DeviceCode | undefined
    await login.signIn({
      device(code) {
        shown = code
      },
      open() {
        throw new Error('a device code sign-in opens no authorization URL')
      },
    })
    const names = (await Fs.readdir(record)).filter((name) => /^req-\d+\.json$/.test(name))
    names.sort((a, b) => Number(a.slice(4, -5)) - Number(b.slice(4, -5)))
    const requests = await Promise.all(
      names.map(
        async (name) =>
          JSON.parse(await Fs.readFile(Path.join(record, name), 'utf8')) as {
            body: string
            path: string
          },
      ),
    )

    expect(shown).toStrictEqual({
      userCode: 'CODE-1',
      verificationUrl: `${server.url}/codex/device`,
    })
    // Codex CLI's requests, written out: one pending poll, then the grant and its exchange.
    expect(requests.map((r) => [r.path, r.body])).toStrictEqual([
      ['/api/accounts/deviceauth/usercode', '{"client_id":"app_EMoamEEZ73f0CkXaXp7hrann"}'],
      ['/api/accounts/deviceauth/token', '{"device_auth_id":"dev-1","user_code":"CODE-1"}'],
      ['/api/accounts/deviceauth/token', '{"device_auth_id":"dev-1","user_code":"CODE-1"}'],
      [
        '/v1/oauth/token',
        'grant_type=authorization_code&code=code-2&redirect_uri=' +
          encodeURIComponent(`${server.url}/deviceauth/callback`) +
          '&client_id=app_EMoamEEZ73f0CkXaXp7hrann&code_verifier=device-verifier-0123456789' +
          'abcdefghijklmnopqrstuvwxyz',
      ],
    ])
    expect(await login.plan()).toStrictEqual({ accessToken: 'access-2', accountId: 'acct-1' })
    expect(
      await ping(openai({ baseUrl: `${server.url}/backend-api/codex`, plan: login.plan }), 'codex'),
    ).toBe('pong')
    await expect(
      Login.create({ home, issuer: 'claude' }).signIn({ device() {}, open() {} }),
    ).rejects.toMatchObject({ code: 'invalid-callback' })
  })

  test('asks a sign-in waiting on port 1455 to cancel, as Codex CLI does', async () => {
    const { home, record } = await directories()
    const server = await Replay.start({
      fixture: 'zeptos/codex-ping.json',
      issuer: true,
      mode: 'script',
      record,
    })
    // A `codex login` left waiting: it answers `/cancel` and closes, as Codex CLI's server does.
    const waiting = Http.createServer((request, response) => {
      response.end('Login cancelled')
      if (request.url === '/cancel') waiting.close()
    })
    const held = await new Promise<boolean>((resolve) => {
      waiting.once('error', () => resolve(false))
      waiting.listen(1455, '127.0.0.1', () => resolve(true))
    })
    onTestFinished(() => new Promise<void>((resolve) => waiting.close(() => resolve())))
    if (!held) return
    const login = Login.create({
      authorizeUrl: `${server.url}/oauth/authorize`,
      home,
      issuer: 'chatgpt',
      tokenUrl: `${server.url}/v1/oauth/token`,
    })

    let authorization = ''
    await login.signIn({
      async open(url) {
        authorization = url
        await fetch(await authorize(url))
      },
    })

    expect(authorization).toContain('redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback')
    expect(waiting.listening).toBe(false)
  })
})

describe('plan', () => {
  test('four logins on one home share one refresh past the deadline', async () => {
    const { home, record } = await directories()
    const server = await Replay.start({
      fixture: 'anthropic/hello.json',
      issuer: true,
      mode: 'script',
      record,
    })
    await Fs.mkdir(home)
    await Fs.writeFile(
      Path.join(home, 'claude.json'),
      '{"version":1,"access_token":"access-1","refresh_token":"refresh-1","expires_at_ms":0,' +
        '"account_id":null}',
    )
    const logins = [1, 2, 3, 4].map(() =>
      Login.create({ home, issuer: 'claude', tokenUrl: `${server.url}/v1/oauth/token` }),
    )

    const tokens = await Promise.all(logins.map((login) => login.plan()))

    expect(tokens).toStrictEqual(['access-2', 'access-2', 'access-2', 'access-2'])
    // The Claude refresh body, written out.
    expect(await tokenRequests(record)).toStrictEqual([
      '{"grant_type":"refresh_token","refresh_token":"refresh-1",' +
        '"client_id":"9d1c250a-e61b-44d9-88ed-5944d1962f5e","scope":"user:profile ' +
        'user:inference user:sessions:claude_code user:mcp_servers user:file_upload ' +
        'user:plugins"}',
    ])
    expect(await ping(anthropic({ baseUrl: server.url, plan: logins[0]!.plan }))).toBe(
      'Hello from zeptos.',
    )
  })

  test("zeptos waits for a Node process's lock and adopts the login it saved", async () => {
    const { home, record } = await directories()
    const server = await Replay.start({
      fixture: 'anthropic/hello.json',
      issuer: true,
      mode: 'script',
      record,
    })
    await Fs.mkdir(home)
    // An access token the issuer no longer takes, so zeptos refreshes after its 401.
    await Fs.writeFile(
      Path.join(home, 'claude.json'),
      '{"version":1,"access_token":"access-0","refresh_token":"refresh-1",' +
        '"expires_at_ms":9999999999999,"account_id":null}',
    )
    // A Node process holds the lock, as `Login` takes it: `claude.node-lock`, created exclusively.
    const lock = Path.join(home, 'claude.node-lock')
    await Fs.writeFile(lock, '', { flag: 'wx' })
    const env: Record<string, string | undefined> = {
      ...process.env,
      ZEPTOS_ANTHROPIC_BASE_URL: server.url,
      ZEPTOS_CLAUDE_TOKEN_URL: `${server.url}/v1/oauth/token`,
    }
    delete env.ANTHROPIC_API_KEY
    delete env.ZEPTOS_ANTHROPIC_API_KEY
    const zeptos = ChildProcess.spawn(
      new URL('../../../../zig-out/bin/zeptos', import.meta.url).pathname,
      ['exec', '--orchestration', 'direct', '--ephemeral', '--home', home, 'ping'],
      { env, stdio: ['ignore', 'pipe', 'pipe'] },
    )
    let stdout = ''
    zeptos.stdout.on('data', (chunk: Buffer) => (stdout += chunk))
    const exited = new Promise<number | null>((resolve) => zeptos.on('close', resolve))

    // After its first model request meets the 401, `zeptos` reaches the lock and waits while the Node
    // process redeems, saves, and lets go.
    const requests = async () =>
      (await Fs.readdir(record)).filter((name) => /^req-\d+\.json$/.test(name)).length
    await expect.poll(requests, { timeout: 10_000 }).toBeGreaterThanOrEqual(1)
    const response = await fetch(`${server.url}/v1/oauth/token`, {
      body: JSON.stringify({ grant_type: 'refresh_token', refresh_token: 'refresh-1' }),
      headers: { 'content-type': 'application/json' },
      method: 'POST',
    })
    expect(response.status).toBe(200)
    await Fs.writeFile(
      Path.join(home, 'claude.json'),
      '{"version":1,"access_token":"access-2","refresh_token":"refresh-2",' +
        '"expires_at_ms":9999999999999,"account_id":null}',
    )
    await Fs.rm(lock)

    expect(await exited).toBe(0)
    expect(stdout).toBe('Hello from zeptos.\n')
    // Only the Node process redeemed, and zeptos released the lock file it took.
    expect((await tokenRequests(record)).length).toBe(1)
    await expect(Fs.stat(lock)).rejects.toMatchObject({ code: 'ENOENT' })
    await expect(Replay.verify()).rejects.toThrow('access token')
  })

  test('zeptos removes a lock older than 25 s, which a process that died left', async () => {
    const { home, record } = await directories()
    const server = await Replay.start({
      fixture: 'anthropic/hello.json',
      issuer: true,
      mode: 'script',
      record,
    })
    await Fs.mkdir(home)
    await Fs.writeFile(
      Path.join(home, 'claude.json'),
      '{"version":1,"access_token":"access-0","refresh_token":"refresh-1",' +
        '"expires_at_ms":9999999999999,"account_id":null}',
    )
    const lock = Path.join(home, 'claude.node-lock')
    await Fs.writeFile(lock, '')
    const past = new Date(Date.now() - 60_000)
    await Fs.utimes(lock, past, past)
    const env: Record<string, string | undefined> = {
      ...process.env,
      ZEPTOS_ANTHROPIC_BASE_URL: server.url,
      ZEPTOS_CLAUDE_TOKEN_URL: `${server.url}/v1/oauth/token`,
    }
    delete env.ANTHROPIC_API_KEY
    delete env.ZEPTOS_ANTHROPIC_API_KEY

    const stdout = ChildProcess.execFileSync(
      new URL('../../../../zig-out/bin/zeptos', import.meta.url).pathname,
      ['exec', '--orchestration', 'direct', '--ephemeral', '--home', home, 'ping'],
      { env, timeout: 10_000 },
    ).toString()

    expect(stdout).toBe('Hello from zeptos.\n')
    expect((await tokenRequests(record)).length).toBe(1)
    await expect(Replay.verify()).rejects.toThrow('access token')
  })

  test('zeptos and Node keep a lock file another process took during their refresh', async () => {
    const { home, record } = await directories()
    const server = await Replay.start({
      fixture: 'anthropic/hello.json',
      issuer: true,
      mode: 'script',
      record,
    })
    await Fs.mkdir(home)
    const lock = Path.join(home, 'claude.node-lock')
    // What the lock file held when each refresh reached the issuer: its holder's token. Then a
    // waiter takes the lock while the refresh is at the issuer.
    const held: string[] = []
    const tokenUrl = await forwardingIssuer(`${server.url}/v1/oauth/token`, {
      async before() {
        held.push(await Fs.readFile(lock, 'utf8').catch(() => 'no lock'))
        await Fs.writeFile(lock, 'another-owner')
      },
    })
    // An access token the issuer no longer takes, so zeptos refreshes after its 401.
    await Fs.writeFile(
      Path.join(home, 'claude.json'),
      '{"version":1,"access_token":"access-0","refresh_token":"refresh-1",' +
        '"expires_at_ms":9999999999999,"account_id":null}',
    )
    const env: Record<string, string | undefined> = {
      ...process.env,
      ZEPTOS_ANTHROPIC_BASE_URL: server.url,
      ZEPTOS_CLAUDE_TOKEN_URL: tokenUrl,
    }
    delete env.ANTHROPIC_API_KEY
    delete env.ZEPTOS_ANTHROPIC_API_KEY

    // The issuer runs in this process, so zeptos runs without blocking it.
    const zeptos = ChildProcess.spawn(
      new URL('../../../../zig-out/bin/zeptos', import.meta.url).pathname,
      ['exec', '--orchestration', 'direct', '--ephemeral', '--home', home, 'ping'],
      { env, stdio: ['ignore', 'pipe', 'ignore'] },
    )
    let stdout = ''
    zeptos.stdout.on('data', (chunk: Buffer) => (stdout += chunk))
    const exited = await new Promise<number | null>((resolve) => zeptos.on('close', resolve))

    expect(exited).toBe(0)
    expect(stdout).toBe('Hello from zeptos.\n')
    expect(await Fs.readFile(lock, 'utf8')).toBe('another-owner')
    expect(JSON.parse(await Fs.readFile(Path.join(home, 'claude.json'), 'utf8'))).toMatchObject({
      access_token: 'access-2',
    })

    // Node, on a login past its deadline, once the other owner let go.
    await Fs.rm(lock)
    await Fs.writeFile(
      Path.join(home, 'claude.json'),
      '{"version":1,"access_token":"access-2","refresh_token":"refresh-2","expires_at_ms":0,' +
        '"account_id":null}',
    )
    const login = Login.create({ home, issuer: 'claude', tokenUrl })

    expect(await login.plan()).toBe('access-3')
    expect(await Fs.readFile(lock, 'utf8')).toBe('another-owner')
    // zeptos and Node each held the one lock file both take, under a token of their own.
    expect(held).toHaveLength(2)
    expect(held[0]).toMatch(/^[0-9a-f]{32}$/)
    expect(held[1]).toMatch(/^[0-9a-f]{32}$/)
    expect(held[0]).not.toBe(held[1])
    await expect(Replay.verify()).rejects.toThrow('access token')
  })

  test.each(['a sign-out', 'a sign-in'])(
    'a refresh that sleeps past its lease leaves %s as it was',
    async (action) => {
      const { home } = await directories()
      const server = await Replay.start({
        fixture: 'anthropic/hello.json',
        issuer: true,
        mode: 'script',
      })
      await Fs.mkdir(home)
      const file = Path.join(home, 'claude.json')
      const lock = Path.join(home, 'claude.node-lock')
      const newer = Login.create({
        authorizeUrl: `${server.url}/oauth/authorize`,
        home,
        issuer: 'claude',
        tokenUrl: `${server.url}/v1/oauth/token`,
      })
      // The issuer redeems the token, and the refresh sleeps until its lock is stale. The user
      // acts meanwhile, and the refresh wakes with an answer that is older than the action.
      let left: string | undefined
      const tokenUrl = await forwardingIssuer(`${server.url}/v1/oauth/token`, {
        async after() {
          const stale = new Date(Date.now() - 26_000)
          await Fs.utimes(lock, stale, stale)
          if (action === 'a sign-out') await newer.signOut()
          else
            await newer.signIn({
              async open(url) {
                await fetch(await authorize(url))
              },
            })
          left = await Fs.readFile(file, 'utf8').catch(() => undefined)
        },
      })
      const write = (access: string, refresh: string, expires: number) =>
        Fs.writeFile(
          file,
          `{"version":1,"access_token":"${access}","refresh_token":"${refresh}",` +
            `"expires_at_ms":${expires},"account_id":null}`,
        )

      // zeptos, with an access token the issuer no longer takes.
      await write('access-0', 'refresh-1', 9_999_999_999_999)
      const env: Record<string, string | undefined> = {
        ...process.env,
        ZEPTOS_ANTHROPIC_BASE_URL: server.url,
        ZEPTOS_CLAUDE_TOKEN_URL: tokenUrl,
      }
      delete env.ANTHROPIC_API_KEY
      delete env.ZEPTOS_ANTHROPIC_API_KEY
      const zeptos = ChildProcess.spawn(
        new URL('../../../../zig-out/bin/zeptos', import.meta.url).pathname,
        ['exec', '--orchestration', 'direct', '--ephemeral', '--home', home, 'ping'],
        { env, stdio: 'ignore' },
      )
      await new Promise((resolve) => zeptos.on('close', resolve))
      expect(left === undefined).toBe(action === 'a sign-out')
      expect(await Fs.readFile(file, 'utf8').catch(() => undefined)).toBe(left)

      // Node, on a login past its deadline.
      await write('access-0', action === 'a sign-out' ? 'refresh-2' : 'refresh-3', 0)
      await Login.create({ home, issuer: 'claude', tokenUrl })
        .plan()
        .catch(() => undefined)
      expect(await Fs.readFile(file, 'utf8').catch(() => undefined)).toBe(left)
      expect((await Fs.readdir(home)).filter((entry) => entry.endsWith('.tmp'))).toStrictEqual([])
      await expect(Replay.verify()).rejects.toThrow('access token')
    },
  )

  test.each(['its last check of the lock', 'it lists the files'])(
    'a save that sleeps past its lease before %s keeps the file of the next owner',
    async (moment) => {
      const { home } = await directories()
      const server = await Replay.start({
        fixture: 'anthropic/hello.json',
        issuer: true,
        mode: 'script',
      })
      await Fs.mkdir(home)
      const lock = Path.join(home, 'claude.node-lock')
      const next = Path.join(home, 'claude.json.next.tmp')
      await Fs.writeFile(
        Path.join(home, 'claude.json'),
        '{"version":1,"access_token":"access-1","refresh_token":"refresh-1","expires_at_ms":0,' +
          '"account_id":null}',
      )
      // Between two file calls of the save, another process breaks the lock and reserves its file.
      let taken = false
      const take = (reached: () => boolean) => {
        if (!reached()) return void setImmediate(take, reached)
        FsSync.writeFileSync(lock, 'next')
        FsSync.writeFileSync(next, 'the next login')
        taken = true
      }
      const tokenUrl = await forwardingIssuer(`${server.url}/v1/oauth/token`, {
        async after() {
          const reserved = `${home}/claude.json.${await Fs.readFile(lock, 'utf8')}.tmp`
          const stamp = FsSync.statSync(lock, { bigint: true }).mtimeNs
          take(() =>
            moment === 'it lists the files'
              ? FsSync.readFileSync(reserved, 'utf8').startsWith('{"version"')
              : FsSync.statSync(lock, { bigint: true }).mtimeNs !== stamp,
          )
        },
      })

      const login = Login.create({ home, issuer: 'claude', tokenUrl })
      expect(await login.plan()).toBe('access-2')
      expect(taken).toBe(true)
      expect(await Fs.readFile(next, 'utf8')).toBe('the next login')
      expect(await Fs.readFile(lock, 'utf8')).toBe('next')
    },
  )

  test('a save that fails after the issuer answered returns the new login once', async () => {
    const { home } = await directories()
    const server = await Replay.start({
      fixture: 'anthropic/hello.json',
      issuer: true,
      mode: 'script',
    })
    await Fs.mkdir(home)
    const saved =
      '{"version":1,"access_token":"access-1","refresh_token":"refresh-1","expires_at_ms":0,' +
      '"account_id":null}'
    await Fs.writeFile(Path.join(home, 'claude.json'), saved)
    // The disk loses the temporary file the reply's save goes into.
    const tokenUrl = await forwardingIssuer(`${server.url}/v1/oauth/token`, {
      async before() {
        const token = await Fs.readFile(Path.join(home, 'claude.node-lock'), 'utf8')
        await Fs.rm(Path.join(home, `claude.json.${token}.tmp`))
      },
    })
    const login = Login.create({ home, issuer: 'claude', tokenUrl })

    expect(await login.plan()).toBe('access-2')
    expect(await Fs.readFile(Path.join(home, 'claude.json'), 'utf8')).toBe(saved)
    expect((await Fs.readdir(home)).sort()).toStrictEqual(['claude.json'])
    // No process holds refresh-2, so the next refresh redeems the spent refresh-1, which no
    // client can recover from (specs/013-login, G3).
    await expect(login.plan()).rejects.toMatchObject({ code: 'signed-out' })
    expect(await login.read()).toBe(undefined)
    await expect(Replay.verify()).rejects.toThrow('the refresh token is not the newest')
  })

  test('a refused refresh token signs out, and no login is signed out, on the client', async () => {
    const { home } = await directories()
    const server = await Replay.start({
      fixture: 'anthropic/hello.json',
      issuer: true,
      mode: 'script',
    })
    await Fs.mkdir(home)
    await Fs.writeFile(
      Path.join(home, 'claude.json'),
      '{"version":1,"access_token":"access-0","refresh_token":"refresh-0","expires_at_ms":0,' +
        '"account_id":null}',
    )
    const plugin = loginPlugin({
      home,
      issuer: 'claude',
      tokenUrl: `${server.url}/v1/oauth/token`,
    })
    const client = Client.create({
      plugins: [plugin],
      providers: [anthropic({ plan: plugin.plan })],
    })
    const login = client.login

    await expect(plugin.plan()).rejects.toMatchObject({ code: 'signed-out' })
    await expect(login.plan()).rejects.toMatchObject({ code: 'signed-out' })
    expect(await login.read()).toBe(undefined)
    await expect(login.plan()).rejects.toMatchObject({ code: 'signed-out' })
    await expect(Replay.verify()).rejects.toThrow('the refresh token is not the newest')
  })

  test('a refused refresh keeps the login once another process holds the lock', async () => {
    const { home } = await directories()
    const server = await Replay.start({
      fixture: 'anthropic/hello.json',
      issuer: true,
      mode: 'script',
    })
    await Fs.mkdir(home)
    const file = Path.join(home, 'claude.json')
    const saved =
      '{"version":1,"access_token":"access-0","refresh_token":"refresh-0","expires_at_ms":0,' +
      '"account_id":null}'
    await Fs.writeFile(file, saved)
    // A waiter broke the lock and redeemed the token, whose successor it is about to save.
    const tokenUrl = await forwardingIssuer(`${server.url}/v1/oauth/token`, {
      before: () => Fs.writeFile(Path.join(home, 'claude.node-lock'), 'another-owner'),
    })
    const login = Login.create({ home, issuer: 'claude', tokenUrl })

    await expect(login.plan()).rejects.toMatchObject({ code: 'signed-out' })
    expect(await Fs.readFile(file, 'utf8')).toBe(saved)
    await expect(Replay.verify()).rejects.toThrow('the refresh token is not the newest')
  })

  test('a refresh the issuer never answers ends within 20 s, keeps the login, and unlocks', async () => {
    const { home } = await directories()
    // An issuer that takes the request and never answers it. Node 24's fetch may open an idle
    // socket after the abort, so the test counts requests, not sockets.
    const requests: string[] = []
    const sockets = new Set<Net.Socket>()
    const issuer = Http.createServer((request) => requests.push(`${request.method} ${request.url}`))
    issuer.on('connection', (socket) => sockets.add(socket))
    await new Promise<void>((resolve) => issuer.listen(0, '127.0.0.1', resolve))
    onTestFinished(async () => {
      for (const socket of sockets) socket.destroy()
      await new Promise((resolve) => issuer.close(resolve))
    })
    const address = issuer.address() as Net.AddressInfo
    const saved =
      '{"version":1,"access_token":"access-0","refresh_token":"refresh-0","expires_at_ms":0,' +
      '"account_id":null}'
    await Fs.mkdir(home)
    await Fs.writeFile(Path.join(home, 'claude.json'), saved)
    const login = Login.create({
      home,
      issuer: 'claude',
      tokenUrl: `http://127.0.0.1:${address.port}/v1/oauth/token`,
    })

    const start = Date.now()
    await expect(login.plan()).rejects.toMatchObject({ code: 'issuer-unreachable' })
    const elapsed = Date.now() - start

    expect(elapsed).toBeGreaterThanOrEqual(19_000)
    expect(elapsed).toBeLessThan(29_000)
    expect(requests).toStrictEqual(['POST /v1/oauth/token'])
    expect(await Fs.readFile(Path.join(home, 'claude.json'), 'utf8')).toBe(saved)
    expect(await Fs.readdir(home)).toStrictEqual(['claude.json'])
  }, 40_000)

  test('a ChatGPT refresh keeps its account', async () => {
    const { home, record } = await directories()
    const server = await Replay.start({
      fixture: 'zeptos/codex-ping.json',
      issuer: true,
      mode: 'script',
      record,
    })
    await Fs.mkdir(home)
    await Fs.writeFile(
      Path.join(home, 'chatgpt.json'),
      '{"version":1,"access_token":"access-1","refresh_token":"refresh-1","expires_at_ms":0,' +
        '"account_id":"acct-1"}',
    )
    const login = Login.create({
      home,
      issuer: 'chatgpt',
      tokenUrl: `${server.url}/v1/oauth/token`,
    })

    expect(await login.plan()).toStrictEqual({ accessToken: 'access-2', accountId: 'acct-1' })
    // The ChatGPT refresh body, written out.
    expect(await tokenRequests(record)).toStrictEqual([
      '{"client_id":"app_EMoamEEZ73f0CkXaXp7hrann","grant_type":"refresh_token",' +
        '"refresh_token":"refresh-1"}',
    ])
  })
})
