/**
 * Calls of the codex, generic, grok and gemini harnesses: whole requests over generated settings and
 * histories, prompts with their context, summaries over the prompts they keep, and hook texts. The
 * histories hold what the engine writes there, with the ids of the codex harness and the parts that only
 * one provider and model read.
 * @module
 */
import * as Harness from './internal/Harness.ts'
import type * as Module from './internal/Module.ts'
import type * as Random from './internal/Random.ts'

export const fields = []
export const prefix = Harness.prefix

const known = [
  'gpt-6.3-astra',
  'gpt-6.2-sol',
  'sol',
  'gpt-6.1-sol',
  'gpt-6.1-terra',
  'terra',
  'gpt-6-luna',
  'luna',
  'gpt-6.2-astra',
  'astra',
  'gpt-6-astra',
  '@cf/zai-org/glm-5.3',
  'glm-5.3',
  'glm53',
  'kimi-k3',
  'kimi',
  'mimo-v2.6-pro',
  'mimo',
  'deepseek-flash',
  'deepseek-v4-pro',
  'gpt-daybreak-blue-latest',
  'daybreak-blue',
] as const
const others = [
  'gpt-5.5',
  'gpt-6-sol',
  'gpt-5.6-luna',
  'codex-auto-review',
  'custom',
  'my"model',
  'gemini-3',
  'gemini',
  'so',
] as const
const names = [
  'exec_command',
  'apply_patch',
  'exec',
  'wait',
  'spawn_agent',
  'submit_result',
  'run_terminal_command',
  'read_file',
  'search_replace',
  'Bash',
  'Read',
  'Edit',
  'Write',
  'view_image',
  'mcp__a__b',
  'x',
] as const
const tags = ['0123456789abcdef', 'fedcba9876543210'] as const
const interactions = '{"type":"user_input","content":['

