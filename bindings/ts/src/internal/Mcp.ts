/**
 * The MCP servers of one session for the `mcp()` plugin: the processes and connections, as the
 * native host carries them (`src/host/mcp.zig`), and `zeptos-mcp.wasm`, which renders every
 * message and header and reads every answer with the Zig SDK's code (`src/mcp/client.zig`). The
 * ABI is documented at the top of `src/mcp/wasm.zig`.
 *
 * {@link connect} opens each server in the 2026-07-28 era and falls back to the 2025 era when the
 * server refuses `server/discover`. It then lists the server's tools, page by page. A stdio server
 * runs under Node with the host's environment and its own `env`, and its stderr is dropped, as
 * Codex CLI drops it. A request the server sends gets `-32601`, and a line that is no JSON-RPC
 * message is skipped. A stdio server that ends on `server/discover` is started again, and one
 * silent for `probeMs` keeps its process. Both then open in the 2025 era. A server hears of a call
 * that its caller gave up from `notifications/cancelled`, or, in the 2026-07-28 era over HTTP, from
 * the closed response. A 2025 server over HTTP that forgot its session gets a new one, and each call
 * it refused with 404 is sent once more.
 *
 * Two differences from the native host: a call sends the input as `JSON.stringify` writes it,
 * since a plugin receives the parsed input. A deadline here bounds only the messages that open a
 * server, since the client's `deadlines.toolMs` ends a call through its signal.
 * @module
 */
import type * as FsPromises from 'node:fs/promises'

import * as Errors from '../Errors.js'

/** The most bytes one message holds, `max_message_bytes` in `src/host/mcp.zig`. */
const maxMessageBytes = 8 << 20
/** The most pages of `tools/list` one server sends, `max_pages`. */
const maxPages = 64
/** The most tools a session offers, `max_tools`. */
const maxTools = 1024
/** The most servers a session opens, `max_servers`. */
const maxServers = 32
/** The deadline of each message that opens a server, `default_open_ms`. */
const openMs = 300_000
/** How long an exited server's stdout may still deliver an answer. */
const exitMs = 100
/** The longest wait for a stdio server's answer to `server/discover`, `probe_ms`. */
const probeMs = 60_000
/** The deadline of the notice of a given up call over HTTP, `post_notice_ms`. */
const postNoticeMs = 2_000
/** How long a server has to exit before it is killed, `stop_ms`. */
const stopMs = 2_000
/** The method of the notice that a call is over. */
const withdrawn = 'notifications/cancelled'

const decoder = new TextDecoder()
const encoder = new TextEncoder()

type Exports = {
  memory: WebAssembly.Memory
  zm_allocate(len: number): number
  zm_body(typePtr: number, typeLen: number, ptr: number, len: number): number
  zm_free(ptr: number, len: number): void
  zm_headers(
    era: number,
    methodPtr: number,
    methodLen: number,
    sessionPtr: number,
    sessionLen: number,
    call: number,
    namePtr: number,
    nameLen: number,
    argumentsPtr: number,
    argumentsLen: number,
    schemaPtr: number,
    schemaLen: number,
  ): number
  zm_instructions(ptr: number, len: number): number
  zm_message(
    era: number,
    id: bigint,
    methodPtr: number,
    methodLen: number,
    params: number,
    aPtr: number,
    aLen: number,
    bPtr: number,
    bLen: number,
  ): number
  zm_read(ptr: number, len: number): number
  zm_result_free(result: number): void
  zm_result_len(result: number): number
  zm_result_ptr(result: number): number
  zm_tools(serverPtr: number, serverLen: number, ptr: number, len: number): number
  zm_valid_server(ptr: number, len: number): number
}

