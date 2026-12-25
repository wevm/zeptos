/**
 * Server-sent events as the store server and its channels use them: one `data:` line per event, a
 * comment line as a ping.
 * @module
 */
import * as Errors from '../Errors.js'

/** A server sends a ping every 15 s, so a stream silent for three of them is cut. */
export const stallMs = 45_000

/**
 * Yields the data of each event of `body`, and `undefined` for each ping, until it ends or
 * `signal` aborts. Throws when nothing arrives for `stallMs`, since a server pings more often than
 * that.
 */
export async function* read(
  body: ReadableStream<Uint8Array>,
  options: { signal: AbortSignal; stallMs: number },
): AsyncGenerator<string | undefined, void, undefined> {
  const { signal, stallMs } = options
  const reader = body.getReader()
  const decoder = new TextDecoder()
  const cancel = () => void reader.cancel().catch(() => {})
  signal.addEventListener('abort', cancel)
  let buffer = ''
  try {
    if (signal.aborted) return
    for (;;) {
      const { done, value } = await stalling(reader.read(), stallMs)
      if (done || signal.aborted) return
      const searched = Math.max(0, buffer.length - 1)
      buffer += decoder.decode(value, { stream: true })
      // Only the new bytes can end an event, so a long one is not searched again.
      for (let end = buffer.indexOf('\n\n', searched); end >= 0; end = buffer.indexOf('\n\n')) {
        const line = buffer.slice(0, end)
        buffer = buffer.slice(end + 2)
        if (line.startsWith('data: ')) yield line.slice(6)
        else yield undefined
      }
    }
  } finally {
    signal.removeEventListener('abort', cancel)
    cancel()
  }
}

async function stalling<value>(work: Promise<value>, stallMs: number): Promise<value> {
  let timer: ReturnType<typeof setTimeout> | undefined
  const stalled = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Errors.BaseError('The stream stalled.')), stallMs)
  })
  try {
    return await Promise.race([work, stalled])
  } finally {
    clearTimeout(timer)
  }
}

/**
 * Returns a `text/event-stream` response of the strings `next` resolves, each one event, until it
 * resolves `undefined`. Sends a ping at once and after every `pingMs` without an event.
 */
export function respond(options: {
  close: () => void
  next: () => Promise<string | undefined>
  pingMs: number
}): Response {
  const { close, next, pingMs } = options
  const encoder = new TextEncoder()
  let pending: Promise<string | undefined> | undefined
  const body = new ReadableStream<Uint8Array>({
    cancel: close,
    async pull(controller) {
      let timer: ReturnType<typeof setTimeout> | undefined
      const ping = new Promise<'ping'>((resolve) => {
        timer = setTimeout(() => resolve('ping'), pingMs)
      })
      try {
        pending ??= next().then((data) => (data === undefined ? undefined : `data: ${data}\n\n`))
        const event = await Promise.race([pending, ping])
        if (event !== 'ping') pending = undefined
        if (event !== undefined)
          return controller.enqueue(encoder.encode(event === 'ping' ? ': ping\n\n' : event))
        close()
        controller.close()
      } catch (error) {
        close()
        controller.error(error)
      } finally {
        clearTimeout(timer)
      }
    },
    start(controller) {
      // The reader learns that the stream is open before the first event.
      controller.enqueue(encoder.encode(': ping\n\n'))
    },
  })
  return new Response(body, {
    headers: { 'cache-control': 'no-store', 'content-type': 'text/event-stream' },
  })
}
