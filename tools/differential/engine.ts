/**
 * Compares two engines over random sessions: `node tools/differential/engine.ts ORACLE PORT SESSIONS [SEED] [HARNESS,...]`.
 * Engines that link one protocol family take its harnesses, such as `claude,plain`.
 * Both take the same commands and answers, and each must return the same statuses and leave the same operations and
 * events, byte for byte. A reply is a recorded one of `tests/fixtures` in pieces of any size, whole, cut or damaged.
 * Tools, permits, hooks, cells, timers and stores answer in any order that the engine's contract allows, and a
 * session ends and resumes from its records. Settings change between turns, and some are malformed or refused. A
 * session also switches its model, provider and harness, and cancels a compaction. `stalePrompt` and `lostText` name
 * the two differences that are allowed. Prints each other difference with the call before it, and exits 1.
 * @module
 */
import * as fs from 'node:fs'
import * as path from 'node:path'
import * as Random from './internal/Random.ts'

type Exports = {
  memory: WebAssembly.Memory
  zeptos_allocate(engine: number, len: number): number
  zeptos_close(engine: number): void
  zeptos_command(engine: number, ptr: number, len: number): number
  zeptos_complete(engine: number, id: bigint, status: number, ptr: number, len: number): number
  zeptos_open(limits: number, host: number): number
  zeptos_poll(engine: number): number
}

type Op = {
  flags: number
  id: bigint
  kind: number
  limit: number
  payload: Uint8Array
  stream: bigint
}

/** One engine and what its last call left. */
type Machine = {
  close: () => void
  command: (bytes: Uint8Array) => number
  complete: (id: bigint, status: number, bytes: Uint8Array) => number
  left: { lines: string[]; ops: Op[] }
  open: (limits: readonly number[] | undefined) => void
  poll: () => number
}

const kinds = ['', 'fetch', 'read', 'close', 'tool', 'permit', 'cancel', 'hold', 'wait', 'store', 'cell', 'hook', 'select_hand'] as const
const encoder = new TextEncoder()
const decoder = new TextDecoder()

/** Loads an engine from the module in `file`. */
function load(file: string): Machine {
  const module = new WebAssembly.Module(fs.readFileSync(file))
  let engine = 0
  // An engine may draw the ids of one call's operations in any order, so an id counts here by its first appearance.
  let ids: bigint[] = []
  const shownId = (id: bigint) => {
    if (id === 0n) return id
    if (!ids.includes(id)) ids.push(id)
    return BigInt(ids.indexOf(id) + 1)
  }
  const machine = { left: { lines: [], ops: [] } } as unknown as Machine
  const bytes = (at: number, len: number) => new Uint8Array(exports.memory.buffer, at, len).slice()
  const exports = new WebAssembly.Instance(module, {
    env: {
      zeptos_host_emit(_: number, at: number, len: number) {
        machine.left.lines.push(`event ${decoder.decode(bytes(at, len))}`)
      },
      zeptos_host_op(_: number, at: number, payload: number, len: number) {
        const view = new DataView(exports.memory.buffer, at, 40)
        const op = {
          flags: view.getUint16(30, true),
          id: shownId(view.getBigUint64(0, true)),
          kind: view.getUint16(28, true),
          limit: view.getUint32(36, true),
          payload: bytes(payload, len),
          stream: shownId(view.getBigUint64(16, true)),
        }
        machine.left.ops.push(op)
        const shown = kinds[op.kind] === 'store' ? Buffer.from(op.payload).toString('latin1') : decoder.decode(op.payload)
        machine.left.lines.push(`op ${op.id} ${kinds[op.kind]} stream=${op.stream} flags=${op.flags} limit=${op.limit} ${shown}`)
      },
    },
  }).exports as unknown as Exports
  const give = (text: Uint8Array) => {
    const at = exports.zeptos_allocate(engine, text.length)
    new Uint8Array(exports.memory.buffer).set(text, at)
    return at
  }
  machine.open = (limits) => {
    let at = 0
    if (limits) {
      at = exports.zeptos_allocate(0, 36)
      limits.forEach((limit, i) => new DataView(exports.memory.buffer).setUint32(at + 4 * i, limit, true))
    }
    engine = exports.zeptos_open(at, 0)
    ids = []
  }
  machine.close = () => exports.zeptos_close(engine)
  machine.command = (text) => exports.zeptos_command(engine, give(text), text.length)
  machine.complete = (id, status, text) => exports.zeptos_complete(engine, ids[Number(id) - 1] ?? id, status, give(text), text.length)
  machine.poll = () => exports.zeptos_poll(engine)
  return machine
}