/** How to reach one server: a command to start, or a URL to POST to. */
export type Server = {
  /** The arguments of `command`. */
  args?: readonly string[] | undefined
  /** The program a stdio server runs. */
  command?: string | undefined
  /** Variables the stdio server gets besides the host's. */
  env?: Readonly<Record<string, string>> | undefined
  /** Headers each HTTP request sends besides the protocol's, such as `authorization`. */
  headers?: Readonly<Record<string, string>> | undefined
  /** The name the model's tool names carry: `[A-Za-z0-9_-]`, at most 64 bytes. */
  name: string
  /** The endpoint of a Streamable HTTP server. */
  url?: string | undefined
}

/** An MCP tool as the session offers it. */
export type Tool = {
  /** The server's description of the tool. */
  description: string
  /** The JSON Schema of the tool's arguments. */
  inputSchema: Readonly<Record<string, unknown>>
  /** The model's name, `mcp__<server>__<tool>`. */
  name: string
  /** The name of the server that serves the tool. */
  server: string
}

/** The servers of one session. */
export type Mcp = {
  /** Calls the tool the model names `name`, and returns the server's `CallToolResult` text. */
  call(options: { input: unknown; name: string; signal: AbortSignal }): Promise<string>
  /** Stops every stdio server. */
  close(): void
  /** Each server's name and instructions, in config order. */
  servers: readonly { instructions: string; name: string }[]
  /** The servers' tools in server order, each server's in its listed order. */
  tools: readonly Tool[]
}

type Era = 0 | 1

type Message = {
  error: { code: number; message: string } | null
  id: number | null
  method: string | null
  /** The `result` member's bytes as the server wrote them, or undefined. */
  result: string | undefined
}

/** One page of `tools/list` as `zm_tools` reads it. */
type Page = {
  next: string | null
  tools: readonly PageTool[]
}

/** One tool of a `tools/list` page, with the server's own name for it in `tool`. */
type PageTool = {
  description: string
  inputSchema: Record<string, unknown>
  /** An `x-mcp-header` breaks the specification's rules, so a modern HTTP client drops the tool. */
  invalidHeaders?: true
  name: string
  tool: string
}

/** One way to exchange messages with a server. */
type Transport = {
  close(): void
  /** Sends a notification. */
  notify(options: { body: string; method: string; signal: AbortSignal }): Promise<void>
  /** Sends request `id` and returns its response, or null when the server refused it. */
  request(options: {
    body: string
    call?: { arguments: string; name: string; schema: string } | undefined
    id: number
    method: string
    signal?: AbortSignal | undefined
    /** Renders the notice that the caller gave the request up. Only a call has one. */
    withdrawal?: (() => string) | undefined
  }): Promise<Message | null>
}

/** The client module's exports. */
export type Module = {
  /** The instance's exports, typed as `src/mcp/wasm.zig` declares them. */
  exports: Exports
}

/** Reads `zeptos-mcp.wasm` from beside this module, or `undefined` without a filesystem. */
export async function compile(): Promise<WebAssembly.Module | undefined> {
  const fs = (
    globalThis as { process?: { getBuiltinModule?: (name: string) => unknown } }
  ).process?.getBuiltinModule?.('node:fs/promises') as typeof FsPromises | undefined
  if (!fs) return undefined
  return WebAssembly.compile(
    await fs.readFile(new URL(/* @vite-ignore */ './zeptos-mcp.wasm', import.meta.url)),
  )
}

/** Instantiates `module`. */
export async function load(module: WebAssembly.Module): Promise<Module> {
  return {
    exports: (await WebAssembly.instantiate(module, {})).exports as unknown as Exports,
  }
}

