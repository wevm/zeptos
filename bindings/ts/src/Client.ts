/**
 * Clients: the providers, store, plugins and defaults that many sessions share. A client loads the
 * zeptos module once, opens one engine on it per session, and keeps one live session per id.
 * @module
 */
import type * as Channel from './Channel.js'
import type * as Hook from './Hook.js'
import * as Inbox from './Inbox.js'
import * as Emitter from './internal/Emitter.js'
import * as Engine from './internal/Engine.js'
import * as Hooks from './internal/Hooks.js'
import * as InboxCore from './internal/Inbox.js'
import * as RemoteCore from './internal/Remote.js'
import * as Rows from './internal/Rows.js'
import * as Tree from './internal/Tree.js'
import * as Voice from './internal/Voice.js'
import * as Plugin from './Plugin.js'
import { stream } from './plugins/stream.js'
import type * as Provider from './Provider.js'
import * as Session from './Session.js'
import * as Store from './Store.js'

/**
 * The events a client emits. The listeners of {@link Hook.Events} are asked during a turn, and what
 * they return changes it.
 */
export type EventMap = Hook.Events & {
  /**
   * A listener threw or missed `deadlines.hookMs`, and `event` names its event. Or the `server()`
   * plugin failed to answer a request or to run a session.
   */
  error: { error: unknown; event?: string | undefined }
  /** The client opened a session. */
  session: Session.Session
}

/** What the listeners of each event may return. */
type Answers = Hook.Results & { [event in 'error' | 'session']: void }

/** @internal The key of a client's private state. */
export const internal = Symbol('zeptos.client')

/** @internal The names a plugin's client namespace cannot take. */
export const reserved = new Set<string>([
  ...Emitter.members,
  'dispose',
  'follow',
  'inbox',
  'providers',
  'session',
  'sessions',
  'store',
])

/**
 * A client: its providers and store, its open sessions, its emitter, and the namespaces its
 * plugins add.
 */
export type Client<
  providers extends readonly Provider.Provider[] = readonly Provider.Provider[],
  plugins extends readonly Plugin.Plugin[] = readonly Plugin.Plugin[],
> = Base<providers, plugins> & Plugin.ClientNamespaces<plugins>

/** The members every client has. */
type Base<
  providers extends readonly Provider.Provider[],
  plugins extends readonly Plugin.Plugin[],
> = Emitter.Emitter<EventMap, Answers> & {
  /** Disposes every open session, and ends the server's work. Same as {@link dispose}. */
  dispose(): Promise<void>
  /** The inboxes of sessions in the client's store, which other processes may hold. */
  inbox: {
    /** Queues a prompt for the process that holds a session's lease. Same as {@link Inbox.send}. */
    send(options: Inbox.send.Options): Promise<Inbox.Answer>
    /** Cancels a request of a session another process holds. Same as {@link Inbox.cancel}. */
    cancel(options: Inbox.cancel.Options): Promise<Inbox.Answer>
    /** Steers a queued request into a running turn another process holds. Same as {@link Inbox.steer}. */
    steer(options: Inbox.steer.Options): Promise<Inbox.Answer>
    /** Moves a queued request of a session another process holds. Same as {@link Inbox.move}. */
    move(options: Inbox.move.Options): Promise<Inbox.Answer>
  }
  /** Reads an app's scope and follows it. Same as {@link follow}. */
  follow(options: follow.Options): AsyncGenerator<readonly string[], void, undefined>
  /** The model vendors the client's sessions send requests to. */
  readonly providers: providers
  session: {
    /** Lists the sessions the remote store holds. Same as {@link list}. */
    list(): Promise<readonly list.Entry[]>
    /** Creates a session. Same as {@link Session.create}. */
    create(
      ...args: Session.create.Arguments<providers, plugins>
    ): Promise<Session.Session<providers, plugins>>
  }
  /** The open sessions, by id. */
  readonly sessions: ReadonlyMap<string, Session.Session<providers, plugins>>
  /** Where the sessions' logs live. */
  readonly store: Store.Store
  /** @internal */
  readonly [internal]: Internal
}

