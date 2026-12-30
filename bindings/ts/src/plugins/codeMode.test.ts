/**
 * Code Mode, the default, against native `zeptos exec --orchestration code-mode`: the codex fixture
 * whose `exec` cell runs `echo hi` through `tools.exec_command` replays once through the
 * TypeScript host on the wasm engine, and once through `zeptos`, each with its cells in a Zembed
 * sandbox. Both must send identical requests, with each measured time and random chunk id
 * named. The same holds for a cell that yields to a `wait`, and for the claude harness's cells,
 * whose nested calls are the Claude tools. A session with `orchestration: 'direct'` offers the
 * direct catalog, and the `codeMode()` plugin on another harness, or without the workspace, is
 * refused.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client, Plugin, type Session } from 'zeptos'
import { codeMode, sandbox, workspace } from 'zeptos/plugins'
import { anthropic, openai } from 'zeptos/providers'
import * as Replay from '../../test/Replay.js'
import { tools } from '../../test/Tools.js'

const root = new URL('../../../../', import.meta.url)

/** Every request body `fn` sends against the cell fixture, with machine facts and times named. */
async function bodies(
  fn: (options: { baseUrl: string; work: string }) => Promise<void>,
  fixture = 'zeptos/codex-cell.json',
) {
  const work = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-cm-')))
  const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-rec-'))
  try {
    const server = await Replay.start({ fixture, mode: 'script', record })
    await fn({ baseUrl: server.url, work })
    await server.close()
    const names = (await Fs.readdir(record)).sort()
    return Promise.all(
      names.map(async (name) => {
        const entry = JSON.parse(await Fs.readFile(Path.join(record, name), 'utf8')) as {
          body: string
        }
        const body = JSON.parse(entry.body) as {
          client_metadata?: { session_id: string }
          metadata?: { user_id: string }
        }
        // A Responses body names the session in `client_metadata`, and a Messages body names it
        // and the device in `metadata.user_id`.
        const ids = body.metadata
          ? (JSON.parse(body.metadata.user_id) as { device_id: string; session_id: string })
          : undefined
        const session = body.client_metadata?.session_id ?? ids?.session_id ?? '<session>'
        return Replay.undated(Replay.spawnSessions(entry.body))
          .replaceAll(session, '<session>')
          .replaceAll(ids?.device_id || '<device>', '<device>')
          .replaceAll(work, '<workdir>')
          .replace(/<timezone>[^<]*<\/timezone>/, '<timezone><tz></timezone>')
          .replace(/\\nWall time \d+\.\d seconds\\nOutput:/g, '\\nWall time <t> seconds\\nOutput:')
          .replace(/, running for \d+\.\d s/g, ', running for <t> s')
      }),
    )
  } finally {
    await Fs.rm(work, { force: true, recursive: true })
    await Fs.rm(record, { force: true, recursive: true })
  }
}

/** Runs the fixture's prompt on a codex session, or a claude one, of a client with `plugins`. */
async function run(baseUrl: string, options: run.Options) {
  const harness = options.harness ?? 'codex'
  const plugins = options.plugins
  const client = Client.create({
    defaults: [],
    plugins,
    providers: [
      harness === 'codex'
        ? openai({ apiKey: 'sk-test', baseUrl })
        : anthropic({ apiKey: 'sk-test', baseUrl }),
    ],
  })
  const session = await client.session.create({
    harness,
    model: harness === 'codex' ? 'custom-gpt' : 'custom-claude',
  })
  const finished = await session.wait(
    await session.send({ prompt: harness === 'codex' ? 'say hi' : 'run it' }),
  )
  await client.dispose()
  return finished
}

declare namespace run {
  type Options = {
    /** The session's harness. @default 'codex' */
    harness?: 'claude' | 'codex' | undefined
    /** The client's plugins. */
    plugins: Parameters<typeof Client.create>[0]['plugins']
  }
}

