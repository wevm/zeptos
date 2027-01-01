/**
 * The brain's connection to one hand, as `zeptos exec --runner-connect` and `--hand` hold it
 * (`bindings/zig/host/hand.zig`): a WebSocket to a hand that listens, with the bearer in the upgrade, or
 * one JSON frame a line over the stdin and stdout of a hand this process starts. The brain opens
 * with an `ack` of no ids and reads the catalog, all within one 40 s deadline. Calls go out side
 * by side, and a cell or the end of a turn waits for them. The frames are written and read by
 * `zeptos-hand.wasm` from the same Zig code `zeptos` runs (`src/core/remote`,
 * `src/core/hands`). A third way takes a WebSocket the host opens, which runs in any runtime.
 * The other two need Node, for its sockets and processes.
 *
 * Design choices, the same as `zeptos`'s: a hand's message may be 1 MiB, where a longer one drops the
 * connection. Requests to a hand whose catalog says
 * `resumable` set `resumable`. An ack frees the reply on the hand. A socket
 * that drops is dialed again every 500 ms for at most 30 s, and the request is resumed there:
 * the hand sends the reply it kept, answers when the call ends, or answers that it never received
 * it. A hand with another `runtime_id` restarted, so the outcome is unknown, and a request that
 * went out is never sent again. The brain refuses a catalog without `runtime_id`.
 *
 * The brain runs cells in its own sandbox, or with `cells: 'hand'` drives each one in the hand's
 * through {@link Hand.step} (`bindings/zig/host/cell_steps.zig`). It acks a nested reply after the journal append and a direct
 * reply on receipt. A crash with only an intent leaves the outcome unknown (`specs/011-hands`, H5,
 * and `specs/006-journal`, J4). A stdio hand ends with its pipes, so a drop leaves the call
 * unknown.
 * @module
 */
import * as Errors from '../Errors.js'
import type * as Cell from './Cell.js'

/** The request timeout, 40 s, which bounds the upgrade and the catalog together. */
export const handshakeMs = 40_000

/** The most bytes one message from the hand may hold, `zeptos`'s frame buffer. */
const maxMessageBytes = 1 << 20

/**
 * The bytes of a cell operation's payload in one frame, `piece_bytes` in
 * `bindings/zig/host/cell_steps.zig`.
 */
const pieceBytes = 512 << 10

/** The longest report of a cell operation, `max_transfer_bytes` in `bindings/zig/host/cell_steps.zig`. */
const maxReportBytes = 64 << 20

/** The times one piece goes out again after a drop that kept it from the hand. */
const maxResends = 8

const guid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'
const encoder = new TextEncoder()
const decoder = new TextDecoder()

/** Writes and reads the hand frames, as `zeptos-workspace.wasm` does. */
export type Codec = {
  /**
   * The `request` frame of a `Call`, with the brain's flags. `harness` picks the
   * output token budget and the tools that the hand may run.
   */
  call(options: {
    callId: string
    /** The session has no past and the hand has not restarted, which a `Write` needs to know. */
    fresh: boolean
    harness: string
    hostContext: string
    id: bigint
    input: string
    model: string
    name: string
    resumable: boolean
    sessionId: string
    turn: number
  }): string
  /**
   * The `callback_result` frame that answers `callback` frame `id` with a host tool's text, as
   * `Err` when `error` is set.
   */
  callbackResult(options: { error: boolean; id: bigint; text: string }): string
  /**
   * The `request` frame of an `Execute`, or of a `Wait` when `name` is `wait`, for a hand that
   * runs cells. `input` is the call's input JSON, and `hostTools` names the brain's host tools,
   * which the cell calls through `callback` frames.
   */
  cell(options: {
    callId: string
    harness: string
    hostContext: string
    hostTools: readonly string[]
    id: bigint
    input: string
    model: string
    name: string
    resumable: boolean
    sessionId: string
    turn: number
  }): string
  /**
   * The `request` frame of a `CellDrop`, for the cell that operation `op` last drove, or without
   * `op` for every cell of the session.
   */
  cellDrop(options: { id: bigint; op?: bigint | undefined; run: bigint; sessionId: string }): string
  /** The `request` frame of a `CellRead`, for the piece at byte `at` of an operation's report. */
  cellRead(options: {
    at: number
    id: bigint
    op: bigint
    resumable: boolean
    run: bigint
    sessionId: string
  }): string
  /**
   * The `request` frame of a `CellStep`: a piece of a cell operation's payload, which starts at
   * byte `at`. The operation runs once a piece arrives without `more`.
   */
  cellStep(options: {
    at: number
    id: bigint
    interruptChecks: number
    memoryBytes: number
    more: boolean
    op: bigint
    piece: Uint8Array
    resumable: boolean
    run: bigint
    sessionId: string
  }): string
  /** Reads the reply to cell request `id`, as `reply` does, with the cell's output JSON. */
  cellReply(text: string, id: bigint): { error: boolean; text: string } | undefined
  /** The `request` frame of a `CancelTurn`. */
  cancelTurn(options: { id: bigint; resumable: boolean; sessionId: string }): string
  /**
   * The `run_on_hand` tool (`src/core/offload`), which runs a command on another hand with the
   * files of the turn's workspace. `hands` holds what the model reads about each hand.
   */
  offloadTool(hands: readonly { description: string; id: string }[]): {
    description: string
    inputSchema: Record<string, unknown>
    name: string
  }
  /**
   * Runs one `run_on_hand` call with input JSON `input` for a turn on hand `own` in directory
   * `here`. `reach` returns the directory of the hand the model named, or `undefined` for one it
   * cannot name, and `run` runs one `sh.command` on either hand.
   */
  offload(options: {
    here: string
    input: string
    own: string
    reach: (hand: string) => Promise<string | undefined>
    run: (step: { hand: string; input: string }) => Promise<{ error: boolean; text: string }>
  }): Promise<{ error: boolean; text: string }>
  /** Reads a `catalog` frame, or returns `undefined` for another frame. */
  catalog(text: string): Catalog | undefined
  /**
   * Reads the reply to request `id`: the output the model reads, or the hand's `Err` message as an
   * error. Returns `undefined` for another frame.
   */
  reply(text: string, id: bigint): { error: boolean; text: string } | undefined
  /** Reads the reply to request `id`, as `reply` does, with the reply's JSON value. */
  value(text: string, id: bigint): { error: boolean; text: string } | undefined
}

