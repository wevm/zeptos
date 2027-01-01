/**
 * The bridge to the wasm engine: one module instance per client, one engine per session. The
 * engine asks for operations through `env.zeptos_host_op` and publishes events through
 * `env.zeptos_host_emit`. Both only queue work here and never call back into the engine, as the ABI
 * requires (`src/capi/engine.c`). The layout constants mirror `src/abi.golden`.
 *
 * Background notices reach the engine as `notice` commands at two merge points, as
 * `bindings/zig/host/drive.zig` places them: before each tool answer, and at a hold,
 * which waits until a notice was pushed or nothing of the session is busy. When a run ends,
 * completed, failed, or cancelled, and when the engine closes, the host reaps its background work.
 *
 * A `wait`, a delay before a model call's next attempt or a Code Mode observer's yield, is a timer
 * that runs beside other operations, which a `cancel` of it clears, and then the engine gets no
 * answer. Each answer carries the host's monotonic clock in milliseconds, and a 0 ms one is
 * answered before the operations queued after it run, so it stamps the start of a cell call. A
 * failed response reports its retry headers with its status, and a read that times out reports
 * status 2, so the engine classifies the failure (`src/core/retry`). A request that failed for
 * want of a network (`Network.ts`) reports status 3. An HTTP-date `retry-after` reaches the engine
 * as `retry-after-ms`, since the engine reads no clock. Each attempt of a model call ends by
 * `deadlines.attemptMs`, however often its stream sends bytes (`specs/003-retry` R10). A throttled
 * answer with a Retry-After holds the provider's later requests in `limiter`, which the sessions of
 * one provider share.
 *
 * At most `maxRunning` tool calls run at once, as `max_running` in `bindings/zig/host/drive.zig`, and a
 * batch's later calls start as earlier ones end. A tool call past `deadlines.toolMs` is aborted
 * and answered as an error, and a permit past `deadlines.permitMs` is denied, so a hung tool or
 * permit cannot hold a turn open. A tool in `waits` has no deadline, and only a cancel aborts it.
 *
 * A `store` goes to the host's `store` with every other `store` queued at that moment, and each
 * is answered in order once it settles, as `bindings/zig/host/drive.zig` batches them for one sync.
 *
 * A `cell` goes to the host's `cells`, which runs it at once (`Cell.ts`), and a `cancel` of it
 * drops the cell. Each report gets `now`, the clock `wait` answers carry (`specs/007-cells`). A
 * cell's nested calls are `tool` operations, which run as any other.
 * @module
 */
import * as Errors from '../Errors.js'
import type * as Provider from '../Provider.js'
import type * as Transport from '../Transport.js'
import type * as Cell from './Cell.js'
import * as Network from './Network.js'

/** A compiled module's instance, which opens engines. */
export type Module = {
  /** Opens an engine that performs its operations with `host`. */
  open(host: Host): Engine
}

/** One engine. */
export type Engine = {
  /** Closes the engine, aborting its tool calls and model requests. */
  close(): void
  /** Waits for the journal records emitted so far, including a queued request's admission. */
  committed(): Promise<boolean>
  /**
   * Performs the journal records the engine asked to store, and the records their answers lead
   * to, and no other operation. A read that waits stops waiting, unanswered. A dispose drains
   * before it closes, so a cancel holds.
   */
  drain(): Promise<void>
  /** Sends a JSON command and runs the engine until it waits for the host. */
  command(command: Command): Status
}

/** A JSON command, as `src/engine` reads it, in its wire field order. */
export type Command = Readonly<Record<string, unknown>> & {
  type:
    | 'cancel'
    | 'compact'
    | 'hooks'
    | 'move'
    | 'notice'
    | 'replace'
    | 'report'
    | 'resume'
    | 'send'
    | 'settings'
    | 'steer'
    | 'switch'
    | 'yield'
}