describe('codeMode', () => {
  /** Runs `fixture` on native `zeptos` and on the TypeScript host, and returns both bodies. */
  async function both(fixture: string, harness: 'claude' | 'codex' = 'codex') {
    const zeptos = await bodies(async (options) => {
      const env: NodeJS.ProcessEnv = { ...process.env }
      for (const name of [
        'ANTHROPIC_API_KEY',
        'OPENAI_API_KEY',
        'ZEPTOS_ANTHROPIC_BASE_URL',
        'ZEPTOS_OPENAI_BASE_URL',
      ])
        delete env[name]
      const prefix = harness === 'codex' ? 'ZEPTOS_OPENAI' : 'ZEPTOS_ANTHROPIC'
      env[`${prefix}_API_KEY`] = 'sk-test'
      env[`${prefix}_BASE_URL`] = options.baseUrl
      const [model, prompt] =
        harness === 'codex' ? ['custom-gpt', 'say hi'] : ['custom-claude', 'run it']
      const result = ChildProcess.spawnSync(
        Path.join(root.pathname, 'zig-out/bin/zeptos'),
        ['exec', '--ephemeral', '--orchestration', 'code-mode', '-m', model!, prompt!],
        { cwd: options.work, encoding: 'utf8', env },
      )
      expect(result.status, result.stderr).toBe(0)
      expect(result.stdout).toBe('Done.\n')
    }, fixture)

    const wasm = await bodies(async (options) => {
      // Without the plugin, as Code Mode is the default.
      const finished = await run(options.baseUrl, {
        harness,
        plugins: [workspace({ root: options.work })],
      })
      expect(finished.result?.ok?.message).toBe('Done.')
    }, fixture)
    return { wasm, zeptos }
  }

  test('behavior: an exec cell runs its nested call as native zeptos runs it', async () => {
    const { wasm, zeptos } = await both('zeptos/codex-cell.json')

    expect(wasm).toStrictEqual(zeptos)
    // The cell's text item is the command's output, read from exec_command's structured result,
    // as the golden records (tests/golden/codex-code-cell).
    expect(wasm[1]).toContain(
      '"output":[{"type":"input_text","text":"Script completed\\nWall time <t> ' +
        'seconds\\nOutput:\\n"},{"type":"input_text","text":"hi\\n"}]',
    )
  })

  test('zero checks and the defaults finish the loop that exhausts 1,000 checks', async () => {
    const fixture = 'zeptos/codex-cell-loop.json'
    const { wasm, zeptos } = await both(fixture)
    const sent = await bodies(async (options) => {
      await run(options.baseUrl, {
        plugins: [codeMode(), sandbox({ interruptChecks: 0 }), workspace({ root: options.work })],
      })
    }, fixture)

    expect(wasm).toStrictEqual(zeptos)
    expect(sent).toStrictEqual(wasm)
    expect(sent[1]).toContain('Script completed')
  })

  test(
    'behavior: in ask mode the exec call is permitted once, for its nested calls too, and ' +
      'the cell runs',
    async () => {
      const permitted: string[] = []
      await bodies(async (options) => {
        const client = Client.create({
          defaults: [],
          permissionMode: 'ask',
          permit: (call) => {
            permitted.push(call.name)
          },
          plugins: [codeMode(), workspace({ root: options.work })],
          providers: [openai({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
        })
        const session = await client.session.create({ harness: 'codex', model: 'custom-gpt' })
        const finished = await session.wait(await session.send({ prompt: 'say hi' }))
        await client.dispose()
        expect(finished.result?.ok?.message).toBe('Done.')
      })
      expect(permitted).toStrictEqual(['exec'])
    },
  )

  test(
    'behavior: a steer during a host tool a cell called yields the cell, which the tool then ' +
      'completes for a wait',
    async () => {
      const answers: string[] = []
      const sent = await bodies(async (options) => {
        let session: Session.Session | undefined
        const client = Client.create({
          defaults: [],
          plugins: [
            workspace({ root: options.work }),
            tools({
              // The prompt is steered while the cell waits on this call.
              call: async () => {
                await session!.send({ prompt: 'Also say hi', requestId: 'r2', steer: true })
                answers.push(await session!.steer({ requestId: 'r2' }))
                return 'Sunny, 21 C'
              },
              definitions: [
                {
                  description: 'Returns the weather in a city.',
                  inputSchema: { properties: { city: { type: 'string' } }, type: 'object' },
                  name: 'weather',
                },
              ],
            }),
          ],
          providers: [anthropic({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
        })
        session = await client.session.create({ harness: 'claude', model: 'custom-claude' })
        const finished = await session.wait(await session.send({ prompt: 'run it' }))
        await client.dispose()
        expect(finished.result?.ok?.message).toBe('Done.')
      }, 'zeptos/claude-cell-tool-steer.json')

      expect(answers).toStrictEqual(['steered'])
      // The steer yields the exec at once, as it yields a cell waiting on a harness tool, and the
      // next model call reads it after the yield.
      expect(sent[1]).toContain(
        '"content":[{"type":"text","text":"Script running with cell ID 1\\nWall time <t> ' +
          'seconds\\nOutput:\\n"},{"type":"text","text":"The script printed nothing since the ' +
          'last yield.\\nNested calls still running:\\n- weather, running for <t> s"}]',
      )
      expect(sent[1]).toContain('{"type":"text","text":"Also say hi"}')
      expect(sent[2]).toContain(
        '"content":[{"type":"text","text":"Script completed\\nWall time <t> ' +
          'seconds\\nOutput:\\n"},{"type":"text","text":"Sunny, 21 C"}]',
      )
    },
  )

  test('behavior: a cell that throws fails with its text and the script error', async () => {
    const { wasm, zeptos } = await both('zeptos/codex-cell-error.json')

    expect(wasm).toStrictEqual(zeptos)
    expect(wasm[1]).toContain(
      '"output":[{"type":"input_text","text":"Script failed\\nWall time <t> ' +
        'seconds\\nOutput:\\n"},{"type":"input_text","text":"a"},{"type":"input_text",' +
        '"text":"Script error:\\nError: boom',
    )
  })

  test(
    'behavior: a stored value reaches the next cell, and an image is an output item, as ' +
      'native zeptos runs them',
    async () => {
      const { wasm, zeptos } = await both('zeptos/codex-cell-store.json')

      expect(wasm).toStrictEqual(zeptos)
      // The first cell stores `seen` and prints an image, and the second loads `seen` (Codex's
      // `store`, `load`, and `image`, code-mode-runtime/src/runtime/callbacks.rs at c376cf73).
      expect(wasm[1]).toContain(
        '"output":[{"type":"input_text","text":"Script completed\\nWall time <t> ' +
          'seconds\\nOutput:\\n"},{"type":"input_image","image_url":"data:image/png;base64,' +
          'iVBORw0KGgo=","detail":"high"},{"type":"input_text","text":"stored"}]',
      )
      expect(wasm[2]).toContain(
        '"call_id":"call_zcCell2","output":[{"type":"input_text","text":"Script completed\\nWall ' +
          'time <t> seconds\\nOutput:\\n"},{"type":"input_text","text":"2"}]',
      )
    },
  )

  test(
    'behavior: a cell awaits a timer, a cleared timer never runs, and a pending one keeps ' +
      'nothing alive, as native zeptos runs them',
    async () => {
      const { wasm, zeptos } = await both('zeptos/codex-cell-timer.json')

      expect(wasm).toStrictEqual(zeptos)
      // Codex's `setTimeout` and `clearTimeout` (code-mode-runtime/src/runtime/timers.rs at
      // c376cf73): only the awaited timer's text prints, and no timer is named as a nested call.
      expect(wasm[1]).toContain(
        '"output":[{"type":"input_text","text":"Script completed\\nWall time <t> ' +
          'seconds\\nOutput:\\n"},{"type":"input_text","text":"waited"}]',
      )
    },
  )

  test('behavior: an exec yields to a wait, and a wait terminates a cell or finds none', async () => {
    const { wasm, zeptos } = await both('zeptos/codex-cell-wait.json')

    expect(wasm).toStrictEqual(zeptos)
    // The golden's outputs (tests/golden/codex-code-wait): the yield while the command
    // runs, the wait that takes the cell's end, the second cell's yield, its termination, and a
    // wait on a cell that never lived.
    expect(wasm[1]).toContain(
      '"output":[{"type":"input_text","text":"Script running with cell ID 1\\nWall time <t> ' +
        'seconds\\nOutput:\\n"},{"type":"input_text","text":"The script printed nothing ' +
        'since the last yield.\\nNested calls still running:\\n- exec_command, running for ' +
        '<t> s"}]',
    )
    expect(wasm[2]).toContain(
      '"call_id":"call_zcWait","output":[{"type":"input_text","text":"Script completed\\nWall ' +
        'time <t> seconds\\nOutput:\\n"},{"type":"input_text","text":"hi\\n"}]',
    )
    expect(wasm[3]).toContain(
      '"output":"Script running with cell ID 2\\nWall time <t> seconds\\nOutput:\\n"',
    )
    expect(wasm[4]).toContain('"output":"Script terminated\\nWall time <t> seconds\\nOutput:\\n"')
    expect(wasm[5]).toContain(
      '"output":"Script failed\\nWall time <t> seconds\\nOutput:\\nexec cell 9 not found"',
    )
  })

  test(
    'behavior: a claude cell runs the Claude tools, and a top-level call is refused, as ' +
      'native zeptos runs them',
    async () => {
      const { wasm, zeptos } = await both('zeptos/claude-cell.json', 'claude')

      expect(wasm).toStrictEqual(zeptos)
      // The golden's results (tests/golden/claude-code-cell): the nested Bash call's JSON
      // value, with stderr apart and no error for its exit code, then the refusal of Bash at the
      // top level.
      expect(wasm[1]).toContain(
        '\\"failed\\":{\\"stdout\\":\\"\\",\\"stderr\\":\\"oops\\\\n\\",\\"exit_code\\":3,' +
          '\\"interrupted\\":false,',
      )
      expect(wasm[2]).toContain(
        '"content":"Bash is not a top-level tool, and nothing ran. The top-level tools are exec ' +
          'and wait. Call Bash inside exec through the global tools object: `await ' +
          'tools.Bash(...)`.","is_error":true',
      )
    },
  )

  test('behavior: a claude exec yields to a wait as native zeptos does', async () => {
    const { wasm, zeptos } = await both('zeptos/claude-cell-wait.json', 'claude')

    expect(wasm).toStrictEqual(zeptos)
    expect(wasm[1]).toContain('- Bash (Sleep), running for <t> s"}]')
    expect(wasm[5]).toContain(
      '"content":"Script failed\\nWall time <t> seconds\\nOutput:\\nexec cell 9 not found",' +
        '"is_error":true',
    )
  })

  test('behavior: a cancel during a nested call ends the request cancelled', async () => {
    const work = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-cm-')))
    const server = await Replay.start({ fixture: 'zeptos/codex-cell-sleep.json', mode: 'script' })
    try {
      // The workspace forwards each call to the real one, and marks when the cell's nested
      // `exec_command` with `sleep 30` reaches it. The cancel then stops both.
      const real = workspace({ root: work })
      const { promise: nested, resolve: reached } = Promise.withResolvers<void>()
      const watched = Plugin.from({
        async config(context) {
          const configuration = await real.config!(context)
          const inner = configuration.workspace!
          return {
            ...configuration,
            workspace: {
              ...inner,
              run: (call) => {
                if (call.name === 'exec_command') reached()
                return inner.run(call)
              },
            },
          }
        },
        id: 'workspace',
      })
      const client = Client.create({
        defaults: [],
        plugins: [codeMode(), watched],
        providers: [openai({ apiKey: 'sk-test', baseUrl: server.url })],
      })
      const session = await client.session.create({ harness: 'codex', model: 'custom-gpt' })
      const request = await session.send({ prompt: 'say hi' })
      await nested
      const began = Date.now()
      await session.cancel(request)
      const finished = await session.wait(request)
      expect(finished.status).toBe('cancelled')
      expect(Date.now() - began).toBeLessThan(10_000)
      await client.dispose()
    } finally {
      await server.close()
      await Fs.rm(work, { force: true, recursive: true })
    }
  })

  test(
    "behavior: with `orchestration: 'direct'`, " + 'the codex harness offers its direct catalog',
    async () => {
      const sent = await bodies(async (options) => {
        const client = Client.create({
          defaults: [],
          plugins: [workspace({ root: options.work })],
          providers: [openai({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
        })
        const session = await client.session.create({
          harness: 'codex',
          model: 'custom-gpt',
          orchestration: 'direct',
        })
        // The fixture's exec call names no tool of the direct catalog, so the call fails.
        const finished = await session.wait(await session.send({ prompt: 'say hi' }))
        await client.dispose()
        expect(finished.result?.ok?.message).toBe('Done.')
      })

      expect(sent[0]).toContain('"name":"exec_command"')
      expect(sent[0]).not.toContain('"name":"exec"')
      expect(sent[1]).not.toContain('Script completed')
    },
  )

  test('error: a host tool whose global name a nested tool or another host tool has', async () => {
    const work = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-cm-'))
    try {
      // `a-b` and `a_b` are both `tools.a_b` in a cell. Every nested tool of the claude harness is
      // a top-level tool too, so a host tool with its name is refused in both modes.
      for (const names of [['a-b', 'a_b']]) {
        const client = Client.create({
          defaults: [],
          plugins: [
            workspace({ root: work }),
            tools({
              call: () => 'x',
              definitions: names.map((name) => ({
                description: 'd',
                inputSchema: { type: 'object' },
                name,
              })),
            }),
          ],
          providers: [anthropic({ apiKey: 'sk-test', baseUrl: 'http://127.0.0.1:9' })],
        })
        await expect(client.session.create({ model: 'custom-claude' })).rejects.toMatchObject({
          code: 'invalid-command',
        })
        // Direct calls name each tool as the host does, so the names do not meet.
        const direct = await client.session.create({
          model: 'custom-claude',
          orchestration: 'direct',
        })
        expect(direct.status).not.toBe('closed')
        await client.dispose()
      }
    } finally {
      await Fs.rm(work, { force: true, recursive: true })
    }
  })

  test('behavior: each session of a client has its own sandbox files', async () => {
    // Each cell reads a file before it writes it, so a sandbox the sessions shared would show the
    // second cell the first cell's file.
    const sent = await bodies(async (options) => {
      const client = Client.create({
        defaults: [],
        plugins: [codeMode()],
        providers: [openai({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
      })
      for (const id of ['first', 'second']) {
        const session = await client.session.create({ harness: 'codex', id, model: 'custom-gpt' })
        await session.wait(await session.send({ prompt: 'say hi' }))
      }
      await client.dispose()
    }, 'zeptos/codex-cell-private.json')

    const seen = sent.map((body) => /seen (none|written)/.exec(body)?.[0])
    expect(seen).toStrictEqual([undefined, 'seen none', undefined, 'seen none'])
  })

  test('behavior: the default plugins run Code Mode without a workspace, or direct calls', async () => {
    // A Worker's defaults: no workspace, the default sandbox, and the default Code Mode.
    const sent = await bodies(async (options) => {
      const client = Client.create({
        defaults: [sandbox(), codeMode()],
        providers: [openai({ apiKey: 'sk-test', baseUrl: options.baseUrl })],
      })
      const session = await client.session.create({ harness: 'codex', model: 'custom-gpt' })
      await session.wait(await session.send({ prompt: 'say hi' }))
      // The default Code Mode never refuses a harness that cannot run it.
      const plain = await client.session.create({ harness: 'plain', model: 'custom-gpt' })
      expect(plain.status).not.toBe('closed')
      await client.dispose()
    }, 'zeptos/codex-cell-private.json')

    expect(/seen (none|written)/.exec(sent[1] ?? '')?.[0]).toBe('seen none')
  })

  test('error: needs the codex or claude harness', async () => {
    const client = Client.create({
      defaults: [],
      plugins: [codeMode()],
      providers: [openai({ apiKey: 'sk-test', baseUrl: 'http://127.0.0.1:9' })],
    })
    await expect(
      client.session.create({ harness: 'plain', model: 'custom-gpt' }),
    ).rejects.toThrowErrorMatchingInlineSnapshot(
      `[Session.InvalidOptionError: The option \`harness\` needs to be \`codex\` or \`claude\` with Code Mode.]`,
    )
  })
})
