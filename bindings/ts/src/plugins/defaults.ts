/**
 * The default plugins: what a client from `zeptos` gives each session unless its own plugins
 * replace them, so the harness's tools and Code Mode run out of the box, as `zeptos exec` runs them
 * in its working directory. `zeptos/lite` gives none.
 * @module
 */
import type * as Plugin from '../Plugin.js'
import { codeMode } from './codeMode.js'
import { sandbox } from './sandbox.js'
import { workspace } from './workspace.js'

/**
 * Returns the default plugins: a {@link sandbox} with the defaults and {@link codeMode} on every
 * host, and a {@link workspace} in `root` on a host that reads the package's files from disk,
 * such as Node, Bun, or Deno. The workspace runs every tool call without asking unless the
 * client sets `permissionMode: 'ask'`. The default Code Mode runs wherever the harness and
 * sandbox can, and a session whose host cannot load the sandbox, such as a Worker without
 * `sandbox({ module })`, runs direct calls.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos/lite'
 * import { defaults, stream } from 'zeptos/plugins'
 * import { anthropic } from 'zeptos/providers'
 *
 * const client = Client.create({
 *   defaults: defaults({ root: '/repo' }),
 *   plugins: [stream()],
 *   providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
 * })
 * ```
 */
export function defaults(options: defaults.Options = {}): readonly Plugin.Plugin[] {
  const process = (globalThis as Globals).process
  // The workerd runtime offers a `node:fs` over its bundle, no `file:` module URL, and no
  // processes, so the workspace could read neither its module nor run Bash there.
  const local = typeof import.meta.url === 'string' && import.meta.url.startsWith('file:')
  if (!local || !process?.getBuiltinModule?.('node:fs')) return [sandbox(), codeMode()]
  return [workspace({ root: options.root ?? process.cwd() }), sandbox(), codeMode()]
}

/** Types of {@link defaults}. */
export declare namespace defaults {
  type Options = {
    /**
     * The directory the default workspace runs tools in. @default the process's working directory
     */
    root?: string | undefined
  }
}

/** The part of the global scope a host that reads files has. */
type Globals = {
  process?: { cwd(): string; getBuiltinModule?(id: string): unknown } | undefined
}
