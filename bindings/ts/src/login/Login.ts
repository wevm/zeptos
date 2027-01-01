/**
 * Subscription logins for Node: signs in to a Claude or ChatGPT subscription, saves the login
 * where native `zeptos` keeps it, and returns its credentials for each request through `plan`. The
 * flows are native `zeptos`'s (`bindings/zig/host/login.zig`), for the Claude and ChatGPT sign-ins. The file
 * is one login record, so `zeptos` and this module read the same `claude.json` and `chatgpt.json`.
 *
 * Refresh follows `specs/013-login` (G1 to G6), with two differences that the platform forces. A
 * provider's `plan` runs before each request and sees no 401, so `plan` refreshes a login past its
 * deadline, which G2 allows, and a token rejected before its deadline fails its request. Node has
 * no `flock`, so the lock is a `<name>.node-lock` file created exclusively, which `zeptos` also takes
 * after its own `flock`, so Node and `zeptos` processes exclude each other. The lock file names its
 * owner, as `zeptos`'s does (`specs/013-login/README.md`, The lock file). A refresh checks it still
 * owns the lock before it redeems, and writes the temporary file the reply goes into first. A
 * refresh the issuer refuses reads the login again, deletes it only when it still holds the refused
 * token, and adopts a live login another process saved meanwhile.
 * @module
 */
import type * as FsPromises from 'node:fs/promises'
import type * as Http from 'node:http'
import * as Errors from '../Errors.js'
import type { openai } from '../providers/openai.js'

/** Whose subscription: Claude's or ChatGPT's. */
export type Issuer = 'chatgpt' | 'claude'

/** A subscription login saved in a directory. */
export type Login<issuer extends Issuer = Issuer> = {
  /** The directory that holds the login file. */
  readonly home: string
  /** Whose subscription. */
  readonly issuer: issuer
  /**
   * Returns the credentials for one request: a Claude login's access token, or a ChatGPT login's
   * token and account. Pass it as a provider's `plan`. Bound to {@link plan}.
   */
  plan(): Promise<Credentials<issuer>>
  /** Returns the saved login, or `undefined`. Bound to {@link read}. */
  read(): Promise<Saved | undefined>
  /** Signs in and saves the login. Bound to {@link signIn}. */
  signIn(options: signIn.Options): Promise<void>
  /** Deletes the login, then revokes it at the issuer. Bound to {@link signOut}. */
  signOut(): Promise<boolean>
}

/** What a login's `plan` returns: a token for Claude, a token and account for ChatGPT. */
export type Credentials<issuer extends Issuer = Issuer> = issuer extends 'chatgpt'
  ? openai.Credentials
  : string

/** A device code sign-in under way: the page to open and the code to enter there. */
export type DeviceCode = {
  /** The code to enter, such as `K7QX-4M2D`. */
  userCode: string
  /** `<deviceUrl>/codex/device`, the page that takes the code. */
  verificationUrl: string
}

/** A saved login, without its refresh token. */
export type Saved = {
  /** The access token. */
  accessToken: string
  /** The ChatGPT account the token acts for. `undefined` for Claude. */
  accountId: string | undefined
  /** When the access token expires, in milliseconds since the epoch. */
  expiresAt: number
}

/** The longest wait for another process's refresh, in milliseconds, as `zeptos`'s `lock_wait_ms`. */
const lockWait = 30_000

/**
 * The age of a lock file's stamp past which a waiter breaks the lock, in milliseconds, as `zeptos`'s
 * `stale_ms`: an issuer call, which the holder stamps before, plus 5,000 ms of slack.
 */
const staleAge = 25_000

/**
 * A lock waiter's first and longest poll interval, in milliseconds, as `zeptos`'s `poll_first_ms` and
 * `poll_max_ms`. Each wait is a random share, from half to all, of an interval that doubles.
 */
const pollFirst = 20
const pollMax = 640

/** The bytes a saved login takes at most, as `zeptos`'s `record_bytes`. */
const recordBytes = 8192

/** The age past which a temporary file belongs to no live holder, in milliseconds. */
const leftoverAge = 10 * 60_000

/**
 * The longest an issuer call takes, from sending to the end of its answer, in milliseconds, as
 * `zeptos`'s `issuer_wait_ms`. It stays below `lockWait`, so a stalled refresh ends before a waiting
 * process gives up.
 */
const issuerWait = 20_000

/** A token must outlive the refresh margin, 5 minutes, when a sign-in returns it. */
const refreshMargin = 5 * 60_000

/** The deadline of a ChatGPT token that names none, the largest the record holds exactly. */
const noDeadline = Number.MAX_SAFE_INTEGER

/**
 * How often a busy callback port is tried, and how long apart in milliseconds, as Codex CLI's
 * `bind_server`.
 */
const bindAttempts = 10
const bindRetry = 200

/** The longest a device code sign-in waits for the user, as Codex CLI's `poll_for_token`. */
const deviceWait = 15 * 60_000

/** The longest callback request target or pasted text. */
const maxCallbackBytes = 16 << 10

/** The issuers. */
const issuers = {
  chatgpt: {
    authorizeUrl: 'https://auth.openai.com/oauth/authorize',
    callbackPath: '/auth/callback',
    clientId: 'app_EMoamEEZ73f0CkXaXp7hrann',
    deviceUrl: 'https://auth.openai.com',
    file: 'chatgpt.json',
    loginScope: 'openid profile email offline_access api.connectors.read api.connectors.invoke',
    manualRedirect: '',
    ports: [1455, 1457],
    scope: '',
    tokenUrl: 'https://auth.openai.com/oauth/token',
  },
  claude: {
    authorizeUrl: 'https://claude.com/cai/oauth/authorize',
    callbackPath: '/callback',
    clientId: '9d1c250a-e61b-44d9-88ed-5944d1962f5e',
    deviceUrl: '',
    file: 'claude.json',
    loginScope:
      'org:create_api_key user:profile user:inference user:sessions:claude_code ' +
      'user:mcp_servers user:file_upload user:plugins',
    manualRedirect: 'https://platform.claude.com/oauth/code/callback',
    ports: [0],
    scope:
      'user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload ' +
      'user:plugins',
    tokenUrl: 'https://platform.claude.com/v1/oauth/token',
  },
} as const

