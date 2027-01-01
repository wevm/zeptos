/**
 * Clients: plugin ids are checked when the client is created, and each plugin's actions become its
 * namespace on every session.
 * @module
 */
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client, Plugin } from 'zeptos'
import { Client as LiteClient } from 'zeptos/lite'
import { tool, workspace } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { z } from 'zod'

import * as Replay from '../test/Replay.js'
import { tools } from '../test/Tools.js'

/**
 * Runs the model's `echo hi` Bash call on a client `create` makes, and returns the result the model
 * read.
 */
async function bash(
  create: (providers: readonly [ReturnType<typeof anthropic>]) => Client.Client,
): Promise<unknown> {
  const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-defaults-'))
  const server = await Replay.start({ fixture: 'zeptos/bash-echo.json', record })
  const client = create([anthropic({ baseUrl: server.url })])
  const session = await client.session.create({ model: 'custom-claude', orchestration: 'direct' })
  const finished = await session.wait(await session.send({ prompt: 'go' }))
  await client.dispose()
  expect(finished.status).toBe('completed')

  const { body } = await Replay.request(record, 1)
  const messages = (body as { messages: readonly { content: unknown }[] }).messages
  const blocks = messages.at(-1)!.content as readonly { content: unknown; type: string }[]
  return blocks.find((block) => block.type === 'tool_result')?.content
}