/** What a host does for an engine. */
export type Host = {
  /** Runs one tool call. */
  call(
    call: Call & { signal: AbortSignal },
  ): Promise<{ ack?: () => void; error: boolean; text: string }>
  /** Runs Code Mode cells. Absent, every cell fails. */
  cells?: Cell.Cells | undefined
  /**
   * How long a model request may wait for its response head, its body between two reads, and the
   * whole attempt, in milliseconds. A missed deadline completes the operation with status 2, a
   * timeout. A tool call past `toolMs` is aborted and fails, and a permit past `permitMs` is
   * denied.
   */
  deadlines: {
    attemptMs: number
    firstByteMs: number
    permitMs: number
    stallMs: number
    toolMs: number
  }
  /** Receives one event as the engine wrote it, after the engine returned. */
  emit(json: string): void
  /**
   * Receives what an operation threw, such as a host callback's error. The operation stays
   * unanswered, so the host closes the engine.
   */
  fail(error: unknown): void
  /**
   * Runs the hooks of one hook operation, Claude Code's hook input as JSON, and returns their
   * outputs as a JSON array. Absent, every hook operation adds nothing.
   */
  hook?: ((payload: string, signal: AbortSignal) => Promise<string>) | undefined
  /**
   * Resolves `true` once `notices` has one, and `false` once no background work is busy or
   * `signal` aborts. Absent, the host runs no background work.
   */
  idle?: ((signal: AbortSignal) => Promise<boolean>) | undefined
  /** The bounds of the engine, `Limits` in `src/abi.golden`. Absent, the defaults. */
  limits?: { modelCalls: number } | undefined
  /** Holds the provider's requests after a throttled answer. Absent, nothing holds them. */
  limiter?: Provider.Limiter | undefined
  /** The notices of background work that ended or stalled, each once. */
  notices?: (() => readonly string[]) | undefined
  /**
   * Answers a permit. Returns nothing to allow the call, or the reason it is denied. `signal`
   * aborts once the engine stops waiting, or at `deadlines.permitMs`.
   */
  permit(call: Call & { signal: AbortSignal }): Promise<string | undefined>
  /** Where model requests go. */
  provider: Provider.Provider
  /** Stops background work that still runs, without notices. */
  reap?: (() => void) | undefined
  /** Selects the turn's hand before the engine writes the prompt. */
  selectHand?: (id: string, signal: AbortSignal) => Promise<{ workdir: string } | undefined>
  /** The session the engine serves. */
  session: string
  /**
   * Appends journal records, each a record and its payload as the engine wrote it, in order, and
   * settles once they are durable. Absent, every `store` fails.
   */
  store?: ((records: readonly Uint8Array[]) => Promise<void>) | undefined
  /** The tools whose calls last until their work ends, past `deadlines.toolMs`. */
  waits?: ReadonlySet<string> | undefined
}

/** A tool call or permit, as the engine writes it. */
export type Call = {
  /** A Code Mode `exec` or `wait` the session's hand runs as a cell (`cell_flag`). */
  cell: boolean
  /** The model's id for the call. */
  id: string
  /** The parsed input. */
  input: unknown
  /** The tool's name. */
  name: string
  /** Zembed's operation ID for a nested call. */
  operation_id?: string
  /** The input JSON exactly as the model sent it, for tools that validate its bytes. */
  raw: string
}

/** The result of a command: `ok`, or the engine's status, in kebab-case. */
export type Status = (typeof statuses)[keyof typeof statuses]

/** `zeptos_status` from `src/abi.golden`. */
const statuses = {
  0: 'ok',
  [-1]: 'out-of-memory',
  [-2]: 'invalid-command',
  [-3]: 'busy',
  [-4]: 'no-run',
  [-5]: 'unknown-operation',
  [-6]: 'invalid-argument',
  [-7]: 'queue-full',
  [-8]: 'not-queued',
  [-9]: 'not-running',
  [-10]: 'conflict',
  [-11]: 'corrupt',
  [-12]: 'limit-exceeded',
  [-13]: 'unsupported',
} as const

/** `Limits` from `src/abi.golden`: each field's offset and default. */
const limits = {
  event_bytes: [0, 65536],
  model_calls: [32, 500],
  queue: [28, 16],
  read_bytes: [4, 16384],
  reply_bytes: [12, 1048576],
  request_bytes: [16, 33554432],
  result_bytes: [24, 8388608],
  scratch_bytes: [8, 65536],
  size: [36, 0],
  tool_calls: [20, 64],
} as const

/** The most tool calls an engine runs at once, `max_running` in `bindings/zig/host/drive.zig`. */
const maxRunning = 16

/** `OpHeader` from `src/abi.golden`. */
const header = { flags: 30, id: 0, kind: 28, limit: 36, size: 40, stream: 16 } as const

/** `OpKind` from `src/abi.golden`. */
const opKind = {
  cancel: 6,
  cell: 10,
  close: 3,
  fetch: 1,
  hold: 7,
  hook: 11,
  permit: 5,
  read: 2,
  selectHand: 12,
  store: 9,
  tool: 4,
  wait: 8,
} as const

/** The response headers `OpKind.fetch` reports with an error status, in the engine's order. */
const retryHeaders = ['x-should-retry', 'retry-after-ms', 'retry-after'] as const

