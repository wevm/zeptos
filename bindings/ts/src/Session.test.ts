/**
 * Sessions on the wasm engine against `zeptos-mock`: every case of `tests/replay/cases.json`, which
 * `zig build replay` also runs on the native engine, then queueing, steering, cancelling, waiting
 * and disposing.
 * @module
 */
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client, type Event, Plugin, Session, Store } from 'zeptos'
import { hand, sandbox, workspace } from 'zeptos/plugins'
import { anthropic, openai, openaiCompatible, xai } from 'zeptos/providers'
import * as Differential from '../test/Differential.js'
import * as Replay from '../test/Replay.js'
import * as Scenario from '../test/Scenario.js'
import { tools } from '../test/Tools.js'

const prompts = ['ping', 'again', 'and once more']

describe('create', () => {
  test('returns the open session of an id, and a new one once it is disposed', async () => {
    const client = Client.create({ providers: [anthropic()] })

    const options = { id: 'a', resourceId: 'room/1' }
    const session = await client.session.create(options)
    expect(await client.session.create(options)).toBe(session)
    await expect(client.session.create({ id: 'a', resourceId: 'room/2' })).rejects.toMatchObject({
      code: 'unsupported',
    })
    expect([...client.sessions.keys()]).toStrictEqual(['a'])

    await session.dispose()
    expect(session.status).toBe('closed')
    expect([...client.sessions.keys()]).toStrictEqual([])
    expect(await client.session.create({ id: 'a' })).not.toBe(session)
    await client.dispose()
  })

  test('holds the lease on a store the host passed, and disposes once another process takes it', async () => {
    const store = Store.memory()
    const providers = [anthropic({ apiKey: 'fixture', baseUrl: 'http://127.0.0.1:9' })]
    const session = await Client.create({ providers, store }).session.create({
      id: 's1',
      leaseMs: 300,
    })
    // X1: a second process on the store cannot run the session, with `inbox` or without it.
    await expect(Client.create({ providers, store }).session.create({ id: 's1' })).rejects.toThrow(
      Session.LeaseHeldError,
    )

    // Another process writes its lease row, as one does once a stalled owner's term ran out, and
    // the owner reads it at its next renewal and stops before it acts again.
    const closed = new Promise((resolve) => session.once('status', resolve))
    const takeover = JSON.stringify({ lease: 'other', open: [], until: Date.now() + 60_000 })
    for (;;) {
      const length = (await store.read('inbox/s1', 0, 1000)).length
      try {
        await store.append('inbox/s1', length, [takeover])
        break
      } catch (error) {
        if (!(error instanceof Store.ConflictError)) throw error
      }
    }
    expect(await closed).toBe('closed')
    await expect(session.send({ prompt: 'ping' })).rejects.toThrow(Session.ClosedError)
  })

  test('throws for a provider the client does not have', async () => {
    const client = Client.create({ providers: [anthropic()] })

    // The type rejects an id the client lacks, so the cast reaches the runtime check.
    await expect(
      Session.create(client, { provider: 'openai' as 'anthropic' }),
    ).rejects.toThrowErrorMatchingInlineSnapshot(
      `[Session.InvalidOptionError: The option \`provider\` names no provider of the client.]`,
    )
  })

  test("throws Zembed's refusal of a sandbox image or heap, not a session without cells", async () => {
    // A default session falls back to direct calls when no cell can run, so only a refusal the
    // session recognizes reaches the host.
    const create = (options: sandbox.Options) =>
      Client.create({
        plugins: [sandbox(options)],
        providers: [openai({ apiKey: 'fixture' })],
      }).session.create({ harness: 'codex', model: 'gpt-5-codex' })

    await expect(create({ image: new Uint8Array(64) })).rejects.toMatchObject({
      code: 'invalid-image',
      name: 'Runtime.HostError',
    })
    await expect(create({ memoryBytes: 1 })).rejects.toMatchObject({
      code: 'limit',
      name: 'Runtime.HostError',
    })
  })

  test('leaves out the reasoning of another `openaiCompatible` server when a session reopens', async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-reasoning-'))
    const store = Store.memory()
    for (const fixture of ['zeptos/generic-reasoning.json', 'zeptos/generic-ping.json']) {
      const server = await Replay.start({ fixture, record })
      const client = Client.create({
        providers: [openaiCompatible({ baseUrl: server.url })],
        store,
      })
      const session = await client.session.create({
        harness: 'generic',
        id: 's',
        model: 'custom-chat',
      })
      const finished = await session.wait(await session.send({ prompt: 'ping' }))
      expect(finished.status).toBe('completed')
      await client.dispose()
    }

    // The second server's mock wrote its request over the first one's.
    const { body } = await Replay.request(record, 0)
    const { messages } = body as { messages: readonly { role: string }[] }
    const replies = messages.filter((message) => message.role === 'assistant')
    expect(replies.map((message) => Object.keys(message).toSorted())).toStrictEqual([
      ['content', 'role', 'tool_calls'],
      ['content', 'role'],
    ])
  })

  test('refuses to reopen on grok a session saved on generic, until it names generic', async () => {
    const server = await Replay.start({ fixture: 'zeptos/generic-ping.json' })
    const client = Client.create({
      providers: [xai({ apiKey: 'fixture', baseUrl: server.url })],
      store: Store.memory(),
    })
    const saved = { harness: 'generic', id: 's', model: 'grok-4.7' } as const
    const session = await client.session.create(saved)
    const finished = await session.wait(await session.send({ prompt: 'ping' }))
    expect(finished.status).toBe('completed')
    await session.dispose()

    await expect(client.session.create({ id: 's', model: 'grok-4.7' })).rejects.toMatchObject({
      code: 'conflict',
      name: 'Session.CommandError',
    })
    // The refusal changes nothing in the store.
    const again = await client.session.create(saved)
    expect(again.id).toBe('s')
    await client.dispose()
  })

  test("frames a plugin's rules as Codex does, and a reopened session sends only a change", async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-rules-'))
    const server = await Replay.start({ fixture: 'zeptos/codex-ping.json', mode: 'script', record })
    const store = Store.memory()
    const environment = {
      isGit: false,
      osVersion: '',
      platform: 'linux',
      shell: 'bash',
      workdir: '/',
    }
    // The same rules twice, others, none twice, and the first again.
    for (const instructions of ['Use tabs.', 'Use tabs.', 'Use spaces.', '', '', 'Use tabs.']) {
      const plain = Plugin.from({
        config: () => ({
          workspace: {
            environment,
            rules: async () => ({ instructions, skills: '' }),
            run: () => Promise.reject(new Error('This turn calls no tool.')),
          },
        }),
        id: 'plain',
      })
      const client = Client.create({
        plugins: [plain],
        providers: [openai({ apiKey: 'sk-test', baseUrl: server.url })],
        store,
      })
      const session = await client.session.create({
        harness: 'codex',
        id: 's',
        model: 'custom-gpt',
        orchestration: 'direct',
      })
      await session.wait(await session.send({ prompt: 'ping' }))
      await client.dispose()
    }

    const { body } = await Replay.request(record, 5)
    const texts = (body as { input: { content?: { text: string }[] }[] }).input
      .map((item) => item.content?.[0]?.text ?? '')
      .filter((text) => text.startsWith('# AGENTS.md instructions'))
    expect(texts).toMatchInlineSnapshot(`
      [
        "# AGENTS.md instructions

      <INSTRUCTIONS>
      Use tabs.
      </INSTRUCTIONS>",
        "# AGENTS.md instructions

      <INSTRUCTIONS>
      These AGENTS.md instructions replace all previously provided AGENTS.md instructions.

      Use spaces.
      </INSTRUCTIONS>",
        "# AGENTS.md instructions

      <INSTRUCTIONS>
      The previously provided AGENTS.md instructions no longer apply.
      </INSTRUCTIONS>",
        "# AGENTS.md instructions

      <INSTRUCTIONS>
      Use tabs.
      </INSTRUCTIONS>",
      ]
    `)
  })

  test('releases its lease when a plugin fails to read rules', async () => {
    const environment = {
      isGit: false,
      osVersion: '',
      platform: 'linux',
      shell: 'bash',
      workdir: '/',
    }
    let reads = 0
    const flaky = Plugin.from({
      config: () => ({
        workspace: {
          environment,
          rules: async () => {
            if (reads++ === 0) throw new Error('The disk is gone.')
            return { instructions: '', skills: '' }
          },
          run: () => Promise.reject(new Error('This session calls no tool.')),
        },
      }),
      id: 'flaky',
    })
    const client = Client.create({
      plugins: [flaky],
      providers: [anthropic({ apiKey: 'sk-test' })],
      store: Store.memory(),
    })

    await expect(client.session.create({ id: 's' })).rejects.toThrow('The disk is gone.')
    // A lease still held would refuse the second session with `LeaseHeldError`.
    const session = await client.session.create({ id: 's' })
    expect(session.id).toBe('s')
    await client.dispose()
  })

  test('resumes a session from its store, and a tool call a crash cut off reads interrupted', async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-resume-'))
    const server = await Replay.start({ fixture: 'anthropic/tool.json', record })
    const store = Store.memory()
    let calls = 0
    let started = () => {}
    const running = new Promise<void>((resolve) => (started = resolve))
    const client = Client.create({
      plugins: [
        tools({
          // The call never settles, so disposing the session cuts it off as a crash would.
          call: () => {
            calls++
            started()
            return new Promise<string>(() => {})
          },
          definitions: [
            {
              description: 'Returns the weather in a city.',
              effect: 'external',
              inputSchema: { properties: { city: { type: 'string' } }, type: 'object' },
              name: 'weather',
            },
          ],
        }),
      ],
      providers: [anthropic({ baseUrl: server.url })],
      store,
    })

    // The recorded exchange calls the tool directly, so the default workspace's Code Mode is off.
    const first = await client.session.create({
      id: 's',
      model: 'claude-opus-5-5',
      orchestration: 'direct',
      resourceId: 'paris/v1',
    })
    await first.send({ prompt: 'Weather in Paris?', requestId: 'r1' })
    await running
    await first.dispose()

    await expect(
      client.session.create({
        id: 's',
        orchestration: 'direct',
        resourceId: 'paris/v2',
      }),
    ).rejects.toMatchObject({ code: 'unsupported' })
    const second = await client.session.create({
      id: 's',
      model: 'claude-opus-5-5',
      orchestration: 'direct',
      resourceId: 'paris/v1',
    })
    const finished = await second.wait({ requestId: 'r1' })
    expect(finished.status).toBe('completed')
    expect(finished.result?.ok?.message).toBe('It is sunny in Paris.')
    expect(calls).toBe(1)

    // The resumed model call reads the cut call as the interrupted result
    // (`tests/golden/claude-direct-crash-resume/req-1.json`).
    const body = (await Replay.request(record, 1)).body as {
      messages: readonly {
        content: readonly { content?: string; is_error?: boolean; type: string }[]
      }[]
    }
    expect(body.messages.at(-1)!.content).toMatchObject([
      {
        content: expect.stringMatching(
          /^The host crashed while this tool call ran, so its outcome is unknown/,
        ),
        is_error: true,
        type: 'tool_result',
      },
    ])

    // The log goes on across both sessions, with seq counting from 0.
    const log = (await store.read('log/s', 0, 10_000)).map(
      (row) => (JSON.parse(row) as { seq: number }).seq,
    )
    expect(log).toStrictEqual(log.map((_, i) => i))
    await client.dispose()
    await Fs.rm(record, { force: true, recursive: true })
  })

  test('resumes a journal whose read-only calls each ran in a batch alone', async () => {
    // Version 0.0.13 wrote these rows. They hold the first `look` with its result, and the second
    // without one, each at offset 0 of its own batch.
    const rows = JSON.parse(
      await Fs.readFile(
        new URL('../../../tests/fixtures/journal/0.0.13.json', import.meta.url),
        'utf8',
      ),
    ) as readonly string[]
    const server = await Replay.start({ fixture: 'zeptos/look-twice-resume.json' })
    const store = Store.memory()
    await store.append('journal/s', 0, rows)
    const looked: unknown[] = []
    const client = Client.create({
      plugins: [
        tools({
          call: (call) => {
            looked.push(call.input)
            return 'saw it'
          },
          definitions: [
            {
              description: 'Looks at a place.',
              effect: 'none',
              inputSchema: { properties: { at: { type: 'string' } }, type: 'object' },
              name: 'look',
            },
          ],
        }),
      ],
      providers: [anthropic({ apiKey: 'k', baseUrl: server.url })],
      store,
    })
    const session = await client.session.create({
      id: 's',
      model: 'custom-claude',
      orchestration: 'direct',
      system: 'Look around.',
    })
    const finished = await session.wait({ requestId: 'r1' })
    expect(finished.result).toMatchObject({ ok: { message: 'Done.' } })
    // The first call has its result, and the second one's outcome is unknown.
    expect(looked).toStrictEqual([{ at: 'c' }])
    await client.dispose()
  })

  test('yields at its deadline before a model call, and the next session sends it', async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-deadline-'))
    const server = await Replay.start({ fixture: 'anthropic/tool.json', record })
    let calls = 0
    const client = Client.create({
      plugins: [
        tools({
          // The call outlasts the deadline, which then stops the turn after its result.
          call: async () => {
            calls++
            await new Promise((resolve) => setTimeout(resolve, 400))
            return 'Sunny, 21 °C'
          },
          definitions: [
            {
              description: 'Returns the weather in a city.',
              effect: 'external',
              inputSchema: { properties: { city: { type: 'string' } }, type: 'object' },
              name: 'weather',
            },
          ],
        }),
      ],
      providers: [anthropic({ baseUrl: server.url })],
      store: Store.memory(),
    })

    const first = await client.session.create({
      deadline: Date.now() + 100,
      id: 's',
      model: 'claude-opus-5-5',
      orchestration: 'direct',
    })
    const yielded: number[] = []
    first.on('events', (events) => {
      for (const event of events)
        if (event.type === 'run.yielded') yielded.push(event.payload.modelCallIndex)
    })
    const closed = new Promise<void>((resolve) =>
      first.on('status', (status) => status === 'closed' && resolve()),
    )
    await first.send({ prompt: 'Weather in Paris?', requestId: 'r1' })
    await closed
    expect(yielded).toStrictEqual([1])
    expect((await first.get({ requestId: 'r1' }))?.status).toBe('running')
    await expect(Fs.access(Path.join(record, 'req-1.json'))).rejects.toThrow()

    const second = await client.session.create({
      id: 's',
      model: 'claude-opus-5-5',
      orchestration: 'direct',
    })
    const finished = await second.wait({ requestId: 'r1' })
    expect(finished.status).toBe('completed')
    expect(finished.result?.ok?.message).toBe('It is sunny in Paris.')
    expect(calls).toBe(1)
    await Fs.access(Path.join(record, 'req-1.json'))
    await expect(Fs.access(Path.join(record, 'req-2.json'))).rejects.toThrow()
    await client.dispose()
    await Fs.rm(record, { force: true, recursive: true })
  })

  test(
    'closes a session whose journal append fails, and the resumed session ends the request ' +
      'once',
    async () => {
      const server = await Replay.start({ fixture: 'anthropic/tool.json' })
      const memory = Store.memory()
      let failed = false
      // The first journal append after the model's reply is stored fails, as a full disk would.
      const store = Store.from({
        append(scope, expected, rows) {
          if (!failed && scope === 'journal/s' && expected >= 2) {
            failed = true
            throw new Error('disk full')
          }
          return memory.append(scope, expected, rows)
        },
        read: (scope, from, limit) => memory.read(scope, from, limit),
      })
      const client = Client.create({
        plugins: [
          tools({
            call: () => 'Sunny, 21C',
            definitions: [
              {
                description: 'Returns the weather in a city.',
                effect: 'none',
                inputSchema: { properties: { city: { type: 'string' } }, type: 'object' },
                name: 'weather',
              },
            ],
          }),
        ],
        providers: [anthropic({ baseUrl: server.url })],
        store,
      })

      const first = await client.session.create({ id: 's', model: 'claude-opus-5-5' })
      const seen: string[] = []
      first.on('events', (events) => {
        for (const event of events) seen.push(event.type)
      })
      await first.send({ prompt: 'Weather in Paris?', requestId: 'r1' })
      await expect(first.wait({ requestId: 'r1' })).rejects.toThrowErrorMatchingInlineSnapshot(
        `[Session.ClosedError: The session is closed.]`,
      )
      expect(failed).toBe(true)
      expect(first.status).toBe('closed')
      // The stopped engine publishes no end, which the resumed session would publish again.
      expect(
        seen.filter((type) => type === 'run.completed' || type === 'run.failed'),
      ).toStrictEqual([])

      const second = await client.session.create({ id: 's', model: 'claude-opus-5-5' })
      const finished = await second.wait({ requestId: 'r1' })
      expect(finished.status).toBe('completed')
      expect(finished.result?.ok?.message).toBe('It is sunny in Paris.')
      const ends = (await memory.read('log/s', 0, 10_000))
        .map((row) => JSON.parse(row) as { request_id?: string; type: string })
        .filter(
          (event) =>
            event.request_id === 'r1' &&
            event.type.startsWith('run.') &&
            event.type !== 'run.started',
        )
      expect(ends.map((event) => event.type)).toStrictEqual(['run.completed'])
      await client.dispose()
    },
  )

  test('restores a full queue behind a hand still attaching at admission', async () => {
    const zeptos = new URL('../../../zig-out/bin/zeptos', import.meta.url).pathname
    const store = Store.memory()
    const server = await Replay.start({ fixture: 'zeptos/hand-turns.json' })
    const client = Client.create({
      plugins: [hand({ command: `${zeptos} hand --stdio`, id: 'stage' })],
      providers: [openai({ apiKey: 'sk-test', baseUrl: server.url })],
      store,
    })
    const options = {
      hand: 'stage',
      harness: 'codex',
      id: 'full',
      model: 'custom-gpt',
      resourceId: 'room/1',
    } as const
    try {
      const session = await client.session.create(options)
      const sent = await Promise.all(
        Array.from({ length: 17 }, (_, i) => session.send({ prompt: `play ${i}` })),
      )
      expect(await store.read('journal/full', 0, 18)).toHaveLength(17)
      await session.dispose()
      const resumed = await client.session.create(options)
      expect(await Promise.all(sent.map((request) => resumed.get(request)))).toStrictEqual(sent)
      await resumed.dispose()
      await expect(
        client.session.create({ ...options, resourceId: 'room/2' }),
      ).rejects.toMatchObject({
        code: 'unsupported',
      })
    } finally {
      await client.dispose()
    }
  })

  test('resumes both the interrupted and queued hand before using a new default', async () => {
    const root = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hand-resume-'))
    const zeptos = new URL('../../../zig-out/bin/zeptos', import.meta.url).pathname
    const server = await Replay.start({ fixture: 'zeptos/hand-turns.json' })
    const store = Store.memory()
    const plugins = ['cloud', 'local', 'other'].map((id) =>
      hand({ command: `${zeptos} hand --stdio -C ${root}/${id}`, id }),
    )
    const providers = [openai({ apiKey: 'sk-test', baseUrl: server.url })]
    const options = {
      harness: 'codex',
      id: 's',
      model: 'custom-gpt',
      orchestration: 'direct',
    } as const
    const client = Client.create({ plugins, providers, store })
    try {
      for (const dir of ['cloud', 'local', 'other']) await Fs.mkdir(Path.join(root, dir))
      const session = await client.session.create({ ...options, hand: 'cloud' })
      const first = await session.send({ hand: 'local', prompt: 'one' })
      const second = await session.send({ prompt: 'two' })
      // A process killed at the return from send loses the event log and all later writes.
      const prefix = await store.read('journal/s', 0, 32)
      expect(prefix.length).toBeGreaterThanOrEqual(2)
      await expect(session.steer(second)).rejects.toMatchObject({ code: 'conflict' })
      await expect(
        session.send({ hand: 'cloud', prompt: 'stop', steer: true }),
      ).rejects.toMatchObject({
        code: 'conflict',
      })
      await session.wait(first)
      await session.wait(second)
      await session.dispose()

      // A reused selector must not move the interrupted turn into a different workspace.
      const journal = await store.read('journal/s', 0, 32)
      const intent = journal.findIndex((row) => Buffer.from(row, 'base64')[12] === 0)
      expect(intent).toBeGreaterThan(0)
      const moved = Store.memory()
      await moved.append('journal/s', 0, journal.slice(0, intent + 1))
      const wrong = Client.create({
        plugins: [hand({ command: `${zeptos} hand --stdio -C ${root}/other`, id: 'local' })],
        providers,
        store: moved,
      })
      try {
        const resumed = await wrong.session.create({ ...options, hand: 'local' })
        // Until the hand confirms its identity this host cannot commit a cancellation either.
        await expect(resumed.cancel(first)).rejects.toMatchObject({ code: 'busy' })
        expect((await resumed.wait(first)).result?.error).toContain('resource')
        expect(await moved.read('journal/s', 0, 32)).toStrictEqual(journal.slice(0, intent + 1))
        expect(await Fs.readdir(Path.join(root, 'other'))).toStrictEqual([])
      } finally {
        await wrong.dispose()
      }

      const cut = Store.memory()
      await cut.append('journal/s', 0, prefix)
      const replay = await Replay.start({ fixture: 'zeptos/hand-turns.json' })
      const next = Client.create({
        plugins,
        providers: [openai({ apiKey: 'sk-test', baseUrl: replay.url })],
        store: cut,
      })
      try {
        const resumed = await next.session.create({ ...options, hand: 'other' })
        expect(await resumed.get(second)).toStrictEqual(second)
        const waiting = resumed.wait(second)
        expect((await resumed.wait(first)).status).toBe('completed')
        expect((await waiting).status).toBe('completed')
        await resumed.wait(await resumed.send({ prompt: 'three' }))
        for (const dir of ['cloud', 'local', 'other']) {
          const visits = await Fs.readFile(Path.join(root, dir, 'visits'), 'utf8')
          expect(visits).toBe(dir === 'other' ? 'visit\n' : 'visit\nvisit\n')
        }
      } finally {
        await next.dispose()
      }
    } finally {
      await client.dispose()
      await Fs.rm(root, { force: true, recursive: true })
    }
  })

  test('resumes a compacted history from its store', async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-compact-'))
    const server = await Replay.start({ fixture: 'zeptos/compact-auto.json', record })
    const store = Store.memory()
    // Without a workspace, the token estimate holds no machine's directory.
    const client = Client.create({
      defaults: [],
      providers: [anthropic({ baseUrl: server.url })],
      store,
    })
    const first = await client.session.create({ id: 'c', model: 'custom-claude' })
    const compactions: Event.Event[] = []
    first.on('events', (events) => {
      for (const event of events)
        if (event.type.startsWith('model.compaction')) compactions.push(event)
    })

    // The reply's 170,020 tokens pass custom-claude's limit, so a summary goes before the next
    // call.
    // Without a workspace the history holds only the prompt and the reply, so the prompt is long
    // enough that the summary replaces more than it adds.
    const prompt = 'Go through each step of the release checklist and report on it. '.repeat(16)
    const running = await first.send({ prompt, requestId: 'r1' })
    const steer = 'Include the release date.'
    await first.send({ prompt: steer, requestId: 'extra', steer: true })
    const finished = await first.wait(running)
    expect(finished.result?.ok?.message).toBe('Done.')
    expect(compactions.map((event) => [event.type, event.payload])).toMatchInlineSnapshot(`
      [
        [
          "model.compaction.started",
          {
            "activeContextTokens": 170055,
            "afterModelCallIndex": 1,
            "autoCompactTokenLimit": 167000,
          },
        ],
        [
          "model.compaction.completed",
          {
            "afterModelCallIndex": 1,
            "usage": {
              "cacheCreationInputTokens": 0,
              "cacheReadInputTokens": 0,
              "inputTokens": 170000,
              "outputTokens": 40,
            },
          },
        ],
      ]
    `)
    await first.dispose()

    // Cut after the summary receipt (result 1, compact 3) but before the next model intent.
    // The first fresh request must carry the steer, just as the uninterrupted one did.
    const rows = await store.read('journal/c', 0, 32)
    const at = rows.findIndex((row) => {
      const record = Buffer.from(row, 'base64')
      return record[12] === 1 && record[13] === 3
    })
    expect(at).toBeGreaterThan(0)
    const cut = Store.memory()
    await cut.append('journal/c', 0, rows.slice(0, at + 1))
    const replay = await Replay.start({ fixture: 'anthropic/two-turns.json', record })
    const next = Client.create({
      defaults: [],
      providers: [anthropic({ baseUrl: replay.url })],
      store: cut,
    })
    try {
      const resumed = await next.session.create({ id: 'c', model: 'custom-claude' })
      await resumed.settle()
      for (const index of [2, 0])
        expect(
          JSON.stringify((await Replay.request(record, index)).body).split(steer),
        ).toHaveLength(2)
    } finally {
      await next.dispose()
    }

    // The restarted session's next request starts with the summary, not the turn it replaced.
    const second = await client.session.create({ id: 'c', model: 'custom-claude' })
    await second.wait(await second.send({ prompt: 'next', requestId: 'r2' }))
    const body = (await Replay.request(record, 3)).body as {
      messages: readonly { content: readonly { text?: string }[] }[]
    }
    expect(body.messages[0]!.content[0]!.text).toMatch(
      /^This session is being continued from a previous conversation/,
    )
    expect(body.messages.at(-1)!.content.at(-1)!.text).toBe('next')
    await client.dispose()
    await Fs.rm(record, { force: true, recursive: true })
  })
})

