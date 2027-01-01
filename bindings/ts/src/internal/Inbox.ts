/**
 * The bridge to `zeptos-inbox.wasm`, which reads and writes a session's inbox and lease rows
 * and makes every decision (`src/inbox/log.blood`), and the store operations around it, as the Zig
 * SDK carries them out (`bindings/zig/sdk/inbox.zig`): the sender's loop for {@link send}, and the owner's
 * lease, claims, and answers for a session opened with `inbox`. The ABI is documented at the top
 * of `src/inbox`.
 * @module
 */
import type * as FsPromises from 'node:fs/promises'
import * as Errors from '../Errors.js'
import * as Store from '../Store.js'
import * as Rows from './Rows.js'

/** How long a lease lasts unless its owner renews it, as `default_lease_ms` in the Zig SDK. */
export const defaultLeaseMs = 30_000

/** The fewest milliseconds between two reads of the inbox, as the native drive loop lists it. */
export const pollMs = Rows.pollMs

/** The same for a store that reports each row that lands, whose reads may cross a network. */
const watchedMs = 5000

/** How often a wait for a row checks the clock, since a lease ends without one. */
const checkMs = 1000

/** The most messages that wait unclaimed, `limits.inbox`. */
const limit = 64

const decoder = new TextDecoder()
const encoder = new TextEncoder()

type Exports = {
  memory: WebAssembly.Memory
  zi_allocate(len: number): number
  zi_answer_row(log: number, seq: bigint, ptr: number, len: number): number
  zi_answered(log: number): void
  zi_base(ptr: number, len: number): number
  zi_begin(log: number, position: number): void
  zi_body(log: number, seq: bigint, ptr: number, len: number): number
  zi_claim_row(log: number, seq: bigint): number
  zi_claimed(log: number, seq: bigint): number
  zi_close(log: number): void
  zi_crashes(log: number): number
  zi_existing(log: number, known: number): number
  zi_free(ptr: number, len: number): void
  zi_holder(log: number, now: bigint): number
  zi_identify(log: number, ptr: number, len: number, pid: number): number
  zi_ingest(log: number, ptr: number, len: number): number
  zi_lease_row(log: number, until: bigint): number
  zi_length(log: number): number
  zi_may_lease(log: number, now: bigint, dead: number): number
  zi_next(log: number): bigint
  zi_open(ptr: number, len: number, limit: number): number
  zi_owned(log: number): number
  zi_probe(log: number, now: bigint): number
  zi_quiet(log: number): number
  zi_result_free(result: number): void
  zi_result_kind(result: number): number
  zi_result_len(result: number): number
  zi_result_ptr(result: number): number
  zi_result_value(result: number): number
  zi_send(log: number, ptr: number, len: number, now: bigint): number
  zi_sent(log: number, expected: number): void
  zi_storing(log: number, head: number): number
}

/** How a message ended, as `zeptos send` prints it, or why no process served it. */
export type Answer =
  | 'busy'
  | 'cancelled'
  | 'closing'
  | 'conflict'
  | 'existing'
  | 'inbox-full'
  | 'invalid-command'
  | 'lost'
  | 'moved'
  | 'not-queued'
  | 'not-running'
  | 'out-of-memory'
  | 'queue-full'
  | 'queued'
  | 'refused'
  | 'replaced'
  | 'sent'
  | 'steered'
  | 'switched'
  | 'too-large'
  | 'unknown-agent'
  | 'unowned'
  | 'unread-full'
  | 'withdrawn'

const answers: ReadonlySet<string> = new Set<Answer>([
  'busy',
  'cancelled',
  'closing',
  'conflict',
  'existing',
  'inbox-full',
  'invalid-command',
  'lost',
  'moved',
  'not-queued',
  'not-running',
  'out-of-memory',
  'queue-full',
  'queued',
  'refused',
  'replaced',
  'sent',
  'steered',
  'switched',
  'too-large',
  'unknown-agent',
  'unowned',
  'unread-full',
  'withdrawn',
])

/** The module's instance. */
export type Module = {
  /** The module's exports. */
  exports: Exports
}

/** Reads `zeptos-inbox.wasm` from beside this module, or `undefined` without a filesystem. */
export async function compile(): Promise<WebAssembly.Module | undefined> {
  const fs = (
    globalThis as { process?: { getBuiltinModule?: (name: string) => unknown } }
  ).process?.getBuiltinModule?.('node:fs/promises') as typeof FsPromises | undefined
  if (!fs) return undefined
  return WebAssembly.compile(
    await fs.readFile(new URL(/* @vite-ignore */ './zeptos-inbox.wasm', import.meta.url)),
  )
}

