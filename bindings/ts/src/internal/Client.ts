/**
 * The `Client` module of the `zeptos` entrypoint: `zeptos/lite`'s, whose `create` defaults
 * `defaults` to the default plugins of `zeptos/plugins`' `defaults()`.
 * @module
 */
import * as Client from '../Client.js'
import type * as Plugin from '../Plugin.js'
import { defaults } from '../plugins/defaults.js'
import type * as Provider from '../Provider.js'

/** Every export of `zeptos/lite`'s `Client` module, with `create` replaced below. */
export * from '../Client.js'

/**
 * Creates a client for sessions that run on `providers`, with the default plugins: a workspace in
 * the working directory on a host that reads files. `plugins` add to them, and a plugin with a
 * default's `id`, a workspace such as `hand()`'s, a stream, or one of its tool names replaces that
 * default. `defaults: []` gives none. Tool calls run without asking unless `permissionMode` is
 * `ask`. Otherwise the same as `zeptos/lite`'s `Client.create`.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { anthropic } from 'zeptos/providers'
 *
 * const client = Client.create({
 *   providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
 * })
 *
 * const session = await client.session.create() // Read, Write, Edit, and Bash in process.cwd()
 * ```
 */
export function create<
  const providers extends readonly Provider.Provider[],
  const plugins extends readonly Plugin.Plugin[] = readonly [],
>(options: create.Options<providers, plugins>): Client.Client<providers, plugins> {
  return Client.create({ ...options, defaults: options.defaults ?? defaults() })
}

/** Types of {@link create}. */
export declare namespace create {
  type Options<
    providers extends readonly Provider.Provider[] = readonly Provider.Provider[],
    plugins extends readonly Plugin.Plugin[] = readonly Plugin.Plugin[],
  > = Client.create.Options<providers, plugins>
}
