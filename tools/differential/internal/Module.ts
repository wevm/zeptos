/**
 * Calls the exports of one Wasm module as a JavaScript host does: it copies each text in, reads the
 * result's texts and fields, and frees both.
 * @module
 */
import type * as Random from './Random.ts'

/** An argument: a text, passed as a pointer and a length, a number, or the handle that a call kept. */
export type Value = Uint8Array | bigint | number | { handle: string }

/** One call of an export, whose name lacks the module's prefix. */
export type Call = {
  /** The name under which later calls find the handle that this one returns. */
  keep?: string
  /** The export, such as `read` for `zm_read`. */
  name: string
  /** What the export returns: a result to read and free, a number, a handle, or nothing. */
  returns: 'handle' | 'nothing' | 'number' | 'result'
  /** The arguments in order. */
  values: readonly Value[]
}

/** The calls of one module, and how to read its results. */
export type Suite = {
  /** Yields calls without an end, and receives what the oracle returned for each. */
  calls: (random: Random.Random) => Iterator<Call, void, string>
  /** The export that says whether a result has a second text, such as `extra` for `zh_result_extra`. */
  extra?: string
  /** The number fields of a result, such as `kind` for `zi_result_kind`. */
  fields: readonly string[]
  /** The prefix of the module's exports, such as `zm`. */
  prefix: string
}

type Exports = Record<string, (...values: (bigint | number)[]) => number | bigint | undefined> & {
  memory: WebAssembly.Memory
}

/** One loaded module. */
export type Loaded = {
  /** Makes `call`, and returns its result as one text. A trap is a result too. */
  run: (call: Call) => string
}

/** One character for each byte, which `Buffer.from(text, 'latin1')` takes back. */
const decode = (bytes: Uint8Array) => Buffer.from(bytes).toString('latin1')

/** Instantiates the module `bytes` holds. */
export function load(bytes: Uint8Array<ArrayBuffer>, suite: Suite): Loaded {
  const module = new WebAssembly.Module(bytes)
  const start = () => new WebAssembly.Instance(module, {}).exports as unknown as Exports
  let exports = start()
  // The handles that calls kept. A trap ends them with its instance.
  const handles = new Map<string, number>()

  const make = (name: string, ...values: (bigint | number)[]) => {
    const call = exports[`${suite.prefix}_${name}`]
    if (!call) throw new Error(`no export ${suite.prefix}_${name}`)
    return call(...values)
  }

  return {
    run(call) {
      const held: [number, number][] = []
      const values = call.values.flatMap((value) => {
        if (typeof value !== 'object') return [value]
        if (!(value instanceof Uint8Array)) return [handles.get(value.handle) ?? 0]
        const at = Number(make('allocate', value.length))
        // Zig allocates nothing for an empty text, and its address lies outside the memory.
        if (value.length > 0) new Uint8Array(exports.memory.buffer).set(value, at)
        held.push([at, value.length])
        return [at, value.length]
      })
      try {
        const returned = make(call.name, ...values)
        for (const [at, len] of held) make('free', at, len)
        if (call.returns === 'nothing') return 'nothing'
        if (call.returns === 'number') return `${returned}`
        if (call.returns === 'handle') {
          if (call.keep) handles.set(call.keep, Number(returned))
          return returned === 0 ? 'none' : 'handle'
        }
        if (returned === 0 || returned === undefined) return 'none'

        const read = (at: string, len: string) => {
          const [from, size] = [make(at, returned), make(len, returned)].map((n) => Number(n) >>> 0)
          return size! > 0 ? decode(new Uint8Array(exports.memory.buffer, from!, size)) : ''
        }
        const text = read('result_ptr', 'result_len')
        const fields = suite.fields.map((field) => `${field}=${make(`result_${field}`, returned)}`)
        if (suite.extra && make(`result_${suite.extra}`, returned) === 1)
          fields.push(`${suite.extra}=${read(`result_${suite.extra}_ptr`, `result_${suite.extra}_len`)}`)
        make('result_free', returned)
        return [...fields, text].join(' ')
      } catch (error) {
        if (!(error instanceof WebAssembly.RuntimeError)) throw error
        exports = start()
        handles.clear()
        return 'trap'
      }
    },
  }
}

/** Writes an argument for a report. */
export function show(value: Value): string {
  if (value instanceof Uint8Array) return JSON.stringify(decode(value))
  return typeof value === 'object' ? `handle ${value.handle}` : `${value}`
}
