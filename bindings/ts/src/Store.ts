/**
 * Where sessions keep their logs. The contract is two operations, `append` with an expected
 * length and `read` from a position, so an adapter is a few lines over any database (the durable
 * step rule). SQL stores keep canonical logs in one table and tree positions in another.
 * @module
 */
import * as Errors from './Errors.js'
import * as History from './internal/History.js'
import * as Sse from './internal/Sse.js'
import type * as Session from './Session.js'
import * as Transport from './Transport.js'
import { http } from './transports/http.js'

/** The inbox lease a session took before recovery. */
export type Fence = {
  /** The random id of this acquisition, unchanged across renewals. */
  readonly owner: string
  /** The root session's inbox scope. */
  readonly scope: string
}

/** Absolute cursors into the canonical logs at session open. */
export type Recovery = {
  /** The latest checkpoint, or zero without one. */
  journalFrom: number
  /** The event count at open. */
  logLength: number
  /** The first event, last assistant message and last event of a request, in order. */
  request?(requestId: string): readonly string[]
}

/**
 * A store of append-only logs, each named by a scope such as `log/<session>`. Its positional
 * parameters are the contract.
 */
export type Store = {
  /**
   * Appends `rows` to `scope` when its length is `expected`. Throws {@link ConflictError}
   * otherwise, which means another writer committed first. A session whose journal or event log
   * append throws closes, its waits reject with `Session.ClosedError`, and a session created on
   * the same store resumes from what was appended.
   */
  append(scope: string, expected: number, rows: readonly string[]): void | Promise<void>
  /**
   * Checks the latest lease of `fence.scope` in the append transaction. Throws {@link FenceError}
   * if the owner differs, the lease is absent or its deadline is zero.
   */
  appendFenced?(
    scope: string,
    expected: number,
    rows: readonly string[],
    fence: Fence,
  ): void | Promise<void>
  /**
   * Yields the rows of `scope` from position `from`, then each new one as it lands, until
   * `signal` aborts. An empty batch says only that the connection stands. Ends or throws when the
   * connection does. A reader polls a store without it.
   */
  follow?(scope: string, from: number, signal: AbortSignal): AsyncIterable<readonly string[]>
  /**
   * The longest row the store takes. A session refuses a prompt whose files make a longer one,
   * where the append would close the session. @default any length
   */
  maxRowBytes?: number | undefined
  /** Returns at most `limit` rows of `scope` from position `from`. */
  read(scope: string, from: number, limit: number): readonly string[] | Promise<readonly string[]>
  /**
   * Queues a command in session `sessionId`'s inbox, which the server behind the store writes, and
   * resolves its row's position plus one, or `undefined` when the inbox is full. A command sent
   * twice runs once. `after` is how many rows of the inbox the caller read: a prompt whose request
   * already has a message past them resolves that message, so an attempt that lands long after its
   * retry queues nothing. Without `send`, a sender appends the row itself.
   */
  send?(sessionId: string, command: string, after?: number): Promise<number | undefined>
  /**
   * The store as session `sessionId` reaches it, for a store that names the session in each call.
   * The scopes of the session's agents are reached only through it.
   */
  session?(sessionId: string): Store
  /** Seeks to the last checkpoint and optionally supplies indexed reads of prior requests. */
  recovery?(sessionId: string): Recovery
  /** Reads the latest row per node in node order, with the canonical log length. */
  treeSnapshot?(scope: string): TreeSnapshot | Promise<TreeSnapshot>
  /**
   * Resolves once `scope` holds more than `length` rows, and rejects when `signal` aborts. A
   * reader polls a store without it every 100 ms.
   */
  wait?(scope: string, length: number, signal: AbortSignal): Promise<void>
  /** Asks the server behind the store to run `sessionId` when no process holds its lease. */
  wake?(sessionId: string): Promise<void>
}

/** The tree at a committed append position. */
export type TreeSnapshot = {
  /** The length of the full tree log, including superseded rows. */
  count: number
  /** One canonical row per node, in ascending node order. */
  rows: readonly string[]
}

