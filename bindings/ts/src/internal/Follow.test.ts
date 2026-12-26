/**
 * Sessions that several devices share: clients with `remote` on a server client over real HTTP,
 * with the network cut, requests and answers lost, processes that share one local store, and a
 * brain that disappears in the middle of a tool call.
 * @module
 */
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { type Channel, Client, type Event, type Session, Store, type Transport } from 'zeptos'
import { relay } from 'zeptos/channels'
import { server } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { socket } from 'zeptos/transports'
import * as Http from '../../test/Http.js'
import * as Replay from '../../test/Replay.js'
import * as Serve from '../../test/Serve.js'
import { tools } from '../../test/Tools.js'

/** Closes what a test opened, the last first. */
const opened: (() => Promise<unknown>)[] = []
afterEach(async () => {
  for (const close of opened.splice(0).reverse()) await close()
})

const weather = (call: () => string | Promise<string>) =>
  tools({
    call,
    definitions: [
      {
        description: 'Returns the weather in a city.',
        effect: 'none',
        inputSchema: { properties: { city: { type: 'string' } }, type: 'object' },
        name: 'weather',
      },
    ],
  })

/** Serves one store over HTTP, with a fallback brain unless `brain` is false. */
async function cloud(
  options: { brain?: boolean; call?: () => string | Promise<string>; fixture: string } & {
    leaseMs?: number
    record?: string
  },
) {
  const { brain = true, call = () => 'Sunny, 21C', fixture, leaseMs = 30_000, record } = options
  const mock = await Replay.start({ fixture, record })
  const providers = [anthropic({ apiKey: 'fixture', baseUrl: mock.url })]
  const store = Store.memory()
  const client = Client.create({
    defaults: [],
    plugins: [
      weather(call),
      server({
        authorize: (request, touched) => {
          const caller = request.headers.get('authorization') ?? ''
          // A guest reads the session and sends nothing.
          if (caller === 'guest' && touched.action === 'send') return { forbidden: true }
          if (caller === 'reader' && touched.action === 'append') return { forbidden: true }
          return { caller, namespace: 'viem' }
        },
        brain,
        host: { open: () => ({ leaseMs }) },
      }),
    ],
    providers,
    store,
  })
  client.on('error', ({ error }) => {
    throw error
  })
  const http = await Http.serve(client.server)
  opened.push(() => client.dispose(), http.close)
  return { client, http, providers, store }
}

type Cloud = Awaited<ReturnType<typeof cloud>>

/** A device of the user, which runs sessions with `providers` and only follows without. */
function device(
  at: Cloud,
  options: {
    call?: () => string | Promise<string>
    channel?: Channel.Channel
    name: string
    providers?: Cloud['providers']
    store?: Store.Store
    transport?: Transport.Transport
  },
) {
  const { call = () => 'Sunny, 21C', name, providers = [], store = Store.memory() } = options
  const { transport } = options
  const access = { headers: { authorization: name }, transport, url: at.http.url }
  const client = Client.create({
    channel: options.channel ?? relay(access),
    defaults: [],
    plugins: [weather(call)],
    providers,
    remote: Store.remote(access),
    store,
  })
  opened.push(() => client.dispose())
  return client
}

/** Resolves once `count` inputs of `session` wait. */
async function waits(session: Session.Session, count: number) {
  while (session.pending().length !== count)
    await new Promise<void>((resolve) => session.once('pending', () => resolve()))
}

/** Resolves once `event` of `session` satisfies `when`. */
function until<name extends keyof Session.EventMap>(
  session: Session.Session,
  event: name,
  when: (value: Session.EventMap[name]) => boolean,
) {
  return new Promise<void>((resolve) => {
    const heard = (value: Session.EventMap[name]) => {
      if (!when(value)) return
      session.off(event, heard)
      resolve()
    }
    session.on(event, heard)
  })
}

/**
 * Sends a prompt whose reply stalls after its first word, and expects the word on `other` before
 * the log has the reply. `probe` is another handle on the session's channel.
 */
