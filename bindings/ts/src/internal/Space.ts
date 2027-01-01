/**
 * One namespace of a store server: its view of the store, its channel, and the fallback brains of
 * its sessions. A space lives while a request, a stream, a brain, or a lease's deadline needs it.
 *
 * The server starts a brain in three cases: an input lands for a session whose lease nobody holds,
 * a device asks with `wake`, or a lease reaches its deadline without a release (`specs/009-follow`
 * F9).
 * @module
 */
import * as Channel from '../Channel.js'
import * as Client from '../Client.js'
import type * as Event from '../Event.js'
import type { server } from '../plugins/server.js'
import * as Session from '../Session.js'
import * as Store from '../Store.js'
import * as Inbox from './Inbox.js'
import * as Live from './Live.js'
import * as Remote from './Remote.js'
import * as Rows from './Rows.js'

/** One namespace of a server. */
export type Space = {
  /** Carries messages between the namespace's callers and its fallback brains. */
  readonly channel: Channel.Channel
  /** Stops the fallback brains, and starts no other. Resolves once they released their leases. */
  end(): Promise<void>
  /** Keeps the space until the returned function runs. */
  hold(): () => void
  /** Whether an append may land, by `src/remote/rules.blood`. */
  mayAppend(append: {
    expected: number
    fence: string
    rows: readonly string[]
    scope: string
    session: string | undefined
  }): Promise<boolean>
  /** Whether a route of `session` may read `scope`. */
  mayRead(read: { scope: string; session?: string | undefined }): Promise<boolean>
  /**
   * Runs on the sessions that a stopped server left in the middle: each whose last lease was not
   * released, or whose inbox holds a message.
   */
  recall(): Promise<void>
  /**
   * Queues a command in a session's inbox and resolves its row's position plus one, or
   * `undefined` when the inbox is full. With `requestId`, a message of that request past the
   * `after` rows its sender read stands for this one.
   */
  send(input: {
    after: number
    command: string
    requestId: string | undefined
    sessionId: string
  }): Promise<number | undefined>
  /** The namespace's scopes of the client's store. */
  readonly store: Store.Store
  /** Runs `fn` with the space held. */
  using<value>(fn: () => Promise<value>): Promise<value>
  /** Runs a session unless some process holds its lease. */
  wake(sessionId: string): void
}

/** Types of {@link create}. */
export declare namespace create {
  type Options = {
    background: ((work: Promise<void>) => void) | undefined
    brain: boolean
    /** Runs once nothing needs the space. */
    done: () => void
    host: server.Host | undefined
    idleMs: number | undefined
    module: Remote.Module
    /** `undefined` for the whole store. */
    namespace: string | undefined
  }
}

/** A session's lease as this server heard it. `release` lets the space go. */
type Lease = { release: () => void; timer: ReturnType<typeof setTimeout>; until: number }

/** A session's inbox as the server read it, and the sends that use it. */
type Queue = { inbox: Remote.Device; sending: number }

/** The most inboxes a space keeps open between sends. */
const maxInboxes = 256

/** A lease that ended this long ago is over on every clock the owner's margin allows. */
const expiredMs = 250
/** How long a session waits after its brain failed, and a namespace after its recall did. */
const retryMs = 2000
/** The most milliseconds between two calls of a host's `rest`. */
const restMs = 1000

