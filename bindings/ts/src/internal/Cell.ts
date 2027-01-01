/**
 * Drives Zembed manual cells from the brain, in its own sandbox or in a hand's ({@link remote}).
 * The engine owns timers and external calls.
 * `bindings/zig/sdk/sandbox.zig` writes the same reports and reads the same journal fields.
 * @module
 */
import type { Answer as Recorded, Call, Cell, Files, Json, Output, Runtime } from 'zembed/lite'

/** The brain's sandbox: JavaScript, files, the shell, and Python. */
export type Sandbox = Runtime.Runtime<'fs' | 'js' | 'py' | 'sh'>

/** The read-only mount whose edits a delegated command starts from (`bindings/zig/sdk/sandbox.zig`). */
const mount = '/workspace'

type Seed = Readonly<Record<string, string | Uint8Array>>

type Tree = {
  bytes: Map<string, Uint8Array>
  children: Map<string, Map<string, 'directory' | 'file'>>
}

/**
 * The seeded files by path below `mount`, and each directory's entries, or the first path that
 * is not a file under `mount`: outside it, with an empty, `.` or `..` part, or a directory of
 * another seeded file.
 */
function tree(files: Seed): Tree | string {
  const encoder = new TextEncoder()
  const bytes = new Map<string, Uint8Array>()
  const children: Tree['children'] = new Map([['/', new Map()]])
  for (const path of ordered(Object.keys(files))) {
    const value = files[path]!
    const parts = path.split('/').slice(2)
    const bad = parts.some((part) => part === '' || part === '.' || part === '..')
    if (!path.startsWith(`${mount}/`) || bad) return path
    bytes.set(`/${parts.join('/')}`, typeof value === 'string' ? encoder.encode(value) : value)
    for (let i = 0; i < parts.length; i++) {
      const parent = `/${parts.slice(0, i).join('/')}`
      const kind = i === parts.length - 1 ? 'file' : 'directory'
      const entries = children.get(parent) ?? new Map<string, 'directory' | 'file'>()
      children.set(parent, entries)
      if (entries.get(parts[i]!) === (kind === 'file' ? 'directory' : 'file')) return path
      entries.set(parts[i]!, kind)
    }
  }
  return { bytes, children }
}

/** Paths in the byte order of their UTF-8, as the Zig and Swift hosts sort them. */
function ordered(paths: readonly string[]): string[] {
  const encoder = new TextEncoder()
  const keyed = paths.map((path) => ({ key: encoder.encode(path), path }))
  keyed.sort((a, b) => {
    for (let i = 0; i < Math.min(a.key.length, b.key.length); i++)
      if (a.key[i] !== b.key[i]) return a.key[i]! - b.key[i]!
    return a.key.length - b.key.length
  })
  return keyed.map((entry) => entry.path)
}

/** The first seeded path the sandbox cannot hold, which `Session.create` refuses. */
export function refused(files: Seed = {}): string | undefined {
  const seeded = tree(files)
  return typeof seeded === 'string' ? seeded : undefined
}

/**
 * A read-only backend under `mount` that serves the seeded files, so every edit lives in the
 * overlay, which a checkpoint keeps, and a delegated command receives only the edits. Its
 * revision is "0" without files, else the SHA-256 of each path, its length, and its bytes in
 * path order, as `bindings/zig/sdk/sandbox.zig` computes it. Each mtime is 0 so a replay lists the same.
 */
async function backend(files: Seed = {}) {
  const seeded = tree(files)
  if (typeof seeded === 'string') throw new Error(`seeded path ${seeded}`)
  const { bytes, children } = seeded
  const missing = (path: string) => Object.assign(new Error(path), { code: 'ENOENT' })
  return {
    list: (path: string) => {
      const entries = children.get(path)
      if (!entries) throw missing(path)
      return [...entries].map(([name, type]) => ({ name, type }))
    },
    read: (path: string): Uint8Array => {
      const data = bytes.get(path)
      if (!data) throw missing(path)
      return data
    },
    stat: (path: string) => {
      const data = bytes.get(path)
      if (data) return { mtimeMs: 0, size: data.length, type: 'file' as const }
      if (children.has(path)) return { mtimeMs: 0, size: 0, type: 'directory' as const }
      throw missing(path)
    },
    version: bytes.size === 0 ? '0' : await revision(bytes),
  }
}