async function showsLive(options: {
  heard: readonly string[]
  other: Session.Session
  probe: Channel.Channel
  session: Session.Session
}) {
  const { heard, other, probe, session } = options
  const live: string[] = []
  other.on('live', (events) => live.push(...events.map((event) => event.payload.text)))
  // A channel loses what no one subscribed to yet, so messages without a delta find out when.
  const message = JSON.stringify({ deltas: [], from: 'probe' })
  await expect
    .poll(async () => {
      await probe.publish(`sessions/${session.id}/live`, message)
      return heard.length
    })
    .toBeGreaterThan(0)
  const request = await session.send({ prompt: 'ping' })
  await expect.poll(() => live.join(''), { timeout: 10_000 }).toBe('Hello')
  await session.cancel(request)
  expect((await session.wait(request)).status).toBe('cancelled')
}

/** `channel`, with each message its subscriber receives also in `heard`. */
function tap(channel: Channel.Channel, heard: string[]): Channel.Channel {
  return {
    publish: channel.publish,
    subscribe: (topic, listener) =>
      channel.subscribe(topic, (data) => {
        heard.push(data)
        listener(data)
      }),
  }
}

/** Appends `row` where `scope` ends, and returns its position plus one. */
async function append(store: Store.Store, scope: string, row: unknown): Promise<number> {
  for (;;) {
    const at = (await store.read(scope, 0, 256)).length
    try {
      await store.append(scope, at, [JSON.stringify(row)])
      return at + 1
    } catch (error) {
      if (!(error instanceof Store.ConflictError)) throw error
    }
  }
}

const typesOf = (events: readonly Event.Event[]) => events.map((event) => event.type)

