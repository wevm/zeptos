/**
 * A hand: serves tool calls from a brain, as `zeptos hand` does (`bindings/zig/host/hand_server.zig`). It
 * listens for one brain at a time on a loopback WebSocket, with the bearer in the upgrade, or
 * serves one brain one JSON frame a line on stdin and stdout. Each `Call` runs on the workspace's
 * tools in `root`, the codex tools (`exec_command`, `apply_patch`) as the codex harness runs them
 * and the rest as the claude harness does. What each frame asks, the retained replies, selected
 * tools, the frame limit, the reply forms, and pricing are decided by `zeptos-hand-server.wasm`,
 * from the Zig code `zeptos hand` runs (`src/hand/server.blood`), and the tools by
 * `zeptos-workspace.wasm`. The brain runs Code Mode and sends individual workspace calls.
 * For older brains the server also accepts whole cells (`src/hand/cells.blood`). Node only,
 * for its sockets, filesystem, and processes.
 *
 * Differences from `zeptos hand`, each where it is made: a canceled codex command's process group gets
 * SIGKILL, as every command the TypeScript workspace stops, where `zeptos` sends its shell SIGTERM.
 * Each brain's end is a `session` event with a typed outcome, where `zeptos` writes a line to stderr.
 * @module
 */
import type * as Crypto from 'node:crypto'
import type * as Net from 'node:net'
import * as Errors from '../Errors.js'
import * as Cell from '../internal/Cell.js'
import * as Emitter from '../internal/Emitter.js'
import * as Environment from '../internal/Environment.js'
import * as Codec from '../internal/HandServer.js'
import * as Workspace from '../internal/Workspace.js'

/**
 * The frame buffer, which bounds a brain's message, the `max_frame_bytes` the server advertises.
 */
const maxFrameBytes = 1 << 20

/**
 * The most calls that run at once, as `max_calls` in `zeptos hand`. With all taken, the oldest ends
 * first.
 */
const maxCalls = 16

/** The most bytes of an upgrade request, `zeptos hand`'s head buffer. */
const maxHeadBytes = 8192
/** Upgrades that may wait on their request head at once, as `zeptos hand`'s `max_upgrades`. */
const maxUpgrades = 8
/** The most nested calls and timers of cells that run at once, `zeptos hand`'s `max_cell_tasks`. */
const maxCellTasks = 64
/** How long a connection may take to send its whole upgrade request, as `zeptos hand`'s. */
const upgradeMs = 10_000

/** The u64 maximum, which the workspace reads as no budget. */
const noBudget = 2n ** 64n - 1n

const guid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'
const encoder = new TextEncoder()

/** A running hand server. */
export type HandServer = Emitter.Emitter<EventMap> & {
  /**
   * The address the listener bound, so a `listen` port of 0 names a free one. `undefined` on stdio.
   */
  address: { host: string; port: number } | undefined
  /** Stops listening, ends the brain's connection and its calls, and stops background tasks. */
  close(): Promise<void>
  /** Resolves once the server ends: after `close`, or on stdio once the brain closes its end. */
  closed: Promise<void>
}

/** The events of a hand server. */
export type EventMap = {
  /** A brain's connection ended, with why. */
  session: { outcome: Outcome }
}

/**
 * How a brain's connection ended, as `zeptos hand` names it: the brain closed it, lacked the token,
 * dropped, or answered no heartbeat ping.
 */
export type Outcome = 'closed' | 'dropped' | 'refused' | 'unresponsive'

/**
 * Starts a hand that serves brains, such as a session with the `hand()` plugin or
 * `zeptos exec --runner-connect`, as `zeptos hand --listen` or `zeptos hand --stdio` does. Throws
 * {@link InvalidOptionError} for options `zeptos hand` refuses, and {@link ListenError} when the
 * address cannot be bound.
 *
 * @example
 * ```ts
 * import { HandServer } from 'zeptos/hand'
 *
 * const server = await HandServer.create({
 *   listen: '127.0.0.1:7000',
 *   root: process.cwd(),
 *   token: process.env.ZEPTOS_RUNNER_TOKEN,
 * })
 * ```
 */
