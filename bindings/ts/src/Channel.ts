/**
 * Channels: messages between the devices of a session that no store keeps, such as a reply's
 * deltas while the model writes them, or an app's presence. A channel may lose, repeat, or delay a
 * message, so everything that must survive goes through the store.
 * @module
 */

/** Carries messages by topic. Zeptos uses the topics `sessions/<id>/live`. */
export type Channel = {
  /** Sends `data` to the topic's subscribers. A failure loses the message. */
  publish(topic: string, data: string): void | Promise<void>
  /** Calls `listener` with each message of the topic until the returned function runs. */
  subscribe(topic: string, listener: (data: string) => void): () => void
}

/**
 * Returns a {@link Channel} from a custom implementation, such as one over a hosted pub/sub.
 *
 * @example
 * ```ts
 * import { Channel } from 'zeptos'
 *
 * const channel = Channel.from({
 *   publish: (topic, data) => pubsub.publish(topic, data),
 *   subscribe: (topic, listener) => pubsub.subscribe(topic, listener),
 * })
 * ```
 */
export function from<const channel extends Channel>(channel: channel): channel {
  return channel
}

/**
 * Returns a channel within this process, for a server and its fallback brain, or for tests.
 *
 * @example
 * ```ts
 * import { Channel } from 'zeptos'
 *
 * const channel = Channel.memory()
 * const stop = channel.subscribe('typing', (data) => console.log(data))
 * await channel.publish('typing', 'ana')
 * stop()
 * ```
 */
export function memory(): Channel {
  const topics = new Map<string, Set<(data: string) => void>>()
  return {
    publish(topic, data) {
      for (const listener of topics.get(topic) ?? []) listener(data)
    },
    subscribe(topic, listener) {
      // One function may subscribe twice, so each call registers its own.
      const own = (data: string) => listener(data)
      const listeners = topics.get(topic) ?? new Set()
      topics.set(topic, listeners.add(own))
      return () => {
        listeners.delete(own)
        if (listeners.size === 0 && topics.get(topic) === listeners) topics.delete(topic)
      }
    },
  }
}
