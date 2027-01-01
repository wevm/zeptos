/**
 * Sessions: one agent conversation on one engine, and its log in the client's store. Every action
 * is a module function that takes the session first, and is also built into the session as a bound
 * member.
 *
 * The engine journals every session in the store's `journal/<id>`, one base64 row per record, and
 * {@link create} with the id of a session in the store resumes it: the
 * conversation comes back, and a request a crash cut off starts again, with a tool call it cut off
 * ending interrupted. The engine replays the journal to restore it.
 *
 * Successful queue commands wait for the journal. Cancelling a running request commits the stop
 * request before returning. Use {@link wait} for the outcome.
 *
 * With `maxDepth`, the host and model start agents through the same tree as `zeptos` (`src/tree/`,
 * through `zeptos-tree.wasm`). Each agent has its own engine and journal but shares the workspace
 * root. Model assignments report to the parent. The host can select recipients for each prompt.
 *
 * The tree logs each node's state in `tree/<id>`. {@link create} restores ids, results and usage
 * and checks each recipient's journal for prior delivery. Idle host children release their engines
 * at settle and resume from their journals on the next message.
 *
 * On a client with `remote`, a session is this device's view of one that several devices share
 * (`specs/009-follow`). It reads its copy of the log, keeps input until the log shows it, and
 * follows whichever process holds the lease, which may be a session of its own (`share`).
 *
 * {@link events} removes its listeners before the statement after a loop that breaks. Swift's
 * stream removes them one actor hop later, since its termination handler runs off the actor.
 * @module
 */
import type * as Channel from './Channel.js'
import * as Client from './Client.js'
import * as Errors from './Errors.js'
import * as Event from './Event.js'
import * as Cell from './internal/Cell.js'
import * as Emitter from './internal/Emitter.js'
import * as Environment from './internal/Environment.js'
import * as Files from './internal/Files.js'
import * as Follow from './internal/Follow.js'
import * as Pages from './internal/History.js'
import type * as Engine from './internal/Engine.js'
import * as Inbox from './internal/Inbox.js'
import * as Live from './internal/Live.js'
import * as Models from './internal/Models.js'
import * as Rows from './internal/Rows.js'
import * as AgentTree from './internal/Tree.js'
import * as Plugin from './Plugin.js'
import * as Provider from './Provider.js'
import * as Store from './Store.js'
import * as Transport from './Transport.js'
import type * as Tree from './Tree.js'

/** A session's lifecycle: open from {@link create} until {@link dispose}. */
export type Status = 'closed' | 'open'

/** The events a session emits. */
export type EventMap = {
  /**
   * Events an agent's engine published, in its own seq order, as it publishes them: what the
   * session's `events` are for the session, for agent `id`. With `maxDepth` only. A device that
   * shares the session opens `sessionId` to follow the agent.
   */
  child: { events: readonly Event.Event[]; id: number; sessionId: string }
  /** Whether the remote store answers, on a client with `remote`. */
  connection: 'offline' | 'online'
  /**
   * A listener of `event` threw, and the session delivered on to the next listener. With `event`
   * undefined, an operation of the session's host threw, and the session closed.
   */
  error: { error: unknown; event: string | undefined }
  /** Events the engine published, in seq order, as it publishes them. */
  events: readonly Event.Event[]
  /** The store committed this node's log through the named history cursor. */
  history: { id: number; sessionId: string; through: number }
  /**
   * Deltas delivered live with the `stream()` plugin, each with seq 0: `assistant.delta` and,
   * with `toolInput`, `tool.input.delta`. The log does not keep them.
   */
  live: readonly Extract<Event.Event, { type: 'assistant.delta' | 'tool.input.delta' }>[]
  /** The inputs that wait for the log changed, on a client with `remote`. */
  pending: readonly Pending[]
  /** A request finished, and the store holds all of its events. */
  request: Request
  /** The session's status changed. */
  status: Status
}

/**
 * A request's lifecycle status. The engine runs one request at a time, and the others wait as
 * `queued`, in the order they were sent.
 */
export type RequestStatus =
  | 'cancelled'
  | 'completed'
  | 'failed'
  /** Sent on this device, on a client with `remote`, and not yet in the session's log. */
  | 'pending'
  | 'queued'
  | 'running'

/** An input this device keeps until the session's log shows it, on a client with `remote`. */
export type Pending = {
  /** The app's data on it. */
  meta?: Readonly<Record<string, unknown>> | undefined
  /** The prompt's text. */
  prompt: string
  /** Its request id. */
  requestId: string
  /** Whether it steers the running request. */
  steer: boolean
}

/** A prompt sent to the session, and how it ended. */
export type Request = {
  /** The id the host sent the request with. */
  requestId: string
  /** The request's result, once it finished. */
  result: Result | undefined
  /** Where the request is in its lifecycle. */
  status: RequestStatus
}

/** How a request ended. */
export type Result =
  | {
      error?: undefined
      /**
       * What the request answered: the text of its last assistant message, and its structured
       * output when the session set `outputSchema` and the model gave one.
       */
      ok: { message: string; model: string; output?: unknown; usage: Event.Usage }
      status: 'completed'
    }
  | {
      /** Why the request failed, or `cancelled`. */
      error: string
      ok?: undefined
      status: 'cancelled' | 'failed'
      /** Whether the request was steered into the running request instead of running on its own. */
      steered?: true | undefined
    }

/** @internal The key of a session's private state. */
export const internal = Symbol('zeptos.session')

/** A session: its data, its emitter, its built-in actions, and its plugins' namespaces. */
export type Session<
  providers extends readonly Provider.Provider[] = readonly Provider.Provider[],
  plugins extends readonly Plugin.Plugin[] = readonly Plugin.Plugin[],
> = Base<providers, plugins> & Plugin.Namespaces<plugins>

/** The members every session has. */
type Base<
  providers extends readonly Provider.Provider[],
  plugins extends readonly Plugin.Plugin[],
> = Emitter.Emitter<EventMap> & {
  /** Cancels every queued and running request. Same as {@link cancel}. */
  cancel(): Promise<Request[]>
  /** The agents below the session. */
  readonly child: {
    /** Cancels one child request. Same as {@link cancelChild}. */
    cancel(options: cancelChild.Options): Promise<Request | undefined>
    /** Closes an agent and the agents below it. Same as {@link closeChild}. */
    close(options: closeChild.Options): void
    /** Creates an agent under a parent. Same as {@link createChild}. */
    create(options: createChild.Options): Promise<Tree.Node>
    /** Reads a child request. Same as {@link getChildRequest}. */
    get(options: getChildRequest.Options): Promise<Request | undefined>
    /** Reads committed child events. Same as {@link childHistory}. */
    history(options: childHistory.Options): Promise<History>
    /** Lists the agents below the session. Same as {@link children}. */
    list(options?: children.Options): readonly Tree.Node[]
    /** Keeps an agent across turns. Same as {@link retainChild}. */
    retain(options: retainChild.Options): Promise<void>
    /** Sends a prompt to one agent. Same as {@link sendChild}. */
    send(options: sendChild.Options): Promise<Request>
    /** Waits for a child request. Same as {@link waitChild}. */
    wait(options: waitChild.Options): Promise<Request>
  }
  /** Cancels the request `requestId`. Same as {@link cancel}. */
  cancel(options: cancel.Options): Promise<Request | undefined>
  /** The client that opened the session. */
  readonly client: Client.Client<providers, plugins>
  /** Compacts the conversation into a summary. Same as {@link compact}. */
  compact(): Promise<compact.ReturnType>
  /** Closes the engine. Same as {@link dispose}. */
  dispose(): Promise<void>
  /** Iterates a request's events, ending after its last. Same as {@link events}. */
  events(options: events.Options): AsyncGenerator<Event.Event, void, undefined>
  /** Reads a file that a prompt of a shared session named. Same as {@link file}. */
  file(options: file.Options): Promise<string | undefined>
  /** Reads a request. Same as {@link get}. */
  get(options: get.Options): Promise<Request | undefined>
  /** Reads committed root events. Same as {@link history}. */
  history(options?: history.Options): Promise<History>
  /** The session id, which also names its log in the store, `log/<id>`. */
  readonly id: string
  /** Moves a queued request in the queue. Same as {@link move}. */
  move(options: move.Options): Promise<move.ReturnType>
  /** The inputs that wait for the session's log. Same as {@link pending}. */
  pending(): readonly Pending[]
  /** Replaces a queued request's prompt. Same as {@link replace}. */
  replace(options: replace.Options): Promise<replace.ReturnType>
  /** Sends a request. Same as {@link send}. */
  send(options: send.Options<plugins>): Promise<Request>
  /** Changes settings for later requests. Same as {@link settings}. */
  settings(options: settings.Options): Promise<void>
  /** Resolves once no request or agent runs. Same as {@link settle}. */
  settle(): Promise<void>
  /** The session's lifecycle status. */
  readonly status: Status
  /** Steers a queued request into the running request. Same as {@link steer}. */
  steer(options: steer.Options): Promise<steer.ReturnType>
  /** The agent tree at this moment. Same as {@link tree}. */
  tree(): Tree.Tree
  /** Resolves with a request once it finishes. Same as {@link wait}. */
  wait(options: wait.Options): Promise<Request>
  /** Stops the session at a safe point and disposes it. Same as {@link yieldSession}. */
  yield(): Promise<void>
  /** @internal */
  readonly [internal]: Internal
}

type TreeRow = {
  /** Only a node on another provider than the root's has it, in place of `session`. */
  agent?: { harness: Provider.Harness; provider: string; session: string }
  create_id?: string
  hand?: string
  idle?: boolean
  model: string
  node: number
  parent: number
  reports?: readonly { targets: readonly number[] }[]
  revision?: number
  session?: string
  status: Tree.Status
  virgin?: boolean
  waited?: number
}

/** `requestId` as the engine names it, and `event` as the log's reader does. */
type Unended = { event: string; model: string; requestId: string }

type Admission = { completion: Tree.Completion; prompt: string; steer: boolean }

type ChildState = {
  admissions: Map<string, Admission & { refused?: string }>
  count: number
  /** The write of the last end, or of the last message that an end reports. */
  ending?: Promise<void>
  idle: boolean
  load?: () => Promise<void>
  messages: Map<string, string>
  partial: boolean
  requests: Map<string, Request>
  sessionId: string
  /** The run that the log starts and does not end, once restored. */
  unended?: Unended
  virgin: boolean
  waiters: Set<() => void>
  written: number
}

/** A session's private state. */
type Internal = {
  /**
   * The log is an agent's, whose prompts it names with a prefix. A device follows an agent with
   * `inbox: false`, and a lead may use the prefix in a name of its own.
   */
  agent: boolean
  /** Admissions and withdrawals serialize the check and append for each caller id. */
  admitting: Promise<void>
  children: Map<number, ChildState>
  /** A manual compaction runs, so a request sent now waits. */
  compacting: boolean
  /** Settles once {@link dispose} closed the session, which every later call returns. */
  disposing: Promise<void> | undefined
  emit: Emitter.create.ReturnType<EventMap>['emit']
  engine: Engine.Engine
  /** The device's side of a shared session, on a client with `remote`. It runs no engine. */
  follow: Shared | undefined
  hands: ReadonlyMap<string, Plugin.Workspace>
  /**
   * With `inbox`: the lease and the loop that serves the inbox, which `stop` ends. `release` frees
   * the lease once the journal drained.
   */
  inbox:
    | {
        /** The last message it claimed, by its row's position plus one, or 0. */
        claimed(): number
        /** Releases the lease between two rounds unless a message waits or a turn is open. */
        quit(): Promise<boolean>
        release(): Promise<void>
        stop(): Promise<void>
      }
    | undefined
  /** Every request id the session's log names, and those steered into a turn, with `inbox`. */
  known: { requests: Set<string>; steered: Set<string> } | undefined
  /** The provider and harness the session opened on. Unset while another process runs it. */
  lead: { harness: Provider.Harness; provider: string } | undefined
  /** The last assistant message of each request the log has not ended. */
  messages: Map<string, string>
  /** The model of the running request, or the last one to run, for the workspace and the tree. */
  model: string
  /** The model that ran each request the log had not ended at open. */
  models: Map<string, string>
  /**
   * Prepares provider `id` for an agent on `model`, and returns the harness it runs. Throws
   * {@link InvalidOptionError} when the agent cannot run there.
   */
  place: ((options: { id: string; model: string }) => Promise<Provider.Harness>) | undefined
  /** Looks up a request in the event log as it stood at open. */
  prior: Store.Recovery['request']
  /** Each request by id. A finished request changes here once the store holds its events. */
  requests: Map<string, Request>
  resourceId: string | undefined
  /** The request the engine runs, if any. */
  running: string | undefined
  /** Settles once every row the agent tree saved so far is in the store, or failed. */
  saving: Promise<void>
  /** The seq of each request's first event, where {@link events} starts reading the log. */
  starts: Map<string, number>
  status: Status
  /** Every durable write outside the inbox uses the root's lease. */
  store: Store.Store
  /**
   * With a lease, the last row of `model/<id>`, how many rows the scope holds, and the append of the
   * last switch.
   */
  switches: (Switch & { count: number; kept?: Promise<void> }) | undefined
  /** The list price of a model on the session's provider, or undefined when it is unknown. */
  priceOf: Provider.Provider['price']
  /** The agent tree, with `maxDepth` above 0. */
  tree: AgentTree.Host | undefined
  /** The timer of the `deadline` option, cleared by {@link dispose}. */
  timer: ReturnType<typeof setTimeout> | undefined
  /** Settles once {@link yieldSession} disposed the session. */
  yielding: Promise<void> | undefined
  /**
   * The context window a switch to a model names, or 0 when the provider does not know it. Unset
   * when the caller chose the window or the provider lists none.
   */
  windowOf: ((model: string) => number) | undefined
  /** Settles once every event published so far is in the store. */
  writing: Promise<void>
  /** The model calls whose message a shared session's log holds, for each open request. */
  written: Map<string, number> | undefined
}

/** A session on a client with `remote`: its copy of the log, and the brain when it runs here. */
type Shared = Omit<Follow.Follow, 'brain'> & {
  /** The brain's session, while it runs on this device. */
  brain(): Session | undefined
  /** The inputs that wait, by their id in the pending list. */
  waiting: Map<number, Pending>
}

/** @internal The names a plugin namespace cannot take. */
export const reserved = new Set<string>([
  ...Emitter.members,
  'cancel',
  'child',
  'client',
  'compact',
  'dispose',
  'events',
  'get',
  'history',
  'id',
  'move',
  'pending',
  'replace',
  'send',
  'settings',
  'settle',
  'status',
  'steer',
  'tree',
  'wait',
  'yield',
])

/**
 * Creates a session on `client`, on its own engine. Opening the same id again returns the open
 * session unless `resourceId` differs, in which case it throws `unsupported`. Each plugin's
 * `config` runs once, and each plugin's `actions` become its namespace on the session.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * const session = await Session.create(client, { model: 'claude-opus-5-5' })
 * const request = await session.send({ prompt: 'Fix the failing test' })
 * const finished = await session.wait(request)
 * ```
 */
export async function create<
  const providers extends readonly Provider.Provider[],
  const plugins extends readonly Plugin.Plugin[],
