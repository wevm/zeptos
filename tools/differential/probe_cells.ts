/**
 * Calls of the Code Mode cell loop: sessions of up to 60 events over generated scripts, reports and
 * nested results, each printed with the state it leaves, and the arguments, MCP results and content items
 * on their own. An answer picks one of the operations that are open, so a session reaches the states that
 * only some order of answers leads to.
 * @module
 */
import * as Harness from './internal/Harness.ts'
import type * as Module from './internal/Module.ts'
import type * as Random from './internal/Random.ts'

export const fields = []
export const prefix = Harness.prefix

const json = JSON.stringify
const numbers = [
  '0',
  '1',
  '7',
  '10000',
  '9999',
  '1000.0',
  '1.5',
  '1e3',
  '-1',
  '-0',
  '-0.0',
  '9007199254740991',
  '9007199254740992',
  '18446744073709551616',
  '99999999999999999999x',
] as const
const spelled = [
  '"7"',
  '" 12 "',
  '"1_0"',
  '"_1"',
  '"+3"',
  '"-0"',
  '"-5x"',
  '""',
  '"x1"',
  '"18446744073709551616"',
  '"184467440737095516160x"',
  'null',
  'true',
  '[1, "a"]',
  '{"a":1}',
  '"\\u0031"',
] as const
const pieces = [
  '{',
  '}',
  '[',
  ']',
  ',',
  ':',
  '"',
  '\\',
  '\\u',
  '\\ud83d',
  '\\ude00',
  'é',
  '😀',
  't',
  'nul',
  '-',
  '.',
  'e',
  '0',
  ' ',
  '\u0001',
  '\n',
  '\v',
] as const

