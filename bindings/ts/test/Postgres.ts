/**
 * Postgres databases for tests, the Zig store server on one (`examples/server.zig`), and a proxy
 * that counts round trips, drops an answer, or speaks TLS in front of it.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Net from 'node:net'
import * as Readline from 'node:readline'
import * as Tls from 'node:tls'
import * as Pg from 'pg'

/** A fresh database on the `ZEPTOS_POSTGRES_URL` server, dropped after `fn`. */
export async function withDatabase(fn: (database: Database) => Promise<void>): Promise<void> {
  const url = process.env.ZEPTOS_POSTGRES_URL
  if (!url)
    throw new Error(
      'Set ZEPTOS_POSTGRES_URL to a Postgres server the suite may create databases on.',
    )
  const name = `zeptos_${crypto.randomUUID().replaceAll('-', '')}`
  const admin = new Pg.Client({ connectionString: url })
  await admin.connect()
  await admin.query(`CREATE DATABASE ${name}`)
  const pools: Pg.Pool[] = []
  try {
    const database = new URL(url)
    database.pathname = `/${name}`
    await fn({
      pool() {
        const pool = new Pg.Pool({ connectionString: database.href })
        pools.push(pool)
        return pool
      },
      url: database.href,
    })
  } finally {
    await Promise.all(pools.map((pool) => pool.end()))
    await admin.query(`DROP DATABASE ${name}`)
    await admin.end()
  }
}

/** A database of one test. */
export type Database = {
  /** Opens a pool on it, which ends with the test. */
  pool(): Pg.Pool
  /** Its connection string. */
  url: string
}

/** Counts the sessions of the test's own database that wait for a lock. */
export const waiting =
  'SELECT COUNT(*) AS n FROM pg_locks WHERE NOT granted AND database = ' +
  '(SELECT oid FROM pg_database WHERE datname = current_database())'

/** What each session of the Postgres server does, for the report of a test that failed. */
export async function activity(): Promise<string> {
  const admin = new Pg.Client({ connectionString: process.env.ZEPTOS_POSTGRES_URL! })
  await admin.connect()
  try {
    const { rows } = await admin.query(
      'SELECT datname, state, wait_event_type, wait_event, (now() - query_start)::text AS age, ' +
        "left(query, 80) AS query FROM pg_stat_activity WHERE backend_type = 'client backend'",
    )
    return rows.map((row) => JSON.stringify(row)).join('\n')
  } finally {
    await admin.end()
  }
}

/** `fetch`, with a list of the requests that wait for an answer. */
export function calls(): { fetch: typeof fetch; pending(): readonly string[] } {
  const open = new Set<{ at: number; url: string }>()
  return {
    async fetch(input, init) {
      const call = { at: Date.now(), url: String(input) }
      open.add(call)
      try {
        return await fetch(input, init)
      } finally {
        open.delete(call)
      }
    },
    pending: () => [...open].map(({ at, url }) => `${url}, for ${Date.now() - at} ms`),
  }
}

/** A running `examples/server.zig`. */
export type Server = {
  /** Kills the server, and resolves once it exited. */
  kill(): Promise<void>
  /** What it wrote to stderr. */
  stderr(): string
  /** The server's origin. */
  url: string
}

/** The bearer token that every {@link serve}d server takes. */
export const token = 'fixture'

/** Starts the Zig server on `database`, with its model calls sent to `provider`. */
export async function serve(options: serve.Options): Promise<Server> {
  const path = new URL('../../../zig-out/bin/server', import.meta.url).pathname
  const child = ChildProcess.spawn(path, ['0'], {
    env: {
      ...process.env,
      BRAIN_TOKEN: token,
      DATABASE_URL: options.database,
      ZEPTOS_ANTHROPIC_API_KEY: 'sk-replay',
      ZEPTOS_ANTHROPIC_BASE_URL: options.provider ?? 'http://127.0.0.1:9',
    },
    stdio: ['ignore', 'pipe', 'pipe'],
  })
  let stderr = ''
  child.stderr.on('data', (chunk: Buffer) => (stderr += chunk))
  const exit = new Promise<void>((resolve) => child.once('close', () => resolve()))
  const lines = Readline.createInterface({ input: child.stdout })[Symbol.asyncIterator]()
  const first = await lines.next()
  if (first.done) {
    // Its stdout ends before it exits.
    await exit
    throw new Error(`The server exited before it listened: ${stderr}`)
  }
  const { port } = JSON.parse(first.value) as { port: number }
  return {
    async kill() {
      child.kill('SIGKILL')
      await exit
    },
    stderr: () => stderr,
    url: `http://127.0.0.1:${port}`,
  }
}

