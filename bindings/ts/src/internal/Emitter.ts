/**
 * The typed event emitter that every instance carries, with eventemitter3's surface and none of
 * its code, since the package has no runtime dependencies.
 * @module
 */

/** Maps each event name to the value its listeners receive. */
export type EventMap = Record<string, unknown>

/** A listener of one event. */
export type Listener<value> = (value: value) => void

/** The emitter members an instance exposes. `emit` stays private to the instance. */
export type Emitter<eventMap extends EventMap> = {
  /** Adds `listener` for `event`. */
  addListener<event extends keyof eventMap>(event: event, listener: Listener<eventMap[event]>): void
  /** The number of listeners of `event`. */
  listenerCount(event: keyof eventMap): number
  /** Removes `listener` from `event`. */
  off<event extends keyof eventMap>(event: event, listener: Listener<eventMap[event]>): void
  /** Adds `listener` for `event`. */
  on<event extends keyof eventMap>(event: event, listener: Listener<eventMap[event]>): void
  /** Adds `listener` for the next `event` only. */
  once<event extends keyof eventMap>(event: event, listener: Listener<eventMap[event]>): void
  /** Removes every listener, or every listener of `event`. */
  removeAllListeners(event?: keyof eventMap | undefined): void
  /** Removes `listener` from `event`. */
  removeListener<event extends keyof eventMap>(
    event: event,
    listener: Listener<eventMap[event]>,
  ): void
}

/** The names an instance cannot give a plugin namespace or a built-in member. */
export const members = [
  'addListener',
  'listenerCount',
  'off',
  'on',
  'once',
  'removeAllListeners',
  'removeListener',
] as const

/**
 * What an emitter's `error` listeners receive when a listener of `event` throws. An event map
 * that declares `error` with this type receives each throw. Without it, the throw is dropped.
 */
export type ListenerError = { error: unknown; event: string }

/** One registered listener, and whether it runs once. */
type Entry = { listener: Listener<never>; once: boolean }

/**
 * Returns an emitter and the `emit` function that only its owner holds. A listener that throws
 * stops neither the emit nor its caller, as an `EventTarget` reports a listener's exception and
 * dispatches on: the throw goes to the `error` listeners, and the next listener runs.
 */
export function create<eventMap extends EventMap>(): create.ReturnType<eventMap> {
  // Lists are replaced, never mutated, so an emit iterates a stable list while listeners change.
  const entries = new Map<keyof eventMap, readonly Entry[]>()

  function add(event: keyof eventMap, entry: Entry) {
    entries.set(event, [...(entries.get(event) ?? []), entry])
  }

  /** Removes the entries of `event` that `drop` matches. */
  function removeWhere(event: keyof eventMap, drop: (entry: Entry) => boolean) {
    const kept = (entries.get(event) ?? []).filter((entry) => !drop(entry))
    if (kept.length === 0) entries.delete(event)
    else entries.set(event, kept)
  }

  /** Removes every entry of `listener`, as eventemitter3's `removeListener` without `once`. */
  const remove = (event: keyof eventMap, listener: Listener<never>) =>
    removeWhere(event, (entry) => entry.listener === listener)

  /** Calls each listener of `event`, and returns the throws. */
  function call(event: keyof eventMap, value: unknown): unknown[] {
    const thrown: unknown[] = []
    for (const entry of entries.get(event) ?? []) {
      // Only the entry that fired goes, so an `on` of the same listener keeps it.
      if (entry.once) removeWhere(event, (other) => other === entry)
      try {
        ;(entry.listener as Listener<unknown>)(value)
      } catch (error) {
        thrown.push(error)
      }
    }
    return thrown
  }

  return {
    emit(event, value) {
      const thrown = call(event, value)
      // An `error` listener's own throw is dropped, so a report never loops.
      if (event === 'error') return
      for (const error of thrown) call('error', { error, event: String(event) })
    },
    emitter: {
      addListener: (event, listener) => add(event, { listener, once: false }),
      listenerCount: (event) => entries.get(event)?.length ?? 0,
      off: (event, listener) => remove(event, listener),
      on: (event, listener) => add(event, { listener, once: false }),
      once: (event, listener) => add(event, { listener, once: true }),
      removeAllListeners: (event) =>
        event === undefined ? entries.clear() : void entries.delete(event),
      removeListener: (event, listener) => remove(event, listener),
    },
  }
}

/** Types of {@link create}. */
export declare namespace create {
  type ReturnType<eventMap extends EventMap> = {
    emit<event extends keyof eventMap>(event: event, value: eventMap[event]): void
    emitter: Emitter<eventMap>
  }
}
