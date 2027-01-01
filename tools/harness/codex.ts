/**
 * Codex CLI's captured texts as the `codex` harness sends them, and the part of them that the
 * `generic` harness sends as a Chat Completions request.
 * @module
 */
import * as Agents from './agents.ts'
import type * as Claude from './claude.ts'
import type * as Pool from './pool.ts'

/** The base prompts of the models that Codex CLI knows, in the order of `Base`. */
const prompts = [
  'known-gpt-6.3-astra.md',
  'known-gpt-6.2-sol.md',
  'known-gpt-6.1-sol.md',
  'known-gpt-6-astra.md',
  'known-gpt-6-luna.md',
  'known-gpt-daybreak-blue-latest.md',
] as const

/** `exec` as a function, for an API without custom tools. The parameters are zeptos's own text. */
const parameters =
  '","strict":false,"parameters":{"type":"object","properties":{"code":{"type":"string","description":"The raw JavaScript source text to run."}},"required":["code"],"additionalProperties":false}}'

/** The texts that the `generic` harness sends too. */
export function shared(files: Claude.Files): Pool.Texts {
  const tool = elements(files('tools.json'))
  const { name, description, parameters: schema } = JSON.parse(tool) as Record<string, unknown>
  const sandbox = Agents.around(files('danger_full_access.md'), '{{ network_access }}').join(
    'enabled',
  )
  const permissions = (never: string) =>
    Agents.escape(`<permissions instructions>\n${sandbox}${never}</permissions instructions>`)
  return {
    BASE: {
      doc: 'The base prompt of a model that Codex CLI does not know.',
      text: Agents.escape(files('codex-unknown-model.md')),
    },
    EXEC_COMMAND: { doc: '`exec_command` as a Responses function.', text: tool },
    EXEC_COMMAND_CHAT: {
      doc: '`exec_command` as a Chat Completions function.',
      text: JSON.stringify({
        type: 'function',
        function: { name, description, parameters: schema },
      }),
    },
    PERMISSIONS: {
      doc: 'Full access, with approval policy never.',
      text: permissions(files('never.md')),
    },
    PERMISSIONS_ASK: {
      doc: 'Full access, for a host that asks before a call.',
      text: permissions(''),
    },
  }
}

/** The texts of the `codex` harness alone. */
export function texts(files: Claude.Files): Pool.Texts {
  const code = elements(files('code-tools.json'))
  const [exec, rest] = Agents.around(code, '","format":')
  const bare = exec.slice(0, exec.indexOf('\\n\\n### `'))
  const [, wait] = Agents.around(rest, ',{"type":"function","name":"wait"')
  const custom = '{"type":"custom"'
  if (!exec.startsWith(custom)) throw new Error('code-tools.json starts with a custom exec')
  const asFunction = (text: string) => `{"type":"function"${text.slice(custom.length)}`
  return {
    APPLY_PATCH: { doc: 'The freeform `apply_patch`.', text: files('apply-patch.json') },
    COMPACT: {
      doc: 'The prompt that asks for a summary.',
      text: Agents.escape(files('compact-prompt.md')),
    },
    EXEC: {
      doc: "Code Mode's `exec` up to the end of its description, with the tools a cell calls.",
      text: exec,
    },
    EXEC_BARE: { doc: 'The same without those tools.', text: bare },
    EXEC_FUNCTION: { doc: '`EXEC` as a function.', text: asFunction(exec) },
    EXEC_FUNCTION_BARE: { doc: '`EXEC_BARE` as a function.', text: asFunction(bare) },
    EXEC_FUNCTION_REST: {
      doc: 'What follows the description of that function, with `wait`.',
      text: `${parameters},{"type":"function","name":"wait"${wait}`,
    },
    EXEC_REST: {
      doc: 'What follows the description of `exec`, with `wait`.',
      text: `","format":${rest}`,
    },
    PROMPTS: {
      doc: 'The base prompts of the models that Codex CLI knows, in the order of `Base`.',
      text: prompts.map((name) => Agents.escape(files(name))),
    },
    SUMMARY_PREFIX: {
      doc: 'What comes before a summary.',
      text: Agents.escape(`${files('summary-prefix.md')}\n`),
    },
  }
}

/** The short texts about MCP, escaped. */
export function strings(files: Claude.Files): Record<string, { doc: string; text: string }> {
  const mcp = JSON.parse(files('mcp.json')) as Record<
    'all_tools' | 'output' | 'unsupported_call',
    string
  >
  return {
    MCP_ALL_TOOLS: {
      doc: 'The description of an MCP tool in `ALL_TOOLS`, escaped, with `{description}`, `{instructions}`\n/// and `{declaration}`.',
      text: Agents.escape(mcp.all_tools),
    },
    MCP_OUTPUT: {
      doc: "The head of a direct call's output, escaped, with `{seconds}`.",
      text: Agents.escape(mcp.output),
    },
    MCP_UNSUPPORTED_CALL: {
      doc: 'The output of a call to an MCP tool that is not there, escaped, with `{namespace}{name}`.',
      text: Agents.escape(mcp.unsupported_call),
    },
  }
}

/** The elements of the JSON array `text`, as the file writes them. */
export function elements(text: string): string {
  const trimmed = text.trim()
  if (!trimmed.startsWith('[') || !trimmed.endsWith(']')) throw new Error('not a JSON array')
  return trimmed.slice(1, -1)
}
