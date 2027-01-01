/**
 * Calls of a session that several devices share, `zr_*`: processes of one device that share a pending list,
 * the inbox with the brains that claim and answer its messages, the log rows that name inputs, the files
 * of prompts, and the store server's routes and scopes. Each append names the length its writer read, as
 * in a store, so two processes conflict as they do there.
 *
 * Some calls stay out, which Zig answers with undefined behavior and no host makes: `zr_again` on a row
 * that no plan gave, `zr_place` with a scope that no route serves, `zr_uploaded` without an `upload`,
 * a second `zr_start`, `zr_pending_begin` after a row, and a file of more than 3 GB.
 * @module
 */
import type * as Module from './internal/Module.ts'
import type * as Random from './internal/Random.ts'

export const fields = ['kind', 'id', 'value'] as const
export const prefix = 'zr'

type Calls = Generator<Module.Call, void, Module.Answer>

/** One process of the device. */
type Process = {
  device: Module.Handle
  /** It is the brain. */
  holding: boolean
}

const encoder = new TextEncoder()
const decoder = new TextDecoder()
const planKinds = ['none', 'send', 'admit', 'wake', 'drop', 'refuse', 'copy', 'read', 'mark', 'upload'] as const
const digest = '0123456789abcdef'.repeat(4)

const number = (name: string, ...values: Module.Value[]) => ({ name, returns: 'number', values }) as const
const result = (name: string, ...values: Module.Value[]) => ({ name, returns: 'result', values }) as const
const nothing = (name: string, ...values: Module.Value[]) => ({ name, returns: 'nothing', values }) as const

export function* calls(random: Random.Random): Iterable<Module.Call, void, Module.Answer> {
  yield* longest()
  while (true) {
    yield* session(random)
    for (let left = 60; left > 0; left--) yield* rules(random)
  }
}

/** Commands on both sides of the longest that a server takes. */
function* longest(): Calls {
  const device = { handle: 'longest' }
  yield { name: 'open', returns: device, values: [encoder.encode('me'), 4, 64] }
  for (const length of [(16 << 20) + 1, 16 << 20]) {
    const command = new Uint8Array(length).fill(0x61)
    command[0] = command[length - 1] = 0x22
    yield result('add', device, command, 1)
  }
  yield nothing('close', device)
}