/** A client's private state. */
type Internal = {
  /** Registers an opened session and tells listeners. */
  emit(session: Session.Session): void
  /** What {@link dispose} ends besides the sessions, such as a server's brains. */
  endings: Set<() => Promise<void>>
  /** Tells listeners that the client's server failed. */
  fail(error: unknown): void
  /** Asks the client's listeners, for each session and agent. */
  hooks: Hooks.Hooks
  /** The inbox module's instance, loaded when a session first has `inbox` or a send uses it. */
  inboxModule(): Promise<InboxCore.Module>
  /** The module's instance, loaded on first use. */
  module(): Promise<Engine.Module>
  /** The remote module's instance, loaded when a server or a shared session first needs it. */
  remoteModule(): Promise<RemoteCore.Module>
  /** The agent tree module's instance, loaded when a session first has `maxDepth`. */
  treeModule(): Promise<Tree.Module>
  /** The voice module's instance, loaded when the first voice is created. */
  voiceModule(): Promise<Voice.Module>
  /** The plugins each session has unless one of `plugins` takes its place. */
  defaults: readonly Plugin.Plugin[]
  /** The limiter of each provider that has none of its own, shared by the client's sessions. */
  limiters: Map<Provider.Provider, Provider.Limiter>
  /** Runs with each session before it emits an event. */
  opening?: ((session: Session.Session) => void) | undefined
  options: create.Options
  plugins: readonly Plugin.Plugin[]
  store: Store.Store
}

/**
 * Creates a client for sessions that run on `providers`. Each session has `plugins`, then each of
 * `defaults` that none of them replaces: a plugin replaces a default with its `id`, its workspace,
 * its stream, or one of its tool names. Each plugin with `clientActions` adds its namespace to the
 * client. Throws {@link Plugin.ConflictError} when two plugins, or two defaults, share an `id`,
 * and {@link Plugin.ReservedError} when an `id` names a built-in session member, or a client
 * namespace a built-in client member.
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
 * const session = await client.session.create()
 * ```
 */
export function create<
  const providers extends readonly Provider.Provider[],
  const plugins extends readonly Plugin.Plugin[] = readonly [],
