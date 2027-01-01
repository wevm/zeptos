/**
 * Calls of the session inbox, `zi_*`: processes that share one log in a store, take its lease, queue,
 * claim, withdraw and answer messages, and read rows that another writer damaged. Each append names the
 * length its writer read, as in a store, so two processes conflict as they do there.
 *
 * Three kinds of call stay out, which Zig answers with undefined behavior and no host makes: `zi_send`
 * from a process that owns the session or whose message ended, a command that is no JSON value, and a
 * second claim before the first is answered.
 * @module
 */
import type * as Module from './internal/Module.ts'
import type * as Random from './internal/Random.ts'

export const fields = ['kind', 'value'] as const
export const prefix = 'zi'

type Calls = Generator<Module.Call, void, Module.Answer>

/** One process, and what it knows of its own calls. */
type Process = {
  /** The seq of the message it claimed and has not answered. */
  claiming: bigint | undefined
  command: Uint8Array
  /** It reads no more, since its message ended or it released the lease. */
  ended: boolean
  log: Module.Handle
  /** It took the lease at some time, so it sends nothing. */
  owner: boolean
}

const encoder = new TextEncoder()
const decoder = new TextDecoder()

export function* calls(random: Random.Random): Iterable<Module.Call, void, Module.Answer> {
  while (true) yield* session(random)
}