/** Both writes share one transaction path. Only the session supplies a fence. */
function builtIn(store: {
  append(
    scope: string,
    expected: number,
    rows: readonly string[],
    fence?: Fence,
  ): void | Promise<void>
  read: Store['read']
  recovery?: Store['recovery']
  snapshot(scope: string): TreeSnapshot | undefined | Promise<TreeSnapshot | undefined>
  /** Every writer goes through this instance, so an append here wakes each `wait`. */
  sole?: true
}): Store {
  const { read, snapshot } = store
  const waiters = new Set<() => void>()
  const append: typeof store.append = store.sole
    ? (scope, expected, rows, fence) => {
        void store.append(scope, expected, rows, fence)
        for (const wake of waiters) wake()
      }
    : store.append
  return {
    append,
    appendFenced: append,
    read,
    ...(store.recovery && { recovery: store.recovery }),
    ...(store.sole && {
      async wait(scope, length, signal) {
        for (;;) {
          signal.throwIfAborted()
          let done = () => {}
          // Listens before the read, so no append slips between the two.
          const changed = new Promise<void>((resolve) => (done = resolve))
          waiters.add(done)
          signal.addEventListener('abort', done)
          try {
            if ((await read(scope, length, 1)).length) return
            await changed
          } finally {
            waiters.delete(done)
            signal.removeEventListener('abort', done)
          }
        }
      },
    }),
    async treeSnapshot(scope) {
      const indexed = await snapshot(scope)
      if (indexed) return indexed

      // Legacy writers leave the index absent or stale. Read every row without repairing it.
      const latest = new Map<number, string>()
      let count = 0
      const page = 256
      for (;;) {
        const rows = await read(scope, count, page)
        for (const row of rows) latest.set(treeNode(row), row)
        count += rows.length
        if (rows.length < page) break
      }
      return { count, rows: sortedRows(latest) }
    },
  }
}

function treeNode(row: string) {
  const { node } = JSON.parse(row) as { node: number }
  if (!Number.isSafeInteger(node) || node < 0) throw new Errors.BaseError('Invalid tree node.')
  return node
}

function sortedRows(latest: ReadonlyMap<number, string>) {
  return [...latest.keys()].sort((a, b) => a - b).map((node) => latest.get(node)!)
}

/** A gap means a writer skipped the index. Never advance the sentinel across it. */
function positions(rows: readonly string[], options: { expected: number; indexed: unknown }) {
  const { expected, indexed } = options
  const updates = new Map<number, number>()
  if (expected !== 0 && Number(indexed) !== expected) return updates
  for (const [offset, row] of rows.entries()) updates.set(treeNode(row), expected + offset)
  updates.set(-1, expected + rows.length)
  return updates
}

// The inbox writes the lease field first. Messages and answers never change ownership.
const leasePrefix = '{"lease":'

function checkFence(row: unknown, fence: Fence) {
  if (typeof row !== 'string') throw new FenceError()
  const lease = (() => {
    try {
      return JSON.parse(row) as { lease?: unknown; until?: unknown }
    } catch {
      throw new FenceError()
    }
  })()
  if (lease.lease !== fence.owner || typeof lease.until !== 'number' || lease.until <= 0)
    throw new FenceError()
}

/**
 * Returns a {@link Store} over a Durable Object's SQLite storage (`ctx.storage`), with the table
 * of {@link sqlite}. An append runs in one `transactionSync`, which the object's input gate keeps
 * from interleaving with another. Large entries span physical rows in that same transaction.
 *
 * @example
 * ```ts
 * import { DurableObject } from 'cloudflare:workers'
 * import { Client, Store } from 'zeptos'
 *
 * export class Agent extends DurableObject {
 *   client = Client.create({ providers, store: Store.durableObject(this.ctx.storage) })
 * }
 * ```
 */
export function durableObject(storage: durableObject.Storage): Store {
  storage.sql.exec(sql.schema)
  storage.sql.exec(sql.treeSchema)
  storage.sql.exec(sql.checkpoints)
  storage.sql.exec(sql.events)
  storage.sql.exec(
    'CREATE TABLE IF NOT EXISTS zeptos_parts (scope TEXT NOT NULL, position INTEGER NOT NULL, ' +
      'part INTEGER NOT NULL, data TEXT NOT NULL, PRIMARY KEY (scope, position, part)) WITHOUT ROWID',
  )
  // Cloudflare caps a row at 8 MB. Each UTF-16 unit needs at most three UTF-8 bytes.
  const chunk = 2 << 20
  function join(row: string, key: { position: number; scope: string }) {
    if (row.length < chunk) return row
    const parts = storage.sql.exec(
      'SELECT data FROM zeptos_parts WHERE scope = ? AND position = ? ORDER BY part',
      key.scope,
      key.position,
    )
    return row + Array.from(parts.raw(), (part) => String(part[0])).join('')
  }

  return builtIn({
    sole: true,
    append(scope, expected, rows, fence) {
      storage.transactionSync(() => {
        if (fence)
          checkFence(storage.sql.exec(sql.lease, fence.scope).raw().next().value?.[0], fence)
        const actual = Number(storage.sql.exec(sql.length, scope).raw().next().value?.[0])
        if (actual !== expected) throw new ConflictError({ actual, expected, scope })
        for (const [i, row] of rows.entries()) {
          let start = 0
          let part = 0
          do {
            let end = start + chunk
            // Keep both halves of a surrogate pair in the same SQLite string.
            if (row.charCodeAt(end - 1) >>> 10 === 0x36) end++
            const data = row.slice(start, end)
            if (part === 0) storage.sql.exec(sql.insert, scope, expected + i, data)
            else
              storage.sql.exec(
                'INSERT INTO zeptos_parts (scope, position, part, data) VALUES (?, ?, ?, ?)',
                scope,
                expected + i,
                part,
                data,
              )
            start = end
            part++
          } while (start < row.length)
        }
        if (scope.startsWith('tree/')) {
          const indexed = storage.sql.exec(sql.indexed, scope).raw().next().value?.[0]
          for (const [node, position] of positions(rows, { expected, indexed }))
            storage.sql.exec(sql.upsert, scope, node, position)
        }
      })
    },
    read(scope, from, limit) {
      return Array.from(storage.sql.exec(sql.read, scope, from, limit).raw(), (row, i) =>
        join(String(row[0]), { position: from + i, scope }),
      )
    },
    recovery: recovery(
      (statement, ...args) =>
        storage.sql
          .exec(statement, ...args)
          .raw()
          .next().value,
    ),
    snapshot(scope) {
      const result = storage.sql.exec(sql.snapshot, scope, scope).raw()
      let count = 0
      const rows: string[] = []
      for (const row of result) {
        count = Number(row[0])
        rows.push(join(String(row[1]), { position: Number(row[2]), scope }))
      }
      return count ? { count, rows } : undefined
    },
  })
}

