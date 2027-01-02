/**
 * The contract of a plugin, which adds a capability to a client and its sessions: a namespace of
 * actions on the client or on each session, what it adds to the agent, and the host calls it
 * answers. A host bundles only the plugins it imports.
 * @module
 */
import type * as Client from './Client.js'
import * as Errors from './Errors.js'
import type * as Cell from './internal/Cell.js'
import type * as Hand from './internal/Hand.js'
import type * as Session from './Session.js'
import type * as Store from './Store.js'

/**
 * A plugin: its namespace's name, its actions, what it configures, and the host calls it answers.
 */
export type Plugin<id extends string = string, actions = unknown, clientActions = unknown> = {
  /**
   * Builds the plugin's namespace on the session, once, when the session opens. Absent, the plugin
   * adds no namespace to sessions.
   */
  actions?: ((context: Context) => actions) | undefined
  /**
   * Builds the plugin's namespace on the client, once, in `Client.create`. Absent, the plugin adds
   * no namespace to the client. Only `plugins` add one, not `defaults`.
   */
  clientActions?: ((context: ClientContext) => clientActions) | undefined
  /** Returns what the plugin adds to the agent, once, when the session opens. */
  config?: ((context: Context) => Configuration | Promise<Configuration>) | undefined
  /** @internal The hand selector. An unnamed hand sets it to undefined. */
  handId?: string | undefined
  /** @internal Whether a hand says what it is good for, so `run_on_hand` reaches it. */
  handDescribed?: boolean | undefined
  /**
   * The name of the plugin's namespaces, such as `tools`. It cannot be the name of a built-in
   * member of a session or a client, such as `send` or `inbox`, or of an emitter method.
   */
  id: id
  /** The host calls the plugin answers for the agent. */
  ops?: Partial<Ops> | undefined
}

/** What a plugin adds to the agent. */
export type Configuration = {
  /**
   * Turns on Code Mode: the claude and codex harnesses offer the model `exec` and `wait` in place
   * of their tools, and the model calls them from JavaScript cells that run in the session's
   * sandbox. One plugin at most configures it.
   */
  codeMode?: true | undefined
  /** The session's Zembed sandbox, which runs its cells. One plugin at most configures it. */
  sandbox?: Sandbox | undefined
  /**
   * Streams the session's deltas live: `assistant.delta` and, with `toolInput`, `tool.input.delta`
   * reach `live` listeners with seq 0, and the log keeps only the finished messages and calls.
   * One plugin at most streams.
   */
  stream?: Stream | undefined
  /** The MCP servers whose tools `tools` holds. A tool names its server in `server`. */
  servers?: readonly McpServer[] | undefined
  /**
   * Tools the model can call, after the harness's own. The plugin's `ops.tool` runs them. Agents
   * can call them too. In the Zig SDK a tool opts in with `agents`, since its agents run on threads
   * of their own.
   */
  tools?: readonly Tool[] | undefined
  /**
   * The workspace that runs the harness's own tools, such as the claude harness's Read and Bash,
   * the codex harness's `exec_command`, or the generic harness's `shell`, and every call of a tool
   * no plugin declares. One plugin at most gives a workspace. Without one, the harness offers none
   * of its own tools and says nothing about the machine, so the model sees only the plugins' tools.
   */
  workspace?: Workspace | undefined
}

/** An MCP server a plugin serves tools of. */
export type McpServer = {
  /** The server's instructions for the model, from its `initialize` result. @default '' */
  instructions?: string | undefined
  /** The server's name, unique within the session, such as `docs`. */
  name: string
}

/**
 * A session's Zembed sandbox: JavaScript, files under `/workspace`, a shell, and Python, which
 * cells reach as `tools.fs`, `tools.sh`, and `tools.py`.
 */
