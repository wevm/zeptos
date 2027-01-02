/**
 * The host of a session's agent tree. `zeptos-tree.wasm` holds the tree's semantics, the same
 * Zig code `zeptos` runs natively (`src/tree/`): the agent tools, each node's record, the
 * prompts a node reads, and the completions that go to recipients. This module owns the
 * sessions: the root's engine and one engine per child, opened on the child's first mail. It
 * sends the module each agent tool call and each run event of every node, runs the commands it
 * returns on the node's engine, and blocks an `interrupt_agent` call until the tree changes. A
 * model assignment reports to the parent. Explicit recipients take reports as private turns.
 * `src/tree/wasm.zig` documents the ABI.
 *
 * The module's imports only queue work: a node with mail is served on the next microtask, after
 * the export that posted it returns. A stop closes the node's engine at once, which aborts its
 * model request and tool calls.
 *
 * A child takes one of `maxDrives` drives when mail reaches it, as the native host's `post` does,
 * and holds it while its turns run, until it is served with no mail left. A child blocked in
 * `interrupt_agent` gives its drive up until the wait ends. The rest wait for a
 * drive in arrival order.
 *
 * A close cancels a running child's turn and stops its engine once the turn ends, so its
 * journal records how the turn ended, as the native host's drive does.
 *
 * Differences from the native host (`src/host/tree.zig`), each where it is made: children run on
 * the event loop, so a drive is a slot rather than a thread. At settle, idle host children
 * release their engines until the next mail.
 * @module
 */
import * as Errors from '../Errors.js'
import type * as Provider from '../Provider.js'
import type * as Tree from '../Tree.js'
import type * as Engine from './Engine.js'

/**
 * The agent tool names, which the tree answers on each of {@link harnesses} (`agent_names`),
 * without `wait_agent`, since no agent waits on another.
 */
export const names: ReadonlySet<string> = new Set([
  'close_agent',
  'interrupt_agent',
  'list_agents',
  'send_agent_message',
  'spawn_agent',
  'submit_result',
])

/** The harnesses, `Harness` of `src/tree/tree.zig`, in order. */
export const harnesses = ['claude', 'codex', 'grok', 'generic', 'gemini', 'plain'] as const

/** `core.tree.Status`, in order. */
export const statuses = [
  'pending',
  'running',
  'completed',
  'interrupted',
  'failed',
  'closing',
  'closed',
] as const

/** `core.tree.Refusal`, in order. */
export const refusals = [
  'unknown',
  'unauthorized',
  'not-running',
  'too-deep',
  'over-budget',
  'capacity',
  'full',
  'not-started',
  'closing',
  'unread-full',
  'self',
  'busy',
  'cycle',
] as const

/** A node as the module lists it. */
export type Node = {
  /** The root's depth is 0, and a child's is its parent's plus one. */
  depth: number
  /** The harness that the node runs. */
  harness: (typeof harnesses)[number]
  /** The node's id. The root is 0. */
  id: number
  /** What `spawn_agent` labeled the node, absent without a label. */
  label?: string
  /** The node's execution mode. */
  mode: Tree.Node['mode']
  /** The node's model, empty for the root. */
  model: string
  /** The node's parent, or `null` for the root. */
  parent: number | null
  /** The node's initial prompt. */
  prompt: string
  /** The id of the node's provider, empty for the root's. */
  provider: string
  /** The node's session id. */
  session: string
  /** The node's status. */
  status: (typeof statuses)[number]
}

/** A child's session, as `open` receives it. */
export type Child = {
  /** The session of the child, or of its ancestor below the root. */
  agent: string
  /** The node's id. */
  id: number
  /** The model the child runs. */
  model: string
  /** What the child takes from its provider. */
  profile: Profile
  /** The child's session id. */
  session: string
}

/** What an agent takes from the provider it runs on, `Profile` of `src/host/tree.zig`. */
export type Profile = {
  /** The effort an agent inherits when the session sets none. */
  effort: string
  /** The harness that writes the agent's requests and whose tools its workspace serves. */
  harness: (typeof harnesses)[number]
  /** Holds the requests of every session on the provider after a throttled answer. */
  limiter: Provider.Limiter
  /** The list price of an agent's own model, or undefined when it is unknown. */
  priceOf: ((model: string) => string | undefined) | undefined
  /** Where the agent's requests go. */
  provider: Provider.Provider
  /** The root's `settings` command without its session id, its journal flag, or its `}`. */
  settings: string
  /**
   * The context window of an agent's own model, which `settings` leaves out, or 0 when it is
   * unknown.
   */
  windowOf: ((model: string) => number) | undefined
}

