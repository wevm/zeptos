/**
 * Streaming: the session's deltas reach the host live instead of the log.
 * @module
 */
import * as Plugin from '../Plugin.js'

/**
 * Returns a plugin that streams the session's deltas live. Assistant text and, with `toolInput`,
 * each tool call's input reach `session.on('live')` as the model writes them, with seq 0, and the
 * log keeps only the finished messages and calls. A request's log then holds far fewer events.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { stream } from 'zeptos/plugins'
 *
 * const client = Client.create({ plugins: [stream({ toolInput: true })], providers })
 * const session = await client.session.create()
 * session.on('live', (events) => {}) // assistant.delta, tool.input.delta
 * ```
 */
export function stream(options: stream.Options = {}): Plugin.Plugin<'stream'> {
  return Plugin.from({ config: () => ({ stream: options }), id: 'stream' })
}

/** Types of {@link stream}. */
export declare namespace stream {
  type Options = Plugin.Stream
}
