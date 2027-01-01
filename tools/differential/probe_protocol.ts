/**
 * Calls of the provider protocols, `zp_*`: every recorded reply of `tests/fixtures` whole, in two parts
 * split at each byte, cut and damaged, replies made of generated events, and the request writers.
 * @module
 */
import * as Fs from 'node:fs'
import * as Path from 'node:path'

import type * as Module from './internal/Module.ts'
import type * as Random from './internal/Random.ts'

export const fields = []
export const prefix = 'zp'

const encoder = new TextEncoder()

/** The protocols in the order of their numbers. */
type Protocol = 0 | 1 | 2 | 3
const [messages, responses, chat, interactions] = [0, 1, 2, 3] as const

/** One recorded reply. */
type Recorded = { body: Uint8Array; protocol: Protocol }

function protocolOf(body: string): Protocol | undefined {
  if (!body.includes('data:')) return undefined
  if (/"type":\s*"(message_start|content_block)/.test(body)) return messages
  if (/"(type)":\s*"response\./.test(body)) return responses
  if (/"event_type"/.test(body)) return interactions
  return /"choices"|"error"/.test(body) ? chat : undefined
}

/** Every reply below `folder`, each body once. */
export function recorded(folder: string): readonly Recorded[] {
  const bodies = new Set<string>()
  const collect = (value: unknown): void => {
    if (typeof value === 'string') {
      if (value.includes('data:')) bodies.add(value)
    } else if (typeof value === 'object' && value !== null) Object.values(value).forEach(collect)
  }
  for (const entry of Fs.readdirSync(folder, { recursive: true, withFileTypes: true })) {
    if (!entry.isFile()) continue
    const text = Fs.readFileSync(Path.join(entry.parentPath, entry.name), 'utf8')
    if (entry.name.endsWith('.sse')) bodies.add(text)
    if (entry.name.endsWith('.json')) collect(JSON.parse(text))
  }
  return [...bodies].sort().flatMap((text) => {
    const protocol = protocolOf(text)
    return protocol === undefined ? [] : [{ body: encoder.encode(text), protocol }]
  })
}

/** A generated JSON value: an object's members may be left out, repeated, null or of a wrong shape. */
type Shape = string | (() => string)

/** Makes the events of one reply of each protocol, most of them in an order and shape a server sends. */
export function generators(random: Random.Random): readonly (() => string[])[] {
  const texts = ['', 'a', 'answer', 'é\n"', '{"a":', '1}', '{}', '[', '{"path":"x"}'] as const
  const text = () => random.quote(random.chance(3) ? random.text() : random.pick(texts))
  const word = (...words: readonly string[]) => () => random.quote(random.pick(words))
  const number = () => (random.chance(12) ? random.json(0) : `${random.below(3)}`)
  const count = () =>
    random.pick(['0', '1', '7', '10', '12', '40', '-0', '-1', '1.5', '"3"', '9223372036854775807', '9223372036854775808', '18446744073709551615', '18446744073709551616'])

  const made = (shape: Shape) => (typeof shape === 'string' ? shape : shape())
  const list = (most: number, shape: Shape) => () =>
    `[${Array.from({ length: random.below(most + 1) }, () => made(shape)).join(',')}]`
  // One member in `rate` is damaged, so most events stay whole.
  const object = (members: Record<string, Shape>, optional: readonly string[] = [], rate = 40) => () => {
    const written = Object.entries(members).flatMap(([name, shape]) => {
      if (optional.includes(name) && !random.chance(3)) return []
      const fate = random.below(rate * 6)
      if (fate === 0) return []
      if (fate === 1) return [`${JSON.stringify(name)}:null`]
      if (fate === 2) return [`${JSON.stringify(name)}:${random.json(2)}`]
      if (fate === 3) return [`${JSON.stringify(name)}:${made(shape)}`, `${JSON.stringify(name)}:${made(shape)}`]
      if (fate === 4) return [`"extra":${random.json(3)}`, `${JSON.stringify(name)}:${made(shape)}`]
      if (fate === 5) return [` ${random.quote(name)} : ${made(shape)} `]
      return [`${JSON.stringify(name)}:${made(shape)}`]
    })
    if (random.chance(8)) written.sort(() => random.below(3) - 1)
    return `{${written.join(',')}}`
  }

  const usage = object({ input_tokens: count, output_tokens: count, cache_read_input_tokens: count, cache_creation_input_tokens: count }, ['input_tokens', 'cache_read_input_tokens', 'cache_creation_input_tokens'])
  const stop = word('end_turn', 'stop_sequence', 'tool_use', 'max_tokens', 'model_context_window_exceeded', 'refusal', 'pause_turn', 'x', 'a reason that is longer than the bytes kept')
  const block = object(
    { type: word('text', 'tool_use', 'tool_use', 'thinking', 'redacted_thinking', 'compaction', 'web_search_tool_result'), text, id: text, name: text, data: text, content: () => (random.chance(4) ? random.json(2) : text()), signature: text },
  )
  const delta = object(
    { type: word('text_delta', 'text_delta', 'input_json_delta', 'thinking_delta', 'signature_delta', 'citations_delta'), text, thinking: text, signature: text, partial_json: text },
  )
  const failure = object({ type: text, message: text, code: () => (random.chance(4) ? random.json(0) : text()) })
  const messageEvents = () => {
    const events = [object({ type: '"message_start"', message: object({ id: '"m"', usage }) })()]
    let called = false
    for (let left = random.below(5); left > 0; left--) {
      const index = `${random.below(3)}`
      const opened = block()
      called ||= opened.includes('tool_use')
      events.push(object({ type: '"content_block_start"', index, content_block: opened })())
      for (let deltas = random.below(4); deltas > 0; deltas--)
        events.push(
          random.chance(3)
            ? `{"type":"content_block_delta","index":${index},"delta":{"type":"text_delta","text":${text()}}}`
            : object({ type: '"content_block_delta"', index, delta })(),
        )
      if (!random.chance(9)) events.push(object({ type: '"content_block_stop"', index })())
      if (random.chance(5)) events.push('{"type":"ping"}')
      if (random.chance(30)) events.push(object({ type: '"error"', error: failure })())
    }
    const reason = random.chance(3) ? stop : called ? '"tool_use"' : '"end_turn"'
    events.push(object({ type: '"message_delta"', delta: object({ stop_reason: reason }), usage })())
    if (random.chance(9)) events.push(object({ type: '"message_delta"', delta: object({ stop_reason: stop }), usage })())
    events.push('{"type":"message_stop"}')
    return events
  }

  const part = object({ type: word('output_text', 'reasoning_text', 'summary_text'), text }, ['type'])
  const item = (kind: Shape) =>
    object(
      { type: kind, id: text, call_id: text, name: text, namespace: text, arguments: () => (random.chance(9) ? random.json(2) : text()), input: text, encrypted_content: text, content: list(3, part), summary: list(3, part) },
      ['namespace'],
    )
  const itemUsage = object({ input_tokens: count, output_tokens: count, input_tokens_details: object({ cached_tokens: count }) })
  const error = object({ code: text, type: text, message: text }, ['code'], 20)
  const responseEvents = () => {
    const events = ['{"type":"response.created","response":{}}']
    let at = 0
    for (let left = random.below(6); left > 0; left--) {
      const kind = random.pick(['message', 'message', 'function_call', 'function_call', 'custom_tool_call', 'reasoning', 'compaction', 'compaction_summary', 'tool_search_call'])
      const index = random.chance(15) ? '0' : `${at++}`
      const opened = item(random.chance(20) ? text : JSON.stringify(kind))
      events.push(object({ type: '"response.output_item.added"', output_index: index, item: opened })())
      const streamed = { message: 'output_text', function_call: 'function_call_arguments', custom_tool_call: 'custom_tool_call_input' }[kind as string] ?? 'reasoning_summary_text'
      for (let deltas = random.below(4); deltas > 0; deltas--)
        events.push(object({ type: JSON.stringify(`response.${streamed}.delta`), output_index: index, delta: text })())
      if (!random.chance(12)) events.push(object({ type: '"response.output_item.done"', output_index: index, item: opened })())
    }
    // xAI ends the calls inside the message, and the message after them.
    if (random.chance(6)) events.push(object({ type: '"response.output_item.done"', output_index: '0', item: item('"message"') })())
    const end = random.below(8)
    if (end === 0) events.push(object({ type: word('response.failed', 'error'), code: text, message: text, error, response: object({ error }) }, ['code', 'error'], 15)())
    else if (end < 3) events.push(object({ type: '"response.incomplete"', response: object({ incomplete_details: object({ reason: word('max_output_tokens', 'content_filter', 'x') }), usage: itemUsage }) })())
    else events.push(object({ type: '"response.completed"', response: object({ usage: itemUsage }) })())
    return events
  }

  const raw = () => random.pick(['{"google":{"thought_signature":"s"}}', '"sig"', '""', 'null', '[1, 2]', '{ }'])
  const detail = object(
    { type: word('reasoning.text', 'reasoning.text', 'reasoning.summary', ''), id: word('a', 'a', 'b"', ''), format: word('f', ''), index: () => `${random.below(8) === 0 ? 1 : 0}`, text: word('x', '\u0001y', ''), summary: word('s', ''), data: word('d', ''), signature: word('g', '') },
    ['id', 'format', 'summary', 'data', 'signature'],
  )
  const contentPart = object({ type: word('text', 'thinking'), text, thinking: () => random.pick([text, list(3, object({ type: '"text"', text })), raw])() }, ['thinking'])
  const fragment = object(
    { index: number, id: word('c1', 'c1', 'c2', 'c3', ''), type: word('function', 'function', 'function', 'function', ''), function: object({ name: word('read', 'sh', '', 'x y', 'n'.repeat(70)), arguments: text }, ['name']), extra_content: raw, thought_signature: raw },
    ['id', 'type', 'extra_content', 'thought_signature'],
  )
  const chatDelta = object(
    { role: word('assistant', 'assistant', 'assistant', ''), content: () => (random.chance(4) ? list(3, contentPart)() : text()), refusal: word('', '', '', 'no'), reasoning: word('t', 'u', ''), reasoning_content: word('t', 'u', ''), reasoning_details: list(3, detail), tool_calls: list(3, fragment), extra_content: raw, thought_signature: raw, function_call: 'null', audio: 'null' },
    ['role', 'content', 'refusal', 'reasoning', 'reasoning_content', 'reasoning_details', 'tool_calls', 'extra_content', 'thought_signature', 'function_call', 'audio'],
  )
  const details = object({ cached_tokens: count, reasoning_tokens: count })
  const chatUsage = () =>
    random.chance(3)
      ? '{"prompt_tokens":10,"completion_tokens":5,"total_tokens":22,"completion_tokens_details":{"reasoning_tokens":7},"prompt_tokens_details":{"cached_tokens":4}}'
      : object({ prompt_tokens: count, completion_tokens: count, total_tokens: count, prompt_tokens_details: details, completion_tokens_details: details, prompt_cache_hit_tokens: count, cached_tokens: count }, ['prompt_tokens_details', 'completion_tokens_details', 'prompt_cache_hit_tokens', 'cached_tokens'])()
  const finish = word('stop', 'tool_calls', 'length', 'model_length', 'content_filter', 'sensitive')
  const chunk = (inner: Shape, reason: Shape) =>
    object({ id: '"c"', choices: () => `[${object({ index: '0', delta: inner, finish_reason: reason })()}]`, usage: chatUsage }, ['usage'])()
  const chatEvents = () => {
    const events = Array.from({ length: random.below(7) }, () => chunk(chatDelta, 'null'))
    if (random.chance(40)) events.push(object({ error: failure }, [], 15)())
    if (random.chance(60)) events.push(`{"choices":${'['.repeat(62 + random.below(4))}${']'.repeat(60)}}`)
    events.push(chunk(random.chance(6) ? chatDelta : '{}', random.chance(3) ? finish : '"stop"'))
    if (random.chance(3)) events.push(random.chance(6) ? chunk(chatDelta, finish) : `{"choices":[],"usage":${chatUsage()}}`)
    if (!random.chance(15)) events.push('[DONE]')
    return events
  }

  const node = (kind: Shape) =>
    object(
      { type: kind, text, signature: word('', 's', 's', 'other'), id: text, name: text, arguments: () => random.pick(['{}', '{ }', '{"a":1}', 'null', '"x"', text(), text()]), content: list(3, object({ type: '"text"', text })), summary: list(3, object({ type: '"text"', text })) },
      ['signature', 'content', 'summary'],
    )
  const stepUsage = object({ total_input_tokens: count, total_cached_tokens: count, total_output_tokens: count, total_thought_tokens: count }, ['total_cached_tokens'])
  const interactionEvents = () => {
    const events = ['{"event_type":"interaction.created","interaction":{"id":"i"}}']
    let called = false
    for (let index = 0; index < random.below(6); index++) {
      const kind = random.pick(['thought', 'model_output', 'function_call', 'function_call'])
      called ||= kind === 'function_call'
      events.push(object({ event_type: '"step.start"', index: `${index}`, step: node(random.chance(40) ? text : JSON.stringify(kind)) })())
      for (let deltas = random.below(4); deltas > 0; deltas--) {
        const wanted = { thought: 'thought_summary', model_output: 'text', function_call: 'arguments_delta' }[kind]
        const type = random.chance(4) ? word('thought_signature', 'video', 'text') : JSON.stringify(wanted)
        const held = node(type)()
        events.push(
          wanted === 'thought_summary'
            ? object({ event_type: '"step.delta"', index: `${index}`, delta: object({ type, content: object({ type: '"text"', text }), signature: word('s', '') }) })()
            : object({ event_type: '"step.delta"', index: `${index}`, delta: held })(),
        )
      }
      if (!random.chance(30)) events.push(object({ event_type: '"step.stop"', index: `${index}` })())
    }
    if (random.chance(20)) events.push(random.pick(['{"error":{"code":"x","message":"y"}}', '{"event_type":"error"}', ' [DONE] ']))
    const status = random.chance(3) ? word('budget_exceeded', 'cancelled', 'completed', 'failed', 'incomplete', 'requires_action', 'requires_continuation', 'x') : called ? '"requires_action"' : '"completed"'
    events.push(object({ event_type: '"interaction.completed"', interaction: object({ status, usage: stepUsage }) })())
    events.push('[DONE]')
    return events
  }
  return [messageEvents, responseEvents, chatEvents, interactionEvents]
}

/** The events as the body of a stream. */
export const bodyOf = (events: readonly string[]) =>
  encoder.encode(events.map((data) => `data: ${data}\n\n`).join(''))

export function* calls(random: Random.Random): Iterable<Module.Call> {
  const replies = recorded(Path.resolve(import.meta.dirname, '../../tests/fixtures'))
  const made = generators(random)

  // The splits walk through each reply, so enough calls meet every one.
  const splits = replies.map(() => 0)
  const small = replies.flatMap((reply, at) => (reply.body.length < 20_000 ? [at] : []))
  for (const reply of replies)
    yield { name: 'stream', returns: 'result', values: [reply.protocol, 0, 64, 1 << 20, reply.body] }

  while (true) {
    const kind = random.below(16)
    if (kind < 3) {
      const at = random.pick(small)
      const { body, protocol } = replies[at]!
      const split = (splits[at] = (splits[at]! + 1) % (body.length + 1))
      const given = kind === 0 ? body.subarray(0, split) : kind === 1 ? random.damage(body) : body
      yield { name: 'stream', returns: 'result', values: [protocol, split, 64, 1 << 20, given] }
    } else if (kind < 12) {
      const protocol = random.pick([messages, responses, chat, chat, interactions])
      let events = made[protocol]!()
      if (random.chance(12)) events.splice(random.below(events.length), 1)
      if (random.chance(20)) events = [...events, ...events.slice(-2)]
      const body = bodyOf(events)
      const given = random.chance(8) ? random.damage(body) : body
      const calls = random.chance(6) ? random.below(4) : 64
      const bytes = random.chance(6) ? random.below(400) : 1 << 20
      yield { name: 'stream', returns: 'result', values: [protocol, random.below(body.length), calls, bytes, given] }
    } else if (kind < 14) {
      const given = () => encoder.encode(`${random.text()}x`)
      const maybe = () => encoder.encode(random.text())
      const values = [random.pick([0, 1, 2, 5, 6, 7, 8, 9]), random.below(64), random.below(100_000), given(), maybe(), given()]
      yield { name: 'write', returns: 'result', values }
    } else if (kind === 14) {
      const group = () => random.pick(['', ',"thought_signature":"s"', ',"a":1'])
      const echo = `[{"x":1}]\u0001${random.pick(['0123456789abcdef', 'short'])}${random.pick(['0', '1', '2', '3', '4', ''])}${Array.from({ length: random.below(5) }, () => `${group()}\u0002`).join('')}${random.pick(['', 'rest'])}`
      yield { name: 'echo', returns: 'result', values: [random.chance(9) ? encoder.encode('no echo') : encoder.encode(echo)] }
    } else {
      // The tags of `a` and `b` for model `m`, as `zp_tag` writes them.
      const tags = { a: tagOf('a', 'm'), b: tagOf('b', 'm') }
      const piece = () =>
        random.chance(2) ? random.json(1) : `\u0003${random.pick([tags.a, tags.b])}${random.pick(['', ',"x":1'])}${random.chance(9) ? '' : '\u0004'}`
      const segment = `${random.chance(5) ? '' : '\u0001'}${Array.from({ length: random.below(5) }, piece).join('')}`
      yield { name: 'segment', returns: 'result', values: [encoder.encode(random.pick(['', 'a', 'b'])), encoder.encode(segment)] }
      yield { name: 'tag', returns: 'result', values: [encoder.encode(random.text()), encoder.encode(random.text())] }
    }
  }
}

/** The FNV-1a tag of a provider and a model, from its definition. */
function tagOf(provider: string, model: string): string {
  let hash = 0xcbf29ce484222325n
  const length = new Uint8Array(4)
  new DataView(length.buffer).setUint32(0, provider.length, true)
  for (const byte of [...length, ...encoder.encode(provider + model)])
    hash = BigInt.asUintN(64, (hash ^ BigInt(byte)) * 0x100000001b3n)
  return Array.from({ length: 8 }, (_, at) => Number((hash >> BigInt(8 * at)) & 255n).toString(16).padStart(2, '0')).join('')
}
