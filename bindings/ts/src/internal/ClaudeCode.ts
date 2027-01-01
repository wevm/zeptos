/**
 * The `claude` processes of the `claudeCode()` provider, as the Zig SDK carries them
 * (`bindings/zig/sdk/claude_code.zig`), and `zeptos-claude-code.wasm`, which decides every line written to
 * `claude` and every byte of each response with the Zig SDK's code (`bindings/zig/sdk/claude_code/bridge.zig`).
 * The ABI is documented at the top of `bindings/zig/sdk/claude_code/wasm.zig`.
 *
 * One process serves one session, started on its first request and kept while the session sends
 * requests that extend what it holds. Each tool call Claude Code asks for is held until the
 * engine's next request carries its result. A response the engine cancels before its end
 * interrupts the turn. The process runs under Node with the host's environment minus the
 * module's `unset`, plus its `env` and the options' own, and its stderr is dropped.
 * @module
 */
import type * as ChildProcessModule from 'node:child_process'
import type * as FsPromises from 'node:fs/promises'
import type * as Stream from 'node:stream'

/** The longest line a process may write, `max_line_bytes` in `bindings/zig/sdk/claude_code.zig`. */
const maxLineBytes = 8 << 20
/** How long a probe waits for `initialize` to be answered, `probe_ms`. */
const probeMs = 30_000
/** The oldest Claude Code the bridge drives, `bridge.min_version`. */
const minVersion = [2, 1, 302] as const

/** A process with its stdin and stdout piped and its stderr dropped. */
type Child = ChildProcessModule.ChildProcessByStdio<Stream.Writable, Stream.Readable, null>

const decoder = new TextDecoder()
const encoder = new TextEncoder()

type Exports = {
  memory: WebAssembly.Memory
  zk_allocate(len: number): number
  zk_close(bridge: number): number
  zk_constants(): number
  zk_delete(bridge: number): void
  zk_exited(bridge: number): number
  zk_free(ptr: number, len: number): void
  zk_line(bridge: number, ptr: number, len: number): number
  zk_new(): number
  zk_probe(ptr: number, len: number): number
  zk_request(bridge: number, ptr: number, len: number, fresh: number): number
  zk_result_free(result: number): void
  zk_result_len(result: number): number
  zk_result_ptr(result: number): number
}

/** How to start `claude`. */
export type Options = {
  /** Arguments before Claude Code's own, for a `path` that launches it. */
  args?: readonly string[] | undefined
  /** The working directory of each process. @default the host's */
  cwd?: string | undefined
  /** Variables each process gets last, such as a gateway's `ANTHROPIC_BASE_URL`. */
  env?: Readonly<Record<string, string>> | undefined
  /** The program, a path or a name looked up on `PATH`. @default 'claude' */
  path?: string | undefined
}

/** What {@link probe} found. */
export type Status = {
  /** The account's email, when signed in and Claude Code named one. */
  email?: string | undefined
  /** Why the probe failed, for `failed`. */
  message?: string | undefined
  /**
   * `missing`: no `claude` on `PATH`. `signed-out`: it runs and holds no login. `ready`: it runs,
   * is signed in, and is new enough. `failed`: it did not answer, or is too old.
   */
  state: 'failed' | 'missing' | 'ready' | 'signed-out'
  /** The plan, such as `Claude Max`. */
  subscription?: string | undefined
  /** Claude Code's version, when it answered. */
  version?: string | undefined
}

/** A failed response: its status, its Messages API error body, and when to retry. */
type Failure = { body: string; resetsAt: number | null; status: number }

/** The result of one line or an exit. */
type Step = {
  event: 'end' | 'failed' | 'head' | 'none'
  failure: Failure | null
  sse: Uint8Array
  stdin: Uint8Array
}

type Constants = {
  env: [string, string][]
  probeArgs: string[]
  probeLine: string
  unset: string[]
}

/** The bridge module, instantiated once for every session of a host. */
type Module = {
  close(bridge: number): Uint8Array
  constants: Constants
  delete(bridge: number): void
  exited(bridge: number): Step
  line(bridge: number, bytes: Uint8Array): Step
  open(): number
  probe(line: Uint8Array): (Omit<Status, 'message' | 'state'> & { signedIn: boolean }) | null
  request(
    bridge: number,
    body: Uint8Array,
    fresh: string,
  ): { failure: Failure | null; start: string[] | null; stdin: Uint8Array; stop: boolean }
}