/** One scope of a {@link memory} store, whose rows `append` extends in place. */
type Log = { latest?: Map<number, string>; rows: string[] }

/** Types of {@link durableObject}. */
export declare namespace durableObject {
  /** The part of a Durable Object's storage (`ctx.storage`) that the store uses. */
  type Storage = {
    sql: {
      exec(
        sql: string,
        ...params: readonly (number | string)[]
      ): { raw(): IterableIterator<readonly unknown[]> }
    }
    transactionSync<value>(fn: () => value): value
  }
}

/**
 * Returns a {@link Store} from a custom implementation.
 *
 * @example
 * ```ts
 * import { Store } from 'zeptos'
 *
 * const store = Store.from({
 *   append: (scope, expected, rows) => database.append(scope, expected, rows),
 *   read: (scope, from, limit) => database.read(scope, from, limit),
 * })
 * ```
 */
export function from<const store extends Store>(store: store): store {
  return store
}

/**
 * Reads committed root or child events without opening a session or taking its lease.
 * Throws `Session.InvalidOptionError` for an invalid cursor or page size.
 * @example
 * ```ts
 * import { Store } from 'zeptos'
 * const page = await Store.history(store, { sessionId: 's', limit: 10 })
 * ```
 */
export function history(store: Store, options: history.Options): Promise<Session.History> {
  const { after, limit, sessionId } = options
  return History.page(store, { after, limit, sessionId })
}

/** Types of {@link history}. */
export declare namespace history {
  type Options = Session.history.Options & {
    /** The root or child session whose log to read. */
    sessionId: string
  }
}

/**
 * Returns a store in this process's memory, for tests and short-lived agents.
 *
 * @example
 * ```ts
 * import { Client, Store } from 'zeptos'
 *
 * const client = Client.create({ providers, store: Store.memory() })
 * ```
 */
export function memory(): Store {
  const scopes = new Map<string, Log>()

  return builtIn({
    sole: true,
    append(scope, expected, rows, fence) {
      if (fence) {
        const inbox = scopes.get(fence.scope)
        checkFence(
          inbox?.rows.findLast((row) => row.startsWith(leasePrefix)),
          fence,
        )
      }
      const log: Log = scopes.get(scope) ?? { rows: [] }
      const actual = log.rows.length
      if (actual !== expected) throw new ConflictError({ actual, expected, scope })
      const nodes = scope.startsWith('tree/') ? rows.map(treeNode) : undefined
      log.rows.push(...rows)
      if (nodes) {
        log.latest ??= new Map()
        for (const [i, node] of nodes.entries()) log.latest.set(node, rows[i]!)
      }
      scopes.set(scope, log)
    },
    read(scope, from, limit) {
      return (scopes.get(scope)?.rows ?? []).slice(from, from + limit)
    },
    snapshot(scope) {
      const log = scopes.get(scope)
      return { count: log?.rows.length ?? 0, rows: log?.latest ? sortedRows(log.latest) : [] }
    },
  })
}

/**
 * Returns a {@link Store} over a Postgres pool shaped like node-postgres's `Pool`, such as `pg`'s
 * or `@neondatabase/serverless`'s, with the table of {@link sqlite}. The first call creates the
 * table when `to_regclass` does not find it, under a transaction-scoped advisory lock, since
 * concurrent `CREATE TABLE IF NOT EXISTS` can fail on a unique key in Postgres. An append runs in
 * one READ COMMITTED transaction under an advisory lock on its scope, whatever the server's
 * default isolation, so two writers of one scope take turns, and the one that finds the scope
 * longer than it expects throws {@link ConflictError}.
 *
 * @example
 * ```ts
 * import { Client, Store } from 'zeptos'
 * import { Pool } from 'pg'
 *
 * const store = Store.postgres(new Pool({ connectionString: process.env.DATABASE_URL }))
 * const client = Client.create({ providers, store })
 * ```
 */