describe('send', () => {
  test.each(Replay.cases)('replays $fixture', async (entry) => {
    const server = await Replay.start({ fixture: entry.fixture })
    const store = Store.memory()
    const client = Client.create({
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
      store,
    })
    const session = await client.session.create({
      id: 'replay',
      maxTokens: 1024,
      model: 'claude-opus-5-5',
    })
    const deltas: string[] = []
    session.on('events', (events) => {
      for (const event of events)
        if (event.type === 'assistant.delta') deltas.push(event.payload.text)
    })

    for (const [i, turn] of entry.turns.entries()) {
      deltas.length = 0
      const request = await session.send({ prompt: prompts[i]!, requestId: `r${i}` })
      const finished = await session.wait(request)

      expect(finished.status).toBe(turn.status)
      if (turn.text !== undefined) {
        expect(finished.result?.ok?.message).toBe(turn.text)
        expect(deltas.join('')).toBe(turn.text)
      }
      if (turn.error !== undefined) expect(finished.result?.error).toMatch(new RegExp(turn.error))
    }

    // Every event reached the store's log, in order, with seq counting from 0.
    const log = (await store.read('log/replay', 0, 10_000)).map(
      (row) => JSON.parse(row) as { seq: number },
    )
    expect(log.map((event) => event.seq)).toStrictEqual(log.map((_, i) => i))
    await client.dispose()
  })

  test('a listener added with on and once hears the next request twice and every later one', async () => {
    const server = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    const client = Client.create({
      providers: [anthropic({ apiKey: 'fixture', baseUrl: server.url })],
    })
    const session = await client.session.create()
    const heard: string[] = []
    const listener = (request: Session.Request) => heard.push(request.requestId)
    session.on('request', listener)
    session.once('request', listener)

    // The `once` entry goes after its first request, as in eventemitter3, and the `on` entry stays.
    for (const requestId of ['r1', 'r2']) {
      await session.send({ prompt: 'ping', requestId })
      await session.wait({ requestId })
    }
    expect(heard).toStrictEqual(['r1', 'r1', 'r2'])

    await client.dispose()
    await server.close()
  })

  test('delivers on after a listener throws, and reports the throw on `error`', async () => {
    const server = await Replay.start({ fixture: 'anthropic/hello.json' })
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })] })
    const session = await client.session.create()
    const thrown = new Error('listener failed')
    // The first listener throws on the first delta. Uncaught, the throw rejected the engine's
    // pump, which Node reports as an unhandled rejection and Vitest as a failed run.
    let threw = false
    session.on('events', (events) => {
      if (threw || !events.some((event) => event.type === 'assistant.delta')) return
      threw = true
      throw thrown
    })
    const deltas: string[] = []
    session.on('events', (events) => {
      for (const event of events)
        if (event.type === 'assistant.delta') deltas.push(event.payload.text)
    })
    const errors: Session.EventMap['error'][] = []
    session.on('error', (error) => errors.push(error))

    const finished = await session.wait(await session.send({ prompt: 'ping' }))
    expect(finished.status).toBe('completed')
    expect(deltas.join('')).toBe(finished.result?.ok?.message)
    expect(errors).toStrictEqual([{ error: thrown, event: 'events' }])
    expect(session.status).toBe('open')
    await client.dispose()
  })

  test('sends from an `events` listener once the request it heard has ended', async () => {
    const server = await Replay.start({ fixture: 'anthropic/two-turns.json' })
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })] })
    const session = await client.session.create()
    const next: Promise<Session.Request>[] = []
    session.on('events', (events) => {
      for (const event of events)
        if (event.type === 'run.completed' && event.requestId === 'r1')
          next.push(session.send({ prompt: 'again', requestId: 'r2' }))
    })

    await session.wait(await session.send({ prompt: 'ping', requestId: 'r1' }))
    const finished = await session.wait(await next[0]!)

    expect([finished.status, finished.result?.ok?.message]).toStrictEqual([
      'completed',
      'Hello again.',
    ])
    await client.dispose()
  })

  test('queues a request sent while another runs, and starts it once that one ends', async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-queue-'))
    const server = await Replay.start({ fixture: 'anthropic/two-turns.json', record })
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })] })
    const session = await client.session.create({ harness: 'plain' })
    const seen: string[] = []
    session.on('events', (events) => {
      for (const event of events)
        if (!event.type.startsWith('assistant.')) seen.push(`${event.type}@${event.requestId}`)
    })

    const first = await session.send({ prompt: 'ping', requestId: 'r1' })
    const second = await session.send({ prompt: 'again', requestId: 'r2' })
    expect(await session.send({ prompt: 'again', requestId: 'r2' })).toBe(second)
    expect([first.status, second.status]).toStrictEqual(['running', 'queued'])
    const finished = await session.wait(second)

    expect(finished).toStrictEqual({
      requestId: 'r2',
      result: {
        ok: {
          message: 'Hello again.',
          model: 'claude-opus-5-5',
          usage: { costUsd: 0.00032, inputTokens: 40, outputTokens: 8 },
        },
        status: 'completed',
      },
      status: 'completed',
    })
    // `command` polls the engine, so r1 starts before r2 is sent.
    expect(seen).toStrictEqual([
      'input.accepted@r1',
      'run.started@r1',
      'queued@r2',
      'run.completed@r1',
      'running@r2',
      'input.accepted@r2',
      'run.started@r2',
      'run.completed@r2',
    ])
    // The second model call carries the first turn, then the queued prompt.
    const body = (await Replay.request(record, 1)).body as {
      messages: readonly { content: readonly { text: string }[] }[]
    }
    expect(body.messages.map((message) => message.content[0]!.text)).toStrictEqual([
      'ping',
      'Hello from zeptos.',
      'again',
    ])
    await client.dispose()
    await Fs.rm(record, { force: true, recursive: true })
  })

  test('throws `queue-full` once 16 requests wait, and cancels a queued one at once', async () => {
    const server = await Replay.start({ fixture: 'anthropic/stall.json' })
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })] })
    const session = await client.session.create()

    await session.send({ prompt: 'ping', requestId: 'r1' })
    for (let i = 1; i <= 16; i++) await session.send({ prompt: 'wait', requestId: `q${i}` })
    await expect(session.send({ prompt: 'wait', requestId: 'q17' })).rejects.toMatchObject({
      code: 'queue-full',
      name: 'Session.CommandError',
    })
    expect(await session.get({ requestId: 'q17' })).toBe(undefined)

    await session.cancel({ requestId: 'q3' })
    expect(await session.wait({ requestId: 'q3' })).toStrictEqual({
      requestId: 'q3',
      result: { error: 'cancelled', status: 'cancelled' },
      status: 'cancelled',
    })
    expect((await session.send({ prompt: 'wait', requestId: 'q17' })).status).toBe('queued')
    await client.dispose()
  })
})