>(
  client: Client.Client<providers, plugins>,
  ...args: create.Arguments<NoInfer<providers>, NoInfer<plugins>>
): Promise<Session<providers, plugins>> {
  type Opened = Session<providers, plugins>
  const options: create.Options<providers, plugins> = args[0] ?? {}
  const id = options.id ?? crypto.randomUUID()
  const shared = client[Client.internal]
  function reuse(session: Opened) {
    if (session[internal].resourceId !== options.resourceId)
      throw new CommandError({ code: 'unsupported' })
    return session
  }

  const open = client.sessions.get(id)
  if (open) return reuse(open)
  if (shared.options.remote) {
    const session = await share(client as unknown as Client.Client, {
      ...(options as create.Options),
      id,
    })
    return session as unknown as Opened
  }

  const chosen =
    options.provider === undefined
      ? client.providers[0]
      : client.providers.find((entry) => entry.id === options.provider)
  if (!chosen)
    throw new InvalidOptionError(
      options.provider === undefined
        ? { option: 'providers', reason: 'needs at least one provider' }
        : { option: 'provider', reason: 'names no provider of the client' },
    )
  // A provider made by `Provider.define` picks by the model, so the session names one.
  const target = routeModel(chosen, { harness: options.harness, model: options.model })
  const provider = target ? { ...chosen, baseUrl: target.baseUrl } : chosen
  const chosenHarness = target?.harness ?? options.harness ?? chosen.harness

  // The engine compiles off the main thread while the store and the plugins load, and the session
  // awaits it once they are done. A failed compile rejects that await.
  const compiling = shared.module()
  compiling.catch(() => {})
  const leaseMs = options.leaseMs ?? Inbox.defaultLeaseMs
  // A store the host passed may be shared with other processes, so the session holds its lease.
  const leased = options.inbox ?? shared.options.store !== undefined
  if (leased && (!Number.isInteger(leaseMs) || leaseMs < 3))
    throw new InvalidOptionError({
      option: 'leaseMs',
      reason: 'needs to be a whole number of at least 3',
    })
  const model = options.model ?? 'claude-opus-5-5'
  // X1: the lease first, so only its holder resumes and appends to the journal.
  const owner = leased
    ? await Inbox.acquire({
        leaseMs,
        module: await shared.inboxModule(),
        sessionId: id,
        store: shared.store.session?.(id) ?? shared.store,
      })
    : undefined
  if (leased && !owner) throw new LeaseHeldError({ sessionId: id })
  const store = owner?.store ?? shared.store.session?.(id) ?? shared.store
  const opened = await (async () => {
    const { emit, emitter } = Emitter.create<EventMap>()
    if ((await store.read(`owner/${id}`, 0, 1)).length)
      throw new CommandError({ code: 'invalid-command' })
    // A session that exists in the store continues its log and its journal.
    const recovery = store.recovery?.(id)
    const [journal, switches] = await Promise.all([
      readAll(store, `journal/${id}`, recovery?.journalFrom),
      owner ? restoreModel(store, { id, over: model }) : undefined,
    ])
    const log = recovery?.request ? [] : await readAll(store, `log/${id}`)
    return { emit, emitter, journal, log, recovery, switches }
  })().catch(async (error: unknown) => {
    // A turn of an earlier process may be open, so a session that does not open releases nothing (B2).
    await owner?.release({ cut: true })
    throw error
  })
  const { emit, emitter, journal } = opened
  let journaled = (opened.recovery?.journalFrom ?? 0) + journal.length
  /** Set once the store refused a journal append, after which no event joins the log. */
  let journalRefused = false
  let written = opened.recovery?.logLength ?? opened.log.length
  let logFailed = false
  /** Log rows the engine published that no append took yet. */
  const unwritten: string[] = []
  /** Settles once the log holds the last message or end the engine published. */
  let ending: Promise<void> | undefined
  /** Requests the journal ended, whose end the log lost with the process. */
  const lost: string[] = []
  // An owner answers a message that names a request the journal holds with it (X6).
  const known = owner
    ? {
        requests: new Set<string>(),
        steered: new Set<string>(),
      }
    : undefined

  const state = {
    admitting: Promise.resolve(),
    children: new Map(),
    compacting: false,
    disposing: undefined,
    emit,
    inbox: undefined,
    known,
    lead: { harness: chosenHarness ?? 'claude', provider: chosen.id },
    messages: new Map(),
    model: opened.switches?.model ?? model,
    models: new Map(),
    place: undefined,
    priceOf: chosen.price,
    prior: written ? opened.recovery?.request : undefined,
    requests: new Map(),
    resourceId: options.resourceId,
    running: undefined,
    saving: Promise.resolve(),
    starts: new Map(),
    status: 'open',
    store,
    switches: opened.switches,
    timer: undefined,
    tree: undefined,
    writing: Promise.resolve(),
    yielding: undefined,
    windowOf:
      target && (options.compaction ?? shared.options.compaction)?.windowTokens === undefined
        ? (model) => routeModel(chosen, { harness: target.harness, model })?.contextWindow ?? 0
        : undefined,
  } as Omit<Internal, 'engine'> as Internal

  restoreResults(state, opened.log)

  const session = assemble(client as unknown as Client.Client, { emitter, id, state })
  // A resumed turn emits events before this function returns.
  shared.opening?.(session)

  const configured = await Plugin.configure(shared.plugins, { session }, shared.defaults).catch(
    async (error: unknown) => {
      // The session never opens, so no later dispose releases its lease.
      emit('status', 'closed')
      await owner?.release({ cut: true })
      throw error
    },
  )
  // Each turn runs on the session's own hand when it has one. The others take commands only.
  state.hands = configured.workspace ? new Map() : configured.hands
  // Each child can outlive the root turn that spawned it. Never share a mutable selection.
  function route(sessionId: string, child?: AgentTree.Child) {
    const own = child && configured.workspace?.forAgent?.(child.agent)
    const target = {
      /** Ends the hand that only this agent uses. */
      close: own?.close,
      /** Lets the hand that only this agent uses rest. */
      endTurn: own?.endTurn,
      hand: undefined as string | undefined,
      harness: child?.profile.harness ?? chosenHarness,
      /** The child's model. The root's can change between requests. */
      model: child?.model,
      /** The session's journal held records when it opened. */
      resumed: false,
      sessionId,
      workspace: own
        ? { ...configured.workspace!, cells: own.cells, run: own.run }
        : configured.workspace,
      async selectHand(selector: string, signal: AbortSignal) {
        target.workspace = undefined
        const workspace = state.hands.get(selector)
        if (!workspace?.selectHand) return undefined
        const catalog = await workspace.selectHand(signal, sessionId === id).catch(() => undefined)
        if (!catalog || signal.aborted || state.status === 'closed') return undefined
        target.workspace = workspace
        target.hand = selector
        return {
          workdir: catalog.workspace ?? workspace.environment.workdir,
        }
      },
    }
    return target
  }
  const root = route(id)
  root.resumed = journal.length > 0
  for (const plugin of configured.plugins)
    if (plugin.actions) Object.assign(session, { [plugin.id]: plugin.actions({ session }) })
  const module = await compiling

  // Another create of the same id may have finished while this one awaited.
  const raced = client.sessions.get(id)
  if (raced) {
    emit('status', 'closed')
    await owner?.release()
    return reuse(raced)
  }

  // The MCP tools, whose results the engine frames from an envelope.
  const mcpTools = new Set(
    configured.definitions.filter((tool) => tool.server !== undefined).map((tool) => tool.name),
  )
  // The tools whose calls no deadline ends.
  const waits = new Set(
    configured.definitions.filter((tool) => tool.waits).map((tool) => tool.name),
  )
  const permit =
    shared.options.permit ?? (() => 'No permit handler is configured, so this call was denied.')
  /** `engine` with the listeners' events, which it learns now and whenever they change. */
  const listening = (engine: Engine.Engine, agentId?: number): Engine.Engine => {
    const unwatch = shared.hooks.watch({
      agent: agentId !== undefined,
      told: (hooks) => void engine.command({ type: 'hooks', hooks }),
    })
    return {
      ...engine,
      close() {
        unwatch()
        engine.close()
      },
    }
  }
  /** Reports what an operation of an engine's host threw, and closes the session. */
  const fail = (error: unknown) => {
    emit('error', { error, event: undefined })
    void dispose(session)
  }
  // The workspace's background work, bound to this session below.
  const { idle, notices, reap } = configured.workspace ?? {}

  /** Runs a `run_on_hand` call: each step is an `sh.command` on the turn's hand or the other. */
  async function offload(
    call: Engine.Call & { signal: AbortSignal },
    target: ReturnType<typeof route>,
  ): Promise<{ error: boolean; text: string }> {
    // A cell's call has one receipt key, which its steps must not share.
    const { operation_id: _, ...rest } = call
    const reach = async (hand: string) => {
      const workspace = configured.hands.get(hand)
      const catalog = await workspace?.selectHand?.(call.signal, false).catch(() => undefined)
      return catalog && (catalog.workspace ?? workspace?.environment.workdir)
    }
    const own = target.hand ?? ''
    let count = 0
    let release: (() => void) | undefined
    const ended = configured.offload!.codec.offload({
      here:
        (target.hand === undefined
          ? target.workspace?.environment.workdir
          : await reach(target.hand)) ?? '',
      input: call.raw,
      own,
      reach(hand) {
        release = configured.hands.get(hand)?.hold?.()
        return reach(hand)
      },
      async run(step) {
        const reply = await run(
          {
            ...rest,
            id: `${call.id}-${count++}`,
            name: 'sh.command',
            raw: step.input,
          },
          step.hand === own ? target : { ...target, workspace: configured.hands.get(step.hand) },
        )
        // No record holds a step's reply, so the hand need not keep it.
        reply.ack?.()
        return reply
      },
    })
    return ended.finally(() => release?.())
  }

  /** Returns whether work under `signal` may still start, inside the owner's lease and a deadline. */
  function dispatching(signal: AbortSignal): () => Promise<boolean> {
    const expires = performance.now() + deadlines.toolMs
    return async () => {
      if (state.status === 'closed' || signal.aborted) return false
      const renewal = owner?.hold()
      if (renewal) await renewal
      return session.status !== 'closed' && !signal.aborted && performance.now() < expires
    }
  }

  /** Runs one call of a plugin tool or the workspace for session `sessionId`. */
  async function run(
    call: Engine.Call & { signal: AbortSignal },
    target: ReturnType<typeof route>,
  ): Promise<{ ack?: () => void; error: boolean; text: string }> {
    const { sessionId, workspace } = target
    const plugin = configured.tools.get(call.name)
    const dispatch = dispatching(call.signal)
    if (call.name === configured.offload?.name) return offload(call, target)
    if (!plugin?.ops?.tool) {
      // The workspace answers every other name, with its own text for one it lacks.
      if (!workspace) return { error: true, text: `No tool named ${call.name} is available.` }
      if (!(await dispatch())) return { error: true, text: 'The tool call did not start.' }
      return workspace
        .run({
          // The workspace uses /code- to distinguish structured Bash from direct Bash.
          callId: call.operation_id ? `zeptos/code-${call.operation_id}` : call.id,
          cell: call.cell,
          dispatch,
          harness: (() => {
            // The gemini harness's one tool is the generic one's `exec_command`.
            const { harness } = target
            if (harness === 'gemini') return 'generic'
            if (harness === undefined || harness === 'plain') return 'claude'
            return harness
          })(),
          input: call.raw,
          model: target.model ?? state.model,
          name: call.name,
          resumed: target.resumed,
          sessionId,
          signal: call.signal,
          // A cell on a hand calls the plugin tools back through the brain, which runs them here.
          ...(call.cell && configured.tools.size > 0
            ? {
                tools: {
                  names: [...configured.tools.keys()],
                  run: (nested: { callId: string; input: string; name: string }) =>
                    run(
                      {
                        cell: false,
                        id: nested.callId,
                        input: JSON.parse(nested.input) as unknown,
                        name: nested.name,
                        raw: nested.input,
                        signal: call.signal,
                      },
                      target,
                    ),
                },
              }
            : {}),
        })
        .catch((error: unknown) => ({
          error: true,
          text: error instanceof Error ? error.message : String(error),
        }))
    }

    try {
      if (!(await dispatch())) return { error: true, text: 'The tool call did not start.' }
      const start = performance.now()
      const value = await plugin.ops.tool(
        { session },
        {
          callId: call.id,
          ...(owner && { fence: owner.fence }),
          input: call.input,
          name: call.name,
          ...(call.operation_id ? { operationId: call.operation_id } : {}),
          requestId: sessionId === id ? (state.running ?? '') : '',
          sessionId,
          signal: call.signal,
        },
      )
      const text = typeof value === 'string' ? value : (JSON.stringify(value) ?? '')
      if (!mcpTools.has(call.name)) return { error: false, text }
      // An MCP tool's result goes to the engine in an envelope with the call's wall time.
      const wallUs = Math.max(0, Math.trunc((performance.now() - start) * 1000))
      return { error: false, text: `{"result":${text},"wall_us":${wallUs}}` }
    } catch (error) {
      return { error: true, text: error instanceof Error ? error.message : String(error) }
    }
  }

  // The Messages deadlines: 10 minutes to the first byte, 5 minutes between bytes, and 30 minutes
  // for an attempt. A tool call has 15 minutes, past Bash's 10-minute timeout, and a permit 30.
  const deadlines = {
    attemptMs: shared.options.deadlines?.attemptMs ?? 1_800_000,
    firstByteMs: shared.options.deadlines?.firstByteMs ?? 600_000,
    permitMs: shared.options.deadlines?.permitMs ?? 1_800_000,
    stallMs: shared.options.deadlines?.stallMs ?? 300_000,
    toolMs: shared.options.deadlines?.toolMs ?? 900_000,
  }
  const limits = { modelCalls: shared.options.limits?.modelCalls ?? 500 }
  // A throttled answer to one session holds the provider's other sessions too.
  const limiterOf = (entry: Provider.Provider) =>
    entry.limiter ??
    shared.limiters.get(entry) ??
    shared.limiters.set(entry, Provider.limiter()).get(entry)!
  const limiter = limiterOf(chosen)
  const maxDepth = options.maxDepth ?? 0
  const maxDrives = options.maxDrives ?? 64
  const hand = configured.workspace?.hand
  const named = state.hands.size > 0
  // A hand with a `workspace` attaches with the first tool call, so it has no catalog yet.
  const hands = named || hand !== undefined || configured.workspace?.selectHand !== undefined
  const defaultHand =
    options.hand === undefined && state.hands.size === 1
      ? state.hands.keys().next().value
      : options.hand
  const environment =
    defaultHand === undefined
      ? configured.workspace?.environment
      : state.hands.get(defaultHand)?.environment
  // One place for every turn's cells, whichever hand it selects.
  const onHand =
    (defaultHand === undefined ? configured.workspace : state.hands.get(defaultHand))?.cells !==
    undefined
  const harness = chosenHarness ?? 'claude'
  // The effort a child inherits when the session sets none, as `childEffort` in `src/engine`.
  const childEffort =
    options.effort ?? (harness === 'claude' || harness === 'codex' ? 'medium' : '')
  // Code Mode is the default wherever it runs, as in `zeptos exec`: the claude and codex harnesses,
  // with the workspace that runs the cells' calls, or the default `codeMode()` of `zeptos`. Its
  // cells call the host's tools as nested tools. In an agent tree every agent runs it. A client's
  // `codeMode()` plugin asks for it, as `orchestration: 'code-mode'` does, and then a session
  // without a workspace runs it too, with the host's tools alone.
  const orchestration =
    options.orchestration ?? (configured.codeMode === 'requested' ? 'code-mode' : undefined)
  const codeFits =
    (harness === 'claude' || harness === 'codex') &&
    (environment !== undefined || configured.codeMode === 'default')
  const refused = (() => {
    if (named && defaultHand === undefined)
      return { option: 'hand', reason: 'must name a default for multiple hands' }
    if (defaultHand !== undefined && !state.hands.has(defaultHand))
      return { option: 'hand', reason: 'names no hand of the client' }
    if ([...state.hands.values()].some((other) => (other.cells !== undefined) !== onHand))
      return { option: 'hand', reason: 'needs the same `cells` on every hand of the client' }
    if (onHand && (configured.sandbox?.files || configured.sandbox?.image))
      return { option: 'sandbox', reason: "takes no `files` or `image` with `cells: 'hand'`" }
    if (named && options.deadline !== undefined)
      return { option: 'deadline', reason: 'cannot accompany named hands' }
    if (maxDepth > 0 && !environment)
      return { option: 'maxDepth', reason: 'needs the workspace plugin' }
    // As `setAgentLabels` of `src/engine` checks them.
    const labels = options.agentLabels ?? []
    if (
      labels.length > 16 ||
      new Set(labels).size < labels.length ||
      labels.some((label) => {
        const { length } = new TextEncoder().encode(label)
        // oxlint-disable-next-line no-control-regex
        return length === 0 || length > 64 || /[\u0000-\u001f\u007f]/.test(label)
      })
    )
      return {
        option: 'agentLabels',
        reason: 'takes at most 16 different labels, each of 1 to 64 bytes',
      }
    // The plain harness has no tools for a hand to run.
    if (hands && harness === 'plain')
      return { option: 'harness', reason: 'cannot be `plain` with the hand plugin' }
    // Code Mode runs on the codex and claude harnesses, as in `zeptos`.
    if (orchestration === 'code-mode' && harness !== 'codex' && harness !== 'claude')
      return { option: 'harness', reason: 'needs to be `codex` or `claude` with Code Mode' }
    if (!Number.isInteger(maxDrives) || maxDrives < 1)
      return { option: 'maxDrives', reason: 'needs to be a whole number of at least 1' }
    if (options.deadline !== undefined && maxDepth > 0)
      return { option: 'deadline', reason: 'needs no agent tree' }
    const seeded = Cell.refused(configured.sandbox?.files)
    if (seeded !== undefined)
      return { option: 'sandbox', reason: `needs each file at a path under /workspace: ${seeded}` }
    return undefined
  })()
  if (refused) {
    // The session never opens, so plugins release what they opened for it.
    emit('status', 'closed')
    await owner?.release({ cut: true })
    throw new InvalidOptionError(refused)
  }

  // The session's own sandbox runs the cells of its tree. A default session whose host cannot
  // load zembed runs direct calls, since nothing could run its cells.
  const cellLimits = {
    interruptChecks: configured.sandbox?.interruptChecks ?? 1_000_000,
    memoryBytes: configured.sandbox?.memoryBytes ?? 64 << 20,
  }
  const sandbox = await (async () => {
    if (orchestration === 'direct' || onHand) return undefined
    const limits = {
      ...cellLimits,
      files: configured.sandbox?.files,
      image: configured.sandbox?.image,
      module: configured.sandbox?.module,
    }
    if (orchestration === 'code-mode') return openSandbox(limits)
    if (!codeFits) return undefined
    return openSandbox(limits).catch((error: unknown) => {
      if (error instanceof InvalidOptionError) return undefined
      throw error
    })
  })()
  const codeMode = onHand
    ? orchestration === 'code-mode' || (orchestration !== 'direct' && codeFits)
    : sandbox !== undefined
  // Each engine of the tree opens its own cells, on the session's sandbox or its hand's.
  const openCells = (target: ReturnType<typeof route>): Cell.Cells | undefined => {
    if (sandbox) return Cell.sandbox(sandbox)
    if (!codeMode) return undefined
    const { sessionId } = target
    return Cell.remote({
      drop: (op) => target.workspace?.cells?.drop(sessionId, op),
      async step(step) {
        const failed = (error: string) => ({ report: JSON.stringify({ error }), status: 2 })
        const cells = target.workspace?.cells
        if (!cells) return failed('This session has no hand to run cells.')
        const dispatch = dispatching(step.signal)
        return cells
          .step({ ...step, dispatch, limits: cellLimits, sessionId })
          .catch((error: unknown) => failed(error instanceof Error ? error.message : String(error)))
      },
    })
  }

  const compaction = options.compaction ?? shared.options.compaction
  // A hand's files may be on another machine, where the workspace plugin does not read.
  const rulesOf = async (harness: Provider.Harness) =>
    harness === 'plain' || defaultHand !== undefined
      ? undefined
      : // The gemini harness's texts are zeptos's own too, so it reads the generic one's files.
        configured.workspace?.rules?.(harness === 'gemini' ? 'generic' : harness)
  const rules = await rulesOf(harness).catch(async (error: unknown) => {
    // The session never opens, so no later dispose releases its lease.
    emit('status', 'closed')
    await owner?.release({ cut: true })
    throw error
  })
  /** The harness that runs an agent on `model` of a provider other than the session's. */
  const agentHarness = (chosen: Provider.Provider, model: string): Provider.Harness => {
    const own =
      routeModel(chosen, { harness: undefined, model })?.harness ?? chosen.harness ?? 'claude'
    if (hands && own === 'plain')
      throw new InvalidOptionError({
        option: 'provider',
        reason: 'cannot run the model on `plain` with the hand plugin',
      })
    // A Claude subscription expects Claude Code's prompt.
    if (chosen.plan && own === 'claude' && options.system)
      throw new InvalidOptionError({
        option: 'provider',
        reason: 'takes no `system` on a Claude subscription',
      })
    return own
  }
  const runsAgent = (chosen: Provider.Provider, model: string): boolean => {
    try {
      agentHarness(chosen, model)
      return true
    } catch {
      return false
    }
  }
  /** The models that `chosen` lists and agents can run, on `fixed` when it is given. */
  const agentModels = (chosen: Provider.Provider, fixed?: Provider.Harness) =>
    (chosen.models?.() ?? []).filter((model) => {
      if (!fixed) return runsAgent(chosen, model)
      // Without a route the provider serves every model on the session's harness.
      if (!chosen.route) return true
      const natural = chosen.route({ harness: undefined, model })?.harness
      return natural !== undefined && Models.protocols[natural] === Models.protocols[fixed]
    })
  /**
   * The providers that agents on `own`, which runs `on`, may start agents on, `own` first.
   * Undefined without another one, so a session on one provider sends what it always did.
   */
  const agentProviders = (own: Provider.Provider, on: Provider.Harness) => {
    if (maxDepth === 0) return undefined
    const others = client.providers.flatMap((entry) => {
      if (entry.id === own.id) return []
      // The session's provider keeps its harness for every agent that comes back to it.
      const fixed = entry.id === provider.id ? harness : undefined
      const models = agentModels(entry, fixed)
      // A provider that lists no models is there when its default harness runs agents.
      const unlisted = !entry.models?.().length && runsAgent(entry, '')
      return fixed || models.length > 0 || unlisted ? [{ id: entry.id, models }] : []
    })
    if (others.length === 0) return undefined
    return [{ id: own.id, models: agentModels(own, on) }, ...others]
  }
  // What every node of the session's tree shares, its session id and journal flag aside.
  const opening = {
    type: 'settings' as const,
    harness: chosenHarness,
    model: options.model,
    // Decides whose reasoning a request may hold. Every server of `openaiCompatible` has one id.
    provider: `${provider.id} ${provider.baseUrl}`,
    ...(provider.plan ? { plan: true } : {}),
    system: options.system,
    max_tokens: options.maxTokens,
    effort: options.effort,
    permission_mode: shared.options.permissionMode,
    // R3: the retry jitter's seed, from entropy unless the client fixes it.
    retry_seed: shared.options.retrySeed ?? crypto.getRandomValues(new Uint32Array(1))[0],
    parallel_tools: shared.options.parallelTools,
    eager_calls: shared.options.eagerCalls,
    date: new Date().toISOString().slice(0, 10),
    // The time zone the codex, gemini, generic, and grok harnesses tell the model, as the native
    // host reads it. Only they read it, and `Intl` costs 5 ms and 5 MB on its first use in Bun, so
    // the claude and plain harnesses skip it.
    ...(readsTimezone(harness) ? { timezone: Environment.timezone() } : {}),
    context_window_tokens: compaction?.windowTokens,
    ...(maxDepth > 0 ? { max_depth: maxDepth } : {}),
    ...(options.relativeAddressing ? { relative_addressing: true } : {}),
    ...(options.agentLabels?.length ? { agent_labels: options.agentLabels } : {}),
    agent_providers: agentProviders(provider, harness),
    resource_id: options.resourceId,
    ...(codeMode ? { orchestration: 'code-mode' } : {}),
    ...(configured.stream
      ? { live_deltas: true, tool_input_deltas: configured.stream.toolInput ?? false }
      : {}),
    ...((options.nestedEvents ?? true) ? { nested_events: true } : {}),
    ...(configured.definitions.length > 0
      ? {
          tools: configured.definitions.map((tool) => ({
            name: tool.name,
            description: tool.description,
            input_schema: tool.inputSchema,
            effect: tool.effect ?? 'external',
            ...(tool.server === undefined ? {} : { server: tool.server }),
            ...(tool.waits ? { waits: true } : {}),
          })),
        }
      : {}),
    ...(configured.servers.length > 0
      ? {
          servers: configured.servers.map((server) => ({
            name: server.name,
            instructions: server.instructions ?? '',
          })),
        }
      : {}),
    ...(environment
      ? {
          arch: environment.arch,
          is_git: environment.isGit,
          os_version: environment.osVersion,
          platform: environment.platform,
          shell: environment.shell,
          workdir: environment.workdir,
          instructions: rules?.instructions || undefined,
          skills: rules?.skills || undefined,
        }
      : {
          // Nothing could run the harness's own tools without a workspace, so it offers none.
          harness_tools: false,
          // A model without a workspace learns the sandbox's tools from their declaration.
          ...(sandbox ? { sandbox_tools: await sandbox.declarations() } : {}),
        }),
    ...(hand
      ? {
          hand_name: hand.name,
          hand_tools: hand.tools,
          hand_workspace: hand.workspace,
        }
      : {}),
  }

  /** What agents on other providers than the session's take from them, by {@link placeKey}. */
  const profiles = new Map<string, (model: string) => AgentTree.Profile>()
  /** Adds the profiles of the agents on provider `id` and `harness`, once. */
  const addProfile = async (place: { harness: Provider.Harness; id: string }) => {
    const { harness, id } = place
    const key = placeKey({ harness, provider: id })
    if (profiles.has(key)) return
    // An agent restored on a provider the client no longer has ends its turn with that error, and
    // goes on once a client has the provider again.
    const chosen = client.providers.find((entry) => entry.id === id) ?? missingProvider(id)
    const rules = await rulesOf(harness)
    const cells = codeMode && (harness === 'claude' || harness === 'codex')
    const limiter = limiterOf(chosen)
    profiles.set(key, (model) => {
      // A `route` may serve each model at a URL of its own.
      const baseUrl = chosen.route?.({ harness, model })?.baseUrl ?? chosen.baseUrl
      return {
        effort: '',
        harness,
        limiter,
        priceOf: chosen.price,
        provider: { ...chosen, baseUrl },
        // The effort, the token limit, and the window that the caller chose are for the lead's
        // model.
        settings: JSON.stringify({
          ...opening,
          agent_providers: agentProviders(chosen, harness),
          context_window_tokens: undefined,
          effort: undefined,
          harness,
          instructions: rules?.instructions || undefined,
          max_tokens: undefined,
          model: undefined,
          orchestration: cells ? 'code-mode' : undefined,
          plan: chosen.plan ? true : undefined,
          provider: `${id} ${baseUrl}`,
          skills: rules?.skills || undefined,
          timezone: readsTimezone(harness) ? Environment.timezone() : undefined,
        }).slice(0, -1),
        windowOf: chosen.route
          ? (model) => chosen.route!({ harness, model })?.contextWindow ?? 0
          : undefined,
      }
    })
  }
  state.place = async (place) => {
    const { id, model } = place
    const chosen = client.providers.find((entry) => entry.id === id)
    if (!chosen)
      throw new InvalidOptionError({
        option: 'provider',
        reason: 'names no provider of the client',
      })
    const harness = agentHarness(chosen, model)
    await addProfile({ harness, id })
    return harness
  }
  /** Places the child of a `spawn_agent` call, as `placeChild` of `bindings/zig/sdk/session.zig` does. */
  const placeChild = (call: { own: string; raw: string }): Promise<string> | string => {
    const input = (() => {
      try {
        return (JSON.parse(call.raw) ?? {}) as { model?: unknown; provider?: unknown }
      } catch {
        return {}
      }
    })()
    const model = typeof input.model === 'string' ? input.model : undefined
    if (typeof input.provider !== 'string') {
      if (model === undefined) return ''
      const lists = (entry: Provider.Provider) => entry.models?.().includes(model) ?? false
      if (client.providers.some((entry) => entry.id === call.own && lists(entry))) return ''
      const other = client.providers.find(
        (entry) =>
          entry.id !== call.own &&
          lists(entry) &&
          (entry.id === provider.id || runsAgent(entry, model)),
      )
      return other ? JSON.stringify({ kind: 'elsewhere', provider: other.id }) : ''
    }
    const id = input.provider
    if (id === call.own) return ''
    const chosen = client.providers.find((entry) => entry.id === id)
    if (!chosen) return JSON.stringify({ kind: 'unknown' })
    if (model === undefined) return JSON.stringify({ kind: 'no_model' })
    if (id === provider.id) return JSON.stringify({ harness, kind: 'other', provider: '' })
    if (!runsAgent(chosen, model)) return JSON.stringify({ kind: 'unserved' })
    const own = agentHarness(chosen, model)
    const place = JSON.stringify({ harness: own, kind: 'other', provider: id })
    if (profiles.has(placeKey({ harness: own, provider: id }))) return place
    return addProfile({ harness: own, id }).then(() => place)
  }

  if (maxDepth > 0) {
    const trees = await shared.treeModule()
    const scope = `tree/${id}`
    const snapshot = await store.treeSnapshot?.(scope)
    const rows = snapshot?.rows ?? (await readAll(store, scope))
    const journals = new Map<number, readonly string[]>([[0, journal]])
    const seq = new Map<number, number>()
    const unended = new Map<number, Unended>()
    const latest = new Map<number, TreeRow>()
    const recipients = new Set<number>()
    for (const row of rows) {
      const entry = JSON.parse(row) as TreeRow
      const { hand, node } = entry
      if (node !== 0 && (hand === undefined ? named : !state.hands.has(hand))) {
        await owner?.release({ cut: true })
        emit('status', 'closed')
        throw new InvalidOptionError({ option: 'hand', reason: 'must match the saved agent tree' })
      }
      latest.set(node, entry)
    }
    // Recovery checks each outstanding completion against its recipients' journals.
    for (const { parent, reports, revision = 0, status, waited = 0 } of latest.values()) {
      if (status !== 'closed' && status !== 'closing' && revision > waited) recipients.add(parent)
      for (const report of reports ?? [])
        for (const target of report.targets) recipients.add(target)
    }
    // A receipt can predate the checkpoint and fall outside its request window. Only the tree
    // needs those older records, and only when the root still owes an acknowledgement.
    if (recipients.has(0) && opened.recovery?.journalFrom)
      journals.set(0, await readAll(store, `journal/${id}`))
    for (const row of latest.values()) {
      const { agent, create_id, idle, node, virgin } = row
      if (node === 0) continue
      if (agent)
        await addProfile({ harness: agent.harness, id: agent.provider }).catch(
          async (error: unknown) => {
            await owner?.release({ cut: true })
            emit('status', 'closed')
            throw error
          },
        )
      const child = newChild(sessionOf(row))
      state.children.set(node, child)
      child.idle = !!create_id && idle === true
      child.virgin = virgin === true
      if (child.idle && !recipients.has(node)) {
        // An API read and a mail wake can reach the same child before either read returns.
        let loading: Promise<void> | undefined
        child.load = () =>
          (loading ??= restoreChild(child, { root: id, store }).then(
            (entries) => {
              journals.set(node, entries)
              delete child.load
            },
            (error: unknown) => {
              fail(error)
              throw new ClosedError()
            },
          ))
        continue
      }
      const entries = await restoreChild(child, { root: id, store }).catch(
        async (error: unknown) => {
          await owner?.release({ cut: true })
          emit('status', 'closed')
          throw error
        },
      )
      journals.set(node, entries)
      seq.set(node, child.written)
      // A drive may stand in line behind others, so the run is open until its engine reports.
      if (child.unended && !child.idle && latest.get(node)!.status !== 'closed') {
        const requestId = child.unended.event
        child.requests.set(requestId, { requestId, result: undefined, status: 'running' })
        unended.set(node, child.unended)
      }
    }
    let saved = snapshot?.count ?? rows.length
    const profile: AgentTree.Profile = {
      effort: childEffort,
      harness,
      limiter,
      priceOf: state.priceOf,
      provider,
      settings: JSON.stringify(opening).slice(0, -1),
      windowOf: state.windowOf,
    }
    state.tree = trees.open({
      async committed() {
        await state.saving
        active(session)
      },
      crashes: owner?.crashes ?? 0,
      defaultHand,
      idle: (node) => state.children.get(node)?.idle ?? false,
      async load(node) {
        const child = await childOf(session, node)
        const entries = journals.get(node) ?? (await readAll(store, `journal/${child.sessionId}`))
        if (!entries.length && !child.virgin) throw new CommandError({ code: 'corrupt' })
        journals.set(node, entries)
        return { entries, seq: child.written }
      },
      loadFailed(error) {
        if (state.status !== 'closed') fail(error)
      },
      lost(node) {
        const child = state.children.get(node)!
        loseRequest(child, child.unended!.event)
      },
      maxDepth,
      maxDrives,
      maxNodes: (options.maxAgents ?? 255) + 1,
      model,
      place: placeChild,
      open(child) {
        const childRoute = route(child.session, child)
        const record = state.children.get(child.id)!
        const pending: string[] = []
        const outcomes: Request[] = []
        // A restored child's journal goes on after the rows it resumes from.
        let childJournaled = journals.get(child.id)?.length ?? 0
        childRoute.resumed = childJournaled > 0
        journals.delete(child.id)
        // Each agent runs its own cells, with the root's limits. Code Mode runs on two harnesses,
        // and an agent on another one calls its tools directly.
        const cells =
          child.profile.harness === 'claude' || child.profile.harness === 'codex'
            ? openCells(childRoute)
            : undefined
        const unheard = module.open({
          call: (call) =>
            AgentTree.names.has(call.name)
              ? state.tree!.call({
                  effort: '',
                  model: '',
                  name: call.name,
                  node: child.id,
                  raw: call.raw,
                  signal: call.signal,
                })
              : run(call, childRoute),
          cells,
          deadlines,
          waits,
          limiter: child.profile.limiter,
          limits,
          emit(json) {
            const event = Pages.childEvent(json)
            // The first durable event also has seq zero. Only live deltas skip the log.
            const live =
              configured.stream &&
              (event.type === 'assistant.delta' || event.type === 'tool.input.delta')
            if (!live && !logFailed) {
              const outcome = trackChild(record, event)
              if (outcome) outcomes.push(outcome)
              pending.push(json)
              // The row that creates the child lands before its first event. A later tree row waits
              // for the log, so the log ends a turn before the tree does.
              const { saving } = state
              if (pending.length === 1)
                state.writing = state.writing.then(async () => {
                  const batch = pending.splice(0)
                  const finished = outcomes.splice(0)
                  await saving
                  if (logFailed) return
                  try {
                    await store.append(`log/${child.session}`, record.written, batch)
                    record.written += batch.length
                    for (const request of finished) record.requests.set(request.requestId, request)
                    if (finished.length) for (const wake of record.waiters) wake()
                    emit('history', {
                      id: child.id,
                      sessionId: child.session,
                      through: record.written,
                    })
                  } catch (error) {
                    logFailed = true
                    fail(error)
                  }
                })
              if (outcome || event.type === 'assistant.message') record.ending = state.writing
            }
            if (event.type === 'run.completed' || event.type === 'run.failed') {
              // A script that computes on the hand would hold up the next turn's.
              if (onHand) cells?.close()
              childRoute.endTurn?.()
            }
            state.tree?.emit(child.id, json)
            emit('child', { events: [event], id: child.id, sessionId: child.session })
          },
          fail,
          hook: (payload, signal) =>
            shared.hooks.run({ agentId: child.id, payload, sessionId: id, signal }),
          permit: async (call) =>
            permit({
              callId: call.id,
              input: call.input,
              name: call.name,
              requestId: '',
              sessionId: child.session,
              signal: call.signal,
            }),
          provider: child.profile.provider,
          selectHand: childRoute.selectHand,
          session: child.session,
          async store(records) {
            try {
              await state.saving
              // J15, as for the root.
              await record.ending
              if (logFailed) throw new ClosedError()
              await store.append(`journal/${child.session}`, childJournaled, records.map(toBase64))
            } catch (error) {
              if (error instanceof Inbox.LeaseLostError) {
                logFailed = true
                fail(error)
                throw error
              }
              // The child's engine stopped with its turn open, so the node fails, as the native
              // host fails it.
              state.tree?.fail(
                child.id,
                `the journal store failed: ` +
                  `${error instanceof Error ? error.message : String(error)}`,
              )
              throw error
            }
            childJournaled += records.length
          },
          ...(idle && notices && reap
            ? {
                idle: (signal: AbortSignal) => idle({ sessionId: child.session, signal }),
                notices: () => notices(child.session),
                reap: () => reap(child.session),
              }
            : {}),
        })
        const engine = listening(unheard, child.id)
        if (!childRoute.close) return engine
        return {
          ...engine,
          close() {
            engine.close()
            childRoute.close!()
          },
        }
      },
      policy: options.policy,
      profile,
      // `createChild` and the restore add each entry before its agent runs.
      profileOf: (node) => profiles.get(placeKey(node))!(node.model),
      rejected(input) {
        if (!input.request.startsWith(childPrefix)) return
        const child = state.children.get(input.node)!
        const requestId = input.request.slice(childPrefix.length)
        child.requests.set(requestId, {
          requestId,
          result: { error: input.status, status: 'failed' },
          status: 'failed',
        })
        for (const wake of child.waiters) wake()
      },
      relativeAddressing: options.relativeAddressing,
      labels: options.agentLabels,
      restore: rows.length > 0 ? { journals, rows, seq, unended } : undefined,
      root: () => state.engine,
      save(row) {
        const node = JSON.parse(row) as TreeRow
        const first = node.node !== 0 && !state.children.has(node.node)
        if (first) state.children.set(node.node, newChild(sessionOf(node)))
        if (node.node !== 0) {
          const child = state.children.get(node.node)!
          child.idle = !!node.create_id && node.idle === true
          child.virgin = node.virgin === true
        }
        const logged = node.node === 0 ? undefined : state.writing
        state.saving = state.saving.then(async () => {
          await logged
          if (logFailed) return
          try {
            if (first) await store.append(`owner/${sessionOf(node)}`, 0, [JSON.stringify(id)])
          } catch (error) {
            logFailed = true
            return fail(error)
          }
          // Model snapshots remain best effort. Losing a host key would allow a duplicate spawn.
          try {
            await store.append(scope, saved, [row])
            saved++
          } catch (error) {
            if (!node.create_id && !(error instanceof Inbox.LeaseLostError)) return
            logFailed = true
            fail(error)
          }
        })
      },
      stopped(node) {
        // A close drops unserved mail. Wait for the last cancellation result before waking waits.
        state.writing = state.writing.then(() => {
          const child = state.children.get(node)
          if (child && !logFailed) finishUnconfirmed(child)
        })
      },
    })
  }

  const cells = openCells(root)
  let restoring = true
  const engine = module.open({
    call(call) {
      if (state.tree && AgentTree.names.has(call.name))
        return state.tree.call({
          effort: childEffort,
          hand: root.hand,
          model: state.model,
          name: call.name,
          node: 0,
          raw: call.raw,
          signal: call.signal,
        })
      return run(call, root)
    },
    cells,
    deadlines,
    waits,
    limiter,
    limits,
    emit(json) {
      const event = Event.fromWire(JSON.parse(json) as Event.Wire)
      if (restoring && (event.type === 'queued' || event.type === 'running'))
        lookup(state, event.requestId)
      if (
        restoring &&
        (event.type === 'result' || event.type === 'run.completed' || event.type === 'run.failed')
      ) {
        // The journal can hold an end that its event outlived. Keep the end the log has.
        if (!lookup(state, event.requestId)?.result) {
          lost.push(event.requestId)
          state.requests.set(
            event.requestId,
            event.type === 'result'
              ? ended(event, undefined)
              : { requestId: event.requestId, result: undefined, status: 'running' },
          )
        }
        state.known?.requests.add(event.requestId)
        return
      }
      if (restoring && event.type === 'queued') {
        const requestId = event.requestId
        state.requests.set(requestId, { requestId, result: undefined, status: 'queued' })
        state.known?.requests.add(requestId)
        return
      }
      // Before the plugins hear it, whose `CancelTurn` would wait for a script that computes.
      if (onHand && (event.type === 'run.completed' || event.type === 'run.failed')) cells?.close()
      state.tree?.emit(0, json)
      // With `live_deltas`, the engine writes deltas with seq 0 and takes no seq for them.
      if (
        configured.stream &&
        (event.type === 'assistant.delta' || event.type === 'tool.input.delta')
      ) {
        emit('live', [event])
        return
      }
      if (state.known) {
        state.known.requests.add(event.requestId)
        if (
          event.type === 'input.accepted' &&
          event.payload.kind === 'steer' &&
          event.payload.requestId
        )
          state.known.steered.add(event.payload.requestId)
      }
      // Appends run in order, each against the length it expects, so a second writer is a conflict.
      // One append takes every row published before it runs: those of one poll, and those of
      // the polls while the append before it was in flight.
      // A log the store refuses closes the session as a refused journal record does, and later
      // events go unwritten, so a session created on the same store continues the log from there.
      // A concurrent operation can publish an event after the store refused a journal record,
      // and the log drops it. The Zig SDK closes the session at the refusal.
      if (!journalRefused) unwritten.push(json)
      if (unwritten.length === 1 && !journalRefused)
        state.writing = state.writing.then(async () => {
          const rows = unwritten.splice(0)
          if (logFailed) return
          try {
            await store.append(`log/${id}`, written, rows)
            written += rows.length
            emit('history', { id: 0, sessionId: id, through: written })
          } catch {
            logFailed = true
            void dispose(session)
          }
        })
      if (
        event.type === 'assistant.message' ||
        event.type === 'result' ||
        event.type === 'run.completed' ||
        event.type === 'run.failed'
      )
        ending = state.writing
      if (event.type === 'assistant.message')
        state.messages.set(event.requestId, event.payload.text)
      if (!state.starts.has(event.requestId)) state.starts.set(event.requestId, event.seq)

      emit('events', [event])
      // A request starts on the model a `settings` call named before it began.
      if (event.type === 'run.started') state.model = event.payload.model
      if (event.type === 'running') {
        // A queued request starts once the one before it ended.
        state.running = event.requestId
        state.requests.set(event.requestId, {
          requestId: event.requestId,
          result: undefined,
          status: 'running',
        })
        return
      }
      if (event.type !== 'run.completed' && event.type !== 'run.failed' && event.type !== 'result')
        return
      if (state.running === event.requestId) state.running = undefined
      const request = ended(event, state.messages.get(event.requestId))
      state.messages.delete(event.requestId)
      // A request ends once the store holds its events. A log the store refused never holds them,
      // and the session closes, so a wait rejects as in the Zig SDK.
      if (!journalRefused)
        void state.writing.then(() => {
          if (logFailed) return
          state.requests.set(request.requestId, request)
          emit('request', request)
        })
    },
    fail,
    hook: (payload, signal) => shared.hooks.run({ payload, sessionId: id, signal }),
    permit: async (call) =>
      permit({
        callId: call.id,
        input: call.input,
        name: call.name,
        requestId: state.running ?? '',
        sessionId: id,
        signal: call.signal,
      }),
    provider,
    selectHand: root.selectHand,
    session: id,
    async store(records) {
      // Appends run in order, each against the length it expects, as the event log's do. X1: the
      // records land only inside the lease's term, and the engine acts on them only when the term
      // still holds once they landed. Built-in stores also check ownership at commit.
      try {
        // J15: a checkpoint drops the records that a lost end is read back from, so the journal goes
        // on only once the log holds each end before it, and a finished turn's message.
        if (ending) await ending
        if (logFailed) throw new ClosedError()
        for (const record of records) owner?.storing(record)
        const before = owner?.hold()
        if (before) await before
        await store.append(`journal/${id}`, journaled, records.map(toBase64))
        journaled += records.length
        const after = owner?.hold()
        if (after) await after
      } catch (error) {
        journalRefused = true
        // The engine stopped with its request open, as after a crash, so the session closes. A
        // session created on the same store resumes the request. Waits reject with ClosedError.
        void dispose(session)
        throw error
      }
    },
    ...(idle && notices && reap
      ? {
          idle: (signal: AbortSignal) => idle({ sessionId: id, signal }),
          notices: () => notices(id),
          reap: () => reap(id),
        }
      : {}),
  })

  state.engine = listening(engine)

  // Only the root session answers with the structured output. An agent answers with
  // `submit_result`.
  const window = state.windowOf?.(state.model) ?? 0
  const status = state.engine.command({
    ...opening,
    ...(state.model === model ? {} : { model: state.model }),
    // Each agent takes the window and the price of its own model.
    ...(window > 0 ? { context_window_tokens: window } : {}),
    price: state.priceOf?.(state.model),
    default_hand: defaultHand,
    session_id: id,
    journal: true,
    ...(options.outputSchema ? { output_schema: options.outputSchema } : {}),
  })
  // The journal's rows are already base64, and the restored turn's events continue the log's seq.
  const resumed =
    status === 'ok' && journal.length > 0
      ? state.engine.command({
          type: 'resume',
          crashes: owner?.crashes ?? 0,
          entries: journal,
          restore_queue: true,
          seq: written,
        })
      : status
  restoring = false
  if (resumed === 'ok')
    for (const requestId of lost)
      state.engine.command({
        model: state.models.get(requestId),
        request_id: requestId,
        type: 'report',
      })
  if (resumed !== 'ok') {
    state.tree?.close()
    state.engine.close()
    emit('status', 'closed')
    await owner?.release({ cut: true })
    throw new CommandError({ code: resumed })
  }

  if (owner) state.inbox = serveInbox(session, { owner, serve: options.inbox === true })
  if (options.deadline !== undefined) arm(session, new Date(options.deadline).getTime())
  shared.emit(session)
  return session as unknown as Opened
}

