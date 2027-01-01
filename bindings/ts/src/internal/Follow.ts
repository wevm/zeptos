/**
 * A session shared through a remote store, on one device (`specs/009-follow`). Two parts run it:
 *
 * - **The view** runs in each process of the device. It reads the copy of the log, `log/<id>`,
 *   and the pending list, `pending/<id>`, from the device's own store, and reports what they hold.
 * - **The sync** runs in the one process that holds the device's own lease, `inbox/pending/<id>`.
 *   It copies the remote log, sends the pending inputs, and runs the session's brain when the
 *   device may and nobody else does. `src/remote/device.blood` decides each step.
 *
 * The device's store takes a dropped or refused input only under the device's lease, so a process
 * that stalled past it cannot end an input that its successor sent again.
 * @module
 */
import * as Store from '../Store.js'
import * as Files from './Files.js'
import * as Inbox from './Inbox.js'
import * as Remote from './Remote.js'
import * as Rows from './Rows.js'

/** An engine `send` command, as a device keeps it. */
export type Command = {
  attachments?: readonly Files.Attachment[] | undefined
  hand?: string | undefined
  meta?: Readonly<Record<string, unknown>> | undefined
  request_id: string
  steer: boolean
  text: string
  type: 'send'
}

/** A row of the pending list. */
export type PendingRow =
  | { add: Command; tried?: true }
  | { drop: number; empty?: true }
  | { code: string; empty?: true; refuse: number }
  | { try: number }

/** The brain on this device: a session on the remote store. */
export type Brain = {
  /**
   * Admits an input into its journal. Resolves false when the brain claimed a message past the
   * first `after` rows of the inbox, which this device had not read, since that message may carry
   * the same input (F7).
   */
  admit(command: Command, after: number): Promise<boolean>
  close(): Promise<void>
  /** Settles once the brain stopped, for any reason. */
  closed: Promise<void>
}

/** What the sync tells the session. */
export type Host = {
  /** Whether the connection to the remote store stands, with the error that ended it. */
  connection(online: boolean, error?: unknown): void
  /** Reports an error that does not end the session. */
  fail(error: unknown): void
  /**
   * Opens the brain on `store`, or resolves `undefined` when another process holds the lease.
   * Absent on a device that only follows.
   */
  lead: ((store: Store.Store) => Promise<Brain | undefined>) | undefined
}

/** The device's lease lasts this long past a process that stopped without a release. */
const deviceLeaseMs = 10_000
/** How often the sync looks at the clock, since a lease ends without a row. */
const tickMs = 1000
/** How often a device asks the server for a brain. */
const wakeMs = 5000

/** What {@link create} needs. */
export type Options = {
  host: Host
  id: string
  inboxModule: Inbox.Module
  /** `limits.pending`. */
  limit: number
  local: Store.Store
  module: Remote.Module
  remote: Store.Store
  view: View
}

/** What the view does with rows of the device's store. */
export type View = {
  /** Rows of the log's copy, from position `from`. */
  log(rows: readonly string[], from: number): void
  /** A row of the pending list, whose id is its position plus one. */
  pending(row: PendingRow, id: number): void
  /** The requests the log's copy names, of `requestIds`. */
  shown(requestIds: readonly string[]): readonly string[]
}

/** The device's side of a shared session. */
export type Follow = {
  /** Whether the brain runs on this device. */
  brain(): Brain | undefined
  close(): Promise<void>
  /**
   * Sends a command that names a request the brain holds, such as a cancel, and resolves with the
   * brain's answer, or `undefined` when none arrives in time. Nothing keeps it for later.
   */
  command(command: Named): Promise<string | undefined>
  /**
   * Keeps an input. Resolves with why the pending list does not take it: it is full (F8), or the
   * input is longer than a server takes.
   */
  keep(command: Command): Promise<'pending-full' | 'too-large' | undefined>
  /** Takes back an input. Resolves false once an attempt to send it began, since it may run. */
  withdraw(requestId: string): Promise<boolean>
}

/** A command that a device sends without keeping it. */
export type Named =
  | ({ request_id: string; type: 'move' | 'replace' | 'steer' } & Record<string, string>)
  | { note: boolean; request_id: string; type: 'cancel' }
  | { agent: number; request_id: string; steer: boolean; text: string; type: 'agent' }
  | { model: string; type: 'switch' }