/** One pending list and one inbox from their first rows, for a few hundred calls. */
function* session(random: Random.Random): Calls {
  const pending: Uint8Array[] = []
  const inbox: Uint8Array[] = []
  const limit = random.pick([1, 2, 3, 64])
  const inboxLimit = random.pick([0, 1, 2, 64, 64])
  const processes: Process[] = []
  let now = 1000
  let brain = 0

  const request = () => (random.chance(15) ? random.quote(random.text()) : `"r${random.below(9)}"`)
  const file = () => {
    if (random.chance(9)) return random.json(1)
    const sha256 = random.chance(6) ? random.pick([digest.slice(1), digest.toUpperCase(), `g${digest.slice(1)}`]) : digest
    const bytes = random.pick(['1', '68', '393216', '393217', '23068672', '3000000000', '0', 'null', '1.5', '4294967296'])
    const data = random.chance(5) ? `,"data":${random.pick(['"AAAA"', 'null', '1'])}` : ''
    return `{"media_type":"image/png","name":"","sha256":"${sha256}","bytes":${bytes}${data}}`
  }
  const command = (): string => {
    if (random.chance(25)) return random.pick(['{}', '[]', 'null', '1', '{"request_id":null}', '{"request_id":1}'])
    const files = Array.from({ length: random.chance(12) ? 19 + random.below(4) : random.below(3) }, file)
    const attachments = random.chance(3) ? `,"attachments":${random.chance(9) ? random.json(1) : `[${files.join(',')}]`}` : ''
    const again = random.chance(40) ? ',"request_id":"r1"' : ''
    const text = `{"type":"send","request_id":${request()},"text":${random.quote(random.text())}${attachments}${again}}`
    try {
      JSON.parse(text)
      return text
    } catch {
      return command()
    }
  }
  const id = () => `${random.below(pending.length + 2)}`
  const names = ['add', 'tried', 'try', 'drop', 'refuse', 'code', 'empty'] as const
  /** A pending row of another writer: any fields, in any order. */
  const foreign = () => {
    const parts = Array.from({ length: 1 + random.below(3) }, () => random.pick(names)).map((name) => {
      if (random.chance(12)) return `"${name}":${random.json(1)}`
      if (name === 'add') return `"add":${command()}`
      if (name === 'tried' || name === 'empty') return `"${name}":${random.pick(['true', 'true', 'false', 'null'])}`
      return `"${name}":${name === 'code' ? random.pick(['"withdrawn"', '"busy"', '"No"']) : id()}`
    })
    return encoder.encode(`{${parts.join(',')}}`)
  }
  const logRow = () => {
    const payload = random.chance(2) ? `,"payload":${random.chance(9) ? random.json(1) : `{"type":"steer","request_id":${request()}}`}` : ''
    const own = random.chance(4) ? '"session_id":"s"' : `"request_id":${random.chance(9) ? 'null' : request()}`
    return encoder.encode(`{${own}${payload}}`)
  }

  /** What another process does in the inbox: a brain that leases, claims and answers, or a device. */
  const act = () => {
    const rows = inbox.map((row) => decoder.decode(row))
    const open = rows.flatMap((row, i) => (row.startsWith('{"msg"') && !rows.some((other) => other.endsWith(`":${i + 1}}`)) ? [i + 1] : []))
    const claimed = rows.flatMap((row, i) => {
      const [, seq] = /^\{"claim":(\d+)\}$/.exec(row) ?? []
      return seq && !rows.slice(i).some((other) => other.startsWith(`{"answer":${seq},`)) ? [seq] : []
    })
    const kind = random.below(9)
    const push = (row: string) => inbox.push(encoder.encode(row))
    if (kind < 2) {
      if (random.chance(3)) brain++
      const until = random.chance(4) ? 0 : now + random.below(900)
      push(`{"lease":"b${brain}","until":${until},"open":[${open.join(',')}]}`)
    } else if (kind < 5 && open.length > 0) push(`{"${random.chance(6) ? 'withdraw' : 'claim'}":${open[0]}}`)
    else if (kind < 8 && claimed.length > 0) {
      const word = random.pick(['queued', 'steered', 'existing', 'sent', 'queued', 'queue-full', 'busy', 'No Word', '', '-'])
      push(`{"answer":${claimed[claimed.length - 1]},"text":"${word}"}`)
    } else if (random.chance(3)) push(`${random.pick(['{"msg":', '{"msg":', '{ "msg":'])}${command()}}`)
    else if (random.chance(3) && inbox.length > 0) inbox.push(random.damage(random.pick(inbox)))
  }

  function* start(at: number): Calls {
    if (processes[at]) yield nothing('close', processes[at]!.device)
    const device = { handle: `device ${at}` }
    yield { name: 'open', returns: device, values: [encoder.encode(random.pick([`p${at}`, 'b0', 'b1'])), limit, inboxLimit] }
    processes[at] = { device, holding: false }
    if (random.chance(2))
      for (let i = pending.length - 1; i >= 0; i--)
        if ((yield number('pending_base', pending[i]!)).number === 1) {
          yield nothing('pending_begin', device, i)
          break
        }
    const base = inbox.findLastIndex((row) => decoder.decode(row).startsWith('{"lease"'))
    if (base >= 0 && random.chance(2)) yield nothing('inbox_begin', device, base)
    yield* readPending(processes[at]!)
    yield nothing('start', device)
  }
  function* readPending(process: Process): Calls {
    const { number: length } = yield number('pending_length', process.device)
    for (const row of pending.slice(Number(length))) yield number('pending', process.device, row)
  }
  function* readInbox(process: Process): Calls {
    const { number: length } = yield number('inbox_length', process.device)
    for (const row of inbox.slice(Number(length))) yield number('inbox', process.device, row)
  }
  /** Appends `row` to the pending list, or asks for it again once the process read what came first. */
  function* append(process: Process, row: Uint8Array | undefined, own: boolean): Calls {
    if (!row) return
    const { number: length } = yield number('pending_length', process.device)
    if (Number(length) === pending.length && !random.chance(9)) {
      pending.push(row)
      if (!random.chance(5)) yield number('pending', process.device, row)
      return
    }
    yield* readPending(process)
    if (!own) return
    const again = yield result('again', process.device, row)
    if (again.text && again.text.length > 0) pending.push(again.text)
  }

  function* carry(at: number, plan: Module.Answer): Calls {
    const process = processes[at]!
    const { device } = process
    const kind = planKinds[Number(plan.fields['kind'])]
    const id = BigInt(plan.fields['id'] ?? 0)
    if (kind === 'drop' || kind === 'refuse' || kind === 'mark') yield* append(process, plan.text, true)
    else if (kind === 'send' && plan.text) {
      if (random.chance(12)) yield* carry(at, yield result('deny', device, id, encoder.encode(random.pick(['bad-request', '', 'A']))))
      else if (!random.chance(7)) inbox.push(plan.text)
      else if (random.chance(2)) {
        // The append got no answer, and the device becomes the brain before it reads the inbox again.
        process.holding = true
        yield nothing('hold', device, 1)
        yield* carry(at, yield result('next', device, BigInt(now), 1))
      }
    } else if (kind === 'admit') {
      if (random.chance(6)) yield* carry(at, yield result('deny', device, id, encoder.encode('queue-full')))
      else if (!random.chance(6)) yield* carry(at, yield result('direct', device, id))
    } else if (kind === 'upload' && !random.chance(4)) yield nothing('uploaded', device, id)
else if (kind === 'wake') act()
  }

  for (let at = 0; at < 3; at++) yield* start(at)
  for (let left = 80 + random.below(200); left > 0; left--) {
    now += random.chance(9) ? random.below(900) : random.below(40)
    // The first process syncs most of the time, and the others add and take back.
    const at = random.chance(3) ? random.below(3) : 0
    const process = processes[at]!
    const { device } = process
    const kind = random.below(24)
    if (random.chance(60)) yield* start(at)
    else if (kind < 3) act()
    else if (kind === 3) {
      if (random.chance(4) && pending.length < 60) pending.push(random.chance(3) && pending.length > 0 ? random.damage(random.pick(pending)) : foreign())
    } else if (kind < 8) {
      if (!random.chance(5)) yield* readPending(process)
      const text = random.chance(15) ? random.damage(encoder.encode(command())) : encoder.encode(command())
      const added = yield result('add', device, text, random.below(2))
      if (added.fields['kind'] === 0) yield* append(process, added.text, false)
    } else if (kind === 8) {
      yield* carry(at, yield result('withdraw', device, encoder.encode(`r${random.below(9)}`)))
    } else if (kind === 9) {
      process.holding = !process.holding
      yield nothing('hold', device, process.holding ? 1 : 0)
    } else if (kind === 10) yield result('rows', device, random.below(9), random.below(5))
    else if (kind === 11) yield nothing('copied', device, random.below(12))
    else if (kind < 15) yield* carry(at, yield result('show', device, random.chance(12) ? random.damage(logRow()) : logRow()))
    else if (kind === 15) yield number('holder', device, BigInt(now))
    else if (kind === 16) yield number('unclaimed', device)
    else if (kind === 17 && random.chance(4)) {
      if (random.chance(2)) yield* carry(at, yield result('direct', device, BigInt(id())))
      else yield* carry(at, yield result('deny', device, BigInt(id()), encoder.encode('busy')))
    }
    else {
      yield* readPending(process)
      yield* readInbox(process)
      yield* carry(at, yield result('next', device, BigInt(now), random.below(2)))
    }
  }
  yield number('pending_length', 0)
  yield result('next', 0, 1n, 1)
  for (const { device } of processes) yield nothing('close', device)
  yield { name: 'open', returns: { handle: 'refused' }, values: [encoder.encode('me'), random.pick([0, 65]), 64] }
}

