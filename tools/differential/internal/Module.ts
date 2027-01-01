/**
 * Calls the exports of one Wasm module as a JavaScript host does: it copies each text in, reads the
 * result's text and fields, and frees both.
 * @module
 */
import type * as Random from './Random.ts'

/** An object that an earlier call returned, by the name its call gave it. */
export type Handle = { handle: string }

/** A text of a length that the export knows, passed as its pointer alone. */
export type Address = { bytes: Uint8Array }

/** An argument: a text, passed as a pointer and a length, a number, or an object. */
export type Value = Address | Handle | Uint8Array | bigint | number

/** One call of an export, whose name lacks the module's prefix. */
export type Call = {
  /** The export, such as `read` for `zm_read`. */
  name: string
  /** What the export returns: an object to keep, a number, a result to read and free, or nothing. */
  returns: Handle | 'nothing' | 'number' | 'result'
  /** The arguments in order. */
  values: readonly Value[]
}

/** What a call returned. */
export type Answer = {
  /** The result's number fields by name. */
  fields: Record<string, bigint | number>
  /** The number the export returned, a result's address left out. */
  number: bigint | number
  /** All of it as one text, which two modules must agree on. */
  shown: string
  /** The result's bytes, or none when the call gave no result. */
  text: Uint8Array | undefined
}

/** The calls of one module, and how to read its results. */
export type Suite = {
  /** Yields calls without an end, and may read the oracle's answer to each. */
  calls: (random: Random.Random) => Iterable<Call, void, Answer>
  /** The number fields of a result, such as `kind` for `zi_result_kind`. */
  fields: readonly string[]
  /** The prefix of the module's exports, such as `zm`. */
  prefix: string
  /** The words of a result to count, such as the names of plans. */
  words?: RegExp
}

type Exports = Record<string, (...values: (bigint | number)[]) => number | bigint | undefined> & {
  memory: WebAssembly.Memory
}

/** One loaded module. */
export type Loaded = {
  /** Makes `call`, and reads its result. A trap is a result too. */
  run: (call: Call) => Answer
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

  // The objects that live between calls. A trap ends them all.
  let objects = new Map<string, number>()
  const plain = (shown: string, number: bigint | number = 0): Answer => ({
    fields: {},
    number,
    shown,
    text: undefined,
  })

  return {
    run(call) {
      const held: [number, number][] = []
      const values = call.values.flatMap((value) => {
        if (typeof value === 'object' && 'handle' in value) return [objects.get(value.handle) ?? 0]
        if (typeof value !== 'object') return [value]
        const bytes = value instanceof Uint8Array ? value : value.bytes
        const at = Number(make('allocate', bytes.length)) >>> 0
        // Zig allocates nothing for an empty text, and its address lies outside the memory.
        if (bytes.length > 0) new Uint8Array(exports.memory.buffer).set(bytes, at)
        held.push([at, bytes.length])
        return bytes === value ? [at, bytes.length] : [at]
      })
      try {
        const returned = make(call.name, ...values)
        for (const [at, len] of held) make('free', at, len)
        if (typeof call.returns === 'object') {
          objects.set(call.returns.handle, Number(returned))
          return plain(returned ? 'an object' : 'none')
        }
        if (call.returns === 'nothing') return plain('')
        if (call.returns === 'number') return plain(`${returned}`, returned)
        if (returned === 0 || returned === undefined) return plain('none')

        const at = Number(make('result_ptr', returned)) >>> 0
        const len = Number(make('result_len', returned))
        const text = len > 0 ? new Uint8Array(exports.memory.buffer).slice(at, at + len) : new Uint8Array()
        const fields = Object.fromEntries(
          suite.fields.map((field) => [field, make(`result_${field}`, returned) ?? 0]),
        )
        make('result_free', returned)
        const shown = suite.fields.map((field) => `${field}=${fields[field]}`)
        return { fields, number: 0, shown: [...shown, decoder.decode(text)].join(' '), text }
      } catch (error) {
        if (!(error instanceof WebAssembly.RuntimeError)) throw error
        exports = start()
        objects = new Map()
        return plain('trap')
      }
    },
  }
}

/** Writes an argument for a report. */
export function show(value: Value): string {
  if (typeof value === 'object' && 'handle' in value) return value.handle
  if (typeof value === 'object' && 'bytes' in value) return `at ${show(value.bytes)}`
  return value instanceof Uint8Array ? JSON.stringify(decoder.decode(value)) : `${value}`
}
