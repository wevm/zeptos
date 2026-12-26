/**
 * The bridge to `zeptos-remote.wasm`, which decides for a session that several devices share: a
 * device's pending list, inbox, and copy of the log (`src/remote/device.zig` over
 * `src/core/follow.zig`), the files its prompts name (`src/remote/files.zig`), and the rules of
 * the store server (`src/remote/rules.zig`). The top of `src/remote/wasm.zig` documents the ABI.
 * @module
 */
import type * as FsPromises from 'node:fs/promises'
import * as Errors from '../Errors.js'

/** The most bytes one append's body holds, `max_append_bytes`. */
export const maxAppendBytes = 16 << 20

/** The most bytes one channel message holds, `max_message_bytes`. */
export const maxMessageBytes = 1 << 20

/** The most messages that wait unclaimed in an inbox, `limits.inbox`. */
export const inboxLimit = 64

const decoder = new TextDecoder()
const encoder = new TextEncoder()

type Exports = {
  memory: WebAssembly.Memory
  zr_add(device: number, ptr: number, len: number, ready: number): number
  zr_again(device: number, ptr: number, len: number): number
  zr_allocate(len: number): number
  zr_close(device: number): void
  zr_copied(device: number, length: number): void
  zr_direct(device: number, id: bigint): number
  zr_file(ptr: number, len: number): number
  zr_free(ptr: number, len: number): void
  zr_hold(device: number, holding: number): void
  zr_holder(device: number, now: bigint): number
  zr_inbox(device: number, ptr: number, len: number): number
  zr_inbox_begin(device: number, position: number): void
  zr_inbox_length(device: number): number
  zr_may_append(
    session: number,
    sessionLen: number,
    scope: number,
    scopeLen: number,
    fence: number,
    fenceLen: number,
  ): number
  zr_may_read(session: number, sessionLen: number, scope: number, scopeLen: number): number
  zr_next(device: number, now: bigint, current: number): number
  zr_open(ptr: number, len: number, pending: number, inbox: number): number
  zr_pending(device: number, ptr: number, len: number): number
  zr_pending_base(ptr: number, len: number): number
  zr_pending_begin(device: number, position: number): void
  zr_pending_length(device: number): number
  zr_place(namespace: number, nsLen: number, scope: number, scopeLen: number): number
  zr_deny(device: number, id: bigint, ptr: number, len: number): number
  zr_result_free(result: number): void
  zr_result_id(result: number): bigint
  zr_result_kind(result: number): number
  zr_result_len(result: number): number
  zr_result_ptr(result: number): number
  zr_result_value(result: number): number
  zr_route(
    method: number,
    methodLen: number,
    path: number,
    pathLen: number,
    query: number,
    queryLen: number,
  ): number
  zr_rows(device: number, from: number, count: number): number
  zr_start(device: number): void
  zr_show(device: number, ptr: number, len: number): number
  zr_unclaimed(device: number): number
  zr_uploaded(device: number, id: bigint): void
  zr_withdraw(device: number, ptr: number, len: number): number
}

/** The module's instance. */
export type Module = {
  /** The module's exports. */
  exports: Exports
}

/** Reads `zeptos-remote.wasm` from beside this module, or `undefined` without a filesystem. */
export async function compile(): Promise<WebAssembly.Module | undefined> {
  const fs = (
    globalThis as { process?: { getBuiltinModule?: (name: string) => unknown } }
  ).process?.getBuiltinModule?.('node:fs/promises') as typeof FsPromises | undefined
  if (!fs) return undefined
  return WebAssembly.compile(
    await fs.readFile(new URL(/* @vite-ignore */ './zeptos-remote.wasm', import.meta.url)),
  )
}

/** Instantiates `module`. */
export async function load(module: WebAssembly.Module): Promise<Module> {
  return {
    exports: (await WebAssembly.instantiate(module, {})).exports as unknown as Exports,
  }
}

type Taken = { id: number; kind: number; text: string; value: number }

/** Copies `texts` into the module's memory for the length of `fn`, as pointers and lengths. */
function withBytes<value>(
  module: Module,
  options: { fn: (...ranges: number[]) => value; texts: readonly string[] },
): value {
  const { exports } = module
  const ranges: number[] = []
  try {
    for (const text of options.texts) {
      const bytes = encoder.encode(text)
      const ptr = bytes.length === 0 ? 0 : exports.zr_allocate(bytes.length) >>> 0
      if (bytes.length > 0 && ptr === 0) throw outOfMemory()
      new Uint8Array(exports.memory.buffer).set(bytes, ptr)
      ranges.push(ptr, bytes.length)
    }
    return options.fn(...ranges)
  } finally {
    for (let i = 0; i < ranges.length; i += 2)
      if (ranges[i]) exports.zr_free(ranges[i]!, ranges[i + 1]!)
  }
}