let loading: Promise<Module> | undefined

/** Reads and instantiates `zeptos-claude-code.wasm` from beside this module, once. */
function load(): Promise<Module> {
  loading ??= (async () => {
    const fs = process.getBuiltinModule('node:fs/promises') as typeof FsPromises
    const bytes = await fs.readFile(
      new URL(/* @vite-ignore */ './zeptos-claude-code.wasm', import.meta.url),
    )
    const { instance } = await WebAssembly.instantiate(bytes, {})
    return wrap(instance.exports as unknown as Exports)
  })()
  return loading
}

function wrap(x: Exports): Module {
  const copyIn = (bytes: Uint8Array) => {
    const ptr = bytes.length === 0 ? 0 : x.zk_allocate(bytes.length)
    if (bytes.length > 0 && ptr === 0) throw new Error('zeptos-claude-code.wasm is out of memory')
    new Uint8Array(x.memory.buffer, ptr, bytes.length).set(bytes)
    return { free: () => bytes.length > 0 && x.zk_free(ptr, bytes.length), ptr }
  }
  const take = (result: number) => {
    if (result === 0) throw new Error('zeptos-claude-code.wasm failed')
    const bytes = new Uint8Array(x.memory.buffer, x.zk_result_ptr(result), x.zk_result_len(result))
    const copy = bytes.slice()
    x.zk_result_free(result)
    return copy
  }
  // A header line, then the bytes for stdin, then the response's.
  const step = (bytes: Uint8Array): Step => {
    const end = bytes.indexOf(10)
    const head = JSON.parse(decoder.decode(bytes.subarray(0, end)))
    const stdin = bytes.subarray(end + 1, end + 1 + head.stdin)
    return {
      event: head.event,
      failure: head.failure,
      sse: bytes.subarray(end + 1 + head.stdin),
      stdin,
    }
  }
  return {
    close: (bridge) => take(x.zk_close(bridge)),
    constants: JSON.parse(decoder.decode(take(x.zk_constants()))),
    delete: (bridge) => x.zk_delete(bridge),
    exited: (bridge) => step(take(x.zk_exited(bridge))),
    line(bridge, line) {
      const arg = copyIn(line)
      try {
        return step(take(x.zk_line(bridge, arg.ptr, line.length)))
      } finally {
        arg.free()
      }
    },
    open() {
      const bridge = x.zk_new()
      if (bridge === 0) throw new Error('zeptos-claude-code.wasm is out of memory')
      return bridge
    },
    probe(line) {
      const arg = copyIn(line)
      try {
        return JSON.parse(decoder.decode(take(x.zk_probe(arg.ptr, line.length))))
      } finally {
        arg.free()
      }
    },
    request(bridge, body, fresh) {
      const arg = copyIn(body)
      const ids = copyIn(encoder.encode(fresh))
      try {
        const bytes = take(x.zk_request(bridge, arg.ptr, body.length, ids.ptr))
        const end = bytes.indexOf(10)
        const head = JSON.parse(decoder.decode(bytes.subarray(0, end)))
        return { ...head, stdin: bytes.subarray(end + 1) }
      } finally {
        arg.free()
        ids.free()
      }
    },
  }
}

/** The environment of a process: the host's, minus `unset`, plus `env` and the options' own. */
function environment(module: Module, options: Options): Record<string, string> {
  const env: Record<string, string> = {}
  for (const [name, value] of Object.entries(process.env))
    if (value !== undefined && !module.constants.unset.includes(name)) env[name] = value
  for (const [name, value] of module.constants.env) env[name] = value
  return { ...env, ...options.env }
}

/** The path of `name`: itself when it names a directory, else the first match on `PATH`. */
async function resolve(name: string, env: Record<string, string>): Promise<string | undefined> {
  if (name.includes('/')) return name
  const fs = process.getBuiltinModule('node:fs/promises') as typeof FsPromises
  for (const dir of (env.PATH ?? '').split(':')) {
    if (dir.length === 0) continue
    const path = `${dir}/${name}`
    if (
      await fs.access(path, fs.constants.X_OK).then(
        () => true,
        () => false,
      )
    )
      return path
  }
  return undefined
}