/** The SHA-256 in hex of each path, a zero byte, its length in decimal, a zero byte, its bytes. */
async function revision(files: ReadonlyMap<string, Uint8Array>): Promise<string> {
  const encoder = new TextEncoder()
  const parts = ordered([...files.keys()]).flatMap((path) => {
    const data = files.get(path)!
    return [encoder.encode(`${mount}${path}`), encoder.encode(`\0${data.length}\0`), data]
  })
  const all = new Uint8Array(parts.reduce((sum, part) => sum + part.length, 0))
  parts.reduce((at, part) => (all.set(part, at), at + part.length), 0)
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', all))
  return [...digest].map((byte) => byte.toString(16).padStart(2, '0')).join('')
}

/** The sandbox's files, image, and the limits of each cell, from `sandbox()`. */
export type Limits = {
  /** The files `/workspace` starts with, by absolute path. */
  files?: Readonly<Record<string, string | Uint8Array>> | undefined
  /** The runtime image every cell restores, or undefined for Zembed's own. */
  image?: Uint8Array | undefined
  /** Interrupt checks a cell may take, or 0 for the sandbox ceiling. */
  interruptChecks: number
  /** The most bytes a cell's heap may hold. */
  memoryBytes: number
  /** Zembed's compiled module with the shell and Python, or undefined to read the file. */
  module?: WebAssembly.Module | undefined
}

/** One engine operation on a cell in the sandbox of a hand. */
export type Step = {
  /** Checks the owner's lease before each request goes to the hand. */
  dispatch?: (() => Promise<boolean>) | undefined
  /** The limits of the sandbox that the hand opens. */
  limits: Pick<Limits, 'interruptChecks' | 'memoryBytes'>
  op: bigint
  payload: string
  sessionId: string
  signal: AbortSignal
}

/** The cells of one engine. */
export type Cells = {
  /** The cells run elsewhere, so no other operation of the engine waits for one. */
  beside?: true | undefined
  /** Drops the cell whose last operation was `op`. */
  cancel(op: bigint): void
  /** Drops every cell. */
  close(): void
  /** Answers one engine operation. */
  perform(op: bigint, payload: string): Answer | Promise<Answer>
}

/** A cell operation's answer. */
export type Answer = {
  /** The JSON report and optional base64 checkpoint. */
  report: string
  /** Waiting, finished, or failed. */
  status: number
}

type Request = {
  answers?: readonly ReportAnswer[]
  call?: number
  context?: string
  deterministic?: Started
  failed?: boolean
  slot: string
  snapshot?: boolean
  source?: string
  thaw?: string
  value?: Json
}

type Started = { run_id?: string; seed: number; started_at: number }

const diverged = 'the cell did not replay: it made other calls than the journal holds'

type Running = {
  cell: Cell
  op: bigint
  reported: number
  started?: Started
}

type ReportAnswer = {
  clock?: [number, number][]
  id: number
  input?: Json
  message?: string
  now?: number
  omitted?: true
  timer?: number
  tool?: string
  value?: Json
}

type Report = {
  calls: ReturnType<typeof call>[]
  cleared: number[]
  error?: string
  output: ReturnType<typeof output>[]
  stores: { key: string; value: string }[]
  yield?: true
}