type Exports = {
  memory: WebAssembly.Memory
  zeptos_allocate(engine: number, len: number): number
  zeptos_close(engine: number): void
  zeptos_command(engine: number, ptr: number, len: number): number
  zeptos_complete(engine: number, id: bigint, status: number, ptr: number, len: number): number
  zeptos_open(limits: number, host: number): number
  zeptos_poll(engine: number): number
}

/** The two imports of one engine. */
type Imports = {
  emit(ptr: number, len: number): void
  op(at: number, payload: number, len: number): void
}

type Op = {
  flags: number
  id: bigint
  kind: number
  limit: number
  payload: Uint8Array<ArrayBuffer>
  /** The operation's place in the order the engine emitted operations. */
  seq: number
  stream: bigint
}

/**
 * The flags of a `tool` operation the session's hand runs as a cell (`cell_flag` in
 * `src/engine`).
 */
const cellFlag = 2

/** An event the engine writes when a run ends. `type` precedes `payload` in the wire order. */
const ended = /^\{[^{]*"type":"run\.(?:completed|failed)"/

/**
 * An open response body, with bytes read past the engine's limit, and when its attempt's deadline
 * passes on the monotonic clock.
 */
type Stream = {
  deadline: number
  reader: ReadableStreamDefaultReader<Uint8Array>
  rest: Uint8Array | undefined
}

/**
 * The globals the loader reads and compiles the shipped file with, which Node, Deno and Bun have.
 * Reading `node:fs` from `process` keeps Node built-ins out of a bundle that passes its own module.
 */
type Globals = {
  process?:
    | {
        getBuiltinModule?(id: 'node:fs'): {
          readFileSync(path: URL): Uint8Array<ArrayBuffer>
        }
      }
    | undefined
}

/** What `bounded` settles with when its deadline passes first. */
const timedOut = Symbol('timedOut')
/** What `bounded` settles with when something else aborts its controller first. */
const aborted = Symbol('aborted')

/**
 * The retry headers of a failed response as `name: value` lines, in the engine's order. An
 * HTTP-date `retry-after`, with no `retry-after-ms`, becomes `retry-after-ms` from the wall clock.
 */
function retryHead(headers: Headers): string {
  const ms = headers.get('retry-after-ms')
  return retryHeaders
    .flatMap((name) => {
      const value = headers.get(name)
      if (value === null) return []
      const date = name === 'retry-after' && ms === null && !/^\s*\d+\s*$/.test(value)
      const at = date ? Date.parse(value) : Number.NaN
      if (!Number.isNaN(at)) return [`retry-after-ms: ${Math.max(0, at - Date.now())}\n`]
      return [`${name}: ${value}\n`]
    })
    .join('')
}

const decoder = new TextDecoder()
const encoder = new TextEncoder()

/**
 * Compiles the `zeptos.wasm` shipped beside this file, which `pnpm build:wasm` writes, or
 * returns `undefined` on a host that cannot read files.
 */
export async function compile(): Promise<WebAssembly.Module | undefined> {
  // `node:fs` reads the module in 0.6 ms on Bun, where loading `node:fs/promises` and reading took
  // 2.6 ms, and a session waits for it before its first request.
  const fs = (globalThis as Globals).process?.getBuiltinModule?.('node:fs')
  if (!fs) return undefined
  // File tracers find the file by its literal URL, and Vite leaves it out of a page.
  return WebAssembly.compile(
    fs.readFileSync(new URL(/* @vite-ignore */ './zeptos.wasm', import.meta.url)),
  )
}

/** Instantiates `module`. Its imports route each operation and event to the engine that made it. */
export async function load(module: WebAssembly.Module): Promise<Module> {
  const engines = new Map<number, Imports>()

  function route(handle: number): Imports {
    const imports = engines.get(handle)
    if (!imports)
      throw new Errors.BaseError(`The engine asked for work on unknown engine ${handle}.`)
    return imports
  }

  const instance = await WebAssembly.instantiate(module, {
    env: {
      zeptos_host_emit: (handle: number, ptr: number, len: number) => route(handle).emit(ptr, len),
      zeptos_host_op: (handle: number, at: number, payload: number, len: number) =>
        route(handle).op(at, payload, len),
    },
  })
  const exports = instance.exports as unknown as Exports

  return {
    open(host) {
      // The limits go into the memory `zeptos_allocate` returns with no engine, which `zeptos_open` reads.
      const at = exports.zeptos_allocate(0, limits.size[0]) >>> 0
      const view = new DataView(exports.memory.buffer, at, limits.size[0])
      for (const [name, [offset, value]] of Object.entries(limits))
        if (name !== 'size')
          view.setUint32(
            offset,
            name === 'model_calls' ? (host.limits?.modelCalls ?? value) : value,
            true,
          )
      const handle = exports.zeptos_open(at, 0)
      if (handle === 0) throw new Errors.BaseError('The engine could not open.')
      const opened = open(exports, handle, host, () => engines.delete(handle))
      engines.set(handle, opened.imports)
      return opened.engine
    },
  }
}

function open(exports: Exports, handle: number, host: Host, release: () => void) {
  const acks = new Map<bigint, () => void>()
  /** What runs by operation id, to abort on `cancel`, and a request without its head on `close`. */
  const calls = new Map<bigint, AbortController>()
  /** Tool calls that run now, at most `maxRunning`. */
  let running = 0
  const controller = new AbortController()
  const events: string[] = []
  const queue: Op[] = []
  /** How many operations the engine emitted, which numbers the next one. */
  let emitted = 0
  /** The `seq` of each store in the append that runs. */
  let storing: readonly number[] = []
  /** Settles each time the serial loop ends an operation, for cells that wait on earlier stores. */
  let stepped = Promise.withResolvers<void>()
  const streams = new Map<bigint, Stream>()
  let closed = false
  let pumping: Promise<void> | undefined
  // A blocked stream or hold must not delay a queued request's admission.
  let receiving: Promise<void> | undefined
  /** The cell operations whose answers are still to come, by `seq`, which later operations wait for. */
  const cells = new Map<number, Promise<void>>()
  /** Set by `drain`, which then performs only stores, and settles the read or hold that waits. */
  let draining = false
  /** The first journal append's failure, which every later store reports without appending. */
  let refused: string | undefined
  let stopWaits: () => void = () => {}
  const waitsStopped = new Promise<undefined>((resolve) => (stopWaits = () => resolve(undefined)))

  function write(bytes: Uint8Array): number {
    if (bytes.length === 0) return 0
    const ptr = exports.zeptos_allocate(handle, bytes.length) >>> 0
    if (ptr === 0)
      throw new Errors.BaseError('The engine could not allocate.', {
        details: `${bytes.length} bytes`,
      })
    new Uint8Array(exports.memory.buffer, ptr, bytes.length).set(bytes)
    return ptr
  }

  function poll() {
    exports.zeptos_poll(handle)
    // Events reach the host after the engine returns, so a listener may call back into it.
    for (let json = events.shift(); json !== undefined; json = events.shift()) {
      // The end of a turn stops its background work.
      if (ended.test(json)) host.reap?.()
      host.emit(json)
    }
  }

  /** Sends each notice of background work to the engine, and returns how many it took. */
  function pushNotices(): number {
    let pushed = 0
    for (const text of host.notices?.() ?? []) {
      const bytes = encoder.encode(JSON.stringify({ type: 'notice', text }))
      // A full queue, or a harness without notices, loses the notice, as in bindings/zig/host/drive.zig.
      if (exports.zeptos_command(handle, write(bytes), bytes.length) === 0) pushed++
    }
    return pushed
  }

  /** A hold: waits until a notice was pushed or nothing is busy. */
  async function hold(signal: AbortSignal): Promise<void> {
    if (!host.idle) return
    while (!closed) {
      if (pushNotices() > 0) return
      if (!(await host.idle(signal))) return
    }
  }

  function complete(id: bigint, status: number, bytes: Uint8Array) {
    // A model request or tool call that settles after `close` has no engine to answer.
    if (closed) return
    const result = exports.zeptos_complete(handle, id, status, write(bytes), bytes.length)
    if (result !== 0)
      throw new Errors.BaseError(`The engine refused completion ${id}.`, {
        details: statuses[result as keyof typeof statuses],
      })
    poll()
    pump()
  }

  function pump() {
    // Calls, hand selection, permits, hooks, cells, timers, and closes may overlap. A handshake
    // must not hold up a cancel's journal records or the next hand's selection.
    // Everything else runs in order, because reads of one stream must not overlap.
    for (let i = 0; i < queue.length;) {
      const op = queue[i]!
      if (draining) break
      // A tool call past the cap waits in the queue for one to end, and the others go on.
      if (op.kind === opKind.tool && running >= maxRunning) {
        i++
        continue
      }
      if (
        op.kind === opKind.close ||
        op.kind === opKind.tool ||
        op.kind === opKind.permit ||
        op.kind === opKind.hook ||
        op.kind === opKind.selectHand ||
        op.kind === opKind.cancel ||
        op.kind === opKind.cell ||
        op.kind === opKind.wait
      ) {
        if (op.kind === opKind.cancel) {
          // A tool call still waiting for a slot never starts, as `cancelTool` in the native
          // host. It sits before its cancel, so the loop's index moves back with it.
          const waiting = queue.findIndex(
            (other) => other.kind === opKind.tool && other.id === op.stream,
          )
          if (waiting >= 0) queue.splice(waiting, 1)
          if (waiting >= 0 && waiting < i) i--
        }
        queue.splice(i, 1)
        concurrent(op).catch(host.fail)
      } else i++
    }
    if (pumping || queue.length === 0) return

    pumping = (async () => {
      // Yield first, so `pumping` is set before the loop can finish and clear it.
      await undefined
      try {
        // A tool call left in the queue waits for a slot, and the call that ends pumps it.
        for (let op = take(); op && !closed; op = take()) {
          if (op.kind === opKind.store) storing = [op.seq]
          // The native host runs a cell to its end before the next operation, so an operation
          // the engine emitted after a cell waits for its answer.
          for (;;) {
            const before = [...cells].filter((entry) => entry[0] < op.seq)
            if (before.length === 0) break
            await Promise.all(before.map((entry) => entry[1]))
          }
          try {
            if (op.kind === opKind.store) await perform(op)
            else if (!draining) {
              receiving = perform(op)
                .catch(host.fail)
                .finally(() => {
                  receiving = undefined
                  pump()
                })
            }
          } finally {
            stepped.resolve()
            stepped = Promise.withResolvers()
          }
        }
      } catch (error) {
        host.fail(error)
      } finally {
        pumping = undefined
      }
    })()
  }

  /** The next queued operation the serial loop runs: any but a tool call that waits for a slot. */
  function take(): Op | undefined {
    const index = draining
      ? 0
      : queue.findIndex((op) => (receiving ? op.kind === opKind.store : op.kind !== opKind.tool))
    return index < 0 ? undefined : queue.splice(index, 1)[0]
  }

  async function perform(op: Op): Promise<void> {
    if (op.kind === opKind.store) {
      // Every store queued now goes in one append, in order, and the others keep their order.
      const batch = [op, ...queue.filter((other) => other.kind === opKind.store)]
      for (let i = queue.length - 1; i >= 0; i--)
        if (queue[i]!.kind === opKind.store) queue.splice(i, 1)
      // A refused record stops the engine, and the stores queued during that append must not land
      // after it, or a resume reads a journal with a gap. The Zig host appends synchronously, so
      // nothing queues behind its refused append.
      storing = batch.map((entry) => entry.seq)
      const failure =
        refused ??
        (await (host.store
          ? host.store(batch.map((entry) => entry.payload)).then(
              () => undefined,
              (error: unknown) => (error instanceof Error ? error.message : String(error)),
            )
          : 'This host keeps no journal.'))
      refused ??= failure
      storing = []
      for (const entry of batch) {
        if (entry.stream) {
          if (failure === undefined) acks.get(entry.stream)?.()
          acks.delete(entry.stream)
        }
        complete(entry.id, failure === undefined ? 0 : 1, encoder.encode(failure ?? ''))
      }
      return
    }

    if (op.kind === opKind.fetch) {
      const deadline = now() + host.deadlines.attemptMs
      // A close before the head ends the request, so the next one does not wait for a silent model.
      const closing = new AbortController()
      calls.set(op.id, closing)
      const gone = new Promise<undefined>((resolve) =>
        closing.signal.addEventListener('abort', () => resolve(undefined), { once: true }),
      )
      const response = await Promise.race([
        fetch(op.payload, { deadline, signal: closing.signal }).catch(
          (error: unknown) => error as Error,
        ),
        gone,
        waitsStopped,
      ])
      calls.delete(op.id)
      // A drain or a close leaves the request unanswered, and the close aborts it.
      if (response === undefined) return
      if (closing.signal.aborted) {
        if (!(response instanceof Error)) await response.body?.cancel().catch(() => {})
        return
      }
      // A transport's timeout, or the head deadline, is a failure a retry may fix. Without a
      // network the request never left the machine, and its attempt does not count.
      if (response instanceof Error) {
        const status = Network.offline(response) ? 3 : response.name === 'TimeoutError' ? 2 : 0
        return complete(op.id, status, encoder.encode(response.message))
      }
      if (response.body)
        streams.set(op.id, { deadline, reader: response.body.getReader(), rest: undefined })
      const head = response.ok ? '' : retryHead(response.headers)
      // A throttled answer holds the provider's later requests for its Retry-After.
      const after = /retry-after-ms: (\d+)/.exec(head) ?? /retry-after: (\d+)/.exec(head)
      if ((response.status === 429 || response.status === 529) && after)
        host.limiter?.hold(Number(after[1]) * (after[0].startsWith('retry-after-ms') ? 1 : 1000))
      return complete(op.id, response.status, encoder.encode(head))
    }

    if (op.kind === opKind.read) {
      const stream = streams.get(op.stream)
      if (!stream) return complete(op.id, 0, new Uint8Array())

      let chunk = stream.rest
      stream.rest = undefined
      if (!chunk) {
        const stallMs = host.deadlines.stallMs
        // R10: the read waits at most until the attempt's deadline, which no byte moves.
        const left = Math.max(0, stream.deadline - now())
        const next = await within(
          Math.min(stallMs, left),
          Promise.race([stream.reader.read(), waitsStopped]),
        ).catch((error: unknown) => error as Error)
        // A drain leaves the read unanswered.
        if (draining) return
        if (next === undefined && left <= stallMs)
          return complete(op.id, 2, encoder.encode(attemptText()))
        if (next === undefined) {
          // The engine closes the stream, which cancels the abandoned read.
          // The text words the failure as `bindings/zig/host/net.zig` does.
          return complete(
            op.id,
            2,
            encoder.encode(
              `the Messages stream sent no data for ${Math.floor(stallMs / 1000)} s; the stream ` +
                `stalled`,
            ),
          )
        }
        // A transport's timeout is a stalled stream, which the engine counts apart.
        // A body the server cut off mid-chunk is `terminated` in undici, and is worded with the
        // error `bindings/zig/host/net.zig` reports for it, so the failure reads the same in both hosts.
        if (next instanceof Error)
          return complete(
            op.id,
            next.name === 'TimeoutError' ? 2 : 1,
            encoder.encode(next.message === 'terminated' ? 'HttpChunkTruncated' : next.message),
          )
        chunk = next.done ? new Uint8Array() : next.value
      }
      if (chunk.length > op.limit) {
        stream.rest = chunk.subarray(op.limit)
        chunk = chunk.subarray(0, op.limit)
      }
      return complete(op.id, 0, chunk)
    }

    if (op.kind === opKind.hold) {
      // A cancel of the hold aborts the wait, and the engine drops the late answer.
      const holding = new AbortController()
      calls.set(op.id, holding)
      await Promise.race([hold(holding.signal), waitsStopped])
      calls.delete(op.id)
      if (draining) return
      return complete(op.id, 0, new Uint8Array())
    }
  }

  /**
   * Waits until every store the engine emitted before `op` lands, and returns whether `op` may
   * still answer. The native host appends a store as the engine emits it, so a refused record
   * stops the engine before any later operation answers.
   */
  async function afterStores(op: Pick<Op, 'seq'>): Promise<boolean> {
    while (
      !closed &&
      (storing.some((seq) => seq < op.seq) ||
        queue.some((other) => other.kind === opKind.store && other.seq < op.seq))
    )
      await stepped.promise
    return !closed && refused === undefined
  }

  async function concurrent(op: Op): Promise<void> {
    if (op.kind === opKind.close) {
      // The cancel settles a read that waits on the stream, whose answer the engine drops, so
      // the operations behind it, such as a cancel's records, need not wait for a stall.
      const stream = streams.get(op.stream)
      streams.delete(op.stream)
      calls.get(op.stream)?.abort()
      if (stream) await stream.reader.cancel().catch(() => {})
      return
    }

    if (op.kind === opKind.cancel) {
      calls.get(op.stream)?.abort()
      calls.delete(op.stream)
      host.cells?.cancel(op.stream)
      return
    }

    if (op.kind === opKind.selectHand) {
      const selecting = new AbortController()
      calls.set(op.id, selecting)
      const answer = await host.selectHand?.(decoder.decode(op.payload), selecting.signal)
      calls.delete(op.id)
      if (closed || draining || selecting.signal.aborted) return
      if (!answer) return complete(op.id, 1, new Uint8Array())
      return complete(op.id, 0, encoder.encode(answer.workdir))
    }

    if (op.kind === opKind.hook) {
      // A cancel of the hook aborts its signal, and the engine drops the late answer.
      const hooking = new AbortController()
      calls.set(op.id, hooking)
      const payload = decoder.decode(op.payload)
      const answer = host.hook ? await host.hook(payload, hooking.signal).catch(() => '[]') : '[]'
      calls.delete(op.id)
      if (!(await afterStores(op)) || hooking.signal.aborted) return
      return complete(op.id, 0, encoder.encode(answer))
    }

    if (op.kind === opKind.cell) {
      // The completion runs inside the tracked promise, which is registered before its first
      // await, so an operation emitted after the cell resumes only after its answer.
      const running = (async () => {
        // Yield first, so the completion does not run inside `pump`'s loop over the queue.
        await undefined
        if (!(await afterStores(op))) return
        const performed = host.cells
          ? host.cells.perform(op.id, decoder.decode(op.payload))
          : { report: '{"error":"This host runs no cells."}', status: 2 }
        const answer = await performed
        if (closed) return
        const rest = answer.report.slice(1)
        const report = `{"now":${now()}${rest === '}' ? '' : ','}${rest}`
        // The cell leaves the set as it completes, so an operation waiting for it runs next, as
        // it would right after a synchronous answer.
        cells.delete(op.seq)
        complete(op.id, answer.status, encoder.encode(report))
      })().finally(() => cells.delete(op.seq))
      // A message's model request must not wait for a script that computes on a hand.
      if (!host.cells?.beside) cells.set(op.seq, running)
      return await running
    }

    if (op.kind === opKind.wait) {
      // A cancel of the wait clears the timer, and the engine waits for no answer. A 0 ms wait
      // settles in a microtask, before a cell queued after it runs.
      const waiting = new AbortController()
      calls.set(op.id, waiting)
      const ms = Number(decoder.decode(op.payload))
      const fired =
        ms === 0
          ? await Promise.resolve(true)
          : await new Promise<boolean>((resolve) => {
              const timer = setTimeout(() => resolve(true), ms)
              waiting.signal.addEventListener(
                'abort',
                () => {
                  clearTimeout(timer)
                  resolve(false)
                },
                { once: true },
              )
            })
      calls.delete(op.id)
      if (fired && !closed) complete(op.id, 0, encoder.encode(String(now())))
      return
    }

    const payload = decoder.decode(op.payload)
    // The engine writes the input last, after two escaped strings, so the first `","input":`
    // starts it, as bindings/zig/host/drive.zig reads it.
    const key = '","input":'
    const call: Call = {
      ...(JSON.parse(payload) as Omit<Call, 'cell' | 'raw'>),
      cell: op.flags === cellFlag,
      raw: payload.slice(payload.indexOf(key) + key.length, -1),
    }
    if (op.kind === opKind.permit) {
      // A cancel of the permit aborts its signal, and the engine gets no answer.
      const permitting = new AbortController()
      calls.set(op.id, permitting)
      const permitMs = host.deadlines.permitMs
      const answer = await bounded(
        permitMs,
        host
          .permit({ ...call, signal: permitting.signal })
          .catch((error: unknown) => String(error)),
        permitting,
      )
      calls.delete(op.id)
      if (closed || answer === aborted) return
      const denied =
        answer === timedOut
          ? `No answer to the permit came within ${Math.floor(permitMs / 1000)} s, so the call ` +
            'was denied.'
          : answer
      return complete(op.id, denied === undefined ? 0 : 1, encoder.encode(denied ?? ''))
    }

    // A cancel of the call aborts its signal, and the engine gets no answer.
    const calling = new AbortController()
    calls.set(op.id, calling)
    running++
    const toolMs = host.deadlines.toolMs
    const answer = await bounded(
      host.waits?.has(call.name) ? undefined : toolMs,
      host.call({ ...call, signal: calling.signal }),
      calling,
    )
    running--
    calls.delete(op.id)
    if (!(await afterStores(op)) || answer === aborted) return pump()
    if (answer !== timedOut && answer.ack) {
      if (call.operation_id) acks.set(op.id, answer.ack)
      else answer.ack()
    }
    const result =
      answer === timedOut
        ? {
            error: true,
            text:
              `The tool call passed its deadline of ${Math.floor(toolMs / 1000)} s. ` +
              'Its outcome is unknown.',
          }
        : answer
    // A background task that ended during the call is written after the round's results.
    pushNotices()
    complete(op.id, result.error ? 1 : 0, encoder.encode(result.text))
  }

  /** The text of a missed attempt deadline, as `bindings/zig/host/net.zig` words it. */
  function attemptText(): string {
    return `the attempt passed its deadline of ${Math.floor(host.deadlines.attemptMs / 1000)} s`
  }

  /** The host's monotonic clock in whole milliseconds. */
  function now(): number {
    return Math.round(performance.now())
  }

  /**
   * Settles as `promise` does, with `timedOut` once `ms` milliseconds pass first, which aborts
   * `controller`, or with `aborted` once something else aborts it. Without `ms` no time passes.
   */
  async function bounded<value>(
    ms: number | undefined,
    promise: Promise<value>,
    controller: AbortController,
  ): Promise<value | typeof aborted | typeof timedOut> {
    let timer: ReturnType<typeof setTimeout> | undefined
    const ended = new Promise<typeof aborted | typeof timedOut>((resolve) => {
      if (ms !== undefined)
        timer = setTimeout(() => {
          resolve(timedOut)
          controller.abort()
        }, ms)
      controller.signal.addEventListener('abort', () => resolve(aborted), { once: true })
    })
    try {
      return await Promise.race([promise, ended])
    } finally {
      clearTimeout(timer)
    }
  }

  /** Settles as `promise` does, or with `undefined` once `ms` milliseconds pass first. */
  async function within<value>(ms: number, promise: Promise<value>): Promise<value | undefined> {
    let timer: ReturnType<typeof setTimeout> | undefined
    const timeout = new Promise<undefined>((resolve) => {
      timer = setTimeout(() => resolve(undefined), ms)
    })
    try {
      return await Promise.race([promise, timeout])
    } finally {
      clearTimeout(timer)
    }
  }

  /**
   * Sends the engine's request: a request line, header lines, a blank line, then the body. Throws
   * a `TimeoutError` once the head deadline passes, and aborts the request.
   */
  async function fetch(
    payload: Uint8Array<ArrayBuffer>,
    options: { deadline: number; signal: AbortSignal },
  ): Promise<Response> {
    const { deadline, signal } = options
    const split = payload.findIndex((byte, i) => byte === 10 && payload[i + 1] === 10)
    const [line = '', ...lines] = decoder.decode(payload.subarray(0, split)).split('\n')
    const [method = 'POST', path = ''] = line.split(' ')

    const headers = new Headers()
    for (const entry of lines) {
      const colon = entry.indexOf(': ')
      headers.set(entry.slice(0, colon), entry.slice(colon + 2))
    }

    // The request's signal also ends it at the head deadline, with the stream it opens.
    const sending = new AbortController()
    const request: Transport.Request = {
      body: payload.subarray(split + 2),
      headers,
      method,
      session: host.session,
      signal: AbortSignal.any([controller.signal, sending.signal, signal]),
      url: host.provider.baseUrl + path,
    }
    new Headers(await host.provider.headers?.(request)).forEach((value, name) =>
      headers.set(name, value),
    )
    // A throttled answer to any session on this provider holds this request too.
    await host.limiter?.ready(request.signal)
    const firstByteMs = host.deadlines.firstByteMs
    const left = Math.max(0, deadline - now())
    const response = await within(
      Math.min(firstByteMs, left),
      host.provider.transport.request(request),
    )
    if (response) return response
    const error = new DOMException(
      left <= firstByteMs
        ? attemptText()
        : `no response head after ${Math.floor(firstByteMs / 1000)} s`,
      'TimeoutError',
    )
    sending.abort(error)
    throw error
  }

  const engine: Engine = {
    close() {
      closed = true
      controller.abort()
      for (const calling of calls.values()) calling.abort()
      host.reap?.()
      host.cells?.close()
      for (const stream of streams.values()) void stream.reader.cancel().catch(() => {})
      streams.clear()
      exports.zeptos_close(handle)
      release()
    },
    committed: () => afterStores({ seq: emitted }),
    async drain() {
      draining = true
      stopWaits()
      pump()
      if (receiving) await receiving
      while (pumping) await pumping
    },
    command(command) {
      const bytes = encoder.encode(JSON.stringify(command))
      const status = exports.zeptos_command(handle, write(bytes), bytes.length)
      if (status !== 0) return statuses[status as keyof typeof statuses]
      poll()
      pump()
      return 'ok'
    },
  }

  const imports: Imports = {
    emit(ptr, len) {
      // The engine reads no clock, so the host adds the time as the event's last field.
      const json = decoder.decode(new Uint8Array(exports.memory.buffer, ptr >>> 0, len - 1))
      events.push(`${json},"at":${Date.now()}}`)
    },
    op(at, payload, len) {
      const view = new DataView(exports.memory.buffer, at >>> 0, header.size)
      queue.push({
        id: view.getBigUint64(header.id, true),
        flags: view.getUint16(header.flags, true),
        kind: view.getUint16(header.kind, true),
        limit: view.getUint32(header.limit, true),
        payload: new Uint8Array(exports.memory.buffer, payload >>> 0, len).slice(),
        seq: emitted++,
        stream: view.getBigUint64(header.stream, true),
      })
    },
  }

  return { engine, imports }
}