/** The callback pages, naming no application. */
const pages = {
  chatgpt: {
    failed: 'ChatGPT login failed. Return to the terminal for details.',
    signedIn: 'ChatGPT login completed. You can close this window.',
  },
  claude: {
    failed:
      '<!doctype html><title>Claude</title><p>Claude sign-in failed. Return to the application ' +
      'for details.</p>',
    signedIn:
      '<!doctype html><title>Claude</title><p>Signed in to Claude. You can close this tab and ' +
      'return to the application.</p>',
  },
} as const

/**
 * Returns a {@link Login} for the subscription `issuer` names, saved in `home`. Reads nothing
 * until a member runs. Needs Node, for its filesystem and the sign-in's loopback listener. The
 * `login()` plugin of `zeptos/plugins` puts one on the client as `client.login`.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { Login } from 'zeptos/login'
 * import { anthropic } from 'zeptos/providers'
 *
 * const login = Login.create({ issuer: 'claude' })
 * const client = Client.create({ providers: [anthropic({ plan: login.plan })] })
 * ```
 */
export function create<const issuer extends Issuer>(
  options: create.Options<issuer>,
): Login<issuer> {
  const os = process.getBuiltinModule('node:os')
  const path = process.getBuiltinModule('node:path')
  const defaults = issuers[options.issuer as Issuer]
  const login: Internal<issuer> = {
    authorizeUrl: options.authorizeUrl ?? defaults.authorizeUrl,
    deviceUrl: options.deviceUrl ?? defaults.deviceUrl,
    home: options.home ?? path.join(os.homedir(), '.zeptos'),
    issuer: options.issuer,
    plan: () => plan(login),
    read: () => read(login),
    signIn: (signInOptions) => signIn(login, signInOptions),
    signOut: () => signOut(login),
    tokenUrl: options.tokenUrl ?? defaults.tokenUrl,
  }
  return login
}

/** Types of {@link create}. */
export declare namespace create {
  type Options<issuer extends Issuer = Issuer> = {
    /** The issuer's authorization endpoint, such as a test issuer's. @default the issuer's own */
    authorizeUrl?: string | undefined
    /**
     * The issuer's origin for a device code sign-in, such as a test issuer's. ChatGPT only.
     * @default 'https://auth.openai.com'
     */
    deviceUrl?: string | undefined
    /** The directory that holds `claude.json` or `chatgpt.json`. @default '$HOME/.zeptos' */
    home?: string | undefined
    /** Whose subscription. */
    issuer: issuer
    /**
     * The issuer's token endpoint, which redeems codes and refresh tokens.
     * @default the issuer's own
     */
    tokenUrl?: string | undefined
  }
}

/**
 * Returns the credentials for one request. A login past its deadline is refreshed first, under
 * the login's lock: a live login another process saved is adopted, and otherwise the refresh
 * token is redeemed and the new login saved. Throws {@link LoginError} with `signed-out` when no
 * login is saved or the issuer refused its refresh token, which deletes it.
 *
 * @example
 * ```ts
 * import { Login } from 'zeptos/login'
 * import { openai } from 'zeptos/providers'
 *
 * const login = Login.create({ issuer: 'chatgpt' })
 * const provider = openai({ plan: () => Login.plan(login) })
 * ```
 */
export async function plan<issuer extends Issuer>(
  login: Login<issuer>,
): Promise<Credentials<issuer>> {
  const internal = login as Internal<issuer>
  const saved = await load(internal)
  if (!saved) throw new LoginError({ code: 'signed-out' })
  if (saved.expires_at_ms > Date.now()) return credentials(internal, saved)
  return credentials(internal, await refresh(internal, saved.access_token))
}

/**
 * Returns the saved login, or `undefined` when none is saved. Throws {@link LoginError} with
 * `invalid-login` when the file is not a login record.
 *
 * @example
 * ```ts
 * import { Login } from 'zeptos/login'
 *
 * const saved = await Login.read(Login.create({ issuer: 'claude' }))
 * ```
 */
export async function read(login: Login): Promise<Saved | undefined> {
  const saved = await load(login as Internal)
  if (!saved) return undefined
  return {
    accessToken: saved.access_token,
    accountId: saved.account_id ?? undefined,
    expiresAt: saved.expires_at_ms,
  }
}

/**
 * Signs in with PKCE and saves the login with mode 0600. `open` receives the authorization
 * URL for the user to visit. The code then arrives at a loopback listener, on any free port for
 * Claude and on port 1455, else 1457, for ChatGPT, or for Claude from `code`, which returns the
 * `code#state` text the issuer's page shows. When another sign-in holds port 1455, it receives
 * Codex CLI's `GET /cancel` and the port is tried 10 times, 200 ms apart, before 1457. With
 * `device`, a ChatGPT sign-in takes a device code instead and needs no port: `device` receives the
 * page and the code to enter there, and the sign-in waits up to 15 minutes for the user, as
 * `codex login --device-auth` does. Throws {@link LoginError} with `invalid-callback`
 * for a redirect or text that carries no code for this sign-in, `refused` when the issuer refuses
 * the code, and `issuer-unreachable` for any other answer.
 *
 * @example
 * ```ts
 * import { Login } from 'zeptos/login'
 *
 * const login = Login.create({ issuer: 'claude' })
 * await login.signIn({ open: (url) => console.log(`Visit ${url}`) })
 * ```
 */