export async function create(options: create.Options): Promise<HandServer> {
  const stdio = options.stdio === true
  if (stdio === (options.listen !== undefined))
    throw new InvalidOptionError({ reason: 'listen-or-stdio' })
  const address = options.listen === undefined ? undefined : parseAddress(options.listen)
  if (address && !options.token) throw new InvalidOptionError({ reason: 'token' })

  const node = {
    crypto: process.getBuiltinModule('node:crypto'),
    fs: process.getBuiltinModule('node:fs'),
    net: process.getBuiltinModule('node:net'),
  }
  const root = node.fs.realpathSync.native(options.root ?? process.cwd())
  const name = options.name ?? 'zeptos'
  const facts = Environment.gather(root)
  // Cells run in a Zembed sandbox with `zeptos hand`'s default limits, unless turned off.
  const cells =
    options.cells === false
      ? undefined
      : Cell.sandbox(await Cell.create({ interruptChecks: 1_000_000, memoryBytes: 64 << 20 }))
  const opened = await Codec.open(options.module ?? (await Codec.compile()), {
    cells: cells !== undefined,
    isGit: facts.isGit,
    name,
    osVersion: facts.osVersion,
    platform: facts.platform,
    pricing: options.pricing,
    runtimeId: Buffer.from(crypto.getRandomValues(new Uint8Array(16))).toString('hex'),
    shell: facts.shell,
    workspace: root,
  })
  if ('pricingError' in opened)
    throw new InvalidOptionError({ details: opened.pricingError, reason: 'pricing' })
  const server = opened.server
  const workspace = (await Workspace.load(options.workspaceModule ?? (await Workspace.compile())))(
    root,
  )
  const { emit, emitter } = Emitter.create<EventMap>()
  // The connection being served, which `close` ends.
  let current: { end(): void } | undefined
  let closing = false
  let resolveClosed!: () => void
  const closed = new Promise<void>((resolve) => {
    resolveClosed = resolve
  })

  const serve = async (wire: Wire) => {
    const outcome = await session({ cells, maxFrameBytes, name, server, wire, workspace })
    emit('session', { outcome })
  }

  const finish = () => {
    cells?.close()
    workspace.reap(name)
    workspace.close()
    server.close()
    resolveClosed()
  }

  if (stdio) {
    const wire = linesWire()
    current = wire
    void serve(wire).then(() => {
      current = undefined
      finish()
    })
    return {
      ...emitter,
      address: undefined,
      async close() {
        current?.end()
        await closed
      },
      closed,
    }
  }

  const listener = node.net.createServer({ noDelay: true, pauseOnConnect: true })
  // One brain at a time, as `zeptos hand` serves the next upgraded brain after the last one ends.
  // Each connection upgrades at once within `upgradeMs`, at most `maxUpgrades` together, so a
  // socket that never finishes its request head holds no brain back.
  let chain = Promise.resolve()
  const upgrading = new Set<Net.Socket>()
  // Upgraded brains that wait for the one served to end, at most `maxUpgrades`, as `zeptos hand`
  // bounds its queue.
  let waiting = 0
  listener.on('connection', (socket) => {
    if (closing || upgrading.size >= maxUpgrades || waiting >= maxUpgrades)
      return void socket.destroy()
    upgrading.add(socket)
    const timer = setTimeout(() => socket.destroy(), upgradeMs)
    const upgraded = upgrade(socket, {
      heartbeatMs: options.heartbeatMs ?? 20_000,
      node,
      token: options.token!,
    })
    void upgraded.then((wire) => {
      clearTimeout(timer)
      upgrading.delete(socket)
      if (wire === 'dropped' || wire === 'refused') return emit('session', { outcome: wire })
      waiting += 1
      chain = chain.then(async () => {
        waiting -= 1
        if (closing) return wire.end()
        current = wire
        await serve(wire)
        current = undefined
      })
    })
  })
  await new Promise<void>((resolve, reject) => {
    listener.once('error', (error: NodeJS.ErrnoException) =>
      reject(new ListenError({ code: error.code ?? 'unknown' })),
    )
    listener.listen({ host: address!.host, port: address!.port }, resolve)
  })
  const bound = listener.address() as { address: string; port: number }

  return {
    ...emitter,
    address: { host: bound.address, port: bound.port },
    async close() {
      if (closing) return closed
      closing = true
      listener.close()
      for (const socket of upgrading) socket.destroy()
      current?.end()
      await chain
      finish()
    },
    closed,
  }
}

