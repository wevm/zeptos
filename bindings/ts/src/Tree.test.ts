/**
 * The agent tree on the wasm engine and `zeptos-tree.wasm`, against native `zeptos exec
 * --max-depth 2`: each agent script of `tests/fixtures/zeptos` runs through both hosts, which must
 * send the same requests in every session and answer the same root messages. Then a host
 * policy, the tree's kinship queries on a tree the model built, and closing a child.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import * as Util from 'node:util'
import { Client, Plugin, Provider, Session, Store, Tree } from 'zeptos'
import { hand, stream, workspace } from 'zeptos/plugins'
import { anthropic, openai } from 'zeptos/providers'
import { http } from 'zeptos/transports'
import * as Replay from '../test/Replay.js'

const root = new URL('../../../', import.meta.url)

/** The agent scripts `zig build replay` runs on `zeptos exec --max-depth 2`, each started by `ping`. */
const scripts = [
  'agents-budget.json',
  'agents-close.json',
  'agents-fail.json',
  'agents-interrupt.json',
  'agents-list.json',
  'agents-message.json',
  'agents-nested.json',
  'agents-root-message.json',
  'agents-root-submit.json',
  'agents-siblings.json',
  'agents-spawn.json',
  'agents-subtree.json',
  'agents-wait.json',
]

/** A fresh directory, resolved as the hosts report it. */
async function directory(prefix: string): Promise<string> {
  return Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), prefix)))
}

/**
 * Each session's request bodies in `record`, in the order it sent them, with the date and the
 * working directory replaced and `metadata.user_id`, which names the session, removed. Sessions run
 * at once, so the list is sorted, not in arrival order.
 */
async function sessions(record: string, work: string): Promise<readonly string[]> {
  const names = (await Fs.readdir(record)).sort(
    (a, b) => Number(a.slice(4, -5)) - Number(b.slice(4, -5)),
  )
  const bySession = new Map<string, readonly unknown[]>()
  for (const name of names) {
    const entry = JSON.parse(await Fs.readFile(Path.join(record, name), 'utf8')) as { body: string }
    const text = Replay.undated(Replay.spawnSessions(entry.body))
    const body = JSON.parse(text.replaceAll(work, '<workdir>')) as {
      metadata: { user_id: string }
    }
    const { session_id } = JSON.parse(body.metadata.user_id) as { session_id: string }
    const { metadata: _, ...rest } = body
    bySession.set(session_id, [...(bySession.get(session_id) ?? []), rest])
  }
  return [...bySession.values()].map((list) => JSON.stringify(list)).sort()
}

/** Runs a prompt, `ping` by default, on a session with agents until it settles. */
async function host(options: host.Options) {
  const work = options.work ?? (await directory('zeptos-tree-work-'))
  const record = await directory('zeptos-tree-rec-')
  const server = await Replay.start({
    fixture: `zeptos/${options.script}`,
    mode: 'script',
    record,
  })
  const client = Client.create({
    plugins: [workspace({ root: work })],
    providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
    ...(options.store ? { store: options.store } : {}),
  })
  const session = await client.session.create({
    id: options.id,
    inbox: options.inbox,
    maxDepth: 2,
    maxDrives: options.maxDrives,
    model: 'custom-claude',
    // The fixtures script direct calls, as `zeptos exec --orchestration direct` runs them.
    orchestration: 'direct',
    policy: options.policy,
    relativeAddressing: options.relativeAddressing,
  })
  const messages: string[] = []
  session.on('request', (request) => {
    if (request.result?.ok) messages.push(request.result.ok.message)
  })
  await session.send({ prompt: options.prompt ?? 'ping', requestId: options.requestId ?? 'r1' })
  await session.settle()
  return { client, messages, record, server, session, work }
}

declare namespace host {
  type Options = {
    id?: string | undefined
    inbox?: boolean | undefined
    maxDrives?: number | undefined
    policy?: Tree.Policy | undefined
    prompt?: string | undefined
    relativeAddressing?: boolean | undefined
    requestId?: string | undefined
    script: string
    store?: Store.Store | undefined
    work?: string | undefined
  }
}

/**
 * Runs native `zeptos exec --max-depth 2` on `script`: `--ephemeral ping` by default, or `args` in
 * `work`.
 */
async function native(script: string, options: native.Options = {}) {
  const work = options.work ?? (await directory('zeptos-tree-work-'))
  const record = await directory('zeptos-tree-rec-')
  const server = await Replay.start({ fixture: `zeptos/${script}`, mode: 'script', record })
  const running = Util.promisify(ChildProcess.execFile)(
    new URL('zig-out/bin/zeptos', root).pathname,
    [
      'exec',
      '--orchestration',
      'direct',
      '-m',
      'custom-claude',
      '--max-depth',
      '2',
      ...(options.args ?? ['--ephemeral', 'ping']),
    ],
    {
      cwd: work,
      env: {
        ...process.env,
        ZEPTOS_ANTHROPIC_API_KEY: 'sk-replay',
        ZEPTOS_ANTHROPIC_BASE_URL: server.url,
      },
    },
  )
  running.child.stdin?.end()
  const { stderr, stdout } = await running
  await server.close()
  return { record, stderr, stdout, work }
}

declare namespace native {
  type Options = { args?: readonly string[] | undefined; work?: string | undefined }
}