export async function signIn(login: Login, options: signIn.Options): Promise<void> {
  const internal = login as Internal
  const fs = process.getBuiltinModule('node:fs/promises')
  const issuer = issuers[internal.issuer]
  if (options.code && internal.issuer === 'chatgpt')
    throw new LoginError({ code: 'invalid-callback' })
  if (options.device && internal.issuer !== 'chatgpt')
    throw new LoginError({ code: 'invalid-callback' })
  await fs.mkdir(internal.home, { recursive: true })
  if (options.device) return signInDevice(internal, options.device)

  const verifier = secret()
  const state = secret()
  const challenge = base64url(
    new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(verifier))),
  )

  if (options.code) {
    const redirect = issuer.manualRedirect
    await options.open(authorizationUrl(internal, { challenge, redirect, state }))
    const code = parseCallback(await options.code(), { redirect, state })
    return finish(internal, { code, redirect, state, verifier })
  }

  const http = process.getBuiltinModule('node:http')
  const server = http.createServer()
  const port = await listen(server, issuer.ports)
  const origin = `http://localhost:${port}`
  const redirect = `${origin}${issuer.callbackPath}`
  try {
    const signedIn = new Promise<void>((resolve, reject) => {
      server.on('request', (request, response) => {
        const target = request.url ?? ''
        if (request.method !== 'GET' || target.split('?')[0] !== issuer.callbackPath) {
          response.writeHead(404, { 'content-type': 'text/html; charset=utf-8' }).end()
          return
        }
        const done = (async () => {
          if (target.length > maxCallbackBytes) throw new LoginError({ code: 'invalid-callback' })
          const code = parseCallback(origin + target, { redirect, state })
          return finish(internal, { code, redirect, state, verifier })
        })()
        done.then(
          () => {
            answer(response, { issuer: internal.issuer, ok: true })
            resolve()
          },
          (error: unknown) => {
            answer(response, { issuer: internal.issuer, ok: false })
            reject(error)
          },
        )
      })
    })
    // The redirect can fail the sign-in before `open` returns.
    signedIn.catch(() => undefined)
    await options.open(authorizationUrl(internal, { challenge, redirect, state }))
    await signedIn
  } finally {
    server.closeAllConnections()
    await new Promise((resolve) => server.close(resolve))
  }
}

/** Types of {@link signIn}. */
export declare namespace signIn {
  type Options = {
    /**
     * Returns the `code#state` text the issuer's page shows, for a sign-in on a machine whose
     * browser cannot reach the loopback listener. Claude only.
     */
    code?: (() => string | Promise<string>) | undefined
    /**
     * Shows the device code page and the code to enter there, and signs in without a loopback
     * listener, in place of `open`. ChatGPT only.
     */
    device?: ((code: DeviceCode) => void | Promise<void>) | undefined
    /** Shows the authorization URL to the user, such as by printing it or opening a browser. */
    open: (url: string) => void | Promise<void>
  }
}

/**
 * Deletes the saved login under its lock, then revokes a Claude login's refresh token at
 * `<tokenUrl>/revoke` and ignores the answer. A ChatGPT login is only
 * deleted. Returns whether a login was saved.
 *
 * @example
 * ```ts
 * import { Login } from 'zeptos/login'
 *
 * await Login.signOut(Login.create({ issuer: 'claude' }))
 * ```
 */
export async function signOut(login: Login): Promise<boolean> {
  const internal = login as Internal
  const fs = process.getBuiltinModule('node:fs/promises')
  const path = process.getBuiltinModule('node:path')
  const file = path.join(internal.home, issuers[internal.issuer].file)
  const saved = await locked(internal, async (owner) => {
    const saved = await load(internal).catch(() => undefined)
    // A refresh that slept past its lease then has nothing to save. The next owner may be about to
    // save one, which would undo a sign-out that lost the lock itself.
    if (!(await deleteOthers(internal, { owner }))) throw new LoginError({ code: 'lock-timeout' })
    const existed = await fs.rm(file).then(
      () => true,
      () => false,
    )
    await settle(internal.home)
    return { existed, saved }
  })
  if (saved.saved?.refresh_token && internal.issuer === 'claude') {
    // The revoke body, in a fixed field order.
    const body = JSON.stringify({
      token: saved.saved.refresh_token,
      token_type_hint: 'refresh_token',
      client_id: issuers.claude.clientId,
    })
    const url = `${internal.tokenUrl.replace(/\/+$/, '')}/revoke`
    await post(url, { body, contentType: 'application/json' }).catch(() => undefined)
  }
  return saved.existed
}

/** A login's failure, with a typed `code`. */
export class LoginError extends Errors.BaseError {
  /**
   * `signed-out`: no login, or the issuer refused its refresh token. `issuer-unreachable`: the
   * issuer could not be reached, did not answer within 20 s, or answered something else, and the
   * login stays. `lock-timeout`: another process held the lock for 30 s, or broke it before the
   * refresh. `invalid-login`: the file is not a login record.
   * `invalid-callback`: the redirect or pasted text carried no code for this sign-in. `refused`:
   * the issuer refused the code. `callback-unavailable`: no callback port was free.
   */
  code: LoginError.Code

  override name = 'Login.LoginError'

  constructor(options: { code: LoginError.Code }) {
    super(`The login failed: ${options.code}.`)
    this.code = options.code
  }
}

/** Types of {@link LoginError}. */
export declare namespace LoginError {
  type Code =
    | 'callback-unavailable'
    | 'invalid-callback'
    | 'invalid-login'
    | 'issuer-unreachable'
    | 'lock-timeout'
    | 'refused'
    | 'signed-out'
}

/** A login with the endpoints `create` resolved. */
/** The holder of a login's lock: the lock file's path and the token it wrote there. */
type Owner = { path: string; token: string }

type Internal<issuer extends Issuer = Issuer> = Login<issuer> & {
  authorizeUrl: string
  deviceUrl: string
  tokenUrl: string
}

/** The login record, as `zeptos` saves it. */
type Record = {
  access_token: string
  account_id: string | null
  expires_at_ms: number
  refresh_token: string
  version: 1
}

function credentials<issuer extends Issuer>(
  login: Internal<issuer>,
  saved: Record,
): Credentials<issuer> {
  if (login.issuer === 'chatgpt')
    return {
      accessToken: saved.access_token,
      accountId: saved.account_id ?? '',
    } as Credentials<issuer>
  return saved.access_token as Credentials<issuer>
}

