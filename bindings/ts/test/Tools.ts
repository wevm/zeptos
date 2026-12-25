/**
 * A plugin of tools given as raw JSON Schema definitions, one function running every call, for
 * the suites and runners whose fixtures and scenarios name tools that way. Hosts write `tool()`.
 * @module
 */
import { Plugin } from 'zeptos'

/** Returns a plugin that offers `definitions` and runs each call with `call`. */
export function tools(options: tools.Options): Plugin.Plugin<'tools'> {
  return Plugin.from({
    config: () => ({
      ...(options.servers ? { servers: options.servers } : {}),
      tools: options.definitions,
    }),
    id: 'tools',
    ops: { tool: (_, call) => options.call(call) },
  })
}

/** Types of {@link tools}. */
export declare namespace tools {
  type Options = {
    /** Runs one call. */
    call: (call: Plugin.ToolCall) => unknown
    /** The tools the model can call. */
    definitions: readonly Plugin.Tool[]
    /** The MCP servers whose tools `definitions` holds. */
    servers?: readonly Plugin.McpServer[] | undefined
  }
}