export function postgres(pool: postgres.Pool): Store {
  let ready: Promise<void> | undefined

  /** Runs `fn` on one client of the pool, which goes back to the pool after. */
  async function using<value>(fn: (client: postgres.Client) => Promise<value>) {
    const client = await pool.connect()
    try {
      return await fn(client)
    } finally {
      client.release()
    }
  }

  function schema() {
    ready ??= using(async (client) => {
      const found = await client.query(
        "SELECT to_regclass('zeptos_rows') IS NOT NULL AND " +
          "to_regclass('zeptos_tree_index') IS NOT NULL AS found",
      )
      if (found.rows[0]?.found === true) return
      await client.query('BEGIN')
      try {
        await client.query("SELECT pg_advisory_xact_lock(hashtext('zeptos_rows'))")
        await client.query(postgresSql.schema)
        await client.query(sql.treeSchema)
        await client.query('COMMIT')
      } catch (error) {
        await client.query('ROLLBACK')
        throw error
      }
    }).catch((error: unknown) => {
      ready = undefined
      throw error
    })
    return ready
  }

  return builtIn({
    async append(scope, expected, rows, fence) {
      await schema()
      await using(async (client) => {
        // Under REPEATABLE READ or SERIALIZABLE the length read sees the snapshot from before the
        // lock, so a writer that waited would insert a duplicate key instead of throwing
        // ConflictError. READ COMMITTED reads what the writer before it committed.
        await client.query('BEGIN ISOLATION LEVEL READ COMMITTED')
        try {
          // Lock the inbox before the target. A renewal or takeover holds this same lock.
          if (fence) {
            await client.query(postgresSql.lock, [fence.scope])
            const lease = await client.query(postgresSql.lease, [fence.scope])
            checkFence(lease.rows[0]?.row, fence)
          }
          await client.query(postgresSql.lock, [scope])
          const result = await client.query(postgresSql.length, [scope])
          const actual = Number(result.rows[0]?.length)
          if (actual !== expected) throw new ConflictError({ actual, expected, scope })
          for (const [i, row] of rows.entries())
            await client.query(postgresSql.insert, [scope, expected + i, row])
          if (scope.startsWith('tree/')) {
            const marker = await client.query(postgresSql.indexed, [scope])
            const indexed = marker.rows[0]?.position
            for (const [node, position] of positions(rows, { expected, indexed }))
              await client.query(postgresSql.upsert, [scope, node, position])
          }
          await client.query('COMMIT')
        } catch (error) {
          await client.query('ROLLBACK')
          throw error
        }
      })
    },
    async read(scope, from, limit) {
      await schema()
      return using(async (client) => {
        const result = await client.query(postgresSql.read, [scope, from, limit])
        return result.rows.map((row) => String(row.row))
      })
    },
    async snapshot(scope) {
      await schema()
      return using(async (client) => {
        const result = await client.query(postgresSql.snapshot, [scope])
        return snapshotRows(result.rows)
      })
    },
  })
}

/** Types of {@link postgres}. */
export declare namespace postgres {
  /** The part of a node-postgres `Pool` that the store uses. */
  type Pool = { connect(): Promise<Client> }
  /** The part of a pooled node-postgres client that the store uses. */
  type Client = {
    query(
      text: string,
      values?: readonly (number | string)[],
    ): Promise<{ rows: readonly Record<string, unknown>[] }>
    release(): void
  }
}

/**
 * Returns a {@link Store} over the HTTP routes of a client with the `server()` plugin, at `url`
 * and under its path. Pass it as a client's `remote`, or as its `store` for a session without a
 * local copy.
 *
 * A call that fails on the way is sent again up to five times with growing, jittered waits. An
 * append whose answer was lost may have landed, so a later conflict reads the rows back, and rows
 * equal to the caller's count as its own. Throws {@link RemoteError} once the server refuses a
 * call or stays away.
 *
 * @example
 * ```ts
 * import { Store } from 'zeptos'
 *
 * const store = Store.remote({
 *   headers: async () => ({ authorization: `Bearer ${await token()}` }),
 *   url: 'https://brain.example.com',
 * })
 * ```
 */
export function remote(options: remote.Options): remote.ReturnType {
  return over(caller(options), undefined)
}

