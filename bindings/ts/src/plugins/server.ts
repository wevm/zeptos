/**
 * The store server: serves a client's store to devices over HTTP, so their sessions share one log,
 * and runs a fallback brain for a session that no device runs. Devices reach it with
 * `Store.remote`. The Zig SDK serves the same routes with `zeptos serve`.
 *
 * | Route under `/v1/sessions/:id` | Answer |
 * | --- | --- |
 * | `POST /send`, a command | 200 `{"seq":1}`, 409 `inbox-full`, 413 `too-large` |
 * | `POST /append` | 204, 409 `conflict` or `fenced`, 403 `forbidden`, 413 `too-large` |
 * | `GET /read?scope=&from=&limit=` | 200 `{"rows":[],"more":false}` |
 * | `GET /follow?scope=&from=` | server-sent events, each `{"from":0,"rows":[]}` |
 * | `POST /wake` | 204, also when a brain runs |
 * | `POST /channel/:topic` | 204 |
 * | `GET /channel/:topic` | server-sent events, one for each message |
 * | `GET /socket` | every route over one WebSocket (`internal/Socket.ts`) |
 *
 * The scopes under `app/` and the `sessions` index sit under `/v1` itself, as do the app's own
 * channel topics.
 *
 * `src/remote/rules.blood` decides the routes and which appends may land.
 * @module
 */
import * as Client from '../Client.js'
import type * as Event from '../Event.js'
import * as Remote from '../internal/Remote.js'
import * as Socket from '../internal/Socket.js'
import * as Space from '../internal/Space.js'
import * as Sse from '../internal/Sse.js'
import * as Plugin from '../Plugin.js'
import * as Session from '../Session.js'
import * as Store from '../Store.js'

/** The server on a client with the plugin, as `client.server`. */
export type Server = {
  /**
   * Ends the open streams of a caller, for an app that revokes access. The app removes the grant
   * first, so the device's reconnect fails `authorize`.
   */
  close(options: close.Options): void
  /**
   * Serves the routes over one WebSocket, which the host accepted for a request whose path ends in
   * `/socket`. Devices reach it with the `socket()` transport. Each call passes `authorize`, as
   * over HTTP.
   */
  connect(socket: connect.Socket, options?: connect.Options): connect.ReturnType
  /**
   * Answers one request. Pass it to `Bun.serve`, `Deno.serve`, or a Worker's `fetch`. A program
   * with routes of its own calls it for the requests under `path`.
   */
  fetch(request: Request): Promise<Response>
  /**
   * Runs a session unless some process holds its lease: one that a crash left in the middle, or
   * whose `host.open` returned `undefined` before.
   */
  run(session: server.Run): void
}

/** Types of {@link Server}'s `connect`. */
export declare namespace connect {
  type Options = {
    /** Headers that every call carries, such as the upgrade request's cookie. @default none */
    headers?: HeadersInit | undefined
  }

  /** For a host whose sockets have no `addEventListener`, such as Bun's. */
  type ReturnType = {
    /** The socket closed. */
    close(): void
    /** A text message arrived. */
    message(data: string): void
  }

  /** The part of a WebSocket the server uses. */
  type Socket = {
    /** Tells the server of messages and of the end, where the host's sockets have it. */
    addEventListener?(
      type: 'close' | 'message',
      listener: (event: { data?: unknown }) => void,
    ): void
    /** Closes the socket. */
    close(): void
    /** Sends a text message. */
    send(data: string): unknown
  }
}

/** Types of {@link Server}'s `close`. */
export declare namespace close {
  type Options = {
    /** The caller that `authorize` returned. */
    caller: string
    /** Ends only the streams of this scope. @default every scope */
    scope?: string | undefined
    /** Ends only the streams of this session. @default every session */
    session?: string | undefined
    /** Ends only the streams of this channel topic. @default every topic */
    topic?: string | undefined
  }
}

