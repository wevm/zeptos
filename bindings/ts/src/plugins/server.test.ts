/**
 * `server()` and `Store.remote`: a device's store calls over HTTP, the rules on who may append
 * what, the fallback brain, and the store's calls on a network that loses requests, answers, and
 * streams.
 * @module
 */
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client, Session, Store } from 'zeptos'
import { relay } from 'zeptos/channels'
import { server, workspace } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { loopback } from 'zeptos/transports'
import * as Http from '../../test/Http.js'
import * as Replay from '../../test/Replay.js'

/** Admits `authorization: <caller>/<namespace>`, and refuses the caller `guest`. */
const authorize: server.Options['authorize'] = (request) => {
  const [caller, namespace] = (request.headers.get('authorization') ?? '').split('/')
  if (!caller || !namespace) return undefined
  return caller === 'guest' ? { forbidden: true } : { caller, namespace }
}

function serve(
  options: Partial<server.Options> & {
    providers?: Client.create.Options['providers']
    store?: Store.Store
  } = {},
) {
  const { providers = [], store = Store.memory(), ...rest } = options
  const client = Client.create({ plugins: [server({ authorize, ...rest })], providers, store })
  client.on('error', (failure) => {
    if (failure.error !== refusal) throw failure.error
  })
  return client
}

const refusal = new Error('The store refused the call.')

/** A store that refuses the first append of a row `at` accepts, or the first read of scope `at`. */
function refusing(at: string | ((row: string) => boolean)) {
  const inner = Store.memory()
  let failures = 0
  const refuse = () => {
    if (failures > 0) return
    failures++
    throw refusal
  }
  const store = Store.from({
    ...inner,
    async append(scope, expected, rows) {
      if (typeof at !== 'string' && at(rows[0]!)) refuse()
      return inner.append(scope, expected, rows)
    },
    async read(scope, from, limit) {
      if (scope === at) refuse()
      return inner.read(scope, from, limit)
    },
  })
  return { failures: () => failures, store }
}

/** Whether a turn of the session `s1` of `viem` ended. */
async function completed(store: Store.Store): Promise<boolean> {
  return (await store.read('log/viem/s1', 0, 100)).some((row) => row.includes('"run.completed"'))
}