describe('replace', () => {
  test('edits a queued request before it runs', async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-replace-'))
    const server = await Replay.start({ fixture: 'anthropic/two-turns.json', record })
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })] })
    const session = await client.session.create()
    await session.send({ prompt: 'Say hello', requestId: 't1' })
    const second = await session.send({ prompt: 'Say it again', requestId: 't2' })

    const replaced = await session.replace({
      editId: 'e1',
      prompt: 'Say it once more',
      requestId: 't2',
    })
    const retried = await session.replace({
      editId: 'e1',
      prompt: 'Say it once more',
      requestId: 't2',
    })
    const conflict = await session.replace({
      editId: 'e1',
      prompt: 'Something else',
      requestId: 't2',
    })
    const running = await session.replace({ editId: 'e2', prompt: 'Hi', requestId: 't1' })

    // A new edit, the same edit again, the same edit with another prompt, and a running request.
    expect([replaced, retried, conflict, running]).toStrictEqual([
      'replaced',
      'replaced',
      'conflict',
      'not-queued',
    ])
    await session.wait(second)
    const body = (await Replay.request(record, 1)).body as {
      messages: readonly { content: readonly { text?: string }[] }[]
    }
    expect(body.messages.at(-1)!.content.at(-1)!.text).toBe('Say it once more')
    await client.dispose()
    await Fs.rm(record, { force: true, recursive: true })
  })
})