/** A session's tree. */
export type Host = {
  /** Answers an agent tool call by node `node`. */
  call(options: {
    hand?: string | undefined
    model: string
    effort: string
    name: string
    node: number
    raw: string
    signal: AbortSignal
  }): Promise<{ error: boolean; text: string }>
  /** Stops every child and frees the tree. */
  close(): void
  /** Flushes child journals before disposal. */
  drain(): Promise<void>
  /** Cancels a request in the engine after it left the tree's mail. */
  cancel(id: number, requestId: string): Engine.Status
  /** Closes a subtree for the host, leaves first. Returns the core's refusal, if any. */
  closeNode(id: number): (typeof refusals)[number] | undefined
  /** Returns the node id or the negative refusal code from `zt_create_child`. */
  create(input: {
    completion: Tree.Completion
    hand?: string | undefined
    mode: Tree.Node['mode']
    model?: string | undefined
    parentId: number
    prompt: string
    /** Another provider than the parent's, empty for the root's, and the harness on it. */
    provider?: { harness: Profile['harness']; id: string } | undefined
    requestId: string
    rootModel: string
  }): Promise<number>
  /** Reads one event of node `node`'s engine. */
  emit(node: number, json: string): void
  /** Starts eviction of idle host engines. Returns true if a drain started. */
  evict(): boolean
  /** Fails child `node`, whose session cannot go on: its parent hears of it, and it stops. */
  fail(node: number, text: string): void
  /**
   * Sends the host's prompt to child `id`, into its running turn with `steer`. Returns the core's
   * refusal, if any.
   */
  message(id: number, prompt: string, steer: boolean): (typeof refusals)[number] | undefined
  /** Returns the retention status after the store commits a successful change. */
  retain(id: number): Promise<number>
  /** Admits a host prompt with a stable request id. */
  submit(options: {
    completion: Tree.Completion
    id: number
    prompt: string
    requestId: string
    steer: boolean
  }): (typeof refusals)[number] | undefined
  /** Removes only this prompt from the tree's mail. */
  withdraw(id: number, requestId: string): boolean
  /** Resolves on the next change of the tree. */
  changed(): Promise<void>
  /** Nodes at or after the inclusive start id, filtered by depth before the limit. */
  page(options: Page): readonly Node[]
  /** No node's turn runs, no mail waits to be served, and every child is finished or closed. */
  quiet(): boolean
  /** Every node, the root first. */
  snapshot(): readonly Node[]
}

type Page = { depth?: number | undefined; limit?: number | undefined; start: number }
type Resume = {
  entries: readonly string[]
  seq: number
  /** The run that the child's log starts and does not end. */
  unended?: { model: string; requestId: string } | undefined
}

type Exports = {
  memory: WebAssembly.Memory
  zt_allocate(len: number): number
  zt_call(
    tree: number,
    caller: number,
    namePtr: number,
    nameLen: number,
    inputPtr: number,
    inputLen: number,
    modelPtr: number,
    modelLen: number,
    effortPtr: number,
    effortLen: number,
    randomPtr: number,
    handPtr: number,
    handLen: number,
    placePtr: number,
    placeLen: number,
  ): number
  zt_close(tree: number): void
  zt_close_node(tree: number, node: number): number
  zt_create_child(
    tree: number,
    parent: number,
    inputPtr: number,
    inputLen: number,
    modelPtr: number,
    modelLen: number,
    effortPtr: number,
    effortLen: number,
    randomPtr: number,
    handPtr: number,
    handLen: number,
  ): number
  zt_fail(tree: number, node: number, ptr: number, len: number): void
  zt_message(tree: number, node: number, ptr: number, len: number, steer: number): number
  zt_free(ptr: number, len: number): void
  zt_interrupting(tree: number, caller: number, node: number): number
  zt_open(
    maxDepth: number,
    maxNodes: number,
    policyPtr: number,
    policyLen: number,
    /** Bit 0 for the agent tools' relative forms, and above it the index in {@link harnesses}. */
    flags: number,
    /** A JSON array of the labels that `spawn_agent` takes, empty for none. */
    labelsPtr: number,
    labelsLen: number,
  ): number
  zt_page(tree: number, start: number, limit: number, depth: number): number
  zt_report(tree: number, caller: number, node: number): number
  zt_restore(
    tree: number,
    rowsPtr: number,
    rowsLen: number,
    journalsPtr: number,
    journalsLen: number,
  ): number
  zt_result_error(result: number): number
  zt_result_free(result: number): void
  zt_result_kind(result: number): number
  zt_result_len(result: number): number
  zt_result_ptr(result: number): number
  zt_result_value(result: number): number
  zt_resumed(tree: number, node: number): void
  zt_retain(tree: number, node: number): number
  zt_retask(tree: number, node: number): number
  zt_run(tree: number, node: number, ptr: number, len: number): void
  zt_serve(tree: number, node: number, idle: number): number
  zt_settings(tree: number, node: number, ptr: number, len: number): number
  zt_snapshot(tree: number): number
  zt_status(tree: number, node: number): number
  zt_submit(
    tree: number,
    node: number,
    ptr: number,
    len: number,
    steer: number,
    request: number,
    size: number,
    completion: number,
    completionSize: number,
  ): number
  zt_withdraw(tree: number, node: number, request: number, size: number): number
}