/** The exports of `zeptos-hand.wasm` (`src/hand`). */
type Exports = {
  memory: WebAssembly.Memory
  zh_allocate(len: number): number
  zh_call(
    id: bigint,
    resumable: number,
    harnessPtr: number,
    harnessLen: number,
    modelPtr: number,
    modelLen: number,
    sessionPtr: number,
    sessionLen: number,
    callIdPtr: number,
    callIdLen: number,
    turn: number,
    hostContextPtr: number,
    hostContextLen: number,
    namePtr: number,
    nameLen: number,
    inputPtr: number,
    inputLen: number,
  ): number
  zh_cancel_turn(id: bigint, resumable: number, sessionPtr: number, sessionLen: number): number
  zh_cell(
    id: bigint,
    resumable: number,
    harnessPtr: number,
    harnessLen: number,
    modelPtr: number,
    modelLen: number,
    sessionPtr: number,
    sessionLen: number,
    callIdPtr: number,
    callIdLen: number,
    turn: number,
    hostContextPtr: number,
    hostContextLen: number,
    namePtr: number,
    nameLen: number,
    inputPtr: number,
    inputLen: number,
    hostToolsPtr: number,
    hostToolsLen: number,
  ): number
  zh_callback_result(id: bigint, failed: number, ptr: number, len: number): number
  zh_cell_drop(id: bigint, sessionPtr: number, sessionLen: number, run: bigint, op: bigint): number
  zh_cell_read(
    id: bigint,
    resumable: number,
    sessionPtr: number,
    sessionLen: number,
    run: bigint,
    op: bigint,
    at: bigint,
  ): number
  zh_cell_step(
    id: bigint,
    resumable: number,
    sessionPtr: number,
    sessionLen: number,
    run: bigint,
    op: bigint,
    at: bigint,
    payloadPtr: number,
    payloadLen: number,
    more: number,
    maxChecks: bigint,
    memoryBytes: bigint,
  ): number
  zh_cell_reply(ptr: number, len: number, id: bigint): number
  zh_catalog(ptr: number, len: number): number
  zh_free(ptr: number, len: number): void
  zh_offload_close(handle: number): void
  zh_offload_hand(handle: number): number
  zh_offload_next(handle: number, failed: number, ptr: number, len: number): number
  zh_offload_open(
    inputPtr: number,
    inputLen: number,
    ownPtr: number,
    ownLen: number,
    key: bigint,
  ): number
  zh_offload_start(
    handle: number,
    found: number,
    herePtr: number,
    hereLen: number,
    therePtr: number,
    thereLen: number,
  ): number
  zh_offload_tool(ptr: number, len: number): number
  zh_reply(ptr: number, len: number, id: bigint): number
  zh_result_error(result: number): number
  zh_result_extra(result: number): number
  zh_result_extra_len(result: number): number
  zh_result_extra_ptr(result: number): number
  zh_result_free(result: number): void
  zh_result_kind(result: number): number
  zh_result_len(result: number): number
  zh_result_ptr(result: number): number
  zh_result_value(result: number): number
  zh_value(ptr: number, len: number, id: bigint): number
}

/** Reads `zeptos-hand.wasm` from beside this module. */
export async function compile(): Promise<WebAssembly.Module> {
  const fs = process.getBuiltinModule('node:fs/promises')
  return WebAssembly.compile(
    await fs.readFile(new URL(/* @vite-ignore */ './zeptos-hand.wasm', import.meta.url)),
  )
}