/** Opens every server and lists its tools. Throws {@link ConnectError}. */
export async function connect(
  module: Module,
  options: { servers: readonly Server[] },
): Promise<Mcp> {
  const client = bridge(module)
  if (options.servers.length > maxServers) throw new ConnectError({ reason: 'invalid-server' })

  const connections: Connection[] = []
  try {
    for (const server of options.servers) {
      if (!client.validServer(server.name)) throw new ConnectError({ reason: 'invalid-server' })
      if (connections.some((c) => c.name === server.name))
        throw new ConnectError({ reason: 'invalid-server' })
      connections.push(await open(client, server))
    }
  } catch (error) {
    for (const c of connections) c.transport.close()
    throw error
  }

  const tools: (Tool & { connection: Connection; schema: string; tool: string })[] = []
  for (const connection of connections)
    for (const tool of connection.tools) {
      if (tools.length === maxTools) throw closed(connections, 'too-many-tools')
      if (tools.some((t) => t.name === tool.name)) throw closed(connections, 'tool-name-collision')
      tools.push({
        connection,
        description: tool.description,
        inputSchema: tool.inputSchema,
        name: tool.name,
        schema: JSON.stringify(tool.inputSchema),
        server: connection.name,
        tool: tool.tool,
      })
    }

  return {
    async call(call) {
      const found = tools.find((t) => t.name === call.name)
      if (!found) throw new Error(`No MCP tool named ${call.name} is available.`)
      const c = found.connection
      const args = JSON.stringify(call.input ?? {})
      const message = await c
        .request('tools/call', {
          call: { arguments: args, name: found.tool, schema: found.schema },
          signal: call.signal,
        })
        .catch((error: unknown) => {
          const reason = error instanceof ConnectError ? error.reason : 'connect-failed'
          throw new Error(`The MCP server ${c.name} failed: ${reason}.`)
        })
      if (message.error)
        throw new Error(`MCP error ${message.error.code}: ${message.error.message}`)
      if (message.result === undefined) throw new Error(`The MCP server ${c.name} sent no result.`)
      return message.result
    },
    close() {
      for (const c of connections) c.transport.close()
    },
    servers: connections.map((c) => ({ instructions: c.instructions, name: c.name })),
    tools: tools.map((t) => ({
      description: t.description,
      inputSchema: t.inputSchema,
      name: t.name,
      server: t.server,
    })),
  }
}

/** What a request sends besides its method. */
type RequestOptions = {
  /** The tool call of a `tools/call` request. */
  call?: { arguments: string; name: string; schema: string } | undefined
  /** The cursor of the `tools/list` page to read. */
  cursor?: string | undefined
  /** Aborts the request. */
  signal?: AbortSignal | undefined
}

/** One open server. */
type Connection = {
  instructions: string
  name: string
  /** Sends a request in the server's era and returns its response. */
  request(method: string, options: RequestOptions): Promise<Message>
  tools: Page['tools']
  transport: Transport
}

function closed(connections: readonly Connection[], reason: ConnectError.Reason) {
  for (const c of connections) c.transport.close()
  return new ConnectError({ reason })
}