/** Types of {@link create}. */
export declare namespace create {
  type Options = {
    /**
     * Accept `Execute` and `Wait` from older brains. If false, the catalog advertises
     * `tools_only`. Current brains run their own cells, and the scripts of `cells: 'hand'` need
     * `zeptos hand`. @default true
     */
    cells?: boolean | undefined
    /**
     * The heartbeat period: a ping each period, and a brain silent for a whole period drops.
     * @default 20_000
     */
    heartbeatMs?: number | undefined
    /**
     * `IP:PORT` to listen on, loopback only, as a plaintext listener must be. Port 0 picks a free
     * one, which `address` names. Set exactly one of `listen` and `stdio`.
     */
    listen?: string | undefined
    /**
     * The compiled `zeptos/zeptos-hand-server.wasm`. @default the module beside this package
     */
    module?: WebAssembly.Module | undefined
    /**
     * The hand's name, which its catalog advertises and its background tasks' directory takes.
     * @default 'zeptos'
     */
    name?: string | undefined
    /**
     * A pricing rules file's text, which charges for the operations it prices, as
     * `zeptos hand --pricing FILE` does.
     */
    pricing?: string | undefined
    /** The directory the tools run in. @default process.cwd() */
    root?: string | undefined
    /** Serve one brain on stdin and stdout, one frame a line, until it closes its end. */
    stdio?: boolean | undefined
    /** The bearer a brain sends in the upgrade. Required with `listen`. */
    token?: string | undefined
    /**
     * The compiled `zeptos/zeptos-workspace.wasm`. @default the module beside this package
     */
    workspaceModule?: WebAssembly.Module | undefined
  }
}

/** Where a brain's frames travel. */
type Wire = {
  /** Ends the connection now. */
  end(): void
  /** The next text frame, or `undefined` once the brain closed its end. Rejects once it drops. */
  next(): Promise<string | undefined>
  /** Sends one text frame. */
  send(text: string): void
  /** Set once the heartbeat dropped a brain that answered nothing for a whole period. */
  unresponsive(): boolean
}

/** One call that runs. */
type Running = {
  cancelled: boolean
  controller: AbortController
  done: boolean
  promise: Promise<void>
}

