/**
 * `Inbox.send` and sessions created with `inbox`: a prompt sent from another client reaches the
 * session that holds the lease and is answered `queued`, a resend `existing`, a free lease
 * `unowned`, and a second owner is refused. Across processes on one SQLite file, a sender's
 * message to an owner that died holding its lease is `withdrawn`, as `bindings/zig/sdk/test.zig` checks
 * the Zig SDK with an owner that stops renewing.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import * as Readline from 'node:readline'
import { DatabaseSync } from 'node:sqlite'
import { Client, Inbox, Session, Store } from 'zeptos'
import { workspace } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import * as Replay from '../test/Replay.js'

const root = Path.resolve(import.meta.dirname, '..')

describe('send', () => {
  test.each(['root', 'child'] as const)(
    'rejects a stale %s write after takeover',
    async (target) => {
      const database = new DatabaseSync(':memory:')
      const store = Store.sqlite(database)
      const server = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
      const providers = [anthropic({ apiKey: 'fixture', baseUrl: server.url })]
      const first = Client.create({ providers, store })
      const second = Client.create({ providers, store })
      try {
        const options = { id: 's1', maxDepth: 1, orchestration: 'direct' } as const
        const stale = await first.session.create(options)
        // End the term in the database while the first client still holds a fresh local clock.
        const scope = 'inbox/s1'
        const rows = await store.read(scope, 0, 100)
        const lease = JSON.parse(rows.at(-1)!) as { lease: string }
        await store.append(scope, rows.length, [JSON.stringify({ ...lease, until: 0 })])
        const current = await second.session.create(options)

        if (target === 'root') {
          await expect(stale.send({ prompt: 'stale', requestId: 'old' })).rejects.toThrow(
            Session.ClosedError,
          )
        } else {
          await expect(stale.child.create({ prompt: 'stale', requestId: 'old' })).rejects.toThrow(
            Session.ClosedError,
          )
        }
        await stale.dispose()
        // Even the child ownership marker must not land before the tree row fails.
        const other = database.prepare('SELECT scope FROM zeptos_rows WHERE scope <> ?')
        expect(other.all(scope)).toStrictEqual([])
        const request = await current.send({ prompt: 'ping', requestId: 'new' })
        expect((await current.wait(request)).result?.ok?.message).toBe('Hello from zeptos.')
      } finally {
        await Promise.all([first.dispose(), second.dispose()])
        database.close()
        await server.close()
      }
    },
  )

  test('reaches the session that holds the lease, and a free lease is unowned', async () => {
    const server = await Replay.start({ fixture: 'anthropic/hello.json' })
    const store = Store.memory()
    const providers = [anthropic({ apiKey: 'fixture', baseUrl: server.url })]
    const owner = Client.create({ providers, store })
    const sender = Client.create({ providers, store })

    // Before an owner, nothing is queued.
    expect(await Inbox.send(sender, { prompt: 'ping', sessionId: 's1' })).toBe('unowned')
    const session = await owner.session.create({ id: 's1', inbox: true })
    // X1: one holder at a time.
    await expect(sender.session.create({ id: 's1', inbox: true })).rejects.toThrow(
      Session.LeaseHeldError,
    )

    expect(await Inbox.send(sender, { prompt: 'ping', requestId: 'r2', sessionId: 's1' })).toBe(
      'queued',
    )
    const finished = await session.wait({ requestId: 'r2' })
    expect(finished.result?.ok?.message).toBe('Hello from zeptos.')
    // X6: a resend of a request the session holds is answered with it, and runs nothing.
    expect(await Inbox.send(sender, { prompt: 'ping', requestId: 'r2', sessionId: 's1' })).toBe(
      'existing',
    )

    // X4: a quiet owner releases the lease when it is disposed.
    await owner.dispose()
    expect(await Inbox.send(sender, { prompt: 'ping', sessionId: 's1' })).toBe('unowned')
    await server.close()
  })

  test('cancel, steer, and move reach the session that holds the lease, with its answers', async () => {
    const server = await Replay.start({ fixture: 'anthropic/hello.json' })
    const store = Store.memory()
    const providers = [anthropic({ apiKey: 'fixture', baseUrl: server.url })]
    const owner = Client.create({ providers, store })
    const sender = Client.create({ providers, store })

    // Before an owner, nothing is queued.
    expect(await sender.inbox.cancel({ requestId: 'r2', sessionId: 's1' })).toBe('unowned')
    const session = await owner.session.create({ id: 's1', inbox: true })
    expect(await sender.inbox.send({ prompt: 'ping', requestId: 'r2', sessionId: 's1' })).toBe(
      'queued',
    )
    await session.wait({ requestId: 'r2' })
    // The owner answers for a request it no longer has queued or running.
    expect(await sender.inbox.cancel({ requestId: 'r3', sessionId: 's1' })).toBe('not-queued')
    expect(['not-queued', 'not-running']).toContain(
      await sender.inbox.steer({ requestId: 'r3', sessionId: 's1' }),
    )
    expect(await sender.inbox.move({ before: 'r2', requestId: 'r3', sessionId: 's1' })).toBe(
      'not-queued',
    )
    await owner.dispose()
    await server.close()
  })

  test.each([
    { kind: 'claim', lands: true },
    { kind: 'answer', lands: true },
    { kind: 'answer', lands: false },
  ])(
    'an owner whose $kind row fails once still answers the message (lands: $lands)',
    async (options) => {
      const server = await Replay.start({ fixture: 'anthropic/hello.json' })
      const store = Store.memory()
      const providers = [anthropic({ apiKey: 'fixture', baseUrl: server.url })]
      let failed = false
      const owner = Client.create({
        providers,
        store: Store.from({
          async append(scope, expected, rows) {
            const fails = !failed && rows[0]!.startsWith(`{"${options.kind}"`)
            if (!fails || options.lands) await store.append(scope, expected, rows)
            if (!fails) return
            failed = true
            throw new Error('the connection dropped')
          },
          read: store.read.bind(store),
        }),
      })
      const sender = Client.create({ providers, store })
      try {
        const session = await owner.session.create({ id: 's1', inbox: true })
        expect(
          await Inbox.send(sender, {
            prompt: 'ping',
            requestId: 'r1',
            sessionId: 's1',
            signal: AbortSignal.timeout(5000),
          }),
        ).toBe('queued')
        expect(failed).toBe(true)
        expect((await session.wait({ requestId: 'r1' })).result?.ok?.message).toBe(
          'Hello from zeptos.',
        )
      } finally {
        await owner.dispose()
        await server.close()
      }
      // X4: the owner answered every claim, so it released the lease.
      expect(await Inbox.send(sender, { prompt: 'ping', sessionId: 's1' })).toBe('unowned')
    },
  )

  test('an idle owner renews its lease past leaseMs, and answers a message to no agent', async () => {
    const server = await Replay.start({ fixture: 'anthropic/hello.json' })
    const store = Store.memory()
    const providers = [anthropic({ apiKey: 'fixture', baseUrl: server.url })]
    const owner = Client.create({ providers, store })
    const sender = Client.create({ providers, store })
    const session = await owner.session.create({ id: 's1', inbox: true, leaseMs: 300 })

    // Without a renewal the lease would have ended twice over, and the sender would withdraw. The
    // owner renews at most every third of `leaseMs`, so seven lease rows span two terms.
    const leases = async () => (await store.read('inbox/s1', 0, 1000)).length
    await expect.poll(leases, { timeout: 5000 }).toBeGreaterThanOrEqual(7)
    expect(await Inbox.send(sender, { prompt: 'ping', requestId: 'r1', sessionId: 's1' })).toBe(
      'queued',
    )
    expect((await session.wait({ requestId: 'r1' })).result?.ok?.message).toBe('Hello from zeptos.')
    expect(await Inbox.send(sender, { agent: 3, prompt: 'hi', sessionId: 's1' })).toBe(
      'unknown-agent',
    )

    await owner.dispose()
    await server.close()
  })

  test('stops its call before the lease ends although the store never answers', async () => {
    const directory = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-inbox-'))
    const server = await Replay.start({ fixture: 'zeptos/crash-pid.json', mode: 'script' })
    const memory = Store.memory()
    let down = false
    const reach = <value>(call: () => value) => (down ? new Promise<never>(() => {}) : call())
    const store = Store.from({
      append: (scope, expected, rows) => reach(() => memory.append(scope, expected, rows)),
      appendFenced: (scope, expected, rows, fence) =>
        reach(() => memory.appendFenced!(scope, expected, rows, fence)),
      read: (scope, from, limit) => reach(() => memory.read(scope, from, limit)),
    })
    const client = Client.create({
      plugins: [workspace({ root: directory })],
      providers: [anthropic({ apiKey: 'fixture', baseUrl: server.url })],
      store,
    })
    try {
      const leaseMs = 2000
      const session = await client.session.create({
        id: 's1',
        inbox: true,
        leaseMs,
        model: 'custom-claude',
        orchestration: 'direct',
      })
      await session.send({ prompt: 'go', requestId: 'r1' })
      // `echo $$ > pid; sleep 30`.
      const written = () => Fs.readFile(Path.join(directory, 'pid'), 'utf8').catch(() => '')
      await expect.poll(written, { timeout: 10_000 }).toMatch(/^\d+\n$/)
      const pid = Number(await written())
      down = true

      // Another process may take the lease this long after its last row.
      const until = performance.now() + leaseMs
      const runs = () => {
        try {
          return process.kill(pid, 0)
        } catch {
          return false
        }
      }
      await expect.poll(runs, { timeout: 10_000 }).toBe(false)
      expect(performance.now()).toBeLessThan(until)
      expect(session.status).toBe('closed')
    } finally {
      await client.dispose()
      await server.close()
      await Fs.rm(directory, { force: true, recursive: true })
    }
  })

  test('a renewal from a journal append during a poll ingests each row once', async () => {
    const server = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    const memory = Store.memory()
    // The owner's store answers a turn of the event loop later, as a database does, and parks its
    // first read of the inbox after the message until one of its own inbox appends lands.
    const later = () => new Promise((resolve) => setImmediate(resolve))
    let park: 'off' | 'armed' | 'parked' = 'off'
    let renewed = () => {}
    // A function, since the awaits below change `park` where the compiler cannot see it.
    const parked = () => park === 'parked'
    const store = Store.from({
      async append(scope, expected, rows) {
        await later()
        memory.append(scope, expected, rows)
        if (scope === 'inbox/s1' && parked()) renewed()
      },
      async read(scope, from, limit) {
        await later()
        const rows = await memory.read(scope, from, limit)
        if (scope !== 'inbox/s1' || park !== 'armed' || rows.length === 0) return rows
        park = 'parked'
        await new Promise<void>((resolve) => (renewed = resolve))
        park = 'off'
        return rows
      },
    })
    const providers = [anthropic({ apiKey: 'fixture', baseUrl: server.url })]
    const owner = Client.create({ providers, store })
    const sender = Client.create({ providers, store: memory })
    // A loaded runner stalled for a whole term of 300 ms, which closed the session.
    const session = await owner.session.create({ id: 's1', inbox: true, leaseMs: 3000 })

    park = 'armed'
    const answer = Inbox.send(sender, { prompt: 'ping', requestId: 'in', sessionId: 's1' })
    await expect.poll(parked, { timeout: 5000 }).toBe(true)

    // Each turn's journal append holds the lease, and the one past a third of the term renews it
    // while the poll's read is parked.
    for (let turn = 0; parked() && turn < 1000; turn++) {
      await session.send({ prompt: 'ping', requestId: `own${turn}` })
      await session.wait({ requestId: `own${turn}` })
    }
    expect(parked()).toBe(false)
    expect(await answer).toBe('queued')

    await owner.dispose()
    await server.close()
  })

  test('across processes, a message to an owner that died holding its lease is withdrawn', async () => {
    const dir = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-inbox-'))
    const file = Path.join(dir, 'store.db')
    const server = await Replay.start({ fixture: 'anthropic/hello.json' })
    const child = ChildProcess.spawn(
      process.execPath,
      ['--import', './scripts/internal/resolve.ts', 'test/InboxOwner.ts', file, '3000'],
      {
        cwd: root,
        env: { ...process.env, REPLAY_URL: server.url },
        stdio: ['ignore', 'pipe', 'inherit'],
      },
    )
    try {
      const line = await Readline.createInterface({ input: child.stdout })
        [Symbol.asyncIterator]()
        .next()
      expect(line.value).toBe('ready')
      const database = new DatabaseSync(file)
      const store = Store.sqlite(database)
      const client = Client.create({
        providers: [anthropic({ apiKey: 'fixture', baseUrl: server.url })],
        store,
      })

      expect(await Inbox.send(client, { prompt: 'ping', requestId: 'r1', sessionId: 's1' })).toBe(
        'queued',
      )
      // The owner runs it to its end in its own process.
      const completed = async () =>
        (await store.read('log/s1', 0, 1000)).some((row) => row.includes('"run.completed"'))
      await expect.poll(completed, { interval: 20, timeout: 10_000 }).toBe(true)

      // The owner dies without releasing, so its lease ends within 3 s. A SIGSTOP could freeze
      // it while it holds the database's lock, and the sender's read would then fail with
      // SQLITE_BUSY.
      process.kill(child.pid!, 'SIGKILL')
      await new Promise((resolve) => child.once('exit', resolve))
      const started = Date.now()
      expect(await Inbox.send(client, { prompt: 'ping', requestId: 'r2', sessionId: 's1' })).toBe(
        'withdrawn',
      )
      expect(Date.now() - started).toBeLessThan(6000)
      // The lease is free, so this process takes it.
      const session = await client.session.create({ id: 's1', inbox: true })
      await session.dispose()
      database.close()
    } finally {
      child.kill('SIGKILL')
      await server.close()
      await Fs.rm(dir, { force: true, recursive: true })
    }
  })
})