/** Reads what the device holds, reports it, and starts to sync. */
export async function create(options: Options): Promise<Follow> {
  const { id, inboxModule, local, module, view } = options
  const ended = new AbortController()
  const { signal } = ended
  const list = Remote.device(module, { pending: options.limit })
  const scope = `pending/${id}`
  let length = 0

  function pending(rows: readonly string[], from: number) {
    for (const [i, row] of rows.entries()) {
      // A tail and an append in this process may both report a row.
      if (from + i !== list.pending.length()) continue
      list.pending.ingest(row)
      view.pending(JSON.parse(row) as PendingRow, from + i + 1)
    }
  }
  function log(rows: readonly string[], from: number) {
    if (from > length) return
    const fresh = rows.slice(length - from)
    if (fresh.length === 0) return
    const start = length
    length += fresh.length
    view.log(fresh, start)
  }

  async function catchUp(read: { from: () => number; heard: typeof log; scope: string }) {
    for (;;) {
      const from = read.from()
      const rows = await local.read(read.scope, from, 256)
      read.heard(rows, from)
      if (rows.length < 256) return
    }
  }
  const isBase = (row: string) => Remote.isPendingBase(module, row)
  const base = await Inbox.seek(local, { isBase, scope })
  if (base !== undefined) list.pending.begin(base)
  const sources = [
    { from: () => length, heard: log, scope: `log/${id}` },
    { from: () => list.pending.length(), heard: pending, scope },
  ]
  for (const source of sources) await catchUp(source)
  const tails = sources.map((source) => Rows.tail(local, { ...source, signal }))

  /** Appends a row to the pending list, or reads the rows that came first and resolves false. */
  async function write(row: string): Promise<boolean> {
    const at = list.pending.length()
    try {
      await local.append(scope, at, [row])
    } catch (error) {
      if (!(error instanceof Store.ConflictError)) throw error
      await catchUp(sources[1]!)
      return false
    }
    pending([row], at)
    current?.added(row, at)
    return true
  }

  let current: Sync | undefined
  const syncing = (async () => {
    while (!signal.aborted) {
      const sessionId = `pending/${id}`
      try {
        const owner = await Inbox.acquire({
          leaseMs: deviceLeaseMs,
          module: inboxModule,
          sessionId,
          store: local,
        })
        if (owner) {
          current = sync({ ...options, log, owner, pending, signal })
          await current.done
        }
      } catch (error) {
        if (!(error instanceof Inbox.LeaseLostError)) options.host.fail(error)
      }
      current = undefined
      await Rows.pause(tickMs, signal)
    }
  })()

  return {
    brain: () => current?.brain(),
    async close() {
      ended.abort()
      await syncing
      await Promise.all(tails)
      list.close()
    },
    command: (command) => ask(options, { command: JSON.stringify(command), signal }),
    async keep(command) {
      for (;;) {
        const added = list.add(JSON.stringify(command), current?.ready() ?? false)
        // Another process of the device kept the request first.
        if (added === 'kept') return undefined
        if (typeof added === 'string') return added
        if (await write(added.row)) return undefined
      }
    },
    async withdraw(requestId) {
      for (;;) {
        const plan = list.withdraw(requestId)
        if (plan.kind === 'none') return false
        // The row of another process or of the sync came first, such as the mark of an attempt.
        if (await write(plan.text)) return true
      }
    },
  }
}

/** How long a device waits for the brain's answer to a command. */
const answerMs = 30_000

/** Sends a command to the session's inbox and waits for the answer. */
async function ask(
  options: Options,
  input: { command: string; signal: AbortSignal },
): Promise<string | undefined> {
  const { id, inboxModule, remote } = options
  const { command } = input
  const signal = AbortSignal.any([input.signal, AbortSignal.timeout(answerMs)])
  if (!remote.send)
    return Inbox.send({ command, module: inboxModule, sessionId: id, signal, store: remote })
  const seq = await remote.send(id, command)
  if (seq === undefined) return 'inbox-full'
  let answer: string | undefined
  const ended = new AbortController()
  let at = seq
  await Rows.tail(remote, {
    from: () => at,
    heard(rows) {
      at += rows.length
      for (const row of rows) {
        const read = JSON.parse(row) as { answer?: number; text?: string }
        if (read.answer !== seq) continue
        answer = read.text
        return ended.abort()
      }
    },
    scope: `inbox/${id}`,
    signal: AbortSignal.any([signal, ended.signal]),
  })
  return answer
}

