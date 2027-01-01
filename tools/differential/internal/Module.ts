/**
 * Calls the exports of one Wasm module as a JavaScript host does: it copies each text in, reads the
 * result's text and fields, and frees both.
 * @module
 */
import type * as Random from './Random.ts'

/** An argument: a text, passed as a pointer and a length, or a number. */
export type Value = Uint8Array | bigint | number

/** One call of an export, whose name lacks the module's prefix. */
export type Call = {
  /** The export, such as `read` for `zm_read`. */
  name: string
  /** What the export returns: a result to read and free, or a number. */
  returns: 'number' | 'result'
  /** The arguments in order. */
  values: readonly Value[]
}

/** The calls of one module, and how to read its results. */
export type Suite = {
  /** Yields calls without an end. */
  calls: (random: Random.Random) => Iterable<Call>
  /** The number fields of a result, such as `kind` for `zi_result_kind`. */
  fields: readonly string[]
  /** The prefix of the module's exports, such as `zm`. */
  prefix: string
  /** The words of a result to count, such as the names of plans. */
  words?: RegExp | undefined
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
  const start = () => new WebAssembly.Instance(module, {}).exports as unknown as Exports
  let exports = start()

  const make = (name: string, ...values: (bigint | number)[]) => {
    const call = exports[`${suite.prefix}_${name}`]
    if (!call) throw new Error(`no export ${suite.prefix}_${name}`)
    return call(...values)
  }

  return {
    run(call) {
      const held: [number, number][] = []
      const values = call.values.flatMap((value) => {
        if (!(value instanceof Uint8Array)) return [value]
        const at = Number(make('allocate', value.length))
        // Zig allocates nothing for an empty text, and its address lies outside the memory.
        if (value.length > 0) new Uint8Array(exports.memory.buffer).set(value, at)
        held.push([at, value.length])
        return [at, value.length]
      })
      try {
        const returned = make(call.name, ...values)
        for (const [at, len] of held) make('free', at, len)
        if (call.returns === 'number') return `${returned}`
        if (returned === 0 || returned === undefined) return 'none'

        const at = Number(make('result_ptr', returned))
        const len = Number(make('result_len', returned))
        const text = len > 0 ? decoder.decode(new Uint8Array(exports.memory.buffer, at, len)) : ''
        const fields = suite.fields.map((field) => `${field}=${make(`result_${field}`, returned)}`)
        make('result_free', returned)
        return [...fields, text].join(' ')
      } catch (error) {
        if (!(error instanceof WebAssembly.RuntimeError)) throw error
        exports = start()
        return 'trap'
      }
    },
  }
}

/** Writes an argument for a report. */
export function show(value: Value): string {
  return value instanceof Uint8Array ? JSON.stringify(decoder.decode(value)) : `${value}`
}
