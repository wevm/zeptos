/**
 * Calls of the agent tree, `zt_*`, as a host makes them: long sequences on one tree, whose engines this
 * file stands in for, and restores from the rows and the journals that those sequences left.
 *
 * A restore reads damaged rows and journals. A tree that refused its log is closed, since no host goes on
 * with it. An object contract has a field, since Zig traps on one without. Texts of a host are well-formed
 * UTF-8, as its encoder makes them.
 * @module
 */
import * as Module from './internal/Module.ts'
import type * as Random from './internal/Random.ts'

export const fields = ['kind', 'error', 'value']
export const prefix = 'zt'
export const imports = [
  { name: 'zt_host_post', takes: 'node' },
  { name: 'zt_host_kick', takes: 'node' },
  { name: 'zt_host_stop', takes: 'node' },
  { name: 'zt_host_save', takes: 'text' },
] as const

/** What the host holds of a node: its last row, its journal, and its engine's turn. */
type Node = {
  /** The commands that its store kept. */
  journal: string[]
  /** The commands that its engine has not started. */
  queue: string[]
  row: { create_id?: string; parent: number; status: string } | undefined
  /** The request id of the running turn. */
  turn: string | undefined
}

const encoder = new TextEncoder()
const harnesses = ['claude', 'codex', 'grok', 'generic', 'gemini', 'plain'] as const
const states = ['pending', 'running', 'completed', 'interrupted', 'failed', 'closing', 'closed'] as const
const ends = [
  '{"status":"completed","usage":{"input_tokens":12,"output_tokens":3}}',
  '{"status":"completed","usage":{"input_tokens":18446744073709551615,"output_tokens":7}}',
  '{"status":"completed","usage":null}',
  '{"status":"completed","usage":{"input_tokens":1}}',
  '{"status":"cancelled"}',
  '{"status":"cancelled","usage":{"input_tokens":5,"output_tokens":5}}',
  '{"error":{"code":"x","message":"the model \\"broke\\""}}',
  '{"status":"failed","error":{"message":7}}',
  '{"status":"failed","status":"cancelled"}',
  'null',
] as const