/** A process's stdout as lines, read one at a time. `null` once it exited. */
type Lines = { next(): Promise<Uint8Array | null> }

function lines(child: Child): Lines {
  const queue: (Uint8Array | null)[] = []
  let waiting: ((line: Uint8Array | null) => void) | undefined
  let buffered = new Uint8Array(0)
  let done = false
  const push = (line: Uint8Array | null) => {
    if (done) return
    if (line === null) done = true
    if (waiting) {
      const w = waiting
      waiting = undefined
      w(line)
    } else queue.push(line)
  }
  child.stdout.on('data', (chunk: Uint8Array) => {
    const joined = new Uint8Array(buffered.length + chunk.length)
    joined.set(buffered)
    joined.set(chunk, buffered.length)
    let start = 0
    for (let end = joined.indexOf(10); end >= 0; end = joined.indexOf(10, start)) {
      push(joined.slice(start, end))
      start = end + 1
    }
    buffered = joined.slice(start)
    // A line past `maxLineBytes` ends the process: the bridge cannot read the rest.
    if (buffered.length > maxLineBytes) {
      child.kill()
      push(null)
    }
  })
  child.once('close', () => push(null))
  child.once('error', () => push(null))
  return {
    next() {
      if (queue.length > 0) return Promise.resolve(queue.shift() ?? null)
      if (done) return Promise.resolve(null)
      return new Promise((resolve) => {
        waiting = resolve
      })
    },
  }
}

/** One session's `claude` and its bridge. */
type Process = {
  bridge: number
  child?: Child | undefined
  lines?: Lines | undefined
}

/** The processes of one provider's sessions. */
export type Host = {
  /** Sends one Messages request of `session` and returns its response. */
  send(session: string, body: Uint8Array, signal: AbortSignal): Promise<Response>
}

/** Returns a {@link Host} that starts `claude` as `options` say. */
export function create(options: Options = {}): Host {
  const processes = new Map<string, Process>()

  const stop = (p: Process) => {
    const child = p.child
    p.child = undefined
    p.lines = undefined
    if (!child) return
    // Closing stdin asks Claude Code to exit, and the kill reaps it.
    child.stdin.end()
    child.kill()
  }

  // Writes the lines for stdin. A write to an exited process is dropped: its end is read next.
  const write = (p: Process, bytes: Uint8Array) => {
    if (bytes.length === 0 || !p.child || p.child.stdin.destroyed) return
    p.child.stdin.write(bytes)
  }

  // Reads one line and feeds it to the bridge. A process that exited reports `exited`.
  const next = async (module: Module, p: Process): Promise<Step> => {
    const line = p.lines ? await p.lines.next() : null
    if (line === null) {
      stop(p)
      return module.exited(p.bridge)
    }
    const step = module.line(p.bridge, line)
    write(p, step.stdin)
    return step
  }

  const spawn = async (module: Module, p: Process, args: readonly string[]) => {
    const env = environment(module, options)
    const program = await resolve(options.path ?? 'claude', env)
    if (program === undefined) return false
    const ChildProcess = process.getBuiltinModule('node:child_process') as typeof ChildProcessModule
    const child = ChildProcess.spawn(program, [...(options.args ?? []), ...args], {
      cwd: options.cwd,
      env,
      stdio: ['pipe', 'pipe', 'ignore'],
    })
    child.stdin.on('error', () => {})
    p.child = child
    p.lines = lines(child)
    return true
  }

  return {
    async send(session, body, signal) {
      const module = await load()
      let p = processes.get(session)
      if (!p) {
        const created: Process = { bridge: module.open() }
        p = created
        processes.set(session, created)
        // A disposed session stops its process and frees its bridge.
        signal.addEventListener(
          'abort',
          () => {
            stop(created)
            processes.delete(session)
            module.delete(created.bridge)
          },
          { once: true },
        )
      }
      const process_ = p

      const plan = module.request(
        process_.bridge,
        body,
        `${crypto.randomUUID()}${crypto.randomUUID()}`,
      )
      if (plan.stop) stop(process_)
      if (plan.start && !(await spawn(module, process_, plan.start))) {
        module.exited(process_.bridge)
        return failed({
          body: JSON.stringify({
            error: {
              message: 'Claude Code is not installed: `claude` is not on PATH.',
              type: 'api_error',
            },
            type: 'error',
          }),
          resetsAt: null,
          status: 503,
        })
      }
      if (plan.failure) return failed(plan.failure)
      write(process_, plan.stdin)

      while (true) {
        const step = await next(module, process_)
        if (step.event === 'failed') return failed(step.failure ?? undefined)
        if (step.event !== 'head') continue
        const first = step.sse
        let ended = false
        const body = new ReadableStream<Uint8Array>({
          cancel() {
            if (ended) return
            ended = true
            write(process_, module.close(process_.bridge))
          },
          async pull(controller) {
            while (true) {
              const s = await next(module, process_)
              if (s.sse.length > 0) controller.enqueue(s.sse.slice())
              if (s.event === 'end') {
                ended = true
                write(process_, module.close(process_.bridge))
                return controller.close()
              }
              if (s.sse.length > 0) return
            }
          },
          start(controller) {
            if (first.length > 0) controller.enqueue(first.slice())
          },
        })
        return new Response(body, { headers: { 'content-type': 'text/event-stream' }, status: 200 })
      }
    },
  }
}