describe('create', () => {
  test('shows an input at once, and follows the turn the server runs', async () => {
    const at = await cloud({ fixture: 'anthropic/hello.json' })
    const phone = device(at, { name: 'phone' })
    const web = device(at, { name: 'web' })
    const [session, other] = await Promise.all(
      [phone, web].map((client) => client.session.create({ id: 's1' })),
    )
    const seen = until(other!, 'request', (request) => request.requestId === 'r1')

    const request = await session!.send({ prompt: 'ping', requestId: 'r1' })
    expect(request).toStrictEqual({ requestId: 'r1', result: undefined, status: 'pending' })
    expect(session!.pending()).toStrictEqual([{ prompt: 'ping', requestId: 'r1', steer: false }])

    const finished = await session!.wait(request)
    expect(finished.result?.ok?.message).toBe('Hello from zeptos.')
    expect(session!.pending()).toStrictEqual([])
    await seen
    expect(await other!.get({ requestId: 'r1' })).toStrictEqual(finished)

    // Both devices hold the same log, which reads offline.
    at.http.fault = () => 'before'
    at.http.cut()
    const logs = await Promise.all(
      [phone, web].map((client) => Store.history(client.store, { sessionId: 's1' })),
    )
    expect(logs[0]).toStrictEqual(logs[1])
    expect(typesOf(logs[0]!.events)).toStrictEqual([
      'input.accepted',
      'run.started',
      'assistant.message',
      'run.completed',
    ])
    const events: Event.Event[] = []
    for await (const event of session!.events(request)) events.push(event)
    expect(events).toStrictEqual(logs[0]!.events)
    at.http.fault = undefined
  })

  test('shows a reply on another device while the model writes it', async () => {
    const at = await cloud({ fixture: 'anthropic/stall.json' })
    const probe = relay({ headers: { authorization: 'web' }, url: at.http.url })
    const heard: string[] = []
    const [session, other] = await Promise.all([
      device(at, { name: 'phone' }).session.create({ id: 's1' }),
      device(at, { channel: tap(probe, heard), name: 'web' }).session.create({ id: 's1' }),
    ])
    await showsLive({ heard, other, probe, session })
  })

  test('uses one socket for a session, and opens another after a cut', async () => {
    const at = await cloud({ fixture: 'anthropic/two-turns.json' })
    const phone = device(at, { name: 'phone', transport: socket({ idleMs: 50 }) })
    const session = await phone.session.create({ id: 's1' })
    const live: string[] = []
    session.on('live', (events) => live.push(...events.map((event) => event.payload.text)))
    at.http.fault = (request) =>
      request.headers.get('upgrade') === 'websocket' ? undefined : 'before'
    const first = await session.wait(await session.send({ prompt: 'ping' }))
    expect(first.status).toBe('completed')
    expect(live.join('')).toBe(first.result?.ok?.message)
    expect(at.http.sockets).toBe(1)
    const online = until(session, 'connection', (state) => state === 'online')
    at.http.cut()
    await online
    const second = await session.wait(await session.send({ prompt: 'pong' }))
    expect(second.status).toBe('completed')
    expect(at.http.sockets).toBe(2)
  })

  test('keeps an input over a restart without a network, and runs it once', async () => {
    const at = await cloud({ fixture: 'anthropic/hello.json' })
    const store = Store.memory()
    at.http.fault = () => 'before'
    const before = device(at, { name: 'phone', store })
    const offline = await before.session.create({ id: 's1' })
    await offline.send({ prompt: 'ping', requestId: 'r1' })
    await before.dispose()

    const after = device(at, { name: 'phone', store })
    const session = await after.session.create({ id: 's1' })
    expect(session.pending().map((input) => input.prompt)).toStrictEqual(['ping'])
    expect((await session.get({ requestId: 'r1' }))?.status).toBe('pending')
    const online = until(session, 'connection', (state) => state === 'online')
    // The first send is lost, and the second lands without its answer, so the device sends again.
    const faults = ['before', 'after'] as const
    let sends = 0
    at.http.fault = (request) =>
      new URL(request.url).pathname.endsWith('/send') ? faults[sends++] : undefined
    await online
    const finished = await session.wait({ requestId: 'r1' })
    expect(finished.status).toBe('completed')
    expect(sends).toBeGreaterThanOrEqual(2)
    // `hello.json` holds one exchange, so a second run would fail.
    await session.settle()
    const { events } = await Store.history(after.store, { sessionId: 's1' })
    expect(typesOf(events).filter((type) => type === 'run.completed')).toHaveLength(1)
  })

  test('sends an input again only while its process syncs the device', async () => {
    const at = await cloud({ fixture: 'anthropic/hello.json' })
    const store = Store.memory()
    const session = await device(at, { name: 'phone', store }).session.create({ id: 's1' })
    const lease = 'inbox/pending/s1'
    const sends: number[] = []
    let taken: Promise<number> | undefined
    at.http.fault = (request) => {
      if (!new URL(request.url).pathname.endsWith('/send')) return undefined
      sends.push(Date.now())
      // The remote store sends one attempt five times, each after the same row of the inbox.
      if (sends.length > 5) return undefined
      // Another process of the device takes over while the attempt is lost.
      if (sends.length === 5)
        taken = (async () => {
          const until = Date.now() + 2500
          const rows = await store.read(lease, 0, 256)
          const row = JSON.stringify({ lease: 'other', open: [], until })
          await store.append(lease, rows.length, [row])
          return until
        })()
      return 'before'
    }
    const request = await session.send({ prompt: 'ping' })
    expect((await session.wait(request)).status).toBe('completed')
    expect(sends).toHaveLength(6)
    // The other process may have reported the input as refused, so nothing goes out in its term.
    expect(sends[5]).toBeGreaterThanOrEqual(await taken!)
  })

  test('runs no input that its brain refused for another process of the device', async () => {
    const at = await cloud({ brain: false, fixture: 'anthropic/two-turns.json' })
    const store = Store.memory()
    const lease = 'inbox/pending/s1'
    let armed = false
    const local: Store.Store = {
      ...store,
      async read(scope, from, limit) {
        const rows = await store.read(scope, from, limit)
        if (scope !== lease || !armed) return rows
        armed = false
        // The device still holds its lease in `rows`. Another process takes it before they arrive.
        await append(store, lease, { lease: 'other', open: [], until: Date.now() + 1000 })
        // Its message for the same input is one that the brain refuses.
        const inbox = 'inbox/viem/s1'
        const seq = await append(at.store, inbox, { msg: { request_id: 'r1', type: 'send' } })
        const answer = JSON.stringify({ answer: seq, text: 'invalid-command' })
        await expect.poll(() => at.store.read(inbox, 0, 256)).toContain(answer)
        await append(store, 'pending/s1', { refuse: 1, code: 'invalid-command' })
        return rows
      },
    }
    const session = await device(at, {
      name: 'mac',
      providers: at.providers,
      store: local,
    }).session.create({ id: 's1' })
    // Only the process that runs the session has its tree.
    await expect
      .poll(() => {
        try {
          return session.tree().nodes.length
        } catch {
          return 0
        }
      })
      .toBe(1)
    armed = true
    const refused = await session.send({ prompt: 'ping', requestId: 'r1' })
    expect((await session.wait(refused)).result).toStrictEqual({
      error: 'invalid-command',
      status: 'failed',
    })
    const next = await session.send({ prompt: 'ping', requestId: 'r2' })
    expect((await session.wait(next)).status).toBe('completed')
    expect((await at.store.read('log/viem/s1', 0, 256)).join()).not.toContain('"r1"')
  })

  test('refuses a store that cannot check a lease as it appends', async () => {
    const at = await cloud({ fixture: 'anthropic/hello.json' })
    const access = { headers: { authorization: 'mac' }, url: at.http.url }
    const stores = { remote: Store.remote(access), store: Store.memory() }
    const reasons: unknown[] = []
    for (const option of ['remote', 'store'] as const) {
      const { append, read } = stores[option]
      const client = Client.create({
        defaults: [],
        providers: [],
        ...stores,
        [option]: Store.from({ append, read }),
      })
      opened.push(() => client.dispose())
      reasons.push(await client.session.create({ id: 's1' }).catch((error: Error) => error.message))
    }
    expect(reasons).toMatchInlineSnapshot(`
      [
        "The option \`remote\` needs \`appendFenced\` to share a session.",
        "The option \`store\` needs \`appendFenced\` to share a session.",
      ]
    `)
  })

  test('ends an input that the server refuses, and runs the next one', async () => {
    const at = await cloud({ fixture: 'anthropic/hello.json' })
    const store = Store.memory()
    const guest = await device(at, { name: 'guest', store }).session.create({ id: 's1' })
    const refused = await guest.send({ prompt: 'let me in', requestId: 'r1' })
    expect((await guest.wait(refused)).result).toStrictEqual({
      error: 'forbidden',
      status: 'failed',
    })
    expect(guest.pending()).toStrictEqual([])
    await guest.dispose()

    const member = await device(at, { name: 'member', store }).session.create({ id: 's1' })
    const next = await member.send({ prompt: 'ping', requestId: 'r2' })
    expect((await member.wait(next)).result?.ok?.message).toBe('Hello from zeptos.')
    expect((await at.store.read('inbox/viem/s1', 0, 256)).join()).not.toContain('let me in')
  })

  test('runs the session on a device with a provider, and shows it on the others', async () => {
    const at = await cloud({ brain: false, fixture: 'anthropic/tool.json' })
    const calls: string[] = []
    const mac = device(at, {
      call: () => {
        calls.push('mac')
        return 'Sunny, 21C'
      },
      name: 'mac',
      providers: at.providers,
    })
    const phone = device(at, { name: 'phone' })
    const brain = await mac.session.create({ id: 's1' })
    const session = await phone.session.create({ id: 's1' })
    const request = await session.send({ prompt: 'Weather in Paris?' })
    expect((await session.wait(request)).result?.ok?.message).toBe('It is sunny in Paris.')
    expect(calls).toStrictEqual(['mac'])
    await brain.settle()
    expect(brain.tree().nodes).toHaveLength(1)
    // Only the process that runs the session has its tree.
    expect(() => session.tree()).toThrowErrorMatchingInlineSnapshot(
      `[Session.CommandError: The engine refused the command (unsupported).]`,
    )
  })

  test('finishes a turn on the server once the device that ran it disappears', async () => {
    let started = () => {}
    const running = new Promise<void>((resolve) => (started = resolve))
    const at = await cloud({ fixture: 'anthropic/tool.json', leaseMs: 1500 })
    const mac = device(at, {
      call: () => {
        started()
        return new Promise<string>(() => {})
      },
      name: 'mac',
      providers: at.providers,
    })
    const phone = device(at, { name: 'phone' })
    const lost = await mac.session.create({ id: 's1', leaseMs: 1500 })
    const session = await phone.session.create({ id: 's1' })
    await lost.send({ prompt: 'Weather in Paris?', requestId: 'r1' })
    await running
    at.http.fault = (request) =>
      request.headers.get('authorization') === 'mac' ? 'before' : undefined
    at.http.cut()
    await until(session, 'request', (request) => request.requestId === 'r1')
    const finished = await session.get({ requestId: 'r1' })
    expect(finished?.status).toBe('completed')
    at.http.fault = undefined
    // The device reads what the server did.
    expect(await lost.wait({ requestId: 'r1' })).toStrictEqual(finished)
  })

  test('shares one local store between two processes of a device', async () => {
    const at = await cloud({ fixture: 'anthropic/two-turns.json' })
    const store = Store.memory()
    const [one, two] = await Promise.all(
      [1, 2].map(() => device(at, { name: 'mac', store }).session.create({ id: 's1' })),
    )
    await Promise.all([
      one!.send({ prompt: 'ping', requestId: 'r1' }),
      two!.send({ prompt: 'pong', requestId: 'r2' }),
    ])
    const ends = await Promise.all(
      [one!, two!].map(async (session) => {
        const known = ['r1', 'r2'].map(async (requestId) => {
          if (!(await session.get({ requestId })))
            await until(session, 'pending', (inputs) =>
              inputs.some((input) => input.requestId === requestId),
            )
          return (await session.wait({ requestId })).status
        })
        return Promise.all(known)
      }),
    )
    expect(ends).toStrictEqual([
      ['completed', 'completed'],
      ['completed', 'completed'],
    ])
    expect(await store.read('log/s1', 0, 256)).toStrictEqual(
      await at.store.read('log/viem/s1', 0, 256),
    )
  })
})