type Reply = { body: Uint8Array; status: number }

/** The recorded replies of each protocol. */
function replies() {
  const pools = { chat: [] as Reply[], interactions: [] as Reply[], messages: [] as Reply[], responses: [] as Reply[] }
  const root = path.join(import.meta.dirname, '../../tests/fixtures')
  for (const name of fs.readdirSync(root, { recursive: true, encoding: 'utf8' }).sort()) {
    const file = path.join(root, name)
    if (name.startsWith('openai-chat/') && name.endsWith('.sse')) pools.chat.push({ body: fs.readFileSync(file), status: 200 })
    if (!name.endsWith('.json')) continue
    const exchanges = JSON.parse(fs.readFileSync(file, 'utf8')) as unknown
    if (!Array.isArray(exchanges)) continue
    for (const exchange of exchanges as { request?: { path?: string }; response?: { body?: unknown; status?: number } }[]) {
      const where = exchange.request?.path ?? ''
      const pool = where.endsWith('/messages')
        ? pools.messages
        : where.endsWith('/responses')
          ? pools.responses
          : where.endsWith('/chat/completions')
            ? pools.chat
            : where.endsWith('/interactions')
              ? pools.interactions
              : undefined
      const body = exchange.response?.body
      if (pool && typeof body === 'string' && body.length < 200_000)
        pool.push({ body: encoder.encode(body), status: exchange.response?.status ?? 200 })
    }
  }
  return pools
}

const pools = replies()
const harnesses = {
  claude: { models: ['claude-opus-5-5', 'claude-haiku-5-5', 'claude-sonnet-4-5', 'custom'], pool: pools.messages },
  codex: { models: ['gpt-5.5', 'gpt-5-codex', 'gpt-5.1-codex-max', 'custom-gpt'], pool: pools.responses },
  gemini: { models: ['gemini-3-pro-preview', 'gemini-3.5-flash', 'other'], pool: pools.interactions },
  generic: { models: ['glm-5', 'qwen3', 'kimi-k2', 'custom'], pool: pools.chat },
  grok: { models: ['grok-4.5', 'grok-code-fast-1', 'custom'], pool: pools.responses },
  plain: { models: ['claude-opus-5-5', 'custom'], pool: pools.messages },
} as const
type Harness = keyof typeof harnesses

const schema = { properties: { name: { type: 'string' }, size: { enum: [1, 2], type: 'integer' } }, required: ['name'], type: 'object' }

/** The `settings` of one session. An absent member keeps its default. */
function settings(r: Random.Random, harness: Harness) {
  const some = <const value>(n: number, value: () => value) => (r.chance(n) ? value() : undefined)
  const workspace = !r.chance(5)
  // A build without the claude and codex harnesses refuses MCP servers and an output schema.
  const cells = named.some((name) => name !== 'generic' && name !== 'gemini')
  const tools = some(3, () =>
    Array.from({ length: 1 + r.below(3) }, (_, i) => ({
      // A description and an effect have defaults.
      name: r.pick(['lookup', 'mcp__docs__search', 'mcp__docs__read-page', 'run_on_hand']) + (i > 0 ? i : ''),
      ...(r.chance(3) ? {} : { description: r.pick(['Looks up a name.', 'Searches "docs".\nFast.', '']) }),
      input_schema: r.pick([schema, { type: 'object' }]),
      ...(r.chance(3) ? {} : { effect: r.pick(['external', 'idempotent', 'none']) }),
      ...(r.chance(4) ? { waits: r.chance(2) } : {}),
      ...(r.chance(2) && cells ? { server: 'docs' } : {}),
    })),
  )
  return {
    type: 'settings',
    harness,
    model: r.pick(harnesses[harness].models),
    provider: r.pick(['anthropic https://a', 'openai https://b']),
    plan: some(6, () => true),
    system: some(4, () => r.pick(['Be brief.', 'Two\n"lines"'])),
    max_tokens: some(5, () => r.pick([100, 32000])),
    effort: some(3, () => r.pick(['low', 'medium', 'high', 'max', 'xhigh', 'none'])),
    permission_mode: some(4, () => 'ask'),
    retry_seed: r.below(1000),
    parallel_tools: some(2, () => true),
    eager_calls: some(3, () => true),
    date: '2026-12-31',
    timezone: some(2, () => 'Europe/Vienna'),
    context_window_tokens: some(5, () => r.pick([2000, 40_000, 200_000])),
    auto_compact_token_limit: some(5, () => r.pick([1, 50, 2000])),
    max_depth: some(4, () => 1 + r.below(3)),
    relative_addressing: some(6, () => true),
    resource_id: some(6, () => 'res'),
    orchestration: some(3, () => 'code-mode'),
    live_deltas: some(4, () => true),
    tool_input_deltas: some(3, () => true),
    nested_events: some(2, () => true),
    hooks: some(4, () => ['SessionStart', 'UserPromptSubmit', 'PreToolUse', 'PostToolUse', 'Stop'].filter(() => r.chance(2))),
    price: some(4, () => r.pick(['3/15/0.3/3.75', '1/2/0.1'])),
    output_schema: some(8, () => (cells ? schema : undefined)),
    tools,
    servers: tools && cells ? [{ name: 'docs', instructions: r.pick(['', 'Ask "docs" first.']) }] : undefined,
    ...(workspace
      ? {
          arch: 'x64', is_git: r.chance(2), os_version: 'Linux 6.1', platform: 'linux', shell: 'bash', workdir: '/work',
          instructions: some(3, () => 'Rules of the "repo".\n'),
          skills: some(4, () => '- pdf: Reads PDFs.'),
        }
      : { harness_tools: false, sandbox_tools: some(2, () => 'declare const tools: {};') }),
    ...(r.chance(6) ? { hand_name: 'mac', hand_tools: r.below(8), hand_workspace: some(2, () => '/Users/me'), hand_cells: some(2, () => true) } : {}),
    default_hand: some(8, () => 'mac'),
    session_id: 's',
    journal: !r.chance(5),
  }
}