/** Opens `server`: the transport, the handshake with its fallback, and the tool pages. */
async function open(client: Client, server: Server): Promise<Connection> {
  const start = () => {
    if (server.command !== undefined && server.url === undefined) return stdio(client, server)
    if (server.url !== undefined && server.command === undefined)
      return http(client, server, () => nextId++)
    throw new ConnectError({ reason: 'invalid-server' })
  }

  let nextId = 1
  let transport = start()
  let era: Era = 0
  const request = async (method: string, options: RequestOptions = {}) => {
    const { call, cursor } = options
    const probe = method === 'server/discover' && server.command !== undefined
    // Only a tool call has a signal of its own.
    const signal = call ? options.signal : AbortSignal.timeout(probe ? probeMs : openMs)
    const id = nextId++
    const params = (() => {
      if (call) return 3
      if (method === 'initialize') return 1
      if (cursor !== undefined) return 2
      return 0
    })()
    const body = client.message({
      a: call?.name ?? cursor ?? '',
      b: call?.arguments ?? '',
      era,
      id,
      method,
      params,
    })
    // The server hears of a call that its caller gave up, so that it can stop the work.
    const withdrawal = () =>
      client.message({ a: `${id}`, b: '', era, id: -1, method: withdrawn, params: 4 })
    const message = await transport.request({
      body,
      call,
      id,
      method,
      signal,
      withdrawal: call ? withdrawal : undefined,
    })
    // A refusal of discovery leads to the 2025 era. Any other refusal fails the call.
    if (message === null || (method === 'server/discover' && message.result === undefined))
      return null
    return message
  }

  try {
    const discovered = await request('server/discover').catch((error: unknown) => {
      const reason = error instanceof ConnectError ? error.reason : undefined
      if (server.command === undefined) throw error
      if (reason === 'timed-out') return null
      if (reason !== 'connect-failed') throw error
      transport.close()
      transport = start()
      return null
    })
    const instructions = await (async () => {
      if (discovered?.result !== undefined) return client.instructions(discovered.result)
      era = 1
      const opened = await request('initialize')
      if (opened?.result === undefined) throw new ConnectError({ reason: 'server-refused' })
      const method = 'notifications/initialized'
      await transport.notify({
        body: client.message({ a: '', b: '', era, id: -1, method, params: 0 }),
        method,
        signal: AbortSignal.timeout(openMs),
      })
      return client.instructions(opened.result)
    })()

    const tools: PageTool[] = []
    let cursor: string | undefined
    for (let page = 0; ; page++) {
      if (page === maxPages) throw new ConnectError({ reason: 'too-many-tools' })
      const listed = await request('tools/list', cursor === undefined ? {} : { cursor })
      if (listed?.result === undefined) throw new ConnectError({ reason: 'server-refused' })
      const read = client.tools(server.name, listed.result)
      if (tools.length + read.tools.length > maxTools)
        throw new ConnectError({ reason: 'too-many-tools' })
      const mirrors = server.url !== undefined && era === 0
      tools.push(...read.tools.filter((tool) => !mirrors || !tool.invalidHeaders))
      if (read.next === null) break
      cursor = read.next
    }

    return {
      instructions,
      name: server.name,
      async request(method, options) {
        const message = await request(method, options)
        if (message === null) throw new ConnectError({ reason: 'server-refused' })
        return message
      },
      tools,
      transport,
    }
  } catch (error) {
    transport.close()
    throw error
  }
}

/** The error of a request whose signal ended it: its deadline, or a cancel. */
function aborted(signal: AbortSignal) {
  const { reason } = signal as { reason?: { name?: string } | undefined }
  return new ConnectError({ reason: reason?.name === 'TimeoutError' ? 'timed-out' : 'cancelled' })
}