/** Creates the space of one namespace of `client`'s store. */
export function create(client: Client.Client, options: create.Options): Space {
  const { brain, host, idleMs, module, namespace } = options
  const internal = client[Client.internal]
  /** The unfinished texts of each open session. */
  const texts = new Set<ReturnType<typeof Live.keep>>()
  const messages = Channel.memory()
  const channel = Channel.from({
    publish: messages.publish,
    // A new subscriber first gets the unfinished texts of its topic. A piece on its way may repeat
    // their end, which it skips.
    subscribe(topic, listener) {
      const stop = messages.subscribe(topic, listener)
      for (const text of texts) {
        const message = text.message(topic)
        if (message !== undefined) listener(message)
      }
      return stop
    },
  })
  /** When each lease ends, for the sessions whose holder this server heard from. */
  const leases = new Map<string, Lease>()
  /** The sessions a fallback brain runs, and whether one was asked for meanwhile. */
  const running = new Map<string, { again: boolean; work: Promise<void> }>()
  /** The inboxes this server sent to, as it last read them. The one sent to last is last. */
  const inboxes = new Map<string, Queue>()
  let ended = false
  let holds = 0
  /** The next recall, after one that failed. */
  let recalling: { release: () => void; timer: ReturnType<typeof setTimeout> } | undefined
  /** The clients of the open sessions, each on this space's store. */
  const runners = new Set<Client.Client>()

  function hold() {
    holds++
    let held = true
    return () => {
      if (!held) return
      held = false
      if (--holds > 0) return
      for (const queue of inboxes.values()) queue.inbox.close()
      inboxes.clear()
      options.done()
    }
  }

  const store: Store.Store = view(internal.store, {
    // The index comes first, so a crash between the two leaves a session that is listed.
    indexed: (sessionId) => Rows.index(store, sessionId),
    landed(scope, rows, at) {
      if (!scope.startsWith('inbox/')) return
      const sessionId = scope.slice('inbox/'.length)
      const inbox = inboxes.get(sessionId)?.inbox
      if (inbox?.inbox.length() === at) for (const row of rows) inbox.inbox.ingest(row)
      heard(sessionId, rows)
    },
    place: (scope) =>
      namespace === undefined ? scope : Remote.place(module, { namespace, scope }),
  })

  /** The server's view of a session's inbox, read from its last lease on. */
  async function queueOf(sessionId: string): Promise<Queue> {
    const known = inboxes.get(sessionId)
    if (known) {
      inboxes.delete(sessionId)
      inboxes.set(sessionId, known)
      return known
    }
    const inboxModule = await internal.inboxModule()
    const start = await Inbox.seek(store, {
      isBase: (row) => Inbox.isBase(inboxModule, row),
      scope: `inbox/${sessionId}`,
    })
    // Another send may have opened it meanwhile.
    const raced = inboxes.get(sessionId)
    if (raced) return raced
    const queue: Queue = { inbox: Remote.device(module, { pending: 1 }), sending: 0 }
    if (start !== undefined) queue.inbox.inbox.begin(start)
    inboxes.set(sessionId, queue)
    for (const [id, old] of inboxes) {
      if (inboxes.size <= maxInboxes) break
      if (old.sending > 0 || old === queue) continue
      old.inbox.close()
      inboxes.delete(id)
    }
    return queue
  }

  /** The position plus one of the first message at `from` or later that names `requestId`. */
  async function sentAt(scope: string, options: { from: number; requestId: string }) {
    for (let { from } = options; ;) {
      const rows = await store.read(scope, from, 256)
      for (const [i, row] of rows.entries()) {
        if (!row.startsWith('{"msg":')) continue
        const { msg } = JSON.parse(row) as { msg: { request_id?: string; type: string } }
        if (msg.type === 'send' && msg.request_id === options.requestId) return from + i + 1
      }
      if (rows.length < 256) return undefined
      from += rows.length
    }
  }

  /** Reads a session's inbox to its end, and returns the last lease row it read. */
  async function catchUp(sessionId: string, queue: Queue): Promise<string | undefined> {
    const { inbox } = queue.inbox
    let lease: string | undefined
    for (;;) {
      const from = inbox.length()
      const rows = await store.read(`inbox/${sessionId}`, from, 256)
      for (const [i, next] of rows.entries()) if (from + i === inbox.length()) inbox.ingest(next)
      lease = rows.findLast((row) => row.startsWith('{"lease":')) ?? lease
      if (rows.length < 256) return lease
    }
  }

  async function recall(): Promise<void> {
    if (!brain || ended) return
    try {
      await recallAll()
    } catch (error) {
      if (ended) throw error
      const release = hold()
      const timer = setTimeout(() => {
        recalling = undefined
        const work = recall().catch(internal.fail).finally(release)
        options.background?.(work)
      }, retryMs)
      recalling = { release, timer }
      throw error
    }
  }

  async function recallAll(): Promise<void> {
    for (let from = 0; ; from += 256) {
      const rows = await store.read('sessions', from, 256)
      for (const row of rows) {
        const { session: sessionId } = JSON.parse(row) as { session: string }
        const queue = await queueOf(sessionId)
        queue.sending++
        const lease = await catchUp(sessionId, queue).finally(() => queue.sending--)
        const { until } = JSON.parse(lease ?? '{"until":0}') as { until: number }
        if (until !== 0) watch(sessionId, until)
        // A brain takes the lease at once when it can, and else at the deadline.
        if (until !== 0 || queue.inbox.inbox.unclaimed() > 0) wake(sessionId)
      }
      if (rows.length < 256) return
    }
  }

  async function send(input: Parameters<Space['send']>[0]): Promise<number | undefined> {
    const { command, requestId, sessionId } = input
    const queue = await queueOf(sessionId)
    const { inbox } = queue.inbox
    const scope = `inbox/${sessionId}`
    const row = `{"msg":${command}}`
    let fresh = false
    let checked = input.after
    queue.sending++
    try {
      for (;;) {
        const at = inbox.length()
        if (requestId !== undefined && checked < at) {
          const sent = await sentAt(scope, { from: checked, requestId })
          if (sent !== undefined) return sent
          checked = at
        }
        // The rows this server saw decide, since a stale view conflicts and reads the rest.
        if (inbox.unclaimed() < Remote.inboxLimit) {
          try {
            await store.append(scope, at, [row])
            return at + 1
          } catch (error) {
            if (!(error instanceof Store.ConflictError)) throw error
          }
        } else if (fresh) return undefined
        fresh = true
        await catchUp(sessionId, queue)
      }
    } finally {
      queue.sending--
    }
  }

  /** Whether the first row of `owner/<agent>` names `session`. */
  async function owns(session: string, scope: string) {
    const agent = scope.slice(scope.indexOf('/') + 1)
    return (await store.read(`owner/${agent}`, 0, 1))[0] === JSON.stringify(session)
  }

  /** Reads the rows that landed in a session's inbox. */
  function heard(sessionId: string, rows: readonly string[]) {
    if (!brain || ended) return
    const lease = rows.findLast((row) => row.startsWith('{"lease":'))
    if (lease !== undefined) watch(sessionId, (JSON.parse(lease) as { until: number }).until)
    const live = (leases.get(sessionId)?.until ?? 0) > Date.now()
    if (!live && rows.some((row) => row.startsWith('{"msg":'))) wake(sessionId)
  }

  /** Starts a brain once a lease reaches `until`, unless a renewal or a release comes first. */
  function watch(sessionId: string, until: number) {
    const known = leases.get(sessionId)
    clearTimeout(known?.timer)
    if (until === 0) return forget(sessionId)
    schedule(sessionId, { at: until + expiredMs, until })
  }

  /** Starts a brain at `at`, unless a renewal, a release, or a message comes first. */
  function schedule(sessionId: string, options: { at: number; until: number }) {
    if (ended) return
    const { at, until } = options
    const known = leases.get(sessionId)
    clearTimeout(known?.timer)
    const release = known?.release ?? hold()
    const timer = setTimeout(
      () => {
        // The brain takes its hold before the lease lets go, so the server keeps this space.
        const keep = hold()
        forget(sessionId)
        wake(sessionId)
        keep()
      },
      Math.min(0x7fffffff, Math.max(0, at - Date.now())),
    )
    leases.set(sessionId, { release, timer, until })
  }

  function forget(sessionId: string) {
    const known = leases.get(sessionId)
    leases.delete(sessionId)
    known?.release()
  }

  function wake(sessionId: string) {
    if (!brain || ended) return
    const already = running.get(sessionId)
    if (already) {
      already.again = true
      return
    }
    const run = { again: false, work: Promise.resolve() }
    running.set(sessionId, run)
    const release = hold()
    const work = (async () => {
      try {
        do {
          run.again = false
          await serve(sessionId)
        } while (run.again && !ended && (await left(sessionId)))
      } catch (error) {
        // The brain may have failed before it took the lease, so no deadline would start another.
        const until = leases.get(sessionId)?.until ?? 0
        schedule(sessionId, { at: Math.max(until + expiredMs, Date.now() + retryMs), until })
        throw error
      } finally {
        running.delete(sessionId)
        release()
      }
    })()
    const settled = work.catch(internal.fail)
    run.work = settled
    options.background?.(settled)
  }

  /** Whether a session still needs a brain: a message waits, or its last holder did not finish. */
  async function left(sessionId: string): Promise<boolean> {
    const queue = await queueOf(sessionId)
    queue.sending++
    await catchUp(sessionId, queue).finally(() => queue.sending--)
    return leases.has(sessionId) || queue.inbox.inbox.unclaimed() > 0
  }

  /** When the last lease in a session's inbox ends, or 0 once it was released. */
  async function held(sessionId: string): Promise<number> {
    const inboxModule = await internal.inboxModule()
    const scope = `inbox/${sessionId}`
    const start = await Inbox.seek(store, {
      isBase: (row) => Inbox.isBase(inboxModule, row),
      scope,
    })
    let until = 0
    for (let from = start ?? 0; ; from += 256) {
      const rows = await store.read(scope, from, 256)
      const lease = rows.findLast((row) => row.startsWith('{"lease":'))
      if (lease !== undefined) until = (JSON.parse(lease) as { until: number }).until
      if (rows.length < 256) return until
    }
  }

  /** Runs one session until nothing is left of it. */
  async function serve(sessionId: string) {
    const run = { namespace, sessionId }
    const opened = host ? await host.open(run) : {}
    if (!opened) return
    const { client: named = client, ...settings } = opened
    const runner = Client.fork(named, {
      channel,
      opening: (session) => hear({ run, session }),
      store,
    })
    runners.add(runner)
    let kept: ReturnType<typeof Live.keep> | undefined
    let resting: ReturnType<typeof setInterval> | undefined
    try {
      const session = await Session.create(runner, { ...settings, id: sessionId, inbox: true })
      if (ended) return await session.dispose()
      const from = crypto.randomUUID()
      // It hears each piece before the channel does, so a new subscriber misses none.
      kept = Live.keep(session, { from })
      texts.add(kept)
      Live.pipe(session, { channel, from })
      if (host?.rest) {
        const rest = () => guard(() => host.rest?.({ ...run, session }))
        session.on('events', rest)
        session.on('child', rest)
        rest()
        resting = setInterval(rest, restMs)
      }
      await Session.retire(session, { idleMs })
    } catch (error) {
      if (!(error instanceof Session.LeaseHeldError)) throw error
      // Another process runs the session, until its lease ends. This server heard no row of a
      // holder that appends elsewhere, or that took the lease before this server started.
      if (!leases.has(sessionId)) watch(sessionId, await held(sessionId))
    } finally {
      clearInterval(resting)
      if (kept) texts.delete(kept)
      await Client.dispose(runner)
      runners.delete(runner)
      guard(() => host?.close?.(run))
    }
  }

  /** Runs a callback of the host, whose error must not end the session. */
  function guard(fn: () => void) {
    try {
      fn()
    } catch (error) {
      internal.fail(error)
    }
  }

  /** Passes a session's events and its agents' to the host. */
  function hear(options: { run: server.Run; session: Session.Session }) {
    const { run, session } = options
    if (!host?.event) return
    const pass = (events: readonly Event.Event[], agent: number) => {
      for (const event of events) {
        // The space's clients stream each session, so no log holds a delta.
        const live = Live.isDelta(event)
        guard(() => host.event?.({ ...run, agent, event, live, session }))
      }
    }
    session.on('events', (events) => pass(events, 0))
    session.on('child', ({ events, id }) => pass(events, id))
    session.on('live', (events) => pass(events, 0))
  }

  return {
    channel,
    async end() {
      ended = true
      clearTimeout(recalling?.timer)
      recalling?.release()
      for (const [sessionId, lease] of leases) {
        clearTimeout(lease.timer)
        forget(sessionId)
      }
      const works = [...running.values()].map((run) => run.work)
      await Promise.all([...runners].map((runner) => Client.dispose(runner)))
      await Promise.all(works)
    },
    hold,
    async mayAppend(append) {
      const { expected, fence, rows, scope, session = '' } = append
      const verdict = Remote.mayAppend(module, { fence, scope, session })
      if (verdict === 'owned') return owns(session, scope)
      if (verdict !== 'claims') return verdict === 'allowed'
      return expected === 0 && rows.length === 1 && rows[0] === JSON.stringify(session)
    },
    async mayRead(read) {
      const { scope, session = '' } = read
      const verdict = Remote.mayRead(module, { scope, session })
      return verdict === 'allowed' || (verdict === 'owned' && owns(session, scope))
    },
    recall,
    send,
    store,
    async using(fn) {
      const release = hold()
      try {
        return await fn()
      } finally {
        release()
      }
    },
    wake,
  }
}