export type Sandbox = {
  /**
   * Files the sandbox starts with, by absolute path under `/workspace`, as UTF-8 text or bytes.
   * Cells read and edit them, and an edit stays in the session's sandbox. A checkpoint restores
   * only with the same files.
   */
  files?: Readonly<Record<string, string | Uint8Array>> | undefined
  /**
   * A runtime image from Zembed's `Image.build`, whose setup scripts define globals every cell
   * starts with. A checkpoint restores only with the same image bytes.
   */
  image?: Uint8Array | undefined
  /**
   * Interrupt checks across all runs of a cell. Zero selects Zembed's ceiling of 10 billion
   * fuel units. Each check costs 10,000 units after the first 10,000.
   * @default 1000000
   */
  interruptChecks?: number | undefined
  /**
   * The most bytes a cell's heap may hold, from 2 MiB to Zembed's 64 MiB.
   * @default 67108864, 64 MiB
   */
  memoryBytes?: number | undefined
  /**
   * Zembed's compiled module with the shell and Python, imported from
   * `zembed/zembed-core-py.wasm`, for a host that compiles no wasm at runtime, such as Cloudflare
   * Workers. Others read the file.
   */
  module?: WebAssembly.Module | undefined
}

/** How a session streams its deltas. */
export type Stream = {
  /** Whether tool calls stream their input as the model writes it. @default false */
  toolInput?: boolean | undefined
}

/**
 * The rules and skills of a workspace and its user, each in its harness's own text, or empty. The
 * codex harness frames a text without Codex's tags.
 */
export type Rules = {
  /** The text of the `AGENTS.md` and `CLAUDE.md` files. */
  instructions: string
  /** The list of the skills and their files. */
  skills: string
}

/** A workspace: where the harness's tools run, and what the harness tells the model about it. */
export type Workspace = {
  /** Facts for the harness's environment reminder, as `zeptos` gathers them. */
  environment: {
    /**
     * The machine's architecture as Node names it, such as `arm64`, sent in a Claude plan's
     * `x-stainless-arch`.
     * @default 'x64'
     */
    arch?: string | undefined
    /** Whether the directory is inside a Git repository. */
    isGit: boolean
    /** The operating system and its release, such as `Linux 6.1.0`. */
    osVersion: string
    /** The platform, such as `linux`. */
    platform: string
    /** The shell's name, such as `bash`. */
    shell: string
    /** The directory the tools run in, resolved. */
    workdir: string
  }
  /**
   * The hand's catalog for the codex runner summary. The legacy `cells` capability does not
   * move Code Mode off the brain.
   */
  hand?:
    | { cells?: boolean | undefined; name: string; tools: number; workspace: string | undefined }
    | undefined
  /** @internal Runs Code Mode cells in the hand's sandbox. Absent, the brain runs them. */
  cells?:
    | {
        /** Drops the cell that operation `op` last drove, or every cell of the session. */
        drop(sessionId: string, op?: bigint): void
        step(step: Cell.Step): Promise<Cell.Answer>
      }
    | undefined
  /** @internal Keeps a hand between the steps of a `run_on_hand` call, until the returned function. */
  hold?: (() => () => void) | undefined
  /** @internal What a described hand is good for, and its frame module (`internal/Hand.ts`). */
  offload?: { codec: () => Promise<Hand.Codec>; description: string } | undefined
  /**
   * @internal Runs an agent's calls apart from the session's. `agent` is the session of the agent, or
   * of its ancestor below the root. `endTurn` follows each of the agent's turns, and `close` ends
   * what the agent used.
   */
  forAgent?:
    | ((agent: string) => {
        cells: Workspace['cells']
        close(): void
        endTurn(): void
        run: Workspace['run']
      })
    | undefined
  /** @internal Attaches a named hand for this turn and returns its catalog. */
  selectHand?: (
    signal: AbortSignal,
    root: boolean,
  ) => Promise<NonNullable<Workspace['hand']> | undefined>
  /**
   * Reads the rules and skills written for coding agents, as `harness` sends them. A session
   * calls it once, when it opens.
   */
  rules?: ((harness: 'claude' | 'codex' | 'generic' | 'grok') => Promise<Rules>) | undefined
  /**
   * Runs one workspace action. `input` holds its JSON and `callId` identifies a direct call
   * by its provider id or a nested action by `zeptos/code-` and its Zembed operation id.
   * `cell` and `tools` belong to the legacy whole-cell protocol. Returns the result text and
   * whether it is an error.
   */
  run(call: {
    callId: string
    cell?: boolean | undefined
    /** @internal Check the owner's lease after a hand waits for the wire. */
    dispatch?: () => Promise<boolean>
    harness: 'claude' | 'codex' | 'generic' | 'grok'
    input: string
    model: string
    name: string
    /**
     * The session has a past from before it opened, so the model may have read files that the
     * workspace knows nothing about. @default false
     */
    resumed?: boolean | undefined
    sessionId: string
    signal: AbortSignal
    tools?:
      | {
          names: readonly string[]
          /** Runs one call of a plugin tool, as a direct call runs it. `input` is its JSON text. */
          run(call: {
            callId: string
            input: string
            name: string
          }): Promise<{ error: boolean; text: string }>
        }
      | undefined
  }): Promise<{ error: boolean; text: string }>
  /**
   * Waits at the end of a turn while the session has background work: resolves `true` once
   * `notices` has one for the session, and `false` once nothing of the session runs or `signal`
   * aborts. Absent, the workspace runs no background work and turns end at once.
   */
  idle?: ((options: { sessionId: string; signal: AbortSignal }) => Promise<boolean>) | undefined
  /**
   * The notices of the session's background work that ended or stalled since the last call, in
   * order, each once. The session gives them to the model after the next tool result, or at the
   * end of the turn, which then continues.
   */
  notices?: ((sessionId: string) => readonly string[]) | undefined
  /** Stops the session's background work that still runs, without notices, when a request ends. */
  reap?: ((sessionId: string) => void) | undefined
}