describe('cancel', () => {
  test('cancels a turn that another process runs', async () => {
    let started = () => {}
    const running = new Promise<void>((resolve) => (started = resolve))
    const at = await cloud({
      call: () => {
        started()
        return new Promise<string>(() => {})
      },
      fixture: 'anthropic/tool.json',
    })
    const session = await device(at, { name: 'phone' }).session.create({ id: 's1' })
    const request = await session.send({ prompt: 'Weather in Paris?' })
    await running
    await session.cancel(request)
    expect((await session.wait(request)).status).toBe('cancelled')
  })

  test('takes back an input without a network, and runs only the others', async () => {
    const at = await cloud({ fixture: 'anthropic/hello.json' })
    at.http.fault = () => 'before'
    const store = Store.memory()
    const phone = device(at, { name: 'phone', store })
    const session = await phone.session.create({ id: 's1' })
    await session.send({ prompt: 'wrong', requestId: 'r1' })
    await session.send({ prompt: 'ping', requestId: 'r2' })
    await session.cancel({ requestId: 'r1' })
    const taken = { error: 'cancelled', status: 'cancelled' }
    expect(await session.wait({ requestId: 'r1' })).toStrictEqual({
      requestId: 'r1',
      result: taken,
      status: 'cancelled',
    })
    expect(session.pending().map((input) => input.prompt)).toStrictEqual(['ping'])
    at.http.fault = undefined
    // `hello.json` holds one exchange, so a second run would fail.
    expect((await session.wait({ requestId: 'r2' })).status).toBe('completed')
    await session.settle()
    const { events } = await Store.history(store, { sessionId: 's1' })
    expect(new Set(events.map((event) => event.requestId))).toStrictEqual(new Set(['r2']))
  })

  test('takes back a request that two processes of the device kept at once', async () => {
    const at = await cloud({ fixture: 'anthropic/hello.json' })
    at.http.fault = () => 'before'
    const store = Store.memory()
    const app = await device(at, { name: 'phone', store }).session.create({ id: 's1' })
    const widget = await device(at, { name: 'phone', store }).session.create({ id: 's1' })
    const wrong = { prompt: 'wrong', requestId: 'r1' }
    await Promise.all([app.send(wrong), widget.send(wrong)])
    await app.cancel(wrong)
    expect(app.pending()).toStrictEqual([])
    // `hello.json` holds one exchange, so a second run would fail.
    const last = await app.send({ prompt: 'ping' })
    at.http.fault = undefined
    expect((await app.wait(last)).status).toBe('completed')
  })

  test('takes back every input that another process of the device kept', async () => {
    const at = await cloud({ fixture: 'anthropic/hello.json' })
    at.http.fault = () => 'before'
    const store = Store.memory()
    const app = await device(at, { name: 'phone', store }).session.create({ id: 's1' })
    const widget = await device(at, { name: 'phone', store }).session.create({ id: 's1' })
    await app.send({ prompt: 'one' })
    await app.send({ prompt: 'two' })
    await waits(widget, 2)
    await widget.cancel()
    await waits(app, 0)
    expect(widget.pending()).toStrictEqual([])
    const last = await app.send({ prompt: 'ping' })
    at.http.fault = undefined
    expect((await app.wait(last)).status).toBe('completed')
  })
})