type Settings = Partial<ReturnType<typeof settings>> & Record<string, unknown>

/** What a later `settings` command changes: a few members of a session's settings, never its harness or its journal. */
function change(r: Random.Random, harness: Harness): Settings {
  const { harness: _, journal: __, tools, servers, ...rest } = settings(r, harness)
  const some = Object.entries(rest).filter(([name]) => name === 'type' || r.chance(3))
  // Flags that show in the next reply's events, so a refused command that kept the wrong ones differs soon.
  const flags = r.chance(2) ? { live_deltas: r.chance(2), nested_events: r.chance(2), tool_input_deltas: r.chance(2) } : {}
  return { type: 'settings', ...Object.fromEntries(some), ...flags, ...(r.chance(3) ? { servers, tools } : {}) }
}

/** Members that no engine reads, whatever it does at the time. Each is the text of one or two members. */
const malformed = [
  '"agent_providers":[{"models":["m"]}]', '"agent_providers":[{"id":1}]', '"agent_providers":[{"id":"p","models":null}]',
  '"agent_providers":[{"id":"p","models":[1]}]', '"agent_providers":["p"]', '"agent_labels":[null]', '"agent_labels":"a"',
  '"tools":[{"description":"d","input_schema":{}}]', '"tools":[{"name":"a","description":null,"input_schema":{}}]',
  '"tools":[{"name":"a","effect":1,"input_schema":{}}]', '"tools":[{"name":"a","name":"b","input_schema":{}}]', '"tools":{}',
  '"servers":[{}]', '"servers":[{"name":"s","instructions":null}]', '"servers":[{"name":"s","name":"s"}]', '"servers":[[]]',
  '"attachments":[{"data":"aGk="}]', '"attachments":[{"media_type":"text/plain","data":"aGk=","name":null}]', '"note":null',
  '"max_tokens":"5"', '"max_tokens":-1', '"max_tokens":4294967296', '"max_depth":256', '"retry_seed":1e3', '"plan":1',
  '"model":"m","model":"n"', '"model":["m"]', '"hooks":[1]', '"journal":"yes"', '"date":5', '"entries":[null]',
]
/**
 * Members that every engine skips, or reads in a way of its own, though they look like a mistake. An empty `servers`
 * is missing, since Zig slices an empty list from 1 (`setMcpServers` in src/engine.zig) and reads past it.
 */