/** A tool the model can call, run by the plugin that declares it. */
export type Tool = {
  /** What the tool does, for the model. */
  description: string
  /**
   * What running the tool does: `external` changes something outside the session, which a restart
   * must not repeat unknowingly, `idempotent` is safe to run again, and `none` changes nothing.
   * The engine runs consecutive `none` calls beside each other, and asks `permit` before the others in `ask`
   * mode. @default 'external'
   */
  effect?: 'external' | 'idempotent' | 'none' | undefined
  /** The JSON Schema of the tool's input, an object schema. */
  inputSchema: Readonly<Record<string, unknown>>
  /** The tool's name, unique within the session. */
  name: string
  /**
   * The MCP server in `servers` that serves the tool. An MCP tool is named
   * `mcp__<server>__<tool>`, and its call returns the server's `CallToolResult`, as an object or
   * its JSON text, which the harness frames as Claude Code or Codex CLI frames it.
   */
  server?: string | undefined
  /**
   * Whether a call lasts until its work ends, however long that takes, as a clone does. A Code Mode
   * script that awaits the call does not yield, so the model never polls for it. The call's `signal`
   * aborts on a cancel. @default false
   */
  waits?: boolean | undefined
}

/** The host calls a plugin can answer for the agent. */
export type Ops = {
  /**
   * Runs one call of a tool the plugin declared. A string reaches the model as text, and any
   * other value as JSON. A thrown error reaches the model as the tool's error.
   */
  tool(context: Context, call: ToolCall): unknown
}

/** One call of a plugin's tool. */
export type ToolCall = {
  /** The model's id for the call. */
  callId: string
  /** Pass to the store's `appendFenced` to reject writes after takeover. Absent without a lease. */
  fence?: Store.Fence | undefined
  /** The input the model wrote, matching the tool's `inputSchema`. */
  input: unknown
  /** The tool's name. */
  name: string
  /** Zembed's stable receipt key for a cell call. Direct calls omit it. */
  operationId?: string | undefined
  /** The request the call belongs to. */
  requestId: string
  /** The session whose agent made the call. */
  sessionId: string
  /** Aborts when the request is cancelled or the session is disposed. */
  signal: AbortSignal
}

/** What each of a plugin's functions receives from its session. */
export type Context = {
  /** The session the plugin is on. */
  session: Session.Session
}

/** What a plugin's `clientActions` receives. */
export type ClientContext = {
  /** The client the plugin is on. */
  client: Client.Client
}

/**
 * The namespaces that `plugins` add to a session, one for each plugin with actions, by its `id`.
 */
export type Namespaces<plugins extends readonly Plugin[]> = {
  [
    plugin in plugins[number] as unknown extends ActionsOf<plugin> ? never : plugin['id']
  ]: ActionsOf<plugin>
}

/** The namespaces that `plugins` add to a client, one for each plugin with `clientActions`. */
export type ClientNamespaces<plugins extends readonly Plugin[]> = {
  [
    plugin in plugins[number] as unknown extends ClientActionsOf<plugin> ? never : plugin['id']
  ]: ClientActionsOf<plugin>
}

