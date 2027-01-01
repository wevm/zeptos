/**
 * The agent tree tools (`claude/agents.json`) in each form a harness sends: as direct tools, with a
 * schema for each vendor's rules, and as nested tools of Code Mode with a TypeScript declaration.
 * Ports the tables of src/core/harness/claude.zig at 1ae7751b.
 * @module
 */
import type * as Pool from './pool.ts'

/** A JSON Schema of `agents.json`, with the members the declarations read. */
type Schema = {
  $defs?: Record<string, Schema>
  $ref?: string
  anyOf?: readonly Schema[]
  const?: string
  description?: string
  else?: unknown
  enum?: readonly unknown[]
  if?: unknown
  items?: Schema
  properties?: Record<string, Schema>
  required?: readonly string[]
  then?: unknown
  type?: string | readonly string[]
}

/** A Messages tool definition. */
export type Tool = { description: string; input_schema: Schema; name: string }

const names = [
  'submit_result',
  'spawn_agent',
  'send_agent_message',
  'list_agents',
  'interrupt_agent',
  'close_agent',
] as const

/** What relative addressing puts in the place of one match of a tool's schema. */
const relatives: Record<string, readonly [string, string]> = {
  list_agents: [
    '"limit":{',
    '"relation":{"type":"object","properties":{"up":{"type":"integer","minimum":0},"down":{"type":"integer","minimum":0}},"required":["up","down"],"additionalProperties":false,"description":"Lists only agents at this kinship to you: up is the steps from you to your nearest common ancestor, down the steps from it to the agent. A parent is up 1 down 0, a child up 0 down 1, a sibling up 1 down 1, an uncle up 2 down 1, and a cousin up 2 down 2."},"limit":{',
  ],
  send_agent_message: [
    '"agent_id":{"type":"integer","minimum":1,"description":"The recipient from list_agents.',
    '"agent_id":{"anyOf":[{"type":"integer","minimum":1},{"type":"string","enum":["parent"]}],"description":"The recipient from list_agents, or the string parent to send a message to the caller\'s parent.',
  ],
}

/** The conditional schemas as TypeScript, which states them as intersections with unions. */
const constraints: Record<string, string> = {
  send_agent_message:
    ' & ({ agent_id: number; prompt: string; message?: never; priority?: never; purpose?: never; in_reply_to?: never } | { message: string; prompt?: never; completion?: never })',
  spawn_agent:
    ' & ({ mode?: "background"; prompt: string } | { mode: "foreground"; output_contract?: never } & ({ prompt: string } | { completion?: "host" | Array<"host"> }))',
}

/** Where the fields of `spawn_agent` that only some sessions offer go. */
const fields = { schema: '"thinking":{', types: "  // Defaults to the parent's reasoning level." }

/** The texts of every form of `tools`. */
export function texts(tools: readonly Tool[]): Pool.Texts {
  if (tools.map((tool) => tool.name).join() !== names.join())
    throw new Error('agents.json holds other tools')

  // A schema for each of absolute and relative addressing, strict and loose.
  const schemas = tools.flatMap((tool) =>
    [false, true].flatMap((relative) =>
      [false, true].map((loose) => split(schemaText(tool, relative, loose), fields.schema, tool)),
    ),
  )
  const nested = tools.flatMap((tool) =>
    [false, true].map((relative) => split(nestedText(tool, tools, relative), fields.types, tool)),
  )
  return {
    DESCRIPTIONS: {
      doc: 'What each tool is for, in the order of `NAMES`.',
      text: tools.map((tool) => escape(tool.description)),
    },
    NESTED: {
      doc: 'The entries in the description of `exec`, two for each tool: with absolute and with relative\n/// addressing. The one of `spawn_agent` ends where the fields of a session go.',
      text: nested.map((parts) => escape(parts[0])),
    },
    NESTED_REST: {
      doc: 'What follows those fields.',
      text: nested.map((parts) => escape(parts[1])),
    },
    SCHEMAS: {
      doc: 'The input schemas, four for each tool: strict and loose with absolute addressing, then with\n/// relative. The one of `spawn_agent` ends where the fields of a session go.',
      text: schemas.map((parts) => parts[0]),
    },
    SCHEMAS_REST: { doc: 'What follows those fields.', text: schemas.map((parts) => parts[1]) },
  }
}