/**
 * Returns a plugin that adds `client.server`, which serves the client's store. Every scope and
 * channel topic lives under the namespace `authorize` returns. With `brain`, a session whose lease
 * nobody holds runs on the client's providers once an input waits, a device asks, or the last
 * holder stopped with a turn open. Needs a store with `appendFenced`, as every built-in store is.
 *
 * @example
 * ```ts
 * import { Client, Store } from 'zeptos'
 * import { server } from 'zeptos/plugins'
 * import { anthropic } from 'zeptos/providers'
 *
 * const client = Client.create({
 *   plugins: [
 *     server({
 *       authorize: async (request) => {
 *         const user = await verify(request.headers.get('authorization'))
 *         return user && { caller: user.id, namespace: user.team }
 *       },
 *     }),
 *   ],
 *   providers: [anthropic()],
 *   store: Store.postgres(pool),
 * })
 *
 * export default { fetch: client.server.fetch }
 * ```
 */
export function server(options: server.Options): Plugin.Plugin<'server', unknown, Server> {
  return Plugin.from({
    clientActions: (context) => create(context.client, options),
    id: 'server',
  })
}

/** Types of {@link server}. */
export declare namespace server {
  type Options = {
    /**
     * Admits a request and names its namespace. Runs on every route, with what the call touches.
     * Returns `undefined` for 401, `{ forbidden: true }` for 403, and `{ notFound: true }` for 404,
     * which hides that the session exists. It checks a stream when it
     * opens, so an app that revokes access also calls `client.server.close`. A stream that
     * opens during that call is checked again.
     */
    authorize(request: Request, options: Touched): Grant | Promise<Grant>
    /**
     * Keeps a fallback run alive past its request, such as `ctx.waitUntil(work)` on a Worker.
     * @default the run lives as long as the process
     */
    background?: ((work: Promise<void>) => void) | undefined
    /** Runs sessions that no device runs. @default true with a `host` or the client's providers */
    brain?: boolean | undefined
    /**
     * Names what each session runs with, and hears what it does.
     * @default every session runs on the server's client
     */
    host?: Host | undefined
    /** How long a session without work stays open for its next input. @default 1000 */
    idleMs?: number | undefined
    /**
     * The namespaces whose sessions the server runs on as it starts, when an earlier one stopped
     * in the middle of a turn. Without them, such a session waits for a device or its next input.
     * `undefined` names the whole store. @default []
     */
    namespaces?: readonly (string | undefined)[] | undefined
    /** The URL path the routes live under, such as `/v1/spaces/viem/sync`. @default '/' */
    path?: string | undefined
  }

  /**
   * The program whose sessions the server runs. An error that `event`, `rest`, or `close` throws
   * goes to the client's `error` listeners.
   */
  type Host = {
    /** The session closed, or never opened. */
    close?: ((run: Run) => void) | undefined
    /** Hears each event, stored and live, also of the session's agents. */
    event?: ((input: Heard) => void) | undefined
    /**
     * Returns what the session runs with, such as its model. Devices that may run the session pass
     * the same options. `undefined` leaves the session at rest, such as without a key for its
     * model: its messages then wait for the next one, for a device that asks, or for `run`.
     */
    open(run: Run): Opened | undefined | Promise<Opened | undefined>
    /**
     * Runs once the session opened, after its events, and at least once a second. An agent's
     * status can change without an event, as when it closes, so a host that shows the session's
     * agents reads them here.
     */
    rest?: ((input: Rested) => void) | undefined
  }

  /** What a session runs with. The server sets the id and the lease. */
  type Opened = Omit<Session.create.Options, 'id' | 'inbox'> & {
    /**
     * The client whose providers, plugins, and hooks the session uses. The session's rows go to the
     * store of the server's client all the same. @default the server's client
     */
    client?: Client.Client | undefined
  }

  /** A session of the server. */
  type Run = {
    /** The part of the store it lives in. @default the whole store */
    namespace?: string | undefined
    /** The session to run. */
    sessionId: string
  }

  /** What `rest` receives. */
  type Rested = Run & {
    /** The open session. */
    session: Session.Session
  }

  /** What `event` receives. */
  type Heard = Rested & {
    /** The agent whose event it is, and 0 for the session itself. */
    agent: number
    event: Event.Event
    /** The event is a piece of text or tool input, which has no row in the log. */
    live: boolean
  }