>(options: create.Options<providers, plugins>): Client<providers, plugins> {
  const defaults = options.defaults ?? []
  const plugins = options.plugins ?? []
  for (const list of [defaults, plugins]) {
    const ids = new Set<string>()
    const hands = list.filter((plugin) => 'handId' in plugin)
    const unnamed = hands.filter((plugin) => plugin.handId === undefined)
    if (unnamed.length > 1)
      throw new Session.InvalidOptionError({
        option: 'hand',
        reason: 'needs an id on each hand but one',
      })
    if (unnamed.length > 0 && hands.some((plugin) => plugin.handId && !plugin.handDescribed))
      throw new Session.InvalidOptionError({
        option: 'hand',
        reason: 'needs a description on each hand beside one without an id',
      })
    for (const plugin of list) {
      if (Session.reserved.has(plugin.id)) throw new Plugin.ReservedError({ id: plugin.id })
      if (plugin.clientActions && reserved.has(plugin.id))
        throw new Plugin.ReservedError({ id: plugin.id })
      if (ids.has(plugin.id)) throw new Plugin.ConflictError({ id: plugin.id })
      ids.add(plugin.id)
    }
  }

  const { answering, emit, emitter } = Emitter.create<EventMap, Answers>({
    changed: () => hooks.changed(),
  })
  const hooks = Hooks.create({
    fail: (failure) => emit('error', failure),
    listeners: answering,
    timeoutMs: options.deadlines?.hookMs ?? 600_000,
  })
  const sessions = new Map<string, Session.Session>()
  const store = options.store ?? Store.memory()
  let loading: Promise<Engine.Module> | undefined
  let loadingInbox: Promise<InboxCore.Module> | undefined
  let loadingRemote: Promise<RemoteCore.Module> | undefined
  let loadingTree: Promise<Tree.Module> | undefined
  let loadingVoice: Promise<Voice.Module> | undefined

  const state: Internal = {
    defaults,
    emit(session) {
      sessions.set(session.id, session)
      session.on('status', (status) => {
        if (status === 'closed' && sessions.get(session.id) === session) sessions.delete(session.id)
      })
      emit('session', session)
    },
    endings: new Set(),
    fail: (error) => emit('error', { error }),
    hooks,
    inboxModule() {
      loadingInbox ??= (async () => {
        const module = options.inboxModule ?? (await InboxCore.compile())
        if (!module)
          throw new Session.InvalidOptionError({
            option: 'inboxModule',
            reason: 'is required on a host that cannot read files',
          })
        return InboxCore.load(module)
      })().catch((error: unknown) => {
        loadingInbox = undefined
        throw error
      })
      return loadingInbox
    },
    module() {
      loading ??= (async () => {
        const module = options.module ?? (await Engine.compile())
        if (!module)
          throw new Session.InvalidOptionError({
            option: 'module',
            reason: 'is required on a host that cannot read files',
          })
        return Engine.load(module)
      })().catch((error: unknown) => {
        loading = undefined
        throw error
      })
      return loading
    },
    limiters: new Map(),
    options: options as create.Options,
    plugins,
    remoteModule() {
      loadingRemote ??= (async () => {
        const module = options.remoteModule ?? (await RemoteCore.compile())
        if (!module)
          throw new Session.InvalidOptionError({
            option: 'remoteModule',
            reason: 'is required on a host that cannot read files',
          })
        return RemoteCore.load(module)
      })().catch((error: unknown) => {
        loadingRemote = undefined
        throw error
      })
      return loadingRemote
    },
    treeModule() {
      loadingTree ??= (async () => {
        const module = options.treeModule ?? (await Tree.compile())
        if (!module)
          throw new Session.InvalidOptionError({
            option: 'treeModule',
            reason: 'is required on a host that cannot read files',
          })
        return Tree.load(module)
      })().catch((error: unknown) => {
        loadingTree = undefined
        throw error
      })
      return loadingTree
    },
    voiceModule() {
      loadingVoice ??= (async () => {
        const module = options.voiceModule ?? (await Voice.compile())
        if (!module)
          throw new Session.InvalidOptionError({
            option: 'voiceModule',
            reason: 'is required on a host that cannot read files',
          })
        return Voice.load(module)
      })().catch((error: unknown) => {
        loadingVoice = undefined
        throw error
      })
      return loadingVoice
    },
    store,
  }

  // The engine compiles from here, so a session's first request waits on 0.7 ms less of it on Bun.
  // A failure surfaces at `session.create`, which compiles again.
  state.module().catch(() => {})

  const client: Client = {
    ...emitter,
    dispose: () => dispose(client),
    inbox: {
      send: (sendOptions) => Inbox.send(client, sendOptions),
      cancel: (cancelOptions) => Inbox.cancel(client, cancelOptions),
      steer: (steerOptions) => Inbox.steer(client, steerOptions),
      move: (moveOptions) => Inbox.move(client, moveOptions),
    },
    follow: (followOptions) => follow(client, followOptions),
    providers: options.providers,
    session: {
      list: () => list(client),
      create: (sessionOptions) => Session.create(client, sessionOptions),
    },
    sessions,
    store,
    [internal]: state,
  }
  for (const plugin of plugins)
    if (plugin.clientActions)
      Object.assign(client, { [plugin.id]: plugin.clientActions({ client }) })
  return client as unknown as Client<providers, plugins>
}