describe('create', () => {
  test.each(scripts)('runs %s as zeptos does', async (script) => {
    const expected = await native(script)
    const run = await host({ script })
    await run.client.dispose()
    await run.server.close()

    expect(run.messages.map((message) => `${message}\n`).join('')).toBe(expected.stdout)
    expect(await sessions(run.record, run.work)).toStrictEqual(
      await sessions(expected.record, expected.work),
    )
    for (const dir of [run.record, run.work, expected.record, expected.work])
      await Fs.rm(dir, { force: true, recursive: true })
  })

  test('lets an agent close its sibling only under a policy that allows it', async () => {
    // Agent 1 closes agent 2, and the root answers by whether the close was refused or done.
    const refused = await host({ script: 'agents-siblings-close.json' })
    const closed = await host({
      policy: { close: { maxUp: 1 } },
      script: 'agents-siblings-close.json',
    })
    for (const run of [refused, closed]) await run.client.dispose()

    expect(refused.messages.at(-1)).toBe('Siblings refused.')
    expect(closed.messages.at(-1)).toBe('Siblings closed.')
  })

  test.each([
    [true, 'Waiting.\nHeard.\n'],
    [false, 'Waiting.\nDone.\n'],
  ])('with relativeAddressing %s sends what zeptos does', async (relativeAddressing, stdout) => {
    // The scripted worker sends to "parent" either way. Only with the flag does the tree resolve
    // it to agent 1, so the lead submits `parent heard` and the root answers `Heard.`.
    const flags = relativeAddressing ? ['--relative-addressing'] : []
    const expected = await native('agents-relative.json', {
      args: [...flags, '--ephemeral', 'ping'],
    })
    const run = await host({ relativeAddressing, script: 'agents-relative.json' })
    await run.client.dispose()
    await run.server.close()

    expect(expected.stdout).toBe(stdout)
    expect(run.messages.map((message) => `${message}\n`).join('')).toBe(stdout)
    expect(await sessions(run.record, run.work)).toStrictEqual(
      await sessions(expected.record, expected.work),
    )
    for (const dir of [run.record, run.work, expected.record, expected.work])
      await Fs.rm(dir, { force: true, recursive: true })
  })

  test.each([
    ['agents-wait.json', 'Waiting.\nWaited.\n'],
    ['agents-spawn.json', 'Waiting.\nDone.\n'],
  ])('restores the tree %s saved, as zeptos --resume does', async (script, first) => {
    // The second run reads the saved agent: its id, result, and usage, and the
    // next agent takes the next id. A completion the root already read is not routed again.
    const work = await directory('zeptos-tree-work-')
    const home = await directory('zeptos-tree-home-')
    const once = await native(script, { args: ['--home', home, 'ping'], work })
    const id = /zeptos: session (\S+)/.exec(once.stderr)![1]!
    const again = await native('agents-restart.json', {
      args: ['--home', home, '--resume', id, 'again'],
      work,
    })
    expect(once.stdout).toBe(first)
    expect(again.stdout).toBe('Waiting again.\nWaited again.\n')

    const store = Store.memory()
    const ours = await host({ script, store, work })
    await ours.client.dispose()
    await ours.server.close()
    const resumed = await host({
      id: ours.session.id,
      prompt: 'again',
      requestId: 'r2',
      script: 'agents-restart.json',
      store,
      work,
    })
    await resumed.client.dispose()
    await resumed.server.close()

    expect(ours.messages.map((message) => `${message}\n`).join('')).toBe(first)
    expect(resumed.messages).toStrictEqual(['Waiting again.', 'Waited again.'])
    expect(await sessions(resumed.record, work)).toStrictEqual(await sessions(again.record, work))
    for (const dir of [work, home, once.record, again.record, ours.record, resumed.record])
      await Fs.rm(dir, { force: true, recursive: true })
  })

  test('resumes a tree disposed during a tool call, each completion reaching its parent once', async () => {
    // The root spawns a lead, the lead spawns a worker and naps in Bash, and the worker's Bash
    // call touches `started` and sleeps. The session is disposed once `started` exists, as
    // `zig build replay` kills zeptos there, then created again on `agents-crash-resume.json`.
    const work = await directory('zeptos-tree-work-')
    const store = Store.memory()
    const record = await directory('zeptos-tree-rec-')
    const server = await Replay.start({
      fixture: 'zeptos/agents-crash.json',
      mode: 'script',
      record,
    })
    const client = Client.create({
      plugins: [workspace({ root: work })],
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
      store,
    })
    const session = await client.session.create({
      maxDepth: 2,
      model: 'custom-claude',
      orchestration: 'direct',
    })
    await session.send({ prompt: 'ping', requestId: 'r1' })
    const started = () =>
      Fs.stat(Path.join(work, 'started')).then(
        () => true,
        () => false,
      )
    await expect.poll(started, { timeout: 20_000 }).toBe(true)
    const before = await session.child.history({ id: 2 })
    await client.dispose()
    await server.close()

    const resumed = await host({
      id: session.id,
      prompt: 'next',
      requestId: 'r2',
      script: 'agents-crash-resume.json',
      store,
      work,
    })
    const after = await resumed.session.child.history({ id: 2 })
    expect(after.next).toBeGreaterThan(before.next)
    expect(after.events.map((event) => event.seq)).toStrictEqual(after.events.map((_, i) => i))
    await resumed.client.dispose()
    await resumed.server.close()

    expect(resumed.messages).toStrictEqual(['Next.', 'Done.'])
    const bodies = await Promise.all(
      (await Fs.readdir(resumed.record)).map(async (name) => {
        const entry = JSON.parse(await Fs.readFile(Path.join(resumed.record, name), 'utf8'))
        return (entry as { body: string }).body
      }),
    )
    // The most times one request names the agent's completion.
    const naming = (id: number) =>
      Math.max(
        ...bodies.map((body) => body.split(`<agent_completion agent_id=\\"${id}\\"`).length - 1),
      )
    expect({ agent1: naming(1), agent2: naming(2), sent: bodies.length }).toStrictEqual({
      agent1: 1,
      agent2: 1,
      sent: 8,
    })
    for (const dir of [work, record, resumed.record])
      await Fs.rm(dir, { force: true, recursive: true })
  })

  test('with maxDrives 1 runs the second agent after the first, as zeptos --max-drives 1 does', async () => {
    // The `agents-drives-bound.json` fixture: agent 1 holds the file `a-busy` for 5 s, and agent
    // 2 submits `PAR1ALLEL` when it finds it 0.5 s in, else `SER1IAL`. The answers are zeptos's in
    // replay.
    const one = await host({ maxDrives: 1, script: 'agents-drives-bound.json' })
    const many = await host({ script: 'agents-drives-bound.json' })
    const waited = await host({ maxDrives: 1, script: 'agents-drives.json' })
    for (const run of [one, many, waited]) await run.client.dispose()

    expect(one.messages).toStrictEqual(['Waiting.', 'Got A.', 'Serial.'])
    // The `agents-drives.json` fixture: the lead spawns a child and ends its turn, which gives
    // the one drive up, and submits from the child's completion. The root answers `Done.` only to
    // that.
    expect(waited.messages.at(-1)).toBe('Done.')
    expect(many.messages).toStrictEqual(['Waiting.', 'Parallel.', 'Got A.'])
    const client = Client.create({
      plugins: [workspace({ root: '.' })],
      providers: [anthropic()],
    })
    await expect(
      Session.create(client, { maxDepth: 1, maxDrives: 0 }),
    ).rejects.toThrowErrorMatchingInlineSnapshot(
      `[Session.InvalidOptionError: The option \`maxDrives\` needs to be a whole number of at least 1.]`,
    )
  })

  test('throws for agents without the workspace plugin', async () => {
    const client = Client.create({ defaults: [], providers: [anthropic()] })

    await expect(
      Session.create(client, { maxDepth: 1 }),
    ).rejects.toThrowErrorMatchingInlineSnapshot(
      `[Session.InvalidOptionError: The option \`maxDepth\` needs the workspace plugin.]`,
    )
  })
})