/** Serves one brain until its connection ends, as `session` and `loop` in `zeptos hand`. */
async function session(options: {
  cells: Cell.Cells | undefined
  maxFrameBytes: number
  name: string
  server: Codec.Server
  wire: Wire
  workspace: Workspace.Workspace
}): Promise<Outcome> {
  const { cells, name, server, wire, workspace } = options
  const running = new Map<string, Running>()
  const serial = mutex()
  // Every text frame goes out with its charge. A frame to a brain that left is kept for a
  // `resume` when it can be.
  const write = (text: string) => {
    try {
      wire.send(server.stamp(text))
    } catch {}
  }

  /** The cells' nested calls and timers that run, by operation. */
  const cellTasks = new Map<string, AbortController>()

  /** Answers cell operation `op`, sends the replies it settles, and returns what follows. */
  const answer = (op: string, options: { status: number; text: string }) => {
    const action = server.cellAnswer(op, options)
    for (const frame of action.send) write(frame)
    return action.cell
  }

  /**
   * The carries in turn. A sandbox cell answers asynchronously, and `zeptos hand` carries each batch
   * to its end before the next, so one waits for the one before it.
   */
  let carrying = Promise.resolve()
  const enqueue = (fn: () => readonly Codec.CellOp[]) => {
    carrying = carrying.then(() => carry(fn()))
    return carrying
  }

  /**
   * Carries out cell operations and every operation their answers lead to, as `perform` in `zeptos
   * hand`.
   */
  const carry = async (ops: readonly Codec.CellOp[]) => {
    const todo = [...ops]
    while (todo.length > 0) {
      const op = todo.shift()!
      if (op.kind === 'cell') {
        const ran = cells
          ? await cells.perform(BigInt(op.id), op.payload)
          : { report: '{"error":"This hand runs no cells."}', status: 2 }
        const rest = ran.report.slice(1)
        todo.push(
          ...answer(op.id, {
            status: ran.status,
            text: `{"now":${now()}${rest === '}' ? '' : ','}${rest}`,
          }),
        )
        continue
      }
      if (op.kind === 'wait') {
        const ms = Number(op.payload)
        // A 0 ms wait stamps an `exec` or `wait` with the clock at once.
        if (ms === 0) {
          todo.push(...answer(op.id, { status: 0, text: String(now()) }))
          continue
        }
        // Past `maxCellTasks` a timer ends at once, as `zeptos hand`'s does.
        if (cellTasks.size >= maxCellTasks) {
          todo.push(...answer(op.id, { status: 0, text: String(now()) }))
          continue
        }
        const controller = new AbortController()
        cellTasks.set(op.id, controller)
        const timer = setTimeout(() => {
          cellTasks.delete(op.id)
          void enqueue(() => answer(op.id, { status: 0, text: String(now()) }))
        }, ms)
        controller.signal.addEventListener('abort', () => clearTimeout(timer), { once: true })
        continue
      }
      if (op.kind === 'tool') {
        if (cellTasks.size >= maxCellTasks) {
          todo.push(
            ...answer(op.id, {
              status: 1,
              text: 'the hand runs 64 cell calls and timers already; this call did not run',
            }),
          )
          continue
        }
        const controller = new AbortController()
        cellTasks.set(op.id, controller)
        void nested(op.call!, controller.signal).then((ran) => {
          if (controller.signal.aborted) return
          cellTasks.delete(op.id)
          void enqueue(() => answer(op.id, { status: ran.error ? 1 : 0, text: ran.text }))
        })
        continue
      }
      cellTasks.get(op.stream)?.abort()
      cellTasks.delete(op.stream)
      cells?.cancel(BigInt(op.stream))
    }
  }

  /**
   * Runs a cell's nested call as a call runs. Background notices stay for the brain's next call.
   */
  const nested = async (call: Codec.Call, signal: AbortSignal) => {
    const codex = call.name === 'exec_command' || call.name === 'apply_patch'
    const release = codex ? () => {} : await serial.lock(signal)
    if (!release) return { error: true, text: '' }
    if (signal.aborted) {
      release()
      return { error: true, text: '' }
    }
    try {
      return await workspace.run({
        budget: call.budget === null ? noBudget : BigInt(call.budget),
        callId: call.call_id,
        harness: codex ? 'codex' : 'claude',
        input: call.input,
        model: call.model,
        name: call.name,
        resumed: true,
        sessionId: name,
        signal,
      })
    } catch (error) {
      return { error: true, text: String(error) }
    } finally {
      release()
    }
  }

  /** How a call ended. */
  const ran = async (call: Codec.Call, entry: Running): Promise<Codec.Ran> => {
    const signal = entry.controller.signal
    if (call.notices_ms !== null) {
      // A `Notices` request: the notices not reported yet, and when there are none while a task
      // runs, those that arrive within its wait.
      if (signal.aborted) return { cancelled: true }
      let notices = workspace.notices(name)
      let busy = workspace.busy(name)
      if (notices.length === 0 && busy) {
        await workspace.idle({
          sessionId: name,
          signal: AbortSignal.any([signal, AbortSignal.timeout(call.notices_ms)]),
        })
        notices = workspace.notices(name)
        busy = workspace.busy(name)
      }
      return { busy, notices }
    }
    // The codex tools run as the codex harness runs them, and the rest as the claude
    // harness does, one call at a time, since they share read state and a task table.
    const codex = call.name === 'exec_command' || call.name === 'apply_patch'
    const release = codex ? () => {} : await serial.lock(signal)
    if (!release) return { cancelled: true }
    // A cancel read in the same batch as its call can land before the call starts. Codex tools
    // skip the lock's check, and `apply_patch` changes files before it returns.
    if (signal.aborted) {
      release()
      return { cancelled: true }
    }
    const result = await (async () => {
      try {
        return await workspace.run({
          budget: call.budget === null ? noBudget : BigInt(call.budget),
          callId: call.call_id,
          // The workspace runs the `grok` harness's Bash with no background command.
          harness: codex ? 'codex' : call.background ? 'claude' : 'grok',
          input: call.input,
          model: call.model,
          name: call.name,
          // Without the flag the session may have read files that this hand knows nothing of.
          resumed: !call.fresh,
          sessionId: name,
          signal,
        })
      } finally {
        release()
      }
    })()
    // Background tasks that ended join the call's output.
    const notices = workspace.notices(name)
    if (entry.cancelled) return { cancelled: true }
    return { is_error: result.error, notices, output: result.text }
  }

  const spawn = async (call: Codec.Call) => {
    if (running.size >= maxCalls) {
      const [id, oldest] = running.entries().next().value!
      await oldest.promise
      running.delete(id)
    }
    const entry: Running = {
      cancelled: false,
      controller: new AbortController(),
      done: false,
      promise: Promise.resolve(),
    }
    entry.promise = (async () => {
      const how = await ran(call, entry).catch((): Codec.Ran => ({ cancelled: true }))
      // Done before the reply goes out, so a brain that answers it with a new request finds the
      // session idle.
      entry.done = true
      running.delete(call.id)
      try {
        write(server.finish(call, how))
      } catch {}
    })()
    running.set(call.id, entry)
  }

  /** Stops call `id`, which ends with the `CALL_CANCELLED` reply unless it ended first. */
  const stop = async (id: string) => {
    const entry = running.get(id)
    if (!entry) return
    entry.cancelled = !entry.done
    entry.controller.abort()
    await entry.promise
  }

  try {
    write(server.catalog())
    for (;;) {
      const text = await wire.next().catch(() => null)
      if (text === null) return wire.unresponsive() ? 'unresponsive' : 'dropped'
      if (text === undefined) return wire.unresponsive() ? 'unresponsive' : 'closed'
      // A frame never lands in the middle of a carry, as in `zeptos hand`.
      await carrying
      const action = server.receive(text)
      for (const frame of action.send) write(frame)
      if (action.start) await spawn(action.start)
      // Each stopped call sends its `CALL_CANCELLED` reply before the cancel's own.
      for (const id of action.stop) await stop(id)
      if (action.after !== null) write(action.after)
      await enqueue(() => action.cell)
    }
  } finally {
    // A call still running when the connection ends runs to its end, and its reply stays
    // retained for a brain that reconnects and resumes it. Every cell ends, with what it runs.
    await Promise.all([...running.values()].map((entry) => entry.promise))
    await enqueue(() => server.disconnected().cell)
    for (const controller of cellTasks.values()) controller.abort()
    cellTasks.clear()
  }
}

