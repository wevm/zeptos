/**
 * The hand: runs the harness's tool calls on a hand, a `zeptos hand`
 * process, in place of a local workspace, as `zeptos exec --runner-connect` and `zeptos exec --hand` do
 * (`bindings/zig/host/hand.zig`, `bindings/zig/host/drive.zig`). It runs in replace mode, the only one `zeptos` serves.
 * `connect` returns a WebSocket, a type that Zig lacks, so Zig has no `connect`.
 * @module
 */
import type * as Cell from '../internal/Cell.js'
import * as Environment from '../internal/Environment.js'
import * as Hand from '../internal/Hand.js'
import * as Plugin from '../Plugin.js'

/**
 * Returns a plugin that attaches each session to a hand: over a WebSocket to a hand that listens at
 * `url` (`ws://HOST:PORT` or `wss://HOST`), with `token` as its bearer, or over the stdin and stdout of the process
 * `command` starts under `sh -c`, one JSON frame a line, such as `ssh HOST zeptos hand --stdio`. The
 * hand's catalog names it, and the harness tells the model the hand's workspace and tool count.
 * The permitted workspace calls of a reply go to the hand side by side. Each turn ends with
 * `CancelTurn`. Needs any harness but `plain`, which has no tools. The brain runs cells by default and checks
 * `allowedTools` before each nested workspace call. A single unnamed hand attaches at session
 * open and throws `Hand.AttachError` after 40 s.
 * Named hands attach on first use and stay open until the session closes. A failed attachment
 * fails that turn without switching hands. Hands replace the workspace, so omit `workspace()`.
 *
 * With `workspace`, the model is called without the hand, and the first tool call connects to it or
 * starts its command. `idleMs` lets the hand go after a turn that used it, and the next tool call
 * reaches it again. A hand out of reach or in another directory fails its calls, not the turn.
 *
 * With `cells: 'hand'`, the hand's sandbox runs the scripts too, and the brain runs none.
 *
 * With `scope: 'isolate'` too, each agent of the tree has a hand of its own. Agents on machines of
 * their own share no files, and no agent's call waits for another's.
 *
 * A link that drops is dialed again, and the hand's kept replies resume its calls while the hand's
 * process lives. After a restart of the hand, a call it held has an unknown outcome.
 *
 * `url` and `command` need Node. `connect` returns a WebSocket the host opened, such as one to a
 * container or one a machine behind a router dialed in with, and needs no Node API. Where the
 * package cannot read its files, pass `module` too.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { hand } from 'zeptos/plugins'
 * import { openai } from 'zeptos/providers'
 *
 * const client = Client.create({
 *   plugins: [hand({ token: process.env.ZEPTOS_RUNNER_TOKEN!, url: 'ws://127.0.0.1:7001' })],
 *   providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
 * })
 * const session = await client.session.create({ harness: 'codex', model: 'gpt-6.1-sol' })
 * ```
 */