/** Instantiates `module`. */
export async function load(module: WebAssembly.Module): Promise<Module> {
  return {
    exports: (await WebAssembly.instantiate(module, {})).exports as unknown as Exports,
  }
}

/** Rows the store reads at a time. */
const page = 256

/**
 * The position of the last row of `scope` that `isBase` accepts, or `undefined` when its last four
 * pages hold none or it is shorter than one page. The store has no length, so a probe of one row
 * doubles until it reads nothing, and the gap then halves.
 */
export async function seek(
  store: Store.Store,
  options: { isBase: (row: string) => boolean; scope: string },
): Promise<number | undefined> {
  const { isBase, scope } = options
  const exists = async (position: number) => (await store.read(scope, position, 1)).length === 1
  if (!(await exists(page))) return undefined
  let known = page
  let missing = page * 2
  while (await exists(missing)) {
    known = missing
    missing *= 2
  }
  while (missing - known > 1) {
    const mid = known + Math.floor((missing - known) / 2)
    if (await exists(mid)) known = mid
    else missing = mid
  }
  let end = known + 1
  for (let pages = 0; pages < 4; pages++) {
    const from = Math.max(0, end - page)
    const rows = await store.read(scope, from, end - from)
    for (let i = rows.length - 1; i >= 0; i--) if (isBase(rows[i]!)) return from + i
    if (from === 0) return undefined
    end = from
  }
  return undefined
}

/** Whether `row` of an inbox is one a reader may start at. */
export function isBase(module: Module, row: string): boolean {
  const { exports } = module
  const bytes = encoder.encode(row)
  const ptr = exports.zi_allocate(bytes.length) >>> 0
  if (ptr === 0) throw outOfMemory()
  new Uint8Array(exports.memory.buffer).set(bytes, ptr)
  const base = exports.zi_base(ptr, bytes.length) === 1
  exports.zi_free(ptr, bytes.length)
  return base
}