/** The saved login, or `undefined`. A file that is not a login record throws `invalid-login`. */
async function load(login: Internal): Promise<Record | undefined> {
  const fs = process.getBuiltinModule('node:fs/promises')
  const path = process.getBuiltinModule('node:path')
  const text = await fs
    .readFile(path.join(login.home, issuers[login.issuer].file), 'utf8')
    .catch((error: NodeJS.ErrnoException) => {
      if (error.code === 'ENOENT') return undefined
      throw new LoginError({ code: 'invalid-login' })
    })
  if (text === undefined) return undefined
  const value = (() => {
    try {
      return JSON.parse(text) as Partial<Record> | null
    } catch {
      return null
    }
  })()
  if (value?.version !== 1 || typeof value.access_token !== 'string' || !value.access_token)
    throw new LoginError({ code: 'invalid-login' })
  return {
    access_token: value.access_token,
    account_id: typeof value.account_id === 'string' ? value.account_id : null,
    expires_at_ms: typeof value.expires_at_ms === 'number' ? value.expires_at_ms : 0,
    refresh_token: typeof value.refresh_token === 'string' ? value.refresh_token : '',
    version: 1,
  }
}

/**
 * Saves `record` with mode 0600 through a temporary file of the lock's `owner` and a rename, with
 * fields in the order `version`, `access_token`, `refresh_token`, `expires_at_ms`, `account_id`.
 */
async function save(
  login: Internal,
  options: { owner: Owner; record: Omit<Record, 'version'> },
): Promise<Record> {
  const { owner, record } = options
  const reserved = await reserve(login, owner)
  const saved = await commit(login, { lost: 'fail', owner, record, reserved })
  // A first sign-in made the home itself.
  await settle(process.getBuiltinModule('node:path').dirname(login.home))
  return saved
}

/**
 * A temporary file, `<name>.<token>.tmp`. A holder that slept past its lease may still write one
 * while the lock's next holder writes another, so no two holders share a file.
 */
type Reserved = { handle: FsPromises.FileHandle; path: string }

/**
 * Creates a file with mode 0600, filled with `recordBytes` spaces and synced, so a later
 * {@link commit} overwrites blocks the file already holds. Deletes what holders that died left
 * behind.
 */
async function reserve(login: Internal, owner: Owner): Promise<Reserved> {
  const fs = process.getBuiltinModule('node:fs/promises')
  await sweep(login).catch(() => undefined)
  const path = `${filePath(login)}.${owner.token}.tmp`
  const reserved: Reserved = { handle: await fs.open(path, 'w', 0o600), path }
  try {
    await reserved.handle.write(Buffer.alloc(recordBytes, ' '), 0, recordBytes, 0)
    await reserved.handle.sync()
    return reserved
  } catch (error) {
    await discard(reserved)
    throw error
  }
}

/** Deletes the login's temporary files that are older than `leftoverAge`. */
async function sweep(login: Internal): Promise<void> {
  const fs = process.getBuiltinModule('node:fs/promises')
  for (const file of await temporaries(login)) {
    const stat = await fs.stat(file).catch(() => undefined)
    if (stat && Date.now() - stat.mtimeMs > leftoverAge) await fs.rm(file, { force: true })
  }
}

/**
 * Deletes every temporary file of the login but `mine`, for the lock's `owner`. Resolves whether
 * it still holds the lock then. The files are listed before the check of the lock. The next owner
 * creates its file after it took the lock, so a holder that sleeps anywhere in here never deletes
 * that file.
 */
async function deleteOthers(
  login: Internal,
  options: { mine?: string | undefined; owner: Owner },
): Promise<boolean> {
  const { mine, owner } = options
  const fs = process.getBuiltinModule('node:fs/promises')
  const files = await temporaries(login).catch(() => [])
  if (!(await owns(owner, { stamp: true }))) return false
  for (const file of files)
    if (file !== mine) await fs.rm(file, { force: true }).catch(() => undefined)
  return owns(owner, { stamp: true })
}

/** The paths of the login's temporary files. */
async function temporaries(login: Internal): Promise<readonly string[]> {
  const fs = process.getBuiltinModule('node:fs/promises')
  const path = process.getBuiltinModule('node:path')
  const name = issuers[login.issuer].file
  const entries = await fs.readdir(login.home)
  return entries
    .filter((entry) => entry.startsWith(name) && entry.endsWith('.tmp'))
    .map((entry) => path.join(login.home, entry))
}

/**
 * Writes `record` into the reserved file, syncs it, and renames it over the login. An earlier
 * holder that wakes later finds its own temporary file gone, so it cannot rename an older login
 * over this one. A holder that lost the lock itself fails when `lost` is `fail`, as for a sign-in,
 * and leaves the login to the lock's next owner. With `save` it still renames its file, since no
 * other process can learn the login it redeemed.
 */
async function commit(
  login: Internal,
  options: {
    lost: 'fail' | 'save'
    owner: Owner
    record: Omit<Record, 'version'>
    reserved: Reserved
  },
): Promise<Record> {
  const fs = process.getBuiltinModule('node:fs/promises')
  const { lost, owner, record, reserved } = options
  const saved: Record = {
    version: 1,
    access_token: record.access_token,
    refresh_token: record.refresh_token,
    expires_at_ms: record.expires_at_ms,
    account_id: record.account_id,
  }
  const bytes = Buffer.from(JSON.stringify(saved))
  try {
    await reserved.handle.write(bytes, 0, bytes.length, 0)
    await reserved.handle.truncate(bytes.length)
    await reserved.handle.sync()
    if (!(await deleteOthers(login, { mine: reserved.path, owner })) && lost === 'fail')
      throw new LoginError({ code: 'lock-timeout' })
    await fs.rename(reserved.path, filePath(login))
  } catch (error) {
    await discard(reserved)
    throw error
  }
  await reserved.handle.close()
  await settle(login.home)
  return saved
}

/**
 * Syncs a directory, so a power loss takes back no rename or deletion in it. Every process already
 * sees the change, so a system that refuses the sync fails nothing.
 */
