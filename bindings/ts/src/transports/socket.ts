/**
 * The socket transport: the requests of `Store.remote` and `relay` over one WebSocket per session,
 * in the frames of `internal/Socket.ts`.
 * @module
 */
import * as Errors from '../Errors.js'
import type * as Socket from '../internal/Socket.js'
import * as Transport from '../Transport.js'

/**
 * Returns a transport that sends a session's requests over one WebSocket, which opens on the first
 * one and closes 5 s after the last. The socket's URL is the session's route with `/socket`. A
 * server accepts it with `client.server.connect`.
 *
 * Pass the same transport to `Store.remote` and `relay`, so they share the socket. A request whose
 * socket closes rejects, and `Store.remote` sends it again.
 *
 * @example
 * ```ts
 * import { Store } from 'zeptos'
 * import { socket } from 'zeptos/transports'
 *
 * const remote = Store.remote({ transport: socket(), url: 'https://brain.example.com' })
 * ```
 */
export function socket(options: socket.Options = {}): Transport.Http {
  const links = new Map<string, Link>()

  function linkOf(at: string): Link {
    const known = links.get(at)
    if (known) return known
    const Socket = options.WebSocket ?? globalThis.WebSocket
    const link = open(new Socket(`${at}socket`.replace(/^http/, 'ws')), {
      done: () => {
        if (links.get(at) === link) links.delete(at)
      },
      idleMs: options.idleMs ?? 5000,
    })
    links.set(at, link)
    return link
  }

  return Transport.from({
    async request(request) {
      const url = new URL(request.url)
      const [at] = /^.*?\/v1\/(?:sessions\/[^/]+\/)?/.exec(url.origin + url.pathname) ?? []
      if (at === undefined)
        throw new Errors.BaseError('The socket transport reaches only a store server.')
      return linkOf(at).request(request, url.pathname + url.search)
    },
    type: 'http',
  })
}

/** Types of {@link socket}. */
export declare namespace socket {
  type Options = {
    /** How long a socket without a request stays open, in ms. @default 5000 */
    idleMs?: number | undefined
    /** The WebSocket class, for a host without a global one. @default globalThis.WebSocket */
    WebSocket?: (new (url: string) => WebSocket) | undefined
  }
}

/** A server pings each stream every 15 s. */
const silentMs = 30_000

type Link = { request(request: Transport.Request, path: string): Promise<Response> }

/** A request on its way, or a stream that goes on. */
type Call = {
  fail(error: Error): void
  heard(frame: Socket.FromServer): void
}

function open(socket: WebSocket, options: { done: () => void; idleMs: number }): Link {
  const calls = new Map<number, Call>()
  let idle: ReturnType<typeof setTimeout> | undefined
  let last = 0
  let heardAt = performance.now()

  const opened = new Promise<void>((resolve, reject) => {
    socket.addEventListener('open', () => resolve())
    socket.addEventListener('close', () => {
      const error = new Errors.BaseError('The socket closed.')
      options.done()
      clearTimeout(idle)
      reject(error)
      for (const call of calls.values()) call.fail(error)
    })
  })
  opened.catch(() => {})
  // An `error` event always comes with a `close`, and Node throws one that nothing hears.
  socket.addEventListener('error', () => {})
  socket.addEventListener('message', (event) => {
    heardAt = performance.now()
    if (typeof event.data !== 'string') return
    const frame = JSON.parse(event.data) as Socket.FromServer
    calls.get(frame.id)?.heard(frame)
  })

  function rest() {
    clearTimeout(idle)
    if (calls.size > 0) return
    idle = setTimeout(() => {
      // A request that starts now opens another socket.
      options.done()
      socket.close()
    }, options.idleMs)
  }

  return {
    async request(request, path) {
      const { signal } = request
      const id = ++last
      const { promise, reject, resolve } = Promise.withResolvers<Response>()
      let body: ReadableStreamDefaultController<Uint8Array> | undefined
      const encoder = new TextEncoder()
      const finish = () => {
        calls.delete(id)
        signal.removeEventListener('abort', cancel)
        rest()
      }
      const fail = (error: unknown) => {
        if (!calls.has(id)) return
        finish()
        reject(error)
        body?.error(error)
      }
      const cancel = () => {
        if (!calls.has(id)) return
        fail(signal.reason)
        if (socket.readyState === 1) socket.send(JSON.stringify({ cancel: id }))
        // A connection may die without a close, so one that went silent serves no later request.
        if (performance.now() - heardAt < silentMs) return
        options.done()
        socket.close()
      }
      calls.set(id, {
        fail,
        heard(frame) {
          if ('data' in frame) return body?.enqueue(encoder.encode(frame.data))
          if ('end' in frame) {
            // Without a status, the server could not read the request.
            if (!body) return fail(new Errors.BaseError('The server refused the frame.'))
            finish()
            return body.close()
          }
          if ('body' in frame) {
            finish()
            const empty = frame.status === 204
            return resolve(new Response(empty ? null : frame.body, { status: frame.status }))
          }
          const stream = new ReadableStream<Uint8Array>({
            cancel,
            start: (controller) => void (body = controller),
          })
          resolve(new Response(stream, { status: frame.status }))
        },
      })
      clearTimeout(idle)
      signal.addEventListener('abort', cancel)
      if (signal.aborted) cancel()
      // The socket's end fails the call.
      opened.then(
        () => {
          if (!calls.has(id)) return
          const headers = Object.fromEntries(request.headers)
          const text = request.method === 'GET' ? undefined : new TextDecoder().decode(request.body)
          socket.send(JSON.stringify({ id, method: request.method, path, headers, body: text }))
        },
        () => {},
      )
      return promise
    },
  }
}