/** Loads Zembed only for Code Mode. External calls must return to the brain before dispatch. */
export async function create(limits: Limits): Promise<Sandbox> {
  const [lite, tools, files] = await Promise.all([
    import('zembed/lite'),
    import('zembed/tools'),
    backend(limits.files),
  ])
  // A zero budget takes the ceiling. The first 10,000 fuel precede the first check.
  const maxFuel = 10_000_000_000
  const fuel =
    limits.interruptChecks > 0 ? Math.min(10_000 * (limits.interruptChecks + 1), maxFuel) : maxFuel
  const javascript = {
    ...(limits.image ? { image: limits.image } : {}),
    ...(limits.module ? { module: limits.module } : {}),
    typescript: false,
  }
  // A precompiled module selects no file, so it must carry the shell and Python itself.
  return lite.Runtime.create({
    cwd: mount,
    limits: { fuel, memoryBytes: limits.memoryBytes },
    tools: [
      tools.javascript(javascript),
      tools.fs({ mounts: { [mount]: files } }),
      tools.sh(),
      tools.python(),
    ],
  })
}

/** Keeps the seeded start and each pass's answers in settlement order, outside the checkpoint. */
function answers(running: Running) {
  const started = running.started
  delete running.started
  const items = running.cell.takeAnswers().map((answer) => {
    type Clock = Extract<Recorded, { call: { type: 'clock' } }>
    if (answer.call.type === 'clock') return { clock: (answer as Clock).value }
    const item = answer as Exclude<Recorded, Clock>
    const { id } = item.call
    const request =
      item.call.type === 'timer'
        ? { timer: item.call.delayMs }
        : { tool: item.call.name, input: item.call.input, omitted: item.call.omitted }
    const settled = 'message' in item ? { message: item.message } : { value: item.value }
    return { id, ...request, ...settled, now: item.now }
  })
  return { deterministic: started, answers: items }
}

function answered(item: ReportAnswer): Recorded {
  if (item.clock) return { call: { type: 'clock' }, value: item.clock }
  const call: Call =
    item.timer === undefined
      ? {
          id: item.id,
          input: item.input ?? null,
          name: item.tool ?? '',
          ...(item.omitted ? { omitted: true as const } : {}),
          type: 'tool',
        }
      : { delayMs: item.timer, id: item.id, type: 'timer' }
  return {
    call,
    ...(item.message === undefined ? { value: item.value ?? null } : { message: item.message }),
    ...(item.now === undefined ? {} : { now: item.now }),
  }
}

/** A checkpoint includes prior output. ZC01 keeps its read position beside the opaque bytes. */
async function checkpoint(running: Running) {
  try {
    const saved = await running.cell.checkpoint()
    if (saved.length + 8 > 8 << 20) return ''
    const bytes = new Uint8Array(8 + saved.length)
    bytes.set([90, 67, 48, 49])
    new DataView(bytes.buffer).setUint32(4, running.reported, true)
    bytes.set(saved, 8)
    let binary = ''
    for (let at = 0; at < bytes.length; at += 32768)
      binary += String.fromCharCode(...bytes.subarray(at, at + 32768))
    return `\n${btoa(binary)}`
  } catch (error) {
    const code = (error as { code?: unknown }).code
    if (code === 'restore' || code === 'limit') return ''
    throw error
  }
}

