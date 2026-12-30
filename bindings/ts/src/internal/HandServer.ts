/**
 * The bridge to `zeptos-hand-server.wasm`, which holds a hand server's decisions
 * (`src/hand/server.zig`) as `zeptos hand` runs them: the catalog, what each frame from the brain
 * asks, retained replies, selected tools, the frame limit, the reply forms, and pricing. The ABI
 * is documented at the top of `src/hand/server_wasm.zig`.
 * @module
 */
import * as Errors from '../Errors.js'

const decoder = new TextDecoder()
const encoder = new TextEncoder()

/** The facts the catalog advertises, and the pricing rules, as `zeptos hand` gathers them. */
export type Options = {
  /** The host runs Code Mode cells, so the catalog leaves out `tools_only`. */
  cells: boolean
  /** The workspace is a git repository. */
  isGit: boolean
  /** The hand's name. */
  name: string
  /** The operating system's version. */
  osVersion: string
  /** The platform, such as `linux`. */
  platform: string
  /** A pricing rules file's text, or `undefined` for none. */
  pricing: string | undefined
  /** The id of the hand's runtime. */
  runtimeId: string
  /** The shell that runs commands. */
  shell: string
  /** The workspace directory. */
  workspace: string
}

/** One call the brain asked for, as `zh_server_receive` writes it. */
export type Call = {
  /** Whether a Bash command may run in the background, or ends at its timeout. */
  background: boolean
  /** The call's `output_token_budget` as a decimal u64, or `null` when it names none. */
  budget: string | null
  /** The model's id for the call, empty when the request names none. */
  call_id: string
  /** The request asks for the compact reply. */
  compact: boolean
  /** A decimal u64. */
  id: string
  /** The session has no past before this hand's process, so its `Write` needs no Read. */
  fresh: boolean
  /** The raw JSON of the tool's input. */
  input: string
  /** The model the call came from, empty when the request names none. */
  model: string
  /** The tool's name. */
  name: string
  /** For a `Notices` request, how long it may wait, or `null` for a tool call. */
  notices_ms: number | null
  /** The request asks for the text before the output apart, in a compact reply. */
  output_prefix: boolean
  /** The hand keeps the reply until the brain acks it. */
  resumable: boolean
  /** The session the call belongs to. */
  session: string
  /** The turn the call belongs to, empty when it names none. */
  turn: string
}

/**
 * A cell operation the host carries out (`src/hand/cells.zig`): a `cell` operation for the cell
 * runtime, a nested call that runs as a call does, a timer of `payload` milliseconds, or a
 * `cancel` of operation `stream`. Each answer goes to `cellAnswer`.
 */
export type CellOp = {
  /** For a `tool`: the nested call, whose id is the operation's. */
  call?: Call | undefined
  /** A decimal u64. */
  id: string
  /** What the operation does. */
  kind: 'cancel' | 'cell' | 'tool' | 'wait'
  /** The operation's input, such as the timer's milliseconds. */
  payload: string
  /** A decimal u64. */
  stream: string
}

/** What to do with one frame from the brain. */
export type Action = {
  /** A frame to send once the calls in `stop` have sent their replies. */
  after: string | null
  /** Cell operations to carry out in order, after the frames. */
  cell: readonly CellOp[]
  /** Frames to send first. */
  send: readonly string[]
  /** A call to start after the frames, or `null`. */
  start: Call | null
  /** Decimal ids of the calls to stop. */
  stop: readonly string[]
}

/** How a call ended. */
export type Ran =
  | { cancelled: true }
  | { busy: boolean; notices: readonly string[] }
  | { is_error: boolean; notices: readonly string[]; output: string }

/** A hand server's decisions, kept across the brains it serves. */
export type Server = {
  /** The `catalog` frame the hand sends first on each connection. */
  catalog(): string
  /** Cell operation `op` ended with `status` and `text`: the replies and operations that follow. */
  cellAnswer(op: string, options: { status: number; text: string }): Action
  /** Frees the server. */
  close(): void
  /** The connection ended: the cell operations that stop what its cells ran. */
  disconnected(): Action
  /** The reply of `call`, which ended as `ran`. */
  finish(call: Call, ran: Ran): string
  /** What to do with one text frame from the brain. */
  receive(text: string): Action
  /** `text` as it goes to the wire, with the charge of a quoted request. */
  stamp(text: string): string
}