describe('move', () => {
  test('starts a moved request in its new place', async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-move-'))
    const server = await Replay.start({ fixture: 'zeptos/hello-slow-four.json', record })
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })] })
    const session = await client.session.create()
    await session.send({ prompt: 'one', requestId: 't1' })
    await session.send({ prompt: 'two', requestId: 't2' })
    await session.send({ prompt: 'three', requestId: 't3' })
    const last = await session.send({ prompt: 'four', requestId: 't4' })

    const moved = await session.move({ before: 't2', requestId: 't4' })
    const retried = await session.move({ before: 't2', requestId: 't4' })
    const back = await session.move({ requestId: 't2' })
    const running = await session.move({ requestId: 't1' })
    const unknown = await session.move({ before: 't9', requestId: 't3' })
    // A move, the same move again, a move to the back, a running request, and an unknown one.
    expect([moved, retried, back, running, unknown]).toStrictEqual([
      'moved',
      'moved',
      'moved',
      'not-queued',
      'not-queued',
    ])
    await session.wait(last)
    await session.wait({ requestId: 't2' })
    const prompts = []
    for (const at of [1, 2, 3]) {
      const body = (await Replay.request(record, at)).body as {
        messages: readonly { content: readonly { text?: string }[] }[]
      }
      prompts.push(body.messages.at(-1)!.content.at(-1)!.text)
    }
    expect(prompts).toStrictEqual(['four', 'three', 'two'])
    await client.dispose()
    await Fs.rm(record, { force: true, recursive: true })
  })
})