async function settle(directory: string): Promise<void> {
  const fs = process.getBuiltinModule('node:fs/promises')
  const handle = await fs.open(directory, 'r').catch(() => undefined)
  if (!handle) return
  await handle.sync().catch(() => undefined)
  await handle.close()
}

/** Closes a reserved file and deletes it. */
async function discard(reserved: Reserved): Promise<void> {
  const fs = process.getBuiltinModule('node:fs/promises')
  await reserved.handle.close().catch(() => undefined)
  await fs.rm(reserved.path, { force: true })
}

/** The login file's path. */
function filePath(login: Internal): string {
  return process.getBuiltinModule('node:path').join(login.home, issuers[login.issuer].file)
}

/**
 * Runs `fn` holding the login's lock, a `<name>.node-lock` file created exclusively and holding
 * the owner's random token, which `zeptos` takes too. A waiter polls with jittered backoff for at most
 * 30 s, and breaks a lock whose stamp is older than 25 s, which a process that died or stopped
 * left. The lock file goes at the end only while it still holds the owner's token.
 */
async function locked<value>(
  login: Internal,
  fn: (owner: Owner) => Promise<value>,
): Promise<value> {
  const fs = process.getBuiltinModule('node:fs/promises')
  const path = process.getBuiltinModule('node:path')
  const owner: Owner = {
    // `claude.node-lock` for `claude.json`, the name `zeptos` takes after its `flock`.
    path: path.join(login.home, `${issuers[login.issuer].file.replace(/\.json$/, '')}.node-lock`),
    token: Buffer.from(crypto.getRandomValues(new Uint8Array(16))).toString('hex'),
  }
  const start = Date.now()
  let interval = pollFirst
  for (;;) {
    const taken = await fs.open(owner.path, 'wx', 0o600).then(
      async (handle) => {
        await handle.writeFile(owner.token).finally(() => handle.close())
        return true
      },
      async (error: NodeJS.ErrnoException) => {
        if (error.code !== 'EEXIST') throw new LoginError({ code: 'lock-timeout' })
        await breakStale(owner)
        return false
      },
    )
    if (taken) break
    if (Date.now() - start >= lockWait) throw new LoginError({ code: 'lock-timeout' })
    const half = interval / 2
    const wait = half + (crypto.getRandomValues(new Uint32Array(1))[0]! % (half + 1))
    await new Promise((resolve) => setTimeout(resolve, wait))
    interval = Math.min(interval * 2, pollMax)
  }
  try {
    return await fn(owner)
  } finally {
    if (await owns(owner, { stamp: false })) await remove(owner, { which: 'mine' })
  }
}

/** Removes the lock file when its stamp is older than `staleAge`. */
async function breakStale(owner: Owner): Promise<void> {
  const fs = process.getBuiltinModule('node:fs/promises')
  const stat = await fs.stat(owner.path).catch(() => undefined)
  if (stat && Date.now() - stat.mtimeMs > staleAge) await remove(owner, { which: 'stale' })
}

/**
 * Removes the lock file while it is `which`: a stale lock, or the owner's own. Another process may
 * have replaced the file since the caller looked, so it is renamed to a name of the caller's own
 * and looked at again. A lock that is not `which` is linked back, and its holder finds it gone or
 * another's when it checks before redeeming.
 */
async function remove(owner: Owner, options: { which: 'mine' | 'stale' }): Promise<void> {
  const fs = process.getBuiltinModule('node:fs/promises')
  const aside = `${owner.path}.${owner.token}`
  const renamed = await fs.rename(owner.path, aside).then(
    () => true,
    () => false,
  )
  if (!renamed) return
  const back = await (async () => {
    if (options.which === 'mine')
      return (await fs.readFile(aside, 'utf8').catch(() => '')) !== owner.token
    const moved = await fs.stat(aside).catch(() => undefined)
    return moved !== undefined && Date.now() - moved.mtimeMs <= staleAge
  })()
  if (back) await fs.link(aside, owner.path).catch(() => undefined)
  await fs.rm(aside, { force: true })
}

/**
 * Whether the lock file still holds the owner's token. With `stamp` it writes the token again,
 * which moves the file's `mtime`, so no waiter finds a live holder stale. A holder back from a
 * sleep of `issuerWait` or more has lost the lock even with its token there, since a waiter may
 * have found it stale and be about to move it.
 */
async function owns(owner: Owner, options: { stamp: boolean }): Promise<boolean> {
  const fs = process.getBuiltinModule('node:fs/promises')
  const handle = await fs.open(owner.path, 'r+').catch(() => undefined)
  if (!handle) return false
  try {
    const buffer = Buffer.alloc(owner.token.length + 1)
    const read = await handle.read(buffer, 0, buffer.length, 0)
    if (buffer.subarray(0, read.bytesRead).toString() !== owner.token) return false
    if (options.stamp) {
      const stat = await handle.stat()
      if (Date.now() - stat.mtimeMs >= issuerWait) return false
      await handle.write(owner.token, 0)
    }
    return true
  } catch {
    return false
  } finally {
    await handle.close()
  }
}

/**
 * Refreshes a login whose token `held` is past its deadline, under the lock (G1 to G6): a live
 * login saved since is adopted, and otherwise its refresh token is redeemed. A refusal reads the
 * login again and deletes it only when it still holds the refused token. A save that fails after
 * the issuer answered, or that a sign-in, a sign-out, or another refresh overtook, still returns
 * the new login, which then lives only in this call.
 */