/** Binds the module's actions to one session. */
function assemble(
  client: Client.Client,
  options: { emitter: Emitter.Emitter<EventMap>; id: string; state: Internal },
): Session {
  const { emitter, id, state } = options
  const session: Session = {
    ...emitter,
    cancel: ((cancelOptions?: cancel.Options) =>
      cancelOptions ? cancel(session, cancelOptions) : cancel(session)) as Session['cancel'],
    child: {
      cancel: (input) => cancelChild(session, input),
      close: (closeOptions) => closeChild(session, closeOptions),
      create: (input) => createChild(session, input),
      get: (input) => getChildRequest(session, input),
      history: (input) => childHistory(session, input),
      list: (listOptions) => children(session, listOptions),
      retain: (input) => retainChild(session, input),
      send: (sendOptions) => sendChild(session, sendOptions),
      wait: (input) => waitChild(session, input),
    },
    client,
    compact: () => compact(session),
    dispose: () => dispose(session),
    events: (eventsOptions) => events(session, eventsOptions),
    file: (fileOptions) => file(session, fileOptions),
    get: (getOptions) => get(session, getOptions),
    history: (input) => history(session, input),
    id,
    move: (moveOptions) => move(session, moveOptions),
    pending: () => pending(session),
    replace: (replaceOptions) => replace(session, replaceOptions),
    send: (sendOptions) => send(session, sendOptions),
    settings: (settingsOptions) => settings(session, settingsOptions),
    settle: () => settle(session),
    get status() {
      return state.status
    },
    steer: (steerOptions) => steer(session, steerOptions),
    tree: () => tree(session),
    wait: (waitOptions) => wait(session, waitOptions),
    yield: () => yieldSession(session),
    [internal]: state,
  }
  return session
}

