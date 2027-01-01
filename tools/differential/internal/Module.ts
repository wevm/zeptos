/**
 * Calls the exports of one Wasm module as a JavaScript host does: it copies each text in, reads the
 * result's text and fields, and frees both. A suite may keep a result under a name for later calls, and
 * serve the module's imports from files in memory.
 * @module
 */
import * as Files from './Files.ts'
import type * as Random from './Random.ts'

/**
 * An argument: a text, passed as a pointer and a length, a number, a text of a known length, passed as a
 * pointer alone, or what an earlier call kept under a name, 0 when it kept nothing.
 */
export type Value = Uint8Array | bigint | number | { bytes: Uint8Array } | { kept: string }

/** One call of an export, whose name lacks the module's prefix. */
export type Call = {
  /** Changes the files before the call, as another program would. */
  act?: ((files: Files.Files) => void) | undefined
  /** Keeps what the export returns under this name, and does not free it. */
  keep?: string | undefined
  /** The export, such as `read` for `zm_read`. */
  name: string
  /** What the export returns: a result to read and free, a handle, a number, or nothing. */
  returns: 'handle' | 'none' | 'number' | 'result'
  /** The arguments in order. */
  values: readonly Value[]
}

/** The calls of one module, and how to read its results. */
export type Suite = {
  /** Yields calls without an end. */
  calls: (random: Random.Random) => Iterable<Call>
  /** The number fields of a result, such as `kind` for `zi_result_kind`. */
  fields: readonly string[]
  /** Serves the module's imports from files in memory, and compares them after each call. */
  files?: boolean
  /** The prefix of the module's exports, such as `zm`. */
  prefix: string
  /**
   * The texts of a result, such as `cwd` for `zw_result_cwd_ptr` and `zw_result_cwd_len`, or with a
   * length for one that has no `_len`. Without them a result has one, `_result_ptr` and `_result_len`.
   */
  texts?: readonly (readonly [string, number?])[]
}

type Exports = Record<string, (...values: (bigint | number)[]) => number | bigint | undefined> & {
  memory: WebAssembly.Memory
}

/** One loaded module. */
export type Loaded = {
  /** Makes `call`, and returns its result as one text. A trap is a result too. */
  run: (call: Call) => string
}

const decoder = new TextDecoder('latin1')

/** Instantiates the module `bytes` holds. */
export function load(bytes: Uint8Array<ArrayBuffer>, suite: Suite): Loaded {
  const module = new WebAssembly.Module(bytes)
  const files = suite.files ? Files.create() : undefined
  const kept = new Map<string, number>()
  const start = () => {
    kept.clear()
    const imports = files?.imports(() => exports.memory) ?? {}
    return new WebAssembly.Instance(module, imports).exports as unknown as Exports
  }
  let exports = start()

  const make = (name: string, ...values: (bigint | number)[]) => {
    const call = exports[`${suite.prefix}_${name}`]
    if (!call) throw new Error(`no export ${suite.prefix}_${name}`)
    return call(...values)
  }

  /** Reads the texts and fields of a result. */
  const read = (result: number) => {
    const texts = (suite.texts ?? [['']]).map(([name, size]) => {
      const part = name === '' ? 'result' : `result_${name}`
      const at = Number(make(`${part}_ptr`, result)) >>> 0
      const len = size ?? Number(make(`${part}_len`, result))
      if (size !== undefined && at === 0) return 'none'
      return len > 0 ? decoder.decode(new Uint8Array(exports.memory.buffer, at, len)) : ''
    })
    const fields = suite.fields.map((field) => `${field}=${make(`result_${field}`, result)}`)
    return [...fields, ...texts].join(' ')
  }

  const run = (call: Call): string => {
    const held: [number, number][] = []
    const copy = (value: Uint8Array) => {
      const at = Number(make('allocate', value.length)) >>> 0
      // Zig allocates nothing for an empty text, and its address lies outside the memory.
      if (value.length > 0) new Uint8Array(exports.memory.buffer).set(value, at)
      held.push([at, value.length])
      return at
    }
    try {
      const values = call.values.flatMap((value) => {
        if (value instanceof Uint8Array) return [copy(value), value.length]
        if (typeof value !== 'object') return [value]
        return ['kept' in value ? (kept.get(value.kept) ?? 0) : copy(value.bytes)]
      })
      const returned = make(call.name, ...values)
      for (const [at, len] of held) make('free', at, len)
      if (call.returns === 'none') return 'done'
      if (call.returns === 'number') return `${returned}`
      if (call.keep !== undefined) kept.set(call.keep, Number(returned))
      if (returned === 0 || returned === undefined) return 'none'
      if (call.returns === 'handle') return 'handle'

      const result = read(Number(returned))
      if (call.keep === undefined) make('result_free', returned)
      return result
    } catch (error) {
      if (!(error instanceof WebAssembly.RuntimeError)) throw error
      exports = start()
      return 'trap'
    }
  }

  return {
    run(call) {
      if (files) call.act?.(files)
      const result = run(call)
      return files ? `${result}\n${files.take()}` : result
    },
  }
}

/** Writes an argument for a report. */
export function show(value: Value): string {
  if (value instanceof Uint8Array) return JSON.stringify(decoder.decode(value))
  if (typeof value !== 'object') return `${value}`
  return 'kept' in value ? `kept ${value.kept}` : show(value.bytes)
}