/** What one tree asks of its session. */
type Hooks = {
  kick(node: number): void
  post(node: number): boolean
  save(row: string): void
  stop(node: number): void
}

/** A compiled tree module, which opens trees. */
export type Module = {
  /** Opens a session's tree. */
  open(options: open.Options): Host
}

/** Types of {@link open}. */
export declare namespace open {
  type Options = {
    /** Waits for the new child's tree row and rejects if the session closed. */
    committed(): Promise<void>
    /** How many holders of the session's lease stopped in a row, for a child's open turn. */
    crashes: number
    /** The hand of a host child of the root. Other children inherit their parent's hand. */
    defaultHand: string | undefined
    /** The latest tree row marks the host child as safe to put to sleep. */
    idle(node: number): boolean
    /** The labels that `spawn_agent` takes. */
    labels?: readonly string[] | undefined
    /** Reads a sleeping node's journal and committed log length on its first mail. */
    load(node: number): Promise<Resume>
    /** A failed load must not start the child's original assignment again. */
    loadFailed(error: unknown): void
    /** The log and the journal both lack the end of the child's `unended` run. */
    lost(node: number): void
    /** The most children whose turns run at once, blocked ones aside. */
    maxDrives: number
    /** The most nodes, the root included. */
    maxNodes: number
    maxDepth: number
    /** The model of a node the tree holds no record of. */
    model: string
    /**
     * Opens child `child`'s engine. Its host sends agent tool calls to `call` and every event
     * to `emit`, with the child's id.
     */
    open(child: Child): Engine.Engine
    /**
     * Places the child of a `spawn_agent` call with input `raw`, of an agent on provider `own`:
     * the JSON that `placeOf` of `src/tree/wasm.zig` reads, or empty for the parent's provider. A
     * promise first readies the profile of a provider that no agent used yet.
     */
    place(call: { own: string; raw: string }): Promise<string> | string
    policy?: Tree.Policy | undefined
    /** The root's provider, which a node runs on unless its creation names another. */
    profile: Profile
    /** The profile of a node on another provider than the root's. */
    profileOf(node: Pick<Node, 'harness' | 'model' | 'provider'>): Profile
    /** The agent tools' relative forms: `"parent"` and `relation` (D-7). */
    relativeAddressing?: boolean | undefined
    /** Reports mail the engine rejected after the tree admitted it. */
    rejected(options: { node: number; request: string; status: Engine.Status }): void
    /**
     * The saved tree to rebuild before any child runs: the log's rows in order, and each node's
     * journal rows, base64 as the store holds them, by node id, the root's as node 0.
     */
    restore?:
      | {
          journals: ReadonlyMap<number, readonly string[]>
          rows: readonly string[]
          seq: ReadonlyMap<number, number>
          unended: ReadonlyMap<number, { model: string; requestId: string }>
        }
      | undefined
    /** The root's engine, opened after the tree. */
    root(): Engine.Engine
    /** Appends a tree row. Host creation requires a durable row before dispatch. */
    save(row: string): void
    /** No engine can emit another result for this node. */
    stopped(id: number): void
  }
}

type Globals = {
  process?:
    | {
        getBuiltinModule?(id: 'node:fs/promises'): {
          readFile(path: URL): Promise<Uint8Array<ArrayBuffer>>
        }
      }
    | undefined
}

const decoder = new TextDecoder()
const encoder = new TextEncoder()