describe('createChild', () => {
  const input = { prompt: 'Say hello.', requestId: 'greeting' }
  const settings = { maxDepth: 2, model: 'custom-claude', orchestration: 'direct' } as const

  test('opens a conversation without a turn and wakes it after restart', async () => {
    const store = Store.memory()
    const server = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    const client = Client.create({
      plugins: [workspace({ root: '.' })],
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
      store,
    })
    const options = { ...settings, id: 'conversation' }
    const session = await client.session.create(options)
    const start = { mode: 'foreground', requestId: 'chat' } as const
    await expect(session.child.create({ prompt: '' })).rejects.toMatchObject({
      code: 'invalid-command',
    })
    await expect(
      session.child.create({ ...start, completion: 'parent', prompt: '' }),
    ).rejects.toMatchObject({ code: 'invalid-command' })
    const child = await session.child.create(start)
    await session.settle()
    expect(child).toMatchObject({ mode: 'foreground', prompt: '', status: 'completed' })
    expect(await store.read(`journal/${child.sessionId}`, 0, 1)).toStrictEqual([])
    expect((await session.child.history(child)).events).toStrictEqual([])
    const rows = await store.read(`tree/${session.id}`, 0, 100)
    expect(rows.map((row) => JSON.parse(row))).toContainEqual(
      expect.objectContaining({ idle: true, node: child.id, revision: 0, virgin: true }),
    )
    await session.dispose()
    await expect(client.session.create({ id: child.sessionId })).rejects.toMatchObject({
      code: 'invalid-command',
    })

    const resumed = await client.session.create(options)
    expect(await resumed.child.create(start)).toStrictEqual(child)
    const target = { id: child.id, prompt: 'Hi', requestId: 'first' }
    await resumed.child.send(target)
    expect((await resumed.child.wait(target)).status).toBe('completed')
    await resumed.settle()
    const { events } = await resumed.child.history(child)
    expect(
      events.filter((event) => event.type === 'run.started').map((event) => event.requestId),
    ).toStrictEqual(['first'])
    expect(await store.read(`journal/${child.sessionId}`, 0, 1)).toHaveLength(1)
    expect((await resumed.history()).events).toStrictEqual([])
    await client.dispose()
    await server.close()
  })

  test('keeps host completions private and binds retries to the original settings', async () => {
    const store = Store.memory()
    const server = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    const zeptos = new URL('../../../zig-out/bin/zeptos', import.meta.url).pathname
    const command = `${zeptos} hand --stdio -C .`
    const providers = [
      anthropic({ apiKey: 'sk-replay', baseUrl: server.url }),
      { ...anthropic({ apiKey: 'sk-replay', baseUrl: server.url }), harness: 'plain', id: 'plain' },
    ] as const
    const client = Client.create({
      plugins: ['local', 'remote'].map((id) => hand({ command, id })),
      providers,
      store,
    })
    const options = { ...settings, hand: 'local', id: 'private' }
    const session = await client.session.create(options)
    const start = { ...input, completion: 'host', hand: 'remote', model: 'other-claude' } as const
    await expect(session.child.create({ ...start, hand: 'missing' })).rejects.toThrow(
      Session.InvalidOptionError,
    )
    // The plain harness has no tools for a hand to run, attached or not.
    const plain = { ...input, model: 'other', provider: 'plain' } as const
    const reason = 'The option `provider` cannot run the model on `plain` with the hand plugin'
    await expect(session.child.create(plain)).rejects.toThrow(reason)
    const lazy = Client.create({ plugins: [hand({ command, workspace: '/' })], providers })
    const unattached = await lazy.session.create(settings)
    await expect(unattached.child.create(plain)).rejects.toThrow(reason)
    await lazy.dispose()
    const child = await session.child.create(start)
    await session.settle()
    const rows = await store.read(`tree/${session.id}`, 0, 100)
    expect(rows.map((row) => JSON.parse(row))).toContainEqual(
      expect.objectContaining({ hand: 'remote', model: 'other-claude', node: child.id }),
    )
    expect((await session.child.wait({ id: child.id, requestId: 'agent-task' })).status).toBe(
      'completed',
    )
    expect((await session.history()).events).toStrictEqual([])
    await session.dispose()

    const resumed = await client.session.create(options)
    expect((await resumed.child.create(start)).sessionId).toBe(child.sessionId)
    for (const change of [
      { completion: 'parent' },
      { hand: 'local' },
      { mode: 'foreground' },
      { model: 'custom-claude' },
    ] as const)
      await expect(resumed.child.create({ ...start, ...change })).rejects.toMatchObject({
        code: 'conflict',
      })
    await resumed.settle()
    expect((await resumed.history()).events).toStrictEqual([])
    await client.dispose()
    await server.close()
  })

  test('keeps each agent on its own provider and key across restarts', async () => {
    const store = Store.memory()
    const claude = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    const gpt = await Replay.start({ fixture: 'zeptos/agents-mixed.json', mode: 'script' })
    // Each server's requests by the keys they carry. The mock leaves keys out of its records.
    const keys = new Map<string, Set<string | null>>()
    const transport = http({
      fetch(url, init) {
        const headers = new Headers(init?.headers)
        const { origin } = new URL(String(url))
        const seen = keys.get(origin) ?? new Set()
        seen.add(headers.get('x-api-key')).add(headers.get('authorization'))
        keys.set(origin, seen)
        return fetch(url, init)
      },
    })
    const lead = anthropic({ apiKey: 'key-claude', baseUrl: claude.url, transport })
    const other = openai({ apiKey: 'key-gpt', baseUrl: gpt.url, transport })
    const config = { plugins: [workspace({ root: '.' })], store }
    const options = { ...settings, id: 'mixed' }

    const client = Client.create({ ...config, providers: [lead, other] })
    const session = await client.session.create(options)
    const child = await session.child.create({
      ...input,
      completion: 'host',
      model: 'acme-gpt',
      provider: 'openai',
    })
    expect(child).toMatchObject({ harness: 'codex', model: 'acme-gpt', provider: 'openai' })
    await session.settle()
    // An agent of the agent goes back to the lead's provider.
    const leaf = await session.child.create({
      ...input,
      completion: 'host',
      model: 'custom-claude',
      parentId: child.id,
      provider: 'anthropic',
    })
    expect(leaf).toMatchObject({ harness: 'claude', provider: 'anthropic' })
    await session.settle()
    const task = await session.child.wait({ id: leaf.id, requestId: 'agent-task' })
    expect(task.result?.ok?.message).toBe('Hello from zeptos.')
    await client.dispose()

    // Without its provider only that agent fails, and no other provider reads its history.
    const alone = Client.create({ ...config, providers: [lead] })
    const without = await alone.session.create(options)
    const lost = { id: child.id, prompt: 'Say bye.', requestId: 'lost' }
    await without.child.send(lost)
    const failed = await without.child.wait(lost)
    expect(failed).toMatchObject({ status: 'failed' })
    expect(failed.result?.error).toContain('no provider named openai')
    await without.send({ prompt: 'ping', requestId: 'r1' })
    expect((await without.wait({ requestId: 'r1' })).status).toBe('completed')
    await alone.dispose()

    const again = Client.create({ ...config, providers: [lead, other] })
    const resumed = await again.session.create(options)
    const bye = { id: child.id, prompt: 'Say bye.', requestId: 'bye' }
    await resumed.child.send(bye)
    expect((await resumed.child.wait(bye)).result?.ok?.message).toBe('Bye.')
    await again.dispose()
    expect(keys).toStrictEqual(
      new Map([
        [gpt.url, new Set([null, 'Bearer key-gpt'])],
        [claude.url, new Set(['key-claude', null])],
      ]),
    )
    await claude.close()
    await gpt.close()
  })

  test('runs an agent that the lead starts on another provider with its own key', async () => {
    const fixture = { fixture: 'zeptos/agents-lead-mixed.json', mode: 'script' } as const
    // `spawn_agent` lists the models of a provider with at most 32.
    for (const [count, listed] of [
      [32, true],
      [33, false],
    ] as const) {
      const claude = await Replay.start(fixture)
      const gpt = await Replay.start(fixture)
      const keys = new Set<string>()
      const bodies: string[] = []
      const transport = http({
        async fetch(url, init) {
          const headers = new Headers(init?.headers)
          const key = headers.get('x-api-key') ?? headers.get('authorization')
          keys.add(`${new URL(String(url)).origin} ${key}`)
          bodies.push(await new Response(init?.body).text())
          return fetch(url, init)
        },
      })
      const names = Array.from({ length: count - 1 }, (_, i) => `acme-other-${i}`)
      const acme = Provider.define({
        baseUrl: 'https://api.acme.example/v1',
        id: 'acme',
        models: Object.fromEntries(['acme-gpt', ...names].map((name) => [name, {}])),
        protocol: 'openai-responses',
      })
      const store = Store.memory()
      const config = {
        plugins: [workspace({ root: '.' })],
        providers: [
          anthropic({ apiKey: 'key-claude', baseUrl: claude.url, transport }),
          acme({ apiKey: 'key-gpt', baseUrl: gpt.url, transport }),
        ],
        store,
      }
      const options = { id: 'lead', maxDepth: 1, orchestration: 'direct' } as const
      const client = Client.create(config)
      const session = await client.session.create(options)
      await session.send({ prompt: 'ping' })
      await session.settle()
      // The three refused calls started no agent.
      const place = { harness: 'codex', id: 1, model: 'acme-gpt', provider: 'acme' }
      expect(session.child.list()).toMatchObject([place])
      await client.dispose()

      const again = Client.create(config)
      const resumed = await again.session.create(options)
      const more = { id: 1, prompt: 'Again.', requestId: 'again' }
      await resumed.child.send(more)
      expect((await resumed.child.wait(more)).result?.ok?.message).toBe('Again, hello.')
      expect(resumed.child.list()).toMatchObject([place])
      await again.dispose()

      expect(bodies[0]?.includes('; acme: any model it serves.')).toBe(!listed)
      expect(bodies[0]?.includes('; acme: acme-gpt, acme-other-0, ')).toBe(listed)
      expect(keys).toStrictEqual(new Set([`${claude.url} key-claude`, `${gpt.url} Bearer key-gpt`]))
      await claude.close()
      await gpt.close()
    }
  })

  test('keeps the label of an agent across a restart whose session lists others', async () => {
    const server = await Replay.start({ fixture: 'zeptos/agents-labels.json', mode: 'script' })
    const store = Store.memory()
    for (const agentLabels of [['thread', 'helper'], ['other']]) {
      const client = Client.create({
        plugins: [workspace({ root: '.' })],
        providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
        store,
      })
      const session = await client.session.create({
        agentLabels,
        id: 'lead',
        maxDepth: 1,
        orchestration: 'direct',
      })
      if (agentLabels.length > 1) {
        await session.send({ prompt: 'ping' })
        await session.settle()
      }
      // The call with the unlisted label started no agent.
      expect(session.child.list().map(({ id, label }) => [id, label])).toStrictEqual([
        [1, 'helper'],
        [2, undefined],
      ])
      await client.dispose()
    }
    await server.close()
  })

  test('refuses labels that spawn_agent cannot list', async () => {
    const client = Client.create({
      plugins: [workspace({ root: '.' })],
      providers: [anthropic({ apiKey: 'sk-replay' })],
    })
    const many = Array.from({ length: 17 }, (_, i) => `label-${i}`)
    // 22 characters of 3 bytes are 66 bytes.
    for (const agentLabels of [[''], ['a\n'], ['a', 'a'], many, ['\u20ac'.repeat(22)]])
      await expect(client.session.create({ agentLabels, maxDepth: 1 })).rejects.toThrow(
        'agentLabels',
      )
    await client.session.create({ agentLabels: many.slice(1), maxDepth: 1 })
    await client.dispose()
  })

  test('ends a spawn past its deadline while its provider is readied, and holds up no other call', async () => {
    const server = await Replay.start({ fixture: 'zeptos/agents-lead-late.json', mode: 'script' })
    // The rules for the other provider's harness take longer than the call may.
    const read = Promise.withResolvers<void>()
    const reading = Promise.withResolvers<void>()
    const slow = Plugin.from({
      config: () => ({
        workspace: {
          environment: {
            isGit: false,
            osVersion: '',
            platform: 'linux',
            shell: 'bash',
            workdir: '/',
          },
          async rules(harness) {
            if (harness === 'codex') {
              reading.resolve()
              await read.promise
            }
            return { instructions: '', skills: '' }
          },
          run: async () => ({ error: true, text: '' }),
        },
      }),
      id: 'slow',
    })
    const acme = Provider.define({
      baseUrl: server.url,
      id: 'acme',
      models: { 'acme-gpt': {} },
      protocol: 'openai-responses',
    })
    const client = Client.create({
      deadlines: { toolMs: 1000 },
      plugins: [slow],
      providers: [
        anthropic({ apiKey: 'sk-replay', baseUrl: server.url }),
        acme({ apiKey: 'sk-replay' }),
      ],
    })
    const session = await client.session.create({ maxDepth: 1, orchestration: 'direct' })
    const calls: string[] = []
    session.on('events', (events) => {
      for (const event of events)
        if (event.type === 'tool.result')
          calls.push(`${event.payload.tool} ${event.payload.status}`)
    })
    const request = await session.send({ prompt: 'ping' })
    await reading.promise

    // Another agent's call runs while the spawn waits.
    const other = await session.child.create({ completion: 'host', prompt: 'Count to three.' })
    await session.child.wait({ id: other.id, requestId: 'agent-task' })
    const { events } = await session.child.history(other)
    expect(events.filter((event) => event.type === 'tool.result')).toMatchObject([
      { payload: { status: 'completed', tool: 'submit_result' } },
    ])
    expect(calls).toStrictEqual([])

    // The lead's next call runs once the spawn has ended.
    expect((await session.wait(request)).result?.ok?.message).toBe('Done.')
    expect(calls).toStrictEqual(['spawn_agent failed', 'list_agents completed'])

    read.resolve()
    // The host's next agent takes the second id, so the late call took none.
    const own = await session.child.create({
      mode: 'foreground',
      model: 'acme-gpt',
      provider: 'acme',
    })
    expect(own.id).toBe(2)
    expect(session.child.list()).toMatchObject([
      { id: 1, provider: 'anthropic' },
      { id: 2, model: 'acme-gpt', provider: 'acme' },
    ])
    await client.dispose()
    await server.close()
  })

  test('sends each agent to the URL that its provider routes its model to', async () => {
    const lead = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    const first = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    const second = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    const urls = new Map([
      ['custom-first', first.url],
      ['custom-second', second.url],
    ])
    const sent: string[] = []
    const transport = http({
      async fetch(url, init) {
        const { model } = (await new Response(init?.body).json()) as { model: string }
        sent.push(`${model} ${new URL(String(url)).origin}`)
        return fetch(url, init)
      },
    })
    const split = Provider.from({
      baseUrl: 'http://unrouted.test',
      id: 'split',
      route(options) {
        const baseUrl = urls.get(options.model)
        return baseUrl ? { baseUrl, contextWindow: undefined, harness: 'claude' } : undefined
      },
      transport,
    })
    const client = Client.create({
      plugins: [workspace({ root: '.' })],
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: lead.url }), split],
    })
    const session = await client.session.create(settings)
    const start = { completion: 'host', prompt: 'Say hello.', provider: 'split' } as const
    for (const model of urls.keys()) {
      const child = await session.child.create({ ...start, model })
      const task = await session.child.wait({ id: child.id, requestId: 'agent-task' })
      expect(task.result?.ok).toMatchObject({ message: 'Hello from zeptos.', model })
    }
    await expect(session.child.create({ ...start, model: 'other' })).rejects.toThrow(
      Session.InvalidOptionError,
    )
    expect(sent).toStrictEqual([`custom-first ${first.url}`, `custom-second ${second.url}`])
    await client.dispose()
    await Promise.all([lead.close(), first.close(), second.close()])
  })

  test('refuses creation at depth zero without a tree', async () => {
    const client = Client.create({ defaults: [], providers: [anthropic()] })
    const session = await client.session.create()
    expect(session.child.list({ limit: 1 })).toStrictEqual([])
    await expect(session.child.create(input)).rejects.toMatchObject({
      id: 0,
      name: 'Session.ChildRefusedError',
      reason: 'too-deep',
    })
    await client.dispose()
  })

  test('pages retained children without reading sleeping leaves and wakes only the target', async () => {
    const memory = Store.memory()
    const reads = new Set<string>()
    const store = Store.from({
      append: memory.append,
      read(scope, from, limit) {
        reads.add(scope)
        return memory.read(scope, from, limit)
      },
    })
    const server = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    const client = Client.create({
      plugins: [workspace({ root: '.' })],
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
      store,
    })
    const options = { ...settings, id: 'retained', maxAgents: 2, maxDrives: 1 }
    const session = await client.session.create(options)
    for (let i = 1; i <= 18; i++) {
      const child = await session.child.create({ ...input, requestId: `agent${i}` })
      expect(child.id).toBe(i)
      await session.settle()
    }
    const nodes = session.child.list()
    expect(nodes).toHaveLength(18)
    const first = nodes[0]!
    const target = { id: first.id, prompt: 'Again.', requestId: 'again' }
    reads.clear()
    await session.child.send(target)
    await session.settle()
    expect(reads.has(`journal/${first.sessionId}`)).toBe(true)
    const receipt = await session.child.wait(target)
    expect(receipt.status).toBe('completed')
    const { next } = await session.child.history(first)
    await session.dispose()

    reads.clear()
    const resumed = await client.session.create(options)
    await resumed.settle()
    expect(resumed.child.list()).toStrictEqual(nodes)
    expect(resumed.child.list({ after: 15, limit: 2 })).toStrictEqual(nodes.slice(15, 17))
    expect(resumed.child.list({ after: 18, limit: 500 })).toStrictEqual([])
    expect(resumed.child.list({ after: 2 ** 32 })).toStrictEqual([])
    for (const limit of [0, 1.5, 501])
      expect(() => resumed.child.list({ limit })).toThrow(Session.InvalidOptionError)
    for (const node of nodes)
      for (const prefix of ['journal', 'log', 'child'])
        expect(reads.has(`${prefix}/${node.sessionId}`)).toBe(false)

    const preview = await resumed.child.history({ id: first.id, limit: 1 })
    expect(preview.next).toBe(1)
    expect(reads.has(`journal/${first.sessionId}`)).toBe(false)
    expect(reads.has(`child/${first.sessionId}`)).toBe(false)
    await resumed.child.send({ id: first.id, prompt: 'Wake up.' })
    expect(await resumed.child.send(target)).toStrictEqual(receipt)
    await resumed.settle()
    const page = await resumed.child.history({ after: next, id: first.id })
    expect(page.events[0]?.seq).toBe(next)
    expect(page.events.at(-1)?.type).toBe('run.completed')
    expect(reads.has(`journal/${first.sessionId}`)).toBe(true)
    for (const node of nodes.slice(1)) expect(reads.has(`journal/${node.sessionId}`)).toBe(false)
    await client.dispose()
    await server.close()
  })

  test('a failed journal read on wake closes the root without replaying the assignment', async () => {
    const memory = Store.memory()
    let unavailable = ''
    const store = Store.from({
      append: memory.append,
      read(scope, from, limit) {
        if (scope === unavailable) throw new Error('Journal unavailable.')
        return memory.read(scope, from, limit)
      },
    })
    const server = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    const client = Client.create({
      plugins: [workspace({ root: '.' })],
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
      store,
    })
    const session = await client.session.create(settings)
    const child = await session.child.create(input)
    await session.settle()
    const before = await memory.read(`log/${child.sessionId}`, 0, 100)
    unavailable = `journal/${child.sessionId}`
    const errors: unknown[] = []
    session.on('error', (event) => errors.push(event.error))
    await session.child.send({ id: child.id, prompt: 'Wake up.' })
    await expect(session.settle()).rejects.toThrow(Session.ClosedError)
    await client.dispose()
    expect(errors).toStrictEqual([new Error('Journal unavailable.')])
    expect(await memory.read(`log/${child.sessionId}`, 0, 100)).toStrictEqual(before)
    await server.close()
  })

  test('recovers a nested completion once when its parent slept before delivery', async () => {
    const store = Store.memory()
    const server = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    const client = Client.create({
      plugins: [workspace({ root: '.' })],
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
      store,
    })
    const options = { ...settings, id: 'nested' }
    const session = await client.session.create(options)
    const parent = await session.child.create(input)
    await session.settle()
    const before = await session.child.history(parent)

    // Keep the store at the cut between the nested result and its delivery to the parent.
    const cut = Store.memory()
    for (const id of [session.id, parent.sessionId])
      for (const prefix of ['journal', 'log', 'owner']) {
        const scope = `${prefix}/${id}`
        await cut.append(scope, 0, await store.read(scope, 0, 100))
      }
    const leaf = await session.child.create({ ...input, parentId: parent.id })
    await session.settle()
    await client.dispose()
    for (const prefix of ['journal', 'log', 'owner']) {
      const scope = `${prefix}/${leaf.sessionId}`
      await cut.append(scope, 0, await store.read(scope, 0, 100))
    }
    const rows = await store.read('tree/nested', 0, 100)
    const end = rows.findIndex((row) => {
      const entry = JSON.parse(row) as { idle?: boolean; node: number }
      return entry.node === leaf.id && entry.idle
    })
    expect(end).toBeGreaterThan(0)
    await cut.append('tree/nested', 0, rows.slice(0, end + 1))

    const recovery = Client.create({
      plugins: [workspace({ root: '.' })],
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
      store: cut,
    })
    for (let attempt = 0; attempt < 2; attempt++) {
      const resumed = await recovery.session.create(options)
      await resumed.settle()
      const { events } = await resumed.child.history({ after: before.next, id: parent.id })
      expect(events.filter((event) => event.type === 'run.completed')).toHaveLength(1)
      await resumed.dispose()
    }
    await recovery.dispose()
    await server.close()
  })

  test('reopens a tree that a completion woke past maxAgents', async () => {
    const server = await Replay.start({ fixture: 'zeptos/agents-wake-full.json', mode: 'script' })
    const full = Promise.withResolvers<void>()
    const reopened = Promise.withResolvers<void>()
    const woken = Promise.withResolvers<void>()
    const client = Client.create({
      plugins: [workspace({ root: '.' })],
      providers: [
        anthropic({
          apiKey: 'sk-replay',
          baseUrl: server.url,
          transport: http({
            async fetch(input, init) {
              const body = new TextDecoder().decode(init.body as Uint8Array)
              const wakes = body.includes('<agent_completion agent_id=\\"2\\"')
              if (wakes) woken.resolve()
              const stopped = new Promise((resolve) =>
                init.signal?.addEventListener('abort', resolve, { once: true }),
              )
              if (wakes || body.includes('Fill the tree.'))
                await Promise.race([reopened.promise, stopped])
              else if (body.includes('Delegated task:')) await Promise.race([full.promise, stopped])
              return fetch(input, init)
            },
          }),
        }),
      ],
      store: Store.memory(),
    })
    try {
      const options = { ...settings, id: 'woken', maxAgents: 2 }
      const session = await client.session.create(options)
      // The parent spawns agent 2, which keeps its place after it ends, and goes idle.
      const parent = await session.child.create({
        completion: 'host',
        mode: 'foreground',
        prompt: 'ping',
      })
      await session.child.wait({ id: parent.id, requestId: 'agent-task' })

      // The idle parent holds no place, so a peer fills the tree before the completion wakes it.
      await session.child.create({ completion: 'host', prompt: 'Fill the tree.' })
      const extra = { completion: 'host', prompt: 'Say hello.', requestId: 'extra' } as const
      await expect(session.child.create(extra)).rejects.toMatchObject({ reason: 'full' })
      full.resolve()
      await woken.promise
      await session.dispose()

      const resumed = await client.session.create(options)
      await expect(resumed.child.create(extra)).rejects.toMatchObject({ reason: 'full' })
      reopened.resolve()
      await resumed.settle()
      const { events } = await resumed.child.history(parent)
      expect(events.filter((event) => event.type === 'run.completed')).toHaveLength(2)
      expect(await resumed.child.create(extra)).toMatchObject({ id: 4 })
      await resumed.settle()
    } finally {
      await client.dispose()
      await server.close()
    }
  })

  test('recovers only the missing recipient of a foreground prompt', async () => {
    const server = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    const store = Store.memory()
    const cut = Store.memory()
    const config = {
      plugins: [workspace({ root: '.' })],
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
    }
    const client = Client.create({ ...config, store })
    const recovery = Client.create({ ...config, store: cut })
    try {
      const options = { ...settings, id: 'fanout', maxAgents: 1, maxDrives: 1 }
      const session = await client.session.create(options)
      const peer = await session.child.create({ mode: 'foreground' })
      const source = await session.child.create({
        completion: ['parent', 0, peer.id, peer.id],
        mode: 'foreground',
        prompt: 'Say hello.',
      })
      await session.settle()
      for (const page of [await session.history(), await session.child.history(peer)])
        expect(page.events.filter((event) => event.type === 'run.completed')).toHaveLength(1)
      await session.dispose()

      // The root committed its turn, but neither receipt reached the sender's tree row.
      for (const id of [session.id, source.sessionId])
        for (const prefix of ['journal', 'log', 'owner']) {
          const scope = `${prefix}/${id}`
          await cut.append(scope, 0, await store.read(scope, 0, 100))
        }
      const rows = await store.read('tree/fanout', 0, 100)
      const end = rows.findIndex((row) => {
        const entry = JSON.parse(row) as { idle?: boolean; node: number }
        return entry.node === source.id && entry.idle
      })
      expect(end).toBeGreaterThan(0)
      await cut.append('tree/fanout', 0, rows.slice(0, end + 1))
      for (let attempt = 0; attempt < 2; attempt++) {
        const resumed = await recovery.session.create(options)
        await resumed.settle()
        for (const page of [await resumed.history(), await resumed.child.history(peer)])
          expect(page.events.filter((event) => event.type === 'run.completed')).toHaveLength(1)
        await resumed.dispose()
      }
    } finally {
      await recovery.dispose()
      await client.dispose()
      await server.close()
    }
  })

  test('deduplicates by root and parent across simultaneous calls and restart', async () => {
    const store = Store.memory()
    const ids = new Set<string>()
    for (const id of ['first', 'second']) {
      const server = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
      const client = Client.create({
        plugins: [workspace({ root: '.' })],
        providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
        store,
      })
      const session = await client.session.create({ ...settings, id })
      const [child, duplicate] = await Promise.all([
        session.child.create(input),
        Session.createChild(session, input),
      ])
      expect(child).toMatchObject({
        depth: 1,
        id: 1,
        parentId: 0,
        mode: 'background',
        prompt: 'Say hello.',
      })
      expect(duplicate.sessionId).toBe(child.sessionId)
      expect(await store.read(`owner/${child.sessionId}`, 0, 1)).toStrictEqual([JSON.stringify(id)])
      ids.add(child.sessionId)
      await session.settle()
      await session.dispose()

      const resumed = await client.session.create({ ...settings, id, model: 'other-claude' })
      expect((await resumed.child.create(input)).sessionId).toBe(child.sessionId)
      expect(resumed.child.list()).toHaveLength(1)
      await expect(resumed.child.create({ ...input, prompt: 'Other.' })).rejects.toMatchObject({
        code: 'conflict',
      })
      await expect(resumed.child.create({ ...input, parentId: 77 })).rejects.toThrow(
        Session.UnknownChildError,
      )
      await expect(resumed.child.create({ ...input, requestId: 'agent-x' })).rejects.toMatchObject({
        code: 'invalid-command',
      })
      const nested = await resumed.child.create({
        ...input,
        parentId: child.id,
        prompt: 'Say hi.',
      })
      expect(nested).toMatchObject({ depth: 2, id: 2, parentId: 1 })
      const rows = await store.read(`tree/${id}`, 0, 100)
      expect(rows.map((row) => JSON.parse(row))).toContainEqual(
        expect.objectContaining({ model: 'custom-claude', session: nested.sessionId }),
      )
      await expect(resumed.child.create({ ...input, parentId: nested.id })).rejects.toMatchObject({
        reason: 'too-deep',
      })
      await resumed.settle()
      expect((await resumed.child.wait({ id: 2, requestId: 'agent-task' })).status).toBe(
        'completed',
      )
      expect(resumed.child.list({ after: 1, depth: 1, limit: 1 })).toStrictEqual([])
      expect(resumed.child.list({ after: 1, depth: 2, limit: 1 })).toStrictEqual([
        resumed.tree().nodes[2],
      ])
      resumed.child.close({ id: child.id })
      expect(resumed.child.list().map((node) => node.status)).toStrictEqual(['closed', 'closed'])
      await client.dispose()
      await server.close()
    }
    expect(ids.size).toBe(2)
  })

  test('a refused create row stops the session before the first child event', async () => {
    const memory = Store.memory()
    const store = Store.from({
      async append(scope, expected, rows) {
        if (scope.startsWith('tree/')) throw new Error('Tree unavailable.')
        await memory.append(scope, expected, rows)
      },
      read: memory.read,
    })
    const server = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    const client = Client.create({
      plugins: [workspace({ root: '.' })],
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
      store,
    })
    const session = await client.session.create(settings)
    const events: string[] = []
    session.on('child', (batch) => events.push(...batch.events.map((event) => event.type)))
    await expect(session.child.create(input)).rejects.toThrow(Session.ClosedError)
    expect(session.status).toBe('closed')
    await client.dispose()
    expect(events).toStrictEqual([])
  })
})