export function* calls(random: Random.Random): Iterable<Module.Call> {
  const inputs = Harness.create(random)
  const { many, text } = inputs
  const flag = (n: number) => random.chance(n)
  const number = () =>
    flag(3)
      ? random.pick(numbers.slice(0, -1))
      : flag(2)
        ? random.pick(spelled)
        : String(random.below(30_000))
  /** `value` as it is, or with one fault. */
  const damaged = (value: string, often = 4): string => {
    if (!flag(often)) return value
    const at = random.below(value.length + 1)
    // The probe's own input is JSON, which holds no half of a pair.
    if (flag(2)) return value.slice(0, at).toWellFormed()
    return (
      value.slice(0, at) +
      random.pick(pieces) +
      value.slice(at + random.below(3))
    ).toWellFormed()
  }
  const object = (members: readonly string[]) => {
    const space = flag(6) ? random.pick([' ', '\n', '\t']) : ''
    return `${space}{${space}${members.join(`${space},${space}`)}${space}}${space}`
  }
  const script = () =>
    random.pick(['text(1)', 'await tools.Bash({})\n', text() || 'x', ' ', '', '\n\n'])
  const pragma = () =>
    `${random.pick(['', '', ' ', '\v'])}// @exec:${flag(5) ? '' : ' '}${damaged(object(many(3, () => `"${random.pick(['yield_time_ms', 'yield_time_ms', 'max_output_tokens', 'other', 'yield\\u005ftime_ms'])}":${number()}`)), 5)}${flag(7) ? random.pick(['', ' \v', '[]', '1']) : ''}`
  const source = () => (flag(2) ? script() : `${pragma()}${flag(9) ? '' : '\n'}${script()}`)
  const execInput = (claude: boolean) =>
    claude
      ? damaged(
          object([
            ...(flag(9)
              ? []
              : [`"code":${flag(12) ? number() : json(flag(3) ? source() : script())}`]),
            ...many(
              2,
              () => `"${random.pick(['yield_time_ms', 'max_output_tokens', 'x'])}":${number()}`,
            ),
            ...(flag(12) ? ['"code":"text(2)"'] : []),
          ]),
          12,
        )
      : json(source())
  const waitInput = (most = 6) =>
    damaged(
      object([
        ...(flag(12)
          ? []
          : [
              `"cell_id":${flag(6) ? number() : flag(2) ? random.below(most) + 1 : `"${random.below(most) + 1}"`}`,
            ]),
        ...(flag(2)
          ? [
              `"yield_time_ms":${flag(3) ? number() : random.pick(['0', '1000', '4000', '5000', '20000'])}`,
            ]
          : []),
        ...(flag(6) ? [`"max_tokens":${number()}`] : []),
        ...(flag(4)
          ? [`"terminate":${flag(9) ? number() : random.pick(['true', 'true', 'false'])}`]
          : []),
        ...(flag(9) ? [`"other":${number()}`] : []),
      ]),
      15,
    )

  const url = () =>
    random.pick([
      'data:image/png;base64,iVBO',
      'DATA:IMAGE/PNG;BASE64,iVBO',
      'Data:image/webp;base64,AA==',
      'data:image/svg+xml;base64,PHN2',
      'data:image/png;base64,ab==',
      'https://a.b/c.png',
      'data:,x',
      'data:application/pdf;base64,JVBE',
      'data;base64,AAAA',
      'data:;base64,AAAA',
      ' ',
      '',
    ])
  const printed = () =>
    flag(3)
      ? {
          image_url: url(),
          ...(flag(2) ? { detail: random.pick(['low', 'auto', '', ' ', 'a\nb']) } : {}),
          ...(flag(6) ? { text: 't' } : {}),
        }
      : flag(20)
        ? {}
        : { text: text(), ...(flag(9) ? { detail: null } : {}) }
  const image = () => ({
    ...(flag(9) ? {} : { data: random.pick(['iVBO', 'AA==', 'ab==', '"}']) }),
    ...(flag(9)
      ? {}
      : {
          mimeType: random.pick(['image/png', 'image/webp', 'IMAGE/PNG', 'application/pdf', 'a"b']),
        }),
  })
  const extra = () => ({
    ...(flag(4) ? { annotations: { priority: 1.5, audience: ['user'] } } : {}),
    ...(flag(4)
      ? {
          _meta: flag(3)
            ? null
            : { 'codex/imageDetail': random.pick(['low', 'auto', 'original', 'huge', 3]) },
        }
      : {}),
    ...(flag(5) ? { unknown: [1, { a: null }] } : {}),
  })
  const block = (): unknown => {
    const fields = random.pick([
      () => ({ text: text(), type: 'text' }),
      () => ({ type: 'text', ...(flag(3) ? { text: 7 } : { text: ' \n\v' }) }),
      () => ({ type: 'image', ...image() }),
      () => ({ type: 'audio', ...image() }),
      () => ({
        type: 'resource_link',
        uri: text(),
        name: flag(5) ? 3 : 'n"',
        ...(flag(2)
          ? { description: text(), title: 't', size: 1e21, icons: [1], mimeType: 'm' }
          : {}),
      }),
      () => ({
        type: 'resource',
        ...(flag(6)
          ? {}
          : {
              resource: flag(6)
                ? random.pick([null, 'r', [1]])
                : {
                    text: text(),
                    uri: 'u{}',
                    ...(flag(2) ? { blob: 'b', mimeType: 'm', other: 1, _meta: {} } : {}),
                  },
            }),
      }),
      () => ({ type: random.pick(['video', '', 3, null]), x: { y: [null, text()] } }),
    ])()
    return flag(20) ? random.pick([1, 'x', null, []]) : { ...fields, ...extra() }
  }
  const envelope = () => {
    const result = {
      ...(flag(9) ? {} : { content: flag(20) ? random.pick([null, {}, 'x']) : many(4, block) }),
      ...(flag(4)
        ? {
            structuredContent: random.pick([
              null,
              {},
              { a: text(), b: [1.5, -0, { c: 'é\u0002/' }] },
              'x',
              [],
            ]),
          }
        : {}),
      ...(flag(4) ? { isError: random.pick([true, true, false, 'true', null]) } : {}),
    }
    const members = [
      ...(flag(25)
        ? []
        : [
            `"result":${flag(25) ? 'null' : json(result).replaceAll('1.5', flag(3) ? '1.50e+2' : '1.5')}`,
          ]),
      ...(flag(5)
        ? []
        : [
            `"wall_us":${flag(12) ? number() : random.pick(['0', '99', '100', '12345', '10000000', '18446744073709551615', '-0'])}`,
          ]),
      ...(flag(20) ? [`"wall_us":1`] : []),
    ]
    return damaged(object(members), 20)
  }
  const content = () => {
    const item = () =>
      random.pick([
        () => `{"text":${json(text())},"type":"input_text"}`,
        () =>
          `{"detail":"auto","image_url":"${random.pick(['data:image/png;base64,iVBO', url()])}","type":"input_image"}`,
        () =>
          `{"file_data":"${random.pick(['data:application/pdf;base64,JVBE', url()])}","type":"input_file"}`,
      ])()
    return damaged(`{"content":[${[item(), ...many(3, item)].join(',')}]}`, 9)
  }
  const long = () => (flag(60) ? `a${random.pick(['', 'x', 'xy'])}${'é€😀 '.repeat(2000)}` : '')
  const process = () =>
    damaged(
      `Chunk ID: ${random.pick(['a21020', 'a"b', ''])}\nWall time: ${random.pick(['1.2500', '0.0092', '00.5', '.5', '1844674407370955161.96', '18446744073709551616.0', '12.96', '3.', '1.2.3', 'x.1'])} seconds\nProcess exited with code ${random.pick(['0', '17', '-1', '+2', '+-2', '1_0', '-9223372036854775808', '9223372036854775808', 'x'])}\nOriginal token count: ${random.pick(['1', '0', '-0', '-1', '18446744073709551615'])}\nOutput:\n${text()}${long()}`,
      15,
    )
  const result = () =>
    random.pick([
      () => text() + long(),
      process,
      process,
      () =>
        damaged(
          object([
            `"exit_code":${flag(4) ? random.pick(['-1', '1e2', 'null', '"0"', '9223372036854775808']) : random.below(3)}`,
            `"output":${json(text())}`,
            ...(flag(9) ? ['"exit_code":5'] : []),
          ]).trim(),
          9,
        ),
      () => `<tool_use_error>${text()}</tool_use_error>${flag(5) ? '.' : ''}`,
      content,
      envelope,
      envelope,
      () => '<tool_use_error></tool_use_error',
    ])()
  const tools = [
    'Bash',
    'Read',
    'Edit',
    'exec_command',
    'write_stdin',
    'apply_patch',
    'spawn_agent',
    'list_agents',
    'sh.command',
    'clock',
    'mcp__s__find',
    'ns.act',
    'ns__act',
    'get_x',
    '_x',
    'none"',
    'hands',
  ] as const
  const hosts = [
    ['clock', ''],
    ['mcp__s__find', 's'],
    ['ns__act', ''],
    ['get-x', ''],
    ['9x', 'nine"'],
    ['ns__other', 'ns'],
  ] as const

  const report = (next: () => number, clock: number) => {
    const members: string[] = []
    const add = (often: number, name: string, value: () => string) => {
      if (flag(often))
        members.push(
          `"${name}":${flag(60) ? random.pick(['null', '1', '"x"', '[1]', '{}']) : value()}`,
        )
    }
    add(
      2,
      'calls',
      () =>
        `[${many(3, () => {
          const timer = flag(4)
          return json({
            id: next(),
            tool: timer ? 'setTimeout' : random.pick(tools),
            input: timer
              ? random.pick(['0', '250', '-1', '', '+7'])
              : flag(12)
                ? random.pick(['"s"', '[]'])
                : json({
                    command: text(),
                    ...(flag(2) ? { description: flag(5) ? random.pick([null, 3]) : text() } : {}),
                  }),
            ...(flag(4) ? { operation_id: random.pick([null, 'op"1']) } : {}),
            ...(timer || flag(5) ? { timer } : {}),
            ...(flag(9) ? { unknown: 1 } : {}),
          })
        }).join(',')}]`,
    )
    add(6, 'cleared', () => json(many(3, () => 1 + random.below(Math.max(next() - 1, 1)))))
    add(3, 'output', () => json(many(4, printed)))
    add(4, 'stores', () =>
      json(many(3, () => ({ key: random.pick(['a', 'b', 'é"']), value: json(text()) }))),
    )
    add(9, 'yield', () => random.pick(['true', 'true', 'false']))
    add(5, 'error', () => random.pick([json(text()), 'null']))
    add(2, 'now', () => String(clock))
    add(4, 'answers', () =>
      random.pick([
        '[]',
        '[{"call":1,"value":null}]',
        '[ {"call":2} , {"a":"]"}]',
        'null',
        '[ ]',
        '"x"',
      ]),
    )
    add(3, 'deterministic', () => random.pick(['{"seed":1,"now":5}', 'null', '{ }']))
    const whole = flag(40)
      ? damaged(object(members), 1).replaceAll('\n', ' ')
      : object(members).replaceAll('\n', ' ')
    return whole + (flag(3) ? `\n${random.pick(['c25hcA==', '', 'AAAA\nx'])}` : '')
  }

  const session = (size: number) => {
    const claude = flag(2)
    const offered = hosts.filter(() => flag(2))
    let index = 0
    let id = 0
    let clock = 1_000
    const event = (): object => {
      clock += random.pick([0, 0, 40, 60, 1_000, 5_000, 11_000])
      const kind = random.below(40)
      const call = (name: string, input: string) => ({
        do: 'call',
        n: index++,
        name,
        call_id: random.pick(['call_1', 'call_"2', 'c']),
        input,
        now: clock,
      })
      if (kind < 6) return call('exec', execInput(claude))
      if (kind < 10) return call('wait', waitInput())
      if (kind === 10)
        return flag(3)
          ? call(random.pick(['Bash', 'a-b', '9x', 'x"', '']), '{}')
          : { do: 'stray', n: random.below(9), report: '{}' }
      if (kind === 11) return { do: 'preempt' }
      if (kind === 12) return { do: 'release', n: random.below(index + 1) }
      if (kind === 13) return flag(4) ? { do: 'end' } : { do: 'take' }
      if (kind === 14)
        return {
          do: 'merge',
          hand: random.pick(['', 'h']),
          key: random.pick(['a', 'b']),
          value: json(flag(90) ? '😀'.repeat(random.pick([200_000, 262_000, 400_000])) : text()),
        }
      if (kind === 15)
        return flag(9) ? { do: 'clear' } : { do: 'hand', hand: random.pick(['', 'h']) }
      if (kind === 16)
        return {
          do: 'thaw',
          cut: {
            id: 1 + random.below(9),
            call_id: 'call_"9',
            ...(flag(3)
              ? {
                  snapshot: 'c25hcA==',
                  ...(flag(2) ? { start: '{"id":"call_9","source":"x"}' } : {}),
                }
              : { start: '{"id":"call_9","source":"x"}' }),
            ...(flag(2) ? { answers: '[{"call":1}]' } : {}),
            ...(flag(2) ? { output: damaged(json(many(3, printed)), 5) } : {}),
          },
        }
      if (kind === 17) return { do: 'take' }
      const status = flag(5) ? random.pick([1, 1, 2, 3]) : 0
      return {
        do: 'answer',
        n: random.below(20),
        status,
        report: report(() => ++id, clock),
        result: result(),
        clock: flag(20) ? random.pick(['', 'x', '-5']) : String(clock),
      }
    }
    return {
      yes: claude,
      serial: flag(4) ? 7 : 0,
      agents: flag(2),
      harness_tools: !flag(4),
      host_names: offered.map((host) => host[0]),
      host_servers: offered.slice(0, flag(6) ? 1 : 9).map((host) => host[1]),
      host_waits: offered.map(() => (flag(3) ? 'yes' : '')),
      all_tools: flag(2) ? '[{"name":"a\\"b"}]' : '',
      snapshots: flag(2),
      lost_below: random.pick([0, 0, 3, 9]),
      limit: random.pick([8, 8, 1, 2, 3]),
      events: Array.from({ length: size }, event),
    }
  }

  /** A session of one cell that calls one tool, whose answers have the shape of that tool's results. */
  const focused = () => {
    const claude = flag(2)
    const [tool, answer] = random.pick([
      [
        claude ? 'Bash' : 'exec_command',
        () => (claude ? json({ exit_code: random.below(3), output: text() }) : process()),
      ],
      [claude ? 'Read' : 'write_stdin', () => (claude ? content() : process())],
      ['mcp__s__find', envelope],
      ['spawn_agent', () => damaged(json({ agent_id: text() }), 5)],
      ['clock', () => text() + 'é€😀 x'.repeat(random.pick([0, 0, 1, 1_600]))],
    ] as const)
    const big = flag(25) ? '😀"é'.repeat(random.pick([2_000, 40_000, 90_000])) : ''
    let id = 0
    let clock = 0
    const reply = (calls: number) => {
      const ends = calls === 0 && flag(3)
      return {
        do: 'answer',
        // The first operation is the cell's, and then the observer's timer stands before the others.
        n: id === 0 ? 0 : flag(5) ? random.below(4) : 1,
        status: ends ? random.pick([1, 1, 2]) : 0,
        report: json({
          calls: Array.from({ length: calls }, () => ({
            id: ++id,
            input: json({ description: text() }),
            tool,
          })),
          now: clock,
          ...(flag(4) ? { output: many(2, () => ({ text: text() + big })) } : {}),
          ...(flag(4)
            ? {
                stores: many(3, () => ({
                  key: random.pick(['a', 'b']),
                  value: json(text() + big),
                })),
              }
            : {}),
          ...(ends && flag(2) ? { error: text() } : {}),
          ...(flag(3) ? { deterministic: { seed: 1 }, answers: [{ call: 1 }] } : {}),
        }),
        result: answer(),
        clock: String((clock += random.pick([0, 50, 5_000]))),
      }
    }
    const input = claude
      ? '{"code":"x","yield_time_ms":1000}'
      : json('// @exec: {"yield_time_ms":1000}\nx')
    return {
      yes: claude,
      agents: true,
      harness_tools: true,
      host_names: ['clock', 'mcp__s__find'],
      host_servers: ['', 's'],
      host_waits: [flag(3) ? 'yes' : '', ''],
      snapshots: flag(2),
      events: [
        { do: 'call', n: 0, name: 'exec', call_id: 'c', input, now: 0 },
        ...Array.from({ length: 4 + random.below(14) }, (_, i) =>
          flag(6)
            ? random.pick([
                { do: 'take' },
                {
                  do: 'call',
                  n: i + 1,
                  name: 'wait',
                  call_id: 'w',
                  input: `{"cell_id":1,"terminate":${flag(3)}}`,
                  now: clock,
                },
                { do: 'call', n: i + 1, name: 'exec', call_id: 'c', input, now: clock },
              ])
            : reply(i === 0 ? 1 + random.below(4) : flag(4) ? 1 : 0),
        ),
      ],
    }
  }

  while (true) {
    const kind = random.below(15)
    const call = Harness.call
    if (kind < 4) yield call('run', session(10 + random.below(50)))
    else if (kind < 6) {
      const claude = flag(2)
      yield call('run', {
        yes: claude,
        harness_tools: true,
        events: [{ do: 'call', name: 'exec', call_id: 'c', input: execInput(claude), now: 5 }],
      })
    } else if (kind < 8)
      yield call('wait', {
        a: flag(20)
          ? random.pick(['', ' ', '[', '"', '"a', 'tru', 'x', '-', '1'])
          : damaged(waitInput(), 2),
      })
    else if (kind < 10)
      yield call('frame', { a: envelope(), b: random.pick(['s', 'a"b']), yes: flag(2), also: true })
    else if (kind === 10) yield call('blocks', { a: content() })
    else if (kind > 11) yield call('run', focused())
    else
      yield call('nested_tool', {
        a: random.pick([
          ...tools,
          'Write',
          'TaskStop',
          'web__run',
          'runners',
          'image_gen__imagegen',
          'submit_result',
        ]),
        yes: flag(2),
        also: flag(2),
      })
  }
}