function start(box: Sandbox, request: Request): Omit<Running, 'op'> {
  if (request.thaw !== undefined) {
    try {
      const binary = atob(request.thaw)
      const bytes = Uint8Array.from(binary, (c) => c.charCodeAt(0))
      if (!binary.startsWith('ZC01'))
        return { cell: box.js.restore({ snapshot: bytes }), reported: 0 }
      return {
        cell: box.js.restore({ checkpoint: bytes.subarray(8) }),
        reported: new DataView(bytes.buffer).getUint32(4, true),
      }
    } catch (error) {
      if (request.source === undefined) throw error
      const code = (error as { code?: unknown }).code
      if (code !== 'incompatible' && code !== 'restore' && code !== 'stale-snapshot') throw error
    }
  }
  // Even a cut before the first answer must not draw a new operation ID.
  if (request.answers && !request.deterministic?.run_id) throw new Error(diverged)
  const started = (() => {
    if (!request.snapshot) return undefined
    if (request.deterministic) return request.deterministic
    const words = crypto.getRandomValues(new Uint32Array(2))
    return {
      seed: (words[0]! >>> 11) * 2 ** 32 + words[1]! || 1,
      started_at: Date.now(),
      run_id: crypto.randomUUID(),
    }
  })()
  const context = JSON.parse(request.context ?? '{"stored":[],"room":1048576}') as {
    all_tools?: Json
    room: number
    stored: { key: string; value: string }[]
  }
  const cell = box.js.spawn(request.source!, {
    ...(context.all_tools === undefined ? {} : { allTools: context.all_tools }),
    ...(request.answers ? { answers: request.answers.map(answered) } : {}),
    ...(started ? { deterministic: { seed: started.seed, startedAt: started.started_at } } : {}),
    ...(started?.run_id ? { id: started.run_id } : {}),
    storageBytes: context.room,
    stored: Object.fromEntries(
      context.stored.map((entry) => [entry.key, JSON.parse(entry.value) as Json]),
    ),
    timers: 'manual',
  })
  if (request.deterministic) cell.takeAnswers()
  return { cell, reported: 0, ...(started && !request.deterministic ? { started } : {}) }
}

/** A pass reports only new events. A restored wait reports every pending call exactly once. */
async function pass(box: Sandbox, running: Running, request: Request): Promise<Answer> {
  const report: Report = { calls: [], cleared: [], output: [], stores: [] }
  const state = await running.cell.next()
  if (!state) {
    const result = running.cell.result
    for (const item of result?.output.slice(running.reported) ?? [])
      if (item.type !== 'audio') report.output.push(output(item))
    for (const [key, value] of Object.entries(result?.stored ?? {}))
      report.stores.push({ key, value: JSON.stringify(value) })
    if (result?.status === 'ok') return { report: JSON.stringify(report), status: 1 }
    report.error = (() => {
      if (result?.status === 'failed') return result.error.stack ?? result.error.message
      if (result?.status === 'limited')
        return result.limit === 'memoryBytes'
          ? 'out of memory'
          : 'the cell ran past its step budget'
      if (result?.status === 'denied') return `${result.tool ?? 'a tool'} is not granted`
      return result?.status ?? 'closed'
    })()
    return { report: JSON.stringify(report), status: 2 }
  }
  const thawed = request.thaw !== undefined || request.deterministic !== undefined
  const pending = new Set(state.pending.map((item) => item.id))
  // Every delegated call of one pass starts from the files as they stand now.
  const base = state.pending.some(delegated) ? await writeBase(box) : undefined
  for (const event of state.events) {
    if (event.type === 'audio') running.reported++
    else if (event.type === 'text' || event.type === 'image') {
      report.output.push(output(event))
      running.reported++
    } else if (event.type === 'store')
      report.stores.push({ key: event.key, value: JSON.stringify(event.value) })
    else if (event.type === 'timer-cleared') report.cleared.push(event.id)
    else if (event.type === 'yield') report.yield = true
    else if ((event.type === 'tool' || event.type === 'timer') && pending.has(event.id) && !thawed)
      report.calls.push(call(event, base))
  }
  if (thawed) report.calls = state.pending.map((item) => call(item, base))
  if (!request.snapshot) return { report: JSON.stringify(report), status: 0 }
  const text = JSON.stringify({ ...report, ...answers(running) })
  return { report: text + (await checkpoint(running)), status: 0 }
}

/**
 * One engine's cells in the sandbox of a hand. `drop` ends the cell that an operation last drove,
 * or without one every cell of the session. `close` may come after each turn: it interrupts the
 * operations that run and drops what the hand holds, and later operations open new cells.
 */
