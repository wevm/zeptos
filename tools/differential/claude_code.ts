/**
 * Calls of the Claude Code bridge, `zk_*`: whole sessions on one bridge, where the engine's requests go on
 * with the conversation that the process holds, change it or drop it, and the process streams replies,
 * asks for tools, answers `initialize`, fails, exits and is closed in any order. Both sides send damaged
 * lines too.
 * @module
 */
import type * as Module from './internal/Module.ts'
import type * as Random from './internal/Random.ts'

export const fields = []
export const prefix = 'zk'

const encoder = new TextEncoder()
const bridge = { handle: 'bridge' } as const

/** A content block of the conversation, as JSON. */
type Block = string

/** A message of the conversation, whose content is a text or blocks. */
type Message = { content: readonly Block[] | string; role: 'assistant' | 'system' | 'user' }

export function* calls(random: Random.Random): Generator<Module.Call, void, Module.Answer> {
  const quote = random.quote
  const word = () => (random.chance(12) ? '' : random.chance(300) ? 'long "text"\b\f '.repeat(400) : random.text() + random.pick(['', 'ok', 'é']))
  const number = () => {
    const digits = `${random.below(2 ** 32)}`.slice(0, 1 + random.below(10))
    const whole = random.chance(2) ? digits.replace(/^0+(?=.)/, '') : '0'
    const point = random.chance(3) ? '' : `.${random.chance(3) ? '000' : ''}${random.below(2 ** 32)}${random.chance(2) ? random.below(2 ** 32) : ''}`
    const power = random.chance(2) ? '' : `${random.pick(['e', 'E'])}${random.pick(['', '+', '-'])}${random.below(random.chance(3) ? 400 : 25)}`
    // Below a power of two the floats are nearer to each other, which decides its last digit.
    if (random.chance(20)) return `${2 ** (random.below(2000) - 1000)}`
    return random.chance(12)
      ? random.pick(['-0', '-0.0', '1e23', '5e-324', '2.2250738585072014e-308', '1.7976931348623157e308', '1e400', '-1e999', '1e-400', '9007199254740993.0', '9.5367431640625e-7', '4.35', '0.1', '100.0', '1E2', '4611686018427387904.0', '4611686018427387903.5', '9223372036854775808', '123456789012345678901234567890', '4503599627370496.5', '8.41e21', '2e-1'])
      : `${random.chance(3) ? '-' : ''}${whole}${point}${power}`
  }
  /** Any JSON value, with more numbers than `random.json` makes. */
  const any = (depth = 2): string =>
    random.chance(3) ? number() : random.chance(4) ? `{ "n" : ${number()} , ${quote(random.text() + 'k')}:[ ${number()} ,[], {} ]}` : random.json(depth)
  const object = (members: readonly (readonly [string, string])[]) => {
    const all = [...members]
    if (random.chance(9)) all.splice(random.below(all.length + 1), 0, [random.text() + '+', any(1)])
    if (random.chance(150) && all.length > 0) all.push(random.pick(all))
    if (random.chance(80)) all.splice(random.below(all.length + 1), 1)
    return `{${all.map(([name, value]) => `${random.chance(40) ? quote(name) : JSON.stringify(name)}:${random.chance(120) ? any(1) : value}`).join(random.chance(9) ? ' , ' : ',')}}`
  }
  const bytes = (text: string) => {
    const value = encoder.encode(text)
    return random.chance(60) ? random.damage(value) : value
  }
  // A tool result's opening tag holds 256 bytes at most, which the longer ids reach with and without an error.
  const id = () => (random.chance(25) ? 'x'.repeat(random.pick([223, 224, 225, 236, 237, 238])) : random.pick(['t1', 't2', 't3', 't4', 't"é', '\b\f']))
  const source = () => object([['type', '"base64"'], ['media_type', quote('image/gif')], ...(random.chance(3) ? [['url', quote('http://x')] as const] : [['data', quote(word())] as const])])
  const block = (depth = 1): Block => {
    const kind = random.below(13)
    if (kind < 4) return object([['type', '"text"'], ['text', quote(word())]])
    if (kind < 6) return object([['type', '"tool_use"'], ['id', quote(id())], ['name', quote('Bash')], ['input', random.chance(40) ? `[${Array.from({ length: 1500 }, number).join(',')}]` : any()]])
    if (kind < 10)
      return object([
        ['type', '"tool_result"'],
        ['tool_use_id', quote(id())],
        ...(random.chance(6) ? [] : [['content', depth > 0 && random.chance(2) ? blocks(depth - 1) : quote(word())] as const]),
        ...(random.chance(2) ? [['is_error', random.pick(['true', 'false'])] as const] : []),
      ])
    if (kind === 10) return object([['type', random.pick(['"image"', '"document"'])], ['source', source()], ...(random.chance(2) ? [['cache_control', '{"type":"ephemeral"}'] as const] : [])])
    if (kind === 11) return object([['type', '"thinking"'], ['thinking', quote(word())]])
    return any()
  }
  const blocks = (depth = 1) => `[${Array.from({ length: random.below(4) }, () => block(depth)).join(',')}]`
  const list = () => Array.from({ length: random.below(4) }, () => block())
  const write = (m: Message) =>
    object([['role', JSON.stringify(m.role)], ['content', typeof m.content === 'string' ? JSON.stringify(m.content) : `[${m.content.join(',')}]`]])
  const message = (role: Message['role']): Message => ({ content: random.chance(2) ? word() : list(), role })
  const uuid = () => Array.from({ length: 36 }, () => random.pick(['0', 'a', 'f', '9', '-'])).join('')

  yield { name: 'constants', returns: 'result', values: [] }
  while (true) {
    if (random.chance(20)) yield { name: 'line', returns: 'result', values: [0, encoder.encode('{}')] }
    yield { name: 'new', returns: bridge, values: [] }

    const settings = {
      effort: random.chance(3) ? undefined : random.pick(['low', 'high']),
      system: random.chance(4) ? undefined : random.chance(2) ? quote(word()) : blocks(0),
      tools: random.chance(4)
        ? undefined
        : Array.from({ length: random.below(4) }, () => object([['name', quote(random.pick(['Bash', 'Read', 'é']))], ...(random.chance(3) ? [] : [['description', quote(word())] as const]), ...(random.chance(5) ? [] : [['input_schema', any(3)] as const])])),
    }
    let history: Message[] = []
    // The ids of the user message, of the process's `initialize`, and of the calls the process waits on.
    let sent = uuid()
    let initialize = 1
    let open = false
    let waiting: string[] = []

    const line = function* (text: string): Generator<Module.Call, void, Module.Answer> {
      const { shown: result } = yield { name: 'line', returns: 'result', values: [bridge, bytes(random.chance(15) ? ` ${text}\r\n` : text)] }
      if (/^\{"event":"(end|failed)"/.test(result)) open = false
    }
    const request = function* (): Generator<Module.Call, void, Module.Answer> {
      // Most requests go on with the conversation. Some repeat it, change it, or start another one.
      const news: Message[] = []
      if (waiting.length > 0 && !random.chance(6)) {
        const results = waiting.filter(() => !random.chance(8)).map((call) => object([['type', '"tool_result"'], ...(random.chance(30) ? [] : [['tool_use_id', JSON.stringify(call)] as const]), ['content', random.chance(3) ? blocks(0) : quote(word())], ...(random.chance(4) ? [['is_error', 'true'] as const] : [])]))
        news.push({ content: random.chance(5) ? [...results, ...list()] : results, role: 'user' })
        waiting = []
      }
      if (news.length === 0 || random.chance(5)) for (let left = random.below(3) + (random.chance(8) ? 0 : 1); left > 0; left--) news.push(message(random.chance(6) ? 'assistant' : random.chance(7) ? 'system' : 'user'))
      if (news.length > 0 && !random.chance(25)) news.push(...(news.at(-1)?.role === 'user' ? [] : [message('user')]))
      if (random.chance(15)) history = history.slice(random.below(history.length + 1))
      if (random.chance(30)) settings.system = quote(word())
      const messages = [...history, ...news]
      const fresh = uuid() + uuid()
      const body = object([
        ['model', random.chance(40) ? '"m2"' : '"claude-opus-5-5"'],
        ...(settings.effort ? [['output_config', `{"effort":"${settings.effort}"}`] as const] : []),
        ...(settings.system ? [['system', settings.system] as const] : []),
        ...(settings.tools ? [['tools', `[${settings.tools.join(',')}]`] as const] : []),
        ['messages', `[${messages.map(write).join(',')}]`],
      ])
      const { shown: result } = yield { name: 'request', returns: 'result', values: [bridge, bytes(body), { bytes: encoder.encode(fresh) }] }
      // Zig leaves a response open whose request fails without a plan, which a host throws on.
      if (result === 'none') return
      if (result.includes('"failure":null')) {
        history = messages
        sent = fresh.slice(36)
        open = true
      }
      const started = /"request_id":"zc-(\d+)","request":\{"subtype":"initialize"/.exec(result)
      if (started) {
        initialize = Number(started[1])
        if (!random.chance(8)) yield* answer()
      }
    }
    const answer = function* (): Generator<Module.Call, void, Module.Answer> {
      const account = random.chance(9) ? random.pick(['null', '{}', '{"tokenSource":"none"}', '{"tokenSource":"none","apiKeySource":"env"}', '{"apiKeySource":null,"tokenSource":"none"}', '7']) : '{"tokenSource":"claude.ai","email":"a@b.c"}'
      const version = random.chance(6) ? random.pick(['2.1.301', '2.1.302', '2.0.999', '3.0.0', '1.9.400', '2.1', 'x', '2.1.302-beta', ' 2..1_0.3+4', '2.1._3', '2.1.99999999999', '+2.1.400', '2.1.300 (Claude Code)']) : '2.1.337 (Claude Code)'
      yield* line(
        object([
          ['type', '"control_response"'],
          ['response', object([['subtype', random.chance(25) ? '"error"' : '"success"'], ['request_id', `"zc-${random.chance(20) ? random.below(4) : initialize}"`], ['error', quote('no "start"')], ['response', object([['claude_code_version', JSON.stringify(version)], ['account', account]])]])],
        ]),
      )
    }
    const event = (value: string) => object([['type', '"stream_event"'], ['event', value], ['parent_tool_use_id', random.chance(60) ? '"p"' : 'null'], ['session_id', '"s"']])
    const call = (use: string) =>
      object([
        ['type', '"control_request"'],
        ['request_id', quote(`q-${random.below(6)}`)],
        ['request', object([['subtype', '"mcp_message"'], ['server_name', '"zeptos"'], ['message', object([['method', '"tools/call"'], ['jsonrpc', '"2.0"'], ['id', random.chance(12) ? number() : `${random.below(99)}`], ['params', object([['name', '"Bash"'], ['_meta', object([['claudecode/toolUseId', JSON.stringify(use)]])]])]])]])],
      ])
    const reply = function* (): Generator<Module.Call, void, Module.Answer> {
      const content: Block[] = []
      const uses: string[] = []
      yield* line(event(object([['type', '"message_start"'], ['message', object([['id', '"m"'], ['usage', `{"input_tokens":${number()}}`]])]])))
      for (let i = 0, count = random.below(4); i < count; i++) {
        const index = ['index', `${i}`] as const
        const tool = random.chance(2)
        const first = random.chance(4) ? word() : ''
        const use = tool ? `t${random.below(5)}` : ''
        const start = tool
          ? object([['type', '"tool_use"'], ['id', JSON.stringify(use)], ['name', JSON.stringify(random.chance(9) ? 'mcp__other__x' : 'mcp__zeptos__Bash')], ['input', '{}']])
          : random.chance(6) ? '{"type":"thinking","thinking":""}' : `{"type":"text","text":${JSON.stringify(first)}}`
        yield* line(event(object([['type', '"content_block_start"'], index, ['content_block', start]])))
        let text = start.startsWith('{"type":"text"') ? first : ''
        for (let left = random.below(4); left > 0; left--) {
          const piece = word()
          if (!tool && start.startsWith('{"type":"text"')) text += piece
          yield* line(event(object([['type', '"content_block_delta"'], index, ['delta', tool ? object([['type', '"input_json_delta"'], ['partial_json', quote(piece)]]) : `{"type":"${start.includes('thinking') ? 'thinking_delta' : 'text_delta'}","text":${quote(piece)}}`]])))
        }
        // Some calls arrive before the model's message ends.
        if (tool && random.chance(5)) yield* line(call(use))
        else if (tool) uses.push(use)
        if (tool) content.push(`{"type":"tool_use","id":${JSON.stringify(use)},"name":"Bash","input":{"a":${number()}}}`)
        else if (text) content.push(`{"type":"text","text":${JSON.stringify(text)}}`)
        if (tool) waiting.push(use)
        yield* line(event(object([['type', '"content_block_stop"'], index])))
        if (random.chance(60)) return
      }
      yield* line(event(object([['type', '"message_delta"'], ['delta', object([['stop_reason', uses.length > 0 ? '"tool_use"' : '"end_turn"']])], ['usage', `{"output_tokens":${number()}}`]])))
      yield* line(event('{"type":"message_stop"}'))
      history.push({ content, role: 'assistant' })
      if (!random.chance(4)) yield { name: 'close', returns: 'result', values: [bridge] }
      for (const use of uses) if (!random.chance(8)) yield* line(call(use))
      if (uses.length === 0 && !random.chance(6)) yield* line(ended())
    }
    const ended = () =>
      object([
        ['type', '"result"'],
        ['subtype', '"success"'],
        ...(random.chance(3) ? [['is_error', random.pick(['true', 'false'])] as const] : []),
        ...(random.chance(3) ? [['api_error_status', random.chance(3) ? number() : random.pick(['529', '400', '200', '700', '404', '413', '402', '403', '429', '401', 'null', '5.005e2'])] as const] : []),
        ...(random.chance(3) ? [] : [['result', quote(word())] as const]),
        ...(random.chance(3) ? [] : [['user_message_uuid', JSON.stringify(random.chance(6) ? uuid() : sent)] as const]),
        ...(random.chance(3) ? [['user_message_uuids', random.chance(9) ? '"x"' : `[7,${JSON.stringify(random.chance(4) ? uuid() : sent)}]`] as const] : []),
      ])
    const other = () =>
      random.pick([
        () => object([['type', '"control_cancel_request"'], ['request_id', quote(`q-${random.below(6)}`)]]),
        () => object([['type', '"rate_limit_event"'], ['rate_limit_info', object([['status', random.pick(['"allowed"', '"rejected"', '"allowed_warning"'])], ['resetsAt', random.chance(3) ? number() : '1799999999']])]]),
        () => object([['type', '"assistant"'], ...(random.chance(4) ? [] : [['is_api_error_message', 'true'] as const]), ['api_error_status', random.pick(['529', 'null', '400', '1e2'])], ['message', object([['content', random.chance(2) ? quote(word()) : blocks(0)]])]]),
        () => object([['type', '"control_request"'], ['request_id', quote('q')], ['request', object([['subtype', random.pick(['"can_use_tool"', '"hook_callback"', '"other"'])], ['tool_name', random.pick(['"mcp__zeptos__Bash"', '"Bash"'])], ['input', any()]])]]),
        () => object([['type', '"control_request"'], ['request_id', quote('q')], ['request', object([['subtype', '"mcp_message"'], ['message', object([['method', random.pick(['"initialize"', '"tools/list"', '"ping"', '"notifications/initialized"', '"x"'])], ...(random.chance(3) ? [] : [['id', random.chance(4) ? number() : '3'] as const])])]])]]),
        () => event(random.chance(2) ? '{"type":"ping"}' : object([['type', quote(word())], ['x', any()]])),
        () => ended(),
        () => call(random.chance(9) ? '' : `t${random.below(5)}`),
        () => any(3),
      ])()

    for (let left = 4 + random.below(30); left > 0; left--) {
      const kind = random.below(20)
      // A host sends no request while a response is open.
      if (!open && kind < 12) yield* request()
      else if (open && random.chance(12)) {
        // The host drops a turn and sends the next one, and the end of the dropped turn arrives after that.
        const dropped = sent
        yield { name: 'close', returns: 'result', values: [bridge] }
        open = false
        yield* request()
        yield* line(object([['type', '"result"'], ['subtype', '"success"'], ['user_message_uuid', JSON.stringify(dropped)]]))
      } else if (open && kind < 11) yield* reply()
      else if (kind < 16) yield* line(other())
      else if (kind === 16) {
        yield { name: 'close', returns: 'result', values: [bridge] }
        open = false
      } else if (kind === 17 && random.chance(3)) {
        const { shown: result } = yield { name: 'exited', returns: 'result', values: [bridge] }
        if (/^\{"event":"(end|failed)"/.test(result)) open = false
        waiting = []
      } else if (kind === 18) yield* answer()
      else if (!open) yield { name: 'close', returns: 'result', values: [bridge] }
      // A response that ended stays open to the bridge until the host closes it.
      if (!open) yield { name: 'close', returns: 'result', values: [bridge] }
    }
    yield { name: 'delete', returns: 'nothing', values: [bridge] }

    const account = object([['email', random.chance(4) ? 'null' : quote('a@b')], ['tokenSource', random.pick(['"none"', '"x"', 'null'])], ...(random.chance(3) ? [['apiKeySource', '"env"'] as const] : []), ['subscriptionType', quote(word())]])
    yield {
      name: 'probe',
      returns: 'result',
      values: [bytes(object([['type', '"control_response"'], ['response', object([['request_id', random.chance(9) ? '"zc-1"' : '"zc-probe"'], ['response', object([['claude_code_version', quote(word())], ['account', account]])]])]]) + random.pick(['', '\r\n']))],
    }
  }
}