/** The host's monotonic clock in whole milliseconds, as the engine's host reads it. */
function now(): number {
  return Math.round(performance.now())
}

/** A lock held by one call at a time, which a call waiting for it may give up on abort. */
function mutex() {
  let tail = Promise.resolve()
  return {
    lock(signal: AbortSignal): Promise<(() => void) | undefined> {
      const before = tail
      let release!: () => void
      const mine = new Promise<void>((resolve) => {
        release = resolve
      })
      tail = before.then(() => mine)
      return new Promise((resolve) => {
        const abort = () => {
          // The lock passes on once the call before this one releases it.
          void before.then(release)
          resolve(undefined)
        }
        if (signal.aborted) return abort()
        signal.addEventListener('abort', abort, { once: true })
        void before.then(() => {
          if (signal.aborted) return
          signal.removeEventListener('abort', abort)
          resolve(release)
        })
      })
    },
  }
}

/** Reads `listen` as an IP address and port, loopback only. */
function parseAddress(listen: string) {
  const net = process.getBuiltinModule('node:net')
  const colon = listen.lastIndexOf(':')
  const host = listen.slice(0, Math.max(colon, 0)).replace(/^\[|\]$/g, '')
  const port = Number(listen.slice(colon + 1))
  if (colon < 0 || net.isIP(host) === 0 || !/^\d+$/.test(listen.slice(colon + 1)) || port > 65535)
    throw new InvalidOptionError({ reason: 'address' })
  // A plaintext listener is loopback only, and a TLS proxy serves the rest.
  const loopback =
    net.isIP(host) === 4 ? host.startsWith('127.') : net.isIPv6(host) && isLoopback6(host)
  if (!loopback) throw new InvalidOptionError({ reason: 'not-loopback' })
  return { host, port }
}