export function hand<const id extends string>(
  options: hand.Options & { id: id },
): Plugin.Plugin<`hand:${id}`> & { handId: id }
export function hand(options: hand.Options & { id?: undefined }): Plugin.Plugin<'hand'>
export function hand(options: hand.Options): Plugin.Plugin
export function hand(options: hand.Options): Plugin.Plugin {
  const allowed = options.allowedTools === undefined ? undefined : new Set(options.allowedTools)
  const id = options.id
  if (id !== undefined && (typeof id !== 'string' || !id.trim() || id.includes('\0')))
    throw new TypeError('A hand id must be a nonempty string without NUL.')
  const { description, idleMs, scope, workspace: declared } = options
  if (description !== undefined && (!description || id === undefined))
    throw new TypeError('A hand description needs an `id` and must not be empty.')
  if (declared === '') throw new TypeError('A hand workspace must not be empty.')
  if (idleMs !== undefined && (declared === undefined || !(idleMs >= 0)))
    throw new TypeError('A hand needs `workspace` and at least 0 ms for `idleMs`.')
  if (scope === 'isolate' && (declared === undefined || id !== undefined || 'url' in options))
    throw new TypeError('The scope `isolate` needs `workspace`, and excludes `id` and `url`.')
  const upgrade = 'url' in options ? upgradeHeaders(options) : undefined
  const environment = (() => {
    // A runtime without a filesystem, such as a Worker, has only the hand's facts to report.
    if ('connect' in options && options.root === undefined)
      return { isGit: false, osVersion: '', platform: 'linux', shell: 'bash', workdir: '/' }
    const fs = process.getBuiltinModule('node:fs')
    return Environment.gather(fs.realpathSync.native(options.root ?? '.'))
  })()
  let codec: Promise<Hand.Codec> | undefined

  function load() {
    codec ??= (async () => Hand.codec(options.module ?? (await Hand.compile())))().catch(
      (error: unknown) => {
        codec = undefined
        throw error
      },
    )
    return codec
  }

  async function attach(
    context: { agent: string | undefined; sessionId: string },
    signal: AbortSignal,
  ) {
    const connection = await Hand.attach({
      ...target(options, { ...context, upgrade }),
      codec: await load(),
      hostContext: crypto.randomUUID(),
      signal,
    })
    // Remote cells dispatch nested calls without consulting the brain.
    return allowed ? { ...connection, cells: false } : connection
  }

  return Plugin.from({
    async config(context) {
      const session = context.session
      // The session's turn, from 1, which names each call's `turn_id`.
      let turn = 1

      /** The session's way to its hand, or with `scope: 'isolate'` the way of `agent` to its own. */
      function open(agent?: string) {
        const closing = new AbortController()
        let attached: Hand.Hand | undefined
        let connecting: ReturnType<typeof attach> | undefined
        // The runtime of the hand first used. Another one forgot what the session read.
        let first: string | undefined
        let selected = false
        // The turn of the session, or of `agent`, used the hand and has not ended.
        let inTurn = false
        // The calls that run, and the calls ever made, which show whether the hand rested.
        let running = 0
        let calls = 0
        // The sessions whose cells the hand holds, which would end with it.
        const held = new Set<string>()
        let resting: ReturnType<typeof setTimeout> | undefined

        /** Attaches once for every caller that waits. */
        function connect(reach: () => ReturnType<typeof attach>) {
          connecting ??= reach()
            .then((connection) => {
              if (session.status === 'closed') connection.close()
              else attached = connection
              return connection
            })
            .finally(() => {
              connecting = undefined
            })
          return connecting
        }

        /** Reaches a hand that declares its workspace, or returns why a call on it cannot run. */
        async function reached(signal: AbortSignal): Promise<Hand.Hand | string> {
          // A command's process that ended is started again, and a socket dials itself.
          if (attached && 'command' in options && !attached.connected()) {
            attached.close()
            attached = undefined
          }
          const connection =
            attached ??
            (await Promise.race([
              connect(() => dialed(closing.signal)).catch(() => undefined),
              aborted(signal),
            ]))
          if (!connection || signal.aborted) return Hand.notDispatched
          if (connection.workspace === declared) return connection
          connection.close()
          if (attached === connection) attached = undefined
          return (
            `The hand works in ${connection.workspace ?? ''}, not in ${declared}, so this call did ` +
            'not run.'
          )
        }

        /** Attaches, again and again for {@link Hand.reconnectMs} unless a command starts the hand. */
        async function dialed(signal: AbortSignal) {
          const started = Date.now()
          for (;;) {
            try {
              return await attach({ agent, sessionId: session.id }, signal)
            } catch (error) {
              const reason = error instanceof Hand.AttachError ? error.reason : undefined
              const final = reason === undefined || reason === 'refused' || reason === 'invalid-url'
              if (final || 'command' in options || signal.aborted) throw error
              if (Date.now() - started >= Hand.reconnectMs) throw error
              await new Promise((resolve) => setTimeout(resolve, Hand.redialMs))
            }
          }
        }

        /** Lets the hand go once no call came for `idleMs`, unless another turn took it. */
        function rest() {
          clearTimeout(resting)
          if (idleMs === undefined || session.status === 'closed') return
          const seen = calls
          resting = setTimeout(() => {
            if (inTurn) return
            // The agents a turn leaves running call on.
            if (calls !== seen || running > 0 || held.size > 0 || connecting) return rest()
            attached?.close()
            attached = undefined
          }, idleMs)
          // An idle hand keeps no Node process alive. Other runtimes return a number.
          if (typeof resting === 'object') resting.unref?.()
        }

        /** Runs `use` on the hand for `sessionId`, or returns why the hand cannot be reached. */
        async function using<value>(
          call: { sessionId: string; signal: AbortSignal },
          use: (target: Hand.Hand) => Promise<value>,
        ): Promise<string | value> {
          if (agent !== undefined || call.sessionId === session.id) inTurn = true
          calls++
          running++
          try {
            const target = declared === undefined ? attached : await reached(call.signal)
            if (!target) throw new Error('The hand is not attached.')
            if (typeof target === 'string') return target
            first ??= target.runtime
            return await use(target)
          } finally {
            running--
          }
        }

        return {
          cells:
            options.cells === 'hand'
              ? {
                  drop(sessionId: string, op?: bigint) {
                    if (op === undefined) held.delete(sessionId)
                    attached?.drop(sessionId, op)
                  },
                  // `allowedTools` still covers each call that a script makes.
                  async step(step: Cell.Step): Promise<Cell.Answer> {
                    held.add(step.sessionId)
                    const answer = await using(step, (target) => target.step(step))
                    if (typeof answer !== 'string') return answer
                    return { report: JSON.stringify({ error: answer }), status: 2 }
                  },
                }
              : undefined,
          /** Attaches before a call needs the hand, for its catalog. */
          async catalog(signal: AbortSignal) {
            if (!attached) await connect(() => attach({ agent, sessionId: session.id }, signal))
            return attached
          },
          close() {
            clearTimeout(resting)
            closing.abort()
            attached?.close()
          },
          endTurn() {
            // An agent ends no turn on a hand, its own or a shared one.
            if (agent === undefined && (id === undefined || selected || inTurn))
              void attached?.cancelTurn(session.id)
            selected = false
            inTurn = false
            rest()
          },
          hold() {
            running++
            return () => {
              running--
              // No end of a turn follows the call of an agent that outlives the session's.
              if (!inTurn) rest()
            }
          },
          // A flagged `exec` or `wait` runs as a cell on the hand, its nested calls beside it,
          // and its calls to the session's plugin tools come back here.
          async run(call: Parameters<Plugin.Workspace['run']>[0]) {
            if (allowed && (call.cell || !allowed.has(call.name)))
              return { error: true, text: 'Tool not allowed by this hand.' }
            const request = { ...call, turn }
            const reply = await using(call, (target) => {
              const resumed = call.resumed !== false || target.runtime !== first
              return call.cell ? target.cell(request) : target.call({ ...request, resumed })
            })
            return typeof reply === 'string' ? { error: true, text: reply } : reply
          },
          select() {
            selected = true
          },
        }
      }

      const root = open()
      const agents = new Set<ReturnType<typeof open>>()
      const hand =
        id === undefined && declared === undefined
          ? await root.catalog(new AbortController().signal)
          : undefined

      // The brain ends each turn on its hand with `CancelTurn`, and counts the next turn.
      session.on('events', (events) => {
        for (const event of events) {
          if (event.type !== 'run.completed' && event.type !== 'run.failed') continue
          root.endTurn()
          turn++
        }
      })
      session.on('status', (status) => {
        if (status !== 'closed') return
        root.close()
        for (const agent of agents) agent.close()
      })

      return {
        workspace: {
          cells: root.cells,
          // The brain's facts, except that the model works in the hand's workspace.
          environment: {
            ...environment,
            workdir: declared ?? hand?.workspace ?? environment.workdir,
          },
          forAgent:
            scope === 'isolate'
              ? (session) => {
                  const agent = open(session)
                  agents.add(agent)
                  return {
                    cells: agent.cells,
                    close() {
                      agents.delete(agent)
                      agent.close()
                    },
                    endTurn: agent.endTurn,
                    run: agent.run,
                  }
                }
              : undefined,
          hand,
          hold: root.hold,
          offload: description === undefined ? undefined : { codec: load, description },
          async selectHand(signal, rootTurn) {
            // Restored siblings can request the same connection before the first catalog.
            const attached = declared === undefined ? await root.catalog(signal) : undefined
            if (signal.aborted || session.status === 'closed') return undefined
            if (rootTurn) root.select()
            if (declared === undefined) return attached
            return { cells: false, name: id ?? 'hand', tools: 0, workspace: declared }
          },
          run: root.run,
        },
      }
    },
    handDescribed: description !== undefined,
    handId: id,
    id: id === undefined ? 'hand' : `hand:${id}`,
  })
}