describe('send', () => {
  test('keeps an input that another process adds while the last one ends', async () => {
    const at = await cloud({ fixture: 'anthropic/hello.json' })
    const memory = Store.memory()
    const add = '{"add":{"type":"send","request_id":"r2","steer":false,"text":"next"}}'
    let added = false
    const store = Store.from({
      ...memory,
      async appendFenced(scope, expected, rows, fence) {
        if (!added && rows[0]!.startsWith('{"drop":')) {
          added = true
          at.http.fault = () => 'before'
          await memory.append(scope, expected, [add])
        }
        await memory.appendFenced!(scope, expected, rows, fence)
      },
    })
    const phone = device(at, { name: 'phone', store })
    const session = await phone.session.create({ id: 's1' })
    await session.send({ prompt: 'ping', requestId: 'r1' })
    await expect.poll(() => memory.read('pending/s1', 0, 9)).toContain('{"drop":1}')
    await phone.dispose()
    const again = await device(at, { name: 'phone', store }).session.create({ id: 's1' })
    expect(again.pending().map((input) => input.prompt)).toStrictEqual(['next'])
  })

  test('refuses an input that no server takes, and runs the next one', async () => {
    const at = await cloud({ fixture: 'anthropic/hello.json' })
    const session = await device(at, { name: 'phone' }).session.create({ id: 's1' })
    const long = 'a'.repeat(2 ** 24 + 1)
    await expect(session.send({ prompt: long })).rejects.toMatchObject({ code: 'too-large' })
    expect(session.pending()).toStrictEqual([])
    const request = await session.send({ prompt: 'ping' })
    expect((await session.wait(request)).status).toBe('completed')
  })
})