/** Instantiates `compiled` and returns the frame codec it serves. */
export async function codec(compiled: WebAssembly.Module): Promise<Codec> {
  const exports = (await WebAssembly.instantiate(compiled, {})).exports as unknown as Exports
  const view = () => new Uint8Array(exports.memory.buffer)

  /**
   * Copies each string or byte range into the module, calls `fn` with pointer and length pairs, and frees them.
   */
  function withStrings(
    strings: readonly (string | Uint8Array)[],
    fn: (args: readonly number[]) => number,
  ): number {
    const held = strings.map((value) => {
      const bytes = typeof value === 'string' ? encoder.encode(value) : value
      const ptr = bytes.length === 0 ? 0 : exports.zh_allocate(bytes.length) >>> 0
      if (bytes.length > 0 && ptr === 0)
        throw new Errors.BaseError('The hand module could not allocate.')
      view().set(bytes, ptr)
      return [ptr, bytes.length] as const
    })
    try {
      return fn(held.flat())
    } finally {
      for (const [ptr, len] of held) if (ptr !== 0) exports.zh_free(ptr, len)
    }
  }

  /** Reads and frees `result`. */
  function take(result: number) {
    if (result === 0) throw new Errors.BaseError('The hand module could not allocate.')
    try {
      const ptr = exports.zh_result_ptr(result) >>> 0
      const extraPtr = exports.zh_result_extra_ptr(result) >>> 0
      return {
        error: exports.zh_result_error(result) === 1,
        extra:
          exports.zh_result_extra(result) === 1
            ? decoder.decode(
                view().subarray(extraPtr, extraPtr + exports.zh_result_extra_len(result)),
              )
            : undefined,
        kind: exports.zh_result_kind(result),
        text: decoder.decode(view().subarray(ptr, ptr + exports.zh_result_len(result))),
        value: exports.zh_result_value(result),
      }
    } finally {
      exports.zh_result_free(result)
    }
  }

  return {
    call(options) {
      return take(
        withStrings(
          [
            options.harness,
            options.model,
            options.sessionId,
            options.callId,
            options.hostContext,
            options.name,
            options.input,
          ],
          (a) =>
            exports.zh_call(
              options.id,
              (options.resumable ? 1 : 0) | (options.fresh ? 2 : 0),
              a[0]!,
              a[1]!,
              a[2]!,
              a[3]!,
              a[4]!,
              a[5]!,
              a[6]!,
              a[7]!,
              options.turn,
              a[8]!,
              a[9]!,
              a[10]!,
              a[11]!,
              a[12]!,
              a[13]!,
            ),
        ),
      ).text
    },
    cancelTurn(options) {
      return take(
        withStrings([options.sessionId], (a) =>
          exports.zh_cancel_turn(options.id, options.resumable ? 1 : 0, a[0]!, a[1]!),
        ),
      ).text
    },
    catalog(text) {
      const result = take(withStrings([text], (a) => exports.zh_catalog(a[0]!, a[1]!)))
      if (result.kind !== 0) return undefined
      // The module read the frame as a catalog, so it is one JSON object.
      const fields = JSON.parse(text) as { resumable?: unknown; runtime_id?: unknown }
      // H3: without a runtime id a restarted hand reads as the same one, and its NOT_RECEIVED
      // would commit a call that ran as not dispatched, so the brain refuses the catalog.
      if (typeof fields.runtime_id !== 'string') return undefined
      return {
        cells: !result.error,
        name: result.text,
        resumable: fields.resumable === true,
        runtime: fields.runtime_id,
        tools: result.value,
        workspace: result.extra,
      }
    },
    callbackResult(options) {
      return take(
        withStrings([options.text], (a) =>
          exports.zh_callback_result(options.id, options.error ? 1 : 0, a[0]!, a[1]!),
        ),
      ).text
    },
    cell(options) {
      return take(
        withStrings(
          [
            options.harness,
            options.model,
            options.sessionId,
            options.callId,
            options.hostContext,
            options.name,
            options.input,
            options.hostTools.join('\n'),
          ],
          (a) =>
            exports.zh_cell(
              options.id,
              options.resumable ? 1 : 0,
              a[0]!,
              a[1]!,
              a[2]!,
              a[3]!,
              a[4]!,
              a[5]!,
              a[6]!,
              a[7]!,
              options.turn,
              a[8]!,
              a[9]!,
              a[10]!,
              a[11]!,
              a[12]!,
              a[13]!,
              a[14]!,
              a[15]!,
            ),
        ),
      ).text
    },
    cellDrop(options) {
      return take(
        withStrings([options.sessionId], (a) =>
          exports.zh_cell_drop(options.id, a[0]!, a[1]!, options.run, options.op ?? 0n),
        ),
      ).text
    },
    cellRead(options) {
      return take(
        withStrings([options.sessionId], (a) =>
          exports.zh_cell_read(
            options.id,
            options.resumable ? 1 : 0,
            a[0]!,
            a[1]!,
            options.run,
            options.op,
            BigInt(options.at),
          ),
        ),
      ).text
    },
    cellStep(options) {
      return take(
        withStrings([options.sessionId, options.piece], (a) =>
          exports.zh_cell_step(
            options.id,
            options.resumable ? 1 : 0,
            a[0]!,
            a[1]!,
            options.run,
            options.op,
            BigInt(options.at),
            a[2]!,
            a[3]!,
            options.more ? 1 : 0,
            BigInt(options.interruptChecks),
            BigInt(options.memoryBytes),
          ),
        ),
      ).text
    },
    cellReply(text, id) {
      const result = take(withStrings([text], (a) => exports.zh_cell_reply(a[0]!, a[1]!, id)))
      if (result.kind === 1) return undefined
      if (result.kind === 2) throw new AttachError({ reason: 'bad-frame' })
      return { error: result.error, text: result.text }
    },
    async offload(options) {
      const key = crypto.getRandomValues(new BigUint64Array(1))[0]!
      const handle = withStrings([options.input, options.own], (a) =>
        exports.zh_offload_open(a[0]!, a[1]!, a[2]!, a[3]!, key),
      )
      if (handle === 0) throw new Errors.BaseError('The hand module could not allocate.')
      try {
        const named = take(exports.zh_offload_hand(handle))
        if (named.error) return { error: true, text: named.text }
        const there = await options.reach(named.text)
        let step = take(
          withStrings([options.here, there ?? ''], (a) =>
            exports.zh_offload_start(
              handle,
              there === undefined ? 0 : 1,
              a[0]!,
              a[1]!,
              a[2]!,
              a[3]!,
            ),
          ),
        )
        while (step.kind !== 0) {
          const reply = await options.run({
            hand: step.kind === 1 ? options.own : named.text,
            input: step.text,
          })
          step = take(
            withStrings([reply.text], (a) =>
              exports.zh_offload_next(handle, reply.error ? 1 : 0, a[0]!, a[1]!),
            ),
          )
        }
        return { error: step.error, text: step.text }
      } finally {
        exports.zh_offload_close(handle)
      }
    },
    offloadTool(hands) {
      const result = take(
        withStrings([JSON.stringify(hands)], (a) => exports.zh_offload_tool(a[0]!, a[1]!)),
      )
      return {
        description: result.text,
        inputSchema: JSON.parse(result.extra ?? '{}') as Record<string, unknown>,
        name: 'run_on_hand',
      }
    },
    reply(text, id) {
      const result = take(withStrings([text], (a) => exports.zh_reply(a[0]!, a[1]!, id)))
      if (result.kind === 1) return undefined
      // Bytes that are not a frame end the call, as `zeptos` ends it.
      if (result.kind === 2) throw new AttachError({ reason: 'bad-frame' })
      return { error: result.error, text: result.text }
    },
    value(text, id) {
      const result = take(withStrings([text], (a) => exports.zh_value(a[0]!, a[1]!, id)))
      if (result.kind === 1) return undefined
      if (result.kind === 2) throw new AttachError({ reason: 'bad-frame' })
      return { error: result.error, text: result.text }
    },
  }
}

/** What the hand's catalog says about it. */
export type Catalog = {
  /** The hand runs Code Mode cells: its catalog does not say `tools_only`. */
  cells: boolean
  /** The hand's name, `hand` when the catalog names none. */
  name: string
  /** Whether the hand keeps each reply until its `ack` and answers `resume`. */
  resumable: boolean
  /** The hand runtime's id, which a restarted hand changes. */
  runtime: string
  /** How many tool definitions the catalog holds. */
  tools: number
  /** The directory the hand's tools run in, when it names one. */
  workspace: string | undefined
}

/** One attached hand. */
export type Hand = Catalog & {
  /**
   * Runs one call on the hand, beside the calls before it. `harness` names the session's harness,
   * `codex` or `claude`. A `zeptos hand` still runs the Claude tools one after another.
   */
  call(options: {
    callId: string
    dispatch?: () => Promise<boolean>
    harness: string
    input: string
    model: string
    name: string
    /** The session has a past from before this connection. @default true */
    resumed?: boolean | undefined
    sessionId: string
    signal: AbortSignal
    turn: number
  }): Promise<{ ack?: () => void; error: boolean; text: string }>
  /**
   * Runs a Code Mode `exec` or `wait` call as a cell on the hand, after the requests before it,
   * and returns the cell's output JSON, or text when it failed to run there. The cell calls
   * `tools`, the brain's host tools, through `callback` frames, each answered once `run` settles.
   */
  cell(options: {
    callId: string
    dispatch?: () => Promise<boolean>
    harness: string
    input: string
    model: string
    name: string
    sessionId: string
    signal: AbortSignal
    tools?: HostTools | undefined
    turn: number
  }): Promise<{ error: boolean; text: string }>
  /** Whether a connection is open. A command's process that ended never opens another. */
  connected(): boolean
  /**
   * Drops the cell that operation `op` last drove, or without `op` every cell of the session. A
   * hand that is out of reach does not hear it.
   */
  drop(sessionId: string, op?: bigint): void
  /**
   * Runs one cell operation of the brain's engine in the hand's sandbox and returns its report. A
   * failure ends the cell, since the sandbox held its state, so its report is an error.
   */
  step(options: Cell.Step): Promise<Cell.Answer>
  /** Ends a turn on the hand with `CancelTurn`, after the calls before it. */
  cancelTurn(sessionId: string): Promise<void>
  /** Sends a close with no payload and ends the connection, or the hand's process. */
  close(): void
}