describe('steer', () => {
  test('writes a request steered during a tool round into the next model call', async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-steer-'))
    const server = await Replay.start({ fixture: 'anthropic/tool.json', record })
    let session: Session.Session | undefined
    const answers: string[] = []
    const client = Client.create({
      plugins: [
        tools({
          // The prompt is sent while the tool runs, so its round holds the steer.
          call: async () => {
            const steered = await session!.send({
              prompt: 'Also say hi',
              requestId: 'r2',
              steer: true,
            })
            answers.push(steered.status, await session!.steer({ requestId: 'r2' }))
            answers.push(await session!.steer({ requestId: 'r9' }))
            return 'Sunny, 21C'
          },
          definitions: [
            {
              description: 'Returns the weather in a city.',
              effect: 'none',
              inputSchema: { properties: { city: { type: 'string' } }, type: 'object' },
              name: 'weather',
            },
          ],
        }),
      ],
      providers: [anthropic({ baseUrl: server.url })],
    })
    // The recorded exchange calls the tool directly, so the default workspace's Code Mode is off.
    session = await client.session.create({ model: 'claude-opus-5-5', orchestration: 'direct' })
    const seen: Event.Event[] = []
    session.on('events', (events) => {
      for (const event of events)
        if (['input.accepted', 'result', 'run.steered'].includes(event.type)) seen.push(event)
    })

    const finished = await session.wait(await session.send({ prompt: 'Weather in Paris?' }))
    expect(finished.result?.ok?.message).toBe('It is sunny in Paris.')
    expect(answers).toStrictEqual(['queued', 'steered', 'not-queued'])
    expect(await session.wait({ requestId: 'r2' })).toStrictEqual({
      requestId: 'r2',
      result: { error: 'cancelled', status: 'cancelled', steered: true },
      status: 'cancelled',
    })
    expect(
      seen.slice(1).map((event) => [event.type, event.requestId, event.payload]),
    ).toStrictEqual([
      [
        'input.accepted',
        finished.requestId,
        { input: 'Also say hi', kind: 'steer', requestId: 'r2', sessionId: session.id },
      ],
      ['result', 'r2', { cancelled: true, status: 'cancelled', steered: true }],
      ['run.steered', finished.requestId, { instructionBytes: 11, messageId: 'r2', steerIndex: 1 }],
    ])

    // The steer follows the tool result as its own user message, as the golden records
    // (`tests/golden/claude-tui-steer/req-1.json`).
    const body = (await Replay.request(record, 1)).body as {
      messages: readonly { content: readonly { text?: string; type: string }[]; role: string }[]
    }
    expect(body.messages.slice(-2)).toMatchObject([
      { content: [{ type: 'tool_result' }], role: 'user' },
      { content: [{ text: 'Also say hi', type: 'text' }], role: 'user' },
    ])
    expect(body.messages.at(-1)!.content).toHaveLength(1)

    // A restart from the store keeps both requests: a resend returns each as it ended and runs
    // nothing, which the scripted mock would refuse.
    const id = session.id
    await session.dispose()
    session = await client.session.create({ id, model: 'claude-opus-5-5' })
    expect(await session.send({ prompt: 'Also say hi', requestId: 'r2' })).toStrictEqual({
      requestId: 'r2',
      result: { error: 'cancelled', status: 'cancelled', steered: true },
      status: 'cancelled',
    })
    expect(
      await session.send({ prompt: 'Weather in Paris?', requestId: finished.requestId }),
    ).toStrictEqual(finished)
    expect(await session.get({ requestId: finished.requestId })).toStrictEqual(finished)
    await client.dispose()
    await Fs.rm(record, { force: true, recursive: true })
  })
})