/** Types of {@link create}. */
export declare namespace create {
  type Options<
    providers extends readonly Provider.Provider[] = readonly Provider.Provider[],
    plugins extends readonly Plugin.Plugin[] = readonly Plugin.Plugin[],
  > = {
    /**
     * Carries a reply's deltas from the device that runs a session to those that follow it, and
     * the app's own topics. @default none, so a following session shows whole messages
     */
    channel?: Channel.Channel | undefined
    /** Context compaction, unless a session sets its own. */
    compaction?: Session.create.Compaction | undefined
    /**
     * How long a model request may wait for its response head, its body between two reads, and
     * one whole attempt, and how long a tool call, a permit and a listener's answer may take. A
     * missed model deadline is a timeout the engine retries, and a second one fails the call.
     * `fetch` exposes no connect step, so the head deadline covers it. A tool call past `toolMs`
     * is aborted and fails, unless its tool `waits`, and a permit past `permitMs` is denied. A
     * listener past `hookMs` fails.
     * @default { attemptMs: 1_800_000, firstByteMs: 600_000, hookMs: 600_000, permitMs: 1_800_000, stallMs: 300_000, toolMs: 900_000 }
     */
    deadlines?: create.Deadlines | undefined
    /**
     * The plugins each session has after `plugins`, unless one of `plugins` replaces them. A
     * default adds no namespace to the session's type. Pass `[]` for none.
     * @default `[]` from `zeptos/lite`, and `defaults()` of `zeptos/plugins` from `zeptos`
     */
    defaults?: readonly Plugin.Plugin[] | undefined
    /**
     * The compiled inbox module, `zeptos/zeptos-inbox.wasm`, which `zig build inbox-wasm`
     * writes, for sessions with `inbox` and for `client.inbox.send`.
     * @default the module shipped beside this package, read from disk
     */
    inboxModule?: WebAssembly.Module | undefined
    /**
     * The compiled zeptos module, `zeptos/zeptos.wasm`, which `zig build wasm` writes.
     * @default the module shipped beside this package, read from disk
     */
    module?: WebAssembly.Module | undefined
    /**
     * Whether a model call goes out while its journal record is still being saved, which saves one
     * append of latency on a distant store. A crash in between sends that call again, and the
     * provider bills both. A tool call always waits for its record.
     * @default false, or true for sessions that share a `remote` store
     */
    eagerCalls?: boolean | undefined
    /** The bounds of each session's engine. @default { modelCalls: 500 } */
    limits?: create.Limits | undefined
    /**
     * Whether the engine runs every tool call of a reply beside the others. Without it, only
     * consecutive calls of tools whose `effect` is `none` do. @default false
     */
    parallelTools?: boolean | undefined
    /**
     * `bypass` runs every tool call without asking, as `zeptos exec` does. `ask` calls `permit` before
     * each call of a tool whose effect is not `none`. @default 'bypass'
     */
    permissionMode?: 'ask' | 'bypass' | undefined
    /**
     * Answers a permit in `ask` mode. Returns nothing to allow the call, or the reason it is
     * denied, which the model reads. `signal` aborts once the engine stops waiting, at a cancel
     * or past `deadlines.permitMs`, which denies the call. @default denies every call
     */
    permit?:
      | ((call: Plugin.ToolCall) => string | undefined | Promise<string | undefined>)
      | undefined
    /** The features every session has, in order. */
    plugins?: plugins | undefined
    /** The model vendors the sessions send requests to. */
    providers: providers
    /**
     * The store that sessions share with other devices, usually `Store.remote`. A session then
     * keeps its copy in `store`, shows input before the remote store has it, and follows whichever
     * process holds its lease. Both stores need `appendFenced`, as every built-in store has.
     * @default none, so sessions run on `store` alone
     */
    remote?: Store.Store | undefined
    /**
     * The compiled remote module, `zeptos/zeptos-remote.wasm`, which `zig build remote-wasm`
     * writes, for the `server()` plugin and for sessions on a client with `remote`.
     * @default the module shipped beside this package, read from disk
     */
    remoteModule?: WebAssembly.Module | undefined
    /**
     * The seed of each session's retry jitter, for a test that compares waits.
     * @default a random seed for each session, so sessions that fail together retry apart
     */
    retrySeed?: number | undefined
    /** Where the sessions' logs live. @default Store.memory() */
    store?: Store.Store | undefined
    /**
     * The compiled agent tree module, `zeptos/zeptos-tree.wasm`, which `zig build
     * tree-wasm` writes, for sessions with `maxDepth`.
     * @default the module shipped beside this package, read from disk
     */
    treeModule?: WebAssembly.Module | undefined
    /**
     * The compiled voice module, `zeptos/zeptos-voice.wasm`, which `zig build voice-wasm`
     * writes, for the `voice()` plugin's `session.voice.create`.
     * @default the module shipped beside this package, read from disk
     */
    voiceModule?: WebAssembly.Module | undefined
  }

  type Deadlines = {
    /**
     * Milliseconds for one attempt of a model call, from sending it to the end of its body,
     * however often the stream sends bytes. @default 1_800_000
     */
    attemptMs?: number | undefined
    /** Milliseconds from sending a request to its response head. @default 600_000 */
    firstByteMs?: number | undefined
    /**
     * Milliseconds a listener that answers an event may take, such as one of `tool.call`, before it
     * counts as failed. @default 600_000
     */
    hookMs?: number | undefined
    /** Milliseconds a permit may wait for its answer before the call is denied. @default 1_800_000 */
    permitMs?: number | undefined
    /** Milliseconds between two reads of a response body. @default 300_000 */
    stallMs?: number | undefined
    /** Milliseconds a host tool call may run before it is aborted and fails. @default 900_000 */
    toolMs?: number | undefined
  }

  type Limits = {
    /**
     * The most model calls in one turn, from 1. The call past it fails the turn with
     * `run.failed` whose `error.code` is `model_calls`. @default 500
     */
    modelCalls?: number | undefined
  }
}

