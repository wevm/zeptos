/**
 * MCP servers: the tools of each server a session opens, offered to the model after the
 * harness's own, as `zeptos exec --mcp-config` offers them (`bindings/zig/host/mcp.zig`).
 * @module
 */
import * as Mcp from '../internal/Mcp.js'
import * as Plugin from '../Plugin.js'

/**
 * Returns a plugin that opens `servers` for each session and offers their tools, each named
 * `mcp__<server>__<tool>`, so the harness frames each result as Claude Code or Codex CLI frames
 * it. A server is a `command` to start over stdin and stdout, or a Streamable HTTP `url`. The
 * session tries the 2026-07-28 protocol and falls back to the 2025 one. A stdio server needs
 * Node, and stops when its session closes. A server that cannot open fails the session's creation
 * with `Mcp.ConnectError`.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { mcp } from 'zeptos/plugins'
 * import { anthropic } from 'zeptos/providers'
 *
 * const client = Client.create({
 *   plugins: [
 *     mcp({
 *       servers: [
 *         {
 *           args: ['-y', '@modelcontextprotocol/server-everything'],
 *           command: 'npx',
 *           name: 'everything',
 *         },
 *       ],
 *     }),
 *   ],
 *   providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
 * })
 * ```
 */
export function mcp(options: mcp.Options): Plugin.Plugin<'mcp'> {
  let module: Promise<Mcp.Module> | undefined
  // Each open session's servers, by the session instance, since a session created twice with one
  // id closes the instance that lost while the other keeps its servers.
  const opened = new Map<object, Mcp.Mcp>()

  return Plugin.from({
    async config(context) {
      module ??= (async () => {
        const compiled = options.module ?? (await Mcp.compile())
        if (!compiled) throw new Mcp.ConnectError({ reason: 'connect-failed' })
        return Mcp.load(compiled)
      })().catch((error: unknown) => {
        module = undefined
        throw error
      })
      const servers = await Mcp.connect(await module, { servers: options.servers })
      const session = context.session
      opened.set(session, servers)
      session.on('status', (status) => {
        if (status !== 'closed') return
        servers.close()
        opened.delete(session)
      })
      return {
        servers: servers.servers,
        tools: servers.tools.map((tool) => ({
          description: tool.description,
          inputSchema: tool.inputSchema,
          name: tool.name,
          server: tool.server,
        })),
      }
    },
    id: 'mcp',
    ops: {
      tool: (context, call) => {
        const servers = opened.get(context.session)
        if (!servers) throw new Error(`No MCP tool named ${call.name} is available.`)
        return servers.call({ input: call.input, name: call.name, signal: call.signal })
      },
    },
  })
}

/** Types of {@link mcp}. */
export declare namespace mcp {
  type Options = {
    /**
     * The compiled client module, `zeptos/zeptos-mcp.wasm`, which `zig build mcp-wasm`
     * writes.
     * @default the module shipped beside this package, read from disk
     */
    module?: WebAssembly.Module | undefined
    /** The servers, each with a name unique among them, made of `[A-Za-z0-9_-]`. */
    servers: readonly Mcp.Server[]
  }
}
