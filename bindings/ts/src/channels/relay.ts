/**
 * The relay channel: messages through a store server's channel routes.
 * @module
 */
import * as Channel from '../Channel.js'
import * as Rows from '../internal/Rows.js'
import * as Sse from '../internal/Sse.js'
import * as Store from '../Store.js'

/**
 * Returns a channel through the server that `Store.remote` reaches, with the same options. A
 * subscription connects again after a cut and misses what the server sent meanwhile. It ends once
 * the server refuses it.
 *
 * @example
 * ```ts
 * import { Client, Store } from 'zeptos'
 * import { relay } from 'zeptos/channels'
 *
 * const url = 'https://brain.example.com'
 * const client = Client.create({
 *   channel: relay({ url }),
 *   providers: [],
 *   remote: Store.remote({ url }),
 * })
 * ```
 */
export function relay(options: relay.Options): Channel.Channel {
  const call = Store.caller(options)

  async function listen(input: {
    listener: (data: string) => void
    signal: AbortSignal
    topic: string
  }) {
    const { listener, signal, topic } = input
    for (let attempt = 0; !signal.aborted; attempt++) {
      try {
        const response = await call({ method: 'GET', path: pathOf(topic), stream: signal })
        if (response.status >= 400 && response.status < 500 && response.status !== 429) return
        if (response.status === 200 && response.body)
          for await (const data of Sse.read(response.body, { signal, stallMs: Sse.stallMs })) {
            attempt = 0
            if (data !== undefined) listener(JSON.parse(data) as string)
          }
      } catch {
        // The next attempt reports whether the server is back.
      }
      await Rows.pause(Rows.jitter(Math.min(5000, 100 * 2 ** attempt)), signal)
    }
  }

  return Channel.from({
    async publish(topic, data) {
      const response = await call({ body: data, method: 'POST', path: pathOf(topic) })
      if (response.status !== 204) throw new Store.RemoteError(await Store.failure(response))
    },
    subscribe(topic, listener) {
      const ended = new AbortController()
      void listen({ listener, signal: ended.signal, topic })
      return () => ended.abort()
    },
  })
}

/** Types of {@link relay}. */
export declare namespace relay {
  type Options = Store.remote.Options
}

/** The route of a topic. One of a session, `sessions/<id>/<name>`, sits under the session's. */
function pathOf(topic: string): string {
  const [, session, name] = /^sessions\/([^/]+)\/(.+)$/s.exec(topic) ?? []
  if (session === undefined || name === undefined) return `/v1/channel/${encodeURIComponent(topic)}`
  return `/v1/sessions/${encodeURIComponent(session)}/channel/${encodeURIComponent(name)}`
}