/**
 * Opens a session on a client with `remote` (`internal/Follow.ts`). Its log is this device's copy,
 * and it runs no engine. While the device may run the session and no other process does, an
 * ordinary session on the remote store, the brain, runs beside it.
 */
async function share(
  client: Client.Client,
  options: create.Options & { id: string },
): Promise<Session> {
  const { id } = options
  const shared = client[Client.internal]
  const base = shared.options.remote!
  const remote = base.session?.(id) ?? base
  // Without the fence, a process that lost its lease could still write (`specs/009-follow` F7).
  for (const [option, store] of Object.entries({ remote, store: shared.store }))
    if (!store.appendFenced)
      throw new InvalidOptionError({ option, reason: 'needs `appendFenced` to share a session' })
  const { emit, emitter } = Emitter.create<EventMap>()
  const waiting = new Map<number, Pending>()
  const state = {
    agent: options.inbox === false,
    admitting: Promise.resolve(),
    children: new Map(),
    compacting: false,
    disposing: undefined,
    emit,
    follow: undefined,
    hands: new Map(),
    inbox: undefined,
    known: { requests: new Set(), steered: new Set() },
    lead: undefined,
    messages: new Map(),
    model: options.model ?? 'claude-opus-5-5',
    models: new Map(),
    place: undefined,
    priceOf: undefined,
    prior: undefined,
    requests: new Map(),
    resourceId: options.resourceId,
    running: undefined,
    saving: Promise.resolve(),
    starts: new Map(),
    status: 'open',
    store: shared.store,
    switches: undefined,
    timer: undefined,
    tree: undefined,
    writing: Promise.resolve(),
    written: undefined,
    yielding: undefined,
    windowOf: undefined,
  } as Omit<Internal, 'engine'> as Internal
  const session = assemble(client, { emitter, id, state })
  const given = new Set(shared.plugins.map((plugin) => plugin.id))
  for (const plugin of [
    ...shared.plugins,
    ...shared.defaults.filter((entry) => !given.has(entry.id)),
  ])
    if (plugin.actions) Object.assign(session, { [plugin.id]: plugin.actions({ session }) })

  const { channel } = shared.options
  const from = crypto.randomUUID()
  let brain: Session | undefined
  const follow = await Follow.create({
    host: {
      connection: (online) => emit('connection', online ? 'online' : 'offline'),
      fail: (error) => emit('error', { error, event: undefined }),
      lead:
        options.inbox === false || client.providers.length === 0
          ? undefined
          : async (store) => {
              const opened = await lead(client, { ...options, store })
              if (!opened) return undefined
              brain = opened.session
              pipe(opened.session, { channel, emit, from })
              void opened.closed.then(() => {
                if (brain === opened.session) brain = undefined
              })
              return opened
            },
    },
    id,
    inboxModule: await shared.inboxModule(),
    limit: 64,
    local: shared.store,
    module: await shared.remoteModule(),
    remote,
    view: view(session, waiting),
  })
  const raced = client.sessions.get(id)
  if (raced) {
    await follow.close()
    emit('status', 'closed')
    return raced
  }
  const stop = channel
    ? Live.subscribe({
        channel,
        from,
        heard: (events) => emit('live', events),
        over: (event) => {
          const request = state.requests.get(event.requestId)
          const { modelCallIndex } = event.payload
          return (
            (request?.result !== undefined && request.status !== 'pending') ||
            modelCallIndex < (state.written?.get(event.requestId) ?? 0)
          )
        },
        topic: Live.topicOf(id),
      })
    : () => {}
  state.follow = {
    ...follow,
    brain: () => brain,
    async close() {
      stop()
      await follow.close()
    },
    waiting,
  }
  if (options.deadline !== undefined) arm(session, new Date(options.deadline).getTime())
  shared.emit(session)
  return session
}

/** Opens the brain of a shared session, unless another process holds its lease. */
async function lead(
  client: Client.Client,
  options: create.Options & { store: Store.Store },
): Promise<(Follow.Brain & { session: Session }) | undefined> {
  const { store, ...rest } = options
  try {
    const session = await create(Client.fork(client, { store }), {
      ...rest,
      deadline: undefined,
      inbox: true,
    })
    const closed = new Promise<void>((resolve) => {
      if (session.status === 'closed') resolve()
      session.on('status', (status) => {
        if (status === 'closed') resolve()
      })
    })
    return {
      async admit(command, after) {
        const attachments = await filled(session, command)
        if (typeof attachments === 'string') throw new CommandError({ code: attachments })
        // Nothing runs between this check and the engine's command, so no claim comes between.
        if ((session[internal].inbox?.claimed() ?? 0) > after) return false
        const input = {
          attachments,
          hand: command.hand,
          meta: command.meta,
          prompt: command.text,
          requestId: command.request_id,
          steer: command.steer,
        }
        await send(session, input).catch((error: unknown) => {
          // The pending list reports a refusal by its code.
          if (error instanceof InvalidOptionError)
            throw new CommandError({ code: 'invalid-command' })
          throw error
        })
        return true
      },
      close: () => dispose(session),
      closed,
      session,
    }
  } catch (error) {
    if (error instanceof LeaseHeldError) return undefined
    throw error
  }
}

/** The files of a command with their data, as {@link send} takes them, or why they do not go on. */
async function filled(
  session: Session,
  command: { attachments?: readonly Files.Attachment[] | undefined },
) {
  const files = await Files.fill(await place(session), command)
  if (typeof files === 'string') return files
  if (!command.attachments) return undefined
  // The files go on as sent, and the engine refuses any that are not valid.
  return files.map((file) => ({
    data: file.data,
    mediaType: file.media_type as send.Attachment['mediaType'],
    name: file.name,
  }))
}

/** Where the files of the session's prompts sit in its own store. */
async function place(session: Session): Promise<Files.Place> {
  const client = session.client[Client.internal]
  return { id: session.id, module: await client.remoteModule(), store: client.store }
}

/** Reports what the brain on this device publishes besides its log, here and on the channel. */
function pipe(
  brain: Session,
  options: {
    channel: Channel.Channel | undefined
    emit: Internal['emit']
    from: string
  },
) {
  const { channel, emit, from } = options
  brain.on('live', (events) => emit('live', events))
  if (channel) Live.pipe(brain, { channel, from })
  brain.on('child', (events) => emit('child', events))
  brain.on('error', (error) => emit('error', error))
}

/** Reads the rows of a device's store into a shared session's requests. */
function view(session: Session, waiting: Map<number, Pending>): Follow.View {
  const state = session[internal]
  const messages = new Map<string, string>()
  const shows = (requestId: string) =>
    state.starts.has(requestId) || state.known!.steered.has(requestId)
  const changed = () => state.emit('pending', pendingOf(state, waiting))

  /** Follows one event, and returns the request it ends. */
  function track(event: Event.Event): Request | undefined {
    const { requestId, type } = event
    if (!state.starts.has(requestId)) state.starts.set(requestId, event.seq)
    if (type === 'input.accepted' && event.payload.kind === 'steer' && event.payload.requestId)
      state.known!.steered.add(event.payload.requestId)
    if (type === 'assistant.message') {
      messages.set(requestId, event.payload.text)
      state.written ??= new Map()
      state.written.set(requestId, event.payload.modelCallIndex + 1)
    }
    if (type === 'run.started') state.model = event.payload.model
    if (type === 'run.completed' || type === 'run.failed' || type === 'result') {
      const request = ended(event, messages.get(requestId))
      messages.delete(requestId)
      state.written?.delete(requestId)
      if (state.running === requestId) state.running = undefined
      state.requests.set(requestId, request)
      return request
    }
    if (state.requests.get(requestId)?.result) return undefined
    const status = type === 'queued' ? 'queued' : 'running'
    if (status === 'running') state.running = requestId
    state.requests.set(requestId, { requestId, result: undefined, status })
    return undefined
  }

  return {
    log(rows, at) {
      const events = rows.map((row) => eventOf(state, row))
      const before = pendingOf(state, waiting).length
      const finished = events.map(track).filter((request) => request !== undefined)
      state.emit('events', events)
      state.emit('history', { id: 0, sessionId: session.id, through: at + rows.length })
      if (pendingOf(state, waiting).length !== before) changed()
      for (const request of finished) state.emit('request', request)
    },
    pending(row, id) {
      if ('add' in row) {
        const { meta, request_id: requestId, steer, text: prompt } = row.add
        waiting.set(id, { ...(meta && { meta }), prompt, requestId, steer })
        if (!state.requests.has(requestId))
          state.requests.set(requestId, { requestId, result: undefined, status: 'pending' })
        return changed()
      }
      if ('try' in row) return
      const gone = 'drop' in row ? row.drop : row.refuse
      const input = waiting.get(gone)
      waiting.delete(gone)
      if (!input) return
      changed()
      if (!('refuse' in row)) return
      const { requestId } = input
      const withdrawn = row.code === 'withdrawn'
      const status = withdrawn ? 'cancelled' : 'failed'
      const error = withdrawn ? 'cancelled' : row.code
      const request: Request = { requestId, result: { error, status }, status }
      state.requests.set(requestId, request)
      state.emit('request', request)
    },
    shown: (requestIds) => requestIds.filter(shows),
  }
}

function pendingOf(state: Internal, waiting: Map<number, Pending>): readonly Pending[] {
  return [...waiting.values()].filter(
    ({ requestId }) => !state.starts.has(requestId) && !state.known!.steered.has(requestId),
  )
}

/**
 * The inputs this device keeps until the session's log shows them, oldest first. A page renders
 * them below the log. Empty on a client without `remote`.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * for (const input of Session.pending(session)) console.log(input.prompt)
 * ```
 */
export function pending(session: Session): readonly Pending[] {
  const state = session[internal]
  return state.follow ? pendingOf(state, state.follow.waiting) : []
}

/**
 * The session whose engine runs: a shared session's brain on this device, or `session` itself.
 * Throws {@link CommandError} with `unsupported` while another process runs the shared session.
 */
function leading(session: Session): Session {
  const { follow } = active(session)
  if (!follow) return session
  const brain = follow.brain()
  if (!brain) throw new CommandError({ code: 'unsupported' })
  return brain
}

/** Sends a command to the process that runs a shared session, and returns its answer. */
async function ask(session: Session, command: Follow.Named): Promise<string> {
  const answer = await active(session).follow!.command(command)
  if (answer === undefined) throw new Store.RemoteError({ code: 'unavailable' })
  if (answer === 'invalid-command') throw new CommandError({ code: 'invalid-command' })
  return answer
}

/** Keeps an input of a shared session on this device, which sends it on. */
async function keep(session: Session, options: send.Options): Promise<Request> {
  const state = active(session)
  const requestId = options.requestId ?? crypto.randomUUID()
  const sent = state.requests.get(requestId)
  if (sent) {
    if (options.steer && sent.status === 'queued') await steer(session, { requestId })
    return state.requests.get(requestId) ?? sent
  }
  // The prefix marks the prompts of agents, whose names a device reads without it.
  if (state.agent && requestId.startsWith(childPrefix))
    throw new CommandError({ code: 'invalid-command' })
  // The command names each file by its digest, and the bytes go up ahead of it.
  const attachments = options.attachments?.length
    ? await Files.keep(await place(session), options.attachments)
    : undefined
  if (typeof attachments === 'string') throw new CommandError({ code: attachments })
  const refused = await state.follow!.keep({
    type: 'send',
    request_id: requestId,
    text: options.prompt,
    steer: options.steer ?? false,
    hand: options.hand,
    meta: options.meta,
    attachments,
  })
  if (refused) throw new CommandError({ code: refused })
  return state.requests.get(requestId)!
}