/** A file of `length` bytes that no two offsets share, with its digest. */
async function fileOf(length: number) {
  const bytes = Uint8Array.from({ length }, (_, i) => (i * 2654435761) >>> 24)
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes))
  const data = Buffer.from(bytes).toString('base64')
  return { data, sha256: Buffer.from(digest).toString('hex') }
}

describe('file', () => {
  test('sends a file ahead of its prompt, goes on after a cut, and reads it elsewhere', async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-file-'))
    opened.push(() => Fs.rm(record, { force: true, recursive: true }))
    const at = await cloud({ fixture: 'anthropic/hello.json', record })
    const store = Store.memory()
    // Four rows: three of 512 KiB, and a rest.
    const { data, sha256 } = await fileOf(1_200_000)
    const uploads: number[] = []
    // The network goes with the second row, whose answer is lost.
    at.http.fault = (request) => {
      const { pathname } = new URL(request.url)
      if (uploads.length >= 2) return 'before'
      if (!pathname.endsWith('/append')) return undefined
      uploads.push(Date.now())
      return uploads.length === 2 ? 'after' : undefined
    }
    const before = device(at, { name: 'phone', store })
    const cut = await before.session.create({ id: 's1' })
    await cut.send({
      attachments: [{ data, mediaType: 'image/png' }],
      prompt: 'ping',
      requestId: 'r1',
    })
    const scope = `file/viem/s1/${sha256}`
    while ((await at.store.read(scope, 0, 9)).length < 2)
      await new Promise<void>((resolve) => setImmediate(resolve))
    expect(cut.pending()).toHaveLength(1)
    await before.dispose()
    expect(await at.store.read('inbox/viem/s1', 0, 9)).toStrictEqual([])

    const paths: string[] = []
    at.http.fault = (request) => {
      const { pathname } = new URL(request.url)
      if (/append|send/.test(pathname)) paths.push(pathname.split('/').at(-1)!)
      return undefined
    }
    const session = await device(at, { name: 'phone', store }).session.create({ id: 's1' })
    expect((await session.wait({ requestId: 'r1' })).status).toBe('completed')
    // The two rows that the server held stay, and the prompt follows the last one.
    expect(paths).toStrictEqual(['append', 'append', 'send'])
    const { body } = await Replay.request(record, 0)
    expect(JSON.stringify(body)).toContain(data)
    // Only the device that shows the file reads it.
    for (const row of await at.store.read('inbox/viem/s1', 0, 256))
      expect(row.length).toBeLessThan(512)

    const local = Store.memory()
    const web = await device(at, { name: 'web', store: local }).session.create({ id: 's1' })
    while (!(await web.get({ requestId: 'r1' }))?.result)
      await new Promise<void>((resolve) => setImmediate(resolve))
    const { events } = await web.history()
    const accepted = events.find((event) => event.type === 'input.accepted')
    expect(accepted?.payload.attachments).toStrictEqual([
      { mediaType: 'image/png', name: '', sha256 },
    ])
    expect(await local.read(`file/s1/${sha256}`, 0, 9)).toStrictEqual([])
    expect(await web.file({ sha256 })).toBe(data)
    at.http.fault = () => 'before'
    expect(await web.file({ sha256 })).toBe(data)
    await expect(web.file({ sha256: '../s2' })).resolves.toBe(undefined)
  })

  test('refuses files that differ from their digest, are no base64, or are too large', async () => {
    const at = await cloud({ fixture: 'anthropic/hello.json' })
    const session = await device(at, { name: 'phone' }).session.create({ id: 's1' })
    const { data, sha256 } = await fileOf(30)
    // Another row stands under the digest, so the device takes the file for one the server has.
    await at.store.append(`file/viem/s1/${sha256}`, 0, ['AAAA'])
    const attachments = [{ data, mediaType: 'image/png' }] as const
    const differs = await session.send({ attachments, prompt: 'ping' })
    expect((await session.wait(differs)).result).toStrictEqual({
      error: 'invalid-command',
      status: 'failed',
    })
    // A client of another make claims a smaller size than its file has.
    const small = await fileOf(31)
    await at.store.append(`file/viem/s1/${small.sha256}`, 0, [small.data])
    const remote = Store.remote({ headers: { authorization: 'phone' }, url: at.http.url })
    const file = { bytes: 30, media_type: 'image/png', sha256: small.sha256 }
    const command = { attachments: [file], request_id: 'r0', text: 'ping', type: 'send' }
    const seq = await remote.send('s1', JSON.stringify(command))
    await expect
      .poll(() => at.store.read('inbox/viem/s1', 0, 256))
      .toContain(JSON.stringify({ answer: seq, text: 'invalid-command' }))
    for (const [text, code] of [
      ['iVBORw', 'invalid-command'],
      ['A'.repeat(31 << 20), 'too-large'],
    ] as const)
      await expect(
        session.send({ attachments: [{ data: text, mediaType: 'image/png' }], prompt: 'ping' }),
      ).rejects.toMatchObject({ code })
    expect(session.pending()).toStrictEqual([])
  })

  test('ends a prompt whose file the server refuses, and runs the next one', async () => {
    const at = await cloud({ fixture: 'anthropic/hello.json' })
    const session = await device(at, { name: 'reader' }).session.create({ id: 's1' })
    const { data } = await fileOf(30)
    const refused = await session.send({
      attachments: [{ data, mediaType: 'image/png' }],
      prompt: 'let me in',
    })
    expect((await session.wait(refused)).result).toStrictEqual({
      error: 'forbidden',
      status: 'failed',
    })
    const next = await session.send({ prompt: 'ping' })
    expect((await session.wait(next)).status).toBe('completed')
  })

  test('runs a file on the device that sends it, and refuses one its journal cannot hold', async () => {
    const at = await cloud({ brain: false, fixture: 'anthropic/hello.json' })
    const mac = device(at, { name: 'mac', providers: at.providers })
    const session = await mac.session.create({ id: 's1' })
    const small = await fileOf(30)
    const large = await fileOf(10_000_000)
    const refused = await session.send({
      attachments: [{ data: large.data, mediaType: 'image/png' }],
      prompt: 'ping',
    })
    expect((await session.wait(refused)).result?.error).toBe('too-large')
    // The journal holds the prompt and its file in one row.
    const both = await session.send({
      attachments: [{ data: (await fileOf(8 << 20)).data, mediaType: 'image/png' }],
      prompt: 'a'.repeat(5 << 20),
    })
    expect((await session.wait(both)).result?.error).toBe('too-large')

    // The brain cannot read the file for longer than one call tries.
    let dropped = 0
    at.http.fault = (request) => {
      if (!request.url.includes('file%2F') || !request.url.includes('limit=8')) return undefined
      return dropped++ < 7 ? 'before' : undefined
    }
    const request = await session.send({
      attachments: [{ data: small.data, mediaType: 'image/png' }],
      prompt: 'ping',
    })
    expect((await session.wait(request)).status).toBe('completed')
    expect(dropped).toBeGreaterThan(7)
    expect(await at.store.read(`file/viem/s1/${small.sha256}`, 0, 9)).toStrictEqual([small.data])
  })
})

