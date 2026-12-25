/**
 * Code Mode: the model calls its tools from JavaScript cells, as
 * `zeptos exec --orchestration code-mode` runs it.
 * @module
 */
import * as Plugin from '../Plugin.js'

/**
 * Returns a plugin that turns on Code Mode. The model gets `exec` and `wait` instead of its tools,
 * and calls each tool from inside a cell as `tools.<name>(input)`, or a `tool()` action as
 * `tools.<name>.<action>(input)`. Cells run in the session's sandbox, which `sandbox()`
 * configures. A client from `zeptos` has it by default and runs Code Mode wherever the harness
 * and sandbox can. As a client plugin, it requires Code Mode: a session without a workspace runs
 * it too, with the plugins' tools alone, and a session that cannot run it throws instead of
 * running direct calls. A session's `orchestration: 'direct'` still turns Code Mode off.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos/lite'
 * import { codeMode } from 'zeptos/plugins'
 * import { openai } from 'zeptos/providers'
 *
 * const client = Client.create({ plugins: [codeMode()], providers: [openai()] })
 * const session = await client.session.create({ harness: 'codex', model: 'gpt-6.1-sol' })
 * ```
 */
export function codeMode(): Plugin.Plugin<'codeMode'> {
  return Plugin.from({ config: () => ({ codeMode: true }), id: 'codeMode' })
}
