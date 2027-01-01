/**
 * Calls the exports of one Wasm module as a JavaScript host does: it copies each text in, reads the
 * result's text and fields, and frees both.
 * @module
 */
import type * as Random from './Random.ts'

/** A handle that an earlier call of the suite stored in this slot, or none when the slot is empty. */
export type Handle = { slot: number }

/** A text passed as a pointer alone, or a null pointer. Its length is part of the call's contract. */
export type Pointer = { bytes: Uint8Array | undefined }

/** An argument: a text, passed as a pointer and a length, a number, or a handle. */
export type Value = Handle | Pointer | Uint8Array | bigint | number

/** One call of an export, whose name lacks the module's prefix. */
export type Call = {
  /** The export, such as `read` for `zm_read`. */
  name: string
  /** What the host's `answers` return during this call. A call without it answers 1. */
  answer?: number | undefined
  /** What the export returns: a result to read and free, a number, nothing, or a handle for a slot. */
  returns: Handle | 'nothing' | 'number' | 'result'
  /** The arguments in order. */
  values: readonly Value[]
}

/** The calls of one module, and how to read its results. */
export type Suite = {
  /** Yields calls without an end, and receives the oracle's result of each one. */
  calls: (random: Random.Random) => Iterable<Call, void, string>
  /** The number fields of a result, such as `kind` for `zi_result_kind`. */
  fields: readonly string[]
  /**
   * The functions of the host that the module imports from `env`. Each takes a handle, a node and, for
   * one that `text` names, a pointer and a length in place of the node. A result lists their calls.
   */
  imports?: readonly { name: string; takes: 'node' | 'text' }[] | undefined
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

// `TextDecoder` reads `latin1` as Windows-1252, which changes the bytes from 0x80 to 0x9f.
const decode = (bytes: Uint8Array) => Buffer.from(bytes).toString('latin1')

/** Stands between a result and each call of the host in a run's text. No JSON text holds it. */
export const mark = '\u001e'

/** Instantiates the module `bytes` holds. */
export function load(bytes: Uint8Array<ArrayBuffer>, suite: Suite): Loaded {
  const module = new WebAssembly.Module(bytes)
  let log: string[] = []
  let answer = 1
  // The handles by slot. A trap ends them with the instance.
  const slots = new Map<number, number>()
  const env = Object.fromEntries(
    (suite.imports ?? []).map((host) => [
      host.name,
      (handle: number, first: number, len: number) => {
        const slot = [...slots].find((entry) => entry[1] === handle)?.[0]
        const text =
          host.takes === 'node'
            ? `${first}`
            : decode(new Uint8Array(exports.memory.buffer, first >>> 0, len))
        log.push(`${host.name} ${slot} ${text}`)
        return answer
      },
    ]),
  )
  const start = () => new WebAssembly.Instance(module, { env }).exports as unknown as Exports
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
        if (typeof value !== 'object') return [value]
        if ('slot' in value) return [slots.get(value.slot) ?? 0]
        const text = value instanceof Uint8Array ? value : value.bytes
        if (!text) return [0]

        const at = Number(make('allocate', text.length))
        // Zig allocates nothing for an empty text, and its address lies outside the memory.
        if (text.length > 0) new Uint8Array(exports.memory.buffer).set(text, at)
        held.push([at, text.length])
        return value instanceof Uint8Array ? [at, text.length] : [at]
      })
      log = []
      answer = call.answer ?? 1
      try {
        const returned = make(call.name, ...values)
        for (const [at, len] of held) make('free', at, len)
        const told = log.map((line) => mark + line).join('')
        if (call.returns === 'nothing') return told
        if (call.returns === 'number') return `${returned}${told}`
        if (typeof call.returns === 'object') {
          slots.set(call.returns.slot, Number(returned))
          return returned === 0 ? 'none' : 'open'
        }
        if (returned === 0 || returned === undefined) return `none${told}`

        const at = Number(make('result_ptr', returned))
        const len = Number(make('result_len', returned))
        const text = len > 0 ? decode(new Uint8Array(exports.memory.buffer, at, len)) : ''
        const fields = suite.fields.map((field) => `${field}=${make(`result_${field}`, returned)}`)
        make('result_free', returned)
        return [...fields, text].join(' ') + told
      } catch (error) {
        if (!(error instanceof WebAssembly.RuntimeError)) throw error
        exports = start()
        slots.clear()
        return 'trap'
      }
    },
  }
}

/** Writes an argument for a report. */
export function show(value: Value): string {
  if (typeof value !== 'object') return `${value}`
  if ('slot' in value) return `handle ${value.slot}`
  const text = value instanceof Uint8Array ? value : value.bytes
  return text ? JSON.stringify(decode(text)) : 'null'
}