type Exports = {
  memory: WebAssembly.Memory
  zs_allocate(len: number): number
  zs_free(ptr: number, len: number): void
  zs_result_error(result: number): number
  zs_result_free(result: number): void
  zs_result_kind(result: number): number
  zs_result_len(result: number): number
  zs_result_ptr(result: number): number
  zs_server_catalog(handle: number): number
  zs_server_cell_answer(
    handle: number,
    opPtr: number,
    opLen: number,
    status: number,
    ptr: number,
    len: number,
  ): number
  zs_server_close(handle: number): void
  zs_server_disconnected(handle: number): number
  zs_server_finish(
    handle: number,
    callPtr: number,
    callLen: number,
    ranPtr: number,
    ranLen: number,
  ): number
  zs_server_open(ptr: number, len: number): number
  zs_server_pricing_error(ptr: number, len: number): number
  zs_server_receive(handle: number, ptr: number, len: number): number
  zs_server_stamp(handle: number, ptr: number, len: number): number
}

/** Reads `zeptos-hand-server.wasm` from beside this module. */
export async function compile(): Promise<WebAssembly.Module> {
  const fs = process.getBuiltinModule('node:fs/promises')
  return WebAssembly.compile(
    await fs.readFile(new URL(/* @vite-ignore */ './zeptos-hand-server.wasm', import.meta.url)),
  )
}

/**
 * Instantiates `compiled` and opens a server with `options`. Throws a `pricing` error with the
 * rules file's problem when its rules do not read.
 */
export async function open(
  compiled: WebAssembly.Module,
  options: Options,
): Promise<{ pricingError: string } | { server: Server }> {
  const exports = (await WebAssembly.instantiate(compiled, {})).exports as unknown as Exports
  const view = () => new Uint8Array(exports.memory.buffer)

  /**
   * Copies each string into the module, calls `fn` with pointer and length pairs, and frees them.
   */
  function withStrings(
    strings: readonly string[],
    fn: (args: readonly number[]) => number,
  ): number {
    const held = strings.map((value) => {
      const bytes = encoder.encode(value)
      const ptr = bytes.length === 0 ? 0 : exports.zs_allocate(bytes.length) >>> 0
      if (bytes.length > 0 && ptr === 0) throw outOfMemory()
      view().set(bytes, ptr)
      return [ptr, bytes.length] as const
    })
    try {
      return fn(held.flat())
    } finally {
      for (const [ptr, len] of held) if (ptr !== 0) exports.zs_free(ptr, len)
    }
  }

  /** Reads and frees `result`. */
  function take(result: number) {
    if (result === 0) throw outOfMemory()
    try {
      const ptr = exports.zs_result_ptr(result) >>> 0
      return {
        kind: exports.zs_result_kind(result),
        text: decoder.decode(view().subarray(ptr, ptr + exports.zs_result_len(result))),
      }
    } finally {
      exports.zs_result_free(result)
    }
  }

  if (options.pricing !== undefined) {
    const checked = take(
      withStrings([options.pricing], (a) => exports.zs_server_pricing_error(a[0]!, a[1]!)),
    )
    if (checked.kind === 0) return { pricingError: checked.text }
  }

  const wire = JSON.stringify({
    cells: options.cells,
    is_git: options.isGit,
    name: options.name,
    os_version: options.osVersion,
    platform: options.platform,
    pricing: options.pricing ?? null,
    runtime_id: options.runtimeId,
    shell: options.shell,
    workspace: options.workspace,
  })
  const handle = withStrings([wire], (a) => exports.zs_server_open(a[0]!, a[1]!))
  if (handle === 0) throw outOfMemory()

  return {
    server: {
      catalog: () => take(exports.zs_server_catalog(handle)).text,
      cellAnswer: (op, options) =>
        JSON.parse(
          take(
            withStrings([op, options.text], (a) =>
              exports.zs_server_cell_answer(handle, a[0]!, a[1]!, options.status, a[2]!, a[3]!),
            ),
          ).text,
        ) as Action,
      close: () => exports.zs_server_close(handle),
      disconnected: () => JSON.parse(take(exports.zs_server_disconnected(handle)).text) as Action,
      finish: (call, ran) =>
        take(
          withStrings([JSON.stringify(call), JSON.stringify(ran)], (a) =>
            exports.zs_server_finish(handle, a[0]!, a[1]!, a[2]!, a[3]!),
          ),
        ).text,
      receive: (text) =>
        JSON.parse(
          take(withStrings([text], (a) => exports.zs_server_receive(handle, a[0]!, a[1]!))).text,
        ) as Action,
      stamp: (text) =>
        take(withStrings([text], (a) => exports.zs_server_stamp(handle, a[0]!, a[1]!))).text,
    },
  }
}

function outOfMemory() {
  return new Errors.BaseError('The hand server module is out of memory.')
}
