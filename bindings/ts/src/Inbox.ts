/**
 * A session's inbox across processes that share a store (`specs/008-inbox`), as `zeptos send`
 * reaches the process that runs a saved session. A session created with `inbox` holds the session's
 * lease in the store, renews it, and runs each message {@link send} queues as a command of its
 * engine. {@link send} from any process queues a prompt for that session and resolves with the
 * owner's answer, or reports that no process holds the lease, so the caller creates the session
 * itself. The rows and every decision come from `zeptos-inbox.wasm`, the Zig code the Zig SDK's
 * `inbox` runs (`src/inbox/log.blood`).
 *
 * Differences from `zeptos`, whose inbox is files and an exclusive `flock`: the lease is rows in the
 * store with a deadline, renewed every third of `leaseMs`, so a process that stops renewing it
 * frees it after at most `leaseMs`. A sender whose lease is free resolves `unowned`,
 * `withdrawn`, or `lost`, where `zeptos send` runs the prompt itself.
 * @module
 */
import * as Client from './Client.js'
import * as Inbox from './internal/Inbox.js'
import type * as Session from './Session.js'

/**
 * How a message ended. The owner's answers are `zeptos send`'s words. `unowned` means no process held
 * the lease and nothing was queued, `withdrawn` that the lease ended before an owner claimed the
 * message, and `lost` that an owner claimed it and stopped before it answered. After each of
 * those three, the caller creates the session with `inbox` and sends there, with the same
 * `requestId` after `lost`, which an owner that admitted it answers `existing`. When another process
 * takes the lease from a claimer that stopped, the send goes to that process by itself, except a
 * message to an agent without a `requestId`, which ends `lost`.
 */
export type Answer = Inbox.Answer

/**
 * Queues `prompt` for the process that holds session `sessionId`'s lease in the client's store and
 * resolves with its answer, or with `unowned`, `withdrawn`, or `lost` once no process holds it.
 * Waits while the owner holds the lease and has not answered. Bound to `client.inbox.send`, and
 * the Zig SDK's `client.inbox().send`.
 *
 * @example
 * ```ts
 * import { DatabaseSync } from 'node:sqlite'
 * import { Client, Store } from 'zeptos'
 * import { anthropic } from 'zeptos/providers'
 *
 * const client = Client.create({
 *   providers: [anthropic()],
 *   store: Store.sqlite(new DatabaseSync('agent.db')),
 * })
 * const answer = await client.inbox.send({ prompt: 'Run the tests too', sessionId: 'build' })
 * if (answer === 'unowned' || answer === 'withdrawn' || answer === 'lost') {
 *   const session = await client.session.create({ id: 'build', inbox: true })
 *   await session.send({ prompt: 'Run the tests too' })
 * }
 * ```
 */
export async function send(client: Client.Client, options: send.Options): Promise<Answer> {
  if (options.agent !== undefined && (options.attachments?.length || options.meta))
    return 'invalid-command'
  const command =
    options.agent === undefined
      ? {
          type: 'send',
          request_id: options.requestId ?? crypto.randomUUID(),
          text: options.prompt,
          steer: options.steer ?? false,
          attachments: options.attachments?.map((attachment) => ({
            media_type: attachment.mediaType,
            data: attachment.data,
            name: attachment.name ?? '',
          })),
          meta: options.meta,
        }
      : {
          type: 'agent',
          agent: options.agent,
          request_id: options.requestId,
          text: options.prompt,
          steer: options.steer ?? false,
        }
  return Inbox.send({
    command: JSON.stringify(command),
    module: await client[Client.internal].inboxModule(),
    sessionId: options.sessionId,
    signal: options.signal,
    store: client.store,
  })
}

/**
 * Cancels request `requestId` of the session another process holds, as `session.cancel` does on
 * the owner: a queued request leaves the queue, and a running one ends `cancelled` at the
 * engine's next step, also during a tool call. Resolves with the owner's answer, `cancelled` or
 * `not-queued`, or with `unowned`, `withdrawn`, or `lost` once no process holds the lease. Bound
 * to `client.inbox.cancel`, and the Zig SDK's `client.inbox().cancel`.
 */
export async function cancel(client: Client.Client, options: cancel.Options): Promise<Answer> {
  return request(client, 'cancel', options)
}

/** Types of {@link cancel}. */
export declare namespace cancel {
  type Options = {
    /** The request to cancel. */
    requestId: string
    /** The session to send to. */
    sessionId: string
    /** Ends the wait for the owner's answer. */
    signal?: AbortSignal | undefined
  }
}

/**
 * Steers queued request `requestId` into the running turn of the session another process holds,
 * as `session.steer` does on the owner. Resolves with `steered`, `not-queued`, `not-running`, or
 * `queue-full`, or with `unowned`, `withdrawn`, or `lost` once no process holds the lease. Bound
 * to `client.inbox.steer`, and the Zig SDK's `client.inbox().steer`.
 */
export async function steer(client: Client.Client, options: steer.Options): Promise<Answer> {
  return request(client, 'steer', options)
}

/** Types of {@link steer}. */
export declare namespace steer {
  type Options = cancel.Options
}

/**
 * Moves queued request `requestId` of the session another process holds right before queued
 * request `before`, or to the back without it, as `session.move` does on the owner. Resolves with
 * `moved` or `not-queued`, or with `unowned`, `withdrawn`, or `lost` once no process holds the
 * lease. The same move again changes nothing, so a resend after `lost` is safe. Bound to
 * `client.inbox.move`, and the Zig SDK's `client.inbox().move`.
 */
export async function move(client: Client.Client, options: move.Options): Promise<Answer> {
  return Inbox.send({
    command: JSON.stringify({
      type: 'move',
      request_id: options.requestId,
      ...(options.before === undefined ? {} : { before: options.before }),
    }),
    module: await client[Client.internal].inboxModule(),
    sessionId: options.sessionId,
    signal: options.signal,
    store: client.store,
  })
}

/** Types of {@link move}. */
export declare namespace move {
  type Options = cancel.Options & {
    /** The queued request it starts right before. Omit to put it at the back. */
    before?: string | undefined
  }
}

async function request(
  client: Client.Client,
  type: 'cancel' | 'steer',
  options: cancel.Options,
): Promise<Answer> {
  return Inbox.send({
    command: JSON.stringify({ type, request_id: options.requestId }),
    module: await client[Client.internal].inboxModule(),
    sessionId: options.sessionId,
    signal: options.signal,
    store: client.store,
  })
}

/** Types of {@link send}. */
export declare namespace send {
  type Options = {
    /** Send the prompt to this agent of the session's tree instead, as the host. */
    agent?: number | undefined
    /** Images and PDFs sent with the prompt, as `session.send` takes them. Not with `agent`. */
    attachments?: readonly Session.send.Attachment[] | undefined
    /** The app's own data on the prompt, as `session.send` takes it. Not with `agent`. */
    meta?: Readonly<Record<string, unknown>> | undefined
    /** The prompt's text. */
    prompt: string
    /** The request's id. Omit for untracked agent mail or a random UUID on the root. */
    requestId?: string | undefined
    /** The session to send to. */
    sessionId: string
    /** Ends the wait for the owner's answer. */
    signal?: AbortSignal | undefined
    /** Steer the prompt into the running turn instead of queueing it. @default false */
    steer?: boolean | undefined
  }
}