/** One log from its first row, for a few hundred calls. */
function* session(random: Random.Random): Calls {
  const rows: Uint8Array[] = []
  const limit = random.pick([0, 1, 2, 3, 64])
  const crowd = random.chance(6)
  const processes: Process[] = []
  let now = 1000

  const number = (name: string, ...values: Module.Value[]) => ({ name, returns: 'number', values }) as const
  const result = (name: string, ...values: Module.Value[]) => ({ name, returns: 'result', values }) as const
  const nothing = (name: string, ...values: Module.Value[]) => ({ name, returns: 'nothing', values }) as const

  // A host sends a command that it wrote itself, so each is one JSON value.
  const command = (): Uint8Array => {
    const text = random.chance(5) ? random.json(2) : random.quote(random.text())
    const id = random.chance(3) ? '' : `"request_id":"r${random.below(9)}",`
    const written = random.chance(9) ? random.json(1) : `{"type":"send",${id}"text":${text}}`
    try {
      JSON.parse(written)
      return encoder.encode(written)
    } catch {
      return command()
    }
  }
  const names = ['lease', 'until', 'host', 'pid', 'crashes', 'cut', 'open', 'msg', 'claim', 'withdraw', 'answer', 'text'] as const
  const near = () => `${random.below(rows.length + 3)}`
  const list = (count: number) => `[${Array.from({ length: count }, near).join(',')}]`
  const field = (name: string) => {
    if (random.chance(12)) return random.json(1)
    if (name === 'lease' || name === 'host' || name === 'text') return random.pick(['"p0"', '"p1"', '"other"', '"h"', '""', 'null'])
    if (name === 'open') return list(random.below(5))
    if (name === 'cut') return random.pick(['true', 'false', 'null'])
    if (name === 'msg') return decoder.decode(command())
    if (name === 'until') return `${now + random.below(4000) - 1000}`
    if (name === 'pid' || name === 'crashes') return random.pick(['0', '1', '7', '4294967295', '4294967296', 'null'])
    return random.chance(9) ? 'null' : near()
  }
  /** A row of another writer: any fields, in any order. */
  const foreign = () => {
    const kind = random.pick(names)
    const parts = [kind, ...Array.from({ length: random.below(4) }, () => random.pick(names))].map(
      (name) => `${random.chance(20) ? random.quote(name) : `"${name}"`}:${field(name)}`,
    )
    if (random.chance(20)) parts.push(`"x":${random.json(2)}`)
    return encoder.encode(`{${parts.join(random.chance(9) ? ' , ' : ',')}}${random.chance(40) ? ' 1' : ''}`)
  }
  /** A lease row that lists many messages, on both sides of the length that Zig's reader takes. */
  const crowded = () => encoder.encode(`{"lease":"p9","until":${now + 500},"open":${list(38 + random.below(60))}}`)

  /** Messages that another owner took, enough for a reader to drop the settled ones. */
  const burst = (least: number) => {
    for (let left = least + random.below(30); left > 0; left--) {
      const seq = rows.push(encoder.encode(`{"msg":${left}}`))
      if (!random.chance(8)) rows.push(encoder.encode(random.chance(5) ? `{"withdraw":${seq}}` : `{"claim":${seq}}`))
      if (random.chance(2)) rows.push(encoder.encode(`{"answer":${seq},"text":"queued"}`))
    }
  }

  const lease = (owner: string, until: number) => `{"lease":"${owner}","until":${until},"open":[]}`

  /** Another owner claims the message `seq`, and answers it, stops, or loses the lease to a third one. */
  const serve = (seq: number) => {
    const push = (...texts: string[]) => rows.push(...texts.map((text) => encoder.encode(text)))
    push(lease('p8', now + 1500), `{"claim":${seq}}`)
    const end = random.below(5)
    if (end === 0) push(`{"answer":${seq},"text":"${random.pick(['queued', 'steered', ''])}"}`)
    else if (end === 1) push(lease('p9', now + 1500))
    else if (end === 2) push(random.pick([`{"withdraw":${seq}}`, `{"claim":${seq}}`]), lease('p8', 0))
    else if (end === 3) burst(50)
  }

  /** The row that comes second for a message that an earlier claim or withdraw decided. */
  const rival = () => {
    for (const row of rows.slice(-6).reverse()) {
      const [, kind, seq] = /^\{"(claim|withdraw)":(\d+)\}$/.exec(decoder.decode(row)) ?? []
      if (kind) return encoder.encode(`{"${kind === 'claim' ? 'withdraw' : 'claim'}":${seq}}`)
    }
    return foreign()
  }

  /** When the last lease row ends. */
  const deadline = () => Number(/"until":(\d{1,9}),/.exec(decoder.decode(rows.findLast((row) => decoder.decode(row).startsWith('{"lease"'))))?.[1] ?? 0)

  function* start(at: number): Calls {
    const old = processes[at]
    if (old) yield nothing('close', old.log)
    const log = { handle: `log ${at}` }
    yield { name: 'open', returns: log, values: [encoder.encode(random.pick(['p0', 'p1', 'p2', 'é"\n\u007f', `p${at}`])), limit] }
    if (random.chance(3)) yield number('identify', log, encoder.encode(random.pick(['h', 'g', '', 'boot/pid:[1]'])), random.below(3))
    processes[at] = { claiming: undefined, command: command(), ended: false, log, owner: false }
    // A reader starts at the last base row, or at the log's first row.
    if (random.chance(2))
      for (let i = rows.length - 1; i >= 0; i--)
        if ((yield number('base', rows[i]!)).number === 1) {
          yield nothing('begin', log, i)
          break
        }
  }
  function* read(process: Process): Calls {
    const { number: length } = yield number('length', process.log)
    const to = random.chance(8) ? Number(length) + random.below(3) : rows.length
    for (const row of rows.slice(Number(length), to)) yield number('ingest', process.log, row)
  }
  /** Appends `row` where the process expects the log to end. */
  function* append(process: Process, row: Uint8Array | undefined, expected?: number): Calls {
    const { number: length } = yield number('length', process.log)
    if (!row || (expected ?? length) !== rows.length) return
    rows.push(row)
    // A reply that is lost leaves the row to the next read.
    if (random.chance(9)) return
    yield number('ingest', process.log, row)
    if (expected !== undefined) yield nothing('sent', process.log, expected)
  }

  function* own(process: Process): Calls {
    const { log } = process
    const step = random.below(7)
    if (step < 2 && !process.owner) {
      const { number: may } = yield number('may_lease', log, BigInt(now), random.below(2))
      if (!may) return
      const lease = yield result('lease_row', log, BigInt(now + 1000 + random.below(2000)))
      yield* append(process, lease.text)
      process.owner = (yield number('owned', log)).number === 1
    } else if (step === 2 && process.owner) {
      const until = random.chance(3) ? now + random.below(500) : now + 3000
      yield* append(process, (yield result('lease_row', log, BigInt(until))).text)
      yield number('owned', log)
    } else if (step === 3 && process.owner && process.claiming === undefined) {
      const head = new Uint8Array(16)
      if (random.chance(3)) head[8 + random.below(4)] = 1
      if (random.chance(3)) head[12] = random.below(3)
      yield number('storing', log, { bytes: head })
    } else if (step === 4 && process.owner) {
      const { number: quiet } = yield number('quiet', log)
      if (!quiet) return
      yield* append(process, (yield result('lease_row', log, 0n)).text)
      process.ended = true
    } else if (process.owner && process.claiming === undefined) {
      const { number: next } = yield number('next', log)
      const seq = random.chance(12) ? BigInt(random.below(rows.length + 2)) : BigInt(next)
      if (seq === 0n) return
      yield* append(process, (yield result('claim_row', log, seq)).text)
      // The append landed and lost its reply, so the owner finds the claim at its next look.
      if (random.chance(6)) return
      const claimed = yield result('claimed', log, seq)
      if (claimed.fields['kind'] !== 0) return
      if (claimed.text?.length === 0) {
        const row = random.chance(9) ? foreign() : (rows[Number(seq) - 1] ?? new Uint8Array())
        yield result('body', log, seq, row)
      }
      process.claiming = seq
      yield number('existing', log, random.below(2))
    } else if (process.claiming !== undefined) {
      const text = random.chance(4) ? random.text() : random.pick(['queued', 'steered', 'refused'])
      yield* append(process, (yield result('answer_row', log, process.claiming, encoder.encode(text))).text)
      yield nothing('answered', log)
      process.claiming = undefined
    }
  }

  function* send(process: Process): Calls {
    if (random.chance(4)) {
      rows.push(encoder.encode(lease('p8', now + 1500)))
      yield* read(process)
    }
    const next = yield result('send', process.log, process.command, BigInt(now))
    if (next.fields['kind'] !== 0) {
      process.ended = next.fields['kind'] !== 1
      return
    }
    yield* append(process, next.text, Number(next.fields['value']))
    if (rows.at(-1) !== next.text || !decoder.decode(next.text).startsWith('{"msg"') || random.chance(3)) return
    serve(rows.length)
    // The sender looks a few times at what became of its message.
    for (let left = 3; left > 0 && !process.ended; left--) {
      yield* read(process)
      const { fields } = yield result('send', process.log, process.command, BigInt(now))
      process.ended = Number(fields['kind'] ?? 0) > 1
      now += random.below(900)
    }
  }

  for (let at = 0; at < 4; at++) yield* start(at)
  for (let left = 60 + random.below(200); left > 0; left--) {
    now += random.chance(9) ? random.below(3000) : random.below(60)
    // Some look at the lease at the very millisecond it ends.
    if (random.chance(20)) now = Math.max(now, deadline())
    const at = random.below(processes.length)
    const process = processes[at]!
    if (random.chance(process.ended ? 3 : 60)) {
      yield* start(at)
      continue
    }
    const kind = random.below(20)
    if (kind === 0) rows.push(random.chance(3) && rows.length > 0 ? random.damage(random.pick(rows)) : foreign())
    else if (kind === 1 && crowd) rows.push(random.chance(3) ? crowded() : encoder.encode(`{"msg":${decoder.decode(command())}}`))
    else if (kind === 1 && rows.length < 100 && random.chance(4)) burst(20)
    else if (kind === 1) rows.push(rival())
    else if (kind === 2) yield number('holder', process.log, BigInt(now))
    else if (kind === 3) yield number('probe', process.log, BigInt(now))
    else if (kind === 4) yield number('crashes', process.log)
    else if (kind === 5) yield number('next', process.log)
    else if (kind === 6) yield result('lease_row', process.log, BigInt(now + random.below(3000)))
    else if (kind === 7) yield number('base', rows[random.below(rows.length)] ?? foreign())
    else {
      if (!random.chance(4)) yield* read(process)
      if (process.ended) continue
      // The first two processes own the session, and the others send.
      yield* at < 2 ? own(process) : send(process)
    }
  }
  // A null log and a closed one of a host that forgot which.
  yield number('length', 0)
  yield result('send', 0, encoder.encode('{}'), 1n)
  for (const { log } of processes) yield nothing('close', log)
}