describe('list', () => {
  test('lists the sessions of every device, also offline', async () => {
    const at = await cloud({ fixture: 'anthropic/hello.json' })
    const phone = device(at, { name: 'phone' })
    const session = await phone.session.create({ id: 's1' })
    await session.wait(await session.send({ prompt: 'ping' }))
    const web = device(at, { name: 'web' })
    expect((await web.session.list()).map((entry) => entry.id)).toStrictEqual(['s1'])
    at.http.fault = () => 'before'
    expect((await web.session.list()).map((entry) => entry.id)).toStrictEqual(['s1'])
    at.http.fault = undefined
  })

  test('follows an app scope through a cut connection', async () => {
    const at = await cloud({ fixture: 'anthropic/hello.json' })
    const access = { headers: { authorization: 'web' }, url: at.http.url }
    const web = device(at, { name: 'web' })
    const threads = web.follow({ scope: 'app/threads' })
    const next = async () => (await threads.next()).value
    const remote = Store.remote(access)
    await remote.append('app/threads', 0, ['{"title":"a"}'])
    expect(await next()).toStrictEqual(['{"title":"a"}'])
    const later = next()
    at.http.cut()
    await remote.append('app/threads', 1, ['{"title":"b"}'])
    expect(await later).toStrictEqual(['{"title":"b"}'])
    await threads.return()
    expect(await web.store.read('app/threads', 0, 10)).toHaveLength(2)
  })
})