type Sync = {
  /** Another part of this process appended a pending row. */
  added(row: string, at: number): void
  brain(): Brain | undefined
  /** Whether an input kept now goes to the server at once. */
  ready(): boolean
  /** Settles once `signal` aborted, or rejects when the device's lease passed on. */
  done: Promise<void>
}

/** Syncs the session while this process holds the device's lease. */
function sync(
  options: Options & {
    log: (rows: readonly string[], from: number) => void
    owner: Inbox.Owner
    pending: (rows: readonly string[], from: number) => void
    signal: AbortSignal
  },
): Sync {
  const { host, id, inboxModule, limit, local, module, owner, remote, view } = options
  const device = Remote.device(module, { pending: limit })
  const ended = new AbortController()
  const signal = AbortSignal.any([options.signal, ended.signal])
  const inbox = `inbox/${id}`
  let brain: Brain | undefined
  let brainAt = 0
  let changed = () => {}
  let copied = 0
  let copying = Promise.resolve()
  let follows = false
  let online = false
  let read = false
  /** The file on its way to the server, with the rows that arrived. */
  let sending: { at: number; id: number; scope: string } | undefined
  let wokeAt = -Infinity

  function added(row: string, at: number) {
    if (at !== device.pending.length()) return
    device.pending.ingest(row)
    changed()
  }
  function heard(rows: readonly string[], from: number) {
    for (const [i, row] of rows.entries())
      if (from + i === device.inbox.length()) device.inbox.ingest(row)
    changed()
  }

  /** Appends a row that marks or ends an input to the device's list. */
  async function settle(first: Remote.Plan) {
    let plan = first
    while (plan.kind === 'drop' || plan.kind === 'refuse' || plan.kind === 'mark') {
      const at = device.pending.length()
      try {
        await owner.store.append(`pending/${id}`, at, [plan.text])
      } catch (error) {
        if (!(error instanceof Store.ConflictError)) throw error
        // Another process of the device kept or took back an input meanwhile.
        await readPending()
        plan = device.again(plan.text)
        continue
      }
      options.pending([plan.text], at)
      added(plan.text, at)
      return
    }
  }

  async function readPending() {
    const from = device.pending.length()
    for (const [i, row] of (await local.read(`pending/${id}`, from, 256)).entries())
      added(row, from + i)
  }

  /** Joins rows of the remote log to the copy (F6), one batch at a time. */
  function join(rows: readonly string[], from: number): Promise<void> {
    const joined = copying.then(async () => {
      const plan = device.rows(from, rows.length)
      if (plan.kind === 'read') throw new GapError()
      if (plan.kind !== 'copy') return
      const fresh = rows.slice(plan.value)
      await owner.store.append(`log/${id}`, copied, fresh)
      copied += fresh.length
      device.copied(copied)
      options.log(fresh, copied - fresh.length)
      for (const row of fresh) await settle(device.show(row))
      changed()
    })
    copying = joined.catch(() => {})
    return joined
  }

  /** The remote store as the brain on this device writes it: a row that landed is copied. */
  function observed(): Store.Store {
    const landed = (scope: string, rows: readonly string[], at: number) => {
      if (scope === inbox) heard(rows, at)
      // The tail reads the rows again if this copy fails.
      if (scope === `log/${id}`) join(rows, at).catch(() => {})
    }
    return {
      ...remote,
      async append(scope, expected, rows) {
        if (scope === inbox && expected === 0 && !remote.send) await Rows.index(remote, id)
        await remote.append(scope, expected, rows)
        landed(scope, rows, expected)
      },
      async appendFenced(scope, expected, rows, fence) {
        await remote.appendFenced!(scope, expected, rows, fence)
        landed(scope, rows, expected)
      },
    }
  }

  async function lead() {
    if (!host.lead || follows || brain || !read || device.live(Date.now()) || Date.now() < brainAt)
      return
    const opened = await host.lead(observed()).catch((error: unknown) => {
      // The connection reports an outage. Anything else fails each time, so the device follows.
      if (!(error instanceof Store.RemoteError)) {
        follows = true
        host.fail(error)
      }
      return undefined
    })
    brainAt = Date.now() + Rows.jitter(tickMs)
    if (!opened) return
    if (signal.aborted) return opened.close()
    brain = opened
    device.hold(true)
    void opened.closed.then(() => {
      if (brain !== opened) return
      brain = undefined
      brainAt = Date.now() + Rows.jitter(tickMs)
      device.hold(false)
      changed()
    })
  }

  /**
   * Sends an input's message. Without a server to queue it, the append lands only when this device
   * read every row before it. A successor may have reported the input as refused already, so the
   * device's lease comes first (F7). One that takes the lease after that sends its message past
   * `at`, so the append here conflicts, or the server or this device's brain finds that message.
   */
  async function send(plan: Remote.Plan): Promise<boolean> {
    const at = device.inbox.length()
    await owner.confirm()
    try {
      if (remote.send) {
        const { msg } = JSON.parse(plan.text) as { msg: Command }
        const seq = await remote.send(id, JSON.stringify(msg), at)
        if (seq === undefined) return false
        // The row usually follows the last one this device read. Otherwise the rows up to it come
        // first, or the next step would send the input again.
        if (device.inbox.length() === seq - 1) heard([plan.text], seq - 1)
        while (device.inbox.length() < seq && !signal.aborted) {
          const from = device.inbox.length()
          heard(await remote.read(inbox, from, 256), from)
        }
        return true
      }
      if (at === 0) await Rows.index(remote, id)
      await remote.append(inbox, at, [plan.text])
      heard([plan.text], at)
      return true
    } catch (error) {
      if (error instanceof Store.ConflictError) {
        heard(await remote.read(inbox, at, 256), at)
        return true
      }
      const refused = error instanceof Store.RemoteError && error.final
      if (!refused || error.code === 'unauthorized') return false
      return deny(plan.id, error.code)
    }
  }

  /**
   * Copies a file's rows to the server, after those it holds (F10). Resolves false when a retry
   * should wait. The user may take back the input between two rows.
   */
  async function upload(plan: Remote.Plan): Promise<boolean> {
    const scope = `file/${id}/${plan.text}`
    try {
      if (sending?.id !== plan.id || sending.scope !== scope) {
        const at = await Files.held(remote, { rows: plan.value, scope })
        sending = { at, id: plan.id, scope }
      }
      if (sending.at < plan.value) {
        const rows = await local.read(scope, sending.at, 1)
        // The device lost the file, which nothing brings back.
        if (rows.length === 0) return deny(plan.id, 'file-missing')
        await remote.append(scope, sending.at, rows)
        sending.at++
        await owner.hold()
      }
    } catch (error) {
      const refused = error instanceof Store.RemoteError && error.final
      if (!refused && !(error instanceof Store.ConflictError || error instanceof Store.RemoteError))
        throw error
      // Another process of the device sent the row, or the call failed on the way.
      if (!refused) sending = undefined
      if (!refused) return error instanceof Store.ConflictError
      return error.code === 'unauthorized' ? false : deny(plan.id, error.code)
    }
    if (sending.at < plan.value) return true
    sending = undefined
    device.uploaded(plan.id)
    return true
  }

  /** Reports an input as refused, unless an earlier message may have run it. */
  async function deny(inputId: number, code: string): Promise<boolean> {
    const refusal = device.deny(inputId, code)
    await settle(refusal)
    return refusal.kind !== 'none'
  }

  /** Carries out the device's next steps. Resolves false when a retry should wait. */
  async function step(): Promise<boolean> {
    for (;;) {
      // A step before the inbox was read would count as a message on its way.
      if (signal.aborted || !read) return true
      const plan = device.next(Date.now(), online)
      if (plan.kind === 'none') return true
      if (plan.kind === 'wake') {
        if (performance.now() - wokeAt < wakeMs) return true
        wokeAt = performance.now()
        await remote.wake?.(id).catch(() => {})
        return true
      }
      if (plan.kind === 'send') {
        if (!(await send(plan))) return false
      } else if (plan.kind === 'upload') {
        if (!(await upload(plan))) return false
      } else if (plan.kind === 'admit') {
        const after = device.inbox.length()
        await owner.confirm()
        // The brain may stop meanwhile, which `hold` reports to the device.
        if (!brain) continue
        try {
          if (!(await brain.admit(JSON.parse(plan.text) as Command, after))) return false
        } catch (error) {
          // The files did not arrive from the server, which says nothing about the input.
          if (error instanceof Store.RemoteError && !error.final) return false
          const code = (error as { code?: unknown }).code
          if (typeof code !== 'string') return false
          if (!(await deny(plan.id, code))) return false
          continue
        }
        await settle(device.direct(plan.id))
      } else await settle(plan)
    }
  }

  async function open() {
    const isPending = (row: string) => Remote.isPendingBase(module, row)
    const base = await Inbox.seek(local, { isBase: isPending, scope: `pending/${id}` })
    if (base !== undefined) device.pending.begin(base)
    const names: string[] = []
    for (;;) {
      const from = device.pending.length()
      const rows = await local.read(`pending/${id}`, from, 256)
      for (const [i, row] of rows.entries()) {
        added(row, from + i)
        const kept = JSON.parse(row) as Partial<{ add: Command }>
        if (kept.add) names.push(kept.add.request_id)
      }
      if (rows.length < 256) break
    }
    device.start()
    for (let rows = [''], from = 0; rows.length > 0; copied += rows.length, from = copied) {
      rows = [...(await local.read(`log/${id}`, from, 256))]
      options.log(rows, from)
    }
    device.copied(copied)
    for (const request_id of view.shown(names)) device.show(JSON.stringify({ request_id }))
  }

  async function run() {
    await open()
    const follow = (input: { from: () => number; heard: typeof heard; scope: string }) =>
      Rows.tail(remote, { ...input, signal })
    const tails = [
      Rows.tail(remote, {
        from: () => copied,
        heard: join,
        scope: `log/${id}`,
        signal,
        state(standing, error) {
          if (online !== standing || error) host.connection(standing, error)
          online = standing
          changed()
        },
      }),
      Rows.tail(local, {
        from: () => device.pending.length(),
        heard: (rows, from) => rows.forEach((row, i) => added(row, from + i)),
        scope: `pending/${id}`,
        signal,
      }),
      (async () => {
        for (let attempt = 0; !signal.aborted && !read; attempt++) {
          try {
            const isBase = (row: string) => Inbox.isBase(inboxModule, row)
            const start = await Inbox.seek(remote, { isBase, scope: inbox })
            if (start !== undefined) device.inbox.begin(start)
            for (;;) {
              const from = device.inbox.length()
              const rows = await remote.read(inbox, from, 256)
              heard(rows, from)
              if (rows.length < 256) break
            }
            read = true
            changed()
          } catch {
            await Rows.pause(Rows.jitter(Math.min(5000, 100 * 2 ** attempt)), signal)
          }
        }
        await follow({ from: () => device.inbox.length(), heard, scope: inbox })
      })(),
    ]
    // A tail that fails, such as on a lost device lease, ends the sync.
    const failed = Promise.all(tails).then(() => {})
    const abort = () => changed()
    signal.addEventListener('abort', abort)
    try {
      for (let attempt = 0; !signal.aborted;) {
        const wake = new Promise<void>((resolve) => (changed = resolve))
        await owner.hold()
        await lead()
        const settled = await step()
        attempt = settled ? 0 : attempt + 1
        if (!settled) await Rows.pause(Rows.jitter(Math.min(5000, 100 * 2 ** attempt)), signal)
        const tick = Rows.pause(tickMs, signal)
        await Promise.race([wake, tick, failed.then(() => tick)])
      }
    } finally {
      signal.removeEventListener('abort', abort)
      ended.abort()
      await brain?.close()
      await Promise.allSettled([...tails, copying])
      await owner.release()
      device.close()
    }
  }

  return { added, brain: () => brain, done: run(), ready: () => online && read }
}

/** Rows of the log arrived past the end of the copy, so the log is read again. */
class GapError extends Error {
  override readonly name = 'Follow.GapError'
}
