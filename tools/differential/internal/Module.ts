/**
 * Calls the exports of one Wasm module as a JavaScript host does: it copies each text in, reads the
 * result's text and fields, and frees both. A suite may keep a result for later calls, and serve the
 * module's imports from files in memory.
 * @module
 */
import * as Files from './Files.ts'
import type * as Random from './Random.ts'

/** An object that an earlier call returned, by the name its call gave it. */
export type Handle = { handle: string }

/** A text of a length that the export knows, passed as its pointer alone, or a null pointer. */
export type Address = { bytes: Uint8Array | undefined }

/** An argument: a text, passed as a pointer and a length, a number, or an object. */
export type Value = Address | Handle | Uint8Array | bigint | number

/** One call of an export, whose name lacks the module's prefix. */
export type Call = {
  /** Changes the files before the call, as another program would. */
  act?: ((files: Files.Files) => void) | undefined
  /** What the host's imports return during this call, 1 by default. */
  answer?: number | undefined
  /** Keeps the result under this name as an object, and does not free it. */
  keep?: string | undefined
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
  /** The calls of the host's imports, in order. */
  told: readonly Told[]
}

/** One call that the module made to an import of its host: the import, and the node or the text it passed. */
export type Told = { name: string; value: number | Uint8Array }

/** The calls of one module, and how to read its results. */
export type Suite = {
  /** Yields calls without an end, and may read the oracle's answer to each. */
  calls: (random: Random.Random) => Iterable<Call, void, Answer>
  /** The export that says whether a result has a second text, such as `extra` for `zh_result_extra`. */
  extra?: string | undefined
  /** The number fields of a result, such as `kind` for `zi_result_kind`. */
  fields: readonly string[]
  /** Serves the module's imports from files in memory, and compares them after each call. */
  files?: boolean | undefined
  /**
   * The functions of the host that the module imports from `env`. Each takes an object and a node, or an
   * object, a pointer and a length when it takes a text.
   */
  imports?: readonly { name: string; takes: 'node' | 'text' }[] | undefined
  /** The prefix of the module's exports, such as `zm`. */
  prefix: string
  /**
   * The texts of a result, such as `cwd` for `zw_result_cwd_ptr` and `zw_result_cwd_len`, or with a
   * length for one that has no `_len`. Without them a result has one, `_result_ptr` and `_result_len`.
   */
  texts?: readonly (readonly [string, number?])[] | undefined
  /** The words of a result to count, such as the names of plans. */
  words?: RegExp | undefined
}

type Exports = Record<string, (...values: (bigint | number)[]) => number | bigint | undefined> & {
  memory: WebAssembly.Memory
}

/** One loaded module. */
export type Loaded = {
  /** Makes `call`, and reads its result. A trap is a result too. */
  run: (call: Call) => Answer
}

// `TextDecoder` reads `latin1` as Windows-1252, which changes the bytes from 0x80 to 0x9f.
const decode = (bytes: Uint8Array) => Buffer.from(bytes).toString('latin1')