/** Resolves once `signal` aborts. */
function aborted(signal: AbortSignal): Promise<undefined> {
  if (signal.aborted) return Promise.resolve(undefined)
  return new Promise((resolve) => {
    signal.addEventListener('abort', () => resolve(undefined), { once: true })
  })
}

/**
 * The headers of a WebSocket upgrade: the caller's, and the hand's token. A proxy that signs
 * callers in by `authorization` takes that header, so the token travels in its own.
 */
function upgradeHeaders(options: Extract<hand.Target, { url: string }>): Headers {
  const headers = new Headers(options.headers)
  for (const name of headers.keys())
    if (/^(connection|host|upgrade|x-zeptos-hand-token|sec-websocket-.*)$/.test(name))
      throw new TypeError(`A hand sets the header \`${name}\` itself.`)
  if (headers.has('authorization')) headers.set('x-zeptos-hand-token', options.token)
  else headers.set('authorization', `Bearer ${options.token}`)
  return headers
}

/** The way to the hand of a session. */
function target(
  options: hand.Options,
  context: { agent: string | undefined; sessionId: string; upgrade: Headers | undefined },
): Hand.Target {
  const { agent, sessionId, upgrade } = context
  if ('command' in options) {
    if (options.scope !== 'isolate') return { command: options.command }
    // The shell sets the name that the command reads, as `attachFor` in `bindings/zig/sdk/session.zig` does.
    const name = 'ZEPTOS_AGENT_SESSION'
    const line = agent === undefined ? `unset ${name}` : `export ${name}=${agent}`
    return { command: `${line}\n${options.command}` }
  }
  if (!('connect' in options))
    return { caFile: options.caFile, headers: upgrade!, url: options.url }
  return { connect: ({ signal }) => options.connect({ sessionId: agent ?? sessionId, signal }) }
}

