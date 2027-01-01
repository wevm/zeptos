/**
 * Calls of the brain's hand frames, `zh_*`: the requests it writes, frames of each type, whole and
 * damaged, and whole `run_on_hand` calls, whose replies follow the step that the oracle asked for.
 * @module
 */
import type * as Module from './internal/Module.ts'
import type * as Random from './internal/Random.ts'

export const extra = 'extra'
export const fields = ['kind', 'error', 'value']
export const prefix = 'zh'

const encoder = new TextEncoder()
const harnesses = ['claude', 'codex', 'gemini', 'generic', 'grok', ''] as const
const models = [
  'gpt-6.3-astra', 'gpt-6.2-sol', 'sol', 'gpt-6.1-sol', 'gpt-6.1-terra', 'terra', 'gpt-6-luna', 'luna',
  'gpt-6.2-astra', 'astra', 'gpt-6-astra', '@cf/zai-org/glm-5.3', 'glm-5.3', 'glm53', 'kimi-k3', 'kimi',
  'mimo-v2.6-pro', 'mimo', 'deepseek-flash', 'deepseek-v4-pro', 'gpt-daybreak-blue-latest', 'daybreak-blue',
  'custom-gpt', 'claude-opus-5-5', 'gpt-6', '',
] as const
const flags = [
  'resumable', 'tool_selection', 'cancels_calls', 'caches_local_tools', 'job_notices', 'tools_only', 'compact',
  'output_prefix', 'answers', 'asks', 'shared_images', 'fresh', 'asked',
] as const

type Entry = readonly [name: string, value: string]

