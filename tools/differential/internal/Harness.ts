/**
 * Inputs that the calls of every harness share: texts of a session, the fields of the agent tools, the
 * tools of a host, and the JSON object that a probe reads.
 * @module
 */
import type * as Module from './Module.ts'
import type * as Random from './Random.ts'

/** The export prefix of every probe. */
export const prefix = 'probe'

const encoder = new TextEncoder()

/** A call of the probe `name` with the object `input`. */
export function call(name: string, input: object): Module.Call {
  return { name, returns: 'result', values: [encoder.encode(JSON.stringify(input))] }
}

/** `text` as the body of a JSON string. */
export function escape(text: string): string {
  return JSON.stringify(text).slice(1, -1)
}

/** Texts and settings that one seed determines. */
export type Inputs = {
  /** The fields that a session adds to `spawn_agent`. */
  agentFields: () => object
  /** Files of a prompt. */
  files: () => object[]
  /** Tools of a host as `wrap` writes them, comma-joined. */
  hostTools: (wrap: (name: string, description: string, schema: string) => string) => string
  /** A JSON value without spaces, as the model or a host writes one. */
  input: () => string
  /** Up to `n` of what `item` returns. */
  many: <item>(n: number, item: () => item) => item[]
  /** A text, escaped. */
  quoted: () => string
  /** A JSON Schema whose members come in any order. */
  schema: (depth?: number) => string
  /** MCP servers, of which some have no instructions. */
  servers: () => object[]
  /** A text of a few words, which can hold any character. */
  text: () => string
}

const words = [
  'run the tests',
  'fix "main"',
  'a\\b',
  '\n\n',
  '\n',
  'é€',
  '😀',
  '<b>',
  '$x',
  ' ',
  'text',
  '\u0001',
  '\t',
  ', ',
  '{"role":"user"}',
  '\u007f',
] as const

/** Starts the inputs from `random`. */
export function create(random: Random.Random): Inputs {
  const inputs: Inputs = {
    agentFields() {
      const field = (name: string) =>
        random.chance(2)
          ? {
              schema: `"${name}":{"type":"string"},`,
              types: `  // ${name}\\n  ${name}?: string;\\n`,
            }
          : { schema: '', types: '' }
      return { label: field('label'), provider: field('provider') }
    },
    files: () =>
      random.chance(3)
        ? inputs.many(3, () => ({
            data: random.pick(['aGk=', 'AAAA']),
            kind: random.pick(['png', 'jpeg', 'gif', 'webp', 'pdf']),
            name: inputs.text(),
          }))
        : [],
    hostTools: (wrap) =>
      inputs
        .many(3, () =>
          wrap(random.pick(['clock', 'mcp__s__find', 'get_x']), inputs.quoted(), inputs.schema()),
        )
        .join(','),
    input: () =>
      JSON.stringify(
        random.pick([{}, { command: inputs.text() }, { type: 1, a: [inputs.text()], text: 'x' }]),
      ),
    many: (n, item) => Array.from({ length: random.below(n + 1) }, item),
    quoted: () => escape(inputs.text()),
    schema(depth = 2) {
      const space = random.chance(8) ? random.pick([' ', '\n', '\t ']) : ''
      const members = [
        ...(random.chance(2) ? [`"description":"${inputs.quoted()}"`] : []),
        ...(random.chance(2)
          ? [`"text":${random.pick(['1', 'true', '"t"', '{"type":2,"b":1}', '-1.5e3'])}`]
          : []),
        ...(random.chance(4)
          ? []
          : [`"type":${space}"${random.pick(['object', 'string', 'number'])}"`]),
        ...(depth > 0 && random.chance(2)
          ? [
              `"properties":{${inputs.many(3, () => `"${random.pick(['type', 'text', 'q', 'n'])}"${space}:${inputs.schema(depth - 1)}`).join(`,${space}`)}}`,
            ]
          : []),
        ...(random.chance(4) ? [`"required":[${inputs.many(2, () => '"q"').join(',')}]`] : []),
        ...(random.chance(9) ? ['"enum":[[],{},null]'] : []),
      ]
      for (let i = members.length - 1; i > 0; i--) {
        const j = random.below(i + 1)
        ;[members[i], members[j]] = [members[j] as string, members[i] as string]
      }
      return `{${space}${members.join(`${space},${space}`)}${space}}`
    },
    servers: () =>
      random.chance(3)
        ? inputs.many(3, () => ({
            instructions: random.chance(3) ? '' : inputs.text(),
            name: random.pick(['a', 'b-c', 'docs']),
          }))
        : [],
    text: () =>
      Array.from({ length: random.below(5) }, () => random.pick(words)).join(
        random.chance(4) ? ' ' : '',
      ),
  }
  return inputs
}