async function refresh(login: Internal, held: string): Promise<Record> {
  return locked(login, async (owner) => {
    const saved = await load(login)
    if (!saved) throw new LoginError({ code: 'signed-out' })
    if (saved.access_token !== held && saved.expires_at_ms > Date.now()) return saved
    // The file comes before the check, so a sign-out during a sleep between the two either deletes
    // the file or fails the check.
    const reserved = await reserve(login, owner).catch(() => {
      throw new LoginError({ code: 'issuer-unreachable' })
    })
    // G6: a holder whose lock a waiter broke never reaches the issuer.
    if (!(await owns(owner, { stamp: true }))) {
      await discard(reserved)
      throw new LoginError({ code: 'lock-timeout' })
    }
    const redeemed = await redeem(login, saved).catch(async (error: unknown) => {
      await discard(reserved)
      throw error
    })
    if (redeemed !== 'refused')
      return commit(login, { lost: 'save', owner, record: redeemed, reserved }).catch(() => ({
        ...redeemed,
        version: 1 as const,
      }))
    await discard(reserved)
    const now = await load(login).catch(() => undefined)
    if (!now) throw new LoginError({ code: 'signed-out' })
    if (now.access_token === saved.access_token) {
      // G4: a holder whose lock a waiter broke leaves the login to the lock's owner, which may be
      // about to save the token's successor.
      if (await owns(owner, { stamp: false }))
        await process.getBuiltinModule('node:fs/promises').rm(filePath(login), { force: true })
      throw new LoginError({ code: 'signed-out' })
    }
    if (now.expires_at_ms > Date.now()) return now
    throw new LoginError({ code: 'signed-out' })
  })
}

/**
 * Redeems the refresh token of `saved`. A 400 or 401 refuses Claude's request. ChatGPT's request
 * reads the answer as `redeemChatGpt` in `bindings/zig/host/login.zig` states.
 */
async function redeem(
  login: Internal,
  saved: Record,
): Promise<Omit<Record, 'version'> | 'refused'> {
  if (login.issuer === 'chatgpt') {
    const answer = await post(login.tokenUrl, {
      body: JSON.stringify({
        client_id: issuers.chatgpt.clientId,
        grant_type: 'refresh_token',
        refresh_token: saved.refresh_token,
      }),
      contentType: 'application/json',
    })
    if (answer.status < 200 || answer.status > 299) {
      if (answer.status === 401) return 'refused'
      const codes = [
        'refresh_token_expired',
        'refresh_token_reused',
        'refresh_token_invalidated',
        'invalid_grant',
      ]
      if (codes.some((code) => answer.body.includes(`"${code}"`))) return 'refused'
      throw new LoginError({ code: 'issuer-unreachable' })
    }
    const tokens = parse<{
      access_token?: unknown
      expires_in?: unknown
      id_token?: unknown
      refresh_token?: unknown
    }>(answer.body)
    if (typeof tokens.access_token !== 'string' || !tokens.access_token)
      throw new LoginError({ code: 'issuer-unreachable' })
    if (typeof tokens.id_token === 'string') {
      const account = accountOf(tokens.id_token)
      if (account !== undefined && account !== saved.account_id)
        throw new LoginError({ code: 'issuer-unreachable' })
    }
    return {
      access_token: tokens.access_token,
      account_id: saved.account_id,
      expires_at_ms: chatGptDeadline(tokens.expires_in, tokens.access_token),
      refresh_token:
        typeof tokens.refresh_token === 'string' ? tokens.refresh_token : saved.refresh_token,
    }
  }
  const answer = await post(login.tokenUrl, {
    body: JSON.stringify({
      grant_type: 'refresh_token',
      refresh_token: saved.refresh_token,
      client_id: issuers.claude.clientId,
      scope: issuers.claude.scope,
    }),
    contentType: 'application/json',
  })
  if (answer.status === 400 || answer.status === 401) return 'refused'
  if (answer.status !== 200) throw new LoginError({ code: 'issuer-unreachable' })
  const tokens = parse<{ access_token?: unknown; expires_in?: unknown; refresh_token?: unknown }>(
    answer.body,
  )
  if (
    typeof tokens.access_token !== 'string' ||
    !tokens.access_token ||
    typeof tokens.refresh_token !== 'string' ||
    typeof tokens.expires_in !== 'number' ||
    tokens.expires_in <= 0
  )
    throw new LoginError({ code: 'issuer-unreachable' })
  return {
    access_token: tokens.access_token,
    account_id: null,
    expires_at_ms: Date.now() + tokens.expires_in * 1000,
    refresh_token: tokens.refresh_token,
  }
}

/** Redeems a sign-in's code and saves the login under its lock. */
async function finish(
  login: Internal,
  options: { code: string; redirect: string; state: string; verifier: string },
): Promise<void> {
  const { code, redirect, state, verifier } = options
  if (login.issuer === 'chatgpt') return finishChatGpt(login, { code, redirect, verifier })
  // The code exchange body, in a fixed field order.
  const answer = await post(login.tokenUrl, {
    body: JSON.stringify({
      grant_type: 'authorization_code',
      code,
      redirect_uri: redirect,
      client_id: issuers.claude.clientId,
      code_verifier: verifier,
      state,
    }),
    contentType: 'application/json',
  })
  return saveClaude(login, answer)
}

/**
 * The ChatGPT code exchange, a form body in Codex CLI's field order, and an answer whose
 * `id_token` names the account. A browser and a device code sign-in share it.
 */
async function finishChatGpt(
  login: Internal,
  options: { code: string; redirect: string; verifier: string },
): Promise<void> {
  const { code, redirect, verifier } = options
  // The form body, in a fixed field order.
  const form = new URLSearchParams([
    ['grant_type', 'authorization_code'],
    ['code', code],
    ['redirect_uri', redirect],
    ['client_id', issuers.chatgpt.clientId],
    ['code_verifier', verifier],
  ])
  const answer = await post(login.tokenUrl, {
    body: formEncode(form),
    contentType: 'application/x-www-form-urlencoded',
  })
  if (answer.status === 400 || answer.status === 401) throw new LoginError({ code: 'refused' })
  if (answer.status < 200 || answer.status > 299)
    throw new LoginError({ code: 'issuer-unreachable' })
  const tokens = parse<{
    access_token?: unknown
    expires_in?: unknown
    id_token?: unknown
    refresh_token?: unknown
  }>(answer.body)
  const account = typeof tokens.id_token === 'string' ? accountOf(tokens.id_token) : undefined
  if (
    typeof tokens.access_token !== 'string' ||
    !tokens.access_token ||
    typeof tokens.refresh_token !== 'string' ||
    !account
  )
    throw new LoginError({ code: 'issuer-unreachable' })
  const access = tokens.access_token
  const refreshToken = tokens.refresh_token
  await locked(login, (owner) =>
    save(login, {
      owner,
      record: {
        access_token: access,
        account_id: account,
        expires_at_ms: chatGptDeadline(tokens.expires_in, access),
        refresh_token: refreshToken,
      },
    }),
  )
}