/** One process's view of a session's inbox log. */
function open(module: Module, options: { sessionId: string; store: Store.Store }) {
  const { sessionId, store } = options
  const exports = module.exports
  const view = () => new Uint8Array(exports.memory.buffer)
  const scope = `inbox/${sessionId}`
  const me = crypto.randomUUID()

  function withBytes<value>(text: string, fn: (ptr: number, len: number) => value): value {
    const bytes = encoder.encode(text)
    const ptr = bytes.length === 0 ? 0 : exports.zi_allocate(bytes.length) >>> 0
    if (bytes.length > 0 && ptr === 0) throw outOfMemory()
    view().set(bytes, ptr)
    try {
      return fn(ptr, bytes.length)
    } finally {
      if (ptr !== 0) exports.zi_free(ptr, bytes.length)
    }
  }

  function take(result: number) {
    if (result === 0) throw outOfMemory()
    try {
      const ptr = exports.zi_result_ptr(result) >>> 0
      return {
        kind: exports.zi_result_kind(result),
        text: decoder.decode(view().subarray(ptr, ptr + exports.zi_result_len(result))),
        value: exports.zi_result_value(result),
      }
    } finally {
      exports.zi_result_free(result)
    }
  }

  const log = withBytes(me, (ptr, len) => exports.zi_open(ptr, len, limit))
  if (log === 0) throw outOfMemory()

  const ingest = (row: string) => {
    if (withBytes(row, (ptr, len) => exports.zi_ingest(log, ptr, len)) === 0) throw outOfMemory()
  }

  // The next pause of `changed`, which doubles: an owner that heard of the row answers at once.
  let pauseMs = 1

  return {
    /** Appends `row` at `expected` and ingests it. False when another writer appended first. */
    async append(expected: number, row: string): Promise<boolean> {
      try {
        await store.append(scope, expected, [row])
      } catch (error) {
        if (error instanceof Store.ConflictError) return false
        throw error
      }
      // An owner's renewal runs beside its poll, so a `readNew` may have ingested the row already.
      if (exports.zi_length(log) === expected) ingest(row)
      return true
    },
    answerRow: (seq: bigint, text: string) =>
      take(withBytes(text, (ptr, len) => exports.zi_answer_row(log, seq, ptr, len))).text,
    answered: () => exports.zi_answered(log),
    /**
     * Resolves once a row may have landed, or after {@link checkMs}. A store without `wait` pauses
     * 1 ms at first, and twice as long each time up to {@link pollMs}.
     */
    async changed() {
      const ended = new AbortController()
      const { signal } = ended
      if (!store.wait) {
        const ms = pauseMs
        pauseMs = Math.min(ms * 2, pollMs)
        return Rows.pause(ms, signal)
      }
      try {
        // A wait that fails leaves the clock to end the pause.
        const pause = Rows.pause(checkMs, signal)
        await Promise.race([
          store.wait(scope, exports.zi_length(log), signal).catch(() => pause),
          pause,
        ])
      } finally {
        ended.abort()
      }
    },
    claimRow: (seq: bigint) => take(exports.zi_claim_row(log, seq)).text,
    /**
     * After the claim row was ingested: the command of message `seq`, or `undefined` when a
     * withdraw came first (X2). A message whose row lies before the log's base is read on its own.
     */
    async claimed(seq: bigint): Promise<string | undefined> {
      const result = take(exports.zi_claimed(log, seq))
      if (result.kind !== 0) return undefined
      if (result.text !== '') return result.text
      const [row = ''] = await store.read(scope, Number(seq) - 1, 1)
      return take(withBytes(row, (ptr, len) => exports.zi_body(log, seq, ptr, len))).text
    },
    close: () => exports.zi_close(log),
    crashes: () => exports.zi_crashes(log),
    existing: (known: boolean) => exports.zi_existing(log, known ? 1 : 0) === 1,
    fence: Object.freeze({ owner: me, scope }),
    identify(host: string, pid: number) {
      if (withBytes(host, (ptr, len) => exports.zi_identify(log, ptr, len, pid)) === 0)
        throw outOfMemory()
    },
    leaseRow: (until: number) => take(exports.zi_lease_row(log, BigInt(until))).text,
    length: () => exports.zi_length(log),
    mayLease: (now: number, dead: boolean) =>
      exports.zi_may_lease(log, BigInt(now), dead ? 1 : 0) === 1,
    next: () => exports.zi_next(log),
    owned: () => exports.zi_owned(log) === 1,
    probe: (now: number) => exports.zi_probe(log, BigInt(now)),
    quiet: () => exports.zi_quiet(log) === 1,
    /** Reads the rows after those the log holds, a page at a time. */
    async readNew() {
      for (;;) {
        const from = exports.zi_length(log)
        const rows = await store.read(scope, from, page)
        // The log holds each position once: a row that an `append` or another `readNew`
        // ingested during the read stays as it is.
        for (const [i, row] of rows.entries()) if (from + i === exports.zi_length(log)) ingest(row)
        if (rows.length < page) return
      }
    },
    /**
     * Starts at the last lease row that names the open messages, as `seek` in the Zig SDK, so a
     * reader reads about one term of rows, not the whole log.
     */
    async seek() {
      const base = await seek(store, {
        isBase: (row) => withBytes(row, (ptr, len) => exports.zi_base(ptr, len)) === 1,
        scope,
      })
      if (base !== undefined) exports.zi_begin(log, base)
    },
    send: (command: string, now: number) =>
      take(withBytes(command, (ptr, len) => exports.zi_send(log, ptr, len, BigInt(now)))),
    sent: (expected: number) => exports.zi_sent(log, expected),
    storing(record: Uint8Array) {
      // Most sessions count no crash, so most records are not copied.
      if (exports.zi_crashes(log) === 0) return false
      const ptr = exports.zi_allocate(16) >>> 0
      if (ptr === 0) throw outOfMemory()
      view().set(record.subarray(0, 16), ptr)
      const stale = exports.zi_storing(log, ptr) === 1
      exports.zi_free(ptr, 16)
      return stale
    },
  }
}

/**
 * Queues `command` for the process that holds session `sessionId`'s lease and returns its
 * answer, or `unowned`, `withdrawn`, or `lost` once no process holds it, as `send` in the Zig
 * SDK. `signal` ends the wait.
 */
export async function send(options: {
  command: string
  module: Module
  sessionId: string
  signal?: AbortSignal | undefined
  store: Store.Store
}): Promise<Answer> {
  const log = open(options.module, options)
  try {
    await log.seek()
    for (;;) {
      options.signal?.throwIfAborted()
      await log.readNew()
      const next = log.send(options.command, Date.now())
      if (next.kind === 0) {
        if (await log.append(next.value, next.text)) log.sent(next.value)
      } else if (next.kind === 1) await log.changed()
      else if (next.kind === 2) return answers.has(next.text) ? (next.text as Answer) : 'refused'
      else if (next.kind === 3) return 'inbox-full'
      else return (['unowned', 'withdrawn', 'lost'] as const)[next.value]!
    }
  } finally {
    log.close()
  }
}