/** An event of a run's start or end. `type` precedes `payload` in the wire order. */
const started = /^\{[^{]*"type":"run\.started"/
const ended = /^\{[^{]*"type":"run\.(?:completed|failed)"/
const steered = /^\{[^{]*"type":"(?:run\.steered|result|input\.blocked)"/
const assistant = /^\{[^{]*"type":"assistant\.message"/

/** Compiles the `zeptos-tree.wasm` shipped beside this file, which `pnpm build:wasm` writes. */
export async function compile(): Promise<WebAssembly.Module | undefined> {
  const fs = (globalThis as Globals).process?.getBuiltinModule?.('node:fs/promises')
  if (!fs) return undefined
  return WebAssembly.compile(
    await fs.readFile(new URL(/* @vite-ignore */ './zeptos-tree.wasm', import.meta.url)),
  )
}

/** Instantiates `module`. Its imports route each request to the tree that made it. */
export async function load(module: WebAssembly.Module): Promise<Module> {
  const trees = new Map<number, Hooks>()

  function route(handle: number): Hooks {
    const hooks = trees.get(handle)
    if (!hooks)
      throw new Errors.BaseError(`The tree module asked for work on unknown tree ${handle}.`)
    return hooks
  }

  const instance = await WebAssembly.instantiate(module, {
    env: {
      zt_host_kick: (handle: number, node: number) => route(handle).kick(node),
      zt_host_post: (handle: number, node: number) => (route(handle).post(node) ? 1 : 0),
      zt_host_save: (handle: number, ptr: number, len: number) =>
        route(handle).save(decoder.decode(new Uint8Array(exports.memory.buffer, ptr >>> 0, len))),
      zt_host_stop: (handle: number, node: number) => route(handle).stop(node),
    },
  })
  const exports = instance.exports as unknown as Exports

  return {
    open(options) {
      const policy = options.policy ? encodePolicy(options.policy) : new Uint8Array()
      const labels = encoder.encode(options.labels?.length ? JSON.stringify(options.labels) : '')
      const handle = withBytes(exports, [policy, labels], (pointers) =>
        exports.zt_open(
          options.maxDepth,
          options.maxNodes,
          pointers[0]!,
          policy.length,
          (options.relativeAddressing ? 1 : 0) | (harnesses.indexOf(options.profile.harness) << 1),
          pointers[1]!,
          labels.length,
        ),
      )
      if (handle === 0) throw new Errors.BaseError('The agent tree could not open.')
      const opened = open(exports, handle, options, () => trees.delete(handle))
      trees.set(handle, opened.hooks)
      if (options.restore) opened.restore(options.restore)
      return opened.tree
    },
  }
}

function encodePolicy(policy: Tree.Policy): Uint8Array {
  const bytes = new Uint8Array(8)
  const actions = ['delegate', 'interrupt', 'close', 'budget'] as const
  for (const [i, action] of actions.entries()) {
    const rule = policy[action]
    bytes[2 * i] = rule?.maxUp ?? 0
    bytes[2 * i + 1] = rule?.maxDown ?? 255
  }
  return bytes
}

/** Copies `inputs` into the module's memory for `fn`, then frees them. */
function withBytes<value>(
  exports: Exports,
  inputs: readonly Uint8Array[],
  fn: (pointers: readonly number[]) => value,
): value {
  const pointers = inputs.map((bytes) => {
    if (bytes.length === 0) return 0
    const ptr = exports.zt_allocate(bytes.length) >>> 0
    if (ptr === 0) throw new Errors.BaseError('The agent tree could not allocate.')
    new Uint8Array(exports.memory.buffer, ptr, bytes.length).set(bytes)
    return ptr
  })
  try {
    return fn(pointers)
  } finally {
    for (const [i, ptr] of pointers.entries())
      if (ptr !== 0) exports.zt_free(ptr, inputs[i]!.length)
  }
}

/** Reads and frees a result. */
function take(exports: Exports, result: number) {
  if (result === 0) throw new Errors.BaseError('The agent tree ran out of memory.')
  const len = exports.zt_result_len(result)
  const text =
    len === 0
      ? ''
      : decoder.decode(
          new Uint8Array(exports.memory.buffer, exports.zt_result_ptr(result) >>> 0, len),
        )
  const taken = {
    error: exports.zt_result_error(result) === 1,
    kind: exports.zt_result_kind(result),
    text,
    value: exports.zt_result_value(result),
  }
  exports.zt_result_free(result)
  return taken
}

function open(exports: Exports, handle: number, options: open.Options, release: () => void) {
  /** Each child's engine from its first mail until it stops, and whether its turn runs. */
  const children = new Map<number, { engine: Engine.Engine; model: string; provider: string }>()
  const stopped = new Set<number>()
  /** Running children told to close, which stop once their canceled turn ends. */
  const closing = new Set<number>()
  const busy = new Set<number>()
  const pending = new Set<number>()
  /** Children holding a drive, those blocked in a wait among them, and those waiting for one. */
  const driving = new Set<number>()
  const blocked = new Set<number>()
  const ready: number[] = []
  /** Children given mail while idle whose turn has not yet reported `run.started`. */
  const starting = new Set<number>()
  /** Each restored child's journal rows, until its engine opens and resumes from them. */
  const restored = new Map<number, Resume>()
  const sleeping = new Set<number>()
  const transitions = new Map<number, Promise<void>>()
  /** Serialized host creates can hold one new node outside the drive queue until commit. */
  let creating = false
  let held: number | undefined
  let waiters: (() => void)[] = []
  let flushing = false
  let draining = false
  let closed = false

  /** Wakes every blocked tool call, which checks the tree again. */
  function changed() {
    const woken = waiters
    waiters = []
    for (const wake of woken) wake()
  }

  function nextChange(): Promise<void> {
    return new Promise((resolve) => waiters.push(resolve))
  }

  /** Serves `node` now if it holds a drive or one is free, else queues it for the next free one. */
  function admit(node: number) {
    if (creating) held = node
    if (held === node) return
    if (node === 0 || driving.has(node)) return schedule(node)
    if (driving.size - blocked.size < options.maxDrives) {
      driving.add(node)
      return schedule(node)
    }
    if (!ready.includes(node)) ready.push(node)
  }

  /** `node` gives its drive up, and the next queued child takes a free one. */
  function yieldDrive(node: number) {
    driving.delete(node)
    blocked.delete(node)
    starting.delete(node)
    const at = ready.indexOf(node)
    if (at >= 0) ready.splice(at, 1)
    drain()
  }

  function drain() {
    while (ready.length > 0 && driving.size - blocked.size < options.maxDrives) {
      const node = ready.shift()!
      driving.add(node)
      schedule(node)
    }
  }

  function schedule(node: number) {
    pending.add(node)
    if (flushing) return
    flushing = true
    queueMicrotask(flush)
  }

  function flush() {
    flushing = false
    while (pending.size > 0 && !closed) {
      const node = pending.values().next().value as number
      pending.delete(node)
      serve(node)
    }
    changed()
  }

  /** The node's engine, the child's opened with its settings on its first mail. */
  function engineOf(node: number): Engine.Engine | undefined {
    if (node === 0) return options.root()
    if (stopped.has(node)) return undefined
    const open = children.get(node)
    if (open) return open.engine
    const snapshot = page({ limit: 1, start: node })[0]
    if (!snapshot) return undefined
    const profile = snapshot.provider ? options.profileOf(snapshot) : options.profile
    const shared = encoder.encode(profile.settings)
    const settings = take(
      exports,
      withBytes(exports, [shared], (pointers) =>
        exports.zt_settings(handle, node, pointers[0]!, shared.length),
      ),
    ).text
    const commands = settings.split('\0').filter((command) => command.length > 0)
    let top = snapshot
    while (top.parent) top = page({ limit: 1, start: top.parent })[0]!
    const { model } = snapshot
    const engine = options.open({
      agent: top.session,
      id: node,
      model,
      profile,
      session: snapshot.session,
    })
    children.set(node, { engine, model, provider: profile.provider.id })
    const window = profile.windowOf?.(model) ?? 0
    if (window > 0)
      commands.push(JSON.stringify({ type: 'settings', context_window_tokens: window }))
    const price = profile.priceOf?.(model)
    if (price) commands.push(JSON.stringify({ type: 'settings', price }))
    for (const command of commands) {
      const status = engine.command(JSON.parse(command) as Engine.Command)
      if (status !== 'ok') {
        fail(node, `the host cannot open the agent's session: ${status}`)
        return undefined
      }
    }
    const resume = restored.get(node)
    if (!resume) return engine
    restored.delete(node)
    // A restored child resumes from its journal, and a turn the stop cut off goes on, its
    // `run.started` emitted before the command returns. One with no journal yet starts its task
    // again.
    const { entries, seq, unended } = resume
    if (entries.length || seq) {
      const status = engine.command({ type: 'resume', crashes: options.crashes, entries, seq })
      if (status !== 'ok') {
        fail(node, `the host cannot resume the agent's session: ${status}`)
        return undefined
      }
    }
    // The log ends a finished turn before the child does anything else (J17). A run that goes on,
    // or that the journal never held, has no end, and the engine refuses.
    if (unended) {
      const { model, requestId } = unended
      const status = engine.command({ model, request_id: requestId, type: 'report' })
      if (status !== 'ok' && !busy.has(node)) options.lost(node)
    }
    if (entries.length === 0) exports.zt_retask(handle, node)
    else if (!busy.has(node)) exports.zt_resumed(handle, node)
    return engine
  }

  /** Mail from `zt_restore` already holds a drive or a place in the queue, even for a sleeper. */
  function restore(saved: NonNullable<open.Options['restore']>) {
    const rows = saved.rows.map((row) => encoder.encode(row))
    const journals: Uint8Array[] = []
    for (const [node, entries] of saved.journals)
      for (const entry of entries) {
        const bytes = fromBase64(entry)
        const record = new Uint8Array(4 + bytes.length)
        new DataView(record.buffer).setUint32(0, node, true)
        record.set(bytes, 4)
        journals.push(record)
      }
    const blobs = [frame(rows), frame(journals)]
    const code = withBytes(exports, blobs, (pointers) =>
      exports.zt_restore(handle, pointers[0]!, blobs[0]!.length, pointers[1]!, blobs[1]!.length),
    )
    if (code !== 0)
      throw new Errors.BaseError(
        code === 1 ? 'The saved agent tree is corrupt.' : 'The agent tree ran out of memory.',
      )
    for (const node of nodes())
      if (node.id !== 0 && node.status !== 'closed') {
        if (options.idle(node.id)) {
          sleeping.add(node.id)
          continue
        }
        const entries = saved.journals.get(node.id) ?? []
        const unended = saved.unended.get(node.id)
        restored.set(node.id, { entries, seq: saved.seq.get(node.id) ?? 0, unended })
        admit(node.id)
      }
  }

  /** The child's session cannot go on: its turn fails, its parent hears of it, and it stops. */
  function fail(node: number, text: string) {
    const bytes = encoder.encode(text)
    withBytes(exports, [bytes], (pointers) =>
      exports.zt_fail(handle, node, pointers[0]!, bytes.length),
    )
    stop(node)
  }

  /** Mail stays in the tree until the old engine drains or the new journal arrives. */
  function transition(node: number, task: Promise<void>) {
    const done = task
      .catch((error: unknown) => {
        draining = true
        options.loadFailed(error)
      })
      .finally(() => {
        transitions.delete(node)
        if (!draining && !closed && driving.has(node)) schedule(node)
        changed()
      })
    transitions.set(node, done)
  }

  function serve(node: number) {
    if (draining || transitions.has(node) || stopped.has(node)) return
    if (sleeping.delete(node)) {
      transition(
        node,
        options.load(node).then((resume) => {
          // A virgin conversation opens on its first mail, without a task to replay.
          if (!closed && !stopped.has(node) && resume.entries.length) restored.set(node, resume)
        }),
      )
      return
    }
    const engine = engineOf(node)
    if (!engine) return
    const mail = take(exports, exports.zt_serve(handle, node, busy.has(node) ? 0 : 1))
    if (mail.kind === 1) engine.command({ type: 'cancel' })
    const commands = mail.text.split('\0').filter((command) => command.length > 0)
    if (node !== 0 && commands.length > 0 && !busy.has(node)) starting.add(node)
    for (const command of commands) {
      const input = JSON.parse(command) as Engine.Command
      const status = engine.command(input)
      if (status === 'ok' || node === 0 || typeof input.request_id !== 'string') continue
      if (!busy.has(node)) starting.delete(node)
      options.rejected({ node, request: input.request_id, status })
    }
    // A child with no turn to run and no mail left gives its drive to the next.
    if (node !== 0 && !busy.has(node) && !starting.has(node)) yieldDrive(node)
  }

  function stop(node: number) {
    if (node === 0 || stopped.has(node)) return
    stopped.add(node)
    busy.delete(node)
    yieldDrive(node)
    children.get(node)?.engine.close()
    children.delete(node)
    if (!closed) options.stopped(node)
    changed()
  }

  function nodes(): readonly Node[] {
    return JSON.parse(take(exports, exports.zt_snapshot(handle)).text) as readonly Node[]
  }

  function page(options: Page): readonly Node[] {
    const { depth = 255, limit = 0xffffffff, start } = options
    const result = exports.zt_page(handle, start, limit, Math.min(depth, 255))
    return JSON.parse(take(exports, result).text) as readonly Node[]
  }

  const hooks: Hooks = {
    kick(node) {
      admit(node)
    },
    post(node) {
      if (closed) return false
      admit(node)
      return true
    },
    save: options.save,
    stop(node) {
      // A running child's turn ends on its cancel first, so its journal records how the turn
      // ended, as the native host's drive stops it at its next operation. The cancel runs after
      // the export that called this hook returns.
      if (closed || !busy.has(node)) return stop(node)
      closing.add(node)
      queueMicrotask(() => children.get(node)?.engine.command({ type: 'cancel' }))
    },
  }

  /** Blocks an `interrupt_agent` call (`kind` 1) until the tree lets it end. */
  async function blockingCall(
    call: { node: number; signal: AbortSignal },
    result: { kind: number; value: number },
  ): Promise<{ error: boolean; text: string }> {
    // `interrupt_agent`: until the node's turn ended or its session stopped.
    const target = result.value
    while (
      exports.zt_interrupting(handle, call.node, target) === 1 &&
      !stopped.has(target) &&
      !closed
    )
      await nextChange()
    // The child's completion can steer the caller. Commit that mail before ending the round.
    const caller = call.node === 0 ? options.root() : children.get(call.node)?.engine
    if (!(await caller?.committed()) || closed) return { error: true, text: '' }
    return {
      error: false,
      text: take(exports, exports.zt_report(handle, call.node, target)).text,
    }
  }

  /**
   * The spawn of each agent that readies a provider, by node. The agent's later calls wait for it,
   * so they keep their order, and the calls of other agents do not.
   */
  const placing = new Map<number, Promise<void>>()
  /** Where the child of `call` goes, empty for the parent's provider. */
  const placeOf = async (call: {
    name: string
    node: number
    raw: string
    signal: AbortSignal
  }) => {
    while (placing.has(call.node)) await placing.get(call.node)
    if (call.name !== 'spawn_agent' || call.signal.aborted) return ''
    const own = children.get(call.node)?.provider ?? options.profile.provider.id
    const place = options.place({ own, raw: call.raw })
    if (typeof place === 'string') return place
    // A call that ended waits no longer, since a provider's rules may never come.
    const ready = new Promise<string>((resolve, reject) => {
      place.then(resolve, reject)
      call.signal.addEventListener('abort', () => resolve(''), { once: true })
    })
    placing.set(
      call.node,
      ready.then(
        () => {},
        () => {},
      ),
    )
    try {
      return await ready
    } finally {
      placing.delete(call.node)
    }
  }

  const tree: Host = {
    async call(call) {
      const place = await placeOf(call)
      // The wait can outlast the caller, or the call itself, which then reported another end.
      if (closed || stopped.has(call.node) || call.signal.aborted) return { error: true, text: '' }
      // The root names its model on each call, since its host may switch it between requests.
      const model = call.node === 0 ? call.model : (children.get(call.node)?.model ?? options.model)
      // The table inherits a child's own effort.
      const { effort } = options.profile
      const random = crypto.getRandomValues(new Uint8Array(16))
      const inputs = [call.name, call.raw, model, effort, call.hand ?? '', place].map((text) =>
        encoder.encode(text),
      )
      const result = take(
        exports,
        withBytes(exports, [...inputs, random], (pointers) => {
          const [name, input, m, e, hand, p, r] = pointers
          return exports.zt_call(
            handle,
            call.node,
            name!,
            inputs[0]!.length,
            input!,
            inputs[1]!.length,
            m!,
            inputs[2]!.length,
            e!,
            inputs[3]!.length,
            r!,
            hand!,
            inputs[4]!.length,
            p!,
            inputs[5]!.length,
          )
        }),
      )
      changed()
      if (result.kind === 0) return { error: result.error, text: result.text }

      // A child blocked on other nodes gives its drive up and takes it back when the wait ends,
      // without waiting for one, as the native host's `rejoin` does.
      const blocks = call.node !== 0 && driving.has(call.node)
      if (blocks) {
        blocked.add(call.node)
        drain()
      }
      try {
        return await blockingCall(call, result)
      } finally {
        if (blocks) blocked.delete(call.node)
      }
    },
    close() {
      closed = true
      // A Map iterates safely while `stop` deletes the entry it visits.
      for (const node of children.keys()) stop(node)
      changed()
      exports.zt_close(handle)
      release()
    },
    closeNode(id) {
      const code = exports.zt_close_node(handle, id)
      changed()
      return code === 0 ? undefined : refusals[code - 1]
    },
    async create(input) {
      const { completion, hand, mode, model, parentId, prompt, provider, requestId, rootModel } =
        input
      const body = JSON.stringify({
        request_id: requestId,
        prompt,
        mode,
        completion,
        model,
        provider: provider?.id,
        harness: provider?.harness,
        hand,
      })
      // The table inherits a non-root parent's settings even if its engine has no drive.
      const inputs = [body, rootModel, options.profile.effort, options.defaultHand ?? ''].map(
        (value) => encoder.encode(value),
      )
      const random = crypto.getRandomValues(new Uint8Array(16))
      const code = withBytes(exports, [...inputs, random], (pointers) => {
        const [json, m, effort, hand, r] = pointers
        // Hold the first drive until the host commits the creation receipt.
        creating = true
        try {
          return exports.zt_create_child(
            handle,
            parentId,
            json!,
            inputs[0]!.length,
            m!,
            inputs[1]!.length,
            effort!,
            inputs[2]!.length,
            r!,
            hand!,
            inputs[3]!.length,
          )
        } finally {
          creating = false
        }
      })
      if (code > 0) await options.committed()
      const node = held
      held = undefined
      if (node === code && !stopped.has(node)) admit(node)
      changed()
      return code
    },
    async retain(id) {
      const code = exports.zt_retain(handle, id)
      if (code === 0) await options.committed()
      changed()
      return code
    },
    async drain() {
      draining = true
      if (transitions.size) await Promise.all(transitions.values())
      await Promise.all([...children.values()].map((child) => child.engine.drain()))
    },
    evict() {
      for (const [node, child] of children) {
        if (!options.idle(node) || driving.has(node)) continue
        children.delete(node)
        sleeping.add(node)
        transition(
          node,
          child.engine.drain().finally(() => child.engine.close()),
        )
      }
      return transitions.size > 0
    },
    cancel(id, requestId) {
      return (
        children.get(id)?.engine.command({ type: 'cancel', request_id: requestId }) ?? 'not-queued'
      )
    },
    submit(input) {
      const completion =
        input.completion === 'host' ? undefined : encoder.encode(JSON.stringify(input.completion))
      const prompt = encoder.encode(input.prompt)
      const request = encoder.encode(input.requestId)
      const inputs = completion ? [prompt, request, completion] : [prompt, request]
      const code = withBytes(exports, inputs, (pointers) =>
        exports.zt_submit(
          handle,
          input.id,
          pointers[0]!,
          prompt.length,
          input.steer ? 1 : 0,
          pointers[1]!,
          request.length,
          pointers[2] ?? 0,
          completion?.length ?? 0,
        ),
      )
      changed()
      return code === 0 ? undefined : refusals[code - 1]
    },
    withdraw(id, requestId) {
      const request = encoder.encode(requestId)
      const removed = withBytes(exports, [request], (pointers) =>
        exports.zt_withdraw(handle, id, pointers[0]!, request.length),
      )
      changed()
      return removed === 1
    },
    message(id, prompt, steer) {
      const bytes = encoder.encode(prompt)
      const code = withBytes(exports, [bytes], (pointers) =>
        exports.zt_message(handle, id, pointers[0]!, bytes.length, steer ? 1 : 0),
      )
      changed()
      return code === 0 ? undefined : refusals[code - 1]
    },
    emit(node, json) {
      if (closed) return
      // A steer's events acknowledge it and a child message supplies report text. None ends a turn.
      const observe = steered.test(json) || (node !== 0 && assistant.test(json))
      if (!observe) {
        if (started.test(json)) busy.add(node)
        else if (ended.test(json)) busy.delete(node)
        else return
        starting.delete(node)
      }
      const bytes = encoder.encode(json)
      withBytes(exports, [bytes], (pointers) =>
        exports.zt_run(handle, node, pointers[0]!, bytes.length),
      )
      if (observe) return
      // Mail that waited for the turn to end goes now, and a closing child stops.
      if (!busy.has(node) && closing.delete(node)) stop(node)
      else if (!busy.has(node)) schedule(node)
      changed()
    },
    changed: nextChange,
    fail(node, text) {
      if (closed) return
      fail(node, text)
      changed()
    },
    page,
    quiet: () =>
      transitions.size === 0 &&
      pending.size === 0 &&
      ready.length === 0 &&
      starting.size === 0 &&
      busy.size === 0 &&
      nodes().every(
        (node) => node.id === 0 || (node.status !== 'pending' && node.status !== 'running'),
      ),
    snapshot: nodes,
  }

  return { hooks, restore, tree }
}

/** `records`, each as a little-endian u32 length and its bytes. */
function frame(records: readonly Uint8Array[]): Uint8Array {
  const out = new Uint8Array(records.reduce((sum, record) => sum + 4 + record.length, 0))
  const view = new DataView(out.buffer)
  let at = 0
  for (const record of records) {
    view.setUint32(at, record.length, true)
    out.set(record, at + 4)
    at += 4 + record.length
  }
  return out
}

function fromBase64(text: string): Uint8Array {
  const binary = atob(text)
  const bytes = new Uint8Array(binary.length)
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i)
  return bytes
}