/** Checks a Claude code exchange's answer and saves the login it carries. */
async function saveClaude(
  login: Internal,
  answer: { body: string; status: number },
): Promise<void> {
  if (answer.status === 400 || answer.status === 401) throw new LoginError({ code: 'refused' })
  if (answer.status !== 200) throw new LoginError({ code: 'issuer-unreachable' })
  const tokens = parse<{
    access_token?: unknown
    expires_in?: unknown
    refresh_token?: unknown
    scope?: unknown
    token_type?: unknown
  }>(answer.body)
  // The checks on a token answer.
  const lifetime = typeof tokens.expires_in === 'number' ? tokens.expires_in * 1000 : 0
  const scopes = typeof tokens.scope === 'string' ? tokens.scope.split(' ') : []
  if (
    typeof tokens.access_token !== 'string' ||
    !tokens.access_token ||
    typeof tokens.refresh_token !== 'string' ||
    !tokens.refresh_token ||
    lifetime <= refreshMargin ||
    (tokens.token_type !== undefined &&
      (typeof tokens.token_type !== 'string' || tokens.token_type.toLowerCase() !== 'bearer')) ||
    !scopes.includes('user:profile') ||
    !scopes.includes('user:inference')
  )
    throw new LoginError({ code: 'issuer-unreachable' })
  const access = tokens.access_token
  const refreshToken = tokens.refresh_token
  await locked(login, (owner) =>
    save(login, {
      owner,
      record: {
        access_token: access,
        account_id: null,
        expires_at_ms: Date.now() + lifetime,
        refresh_token: refreshToken,
      },
    }),
  )
}

/**
 * POSTs `body` and reads the answer within `issuerWait`. A network failure or a missed deadline
 * throws `issuer-unreachable`, so a refresh that stalls under the lock releases it.
 */
async function post(url: string, options: { body: string; contentType: string }) {
  const { body, contentType } = options
  const unreachable = () => {
    throw new LoginError({ code: 'issuer-unreachable' })
  }
  const signal = AbortSignal.timeout(issuerWait)
  const response = await fetch(url, {
    body,
    headers: { 'content-type': contentType },
    method: 'POST',
    redirect: 'manual',
    signal,
  }).catch(unreachable)
  return { body: await response.text().catch(unreachable), status: response.status }
}

/** `text` parsed as a JSON object, or a `issuer-unreachable` failure. */
function parse<value>(text: string): value {
  try {
    const value = JSON.parse(text) as unknown
    if (typeof value === 'object' && value !== null) return value as value
  } catch {}
  throw new LoginError({ code: 'issuer-unreachable' })
}

/** When a ChatGPT token expires: `expires_in` from now, else its JWT `exp`, else never. */
function chatGptDeadline(expiresIn: unknown, access: string): number {
  if (typeof expiresIn === 'number') return Date.now() + expiresIn * 1000
  const exp = claims(access)?.exp
  return typeof exp === 'number' ? exp * 1000 : noDeadline
}

/** The ChatGPT account an ID token names under `https://api.openai.com/auth`, or `undefined`. */
function accountOf(token: string): string | undefined {
  const auth = claims(token)?.['https://api.openai.com/auth']
  if (typeof auth !== 'object' || auth === null) return undefined
  const account = (auth as { chatgpt_account_id?: unknown }).chatgpt_account_id
  return typeof account === 'string' ? account : undefined
}

/** The claims of a JWT whose payload is unpadded base64url JSON. */
function claims(token: string): { [key: string]: unknown } | undefined {
  const payload = token.split('.')[1]
  if (!payload || !/^[A-Za-z0-9_-]+$/.test(payload) || payload.length % 4 === 1) return undefined
  try {
    const value = JSON.parse(Buffer.from(payload, 'base64url').toString('utf8')) as unknown
    return typeof value === 'object' && value !== null
      ? (value as { [key: string]: unknown })
      : undefined
  } catch {
    return undefined
  }
}

/** 32 random bytes in unpadded base64url. */
function secret(): string {
  return base64url(crypto.getRandomValues(new Uint8Array(32)))
}

function base64url(bytes: Uint8Array): string {
  return Buffer.from(bytes).toString('base64url')
}

/** The authorization URL: its query pairs in a fixed order. */
function authorizationUrl(
  login: Internal,
  options: { challenge: string; redirect: string; state: string },
): string {
  const { challenge, redirect, state } = options
  const issuer = issuers[login.issuer]
  const pairs: readonly (readonly [string, string])[] =
    login.issuer === 'chatgpt'
      ? [
          ['response_type', 'code'],
          ['client_id', issuer.clientId],
          ['redirect_uri', redirect],
          ['scope', issuer.loginScope],
          ['code_challenge', challenge],
          ['code_challenge_method', 'S256'],
          ['id_token_add_organizations', 'true'],
          ['codex_cli_simplified_flow', 'true'],
          ['state', state],
          ['originator', 'codex_cli_rs'],
        ]
      : [
          ['code', 'true'],
          ['client_id', issuer.clientId],
          ['response_type', 'code'],
          ['redirect_uri', redirect],
          ['scope', issuer.loginScope],
          ['code_challenge', challenge],
          ['code_challenge_method', 'S256'],
          ['state', state],
        ]
  const separator = login.authorizeUrl.includes('?') ? '&' : '?'
  return (
    login.authorizeUrl +
    separator +
    formEncode(new URLSearchParams(pairs.map((pair) => [pair[0], pair[1]])))
  )
}

/**
 * `form` as the `url` crate's `byte_serialize` writes it, which leaves `*` unescaped where
 * `URLSearchParams` escapes it.
 */
function formEncode(form: URLSearchParams): string {
  return form.toString()
}