function isLoopback6(host: string) {
  const net = process.getBuiltinModule('node:net')
  const list = new net.BlockList()
  list.addAddress('::1', 'ipv6')
  return list.check(host, 'ipv6')
}

/** Bytes from a stream in arrival order, and its end. */
function reader(stream: NodeJS.ReadableStream) {
  let input: Buffer = Buffer.alloc(0)
  let ended = false
  let wake: (() => void) | undefined
  stream.on('data', (chunk: Buffer) => {
    input = input.length === 0 ? chunk : Buffer.concat([input, chunk])
    wake?.()
  })
  const end = () => {
    ended = true
    wake?.()
  }
  stream.on('end', end)
  stream.on('close', end)
  stream.on('error', end)
  stream.resume()
  return {
    get input() {
      return input
    },
    consume(n: number) {
      input = input.subarray(n)
    },
    /** Waits for more bytes. False once the stream ended. */
    async more(): Promise<boolean> {
      if (ended) return false
      await new Promise<void>((resolve) => {
        wake = resolve
      })
      wake = undefined
      return true
    },
  }
}

/**
 * Reads the upgrade request on `socket` and answers it as `zeptos hand` does:
 * `Authorization: Bearer` or `Sec-WebSocket-Protocol: bearer, <token>`, a wrong
 * subprotocol token refused after the upgrade with close code 1008, and any other wrong
 * credential with a 401.
 */
