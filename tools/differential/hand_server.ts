/**
 * Calls of the hand server's decisions, `zs_*`: whole connections of a brain that draws its request ids from
 * a few sessions, ends calls, repeats, acks and resumes them, runs Code Mode cells, and drops the
 * connection, with and without a pricing file. Frames come whole and damaged.
 * @module
 */
import type * as Module from './internal/Module.ts'
import type * as Random from './internal/Random.ts'

export const fields = ['kind', 'error']
export const prefix = 'zs'

const encoder = new TextEncoder()
const bytes = (value: string) => encoder.encode(value)
const tools = [
  'Bash', 'BashOutput', 'Edit', 'Glob', 'Read', 'TaskStop', 'Write', 'apply_patch', 'exec_command', 'read_file',
  'sh.command', 'view_image', 'write_stdin',
] as const
const sessions = ['s1', 's1', 's2', 'é"\\'] as const
const turns = ['t1', 't2'] as const
const paths = [
  '/w/a', 'a.txt', 'src/x.zig', '/w/src/../b', '/etc/passwd', '../up', '.', '', './a/./b//c', 'a b', '-v', '/', '~',
  'deep/er/a.txt', '/w', '/work', 'é.md', '..', '/../x',
] as const
const patterns = [
  '**', '*', 'src/**', '**/*.zig', 'src/*', '?.txt', '/etc/**', 'a', '**/a*', 'deep/**/a.txt', 'src/x.z?g', 'src?x.zig', '', '.',
  '***', '*/*', '**/', 'a b', '/work*',
] as const

type Entry = readonly [name: string, value: string]
type Call = { call_id: string; id: string; name: string; session: string }
type Op = { id: string; kind: 'cancel' | 'cell' | 'tool' | 'wait'; payload: string; stream: string }
type Action = { cell: Op[]; send: string[]; start: Call | null; stop: string[] }

