/**
 * Live deltas over a channel: the brain publishes a reply's text while the model writes it, and
 * following devices show it before the message reaches the log. A channel may lose, repeat, or
 * reorder messages, so each delta carries its place in the text, and a follower shows only the
 * piece that follows what it has. After a gap it waits for the whole message.
 *
 * A message is the same in every language: each `event` is in the engine's wire format, and `at`
 * counts UTF-16 code units (`bindings/zig/sdk/live.zig`).
 * @module
 */
import type * as Channel from '../Channel.js'
import * as Event from '../Event.js'
import type * as Session from '../Session.js'

/** A delta event of a session. */
export type Delta = Extract<Event.Event, { type: 'assistant.delta' | 'tool.input.delta' }>

/** One message on the topic `sessions/<id>/live`. */
type Message = {
  /** The deltas, each with the length of the text before it. */
  deltas: readonly { at: number; event: Event.Wire }[]
  /** The process that published them. */
  from: string
}

/** Converts a delta to the wire format, as {@link Event.fromWire} reads it. */
function toWire(event: Delta): Event.Wire {
  const { payload, requestId: request_id, type } = event
  const { modelCallIndex: model_call_index, text } = payload
  const base = { protocol_version: 1, request_id, seq: 0, type } as const
  if (event.type === 'tool.input.delta') {
    const { callId: call_id, tool } = event.payload
    return { ...base, payload: { call_id, model_call_index, text, tool } }
  }
  return { ...base, payload: { item_id: null, model_call_index, phase: null, text } }
}

/** The text a delta belongs to. */
function keyOf(event: Delta) {
  const { payload, requestId, type } = event
  const call = type === 'tool.input.delta' ? payload.callId : ''
  return JSON.stringify([requestId, payload.modelCallIndex, call])
}

/** Publishes deltas, joining those that arrive while a message is on its way. */
export function publisher(options: { channel: Channel.Channel; from: string; topic: string }): {
  finish(requestId: string): void
  publish(events: readonly Delta[]): void
} {
  const { channel, from, topic } = options
  const lengths = new Map<string, number>()
  let waiting: { at: number; event: Event.Wire }[] = []
  let busy = false

  async function flush() {
    if (busy) return
    busy = true
    while (waiting.length > 0) {
      const deltas = waiting
      waiting = []
      try {
        await channel.publish(topic, JSON.stringify({ deltas, from } satisfies Message))
      } catch {
        // A lost delta is a gap, which the follower skips.
      }
    }
    busy = false
  }

  return {
    /** Forgets a request that ended. */
    finish(requestId) {
      const prefix = JSON.stringify([requestId]).slice(0, -1)
      for (const key of lengths.keys()) if (key.startsWith(`${prefix},`)) lengths.delete(key)
    },
    publish(events) {
      for (const event of events) {
        const key = keyOf(event)
        const at = lengths.get(key) ?? 0
        lengths.set(key, at + event.payload.text.length)
        waiting.push({ at, event: toWire(event) })
      }
      void flush()
    },
  }
}

/** Whether an event is a piece of text or tool input, which no log of a streamed session holds. */
export function isDelta(event: Event.Event): event is Delta {
  return event.type === 'assistant.delta' || event.type === 'tool.input.delta'
}

/** Publishes the deltas of a session and of its agents, each on the topic of its own session. */
export function pipe(
  session: Session.Session,
  options: { channel: Channel.Channel; from: string },
): void {
  const { channel, from } = options
  const publishers = new Map<string, ReturnType<typeof publisher>>()
  const of = (sessionId: string) => {
    const known = publishers.get(sessionId)
    if (known) return known
    const made = publisher({ channel, from, topic: topicOf(sessionId) })
    publishers.set(sessionId, made)
    return made
  }
  session.on('live', (events) => of(session.id).publish(events))
  session.on('request', (request) => of(session.id).finish(request.requestId))
  session.on('child', ({ events, sessionId }) => {
    const deltas = events.filter(isDelta)
    if (deltas.length > 0) of(sessionId).publish(deltas)
    for (const event of events)
      if (event.type === 'run.completed' || event.type === 'run.failed')
        of(sessionId).finish(event.requestId)
  })
}

/**
 * Keeps the texts that a session and its agents are writing, until the log holds them. A device
 * that subscribes in the middle of one gets it from its start.
 */
export function keep(
  session: Session.Session,
  options: { from: string },
): {
  /** The message that holds the topic's unfinished texts, or `undefined` without any. */
  message(topic: string): string | undefined
} {
  const { from } = options
  /**
   * The texts of each topic's open request. One that ended stays as `undefined`: a retried attempt
   * goes on counting from the text of the failed one, and a new device drops a text that does not
   * start at 0.
   */
  const topics = new Map<string, Map<string, Delta | undefined>>()

  function hear(topic: string, event: Event.Event) {
    if (event.type === 'run.completed' || event.type === 'run.failed') {
      topics.delete(topic)
      return
    }

    const texts = topics.get(topic) ?? new Map<string, Delta | undefined>()
    if (isDelta(event)) {
      const key = keyOf(event)
      const known = texts.get(key)
      if (texts.has(key) && !known) return
      const text = (known?.payload.text ?? '') + event.payload.text
      texts.set(key, { ...event, payload: { ...event.payload, text } } as Delta)
      topics.set(topic, texts)
    } else if (
      event.type === 'assistant.message' ||
      event.type === 'model.attempt.retrying' ||
      event.type === 'tool.call'
    )
      for (const key of texts.keys()) texts.set(key, undefined)
  }

  const root = topicOf(session.id)
  session.on('live', (events) => {
    for (const event of events) hear(root, event)
  })
  session.on('events', (events) => {
    for (const event of events) hear(root, event)
  })
  session.on('child', ({ events, sessionId }) => {
    for (const event of events) hear(topicOf(sessionId), event)
  })

  return {
    message(topic) {
      const texts = [...(topics.get(topic)?.values() ?? [])].filter((text) => text !== undefined)
      if (texts.length === 0) return undefined
      const deltas = texts.map((text) => ({ at: 0, event: toWire(text) }))
      return JSON.stringify({ deltas, from } satisfies Message)
    },
  }
}

/** The topic of a session's deltas. */
export function topicOf(sessionId: string): string {
  return `sessions/${sessionId}/live`
}

/** Calls `heard` with each delta that continues its text, until the returned function runs. */
export function subscribe(options: {
  channel: Channel.Channel
  from: string
  heard: (events: readonly Delta[]) => void
  /** Whether the log already holds the delta's whole message. */
  over: (event: Delta) => boolean
  topic: string
}): () => void {
  const { channel, from, heard, over, topic } = options
  const lengths = new Map<string, number>()
  return channel.subscribe(topic, (data) => {
    const deltas = (() => {
      try {
        const message = JSON.parse(data) as Message
        if (message.from === from) return []
        return message.deltas.map((delta) => ({
          at: delta.at,
          event: Event.fromWire(delta.event) as Delta,
        }))
      } catch {
        return []
      }
    })()
    const fresh = deltas.flatMap(({ at, event }) => {
      const key = keyOf(event)
      if (over(event)) {
        lengths.delete(key)
        return []
      }
      const length = lengths.get(key) ?? 0
      const { text } = event.payload
      if (at > length || at + text.length <= length) return []
      // Another brain may write the text again from its start, which reads as a repeat.
      lengths.set(key, at + text.length)
      const payload = { ...event.payload, text: text.slice(length - at) }
      return [{ ...event, payload } as Delta]
    })
    if (fresh.length > 0) heard(fresh)
  })
}