/**
 * Yields the session once the clock reaches `at`, in ms since the epoch. A timer waits at most
 * 2^31 - 1 ms, so a later deadline waits in turns.
 */
function arm(session: Session, at: number): void {
  const state = session[internal]
  const left = at - Date.now()
  if (left <= 0) {
    void yieldSession(session).catch(() => {})
    return
  }
  state.timer = setTimeout(() => arm(session, at), Math.min(left, 0x7fffffff))
}

/**
 * Renews the lease and runs the messages the owner claims every 100 ms until `stop`, each
 * answered as `zeptos exec` answers it (`bindings/zig/host/inbox.zig`). A store failure leaves the messages
 * for the next round. Once another process holds the lease the session disposes, which stops its
 * calls before the engine acts again (X1). With `serve`, from an explicit `inbox`, the timer keeps
 * the process alive as a server's does. Otherwise it keeps nothing alive on its own. A page in a
 * hidden tab may run it about once a minute, so its lease ends, and the session then disposes.
 */
function serveInbox(
  session: Session,
  options: { owner: Inbox.Owner; serve: boolean },
): NonNullable<Internal['inbox']> {
  const owner = options.owner
  let cut = false
  let round = Promise.resolve()
  let stopped = false
  let landed = false
  const watching = new AbortController()
  const serve = () => {
    round = round
      .then(async () => {
        const fresh = landed
        landed = false
        for (
          let claim = stopped ? undefined : await owner.poll(fresh);
          claim;
          claim = await owner.poll(true)
        )
          await owner.answer(claim, await answerFor(session, { command: claim.command, owner }))
      })
      .catch((error: unknown) => {
        if (error instanceof Inbox.LeaseLostError) void dispose(session)
      })
  }
  const timer = setInterval(serve, Inbox.pollMs)
  if (!options.serve) (timer as { unref?: () => void }).unref?.()
  serve()
  owner.watch({
    landed() {
      landed = true
      serve()
    },
    signal: watching.signal,
  })
  const busy = () => {
    const { requests, tree } = session[internal]
    return [...requests.values()].some(open) || (tree !== undefined && !tree.quiet())
  }
  return {
    claimed: () => owner.claimed,
    quit() {
      const quit = round.then(async () => {
        if (stopped || busy() || !(await owner.quit())) return false
        stopped = true
        watching.abort()
        clearInterval(timer)
        return true
      })
      round = quit.then(
        () => {},
        () => {},
      )
      return quit
    },
    release: () => owner.release({ cut }),
    async stop() {
      // The tree closes before the release, so this reads it first.
      cut = busy()
      stopped = true
      watching.abort()
      clearInterval(timer)
      await round
    },
  }
}

/**
 * @internal Serves the session until nothing waits and no turn is open, then releases its lease
 * and disposes it (`specs/009-follow` F9). Returns early once the session closes on its own.
 */
export async function retire(session: Session, options: retire.Options = {}): Promise<void> {
  const { idleMs = 1000 } = options
  const state = session[internal]
  const closed = new AbortController()
  session.on('status', (status) => status === 'closed' && closed.abort())
  try {
    for (;;) {
      await settle(session)
      // A device often sends its next input once a turn ends.
      await Rows.pause(idleMs, closed.signal)
      if (state.status === 'closed') break
      if (await state.inbox?.quit()) break
    }
  } catch (error) {
    if (!(error instanceof ClosedError || error instanceof Inbox.LeaseLostError)) throw error
  } finally {
    await dispose(session)
  }
}

/** Types of {@link retire}. */
export declare namespace retire {
  /** Options of {@link retire}. */
  type Options = {
    /** How long the session waits for another input before it releases the lease. @default 1000 */
    idleMs?: number | undefined
  }
}

/** Runs one message's command on the session and returns its answer. */
async function answerFor(
  session: Session,
  options: { command: string; owner: Inbox.Owner },
): Promise<Inbox.Answer> {
  const { command, owner } = options
  const state = session[internal]
  const head = (() => {
    try {
      return JSON.parse(command) as {
        agent?: unknown
        attachments?: readonly Files.Attachment[]
        hand?: string
        meta?: Readonly<Record<string, unknown>>
        model?: unknown
        request_id?: unknown
        steer?: unknown
        text?: unknown
        type?: unknown
      }
    } catch {
      return undefined
    }
  })()
  const kind = head?.type
  if (
    !head ||
    (kind !== 'send' &&
      kind !== 'steer' &&
      kind !== 'cancel' &&
      kind !== 'replace' &&
      kind !== 'move' &&
      kind !== 'switch' &&
      kind !== 'agent')
  )
    return 'invalid-command'
  if (kind === 'agent') {
    owner.existing(false)
    if (typeof head.agent !== 'number' || typeof head.text !== 'string') return 'invalid-command'
    try {
      const input = { id: head.agent, prompt: head.text, steer: head.steer === true }
      if (head.request_id === undefined) deliverUntracked(session, input)
      else if (typeof head.request_id === 'string')
        await sendChild(session, { ...input, requestId: head.request_id })
      else return 'invalid-command'
      return 'sent'
    } catch (error) {
      if (error instanceof CommandError)
        return error.code === 'conflict' ? 'conflict' : 'invalid-command'
      if (error instanceof UnknownChildError) return 'unknown-agent'
      if (error instanceof ChildRefusedError)
        return error.reason === 'closing' || error.reason === 'unread-full'
          ? error.reason
          : 'refused'
      throw error
    }
  }
  if (kind === 'switch') {
    owner.existing(false)
    if (typeof head.model !== 'string' || head.model === '') return 'invalid-command'
    await settings(session, { model: head.model })
    return 'switched'
  }
  const requestId = typeof head.request_id === 'string' ? head.request_id : undefined
  // X6: a send that names a request the session holds is answered with it.
  if (kind === 'send' && requestId !== undefined) lookup(state, requestId)
  const known = kind === 'send' && requestId !== undefined && state.known!.requests.has(requestId)
  if (owner.existing(known)) {
    await commit(state)
    return 'existing'
  }
  // A send goes through `send`, so the session tracks the request as one it sent.
  const status = await (async () => {
    if (kind !== 'send' || requestId === undefined || typeof head.text !== 'string')
      return state.engine.command(head as Engine.Command)
    try {
      const attachments = await filled(session, head).catch((error: unknown) => {
        // The store does not answer. The next process that opens the session reads the claimed
        // message again.
        void dispose(session)
        throw error
      })
      if (typeof attachments === 'string') return attachments
      await send(session, {
        attachments,
        hand: head.hand,
        meta: head.meta,
        prompt: head.text,
        requestId,
        steer: head.steer === true,
      })
      return 'ok'
    } catch (error) {
      if (error instanceof CommandError) return error.code
      throw error
    }
  })()
  if (status === 'ok') {
    await commit(state)
    if (kind === 'send') return state.known!.steered.has(requestId ?? '') ? 'steered' : 'queued'
    return ({ cancel: 'cancelled', move: 'moved', replace: 'replaced', steer: 'steered' } as const)[
      kind
    ]
  }
  if (
    status === 'busy' ||
    status === 'conflict' ||
    status === 'not-queued' ||
    status === 'not-running' ||
    status === 'out-of-memory' ||
    status === 'queue-full' ||
    status === 'too-large'
  )
    return status
  return 'invalid-command'
}

/** Only the journal can revive a pending request. The log supplies earlier results. */
function restoreResults(state: Internal, rows: readonly string[]) {
  for (const row of rows) {
    const event = Event.fromWire(JSON.parse(row) as Event.Wire)
    if (!state.starts.has(event.requestId)) state.starts.set(event.requestId, event.seq)
    if (event.type === 'run.started') state.models.set(event.requestId, event.payload.model)
    if (event.type === 'assistant.message') state.messages.set(event.requestId, event.payload.text)
    if (event.type !== 'run.completed' && event.type !== 'run.failed' && event.type !== 'result')
      continue
    // The log names a request before the journal holds it, so only its end proves the record. The
    // engine names each open request it restores.
    state.known?.requests.add(event.requestId)
    state.requests.set(event.requestId, ended(event, state.messages.get(event.requestId)))
    state.messages.delete(event.requestId)
    state.models.delete(event.requestId)
  }
}

/** Wait for records the command issued, without waiting for a running turn to finish. */
async function commit(state: Internal) {
  if (!(await state.engine.committed())) throw new ClosedError()
}

function lookup(state: Internal, requestId: string) {
  if (state.prior && !state.requests.has(requestId) && !state.starts.has(requestId))
    restoreResults(state, state.prior(requestId))
  return state.requests.get(requestId)
}

/** Every row of `scope` from an absolute position, one page at a time. */
async function readAll(store: Store.Store, scope: string, from = 0): Promise<readonly string[]> {
  const rows: string[] = []
  while (true) {
    const next = await store.read(scope, from + rows.length, page)
    rows.push(...next)
    if (next.length < page) return rows
  }
}

/**
 * `bytes` in base64. A runtime with `Uint8Array.prototype.toBase64` encodes a 20 KB record in
 * 0.04 ms on Bun, where the spread below takes 2.9 ms, and others convert a chunk at a time so a
 * large record fits in one call.
 */
/**
 * Builds a session's sandbox. Zembed's refusal of the image or the limits is the host's to see.
 * A module without the shell and Python, or a failed load, refuses the `sandbox` option.
 */
async function openSandbox(limits: Cell.Limits): Promise<Cell.Sandbox> {
  return Cell.create(limits).catch((error: unknown) => {
    const code = (error as { code?: unknown }).code
    const refused = code === 'invalid-image' || code === 'limit'
    if (error instanceof Error && error.name === 'Runtime.HostError' && refused) throw error
    throw new InvalidOptionError({
      option: 'sandbox',
      reason:
        code === 'unsupported-language'
          ? "needs zembed's module with the shell and Python, `zembed/zembed-core-py.wasm`"
          : "needs zembed's cell module on a host that cannot load it",
    })
  })
}

/** Names a provider on a harness, as a node of the tree does. */
function placeKey(node: Pick<AgentTree.Node, 'harness' | 'provider'>): string {
  return `${node.harness} ${node.provider}`
}

/** Refuses every request of an agent whose provider the client no longer has. */
function missingProvider(id: string): Provider.Provider {
  const message = `The client has no provider named ${id}, which this agent runs on.`
  return {
    baseUrl: 'missing://provider',
    id,
    transport: Transport.from({
      request: async () =>
        Response.json(
          { error: { message, type: 'invalid_request_error' }, type: 'error' },
          { status: 400 },
        ),
      type: 'http',
    }),
  }
}

/** Whether the harness tells the model the time zone. */
function readsTimezone(harness: Provider.Harness): boolean {
  return harness !== 'claude' && harness !== 'plain'
}

/** The session id of the node that a tree row describes. */
function sessionOf(row: TreeRow): string {
  return (row.agent?.session ?? row.session)!
}

/**
 * Where `options.model` runs on `provider`, or undefined for a provider that leaves the harness to
 * the session. Throws {@link InvalidOptionError} for a missing model, and for a harness whose
 * protocol the provider does not serve.
 */
function routeModel(
  provider: Provider.Provider,
  options: { harness: Provider.Harness | undefined; model: string | undefined },
): Provider.Route | undefined {
  if (!provider.route) return undefined
  const { harness, model } = options
  if (model === undefined)
    throw new InvalidOptionError({
      option: 'model',
      reason: `needs to name a model of the \`${provider.id}\` provider`,
    })
  const target = provider.route({ harness, model })
  if (!target)
    throw new InvalidOptionError({
      option: 'harness',
      reason: `names a harness that the \`${provider.id}\` provider does not serve`,
    })
  return target
}

function toBase64(bytes: Uint8Array): string {
  const native = (bytes as Uint8Array & { toBase64?: () => string }).toBase64
  if (native) return native.call(bytes)
  let text = ''
  for (let i = 0; i < bytes.length; i += 0x8000)
    text += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  return btoa(text)
}

/** Types of {@link create}. */
export declare namespace create {
  /** Context compaction. */
  type Compaction = {
    /**
     * The context window, in tokens. The `claude` harness compacts once a request's estimate
     * reaches it less 33,000 tokens, the `codex` and `gemini` harnesses at 90% of it, and the
     * `generic` and `grok` harnesses at 80%.
     * @default the window the provider lists for the model, else the Claude model's
     */
    windowTokens?: number | undefined
  }

  /** A reasoning effort level. */
  type Effort = 'high' | 'low' | 'max' | 'medium' | 'minimal' | 'none' | 'xhigh'

  /** Require a default when the client exposes more than one literal hand id. */
  type Arguments<
    providers extends readonly Provider.Provider[],
    plugins extends readonly Plugin.Plugin[],
  > =
    true extends Multiple<Plugin.HandId<plugins>>
      ? [options: Options<providers, plugins> & { hand: Plugin.HandId<plugins> }]
      : [options?: Options<providers, plugins>]

  /** A union has at least one member that excludes the rest. */
  type Multiple<id, all = id> = id extends unknown ? ([all] extends [id] ? false : true) : never

  type Options<
    providers extends readonly Provider.Provider[] = readonly Provider.Provider[],
    plugins extends readonly Plugin.Plugin[] = readonly Plugin.Plugin[],
  > = {
    /** Context compaction. @default the client's */
    compaction?: Compaction | undefined
    /**
     * The reasoning effort the model spends, as Claude Code's `--effort` and Codex CLI's
     * `model_reasoning_effort` set it. The claude harness sends it as `output_config.effort`,
     * codex and grok as `reasoning.effort`, generic as `reasoning_effort`, and gemini as
     * `generation_config.thinking_level`, so the provider decides which levels a model takes.
     * Agents the model starts use it unless it names another.
     * @default each harness's default for the model, and on generic and gemini the provider's
     */
    effort?: Effort | undefined
    /**
     * The default hand id for this session. Required with multiple hands. Each child keeps the
     * spawning turn's hand. Named hands exclude `deadline`. @default the sole hand
     */
    hand?: Plugin.HandId<plugins> | undefined
    /**
     * `claude` sends Claude Code's prompt and tools, `plain` the prompt alone, `codex` Codex
     * CLI's prompt and tools as OpenAI Responses requests, for a provider such as `openai()` and
     * a model Codex CLI does not know, and `generic` Codex CLI's prompt and tools as Chat
     * Completions requests, for `openaiCompatible()` and any other model. `gemini` sends zeptos's
     * own prompt and shell tool as Interactions requests, for `google()`.
     * `grok` sends zeptos's own prompt and tools as xAI Responses requests, and is the default of
     * `xai()`. It calls its tools directly and offers no background task. Throws {@link InvalidOptionError} for a harness the provider does
     * not serve. @default the harness the provider names for the model, such as `generic` on
     * `groq()`, else 'claude'
     */
    harness?: 'claude' | 'codex' | 'gemini' | 'generic' | 'grok' | 'plain' | undefined
    /**
     * When the session yields as {@link yieldSession} does, as a `Date` or ms since the epoch: the
     * running request stops at its next safe point, and the session disposes. Set it before the
     * host's time limit, with room for the longest model call or tool call, so a serverless
     * function stops cleanly and the next one continues. Throws {@link InvalidOptionError} with
     * `maxDepth` or named hands. @default no deadline
     */
    deadline?: Date | number | undefined
    /**
     * The session id. A session with the id of one in the client's store resumes it. @default a
     * random UUID
     */
    id?: string | undefined
    /**
     * Hold the session's lease in the client's store, and run the messages that `Inbox.send`
     * queues from any process sharing the store, as `zeptos exec` serves `zeptos send`. The session
     * serves them every 100 ms and renews the lease until {@link dispose}, and disposes once
     * another process takes it, so two processes never run the session at once. Throws
     * {@link LeaseHeldError} while another process holds it. @default true when the client was
     * created with a `store`, false with the default store in memory
     */
    inbox?: boolean | undefined
    /** How long the lease lasts unless the session renews it, in ms. @default 30_000 */
    leaseMs?: number | undefined
    /** The most tokens one model response may hold. @default 32_768 */
    maxTokens?: number | undefined
    /**
     * A JSON Schema that each request's answer follows, as Claude Code's `--json-schema` and
     * Codex CLI's `--output-schema` ask for one. The claude harness offers it as the
     * `StructuredOutput` tool and checks each call, and the codex and grok harnesses send it
     * as the strict `text.format`. The answer arrives as `output` in each request's result. Throws
     * {@link CommandError} with code `invalid-command` for a schema the engine cannot apply or
     * another harness.
     */
    outputSchema?: Record<string, unknown> | undefined
    /**
     * The model the agent runs. A provider made by `Provider.define`, such as `groq()`, needs one
     * and lists those it knows. Throws {@link InvalidOptionError} without it.
     * @default 'claude-opus-5-5'
     */
    model?: Provider.ModelId<providers[number]> | undefined
    /**
     * Each call a Code Mode cell makes also sends `tool.call` and `tool.result`, with its `exec`
     * call's id as `parentCallId`, for the session and its agents. False reports a cell as one
     * `exec` call. @default true
     */
    nestedEvents?: boolean | undefined
    /**
     * How the model calls its tools, as `zeptos exec --orchestration`. `code-mode` offers `exec` and
     * `wait`, and the model calls each tool from a JavaScript cell as `tools.<name>(input)`,
     * the tools a plugin declares included. `direct` offers each tool itself. Code Mode needs
     * the claude or codex harness, and without a workspace its cells call only the host's tools.
     * In an agent tree every agent runs it and calls the agent tools from its cells. Throws
     * {@link InvalidOptionError} for `code-mode` on another harness. Without the option, a
     * session with no workspace, or whose host cannot read the cell module, runs direct calls.
     * @default 'code-mode' with a workspace on the claude and codex harnesses, else 'direct'
     */
    orchestration?: 'code-mode' | 'direct' | undefined
    /** The provider that serves the model. @default the client's first */
    provider?: providers[number]['id'] | undefined
    /**
     * The system prompt in place of the harness's: Claude Code's on `claude`, Codex CLI's base
     * prompt on `codex` and `generic`, and zeptos's own on `grok` and `gemini`. The harness keeps
     * its wire format, Code Mode texts, and summary prompt. Throws {@link CommandError} with code
     * `invalid-command` on `claude` with a Claude subscription, which expects Claude Code's
     * prompt. @default the harness's prompt
     */
    system?: string | undefined
    /**
     * How many levels deep the model may start agents with the agent tools. Each agent is an
     * engine of its own running the workspace's tools in the same root, on its parent's
     * harness and provider unless {@link createChild} names another provider. A plain agent gets
     * only the agent tools. Needs the workspace plugin.
     * @default 0, no agent tools
     */
    maxDepth?: number | undefined
    /** The agent limit excludes idle and closed host-created children. @default 255 */
    maxAgents?: number | undefined
    /**
     * The most agents whose turns run at once, not counting those blocked in `interrupt_agent`.
     * The rest wait their turn in arrival order. @default 64
     */
    maxDrives?: number | undefined
    /**
     * Who may interrupt, close, delegate to, or set the budget of whom, by kinship.
     * A rule never admits a node itself or one of its ancestors. @default strict ancestors only
     */
    policy?: Tree.Policy | undefined
    /**
     * The agent tools also address agents by kinship: `send_agent_message` takes `"parent"`, and
     * `list_agents` takes a `relation` of `up` and `down` steps, as {@link Tree.relation} counts
     * them. Off, they take neither. @default false
     */
    relativeAddressing?: boolean | undefined
    /**
     * Labels that the model may give an agent it starts, as `label` in `spawn_agent`. Say in
     * `system` what each one means. {@link Tree.Node} returns it as `label`. At most 16, each of 1
     * to 64 bytes. @default no labels
     */
    agentLabels?: readonly string[] | undefined
    /**
     * A stable resource and API version, such as `room/42/v1`. A different value blocks
     * recovery of an interrupted turn and isolates the cell's stored values. Never use a secret.
     */
    resourceId?: string | undefined
  }
}