/** A message the owner claimed. */
export type Claim = {
  /** The message's command JSON. */
  command: string
  /** The message's position in the inbox. */
  seq: bigint
}

/**
 * The owner's side, which a session opened with `inbox` holds. Its term follows `Owner` in the Zig
 * SDK: the lease's age is the larger of the monotonic clock's and the wall clock's elapsed time,
 * so a step of the wall clock never stretches it and a suspend that the monotonic clock skips
 * still counts. Each deadline it writes is the wall clock when it took the lease plus the
 * monotonic time since, so a later step of the wall clock moves no deadline. The owner renews
 * every third of `leaseMs` and holds the lease only while its last renewal is younger than
 * `leaseMs` less a skew margin of a quarter.
 */
export type Owner = {
  /**
   * Writes the answer to a claimed message. Throws {@link LeaseLostError} once the lease is gone.
   * An answer that the store does not take goes again at the next `poll`, since the command
   * already ran.
   */
  answer(claim: Claim, text: string): Promise<void>
  /** The last message this process claimed, by its row's position plus one, or 0. */
  readonly claimed: number
  /**
   * Holds the lease and reads the rows since the last read, so a lease that another process took
   * is known now and not at the next renewal. Throws {@link LeaseLostError} then.
   */
  confirm(): Promise<void>
  /** How many holders stopped in the middle of the turn this process goes on with. */
  readonly crashes: number
  /**
   * Whether a claimed message's request is one the session holds, so it is answered with it (X6).
   */
  existing(known: boolean): boolean
  /** Identifies this acquisition to a tool that commits through the same store. */
  readonly fence: Store.Fence
  /**
   * The lease's fence: returns `undefined` while the lease is fresh, or a promise that renews it
   * once a third of its term passed, and throws {@link LeaseLostError} once another process took
   * it or the term ran out without a renewal. A session calls it before each journal append and
   * again once the append landed, before the engine acts on it (X1). A fresh lease costs no
   * await, so the events of a session keep their order with and without the lease.
   */
  hold(): Promise<void> | undefined
  /** Another process took the lease, or the term ran out without a renewal. */
  readonly lost: boolean
  /**
   * Holds the lease, reads the inbox, and returns the next message this process claimed, oldest
   * first (X3), or `undefined`. Unless `landed` says that a row landed, it reads at most every
   * 100 ms, or every 5 s from a store that reports each row.
   * Throws {@link LeaseLostError} once the lease is gone.
   */
  poll(landed?: boolean): Promise<Claim | undefined>
  /**
   * Releases the lease between two polls unless a message waits, and returns whether it did. The
   * owner then writes nothing more.
   */
  quit(): Promise<boolean>
  /**
   * Releases the lease when nothing waits and every claim is answered (X4), and frees the log.
   * With `cut`, the lease ends at once but does not read as released, since a turn is open
   * (`specs/009-follow` F9).
   */
  release(options?: { cut: boolean }): Promise<void>
  /** The session and its children write through this acquisition's fence, unlike the inbox. */
  readonly store: Store.Store
  /**
   * The next `hold` comes before the append of journal record `record`. The first record of a turn
   * ends the count of the holders that stopped before it.
   */
  storing(record: Uint8Array): void
  /** Calls `landed` for each row of the inbox that lands, while `signal` lets it. */
  watch(options: { landed: () => void; signal: AbortSignal }): void
}

/** A moment on both clocks, in ms. */
type Moment = { monotonic: number; wall: number }

const moment = (): Moment => ({ monotonic: performance.now(), wall: Date.now() })

/** The ms since `from`, the larger of the two clocks' and never below 0. */
const age = (from: Moment): number => {
  const now = moment()
  return Math.max(0, now.monotonic - from.monotonic, now.wall - from.wall)
}

/** The host's Node built-ins, where it has them, as `process.getBuiltinModule` returns them. */
type Builtins = {
  getBuiltinModule?: (name: string) => unknown
  kill?: (pid: number, signal: number) => void
  pid?: number
}

const builtins = (): Builtins | undefined =>
  (globalThis as { process?: Builtins | undefined }).process

/**
 * This machine and process, as `identity` in the Zig SDK names them: on Linux the boot id and the
 * pid namespace, elsewhere the host name. `undefined` on a host without them, such as a page.
 */
