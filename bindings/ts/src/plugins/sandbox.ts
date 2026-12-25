/**
 * The session's Zembed sandbox, which runs its Code Mode cells.
 * @module
 */
import * as Plugin from '../Plugin.js'

/**
 * Returns a plugin that configures the session's Zembed sandbox: JavaScript, files under
 * `/workspace`, a shell, and Python, which cells reach as `tools.fs`, `tools.sh`, and
 * `tools.py`. Each session builds its own sandbox, so sessions never share files. `image` gives
 * every cell globals from Zembed's `Image.build`. A client from `zeptos` has the plugin by
 * default, and a session without it builds the sandbox with the defaults.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { sandbox } from 'zeptos/plugins'
 * import { openai } from 'zeptos/providers'
 * import { Image } from 'zembed'
 *
 * // Each cell starts with `room`, whose methods call the host's `music` tool.
 * const image = await Image.build({
 *   scripts: ['globalThis.room = { track: (name) => tools.music.track({ name }) }'],
 * })
 * const client = Client.create({
 *   plugins: [sandbox({ image, memoryBytes: 32 << 20 })],
 *   providers: [openai()],
 * })
 * ```
 */
export function sandbox(options: sandbox.Options = {}): Plugin.Plugin<'sandbox'> {
  return Plugin.from({ config: () => ({ sandbox: options }), id: 'sandbox' })
}

/** Types of {@link sandbox}. */
export declare namespace sandbox {
  type Options = Plugin.Sandbox
}