const odd = [
  '"unknown":1,"unknown":2', '"tools":null', '"agent_providers":[{"id":"","other":1,"other":2}]', '"model":null',
  '"output_schema":null,"output_schema":5', '"mod\\u0065l":"m"', '"agent_providers":[{"id":"p","models":[]},{"id":"q"}]',
]
/** Members that the engine refuses only when it takes the settings, which keeps the ones before them. */
const refused = [
  '"permission_mode":"x"', '"price":"x"', '"context_window_tokens":0', '"auto_compact_token_limit":0', '"orchestration":"x"',
  '"harness":"x"', '"harness_tools":false,"max_depth":1', '"max_depth":1,"harness_tools":false,"sandbox_tools":"declare const x: 1;"',
  '"plan":true,"system":"s"', '"orchestration":"code-mode"', '"resource_id":""', '"hooks":["Nope"]', '"agent_labels":["a","a"]',
  '"agent_labels":[""]', '"agent_providers":[{"id":""},{"id":"p"}]', '"servers":[{"name":""}]', '"servers":[{"name":"s"},{"name":"s"}]',
  '"tools":[{"name":"a","waits":1,"input_schema":{}}]', '"tools":[{"name":"a","waits":null,"input_schema":{}}]',
  '"tools":[{"name":"a"}]', '"tools":[{"name":"a","input_schema":[]}]', '"tools":[{"name":"a","input_schema":{},"input_schema":{}}]',
  '"tools":[{"name":"a","effect":"read","input_schema":{}}]', '"tools":[{"name":"","input_schema":{}}]', '"tools":[{"name":"Bash","input_schema":{}}]',
  '"tools":[{"name":"mcp__no__a","server":"no","input_schema":{}}]', '"orchestration":"code-mode","tools":[{"name":"a-b","input_schema":{}},{"name":"a_b","input_schema":{}}]',
  '"output_schema":{"type":"nope"}', '"output_schema":5', '"output_schema":{"type":"object","properties":{"a":{"type":"string"}}}',
]

/** The settings command `body` with `member` before, among or after its members. A member of `body` that `member` names too goes. */
function withMember(r: Random.Random, body: Settings, member: string): string {
  const named = [...member.matchAll(/"(\w+)":/g)].map((match) => match[1])
  const parts = Object.entries(body).filter(([name, value]) => value !== undefined && !named.includes(name)).map(([name, value]) => `${JSON.stringify(name)}:${JSON.stringify(value)}`)
  parts.splice(r.below(parts.length + 1), 0, member)
  return `{${parts.join(',')}}`
}