describe('cancel', () => {
  test('ends a stalled request as cancelled', async () => {
    const server = await Replay.start({ fixture: 'anthropic/stall.json' })
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })] })
    const session = await client.session.create()
    const request = await session.send({ prompt: 'ping', requestId: 'r1' })

    expect(await session.cancel()).toStrictEqual([
      { requestId: 'r1', result: undefined, status: 'running' },
    ])
    expect(await session.wait(request)).toStrictEqual({
      requestId: 'r1',
      result: { error: 'cancelled', status: 'cancelled' },
      status: 'cancelled',
    })
    expect(await session.cancel()).toStrictEqual([])
    await client.dispose()
  })
})

describe('dispose', () => {
  test('frees the lease only once every journal record landed', async () => {
    const server = await Replay.start({ fixture: 'anthropic/stall.json' })
    const memory = Store.memory()
    const landed: string[] = []
    let sent = 0
    // Each journal append takes 50 ms, as on a remote database, and the store records the order
    // in which rows land.
    const store = Store.from({
      async append(scope, expected, rows) {
        if (scope.startsWith('journal/')) {
          sent += 1
          await new Promise((resolve) => setTimeout(resolve, 50))
        }
        await memory.append(scope, expected, rows)
        landed.push(scope.startsWith('inbox/') ? rows[0]! : scope)
      },
      read: (scope, from, limit) => memory.read(scope, from, limit),
    })
    const client = Client.create({
      providers: [anthropic({ apiKey: 'fixture', baseUrl: server.url })],
      store,
    })
    const session = await client.session.create({ id: 's1' })
    await session.send({ prompt: 'ping', requestId: 'r1' })
    await expect.poll(() => sent).toBeGreaterThan(0)

    // J12, X1: a journal append in flight lands before another process may take the lease.
    await session.dispose()
    const ended = Date.now()
    const release = landed.findIndex(
      (row) => row.startsWith('{"lease"') && (JSON.parse(row) as { until: number }).until <= ended,
    )
    expect(release).toBe(landed.length - 1)
    expect(landed.lastIndexOf('journal/s1')).toBeLessThan(release)
    await server.close()
  })
})