/** A failed response. Claude Code retried the call itself, so the engine retries none of it. */
function failed(failure: Failure | undefined): Response {
  const f = failure ?? {
    body: '{"type":"error","error":{"type":"api_error","message":"Claude Code failed."}}',
    resetsAt: null,
    status: 500,
  }
  const headers: Record<string, string> = { 'x-should-retry': 'false' }
  if (f.resetsAt !== null)
    headers['retry-after-ms'] = String(
      Math.max(0, f.resetsAt - Math.floor(Date.now() / 1000)) * 1000,
    )
  return new Response(f.body, { headers, status: f.status })
}

/** Starts `claude`, sends only `initialize`, and reads its version and login. Calls no model. */
export async function probe(options: Options = {}): Promise<Status> {
  const module = await load()
  const env = environment(module, options)
  const program = await resolve(options.path ?? 'claude', env)
  if (program === undefined) return { state: 'missing' }
  const ChildProcess = process.getBuiltinModule('node:child_process') as typeof ChildProcessModule
  const child = ChildProcess.spawn(
    program,
    [...(options.args ?? []), ...module.constants.probeArgs],
    {
      cwd: options.cwd,
      env,
      stdio: ['pipe', 'pipe', 'ignore'],
    },
  )
  child.stdin.on('error', () => {})
  const exited: Status = { message: 'Claude Code exited at start.', state: 'failed' }
  try {
    child.stdin.write(module.constants.probeLine)
    const read = lines(child)
    let timer: ReturnType<typeof setTimeout> | undefined
    const timeout = new Promise<'timeout'>((resolve) => {
      timer = setTimeout(() => resolve('timeout'), probeMs)
    })
    const answer = (async () => {
      while (true) {
        const line = await read.next()
        if (line === null) return null
        const status = module.probe(line)
        if (status) return status
      }
    })()
    const found = await Promise.race([answer, timeout]).finally(() => clearTimeout(timer))
    if (found === 'timeout')
      return { message: 'Claude Code did not answer within 30 seconds.', state: 'failed' }
    if (found === null) return exited
    const version = /^(\d+)\.(\d+)\.(\d+)/.exec(found.version ?? '')
    if (!version) return { message: 'Claude Code did not report its version.', state: 'failed' }
    const parts = version.slice(1, 4).map(Number)
    const old = parts.findIndex((n, i) => n !== minVersion[i])
    if (old >= 0 && (parts[old] ?? 0) < minVersion[old]!)
      return {
        message: `Claude Code ${found.version} is too old: ${minVersion.join('.')} or later is needed. Run \`claude update\`.`,
        state: 'failed',
        version: found.version,
      }
    return {
      email: found.email ?? undefined,
      state: found.signedIn ? 'ready' : 'signed-out',
      subscription: found.subscription ?? undefined,
      version: found.version ?? undefined,
    }
  } catch {
    return exited
  } finally {
    child.stdin.end()
    child.kill()
  }
}