/** One call of a function that holds no state. */
function* rules(random: Random.Random): Calls {
  const sessions = ['s1', 's/2', 'é', '', 'a%2Fb'] as const
  const word = () => (random.chance(4) ? random.text() : random.pick(sessions))
  const kinds = ['app', 'child', 'file', 'inbox', 'journal', 'log', 'model', 'owner', 'partial', 'tree'] as const
  const scope = () => {
    if (random.chance(9)) return 'sessions'
    const kind = random.chance(15) ? random.pick(['sessions', 'App', '', 'apps', 'lo']) : random.pick(kinds)
    const rest = kind === 'file' && !random.chance(4) ? `${word()}/${random.chance(5) ? digest.slice(1) : digest}` : word()
    return random.chance(15) ? kind : `${kind}/${rest}`
  }
  const escape = (text: string) => {
    if (random.chance(5)) return text
    const encoded = encodeURIComponent(text.toWellFormed())
    if (random.chance(3)) return encoded.replaceAll('%20', '+').toLowerCase()
    return random.chance(5) ? `${encoded}${random.pick(['%', '%4', '%zz', '%-0', '%+1', '%0-', '%2f', '%00x'])}` : encoded
  }
  const bytes = encoder.encode.bind(encoder)
  const kind = random.below(7)
  if (kind < 3) {
    const numbers = ['0', '1', '7', '255', '256', '257', '4294967295', '4294967296', '', '-1', '-0', '+5', '1_0', '_1', '1_', '1__0', '%31', 'x', '0x1', '+', '-', '--0'] as const
    const query = Array.from({ length: random.below(4) }, () => {
      const key = random.pick(['scope', 'scope', 'from', 'limit', 'other', ''])
      const value = key === 'scope' || random.chance(20) ? escape(scope()) : random.pick(numbers)
      return random.chance(20) ? key : `${key}=${value}`
    }).join(random.chance(30) ? '&&' : '&')
    const last = random.pick(['append', 'read', 'read', 'follow', 'send', 'wake', 'socket', `channel/${escape(random.pick(['sessions/x', 't', '', 'a b']))}`, 'invalid', 'not_found', 'publish', ''])
    const path = `${random.chance(20) ? '/v2/' : '/v1/'}${random.chance(2) ? `sessions/${escape(word())}${random.chance(20) ? '' : '/'}` : ''}${last}`
    const method = random.chance(15) ? random.pick(['PUT', 'get', '']) : random.pick(['GET', 'POST'])
    yield result('route', bytes(method), random.chance(20) ? random.damage(bytes(path)) : bytes(path), random.chance(20) ? random.damage(bytes(query)) : bytes(query))
  } else if (kind === 3) {
    const at = random.chance(9) ? 'sessions' : `${random.pick(kinds)}/${word() || 'x'}`
    yield result('place', bytes(random.chance(2) ? random.text() : random.pick(['', '%', 'acme-1_2.~', 'a/b', '[@`{'])), bytes(at))
  } else if (kind === 4) yield number('may_read', bytes(random.pick(sessions)), bytes(scope()))
  else if (kind === 5) {
    const session = random.pick(sessions)
    const fence = random.chance(4) ? random.pick(['', 'inbox', 'inbox/', 'log/s1', 'inbox/s1']) : `inbox/${session}`
    yield number('may_append', bytes(session), bytes(scope()), bytes(fence))
  } else {
    const length = random.chance(12) ? 3000 + random.below(4000) : random.pick([0, 1, 2, 3, 53, 54, 55, 56, 57, 63, 64, 65, 119, 120, random.below(200)])
    const text = bytes(Buffer.from(Uint8Array.from({ length }, () => random.below(256))).toString('base64'))
    if (random.chance(4) && text.length > 0) text[text.length - 1 - random.below(Math.min(4, text.length))] = random.pick([0x3d, 0x41, 0x42, 0x45, 0x51, 0x2d, 0x0a])
    yield result('file', random.chance(12) ? random.damage(text) : text)
  }
}
