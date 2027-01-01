/**
 * Calls of the MCP client, `zm_*`: messages of each kind and era, headers for schemas with marked
 * properties, and answers of a server, whole, damaged and split by an event stream.
 * @module
 */
import type * as Module from './internal/Module.ts'
import type * as Random from './internal/Random.ts'

export const fields = []
export const prefix = 'zm'

const encoder = new TextEncoder()
const methods = ['tools/call', 'tools/list', 'initialize', 'server/discover'] as const
const notices = ['notifications/cancelled', 'notifications/initialized'] as const

export function* calls(random: Random.Random): Iterable<Module.Call, void, Module.Answer> {
  const bytes = (text: string) => {
    const value = encoder.encode(text)
    return random.chance(5) ? random.damage(value) : value
  }
  // A host passes a result, a schema and arguments only as `zm_read` cut them or as it wrote them, so
  // they hold one JSON value. Zig reads a result up to its end and accepts what follows it.
  const value = (text: string) => {
    const damaged = bytes(text)
    try {
      JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(damaged))
      return damaged
    } catch {
      return encoder.encode(text)
    }
  }
  // A host writes a request's id in digits. Zig reads a sign and `_` between digits too, which the port refuses.
  const id = (text: string) => {
    const damaged = bytes(text)
    return /^(-[0_]+|\+[\d_]+|\d+_[\d_]*)$/.test(new TextDecoder().decode(damaged)) ? encoder.encode('0') : damaged
  }
  const word = () => random.pick(['a', 'b', 'city', 'X-Id', 'x-id', 'q r', 'é', '', 'type'])
  const members = (entries: readonly (readonly [string, string])[]) =>
    `{${entries.map(([name, value]) => `${random.quote(name)}:${value}`).join(',')}}`
  const some = <item>(count: number, item: () => item) =>
    Array.from({ length: random.below(count + 1) }, item)
  const schema = (depth: number): string =>
    random.chance(9)
      ? random.json(1)
      : members([
          ['type', random.chance(6) ? random.json(1) : JSON.stringify(random.pick(['object', 'string', 'integer', 'boolean', 'number']))],
          ...(random.chance(2) ? [['x-mcp-header', random.chance(6) ? random.json(0) : random.quote(word())] as const] : []),
          ...(depth > 0 ? [['properties', members(some(3, () => [word(), schema(depth - 1)] as const))] as const] : []),
        ])
  const input = (depth: number): string =>
    members(some(4, () => [word(), depth > 0 && random.chance(3) ? input(depth - 1) : random.json(1)] as const))
  const failure = () =>
    random.chance(3) ? random.json(1) : members([['code', random.chance(4) ? random.json(0) : '-32601'], ['message', random.json(0)]])
  const message = () =>
    members(
      some(5, () => {
        const name = random.pick(['id', 'method', 'result', 'error', 'jsonrpc', 'params'])
        return [name, name === 'error' ? failure() : random.json(2)] as const
      }),
    )
  const tool = () =>
    random.chance(12)
      ? random.json(1)
      : members([
          ['name', random.chance(9) ? random.json(0) : random.quote(random.text() + 'n')],
          ...(random.chance(2) ? [['description', random.json(0)] as const] : []),
          ...(random.chance(3) ? [] : [['inputSchema', schema(2)] as const]),
          ...(random.chance(9) ? [['name', random.json(0)] as const] : []),
        ])
  const page = () =>
    members([
      ...(random.chance(9) ? [['tools', random.json(1)] as const] : []),
      ['tools', `[${some(4, tool).join(',')}]`],
      ...(random.chance(2) ? [['nextCursor', random.json(0)] as const] : []),
    ])
  const events = () =>
    some(5, () =>
      random.pick([`data: ${message()}`, 'event: message', ': note', 'id: 1', '', '', '\r\n', 'data', 'data:x']),
    ).join(random.pick(['\n', '\n\n', '\r\n', '\r']))

  while (true) {
    const kind = random.below(8)
    if (kind === 0) {
      const notice = random.chance(3)
      yield {
        name: 'message',
        returns: 'result',
        values: [
          random.chance(20) ? 2 : random.below(2),
          BigInt(notice === random.chance(20) ? random.below(2 ** 31) * random.below(4) : -1),
          bytes(notice ? random.pick(notices) : random.pick(methods)),
          random.below(6),
          id(random.chance(2) ? `${random.pick(['', '0', '-'])}${random.below(2 ** 32)}` : random.text()),
          value(input(1)),
        ],
      }
    } else if (kind === 1 || kind === 2)
      yield {
        name: 'headers',
        returns: 'result',
        values: [random.chance(5) ? random.below(3) : 0, bytes(random.pick(methods)), bytes(random.pick(['', 's-1', 'é'])), random.chance(5) ? 0 : 1, bytes(random.text()), value(input(2)), value(schema(3))],
      }
    else if (kind === 3) yield { name: 'read', returns: 'result', values: [bytes(message())] }
    else if (kind === 4)
      yield {
        name: 'body',
        returns: 'result',
        values: [bytes(random.pick(['text/event-stream', 'Text/Event-Stream; charset=utf-8', 'application/json', 'text/event'])), bytes(random.chance(3) ? ` ${message()}\n` : events())],
      }
    else if (kind === 5)
      yield { name: 'instructions', returns: 'result', values: [value(members([['instructions', random.json(0)], [word(), random.json(2)]]))] }
    else if (kind === 6)
      yield { name: 'tools', returns: 'result', values: [bytes(random.pick(['s', 'a-b_C9', 'a b', ''])), value(page())] }
    else
      yield { name: 'valid_server', returns: 'number', values: [bytes(random.pick(['', 'a', 'A_-9', 'a.b', 'é', 'x'.repeat(64), 'x'.repeat(65)]))] }
  }
}
