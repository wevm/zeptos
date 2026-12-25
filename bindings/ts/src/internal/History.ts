/**
 * Reads committed event pages for sessions and standalone stores without loading an engine.
 * @module
 */
import * as Errors from '../Errors.js'
import * as Event from '../Event.js'
import type * as Session from '../Session.js'
import type * as Store from '../Store.js'

/** The tree marks named host requests with this prefix. */
export const childPrefix = 'host-message-id-'

/** The tree needs the D-9 prefix, but the host addresses the request by its caller id. */
export function childEvent(row: string): Event.Event {
  const wire = JSON.parse(row) as Event.Wire
  const publicId = (id: string) => (id.startsWith(childPrefix) ? id.slice(childPrefix.length) : id)
  const field = wire.type === 'run.steered' ? 'message_id' : 'request_id'
  const nested = wire.payload[field]
  return Event.fromWire({
    ...wire,
    request_id: publicId(wire.request_id),
    payload:
      typeof nested === 'string' ? { ...wire.payload, [field]: publicId(nested) } : wire.payload,
  })
}

/** Reads at most one extra row to detect a following page. */
export async function page(store: Store.Store, options: page.Options): Promise<Session.History> {
  const { after = 0, limit = 100, sessionId } = options
  if (!Number.isSafeInteger(after) || after < 0)
    throw new InvalidOptionError({ option: 'after', reason: 'needs a nonnegative integer' })
  if (!Number.isInteger(limit) || limit < 1 || limit > 500)
    throw new InvalidOptionError({ option: 'limit', reason: 'needs an integer from 1 to 500' })

  const rows = await store.read(`log/${sessionId}`, after, limit + 1)
  // A root may use the prefix verbatim. Only a named child prompt has an admission.
  const child = options.child ?? (await store.read(`child/${sessionId}`, 0, 1)).length > 0
  const partial = options.partial ?? (await store.read(`partial/${sessionId}`, 0, 1)).length > 0
  const events = rows
    .slice(0, limit)
    .map((row) => (child ? childEvent(row) : Event.fromWire(JSON.parse(row) as Event.Wire)))
  return { events, hasMore: rows.length > limit, next: after + events.length, partial }
}

/** Types of {@link page}. */
export declare namespace page {
  type Options = Store.history.Options & {
    /** Whether the session belongs to a child, if the caller has a tree. */
    child?: boolean | undefined
    /** The marker from the session, if it already read one. */
    partial?: boolean | undefined
  }
}

/** Thrown when an option has a value the session cannot take. */
export class InvalidOptionError extends Errors.BaseError {
  override readonly name = 'Session.InvalidOptionError'

  constructor(options: { option: string; reason: string }) {
    super(`The option \`${options.option}\` ${options.reason}.`)
  }
}