/** The names, which hold no byte that JSON escapes. */
export function nameList(): string {
  return `/// The agent tree tools, in the order a request lists them.\npub const NAMES: [str; ${names.length}] = [\n${names.map((name) => `    "${name}",\n`).join('')}]\n`
}

/** `text` as it reads inside a JSON string. */
export function escape(text: string): string {
  return JSON.stringify(text).slice(1, -1)
}

/** `text` around the one match of `old`. */
export function around(text: string, old: string): readonly [string, string] {
  const parts = text.split(old)
  if (parts.length !== 2) throw new Error(`${parts.length - 1} matches of ${old}`)
  return parts as unknown as readonly [string, string]
}

function split(text: string, before: string, tool: Tool): readonly [string, string] {
  if (tool.name !== 'spawn_agent') return [text, '']
  const [head, rest] = around(text, before)
  return [head, before + rest]
}

function schemaText(tool: Tool, relative: boolean, loose: boolean): string {
  let text = JSON.stringify(tool.input_schema)
  const edit = relatives[tool.name]
  if (relative && edit) text = around(text, edit[0]).join(edit[1])
  if (!loose) return text

  if (tool.name === 'submit_result')
    return around(text, ',{"type":"number"},{"type":"boolean"},{"type":"null"}').join('')
  const { if: condition, then, else: otherwise } = tool.input_schema
  if (condition === undefined) return text
  const rules = `,"if":${JSON.stringify(condition)},"then":${JSON.stringify(then)},"else":${JSON.stringify(otherwise)}`
  return around(text, rules).join('')
}

function nestedText(tool: Tool, tools: readonly Tool[], relative: boolean): string {
  const schema = JSON.parse(schemaText(tool, relative, false)) as Schema
  if ((schema.if !== undefined) !== (constraints[tool.name] !== undefined))
    throw new Error(`${tool.name} has other rules than its declaration`)

  const spawns = tool.name === 'spawn_agent'
  const definitions = Object.entries(spawns ? (schema.$defs ?? {}) : {})
    .map(([name, value]) => `type Contract_${name} = ${typeOf(value, '')};\n`)
    .join('')
  const mode = tools[1]?.input_schema.properties?.mode ?? {}
  const result = spawns
    ? `{ agent_id: number; session_id: string; mode: ${typeOf(mode, '')}; status: { state: "waiting" | "running" } } | string`
    : 'unknown'
  const input = typeOf(schema, '') + (constraints[tool.name] ?? '')
  return `\n\n### \`${tool.name}\`\n${tool.description}\n\nexec tool declaration:\n\`\`\`ts\n${definitions}declare const tools: { ${tool.name}(args: ${input}): Promise<${result}>; };\n\`\`\``
}

/** The TypeScript type of `schema`, with each property's description as a comment. */
function typeOf(schema: Schema, indent: string): string {
  if (schema.$ref) return `Contract_${schema.$ref.replace('#/$defs/', '')}`
  if (schema.const !== undefined) return JSON.stringify(schema.const)
  if (schema.anyOf) return schema.anyOf.map((item) => typeOf(item, indent)).join(' | ')
  if (schema.enum) return schema.enum.map((item) => JSON.stringify(item)).join(' | ')
  if (schema.type === undefined) return 'unknown'
  const types = typeof schema.type === 'string' ? [schema.type] : schema.type
  return types.map((type) => namedType(schema, type, indent)).join(' | ')
}

function namedType(schema: Schema, type: string, indent: string): string {
  if (type === 'integer') return 'number'
  if (type === 'array') {
    const items = schema.items ?? {}
    return Object.keys(items).length === 0 ? 'unknown[]' : `Array<${typeOf(items, indent)}>`
  }
  if (type !== 'object') return type
  if (!schema.properties) return '{ [key: string]: unknown }'

  const lines = Object.entries(schema.properties).map(([name, value]) => {
    const note = value.description === undefined ? '' : `${indent}  // ${value.description}\n`
    const mark = schema.required?.includes(name) ? '' : '?'
    return `${note}${indent}  ${name}${mark}: ${typeOf(value, `${indent}  `)};\n`
  })
  return `{\n${lines.join('')}${indent}}`
}