export function identity(): { host: string; pid: number } | undefined {
  const process = builtins()
  const pid = process?.pid
  if (!process?.getBuiltinModule || typeof pid !== 'number' || pid <= 0) return undefined
  try {
    const fs = process.getBuiltinModule('node:fs') as {
      readFileSync(path: string, encoding: 'utf8'): string
      readlinkSync(path: string): string
    }
    return {
      host: `${fs.readFileSync('/proc/sys/kernel/random/boot_id', 'utf8').trim()}/${fs.readlinkSync('/proc/self/ns/pid')}`,
      pid,
    }
  } catch {}
  try {
    const os = process.getBuiltinModule('node:os') as { hostname(): string }
    return { host: os.hostname(), pid }
  } catch {
    return undefined
  }
}

/** Whether process `pid` of this machine runs. One that another user runs counts. */
function alive(pid: number): boolean {
  try {
    builtins()?.kill?.(pid, 0)
    return true
  } catch (error) {
    return (error as { code?: unknown }).code !== 'ESRCH'
  }
}

/**
 * Takes session `sessionId`'s lease, or resolves `undefined` while another process holds it, as
 * `Owner.acquire` in the Zig SDK. A holder on this machine whose process no longer runs holds
 * nothing.
 */
export async function acquire(options: {
  leaseMs: number
  module: Module
  sessionId: string
  store: Store.Store
}): Promise<Owner | undefined> {
  const { leaseMs, store } = options
  const untaken: Moment = { monotonic: 0, wall: 0 }
  let renewed = untaken
  let tookAt = untaken
  /** The renewal whose term a store call outlasted, after which every other call fails at once. */
  let outlasted: Moment | undefined

  /**
   * Fails a store call that lasts past the lease's margin, since the owner must stop what runs
   * before another process may take the lease (X1). The row may land all the same. A call that
   * starts past the margin, as after a machine slept, gets a quarter of the term.
   */
  const bounded = async <value>(call: () => Promise<value> | value): Promise<value> => {
    const term = renewed
    const silent = () => new Errors.BaseError('The store did not answer within the lease.')
    if (outlasted === term) throw silent()
    const answer = call()
    if (term === untaken || !(answer instanceof Promise)) return answer
    const quarter = Math.floor(leaseMs / 4)
    const left = leaseMs - quarter - age(term)
    const ended = new AbortController()
    try {
      return await Promise.race([
        answer,
        Rows.pause(left > 0 ? Math.ceil(left) : quarter, ended.signal).then(() => {
          if (!ended.signal.aborted) outlasted = term
          throw silent()
        }),
      ])
    } finally {
      ended.abort()
    }
  }
  const log = open(options.module, {
    sessionId: options.sessionId,
    store: {
      append: (scope, expected, rows) => bounded(() => store.append(scope, expected, rows)),
      read: (scope, from, limit) => bounded(() => store.read(scope, from, limit)),
    },
  })
  // No read yet. A process may be younger than the wait between two reads.
  let readAt = Number.NEGATIVE_INFINITY
  let claimed = 0
  let lost = false
  /** The answer row that the store did not take. */
  let owed: string | undefined
  let released = false
  /**
   * The lease row counts crashes from before the turn that starts, so the next `hold` writes it
   * again.
   */
  let stale = false

  // A conflict means another process wrote first, so the lease is read again.
  const taken = await (async () => {
    const me = identity()
    if (me) log.identify(me.host, me.pid)
    await log.seek()
    for (let attempt = 0; attempt < 8; attempt++) {
      await log.readNew()
      const started = moment()
      const probed = log.probe(started.wall)
      if (!log.mayLease(started.wall, probed !== 0 && !alive(probed))) return false
      if (!(await log.append(log.length(), log.leaseRow(started.wall + leaseMs)))) continue
      renewed = started
      tookAt = started
      return log.owned()
    }
    throw new Errors.BaseError('The inbox lease could not be written.')
  })().catch((error: unknown) => {
    log.close()
    throw error
  })
  if (!taken) {
    log.close()
    return undefined
  }

  const lose = () => {
    lost = true
    return new LeaseLostError({ sessionId: options.sessionId })
  }

  const readMs = store.follow || store.wait ? watchedMs : pollMs
  const append = store.appendFenced?.bind(store)
  const scoped = append
    ? Store.from({
        async append(scope, expected, rows) {
          if (lost) throw lose()
          try {
            await bounded(() => append(scope, expected, rows, log.fence))
          } catch (error) {
            if (error instanceof Store.FenceError) throw lose()
            throw error
          }
        },
        read: store.read.bind(store),
        ...(store.recovery && { recovery: store.recovery.bind(store) }),
        ...(store.treeSnapshot && { treeSnapshot: store.treeSnapshot.bind(store) }),
      })
    : store

  /**
   * Writes a lease row at the log's end, which lands only when no row is unread, so the rows read
   * so far decide: a lease another process took while this one stalled stands.
   */
  const renew = async (started: Moment) => {
    const at = tookAt.wall + Math.floor(Math.max(0, started.monotonic - tookAt.monotonic))
    for (;;) {
      // X1: another process took the lease after this one let it end.
      if (!log.mayLease(at, false)) throw lose()
      if (await log.append(log.length(), log.leaseRow(at + leaseMs))) break
      await log.readNew()
    }
    if (!log.owned()) throw lose()
    renewed = started
    stale = false
  }

  const hold = () => {
    if (lost) throw new LeaseLostError({ sessionId: options.sessionId })
    const started = moment()
    const held = age(renewed)
    if (held < Math.floor(leaseMs / 3) && !stale) return undefined
    return renew(started)
      .catch((error: unknown) => {
        // A store outage leaves the previous term in force until its margin. A row that still counts
        // the crashes of an earlier turn stops the record behind it (B11).
        if (error instanceof LeaseLostError || stale) throw error
      })
      .then(() => {
        // A successful renewal can also return after its term if the process stalls in the store.
        if (lost || age(renewed) >= leaseMs - Math.floor(leaseMs / 4)) throw lose()
      })
  }

  const confirm = async () => {
    await hold()
    await log.readNew()
    if (!log.owned()) throw lose()
  }

  /** Writes the answer that is owed. A second row for one message changes nothing. */
  const settle = async () => {
    if (owed === undefined) return
    for (;;) {
      // An answer after another process took the lease would claim a request no owner runs.
      if (!log.owned()) throw lose()
      if (await log.append(log.length(), owed)) break
      await log.readNew()
    }
    owed = undefined
    log.answered()
  }

  return {
    async answer(claim, text) {
      owed = log.answerRow(claim.seq, text)
      await settle()
    },
    get claimed() {
      return claimed
    },
    confirm,
    crashes: log.crashes(),
    existing: (known) => log.existing(known),
    fence: log.fence,
    hold,
    get lost() {
      return lost
    },
    async poll(landed = false) {
      await hold()
      await settle()
      const at = performance.now()
      if (!landed && at - readAt < readMs) return undefined
      readAt = at
      await log.readNew()
      for (let seq = log.next(); seq !== 0n; seq = log.next()) {
        // X1: a lease row another process wrote since this one renewed ends its claims.
        if (!log.owned()) throw lose()
        if (!(await log.append(log.length(), log.claimRow(seq)))) {
          await log.readNew()
          continue
        }
        claimed = Number(seq)
        // A withdraw that came first leaves the message to its sender (X2).
        const command = await log.claimed(seq)
        if (command !== undefined) return { command, seq }
      }
      return undefined
    },
    async quit() {
      await confirm()
      await settle()
      // A message that lands first makes the append conflict, so none is left behind.
      if (log.next() !== 0n) return false
      if (!(await log.append(log.length(), log.leaseRow(0)))) return false
      released = true
      return true
    },
    async release(options = { cut: false }) {
      try {
        if (lost || released) return
        await log.readNew()
        if (!log.owned()) return
        await settle()
        if (log.quiet()) await log.append(log.length(), log.leaseRow(options.cut ? Date.now() : 0))
      } finally {
        log.close()
      }
    },
    storing(record) {
      if (!lost && !released && log.storing(record)) stale = true
    },
    store: scoped,
    watch(options) {
      const { landed, signal } = options
      // A store that is polled is read by the session's own timer.
      if (!store.follow && !store.wait) return
      Rows.tail(store, { from: log.length, heard: landed, scope: log.fence.scope, signal }).catch(
        () => {},
      )
    },
  }
}

/** Thrown by an owner's calls once another process holds the lease, or the term ran out. */
export class LeaseLostError extends Errors.BaseError {
  override readonly name = 'Inbox.LeaseLostError'

  constructor(options: { sessionId: string }) {
    super(`The lease of session "${options.sessionId}" passed to another process.`)
  }
}

function outOfMemory() {
  return new Errors.BaseError('The inbox module is out of memory.')
}