describe('retainChild', () => {
  test('commits a model child once and wakes it after restart', async () => {
    const store = Store.memory()
    const { client, server, session } = await host({ script: 'agents-host-message.json', store })
    const child = session.child.list()[0]!
    await expect(session.child.retain({ id: 0 })).rejects.toThrow(Session.UnknownChildError)
    await session.child.retain(child)
    const scope = `tree/${session.id}`
    const rows = await store.read(scope, 0, 100)
    expect(JSON.parse(rows.at(-1)!)).toMatchObject({
      create_id: expect.any(String),
      foreground: true,
      idle: true,
      node: child.id,
    })
    await Session.retainChild(session, child)
    expect(await store.read(scope, 0, 100)).toStrictEqual(rows)
    await session.dispose()

    const resumed = await client.session.create({
      id: session.id,
      maxDepth: 2,
      model: 'custom-claude',
      orchestration: 'direct',
    })
    expect(resumed.child.list()).toStrictEqual([{ ...child, mode: 'foreground' }])
    const target = { id: child.id, prompt: 'Now say bye.', requestId: 'bye' }
    await resumed.child.send(target)
    expect((await resumed.child.wait(target)).result?.ok?.message).toBe('Said bye.')
    await resumed.settle()
    resumed.child.close(child)
    await expect(resumed.child.retain(child)).rejects.toMatchObject({ reason: 'closing' })
    await client.dispose()
    await server.close()
  })
})

