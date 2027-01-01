/**
 * Claude Code's captured texts as the `claude` harness sends them. zeptos edits them for runs
 * without a terminal: the lines and sentences about an interactive terminal, permission prompts,
 * hooks and GitHub etiquette go. These edits are zeptos's choices.
 * @module
 */
import * as Agents from './agents.ts'
import type * as Pool from './pool.ts'

/** A tool definition, whose members after the schema `wait` alone has. */
type Tool = {
  description: string
  input_schema: { properties: Record<string, { description?: string }> }
  name: string
}
/** The captured files, by name. */
export type Files = (name: string) => string
type Hooks = Record<
  'blocking' | 'context' | 'denied' | 'feedback' | 'separator' | 'stop_label',
  string
>
type Mcp = Record<'heading' | 'join' | 'no_tool' | 'resource' | 'resource_link' | 'server', string>
type Steers = {
  bypass: string
  dedicated_tools: string
  models: readonly { model: string; steer: string }[]
}
type Structured = Record<'accepted' | 'description' | 'enforce' | 'mismatch', string>

const marker = ',"cache_control":{"type":"ephemeral"}'
const systemLines = [
  '\n - Text you output outside of tool use is displayed to the user',
  '\n - Tools run behind a user-selected permission mode;',
  '\n - Reference code as `file_path:line_number`',
  '\n - Claude Code is available as a CLI',
] as const
const systemSentences = [
  ' Hooks may intercept tool calls; treat hook output as user feedback.',
  "For actions that are hard to reverse or outward-facing, confirm first unless durably authorized or explicitly told to proceed without asking; approval in one context doesn't extend to the next. ",
] as const
const bashLines = [
  '\n- Use the `gh` CLI for GitHub operations',
  '\n- GitHub notifies the owner of any',
  '\n- End git commit messages and PR bodies',
] as const

/** The texts that a request holds. */
export function texts(files: Files): Pool.Texts {
  const [first, second] = JSON.parse(files('claude-code-system.json')) as readonly {
    text: string
  }[]
  if (!first || !second) throw new Error('claude-code-system.json holds two blocks')
  const [system, games] = Agents.around(editSystem(second.text), '\n\nDo build original games,')
  if (games.includes('\n\n')) throw new Error('the paragraph about games is not the last')

  const steers = JSON.parse(files('bash-first.json')) as Steers
  const dedicated = `\n${steers.dedicated_tools}`
  const tools = JSON.parse(files('tools.json')) as readonly Tool[]
  const [exec, wait] = JSON.parse(files('code-tools.json')) as readonly Tool[]
  if (!exec || !wait) throw new Error('code-tools.json holds exec and wait')
  const direct = (steered: boolean, names: readonly string[]) =>
    names.map((name) => {
      const tool = tools.find((item) => item.name === name)
      if (!tool) throw new Error(`tools.json lacks ${name}`)
      const description = name === 'Bash' ? editBash(tool) : tool.description
      const { input_schema } = tool
      return JSON.stringify({
        name,
        description:
          steered && name === 'Bash' ? Agents.around(description, dedicated).join('') : description,
        input_schema,
      })
    })
  const structured = JSON.parse(files('structured-output.json')) as Structured
  const block = (text: string) => `{"type":"text","text":"${Agents.escape(text)}`

  return {
    CODE_MODE: {
      doc: 'The system block of Code Mode.',
      text: Agents.escape(files('code_mode.md')),
    },
    COMPACT: {
      doc: 'The prompt that asks for a summary.',
      text: Agents.escape(files('compact.md')),
    },
    EXEC: {
      doc: 'The description of `exec`, with the tools a cell calls.',
      text: Agents.escape(exec.description),
    },
    EXEC_BARE: {
      doc: 'The same without those tools.',
      text: Agents.escape(exec.description.slice(0, exec.description.indexOf('\n\n### `'))),
    },
    EXEC_REST: {
      doc: 'What follows that description, with `wait`.',
      text: `","input_schema":${JSON.stringify(exec.input_schema)}},${JSON.stringify(wait)}`,
    },
    EXEC_STEERED: {
      doc: 'The description of `exec` for a model that works through Bash.',
      text: Agents.escape(Agents.around(exec.description, dedicated).join('')),
    },
    GAMES: {
      doc: "The system prompt's last paragraph, which only Opus 5.5 reads.",
      text: Agents.escape(`\n\nDo build original games,${games}`),
    },
    STEERS: {
      doc: 'What tells a model to work through Bash, in the order of `STEERED`.',
      text: steers.models.map((item) => Agents.escape(steers.bypass + item.steer)),
    },
    STRUCTURED_OUTPUT: {
      doc: 'The `StructuredOutput` tool up to its schema.',
      text: `{"name":"StructuredOutput","description":"${Agents.escape(structured.description)}","input_schema":`,
    },
    SYSTEM: {
      doc: 'The system blocks, up to the end of the text of the last one.',
      text: `${block(first.text)}"${marker}},${block(system)}`,
    },
    TOOLS: {
      doc: "Claude Code's tools before `StructuredOutput` in name order.",
      text: direct(false, ['Bash', 'Edit', 'Read']).join(),
    },
    TOOLS_REST: { doc: 'The tools after it.', text: direct(false, ['TaskStop', 'Write']).join() },
    TOOLS_STEERED: {
      doc: '`TOOLS` for a model that works through Bash.',
      text: direct(true, ['Bash', 'Edit', 'Read']).join(),
    },
  }
}