describe('events', () => {
  /** The `[seq, type]` of each event of `requestId` in the store's log, read without `events`. */
  async function logged(store: Store.Store, requestId: string) {
    return (await store.read('log/events', 0, 10_000))
      .map((row) => JSON.parse(row) as { request_id: string; seq: number; type: string })
      .filter((event) => event.request_id === requestId)
      .map((event) => [event.seq, event.type])
  }

  test('yields every event of a running request, including those before the loop', async () => {
    const server = await Replay.start({ fixture: 'anthropic/hello.json' })
    const store = Store.memory()
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })], store })
    const session = await client.session.create({ id: 'events' })

    const request = await session.send({ prompt: 'ping', requestId: 'r1' })
    const seen: [number, string][] = []
    for await (const event of session.events(request)) seen.push([event.seq, event.type])

    await session.wait(request)
    expect(seen).toStrictEqual(await logged(store, 'r1'))
    expect(seen.at(-1)?.[1]).toBe('run.completed')
    await client.dispose()
  })

  test('yields an ended request from the log, after `after`, and only its own events', async () => {
    const server = await Replay.start({ fixture: 'anthropic/two-turns.json' })
    const store = Store.memory()
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })], store })
    const session = await client.session.create({ id: 'events' })
    await session.wait(await session.send({ prompt: 'ping', requestId: 'r1' }))
    await session.wait(await session.send({ prompt: 'again', requestId: 'r2' }))

    const seq = async (options: Session.events.Options) => {
      const seen: [number, string][] = []
      for await (const event of session.events(options)) seen.push([event.seq, event.type])
      return seen
    }
    const r2 = await logged(store, 'r2')

    expect(await seq({ requestId: 'r2' })).toStrictEqual(r2)
    expect(await seq({ after: r2[1]![0] as number, requestId: 'r2' })).toStrictEqual(r2.slice(2))
    expect(await seq({ after: r2.at(-1)![0] as number, requestId: 'r2' })).toStrictEqual([])
    expect(session.listenerCount('events')).toBe(0)
    await client.dispose()
  })

  test('stops listening when the loop breaks', async () => {
    const server = await Replay.start({ fixture: 'anthropic/stall.json' })
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })] })
    const session = await client.session.create()
    const request = await session.send({ prompt: 'ping' })
    // The client keeps its own `status` listener on each session.
    const counts = () =>
      (['events', 'request', 'status'] as const).map((event) => session.listenerCount(event))
    const before = counts()

    for await (const event of session.events(request)) if (event.type === 'run.started') break

    expect(counts()).toStrictEqual(before)
    await client.dispose()
  })

  test('throws for an unknown request, and once the session closes', async () => {
    const server = await Replay.start({ fixture: 'anthropic/stall.json' })
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })] })
    const session = await client.session.create()

    await expect(
      session.events({ requestId: 'none' }).next(),
    ).rejects.toThrowErrorMatchingInlineSnapshot(
      `[Session.RequestNotFoundError: The session has no request "none".]`,
    )

    const request = await session.send({ prompt: 'ping' })
    const types: string[] = []
    const looping = (async () => {
      for await (const event of session.events(request)) {
        types.push(event.type)
        if (event.type === 'run.started') void session.dispose()
      }
    })()
    await expect(looping).rejects.toThrowErrorMatchingInlineSnapshot(
      `[Session.ClosedError: The session is closed.]`,
    )
    expect(types).toContain('run.started')
  })
})

describe('compact', () => {
  test('compacts a quiet session, and a session window replaces the client window', async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-manual-'))
    const server = await Replay.start({ fixture: 'anthropic/compact.json', record })
    const client = Client.create({
      compaction: { windowTokens: 400_000 },
      providers: [anthropic({ baseUrl: server.url })],
    })
    const session = await client.session.create({ compaction: { windowTokens: 100_000 } })
    await session.wait(await session.send({ prompt: 'Say hello' }))
    const started: Event.Event[] = []
    session.on('events', (events) => {
      for (const event of events) if (event.type === 'model.compaction.started') started.push(event)
    })

    expect(await session.compact()).toBe('compacted')

    // The reply's 24 input and 6 output tokens, and 100,000 less the 33,000 reserved tokens.
    expect(started.map((event) => event.payload)).toMatchInlineSnapshot(`
      [
        {
          "activeContextTokens": 30,
          "afterModelCallIndex": 0,
          "autoCompactTokenLimit": 67000,
        },
      ]
    `)
    const body = (await Replay.request(record, 1)).body as { compaction?: unknown }
    expect(body.compaction).toStrictEqual({ type: 'summarize' })
    await client.dispose()
    await Fs.rm(record, { force: true, recursive: true })
  })

  test('returns `busy` while a request runs, and compacts nothing', async () => {
    const server = await Replay.start({ fixture: 'anthropic/stall.json' })
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })] })
    const session = await client.session.create()
    await session.send({ prompt: 'ping' })

    expect(await session.compact()).toBe('busy')
    await client.dispose()
  })
})