  /** What `authorize` answers. */
  type Grant =
    | {
        /** Who sent the request, which `client.server.close` names. */
        caller: string
        /**
         * Who sends the prompts of a `send`. The server writes it to the prompt's `meta.by`, over
         * what the device sent. A caller that may `append` writes its rows itself, so an app that
         * trusts the author refuses that action, except on a scope of `file/<session>/`, where a
         * device puts the files of its prompts. @default the device's own `meta`
         */
        author?: string | undefined
        /**
         * The tenant whose sessions the caller reaches. Without it, the caller reaches the whole
         * store, whose rows sit where a client without a server keeps them. A server gives all of
         * its callers a namespace, or none. @default the whole store
         */
        namespace?: string | undefined
      }
    | { forbidden: true }
    | { notFound: true }
    | undefined

  /** What a request touches. */
  type Touched =
    /** A write to a scope. With `session`, the caller runs the session's brain. */
    | { action: 'append'; rows: readonly string[]; scope: string; session?: string | undefined }
    | { action: 'follow' | 'read'; scope: string; session?: string | undefined }
    | { action: 'publish' | 'subscribe'; session?: string | undefined; topic: string }
    /** A prompt, a cancel, or another command for the session. */
    | { action: 'send'; command: Command; session: string }
    | { action: 'wake'; session: string }

  /** A command a device sends. */
  type Command = {
    /** The agent that an `agent` command prompts, by its id in the session's tree. */
    agent?: number | undefined
    /** The hand a prompt asks for. */
    hand?: string | undefined
    /** The app's data on a prompt. */
    meta?: Readonly<Record<string, unknown>> | undefined
    /** The model that a `switch` asks for. */
    model?: string | undefined
    /** The request it names. */
    requestId?: string | undefined
    /** A prompt's text. */
    text?: string | undefined
    /** What it asks for. */
    type: 'agent' | 'cancel' | 'move' | 'replace' | 'send' | 'steer' | 'switch'
  }
}

/** The fewest milliseconds between two pings of a stream. */
const pingMs = 15_000
/** The most bytes of rows one event or one read holds, unless its first row is longer. */
const batchBytes = 1 << 20

/** The most channel messages that wait for one reader, and their most bytes. */
const maxMessages = 1024
const maxWaitingBytes = 1 << 20

type Stream = {
  caller: string
  close: () => void
  scope?: string | undefined
  session?: string | undefined
  topic?: string | undefined
}