export function remote(options: {
  drop: (op?: bigint) => void
  step: (step: Pick<Step, 'op' | 'payload' | 'signal'>) => Promise<Answer>
}): Cells {
  // The operation that last drove each live cell, by the cell's slot.
  const live = new Map<string, bigint>()
  const running = new Map<bigint, AbortController>()
  // An operation reached the hand since the last `close`.
  let used = false
  return {
    beside: true,
    cancel(op) {
      // The engine cancels calls and streams here too.
      const slot = [...live].find((entry) => entry[1] === op)?.[0]
      if (slot === undefined) return
      live.delete(slot)
      running.get(op)?.abort()
      options.drop(op)
    },
    close() {
      if (!used) return
      used = false
      live.clear()
      for (const step of running.values()) step.abort()
      options.drop()
    },
    async perform(op, payload) {
      const { slot } = JSON.parse(payload) as Request
      const controller = new AbortController()
      used = true
      live.set(slot, op)
      running.set(op, controller)
      const answer = await options.step({ op, payload, signal: controller.signal })
      running.delete(op)
      if (answer.status !== 0 && live.get(slot) === op) live.delete(slot)
      return answer
    },
  }
}

/** Opens one engine's cells in a JavaScript-only sandbox. */
export function sandbox(box: Sandbox): Cells {
  const cells = new Map<string, Running>()

  function drop(id: string) {
    const running = cells.get(id)
    if (!running) return
    cells.delete(id)
    running.cell.close()
  }

  return {
    cancel(op) {
      for (const [id, running] of cells) if (running.op === op) return drop(id)
    },
    close() {
      for (const id of cells.keys()) drop(id)
    },
    async perform(op, payload) {
      const request = JSON.parse(payload) as Request
      const id = request.slot
      const fresh = request.thaw !== undefined || request.source !== undefined
      try {
        if (fresh) {
          drop(id)
          cells.set(id, { op, ...start(box, request) })
        }
        const running = cells.get(id)
        if (!running) return { report: '{"error":"the cell is not running"}', status: 2 }
        running.op = op
        if (!fresh) {
          const now = request.snapshot ? { now: Date.now() } : {}
          const value = request.value ?? null
          if (request.failed)
            running.cell.reject({
              id: request.call ?? 0,
              message: typeof value === 'string' ? value : JSON.stringify(value),
              ...now,
            })
          else {
            const id = request.call ?? 0
            // A delegated command's changes land before the cell reads its result.
            const landed = running.cell.state.pending.some(
              (item) => item.id === id && delegated(item),
            )
              ? await land(box, value)
              : { value }
            if ('message' in landed) running.cell.reject({ id, message: landed.message, ...now })
            else running.cell.resolve({ id, value: landed.value, ...now })
          }
        }
        const result = await pass(box, running, request)
        if (result.status !== 0 && cells.get(id) === running) drop(id)
        return result
      } catch (error) {
        if (cells.get(id)?.op === op) drop(id)
        const message = error instanceof Error ? error.message : String(error)
        const code = (error as { code?: unknown }).code
        return {
          report: JSON.stringify({ error: code === 'diverged' ? diverged : message }),
          status: 2,
        }
      }
    },
  }
}

function call(item: Call, base: string | undefined) {
  if (item.type === 'timer')
    return { id: item.id, input: String(item.delayMs), timer: true, tool: 'setTimeout' }
  const input = JSON.stringify(item.input)
  return {
    id: item.id,
    input:
      base !== undefined && delegated(item)
        ? `${input.slice(0, -1)},"base":${base},"mount":"${mount}"}`
        : input,
    omitted: item.omitted,
    operation_id: item.operationId,
    tool: item.name,
  }
}

function output(item: Exclude<Output, { type: 'audio' }>) {
  if (item.type === 'image') return { detail: item.detail, image_url: item.dataUrl }
  return { text: item.text }
}

/**
 * Whether the sandbox delegates the call to a workspace (`src/workspace/delegate`). Zembed
 * yields `py.command` only for a script `py.spawn` starts, so a cell sends only `sh.command`.
 */