/** The store of {@link remote}, whose agents' scopes belong to `session` when it is set. */
function over(call: Caller, session: string | undefined): remote.ReturnType {
  /** The route of `scope`: its session's, or the namespace's for `app/` and `sessions`. */
  const at = (scope: string) => {
    const slash = scope.indexOf('/')
    if (slash < 0 || scope.startsWith('app/')) return '/v1'
    return sessionPath(session ?? scope.slice(slash + 1))
  }

  async function append(scope: string, expected: number, rows: readonly string[], fence?: Fence) {
    const body = JSON.stringify({ scope, expected, rows, ...(fence && { fence }) })
    let unsure = false
    await retrying(async () => {
      const response = await call({ body, method: 'POST', path: `${at(scope)}/append` }).catch(
        (error) => {
          unsure = true
          throw error
        },
      )
      if (response.status === 204) return
      const { actual, code } = await failure<'conflict' | 'fenced' | RemoteError.Code>(response)
      if (code === 'fenced') throw new FenceError()
      if (code === 'unavailable') unsure = true
      // A refusal of a later attempt says nothing about an earlier one that may have landed.
      if (code !== 'conflict') throw new RemoteError({ code: unsure ? 'unavailable' : code })
      // An earlier attempt may have landed these rows without its answer arriving.
      if (unsure && (await same(scope, expected, rows))) return
      throw new ConflictError({ actual: actual ?? 0, expected, scope })
    })
  }

  async function same(scope: string, from: number, rows: readonly string[]) {
    const landed = await read(scope, from, rows.length)
    return landed.length === rows.length && landed.every((row, i) => row === rows[i])
  }

  async function read(scope: string, from: number, limit: number): Promise<readonly string[]> {
    const rows: string[] = []
    while (rows.length < limit) {
      const query = new URLSearchParams({
        scope,
        from: String(from + rows.length),
        limit: String(limit - rows.length),
      })
      const page = await retrying(async () => {
        const response = await call({ method: 'GET', path: `${at(scope)}/read?${query}` })
        if (response.status !== 200) throw new RemoteError(await failure(response))
        return (await response.json()) as { more: boolean; rows: readonly string[] }
      })
      rows.push(...page.rows)
      if (!page.more || page.rows.length === 0) break
    }
    return rows
  }

  async function* follow(scope: string, from: number, signal: AbortSignal) {
    const query = new URLSearchParams({ scope, from: String(from) })
    const response = await call({
      method: 'GET',
      path: `${at(scope)}/follow?${query}`,
      stream: signal,
    })
    if (response.status !== 200 || !response.body) throw new RemoteError(await failure(response))
    let next = from
    for await (const data of Sse.read(response.body, { signal, stallMs: Sse.stallMs })) {
      if (data === undefined) {
        yield []
        continue
      }
      const batch = JSON.parse(data) as { from: number; rows: readonly string[] }
      if (batch.from !== next) throw new RemoteError({ code: 'invalid-response' })
      next += batch.rows.length
      yield batch.rows
    }
  }

  return {
    append,
    appendFenced: append,
    follow,
    maxRowBytes,
    read,
    async send(sessionId, command, after) {
      let unsure = false
      return retrying(async () => {
        const from = after === undefined ? '' : `?from=${after}`
        const path = `${sessionPath(sessionId)}/send${from}`
        const response = await call({ body: command, method: 'POST', path }).catch((error) => {
          unsure = true
          throw error
        })
        if (response.status === 200) return ((await response.json()) as { seq: number }).seq
        const { code } = await failure<'inbox-full' | RemoteError.Code>(response)
        if (code === 'inbox-full') return undefined
        if (code === 'unavailable') unsure = true
        // As with an append: an earlier attempt may have queued the command.
        throw new RemoteError({ code: unsure ? 'unavailable' : code })
      })
    },
    session: (sessionId) => over(call, sessionId),
    async wait(scope, length, signal) {
      for (let attempt = 0; ; attempt++) {
        signal.throwIfAborted()
        try {
          for await (const rows of follow(scope, length, signal)) if (rows.length) return
        } catch (error) {
          signal.throwIfAborted()
          if (error instanceof RemoteError && error.final) throw error
        }
        await pause(attempt)
      }
    },
    async wake(sessionId) {
      await retrying(async () => {
        const path = `${sessionPath(sessionId)}/wake`
        const response = await call({ body: '', method: 'POST', path })
        if (response.status !== 204) throw new RemoteError(await failure(response))
      })
    },
  }
}

const sessionPath = (sessionId: string) => `/v1/sessions/${encodeURIComponent(sessionId)}`

/** Types of {@link remote}. */
export declare namespace remote {
  type Options = {
    /** Headers for each request, such as `authorization`. A function runs before each one. */
    headers?: HeadersInit | (() => HeadersInit | Promise<HeadersInit>) | undefined
    /** How the requests reach the server. @default http() */
    transport?: Transport.Transport | undefined
    /** The server's URL, with the path its routes live under. */
    url: string
  }

  /** A store with every optional call a server answers. */
  type ReturnType = Store &
    Required<Pick<Store, 'appendFenced' | 'follow' | 'send' | 'session' | 'wait' | 'wake'>>
}

/** The longest row that an append's body holds beside its other fields. */
const maxRowBytes = (16 << 20) - (64 << 10)
/** How long one request may take. */
const requestMs = 30_000
/** How often a request that fails on the way is sent. */
const attempts = 5

type Caller = ReturnType<typeof caller>