describe('settings', () => {
  test('ends a repeated switch only with the row of the first', async () => {
    const memory = Store.memory()
    const down = Promise.withResolvers<void>()
    const appended = Promise.withResolvers<void>()
    const store = Store.from({
      ...memory,
      async appendFenced(scope, expected, rows, fence) {
        if (!scope.startsWith('model/')) return memory.appendFenced!(scope, expected, rows, fence)
        appended.resolve()
        await down.promise
      },
    })
    const client = Client.create({ providers: [anthropic({ apiKey: 'fixture' })], store })
    const session = await client.session.create()
    const switches = [1, 2].map(() => session.settings({ model: 'claude-sonnet-5-5' }))
    await appended.promise
    down.reject(new Error('The store is down.'))
    const ends = await Promise.allSettled(switches)
    expect(ends.map((end) => end.status === 'rejected' && end.reason)).toStrictEqual([
      expect.any(Session.ClosedError),
      expect.any(Session.ClosedError),
    ])
    await client.dispose()
  })

  test('starts the next request on a model set while one runs a tool, which keeps its own', async () => {
    const root = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-switch-'))
    const record = Path.join(root, 'record')
    const work = Path.join(root, 'work')
    await Promise.all([Fs.mkdir(record), Fs.mkdir(work)])
    // A Bash call, then `First done.`, then `Second done.` for the queued request.
    const server = await Replay.start({ fixture: 'zeptos/queue-follow.json', record })
    const client = Client.create({
      plugins: [workspace({ root: work })],
      providers: [anthropic({ baseUrl: server.url })],
    })
    const session = await client.session.create({
      model: 'claude-opus-5-5',
      orchestration: 'direct',
    })

    const first = await session.send({ prompt: 'Run the slow check', requestId: 'first' })
    for await (const event of session.events(first)) if (event.type === 'tool.call') break
    await session.settings({ model: 'claude-sonnet-5-5' })
    await expect(session.settings({ model: '' })).rejects.toMatchObject({
      code: 'invalid-command',
      name: 'Session.CommandError',
    })
    const second = await session.send({ prompt: 'Then summarize it', requestId: 'second' })
    expect(second.status).toBe('queued')

    const results = await Promise.all([session.wait(first), session.wait(second)])
    expect(results.map((request) => request.result?.ok?.model)).toStrictEqual([
      'claude-opus-5-5',
      'claude-sonnet-5-5',
    ])
    // The first request's tool round keeps its model, and only the second request's call changes.
    const bodies = await Promise.all(
      [0, 1, 2].map(async (index) => (await Replay.request(record, index)).body as Body),
    )
    expect(bodies.map((body) => body.model)).toStrictEqual([
      'claude-opus-5-5',
      'claude-opus-5-5',
      'claude-sonnet-5-5',
    ])
    // The second call carries the first request's turn in full: its prompt and the environment,
    // the Bash call and its result, `First done.`, then the second prompt and the environment
    // again, which names the new model.
    const messages = bodies[2]!.messages
    expect(messages.length).toBe(7)
    expect(messages[5]!.content[0]!.text).toBe('Then summarize it')
    expect(messages[6]!.role).toBe('system')
    expect(messages[6]!.content[0]!.text).toContain(
      'You are powered by the model claude-sonnet-5-5.',
    )
    await client.dispose()
    await Fs.rm(root, { force: true, recursive: true })
  })

  test('names the new model only in the first prompt after a switch', async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-switch-'))
    const server = await Replay.start({ fixture: 'anthropic/three-turns.json', record })
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })] })
    const session = await client.session.create({
      model: 'claude-opus-5-5',
      orchestration: 'direct',
    })

    await session.wait(await session.send({ prompt: 'ping' }))
    await session.settings({ model: 'claude-sonnet-5-5' })
    await session.wait(await session.send({ prompt: 'again' }))
    await session.wait(await session.send({ prompt: 'and once more' }))
    await client.dispose()

    // The third call's roles: the first prompt and its environment, a reply, the second prompt
    // and the environment of the new model, a reply, and the third prompt alone.
    const messages = ((await Replay.request(record, 2)).body as Body).messages
    expect(messages.map((message) => message.role)).toStrictEqual([
      'user',
      'system',
      'assistant',
      'user',
      'system',
      'assistant',
      'user',
    ])
    expect(messages[1]!.content[0]!.text).toContain('You are powered by the model claude-opus-5-5.')
    expect(messages[4]!.content[0]!.text).toContain(
      'You are powered by the model claude-sonnet-5-5.',
    )
    await Fs.rm(record, { force: true, recursive: true })
  })

  test('runs the agents the next request starts on a model set between requests', async () => {
    const root = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-switch-'))
    const record = Path.join(root, 'record')
    const work = Path.join(root, 'work')
    await Promise.all([Fs.mkdir(record), Fs.mkdir(work)])
    // The root spawns a greeter without naming a model, so the greeter runs the root's.
    const server = await Replay.start({
      fixture: 'zeptos/agents-spawn.json',
      mode: 'script',
      record,
    })
    const client = Client.create({
      plugins: [workspace({ root: work })],
      providers: [anthropic({ baseUrl: server.url })],
    })
    const session = await client.session.create({
      maxDepth: 1,
      model: 'custom-claude',
      orchestration: 'direct',
    })

    await session.settings({ model: 'other-claude' })
    await session.send({ prompt: 'ping', requestId: 'r1' })
    await session.settle()
    await client.dispose()

    // The root's and the greeter's requests all run the new model.
    const names = (await Fs.readdir(record)).filter((name) => /^req-\d+\.json$/.test(name))
    const bodies = await Promise.all(
      names.map(async (_, index) => (await Replay.request(record, index)).body as Body),
    )
    expect(new Set(bodies.map((body) => body.model))).toStrictEqual(new Set(['other-claude']))
    expect(
      bodies.some((body) =>
        body.messages[0]!.content.some((block) => block.text?.includes('Delegated task:')),
      ),
    ).toBe(true)
    await Fs.rm(root, { force: true, recursive: true })
  })
})

/** The fields of a recorded Messages request the cases read. */
type Body = {
  messages: readonly { content: readonly { text?: string }[]; role: string }[]
  model: string
}

describe('wait', () => {
  test('rejects for an unknown request, and once the session closes', async () => {
    const server = await Replay.start({ fixture: 'anthropic/stall.json' })
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })] })
    const session = await client.session.create()

    await expect(session.wait({ requestId: 'none' })).rejects.toThrowErrorMatchingInlineSnapshot(
      `[Session.RequestNotFoundError: The session has no request "none".]`,
    )

    const waiting = session.wait(await session.send({ prompt: 'ping' }))
    await session.dispose()
    await expect(waiting).rejects.toThrowErrorMatchingInlineSnapshot(
      `[Session.ClosedError: The session is closed.]`,
    )
    await expect(session.send({ prompt: 'again' })).rejects.toThrowErrorMatchingInlineSnapshot(
      `[Session.ClosedError: The session is closed.]`,
    )
  })
})

describe('scenarios', () => {
  // The Zig SDK runs the same scenarios against the same goldens (`zig build scenarios`), so a
  // binding that drifts from the other fails here or there, and the golden shows which one moved.
  test.each(Scenario.all)('$name runs as its golden records', async (scenario) => {
    const actual = JSON.stringify(await Scenario.run(scenario), null, 1)
    const expected = JSON.stringify(await Scenario.golden(scenario.name), null, 1)
    // The transcript beside the Zig SDK's, which `zig build scenarios` writes on a failure.
    if (actual !== expected) await Scenario.write(scenario.name, actual)
    expect(actual).toBe(expected)
  })
})

describe('differential', () => {
  // The Swift binding runs the same corpus against the same reference file, as incur's ports run
  // its cases (`bindings/swift/Tests/ZeptosTests/Differential.swift`). This package is the
  // reference, so `ZEPTOS_DIFFERENTIAL_UPDATE=1` records the file from it.
  test('every case returns what the reference records', async () => {
    const results: Record<string, unknown> = {}
    for (const entry of Differential.cases) results[entry.name] = await Differential.run(entry)
    if (process.env.ZEPTOS_DIFFERENTIAL_UPDATE) await Differential.write(results)
    expect(Differential.sorted(results)).toStrictEqual(await Differential.golden())
  })
})