export function* calls(random: Random.Random): Generator<Module.Call, void, string> {
  const tree: Module.Handle = { slot: 0 }
  const word = () => random.pick(['a', 'b', 'zeta', 'alpha', 'é', '', 'a"b'])
  const prompt = () => random.pick(['Do it', 'Fix "x"\n', 'é😀', 'Read a.txt', random.text()])
  const member = (name: string, value: string) => `${JSON.stringify(name)}:${value}`
  const some = (share: number, ...entry: [string, () => string]) =>
    random.chance(share) ? [member(entry[0], entry[1]())] : []
  const object = (...members: string[][]) => `{${members.flat().join(',')}}`
  // A model's input can be damaged. The host's own texts are not.
  const sent = (text: string) => {
    const bytes = encoder.encode(text)
    return random.chance(60) ? random.damage(bytes) : bytes
  }

  const contract = (depth: number): string => {
    if (random.chance(25)) return random.json(1)
    const kind = random.pick(
      depth === 0
        ? ['string', 'integer', 'number', 'boolean', 'null', 'any', 'string_enum', 'text']
        : ['object', 'object', 'array', 'string_enum', 'integer'],
    )
    const schema = () => member('schema', contract(depth - 1))
    const names = random.chance(12) ? ['a', 'a', 'b'] : random.pick([['zeta', 'alpha', 'é'], ['b', 'a"b'], ['a']])
    return object(
      [member('kind', JSON.stringify(kind))],
      kind === 'object' && !random.chance(20)
        ? [
            member(
              'fields',
              `[${names.map((name) => object([member('name', random.quote(name))], random.chance(30) ? [] : [schema()], some(2, 'required', () => random.pick(['true', 'true', 'false', '1'])))).join(',')}]`,
            ),
          ]
        : [],
      kind === 'array' && !random.chance(20) ? [member('items', contract(depth - 1))] : [],
      kind === 'string_enum' && !random.chance(20)
        ? [member('values', random.pick(['["a","b"]', '["a",1,{"b":[1.50, "\\u0061"]}]', '[]', '"a"', '["zeta"]']))]
        : [],
    )
  }
  const plain = () =>
    random.pick(['"a"', '"b"', '1', '1.0', '1e2', '1.5', '-0.0', '1e400', '-1E-2', 'true', 'null', '[]', '{}', '"7"', '"\\u0061"'])
  /** An output for the schema that the row of a node holds, which misses it at random. */
  const output = (schema: any, depth = 0): string => {
    if (random.chance(8) || typeof schema !== 'object' || schema === null) return random.chance(6) ? random.json(2) : plain()
    if (schema.enum) return random.pick(['"a"', '"b"', '"zeta"', '1'])
    if (schema.type === 'string') return random.pick(['"a"', '"done\\n"', '"{\\"a\\":1}"', '"\\u00e9"'])
    if (schema.type === 'integer') return random.pick(['1', '-7', '1.0', '1e3', '12345678901234567890', '1.5', '"3"'])
    if (schema.type === 'number') return random.pick(['1', '1.5', '-0.0', '1E5', '"2"'])
    if (schema.type === 'boolean') return random.pick(['true', 'false', '"true"'])
    if (schema.type === 'null') return random.pick(['null', '"null"'])
    if (schema.type === 'array')
      return `[${Array.from({ length: random.below(4) }, () => output(schema.items, depth + 1)).join(random.pick([',', ' , ']))}]`
    if (schema.type === 'object') {
      const members = Object.keys(schema.properties ?? {}).flatMap((name) =>
        random.chance(6) ? [] : [member(name, output(schema.properties[name], depth + 1))],
      )
      if (random.chance(8)) members.push(member('extra', plain()))
      return `{${members.join(', ')}}`
    }
    return plain()
  }

  while (true) {
    // One log, which a restore can carry over to the next tree.
    const nodes: Node[] = [{ journal: [], queue: [], row: undefined, turn: undefined }]
    const rows: Uint8Array[] = []
    const maxNodes = random.chance(9) ? random.pick([1, 2, 3]) : random.pick([6, 12, 40, 40])
    const flags = random.pick([0, 1, 1, random.below(13)])
    const open: Module.Call = {
      name: 'open',
      returns: tree,
      values: [
        random.chance(40) ? random.pick([255, 256]) : random.pick([0, 1, 2, 2, 3, 4]),
        random.chance(60) ? 0 : maxNodes,
        random.chance(3)
          ? Uint8Array.from({ length: random.chance(20) ? 7 : 8 }, () => random.pick([0, 1, 1, 2, 255]))
          : new Uint8Array(),
        flags,
        encoder.encode(random.chance(20) ? random.pick(['{}', '[1]', '["a"', '[{"a":1,"a":2}]']) : random.pick(['', '["a","zeta"]', '["é","a"]'])),
      ],
    }
    if ((yield open) !== 'open') continue
    let keys = 0
    const requests: string[] = ['missing']
    /** The nodes whose mail the host was told of and has not served. */
    const mailed = new Set<number>()

    const node = (): number => {
      if (random.chance(40)) return random.pick([nodes.length, nodes.length + 3, 4294967294, 4294967295])
      return random.below(nodes.length)
    }
    // A flood fills the mail of node 1 up to its bound.
    const flood = random.chance(8)
    const child = () => (flood && !random.chance(8) ? 1 : nodes.length > 1 && !random.chance(20) ? 1 + random.below(nodes.length - 1) : node())
    const idText = () =>
      random.chance(25) ? random.pick(['"1"', '-1', '1.0', 'null', '4294967296', '"parent"', '"host"']) : `${node()}`
    const completion = () => {
      if (random.chance(12)) return random.pick(['[]', '"root"', '{}', `[${Array.from({ length: 17 }, () => '0').join(',')}]`, '["host",1.5]'])
      const one = () => random.pick(['"host"', '"parent"', `${node()}`, `${node()}`])
      return random.chance(2) ? one() : `[${Array.from({ length: 1 + random.below(4) }, one).join(',')}]`
    }
    /** Reads what the host was told during a call. */
    const read = (result: string) => {
      const [text = '', ...told] = result.split(Module.mark)
      for (const line of told) {
        if (line.startsWith('zt_host_post 0 ')) mailed.add(Number(line.slice('zt_host_post 0 '.length)))
        if (!line.startsWith('zt_host_save 0 ')) continue
        const bytes = Uint8Array.from(line.slice('zt_host_save 0 '.length), (char) => char.charCodeAt(0))
        rows.push(bytes)
        const row = JSON.parse(new TextDecoder().decode(bytes))
        const held = (nodes[row.node] ??= { journal: [], queue: [], row: undefined, turn: undefined })
        held.row = row
      }
      return text
    }
    const post = () => (random.chance(50) ? 0 : 1)
    const host = (name: string, returns: 'nothing' | 'number' | 'result', ...values: Module.Value[]): Module.Call => ({
      answer: post(),
      name,
      returns,
      values: [tree, ...values],
    })
    const call = (caller: number, name: string, input: string, place = ''): Module.Call =>
      host(
        'call',
        'result',
        caller,
        encoder.encode(name),
        sent(input),
        encoder.encode(random.pick(['claude-opus-5-5', 'gpt-5-codex'])),
        encoder.encode(random.pick(['', 'high'])),
        { bytes: random.chance(200) ? undefined : Uint8Array.from({ length: 16 }, () => random.below(256)) },
        encoder.encode(random.pick(['', '', 'box'])),
        encoder.encode(place),
      )
    const place = () =>
      random.chance(9)
        ? random.pick([
            '{"kind":"parent"}',
            '{"kind":"unknown"}',
            '{"kind":"no_model"}',
            '{"kind":"unserved"}',
            '{"kind":"elsewhere","provider":"openai"}',
            '{"kind":"elsewhere"}',
            '{"kind":"other","provider":"openai","harness":"codex"}',
            '{"kind":"other","provider":"xai","harness":"grok"}',
            '{"kind":"other","provider":"","harness":"grok"}',
            '{"kind":"other","provider":"openai"}',
            '{"kind":"other","provider":"openai","harness":"none"}',
            '{"kind":1}',
            '[]',
            '{"kind":"parent","kind":"parent"}',
          ])
        : ''
    const spawn = (): string => {
      const foreground = random.chance(4)
      const empty = foreground && random.chance(2)
      return object(
        empty && random.chance(2) ? [] : [member('prompt', random.chance(40) ? random.json(0) : random.quote(empty ? '' : prompt()))],
        foreground ? [member('mode', '"foreground"')] : some(9, 'mode', () => random.pick(['"background"', '"x"', '1'])),
        some(4, 'completion', completion),
        foreground && !random.chance(15) ? [] : some(3, 'output_contract', () => (random.chance(9) ? 'null' : contract(2))),
        some(12, 'harness', () => JSON.stringify(random.pick(harnesses))),
        some(9, 'provider', () => random.pick(['"openai"', '"xai"', '1', '""'])),
        some(4, 'model', () => random.pick(['"claude-haiku-5-5"', '"gpt-5"', '1', '""'])),
        some(5, 'label', () => random.pick(['"a"', '"zeta"', '"\\u00e9"', '"b"', '1'])),
        some(6, 'thinking', () => random.pick(['"low"', '""', 'null'])),
        some(20, 'budget_usd', () => random.pick(['null', '1'])),
        some(40, 'role', () => '"r"'),
        some(40, 'task', () => '"t"'),
      )
    }
    const message = (caller: number): string => {
      const own = nodes.flatMap((held, id) => (held.row?.parent === caller ? [id] : []))
      const to = flood ? '1' : random.chance(5) ? '"parent"' : idText()
      if (random.chance(3))
        return object(
          [member('agent_id', own.length > 0 && !random.chance(6) ? `${random.pick(own)}` : to)],
          [member('prompt', random.chance(12) ? random.pick(['""', '1']) : random.quote(prompt()))],
          some(2, 'completion', completion),
          some(25, 'message', () => '"x"'),
          some(25, 'in_reply_to', () => '1'),
        )
      return object(
        random.chance(30) ? [] : [member('agent_id', to)],
        random.chance(30) ? [] : [member('message', random.quote(prompt()))],
        some(2, 'priority', () => random.pick(['"urgent"', '"urgent"', '"deferred"', '1'])),
        some(2, 'purpose', () =>
          random.pick(['"delegate"', '"delegate"', '"coordinate"', '"finding"', '"question"', '"reply"', '"other"', '2']),
        ),
        some(30, 'completion', completion),
      )
    }
    const list = () =>
      object(
        some(2, 'include_completed', () => random.pick(['true', 'true', 'false', '1'])),
        some(3, 'include_self', () => random.pick(['true', 'false'])),
        some(5, 'after_agent_id', idText),
        some(5, 'limit', () => random.pick(['0', '1', '3', '-1'])),
        some(4, 'relation', () =>
          random.pick(['{"up":0,"down":1}', '{"up":1,"down":1}', '{"up":1,"down":0}', '{"up":0,"down":2}', '{"up":1}', '[]', '{"up":256,"down":1}']),
        ),
      )
    const event = (type: string, request: string, payload: string) => {
      const text = `{"seq":${random.below(99)},"type":"${type}","session_id":"s","request_id":${JSON.stringify(request)},"payload":${payload}}`
      return random.chance(80) ? random.damage(encoder.encode(text)) : encoder.encode(text)
    }
    const run = (id: number, bytes: Uint8Array) => host('run', 'nothing', id, bytes)
    /** Serves a node's mail, and starts a turn or steers the running one, as its engine does. */
    function* serve(id: number): Generator<Module.Call, void, string> {
      mailed.delete(id)
      const held = nodes[id]
      const idle = held ? held.turn === undefined : true
      const text = read(yield host('serve', 'result', id, (random.chance(40) ? !idle : idle) ? 1 : 0))
      if (!held || !text.startsWith('kind=')) return

      const commands = text.slice(text.indexOf('{') < 0 ? text.length : text.indexOf('{')).split('\0').filter(Boolean)
      for (const command of commands) {
        const request = /"request_id":"([^"]*)"/.exec(command)?.[1]
        if (request === undefined) continue
        // A crash can lose the last entry of a journal.
        if (!random.chance(15)) held.journal.push(command)
        if (held.turn === undefined) {
          held.turn = request
          if (!random.chance(15)) read(yield run(id, event('run.started', request, '{"model":"m"}')))
        } else if (/"steer":true/.test(command)) {
          if (random.chance(3)) continue
          read(yield run(id, event('run.steered', held.turn, `{"steer_index":1,"instruction_bytes":3,"message_id":"${request}"}`)))
        } else held.queue.push(request)
      }
      if (text.startsWith('kind=1') && held.turn !== undefined && !random.chance(3)) yield* end(id, '{"status":"cancelled"}')
    }
    function* end(id: number, cancel?: string): Generator<Module.Call, void, string> {
      const held = nodes[id]
      if (held?.turn === undefined) return
      if (random.chance(3)) read(yield run(id, event('assistant.message', held.turn, random.pick(['{"text":"done"}', '{"text":"é \\"x\\""}', '{"text":1}', '{}']))))
      const failed = cancel !== undefined || random.chance(5)
      const payload = cancel ?? random.pick(ends)
      read(yield run(id, event(failed ? 'run.failed' : 'run.completed', held.turn, payload)))
      held.turn = held.queue.shift()
      if (held.turn !== undefined) read(yield run(id, event('run.started', held.turn, '{}')))
    }
    function* submit(id: number): Generator<Module.Call, void, string> {
      const row = nodes[id]?.row as { schema?: string } | undefined
      const schema = (() => {
        try {
          return JSON.parse(row?.schema ?? 'null')
        } catch {
          return null
        }
      })()
      const input = random.chance(30) ? random.pick(['{}', '[]', '{"output":1,"output":1}']) : `{"output":${output(schema)}}`
      read(yield call(id, 'submit_result', input))
    }
    function* restore(): Generator<Module.Call, boolean, string> {
      const record = (bytes: Uint8Array, id?: number) => {
        const head = new Uint8Array(id === undefined ? 4 : 8)
        const view = new DataView(head.buffer)
        view.setUint32(0, bytes.length + (id === undefined ? 0 : 4), true)
        if (id !== undefined) view.setUint32(4, id, true)
        return [...head, ...bytes]
      }
      // The log of a process that died lacks its last rows, and a damaged one reads otherwise.
      const logged = rows.slice(0, random.chance(6) ? random.below(rows.length + 1) : rows.length)
      const damaged = random.chance(4)
      // The last row of a node counts, so a changed one before it would not show.
      const last = new Map(logged.map((row) => [/"node":(\d+)/.exec(new TextDecoder().decode(row))?.[1], row]))
      const kept = damaged ? [...last.values()] : logged
      const change = (row: Uint8Array) => {
        const text = new TextDecoder().decode(row)
        const changes: readonly ((text: string) => string)[] = [
          (from) => from.replace(/"status":"[a-z]*"/, `"status":"${random.pick([...states, 'x'])}"`),
          (from) => from.replace(/"outcome":"[a-z]*",/, random.pick(['', '"outcome":"closed",', '"outcome":1,'])),
          (from) => from.replace(/"revision":\d+/, `"revision":${random.pick([0, 1, 7, 4294967295])}`),
          (from) => from.replace(/"waited":\d+/, `"waited":${random.pick([0, 1, 7])}`),
          (from) => from.replace(/"parent":\d+/, `"parent":${random.below(nodes.length + 1)}`),
          (from) => from.replace(/"messages":\d+/, `"messages":${random.pick(['0', '9007199254740993', '1.5'])}`),
          (from) => from.replace(/"initial":\[[^\]]*\]/, `"initial":${random.pick(['[0]', '[1,1]', '[]', '0', '["a"]'])}`),
          (from) => from.replace(/"targets":\[[^\]]*\]/, `"targets":${random.pick(['[0]', '[]', '[9999]', '[0,0]'])}`),
          (from) => from.replace(/"serial":\d+/, `"serial":${random.pick([0, 1, 99999])}`),
          (from) => from.replace(/"session":"[^"]*"/, `"session":${random.pick(['"short"', '1'])}`),
          (from) => from.replace(/"foreground":(true|false),/, random.pick(['', '"foreground":1,', '"foreground":true,'])),
          (from) => from.replace(/"harness":"[a-z]*"/, `"harness":${random.pick(['"grok"', '"none"', '1'])}`),
          (from) => from.replace('{', random.pick(['{"idle":true,', '{"virgin":true,', '{"virgin":1,', '{"host_only":true,', '{"create_id":"k",', '{"to_chat":true,', '{"output":"1",'])),
        ]
        // A process that died while it closed a subtree leaves such a row.
        if (random.chance(4)) return encoder.encode(text.replace(/"status":"[a-z]*"/, '"status":"closing"'))
        return encoder.encode(random.pick(changes)(text))
      }
      mailed.clear()
      // The next restore reads the log that this one read, since no row moves a node to another parent.
      const log = kept.map((row) => {
        if (!damaged || !random.chance(5)) return row
        return random.chance(9) ? random.damage(row) : change(row)
      })
      rows.splice(0, rows.length, ...log)
      const bytes = rows.flatMap((row) => record(row))
      const entries = nodes.flatMap((held, id) => held.journal.flatMap((entry) => record(encoder.encode(entry), id)))
      const cut = (from: number[]) => Uint8Array.from(random.chance(40) ? from.slice(0, random.below(from.length + 1)) : from)
      yield host('close', 'nothing')
      if ((yield open) !== 'open') return false
      if (read(yield host('restore', 'number', cut(bytes), cut(entries))) !== '0') return false

      read(yield host('snapshot', 'result'))
      for (const [id, held] of nodes.entries()) {
        held.turn = undefined
        held.queue = []
        if (id === 0 || !held.row || held.row.status === 'closed') continue
        if (held.journal.length === 0) read(yield host('retask', 'number', id))
        else if (!random.chance(4)) read(yield host('resumed', 'nothing', id))
        else held.turn = /"request_id":"([^"]*)"/.exec(held.journal[held.journal.length - 1]!)?.[1]
      }
      return true
    }

    let refused = false
    for (let left = 30 + random.below(random.chance(4) || flood ? 900 : 200); left > 0; left--) {
      const caller = node()
      const running = nodes.flatMap((held, id) => (held.turn === undefined ? [] : [id]))
      const busy = running.length > 0 ? random.pick(running) : caller
      const kind = flood && !random.chance(8) ? 60 + random.below(18) : random.below(100)
      if (kind < 14) read(yield call(random.chance(3) ? busy : random.chance(2) ? 0 : caller, 'spawn_agent', spawn(), place()))
      else if (kind < 32) yield* serve(mailed.size > 0 && !random.chance(4) ? random.pick([...mailed]) : random.chance(4) ? 0 : node())
      else if (kind < 44) yield* end(busy)
      else if (kind < 52) yield* submit(busy)
      else if (kind < 60) read(yield call(busy, 'list_agents', list()))
      else if (kind < 69) read(yield call(busy, 'send_agent_message', message(busy)))
      else if (kind < 73) {
        const id = child()
        read(yield host('message', 'number', id, encoder.encode(prompt()), random.pick([0, 0, 1, 2])))
      } else if (kind < 78) {
        const request = random.chance(6) ? random.pick(requests) : `r${++keys}`
        requests.push(request)
        const to = random.chance(2) ? completion() : ''
        read(yield host('submit', 'number', child(), encoder.encode(prompt()), random.chance(4) ? 1 : 0, encoder.encode(request), encoder.encode(random.chance(40) ? '[1' : to)))
      } else if (kind < 80) read(yield host('withdraw', 'number', child(), encoder.encode(random.pick(requests.slice(-8)))))
      else if (kind < 83) {
        const id = idText()
        const result = read(yield call(busy, 'interrupt_agent', random.chance(30) ? '{}' : object([member('agent_id', id)])))
        if (result.startsWith('kind=1')) {
          read(yield host('interrupting', 'number', busy, Number(id)))
          if (!random.chance(4)) yield* serve(Number(id))
          read(yield host('interrupting', 'number', busy, Number(id)))
          read(yield host('report', 'result', busy, Number(id)))
        }
      } else if (kind < 85) read(yield call(busy, 'close_agent', random.chance(30) ? '{}' : object([member('agent_id', idText())])))
      else if (kind < 86) read(yield host('close_node', 'number', child()))
      else if (kind < 89) {
        const key = random.chance(3) ? `k${random.below(keys + 1)}` : random.chance(12) ? random.pick(['', 'agent-x', 'host-message-x', 'a\u0007', 'x'.repeat(97), 'x'.repeat(96)]) : `k${++keys}`
        const foreground = random.chance(2)
        const input = object(
          random.chance(60) ? [] : [member('request_id', random.quote(key))],
          random.chance(60) ? [] : [member('prompt', JSON.stringify(foreground && random.chance(2) ? '' : random.pick(['Do it', 'Go'])))],
          foreground ? [member('mode', '"foreground"')] : some(9, 'mode', () => random.pick(['"background"', '"x"', '1'])),
          some(5, 'model', () => random.pick(['"gpt-5"', '""', '1'])),
          some(8, 'hand', () => random.pick(['"box"', '""'])),
          some(6, 'provider', () => random.pick(['"openai"', '""', '1'])),
          some(5, 'harness', () => random.pick(['"codex"', '"none"'])),
          some(4, 'completion', completion),
        )
        read(
          yield host('create_child', 'number', random.chance(2) ? 0 : node(), encoder.encode(input), encoder.encode('claude-opus-5-5'), encoder.encode(random.pick(['', 'low'])), { bytes: Uint8Array.from({ length: 16 }, () => random.below(256)) }, encoder.encode(random.pick(['', 'box']))),
        )
      } else if (kind < 90) read(yield host('retain', 'number', node()))
      else if (kind < 91) read(yield host('fail', 'nothing', child(), encoder.encode(random.pick(['the engine stopped', '']))))
      else if (kind < 93) yield host('settings', 'result', node(), encoder.encode('{"type":"settings","cwd":"/w"'))
      else if (kind < 94) yield host('snapshot', 'result')
      else if (kind < 95) yield host('page', 'result', random.below(nodes.length + 2), random.pick([0, 1, 3, 4294967295]), random.pick([0, 1, 255, 300]))
      else if (kind < 96) yield host('status', 'number', node())
      else if (kind < 97) yield host('interrupting', 'number', node(), node())
      else if (kind < 98) yield host('report', 'result', node(), node())
      else if (kind < 99) {
        // An event that no served command explains.
        const request = random.pick(['agent-task', 'host-message-1', 'host-message-notice-1.1.', 'host-message-notice-1.1', 'agent-completion-1.1', `host-message-id-${random.pick(requests)}`])
        read(yield run(node(), event(random.pick(['run.started', 'run.completed', 'run.failed', 'run.steered', 'tool.call']), request, random.pick(ends))))
      } else if (random.chance(3)) {
        refused = !(yield* restore())
        if (refused) break
      } else if (random.chance(6)) read(yield random.pick([call(caller, 'task', '{}'), call(caller, random.pick(['list_agents', 'x']), random.json(2)), host('resumed', 'nothing', node()), host('retask', 'number', node())]))
    }
    if (!refused) yield host('snapshot', 'result')
    yield host('close', 'nothing')
  }
}