/** The scopes of one namespace of `store`, whose followers hear each append made through it. */
function view(
  store: Store.Store,
  options: {
    indexed: (sessionId: string) => Promise<void>
    landed: (scope: string, rows: readonly string[], at: number) => void
    place: (scope: string) => string
  },
): Store.Store {
  const { indexed, landed, place } = options
  const changes = Rows.changes()
  const at = (fence: Store.Fence) => ({ owner: fence.owner, scope: place(fence.scope) })
  // A stored session's name within its namespace, for the reads that take a session.
  const named = (sessionId: string) => place(`log/${sessionId}`).slice('log/'.length)
  return {
    async append(scope, expected, rows) {
      if (scope.startsWith('inbox/') && expected === 0) await indexed(scope.slice('inbox/'.length))
      await store.append(place(scope), expected, rows)
      changes.wake(scope)
      landed(scope, rows, expected)
    },
    async appendFenced(scope, expected, rows, fence) {
      await store.appendFenced!(place(scope), expected, rows, at(fence))
      changes.wake(scope)
    },
    read: (scope, from, limit) => store.read(place(scope), from, limit),
    ...(store.recovery && { recovery: (sessionId) => store.recovery!(named(sessionId)) }),
    ...(store.treeSnapshot && { treeSnapshot: (scope) => store.treeSnapshot!(place(scope)) }),
    async wait(scope, length, signal) {
      // Another server on the same store may append too, so the store itself is watched as well.
      const heard = changes.next(scope, signal)
      const ended = new AbortController()
      const both = AbortSignal.any([signal, ended.signal])
      try {
        await Promise.race([
          heard.promise,
          Rows.wait(store, { length, scope: place(scope), signal: both }),
        ])
      } finally {
        heard.stop()
        ended.abort()
      }
    },
  }
}