async function upgrade(
  socket: Net.Socket,
  options: { heartbeatMs: number; node: { crypto: typeof Crypto }; token: string },
): Promise<Wire | 'dropped' | 'refused'> {
  const { heartbeatMs, node, token } = options
  socket.on('error', () => {})
  const bytes = reader(socket)
  let end = -1
  while ((end = bytes.input.indexOf('\r\n\r\n')) < 0) {
    if (bytes.input.length >= maxHeadBytes || !(await bytes.more())) {
      socket.destroy()
      return 'dropped'
    }
  }
  const head = bytes.input.subarray(0, end).toString('latin1')
  bytes.consume(end + 4)

  let key: string | undefined
  let bearer: string | undefined
  let protocol: string | undefined
  for (const line of head.split('\r\n').slice(1)) {
    const sep = line.indexOf(':')
    if (sep < 0) continue
    const name = line.slice(0, sep).toLowerCase()
    const value = line.slice(sep + 1).replace(/^[ \t]+|[ \t]+$/g, '')
    if (name === 'sec-websocket-key') key = value
    if (name === 'authorization' && value.startsWith('Bearer ')) bearer = value.slice(7)
    if (name === 'sec-websocket-protocol') {
      const [first, second] = value.split(',')
      if (first?.trim() === 'bearer' && second !== undefined) protocol = second.trim()
    }
  }
  const offered = bearer ?? protocol
  const refused = offered === undefined || offered !== token
  if (key === undefined || (refused && (bearer !== undefined || protocol === undefined))) {
    socket.end('HTTP/1.1 401 Unauthorized\r\ncontent-length: 25\r\n\r\ninvalid runner credential')
    return 'refused'
  }
  const accept = node.crypto
    .createHash('sha1')
    .update(key + guid)
    .digest('base64')
  // A brain that sent the token as a subprotocol gets `bearer` back.
  const response =
    `HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: ` +
    `websocket\r\nSec-WebSocket-Accept: ` +
    `${accept}\r\n${protocol !== undefined ? 'Sec-WebSocket-Protocol: bearer\r\n' : ''}\r\n`
  if (refused) {
    const reason = Buffer.concat([
      Buffer.from([0x03, 0xf0]),
      Buffer.from('invalid runner credential'),
    ])
    socket.end(Buffer.concat([Buffer.from(response, 'latin1'), frame(0x8, reason)]))
    return 'refused'
  }
  socket.write(response)
  return socketWire(socket, { bytes, heartbeatMs })
}

/** A server's unmasked frame. */
function frame(opcode: number, payload: Uint8Array) {
  const length = payload.length
  const head = (() => {
    if (length < 126) return Buffer.from([0x80 | opcode, length])
    if (length < 65536) return Buffer.from([0x80 | opcode, 126, length >> 8, length & 0xff])
    const head = Buffer.alloc(10)
    head[0] = 0x80 | opcode
    head[1] = 127
    head.writeBigUInt64BE(BigInt(length), 2)
    return head
  })()
  return Buffer.concat([head, payload])
}

/**
 * The WebSocket after the upgrade: masked frames from the brain, pings answered, and a heartbeat
 * that pings each period and drops a brain that sent nothing for a whole period, as `zeptos hand`'s.
 */