export function* calls(random: Random.Random): Generator<Module.Call, void, Module.Answer> {
  const bytes = (text: string) => {
    const value = encoder.encode(text)
    return random.chance(8) ? random.damage(value) : value
  }
  const text = (value: string) => encoder.encode(value)
  const quoted = () => random.quote(random.text())
  const id = () => random.pick([0, 1, 7, 2 ** 32, 2 ** 52])
  const number = () =>
    random.chance(12) ? random.json(0) : random.pick(['0', '1', '7', '4294967296', '4503599627370496', '18446744073709551615'])
  const word = (bound = 1) => random.chance(40) ? 'x\u0001'.repeat(random.below(400 * bound)) : random.chance(2) ? 'session-1' : random.text()

  /** An object whose members may be missing, repeated, moved or of another kind. */
  const object = (entries: readonly Entry[]) => {
    const list = entries.flatMap(([name, value]): Entry[] => {
      if (random.chance(40)) return []
      if (random.chance(40)) return [[name, random.json(1)]]
      if (random.chance(80)) return [[name, value], [name, value]]
      return [[name, value]]
    })
    if (random.chance(4)) list.splice(random.below(list.length + 1), 0, [random.pick(['x', 'note', '']), random.json(2)])
    if (random.chance(4)) list.reverse()
    const space = random.chance(5) ? ' ' : ''
    return `{${list.map(([name, value]) => `${random.chance(9) ? random.quote(name) : JSON.stringify(name)}${space}:${value}`).join(`,${space}`)}}`
  }
  const some = (): Entry[] =>
    Array.from({ length: random.below(3) }, () => [random.pick(flags), random.pick(['true', 'false'])] as const)
  const output = () =>
    object([
      ...(random.chance(3) ? [] : [['output', random.pick([quoted(), quoted(), `[{"type":"input_text","text":${quoted()}}]`])] as const]),
      ...(random.chance(3) ? [['output_prefix', quoted()] as const] : []),
      ['success', random.pick(['true', 'true', 'false'])],
      ...(random.chance(2) ? [['structured_result', random.pick([object([['output', quoted()], ['exit_code', '0']]), random.json(1)])] as const] : []),
      ['metadata', random.json(1)],
    ])
  const answer = () =>
    random.chance(5) ? object([['Err', quoted()]]) : random.chance(12) ? object([['Ok', random.json(1)], ['Err', random.pick(['null', quoted()])]]) : object([['Ok', random.chance(4) ? random.json(2) : output()]])
  const frame = (wanted: string) => {
    const kind = random.chance(4) ? random.pick(['request', 'update', 'callback', 'callback_cancel', 'detached_update', 'detached_complete', 'callback_result', 'ack', 'resume', 'move', 'hello']) : wanted
    const own = ((): Entry[] => {
      if (kind === 'catalog')
        return [
          ['definitions', `[${Array.from({ length: random.below(4) }, () => random.json(1)).join(',')}]`],
          ['name', random.pick([quoted(), 'null'])], ['workspace', random.pick([quoted(), 'null'])],
          ['runtime_id', quoted()], ['max_frame_bytes', number()], ['environment', random.json(1)],
          ['capabilities', random.json(1)], ['version', quoted()], ['host', random.json(1)],
        ]
      if (kind === 'reply' || kind === 'callback_result') return [['id', random.chance(8) ? number() : '7'], ['result', answer()]]
      if (kind === 'request') return [['id', number()], ['operation', random.json(2)], ['max_frame_bytes', number()]]
      if (kind === 'update') return [['id', number()], ['update', random.json(1)]]
      if (kind === 'callback')
        return [
          ['id', number()], ['name', quoted()], ['input', random.json(1)], ['context', random.json(1)],
          ['freeform', random.pick(['true', 'false', 'null'])], ['hand', random.pick([quoted(), 'null'])],
        ]
      if (kind === 'callback_cancel') return [['id', number()]]
      if (kind.startsWith('detached')) return [['session_id', quoted()], ['origin_call_id', quoted()], ['update', random.json(1)]]
      if (kind === 'ack') return [['ids', `[${Array.from({ length: random.below(3) }, number).join(',')}]`]]
      if (kind === 'resume') return [['pending', `[${Array.from({ length: random.below(3) }, number).join(',')}]`]]
      return []
    })()
    return object([['type', JSON.stringify(kind)], ...own, ...some()])
  }
  const context = () => [BigInt(id()), random.chance(30) ? 4 : random.below(4), text(random.pick(harnesses)), text(random.pick(models)), text(word()), text(random.text()), random.pick([0, 1, 42, 4294967295]), text(random.text())] as const

  while (true) {
    const kind = random.below(14)
    if (kind === 0)
      yield { name: 'call', returns: 'result', values: [...context(), text(random.pick(['Bash', 'exec_command', random.text()])), text(random.json(2))] }
    else if (kind === 1)
      yield {
        name: 'cell',
        returns: 'result',
        values: [...context(), text(random.pick(['exec', 'wait', 'wait', random.text()])), text(random.json(2)), text(random.pick(['', 'lookup', `lookup\n${random.text()}`, '\n', random.text()]))],
      }
    else if (kind === 2) yield { name: 'callback_result', returns: 'result', values: [BigInt(id()), random.below(3), text(random.text())] }
    else if (kind === 3)
      yield {
        name: 'cell_step',
        returns: 'result',
        values: [BigInt(id()), random.below(5), text(word()), BigInt(id()), BigInt(id()), BigInt(id()), random.damage(text(random.text().repeat(random.below(9)))), random.below(2), BigInt(id()), BigInt(id())],
      }
    else if (kind === 4) yield { name: 'cell_read', returns: 'result', values: [BigInt(id()), random.below(5), text(word(2)), BigInt(id()), BigInt(id()), BigInt(id())] }
    else if (kind === 5) yield { name: 'cell_drop', returns: 'result', values: [BigInt(id()), text(word(2)), BigInt(id()), BigInt(id())] }
    else if (kind === 6) yield { name: 'cancel_turn', returns: 'result', values: [BigInt(id()), random.below(5), text(word(2))] }
    else if (kind === 7 || kind === 8) yield { name: 'catalog', returns: 'result', values: [bytes(frame('catalog'))] }
    else if (kind < 12) yield { name: random.pick(['reply', 'cell_reply', 'value']), returns: 'result', values: [bytes(frame('reply')), 7n] }
    else if (kind === 12) {
      // A host describes at least one hand, each with a text.
      const hand = () => object([['id', quoted()], ['description', random.quote(`d${random.text()}`)]])
      const list = bytes(`[${Array.from({ length: 1 + random.below(3) }, hand).join(',')}]`)
      if (/^\s*\[\s*\]\s*$/.test(new TextDecoder().decode(list)) || /"description"\s*:\s*""/.test(new TextDecoder().decode(list))) continue
      yield { name: 'offload_tool', returns: 'result', values: [list] }
    } else yield* offload(random, { object, quoted })
  }
}