export function* calls(random: Random.Random): Generator<Module.Call, void, Module.Answer> {
  const maybe = (text: string) => (random.chance(40) ? random.damage(bytes(text)) : bytes(text))
  const quoted = () => random.quote(random.text())
  const string = (value: string) => (random.chance(9) ? random.quote(value) : JSON.stringify(value))

  /** An object whose members may be missing, repeated, moved, `null` or of another kind. */
  const object = (entries: readonly Entry[], odd = 60) => {
    const list = entries.flatMap(([name, value]): Entry[] => {
      if (random.chance(odd)) return []
      if (random.chance(odd)) return [[name, random.pick(['null', random.json(1)])]]
      if (random.chance(odd * 2)) return [[name, value], [name, value]]
      return [[name, value]]
    })
    if (random.chance(9)) list.splice(random.below(list.length + 1), 0, [random.pick(['x', 'note', '']), random.json(2)])
    if (random.chance(9)) list.reverse()
    const space = random.chance(20) ? ' ' : ''
    return `{${list.map(([name, value]) => `${random.chance(60) ? random.quote(name) : JSON.stringify(name)}${space}:${value}`).join(`,${space}`)}}`
  }
  const array = (most: number, item: () => string) => `[${Array.from({ length: random.below(most + 1) }, item).join(',')}]`

  const number = () =>
    random.pick(['0.01', '0.01', '1', '0', '2.50', '1e-7', '5e-7', '4.9e-7', '0.0000015', '12345678901234567890123', '1e10', '1e19', '9007199254.740993', '123456.789', '20', '1e400', '1e401', '100000000000', '0.00123', '33e-6', '0e5', '-0', '1E+2', '10000000000000000'])
  const pricing = () => {
    const rule = () =>
      object([
        ...(random.chance(3) ? [] : [['ops', array(3, () => string(random.pick(['read', 'write', 'run', 'tool', 'cell', 'execute', 'wait', 'Bash', 'Read', 'sh.command', 'apply_patch'])))] as const]),
        ...(random.chance(2) ? [] : [['paths', array(3, () => string(random.pick(patterns)))] as const]),
        ['usd', random.chance(40) ? random.pick(['-1', '-0.05', '-12e3', '"1"', 'null', random.json(1)]) : number()],
      ], 200)
    return object([
      ['payee', string(random.chance(20) ? random.pick(['0x12', `0x${'g'.repeat(40)}`, `1x${'a'.repeat(40)}`]) : `0x${'aB3'.repeat(13)}f`)],
      ...(random.chance(2) ? [['describe', random.pick(['null', quoted()])] as const] : []),
      ...(random.chance(2) ? [['currency', random.chance(6) ? random.pick(['null', '"eur"', '"usdcexxxxxxxxxxxxx"', quoted()]) : random.pick(['"OUSD"', '"USDC.e"', '"o-u-s-d"'])] as const] : []),
      ['rules', `[${Array.from({ length: random.below(4) }, rule).join(',')}]`],
    ], 200)
  }
  const command = () => random.pick([
    `cat ${random.pick(paths)} > ${random.pick(paths)}`, `A=1 B_2=x rm -rf '${random.pick(paths)}' "b c"; ls`, `a|b ${random.pick(paths)}&(c d)`,
    `2>${random.pick(paths)} x 3<${random.pick(paths)} y=${random.pick(paths)} "unclosed ${random.pick(paths)}`, random.text(), `echo\t''\n${random.pick(paths)} ${random.pick(paths)} q`,
  ])
  const patch = () => [
    '*** Begin Patch', ...Array.from({ length: random.below(4) }, () => `${random.pick(['', '', ' ', '+'])}*** ${random.pick(['Add File', 'Delete File', 'Update File', 'Move to'])}: ${random.pick(paths)}${random.pick(['', '', ' ', '\r', '\t\r'])}`), '+x', '*** End Patch',
  ].join('\n')
  const input = (name: string) => {
    if (name === 'apply_patch') return random.chance(3) ? object([['input', string(patch())]]) : string(patch())
    if (random.chance(12)) return random.json(2)
    const list: Entry[] = []
    for (const key of ['file_path', 'path', 'dir_path', 'notebook_path', 'workdir', 'cwd', 'patch', 'input'])
      if (random.chance(key === 'file_path' ? 2 : 9)) list.push([key, key === 'patch' || key === 'input' ? string(patch()) : string(random.pick(paths))])
    if (random.chance(6)) list.push(['paths', array(3, () => (random.chance(9) ? random.json(1) : string(random.pick(paths))))])
    if (random.chance(2)) list.push([random.pick(['cmd', 'command']), string(command())])
    return object(list)
  }
  const switches = (): Entry[] =>
    ['resumable', 'compact', 'output_prefix', 'fresh', 'answers'].flatMap((name): Entry[] => (random.chance(name === 'resumable' ? 3 : 2) ? [] : [[name, random.chance(9) ? 'false' : 'true']]))

  /** The `input` of an `exec` or a `wait`. */
  const cell_input = (wait: boolean, claude: boolean) => {
    const source = `${random.chance(4) ? `// @exec: {"yield_time_ms": ${random.pick([0, 50, 10_000, 30_000])}}\n` : ''}${random.chance(20) ? ' ' : 'text(1)'}`
    if (random.chance(20)) return random.json(1)
    if (wait) return object([['cell_id', random.chance(2) ? `${1 + random.below(6)}` : `"${1 + random.below(6)}"`], ...(random.chance(3) ? [['yield_time_ms', random.pick(['0', '20', '6000'])] as const] : []), ...(random.chance(4) ? [['terminate', 'true'] as const] : [])])
    return claude ? object([['code', string(source)]]) : string(source)
  }
  /** The report of a cell operation, and its status. */
  const report = () => {
    const status = random.pick([0, 0, 0, 1, 2])
    const call = () => object([['id', `${1 + random.below(9)}`], ['tool', string(random.pick([...tools, 'look_up', 'lookup', 'space__act', 'space.act', 'nope']))], ['input', string(random.chance(4) ? '{"description":"say"}' : random.json(1))], ...(random.chance(9) ? [['timer', 'true'] as const] : [])], 90)
    return [status, object([
      ...(status === 0 || random.chance(4) ? [['calls', array(3, call)] as const] : []), ...(random.chance(2) ? [['output', array(2, () => `{"text":${quoted()}}`)] as const] : []),
      ...(random.chance(9) ? [['yield', 'true'] as const] : []), ...(random.chance(5) ? [['stores', `[{"key":${quoted()},"value":"1"}]`] as const] : []),
      ...(random.chance(9) ? [['cleared', '[1,2]'] as const] : []), ...(status === 2 ? [['error', quoted()] as const] : []), ['now', `${random.below(90_000)}`],
    ], 120)] as const
  }

  while (true) {
    // A crowd of priced requests passes the bound of the open quotes.
    const crowd = random.chance(40)
    const priced = crowd || random.chance(3)
    const cells = random.chance(2)
    const rules = crowd ? `{"payee":"0x${'b'.repeat(40)}","rules":[{"usd":0.25}]}` : random.chance(2) ? `{"payee":"0x${'a'.repeat(40)}","describe":"Gold","rules":[{"ops":["cell"],"usd":0.5},{"paths":["src?x.zig","?.txt"],"usd":3},{"ops":["read"],"paths":["src/**"],"usd":0},{"usd":${number()}}]}` : pricing()
    for (let left = 3; left > 0; left--) yield { name: 'server_pricing_error', returns: 'result', values: [random.chance(3) ? random.damage(bytes(pricing())) : bytes(pricing())] }
    const workspace = random.pick(['/w', '/w', '/w/', '/', '/w//', quoted().slice(1, -1)])
    const options = object([
      ['name', quoted()], ['workspace', JSON.stringify(workspace)], ['platform', '"linux"'], ['os_version', quoted()], ['shell', '"bash"'],
      ['is_git', random.pick(['true', 'false'])], ['runtime_id', quoted()], ...(priced ? [['pricing', JSON.stringify(rules)] as const] : []), ['cells', JSON.stringify(cells)],
    ], 300)
    const server = { handle: 'server' }
    const opened = (yield { name: 'server_open', returns: { handle: 'server' }, values: [bytes(options)] }).shown
    if (opened === 'none' || opened === 'trap') continue
    yield { name: 'server_catalog', returns: 'result', values: [server] }

    // A few long connections pass the bounds of the kept replies, the dropped ids and the selections.
    const long = random.chance(60)
    const sized = random.chance(20)
    let next = 1
    let running: Call[] = []
    let ops: Op[] = []
    let callbacks: number[] = []
    /** Takes what an action asks, and answers a few of the operations that wait. */
    function* take(returned: string): Generator<Module.Call, boolean, Module.Answer> {
      const from = returned.indexOf('{')
      if (from < 0) return false
      const left = [returned.slice(from)]
      while (left.length > 0) {
        const action = JSON.parse(Buffer.from(left.shift()!, 'latin1').toString()) as Action
        if (action.start) running.push(action.start)
        for (const sent of action.send) {
          const callback = /^\{"type":"callback","id":(\d+)/.exec(sent)
          if (callback) callbacks.push(Number(callback[1]))
          if (random.chance(3)) yield { name: 'server_stamp', returns: 'result', values: [server, bytes(sent)] }
        }
        for (const op of action.cell) if (op.kind !== 'cancel') ops.push(op)
        const stopped = new Set(action.cell.map((op) => op.stream))
        // A host can answer an operation that it was asked to stop.
        ops = ops.filter((op) => !stopped.has(op.id) || random.chance(20))
        const at = random.below(ops.length + 1 + random.below(2))
        const op = ops[at]
        if (!op) continue
        ops.splice(at, 1)
        const [status, text] = op.kind === 'cell' ? report() : op.kind === 'wait' ? [0, `${random.below(90_000)}`] : [random.below(2), random.pick([random.text(), 'y'.repeat(90), random.json(1)])]
        const answered = (yield { name: 'server_cell_answer', returns: 'result', values: [server, bytes(op.id), status, maybe(text)] }).shown
        const next = answered.indexOf('{')
        if (next < 0) return false
        left.push(answered.slice(next))
      }
      return true
    }
    for (let left = crowd ? 6000 : 0; left > 0; left--) {
      const frame = random.chance(12)
        ? { ids: [1 + random.below(next)], type: 'ack' }
        : { id: next++, max_usd: 1, operation: { CellStep: { at: 0, session_id: 's1' } }, resumable: true, type: 'request' }
      yield { name: 'server_receive', returns: 'result', values: [server, bytes(JSON.stringify(frame))] }
      if (random.chance(3)) yield { name: 'server_stamp', returns: 'result', values: [server, bytes(`{"type":"update","id":${1 + random.below(next)},"update":{}}`)] }
    }
    // Scripts that start before any is answered pass the bounds of the sessions and of their open requests.
    if (cells && random.chance(8)) {
      const many = random.chance(2)
      for (let at = 0; at < 70; at++) {
        const operation = { Execute: { context: { call_id: `c${at}`, session_id: many ? `m${at}` : 'm' }, input: 'text(1)' } }
        const returned = (yield { name: 'server_receive', returns: 'result', values: [server, bytes(JSON.stringify({ id: next++, operation, resumable: true, type: 'request' }))] }).shown
        const from = returned.indexOf('{')
        if (from >= 0) ops.push(...(JSON.parse(Buffer.from(returned.slice(from), 'latin1').toString()) as Action).cell)
      }
    }
    for (let left = long ? 6000 : 20 + random.below(120); left > 0; left--) {
      const id = () => `${random.chance(4) ? 1 + random.below(next + 2) : next++}`
      const session = () => (long && random.chance(2) ? `s${random.below(300)}` : random.pick(sessions))
      const frame = (() => {
        const kind = random.below(20)
        if (kind === 0) return object([['type', '"ack"'], ['ids', array(4, () => (random.chance(40) ? random.pick(['-1', '1.5', '"1"']) : `${1 + random.below(next)}`))]])
        if (kind === 1) return object([['type', '"resume"'], ['pending', array(5, () => `${1 + random.below(next + 4)}`)]])
        if (cells && kind < 5 && callbacks.length > 0) {
          const [op] = callbacks.splice(random.below(callbacks.length), 1)
          return object([['type', '"callback_result"'], ['id', `${op}`], ['result', object([random.chance(4) ? ['Err', quoted()] : ['Ok', random.chance(4) ? random.json(1) : quoted()]])]])
        }
        if (kind === 2) return object([['type', string(random.pick(['callback_result', 'move', 'update', 'hello', 'catalog', 'request']))], ['id', id()], ['result', object([['Ok', quoted()]])]])
        const name = random.pick(tools)
        const named = session()
        const call_id = string(random.pick(['c1', 'c2', 'c3']))
        const target = object([['session_id', string(named)], ...(random.chance(2) ? [['turn_id', string(random.pick(turns))] as const] : []), ...(random.chance(3) ? [['call_id', call_id] as const] : [])])
        const context = object([
          ['call_id', call_id], ['session_id', string(named)], ['turn_id', random.pick(['null', '"t1"', '"t2"'])],
          ...(random.chance(2) ? [['output_token_budget', random.pick(['2500', '0', '18446744073709551615', '18446744073709551616', 'null'])] as const] : []),
          ...(random.chance(3) ? [['model', random.pick(['null', '"gpt-6"', quoted()])] as const] : []),
        ], 120)
        const body = object([
          ['name', string(name)], ['input', input(name)], ['context', context],
          ...(random.chance(4) ? [['selected_tools', random.pick(['null', '[]', '["Bash","Read","TaskStop"]', array(3, () => string(random.pick(tools)))])] as const] : []),
        ], 120)
        const step = object([
          ['session_id', string(named)], ['run', '7'], ...(random.chance(4) ? [] : [['op', '3'] as const]), ['at', '0'], ['data', '"aGk="'],
          ['more', random.pick(['true', 'false'])], ['max_checks', '10'], ['memory_bytes', '10'],
        ], 90)
        const operation = (() => {
          const pick = random.below(24)
          if (cells && !random.chance(3)) {
            const claude = random.chance(2)
            const wait = random.chance(3)
            const cell = object([
              ['input', cell_input(wait, claude)], ['context', context], ['harness', claude ? '"claude"' : '"codex"'],
              ...(random.chance(2) ? [['host_tools', random.pick(['[]', '["lookup","space__act"]', '["look-up","Bash"]'])] as const] : []),
            ], 120)
            if (!random.chance(5)) return object([[wait ? 'Wait' : 'Execute', cell]], 200)
          }
          if (pick < 12) return object([['Call', body]], 200)
          if (pick === 12) return object([['Notices', object([['session_id', string(named)], ['yield_time_ms', random.pick(['0', '1500', '9223372036854775807', '9223372036854775808'])]], 20)]])
          if (pick < 16) return object([[random.pick(['Cancel', 'CancelTurn', 'CancelCall']), target]], 30)
          if (pick === 16) return object([[random.pick(['CellStep', 'CellRead', 'CellDrop', 'CellOther']), step]], 30)
          if (pick === 17) return object([[random.pick(['Execute', 'Wait']), body]], 30)
          if (pick === 18) return random.pick(['"Capabilities"', '"HostInfo"', '"BeginTurn"', '"Call"', '"Cancel"', ' "Execute" '])
          if (pick === 19) return object([['RequestCapability', object([['name', random.pick(['"pricing"', quoted()])]], 20)]])
          if (pick === 20) return object([['Cancel', target], ['Call', body]], 30)
          if (pick === 21) return object([['CellRead', step], [random.pick(['CellDrop', 'CellStep']), step]], 30)
          if (pick === 22) return object([['BeginTurn', target]])
          return random.json(2)
        })()
        return object([
          ['type', '"request"'], ['id', id()], ['operation', operation], ...switches(),
          ...(random.chance(3) ? [['max_usd', random.pick([number(), '1', '100', '-1', '"5"'])] as const] : []),
          ...(sized && random.chance(30) ? [['max_frame_bytes', random.pick(['300', '1048576', '900', '0'])] as const] : []),
        ], 400)
      })()
      const returned = (yield { name: 'server_receive', returns: 'result', values: [server, maybe(frame)] }).shown
      if (!(yield* take(returned))) break

      while (running.length > 0 && (running.length > 8 || random.chance(2))) {
        const call = running.splice(random.below(running.length), 1)[0]!
        const text = (() => {
          if (long && random.chance(40)) return 'y'.repeat(200_000)
          if (random.chance(300)) return 'x'.repeat(random.pick([1_048_400, 1_048_562, 600_000]))
          if (call.name === 'exec_command' && !random.chance(8))
            return `Chunk ID: ${random.pick(['a1', 'é"'])}\nWall time: 0.${random.below(99)} seconds\nProcess exited with code ${random.below(3)}\nOriginal token count: ${random.below(99)}\n${random.pick(['Output:\n', 'Output:\n', 'Output:\n', 'Output'])}${random.text()}`
          return random.text()
        })()
        const notices = array(2, quoted)
        const ran = random.chance(8)
          ? '{"cancelled":true}'
          : random.chance(7)
            ? object([['notices', notices], ['busy', random.pick(['true', 'false'])]], 30)
            : object([['output', random.chance(4) ? random.quote(text) : JSON.stringify(text)], ['is_error', random.pick(['false', 'false', 'true'])], ...(random.chance(4) ? [['notices', notices] as const] : [])], 90)
        const reply = (yield { name: 'server_finish', returns: 'result', values: [server, maybe(JSON.stringify(call)), maybe(ran)] }).shown
        const from = reply.indexOf('{')
        if (from >= 0 && random.chance(2)) {
          const wire = Buffer.from(reply.slice(from), 'latin1')
          yield { name: 'server_stamp', returns: 'result', values: [server, random.chance(20) ? random.damage(wire) : Uint8Array.from(wire)] }
        }
      }
      if (random.chance(long ? 900 : 60)) {
        const ended = (yield { name: 'server_disconnected', returns: 'result', values: [server] }).shown
        if (!(yield* take(ended))) break
        if (random.chance(2)) running = []
        if (random.chance(2)) ops = []
        callbacks = []
      }
      if (random.chance(90)) {
        yield { name: 'server_cell_answer', returns: 'result', values: [server, bytes(random.pick(['1', '7', 'x', '', '18446744073709551616'])), random.below(2), bytes('5')] }
        yield { name: 'server_stamp', returns: 'result', values: [server, maybe(`{"type":"update","id":${random.below(next)},"update":{}}`)] }
      }
    }
    yield { name: 'server_close', returns: 'nothing', values: [server] }
  }
}