function socketWire(
  socket: Net.Socket,
  options: { bytes: ReturnType<typeof reader>; heartbeatMs: number },
): Wire {
  const { bytes, heartbeatMs } = options
  let heard = true
  let unresponsive = false
  // The pieces of the message in progress, while `fragmented`.
  const fragments: Buffer[] = []
  let fragmented = false
  let fragmentType = 0
  let closeSent = false
  // One write a frame, since two small writes wait on the peer's delayed ACK. A brain that keeps
  // asking but reads no reply drops once four whole frames wait unsent.
  const send = (opcode: number, payload: Uint8Array) => {
    if (socket.destroyed) return
    if (socket.writableLength + payload.length > 4 * (maxFrameBytes + 14)) return socket.destroy()
    socket.write(frame(opcode, payload))
  }
  const beat = setInterval(() => {
    if (!heard) {
      unresponsive = true
      socket.destroy()
      return
    }
    heard = false
    send(0x9, new Uint8Array())
  }, heartbeatMs)
  beat.unref()
  socket.once('close', () => clearInterval(beat))

  /** The next whole frame in the input, or `undefined` for more bytes. Throws past the limit. */
  const take = () => {
    const input = bytes.input
    if (input.length < 2) return undefined
    const fin = (input[0]! & 0x80) !== 0
    const opcode = input[0]! & 0x0f
    const masked = (input[1]! & 0x80) !== 0
    let length = input[1]! & 0x7f
    let at = 2
    if (length === 126) {
      if (input.length < 4) return undefined
      length = input.readUInt16BE(2)
      at = 4
    } else if (length === 127) {
      if (input.length < 10) return undefined
      const long = input.readBigUInt64BE(2)
      if (long > BigInt(maxFrameBytes)) throw new Error('frame too long')
      length = Number(long)
      at = 10
    }
    if (length > maxFrameBytes) throw new Error('frame too long')
    const maskAt = at
    if (masked) at += 4
    if (input.length < at + length) return undefined
    const payload = Buffer.from(input.subarray(at, at + length))
    if (masked) for (let i = 0; i < length; i++) payload[i]! ^= input[maskAt + (i % 4)]!
    bytes.consume(at + length)
    return { fin, opcode, payload }
  }

  return {
    end() {
      clearInterval(beat)
      socket.destroy()
    },
    async next() {
      for (;;) {
        const got = take()
        if (!got) {
          if (!(await bytes.more())) throw new Error('dropped')
          continue
        }
        heard = true
        if (got.opcode === 0x9) send(0xa, got.payload)
        else if (got.opcode === 0x8) {
          if (!closeSent) {
            closeSent = true
            send(0x8, got.payload.subarray(0, 2))
          }
          socket.end()
          return undefined
        } else if (got.opcode === 0x1 || got.opcode === 0x2 || got.opcode === 0x0) {
          if (got.opcode !== 0x0) {
            fragments.length = 0
            fragmented = true
            fragmentType = got.opcode
          }
          if (!fragmented) throw new Error('bad continuation')
          fragments.push(got.payload)
          if (fragments.reduce((sum, piece) => sum + piece.length, 0) > maxFrameBytes)
            throw new Error('message too long')
          if (got.fin) {
            const message = Buffer.concat(fragments)
            fragments.length = 0
            fragmented = false
            if (fragmentType === 0x1) return message.toString('utf8')
          }
        }
      }
    },
    send: (text) => send(0x1, encoder.encode(text)),
    unresponsive: () => unresponsive,
  }
}

/**
 * One frame a line on stdin and stdout, as `zeptos hand --stdio`. JSON escapes every newline in a
 * frame.
 */
function linesWire(): Wire {
  const bytes = reader(process.stdin)
  return {
    end() {
      process.stdin.destroy()
    },
    async next() {
      for (;;) {
        const end = bytes.input.indexOf(0x0a)
        if (end >= 0) {
          const line = bytes.input.subarray(0, end).toString('utf8')
          bytes.consume(end + 1)
          return line
        }
        if (bytes.input.length > maxFrameBytes) throw new Error('line too long')
        if (!(await bytes.more())) return undefined
      }
    },
    send: (text) => void process.stdout.write(`${text}\n`),
    unresponsive: () => false,
  }
}

/** Thrown by {@link create} for an option `zeptos hand` refuses, with which as `reason`. */
export class InvalidOptionError extends Errors.BaseError {
  override readonly name = 'HandServer.InvalidOptionError'
  /** Which option `zeptos hand` refuses. */
  readonly reason: InvalidOptionError.Reason

  constructor(options: { details?: string | undefined; reason: InvalidOptionError.Reason }) {
    super('The hand server cannot start with these options.', {
      details: options.details ?? options.reason,
    })
    this.reason = options.reason
  }
}

/** Types of {@link InvalidOptionError}. */
export declare namespace InvalidOptionError {
  /**
   * `address`: `listen` is not an IP address and port. `listen-or-stdio`: not exactly one of them.
   * `not-loopback`: a plaintext listener must be loopback. `pricing`: the rules do not read.
   * `token`: `listen` without one.
   */
  type Reason = 'address' | 'listen-or-stdio' | 'not-loopback' | 'pricing' | 'token'
}

/** Thrown by {@link create} when the listener cannot bind its address, with Node's `code`. */
export class ListenError extends Errors.BaseError {
  override readonly name = 'HandServer.ListenError'
  /** Node's error code, such as `EADDRINUSE`. */
  readonly code: string

  constructor(options: { code: string }) {
    super('The hand server cannot listen on the address.', { details: options.code })
    this.code = options.code
  }
}