export function* calls(random: Random.Random): Iterable<Module.Call> {
  const inputs = Harness.create(random)
  const { many, quoted, text } = inputs
  const flag = (n: number) => random.chance(n)
  const context = (n: number) => (flag(n) ? many(3, () => quoted() || 'c').join('\n') : '')
  const session = () => random.pick(['01a1f5a3-57c4-7000-a752-f41835ce5601', 's"\\1', 's'])
  const directory = () => random.pick(['/w', '/w/<a>&"b\'', 'C:\\x'])
  const env = () => ({
    date: '2026-11-17',
    shell: random.pick(['bash', 'zsh "x"']),
    timezone: random.pick(['Etc/UTC', 'a<b']),
    workdir: directory(),
  })
  const functions = (flat: boolean) => (name: string, about: string, schema: string) =>
    flat
      ? `{"type":"function","name":"${name}","description":"${about}","strict":false,"parameters":${schema}}`
      : `{"name":"${name}","description":"${about}","input_schema":${schema}}`
  const rules = () =>
    random.pick([
      text() || 'r',
      `# AGENTS.md instructions for /w\n\n<INSTRUCTIONS>\n${text()}\n</INSTRUCTIONS>`,
      `<skills_instructions>\n${text()}`,
      `x\n\n<INSTRUCTIONS>\n${text()}`,
    ])
  // The same few texts appear in the history and in the settings, so a resumed session finds some of
  // them unchanged.
  const fixed = [
    'one rule',
    '# AGENTS.md instructions\n\n<INSTRUCTIONS>\nbe <b>\n</INSTRUCTIONS>',
    'a skill',
    '<skills_instructions>\nread "a"\n</skills_instructions>',
  ]
  const shared = (from: number) => random.pick(fixed.slice(from, from + 2))

  const message = (role: string, value: string, files = '') =>
    `{"type":"message","id":"msg_${Harness.escape(session())}-${random.below(40)}-${random.below(4)}","role":"${role}","content":[${files}{"type":"input_text","text":"${value}"}]}`
  const environment = () =>
    `<environment_context>\\n  <cwd>${random.pick(['/w', 'C:\\\\x', '/w/&lt;a&gt;&amp;&quot;b&apos;'])}</cwd>\\n  <shell>bash</shell>\\n</environment_context>`
  const sentRules = () =>
    random.pick([
      '# AGENTS.md instructions\\n\\n<INSTRUCTIONS>\\none rule\\n</INSTRUCTIONS>',
      '# AGENTS.md instructions\\n\\n<INSTRUCTIONS>\\nbe <b>\\n</INSTRUCTIONS>',
      '# AGENTS.md instructions\\n\\n<INSTRUCTIONS>\\nThese AGENTS.md instructions replace all previously provided AGENTS.md instructions.\\n\\none rule\\n</INSTRUCTIONS>',
      '# AGENTS.md instructions\\n\\n<INSTRUCTIONS>\\nThe previously provided AGENTS.md instructions no longer apply.\\n</INSTRUCTIONS>',
    ])
  const sentSkills = () =>
    random.pick([
      '<skills_instructions>\\na skill\\n</skills_instructions>',
      '<skills_instructions>\\nread \\"a\\"\\n</skills_instructions>',
      '<skills_instructions>\\n## Host skills update\\nNo host skills are currently available.\\n</skills_instructions>',
    ])
  // A repeat is 9 UTF-16 units, so about 8,870 stand on the edge of the 20,000 tokens that a summary keeps.
  const long = () =>
    flag(9) ? 'word é😀 '.repeat(random.pick([700, 3000, 8855 + random.below(25), 9000])) : ''
  const item = (): string => {
    const kind = random.below(13)
    if (kind < 4) return message('user', quoted() + long())
    if (kind === 4) return message('user', environment())
    if (kind === 5) return message('user', sentRules())
    if (kind === 6) return message(random.pick(['developer', 'user']), sentSkills())
    if (kind === 7)
      return message('user', `<hook_prompt hook_run_id=\\"stop\\">${quoted()}</hook_prompt>`)
    if (kind === 8)
      return `{"type":"function_call_output","id":"fco_s-1-0","call_id":"c","output":"${quoted()}"}`
    if (kind === 9)
      return `{"type":"message","id":"msg_x","role":"assistant","status":"completed","content":[{"type":"output_text","text":"${quoted()}","annotations":[]}]}`
    if (kind === 10)
      return message(
        'user',
        quoted(),
        `{"type":"input_image","image_url":"data:image/png;base64,AAAA","detail":"high"},`,
      )
    if (kind === 11)
      return `{"type":"reasoning","id":"rs_1","summary":[{"type":"summary_text","text":"${quoted()}"}],"encrypted_content":"e}"}`
    return message(
      'user',
      `Another language model started to solve this problem${flag(2) ? '' : quoted()}`,
    )
  }
  const history = (make: () => string, mark = false) =>
    many(7, () => {
      const items = [make(), ...(flag(2) ? [make()] : []), ...(flag(4) ? [make()] : [])].join(',')
      if (!mark || flag(2)) return items
      // What one provider and model read stands beside what each reads.
      const only = () =>
        `\u0003${random.pick(tags)}${flag(3) ? make() : `,"x":"${quoted()}"`}${'\u0004'}`
      return flag(3)
        ? `\u0001${only()}`
        : `\u0001${items}${only()}${flag(2) ? `,${make()}` : ''}${flag(3) ? only() : ''}`
    })
  const agents = (tools: boolean) => ({
    agent_fields: inputs.agentFields(),
    agents: tools && flag(2),
    relative_addressing: flag(2),
  })
  const around = () => ({
    interrupted: flag(4),
    prompt_context: context(3),
    session_context: context(3),
  })
  const codex = () => {
    const tools = !flag(4)
    return {
      ...agents(tools),
      ...around(),
      code_mode: flag(2),
      effort: random.pick(['', 'low', 'medium', 'a"b']),
      env: env(),
      hand_switched: flag(5),
      hands: tools && flag(3) ? 'Hands ready: "a"' : '',
      host_nested: flag(2) ? `\\n\\n### \`x\`\\n${quoted()}` : '',
      host_tools: flag(2) ? inputs.hostTools(functions(true)) : '',
      instructions: flag(2) ? (flag(2) ? shared(0) : rules()) : '',
      model: flag(3) ? random.pick(others) : random.pick(known),
      output_schema: flag(3) ? inputs.schema() : '',
      session_id: session(),
      skills: flag(2) ? (flag(2) ? shared(2) : rules()) : '',
      ...(flag(3)
        ? { summary: { manual: flag(2), pre_turn: flag(2), remote: flag(2), switched: flag(2) } }
        : {}),
      system: flag(4) ? text() : '',
      tools,
      turn: random.pick([1, 2, 4294967295]),
    }
  }
  const plain = (tools: boolean) => ({
    ...agents(tools),
    effort: random.pick(['', 'high', 'a"b']),
    env: env(),
    instructions: flag(3) ? text() : '',
    model: random.pick(others),
    skills: flag(3) ? text() : '',
    system: flag(4) ? text() : '',
    tools,
  })
  const generic = () => ({
    ...plain(!flag(4)),
    ask: flag(3),
    host_tools: flag(2)
      ? inputs.hostTools(
          (name, about, schema) =>
            `{"type":"function","function":{"name":"${name}","description":"${about}","parameters":${schema}}}`,
        )
      : '',
    reader: random.pick(tags),
  })
  const gemini = () => ({
    ...plain(!flag(4)),
    ask: flag(3),
    host_tools: flag(2)
      ? inputs.hostTools(
          (name, about, schema) =>
            `{"type":"function","name":"${name}","description":"${about}","parameters":${schema}}`,
        )
      : '',
    max_tokens: flag(2) ? null : random.pick([1, 65536]),
    reader: random.pick(tags),
  })
  const grok = () => ({
    ...plain(!flag(4)),
    env: { ...env(), ...(flag(3) ? { shell: '', timezone: '' } : {}) },
    host_tools: flag(2) ? inputs.hostTools(functions(false)) : '',
    max_tokens: flag(2) ? null : random.pick([1, 65536]),
    mcp_servers: inputs.servers(),
    output_schema: flag(3) ? inputs.schema() : '',
    session_id: session(),
  })
  const chat = () =>
    `{"role":"${random.pick(['user', 'assistant', 'tool'])}","content":"${random.pick(['', '<system-reminder>\\nThe application asks you to keep working before you end this turn:\\n'])}${quoted()}"}`
  const grokItem = () =>
    flag(3)
      ? item()
      : `{"type":"message","role":"user","content":[{"type":"input_text","text":"${random.pick(['', '', '<environment_context>', '<system-reminder>', 'The earlier part of this session was replaced by the handover below, written by the agent that worked on it. Continue from its state.'])}${quoted()}${long()}"}]}`
  const step = () =>
    random.pick([
      () =>
        `${interactions}{"type":"text","text":"${random.pick(['', '', '<system-reminder>', 'The earlier part of this conversation left the context. This is its handoff, written by the agent that did the work.'])}${quoted()}${long()}"}]}`,
      () =>
        `${interactions}{"type":"image","mime_type":"image/png","data":"AAAA"},{"type":"text","text":"<system-reminder>"}]}`,
      () => `{"type":"model_output","content":[{"type":"text","text":"${quoted()}"}]}`,
      () => `{"type":"function_result","call_id":"c","result":"${quoted()}"}`,
    ])()

  while (true) {
    const kind = random.below(28)
    const call = Harness.call
    const last = flag(3) ? message('user', 'sum up') : ''
    const files = inputs.files()
    if (kind < 5) yield call('body', { a: last, history: history(item), options: codex() })
    else if (kind === 5) yield call('head', { options: codex() })
    else if (kind < 10)
      yield call('prompt', {
        a: text(),
        files,
        history: history(item),
        n: random.below(99),
        options: codex(),
        reopened: flag(2),
        yes: flag(3),
      })
    else if (kind === 10)
      yield call('steer', { a: text(), files, n: random.below(99), options: codex() })
    else if (kind < 14)
      yield call('summary', {
        a: text(),
        b: random.pick(['', 'cmp_"1']),
        history: history(item),
        n: random.below(99),
        options: codex(),
        yes: flag(2),
      })
    else if (kind === 14)
      yield random.pick([
        () => call('request', { yes: flag(2) }),
        () =>
          call('hooks', { a: many(4, quoted).join('\n'), n: 7, options: codex(), yes: flag(2) }),
        () => call('output_id', { a: session(), n: random.below(99), yes: flag(2) }),
        () =>
          call('hands', {
            hands: [0, ...many(2, () => 0)].map(() => ({
              name: text(),
              tools: random.below(9),
              ...(flag(2) ? { workspace: text() } : {}),
            })),
          }),
      ])()
    else if (kind === 15)
      yield call('stop', { a: `${text()}${random.pick(['', '<a> & "b"', '>'])}${text()}` })
    else if (kind === 16)
      yield call(random.pick(['denied', 'generic_denied']), {
        a: random.pick(names),
        b: `${text()}${random.pick(['', '.', '...', '. '])}`,
      })
    else if (kind === 17) yield call('model', { a: random.pick([...known, ...others]) })
    else if (kind === 18)
      yield flag(9)
        ? call('cut', {
            a: random.pick([...known, ...others]),
            b: random.pick(['a', 'é', '€', '😀', 'ab€', 'x😀é']),
            n: 5_000 + random.below(20_000),
          })
        : call('feedback', {
            a: random.pick([item(), message('user', `x<hook_prompt hook_run_id=\\"stop\\">`)]),
          })
    else if (kind === 19) {
      const name = random.pick(names)
      yield random.pick([
        () => call('effect', { a: name, also: flag(2), yes: flag(2) }),
        () => call('generic_effect', { a: name }),
        () => call('grok_effect', { a: name }),
        () => call('gemini_effect', { a: random.pick([name, ...others]) }),
      ])()
    } else if (kind === 20)
      yield call('generic_body', {
        a: flag(3) ? chat() : '',
        history: history(chat, true),
        options: generic(),
      })
    else if (kind === 21)
      yield call(random.pick(['generic_prompt', 'gemini_prompt']), {
        a: text(),
        files,
        options: around(),
      })
    else if (kind === 22) {
      const held = history(chat)
      yield random.pick([
        () => call('generic_hook', { a: text(), yes: flag(2) }),
        () =>
          call('generic_holds', {
            a: random.pick([
              quoted() || 'x',
              /"content":"(.+?)"}/.exec(held.join(','))?.[1] ?? 'y',
              'text',
            ]),
            history: held,
          }),
        () => call('generic_feedback', { a: chat() }),
      ])()
    } else if (kind === 23)
      yield call('grok_body', {
        a: last,
        history: history(grokItem),
        options: grok(),
        yes: flag(3),
      })
    else if (kind === 24)
      yield call('grok_prompt', {
        a: text(),
        files,
        options: { ...grok(), ...around() },
        yes: flag(2),
      })
    else if (kind === 25)
      yield flag(9)
        ? call('grok_request', {})
        : call('grok_summary', { a: text(), history: history(grokItem), options: grok() })
    else if (kind === 26)
      yield call('gemini_body', {
        a: step(),
        history: history(step, true),
        options: gemini(),
        yes: flag(3),
      })
    else
      yield random.pick([
        () => call('gemini_request', {}),
        () => call('gemini_notice', { a: text() || 'n' }),
        () => call('gemini_summary', { a: text() || 's', history: history(step) }),
        () => call('gemini_summary', { a: text() || 's', history: history(step) }),
      ])()
  }
}

/** A request over a history of `bytes`, as a long session holds it. */
export function long(bytes: number): object {
  const output = Harness.escape('const a = "x"\n'.repeat(700))
  const history: string[] = []
  for (let held = 0; held < bytes; held += output.length + 300)
    history.push(
      `{"type":"function_call","id":"fc_${held}","call_id":"c${held}","name":"exec_command","arguments":"{}"}`,
      `{"type":"function_call_output","id":"fco_s-${held}-0","call_id":"c${held}","output":"${output}"}`,
    )
  const env = { date: '2026-11-17', shell: 'bash', timezone: 'Etc/UTC', workdir: '/w' }
  return { history, options: { effort: 'low', env, model: 'gpt-6.3-astra', session_id: 's' } }
}