function create(client: Client.Client, options: server.Options): Server {
  const internal = client[Client.internal]
  if (!internal.store.appendFenced)
    throw new Session.InvalidOptionError({
      option: 'store',
      reason: 'needs `appendFenced` with the server plugin',
    })
  const base = `/${options.path ?? ''}`.replace(/\/+/g, '/').replace(/\/$/, '')
  const brain = options.brain !== false && (!!options.host || client.providers.length > 0)
  const spaces = new Map<string | undefined, Space.Space>()
  let ended = false
  const streams = new Set<Stream>()
  /** How often `close` ran, so a stream that opens meanwhile asks `authorize` again. */
  let closes = 0

  function spaceOf(module: Remote.Module, namespace: string | undefined) {
    const known = spaces.get(namespace)
    if (known) return known
    const space = Space.create(client, {
      background: options.background,
      brain: brain && !ended,
      done: () => spaces.delete(namespace),
      host: options.host,
      idleMs: options.idleMs,
      module,
      namespace,
    })
    spaces.set(namespace, space)
    return space
  }

  for (const namespace of options.namespaces ?? []) {
    const work = (async () => {
      const space = spaceOf(await internal.remoteModule(), namespace)
      await space.using(space.recall)
    })()
    const settled = work.catch(internal.fail)
    options.background?.(settled)
  }

  async function answer(request: Request): Promise<Response> {
    const module = await internal.remoteModule()
    const url = new URL(request.url)
    if (!url.pathname.startsWith(`${base}/`)) return refuse(404, 'not-found')
    const route = Remote.route(module, {
      method: request.method,
      path: url.pathname.slice(base.length),
      query: url.search.slice(1),
    })
    if (route.action === 'not-found') return refuse(404, 'not-found')
    if (route.action === 'invalid') return refuse(400, 'invalid-request')
    // The host upgrades a socket before it calls `fetch`.
    if (route.action === 'socket') return refuse(426, 'upgrade-required')

    const body = await read(request, route)
    if (body instanceof Response) return body
    const seen = closes
    const grant = await options.authorize(request, body.touched)
    if (!grant) return refuse(401, 'unauthorized')
    if ('forbidden' in grant) return refuse(403, 'forbidden')
    if ('notFound' in grant) return refuse(404, 'not-found')
    const call = grant.author === undefined ? body : signed(body, grant.author)
    const space = spaceOf(module, grant.namespace)
    return space.using(() => serve({ call, closes: seen, grant, request, route, space }))
  }

  /** Whether `authorize` still admits a stream that opened while the app closed one. */
  async function admits(input: Admitted): Promise<boolean> {
    if (closes === input.closes) return true
    const grant = await options.authorize(input.request, input.call.touched)
    if (!grant || 'forbidden' in grant || 'notFound' in grant) return false
    return grant.caller === input.grant.caller && grant.namespace === input.grant.namespace
  }

  /** Answers an admitted call. */
  async function serve(input: Admitted): Promise<Response> {
    const { call, grant, request, route, space } = input
    const { touched } = call
    switch (touched.action) {
      case 'append':
        return append(space, call)
      case 'send': {
        const seq = await space.send({
          after: route.from,
          command: call.message!,
          requestId: touched.command.type === 'send' ? touched.command.requestId : undefined,
          sessionId: touched.session,
        })
        return seq === undefined ? refuse(409, 'inbox-full') : Response.json({ seq })
      }
      case 'read':
        if (!(await space.mayRead(touched))) return refuse(403, 'forbidden')
        return Response.json(await page(space.store, route))
      case 'wake':
        space.wake(touched.session)
        return new Response(null, { status: 204 })
      case 'publish':
        space.channel.publish(touched.topic, call.message ?? '')
        return new Response(null, { status: 204 })
      case 'follow':
      case 'subscribe': {
        if ('scope' in touched && !(await space.mayRead(touched))) return refuse(403, 'forbidden')
        const ended = new AbortController()
        const stream: Stream = {
          ...touched,
          caller: grant.caller,
          close: () => ended.abort(),
        }
        streams.add(stream)
        request.signal.addEventListener('abort', stream.close)
        const release = space.hold()
        ended.signal.addEventListener('abort', () => {
          streams.delete(stream)
          request.signal.removeEventListener('abort', stream.close)
          release()
        })
        // From here on `close` finds the stream. The device may have left meanwhile.
        const admitted = await admits(input).catch((error: unknown) => {
          stream.close()
          throw error
        })
        if (!admitted || request.signal.aborted) stream.close()
        if (!admitted) return refuse(403, 'forbidden')
        const next =
          'scope' in touched
            ? rowsOf(space.store, { from: route.from, scope: touched.scope, signal: ended.signal })
            : messagesOf(space, { signal: ended.signal, topic: touched.topic })
        return Sse.respond({ close: stream.close, next, pingMs })
      }
    }
  }

  // A disposed client still answers for its store, and runs no session.
  internal.endings.add(async () => {
    ended = true
    for (const stream of streams) stream.close()
    await Promise.all([...spaces.values()].map((space) => space.end()))
  })

  const fetch = (request: Request) =>
    answer(request).catch((error: unknown) => {
      internal.fail(error)
      return refuse(503, 'unavailable')
    })

  return {
    close(input) {
      const { caller, scope, session, topic } = input
      closes++
      const all = scope === undefined && session === undefined && topic === undefined
      for (const stream of streams) {
        if (stream.caller !== caller) continue
        const named =
          (scope !== undefined && stream.scope === scope) ||
          (session !== undefined && stream.session === session) ||
          (topic !== undefined && stream.topic === topic)
        if (all || named) stream.close()
      }
    },
    connect: (socket, input = {}) => Socket.serve(socket, { fetch, headers: input.headers }),
    fetch,
    run(session) {
      const work = (async () => {
        const space = spaceOf(await internal.remoteModule(), session.namespace)
        await space.using(async () => space.wake(session.sessionId))
      })()
      const settled = work.catch(internal.fail)
      options.background?.(settled)
    },
  }
}