describe('create', () => {
  test('adds each plugin namespace to the session it opens', async () => {
    const counter = Plugin.from({
      actions: (context) => ({ session: () => context.session.id }),
      id: 'counter',
    })
    const client = Client.create({ plugins: [counter], providers: [anthropic()] })
    const session = await client.session.create({ id: 's1' })

    expect(session.counter.session()).toBe('s1')
    await client.dispose()
  })

  test('retries a request whose response head misses `deadlines.firstByteMs`', async () => {
    // A held connection, then the hello reply.
    const server = await Replay.start({ fixture: 'anthropic/restart.json' })
    const client = Client.create({
      deadlines: { firstByteMs: 200 },
      providers: [anthropic({ baseUrl: server.url })],
    })
    const session = await client.session.create()
    const retries: string[] = []
    session.on('events', (events) => {
      for (const event of events)
        if (event.type === 'model.attempt.retrying')
          retries.push(`${event.payload.errorClass}: ${event.payload.error}`)
    })

    const finished = await session.wait(await session.send({ prompt: 'ping', requestId: 'r1' }))
    expect(retries).toStrictEqual([
      'transport_timeout: Messages transport: no response head after 0 s',
    ])
    expect(finished.result).toStrictEqual({
      ok: expect.objectContaining({ message: 'Hello from zeptos.' }),
      status: 'completed',
    })
    await client.dispose()
  })

  test('fails a stream that stalls past `deadlines.stallMs` twice in a row', async () => {
    // Twice: "Hello", then nothing more.
    const server = await Replay.start({ fixture: 'zeptos/stall-twice.json' })
    const client = Client.create({
      deadlines: { stallMs: 200 },
      providers: [anthropic({ baseUrl: server.url })],
    })
    const session = await client.session.create()
    const retries: string[] = []
    session.on('events', (events) => {
      for (const event of events)
        if (event.type === 'model.attempt.retrying') retries.push(event.payload.errorClass)
    })

    const finished = await session.wait(await session.send({ prompt: 'ping', requestId: 'r1' }))
    expect(retries).toStrictEqual(['transport_timeout'])
    // The engine words a second stall in a row this way, and 200 ms is 0 whole seconds.
    expect(finished.result).toStrictEqual({
      error:
        'Messages transport: the Messages stream sent no data for 0 s; the stream stalled, ' +
        'twice in a row',
      status: 'failed',
    })
    await client.dispose()
  })

  test('fails a tool call past `deadlines.toolMs` and aborts its signal', async () => {
    const signals: AbortSignal[] = []
    // A workspace whose call never ends.
    const hung = Plugin.from({
      config: () => ({
        workspace: {
          environment: {
            isGit: false,
            osVersion: '',
            platform: 'linux',
            shell: 'bash',
            workdir: '/',
          },
          run: (call) => {
            signals.push(call.signal)
            return new Promise<never>(() => {})
          },
        },
      }),
      id: 'hung',
    })

    const result = await bash((providers) =>
      Client.create({ deadlines: { toolMs: 200 }, plugins: [hung], providers }),
    )
    expect(result).toBe('The tool call passed its deadline of 0 s. Its outcome is unknown.')
    expect(signals.map((signal) => signal.aborted)).toStrictEqual([true])
  })

  test('denies a call whose permit misses `deadlines.permitMs`', async () => {
    const signals: AbortSignal[] = []
    const result = await bash((providers) =>
      Client.create({
        deadlines: { permitMs: 200 },
        permissionMode: 'ask',
        // A permit that never answers.
        permit: (call) => {
          signals.push(call.signal)
          return new Promise<never>(() => {})
        },
        providers,
      }),
    )
    expect(result).toBe('No answer to the permit came within 0 s, so the call was denied.')
    expect(signals.map((signal) => signal.aborted)).toStrictEqual([true])
  })

  test("holds every session of a provider until a 429's Retry-After passes", async () => {
    // A 429 with `retry-after-ms: 1200`, then `Done.` twice.
    const server = await Replay.start({ fixture: 'zeptos/retry-429.json' })
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })] })
    const first = await client.session.create({ id: 'a' })
    const second = await client.session.create({ id: 'b' })
    const throttled = Promise.withResolvers<number>()
    first.on('events', (events) => {
      if (events.some((event) => event.type === 'model.attempt.retrying'))
        throttled.resolve(performance.now())
    })

    const request = await first.send({ prompt: 'ping' })
    const at = await throttled.promise
    // The second session's call waits for the hold the first one's 429 set.
    const other = await second.wait(await second.send({ prompt: 'ping' }))
    const held = performance.now() - at
    expect(other.status).toBe('completed')
    expect((await first.wait(request)).status).toBe('completed')
    expect(held).toBeGreaterThanOrEqual(1200)
    await client.dispose()
  })

  test('gives each session the default workspace unless a plugin replaces it', async () => {
    const sandbox = Plugin.from({
      config: () => ({
        workspace: {
          environment: {
            isGit: false,
            osVersion: '',
            platform: 'linux',
            shell: 'bash',
            workdir: '/',
          },
          run: async (call) => ({ error: false, text: `sandbox ran ${call.name}` }),
        },
      }),
      id: 'sandbox',
    })
    const weather = tools({
      call: () => 'Sunny',
      definitions: [{ description: 'Weather.', inputSchema: { type: 'object' }, name: 'weather' }],
    })

    // The default workspace runs the call, beside other plugins.
    expect(await bash((providers) => Client.create({ providers }))).toStrictEqual('hi')
    expect(
      await bash((providers) => Client.create({ plugins: [weather], providers })),
    ).toStrictEqual('hi')
    // A plugin's workspace replaces the default's, and a plugin with its id replaces it.
    expect(
      await bash((providers) => Client.create({ plugins: [sandbox], providers })),
    ).toStrictEqual('sandbox ran Bash')
    expect(
      await bash((providers) =>
        Client.create({ plugins: [Plugin.from({ id: 'workspace' })], providers }),
      ),
    ).toStrictEqual('No tool named Bash is available.')
    // No defaults, and none from zeptos/lite.
    expect(await bash((providers) => Client.create({ defaults: [], providers }))).toStrictEqual(
      'No tool named Bash is available.',
    )
    expect(await bash((providers) => LiteClient.create({ providers }))).toStrictEqual(
      'No tool named Bash is available.',
    )
  })

  // The first table of handles in the engine's module holds 1,021 sessions.
  test('opens more sessions than one table of handles holds', async () => {
    const client = LiteClient.create({ providers: [anthropic()] })

    for (let at = 0; at < 1_100; at++) await client.session.create({ id: `s${at}` })
    expect(client.sessions.size).toBe(1_100)
    await client.dispose()
  })

  test('opens no session with two plugins that give a workspace', async () => {
    const workspace: Plugin.Workspace = {
      environment: { isGit: false, osVersion: '', platform: 'linux', shell: 'bash', workdir: '/' },
      run: async () => ({ error: true, text: '' }),
    }
    const plugins = ['a', 'b'].map((id) => Plugin.from({ config: () => ({ workspace }), id }))
    const client = Client.create({ plugins, providers: [anthropic()] })

    await expect(client.session.create()).rejects.toThrowErrorMatchingInlineSnapshot(
      `[Plugin.ConflictError: Two plugins configure \`workspace\`.]`,
    )
  })

  test(
    'opens no session with two plugins that configure one slot or one tool, or tools without ' +
      'ops',
    async () => {
      const tool: Plugin.Tool = {
        description: 'd',
        effect: 'none',
        inputSchema: { type: 'object' },
        name: 't',
      }
      const opens = (plugins: readonly Plugin.Plugin[]) =>
        Client.create({ defaults: [], plugins, providers: [anthropic()] }).session.create()
      const twice = (config: () => Plugin.Configuration) =>
        ['a', 'b'].map((id) => Plugin.from({ config, id, ops: { tool: async () => '' } }))

      await expect(
        opens(twice(() => ({ codeMode: true }))),
      ).rejects.toThrowErrorMatchingInlineSnapshot(
        `[Plugin.ConflictError: Two plugins configure \`codeMode\`.]`,
      )
      await expect(
        opens(twice(() => ({ sandbox: {} }))),
      ).rejects.toThrowErrorMatchingInlineSnapshot(
        `[Plugin.ConflictError: Two plugins configure \`sandbox\`.]`,
      )
      await expect(opens(twice(() => ({ stream: {} })))).rejects.toThrowErrorMatchingInlineSnapshot(
        `[Plugin.ConflictError: Two plugins configure \`stream\`.]`,
      )
      await expect(
        opens(twice(() => ({ tools: [tool] }))),
      ).rejects.toThrowErrorMatchingInlineSnapshot(
        `[Plugin.ConflictError: Two tools have the name "t".]`,
      )
      await expect(
        opens([Plugin.from({ config: () => ({ tools: [tool] }), id: 'a' })]),
      ).rejects.toThrowErrorMatchingInlineSnapshot(
        `[Plugin.MissingOpError: The plugin "a" needs \`ops.tool\`.]`,
      )
    },
  )

  test('throws for two plugins with one id, and for an id that names a session member', () => {
    const plugin = Plugin.from({ id: 'tools' })

    expect(() =>
      Client.create({ plugins: [plugin, plugin], providers: [anthropic()] }),
    ).toThrowErrorMatchingInlineSnapshot(`[Plugin.ConflictError: Two plugins have the id "tools".]`)
    expect(() =>
      Client.create({ plugins: [Plugin.from({ id: 'send' })], providers: [anthropic()] }),
    ).toThrowErrorMatchingInlineSnapshot(
      `[Plugin.ReservedError: The plugin id "send" is the name of a built-in member.]`,
    )
  })
})