/** One `run_on_hand` call, from its input to its end or to a reply that the host drops. */
function* offload(
  random: Random.Random,
  options: { object: (entries: readonly Entry[]) => string; quoted: () => string },
): Generator<Module.Call, void, Module.Answer> {
  const { object, quoted } = options
  const text = (value: string) => encoder.encode(value)
  const handle = { handle: 'call' }
  const command = random.chance(30) ? JSON.stringify('x'.repeat(65530 + random.below(12))) : random.chance(9) ? '""' : quoted()
  const input = object([['command', command], ['hand', random.pick(['"gpu"', '"gpu"', '"h1"', quoted()])]])
  yield { name: 'offload_open', returns: { handle: 'call' }, values: [text(input), text('h1'), BigInt(random.below(2 ** 32)) << BigInt(random.below(32))] }

  const named = (yield { name: 'offload_hand', returns: 'result', values: [handle] }).shown
  // A host reaches only a hand that has a name.
  const reached = named.startsWith('kind=0 error=0') && !named.endsWith('value=0 ') && !random.chance(9)
  let step = (yield { name: 'offload_start', returns: 'result', values: [handle, reached ? 1 : 0, text(`/here/${random.text()}`), text(random.text())] }).shown

  const hex = (size: number) => Array.from({ length: size }, () => random.pick(['0', 'a', 'F', '9'])).join('')
  const object_id = () => random.chance(30) ? hex(random.below(66)) : random.chance(40) ? `${hex(39)}g` : hex(random.pick([40, 40, 64]))
  const count = (large: number) => random.chance(20) ? random.pick(['-1', '+5', '1_0', '_1', '1_', '-0', 'x', '', '4294967296', '18446744073709551616']) : random.pick(['0', '0', '12', '393216', '393217', `${large}`])
  const base64 = (size: number) => {
    const raw = Array.from({ length: random.below(size) }, () => random.pick([0x61, 0x0a, 0x80, 0xc3, 0xa9, 0xff, 0x62, 0x62]))
    const encoded = Buffer.from(random.chance(2) ? raw.map((c) => (c < 128 ? c : 0x63)) : raw).toString('base64')
    return random.chance(20) ? new TextDecoder('latin1').decode(random.damage(text(encoded))) : encoded
  }
  while (/^kind=[12] /.test(step)) {
    const name = /"zeptos","([a-z]+)"/.exec(step)?.[1]
    const reply = (() => {
      if (random.chance(25)) return `error ${random.text()}\n`
      if (random.chance(40)) return random.pick(['', 'ok', 'okay', 'error', 'no\n', ' ok\n'])
      const gap = random.chance(20) ? '  ' : ' '
      if (name === 'snapshot') return `ok${gap}${object_id()}\n-\n${`${hex(40)}\n`.repeat(random.below(4))}`
      if (name === 'have') return `ok${gap}${object_id()}\n`
      if (name === 'pack') return `ok${gap}${object_id()} ${count(900_000)}\n${base64(30)}`
      if (name === 'get') return `ok\n${base64(30)}`
      if (name === 'put') return 'ok\n'
      if (name === 'run')
        return `ok${gap}${count(3)} ${count(40_000)} ${object_id()} ${count(random.pick([900_000, 67_108_864, 67_108_865]))}\n${base64(40)}${random.chance(9) ? '' : '\n'}${base64(30)}`
      return `ok\n${random.pick(['', '\nFiles the command changed, now changed here too:\nM\ta\n', random.text()])}`
    })()
    const status = random.chance(30) ? random.pick(['1', '127', '4294967296', 'null']) : '0'
    const body = object([['status', status], ['stdout', random.quote(reply)], ['stderr', quoted()]])
    step = (yield { name: 'offload_next', returns: 'result', values: [handle, random.chance(40) ? 1 : 0, random.chance(40) ? random.damage(text(body)) : text(body)] }).shown
  }
  yield { name: 'offload_close', returns: 'nothing', values: [handle] }
}