/** Types of {@link hand}. */
export declare namespace hand {
  /** What `connect` receives. */
  type ConnectOptions = {
    /**
     * The id of the session that needs the hand, or with `scope: 'isolate'`, of the agent that
     * does.
     */
    sessionId: string
    /** Aborts once the attachment ran out of time. */
    signal: AbortSignal
  }

  /** How to reach the hand. */
  type Target =
    | {
        /** Starts the hand under `sh -c` and speaks over its stdin and stdout. */
        command: string
      }
    | {
        /**
         * Returns a WebSocket to the hand. Runs again after the connection drops. The hand sends
         * its tools as soon as it is connected, and a message that arrived before this returns is
         * lost. So a WebSocket that waited reaches the hand only once the brain's first message
         * passes (`examples/hand-connect.ts`).
         */
        connect: (options: ConnectOptions) => WebSocket | Promise<WebSocket>
      }
    | {
        /**
         * A PEM file of the certificates `wss://` trusts in place of the system's.
         * @default the certificates Node trusts
         */
        caFile?: string | undefined
        /**
         * Sent with each WebSocket upgrade, such as the `authorization` a private address asks
         * for. With `authorization`, `token` travels in `x-zeptos-hand-token` instead.
         * @default no headers besides the token's
         */
        headers?: HeadersInit | undefined
        /** The token the hand expects, its bearer. */
        token: string
        /** The address of a hand that listens, `ws://HOST:PORT` or `wss://HOST`. */
        url: string
      }

  type Options = Target & {
    /**
     * Exact, case-sensitive workspace tool names. An empty list denies all workspace calls.
     * It covers no agent tool and no script, only the workspace calls that a script makes.
     * @default all workspace tools
     */
    allowedTools?: readonly string[] | undefined
    /**
     * Where Code Mode cells run. With `'brain'`, they run in this process and only their tool
     * calls go to the hand. With `'hand'`, each script also runs in the hand's sandbox, and none
     * falls back to this process: this process keeps the session's loop, journal, and snapshots,
     * so a script still thaws after this process restarts. A message or a cancel does not wait for
     * a script. A hand that restarts ends the scripts it ran, and one older than 0.6.6 fails each
     * script with a text that says so. A client's hands all name the same place, and `'hand'`
     * takes no `sandbox()` with `files` or an `image`.
     * @default 'brain'
     */
    cells?: 'brain' | 'hand' | undefined
    /**
     * With `id`, what the hand is good for, such as `16 cores and Docker, for full test runs`.
     * Sessions on another hand then offer the model `run_on_hand`, which runs a command here with
     * the files of the session's workspace and brings back what the command changed. Both
     * workspaces are clones of one git repository. `allowedTools`, if set, needs `sh.command`.
     * @default the model cannot run commands here from a session on another hand
     */
    description?: string | undefined
    /**
     * A selector for `session.create` and `session.send`. One hand of a client may have none if
     * each other one has a `description`. Every turn then runs on it, and the others only take
     * `run_on_hand` calls.
     */
    id?: string | undefined
    /**
     * With `workspace`, closes the connection or ends the command's process this many milliseconds
     * after a turn that used the hand.
     * @default the hand stays until the session closes
     */
    idleMs?: number | undefined
    /**
     * The compiled frame module, `zeptos/zeptos-hand.wasm`, which `zig build` writes.
     * @default the module shipped beside this package, read from disk
     */
    module?: WebAssembly.Module | undefined
    /**
     * The local directory whose facts the harness reports, besides the hand's workspace.
     * @default '.', and with `connect` a Linux host without facts
     */
    root?: string | undefined
    /**
     * Whether agents inherit the session's hand, or `'isolate'` gives each a hand of its own.
     * `'isolate'` needs `workspace`, and `command` or `connect`. `ZEPTOS_AGENT_SESSION` in the
     * environment of `command`, or `sessionId` in `connect`, names the agent's session, or for an
     * agent that another one started, the session of the agent below the root. The variable is
     * unset for the root. Every hand works in `workspace`, on a machine of its own or on one they
     * share. An agent's hand ends when its session closes.
     * @default 'inherit'
     */
    scope?: 'inherit' | 'isolate' | undefined
    /**
     * The directory the hand works in, as the hand reports it. With it the hand is reached with the
     * first tool call. A hand that reports another directory runs nothing.
     * @default the hand attaches before the model call and reports its directory
     */
    workspace?: string | undefined
  }
}