/** Instantiates the module `bytes` holds. */
export function load(bytes: Uint8Array<ArrayBuffer>, suite: Suite): Loaded {
  const module = new WebAssembly.Module(bytes)
  // The objects that live between calls. A trap ends them all.
  let objects = new Map<string, number>()
  let told: Told[] = []
  let answer = 1
  const files = suite.files ? Files.create() : undefined
  const env = Object.fromEntries(
    (suite.imports ?? []).map((host) => [
      host.name,
      (object: number, first: number, len: number) => {
        if (![...objects.values()].includes(object)) throw new Error(`${host.name} names no object`)
        const value = host.takes === 'node' ? first : new Uint8Array(exports.memory.buffer).slice(first, first + len)
        told.push({ name: host.name, value })
        return answer
      },
    ]),
  )
  const start = (): Exports => new WebAssembly.Instance(module, { env: files?.imports(() => exports.memory) ?? env }).exports as unknown as Exports
  let exports = start()

  const make = (name: string, ...values: (bigint | number)[]) => {
    const call = exports[`${suite.prefix}_${name}`]
    if (!call) throw new Error(`no export ${suite.prefix}_${name}`)
    return call(...values)
  }

  const answered = (shown: string, result: Partial<Answer> = {}): Answer => ({
    fields: {},
    number: 0,
    shown: [shown, ...told.map((call) => `${call.name} ${typeof call.value === 'number' ? call.value : decode(call.value)}`)].join('\n'),
    text: undefined,
    told,
    ...result,
  })

  /** A text of a result, or none for a null pointer to a text of a fixed `size`. */
  const part = (name: string, result: bigint | number, size?: number) => {
    const at = Number(make(`${name}_ptr`, result)) >>> 0
    if (size !== undefined && at === 0) return undefined
    const len = size ?? Number(make(`${name}_len`, result))
    return len > 0 ? new Uint8Array(exports.memory.buffer).slice(at, at + len) : new Uint8Array()
  }

  const run = (call: Call): Answer => {
    const held: [number, number][] = []
    const values = call.values.flatMap((value) => {
      if (typeof value === 'object' && 'handle' in value) return [objects.get(value.handle) ?? 0]
      if (typeof value !== 'object') return [value]
      const bytes = value instanceof Uint8Array ? value : value.bytes
      if (!bytes) return [0]
      const at = Number(make('allocate', bytes.length)) >>> 0
      // Zig allocates nothing for an empty text, and its address lies outside the memory.
      if (bytes.length > 0) new Uint8Array(exports.memory.buffer).set(bytes, at)
      held.push([at, bytes.length])
      return bytes === value ? [at, bytes.length] : [at]
    })
    told = []
    answer = call.answer ?? 1
    try {
      const returned = make(call.name, ...values)
      for (const [at, len] of held) make('free', at, len)
      if (typeof call.returns === 'object') {
        objects.set(call.returns.handle, Number(returned))
        return answered(returned ? 'an object' : 'none', { number: returned ? 1 : 0 })
      }
      if (call.returns === 'nothing') return answered('')
      if (call.returns === 'number') return answered(`${returned}`, { number: returned ?? 0 })
      if (call.keep !== undefined) objects.set(call.keep, Number(returned ?? 0))
      if (returned === 0 || returned === undefined) return answered('none')

      const text = suite.texts ? undefined : part('result', returned)
      const fields = Object.fromEntries(
        suite.fields.map((field) => [field, make(`result_${field}`, returned) ?? 0]),
      )
      const shown = suite.fields.map((field) => `${field}=${fields[field]}`)
      for (const [name, size] of suite.texts ?? []) {
        const found = part(`result_${name}`, returned, size)
        shown.push(found ? decode(found) : 'none')
      }
      if (suite.extra && make(`result_${suite.extra}`, returned))
        shown.push(`${suite.extra}=${decode(part(`result_${suite.extra}`, returned) ?? new Uint8Array())}`)
      if (call.keep === undefined) make('result_free', returned)
      return answered([...shown, ...(text ? [decode(text)] : [])].join(' '), { fields, text })
    } catch (error) {
      if (!(error instanceof WebAssembly.RuntimeError)) throw error
      exports = start()
      objects = new Map()
      told = []
      return answered('trap')
    }
  }

  return {
    run(call) {
      if (!files) return run(call)
      call.act?.(files)
      const answer = run(call)
      return { ...answer, shown: `${answer.shown}\n${files.take()}` }
    },
  }
}

/** Writes an argument for a report. */
export function show(value: Value): string {
  if (typeof value === 'object' && 'handle' in value) return value.handle
  if (typeof value === 'object' && 'bytes' in value) return value.bytes ? `at ${show(value.bytes)}` : 'null'
  return value instanceof Uint8Array ? JSON.stringify(decode(value)) : `${value}`
}