/** The short texts, which the engine and the cells read too. Those of hooks and MCP are escaped. */
export function strings(
  files: Files,
): Record<string, { doc: string; text: string | readonly string[] }> {
  const hooks = JSON.parse(files('hooks.json')) as Hooks
  const mcp = JSON.parse(files('mcp.json')) as Mcp
  const steers = JSON.parse(files('bash-first.json')) as Steers
  const structured = JSON.parse(files('structured-output.json')) as Structured
  const template = (text: string, ...places: readonly string[]) => {
    const parts: string[] = []
    let rest = text
    for (const place of places) {
      const [before, after] = Agents.around(rest, place)
      parts.push(Agents.escape(before))
      rest = after
    }
    return [...parts, Agents.escape(rest)]
  }
  for (const text of [structured.enforce, structured.mismatch, structured.accepted])
    if (Agents.escape(text) !== text) throw new Error('a structured output text needs an escape')

  return {
    HOOK_BLOCKING: {
      doc: "A hook's block around its label and its reason, escaped.",
      text: template(hooks.blocking, '{label}', '{reason}'),
    },
    HOOK_CONTEXT: {
      doc: "A hook's added context around its label and the context, escaped.",
      text: template(hooks.context, '{label}', '{context}'),
    },
    HOOK_DENIED: {
      doc: "A hook's refusal of a call around its label and its reason, escaped.",
      text: template(hooks.denied, '{label}', '{reason}'),
    },
    HOOK_FEEDBACK: {
      doc: 'What a Stop hook asks around its reason, escaped.',
      text: template(hooks.feedback, '{reason}'),
    },
    HOOK_SEPARATOR: {
      doc: 'What parts two hook texts, escaped.',
      text: Agents.escape(hooks.separator),
    },
    HOOK_STOP_LABEL: { doc: 'The label of a Stop hook.', text: Agents.escape(hooks.stop_label) },
    MCP_HEADING: {
      doc: 'The heading of the MCP instructions, escaped.',
      text: Agents.escape(mcp.heading),
    },
    MCP_JOIN: {
      doc: 'What follows the instructions of each MCP server, escaped.',
      text: Agents.escape(mcp.join),
    },
    MCP_NO_TOOL: {
      doc: 'The result of a call to an MCP tool that is not there, escaped, with `{name}`.',
      text: Agents.escape(mcp.no_tool),
    },
    MCP_RESOURCE: {
      doc: 'An embedded resource, escaped, with `{server}`, `{uri}` and `{text}`.',
      text: Agents.escape(mcp.resource),
    },
    MCP_RESOURCE_LINK: {
      doc: 'A resource link, escaped, with `{name}`, `{uri}` and `{description}`.',
      text: Agents.escape(mcp.resource_link),
    },
    MCP_SERVER: {
      doc: 'The line of an MCP server around its name, escaped.',
      text: template(mcp.server, '{server}'),
    },
    OUTPUT_ACCEPTED: {
      doc: 'The result of a structured output that follows its schema.',
      text: structured.accepted,
    },
    OUTPUT_ENFORCE: {
      doc: 'What asks a turn for its structured output.',
      text: structured.enforce,
    },
    OUTPUT_MISMATCH: {
      doc: 'The start of the result of one that does not follow its schema.',
      text: structured.mismatch,
    },
    STEERED: {
      doc: 'The models that Claude Code steers to Bash.',
      text: steers.models.map((item) => item.model),
    },
  }
}

function editSystem(text: string): string {
  let edited = systemLines.reduce(removeLine, text)
  edited = systemSentences.reduce(
    (rest, sentence) => Agents.around(rest, sentence).join(''),
    edited,
  )
  const at = edited.indexOf('\n\nWhen you use a pronoun for someone')
  if (at < 0) throw new Error('the system prompt lacks its paragraph about pronouns')
  return edited.slice(0, at) + edited.slice(edited.indexOf('\n\n', at + 2))
}

function editBash(tool: Tool): string {
  // The part of the description that repeats the parameter `description` as comments.
  const { description: parameter = '' } = tool.input_schema.properties.description ?? {}
  const repeated = parameter
    .slice(parameter.indexOf('\n\n') + 2)
    .split('\n')
    .filter((line) => line.length > 0)
    .map((line) => `  // ${line}\n`)
    .join('')
  return bashLines.reduce(removeLine, tool.description).replace(repeated, () => '')
}

/** `text` without the line that `start` opens, whose first character is the line's own break. */
function removeLine(text: string, start: string): string {
  const [before, after] = Agents.around(text, start)
  const end = after.indexOf('\n')
  return before + (end < 0 ? '' : after.slice(end))
}
