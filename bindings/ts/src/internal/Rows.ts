/**
 * Waits for rows of a store's scope: with the store's own `wait` where it has one, and otherwise
 * by reading every 100 ms.
 * @module
 */
import * as Store from '../Store.js'

/** The fewest milliseconds between two reads of a store without `wait`. */
export const pollMs = 100

/** Resolves once `scope` holds more than `length` rows. Rejects when `signal` aborts. */
export async function wait(
  store: Store.Store,
  options: { length: number; scope: string; signal: AbortSignal },
): Promise<void> {
  const { length, scope, signal } = options
  if (store.wait) return store.wait(scope, length, signal)
  for (;;) {
    signal.throwIfAborted()
    if ((await store.read(scope, length, 1)).length) return
    await pause(pollMs, signal)
  }
}

/** Waits `ms`, or until `signal` aborts. */
export function pause(ms: number, signal: AbortSignal): Promise<void> {
  return new Promise((resolve) => {
    const done = () => {
      clearTimeout(timer)
      signal.removeEventListener('abort', done)
      resolve()
    }
    const timer = setTimeout(done, ms)
    if (signal.aborted) done()
    else signal.addEventListener('abort', done)
  })
}

/** Tells the waiters of a scope in this process that it grew. */
export function changes() {
  const waiting = new Map<string, Set<() => void>>()
  return {
    /** The next change of `scope`, or the abort of `signal`. `stop` forgets it. */
    next(scope: string, signal: AbortSignal): { promise: Promise<void>; stop: () => void } {
      const waiters = waiting.get(scope) ?? new Set()
      waiting.set(scope, waiters)
      let done = () => {}
      const promise = new Promise<void>((resolve) => (done = resolve))
      waiters.add(done)
      signal.addEventListener('abort', done)
      return {
        promise,
        stop() {
          signal.removeEventListener('abort', done)
          waiters.delete(done)
          if (waiters.size === 0 && waiting.get(scope) === waiters) waiting.delete(scope)
        },
      }
    },
    wake(scope: string) {
      for (const done of waiting.get(scope) ?? []) done()
    },
  }
}

/** Yields the rows of a scope from `from` on, over one connection where the store has one. */
export async function* follow(
  store: Store.Store,
  options: { from: number; scope: string; signal: AbortSignal },
): AsyncGenerator<readonly string[], void, undefined> {
  const { scope, signal } = options
  if (store.follow) {
    yield* store.follow(scope, options.from, signal)
    return
  }
  let from = options.from
  for (let first = true; !signal.aborted; first = false) {
    const rows = await store.read(scope, from, 256)
    if (rows.length === 0) {
      if (first) yield []
      await wait(store, { length: from, scope, signal })
      continue
    }
    from += rows.length
    yield rows
  }
}

/**
 * Calls `heard` with the rows of a scope from `from` on, in order, until `signal` aborts, and
 * connects again with growing, jittered waits when the store cuts it off. `state` reports whether
 * the connection stands, with the error that ended it. Rejects only when `heard` does.
 */
export async function tail(
  store: Store.Store,
  options: {
    from: () => number
    heard: (rows: readonly string[], from: number) => void | Promise<void>
    scope: string
    signal: AbortSignal
    state?: (online: boolean, error?: unknown) => void
  },
): Promise<void> {
  const { heard, scope, signal, state } = options
  for (let attempt = 0; !signal.aborted; attempt++) {
    let from = options.from()
    let failure: unknown
    const batches = follow(store, { from, scope, signal })
    try {
      for (;;) {
        const next = await batches.next().catch((error: unknown) => {
          failure = error
          return undefined
        })
        if (!next || next.done || signal.aborted) break
        attempt = 0
        state?.(true)
        if (next.value.length === 0) continue
        await heard(next.value, from)
        from += next.value.length
      }
    } finally {
      await batches.return().catch(() => {})
    }
    if (signal.aborted) return
    state?.(false, failure)
    await pause(jitter(Math.min(5000, 100 * 2 ** attempt)), signal)
  }
}

/** A random wait between half of `ms` and all of it, so devices do not retry in step. */
export function jitter(ms: number): number {
  return ms * (0.5 + crypto.getRandomValues(new Uint32Array(1))[0]! / 2 ** 33)
}

/** Adds a session to the `sessions` index. A session may stand there twice. */
export async function index(store: Store.Store, sessionId: string): Promise<void> {
  const row = JSON.stringify({ session: sessionId, at: Date.now() })
  let length = 0
  for (;;) {
    for (;;) {
      const rows = await store.read('sessions', length, 256)
      length += rows.length
      if (rows.length < 256) break
    }
    try {
      return await store.append('sessions', length, [row])
    } catch (error) {
      if (!(error instanceof Store.ConflictError)) throw error
    }
  }
}

/**
 * Yields the rows of `scope`: first those of the copy in `local`, then each one `remote` has past
 * them, which joins the copy before it is yielded. With `live` false it ends once the copy holds
 * every row there was. An outage pauses it, and `offline` runs.
 */
export async function* copy(
  stores: { local: Store.Store; remote: Store.Store },
  options: { live: boolean; offline?: () => void; scope: string; signal: AbortSignal },
): AsyncGenerator<readonly string[], void, undefined> {
  const { local, remote } = stores
  const { live, scope, signal } = options
  let length = 0
  async function* held() {
    for (;;) {
      const rows = await local.read(scope, length, 256)
      length += rows.length
      if (rows.length > 0) yield rows
      if (rows.length < 256) return
    }
  }
  yield* held()
  for (let attempt = 0; !signal.aborted; attempt++) {
    try {
      for (;;) {
        const rows = await remote.read(scope, length, 256)
        if (rows.length === 0) {
          if (!live) return
          attempt = 0
          await wait(remote, { length, scope, signal })
          continue
        }
        try {
          await local.append(scope, length, rows)
          length += rows.length
          yield rows
        } catch (error) {
          if (!(error instanceof Store.ConflictError)) throw error
          // Another process of this device copied them first.
          yield* held()
        }
      }
    } catch (error) {
      if (signal.aborted) return
      if (error instanceof Store.RemoteError && error.final) throw error
      options.offline?.()
      if (!live) return
      await pause(jitter(Math.min(5000, 100 * 2 ** attempt)), signal)
    }
  }
}
