/**
 * HTTP over one WebSocket: the calls and streams of a store server (`plugins/server.ts`) share a
 * connection, so an open session costs one. Each frame is one JSON text message:
 *
 * | From the device | Meaning |
 * | --- | --- |
 * | `{"id":1,"method":"GET","path":"/v1/…","headers":{},"body":""}` | a request |
 * | `{"cancel":1}` | the device ends request 1 or its stream |
 *
 * | From the server | Meaning |
 * | --- | --- |
 * | `{"id":1,"status":200,"body":""}` | the whole answer |
 * | `{"id":1,"status":200}` | a stream starts |
 * | `{"id":1,"data":""}` | the stream's next bytes, as text |
 * | `{"id":1,"end":true}` | the stream ended |
 *
 * The device picks each `id`, and never uses one twice on a connection.
 * @module
 */
import type { connect } from '../plugins/server.js'

/** A frame from the device. */
export type FromDevice =
  | { cancel: number }
  | {
      body?: string | undefined
      headers: Readonly<Record<string, string>>
      id: number
      method: string
      path: string
    }

/** A frame from the server. */
export type FromServer =
  | { body: string; id: number; status: number }
  | { data: string; id: number }
  | { end: true; id: number }
  | { id: number; status: number }

/** The most requests one socket runs at a time. A device that opens more is cut. */
export const maxCalls = 1024

/** Answers the frames of `socket` with `fetch`. */
export function serve(
  socket: connect.Socket,
  options: {
    fetch: (request: Request) => Promise<Response>
    headers: HeadersInit | undefined
  },
): connect.ReturnType {
  const calls = new Map<number, AbortController>()
  let closed = false

  const send = (frame: FromServer) => {
    if (!closed) socket.send(JSON.stringify(frame))
  }
  const close = () => {
    closed = true
    for (const call of calls.values()) call.abort()
  }

  async function answer(frame: Exclude<FromDevice, { cancel: number }>, signal: AbortSignal) {
    const { body, id, method, path } = frame
    const headers = new Headers(options.headers)
    for (const [name, value] of Object.entries(frame.headers)) headers.set(name, value)
    const request = new Request(new URL(path, 'http://socket'), {
      ...(method === 'GET' ? {} : { body: body ?? '' }),
      headers,
      method,
      signal,
    })
    const response = await options.fetch(request)
    const { status } = response
    const streams = response.headers.get('content-type') === 'text/event-stream'
    if (!streams || !response.body) return send({ body: await response.text(), id, status })
    send({ id, status })
    const decoder = new TextDecoder()
    const reader = response.body.getReader()
    const cancel = () => void reader.cancel().catch(() => {})
    signal.addEventListener('abort', cancel)
    if (signal.aborted) cancel()
    for (;;) {
      const { done, value } = await reader.read()
      if (done) break
      send({ data: decoder.decode(value, { stream: true }), id })
    }
    send({ end: true, id })
  }

  function message(data: string) {
    const frame = (() => {
      try {
        return JSON.parse(data) as FromDevice
      } catch {
        return undefined
      }
    })()
    if (frame && 'cancel' in frame) return calls.get(frame.cancel)?.abort()
    const valid =
      typeof frame?.id === 'number' &&
      typeof frame.method === 'string' &&
      typeof frame.path === 'string' &&
      frame.path.startsWith('/') &&
      !frame.path.startsWith('//') &&
      !calls.has(frame.id) &&
      calls.size < maxCalls
    if (!valid) {
      close()
      return socket.close()
    }
    const { id } = frame
    const call = new AbortController()
    calls.set(id, call)
    answer({ ...frame, headers: frame.headers ?? {} }, call.signal)
      // A request that does not parse, or a stream that broke.
      .catch(() => {
        if (!call.signal.aborted) send({ end: true, id })
      })
      .finally(() => calls.delete(id))
  }

  socket.addEventListener?.('message', (event) => {
    if (typeof event.data === 'string') message(event.data)
  })
  socket.addEventListener?.('close', close)
  return { close, message }
}