/** The brain's host tools, which a cell on the hand calls through `callback` frames. */
export type HostTools = {
  /** The names of the tools. */
  names: readonly string[]
  /** Runs one call. `input` is the call's input JSON, and `callId` the id the engine gives it. */
  run(call: {
    callId: string
    input: string
    name: string
  }): Promise<{ error: boolean; text: string }>
}

/** How to reach a hand: a command to start, a connection the host opens, or an address. */
export type Target =
  | { command: string }
  | { connect: (options: { signal: AbortSignal }) => WebSocket | Promise<WebSocket> }
  | { caFile?: string | undefined; headers: Headers; url: string }

/** Where frames travel. */
type Wire = {
  /** Ends the connection now, for the deadline. */
  abort(): void
  close(): void
  /** The next text message. Rejects once the connection ends. */
  next(): Promise<string>
  send(text: string): void
}

/** The text a call reads when the connection fails while the hand holds it, as `zeptos` words it. */
const unknownOutcome =
  "The hand's connection failed while it held this call, so its outcome is unknown and it was " +
  'not retried.'

/** The text a call reads when the hand, reached again, never received it, as `zeptos` words it. */
export const notDispatched =
  "The hand's connection dropped before the hand received this call, so it did not run."

/**
 * The `Err` a hand answers `resume` with for an id it never received (`core.hands.not_received`).
 */
const notReceived =
  'the hand never received this operation before its connection dropped; it was not dispatched'

/**
 * How long a dropped socket is dialed again before the call's outcome is unknown, and how often.
 */
export const reconnectMs = 30_000
export const redialMs = 500

/** The text a cell reads when the connection fails while the hand runs it, as `zeptos` words it. */
const unknownCell =
  "The hand's connection failed while it ran this cell, so its outcome is unknown and it was " +
  'not retried.'

/** The text of a script whose hand failed while it ran, as `zeptos` words it. */
const lostStep = "The hand's connection failed while it ran this script, so the script ended."

/** The text of a script on a hand that knows no cell operation, as `zeptos` words it. */
const olderHand =
  "The hand runs an older zeptos that cannot run this session's scripts. Update zeptos on the hand."

/** Reads the value of a cell operation's reply, or `undefined` for one of another shape. */
function readPiece(text: string): { data: Uint8Array; size: number; status: number } | undefined {
  try {
    const value = JSON.parse(text) as { data?: unknown; size?: unknown; status?: unknown } | null
    if (typeof value?.data !== 'string') return undefined
    if (typeof value.size !== 'number' || typeof value.status !== 'number') return undefined
    const data = Uint8Array.from(atob(value.data), (c) => c.charCodeAt(0))
    return { data, size: value.size, status: Math.min(value.status, 2) }
  } catch {
    return undefined
  }
}

/** The longest host tool result a lost cell's text repeats, as `zeptos`'s `lost_result_bytes`. */
const lostResultBytes = 2000

/** A host tool call a cell made through a callback, and its result once it settled. */
type Called = {
  name: string
  result: { error: boolean; text: string } | undefined
}

/**
 * The text of a cell whose connection failed while the hand ran it, as `zeptos` words it: its
 * outcome is unknown, then each host tool call it made through the brain with its result, cut
 * at `lostResultBytes` bytes of UTF-8. A call still running reads as such, since a
 * cell's calls overlap here.
 */
function lostCellText(called: readonly Called[]): string {
  if (called.length === 0) return unknownCell
  const lines = called.map((entry) => {
    if (!entry.result) return `\n- ${entry.name} was still running when the connection failed.`
    const bytes = new TextEncoder().encode(entry.result.text)
    let cut = Math.min(bytes.length, lostResultBytes)
    while (cut < bytes.length && cut > 0 && ((bytes[cut] ?? 0) & 0xc0) === 0x80) cut--
    const text = new TextDecoder().decode(bytes.subarray(0, cut))
    const more = cut < bytes.length ? `\n[${bytes.length - cut} more bytes]` : ''
    return `\n- ${entry.name} ${entry.result.error ? 'failed' : 'returned'}:\n${text}${more}`
  })
  return (
    `${unknownCell} Before the connection failed, the cell called these host ` +
    `tools:${lines.join('')}`
  )
}

/**
 * Reads a `callback` frame (`core.remote`): a cell's call to one of the brain's host tools. The
 * input stays as its JSON text. Returns `undefined` for any other frame.
 */
function readCallback(
  text: string,
): { callId: string; id: bigint; input: string; name: string } | undefined {
  const frame = (() => {
    try {
      return JSON.parse(text) as unknown
    } catch {
      return undefined
    }
  })()
  if (typeof frame !== 'object' || frame === null) return undefined
  const fields = frame as {
    context?: unknown
    id?: unknown
    input?: unknown
    name?: unknown
    type?: unknown
  }
  if (fields.type !== 'callback' || typeof fields.name !== 'string') return undefined
  if (typeof fields.id !== 'number' || !Number.isSafeInteger(fields.id)) return undefined
  const context = fields.context as { call_id?: unknown } | undefined
  return {
    callId: typeof context?.call_id === 'string' ? context.call_id : '',
    id: BigInt(fields.id),
    input: JSON.stringify(fields.input ?? {}),
    name: fields.name,
  }
}

/**
 * Dials the hand at `url` with `headers`, which carry its token, starts `command` under `sh -c`, or
 * takes the WebSocket `connect` returns, and reads its catalog. Throws {@link AttachError}.
 */
export async function attach(options: attach.Options): Promise<Hand> {
  options.signal?.throwIfAborted()
  const deadlineMs = options.deadlineMs ?? handshakeMs
  let timedOut = false
  // Ends whatever the attachment holds so far, so the deadline also bounds the dial.
  const held = { abort: () => {} }
  const abort = () => held.abort()
  options.signal?.addEventListener('abort', abort, { once: true })
  const timer = setTimeout(() => {
    timedOut = true
    held.abort()
  }, deadlineMs)

  const reach = (held: { abort(): void }) => {
    if ('command' in options) return spawn(options.command, held)
    if ('connect' in options) return adopt(options.connect, held)
    return dial(options, { held })
  }

  try {
    const wire = await reach(held)
    const catalog = await greet(wire, options.codec)
    clearTimeout(timer)
    const redial = async () => {
      const again = { abort: () => {} }
      const timer = setTimeout(() => again.abort(), deadlineMs)
      try {
        const wire = await reach(again)
        return { catalog: await greet(wire, options.codec), wire }
      } finally {
        clearTimeout(timer)
      }
    }
    return open(wire, {
      catalog,
      codec: options.codec,
      hostContext: options.hostContext,
      // The process of a stdio hand ends with its pipes.
      redial: 'command' in options ? undefined : redial,
    })
  } catch (error) {
    clearTimeout(timer)
    held.abort()
    if (timedOut) throw new AttachError({ reason: 'timed-out' })
    throw error instanceof AttachError ? error : new AttachError({ reason: 'dropped' })
  } finally {
    options.signal?.removeEventListener('abort', abort)
  }
}