describe('sendChild', () => {
  test('reports one child reply to its peer and parent once, including after restart', async () => {
    const record = await directory('zeptos-child-reports-')
    const server = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script', record })
    const client = Client.create({
      plugins: [workspace({ root: '.' })],
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
      store: Store.memory(),
    })
    try {
      const options = { id: 'reports', maxDepth: 1, orchestration: 'direct' } as const
      const session = await client.session.create(options)
      const peer = await session.child.create({ mode: 'foreground' })
      const { id } = await session.child.create({ mode: 'foreground' })
      const target = { completion: ['parent', peer.id], id, prompt: 'Say hello.' } as const
      await expect(session.child.send({ ...target, steer: true })).rejects.toMatchObject({
        code: 'invalid-command',
      })
      for (const completion of [[], [-1], [2 ** 32], [0.5], Array<number>(17).fill(0)])
        await expect(session.child.send({ ...target, completion })).rejects.toMatchObject({
          code: 'invalid-command',
        })

      const { requestId } = await session.child.send(target)
      await session.settle()
      const receipt = await session.child.wait({ id, requestId })
      expect(receipt.result?.ok?.message).toBe('Hello from zeptos.')
      await session.dispose()

      const resumed = await client.session.create(options)
      expect(await resumed.child.send({ ...target, requestId })).toStrictEqual(receipt)
      await expect(
        resumed.child.send({ ...target, completion: 'parent', requestId }),
      ).rejects.toMatchObject({ code: 'conflict' })
      await resumed.settle()
      for (const page of [await resumed.history(), await resumed.child.history(peer)])
        expect(page.events.filter((event) => event.type === 'run.completed')).toHaveLength(1)
      // One original request and two private deliveries. Neither recipient reports back.
      const bodies = await sessions(record, process.cwd())
      expect(await Fs.readdir(record)).toHaveLength(3)
      expect(bodies.filter((body) => body.includes('Hello from zeptos.'))).toHaveLength(2)
    } finally {
      await client.dispose()
      await server.close()
      await Fs.rm(record, { force: true, recursive: true })
    }
  })

  test('isolates the same node and request id in two roots on one store', async () => {
    const store = Store.memory()
    const runs = await Promise.all(
      ['left', 'right'].map((id) => host({ id, script: 'agents-host-message.json', store })),
    )
    const target = { id: 1, requestId: 'shared' }
    const ids = runs.map((run) => run.session.child.list()[0]!.sessionId)
    expect(new Set(ids).size).toBe(2)
    for (const run of runs) {
      const { session } = run
      expect(await session.child.get(target)).toBeUndefined()
      const prompt = `Now say bye. Only for ${session.id}.`
      await session.child.send({ ...target, prompt })
      expect((await session.child.wait(target)).status).toBe('completed')
      const child = session.child.list()[0]!
      expect(await store.read(`child/${child.sessionId}`, 0, 2)).toStrictEqual([
        JSON.stringify({ request_id: target.requestId, completion: 'host', prompt, steer: false }),
      ])
      await run.client.dispose()
      await run.server.close()
      for (const dir of [run.work, run.record]) await Fs.rm(dir, { force: true, recursive: true })
    }
  })

  test('starts another turn for a result that a cancelled turn had not read', async () => {
    const server = await Replay.start({ fixture: 'zeptos/agents-labels.json', mode: 'script' })
    const client = Client.create({
      plugins: [workspace({ root: await directory('zeptos-tree-work-') })],
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
    })
    const session = await client.session.create({
      maxDepth: 1,
      model: 'custom-claude',
      orchestration: 'direct',
    })
    // An agent's result steers into the root's `sleep 5`, which the cancel ends.
    const messages: string[] = []
    const steered = new Promise<void>((resolve) => {
      session.on('events', (events) => {
        for (const event of events) {
          if (event.type === 'assistant.message') messages.push(event.payload.text)
          if (event.type === 'result' && event.payload.steered) resolve()
        }
      })
    })
    await session.send({ prompt: 'ping', requestId: 'go' })
    await steered
    await session.cancel({ requestId: 'go' })
    await session.settle()
    expect(messages).toStrictEqual(['Done.'])
    await client.dispose()
  })

  test('keeps an assigned turn on a steer and omits only live deltas from history', async () => {
    const server = await Replay.start({
      fixture: 'zeptos/agents-host-message.json',
      mode: 'script',
    })
    const client = Client.create({
      plugins: [workspace({ root: '.' }), stream({ toolInput: true })],
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
    })
    const session = await client.session.create({
      maxDepth: 2,
      model: 'custom-claude',
      orchestration: 'direct',
    })
    const target = { id: 1, prompt: 'Also greet me.', requestId: 'greet', steer: true }
    const submitted: Promise<Session.Request>[] = []
    const roots: number[] = []
    const live: string[] = []
    session.on('history', (event) => {
      if (event.id === 0) roots.push(event.through)
    })
    session.on('child', (child) => {
      for (const event of child.events) {
        if (event.type === 'run.started') submitted.push(session.child.send(target))
        if (event.type === 'assistant.delta') live.push(event.payload.text)
      }
    })
    await session.send({ prompt: 'ping' })
    await session.settle()
    await Promise.all(submitted)
    expect(live.length).toBeGreaterThan(0)
    expect(roots.at(-1)).toBe((await session.history()).next)
    expect((await session.child.wait(target)).result).toStrictEqual({
      error: 'cancelled',
      status: 'cancelled',
      steered: true,
    })
    const { events } = await session.child.history({ id: 1 })
    expect(events.some((event) => event.type.endsWith('.delta'))).toBe(false)
    expect(events.find((event) => event.type === 'run.steered')?.payload.messageId).toBe('greet')
    expect(
      events.filter((event) => event.type === 'input.accepted').at(-1)?.payload.requestId,
    ).toBe('greet')
    expect(events.at(-1)).toMatchObject({ requestId: 'agent-task', type: 'run.completed' })
    await client.dispose()
  })

  test('keeps an inbox id and refuses a different prompt for it', async () => {
    const { client, session } = await host({ inbox: true, script: 'agents-host-message.json' })
    const input = { agent: 1, prompt: 'Now say bye.', requestId: 'mail', sessionId: session.id }
    expect(await client.inbox.send(input)).toBe('sent')
    const answer = await session.child.wait({ id: 1, requestId: 'mail' })
    expect(answer.result?.ok?.message).toBe('Said bye.')
    expect(await client.inbox.send({ ...input, prompt: 'different' })).toBe('conflict')
    await client.dispose()
  })

  test('fails closed when a child log refuses the result, and logs it after a restart', async () => {
    const memory = Store.memory()
    let refuse = ''
    const store = Store.from({
      append(scope, expected, rows) {
        if (scope === refuse && rows.some((row) => row.includes('"type":"run.completed"')))
          throw new Error('Log unavailable.')
        return memory.append(scope, expected, rows)
      },
      read: memory.read,
    })
    const { client, session } = await host({ script: 'agents-host-message.json', store })
    refuse = `log/${session.child.list()[0]!.sessionId}`
    const target = { id: 1, prompt: 'Now say bye.', requestId: 'lost' }
    await session.child.send(target)
    await expect(session.child.wait(target)).rejects.toThrow(Session.ClosedError)
    await session.dispose()
    refuse = ''
    const resumed = await client.session.create({
      id: session.id,
      maxDepth: 2,
      model: 'custom-claude',
      orchestration: 'direct',
    })
    expect((await resumed.child.wait(target)).result).toStrictEqual({
      ok: {
        message: 'Said bye.',
        model: 'custom-claude',
        usage: { inputTokens: 30, outputTokens: 3 },
      },
      status: 'completed',
    })
    await resumed.settle()
    const { events } = await resumed.child.history({ id: 1 })
    expect(events.map((event) => event.seq)).toStrictEqual(events.map((_, seq) => seq))
    const ends = events.filter((event) => event.type === 'run.completed')
    expect(ends.map((event) => event.requestId)).toStrictEqual(['agent-task', 'lost'])
    await client.dispose()
  })

  test('answers a child request whose last message the log lost in a crash', async () => {
    const memory = Store.memory()
    let refuse = ''
    const store = Store.from({
      async append(scope, expected, rows) {
        if (scope === refuse && rows.some((row) => row.includes('Said bye.'))) {
          // The journal gets every chance to go on before the row is lost.
          for (let turn = 0; turn < 100; turn++)
            await new Promise((resolve) => setImmediate(resolve))
          throw new Error('Log unavailable.')
        }
        await memory.append(scope, expected, rows)
      },
      read: memory.read,
    })
    const { client, session } = await host({ script: 'agents-host-message.json', store })
    refuse = `log/${session.child.list()[0]!.sessionId}`
    const target = { id: 1, prompt: 'Now say bye.', requestId: 'lost' }
    await session.child.send(target)
    await expect(session.child.wait(target)).rejects.toThrow(Session.ClosedError)
    await client.dispose()
    refuse = ''
    // Neither the log nor the journal has the answer, so the run asks the model again.
    const server = await Replay.start({
      fixture: 'zeptos/agents-host-message.json',
      mode: 'script',
    })
    const next = Client.create({
      plugins: [workspace({ root: '.' })],
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
      store,
    })
    const resumed = await next.session.create({
      id: session.id,
      maxDepth: 2,
      model: 'custom-claude',
      orchestration: 'direct',
    })
    const { result } = await resumed.child.wait(target)
    await resumed.settle()
    const { events } = await resumed.child.history({ id: 1 })
    const last = events.filter((event) => event.requestId === 'lost').slice(-2)
    // A fresh script answers the prompt with its first exchange for this agent.
    expect(result?.ok?.message).toBe('Submitted.')
    expect(last.map((event) => event.type)).toStrictEqual(['assistant.message', 'run.completed'])
    expect(last[0]).toMatchObject({ payload: { text: 'Submitted.' } })
    await next.dispose()
  })

  test('waits for a lost end that a queued drive brings back', async () => {
    const memory = Store.memory()
    let refuse = true
    const store = Store.from({
      async append(scope, expected, rows) {
        const log = scope.startsWith('log/') ? await memory.read(scope, 0, 256) : []
        // Agent 2 ends while agent 1 still holds the file `a-busy`.
        if (
          refuse &&
          log.some((row) => row.includes('PAR1ALLEL')) &&
          !log.some((row) => row.includes('spawn_agent')) &&
          rows.some((row) => row.includes('"type":"run.completed"'))
        )
          throw new Error('Log unavailable.')
        await memory.append(scope, expected, rows)
      },
      read: memory.read,
    })
    const work = await directory('zeptos-tree-work-')
    const server = await Replay.start({
      fixture: 'zeptos/agents-drives-bound.json',
      mode: 'script',
    })
    const open = (maxDrives: number) => {
      const client = Client.create({
        plugins: [workspace({ root: work })],
        providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
        store,
      })
      return client.session.create({
        id: 'queued',
        maxDepth: 2,
        maxDrives,
        model: 'custom-claude',
        orchestration: 'direct',
      })
    }
    const session = await open(2)
    await session.send({ prompt: 'ping' })
    await expect(session.settle()).rejects.toThrow(Session.ClosedError)
    await session.dispose()
    refuse = false
    const resumed = await open(1)
    const ended = await resumed.child.wait({ id: 2, requestId: 'agent-task' })
    expect(ended.status).toBe('completed')
    await resumed.settle()
    await resumed.dispose()
    await Fs.rm(work, { force: true, recursive: true })
  })

  test('marks a legacy journal partial even after later child events commit', async () => {
    const original = await host({ script: 'agents-host-message.json' })
    const id = original.session.id
    const { sessionId } = original.session.child.list()[0]!
    await original.session.dispose()

    // Before child logs, only the root log, tree and both journals survived a restart.
    const store = Store.memory()
    for (const scope of [`tree/${id}`, `log/${id}`, `journal/${id}`, `journal/${sessionId}`])
      await store.append(scope, 0, await original.client.store.read(scope, 0, 1000))
    const client = Client.create({
      plugins: [workspace({ root: original.work })],
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: original.server.url })],
      store,
    })
    const options = { id, maxDepth: 2, model: 'custom-claude', orchestration: 'direct' } as const
    const session = await client.session.create(options)
    expect(await session.child.history({ id: 1 })).toStrictEqual({
      events: [],
      hasMore: false,
      next: 0,
      partial: true,
    })
    const target = { id: 1, prompt: 'Now say bye.', requestId: 'private' }
    await session.child.send(target)
    await session.child.wait(target)
    await session.dispose()
    const resumed = await client.session.create(options)
    const history = await resumed.child.history(target)
    expect(history.partial).toBe(true)
    expect(history.events[0]).toMatchObject({ requestId: 'private', seq: 0 })
    expect(await store.read(`partial/${sessionId}`, 0, 2)).toStrictEqual(['true'])
    await client.dispose()
    await original.client.dispose()
  })

  test('keeps the assigned turn and a private answer across restart without a listener', async () => {
    const store = Store.memory()
    const { client, session } = await host({ script: 'agents-host-message.json', store })
    const { sessionId } = session.child.list()[0]!
    expect(session.tree().nodes[0]!.sessionId).toBe(session.id)
    expect(await store.read(`owner/${sessionId}`, 0, 2)).toStrictEqual([JSON.stringify(session.id)])
    await expect(client.session.create({ id: sessionId })).rejects.toMatchObject({
      code: 'invalid-command',
    })
    const first = await session.child.history({ id: 1, limit: 1 })
    expect(first).toMatchObject({
      events: [{ requestId: 'agent-task', seq: 0 }],
      hasMore: true,
      next: 1,
      partial: false,
    })
    const assigned = await session.child.wait({ id: 1, requestId: 'agent-task' })
    expect(assigned.status).toBe('completed')
    expect((await session.history({ limit: 1 })).events[0]?.requestId).toBe('r1')
    for (const limit of [0, 501, 1.5])
      await expect(session.history({ limit })).rejects.toThrow(Session.InvalidOptionError)
    const tail = await session.child.history({ after: first.next, id: 1, limit: 500 })
    expect(tail.events[0]?.seq).toBe(1)
    expect(tail.hasMore).toBe(false)
    const target = { id: 1, prompt: 'Now say bye.', requestId: 'é'.repeat(48) }
    const invalid = ['', 'agent-task', 'host-message-x', 'a\nb', 'a\x7f', `${target.requestId}x`]
    for (const requestId of invalid)
      await expect(session.child.send({ ...target, requestId })).rejects.toMatchObject({
        code: 'invalid-command',
      })
    const commits: Session.EventMap['history'][] = []
    session.on('history', (event) => commits.push(event))
    await Promise.all([session.child.send(target), Session.sendChild(session, target)])
    const answer = await session.child.wait(target)
    expect(answer).toMatchObject({
      requestId: target.requestId,
      result: { ok: { message: 'Said bye.' } },
    })
    const page = await session.child.history({ after: tail.next, id: 1 })
    expect(page.events.every((event) => event.requestId === target.requestId)).toBe(true)
    expect(commits.at(-1)).toStrictEqual({ id: 1, sessionId, through: page.next })
    expect(await store.read(`child/${sessionId}`, 0, 2)).toHaveLength(1)
    await session.dispose()
    const resumed = await client.session.create({
      id: session.id,
      maxDepth: 2,
      model: 'custom-claude',
      orchestration: 'direct',
    })
    expect(await resumed.child.get(target)).toStrictEqual(answer)
    expect(await resumed.child.send(target)).toStrictEqual(answer)
    await expect(resumed.child.send({ ...target, steer: true })).rejects.toMatchObject({
      code: 'conflict',
    })
    await expect(resumed.child.send({ ...target, prompt: 'different' })).rejects.toMatchObject({
      code: 'conflict',
    })
    await resumed.settle()
    expect(await resumed.child.history({ after: page.next, id: 1 })).toStrictEqual({
      events: [],
      hasMore: false,
      next: page.next,
      partial: false,
    })
    await client.dispose()
  })

  test('withdraws one queued send without cancelling its neighbor', async () => {
    const { client, session } = await host({ script: 'agents-host-message.json' })
    const first = { id: 1, prompt: 'Now say bye.', requestId: 'one' }
    const second = { id: 1, prompt: 'Never send this', requestId: 'two' }
    await session.child.send(first)
    await session.child.send(second)
    await session.child.cancel(second)
    expect(await session.child.wait(second)).toStrictEqual({
      requestId: 'two',
      result: { error: 'cancelled', status: 'cancelled' },
      status: 'cancelled',
    })
    expect((await session.child.wait(first)).result?.ok?.message).toBe('Said bye.')
    const active = { id: 1, prompt: 'Now spawn a helper.', requestId: 'three' }
    await session.child.send(active)
    await session.child.cancel(active)
    expect((await session.child.wait(active)).status).toBe('cancelled')
    const refused = { id: 1, prompt: 'Never send this', requestId: 'four' }
    session.child.close({ id: 1 })
    await expect(session.child.send(refused)).rejects.toMatchObject({ reason: 'closing' })
    await expect(session.child.send(refused)).rejects.toMatchObject({ reason: 'closing' })
    expect(await session.child.get(refused)).toBeUndefined()
    expect((await session.child.history({ id: 1 })).events.at(-1)?.requestId).toBe('three')
    await session.dispose()
    const resumed = await client.session.create({
      id: session.id,
      maxDepth: 2,
      model: 'custom-claude',
      orchestration: 'direct',
    })
    expect((await resumed.child.send(second)).status).toBe('cancelled')
    await expect(resumed.child.send(refused)).rejects.toMatchObject({ reason: 'closing' })
    await client.dispose()
  })
})