/**
 * Moves a queued request right before another queued request, or to the back without `before`,
 * so it starts in that place. The same move again changes nothing, so retrying it is safe, and a
 * session restored from its store keeps the order. Throws {@link ClosedError} once the session is
 * disposed.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * await Session.move(session, { before: 't2', requestId: 't3' })
 * ```
 */
export async function move(session: Session, options: move.Options): Promise<move.ReturnType> {
  const state = active(session)
  if (state.follow && !state.follow.brain()) {
    const { before, requestId } = options
    const answer = await ask(session, {
      type: 'move',
      request_id: requestId,
      ...(before === undefined ? {} : { before }),
    })
    return answer === 'moved' ? answer : 'not-queued'
  }
  if (state.follow) return move(leading(session), options)
  const status = state.engine.command({
    type: 'move',
    request_id: options.requestId,
    ...(options.before === undefined ? {} : { before: options.before }),
  })
  if (status === 'ok') {
    await commit(state)
    return 'moved'
  }
  if (status === 'not-queued') return status
  throw new CommandError({ code: status })
}

/** Types of {@link move}. */
export declare namespace move {
  type Options = {
    /** The queued request it starts right before. Omit to put it at the back. */
    before?: string | undefined
    /** The queued request to move. */
    requestId: string
  }

  /** `moved`, or `not-queued` when the request or the one it goes before isn't queued. */
  type ReturnType = 'moved' | 'not-queued'
}

/**
 * Replaces the prompt of a queued request. Applying the same `editId` again is a no-op, and
 * applying it with another prompt is a conflict. Throws
 * {@link ClosedError} once the session is disposed.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * await Session.replace(session, {
 *   editId: 'e1',
 *   prompt: 'Fix both failing tests',
 *   requestId: 't1',
 * })
 * ```
 */
export async function replace(
  session: Session,
  options: replace.Options,
): Promise<replace.ReturnType> {
  const state = active(session)
  if (state.follow && !state.follow.brain()) {
    const answer = await ask(session, {
      type: 'replace',
      request_id: options.requestId,
      edit_id: options.editId,
      text: options.prompt,
    })
    return answer === 'replaced' || answer === 'conflict' ? answer : 'not-queued'
  }
  if (state.follow) return replace(leading(session), options)
  const status = state.engine.command({
    type: 'replace',
    request_id: options.requestId,
    edit_id: options.editId,
    text: options.prompt,
  })
  if (status === 'ok') {
    await commit(state)
    return 'replaced'
  }
  if (status === 'conflict' || status === 'not-queued') return status
  throw new CommandError({ code: status })
}

/** Types of {@link replace}. */
export declare namespace replace {
  type Options = {
    /** The host's id for the edit, which makes retrying it safe. */
    editId: string
    /** The new prompt. */
    prompt: string
    /** The queued request to edit. */
    requestId: string
  }

  /**
   * `replaced`, `not-queued` when the request isn't queued, or `conflict` when `editId` was already
   * applied with another prompt.
   */
  type ReturnType = 'conflict' | 'not-queued' | 'replaced'
}

/**
 * Sends a request. It starts at once when no request runs, and otherwise waits as `queued` until
 * the requests before it finish. With `steer`, it steers the request into the running request
 * instead, as {@link steer} does, and runs it on its own when none runs. Sending a `requestId` the
 * session already has returns that request, and with `steer` steers it. Returns the request as
 * sent, once its journal append commits. Throws {@link CommandError} with code `queue-full` once
 * 16 requests wait. Throws {@link ClosedError} if the store refuses the append or the session
 * closes.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * const request = await Session.send(session, { prompt: 'Fix the failing test' })
 * await Session.send(session, { prompt: 'Run the whole suite too', steer: true })
 * const finished = await Session.wait(session, request)
 * ```
 */
export async function send<const plugins extends readonly Plugin.Plugin[]>(
  session: Session<readonly Provider.Provider[], plugins>,
  options: send.Options<NoInfer<plugins>>,
): Promise<Request> {
  const state = active(session)
  if (state.follow) return keep(session as unknown as Session, options as send.Options)
  if (options.hand !== undefined && !state.hands.has(options.hand))
    throw new InvalidOptionError({ option: 'hand', reason: 'names no hand of the client' })
  const requestId = options.requestId ?? crypto.randomUUID()
  const sent = lookup(state, requestId)
  if (sent) {
    if (!sent.result) await commit(state)
    if (!options.steer || sent.status !== 'queued') return sent
    await steer(session, { requestId })
    return state.requests.get(requestId) ?? sent
  }

  // Registered first: the engine may finish the request before `command` returns. The engine
  // runs one request at a time, so this one waits behind any other.
  const starts = state.running === undefined && !queued(state) && !state.compacting
  const request: Request = { requestId, result: undefined, status: starts ? 'running' : 'queued' }
  const previous = state.running
  state.requests.set(requestId, request)
  if (starts) state.running = requestId

  // An immediate steer first appears on the running request. Its own result waits for the journal.
  let heard = false
  const hear = (batch: readonly Event.Event[]) => {
    heard ||= batch.some(
      (event) =>
        event.requestId === requestId ||
        (event.type === 'input.accepted' && event.payload.requestId === requestId),
    )
  }
  session.on('events', hear)
  const status = state.engine.command({
    type: 'send',
    request_id: requestId,
    text: options.prompt,
    steer: options.steer ?? false,
    hand: options.hand,
    meta: options.meta,
    attachments: options.attachments?.map((attachment) => ({
      media_type: attachment.mediaType,
      data: attachment.data,
      name: attachment.name ?? '',
    })),
  })
  session.off('events', hear)
  if (status !== 'ok') {
    state.requests.delete(requestId)
    state.running = previous
    throw new CommandError({ code: status })
  }
  if (heard) {
    await commit(state)
    return request
  }
  state.running = previous
  const lost: Request = {
    requestId,
    result: { error: lostError, status: 'failed' },
    status: 'failed',
  }
  state.requests.set(requestId, lost)
  return lost
}

/** The error of a request whose outcome the log lost, the text the Zig SDK reports. */
const lostError = 'the event log lost the outcome of this request'

/** The request `event` ends, with `message`, its last assistant message. */
function ended(
  event: Extract<Event.Event, { type: 'result' | 'run.completed' | 'run.failed' }>,
  message: string | undefined,
): Request {
  return {
    requestId: event.requestId,
    result: (() => {
      if (event.type === 'run.completed')
        return {
          ok: {
            message: message ?? '',
            model: event.payload.model,
            ...('output' in event.payload ? { output: event.payload.output } : {}),
            usage: event.payload.usage,
          },
          status: 'completed',
        }
      if (event.type === 'run.failed')
        return { error: event.payload.error.message, status: event.payload.status }
      // A queued request that ended without running, as the log records it.
      return {
        error: 'cancelled',
        status: 'cancelled',
        ...(event.payload.steered ? { steered: true } : {}),
      }
    })(),
    status: event.payload.status,
  }
}

/** Whether a request of the session waits in the queue. */
function queued(state: Internal): boolean {
  for (const request of state.requests.values()) if (request.status === 'queued') return true
  return false
}

/** Whether a request has not finished. */
function open(request: Request): boolean {
  return request.result === undefined
}

/** Types of {@link send}. */
export declare namespace send {
  type Options<plugins extends readonly Plugin.Plugin[] = readonly Plugin.Plugin[]> = {
    /**
     * Images and PDFs the model reads with the prompt, before its text. At most 20. The send
     * throws {@link CommandError} with `invalid-command` for another media type or data that is
     * not base64.
     */
    attachments?: readonly Attachment[] | undefined
    /**
     * The app's own data on the prompt, such as who sent it: a JSON object of at most 4 KiB. The
     * model never reads it, and the request's `input.accepted` event carries it.
     */
    meta?: Readonly<Record<string, unknown>> | undefined
    /** The hand for this turn. @default the session default, or the running hand for a steer */
    hand?: Plugin.HandId<plugins> | undefined
    /** The prompt's text. */
    prompt: string
    /**
     * The host's id for the request, unique within the session. Pass one so that sending again
     * returns the same request. @default a random UUID
     */
    requestId?: string | undefined
    /**
     * Steer the request into the running request, which reads it at its next model call, instead
     * of queueing it after the requests before it. A steered request ends `cancelled` with
     * `result.steered`, and runs on its own when no request runs. @default false
     */
    steer?: boolean | undefined
  }

  /** A file sent with a prompt. */
  type Attachment = {
    /** The file's bytes as standard base64 with padding. */
    data: string
    /** The file's type. */
    mediaType: 'image/png' | 'image/jpeg' | 'image/gif' | 'image/webp' | 'application/pdf'
    /** The file's name, which a PDF sends to the model. */
    name?: string | undefined
  }
}

/**
 * Steers a queued request into the running request, so the engine writes its prompt into the
 * next model call instead of running it after the running request ends. The steered request ends
 * `cancelled` with `result.steered`. Steering it again returns `steered`. Throws
 * {@link ClosedError} once the session is disposed.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * await Session.steer(session, { requestId: 't2' })
 * ```
 */
export async function steer(session: Session, options: steer.Options): Promise<steer.ReturnType> {
  const state = active(session)
  if (state.follow && !state.follow.brain()) {
    const answer = await ask(session, { type: 'steer', request_id: options.requestId })
    return answer === 'steered' || answer === 'not-running' || answer === 'queue-full'
      ? answer
      : 'not-queued'
  }
  if (state.follow) return steer(leading(session), options)
  const status = state.engine.command({ type: 'steer', request_id: options.requestId })
  if (status === 'ok') {
    await commit(state)
    return 'steered'
  }
  if (status === 'not-queued' || status === 'not-running' || status === 'queue-full') return status
  throw new CommandError({ code: status })
}

/** Types of {@link steer}. */
export declare namespace steer {
  type Options = {
    /** The queued request to steer. */
    requestId: string
  }

  /**
   * `steered`, `not-queued` when the request isn't queued, `not-running` when no request takes
   * steers, or `queue-full` when the running request holds 64 unread steers.
   */
  type ReturnType = 'not-queued' | 'not-running' | 'queue-full' | 'steered'
}

/**
 * Resolves with the request `requestId` once it finishes and the store holds its events. Takes the
 * request {@link send} returned as well as its id. Rejects with {@link ClosedError} if the session
 * closes first, and with {@link RequestNotFoundError} when the session has no such request.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * const finished = await Session.wait(session, { requestId: 't1' })
 * finished.result?.ok?.message
 * ```
 */
export async function wait(session: Session, options: wait.Options): Promise<Request> {
  const requestId = options.requestId

  return new Promise<Request>((resolve, reject) => {
    function done() {
      session.off('request', onRequest)
      session.off('status', onStatus)
    }
    function onRequest(request: Request) {
      if (request.requestId !== requestId) return
      done()
      resolve(request)
    }
    function onStatus(status: Status) {
      if (status !== 'closed') return
      done()
      reject(new ClosedError())
    }

    session.on('request', onRequest)
    session.on('status', onStatus)
    if (session.status === 'closed') return onStatus('closed')

    const request = lookup(session[internal], requestId)
    if (!request) {
      done()
      reject(new RequestNotFoundError({ requestId }))
    } else if (!open(request)) onRequest(request)
  })
}

/** Types of {@link wait}. */
export declare namespace wait {
  type Options = {
    /** The request to wait for. */
    requestId: string
  }
}

/**
 * Yields the events of the request `requestId`, one at a time in seq order: those in the store's
 * log, then each new one, ending after the request's `run.completed`, `run.failed`, or `result`. A
 * loop started late still yields the whole request. Breaking out of the loop stops it. Throws
 * {@link RequestNotFoundError} when the session has no such request, and {@link ClosedError} if the
 * session closes first.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * const request = await Session.send(session, { prompt: 'ping' })
 * for await (const event of Session.events(session, request))
 *   if (event.type === 'assistant.delta') process.stdout.write(event.payload.text)
 * ```
 */
export async function* events(
  session: Session,
  options: events.Options,
): AsyncGenerator<Event.Event, void, undefined> {
  const state = active(session)
  const requestId = options.requestId
  if (!lookup(state, requestId)) throw new RequestNotFoundError({ requestId })

  const queue: Event.Event[] = []
  // Live events wait here while the log is read, so none slips between the two.
  const buffered: Event.Event[] = []
  let buffering = true
  let closed = false
  let last = options.after ?? -1
  let wake: (() => void) | undefined

  function onEvents(batch: readonly Event.Event[]) {
    const mine = batch.filter((event) => event.requestId === requestId)
    if (buffering) buffered.push(...mine)
    else queue.push(...mine)
    wake?.()
  }
  function onRequest(request: Request) {
    if (request.requestId === requestId) wake?.()
  }
  function onStatus(status: Status) {
    if (status !== 'closed') return
    closed = true
    wake?.()
  }

  session.on('events', onEvents)
  // A request whose last event `after` skipped ends here, once the store holds its events.
  session.on('request', onRequest)
  session.on('status', onStatus)
  try {
    const start = state.starts.get(requestId)
    if (start !== undefined) {
      // Every event published before the listener is in the store once these appends settle.
      await state.writing
      const store = session.client.store
      for (let from = start; ; from += page) {
        const rows = await store.read(`log/${session.id}`, from, page)
        for (const row of rows) {
          const event = eventOf(state, row)
          if (event.requestId === requestId) queue.push(event)
        }
        if (rows.length < page) break
      }
    }
    queue.push(...buffered.splice(0))
    buffering = false

    while (true) {
      const event = queue.shift()
      if (event) {
        // The log and the live events overlap, and both run in seq order.
        if (event.seq <= last) continue
        last = event.seq
        yield event
        if (
          event.type === 'run.completed' ||
          event.type === 'run.failed' ||
          event.type === 'result'
        )
          return
      }
      // A request that finished at or before `after` has no event left to yield.
      else if (!open(state.requests.get(requestId)!)) return
      else if (closed) throw new ClosedError()
      else await new Promise<void>((resolve) => (wake = resolve))
    }
  } finally {
    session.off('events', onEvents)
    session.off('request', onRequest)
    session.off('status', onStatus)
  }
}

/** Types of {@link events}. */
export declare namespace events {
  type Options = {
    /** Yields only events with a greater seq. Defaults to every event of the request. */
    after?: number | undefined
    /** The request whose events to yield. */
    requestId: string
  }
}

/** The rows {@link events} reads from the store at a time. */
const page = 256

/**
 * Returns a file that a prompt of a shared session named, as base64, by the `sha256` of an
 * `input.accepted` event's attachment. The first call copies it from the client's `remote` to this
 * device, and a copy that was cut goes on where it stopped. Resolves `undefined` when neither store
 * holds the whole file, such as for a prompt that no shared session sent. Rejects with
 * `Store.RemoteError` when the file is not on this device and the server does not answer.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * for await (const event of Session.events(session, { requestId: 't1' })) {
 *   if (event.type !== 'input.accepted') continue
 *   for (const { mediaType, sha256 } of event.payload.attachments ?? []) {
 *     const data = await Session.file(session, { sha256 })
 *     if (data) show(`data:${mediaType};base64,${data}`)
 *   }
 * }
 * ```
 */
export async function file(session: Session, options: file.Options): Promise<string | undefined> {
  const { sha256 } = options
  const base = session.client[Client.internal].options.remote
  if (!base) return Files.load(await place(session), sha256)
  return Files.fetch(await place(session), { remote: base.session?.(session.id) ?? base, sha256 })
}

/** Types of {@link file}. */
export declare namespace file {
  type Options = {
    /** The SHA-256 of the file's bytes, in lowercase hex. */
    sha256: string
  }
}

/**
 * Returns the request `requestId`, or `undefined` when the session has none. The session holds
 * the requests its log ended in earlier processes too.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * const request = await Session.get(session, { requestId: 't1' })
 * request?.status // 'queued' | 'running' | 'completed' | 'failed' | 'cancelled'
 * ```
 */
export async function get(session: Session, options: get.Options): Promise<Request | undefined> {
  return lookup(session[internal], options.requestId)
}

/** Types of {@link get}. */
export declare namespace get {
  type Options = {
    /** The request to read. */
    requestId: string
  }
}

/**
 * Cancels the request `requestId` and returns it, or `undefined` when the session has none.
 * Without options, cancels every queued and running request and returns those it cancelled. A
 * queued request ends `cancelled` at once, and a running request stops at the engine's next step.
 * {@link wait} reports both. A `pending` request that this device never tried to send ends at once,
 * also without a network. Throws {@link CommandError} with `busy` while the hand of an
 * interrupted turn has yet to confirm the workspace.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * await Session.cancel(session, { requestId: 't1' })
 * await Session.cancel(session) // every request
 * ```
 */