/** One session on both engines. Returns the first difference, or none. */
function session(seed: number, oracle: Machine, port: Machine): string | undefined {
  const r = Random.create(seed)
  let harness = r.pick(named)
  const open: Op[] = []
  const streams = new Map<bigint, { at: number; body: Uint8Array }>()
  let records: Uint8Array[] = []
  const calls: string[] = []
  let sent = 0
  let clock = 1000
  let seq = 0
  /** A cancel stops a compaction more often than another run. */
  let compacting = false
  /** The store refused a record, so it refuses each one that waits behind it. */
  let refusing = false
  /** The requests so far, where `stalePrompt` looks for the prompt of an earlier summary. */
  const fetches: string[] = []

  // Makes a call on both, and takes what the oracle left into the host's own state.
  const both = (name: string, call: (machine: Machine) => number) => {
    oracle.left = { lines: [], ops: [] }
    port.left = { lines: [], ops: [] }
    calls.push(name)
    const want = call(oracle)
    const got = call(port)
    if (process.env.TRACE) process.stdout.write([name, `= ${want} ${got}`, ...oracle.left.lines].join('\n').slice(0, 20000) + '\n')
    const wanted = [`= ${want}`, ...oracle.left.lines]
    const gotten = [`= ${got}`, ...port.left.lines]
    wanted.forEach((line, i) => {
      if (line !== gotten[i] && lostText(line, gotten[i])) wanted[i] = gotten[i]!
      else if (line !== gotten[i] && stalePrompt(line, gotten[i], fetches)) {
        stale++
        wanted[i] = gotten[i]!
      }
    })
    fetches.push(...oracle.left.lines.filter((line) => / fetch /.test(line.slice(0, 40))))
    const at = wanted.findIndex((line, i) => line !== gotten[i])
    if (at >= 0 || wanted.length !== gotten.length) {
      const i = at >= 0 ? at : wanted.length
      throw new Difference([`seed ${seed} ${harness}`, ...calls.slice(-4).map((text) => `  ${text.slice(0, 600)}`), ...wanted.slice(Math.max(0, i - 4), i).map((line) => `   ${line.slice(0, 160)}`), ...around(wanted[i], gotten[i]), ...wanted.slice(i + 1, i + 5).map((line) => `-  ${line.slice(0, 160)}`), ...gotten.slice(i + 1, i + 5).map((line) => `+  ${line.slice(0, 160)}`)].join('\n'))
    }
    for (const line of oracle.left.lines) if (line.startsWith('event ') && !line.includes('"seq":0,')) seq++
    for (const op of oracle.left.ops) {
      const kind = kinds[op.kind]
      if (kind === 'close') {
        streams.delete(op.stream)
        drop(op.stream)
      } else if (kind === 'cancel') drop(op.stream)
      else open.push(op)
    }
    return want
  }
  // An answer after a cancel is dropped, so some of them still go out.
  const drop = (id: bigint) => {
    for (let i = open.length - 1; i >= 0; i--) {
      const op = open[i]!
      if ((op.id === id || (kinds[op.kind] === 'read' && op.stream === id)) && !r.chance(8)) open.splice(i, 1)
    }
  }
  const command = (body: Record<string, unknown> | string, polls = !r.chance(8)) => {
    let text = encoder.encode(typeof body === 'string' ? body : JSON.stringify(body))
    if (r.chance(60)) text = Uint8Array.from(r.damage(text))
    const status = both(`command ${decoder.decode(text)}`, (machine) => machine.command(text))
    // A host may give a second command before it polls.
    if (polls) both('poll', (machine) => machine.poll())
    return status
  }
  const answer = (op: Op, status: number, text: Uint8Array | string) => {
    const bytes = typeof text === 'string' ? encoder.encode(text) : text
    both(`complete ${op.id} ${kinds[op.kind]} ${status} ${decoder.decode(bytes)}`, (machine) => machine.complete(op.id, status, bytes))
    both('poll', (machine) => machine.poll())
  }
  const text = () => (r.chance(3) ? r.text() : r.pick(['ping', 'Fix the bug.', 'Say "hi"\nthen stop.', 'a'.repeat(300)]))
  const pickId = () => (sent === 0 || r.chance(8) ? 'nope' : `r${1 + r.below(sent)}`)

  const perform = (op: Op) => {
    open.splice(open.indexOf(op), 1)
    const kind = kinds[op.kind]
    if (kind === 'fetch') {
      if (r.chance(12)) return answer(op, r.below(4), r.pick(['ConnectionRefused', 'NameServerFailure "x"', '']))
      let reply = r.pick(harnesses[harness].pool) as Reply
      if (r.chance(12)) {
        const status = r.pick([400, 401, 404, 408, 413, 429, 500, 503, 529])
        reply = { body: encoder.encode(r.pick(['{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}', 'oops', '{"error":{"message":"prompt is too long: 300 tokens > 200","code":"context_length_exceeded"}}', ''])), status }
      }
      let body = reply.body
      if (r.chance(15)) body = body.slice(0, r.below(body.length + 1))
      else if (r.chance(25)) body = Uint8Array.from(r.damage(body))
      else if (reply.status === 200 && r.chance(6)) {
        // The stream stays JSON with other values: no text, an object as text, or a long one. A refusal keeps its text,
        // since Zig reports one that outgrows its buffer as the format of its message (`fail` in src/engine.zig).
        const value = r.pick(['', '{}', 'null', 'x'.repeat(3000), '\\u00e9\\n'])
        const rare = 1 + r.below(4)
        body = encoder.encode(
          decoder.decode(body).replace(/"(text|delta|arguments|partial_json|input|name|id|content|code|phase|stop_reason)": ?"[^"\\]*"/g, (member, key: string) =>
            r.chance(rare) ? `"${key}":"${value}"` : member,
          ),
        )
      }
      streams.set(op.id, { at: 0, body })
      return answer(op, reply.status, reply.status === 200 ? '' : r.pick(['', 'retry-after: 2\n', 'retry-after-ms: 50\n', 'x-should-retry: false\n', 'x-should-retry: true\nretry-after: 1\n']))
    }
    if (kind === 'read') {
      const stream = streams.get(op.stream)
      if (!stream) return answer(op, 0, '')
      if (r.chance(300)) return answer(op, 1 + r.below(2), 'ConnectionResetByPeer')
      const most = Math.min(op.limit, stream.body.length - stream.at, whole ? Infinity : 1 + r.below(r.pick([4, 200, 4000])))
      const piece = stream.body.slice(stream.at, stream.at + most)
      stream.at += most
      return answer(op, 0, piece)
    }
    if (kind === 'tool') {
      if (op.flags === 2) return answer(op, r.below(2), r.pick(['"Script completed"', '[{"type":"input_text","text":"Script running with cell ID 1\\n"}]', 'plain']))
      const envelope = '{"content":[{"type":"text","text":"found"}],"isError":false}'
      return answer(op, r.chance(5) ? 1 : 0, r.pick(['ok', '', 'a\n"b"\t', envelope, '{"x":1}', r.text(), 'z'.repeat(5000)]))
    }
    if (kind === 'permit') return answer(op, r.chance(4) ? 1 : 0, r.chance(2) ? 'Not "now"' : '')
    if (kind === 'hold') return answer(op, 0, '')
    if (kind === 'wait') return answer(op, 0, `${(clock += r.below(4000))}`)
    if (kind === 'store') {
      if (refusing || r.chance(400)) {
        refusing = open.some((other) => kinds[other.kind] === 'store')
        return answer(op, 1, 'disk full')
      }
      records.push(op.payload)
      return answer(op, 0, '')
    }
    if (kind === 'cell') {
      const status = r.pick([0, 0, 1, 1, 2])
      const report = status === 2 && r.chance(2)
        ? { error: 'ReferenceError: "x"', wall: '0.1' }
        : {
            calls: status === 0 ? Array.from({ length: 1 + r.below(3) }, (_, id) => ({ id: id + 1 + r.below(50) * 3, tool: r.pick(['exec_command', 'Bash', 'sh.command', 'lookup', 'mcp__docs__search', 'nope']), input: r.pick(['{"cmd":"ls"}', '{"command":"ls"}', '{"name":"x"}', '{}']) })) : [],
            output: Array.from({ length: r.below(3) }, () => ({ text: text() })),
            ...(status === 0 ? {} : { wall: '1.2' }),
          }
      return answer(op, status, JSON.stringify({ ...report, now: (clock += r.below(50)) }))
    }
    if (kind === 'hook') {
      const asked = JSON.parse(decoder.decode(op.payload)) as { hook_event_name: string; tool_input?: unknown }
      const event = asked.hook_event_name
      // Zig ends the turn as out of memory when a hook gives a freeform call an object, and the port fails the call.
      const updatedInput = typeof asked.tool_input === 'string' ? 'text(1)' : { command: 'ls -a', cmd: 'ls -a' }
      const outputs = Array.from({ length: r.below(3) }, () =>
        r.pick([
          {}, { decision: 'block', reason: 'Not "now"' }, { hookSpecificOutput: { additionalContext: 'More.\nHere', hookEventName: event } },
          { hookSpecificOutput: { hookEventName: event, permissionDecision: r.pick(['allow', 'ask', 'deny']), permissionDecisionReason: 'why' } },
          { hookSpecificOutput: { hookEventName: event, permissionDecision: 'allow', updatedInput } },
          { hookSpecificOutput: { hookEventName: event, updatedToolOutput: r.pick(['new', { a: 1 }]) } },
        ] as const),
      )
      const given = event === 'Stop' && !stops ? outputs.filter((output) => !('decision' in output)) : outputs
      return answer(op, r.chance(12) ? 1 : 0, JSON.stringify(given))
    }
    if (kind === 'select_hand') return answer(op, r.pick([0, 0, 2, 1]), r.pick(['/Users/me', '/srv/"x"']))
    throw new Error(`no answer for ${kind}`)
  }

  const whole = r.chance(2)
  /**
   * Stop hooks may block. On a plan, Zig reads the message that such a hook adds as a list of blocks, though its
   * content is a string (`markTail` in src/core/harness/claude.zig), and its wasm build never returns. So a session
   * with this has no plan.
   */
  const stops = r.chance(2)
  const planless = (body: Settings): Settings => (stops ? { ...body, plan: undefined } : body)
  const limits = r.chance(6) ? [65536, r.pick([64, 16384]), 65536, r.pick([2000, 1048576]), r.pick([60_000, 33554432]), r.pick([1, 3, 64]), r.pick([4000, 8388608]), r.pick([1, 2, 16]), r.pick([1, 2, 500])] : undefined
  let given = planless(settings(r, harness))
  /** The later settings that the engine took. A host gives them again after a restart. */
  let changes: (Settings | string)[] = []
  const start = () => {
    oracle.open(limits)
    port.open(limits)
  }
  start()
  try {
    // A host whose settings fail may go on, so a refused command leaves the same settings in both.
    command(given)
    const prompts = 1 + r.below(4)
    for (let turn = 0; turn < 600; turn++) {
      const idle = open.length === 0
      if (idle) compacting = false
      if (idle && sent >= prompts && !r.chance(6)) break
      // A cancel while hooks answer stops a wait that few other commands meet.
      const asking = (open.some((op) => kinds[op.kind] === 'hook') && r.chance(12)) || (compacting && r.chance(6))
      if (idle || asking || r.chance(25)) {
        const between = idle && sent > 0 && sent < prompts && r.chance(2)
        const kind = asking ? 'cancel' : between ? r.pick(['switch', 'switch', 'settings', 'settings', 'compact', 'resume']) : idle && sent < prompts ? 'send' : r.pick(['send', 'send', 'steer', 'cancel', 'replace', 'move', 'compact', 'notice', 'switch', 'settings', 'yield', 'hooks', 'resume'])
        if (kind === 'send') {
          const again = r.chance(10)
          if (!again) sent++
          command({
            type: 'send', request_id: again ? pickId() : `r${sent}`, text: text(), ...(r.chance(4) ? { steer: true } : {}), ...(r.chance(8) ? { hand: 'mac' } : {}),
            ...(r.chance(6) ? { meta: { from: 'x', n: [1, 2.5] } } : {}),
            ...(r.chance(6) ? { attachments: [{ data: 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==', media_type: 'image/png', name: 'a "b".png' }] } : {}),
          })
        } else if (kind === 'replace') command({ type: kind, request_id: pickId(), edit_id: `e${r.below(3)}`, text: text() })
        else if (kind === 'move') command({ type: kind, request_id: pickId(), ...(r.chance(2) ? { before: pickId() } : {}) })
        else if (kind === 'compact') {
          // A cancel before the next poll leaves Zig's compaction running without a turn. A safe build then stops at an
          // assertion (`syncForeign` in src/engine.zig at 1ae7751b), so this host polls first. src/engine/engine_tests.blood holds
          // what the port does there.
          compacting = command({ type: kind, request_id: `c${turn}` }, true) === 0
        }
        else if (kind === 'notice') command({ type: kind, text: 'Task "b1" ended.' })
        else if (kind === 'switch') {
          const to = r.chance(2) ? r.pick(named) : harness
          const model = r.pick(harnesses[to].models)
          const provider = r.chance(3) ? r.pick(['anthropic https://a', 'openai https://b', '']) : undefined
          const status = command({
            type: kind, model, provider, ...(to !== harness || r.chance(6) ? { harness: to } : {}), ...(r.chance(2) ? { context_window_tokens: r.pick([0, 3000, 100_000]) } : {}),
            ...(r.chance(2) ? { price: '1/2/0.1' } : {}), ...(r.chance(3) ? { instructions: 'Other "rules".' } : {}), ...(r.chance(4) ? { skills: '- csv: Reads CSVs.' } : {}),
          })
          // A damaged command may name another harness, which this host then does not know. Its replies fit no reader.
          if (status === 0) {
            harness = to
            given = { ...given, harness, model, ...(provider === undefined ? {} : { provider }) }
          }
        } else if (kind === 'settings') {
          const body = planless(change(r, harness))
          const how = r.below(4)
          const member = r.pick(how === 1 ? malformed : how === 2 ? refused : odd)
          const text = how === 0 || (stops && member.includes('"plan":true')) ? body : withMember(r, body, member)
          if (command(text) === 0) changes.push(text)
        }
        else if (kind === 'hooks') command({ type: kind, hooks: r.pick([[], ['PreToolUse'], ['Stop', 'PostToolUse']]) })
        else if (kind === 'yield') command({ type: kind })
        else if (kind === 'resume') {
          if (!given.journal || !r.chance(2)) continue
          // The process dies. The records it wrote and the store had not answered may be there or not.
          const pending = open.filter((op) => kinds[op.kind] === 'store')
          const durable = [...records, ...pending.slice(0, r.below(pending.length + 1)).map((op) => op.payload)]
          open.length = 0
          streams.clear()
          oracle.close()
          port.close()
          calls.push('crash')
          start()
          refusing = false
          command(r.chance(10) ? planless(settings(r, harness)) : given)
          for (const text of changes) command(text)
          if (durable.length > 0) {
            const entries = durable.map((row) => Buffer.from(row).toString('base64'))
            command({ type: 'resume', crashes: r.below(9), entries: r.chance(30) ? entries.slice(0, -1) : entries, restore_queue: !r.chance(5), seq })
          }
          records = durable
        } else if (kind === 'cancel' && r.chance(2)) command({ type: kind })
        else command({ type: kind, request_id: pickId() })
        continue
      }
      // The host answers stores in their order, and the rest in any.
      const stores = open.filter((op) => kinds[op.kind] === 'store')
      const ready = open.filter((op) => kinds[op.kind] !== 'store' || op === stores[0])
      perform(r.pick(ready))
    }
  } catch (error) {
    if (error instanceof Difference) return error.message
    // A trap leaves a module in no state to go on, so the caller loads both again.
    if (error instanceof WebAssembly.RuntimeError) return `trap seed ${seed} ${harness}\n${calls.slice(-4).map((text) => `  ${text.slice(0, 600)}`).join('\n')}\n${error.stack}`
    throw error
  } finally {
    steps += calls.length
  }
  oracle.close()
  port.close()
  return undefined
}

/**
 * Whether `want` and `got` differ only by the prompt of a summary that Zig took from another harness. After a summary
 * and a switch to the claude or the plain harness, Zig's next local summary still ends with the prompt of the earlier
 * harness (`requestHistory` in src/engine.zig keeps `compact_message`). That is a bug of Zig, and the port sends the
 * claude harness's message. Without that message the two requests must be equal. An earlier request of the session
 * must end with the message that Zig sent, or the message is the generic harness's, which Zig writes before the
 * request and keeps when a cancel comes first.
 *
 * Three things follow from the message and may differ too. The harness moves a system message behind the last user
 * message, which another harness's is not. On a plan, the last message has the cache mark, and `cch` is a digest of
 * the whole request.
 */
function stalePrompt(want: string, got: string | undefined, fetches: readonly string[]): boolean {
  const zig = readRequest(want)
  const port = readRequest(got ?? '')
  if (!zig || !port || zig.rest !== port.rest) return false

  const own = port.messages.lastIndexOf(claudePrompt)
  if (own < 0) return false

  const rest = port.messages.toSpliced(own, 1).join()
  const earlier = (message: string) => message.startsWith(genericPrompt) || fetches.some((line) => readRequest(line)?.messages.at(-1) === message)
  return zig.messages.some((message, i) => message !== claudePrompt && zig.messages.toSpliced(i, 1).join() === rest && earlier(message))
}

/**
 * Zig reports a refusal whose status and body need more than 256 bytes as its format, `HTTP {d}: {s}`, and loses both.
 * The port reports them. Everything around the text is the same.
 */
function lostText(want: string, got: string | undefined): boolean {
  const format = 'HTTP {d}: {s}'
  const at = want.indexOf(format)
  if (at < 0 || !got) return false

  const after = want.slice(at + format.length)
  if (!got.startsWith(want.slice(0, at)) || !got.endsWith(after)) return false

  const text = got.slice(at, got.length - after.length)
  return text.length > 200 && /^HTTP \d{3}: /.test(text)
}

/** The messages of a request, and the rest of it without its digest. None for a request that is no JSON. */
function readRequest(line: string): { messages: readonly string[]; rest: string } | undefined {
  const at = line.indexOf('\n\n{')
  if (at < 0) return undefined
  try {
    const { input, messages = input, ...rest } = JSON.parse(line.slice(at + 2).replace(/ cch=[0-9a-f]{5};/, ' cch=;')) as { input?: readonly unknown[]; messages?: readonly unknown[] }
    return { messages: (messages ?? []).map(readMessage), rest: line.slice(0, at) + JSON.stringify(rest) }
  } catch {
    return undefined
  }
}

/** A message as JSON without its cache mark and with its members in order, which a plan changes. */
function readMessage(message: unknown): string {
  return JSON.stringify(message, (key, value: unknown) => {
    if (key === 'cache_control') return undefined
    return typeof value === 'object' && value !== null && !Array.isArray(value) ? Object.fromEntries(Object.entries(value).sort()) : value
  })
}
/** How the generic harness's message begins, which then names the turns (src/summary.zig). */
const genericPrompt = '{"content":"You write compaction notes on an AI coding assistant\'s work with a user. '
const claudePrompt = readMessage({
  role: 'user',
  content: [{ type: 'text', text: fs.readFileSync(path.join(import.meta.dirname, '../../src/core/harness/claude/compact.md'), 'utf8') }],
})

let stale = 0
let steps = 0
class Difference extends Error {
  override name = 'Engine.Difference'
}

/** Both lines from a little before the first byte that differs. */
function around(want = '(nothing)', got = '(nothing)') {
  let at = 0
  while (at < want.length && want[at] === got[at]) at++
  const from = Math.max(0, at - 200)
  return [`- ${want.slice(0, 40)} … ${want.slice(from, at + 300)}`, `+ ${got.slice(0, 40)} … ${got.slice(from, at + 300)}`]
}

const [oracleFile, portFile, count = '100', first = '1', only = 'claude,claude,codex,codex,generic,gemini,grok,plain'] = process.argv.slice(2)
if (!oracleFile || !portFile) throw new Error('usage: node tools/differential/engine.ts ORACLE PORT SESSIONS [SEED] [HARNESS,...]')
let machines = [load(oracleFile), load(portFile)] as const
let failed = 0
const named = only.split(',') as Harness[]
for (let seed = Number(first); seed < Number(first) + Number(count); seed++) {
  const difference = session(seed, ...machines)
  if (!difference) continue
  console.log(difference)
  if (++failed >= 10) break
  machines = [load(oracleFile), load(portFile)]
}
console.log(`${count} sessions, ${steps} calls, ${failed} differ, ${stale} stale prompts of Zig`)
process.exit(failed > 0 ? 1 : 0)