describe('closeChild', () => {
  test(
    "sends the host's prompt to one agent, streams each agent's events, and keeps the answer " +
      'from its parent',
    async () => {
      // The `agents-host-message.json` fixture: the root spawns a greeter, which submits `hello`.
      // The host then sends the greeter `Now say bye.`, which it answers `Said bye.` to the host
      // alone: the root runs no turn on it, and the script has no answer for one.
      const children: { id: number; type: string; text?: string }[] = []
      const root: string[] = []
      const run = await host({ script: 'agents-host-message.json' })
      run.session.on('child', (child) => {
        for (const event of child.events)
          children.push({
            id: child.id,
            type: event.type,
            ...(event.type === 'assistant.message' ? { text: event.payload.text } : {}),
          })
      })
      run.session.on('events', (events) => {
        for (const event of events) if (event.type === 'tool.call') root.push(event.payload.tool)
      })
      expect(run.messages).toStrictEqual(['Waiting.', 'Done.'])

      await run.session.child.send({ id: 1, prompt: 'Now say bye.' })
      await run.session.settle()
      expect(run.messages).toStrictEqual(['Waiting.', 'Done.'])
      // The greeter's own turn, streamed as it ran, and none of the root's events.
      expect(children.filter((event) => event.type === 'assistant.message')).toStrictEqual([
        { id: 1, text: 'Said bye.', type: 'assistant.message' },
      ])
      expect(children.at(-1)).toStrictEqual({ id: 1, type: 'run.completed' })
      expect(root).toStrictEqual([])

      // The greeter read the prompt as a turn of its own, without the completion reminder.
      const bodies = await Promise.all(
        (await Fs.readdir(run.record)).map(async (name) =>
          JSON.parse(await Fs.readFile(Path.join(run.record, name), 'utf8')),
        ),
      )
      const asked = bodies
        .map((entry: { body: string }) => entry.body)
        .filter((body) => body.includes('Now say bye.'))
      expect(asked.length).toBeGreaterThan(0)
      // The prompt is followed by the agent context alone, in the body's escaped JSON.
      expect(asked.at(-1)).toContain('"text":"Now say bye.\\n\\n<agent_context>')
      expect(asked.at(-1)).not.toContain('with output that matches the schema in your task')

      // D-10: the greeter spawns a helper in a conversation, and the helper's result comes back to
      // the greeter in another conversation, not to the root, which the script has no answer for.
      children.length = 0
      await run.session.child.send({ id: 1, prompt: 'Now spawn a helper.', requestId: 'helper' })
      await run.session.settle()
      expect(run.messages).toStrictEqual(['Waiting.', 'Done.'])
      expect(
        children.filter((event) => event.type === 'assistant.message' && event.id === 1),
      ).toStrictEqual([
        { id: 1, text: 'Started a helper.', type: 'assistant.message' },
        { id: 1, text: 'Helper said hi.', type: 'assistant.message' },
      ])
      expect(run.session.child.list()).toStrictEqual([
        {
          depth: 1,
          harness: 'claude',
          id: 1,
          parentId: 0,
          mode: 'background',
          model: 'custom-claude',
          prompt: 'Say hello.',
          provider: 'anthropic',
          sessionId: expect.any(String),
          status: 'completed',
        },
        {
          depth: 2,
          harness: 'claude',
          id: 2,
          parentId: 1,
          mode: 'background',
          model: 'custom-claude',
          prompt: 'Say hi.',
          provider: 'anthropic',
          sessionId: expect.any(String),
          status: 'completed',
        },
      ])
      expect(root).toStrictEqual([])

      await expect(run.session.child.send({ id: 0, prompt: 'x' })).rejects.toThrow(
        Session.UnknownChildError,
      )
      await expect(run.session.child.send({ id: 7, prompt: 'x' })).rejects.toThrow(
        Session.UnknownChildError,
      )
      run.session.child.close({ id: 1 })
      await expect(run.session.child.send({ id: 1, prompt: 'x' })).rejects
        .toThrowErrorMatchingInlineSnapshot(`
      [Session.ChildRefusedError: The agent 1 takes no more prompts.

      Details: closing]
    `)
      await run.client.dispose()
    },
  )

  test("streams the root's own agent tool calls in its events", async () => {
    const tools: string[] = []
    const run = await host({ script: 'agents-spawn.json' })
    for await (const event of run.session.events({ requestId: 'r1' }))
      if (event.type === 'tool.call') tools.push(event.payload.tool)
    await run.client.dispose()

    expect(tools).toStrictEqual(['spawn_agent'])
  })

  test('closes a finished agent once, and throws for an id the session never started', async () => {
    // The root spawns a greeter, which submits `hello`, and the root's next turn reads it.
    const run = await host({ script: 'agents-spawn.json' })

    expect(run.session.child.list()).toStrictEqual([
      {
        depth: 1,
        harness: 'claude',
        id: 1,
        parentId: 0,
        mode: 'background',
        model: 'custom-claude',
        prompt: 'Say hello.',
        provider: 'anthropic',
        sessionId: expect.any(String),
        status: 'completed',
      },
    ])
    expect(run.session.child.list({ depth: 0 })).toStrictEqual([])

    run.session.child.close({ id: 1 })
    run.session.child.close({ id: 1 })
    expect(() => run.session.child.close({ id: 2 })).toThrowErrorMatchingInlineSnapshot(
      `[Session.UnknownChildError: The session has no agent 2.]`,
    )
    expect(() => run.session.child.close({ id: 0 })).toThrowErrorMatchingInlineSnapshot(
      `[Session.UnknownChildError: The session has no agent 0.]`,
    )
    expect(run.session.tree().nodes.map((node) => node.status)).toStrictEqual(['running', 'closed'])
    await run.client.dispose()
  })
})

describe('relation', () => {
  test('relates the nodes of a tree the model built', async () => {
    // The root spawns two agents, siblings under it, and the third node does not exist.
    const run = await host({ script: 'agents-siblings.json' })
    const tree = run.session.tree()
    await run.client.dispose()

    expect(tree.nodes.map((node) => node.parentId)).toStrictEqual([undefined, 0, 0])
    expect(Tree.relation(tree, { from: 1, to: 0 })).toStrictEqual({ down: 0, up: 1 })
    expect(Tree.relation(tree, { from: 0, to: 2 })).toStrictEqual({ down: 1, up: 0 })
    expect(Tree.relation(tree, { from: 1, to: 2 })).toStrictEqual({ down: 1, up: 1 })
    expect(Tree.relation(tree, { from: 1, to: 3 })).toBe(undefined)
    expect(Tree.relatives(tree, { down: 1, of: 1, up: 1 })).toStrictEqual([2])
    expect(Tree.relatives(tree, { down: 1, of: 0, up: 0 })).toStrictEqual([1, 2])
  })
})