type Admitted = {
  call: Call
  /** How often `close` had run before `authorize` did. */
  closes: number
  grant: { caller: string; namespace?: string | undefined }
  request: Request
  route: Remote.Route
  space: Space.Space
}

/** A call's body, once read. */
type Call = {
  append?: { expected: number; fence: Store.Fence | undefined }
  message?: string
  touched: server.Touched
}

/** The call of a prompt with `author` in its `meta.by`. Any other call stays as it is. */
function signed(call: Call, author: string): Call {
  if (call.touched.action !== 'send' || call.touched.command.type !== 'send') return call
  const command = JSON.parse(call.message!) as { meta?: unknown }
  const { meta } = command
  const kept = typeof meta === 'object' && !Array.isArray(meta) ? meta : {}
  return { ...call, message: JSON.stringify({ ...command, meta: { ...kept, by: author } }) }
}

function refuse(status: number, code: string, detail: { actual?: number } = {}): Response {
  return Response.json({ code, ...detail }, { status })
}

/** Reads what a request touches, or refuses its body. */
async function read(request: Request, route: Remote.Route): Promise<Call | Response> {
  const { action, name } = route
  const at = route.session === '' ? {} : { session: route.session }
  if (action === 'read' || action === 'follow') return { touched: { action, scope: name, ...at } }
  const topic = route.session === '' ? name : `sessions/${route.session}/${name}`
  if (action === 'subscribe') return { touched: { action, topic, ...at } }
  if (action === 'wake') return { touched: { action, session: route.session } }
  const most = action === 'publish' ? Remote.maxMessageBytes : Remote.maxAppendBytes
  const text = await bodyOf(request, most)
  if (text === undefined) return refuse(413, 'too-large')
  if (action === 'publish') return { message: text, touched: { action, topic, ...at } }
  const body = (() => {
    try {
      return JSON.parse(text) as Record<string, unknown> | null
    } catch {
      return undefined
    }
  })()
  if (action === 'send') {
    const command = commandOf(body)
    if (!command) return refuse(400, 'invalid-request')
    // The row is one line of JSON, whatever the body's layout.
    const message = JSON.stringify(body)
    return { message, touched: { action, command, session: route.session } }
  }
  const { expected, fence, rows, scope } = (body ?? {}) as {
    expected?: unknown
    fence?: Partial<Record<'owner' | 'scope', unknown>>
    rows?: unknown
    scope?: unknown
  }
  const valid =
    typeof scope === 'string' &&
    Number.isSafeInteger(expected) &&
    (expected as number) >= 0 &&
    Array.isArray(rows) &&
    rows.length > 0 &&
    rows.every((row) => typeof row === 'string') &&
    (fence === undefined || (typeof fence?.owner === 'string' && typeof fence.scope === 'string'))
  if (!valid) return refuse(400, 'invalid-request')
  return {
    append: { expected: expected as number, fence: fence as Store.Fence | undefined },
    touched: { action: 'append', rows, scope, ...at },
  }
}

const commands: ReadonlySet<unknown> = new Set<server.Command['type']>([
  'agent',
  'cancel',
  'move',
  'replace',
  'send',
  'steer',
  'switch',
])

/** What `authorize` learns of a command, or `undefined` when the body holds none. */
function commandOf(body: Record<string, unknown> | null | undefined): server.Command | undefined {
  if (!body || !commands.has(body.type)) return undefined
  const textOf = (value: unknown) => (typeof value === 'string' ? value : undefined)
  return {
    agent: typeof body.agent === 'number' ? body.agent : undefined,
    hand: textOf(body.hand),
    meta: body.meta as server.Command['meta'],
    model: textOf(body.model),
    requestId: textOf(body.request_id),
    text: textOf(body.text),
    type: body.type as server.Command['type'],
  }
}