/**
 * The code in `input`, a redirect to `redirect` or a pasted `code#state`, when it
 * carries `state`.
 */
function parseCallback(input: string, options: { redirect: string; state: string }): string {
  const { redirect, state } = options
  const invalid = () => new LoginError({ code: 'invalid-callback' })
  if (input.length > maxCallbackBytes) throw invalid()
  const text = input.trim()
  const found = (() => {
    if (!text.includes('://')) {
      const hash = text.indexOf('#')
      if (hash < 0) throw invalid()
      return { code: text.slice(0, hash), state: text.slice(hash + 1) }
    }
    const url = URL.parse(text)
    const want = URL.parse(redirect)
    if (
      !url ||
      !want ||
      url.protocol !== want.protocol ||
      url.host !== want.host ||
      url.pathname !== want.pathname ||
      url.hash ||
      url.username ||
      url.password ||
      !url.search
    )
      throw invalid()
    const query = url.searchParams
    if (query.has('error') || query.getAll('code').length > 1 || query.getAll('state').length > 1)
      throw invalid()
    return { code: query.get('code'), state: query.get('state') }
  })()
  const code = found.code
  if (code === null || found.state !== state || !code || code.length > 8192) throw invalid()
  for (const char of code) {
    const point = char.codePointAt(0) ?? 0
    if (point < 0x20 || point === 0x7f) throw invalid()
  }
  return code
}

/**
 * A device code sign-in, as Codex CLI's `device_code_auth`: posts the client id to
 * `deviceauth/usercode`, polls `deviceauth/token` every interval while the issuer answers 403 or
 * 404, and exchanges the code it grants with the verifier it grants.
 */
async function signInDevice(
  login: Internal,
  show: (code: DeviceCode) => void | Promise<void>,
): Promise<void> {
  const base = login.deviceUrl.replace(/\/+$/, '')
  const issued = await post(`${base}/api/accounts/deviceauth/usercode`, {
    body: JSON.stringify({ client_id: issuers.chatgpt.clientId }),
    contentType: 'application/json',
  })
  if (issued.status < 200 || issued.status > 299)
    throw new LoginError({ code: 'issuer-unreachable' })
  // Codex CLI reads `user_code` or `usercode`, and the interval as a string of seconds.
  const device = parse<{
    device_auth_id?: unknown
    interval?: unknown
    user_code?: unknown
    usercode?: unknown
  }>(issued.body)
  const userCode = device.user_code ?? device.usercode
  const id = device.device_auth_id
  if (typeof userCode !== 'string' || !userCode || typeof id !== 'string' || !id)
    throw new LoginError({ code: 'issuer-unreachable' })
  const seconds = Number.parseInt(String(device.interval ?? ''), 10)
  const interval = Math.min(Math.max(Number.isNaN(seconds) ? 5 : seconds, 1), 60) * 1000
  await show({ userCode, verificationUrl: `${base}/codex/device` })

  const body = JSON.stringify({ device_auth_id: id, user_code: userCode })
  const deadline = Date.now() + deviceWait
  while (Date.now() <= deadline) {
    const answer = await post(`${base}/api/accounts/deviceauth/token`, {
      body,
      contentType: 'application/json',
    })
    if (answer.status >= 200 && answer.status <= 299) {
      const granted = parse<{ authorization_code?: unknown; code_verifier?: unknown }>(answer.body)
      if (
        typeof granted.authorization_code !== 'string' ||
        typeof granted.code_verifier !== 'string'
      )
        throw new LoginError({ code: 'issuer-unreachable' })
      return finishChatGpt(login, {
        code: granted.authorization_code,
        redirect: `${base}/deviceauth/callback`,
        verifier: granted.code_verifier,
      })
    }
    // 403 and 404 mean the user has not entered the code yet. Anything else ends it.
    if (answer.status !== 403 && answer.status !== 404) throw new LoginError({ code: 'refused' })
    await new Promise((resolve) => setTimeout(resolve, interval))
  }
  throw new LoginError({ code: 'refused' })
}

/**
 * Listens on loopback at the first free port of `ports`. A port in use is tried `bindAttempts`
 * times, `bindRetry` apart, and the first is asked once to cancel the sign-in that holds it, as
 * Codex CLI's `bind_server` asks a waiting `codex login`.
 */
async function listen(server: Http.Server, ports: readonly number[]): Promise<number> {
  for (const [index, port] of ports.entries()) {
    for (let attempt = 0; attempt < bindAttempts; attempt++) {
      const error = await new Promise<NodeJS.ErrnoException | undefined>((resolve) => {
        server.once('error', resolve)
        server.listen(port, '127.0.0.1', () => resolve(undefined))
      })
      server.removeAllListeners('error')
      if (!error) {
        const address = server.address()
        if (address && typeof address === 'object') return address.port
      }
      if (error?.code !== 'EADDRINUSE') break
      if (attempt === 0 && index === 0) await cancelLogin(port)
      if (attempt + 1 < bindAttempts) await new Promise((resolve) => setTimeout(resolve, bindRetry))
    }
  }
  throw new LoginError({ code: 'callback-unavailable' })
}

/**
 * Sends Codex CLI's `GET /cancel` to the sign-in on `port`, within 2 s, and ignores the answer,
 * since the bind that follows decides whether the port came free.
 */
async function cancelLogin(port: number): Promise<void> {
  await fetch(`http://127.0.0.1:${port}/cancel`, { signal: AbortSignal.timeout(2_000) })
    .then((response) => response.arrayBuffer())
    .catch(() => undefined)
}

/** Writes the callback answer: HTML for Claude, plain text with 400 on failure for ChatGPT. */
function answer(response: Http.ServerResponse, options: { issuer: Issuer; ok: boolean }) {
  const { issuer, ok } = options
  const page = pages[issuer]
  const body = ok ? page.signedIn : page.failed
  const type = issuer === 'chatgpt' ? 'text/plain' : 'text/html'
  response
    .writeHead(issuer === 'chatgpt' && !ok ? 400 : 200, {
      connection: 'close',
      'content-type': `${type}; charset=utf-8`,
    })
    .end(body)
}