/** The actions of `plugin`, or `unknown` for a plugin without actions. */
type ActionsOf<plugin> = plugin extends Plugin<string, infer actions, unknown> ? actions : never

/** The hand ids a session can select, or any string for a client with erased plugin types. */
export type HandId<plugins extends readonly Plugin[]> = Plugin extends plugins[number]
  ? string
  : Extract<plugins[number], { handId: string }>['handId']

/** The client actions of `plugin`, or `unknown` for a plugin without them. */
type ClientActionsOf<plugin> =
  plugin extends Plugin<string, unknown, infer clientActions> ? clientActions : never

/**
 * Returns `plugin` as it was given, keeping its `id` and actions as literal types so the session's
 * type holds `session[id]`.
 *
 * @example
 * ```ts
 * import { Client, Plugin } from 'zeptos'
 *
 * const clock = Plugin.from({
 *   actions: () => ({ now: () => Date.now() }),
 *   id: 'clock',
 * })
 *
 * const client = Client.create({ plugins: [clock], providers })
 * const session = await client.session.create()
 * session.clock.now()
 * ```
 */
export function from<const id extends string, actions = unknown, clientActions = unknown>(
  plugin: Plugin<id, actions, clientActions>,
): Plugin<id, actions, clientActions> {
  return plugin
}

/** @internal What a session's plugins configure together. */
export type Configured = {
  /**
   * Whether a plugin turns on Code Mode: `requested` from a client plugin, which requires it, or
   * `default` from a default plugin, which runs it wherever the harness and sandbox can.
   */
  codeMode: 'default' | 'requested' | undefined
  /** The tools the model can call, in plugin order. */
  definitions: Tool[]
  /** The workspaces that attach only when a turn selects them. */
  hands: Map<string, Workspace>
  /** The module that runs `run_on_hand` calls, once two hands exist and one has a description. */
  offload: { codec: Hand.Codec; name: string } | undefined
  /** The plugins the session has: every client plugin, then each default that did not yield. */
  plugins: Plugin[]
  /** The session's sandbox, from the one plugin that configures it. */
  sandbox: Sandbox | undefined
  /** The MCP servers the plugins serve tools of, in plugin order. */
  servers: McpServer[]
  /** How the session streams its deltas, from the one plugin that streams. */
  stream: Stream | undefined
  /** The plugin that runs each tool, by tool name. */
  tools: Map<string, Plugin>
  /** The workspace one plugin gave, if any. */
  workspace: Workspace | undefined
}

/**
 * @internal Runs each plugin's `config` with `context` and combines them. Two tools of one name,
 * or two workspaces, throw {@link ConflictError}, and tools without `ops.tool`
 * {@link MissingOpError}. Each of `defaults` then joins after `plugins` unless it yields: a
 * default yields to a plugin with its `id`, and to plugins that already configure its stream,
 * its workspace, or one of its tool names, so `hand()` replaces a default `workspace()`.
 */