/** Types of {@link serve}. */
export declare namespace serve {
  type Options = {
    /** The connection string of the database. */
    database: string
    /** The model provider's origin. */
    provider?: string | undefined
  }
}

/** A proxy in front of a Postgres server. */
export type Proxy = {
  close(): Promise<void>
  /** Ends the next connection that commits, after the server's answer and before the client's. */
  loseAnswer(): void
  /** Keeps the answer of the next connection that commits, and leaves the connection open. */
  keepAnswer(): void
  /** How often the client spoke after the server did, over every connection. */
  roundTrips(): number
  /** Each open connection: who spoke last, and how long ago. */
  state(): readonly string[]
  /** The database's connection string through the proxy. */
  url: string
}

/** Starts a proxy in front of `database`. With `tls` it takes only encrypted connections. */
export async function proxy(options: proxy.Options): Promise<Proxy> {
  const { database, tls } = options
  const target = new URL(database)
  const sockets = new Set<Net.Socket>()
  const open = new Map<Net.Socket, { at: number; last: 'client' | 'nobody' | 'server' }>()
  let keeping = false
  let losing = false
  let trips = 0

  function join(near: Net.Socket, first?: Buffer) {
    const far = Net.connect(Number(target.port || 5432), target.hostname)
    let commits = false
    let kept = false
    let clientSpoke = false
    const spoke = (last: 'client' | 'nobody' | 'server') => open.set(near, { at: Date.now(), last })
    spoke('nobody')
    for (const socket of [near, far]) {
      sockets.add(socket)
      socket.setNoDelay(true)
      socket.on('error', () => {})
    }
    const forward = (chunk: Buffer) => {
      if (!clientSpoke) trips++
      clientSpoke = true
      spoke('client')
      commits = (losing || keeping) && chunk.includes('COMMIT\0')
      far.write(chunk)
    }
    if (first) forward(first)
    near.on('data', forward)
    far.on('data', (chunk: Buffer) => {
      clientSpoke = false
      spoke('server')
      kept ||= commits && keeping
      if (kept) {
        keeping = false
        return
      }
      if (!commits) return near.write(chunk)
      losing = false
      near.destroy()
      far.destroy()
    })
    near.on('close', () => {
      open.delete(near)
      far.destroy()
    })
    far.on('close', () => near.destroy())
  }

  const server = Net.createServer((socket) => {
    if (!tls) return join(socket)
    socket.once('data', (request) => {
      // The client asks for TLS in the clear (SSLRequest) and starts it after the answer.
      if (request.length !== 8 || request.readUInt32BE(4) !== 80877103) return socket.destroy()
      socket.write('S')
      const secure = new Tls.TLSSocket(socket, { ...tls, isServer: true })
      secure.on('error', () => socket.destroy())
      secure.once('data', (first: Buffer) => join(secure, first))
    })
  })
  await new Promise<void>((resolve) => server.listen(0, 'localhost', resolve))
  const url = new URL(database)
  url.hostname = 'localhost'
  url.port = String((server.address() as Net.AddressInfo).port)
  return {
    async close() {
      for (const socket of sockets) socket.destroy()
      await new Promise((resolve) => server.close(resolve))
    },
    keepAnswer() {
      keeping = true
    },
    loseAnswer() {
      losing = true
    },
    roundTrips: () => trips,
    state: () =>
      [...open.values()].map(({ at, last }) => `${last} spoke last, ${Date.now() - at} ms ago`),
    url: url.href,
  }
}

/** Types of {@link proxy}. */
export declare namespace proxy {
  type Options = {
    /** The connection string of the database behind it. */
    database: string
    /** The proxy's certificate and key, in PEM. */
    tls?: { cert: string; key: string } | undefined
  }
}