/** Reads a body of at most `most` bytes, or returns `undefined` for a longer one. */
async function bodyOf(request: Request, most: number): Promise<string | undefined> {
  if (Number(request.headers.get('content-length') ?? 0) > most) return undefined
  if (!request.body) return ''
  const decoder = new TextDecoder()
  let text = ''
  let bytes = 0
  const reader = request.body.getReader()
  for (;;) {
    const { done, value } = await reader.read()
    if (done) return text + decoder.decode()
    bytes += value.length
    if (bytes > most) {
      await reader.cancel()
      return undefined
    }
    text += decoder.decode(value, { stream: true })
  }
}

async function append(space: Space.Space, call: Call): Promise<Response> {
  const { rows, scope, session } = call.touched as Extract<server.Touched, { action: 'append' }>
  const { expected, fence } = call.append!
  if (!(await space.mayAppend({ expected, fence: fence?.scope ?? '', rows, scope, session })))
    return refuse(403, 'forbidden')
  try {
    if (fence) await space.store.appendFenced!(scope, expected, rows, fence)
    else await space.store.append(scope, expected, rows)
  } catch (error) {
    if (error instanceof Store.FenceError) return refuse(409, 'fenced')
    if (error instanceof Store.ConflictError)
      return refuse(409, 'conflict', { actual: error.actual })
    throw error
  }
  return new Response(null, { status: 204 })
}

/** One page of a scope, cut at {@link batchBytes}. */
async function page(store: Store.Store, route: Remote.Route) {
  const all = await store.read(route.name, route.from, route.limit)
  const rows = cut(all)
  return { more: rows.length < all.length || all.length === route.limit, rows }
}

/** The first rows whose UTF-8 fits {@link batchBytes}, at least one. */
function cut(rows: readonly string[]): readonly string[] {
  const encoder = new TextEncoder()
  let bytes = 0
  const end = rows.findIndex((row) => (bytes += encoder.encode(row).length) > batchBytes)
  return end < 0 ? rows : rows.slice(0, Math.max(1, end))
}

/** The events of a followed scope. */
function rowsOf(
  store: Store.Store,
  options: { from: number; scope: string; signal: AbortSignal },
): () => Promise<string | undefined> {
  const { scope, signal } = options
  let from = options.from
  return async () => {
    try {
      for (;;) {
        if (signal.aborted) return undefined
        const rows = cut(await store.read(scope, from, 256))
        // A row may have landed after the app closed the caller.
        if (signal.aborted) return undefined
        if (rows.length === 0) {
          await store.wait!(scope, from, signal)
          continue
        }
        const data = JSON.stringify({ from, rows })
        from += rows.length
        return data
      }
    } catch (error) {
      if (signal.aborted) return undefined
      throw error
    }
  }
}

/**
 * The messages of a channel topic. A slow reader loses the oldest past {@link maxMessages}, and
 * past {@link maxWaitingBytes} of UTF-8 while more than one waits, as in `bindings/zig/sdk/server.zig`.
 */
function messagesOf(
  space: Space.Space,
  options: { signal: AbortSignal; topic: string },
): () => Promise<string | undefined> {
  const { signal, topic } = options
  const encoder = new TextEncoder()
  const queue: { bytes: number; message: string }[] = []
  let waiting = 0
  let wake = () => {}
  const take = () => {
    const oldest = queue.shift()
    waiting -= oldest?.bytes ?? 0
    return oldest?.message
  }
  const stop = space.channel.subscribe(topic, (message) => {
    const { length: bytes } = encoder.encode(message)
    queue.push({ bytes, message })
    waiting += bytes
    while (queue.length > maxMessages || (waiting > maxWaitingBytes && queue.length > 1)) take()
    wake()
  })
  signal.addEventListener('abort', () => {
    stop()
    wake()
  })
  if (signal.aborted) stop()
  return async () => {
    while (!signal.aborted) {
      const message = take()
      if (message !== undefined) return JSON.stringify(message)
      await new Promise<void>((resolve) => (wake = resolve))
    }
    return undefined
  }
}