export function cancel(session: Session): Promise<Request[]>
export function cancel(session: Session, options: cancel.Options): Promise<Request | undefined>
export async function cancel(
  session: Session,
  // No options cancels every open request.
  options: cancel.Options | undefined = undefined,
): Promise<Request | Request[] | undefined> {
  const state = active(session)
  if (options === undefined) {
    // The queued requests first, so none starts when the running one ends.
    const pending = [...state.requests.values()].filter(open)
    pending.sort((a, b) => Number(a.status === 'running') - Number(b.status === 'running'))
    const cancelled = await Promise.all(
      pending.map((request) => cancel(session, { requestId: request.requestId })),
    )
    return cancelled.filter((request) => request !== undefined)
  }

  const { note = true } = options
  const request = lookup(state, options.requestId)
  if (state.follow) {
    if (!request || !open(request)) return request
    if (request.status === 'pending') {
      if (await state.follow.withdraw(options.requestId)) return request
      // A cancel names a request the brain holds, so one that may be on its way gets there first.
      await reached(session, options.requestId)
    }
    if (!open(state.requests.get(options.requestId)!)) return request
    const brain = state.follow.brain()
    if (brain) await cancel(brain, options)
    else await ask(session, { type: 'cancel', request_id: options.requestId, note })
    return request
  }
  if (request && open(request)) {
    const status = state.engine.command({ type: 'cancel', request_id: options.requestId, note })
    // The engine may have ended it already, with the store write of its end still pending.
    if (status !== 'ok' && status !== 'not-queued') throw new CommandError({ code: status })
    await commit(state)
  }
  return request
}

/** Resolves once a shared session's request is no longer pending. */
function reached(session: Session, requestId: string): Promise<void> {
  const { requests } = session[internal]
  return new Promise((resolve, reject) => {
    function done() {
      session.off('events', check)
      session.off('request', check)
      session.off('status', check)
    }
    function check() {
      if (session.status !== 'closed' && requests.get(requestId)?.status === 'pending') return
      done()
      if (session.status === 'closed') reject(new ClosedError())
      else resolve()
    }
    session.on('events', check)
    session.on('request', check)
    session.on('status', check)
    check()
  })
}

/** Types of {@link cancel}. */
export declare namespace cancel {
  type Options = {
    /**
     * Whether the next prompt tells the model that the turn was interrupted. `false` suits a turn
     * that the host ends itself, such as one whose question the next prompt answers.
     *
     * @default true
     */
    note?: boolean | undefined
    /** The request to cancel. */
    requestId: string
  }
}

/**
 * Compacts the conversation into a summary the model continues from. Returns `'busy'`, without
 * compacting, while a request is queued or running. A request sent
 * meanwhile waits until it ends. Throws {@link CompactionError} when the summary call fails or the
 * session cancels it, and {@link ClosedError} once the session is disposed.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * await Session.compact(session)
 * ```
 */
export async function compact(session: Session): Promise<compact.ReturnType> {
  const state = active(session)
  if (state.follow) return compact(leading(session))
  const requestId = crypto.randomUUID()
  let settle: (error: string | undefined) => void = () => {}
  const settled = new Promise<string | undefined>((resolve) => (settle = resolve))
  function onEvents(events: readonly Event.Event[]) {
    for (const event of events) {
      if (event.requestId !== requestId) continue
      if (event.type === 'model.compaction.completed') settle(undefined)
      if (event.type === 'model.compaction.failed') settle(event.payload.error)
    }
  }
  function onStatus() {
    settle('closed')
  }

  session.on('events', onEvents)
  session.on('status', onStatus)
  try {
    const status = state.engine.command({ type: 'compact', request_id: requestId })
    // `no-run`: history holds nothing to summarize besides an earlier summary.
    if (status === 'busy') return 'busy'
    if (status === 'no-run') return 'compacted'
    if (status !== 'ok') throw new CommandError({ code: status })
    state.compacting = true
    const error = await settled
    if (error === 'closed') throw new ClosedError()
    if (error !== undefined) throw new CompactionError({ reason: error })
    // The summary event precedes the finished record that releases the queue.
    if (!(await state.engine.committed())) throw new ClosedError()
    await state.writing
    return 'compacted'
  } finally {
    state.compacting = false
    session.off('events', onEvents)
    session.off('status', onStatus)
  }
}

/** Types of {@link compact}. */
export declare namespace compact {
  /** `compacted`, or `busy` while a request is queued or running. */
  type ReturnType = 'busy' | 'compacted'
}

/**
 * Changes settings for the requests that start after this call. A running request keeps its model
 * to its end, and a queued one starts on the new model. The conversation, the journal, and the
 * queue stay. The harness and the provider stay too, so the model must be one they serve. On the
 * `claude` harness, the next prompt carries the environment message again, naming the new model.
 * Throws {@link CommandError} with `invalid-command` for an empty model.
 *
 * On a client with `remote`, any device may switch the model while it is online. A session that
 * holds a lease keeps the model in its store, and reopens on it while its `model` option stays the
 * same. Another `model` option starts over.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * await Session.settings(session, { model: 'claude-sonnet-5-5' })
 * ```
 */
export async function settings(session: Session, options: settings.Options): Promise<void> {
  if (options.model === undefined) return
  const { follow } = active(session)
  if (follow && !follow.brain()) {
    const answer = await ask(session, { model: options.model, type: 'switch' })
    if (answer !== 'switched') throw new Store.RemoteError({ code: 'unavailable' })
    return
  }
  const target = leading(session)
  const state = active(target)
  const status = state.engine.command({
    type: 'switch',
    context_window_tokens: state.windowOf?.(options.model),
    model: options.model,
    price: state.priceOf?.(options.model),
  })
  if (status !== 'ok') throw new CommandError({ code: status })
  await keepModel(target, options.model)
}

/** Keeps the model that a session with a lease switched to, for the process that opens it next. */
async function keepModel(session: Session, model: string) {
  const state = active(session)
  const { switches } = state
  if (!switches) return
  // A host may set its model again and again. A repeat waits for the row of the first call.
  if (switches.model !== model) {
    switches.model = model
    const row = JSON.stringify({ model, over: switches.over } satisfies Switch)
    switches.kept = state.saving
      .then(() => state.store.append(`model/${session.id}`, switches.count++, [row]))
      .catch((error: unknown) => {
        state.emit('error', { error, event: undefined })
        void dispose(session)
        throw new ClosedError()
      })
    state.saving = switches.kept.catch(() => {})
  }
  await switches.kept
}

/**
 * Reads the model that an earlier process switched to. A host that names another one since starts
 * over, which a row records, so the old switch stays gone when the host names its first model again.
 */
async function restoreModel(
  store: Store.Store,
  options: { id: string; over: string },
): Promise<Switch & { count: number }> {
  const { id, over } = options
  const rows = await readAll(store, `model/${id}`)
  const first = { count: rows.length, model: over, over }
  if (rows.length === 0) return first
  const last = JSON.parse(rows.at(-1)!) as Switch
  if (last.over === over) return { ...last, count: rows.length }
  await store.append(`model/${id}`, rows.length, [JSON.stringify({ model: over, over })])
  return { ...first, count: rows.length + 1 }
}

/** A row of `model/<id>`: the model that the session switched to, `over` the one it opened on. */
type Switch = { model: string; over: string }

/** Types of {@link settings}. */
export declare namespace settings {
  type Options = {
    /** The model later requests run. @default the current model */
    model?: string | undefined
  }
}

/**
 * Resolves once no request of the session runs or waits and, with `maxDepth`, no agent runs or
 * holds a completion for delivery. The Zig SDK's
 * `next` returns null at the same point.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * await session.send({ prompt: 'Split the work between two helpers' })
 * await Session.settle(session)
 * ```
 */
export async function settle(session: Session): Promise<void> {
  const state = active(session)
  for (;;) {
    await state.admitting
    active(session)
    const unfinished = [...state.requests.values()].filter(open)
    if (unfinished.length > 0)
      await Promise.all(unfinished.map((request) => wait(session, request)))
    else if (state.tree && !state.tree.quiet()) await state.tree.changed()
    else {
      const { admitting, saving, writing } = state
      await Promise.all([admitting, writing, saving])
      active(session)
      if (admitting !== state.admitting || writing !== state.writing || saving !== state.saving)
        continue
      if (state.tree && (!state.tree.quiet() || state.tree.evict())) continue
      if (![...state.requests.values()].some(open)) return
    }
  }
}

/**
 * The session's agent tree at this moment, the session itself as node 0. Holds only the root
 * without `maxDepth`.
 *
 * @example
 * ```ts
 * import { Session, Tree } from 'zeptos'
 *
 * const tree = Session.tree(session)
 * const below = Tree.relatives(tree, { down: 1, of: 0, up: 0 })
 * ```
 */
export function tree(session: Session): Tree.Tree {
  const state = leading(session)[internal]
  if (!state.tree)
    return {
      nodes: [
        {
          depth: 0,
          harness: state.lead!.harness,
          id: 0,
          mode: 'foreground',
          model: state.model,
          parentId: undefined,
          prompt: '',
          provider: state.lead!.provider,
          sessionId: session.id,
          status: 'running',
        },
      ],
    }
  return { nodes: state.tree.snapshot().map((node) => publicNode(node, session)) }
}

function publicNode(node: AgentTree.Node, session: Session): Tree.Node {
  const { lead, model } = leading(session)[internal]
  return {
    depth: node.depth,
    harness: node.harness,
    id: node.id,
    ...(node.label === undefined ? {} : { label: node.label }),
    mode: node.mode,
    model: node.id === 0 ? model : node.model,
    parentId: node.parent ?? undefined,
    prompt: node.prompt,
    provider: node.provider || lead!.provider,
    sessionId: node.id === 0 ? session.id : node.session,
    status: node.status,
  }
}

/**
 * The agents below the session in id order, so each comes after its parent.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * const direct = Session.children(session, { depth: 1 })
 * ```
 */
export function children(session: Session, options: children.Options = {}): readonly Tree.Node[] {
  const { after = 0, depth, limit } = options
  if (!Number.isSafeInteger(after) || after < 0)
    throw new InvalidOptionError({ option: 'after', reason: 'needs a nonnegative integer' })
  if (limit !== undefined && (!Number.isInteger(limit) || limit < 1 || limit > 500))
    throw new InvalidOptionError({ option: 'limit', reason: 'needs an integer from 1 to 500' })
  const host = leading(session)[internal].tree
  // A cursor past the last possible u32 id must not wrap back to the root at the wasm boundary.
  if (!host || after >= 0xffffffff || (depth !== undefined && depth < 1)) return []
  return host.page({ depth, limit, start: after + 1 }).map((node) => publicNode(node, session))
}

/** Types of {@link children}. */
export declare namespace children {
  type Options = {
    /** List agents with ids greater than this cursor. @default 0 */
    after?: number | undefined
    /** The deepest agents listed, counted from the session. @default every depth */
    depth?: number | undefined
    /** The maximum number of agents, from 1 to 500. @default all agents */
    limit?: number | undefined
  }
}

/** A page of one node's committed event log. */
export type History = {
  /** The events in log order, without live deltas. */
  events: readonly Event.Event[]
  /** Another event followed this page at the time of the read. */
  hasMore: boolean
  /** Pass this cursor as `after` to continue. An empty page keeps the same cursor. */
  next: number
  /** The child's journal predates its log, so earlier events may be absent. */
  partial: boolean
}

/**
 * Reads a page of the root's committed history. Cursors count rows, not zero-based event seqs.
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 * const page = await Session.history(session, { limit: 10 })
 * ```
 */
export async function history(session: Session, options: history.Options = {}): Promise<History> {
  active(session)
  return readHistory(session, options)
}

/** Types of {@link history}. */
export declare namespace history {
  type Options = {
    /** The exclusive cursor from the previous page. @default 0 */
    after?: number | undefined
    /** The maximum number of events, from 1 to 500. @default 100 */
    limit?: number | undefined
  }
}

/**
 * Reads one child's committed history from spawn, including closed children.
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 * const page = await Session.childHistory(session, { id: 1 })
 * ```
 */
export async function childHistory(
  session: Session,
  options: childHistory.Options,
): Promise<History> {
  if (session[internal].follow) return childHistory(leading(session), options)
  const child = active(session).children.get(options.id)
  if (!child) throw new UnknownChildError({ id: options.id })
  return readHistory(session, { ...options, child })
}

/** Types of {@link childHistory}. */
export declare namespace childHistory {
  type Options = history.Options & {
    /** The child node. */
    id: number
  }
}

function readHistory(
  session: Session,
  options: history.Options & { child?: ChildState },
): Promise<History> {
  const { after, child, limit } = options
  return Pages.page(session.client.store, {
    after,
    child: !!child || session[internal].agent,
    limit,
    partial: child?.load ? undefined : (child?.partial ?? false),
    sessionId: child?.sessionId ?? session.id,
  })
}

const childPrefix = Pages.childPrefix

/** The event of a row of the session's log, with the request named as its sender did. */
function eventOf(state: Internal, row: string): Event.Event {
  return state.agent ? Pages.childEvent(row) : Event.fromWire(JSON.parse(row) as Event.Wire)
}

function newChild(sessionId: string): ChildState {
  return {
    admissions: new Map(),
    count: 0,
    idle: false,
    messages: new Map(),
    partial: false,
    requests: new Map(),
    sessionId,
    virgin: false,
    waiters: new Set(),
    written: 0,
  }
}

async function childOf(session: Session, id: number): Promise<ChildState> {
  const child = active(session).children.get(id)
  if (!child) throw new UnknownChildError({ id })
  if (child.load) await child.load()
  active(session)
  return child
}

/** A terminal result becomes visible only after the batch that contains it commits. */
function trackChild(child: ChildState, event: Event.Event): Request | undefined {
  const { requestId, type } = event
  if (type === 'assistant.message') child.messages.set(requestId, event.payload.text)
  if (type === 'running' || type === 'run.started' || type === 'queued')
    child.requests.set(requestId, {
      requestId,
      result: undefined,
      status: type === 'queued' ? 'queued' : 'running',
    })
  if (type !== 'run.completed' && type !== 'run.failed' && type !== 'result') return
  const request = ended(event, child.messages.get(requestId))
  child.messages.delete(requestId)
  // The outcome counts once the log holds it. After a restart the request still reads as lost.
  child.requests.set(requestId, { requestId, result: undefined, status: 'running' })
  return request
}

type ChildRow = { request_id: string } & (
  | { completion?: Tree.Completion; prompt: string; steer: boolean }
  | { cancelled: true }
  | { refused: string }
)

/** Admissions never dispatch during restore. Only the engine can resume a journaled request. */
async function restoreChild(child: ChildState, options: { root: string; store: Store.Store }) {
  const { root, store } = options
  const { sessionId } = child
  const [owners, journal, log, rows, partial] = await Promise.all([
    store.read(`owner/${sessionId}`, 0, 2),
    readAll(store, `journal/${sessionId}`),
    readAll(store, `log/${sessionId}`),
    readAll(store, `child/${sessionId}`),
    store.read(`partial/${sessionId}`, 0, 1),
  ])
  if (owners.length === 0) await store.append(`owner/${sessionId}`, 0, [JSON.stringify(root)])
  else if (owners.length !== 1 || JSON.parse(owners[0]!) !== root)
    throw new CommandError({ code: 'invalid-command' })
  child.partial = partial.length > 0 || (journal.length > 0 && log.length === 0)
  if (child.partial && !partial.length) await store.append(`partial/${sessionId}`, 0, ['true'])
  child.written = log.length
  child.count = rows.length
  for (const row of rows) {
    const entry = JSON.parse(row) as ChildRow
    const requestId = entry.request_id
    const previous = child.admissions.get(requestId)
    if (!requestId || typeof requestId !== 'string') throw new CommandError({ code: 'corrupt' })
    if ('prompt' in entry) {
      if (previous || typeof entry.prompt !== 'string' || typeof entry.steer !== 'boolean')
        throw new CommandError({ code: 'corrupt' })
      const { completion = 'host', prompt, steer } = entry
      if (!validCompletion(completion, steer)) throw new CommandError({ code: 'corrupt' })
      child.admissions.set(requestId, { completion, prompt, steer })
      child.requests.set(requestId, { requestId, result: undefined, status: 'queued' })
    } else if (!previous || child.requests.get(requestId)?.status !== 'queued')
      throw new CommandError({ code: 'corrupt' })
    else if ('cancelled' in entry && entry.cancelled === true) withdrawn(child, requestId)
    else if ('refused' in entry && typeof entry.refused === 'string') {
      previous.refused = entry.refused
      child.requests.delete(requestId)
    } else throw new CommandError({ code: 'corrupt' })
  }
  let started: { event: string; row: string } | undefined
  for (const row of log) {
    const event = Pages.childEvent(row)
    const outcome = trackChild(child, event)
    if (outcome) child.requests.set(outcome.requestId, outcome)
    if (event.type === 'run.started') started = { event: event.requestId, row }
    if (event.type === 'run.completed' || event.type === 'run.failed') started = undefined
  }
  if (started) {
    const { payload, request_id } = JSON.parse(started.row) as {
      payload: { model: string }
      request_id: string
    }
    child.unended = { event: started.event, model: payload.model, requestId: request_id }
  }
  // A started event alone does not prove that a turn survived. Resume publishes `running`.
  finishUnconfirmed(child)
  return journal
}

function finishUnconfirmed(child: ChildState) {
  for (const [requestId, request] of child.requests)
    if (open(request)) loseRequest(child, requestId)
}

function loseRequest(child: ChildState, requestId: string) {
  child.requests.set(requestId, {
    requestId,
    result: { error: lostError, status: 'failed' },
    status: 'failed',
  })
  for (const wake of child.waiters) wake()
}

function withdrawn(child: ChildState, requestId: string): Request {
  const request: Request = {
    requestId,
    result: { error: 'cancelled', status: 'cancelled' },
    status: 'cancelled',
  }
  child.requests.set(requestId, request)
  for (const wake of child.waiters) wake()
  return request
}

async function appendChild(session: Session, options: { child: ChildState; row: ChildRow }) {
  const { child, row } = options
  try {
    await session[internal].store.append(`child/${child.sessionId}`, child.count, [
      JSON.stringify(row),
    ])
    child.count++
  } catch (error) {
    session[internal].emit('error', { error, event: undefined })
    void dispose(session)
    throw new ClosedError()
  }
}

function serializeChild<T>(session: Session, operation: () => Promise<T>): Promise<T> {
  const state = active(session)
  const result = state.admitting.then(operation)
  state.admitting = result.then(
    () => {},
    () => {},
  )
  return result
}

/**
 * Creates a child and commits its identity before the first turn. Retry the same parent and
 * request id with the same options to recover that node, including after a restart.
 * An initial prompt reports to the parent by default in either mode. A foreground child without
 * a prompt waits for its first message and accepts only host completion.
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 * const child = await Session.createChild(session, {
 *   prompt: 'Review the changes.', requestId: 'review',
 * })
 * ```
 */