/**
 * Disposes every open session of `client`. Their logs stay in the store, and the client can open
 * sessions again.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { anthropic } from 'zeptos/providers'
 *
 * const client = Client.create({ providers: [anthropic()] })
 * await Client.dispose(client)
 * ```
 */
export async function dispose(client: Client): Promise<void> {
  await Promise.all([
    ...[...client[internal].endings].map((end) => end()),
    ...[...client.sessions.values()].map((session) => session.dispose()),
  ])
}

/**
 * Yields the rows of a scope of the client's `remote` store, such as `app/threads`: first the ones
 * this device copied, also offline, then each new one, until `signal` aborts. The app appends rows
 * with `remote.append`, and zeptos never reads them. Throws {@link Session.InvalidOptionError}
 * without `remote`.
 *
 * @example
 * ```ts
 * import { Client, Store } from 'zeptos'
 *
 * const client = Client.create({
 *   providers: [],
 *   remote: Store.remote({ url: 'https://brain.example.com' }),
 * })
 * for await (const rows of Client.follow(client, { scope: 'app/threads' })) console.log(rows)
 * ```
 */
export async function* follow(
  client: Client,
  options: follow.Options,
): AsyncGenerator<readonly string[], void, undefined> {
  const { scope, signal = new AbortController().signal } = options
  yield* Rows.copy({ local: client.store, remote: remoteOf(client) }, { live: true, scope, signal })
}

/** Types of {@link follow}. */
export declare namespace follow {
  type Options = {
    /** The scope to read, `app/` and a name. */
    scope: string
    /** Ends the iteration. @default none, so only a `break` ends it */
    signal?: AbortSignal | undefined
  }
}

/**
 * Lists the sessions of the client's `remote` store, the oldest first. Offline, lists those this
 * device knew. Throws {@link Session.InvalidOptionError} without `remote`.
 *
 * @example
 * ```ts
 * import { Client, Store } from 'zeptos'
 *
 * const client = Client.create({
 *   providers: [],
 *   remote: Store.remote({ url: 'https://brain.example.com' }),
 * })
 * const sessions = await Client.list(client)
 * ```
 */
export async function list(client: Client): Promise<readonly list.Entry[]> {
  const { signal } = new AbortController()
  const stores = { local: client.store, remote: remoteOf(client) }
  const entries = new Map<string, list.Entry>()
  for await (const rows of Rows.copy(stores, { live: false, scope: 'sessions', signal }))
    for (const row of rows) {
      const { at, session } = JSON.parse(row) as { at: number; session: string }
      if (!entries.has(session)) entries.set(session, { createdAt: at, id: session })
    }
  return [...entries.values()]
}

/** Types of {@link list}. */
export declare namespace list {
  type Entry = {
    /** When the session first had a row, in ms since the epoch. */
    createdAt: number
    /** The session's id. */
    id: string
  }
}

function remoteOf(client: Client): Store.Store {
  const { remote } = client[internal].options
  if (remote) return remote
  throw new Session.InvalidOptionError({
    option: 'remote',
    reason: 'is required to read what devices share',
  })
}

/**
 * @internal `client` for sessions on another store, with its modules and limiters. Its sessions
 * stream their deltas, so a remote log takes whole messages.
 */
export function fork(
  client: Client,
  options: {
    channel?: Channel.Channel | undefined
    /** Runs with each session before it emits an event. */
    opening?: ((session: Session.Session) => void) | undefined
    store: Store.Store
  },
): Client {
  const { channel, opening, store } = options
  const state = client[internal]
  const sessions = new Map<string, Session.Session>()
  const streams = [...state.defaults, ...state.plugins].some((plugin) => plugin.id === 'stream')
  return {
    ...client,
    sessions,
    store,
    [internal]: {
      ...state,
      defaults: streams ? state.defaults : [...state.defaults, stream()],
      emit(session) {
        sessions.set(session.id, session)
        session.on('status', (status) => {
          if (status === 'closed') sessions.delete(session.id)
        })
      },
      endings: new Set(),
      opening,
      options: {
        ...state.options,
        channel,
        eagerCalls: state.options.eagerCalls ?? true,
        remote: undefined,
        store,
      },
      plugins: state.plugins.filter((plugin) => plugin.id !== 'server'),
      store,
    },
  }
}