/** @internal Sends requests to a store server, for {@link remote} and `Channel.relay`. */
export function caller(options: remote.Options) {
  const transport = options.transport ?? http()
  const base = options.url.replace(/\/+$/, '')
  return async (input: {
    body?: string
    method: 'GET' | 'POST'
    path: string
    /** Ends a stream, which has no deadline. */
    stream?: AbortSignal
  }): Promise<Response> => {
    const given = typeof options.headers === 'function' ? await options.headers() : options.headers
    const headers = new Headers(given)
    if (input.body) headers.set('content-type', 'application/json')
    return transport.request({
      body: new TextEncoder().encode(input.body ?? ''),
      headers,
      method: input.method,
      session: '',
      signal: input.stream ?? AbortSignal.timeout(requestMs),
      url: base + input.path,
    })
  }
}

/** @internal Reads a refused request's body. A proxy's own page counts as `unavailable`. */
export async function failure<code extends string = RemoteError.Code>(
  response: Response,
): Promise<{ actual?: number | undefined; code: RemoteError.Code | code }> {
  const body = (await response.json().catch(() => undefined)) as
    | { actual?: number; code?: code }
    | undefined
  if (response.status < 500 && typeof body?.code === 'string')
    return { actual: body.actual, code: body.code }
  if (response.status === 401) return { code: 'unauthorized' }
  if (response.status === 403) return { code: 'forbidden' }
  return {
    code: response.status >= 500 || response.status === 429 ? 'unavailable' : 'invalid-response',
  }
}

/** Runs `fn` until it settles for good: a failure on the way is tried again. */
async function retrying<value>(fn: () => Promise<value>): Promise<value> {
  for (let attempt = 0; ; attempt++) {
    try {
      return await fn()
    } catch (error) {
      const settled =
        error instanceof ConflictError ||
        error instanceof FenceError ||
        (error instanceof RemoteError && error.final)
      if (settled) throw error
      if (attempt + 1 >= attempts)
        throw error instanceof RemoteError
          ? error
          : new RemoteError({ cause: error as Error, code: 'unavailable' })
    }
    await pause(attempt)
  }
}

/** Waits 50 ms doubled for each attempt, up to 5 s, less a random half. */
async function pause(attempt: number) {
  const most = Math.min(5000, 50 * 2 ** attempt)
  const random = crypto.getRandomValues(new Uint32Array(1))[0]! / 2 ** 32
  await new Promise((resolve) => setTimeout(resolve, most * (0.5 + random / 2)))
}

/**
 * Returns a {@link Store} over a synchronous SQLite database, such as `node:sqlite`'s
 * `DatabaseSync`. Every log is one table, `zeptos_rows`, which the store creates. An append
 * runs in one `BEGIN IMMEDIATE` transaction, so writers on one file in other processes take turns,
 * each waiting up to 5,000 ms for the other (`busy_timeout`), and a writer that finds the scope
 * longer than it expects throws {@link ConflictError}. The store switches the file to WAL mode,
 * which adds `-wal` and `-shm` files beside it and needs a local filesystem.
 *
 * @example
 * ```ts
 * import { DatabaseSync } from 'node:sqlite'
 * import { Client, Store } from 'zeptos'
 *
 * const client = Client.create({ providers, store: Store.sqlite(new DatabaseSync('agent.db')) })
 * ```
 */
export function sqlite(database: sqlite.Database): Store {
  // A writer in another process holds the file's lock during its transaction, so `BEGIN IMMEDIATE`
  // waits up to 5,000 ms for it, as the Zig SDK's store does (`bindings/zig/sdk/sqlite3.zig`), instead of
  // failing at once with SQLITE_BUSY.
  database.exec('PRAGMA busy_timeout = 5000')
  // In rollback-journal mode a process that commits in a loop starved another's open and appends
  // past the 5,000 ms wait, 3 of 35 opens in a measurement. WAL lets readers run during a commit
  // and holds the write lock for one log append. The file keeps the mode, as the Zig SDK sets it.
  walMode(database)
  database.exec(sql.schema)
  database.exec(sql.treeSchema)
  database.exec(sql.checkpoints)
  database.exec(sql.events)
  // Prepared once: preparing on every append took 14 µs on Bun, and a cached append 2.6 µs.
  const marker = database.prepare(sql.indexed)
  const insert = database.prepare(sql.insert)
  const lease = database.prepare(sql.lease)
  const length = database.prepare(sql.length)
  const read = database.prepare(sql.read)
  const snapshot = database.prepare(sql.snapshot)
  const upsert = database.prepare(sql.upsert)
  return builtIn({
    append(scope, expected, rows, fence) {
      database.exec('BEGIN IMMEDIATE')
      try {
        if (fence) checkFence(lease.get(fence.scope)?.row, fence)
        const actual = Number(Object.values(length.get(scope) ?? {})[0])
        if (actual !== expected) throw new ConflictError({ actual, expected, scope })
        for (const [i, row] of rows.entries()) insert.run(scope, expected + i, row)
        if (scope.startsWith('tree/')) {
          const indexed = marker.get(scope)?.position
          for (const [node, position] of positions(rows, { expected, indexed }))
            upsert.run(scope, node, position)
        }
        database.exec('COMMIT')
      } catch (error) {
        database.exec('ROLLBACK')
        throw error
      }
    },
    read(scope, from, limit) {
      return read.all(scope, from, limit).map((row) => String(Object.values(row)[0]))
    },
    recovery: recovery((statement, ...args) => {
      const row = database.prepare(statement).get(...args)
      return row && Object.values(row)
    }),
    snapshot(scope) {
      return snapshotRows(snapshot.all(scope, scope))
    },
  })
}