describe('server', () => {
  test('keeps each namespace apart, and gives a device the errors of a local store', async () => {
    const brain = serve()
    const transport = loopback(brain)
    const url = 'http://brain.local'
    const ana = Store.remote({ headers: { authorization: 'ana/viem' }, transport, url })
    const ben = Store.remote({ headers: { authorization: 'ben/ox' }, transport, url })

    await ana.append('app/threads', 0, ['a', 'b'])
    await ben.append('app/threads', 0, ['c'])
    expect(await ana.read('app/threads', 0, 10)).toStrictEqual(['a', 'b'])
    expect(await ben.read('app/threads', 0, 10)).toStrictEqual(['c'])
    await expect(ana.append('app/threads', 1, ['x'])).rejects.toThrow(Store.ConflictError)
    // A log takes appends only under its session's lease.
    await expect(ana.append('log/s1', 0, ['x'])).rejects.toMatchObject({ code: 'forbidden' })
    await expect(
      ana.appendFenced('log/s1', 0, ['x'], { owner: 'o', scope: 'inbox/s2' }),
    ).rejects.toMatchObject({ code: 'forbidden' })
    await expect(
      ana.appendFenced('log/s1', 0, ['x'], { owner: 'o', scope: 'inbox/s1' }),
    ).rejects.toThrow(Store.FenceError)
    await ana.append('inbox/s1', 0, [
      JSON.stringify({ lease: 'o', until: Date.now() + 60_000, open: [] }),
    ])
    await ana.appendFenced('log/s1', 0, ['x'], { owner: 'o', scope: 'inbox/s1' })
    // An agent's log belongs to the session that `owner/<agent>` names.
    const fence = { owner: 'o', scope: 'inbox/s1' }
    const s1 = ana.session('s1')
    await expect(s1.appendFenced!('log/agent', 0, ['x'], fence)).rejects.toMatchObject({
      code: 'forbidden',
    })
    await expect(s1.appendFenced!('owner/agent', 0, ['"s2"'], fence)).rejects.toMatchObject({
      code: 'forbidden',
    })
    await s1.appendFenced!('owner/agent', 0, ['"s1"'], fence)
    await s1.appendFenced!('log/agent', 0, ['x'], fence)
    expect(await s1.read('log/agent', 0, 10)).toStrictEqual(['x'])
    expect(await ben.read('log/agent', 0, 10)).toStrictEqual([])
    // A caller admitted to one session reads no other through it.
    await expect(ana.session('s2').read('log/agent', 0, 10)).rejects.toMatchObject({
      code: 'forbidden',
    })
    await expect(ana.session('s2').read('inbox/s1', 0, 10)).rejects.toMatchObject({
      code: 'forbidden',
    })
  })

  test('refuses a caller, an unknown route, and a body past its bound', async () => {
    const brain = serve({ path: '/v1/spaces/viem/sync' })
    const url = 'http://brain.local/v1/spaces/viem/sync/'
    const transport = loopback(brain)
    const as = (authorization: string) =>
      Store.remote({ headers: { authorization }, transport, url })
    await expect(as('').read('app/a', 0, 1)).rejects.toMatchObject({ code: 'unauthorized' })
    await expect(as('guest/viem').read('app/a', 0, 1)).rejects.toMatchObject({ code: 'forbidden' })
    await expect(as('ana/viem').read('pending/a', 0, 1)).rejects.toMatchObject({
      code: 'invalid-request',
    })
    await expect(
      as('ana/viem').append('app/a', 0, ['x'.repeat((16 << 20) + 1)]),
    ).rejects.toMatchObject({ code: 'too-large' })
    const statusOf = async (path: string) =>
      (await brain.server.fetch(new Request(`http://brain.local${path}`))).status
    expect(await statusOf('/v1/read?scope=app/a')).toBe(404)
    expect(await statusOf('/v1/spaces/viem/sync/v1/other')).toBe(404)
    // A row larger than one answer still arrives.
    const large = ['y'.repeat(3 << 20), 'z']
    await as('ana/viem').append('app/large', 0, large)
    expect(await as('ana/viem').read('app/large', 0, 10)).toStrictEqual(large)
  })

  test('cuts an answer and an event at 1 MiB of UTF-8', async () => {
    const store = Store.memory()
    const brain = serve({ store })
    // Four of 256 KiB in UTF-8 fill 1 MiB, and one byte more leaves room for three.
    const rows = Array.from({ length: 6 }, (_, i) => `${i}-${'é'.repeat((128 << 10) - 1)}`)
    await store.append('app/viem/full', 0, rows)
    await store.append('app/viem/over', 0, [`${rows[0]}!`, ...rows.slice(1)])
    const open = (path: string) =>
      brain.server.fetch(
        new Request(`http://brain.local/v1/${path}`, { headers: { authorization: 'ana/viem' } }),
      )
    const counts = async (scope: string) => {
      const answer = await open(`read?scope=${scope}&from=0&limit=10`)
      const page = (await answer.json()) as { more: boolean; rows: readonly string[] }
      const reader = (await open(`follow?scope=${scope}&from=0`)).body!.getReader()
      // The first chunk is the ping that opens the stream.
      await reader.read()
      const event = new TextDecoder().decode((await reader.read()).value)
      await reader.cancel()
      const batch = JSON.parse(event.slice('data: '.length)) as { rows: readonly string[] }
      return { event: batch.rows.length, more: page.more, page: page.rows.length }
    }
    expect(await counts('app/full')).toStrictEqual({ event: 4, more: true, page: 4 })
    expect(await counts('app/over')).toStrictEqual({ event: 3, more: true, page: 3 })
    await brain.dispose()
  })

  test('follows a scope until the app revokes the caller', async () => {
    let revoked = false
    const brain = serve({
      authorize: (request, options) => {
        if (revoked && options.action === 'follow') return { forbidden: true }
        return authorize(request, options)
      },
    })
    const http = await Http.serve(brain.server)
    try {
      const ana = Store.remote({ headers: { authorization: 'ana/viem' }, url: http.url })
      await ana.append('app/a', 0, ['1', '2'])
      const ended = new AbortController()
      const rows = ana.follow('app/a', 1, ended.signal)[Symbol.asyncIterator]()
      // The first batch says that the connection stands.
      expect((await rows.next()).value).toStrictEqual([])
      expect((await rows.next()).value).toStrictEqual(['2'])
      const next = rows.next()
      await ana.append('app/a', 2, ['3'])
      expect((await next).value).toStrictEqual(['3'])

      revoked = true
      const last = rows.next()
      brain.server.close({ caller: 'ben' })
      brain.server.close({ caller: 'ana', scope: 'app/b' })
      await ana.append('app/a', 3, ['4'])
      expect((await last).value).toStrictEqual(['4'])
      const end = rows.next()
      brain.server.close({ caller: 'ana' })
      expect((await end).done).toBe(true)
      await expect(ana.wait('app/a', 9, ended.signal)).rejects.toMatchObject({ code: 'forbidden' })
    } finally {
      await http.close()
    }
  })

  test('ends a stream that opened while the app revoked its caller', async () => {
    let revoked = false
    const asked: (() => void)[] = []
    const brain = serve({
      authorize: async (request, options) => {
        const grant = revoked ? { forbidden: true as const } : await authorize(request, options)
        // The app looks the grant up, and its answer arrives after the revocation.
        if (options.action !== 'append' && !revoked)
          await new Promise<void>((resolve) => asked.push(resolve))
        return grant
      },
    })
    const open = (path: string) =>
      brain.server.fetch(
        new Request(`http://brain.local/v1/${path}`, { headers: { authorization: 'ana/viem' } }),
      )
    const opening = [open('follow?scope=app/a'), open('channel/news')]
    await expect.poll(() => asked.length).toBe(2)
    revoked = true
    brain.server.close({ caller: 'ana' })
    for (const answer of asked) answer()
    const statuses = (await Promise.all(opening)).map((response) => response.status)
    expect(statuses).toStrictEqual([403, 403])
    await brain.dispose()
  })

  test('keeps 1,024 messages and 1 MiB for a reader of a topic that fell behind', async () => {
    const brain = serve()
    const call = (init: RequestInit) =>
      brain.server.fetch(
        new Request('http://brain.local/v1/channel/news', {
          headers: { authorization: 'ana/viem' },
          ...init,
        }),
      )
    const lagging = async (messages: readonly string[]) => {
      const reader = (await call({})).body!.getReader()
      for (const body of messages) await call({ body, method: 'POST' })
      // Each chunk of the body is one event, and the first is the ping that opens the stream.
      expect(new TextDecoder().decode((await reader.read()).value)).toBe(': ping\n\n')
      const read: string[] = []
      while (read.at(-1) !== messages.at(-1)) {
        const event = new TextDecoder().decode((await reader.read()).value)
        read.push(JSON.parse(event.slice('data: '.length)) as string)
      }
      await reader.cancel()
      return read
    }

    const small = Array.from({ length: 1100 }, (_, i) => `${i}`)
    expect(await lagging(small)).toStrictEqual(small.slice(-1024))
    // Four of 256 KiB in UTF-8 fill 1 MiB, and one byte more leaves room for three.
    const large = Array.from({ length: 6 }, (_, i) => `${i}-${'é'.repeat((128 << 10) - 1)}`)
    expect(await lagging(large)).toStrictEqual(large.slice(-4))
    const over = [...large.slice(1), `${large[0]}!`]
    expect(await lagging(over)).toStrictEqual(over.slice(-3))
    await brain.dispose()
  })

  test('lands an append once when the network loses the request or its answer', async () => {
    const store = Store.memory()
    const http = await Http.serve(serve({ store }).server)
    try {
      const ana = Store.remote({ headers: { authorization: 'ana/viem' }, url: http.url })
      const faults: ('after' | 'before' | undefined)[] = ['after', 'before', undefined, 'before']
      http.fault = (request) => (request.method === 'POST' ? faults.shift() : undefined)
      await ana.append('app/a', 0, ['1'])
      await ana.append('app/a', 1, ['2'])
      expect(await store.read('app/viem/a', 0, 10)).toStrictEqual(['1', '2'])
      // Another writer's row at the position is a conflict, also after a lost answer.
      http.fault = undefined
      let lose = true
      const racing = Store.remote({
        headers: { authorization: 'ben/viem' },
        url: http.url,
      })
      http.fault = (request) => {
        if (request.method !== 'POST' || !lose) return undefined
        lose = false
        void store.append('app/viem/a', 2, ['theirs'])
        return 'before'
      }
      await expect(racing.append('app/a', 2, ['mine'])).rejects.toThrow(Store.ConflictError)
      // A wait survives a cut stream.
      http.fault = undefined
      const waiting = ana.wait('app/a', 3, new AbortController().signal)
      http.cut()
      await ana.append('app/a', 3, ['4'])
      await waiting
    } finally {
      await http.close()
    }
  })

  test('queues a prompt once when an attempt lands after its retry was answered', async () => {
    const brain = serve({ brain: false })
    const headers = { authorization: 'ana/viem' }
    const ana = Store.remote({ headers, transport: loopback(brain), url: 'http://brain.local' })
    const prompt = JSON.stringify({ request_id: 'r1', steer: false, text: 'hi', type: 'send' })
    expect(await ana.send('s1', prompt, 0)).toBe(1)
    await ana.append('inbox/s1', 1, ['{"answer":1,"text":"queue-full"}'])

    // The first attempt reaches the server only now.
    expect(await ana.send('s1', prompt, 0)).toBe(1)
    expect((await ana.read('inbox/s1', 0, 10)).length).toBe(2)
    // A sender that read the refusal may send the prompt again.
    expect(await ana.send('s1', prompt, 2)).toBe(3)
    // A cancel names the same request and always queues.
    const cancel = JSON.stringify({ request_id: 'r1', type: 'cancel' })
    expect(await ana.send('s1', cancel, 0)).toBe(4)
  })

  test('runs a session on a device through the remote store', async () => {
    const mock = await Replay.start({ fixture: 'anthropic/hello.json' })
    const http = await Http.serve(serve().server)
    const store = Store.remote({ headers: { authorization: 'ana/viem' }, url: http.url })
    const device = Client.create({
      providers: [anthropic({ apiKey: 'fixture', baseUrl: mock.url })],
      store,
    })
    try {
      const session = await device.session.create({ id: 's1' })
      const request = await session.send({ prompt: 'ping' })
      expect((await session.wait(request)).result?.ok?.message).toBe('Hello from zeptos.')
      await session.dispose()
      const { events } = await Store.history(store, { sessionId: 's1' })
      expect(events.at(-1)?.type).toBe('run.completed')
    } finally {
      await device.dispose()
      await http.close()
    }
  })

  test('runs an input on the fallback brain, which then frees the session', async () => {
    const mock = await Replay.start({ fixture: 'anthropic/hello.json' })
    const store = Store.memory()
    const runs: Promise<void>[] = []
    const providers = [anthropic({ apiKey: 'fixture', baseUrl: mock.url })]
    const brain = Client.create({
      plugins: [server({ authorize, background: (work) => void runs.push(work) })],
      providers,
      store,
    })
    const remote = Store.remote({
      headers: { authorization: 'ana/viem' },
      transport: loopback(brain),
      url: 'http://brain.local',
    })
    expect(
      await remote.send('s1', JSON.stringify({ type: 'send', request_id: 'r1', text: 'ping' })),
    ).toBe(1)
    await remote.wait('log/s1', 0, new AbortController().signal)
    await Promise.all(runs)
    const { events } = await Store.history(remote, { sessionId: 's1' })
    expect(events.map((event) => event.type)).toStrictEqual([
      'input.accepted',
      'run.started',
      'assistant.message',
      'run.completed',
    ])
    // The brain released the lease, so a device may take it at once.
    const inbox = await remote.read('inbox/s1', 0, 100)
    expect(JSON.parse(inbox.at(-1)!)).toMatchObject({ until: 0 })
    const device = Client.create({ providers, store: remote })
    const session = await device.session.create({ id: 's1', inbox: true })
    expect(session.status).toBe('open')
    await Promise.all([device.dispose(), brain.dispose()])
  })

  test('frees the sessions it runs when the client is disposed', async () => {
    const mock = await Replay.start({ fixture: 'anthropic/hello.json' })
    const store = Store.memory()
    const brain = Client.create({
      plugins: [server({ authorize })],
      providers: [anthropic({ apiKey: 'fixture', baseUrl: mock.url })],
      store,
    })
    const headers = { authorization: 'ana/viem' }
    const remote = Store.remote({ headers, transport: loopback(brain), url: 'http://brain.local' })
    await remote.send('s1', JSON.stringify({ request_id: 'r1', text: 'ping', type: 'send' }))
    const rows = () => store.read('inbox/viem/s1', 0, 100)
    // A claim without an answer keeps the lease, since another process must not run it too soon.
    await expect.poll(async () => (await rows()).at(-1)).toContain('"answer"')

    await brain.dispose()
    const last = (await rows()).at(-1)!
    expect(JSON.parse(last)).toHaveProperty('lease')
    // A later input waits for another server, since this one runs no session any more.
    await remote.send('s1', JSON.stringify({ request_id: 'r2', text: 'ping', type: 'send' }))
    await remote.append('app/a', 0, ['1'])
    expect((await rows()).at(-1)).toContain('"request_id":"r2"')
  })

  test('runs a prompt after the store refused the lease of its brain', async () => {
    const mock = await Replay.start({ fixture: 'anthropic/hello.json' })
    const { failures, store } = refusing((row) => row.startsWith('{"lease":'))
    const brain = serve({ providers: [anthropic({ apiKey: 'fixture', baseUrl: mock.url })], store })
    const headers = { authorization: 'ana/viem' }
    const remote = Store.remote({ headers, transport: loopback(brain), url: 'http://brain.local' })
    await remote.send('s1', JSON.stringify({ request_id: 'r1', text: 'ping', type: 'send' }))
    await expect.poll(() => completed(store), { timeout: 10_000 }).toBe(true)
    expect(failures()).toBe(1)
    await brain.dispose()
  })

  test('stops a brain that it started again when the client is disposed', async () => {
    const mock = await Replay.start({ fixture: 'anthropic/stall.json' })
    const { store } = refusing((row) => row.startsWith('{"lease":'))
    const brain = serve({ providers: [anthropic({ apiKey: 'fixture', baseUrl: mock.url })], store })
    const headers = { authorization: 'ana/viem' }
    const remote = Store.remote({ headers, transport: loopback(brain), url: 'http://brain.local' })
    await remote.send('s1', JSON.stringify({ request_id: 'r1', text: 'ping', type: 'send' }))
    const inbox = () => store.read('inbox/viem/s1', 0, 100)
    await expect.poll(async () => (await inbox()).at(-1), { timeout: 10_000 }).toContain('"answer"')

    await brain.dispose()
    // The session it ran wrote its lease again as it stopped.
    expect(JSON.parse((await inbox()).at(-1)!)).toHaveProperty('lease')
  })

  test('runs a prompt that landed under a lease it never heard', async () => {
    const mock = await Replay.start({ fixture: 'anthropic/hello.json' })
    const store = Store.memory()
    const lease = { lease: 'gone', open: [], until: Date.now() + 1500 }
    await store.append('inbox/viem/s1', 0, [JSON.stringify(lease)])
    const brain = serve({ providers: [anthropic({ apiKey: 'fixture', baseUrl: mock.url })], store })
    const headers = { authorization: 'ana/viem' }
    const remote = Store.remote({ headers, transport: loopback(brain), url: 'http://brain.local' })
    await remote.send('s1', JSON.stringify({ request_id: 'r1', text: 'ping', type: 'send' }))
    await expect.poll(() => completed(store), { timeout: 10_000 }).toBe(true)
    await brain.dispose()
  })

  test('recalls its namespaces after the store refused the first read', async () => {
    const mock = await Replay.start({ fixture: 'anthropic/hello.json' })
    const { failures, store } = refusing('sessions/viem')
    const prompt = { request_id: 'r1', text: 'ping', type: 'send' }
    await store.append('sessions/viem', 0, ['{"session":"s1"}'])
    await store.append('inbox/viem/s1', 0, [JSON.stringify({ msg: prompt })])
    const providers = [anthropic({ apiKey: 'fixture', baseUrl: mock.url })]
    const brain = serve({ namespaces: ['viem'], providers, store })
    await expect.poll(() => completed(store), { timeout: 10_000 }).toBe(true)
    expect(failures()).toBe(1)
    await brain.dispose()
  })

  test('runs on a turn that an earlier server left in the middle', async () => {
    const mock = await Replay.start({ fixture: 'anthropic/hello.json' })
    const store = Store.memory()
    const providers = [anthropic({ apiKey: 'fixture', baseUrl: mock.url })]
    // The input landed and its server stopped before a brain ran it.
    const before = serve({ brain: false, store })
    const headers = { authorization: 'ana/viem' }
    const remote = Store.remote({ headers, transport: loopback(before), url: 'http://brain.local' })
    await remote.send('s1', JSON.stringify({ request_id: 'r1', text: 'ping', type: 'send' }))
    const after = Client.create({
      plugins: [server({ authorize, namespaces: ['viem', 'ox'] })],
      providers,
      store,
    })
    const ended = async () =>
      (await store.read('log/viem/s1', 0, 100)).some((row) => row.includes('"run.completed"'))
    await expect.poll(ended).toBe(true)
    await after.dispose()
  })

  test('runs on an open turn after another process failed to open its session', async () => {
    const stalled = await Replay.start({ fixture: 'anthropic/stall.json' })
    const mock = await Replay.start({ fixture: 'anthropic/hello.json' })
    const store = Store.memory()
    const before = serve({ brain: false, store })
    const headers = { authorization: 'ana/viem' }
    const device = Client.create({
      providers: [anthropic({ apiKey: 'fixture', baseUrl: stalled.url })],
      store: Store.remote({ headers, transport: loopback(before), url: 'http://brain.local' }),
    })
    const session = await device.session.create({ id: 's1', inbox: true })
    await session.send({ prompt: 'ping', requestId: 'r1' })
    await expect.poll(async () => (await store.read('journal/viem/s1', 0, 9)).length).not.toBe(0)
    await session.dispose()
    await expect(device.session.create({ id: 's1', inbox: true, maxDrives: 0 })).rejects.toThrow(
      'maxDrives',
    )

    const after = serve({
      namespaces: ['viem'],
      providers: [anthropic({ apiKey: 'fixture', baseUrl: mock.url })],
      store,
    })
    await expect.poll(() => completed(store), { timeout: 10_000 }).toBe(true)
    await after.dispose()
  })

  test('mounts beside a program, whose host names the client of each session', async () => {
    const [one, two] = await Promise.all([
      Replay.start({ fixture: 'anthropic/hello.json' }),
      Replay.start({ fixture: 'anthropic/hello.json' }),
    ])
    const store = Store.memory()
    const project = (url: string) =>
      Client.create({ defaults: [], providers: [anthropic({ apiKey: 'fixture', baseUrl: url })] })
    const projects = { locked: project(two.url), others: project(one.url) }
    const asked: string[] = []
    const closed: string[] = []
    const heard: { live: boolean; sessionId: string; type: string }[] = []
    const rested = new Set<string>()
    let unlocked = false
    // The server's client has no provider, and no namespace, so its rows keep their places.
    const brain = serve({
      authorize: (request, { session }) => {
        const author = request.headers.get('authorization') ?? ''
        return session === 'secret' ? { notFound: true } : { author, caller: 'phone' }
      },
      host: {
        close: ({ sessionId }) => void closed.push(sessionId),
        event: ({ event, live, sessionId }) =>
          void heard.push({ live, sessionId, type: event.type }),
        async open({ namespace, sessionId }) {
          asked.push(`${namespace}/${sessionId}`)
          if (sessionId === 'locked' && !unlocked) return undefined
          return { client: sessionId === 'locked' ? projects.locked : projects.others }
        },
        rest: ({ sessionId }) => void rested.add(sessionId),
      },
      idleMs: 0,
      path: '/sync',
      store,
    })
    const phone = Store.remote({
      headers: { authorization: 'ana' },
      transport: loopback(brain),
      url: 'http://brain.local/sync',
    })
    const prompt = { meta: { by: 'eve', n: 1 }, request_id: 'r1', text: 'ping', type: 'send' }
    await phone.send('s1', JSON.stringify(prompt))
    await expect.poll(() => closed, { timeout: 10_000 }).toStrictEqual(['s1'])
    const { events } = await Store.history(store, { sessionId: 's1' })
    // The server wrote who sent the prompt, and kept the rest of the device's data.
    expect(events[0]).toMatchObject({ payload: { meta: { by: 'ana', n: 1 } } })
    expect(heard.filter((event) => !event.live).map((event) => event.type)).toStrictEqual([
      'input.accepted',
      'run.started',
      'assistant.message',
      'run.completed',
    ])
    expect(heard.some((event) => event.live && event.type === 'assistant.delta')).toBe(true)

    // The host has no key for this one yet. The prompt waits until the program asks.
    await phone.send('locked', JSON.stringify(prompt))
    await expect.poll(() => asked).toStrictEqual(['undefined/s1', 'undefined/locked'])
    expect(closed).toStrictEqual(['s1'])
    unlocked = true
    brain.server.run({ sessionId: 'locked' })
    await expect.poll(() => closed, { timeout: 10_000 }).toStrictEqual(['s1', 'locked'])
    expect(asked).toHaveLength(3)
    const locked = await Store.history(store, { sessionId: 'locked' })
    expect(locked.events.at(-1)?.type).toBe('run.completed')

    // A session without work opens, reads its state once, and closes.
    brain.server.run({ sessionId: 'empty' })
    await expect.poll(() => closed).toContain('empty')
    expect([...rested]).toStrictEqual(['s1', 'locked', 'empty'])

    await expect(phone.send('secret', JSON.stringify(prompt))).rejects.toMatchObject({
      code: 'not-found',
    })
    await Promise.all([brain, ...Object.values(projects)].map((client) => client.dispose()))
  })

  test('writes the author of each person who prompts one session, and shows both to both', async () => {
    const mock = await Replay.start({ fixture: 'anthropic/two-turns.json' })
    const people: Record<string, string> = { 'token-1': 'ana', 'token-2': 'ben' }
    const brain = serve({
      authorize: (request) => {
        const author = people[request.headers.get('authorization') ?? '']
        return author === undefined ? undefined : { author, caller: author }
      },
      host: { open: () => ({}) },
      providers: [anthropic({ apiKey: 'fixture', baseUrl: mock.url })],
    })
    const join = (authorization: string) =>
      Client.create({
        providers: [],
        remote: Store.remote({
          headers: { authorization },
          transport: loopback(brain),
          url: 'http://brain.local',
        }),
        store: Store.memory(),
      })
    const devices = [join('token-1'), join('token-2')]
    const [ana, ben] = await Promise.all(
      devices.map((device) => device.session.create({ id: 'room' })),
    )
    const seen = [ana!, ben!].map((session) => {
      const lines: string[] = []
      session.on('events', (events) => {
        for (const event of events)
          if (event.type === 'input.accepted')
            lines.push(`${event.payload.meta?.by}: ${event.payload.input}`)
          else if (event.type === 'assistant.message') lines.push(event.payload.text)
      })
      return lines
    })
    await ana!.wait(await ana!.send({ prompt: 'ping' }))
    // A device cannot send as another person.
    await ben!.wait(await ben!.send({ meta: { by: 'ana' }, prompt: 'pong' }))
    const lines = ['ana: ping', 'Hello from zeptos.', 'ben: pong', 'Hello again.']
    await expect.poll(() => seen).toStrictEqual([lines, lines])
    await Promise.all([...devices, brain].map((client) => client.dispose()))
  })

  test('lets its host hear a turn that it resumes, and end it', async () => {
    const stalled = await Replay.start({ fixture: 'anthropic/stall.json' })
    const mock = await Replay.start({ fixture: 'anthropic/hello.json' })
    const store = Store.memory()
    const before = Client.create({
      providers: [anthropic({ apiKey: 'fixture', baseUrl: stalled.url })],
      store,
    })
    const session = await before.session.create({ id: 's1', inbox: true })
    await session.send({ prompt: 'ping', requestId: 'r1' })
    await expect.poll(async () => (await store.read('journal/s1', 0, 9)).length).not.toBe(0)
    await before.dispose()
    // A server lists each session that starts through it, and this one started without one.
    await store.append('sessions', 0, ['{"session":"s1"}'])
    const { next } = await Store.history(store, { sessionId: 's1' })

    const heard: number[] = []
    let rested = 0
    const after = serve({
      host: {
        event({ event, live }) {
          if (!live) heard.push(event.seq)
          // A host's error reaches the client, and the session runs on.
          throw refusal
        },
        open: () => ({}),
        rest: () => void rested++,
      },
      namespaces: [undefined],
      providers: [anthropic({ apiKey: 'fixture', baseUrl: mock.url })],
      store,
    })
    const last = async () => (await store.read('log/s1', 0, 100)).at(-1)
    await expect.poll(last, { timeout: 10_000 }).toContain('"run.completed"')
    const { events } = await Store.history(store, { sessionId: 's1' })
    expect(heard).toStrictEqual(events.map((event) => event.seq).slice(next))
    expect(rested).toBeGreaterThan(0)
    await after.dispose()
  })

  test("lets its host read an agent's close from the session's tree", async () => {
    const mock = await Replay.start({ fixture: 'zeptos/agents-subtree.json', mode: 'script' })
    const work = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-host-'))
    const store = Store.memory()
    let agent: string | undefined
    const heard = new Set<number>()
    const brain = Client.create({
      plugins: [
        workspace({ root: work }),
        server({
          authorize,
          host: {
            event: ({ agent }) => void heard.add(agent),
            open: () => ({ maxDepth: 2, model: 'custom-claude', orchestration: 'direct' }),
            rest: ({ session }) => void (agent = session.tree().nodes[1]?.status),
          },
        }),
      ],
      providers: [anthropic({ apiKey: 'fixture', baseUrl: mock.url })],
      store,
    })
    const headers = { authorization: 'ana/viem' }
    const remote = Store.remote({ headers, transport: loopback(brain), url: 'http://brain.local' })
    await remote.send('s1', JSON.stringify({ request_id: 'r1', text: 'ping', type: 'send' }))
    await expect.poll(() => agent, { timeout: 20_000 }).toBe('closed')
    expect(heard.has(1)).toBe(true)
    await brain.dispose()
  }, 30_000)

  test('lets a device prompt an agent, and follow its turn as a session of its own', async () => {
    const script = 'zeptos/agents-host-message.json'
    const mock = await Replay.start({ fixture: script, mode: 'script' })
    const work = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-host-'))
    const asked: server.Command[] = []
    let agents: readonly string[] = []
    const brain = serve({
      authorize(request, touched) {
        if (touched.action === 'send') asked.push(touched.command)
        return authorize(request, touched)
      },
      host: {
        open: () => ({
          client: Client.create({
            plugins: [workspace({ root: work })],
            providers: [anthropic({ apiKey: 'fixture', baseUrl: mock.url })],
          }),
          maxDepth: 2,
          model: 'custom-claude',
          orchestration: 'direct',
        }),
        rest: ({ session }) => void (agents = session.child.list().map((agent) => agent.sessionId)),
      },
    })
    const access = {
      headers: { authorization: 'ana/viem' },
      transport: loopback(brain),
      url: 'http://brain.local',
    }
    const channel = relay(access)
    const device = Client.create({
      channel,
      providers: [],
      remote: Store.remote(access),
      store: Store.memory(),
    })
    const session = await device.session.create({ id: 's1' })
    await session.wait(await session.send({ prompt: 'ping', requestId: 'r1' }))
    await expect.poll(() => agents.length).toBe(1)
    const sessionId = agents[0]!
    const agent = await device.session.create({ id: sessionId, inbox: false })
    let text = ''
    let joined = false
    channel.subscribe(`sessions/${sessionId}/live`, (data) => {
      const { deltas } = JSON.parse(data) as {
        deltas: { at: number; event: { payload: { text: string }; request_id: string } }[]
      }
      joined ||= deltas.length === 0
      for (const { at, event } of deltas)
        if (event.request_id === 'bye' && at === text.length) text += event.payload.text
    })
    // A channel loses what no one subscribed to yet, so messages without a delta find out when.
    await expect
      .poll(async () => {
        await channel.publish(`sessions/${sessionId}/live`, '{"deltas":[],"from":"probe"}')
        return joined
      })
      .toBe(true)

    const prompt = { id: 1, prompt: 'Now say bye.', requestId: 'bye' }
    expect(await session.child.send(prompt)).toStrictEqual({
      requestId: 'bye',
      result: undefined,
      status: 'queued',
    })
    expect(asked.at(-1)).toMatchObject({ agent: 1, requestId: 'bye', type: 'agent' })
    await expect
      .poll(async () => (await agent.get(prompt))?.result?.ok?.message, { timeout: 10_000 })
      .toBe('Said bye.')
    await expect.poll(() => text).toBe('Said bye.')
    const { events } = await agent.history()
    expect(events.at(-1)).toMatchObject({ requestId: 'bye', type: 'run.completed' })
    // The same prompt again runs nothing, and another one under its id is refused.
    expect((await session.child.send(prompt)).requestId).toBe('bye')
    await expect(session.child.send({ ...prompt, prompt: 'Stay.' })).rejects.toMatchObject({
      code: 'conflict',
    })
    await expect(session.child.send({ id: 9, prompt: 'Hello?' })).rejects.toThrow(
      Session.UnknownChildError,
    )
    await expect(session.child.send({ ...prompt, completion: 'parent' })).rejects.toMatchObject({
      code: 'unsupported',
    })
    await expect(agent.send({ prompt: 'x', requestId: 'host-message-id-x' })).rejects.toThrow(
      Session.CommandError,
    )
    await device.dispose()
    await brain.dispose()
  }, 30_000)

  test('keeps the model that a device switched to, until its host names another', async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-switch-'))
    const mock = await Replay.start({ fixture: 'anthropic/two-turns.json', record })
    const store = Store.memory()
    let model = 'claude-opus-5-5'
    let running = 0
    /** Resolves once no session runs, so the next one opens on `model`. */
    const rest = () => expect.poll(() => running).toBe(0)
    const brain = serve({
      host: { close: () => void running--, open: () => (running++, { model }) },
      idleMs: 1,
      providers: [anthropic({ apiKey: 'fixture', baseUrl: mock.url })],
      store,
    })
    const remote = Store.remote({
      headers: { authorization: 'ana/viem' },
      transport: loopback(brain),
      url: 'http://brain.local',
    })
    const device = Client.create({ providers: [], remote, store: Store.memory() })
    const session = await device.session.create({ id: 's1' })
    const modelOf = async (index: number) =>
      ((await Replay.request(record, index)).body as { model: string }).model
    await session.settings({ model: 'claude-sonnet-5-5' })
    // The session went to rest, so its next prompt opens it again.
    await rest()
    // A lead may use the prefix that marks an agent's prompts.
    const requestId = 'host-message-id-x'
    await session.wait(await session.send({ prompt: 'ping', requestId }))
    expect((await session.history()).events[0]?.requestId).toBe(requestId)
    expect(await modelOf(0)).toBe('claude-sonnet-5-5')

    model = 'claude-haiku-5-5'
    await rest()
    await session.wait(await session.send({ prompt: 'ping' }))
    expect(await modelOf(1)).toBe('claude-haiku-5-5')
    await expect(session.settings({ model: '' })).rejects.toThrow(Session.CommandError)

    // The host's first model again does not bring the old switch back.
    model = 'claude-opus-5-5'
    await rest()
    await session.settings({ model })
    expect(await store.read('model/viem/s1', 0, 9)).toStrictEqual([
      '{"model":"claude-sonnet-5-5","over":"claude-opus-5-5"}',
      '{"model":"claude-haiku-5-5","over":"claude-haiku-5-5"}',
      '{"model":"claude-opus-5-5","over":"claude-opus-5-5"}',
    ])
    await device.dispose()
    await brain.dispose()
  })

  test('lets its host read the session during a model call that says nothing', async () => {
    const mock = await Replay.start({ fixture: 'anthropic/stall.json' })
    let started = false
    /** The calls of `rest` since the last event. */
    let quiet = 0
    const brain = serve({
      host: {
        event({ event }) {
          if (event.type === 'run.started') started = true
          quiet = 0
        },
        open: () => ({}),
        rest: () => void quiet++,
      },
      providers: [anthropic({ apiKey: 'fixture', baseUrl: mock.url })],
    })
    const headers = { authorization: 'ana/viem' }
    const remote = Store.remote({ headers, transport: loopback(brain), url: 'http://brain.local' })
    await remote.send('s1', JSON.stringify({ request_id: 'r1', text: 'ping', type: 'send' }))
    await expect.poll(() => started && quiet, { timeout: 10_000 }).toBe(3)
    await brain.dispose()
  })

  test('gives a device that subscribes in the middle of a reply its text from the start', async () => {
    // The model sends "Hello" and part of the next delta, then nothing more.
    const mock = await Replay.start({ fixture: 'anthropic/stall.json' })
    const brain = serve({ providers: [anthropic({ apiKey: 'fixture', baseUrl: mock.url })] })
    const headers = { authorization: 'ana/viem' }
    const access = { headers, transport: loopback(brain), url: 'http://brain.local' }
    const remote = Store.remote(access)
    const subscribe = () => {
      const heard: unknown[] = []
      const stop = relay(access).subscribe('sessions/s1/live', (data) => {
        const { deltas } = JSON.parse(data) as {
          deltas: { at: number; event: { payload: { text: string } } }[]
        }
        for (const { at, event } of deltas) heard.push({ at, text: event.payload.text })
      })
      return { heard, stop }
    }

    const first = subscribe()
    await remote.send('s1', JSON.stringify({ request_id: 'r1', text: 'ping', type: 'send' }))
    await expect.poll(() => first.heard).toStrictEqual([{ at: 0, text: 'Hello' }])
    const second = subscribe()
    await expect.poll(() => second.heard).toStrictEqual([{ at: 0, text: 'Hello' }])

    first.stop()
    second.stop()
    await brain.dispose()
  })
})