function take(module: Module, result: number): Taken {
  const { exports } = module
  if (result === 0) throw outOfMemory()
  try {
    const ptr = exports.zr_result_ptr(result) >>> 0
    // An empty text has a pointer past the memory, which `subarray` clamps.
    const memory = new Uint8Array(exports.memory.buffer)
    const bytes = memory.subarray(ptr, ptr + exports.zr_result_len(result))
    return {
      id: Number(exports.zr_result_id(result)),
      kind: exports.zr_result_kind(result),
      text: decoder.decode(bytes),
      value: exports.zr_result_value(result) >>> 0,
    }
  } finally {
    exports.zr_result_free(result)
  }
}

const planKinds = [
  'none',
  'send',
  'admit',
  'wake',
  'drop',
  'refuse',
  'copy',
  'read',
  'mark',
  'upload',
] as const

/** What a device does next, `Plan` in `src/remote/device.zig`. */
export type Plan = {
  /** The input that `send`, `admit`, `drop`, and `refuse` name. */
  id: number
  /** The step. */
  kind: (typeof planKinds)[number]
  /**
   * The row of `send`, `drop`, `refuse`, and `mark`, the command of `admit`, or the digest of
   * `upload`.
   */
  text: string
  /**
   * The rows to skip for `copy`, the position to read from for `read`, or the rows of the file for
   * `upload`.
   */
  value: number
}

/** One process's view of a device's pending list, inbox, and copy of the log. */
export type Device = ReturnType<typeof device>

/** Opens a {@link Device} with at most `pending` inputs. */
export function device(module: Module, options: { pending: number }) {
  const { exports } = module
  const me = crypto.randomUUID()
  const handle = withBytes(module, {
    fn: (ptr, len) => exports.zr_open(ptr!, len!, options.pending, inboxLimit),
    texts: [me],
  })
  if (handle === 0) throw outOfMemory()

  function plan(result: number): Plan {
    const { id, kind, text, value } = take(module, result)
    return { id, kind: planKinds[kind]!, text, value }
  }
  function ingest(row: string, read: (device: number, ptr: number, len: number) => number) {
    if (withBytes(module, { fn: (ptr, len) => read(handle, ptr!, len!), texts: [row] }) === 0)
      throw outOfMemory()
  }

  return {
    /**
     * The pending row that adds `command`, or why the list does not take it: it is full (F8), or the
     * command is longer than a server takes. With `ready` the caller sends it at once.
     */
    add(command: string, ready: boolean): { row: string } | 'kept' | 'pending-full' | 'too-large' {
      const row = withBytes(module, {
        fn: (ptr, len) => take(module, exports.zr_add(handle, ptr!, len!, ready ? 1 : 0)),
        texts: [command],
      })
      if (row.kind === 0) return { row: row.text }
      if (row.kind === 3) return 'kept'
      return row.kind === 1 ? 'pending-full' : 'too-large'
    },
    /** The row that marks or ends an input, after rows of another process took its place. */
    again: (row: string) =>
      withBytes(module, {
        fn: (ptr, len) => plan(exports.zr_again(handle, ptr!, len!)),
        texts: [row],
      }),
    close: () => exports.zr_close(handle),
    copied: (length: number) => exports.zr_copied(handle, length),
    direct: (id: number) => plan(exports.zr_direct(handle, BigInt(id))),
    hold: (holding: boolean) => exports.zr_hold(handle, holding ? 1 : 0),
    inbox: {
      begin: (position: number) => exports.zr_inbox_begin(handle, position),
      ingest: (row: string) => ingest(row, exports.zr_inbox),
      length: () => exports.zr_inbox_length(handle),
      /** The messages that wait unclaimed. */
      unclaimed: () => exports.zr_unclaimed(handle),
    },
    /** Whether some process holds the session's lease. */
    live: (now: number) => exports.zr_holder(handle, BigInt(now)) !== 0,
    next: (now: number, current: boolean) =>
      plan(exports.zr_next(handle, BigInt(now), current ? 1 : 0)),
    pending: {
      begin: (position: number) => exports.zr_pending_begin(handle, position),
      ingest: (row: string) => ingest(row, exports.zr_pending),
      length: () => exports.zr_pending_length(handle),
    },
    /** The host read the stored list to its end, so an input read from now on was never sent. */
    start: () => exports.zr_start(handle),
    /** The server, or the brain on this device, refused input `id` for good. */
    deny: (id: number, code: string) =>
      withBytes(module, {
        fn: (ptr, len) => plan(exports.zr_deny(handle, BigInt(id), ptr!, len!)),
        texts: [code],
      }),
    rows: (from: number, count: number) => plan(exports.zr_rows(handle, from, count)),
    show: (row: string) =>
      withBytes(module, {
        fn: (ptr, len) => plan(exports.zr_show(handle, ptr!, len!)),
        texts: [row],
      }),
    /** The remote store holds the file that the last `upload` of input `id` named (F10). */
    uploaded: (id: number) => exports.zr_uploaded(handle, BigInt(id)),
    /** The row that takes back the input of `requestId`, or no step once an attempt began. */
    withdraw: (requestId: string) =>
      withBytes(module, {
        fn: (ptr, len) => plan(exports.zr_withdraw(handle, ptr!, len!)),
        texts: [requestId],
      }),
  }
}