function snapshotRows(result: readonly Record<string, unknown>[]) {
  if (!result.length) return undefined
  return { count: Number(result[0]!.position), rows: result.map((entry) => String(entry.row)) }
}

/**
 * Switches `database` to WAL mode. Two processes that switch one new file at once deadlock on
 * its lock, so SQLite fails one at once with SQLITE_BUSY and skips the busy handler. It does the
 * same while another process writes. `BEGIN IMMEDIATE` does wait, up to the busy timeout, so each
 * new attempt first waits there for the other process to end.
 */
function walMode(database: sqlite.Database): void {
  for (let attempt = 1; ; attempt++) {
    try {
      database.exec('PRAGMA journal_mode = WAL')
      return
    } catch (error) {
      if (attempt >= walAttempts || !isBusy(error)) throw error
      database.exec('BEGIN IMMEDIATE')
      database.exec('COMMIT')
    }
  }
}

/** How many times {@link walMode} tries the switch before it throws SQLITE_BUSY. */
const walAttempts = 64

/** Whether `error` is SQLITE_BUSY, as `node:sqlite` (`errcode`) and `bun:sqlite` (`code`) report it. */
function isBusy(error: unknown): boolean {
  if (typeof error !== 'object' || error === null) return false
  const fields = error as { code?: unknown; errcode?: unknown }
  return fields.errcode === 5 || fields.code === 'SQLITE_BUSY'
}

/** Types of {@link sqlite}. */
export declare namespace sqlite {
  /** The part of a synchronous SQLite database that the store uses, as `DatabaseSync` has it. */
  type Database = {
    exec(sql: string): unknown
    prepare(sql: string): {
      all(...params: readonly (number | string)[]): readonly Record<string, unknown>[]
      get(...params: readonly (number | string)[]): Record<string, unknown> | undefined
      run(...params: readonly (number | string)[]): unknown
    }
  }
}

/** SQLite maintains both indexes in the append transaction, including for non-JS writers. */
function recovery(
  one: (sql: string, ...args: (number | string)[]) => readonly unknown[] | undefined,
) {
  return (sessionId: string): Recovery => {
    const journalFrom = Number(one(sql.checkpoint, `journal/${sessionId}`)?.[0] ?? 0)
    const scope = `log/${sessionId}`
    const logLength = Number(one(sql.length, scope)![0])
    // A multipart event has no complete JSON in the first part. Use the ordinary joined reader.
    if (one(sql.unindexed, scope)) return { journalFrom, logLength }
    return {
      journalFrom,
      logLength,
      request(requestId) {
        const positions = one(sql.request, scope, requestId, logLength)!
        const rows: string[] = []
        for (const position of new Set(positions))
          if (position !== null) rows.push(String(one(sql.read, scope, Number(position), 1)![0]))
        return rows
      },
    }
  }
}

// A checkpoint starts with twelve zero bytes and tag 6. The next four bits belong to its version.
const checkpoint = `substr(row, 1, 18) BETWEEN 'AAAAAAAAAAAAAAAABg' AND 'AAAAAAAAAAAAAAAABv'`
const eventId = `CASE WHEN json_valid(row) THEN json_extract(row, '$.request_id') END`

/**
 * The statements of the SQL stores: one row per log entry, keyed by scope and position, so a
 * second insert at a position fails as well as the length check.
 */
