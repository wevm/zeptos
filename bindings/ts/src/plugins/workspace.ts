/**
 * The workspace: the harness's own tools in one directory, Read, Write, Edit, Bash, and TaskStop
 * for the claude harness, `exec_command` and `apply_patch` for codex and generic, and
 * `exec_command` for gemini, run by `zeptos-workspace.wasm` from the same Zig code `zeptos` runs
 * natively (`src/workspace/`).
 * @module
 */
import * as Environment from '../internal/Environment.js'
import * as Workspace from '../internal/Workspace.js'
import * as Plugin from '../Plugin.js'

/**
 * Returns a plugin that runs the session harness's own tools in `root` with each
 * harness's semantics, and tells the model about the directory. A Bash command run with
 * `run_in_background`, or one that reaches its timeout and does not start with `sleep`, keeps
 * running, and the model gets a notice when it ends. A turn waits for those before it ends, and
 * the end of a request stops what still runs. Needs Node, for its filesystem and processes.
 * Throws when `root` does not exist.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { workspace } from 'zeptos/plugins'
 * import { anthropic } from 'zeptos/providers'
 *
 * const client = Client.create({
 *   plugins: [workspace({ root: process.cwd() })],
 *   providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
 * })
 * ```
 */
export function workspace(options: workspace.Options): Plugin.Plugin<'workspace'> {
  const root = process.getBuiltinModule('node:fs').realpathSync.native(options.root)
  let compiled: Promise<WebAssembly.Module> | undefined
  let host: Workspace.Workspace | undefined
  let opened: Promise<Workspace.Workspace> | undefined
  const environment = Environment.gather(root)

  const compile = () =>
    (compiled ??= (async () => options.module ?? (await Workspace.compile()))().catch(
      (error: unknown) => {
        compiled = undefined
        throw error
      },
    ))
  // One workspace serves every session of the plugin, opened by the first tool call.
  const open = () =>
    (opened ??= (async () => (host = (await Workspace.load(await compile()))(root)))().catch(
      (error: unknown) => {
        opened = undefined
        throw error
      },
    ))

  return Plugin.from({
    async config() {
      // The module compiles in the next task, after the session's first request is out, and the
      // first tool call opens it. A failure surfaces at that call. No task runs before the host
      // opens, so the background calls answer for an empty workspace until then. Against an
      // instant provider on Bun, this brought the first word 1.2 ms sooner than compiling and
      // opening during `config`, and kept the opening out of a second turn.
      setTimeout(() => void compile().catch(() => undefined), 0)

      return {
        workspace: {
          environment,
          idle: (idle) => host?.idle(idle) ?? Promise.resolve(false),
          notices: (sessionId) => host?.notices(sessionId) ?? [],
          reap: (sessionId) => host?.reap(sessionId),
          // Only a session that asks for rules opens the workspace before its first request.
          rules: options.rules
            ? async (harness) => (await open()).rules(harness, options.sharedSkills ?? false)
            : undefined,
          run: async (call) => (await open()).run(call),
        },
      }
    },
    id: 'workspace',
  })
}

/** Types of {@link workspace}. */
export declare namespace workspace {
  type Options = {
    /**
     * The compiled workspace module, `zeptos/zeptos-workspace.wasm`, which `zig build`
     * writes. @default the module shipped beside this package, read from disk
     */
    module?: WebAssembly.Module | undefined
    /** The directory the tools run in. Relative paths in tool calls resolve against it. */
    root: string
    /**
     * Whether each session reads the rules and skills written for coding agents when it opens, as
     * `zeptos exec` does: the `AGENTS.md`, `CLAUDE.md`, and `SKILL.md` files of `root`, of the
     * directories above it, and of the user's home directory. The first request then waits for the
     * workspace module. The `plain` harness takes none.
     * @default false
     */
    rules?: boolean | undefined
    /**
     * Whether `rules` lists the same skills with their descriptions on every harness: those in the
     * `skills` directories of `.agents`, `.claude`, and `.codex`. By default, each harness lists
     * those its own client does. Without `rules`, it does nothing.
     * @default false
     */
    sharedSkills?: boolean | undefined
  }
}