export async function createChild(
  session: Session,
  options: createChild.Options,
): Promise<Tree.Node> {
  if (session[internal].follow) return createChild(leading(session), options)
  const {
    hand,
    mode = 'background',
    model,
    parentId = 0,
    prompt = '',
    provider,
    requestId = crypto.randomUUID(),
  } = options
  if (typeof prompt !== 'string' || !prompt.isWellFormed() || (!prompt && mode !== 'foreground'))
    throw new CommandError({ code: 'invalid-command' })
  const { completion: route = prompt ? 'parent' : 'host' } = options
  const completion = childCompletion(route, !prompt)
  return serializeChild(session, async () => {
    const state = active(session)
    if (!Number.isInteger(parentId) || parentId < 0 || parentId > 0xffffffff)
      throw new UnknownChildError({ id: parentId })
    if (!state.tree) throw new ChildRefusedError({ id: parentId, reason: 'too-deep' })
    if (hand !== undefined && !state.hands.has(hand))
      throw new InvalidOptionError({ option: 'hand', reason: 'names no hand of the client' })
    const placement = await (async () => {
      const { harness, provider: lead } = state.lead!
      if (provider === undefined) return undefined
      if (provider === lead) return { harness, id: '' }
      // Without a model the child has to stay on its parent's provider, which the tree checks.
      if (model === undefined) return { harness, id: provider }
      return { harness: await state.place!({ id: provider, model }), id: provider }
    })()
    const code = await state.tree.create({
      completion,
      hand,
      mode,
      model,
      parentId,
      prompt,
      provider: placement,
      requestId,
      rootModel: state.model,
    })
    if (code === -1) throw new CommandError({ code: 'conflict' })
    if (code === -2) throw new CommandError({ code: 'invalid-command' })
    if (code === -3) throw new UnknownChildError({ id: parentId })
    if (code <= 0)
      throw new ChildRefusedError({
        id: parentId,
        reason: AgentTree.refusals[-code - 4] ?? 'unknown',
      })
    return publicNode(state.tree.page({ limit: 1, start: code })[0]!, session)
  })
}

/** Types of {@link createChild}. */
export declare namespace createChild {
  type Options = {
    /** The configured hand id. @default the parent's hand */
    hand?: string | undefined
    /** A model from the child's provider. @default the parent's model */
    model?: string | undefined
    /** The parent node. @default 0 */
    parentId?: number | undefined
    /**
     * The id of the client's provider that serves the child, on the harness that the provider names
     * for `model`. Another provider than the parent's needs `model`, and the child then runs at its
     * model's own effort. @default the parent's provider
     */
    provider?: string | undefined
    /** The creation key within this parent, with the limits of {@link sendChild}. @default a UUID */
    requestId?: string | undefined
  } & (
    | {
        /** Where the initial result goes. @default 'parent' */
        completion?: Tree.Completion | undefined
        /** How the agent runs. @default 'background' */
        mode?: Tree.Node['mode'] | undefined
        /** The initial prompt. Only foreground agents can start without one. */
        prompt: string
      }
    | {
        /** Without an initial turn only the host can receive results. @default 'host' */
        completion?: 'host' | readonly 'host'[] | undefined
        /** Opens a foreground agent without an initial turn. */
        mode: 'foreground'
        /** Wait for the first message if absent. */
        prompt?: string | undefined
      }
  )
}

/**
 * Retains a model-created child so it can sleep between turns. Repeated calls have no effect.
 * Resolves once the store commits the tree row.
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 * await Session.retainChild(session, { id: 1 })
 * ```
 */
export async function retainChild(session: Session, options: retainChild.Options): Promise<void> {
  if (session[internal].follow) return retainChild(leading(session), options)
  const { id } = options
  return serializeChild(session, async () => {
    const { children, tree } = active(session)
    if (!tree || !children.has(id)) throw new UnknownChildError({ id })
    const code = await tree.retain(id)
    if (code === 1) throw new UnknownChildError({ id })
    if (code === 2) throw new ChildRefusedError({ id, reason: 'closing' })
    if (code !== 0) {
      void dispose(session)
      throw new ClosedError()
    }
  })
}

/** Types of {@link retainChild}. */
export declare namespace retainChild {
  type Options = closeChild.Options
}

function validCompletion(value: Tree.Completion, hostOnly: boolean) {
  const targets = Array.isArray(value) ? value : [value]
  if (!targets.length || targets.length > 16) return false
  for (const target of targets) {
    if (target === 'host') continue
    if (hostOnly) return false
    if (target === 'parent') continue
    if (!Number.isInteger(target) || target < 0 || target > 0xffffffff) return false
  }
  return true
}

/** Snapshot the route before any asynchronous work. A singleton list names one recipient. */
function childCompletion(value: Tree.Completion, hostOnly: boolean): Tree.Completion {
  if (!validCompletion(value, hostOnly)) throw new CommandError({ code: 'invalid-command' })
  if (!Array.isArray(value)) return value
  return value.length === 1 ? value[0] : [...value]
}

/**
 * Persists a host prompt before dispatch. A retry must match its prompt, steer and completion.
 * A steer joins the active turn without changing where that turn reports.
 *
 * On a client with `remote`, the process that runs the session takes the prompt, so the device needs
 * a network, and `completion` stays `host`. Open the agent's `sessionId` as a session to follow its
 * turn.
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 * await Session.sendChild(session, { id: 1, prompt: 'Report', requestId: 'report' })
 * ```
 */
export async function sendChild(session: Session, options: sendChild.Options): Promise<Request> {
  const { follow } = active(session)
  if (follow?.brain()) return sendChild(leading(session), options)
  const {
    completion: route = 'host',
    id,
    prompt,
    requestId = crypto.randomUUID(),
    steer = false,
  } = options
  const completion = childCompletion(route, steer)
  if (
    typeof requestId !== 'string' ||
    !requestId ||
    requestId.length > 96 ||
    !requestId.isWellFormed() ||
    typeof prompt !== 'string' ||
    !prompt ||
    !prompt.isWellFormed() ||
    typeof steer !== 'boolean' ||
    requestId.startsWith('agent-') ||
    requestId.startsWith('host-message-') ||
    new TextEncoder()
      .encode(requestId)
      .some((byte, index) => index >= 96 || byte < 32 || byte === 127)
  )
    throw new CommandError({ code: 'invalid-command' })
  if (follow) {
    if (completion !== 'host') throw new CommandError({ code: 'unsupported' })
    const command = {
      agent: id,
      request_id: requestId,
      steer,
      text: prompt,
      type: 'agent',
    } as const
    const answer = await ask(session, command)
    if (answer === 'sent') return { requestId, result: undefined, status: 'queued' }
    if (answer === 'conflict') throw new CommandError({ code: answer })
    if (answer === 'unknown-agent') throw new UnknownChildError({ id })
    if (answer === 'closing' || answer === 'refused' || answer === 'unread-full')
      throw new ChildRefusedError({ id, reason: answer })
    throw new Store.RemoteError({ code: 'unavailable' })
  }
  return serializeChild(session, async () => {
    const child = await childOf(session, id)
    const held = child.admissions.get(requestId)
    if (held) {
      if (
        held.prompt !== prompt ||
        held.steer !== steer ||
        JSON.stringify(held.completion) !== JSON.stringify(completion)
      )
        throw new CommandError({ code: 'conflict' })
      if (held.refused) throw new ChildRefusedError({ id, reason: held.refused })
      return child.requests.get(requestId)!
    }
    await session[internal].saving
    active(session)
    const admission = { completion, prompt, steer }
    await appendChild(session, { child, row: { request_id: requestId, ...admission } })
    child.admissions.set(requestId, admission)
    const reason = active(session).tree!.submit({ ...admission, id, requestId })
    if (reason) {
      await appendChild(session, { child, row: { request_id: requestId, refused: reason } })
      child.admissions.set(requestId, { ...admission, refused: reason })
      throw new ChildRefusedError({ id, reason })
    }
    const request: Request = { requestId, result: undefined, status: 'queued' }
    child.requests.set(requestId, request)
    return request
  })
}

/** Types of {@link sendChild}. */
export declare namespace sendChild {
  type Options = {
    /** The result recipients. A steer accepts only the host. @default 'host' */
    completion?: Tree.Completion | undefined
    /** The agent's id. */
    id: number
    /** The text the agent reads. */
    prompt: string
    /**
     * One to 96 UTF-8 bytes without ASCII controls or the prefixes `agent-` and `host-message-`.
     * @default a UUID
     */
    requestId?: string | undefined
    /** Join the running turn instead of starting a new turn after it. @default false */
    steer?: boolean | undefined
  }
}

/**
 * Reads a child request, including a turn the parent assigned. Returns undefined for an unknown request.
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 * const request = await Session.getChildRequest(session, { id: 1, requestId: 'agent-task' })
 * ```
 */
export async function getChildRequest(
  session: Session,
  options: getChildRequest.Options,
): Promise<Request | undefined> {
  if (session[internal].follow) return getChildRequest(leading(session), options)
  await active(session).admitting
  return (await childOf(session, options.id)).requests.get(options.requestId)
}

/** Types of {@link getChildRequest}. */
export declare namespace getChildRequest {
  type Options = get.Options & {
    /** The child node. */
    id: number
  }
}

/**
 * Waits until the store holds the outcome. Rejects on disposal or an unknown request.
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 * const result = await Session.waitChild(session, { id: 1, requestId: 'report' })
 * ```
 */
export async function waitChild(session: Session, options: waitChild.Options): Promise<Request> {
  if (session[internal].follow) return waitChild(leading(session), options)
  await active(session).admitting
  const child = await childOf(session, options.id)
  const { requestId } = options
  return new Promise((resolve, reject) => {
    function check() {
      const request = child.requests.get(requestId)
      if (session.status === 'open' && request && open(request)) return
      child.waiters.delete(check)
      session.off('status', check)
      if (session.status === 'closed') reject(new ClosedError())
      else if (!request) reject(new RequestNotFoundError({ requestId }))
      else resolve(request)
    }
    child.waiters.add(check)
    session.on('status', check)
    check()
  })
}

/** Types of {@link waitChild}. */
export declare namespace waitChild {
  type Options = getChildRequest.Options
}

/**
 * Withdraws one queued prompt or cancels its own engine request, never another running turn.
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 * await Session.cancelChild(session, { id: 1, requestId: 'report' })
 * ```
 */
export async function cancelChild(
  session: Session,
  options: cancelChild.Options,
): Promise<Request | undefined> {
  if (session[internal].follow) return cancelChild(leading(session), options)
  const { id, requestId } = options
  return serializeChild(session, async () => {
    const child = await childOf(session, id)
    const request = child.requests.get(requestId)
    if (!request || !open(request)) return request
    const tree = active(session).tree!
    const submitted = child.admissions.has(requestId)
    if (submitted && tree.withdraw(id, requestId)) {
      await appendChild(session, { child, row: { request_id: requestId, cancelled: true } })
      return withdrawn(child, requestId)
    }
    const status = tree.cancel(id, submitted ? childPrefix + requestId : requestId)
    if (status !== 'ok' && status !== 'not-queued') throw new CommandError({ code: status })
    return request
  })
}

/** Types of {@link cancelChild}. */
export declare namespace cancelChild {
  type Options = getChildRequest.Options
}

/**
 * Closes agent `id` and the agents below it, leaves first. A closed agent runs no more turns.
 * Closing it again does nothing. Throws {@link UnknownChildError} for an id the session has not
 * started, or for the session itself.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * Session.closeChild(session, { id: 1 })
 * ```
 */
export function closeChild(session: Session, options: closeChild.Options): void {
  if (session[internal].follow) return closeChild(leading(session), options)
  const state = active(session)
  if (!state.tree) throw new UnknownChildError({ id: options.id })
  const refused = state.tree.closeNode(options.id)
  if (refused === undefined || refused === 'closing') return
  throw new UnknownChildError({ id: options.id })
}

/** Types of {@link closeChild}. */
export declare namespace closeChild {
  type Options = {
    /** The agent's id. */
    id: number
  }
}

/** An inbox message without a request id has no durable child admission. */
function deliverUntracked(session: Session, options: sendChild.Options): void {
  const state = active(session)
  if (!state.tree) throw new UnknownChildError({ id: options.id })
  const refused = state.tree.message(options.id, options.prompt, options.steer ?? false)
  if (refused === undefined) return
  if (refused === 'unknown' || refused === 'self') throw new UnknownChildError({ id: options.id })
  throw new ChildRefusedError({ id: options.id, reason: refused })
}

/**
 * Closes the session's engine, aborting its tool calls and model requests, once every event it
 * published is in the store. The log stays in the store.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * await Session.dispose(session)
 * ```
 */
export function dispose(session: Session): Promise<void> {
  const state = session[internal]
  // A second call, such as the host's after a store failure closed the session, settles with the
  // first, so the session has left its client when either settles.
  state.disposing ??= (async () => {
    state.status = 'closed'
    clearTimeout(state.timer)
    if (state.follow) {
      await state.follow.close()
      return state.emit('status', 'closed')
    }
    // The inbox stops first, so no message runs on a closing engine.
    await state.inbox?.stop().catch(() => {})
    await state.admitting
    await state.tree?.drain()
    state.tree?.close()
    // The records the engine asked to store reach the store, so a cancel holds (J12).
    await state.engine.drain()
    state.engine.close()
    await Promise.all([state.writing.catch(() => {}), state.saving])
    // The lease goes last, so no process resumes before every record landed (J12, X1).
    await state.inbox?.release().catch(() => {})
    state.emit('status', 'closed')
  })()
  return state.disposing
}

/**
 * Stops the session at a safe point and disposes it, for a host that must stop before a time
 * limit. The running request stops before its next model call after the first this process
 * sent, once no tool call, Code Mode cell, steer, or notice is open, or else at its end, and stays
 * open with a `run.yielded` event. No queued request starts. Every record is stored, so a session
 * created on the same store continues the request without a repeated model call or an
 * interrupted tool call, and the model is not told it stopped. A session with nothing running
 * disposes at once. Throws {@link CommandError} with code `invalid-command` with `maxDepth`.
 * Available on a session as `session.yield()`.
 *
 * @example
 * ```ts
 * import { Session } from 'zeptos'
 *
 * await Session.yield(session)
 * const resumed = await Session.create(client, { id: session.id })
 * ```
 */
function yieldSession(session: Session): Promise<void> {
  const state = session[internal]
  if (state.yielding) return state.yielding
  const open = active(session)
  if (open.follow) {
    const brain = open.follow.brain()
    state.yielding = (async () => {
      if (brain) await yieldSession(brain)
      await dispose(session)
    })()
    return state.yielding
  }
  const status = open.engine.command({ type: 'yield' })
  if (status !== 'ok') return Promise.reject(new CommandError({ code: status }))
  const running = state.running
  state.yielding = (async () => {
    // The engine stops at the request's `run.yielded`, or after its end, once the store holds
    // its events.
    if (running !== undefined)
      await new Promise<void>((resolve) => {
        const onEvents = (events: readonly Event.Event[]) => {
          if (events.some((event) => event.type === 'run.yielded')) done()
        }
        const onRequest = (request: Request) => {
          if (request.requestId === running) done()
        }
        const onStatus = (next: Status) => {
          if (next === 'closed') done()
        }
        const done = () => {
          session.off('events', onEvents)
          session.off('request', onRequest)
          session.off('status', onStatus)
          resolve()
        }
        session.on('events', onEvents)
        session.on('request', onRequest)
        session.on('status', onStatus)
      })
    await dispose(session)
  })()
  return state.yielding
}
export { yieldSession as yield }

/** Returns the state of an open session. Throws {@link ClosedError} once it is disposed. */
function active(session: Session): Internal {
  const state = session[internal]
  if (state.status === 'closed') throw new ClosedError()
  return state
}

/** Thrown by {@link sendChild} when the agent takes no more prompts, with the tree's reason. */
export class ChildRefusedError extends Errors.BaseError {
  override readonly name = 'Session.ChildRefusedError'

  /** The agent's id. */
  readonly id: number
  /**
   * Why the tree refused: `closing` for a closing or closed agent, `unread-full` for one whose
   * unread messages are at the limit.
   */
  readonly reason: string

  constructor(options: { id: number; reason: string }) {
    super(`The agent ${options.id} takes no more prompts.`, { details: options.reason })
    this.id = options.id
    this.reason = options.reason
  }
}

/** Thrown by an action on a disposed session, and by {@link wait} when the session closes first. */
export class ClosedError extends Errors.BaseError {
  override readonly name = 'Session.ClosedError'

  constructor() {
    super('The session is closed.')
  }
}

/** Thrown when the engine refuses a command, with the engine's status as `code`. */
export class CommandError extends Errors.BaseError {
  override readonly name = 'Session.CommandError'

  /** The engine's status, such as `queue-full` once 16 requests wait, or `invalid-command`. */
  readonly code: CommandError.Code

  constructor(options: { code: CommandError.Code }) {
    super(`The engine refused the command (${options.code}).`)
    this.code = options.code
  }
}

/** Types of {@link CommandError}. */
export declare namespace CommandError {
  /**
   * The engine's status. An input of a shared session adds `pending-full` once 64 wait, and
   * `too-large` for a prompt that passes 16 MiB, or whose attachments hold more than 22 MiB
   * together.
   */
  type Code = Exclude<Engine.Status, 'ok'> | 'pending-full' | 'too-large'
}

/**
 * Thrown by {@link compact} when the summary call failed or was cancelled. History is as it was.
 */
export class CompactionError extends Errors.BaseError {
  override readonly name = 'Session.CompactionError'

  /** The engine's text for the failure, such as `cancelled`. */
  readonly reason: string

  constructor(options: { reason: string }) {
    super(`The compaction failed (${options.reason}).`)
    this.reason = options.reason
  }
}

/** Thrown when an option has a value the session cannot take. */
export const InvalidOptionError = Pages.InvalidOptionError

/** The instance thrown for an invalid session option. */
export type InvalidOptionError = Pages.InvalidOptionError

/** Thrown by {@link create} with `inbox` while another process holds the session's lease. */
export class LeaseHeldError extends Errors.BaseError {
  override readonly name = 'Session.LeaseHeldError'

  /** The session whose lease another process holds. Send to it with `Inbox.send`. */
  readonly sessionId: string

  constructor(options: { sessionId: string }) {
    super(`Another process holds the lease of session "${options.sessionId}".`)
    this.sessionId = options.sessionId
  }
}

/** Thrown by {@link wait} when the session has no request with the id. */
export class RequestNotFoundError extends Errors.BaseError {
  override readonly name = 'Session.RequestNotFoundError'

  /** The id that names no request. */
  readonly requestId: string

  constructor(options: { requestId: string }) {
    super(`The session has no request "${options.requestId}".`)
    this.requestId = options.requestId
  }
}

/** Thrown by {@link closeChild} for an id that names no agent of the session. */
export class UnknownChildError extends Errors.BaseError {
  override readonly name = 'Session.UnknownChildError'

  /** The id that names no agent. */
  readonly id: number

  constructor(options: { id: number }) {
    super(`The session has no agent ${options.id}.`)
    this.id = options.id
  }
}