describe('zeptos serve', () => {
  const accessOf = (url: string) => ({ headers: { authorization: `Bearer ${Serve.token}` }, url })
  const channelOf = (url: string) => relay(accessOf(url))

  /** A device on the native server, with nothing of its own to run a session with. */
  function device(url: string, channel = channelOf(url)) {
    const access = accessOf(url)
    const client = Client.create({
      channel,
      defaults: [],
      providers: [],
      remote: Store.remote(access),
      store: Store.memory(),
    })
    opened.push(() => client.dispose())
    return client
  }

  async function directory() {
    const path = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-serve-'))
    opened.push(() => Fs.rm(path, { force: true, recursive: true }))
    return path
  }

  test('runs a session of the package on the native brain', async () => {
    const mock = await Replay.start({ fixture: 'anthropic/hello.json' })
    const cwd = await directory()
    const native = await Serve.start({ cwd, home: Path.join(cwd, 'home'), provider: mock.url })
    opened.push(native.kill)
    const [session, other] = await Promise.all(
      [1, 2].map(() => device(native.url).session.create({ id: 's1' })),
    )
    const seen = until(other!, 'request', (request) => request.status === 'completed')
    const request = await session!.send({ meta: { user: 'ana' }, prompt: 'ping' })
    expect((await session!.wait(request)).result?.ok?.message).toBe('Hello from zeptos.')
    await seen
  })

  test("shows the native brain's reply while the model writes it", async () => {
    const mock = await Replay.start({ fixture: 'anthropic/stall.json' })
    const cwd = await directory()
    const native = await Serve.start({ cwd, home: Path.join(cwd, 'home'), provider: mock.url })
    opened.push(native.kill)
    const probe = channelOf(native.url)
    const heard: string[] = []
    const [session, other] = await Promise.all([
      device(native.url).session.create({ id: 's1' }),
      device(native.url, tap(probe, heard)).session.create({ id: 's1' }),
    ])
    await showsLive({ heard, other, probe, session })
  })

  test('ends a turn once after the server is killed during a tool call', async () => {
    const mock = await Replay.start({ fixture: 'zeptos/crash-pid.json' })
    const cwd = await directory()
    const start = { cwd, home: Path.join(cwd, 'home'), provider: mock.url }
    const first = await Serve.start(start)
    opened.push(first.kill)
    const phone = device(first.url)
    const session = await phone.session.create({ id: 's1' })
    const request = await session.send({ prompt: 'go' })
    await expect
      .poll(() => Fs.readFile(Path.join(cwd, 'pid'), 'utf8').catch(() => ''))
      .toMatch(/^\d+\n$/)
    await first.kill()

    const second = await Serve.start({ ...start, port: first.port })
    opened.push(second.kill)
    expect((await session.wait(request)).result?.ok?.message).toBe('Done.')
    const { events } = await Store.history(phone.store, { sessionId: 's1' })
    expect(typesOf(events).filter((type) => type === 'run.completed')).toHaveLength(1)
  })
})