function delegated(item: Call) {
  return item.type === 'tool' && item.name === 'sh.command'
}

/** Changes as they travel, each file's bytes in base64, as `bindings/zig/sdk/sandbox.zig` writes them. */
type Wire = {
  deleted?: readonly string[]
  directories?: readonly string[]
  files?: readonly { data: string; mode?: number; path: string }[]
  links?: readonly { path: string; target: string }[]
  modes?: readonly { mode: number; path: string }[]
  moved?: readonly { from: string; to: string }[]
  version?: string
}

/** The mount's edits as the wire writes them, byte for byte as the Zig host does. */
async function writeBase(box: Sandbox) {
  const changes = await box.fs.changes(mount)
  const modes = changes.modes ?? {}
  const files = Object.keys(changes.files)
    .sort()
    .map((path) => ({ path, data: base64(changes.files[path]!), mode: modes[path] ?? 0o644 }))
  return JSON.stringify({
    files,
    directories: changes.directories,
    deleted: changes.deleted,
    links: Object.entries(changes.links ?? {}).map(([path, target]) => ({ path, target })),
    modes: Object.entries(modes)
      .filter(([path]) => changes.files[path] === undefined)
      .map(([path, mode]) => ({ path, mode })),
    moved: Object.entries(changes.moved ?? {}).map(([to, from]) => ({ from, to })),
    ...(changes.version === undefined ? {} : { version: changes.version }),
  })
}

/** Zembed's changes from their wire form. */
function readWire(wire: Wire = {}): Partial<Files.Changes> {
  const modes: Record<string, number> = {}
  for (const file of wire.files ?? [])
    if ((file.mode ?? 0o644) !== 0o644) modes[file.path] = file.mode!
  for (const entry of wire.modes ?? []) modes[entry.path] = entry.mode
  return {
    deleted: wire.deleted ?? [],
    directories: wire.directories ?? [],
    files: Object.fromEntries((wire.files ?? []).map((file) => [file.path, unbase64(file.data)])),
    links: Object.fromEntries((wire.links ?? []).map((link) => [link.path, link.target])),
    modes,
    moved: Object.fromEntries((wire.moved ?? []).map((move) => [move.to, move.from])),
    ...(wire.version === undefined ? {} : { version: wire.version }),
  }
}

/**
 * Applies a delegated command's changes against the base it started from, all or none, and
 * returns the cell's answer, as `land` in `bindings/zig/sdk/sandbox.zig` does.
 */
async function land(box: Sandbox, value: Json): Promise<{ message: string } | { value: Json }> {
  type Reply = { base?: Wire; changes?: Wire; status?: number; stderr?: string; stdout?: string }
  const reply = (() => {
    if (typeof value !== 'string') return value as Reply | null
    try {
      return JSON.parse(value) as Reply
    } catch {
      return null
    }
  })()
  if (!reply || typeof reply !== 'object')
    return { message: "the delegated command's reply holds no changes" }
  const applied = await box.fs
    .apply(mount, readWire(reply.changes), { base: readWire(reply.base) })
    .catch((error: unknown) => ({ error }))
  if ('error' in applied) {
    const code = (applied.error as { code?: unknown }).code
    return { message: `the delegated command's changes did not apply: ${String(code)}` }
  }
  if (applied.status === 'conflict') {
    const paths = applied.paths.join(', ') || "the mount's revision"
    return {
      message: `the sandbox changed ${paths} after the command started, so none of its changes applied`,
    }
  }
  return {
    value: { status: reply.status ?? 0, stdout: reply.stdout ?? '', stderr: reply.stderr ?? '' },
  }
}

function base64(bytes: Uint8Array) {
  let binary = ''
  for (let at = 0; at < bytes.length; at += 32768)
    binary += String.fromCharCode(...bytes.subarray(at, at + 32768))
  return btoa(binary)
}

function unbase64(text: string) {
  return Uint8Array.from(atob(text), (c) => c.charCodeAt(0))
}
