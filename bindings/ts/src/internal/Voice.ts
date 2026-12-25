/**
 * The bridge to `zeptos-voice.wasm`, which makes every decision of a voice
 * (`src/voice/conversation.zig`): it takes one input as JSON and returns the actions as JSON. The
 * ABI is documented at the top of `src/voice/wasm.zig`.
 * @module
 */
import type * as FsPromises from 'node:fs/promises'
import * as Errors from '../Errors.js'

const decoder = new TextDecoder()
const encoder = new TextEncoder()

type Exports = {
  memory: WebAssembly.Memory
  zv_allocate(len: number): number
  zv_close(voice: number): void
  zv_free(ptr: number, len: number): void
  zv_open(dialect: number): number
  zv_result_free(result: number): void
  zv_result_len(result: number): number
  zv_result_ptr(result: number): number
  zv_session_config(ptr: number, len: number): number
  zv_step(voice: number, ptr: number, len: number): number
}

/** The module's instance. */
export type Module = {
  /** The module's exports. */
  exports: Exports
}

/** A session event, reduced to what the voice reads, with the core's field names. */
export type Event =
  | { kind: 'completed'; request_id: string }
  | { kind: 'failed'; reason: string; request_id: string }
  | { kind: 'message'; request_id: string; text: string }
  | { kind: 'prompt'; request_id: string; text: string }
  | { kind: 'started'; request_id: string }
  | { from: string; kind: 'steered'; request_id: string }
  | { kind: 'tool'; request_id: string; tool: string }

/** One input of the core, as `zv_step` reads it. */
export type Input =
  | ({ type: 'event' | 'history' } & Event)
  | { failed: string; id: string; type: 'routed' }
  | { id: string; request_id: string; type: 'routed' }
  | { json: string; type: 'live' }
  | { reason: string; type: 'disconnected' }
  | { type: 'close' }

/** One action of the core, as `zv_step` writes it. */
export type Action =
  | { event: string; type: 'send' }
  | { id: string; prompt: string | null; type: 'delegated' }
  | { code: string | null; message: string; type: 'live_error' }
  | { failed: string | null; id: string; prompt: string; request_id: string | null; type: 'routed' }
  | { id: string; prompt: string; type: 'route' }
  | { ids: readonly string[]; outcome: 'answered' | 'failed'; text: string; type: 'settled' }
  | { reason: string; type: 'ended' }
  | { text: string; type: 'unexpected' }

/** Reads `zeptos-voice.wasm` from beside this module, or `undefined` without a filesystem. */
export async function compile(): Promise<WebAssembly.Module | undefined> {
  const fs = (
    globalThis as { process?: { getBuiltinModule?: (name: string) => unknown } }
  ).process?.getBuiltinModule?.('node:fs/promises') as typeof FsPromises | undefined
  if (!fs) return undefined
  return WebAssembly.compile(
    await fs.readFile(new URL(/* @vite-ignore */ './zeptos-voice.wasm', import.meta.url)),
  )
}

/** Instantiates `module`. */
export async function load(module: WebAssembly.Module): Promise<Module> {
  return {
    exports: (await WebAssembly.instantiate(module, {})).exports as unknown as Exports,
  }
}

/** Calls `fn` with `text` copied into the module's memory, and decodes the result it returns. */
function call(
  module: Module,
  options: { fn: (ptr: number, len: number) => number; text: string },
): string {
  const { fn, text } = options
  const exports = module.exports
  const bytes = encoder.encode(text)
  const ptr = bytes.length === 0 ? 0 : exports.zv_allocate(bytes.length) >>> 0
  if (bytes.length > 0 && ptr === 0) throw outOfMemory()
  new Uint8Array(exports.memory.buffer).set(bytes, ptr)
  const result = (() => {
    try {
      return fn(ptr, bytes.length)
    } finally {
      if (ptr !== 0) exports.zv_free(ptr, bytes.length)
    }
  })()
  if (result === 0) throw outOfMemory()
  try {
    const at = exports.zv_result_ptr(result) >>> 0
    return decoder.decode(
      new Uint8Array(exports.memory.buffer).subarray(at, at + exports.zv_result_len(result)),
    )
  } finally {
    exports.zv_result_free(result)
  }
}

/** The protocols the core speaks, by the number `zv_open` takes. */
const dialects = { gemini: 1, 'gpt-live': 0 } as const

/** A protocol the core speaks. */
export type Dialect = keyof typeof dialects

/** The session config: GPT-Live's `session` of `POST /v1/live/sessions`, or Gemini's `setup`. */
export function sessionConfig(
  module: Module,
  config: {
    dialect: Dialect
    instructions?: string | undefined
    model?: string | undefined
    voice?: string | undefined
  },
): Record<string, unknown> {
  return JSON.parse(
    call(module, {
      fn: (ptr, len) => module.exports.zv_session_config(ptr, len),
      text: JSON.stringify(config),
    }),
  ) as Record<string, unknown>
}

/** A conversation in the module that speaks `dialect`. */
export function open(module: Module, dialect: Dialect) {
  const handle = module.exports.zv_open(dialects[dialect])
  if (handle === 0) throw outOfMemory()
  return {
    close: () => module.exports.zv_close(handle),
    step: (input: Input) =>
      JSON.parse(
        call(module, {
          fn: (ptr, len) => module.exports.zv_step(handle, ptr, len),
          text: JSON.stringify(input),
        }),
      ) as readonly Action[],
  }
}

function outOfMemory() {
  return new Errors.BaseError('The voice module is out of memory.')
}
