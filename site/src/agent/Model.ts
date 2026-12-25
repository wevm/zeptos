/**
 * The landing agent's transport. A request goes to the site's model proxy, or, while the page
 * replays its cached first turn, the next recorded response streams back at its recorded pace.
 *
 * Either way the transport reads the Messages stream as it passes and reports its parts. The
 * engine emits no event for thinking, and reports a message's tool calls only after its text, so
 * the page reads both from the stream to fold thinking and the words before a call into one line.
 * @module
 */
import type { Transport } from 'zeptos/lite'

/** One piece of a recorded response: milliseconds since the request, and the bytes as text. */
export type Chunk = readonly [ms: number, text: string]

/** A recorded turn: the prompt and the SSE body of each of its model calls, in order. */
export type Recording = {
  /** The model the responses came from. */
  model: string
  /** The prompt the turn answered. */
  prompt: string
  /** Each model call's response. */
  responses: readonly (readonly Chunk[])[]
}

/** A part of a model call, in stream order. */
export type Part =
  | { text: string; type: 'text' | 'thinking' }
  | { id: string; name: string; type: 'tool' }
  | { id: string; input: Record<string, unknown>; type: 'input' }
  | { reason: string; type: 'end' }
  | { message: string; type: 'error' }

/** Returns the transport. `cached` returns the next recorded response while the page replays. */
export function transport(options: {
  cached: () => readonly Chunk[] | undefined
  live: Transport.Transport
  observe: (part: Part) => void
}): Transport.Transport {
  return {
    async request(request) {
      const recorded = options.cached()
      const response = recorded
        ? replay(recorded, request.signal)
        : await options.live.request(request)
      if (!response.ok || !response.body) {
        options.observe({ message: await failure(response.clone()), type: 'error' })
        return response
      }
      const read = reader(options.observe)
      const tap = new TransformStream<Uint8Array, Uint8Array>({
        transform(chunk, controller) {
          controller.enqueue(chunk)
          read(chunk)
        },
      })
      return new Response(response.body.pipeThrough(tap), response)
    },
    type: 'http',
  }
}

/** The error text of a refused request, as the proxy or Anthropic words it. */
async function failure(response: Response): Promise<string> {
  const text = await response.text().catch(() => '')
  const parsed = (() => {
    try {
      return JSON.parse(text) as { error?: { message?: string } }
    } catch {
      return undefined
    }
  })()
  return parsed?.error?.message ?? `the model answered ${response.status}`
}

/** Streams a recorded response back at the pace it was recorded. */
function replay(chunks: readonly Chunk[], signal: AbortSignal): Response {
  const encoder = new TextEncoder()
  const started = performance.now()
  const stream = new ReadableStream<Uint8Array>({
    async start(controller) {
      for (const [ms, text] of chunks) {
        const wait = ms - (performance.now() - started)
        if (wait > 0) await new Promise((resolve) => setTimeout(resolve, wait))
        if (signal.aborted) break
        controller.enqueue(encoder.encode(text))
      }
      controller.close()
    },
  })
  return new Response(stream, { headers: { 'content-type': 'text/event-stream' } })
}

type Event = {
  content_block?: { id?: string; name?: string; type?: string }
  delta?: { partial_json?: string; stop_reason?: string; text?: string; thinking?: string }
  index?: number
  type?: string
}

/** Returns a reader of one response's SSE bytes, which reports each part as it completes. */
function reader(observe: (part: Part) => void): (chunk: Uint8Array) => void {
  const decoder = new TextDecoder()
  const calls = new Map<number, { id: string; json: string }>()
  let buffer = ''
  return (chunk) => {
    buffer += decoder.decode(chunk, { stream: true })
    let end = buffer.indexOf('\n\n')
    for (; end !== -1; end = buffer.indexOf('\n\n')) {
      const frame = buffer.slice(0, end)
      buffer = buffer.slice(end + 2)
      const data = frame
        .split('\n')
        .filter((line) => line.startsWith('data:'))
        .map((line) => line.slice(5).trim())
        .join('')
      if (data === '') continue
      const event = (() => {
        try {
          return JSON.parse(data) as Event
        } catch {
          return undefined
        }
      })()
      if (event) part(event, calls, observe)
    }
  }
}

function part(
  event: Event,
  calls: Map<number, { id: string; json: string }>,
  observe: (part: Part) => void,
) {
  const index = event.index ?? 0
  const block = event.content_block
  if (event.type === 'content_block_start' && block?.type === 'tool_use') {
    calls.set(index, { id: block.id ?? '', json: '' })
    observe({ id: block.id ?? '', name: block.name ?? '', type: 'tool' })
  }
  const delta = event.delta
  if (event.type === 'content_block_delta' && delta) {
    if (delta.thinking) observe({ text: delta.thinking, type: 'thinking' })
    if (delta.text) observe({ text: delta.text, type: 'text' })
    const call = calls.get(index)
    if (call && delta.partial_json) call.json += delta.partial_json
  }
  const call = calls.get(index)
  if (event.type === 'content_block_stop' && call) {
    calls.delete(index)
    const input = (() => {
      try {
        return JSON.parse(call.json || '{}') as Record<string, unknown>
      } catch {
        return {}
      }
    })()
    observe({ id: call.id, input, type: 'input' })
  }
  if (event.type === 'message_delta' && delta?.stop_reason)
    observe({ reason: delta.stop_reason, type: 'end' })
}