/** The digest and the size of a file from its base64, or `undefined` for other text. */
export function file(module: Module, data: string): { bytes: number; sha256: string } | undefined {
  const { kind, text, value } = withBytes(module, {
    fn: (ptr, len) => take(module, module.exports.zr_file(ptr!, len!)),
    texts: [data],
  })
  return kind === 0 ? { bytes: value, sha256: text } : undefined
}

/** The bytes that valid base64 decodes to. */
export function sizeOf(data: string): number {
  const padding = data.endsWith('==') ? 2 : data.endsWith('=') ? 1 : 0
  return (data.length / 4) * 3 - padding
}

/** Whether a reader of a pending list may start at `row`. */
export function isPendingBase(module: Module, row: string): boolean {
  return withBytes(module, {
    fn: (ptr, len) => module.exports.zr_pending_base(ptr!, len!) === 1,
    texts: [row],
  })
}

const actions = [
  'not-found',
  'invalid',
  'append',
  'read',
  'follow',
  'send',
  'wake',
  'publish',
  'subscribe',
  'socket',
] as const

/** The route a request names. */
export type Route = {
  /** The route, `not-found`, or `invalid` for a parameter it cannot read. */
  action: (typeof actions)[number]
  /** The position to read from, or the inbox rows the sender of a command read. */
  from: number
  /** The most rows to read. */
  limit: number
  /** The scope of `read` and `follow`, or a channel's topic. */
  name: string
  /** The session in the path, or empty for a route of the namespace. */
  session: string
}

/** Reads the route of a request, whose `path` follows the server's own. */
export function route(
  module: Module,
  options: { method: string; path: string; query: string },
): Route {
  const { id, kind, text, value } = withBytes(module, {
    fn: (...r) => take(module, module.exports.zr_route(r[0]!, r[1]!, r[2]!, r[3]!, r[4]!, r[5]!)),
    texts: [options.method, options.path, options.query],
  })
  const [session = '', name = ''] = text.split('\0')
  return { action: actions[kind]!, from: value, limit: id, name, session }
}

/** Where `scope` of `namespace` lives in the server's store. */
export function place(module: Module, options: { namespace: string; scope: string }): string {
  return withBytes(module, {
    fn: (...r) => take(module, module.exports.zr_place(r[0]!, r[1]!, r[2]!, r[3]!)).text,
    texts: [options.namespace, options.scope],
  })
}

const verdicts = ['allowed', 'forbidden', 'owned', 'claims'] as const

/** Whether a call may go on, `Verdict` in `src/remote/rules.zig`. */
export type Verdict = (typeof verdicts)[number]

/** Whether a route of `session` may read `scope`. */
export function mayRead(module: Module, options: { scope: string; session: string }): Verdict {
  return withBytes(module, {
    fn: (...r) => verdicts[module.exports.zr_may_read(r[0]!, r[1]!, r[2]!, r[3]!)]!,
    texts: [options.session, options.scope],
  })
}

/** Whether an append on a route of `session` may land. */
export function mayAppend(
  module: Module,
  options: { fence: string; scope: string; session: string },
): Verdict {
  const { exports } = module
  return withBytes(module, {
    fn: (...r) => verdicts[exports.zr_may_append(r[0]!, r[1]!, r[2]!, r[3]!, r[4]!, r[5]!)]!,
    texts: [options.session, options.scope, options.fence],
  })
}

function outOfMemory() {
  return new Errors.BaseError('The remote module is out of memory.')
}