/** The result of each tool call of the first turn, in order, on a client that `listen` prepares. */
async function results(options: {
  deadlines?: { hookMs: number } | undefined
  fixture: string
  listen: (client: Client.Client) => void
}): Promise<readonly { result: string; status: string }[]> {
  const root = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-listeners-'))
  const server = await Replay.start({ fixture: options.fixture })
  const client = Client.create({
    deadlines: options.deadlines,
    plugins: [
      workspace({ root }),
      tool({
        description: 'Returns the weather in a city.',
        input: z.object({ city: z.string() }),
        name: 'weather',
        run: () => 'Sunny, 21 C',
      }),
    ],
    providers: [anthropic({ baseUrl: server.url })],
  })
  options.listen(client)
  const session = await client.session.create({ model: 'custom-claude', orchestration: 'direct' })
  const request = await session.send({ prompt: 'go' })
  const found: { result: string; status: string }[] = []
  for await (const event of session.events(request))
    if (event.type === 'tool.result')
      found.push({ result: event.payload.result.trim(), status: event.payload.status })
  await client.dispose()
  return found
}

/** What the model reads for a call whose `tool.call` listener failed. */
const broken = {
  result:
    'PreToolUse:weather hook error: A `tool.call` listener of the application failed, so this call did not run.',
  status: 'failed',
}