/** A stdio server: newline-delimited JSON-RPC on the stdin and stdout of a Node child process. */
function stdio(client: Client, server: Server): Transport {
  const ChildProcess = process.getBuiltinModule('node:child_process')
  const child = ChildProcess.spawn(server.command ?? '', [...(server.args ?? [])], {
    env: { ...process.env, ...server.env },
    stdio: ['pipe', 'pipe', 'ignore'],
  })
  // The responses each pending request waits for, by id.
  const pending = new Map<number, { reject(error: Error): void; resolve(m: Message): void }>()
  let failure: ConnectError | undefined

  const fail = (reason: ConnectError.Reason) => {
    failure ??= new ConnectError({ reason })
    for (const p of pending.values()) p.reject(failure)
    pending.clear()
  }
  child.once('error', () => fail('connect-failed'))
  // The pipe may still hold an answer after the exit. A descendant can keep it open for good, so
  // the wait for its end is short.
  child.once('exit', () => {
    setTimeout(() => fail('connect-failed'), exitMs)
  })
  child.stdin.on('error', () => fail('connect-failed'))

  let buffered = ''
  child.stdout.setEncoding('utf8')
  child.stdout.once('end', () => {
    // The last line may lack its line break.
    if (!failure && buffered.length > 0) receive(buffered)
    fail('connect-failed')
  })
  child.stdout.on('data', (chunk: string) => {
    // A failed server keeps nothing more of what it writes.
    if (failure) return
    buffered += chunk
    for (let end = buffered.indexOf('\n'); end >= 0; end = buffered.indexOf('\n')) {
      const line = buffered.slice(0, end).replace(/\r$/, '')
      buffered = buffered.slice(end + 1)
      if (line.length > 0) receive(line)
    }
    if (buffered.length <= maxMessageBytes) return
    buffered = ''
    fail('invalid-message')
  })

  const receive = (line: string) => {
    const message = client.read(line)
    if (!message) return
    if (message.method !== null) {
      if (message.id !== null)
        write(
          `{"jsonrpc":"2.0","id":${message.id},"error":{"code":-32601,"message":"Method not found"}}`,
        )
      return
    }
    if (message.id === null) return
    const waiting = pending.get(message.id)
    pending.delete(message.id)
    waiting?.resolve(message)
  }

  const write = (line: string) => {
    if (failure) throw failure
    if (child.stdin.writable) child.stdin.write(`${line}\n`)
  }

  return {
    close() {
      fail('connect-failed')
      if (child.exitCode !== null || child.signalCode !== null) return
      // Closing stdin asks the server to exit, and SIGTERM ends one that does not. A server that
      // ignores both would keep this process from its own exit, so SIGKILL follows.
      child.stdin.end()
      child.kill()
      const timer = setTimeout(() => child.kill('SIGKILL'), stopMs)
      child.once('exit', () => clearTimeout(timer))
    },
    async notify(options) {
      write(options.body)
    },
    request(options) {
      return new Promise<Message>((resolve, reject) => {
        if (failure) return reject(failure)
        const { signal } = options
        if (signal?.aborted) return reject(aborted(signal))
        pending.set(options.id, { reject, resolve })
        signal?.addEventListener(
          'abort',
          () => {
            // A call that ended keeps its listener until the signal goes.
            if (!pending.delete(options.id)) return
            reject(aborted(signal))
            if (options.withdrawal) write(options.withdrawal())
          },
          { once: true },
        )
        write(options.body)
      })
    },
  }
}

/** A Streamable HTTP server: one POST a message, answered with JSON or an event stream. */
function http(client: Client, server: Server, takeId: () => number): Transport {
  // The legacy session the server named, which each later request names.
  let session = ''
  // Settles once the call that replaces a forgotten session ends.
  let renewing: Promise<unknown> | undefined
  let era: Era = 0
  const configured = (() => {
    try {
      return new Headers({ ...server.headers })
    } catch {
      throw new ConnectError({ reason: 'invalid-server' })
    }
  })()

  const post = async (options: {
    body: string
    call?: { arguments: string; name: string; schema: string } | undefined
    method: string
    session: string
    signal?: AbortSignal | undefined
  }) => {
    // The era follows the messages: an `initialize` and everything after it are the 2025 era's.
    if (options.method === 'initialize') era = 1
    const headers = new Headers({ 'content-type': 'application/json' })
    for (const [name, value] of client.headers({
      call: options.call,
      era,
      method: options.method,
      session: options.session,
    }))
      headers.append(name, value)
    configured.forEach((value, name) => headers.append(name, value))
    const failed = () => {
      if (options.signal?.aborted) throw aborted(options.signal)
      throw new ConnectError({ reason: 'connect-failed' })
    }
    const response = await fetch(server.url ?? '', {
      body: options.body,
      headers,
      method: 'POST',
      redirect: 'manual',
      ...(options.signal ? { signal: options.signal } : {}),
    }).catch(failed)
    const text = await read(response).catch(failed)
    if (text === undefined) throw new ConnectError({ reason: 'invalid-message' })
    return {
      contentType: response.headers.get('content-type') ?? '',
      session: response.headers.get('mcp-session-id') ?? '',
      status: response.status,
      text,
    }
  }

  const answerTo = (id: number, answer: { contentType: string; text: string }) => {
    for (const bytes of client.body(answer.contentType, answer.text)) {
      const message = client.read(bytes)
      if (message?.id === id) return message
    }
    return undefined
  }

  /**
   * Opens a session in place of `forgotten` and returns its name. A call that waited for another
   * one's renewal takes that session. The old name stays until the new session is open.
   */
  const renew = async (forgotten: string, signal: AbortSignal | undefined) => {
    while (renewing) await until(renewing, signal)
    if (session !== forgotten) return session
    const opening = (async () => {
      const id = takeId()
      const message = { a: '', b: '', era: 1 } as const
      const body = client.message({ ...message, id, method: 'initialize', params: 1 })
      const opened = await post({ body, method: 'initialize', session: '', signal })
      if (answerTo(id, opened)?.result === undefined || opened.session === '')
        throw new ConnectError({ reason: 'server-refused' })
      const method = 'notifications/initialized'
      const notice = client.message({ ...message, id: -1, method, params: 0 })
      await post({ body: notice, method, session: opened.session, signal })
      session = opened.session
      return session
    })()
    renewing = opening
      .catch(() => {})
      .then(() => {
        renewing = undefined
      })
    return opening
  }

  return {
    close() {},
    async notify(options) {
      await post({ ...options, session })
    },
    async request(options) {
      const send = (named: string) =>
        post({ ...options, session: named }).catch((error: unknown) => {
          // A 2026-07-28 server takes the closed response as the cancel. An older one works on.
          if (options.withdrawal && era === 1)
            void post({
              body: options.withdrawal(),
              method: withdrawn,
              session: named,
              signal: AbortSignal.timeout(postNoticeMs),
            }).catch(() => {})
          throw error
        })
      const named = session
      const answer = await (async () => {
        const first = await send(named)
        if (first.status !== 404 || era !== 1 || named === '') return first
        return send(await renew(named, options.signal))
      })()
      // `initialize` names the session. A late answer of a forgotten one would bring its name back.
      if (named === '') session = answer.session
      const message = answerTo(options.id, answer)
      if (message) return message
      // A refusal without a JSON-RPC body, such as the legacy server's HTTP 400 to discovery.
      if (answer.status >= 400) return null
      throw new ConnectError({ reason: 'invalid-message' })
    },
  }
}