export async function configure(
  plugins: readonly Plugin[],
  context: Context,
  defaults: readonly Plugin[] = [],
): Promise<Configured> {
  const configured: Configured = {
    codeMode: undefined,
    definitions: [],
    hands: new Map(),
    offload: undefined,
    plugins: [],
    sandbox: undefined,
    servers: [],
    stream: undefined,
    tools: new Map(),
    workspace: undefined,
  }
  const ids = new Set(plugins.map((plugin) => plugin.id))
  const entries = [
    ...plugins.map((plugin) => ({ fallback: false, plugin })),
    ...defaults
      .filter((plugin) => !ids.has(plugin.id))
      .map((plugin) => ({ fallback: true, plugin })),
  ]

  // Whether `configured.workspace` is a hand.
  let ownHand = false
  for (const { fallback, plugin } of entries) {
    // A default's slots are known only from its config, so one that yields has run it.
    const config = await plugin.config?.(context)
    const yields =
      fallback &&
      ((config?.stream && configured.stream) ||
        (config?.codeMode && configured.codeMode) ||
        (config?.sandbox && configured.sandbox) ||
        (config?.workspace && (configured.workspace || configured.hands.size > 0)) ||
        config?.tools?.some((tool) => configured.tools.has(tool.name)))
    if (yields) continue

    configured.plugins.push(plugin)
    if (config?.codeMode) {
      if (configured.codeMode) throw new ConflictError({ configuration: 'codeMode' })
      configured.codeMode = fallback ? 'default' : 'requested'
    }
    if (config?.sandbox) {
      if (configured.sandbox) throw new ConflictError({ configuration: 'sandbox' })
      configured.sandbox = config.sandbox
    }
    if (config?.stream) {
      if (configured.stream) throw new ConflictError({ configuration: 'stream' })
      configured.stream = config.stream
    }
    if (config?.workspace) {
      // Two workspaces go together only as hands, of which one may have no id.
      const isHand = 'handId' in plugin
      if (
        configured.workspace
          ? !ownHand || plugin.handId === undefined
          : configured.hands.size > 0 && !isHand
      )
        throw new ConflictError({ configuration: 'workspace' })
      if (plugin.handId === undefined) ownHand = isHand
      if (plugin.handId === undefined) configured.workspace = config.workspace
      else configured.hands.set(plugin.handId, config.workspace)
    }
    if (config?.servers) configured.servers.push(...config.servers)
    if (!config?.tools?.length) continue
    if (!plugin.ops?.tool) throw new MissingOpError({ id: plugin.id, op: 'tool' })

    for (const tool of config.tools) {
      if (configured.tools.has(tool.name)) throw new ConflictError({ tool: tool.name })
      configured.tools.set(tool.name, plugin)
      configured.definitions.push(tool)
    }
  }
  await offload(configured)
  return configured
}

/** Offers `run_on_hand` once two hands exist and one has a description. */
async function offload(configured: Configured) {
  // A hand without an id is the session's own, and only `run_on_hand` reaches the ones beside it.
  if (configured.hands.size < (configured.workspace ? 1 : 2)) return
  const described = [...configured.hands].flatMap(([id, workspace]) =>
    workspace.offload ? [{ ...workspace.offload, id }] : [],
  )
  if (!described[0]) return
  const codec = await described[0].codec()
  const tool = codec.offloadTool(described.map(({ description, id }) => ({ description, id })))
  if (configured.tools.has(tool.name)) throw new ConflictError({ tool: tool.name })
  configured.offload = { codec, name: tool.name }
  configured.definitions.push(tool)
}

/**
 * Thrown by `Client.create` when two plugins share an `id`, and when a session opens with two tools
 * of one name or two plugins that give a workspace.
 */
export class ConflictError extends Errors.BaseError {
  override readonly name = 'Plugin.ConflictError'

  constructor(
    options:
      | { configuration: 'codeMode' | 'sandbox' | 'stream' | 'workspace' }
      | { id: string }
      | { tool: string },
  ) {
    super(
      (() => {
        if ('id' in options) return `Two plugins have the id "${options.id}".`
        if ('tool' in options) return `Two tools have the name "${options.tool}".`
        return `Two plugins configure \`${options.configuration}\`.`
      })(),
    )
  }
}

/**
 * Thrown by `tool()` when a tool's or an action's name is not an identifier, or contains `__`,
 * and when an action's `input` is not a Standard Schema with Standard JSON Schema.
 */
export class InvalidToolError extends Errors.BaseError {
  override readonly name = 'Plugin.InvalidToolError'

  constructor(options: { name: string; schema?: true | undefined }) {
    super(
      options.schema
        ? `The input of "${options.name}" has no Standard JSON Schema.`
        : `The tool name "${options.name}" is not an identifier without "__".`,
    )
  }
}

/**
 * Thrown when a session opens with a plugin that declares tools but has no `ops.tool` to run them.
 */
export class MissingOpError extends Errors.BaseError {
  override readonly name = 'Plugin.MissingOpError'

  constructor(options: { id: string; op: keyof Ops }) {
    super(`The plugin "${options.id}" needs \`ops.${options.op}\`.`)
  }
}

/**
 * Thrown by `Client.create` when a plugin's `id` is the name of a member every session has, or a
 * plugin with `clientActions` takes the name of a member every client has.
 */
export class ReservedError extends Errors.BaseError {
  override readonly name = 'Plugin.ReservedError'

  constructor(options: { id: string }) {
    super(`The plugin id "${options.id}" is the name of a built-in member.`)
  }
}