describe('on', () => {
  test('denies a call whose listener misses `deadlines.hookMs`, and aborts its signal', async () => {
    const failures: string[] = []
    let signal: AbortSignal | undefined
    const found = await results({
      deadlines: { hookMs: 50 },
      fixture: 'anthropic/tool.json',
      listen(client) {
        client.on('tool.call', (event) => {
          signal = event.signal
          return new Promise(() => {})
        })
        client.on('error', ({ error, event }) => {
          failures.push(`${event}: ${(error as Error).message}`)
        })
      },
    })

    expect(found).toStrictEqual([broken])
    expect(signal?.aborted).toBe(true)
    expect(failures).toStrictEqual([
      'tool.call: A `tool.call` listener gave no answer within 50 ms.',
    ])
  })

  test.each([
    ['a misspelled field', { denied: 'No.' }, 'A listener returned an invalid `denied`.'],
    ['an unknown decision', { decision: 'stop' }, 'A listener returned an invalid `decision`.'],
    ['an input that is a list', { input: ['Paris'] }, 'A listener returned an invalid `input`.'],
    [
      "another event's answer",
      { continue: 'Go on.' },
      'A listener returned an invalid `continue`.',
    ],
    ['a boolean', false, 'A listener returned boolean.'],
    ['a list', [], 'A listener returned Array.'],
    ['a map', new Map([['deny', 'No.']]), 'A listener returned Map.'],
    ['a function as the reason', { deny: () => 'No.' }, 'A listener returned an invalid `deny`.'],
  ])('denies a call whose listener returns %s', async (_, answer, message) => {
    const failures: unknown[] = []
    const found = await results({
      fixture: 'anthropic/tool.json',
      listen(client) {
        // A guard written in JavaScript has no types to catch these.
        client.on('tool.call', () => answer as never)
        client.on('error', ({ error }) => void failures.push((error as Error).message))
      },
    })

    expect(found).toStrictEqual([broken])
    expect(failures).toStrictEqual([message])
  })

  test('asks a `once` listener for one call, and a removed listener for none', async () => {
    const found = await results({
      fixture: 'zeptos/hook-restart.json',
      listen(client) {
        const removed = () => ({ deny: 'A removed listener answered.' })
        client.on('tool.call', removed)
        client.once('tool.call', () => ({ deny: 'Not the first one.' }))
        client.off('tool.call', removed)
      },
    })

    expect(found).toStrictEqual([
      { result: 'PreToolUse:Bash hook error: Not the first one.', status: 'failed' },
      { result: 'two', status: 'completed' },
    ])
  })

  test('asks a listener added during a turn from the next event on', async () => {
    const server = await Replay.start({ fixture: 'anthropic/two-turns.json' })
    const client = Client.create({ providers: [anthropic({ baseUrl: server.url })] })
    const heard: string[] = []
    client.once('prompt.submit', ({ prompt }) => {
      heard.push(`submit ${prompt}`)
      client.on('turn.end', () => void heard.push('end'))
      client.on('prompt.submit', (event) => void heard.push(`later ${event.prompt}`))
    })
    const session = await client.session.create({ model: 'custom-claude' })

    await session.wait(await session.send({ prompt: 'one' }))
    expect(heard).toStrictEqual(['submit one', 'end'])
    await session.wait(await session.send({ prompt: 'two' }))
    expect(heard).toStrictEqual(['submit one', 'end', 'later two', 'end'])
    await client.dispose()
  })
})