const sql = {
  // Without statistics SQLite picks a scan of the primary key for both lookups.
  checkpoint:
    'SELECT position FROM zeptos_rows INDEXED BY zeptos_checkpoints ' +
    `WHERE scope = ? AND ${checkpoint} ORDER BY position DESC LIMIT 1`,
  checkpoints:
    `CREATE INDEX IF NOT EXISTS zeptos_checkpoints ON zeptos_rows(scope, position) ` +
    `WHERE ${checkpoint}`,
  events:
    `CREATE INDEX IF NOT EXISTS zeptos_events ON zeptos_rows(scope, ${eventId}, position) ` +
    `WHERE scope GLOB 'log/*'`,
  indexed: 'SELECT position FROM zeptos_tree_index WHERE scope = ? AND node = -1',
  insert: 'INSERT INTO zeptos_rows (scope, position, row) VALUES (?, ?, ?)',
  lease:
    'SELECT row FROM zeptos_rows WHERE scope = ? AND ' +
    `substr(row, 1, ${leasePrefix.length}) = '${leasePrefix}' ORDER BY position DESC LIMIT 1`,
  length: 'SELECT COALESCE(MAX(position) + 1, 0) FROM zeptos_rows WHERE scope = ?',
  read: 'SELECT row FROM zeptos_rows WHERE scope = ? AND position >= ? ORDER BY position LIMIT ?',
  request:
    `SELECT MIN(position), MAX(CASE WHEN json_extract(row, '$.type') = 'assistant.message' ` +
    `THEN position END), MAX(position) FROM zeptos_rows INDEXED BY zeptos_events ` +
    `WHERE scope = ? AND scope GLOB 'log/*' AND ${eventId} = ? AND position < ?`,
  schema:
    'CREATE TABLE IF NOT EXISTS zeptos_rows (scope TEXT NOT NULL, position INTEGER NOT NULL, ' +
    'row TEXT NOT NULL, PRIMARY KEY (scope, position)) WITHOUT ROWID',
  // Compare the sentinel with the canonical length in the same snapshot as the join.
  snapshot:
    'SELECT s.position, r.row, r.position AS row_position FROM zeptos_tree_index s ' +
    'JOIN zeptos_tree_index i ON i.scope = s.scope AND i.node >= 0 ' +
    'JOIN zeptos_rows r ON r.scope = i.scope AND r.position = i.position ' +
    'WHERE s.scope = ? AND s.node = -1 AND s.position = ' +
    '(SELECT COALESCE(MAX(position) + 1, 0) FROM zeptos_rows WHERE scope = ?) ORDER BY i.node',
  treeSchema:
    'CREATE TABLE IF NOT EXISTS zeptos_tree_index (scope TEXT NOT NULL, node INTEGER NOT NULL, ' +
    'position INTEGER NOT NULL, PRIMARY KEY (scope, node))',
  unindexed:
    `SELECT 1 FROM zeptos_rows INDEXED BY zeptos_events ` +
    `WHERE scope = ? AND scope GLOB 'log/*' AND ${eventId} IS NULL LIMIT 1`,
  upsert:
    'INSERT INTO zeptos_tree_index (scope, node, position) VALUES (?, ?, ?) ' +
    'ON CONFLICT(scope, node) DO UPDATE SET position = excluded.position',
} as const

/** {@link sql} in Postgres's placeholders and types. */
const postgresSql = {
  indexed: sql.indexed.replace('?', '$1'),
  insert: 'INSERT INTO zeptos_rows (scope, position, row) VALUES ($1, $2, $3)',
  lease: sql.lease.replace('?', '$1'),
  length: 'SELECT COALESCE(MAX(position) + 1, 0) AS length FROM zeptos_rows WHERE scope = $1',
  lock: 'SELECT pg_advisory_xact_lock(hashtext($1))',
  read:
    'SELECT row FROM zeptos_rows WHERE scope = $1 AND position >= $2 ORDER BY position ' +
    'LIMIT $3',
  schema:
    'CREATE TABLE IF NOT EXISTS zeptos_rows (scope TEXT NOT NULL, position BIGINT NOT NULL, ' +
    'row TEXT NOT NULL, PRIMARY KEY (scope, position))',
  snapshot: sql.snapshot.replaceAll('?', '$1'),
  upsert: sql.upsert.replace('?, ?, ?', '$1, $2, $3'),
} as const

/** Thrown by {@link Store}'s `append` when the scope's length is not the expected one. */
export class ConflictError extends Errors.BaseError {
  override readonly name = 'Store.ConflictError'

  /** The rows the scope holds. */
  readonly actual: number

  constructor(options: { actual: number; expected: number; scope: string }) {
    super(`The scope "${options.scope}" has ${options.actual} rows, not ${options.expected}.`)
    this.actual = options.actual
  }
}

/** Thrown when an append no longer belongs to the latest lease. */
export class FenceError extends Errors.BaseError {
  override readonly name = 'Store.FenceError'

  constructor() {
    super('The session no longer holds the inbox lease.')
  }
}

/** Thrown by a {@link remote} store when its server refuses a call or cannot be reached. */
export class RemoteError extends Errors.BaseError<Error | undefined> {
  override readonly name = 'Store.RemoteError'

  /**
   * Why: `unavailable` once every attempt failed on the way, and otherwise the server's refusal.
   */
  readonly code: RemoteError.Code

  constructor(options: { cause?: Error | undefined; code: RemoteError.Code }) {
    super(`The remote store refused the call (${options.code}).`, { cause: options.cause })
    this.code = options.code
  }

  /** Whether the same call would fail again. */
  get final(): boolean {
    return this.code !== 'unavailable'
  }
}

/** Types of {@link RemoteError}. */
export declare namespace RemoteError {
  type Code =
    | 'forbidden'
    | 'invalid-request'
    | 'invalid-response'
    | 'not-found'
    | 'too-large'
    | 'unauthorized'
    | 'unavailable'
}