/** Opens with an `ack` of nothing, as a brain with no replies to settle, and reads the catalog. */
async function greet(wire: Wire, codec: Codec): Promise<Catalog> {
  wire.send('{"type":"ack","ids":[]}')
  const catalog = codec.catalog(await wire.next())
  if (!catalog) {
    wire.abort()
    throw new AttachError({ reason: 'bad-frame' })
  }
  return catalog
}

/** Types of {@link attach}. */
export declare namespace attach {
  type Options = Target & {
    codec: Codec
    /** How long the upgrade and the catalog may take. @default 40_000 */
    deadlineMs?: number | undefined
    /** The id the hand keys the brain's state by, drawn once per attachment. */
    hostContext: string
    /** Stops the handshake if the engine cancels the selection. */
    signal?: AbortSignal | undefined
  }
}

/** How a request ended: its reply, or why it has none. */
type Outcome = { ack?: () => void; error: boolean; text: string } | 'not-dispatched' | 'unknown'

/** A request the hand holds. */
type Sent = {
  /** Reads a frame that may be its reply. */
  heard(text: string, from: Wire): void
  settle(outcome: Outcome): void
}

function open(
  first: Wire,
  options: {
    catalog: Catalog
    codec: Codec
    hostContext: string
    redial: (() => Promise<{ catalog: Catalog; wire: Wire }>) | undefined
  },
): Hand {
  const { catalog, codec, hostContext, redial } = options
  let wire: Wire | undefined
  // Set once `close` has sent the queued requests: a request after it is not sent.
  let closed = false
  // Set when `close` starts: a connection that drops after it is not dialed again.
  let closing = false
  // The runtime of the hand last reached, which a restart changes.
  let runtime = catalog.runtime
  // A random first id below 2^52, as `firstId` in `bindings/zig/host/hand.zig` draws it. A hand keeps an
  // unacked reply by its id for its whole life, so a brain that restarted, or a second brain,
  // would read that reply for a new call that reused its id. Ids read as JSON numbers stay exact.
  let nextId = (crypto.getRandomValues(new BigUint64Array(1))[0]! >> 12n) + 1n
  // Names this attachment's cells on the hand, which drops the ones an earlier brain left.
  const cellRun = (crypto.getRandomValues(new BigUint64Array(1))[0]! >> 12n) + 1n
  // The requests the hand holds, which resume together after a drop.
  const sent = new Map<bigint, Sent>()
  let reconnecting: Promise<void> | undefined
  // Settles with the last request that runs alone, and the ones since that run side by side.
  let alone: Promise<unknown> = Promise.resolve()
  const beside = new Set<Promise<unknown>>()
  // Counts the requests ever queued, so `close` sees one that came while it waited.
  let queued = 0

  /** Runs `run` beside other requests, or once each earlier one settled and before any later. */
  function schedule<value>(run: () => Promise<value>, options: { alone: boolean }): Promise<value> {
    queued++
    const before = options.alone ? Promise.all([alone, ...beside]) : alone
    const result = before.then(run)
    const settled: Promise<unknown> = result.then(
      () => beside.delete(settled),
      () => beside.delete(settled),
    )
    if (options.alone) {
      alone = settled
      beside.clear()
    } else beside.add(settled)
    return result
  }

  /**
   * Dials the hand again until it answers or `reconnectMs` passes. Returns whether the hand kept
   * its runtime, and leaves `wire` undefined when it could not be reached, as `Hand.request` in
   * `bindings/zig/host/hand.zig` decides with `core.hands`.
   */
  async function redialed(): Promise<boolean> {
    if (!redial || !catalog.resumable || closing) return false
    const started = Date.now()
    while (Date.now() - started < reconnectMs) {
      try {
        const again = await redial()
        if (
          again.catalog.workspace !== catalog.workspace ||
          again.catalog.tools !== catalog.tools ||
          again.catalog.cells !== catalog.cells ||
          closing
        ) {
          again.wire.abort()
          return false
        }
        const same = again.catalog.runtime === runtime
        runtime = again.catalog.runtime
        listen(again.wire)
        return same
      } catch {
        await new Promise((resolve) => setTimeout(resolve, redialMs))
      }
    }
    return false
  }

  /** The connection, dialed again if it dropped, or `undefined` for a hand out of reach. */
  async function connected(): Promise<Wire | undefined> {
    if (wire) return wire
    reconnecting ??= (async () => {
      const same = await redialed()
      // The requests went out, so they are resumed, never sent again.
      const ids = [...sent.keys()]
      if (same && ids.length > 0)
        (wire as Wire | undefined)?.send(`{"type":"resume","pending":[${ids.join(',')}]}`)
      if (!same) for (const request of sent.values()) request.settle('unknown')
    })().finally(() => {
      reconnecting = undefined
      // The new connection may have dropped before the resume went out.
      if (!wire && sent.size > 0) void connected()
    })
    await reconnecting
    return wire
  }

  /** Reads frames from `next` until it drops, and gives each reply to its request. */
  function listen(next: Wire) {
    wire = next
    void (async () => {
      for (;;) {
        const text = await next.next()
        // A frame that starts as every reply does is offered to its request alone.
        const id = /^\{"type":"reply","id":(\d+)/.exec(text)?.[1]
        const owner = id === undefined ? undefined : sent.get(BigInt(id))
        for (const request of owner ? [owner] : [...sent.values()]) request.heard(text, next)
      }
    })().catch(() => {
      if (wire !== next) return
      wire = undefined
      if (closed) return
      next.abort()
      if (sent.size > 0) void connected()
    })
  }
  listen(first)

  /**
   * Sends one request and returns its reply. A workspace reply carries its ack back to the
   * caller, since only the brain knows when the receipt commits.
   */
  function request(
    frame: (id: bigint) => string,
    options: {
      /** Runs with no other request in flight, for a cell or the end of a turn. */
      alone: boolean
      call?: { dispatch?: (() => Promise<boolean>) | undefined; signal: AbortSignal }
      /** Settles once `call.signal` aborts, before the hand answers. */
      abandon?: boolean
      deferAck?: boolean
      /** Takes the frame that replies to `id`, or `undefined` for another frame. */
      read: (text: string, id: bigint) => { error: boolean; text: string } | undefined
      /** Sees each frame that is not the reply. */
      other?: ((text: string, wire: Wire) => void) | undefined
    },
  ): Promise<Outcome> {
    const { call, other, read } = options
    const run = async (): Promise<Outcome> => {
      const id = nextId++
      let current: Wire | undefined
      do {
        if (closed || (call && (closing || call.signal.aborted))) return 'not-dispatched'
        current = await connected()
        if (!current) return 'not-dispatched'
        // A queued intent is not authority to send. A resume only asks for an old reply.
        if (call) {
          const allowed = !call.dispatch || (await call.dispatch().catch(() => false))
          if (!allowed || closing || call.signal.aborted)
            return { error: true, text: 'The hand call did not start.' }
        }
        // A connection that dropped meanwhile needs another, and the lease another look.
      } while (wire !== current)

      // A new connection can lead to another runtime, so the frame is written only now.
      const message = frame(id)
      const { promise, resolve } = Promise.withResolvers<Outcome>()
      sent.set(id, {
        heard(text, from) {
          const value = (() => {
            try {
              return read(text, id)
            } catch {
              // Bytes that are not a frame end the call, as `zeptos` ends it.
              return 'unknown' as const
            }
          })()
          if (value === undefined) return other?.(text, from)
          if (value === 'unknown') return this.settle(value)
          const ack = () => {
            if (wire !== from || closed) return
            try {
              from.send(`{"type":"ack","ids":[${id}]}`)
            } catch {
              // A lost ack leaves the reply on the hand. Its outcome stands.
            }
          }
          if (value.error && value.text === notReceived) {
            ack()
            return this.settle('not-dispatched')
          }
          if (options.deferAck) return this.settle({ ...value, ack })
          ack()
          this.settle(value)
        },
        settle(outcome) {
          sent.delete(id)
          resolve(outcome)
        },
      })
      current.send(message)
      if (!options.abandon || !call) return promise
      // The request stays in `sent`, so its late reply still gets its ack.
      const abort = () => resolve('unknown')
      call.signal.addEventListener('abort', abort, { once: true })
      return promise.finally(() => call.signal.removeEventListener('abort', abort))
    }
    // A script that computes must not hold up the end of a turn, nor wait behind a tool call.
    return options.abandon ? run() : schedule(run, options)
  }

  return {
    ...catalog,
    connected: () => wire !== undefined,
    async call(options) {
      const outcome = await request(
        (id) =>
          codec.call({
            ...options,
            // A hand that restarted forgot what the session read.
            fresh:
              options.name === 'Write' && options.resumed === false && runtime === catalog.runtime,
            hostContext,
            id,
            resumable: catalog.resumable,
          }),
        {
          alone: false,
          call: options,
          deferAck: true,
          read: (text, id) => codec.reply(text, id),
        },
      ).catch(() => 'unknown' as const)
      if (outcome === 'not-dispatched') return { error: true, text: notDispatched }
      if (outcome === 'unknown') return { error: true, text: unknownOutcome }
      return outcome
    },
    async cell(options) {
      const tools = options.tools
      const called: Called[] = []
      const outcome = await request(
        (id) =>
          codec.cell({
            callId: options.callId,
            harness: options.harness,
            hostContext,
            hostTools: tools?.names ?? [],
            id,
            input: options.input,
            model: options.model,
            name: options.name,
            resumable: catalog.resumable,
            sessionId: options.sessionId,
            turn: options.turn,
          }),
        {
          alone: true,
          call: options,
          read: (text, id) => codec.cellReply(text, id),
          other: (text, current) => {
            const callback = readCallback(text)
            if (!callback) return
            // Each call runs as it arrives, so the cell's calls overlap as they do beside the
            // brain.
            const entry: Called = { name: callback.name, result: undefined }
            called.push(entry)
            void (async () => {
              const answer =
                tools && tools.names.includes(callback.name)
                  ? await tools
                      .run({ callId: callback.callId, input: callback.input, name: callback.name })
                      .catch((error: unknown) => ({
                        error: true,
                        text: error instanceof Error ? error.message : String(error),
                      }))
                  : { error: true, text: `the brain has no host tool named \`${callback.name}\`` }
              entry.result = answer
              // A connection that dropped meanwhile ended the cell, so the answer has no reader.
              try {
                current.send(codec.callbackResult({ ...answer, id: callback.id }))
              } catch {}
            })()
          },
        },
      ).catch(() => 'unknown' as const)
      if (outcome === 'not-dispatched') return { error: true, text: notDispatched }
      if (outcome === 'unknown') return { error: true, text: lostCellText(called) }
      return outcome
    },
    drop(sessionId, op) {
      // Its reply names no request, so the reader skips it.
      try {
        wire?.send(codec.cellDrop({ id: nextId++, op, run: cellRun, sessionId }))
      } catch {
        // A connection that dropped meanwhile does not hear it.
      }
    },
    async step(options) {
      const { limits, op, sessionId } = options
      const failed = (error: string) => ({ report: JSON.stringify({ error }), status: 2 })
      const base = { op, resumable: catalog.resumable, run: cellRun, sessionId }
      const payload = encoder.encode(options.payload)
      let report = new Uint8Array()
      let at = 0
      let sent = 0
      let resent = 0
      for (;;) {
        const piece = payload.subarray(sent, sent + pieceBytes)
        const outcome = await request(
          (id) =>
            piece.length > 0
              ? codec.cellStep({
                  ...base,
                  ...limits,
                  at: sent,
                  id,
                  more: sent + piece.length < payload.length,
                  piece,
                })
              : codec.cellRead({ ...base, at, id }),
          {
            abandon: true,
            alone: false,
            call: options,
            read: (text, id) => codec.value(text, id),
          },
        ).catch(() => 'unknown' as const)
        if (options.signal.aborted) return failed('The script was interrupted.')
        if (outcome === 'not-dispatched') {
          // The link dropped before the hand read the request, and stands again, so nothing ran.
          if (wire && !closing && resent++ < maxResends) continue
          return failed('The hand was out of reach, so the script stopped here.')
        }
        if (outcome === 'unknown') return failed(lostStep)
        if (outcome.error) return failed(outcome.text)
        const value = readPiece(outcome.text)
        // An older hand answers `null` to an operation it does not know.
        if (!value) return failed(olderHand)
        const first = piece.length > 0
        sent += piece.length
        if (sent < payload.length) continue
        // The hand names the size, so a faulty one must not exhaust this process.
        if (value.size > maxReportBytes) return failed(lostStep)
        if (first) report = new Uint8Array(value.size)
        if (value.data.length === 0 || value.data.length > report.length - at)
          return failed(lostStep)
        report.set(value.data, at)
        at += value.data.length
        if (at < report.length) continue
        const text = decoder.decode(report)
        return text.startsWith('{') ? { report: text, status: value.status } : failed(lostStep)
      }
    },
    async cancelTurn(sessionId) {
      // Its reply is `null`, which rebuilds no call output, so any reply with its id ends it.
      await request((id) => codec.cancelTurn({ id, resumable: catalog.resumable, sessionId }), {
        alone: true,
        read: (text, id) => {
          const frame = JSON.parse(text) as { id?: unknown; result?: unknown; type?: unknown }
          if (frame.type !== 'reply' || String(frame.id) !== String(id)) return undefined
          const error =
            typeof frame.result === 'object' && frame.result !== null && 'Err' in frame.result
          return { error, text: '' }
        },
      }).catch(() => {})
    },
    close() {
      // After the requests before it, such as the last turn's `CancelTurn`, as `zeptos` ends a turn
      // before it closes. A hand that holds one longer than 5 s is cut off.
      // The session's last events, such as the `CancelTurn` its turn's end queues, may come after
      // its close, so the connection ends once no request was queued for a turn of the event loop.
      closing = true
      const timer = setTimeout(() => wire?.abort(), 5000)
      const settle = (): void => {
        const seen = queued
        void Promise.all([alone, ...beside]).then(() =>
          setTimeout(() => {
            if (queued !== seen) return settle()
            clearTimeout(timer)
            closed = true
            wire?.close()
          }, 0),
        )
      }
      settle()
    },
  }
}

/** Opens a WebSocket to `target.url`, as `Hand.dial` in `bindings/zig/host/hand.zig`. */
async function dial(
  target: Extract<Target, { url: string }>,
  options: { held: { abort(): void } },
): Promise<Wire> {
  const { held } = options
  const fs = process.getBuiltinModule('node:fs/promises')
  const net = process.getBuiltinModule('node:net')
  const tls = process.getBuiltinModule('node:tls')
  const crypto = process.getBuiltinModule('node:crypto')
  const { authority, host, path, port, secure } = parseUrl(target.url)

  const ca = target.caFile === undefined ? undefined : await fs.readFile(target.caFile, 'utf8')
  const socket = secure
    ? tls.connect({
        ca,
        host,
        port,
        // A certificate's server name is never an address.
        servername: net.isIP(host) ? '' : host,
      })
    : net.connect({ host, port })
  socket.setNoDelay(true)
  held.abort = () => socket.destroy()
  await new Promise<void>((resolve, reject) => {
    socket.once(secure ? 'secureConnect' : 'connect', resolve)
    socket.once('close', () => reject(new AttachError({ reason: 'dropped' })))
    socket.once('error', (error: NodeJS.ErrnoException) => {
      // The network's errors name a system call or a reset. The others refuse the certificate.
      const network = error.syscall !== undefined || error.code === 'ECONNRESET'
      reject(new AttachError({ reason: secure && !network ? 'refused' : 'connect-failed' }))
    })
  })

  const key = Buffer.from(crypto.getRandomValues(new Uint8Array(16))).toString('base64')
  socket.write(
    `GET ${path} HTTP/1.1\r\nHost: ${authority}\r\nConnection: Upgrade\r\nUpgrade: ` +
      `websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: ${key}\r\n` +
      `${[...target.headers].map(([name, value]) => `${name}: ${value}\r\n`).join('')}\r\n`,
    'latin1',
  )
  const accept = crypto
    .createHash('sha1')
    .update(key + guid)
    .digest('base64')

  const messages = queue()
  let input = Buffer.alloc(0)
  let upgraded = false
  // The pieces of the message in progress, while `fragmented`.
  const fragments: Buffer[] = []
  let fragmented = false
  let fragmentType = 0
  let closeSent = false

  function frame(opcode: number, payload: Uint8Array) {
    const mask = crypto.getRandomValues(new Uint8Array(4))
    const length = payload.length
    const head = (() => {
      if (length < 126) return Buffer.from([0x80 | opcode, 0x80 | length])
      if (length < 65536)
        return Buffer.from([0x80 | opcode, 0x80 | 126, length >> 8, length & 0xff])
      const head = Buffer.alloc(10)
      head[0] = 0x80 | opcode
      head[1] = 0x80 | 127
      head.writeBigUInt64BE(BigInt(length), 2)
      return head
    })()
    const body = Buffer.alloc(length)
    for (let i = 0; i < length; i++) body[i] = payload[i]! ^ mask[i % 4]!
    // One write a frame, since two small writes wait on the peer's delayed ACK.
    socket.write(Buffer.concat([head, mask, body]))
  }

  /** Takes every whole frame from `input`, answering pings and closes. */
  function parse() {
    for (;;) {
      if (input.length < 2) return
      const opcode = input[0]! & 0x0f
      const fin = (input[0]! & 0x80) !== 0
      const masked = (input[1]! & 0x80) !== 0
      let length = input[1]! & 0x7f
      let at = 2
      if (length === 126) {
        if (input.length < 4) return
        length = input.readUInt16BE(2)
        at = 4
      } else if (length === 127) {
        if (input.length < 10) return
        const long = input.readBigUInt64BE(2)
        if (long > BigInt(maxMessageBytes)) return messages.end()
        length = Number(long)
        at = 10
      }
      if (length > maxMessageBytes) return messages.end()
      const maskAt = at
      if (masked) at += 4
      if (input.length < at + length) return
      const payload = Buffer.from(input.subarray(at, at + length))
      if (masked) for (let i = 0; i < length; i++) payload[i]! ^= input[maskAt + (i % 4)]!
      input = input.subarray(at + length)

      if (opcode === 0x9) frame(0xa, payload)
      else if (opcode === 0x8) {
        if (!closeSent) {
          closeSent = true
          frame(0x8, payload.subarray(0, 2))
        }
        return messages.end()
      } else if (opcode === 0x1 || opcode === 0x2 || opcode === 0x0) {
        if (opcode !== 0x0) {
          fragments.length = 0
          fragmented = true
          fragmentType = opcode
        }
        if (!fragmented) return messages.end()
        fragments.push(payload)
        if (fragments.reduce((sum, piece) => sum + piece.length, 0) > maxMessageBytes)
          return messages.end()
        if (fin) {
          const message = Buffer.concat(fragments)
          fragments.length = 0
          fragmented = false
          if (fragmentType === 0x1) messages.push(decoder.decode(message))
        }
      }
    }
  }

  const upgradeDone = new Promise<void>((resolve, reject) => {
    socket.on('data', (chunk: Buffer) => {
      input = Buffer.concat([input, chunk])
      if (!upgraded) {
        const end = input.indexOf('\r\n\r\n')
        if (end < 0) {
          if (input.length > 4096) reject(new AttachError({ reason: 'refused' }))
          return
        }
        const head = input.subarray(0, end).toString('latin1')
        input = input.subarray(end + 4)
        const accepted =
          head.startsWith('HTTP/1.1 101') &&
          head
            .split('\r\n')
            .some(
              (line) => /^sec-websocket-accept:/i.test(line) && line.slice(21).trim() === accept,
            )
        if (!accepted) return reject(new AttachError({ reason: 'refused' }))
        upgraded = true
        resolve()
      }
      parse()
    })
    socket.on('close', () => {
      reject(new AttachError({ reason: 'dropped' }))
      messages.end()
    })
    socket.on('error', () => {})
  })
  await upgradeDone

  return {
    abort: () => socket.destroy(),
    close() {
      // A close with no payload.
      if (!closeSent) {
        closeSent = true
        frame(0x8, new Uint8Array())
      }
      socket.end()
      setTimeout(() => socket.destroy(), 1000).unref()
    },
    next: () => messages.next(),
    send: (text) => frame(0x1, encoder.encode(text)),
  }
}

/**
 * The parts of a hand's URL: `ws://` or `wss://`, then an IP address or a host name, with an
 * optional port and path. Throws {@link AttachError}.
 */
function parseUrl(url: string) {
  const match = /^(wss?):\/\/(\[[\da-fA-F:.]+\]|[\w.-]+)(?::(\d+))?(\/[!-~]*)?$/.exec(url)
  const [, scheme, host, digits, path = '/'] = match ?? []
  const secure = scheme === 'wss'
  const port = Number(digits ?? (secure ? 443 : 80))
  if (!host || !(port > 0 && port < 65536) || path.includes('#'))
    throw new AttachError({ reason: 'invalid-url' })
  return {
    authority: digits === undefined ? host : `${host}:${digits}`,
    host: host.replace(/^\[|\]$/g, ''),
    path,
    port,
    secure,
  }
}

/**
 * Speaks over the WebSocket the host opened, in any runtime. The host hears no message of it, and
 * accepts it first where its platform asks for that, as Cloudflare does.
 */
async function adopt(
  connect: (options: { signal: AbortSignal }) => WebSocket | Promise<WebSocket>,
  held: { abort(): void },
): Promise<Wire> {
  const ended = new AbortController()
  const { promise: aborted, reject } = Promise.withResolvers<never>()
  aborted.catch(() => {})
  held.abort = () => {
    ended.abort()
    reject(new AttachError({ reason: 'dropped' }))
  }
  const opening = Promise.resolve(connect({ signal: ended.signal }))
  // A socket that comes after the deadline has no reader.
  opening.then(
    (socket) => ended.signal.aborted && socket.close(),
    () => {},
  )
  const socket = await Promise.race([
    opening.catch(() => {
      throw new AttachError({ reason: 'connect-failed' })
    }),
    aborted,
  ])
  const messages = queue()
  socket.addEventListener('message', (event) => {
    if (typeof event.data === 'string') messages.push(event.data)
  })
  // An `error` event always comes with a `close`, and Node throws one that nothing hears.
  socket.addEventListener('error', () => {})
  const opened = new Promise<void>((resolve) => {
    // A machine that dialed in may have left again, and its `close` event with it.
    if (socket.readyState !== 0) return resolve()
    socket.addEventListener('open', () => resolve())
    socket.addEventListener('close', () => resolve())
  })
  socket.addEventListener('close', () => messages.end())
  held.abort = () => {
    messages.end()
    socket.close()
    reject(new AttachError({ reason: 'dropped' }))
  }
  await Promise.race([opened, aborted])
  if (socket.readyState !== 1) throw new AttachError({ reason: 'connect-failed' })
  return {
    abort: () => held.abort(),
    close: () => socket.close(),
    next: () => messages.next(),
    send: (text) => socket.send(text),
  }
}

/** Starts `command` under `sh -c` in a process group of its own, and speaks lines with it. */
function spawn(command: string, held: { abort(): void }): Wire {
  const child = process.getBuiltinModule('node:child_process').spawn('sh', ['-c', command], {
    detached: true,
    stdio: ['pipe', 'pipe', 'inherit'],
  })
  const messages = queue()
  let line: Buffer[] = []
  let lineBytes = 0

  child.stdout.on('data', (chunk: Buffer) => {
    for (let rest = chunk; ;) {
      const end = rest.indexOf(0x0a)
      const piece = end < 0 ? rest : rest.subarray(0, end)
      lineBytes += piece.length
      if (lineBytes > maxMessageBytes) return messages.end()
      line.push(piece)
      if (end < 0) return
      messages.push(decoder.decode(Buffer.concat(line)))
      line = []
      lineBytes = 0
      rest = rest.subarray(end + 1)
    }
  })
  child.on('close', () => messages.end())
  child.on('error', () => messages.end())
  child.stdin.on('error', () => {})

  /** Signals the hand's whole group, since a child of the shell may hold the pipe open. */
  const signal = (name: NodeJS.Signals) => {
    try {
      if (child.pid !== undefined) process.kill(-child.pid, name)
    } catch {}
  }
  held.abort = () => signal('SIGKILL')

  return {
    abort: () => signal('SIGKILL'),
    close() {
      // End of input ends the hand, and SIGTERM to its group bounds a hand that does not stop.
      child.stdin.end()
      signal('SIGTERM')
      child.kill()
    },
    next: () => messages.next(),
    send: (text) => {
      // JSON escapes every newline inside a frame, so a newline ends one.
      child.stdin.write(`${text}\n`)
    },
  }
}

/** Messages in arrival order, each read once, and the end of the connection. */
function queue() {
  const ready: string[] = []
  const waiting: { reject(error: Error): void; resolve(text: string): void }[] = []
  let ended = false

  return {
    end() {
      ended = true
      for (const waiter of waiting.splice(0)) waiter.reject(new AttachError({ reason: 'dropped' }))
    },
    next(): Promise<string> {
      const text = ready.shift()
      if (text !== undefined) return Promise.resolve(text)
      if (ended) return Promise.reject(new AttachError({ reason: 'dropped' }))
      return new Promise((resolve, reject) => waiting.push({ reject, resolve }))
    },
    push(text: string) {
      if (ended) return
      const waiter = waiting.shift()
      if (waiter) waiter.resolve(text)
      else ready.push(text)
    },
  }
}

/** Thrown when a hand cannot be attached, with why as `reason`. */
export class AttachError extends Errors.BaseError {
  override readonly name = 'Hand.AttachError'
  /** Why the hand could not be attached, as `zeptos` names it. */
  readonly reason: AttachError.Reason

  constructor(options: { reason: AttachError.Reason }) {
    super('The hand could not be attached.', { details: options.reason })
    this.reason = options.reason
  }
}

/** Types of {@link AttachError}. */
export declare namespace AttachError {
  type Reason = 'bad-frame' | 'connect-failed' | 'dropped' | 'invalid-url' | 'refused' | 'timed-out'
}