/** Waits for `promise`, or throws once `signal` aborts. */
async function until(promise: Promise<unknown>, signal: AbortSignal | undefined): Promise<void> {
  if (!signal) return void (await promise)
  await new Promise<void>((resolve, reject) => {
    const abort = () => reject(aborted(signal))
    if (signal.aborted) return abort()
    signal.addEventListener('abort', abort, { once: true })
    void promise.then(() => {
      signal.removeEventListener('abort', abort)
      resolve()
    })
  })
}

/**
 * The text of a response's body, or `undefined` once it passes `maxMessageBytes`. A server may
 * write without end, so the rest of a longer body is not read.
 */
async function read(response: Response): Promise<string | undefined> {
  if (!response.body) return ''
  const reader = response.body.getReader()
  const bytes = new TextDecoder()
  let length = 0
  let text = ''
  for (;;) {
    const { done, value } = await reader.read()
    if (done) return text + bytes.decode()
    length += value.length
    if (length > maxMessageBytes) {
      await reader.cancel()
      return undefined
    }
    text += bytes.decode(value, { stream: true })
  }
}

/** The calls into the module, each copying its strings in and its result out. */
type Client = ReturnType<typeof bridge>

function bridge(module: Module) {
  const e = module.exports

  /** Copies `text` into the module and returns its pointer and length, freed by `free`. */
  const put = (text: string) => {
    const bytes = encoder.encode(text)
    if (bytes.length === 0) return { free() {}, len: 0, ptr: 0 }
    const ptr = e.zm_allocate(bytes.length) >>> 0
    if (ptr === 0) throw new ConnectError({ reason: 'out-of-memory' })
    new Uint8Array(e.memory.buffer, ptr, bytes.length).set(bytes)
    return { free: () => e.zm_free(ptr, bytes.length), len: bytes.length, ptr }
  }

  /** Runs `fn` on copies of `texts`, and reads and frees the result, or returns undefined. */
  const take = (texts: readonly string[], fn: (args: readonly number[]) => number) => {
    const copies = texts.map(put)
    try {
      const result = fn(copies.flatMap((c) => [c.ptr, c.len]))
      if (result === 0) return undefined
      const len = e.zm_result_len(result)
      // The pointer of an empty result points nowhere, and no view may start there.
      const text =
        len === 0
          ? ''
          : decoder.decode(new Uint8Array(e.memory.buffer, e.zm_result_ptr(result) >>> 0, len))
      e.zm_result_free(result)
      return text
    } finally {
      for (const c of copies) c.free()
    }
  }

  return {
    body(contentType: string, body: string): readonly string[] {
      const text = take([contentType, body], (a) => e.zm_body(a[0]!, a[1]!, a[2]!, a[3]!))
      return text === undefined ? [] : (JSON.parse(text) as readonly string[])
    },
    headers(options: {
      call: { arguments: string; name: string; schema: string } | undefined
      era: Era
      method: string
      session: string
    }): readonly [string, string][] {
      const call = options.call
      const text = take(
        [
          options.method,
          options.session,
          call?.name ?? '',
          call?.arguments ?? '',
          call?.schema ?? '',
        ],
        (a) =>
          e.zm_headers(
            options.era,
            a[0]!,
            a[1]!,
            a[2]!,
            a[3]!,
            call ? 1 : 0,
            a[4]!,
            a[5]!,
            a[6]!,
            a[7]!,
            a[8]!,
            a[9]!,
          ),
      )
      if (text === undefined) throw new ConnectError({ reason: 'out-of-memory' })
      return JSON.parse(text) as readonly [string, string][]
    },
    instructions(result: string): string {
      const text = take([result], (a) => e.zm_instructions(a[0]!, a[1]!))
      if (text === undefined) throw new ConnectError({ reason: 'invalid-message' })
      return text
    },
    message(options: {
      a: string
      b: string
      era: Era
      id: number
      method: string
      params: number
    }): string {
      const text = take([options.method, options.a, options.b], (a) =>
        e.zm_message(
          options.era,
          BigInt(options.id),
          a[0]!,
          a[1]!,
          options.params,
          a[2]!,
          a[3]!,
          a[4]!,
          a[5]!,
        ),
      )
      if (text === undefined) throw new ConnectError({ reason: 'out-of-memory' })
      return text
    },
    read(bytes: string): Message | undefined {
      const text = take([bytes], (a) => e.zm_read(a[0]!, a[1]!))
      if (text === undefined) return undefined
      const end = text.indexOf('\n')
      const head = JSON.parse(text.slice(0, end)) as Omit<Message, 'result'> & { result: boolean }
      return {
        error: head.error,
        id: head.id,
        method: head.method,
        result: head.result ? text.slice(end + 1) : undefined,
      }
    },
    tools(server: string, result: string): Page {
      const text = take([server, result], (a) => e.zm_tools(a[0]!, a[1]!, a[2]!, a[3]!))
      if (text === undefined) throw new ConnectError({ reason: 'invalid-message' })
      return JSON.parse(text) as Page
    },
    validServer(name: string): boolean {
      const copy = put(name)
      try {
        return e.zm_valid_server(copy.ptr, copy.len) === 1
      } finally {
        copy.free()
      }
    },
  }
}

/** Thrown when a server cannot start, refuses both eras, or lists tools the session cannot offer. */
export class ConnectError extends Errors.BaseError {
  override readonly name = 'Mcp.ConnectError'
  /** Why the servers could not be opened, as the native host's error set names it. */
  readonly reason: ConnectError.Reason

  constructor(options: { reason: ConnectError.Reason }) {
    super('The MCP servers could not be opened.', { details: options.reason })
    this.reason = options.reason
  }
}

/** Types of {@link ConnectError}. */
export declare namespace ConnectError {
  type Reason =
    | 'cancelled'
    | 'connect-failed'
    | 'invalid-message'
    | 'invalid-server'
    | 'out-of-memory'
    | 'server-refused'
    | 'timed-out'
    | 'too-many-tools'
    | 'tool-name-collision'
}
