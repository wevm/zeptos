/**
 * The SQL stores: a session on `Store.sqlite` resumes from its file in a new client, and two
 * stores on one file, or one Durable Object storage, refuse a second append at the same length.
 * `durableObject` runs over a storage that forwards each statement to `node:sqlite`, since the
 * suite has no workerd. `postgres` runs on the server `ZEPTOS_POSTGRES_URL` names, in a database of its
 * own that the suite creates and drops, and fails without one. A session one binding wrote to a
 * SQLite file or a Postgres database, and was killed during, resumes in either binding:
 * `test/StoreSession.ts` runs it on this package and `zig-out/bin/zeptos-store-session` on the Zig SDK.
 * The Zig `store.Postgres` also runs behind `examples/server.zig`, which the suite reaches with
 * `Store.remote`.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import * as Url from 'node:url'
import { Client, Session, Store } from 'zeptos'
import { workspace } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { http } from 'zeptos/transports'
import * as Certificate from '../test/Certificate.js'
import * as Postgres from '../test/Postgres.js'
import * as Replay from '../test/Replay.js'

describe('treeSnapshot', () => {
  async function recover(source: Store.Store) {
    const reads = new Set<string>()
    const store = Store.from({
      ...source,
      read(scope, from, limit) {
        reads.add(scope)
        return source.read(scope, from, limit)
      },
    })
    const server = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    const client = Client.create({
      plugins: [workspace({ root: '.' })],
      providers: [anthropic({ apiKey: 'fixture', baseUrl: server.url })],
      store,
    })
    const options = { id: 'root', maxDepth: 2, orchestration: 'direct' } as const
    const input = { completion: 'host', prompt: 'Hi.' } as const
    try {
      const session = await client.session.create(options)
      const parent = await session.child.create({ ...input, requestId: 'parent' })
      await session.settle()
      const leaf = await session.child.create({ ...input, parentId: parent.id, requestId: 'leaf' })
      await session.settle()
      await session.child.send({ id: parent.id, prompt: 'Again.' })
      await session.settle()
      const nodes = session.child.list()
      await session.dispose()

      const scope = 'tree/root'
      const full = await source.read(scope, 0, 100)
      expect(full.length).toBeGreaterThan(nodes.length)
      const rows = [parent, leaf].map((node) =>
        full.findLast((row) => (JSON.parse(row) as { node: number }).node === node.id),
      )
      expect(await source.treeSnapshot!(scope)).toStrictEqual({ count: full.length, rows })
      reads.clear()
      const resumed = await client.session.create(options)
      await resumed.settle()
      expect(resumed.child.list()).toStrictEqual(nodes)
      expect(reads.has(scope)).toBe(false)
      expect(reads.has(`journal/${parent.sessionId}`)).toBe(false)
      expect(reads.has(`journal/${leaf.sessionId}`)).toBe(false)

      // The append cursor must include superseded rows, not just the two current nodes.
      await resumed.child.create({ ...input, requestId: 'third' })
      await resumed.settle()
      const after = await source.read(scope, 0, 100)
      expect(after.slice(0, full.length)).toStrictEqual(full)
      expect((await source.treeSnapshot!(scope)).count).toBe(after.length)
    } finally {
      await client.dispose()
      await server.close()
    }
  }

  test('recovers only the latest nodes in memory', () => recover(Store.memory()))
  test('recovers only the latest nodes in Postgres', () =>
    Postgres.withDatabase(({ pool }) => recover(Store.postgres(pool()))))
  test.each(['sqlite', 'durableObject'])('recovers only the latest nodes in %s', async (kind) => {
    const database = new DatabaseSync(':memory:')
    try {
      const store =
        kind === 'sqlite' ? Store.sqlite(database) : Store.durableObject(storage(database))
      await recover(store)
      const marker = database.prepare(
        'SELECT position FROM zeptos_tree_index WHERE scope = ? AND node = -1',
      )
      const scope = 'tree/root'
      const full = await store.read(scope, 0, 100)
      expect(marker.get(scope)?.position).toBe(full.length)

      // A legacy writer bypasses the index. The next indexed writer cannot bridge the gap.
      const snapshot = await store.treeSnapshot!(scope)
      const [first, second, third] = snapshot.rows
      const changed = JSON.stringify({ ...(JSON.parse(first!) as object), role: 'changed' })
      const legacy = database.prepare('INSERT INTO zeptos_rows VALUES (?, ?, ?)')
      legacy.run(scope, full.length, changed)
      await store.append(scope, full.length + 1, [second!])
      expect(marker.get(scope)?.position).toBe(full.length)
      expect(await store.treeSnapshot!(scope)).toStrictEqual({
        count: full.length + 2,
        rows: [changed, second, third],
      })

      legacy.run('tree/legacy', 0, first!)
      await store.append('tree/legacy', 1, [second!, changed])
      expect(marker.get('tree/legacy')).toBeUndefined()
      expect(await store.treeSnapshot!('tree/legacy')).toStrictEqual({
        count: 3,
        rows: [changed, second],
      })
    } finally {
      database.close()
    }
  })
})

describe('history', () => {
  test('reads root and private child requests without a lease or a live client', async () => {
    const server = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    const store = Store.memory()
    const client = Client.create({
      plugins: [workspace({ root: '.' })],
      providers: [anthropic({ apiKey: 'fixture', baseUrl: server.url })],
      store,
    })
    const session = await client.session.create({ id: 'root', maxDepth: 1 })
    await session.send({ prompt: 'Hi.', requestId: 'host-message-id-go' })
    await session.settle()
    const root = await Store.history(store, { limit: 1, sessionId: 'root' })
    expect(root.events[0]?.requestId).toBe('host-message-id-go')
    expect(root).toStrictEqual(await session.history({ limit: 1 }))

    const { id, sessionId } = await session.child.create({
      parentId: 0,
      requestId: 'job',
      prompt: 'Say hello.',
    })
    await session.settle()
    const before = await session.child.history({ id })
    await session.child.send({ id, prompt: 'Again.', requestId: 'go' })
    await session.settle()
    const live = await session.child.history({ after: before.next, id })
    await client.dispose()
    await server.close()

    const page = await Store.history(store, { after: before.next, limit: 1, sessionId })
    expect(page.events[0]?.requestId).toBe('go')
    expect(page.next).toBe(before.next + 1)
    expect(page.hasMore).toBe(true)
    const tail = await Store.history(store, { after: page.next, sessionId })
    expect({ ...tail, events: [...page.events, ...tail.events] }).toStrictEqual(live)

    await store.append(`partial/${sessionId}`, 0, ['true'])
    expect(await Store.history(store, { after: tail.next, sessionId })).toStrictEqual({
      events: [],
      hasMore: false,
      next: tail.next,
      partial: true,
    })
    for (const options of [{ after: -1 }, { limit: 0 }, { limit: 501 }])
      await expect(Store.history(store, { ...options, sessionId })).rejects.toThrow(
        Session.InvalidOptionError,
      )
  })
})

/** A fresh database file, removed after `fn`. */
async function withFile(fn: (file: string) => Promise<void>) {
  const dir = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-store-'))
  try {
    await fn(Path.join(dir, 'agent.db'))
  } finally {
    await Fs.rm(dir, { force: true, recursive: true })
  }
}

const root = new URL('../../../', import.meta.url)

/**
 * Starts session `s1` on `file` in `binding`'s process, in `cwd`, against the replay server at
 * `url`, with request `r1` and the prompt `go` unless `request` names others.
 */
/** The pid that `crash-pid.json`'s command writes to `pid` in `cwd`, polled for up to 10 s. */
async function commandPid(cwd: string) {
  const read = () => Fs.readFile(Path.join(cwd, 'pid'), 'utf8').catch(() => '')
  await expect.poll(read, { timeout: 10_000 }).toMatch(/\n$/)
  return Number((await read()).trim())
}

/** Whether process `pid` is still alive. */
function alive(pid: number) {
  try {
    process.kill(pid, 0)
    return true
  } catch {
    return false
  }
}

function session(binding: 'ts' | 'zig', options: session.Options) {
  const { cwd, file, url } = options
  const request = options.request ?? { id: 'r1', prompt: 'go' }
  const args = [...(request.flags ?? []), file, 's1', request.id, request.prompt]
  const env = { ...process.env, ZEPTOS_ANTHROPIC_BASE_URL: url }
  if (binding === 'zig')
    return ChildProcess.spawn(
      process.env.ZEPTOS_STORE_SESSION ??
        new URL('zig-out/bin/zeptos-store-session', root).pathname,
      args,
      { cwd, env },
    )
  return ChildProcess.spawn(
    process.execPath,
    [
      '--import',
      new URL('../scripts/internal/resolve.ts', import.meta.url).href,
      Url.fileURLToPath(new URL('../test/StoreSession.ts', import.meta.url)),
      ...args,
    ],
    { cwd, env },
  )
}

declare namespace session {
  type Options = {
    /** The directory the process runs in. */
    cwd: string
    /** The SQLite file. */
    file: string
    /** The request to send. @default `{ id: 'r1', prompt: 'go' }` */
    request?: { flags?: readonly string[]; id: string; prompt: string } | undefined
    /** The mock provider's URL. */
    url: string
  }
}

/**
 * Resolves with `child`'s exit code, or with `timeout` after `ms`, when the child is killed, so a
 * hung resume fails its test without outliving it.
 */
function exited(child: ChildProcess.ChildProcess, ms: number) {
  return new Promise<number | string | null>((resolve) => {
    const deadline = AbortSignal.timeout(ms)
    const expire = () => {
      child.kill('SIGKILL')
      resolve('timeout')
    }
    deadline.addEventListener('abort', expire, { once: true })
    child.once('exit', (code) => {
      deadline.removeEventListener('abort', expire)
      resolve(code)
    })
  })
}

/** A Durable Object storage that forwards to `database`, as `ctx.storage` runs SQLite. */
function storage(database: DatabaseSync): Store.durableObject.Storage {
  return {
    sql: {
      exec(sql, ...params) {
        const statement = database.prepare(sql)
        statement.setReturnArrays(true)
        const rows = /^\s*select/i.test(sql)
          ? (statement.all(...params) as unknown as readonly (readonly unknown[])[])
          : (statement.run(...params), [])
        return { raw: () => rows.values() }
      },
    },
    transactionSync(fn) {
      database.exec('BEGIN')
      try {
        const value = fn()
        database.exec('COMMIT')
        return value
      } catch (error) {
        database.exec('ROLLBACK')
        throw error
      }
    },
  }
}

describe('recovery', () => {
  test.each(['sqlite', 'durableObject'])(
    'opens %s at the checkpoint and reads old results on demand',
    async (kind) => {
      const database = new DatabaseSync(':memory:')
      const source =
        kind === 'sqlite' ? Store.sqlite(database) : Store.durableObject(storage(database))
      const server = await Replay.start({ fixture: 'anthropic/two-turns.json' })
      const providers = [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })]
      const options = { id: 's', model: 'claude-opus-5-5' }
      const first = Client.create({ providers, store: source })
      const session = await first.session.create(options)
      const done = await session.wait(
        await session.send({ prompt: 'hi'.repeat(20000), requestId: 'old' }),
      )
      await first.dispose()

      const journal = await source.read('journal/s', 0, 100)
      const checkpoint = journal.findLastIndex((row) => Buffer.from(row, 'base64')[12] === 6)
      expect(checkpoint).toBeGreaterThan(0)
      const starts: [string, number][] = []
      const second = Client.create({
        providers,
        store: Store.from({
          ...source,
          read(scope, from, limit) {
            if (scope === 'journal/s' || scope === 'log/s') starts.push([scope, from])
            return source.read(scope, from, limit)
          },
        }),
      })
      try {
        const resumed = await second.session.create(options)
        expect(starts).toStrictEqual([['journal/s', checkpoint]])
        expect(await resumed.get(done)).toStrictEqual(done)
        expect(await resumed.wait(done)).toStrictEqual(done)
        expect(await resumed.send({ prompt: 'duplicate', requestId: 'old' })).toStrictEqual(done)
        const events = await Array.fromAsync(resumed.events(done))
        expect(events.at(-1)?.type).toBe('run.completed')
        const next = await resumed.wait(await resumed.send({ prompt: 'again' }))
        expect(next.result?.ok?.message).toBe('Hello again.')
        expect((await source.read('journal/s', journal.length, 1)).length).toBe(1)
      } finally {
        await second.dispose()
        database.close()
      }
    },
  )
})

describe('sqlite', () => {
  test('a session resumes from its file in a new client', async () => {
    await withFile(async (file) => {
      const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-store-rec-'))
      const server = await Replay.start({ fixture: 'anthropic/two-turns.json', record })
      const first = Client.create({
        providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
        store: Store.sqlite(new DatabaseSync(file)),
      })
      const session = await first.session.create({ id: 's', model: 'claude-opus-5-5' })
      const done = await session.wait(await session.send({ prompt: 'hi', requestId: 'r0' }))
      expect(done.result?.ok?.message).toBe('Hello from zeptos.')
      await first.dispose()

      const second = Client.create({
        providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
        store: Store.sqlite(new DatabaseSync(file)),
      })
      const resumed = await second.session.create({ id: 's', model: 'claude-opus-5-5' })
      const next = await resumed.wait(await resumed.send({ prompt: 'again', requestId: 'r1' }))
      expect(next.result?.ok?.message).toBe('Hello again.')
      await second.dispose()

      // The resumed session's request carries the first turn, which only the file held.
      const body = (await Replay.request(record, 1)).body as {
        messages: readonly { content: readonly { text?: string }[]; role: string }[]
      }
      const texts = body.messages.flatMap((message) =>
        message.content.map((block) => [message.role, block.text]),
      )
      expect(
        texts.filter((entry) => ['again', 'Hello from zeptos.', 'hi'].includes(entry[1] ?? '')),
      ).toStrictEqual([
        ['user', 'hi'],
        ['assistant', 'Hello from zeptos.'],
        ['user', 'again'],
      ])
      await Fs.rm(record, { force: true, recursive: true })
    })
  })

  test('a second store on the file refuses an append at a length it no longer has', async () => {
    await withFile(async (file) => {
      const a = Store.sqlite(new DatabaseSync(file))
      const b = Store.sqlite(new DatabaseSync(file))
      await a.append('log/s', 0, ['one', 'two'])
      expect(() => b.append('log/s', 0, ['other'])).toThrowErrorMatchingInlineSnapshot(
        `[Store.ConflictError: The scope "log/s" has 2 rows, not 0.]`,
      )
      await b.append('log/s', 2, ['three'])
      await b.append('log/t', 0, ['elsewhere'])
      expect(await a.read('log/s', 0, 10)).toStrictEqual(['one', 'two', 'three'])
      expect(await a.read('log/s', 1, 1)).toStrictEqual(['two'])
      expect(await a.read('log/t', 0, 10)).toStrictEqual(['elsewhere'])
    })
  })

  test('a store opens once another process ends its write, as an append does', async () => {
    await withFile(async (file) => {
      const other = new DatabaseSync(file)
      // The child reads the file while it waits, and a commit fails at once during such a read
      // unless its connection waits too.
      other.exec('PRAGMA busy_timeout = 5000')
      other.exec('BEGIN IMMEDIATE')
      const child = ChildProcess.spawn(process.execPath, [
        '--import',
        new URL('../scripts/internal/resolve.ts', import.meta.url).href,
        Url.fileURLToPath(new URL('../test/SqliteWriter.ts', import.meta.url)),
        file,
        'log/a',
        '1',
      ])
      let stderr = ''
      child.stderr.on('data', (chunk: Buffer) => (stderr += chunk))
      const code = exited(child, 20_000)
      // The write goes on for 300 ms after the child begins to open the store.
      await new Promise((resolve) => child.stdout.once('data', resolve))
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 300)
      other.exec('COMMIT')
      other.close()
      expect({ code: await code, stderr }).toStrictEqual({ code: 0, stderr: '' })
      const store = Store.sqlite(new DatabaseSync(file))
      expect(await store.read('log/a', 0, 10)).toStrictEqual(['row 0'])
    })
  })

  test('four processes open one new file and append at once, each waiting for the others', async () => {
    await withFile(async (file) => {
      // Each append holds the file's write lock while it commits, so another process's
      // `BEGIN IMMEDIATE` finds it held. Without a busy timeout it throws SQLITE_BUSY at once.
      // The writers also switch the new file to WAL at once.
      const scopes = ['log/a', 'log/b', 'log/c', 'log/d']
      const writers = scopes.map((scope) => {
        const child = ChildProcess.spawn(process.execPath, [
          '--import',
          new URL('../scripts/internal/resolve.ts', import.meta.url).href,
          Url.fileURLToPath(new URL('../test/SqliteWriter.ts', import.meta.url)),
          file,
          scope,
          '300',
        ])
        let stderr = ''
        child.stderr.on('data', (chunk: Buffer) => (stderr += chunk))
        return exited(child, 20_000).then((code) => ({ code, stderr }))
      })
      expect(await Promise.all(writers)).toStrictEqual(scopes.map(() => ({ code: 0, stderr: '' })))
      // The writers left the file in WAL mode, which a plain connection reads before any store.
      const plain = new DatabaseSync(file)
      const mode = { ...plain.prepare('PRAGMA journal_mode').get() }
      expect(mode).toStrictEqual({ journal_mode: 'wal' })
      plain.close()
      const store = Store.sqlite(new DatabaseSync(file))
      const rows = Array.from({ length: 300 }, (_, i) => `row ${i}`)
      for (const scope of scopes) expect(await store.read(scope, 0, 1000)).toStrictEqual(rows)
    })
  })
})

/** A fresh database of `kind`, where a session's process finds it, and a directory for its work. */
async function withStore(
  kind: 'postgres' | 'sqlite',
  fn: (options: { dir: string; location: string; store: Store.Store }) => Promise<void>,
) {
  await withFile(async (file) => {
    const dir = Path.dirname(file)
    if (kind === 'postgres')
      return Postgres.withDatabase(async ({ pool, url }) => {
        await fn({ dir, location: url, store: Store.postgres(pool()) })
      })
    const database = new DatabaseSync(file)
    try {
      await fn({ dir, location: file, store: Store.sqlite(database) })
    } finally {
      database.close()
    }
  })
}

const pairs = [
  ['sqlite', 'zig', 'ts'],
  ['sqlite', 'ts', 'zig'],
  ['sqlite', 'zig', 'zig'],
  ['sqlite', 'ts', 'ts'],
  ['postgres', 'zig', 'ts'],
  ['postgres', 'ts', 'zig'],
  ['postgres', 'zig', 'zig'],
] as const

describe('across bindings', () => {
  test.each(pairs)(
    'on %s, a session %s wrote and was killed during resumes in %s',
    async (kind, writer, resumer) => {
      await withStore(kind, async ({ dir, location: file, store }) => {
        const work = Path.join(dir, 'work')
        await Fs.mkdir(work)
        const server = await Replay.start({ fixture: 'zeptos/crash-pid.json' })

        // The writer is killed once the Bash call's intent is stored and the command wrote its pid,
        // while `sleep 30` runs.
        const first = session(writer, { cwd: work, file, url: server.url })
        const exit = new Promise((resolve) => first.once('exit', resolve))
        // The store reads the journal while the writer appends from its own process.
        const count = async () => (await store.read('journal/s1', 0, 1000)).length
        await expect.poll(count, { timeout: 10_000 }).toBeGreaterThanOrEqual(3)
        expect(await count()).toBe(3)
        const pid = await commandPid(work)
        first.kill('SIGKILL')
        await exit
        // The command's group dies with its host, before the resume. A group that outlives it is
        // killed, so a failure leaves no process behind.
        try {
          await expect.poll(() => alive(pid), { interval: 20, timeout: 2000 }).toBe(false)
        } finally {
          if (alive(pid)) process.kill(-pid, 'SIGKILL')
        }

        const second = session(resumer, { cwd: work, file, url: server.url })
        let stdout = ''
        let stderr = ''
        second.stdout.on('data', (chunk: Buffer) => (stdout += chunk))
        second.stderr.on('data', (chunk: Buffer) => (stderr += chunk))
        const code = await exited(second, 20_000)
        expect({ code, stderr, stdout }).toStrictEqual({
          code: 0,
          stderr: '',
          stdout:
            'tool failed: The host crashed while this tool call ran, so its outcome is unknown. ' +
            'Check what it did before you run it again.\ncompleted Done.\n',
        })
        // The interrupted record, the model call's intent and reply, and the finished record.
        expect(await count()).toBe(7)
        await server.close()
      })
    },
    30_000,
  )

  test.each(pairs)(
    'on %s, an agent tree %s wrote and was killed during resumes in %s, each completion reaching its ' +
      'parent once',
    async (kind, writer, resumer) => {
      await withStore(kind, async ({ dir, location: file, store }) => {
        // The root spawns a lead, the lead spawns a worker and naps in Bash, and the worker's Bash
        // call touches `started` and sleeps, where the writer is killed, as in `Tree.test.ts`.
        // After the resume, the worker's completion steers into the lead's second nap.
        const work = Path.join(dir, 'work')
        const record = Path.join(dir, 'record')
        await Fs.mkdir(work)
        await Fs.mkdir(record)
        const flags = ['--max-depth', '2']
        const crash = await Replay.start({ fixture: 'zeptos/agents-crash.json', mode: 'script' })
        const first = session(writer, {
          cwd: work,
          file,
          request: { flags, id: 'r1', prompt: 'ping' },
          url: crash.url,
        })
        const exit = new Promise((resolve) => first.once('exit', resolve))
        const started = () =>
          Fs.stat(Path.join(work, 'started')).then(
            () => true,
            () => false,
          )
        await expect.poll(started, { timeout: 20_000 }).toBe(true)
        first.kill('SIGKILL')
        await exit
        await crash.close()

        const server = await Replay.start({
          fixture: 'zeptos/agents-crash-resume.json',
          mode: 'script',
          record,
        })
        const second = session(resumer, {
          cwd: work,
          file,
          request: { flags, id: 'r2', prompt: 'next' },
          url: server.url,
        })
        let stdout = ''
        let stderr = ''
        second.stdout.on('data', (chunk: Buffer) => (stdout += chunk))
        second.stderr.on('data', (chunk: Buffer) => (stderr += chunk))
        const code = await exited(second, 20_000)
        await server.close()

        const bodies = await Promise.all(
          (await Fs.readdir(record)).map(async (name) => {
            const entry = JSON.parse(await Fs.readFile(Path.join(record, name), 'utf8'))
            return (entry as { body: string }).body
          }),
        )
        // The most times one request names the agent's completion.
        const naming = (id: number) =>
          Math.max(
            ...bodies.map(
              (body) => body.split(`<agent_completion agent_id=\\"${id}\\"`).length - 1,
            ),
          )
        expect({
          agent1: naming(1),
          agent2: naming(2),
          code,
          sent: bodies.length,
          stderr,
          stdout,
        }).toStrictEqual({
          agent1: 1,
          agent2: 1,
          code: 0,
          sent: 8,
          stderr: '',
          stdout: 'completed Next.\ncompleted Done.\n',
        })
        // Both writers kept the index of the tree, which names the last row of each agent.
        const rows = await store.read('tree/s1', 0, 100)
        const latest = [1, 2].map((id) =>
          rows.findLast((row) => (JSON.parse(row) as { node: number }).node === id),
        )
        expect(await store.treeSnapshot!('tree/s1')).toStrictEqual({
          count: rows.length,
          rows: latest,
        })
      })
    },
    60_000,
  )
})

describe('durableObject', () => {
  test('preserves journal positions across conflicts, large entries and reopens', async () => {
    const database = new DatabaseSync(':memory:')
    const store = Store.durableObject(storage(database))
    await store.append('log/s', 0, ['one'])
    expect(() => store.append('log/s', 0, ['other'])).toThrowErrorMatchingInlineSnapshot(
      `[Store.ConflictError: The scope "log/s" has 1 rows, not 0.]`,
    )
    await Store.durableObject(storage(database)).append('log/s', 1, ['two', 'three'])
    expect(await store.read('log/s', 1, 10)).toStrictEqual(['two', 'three'])

    // One byte past 8 MiB, with a surrogate pair across the first split. Node's SQLite accepts
    // larger rows than workerd, so check the size in bytes as well as the journal cursor.
    const entry = '界'.repeat((2 << 20) - 1) + '𝄞' + 'b'.repeat(2 << 20)
    await store.append('journal/s', 0, ['before', entry, 'after'])
    const reopened = Store.durableObject(storage(database))
    expect(await reopened.read('journal/s', 1, 1)).toStrictEqual([entry])
    expect(await reopened.read('journal/s', 2, 10)).toStrictEqual(['after'])
    const oversized = database.prepare(
      'SELECT 1 FROM zeptos_rows WHERE length(CAST(row AS BLOB)) >= 8000000 ' +
        'UNION ALL SELECT 1 FROM zeptos_parts WHERE length(CAST(data AS BLOB)) >= 8000000',
    )
    expect(oversized.get()).toBeUndefined()
  })
})

describe('postgres', () => {
  test('acknowledges queue changes only after the journal can restore them', async () => {
    await Postgres.withDatabase(async ({ pool }) => {
      const db = Store.postgres(pool())
      const journal: string[] = []
      const store = Store.from({
        async append(scope, expected, rows) {
          await db.append(scope, expected, rows)
          if (scope === 'journal/s') journal.push(...rows)
        },
        read: db.read,
      })
      const stalled = await Replay.start({ fixture: 'anthropic/stall.json' })
      const options = { harness: 'plain', id: 's' } as const
      const first = Client.create({ providers: [anthropic({ baseUrl: stalled.url })], store })
      const recovered = Store.memory()
      try {
        const s = await first.session.create(options)
        await s.send({ prompt: 'first', requestId: 'one' })
        const two = await s.send({ prompt: 'second', requestId: 'two' })
        const three = await s.send({ prompt: 'third', requestId: 'three' })
        // A move and an edit each rewrite both waiting records. Inspect the committed prefix
        // synchronously at each return, before any later write or disposal can repair it.
        await s.move({ ...three, before: two.requestId })
        expect(journal).toHaveLength(5)
        await s.replace({ ...three, editId: 'edit', prompt: 'edited' })
        expect(journal).toHaveLength(7)
        await s.cancel(two)
        expect(journal).toHaveLength(8)
        await s.steer(three)
        expect(journal).toHaveLength(9)
        await recovered.append('journal/s', 0, journal.slice())

        // A direct steer has no earlier queue record. Its result must never outrun its only row.
        const atResult: number[] = []
        s.on('events', (batch) => {
          for (const event of batch)
            if (event.type === 'result' && event.requestId === 'four') atResult.push(journal.length)
        })
        await s.send({ prompt: 'fourth', requestId: 'four', steer: true })
        expect(atResult).toStrictEqual([10])
        await s.cancel()
        expect(journal.length).toBeGreaterThan(10)
      } finally {
        await first.dispose()
      }

      await withFile(async (file) => {
        const record = Path.dirname(file)
        const server = await Replay.start({ fixture: 'anthropic/two-turns.json', record })
        const client = Client.create({
          providers: [anthropic({ baseUrl: server.url })],
          store: recovered,
        })
        try {
          const resumed = await client.session.create(options)
          await resumed.settle()
          expect((await resumed.get({ requestId: 'two' }))?.result).toStrictEqual({
            error: 'cancelled',
            status: 'cancelled',
          })
          expect((await resumed.get({ requestId: 'three' }))?.result).toStrictEqual({
            error: 'cancelled',
            status: 'cancelled',
            steered: true,
          })
          expect(JSON.stringify((await Replay.request(record, 1)).body)).toContain('edited')
          // The new store has no event log, so the open reports each stored result there, once.
          const log = (await recovered.read('log/s', 0, 100)).map((row) => JSON.parse(row))
          expect(
            log.filter((event) => event.type === 'result').map((event) => event.request_id),
          ).toStrictEqual(['two', 'three'])
        } finally {
          await client.dispose()
        }
      })
    })
  })

  test('a session resumes from the database in a new client', async () => {
    await Postgres.withDatabase(async ({ pool }) => {
      const server = await Replay.start({ fixture: 'anthropic/two-turns.json' })
      const first = Client.create({
        providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
        store: Store.postgres(pool()),
      })
      const session = await first.session.create({
        id: 's',
        model: 'claude-opus-5-5',
        orchestration: 'direct',
      })
      await session.wait(await session.send({ prompt: 'hi', requestId: 'r0' }))
      await first.dispose()

      const second = Client.create({
        providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
        store: Store.postgres(pool()),
      })
      const resumed = await second.session.create({
        id: 's',
        model: 'claude-opus-5-5',
        orchestration: 'direct',
      })
      const next = await resumed.wait(await resumed.send({ prompt: 'again', requestId: 'r1' }))
      expect(next.result?.ok?.message).toBe('Hello again.')
      await second.dispose()
    })
  })

  test(
    'eight stores on a new database create the table once, and one of eight racing appends ' +
      'wins',
    async () => {
      await Postgres.withDatabase(async ({ pool }) => {
        const stores = Array.from({ length: 8 }, () => Store.postgres(pool()))
        // The schema races first, then the appends race on a table that exists.
        const created = await Promise.allSettled(stores.map((store) => store.read('log/s', 0, 1)))
        expect(created.map((outcome) => outcome.status)).toStrictEqual(Array(8).fill('fulfilled'))
        const outcomes = await Promise.allSettled(
          stores.map((store, i) => store.append('log/s', 0, [`from ${i}`])),
        )
        expect(outcomes.filter((outcome) => outcome.status === 'fulfilled')).toHaveLength(1)
        for (const outcome of outcomes)
          if (outcome.status === 'rejected')
            expect(String(outcome.reason)).toBe(
              'Store.ConflictError: The scope "log/s" has 1 rows, not 0.',
            )

        const [a, b] = [stores[0]!, stores[1]!]
        await b.append('log/s', 1, ['two', 'three'])
        await a.append('log/t', 0, ['elsewhere'])
        const [winner] = await a.read('log/s', 0, 1)
        expect(await b.read('log/s', 0, 10)).toStrictEqual([winner, 'two', 'three'])
        expect(await b.read('log/s', 1, 1)).toStrictEqual(['two'])
        expect(await b.read('log/t', 0, 10)).toStrictEqual(['elsewhere'])
      })
    },
  )

  test('an append that waited for another lease is fenced under REPEATABLE READ', async () => {
    await Postgres.withDatabase(async ({ pool }) => {
      const holder = pool()
      const name = (await holder.query('SELECT current_database() AS name')).rows[0].name
      await holder.query(
        `ALTER DATABASE ${name} SET default_transaction_isolation = 'repeatable read'`,
      )
      // The store's pool connects after the change, so its append starts under the new default.
      const store = Store.postgres(pool())
      await store.append('log/s', 0, ['first'])

      // Another writer holds the scope's lock while the store's append waits for it, then commits
      // a row. Under the database's default, the waiting append would read the length from a
      // snapshot taken before that commit, and insert a duplicate position.
      const other = await holder.connect()
      await other.query('BEGIN')
      await other.query("SELECT pg_advisory_xact_lock(hashtext('log/s'))")
      const appending = Promise.resolve(store.append('log/s', 1, ['late'])).then(
        () => 'appended',
        (error: unknown) => String(error),
      )
      const waiting = async () => Number((await holder.query(Postgres.waiting)).rows[0].n)
      await expect.poll(waiting, { interval: 10, timeout: 5000 }).toBe(1)
      await other.query("INSERT INTO zeptos_rows (scope, position, row) VALUES ('log/s', 1, 'won')")
      await other.query('COMMIT')
      other.release()

      expect(await appending).toBe('Store.ConflictError: The scope "log/s" has 2 rows, not 1.')
      expect(await store.read('log/s', 0, 10)).toStrictEqual(['first', 'won'])
    })
  })
})

describe('postgres, on the Zig SDK', () => {
  /** The stores that the Zig server and this package open on one database. */
  async function withServer(
    fn: (options: {
      database: Postgres.Database
      proxy: Postgres.Proxy
      server: Postgres.Server
      ts: Store.Store
      zig: Store.Store
    }) => Promise<void>,
    provider?: string,
  ) {
    await Postgres.withDatabase(async (database) => {
      const proxy = await Postgres.proxy({ database: database.url })
      const server = await Postgres.serve({ database: proxy.url, provider })
      try {
        const ts = Store.postgres(database.pool())
        const headers = { authorization: `Bearer ${Postgres.token}` }
        const calls = Postgres.calls()
        // A test that hangs says where: in a call, in the server's connection, or in the database.
        onTestFailed(async () => {
          const report = { calls: calls.pending(), proxy: proxy.state(), stderr: server.stderr() }
          process.stderr.write(`${JSON.stringify(report, null, 2)}\n${await Postgres.activity()}\n`)
        })
        const zig = Store.remote({
          headers,
          transport: http({ fetch: calls.fetch }),
          url: server.url,
        })
        await fn({ database, proxy, server, ts, zig })
      } finally {
        await server.kill()
        await proxy.close()
      }
    })
  }

  const lease = (owner: string, until: number) => JSON.stringify({ lease: owner, until, open: [] })
  const conflict = expect.objectContaining({ name: 'Store.ConflictError' })

  test('a fenced append is one round trip, and lands only under the last lease', async () => {
    await withServer(async ({ proxy, ts, zig }) => {
      const later = Date.now() + 600_000
      await zig.append('inbox/s1', 0, [lease('a', later)])
      const fence = { owner: 'a', scope: 'inbox/s1' }
      const before = proxy.roundTrips()
      await zig.appendFenced!('journal/s1', 0, ['1', '2'], fence)
      expect(proxy.roundTrips() - before).toBe(1)

      // Another process takes the lease in the other binding.
      await ts.append('inbox/ana/s1', 1, [lease('b', later)])
      const lost = expect.objectContaining({ name: 'Store.FenceError' })
      await expect(zig.appendFenced!('journal/s1', 2, ['3'], fence)).rejects.toEqual(lost)
      const mine = { ...fence, owner: 'b' }
      await zig.appendFenced!('journal/s1', 2, ['3'], mine)
      await expect(zig.appendFenced!('journal/s1', 2, ['4'], mine)).rejects.toEqual(conflict)
      // A released lease fences everybody.
      await zig.append('inbox/s1', 2, [lease('b', 0)])
      await expect(zig.appendFenced!('journal/s1', 3, ['4'], mine)).rejects.toEqual(lost)
      expect(await ts.read('journal/ana/s1', 0, 10)).toStrictEqual(['1', '2', '3'])
    })
  })

  test('one of eight racing writers in two bindings wins each position', async () => {
    await withServer(async ({ ts, zig }) => {
      const won: string[] = []
      for (let at = 0; at < 20; at++) {
        const outcomes = await Promise.allSettled(
          Array.from({ length: 8 }, async (_, i) => {
            const row = `${at} from ${i}`
            if (i % 2) await ts.append('app/ana/race', at, [row])
            else await zig.append('app/race', at, [row])
            return row
          }),
        )
        const winners = outcomes.flatMap((o) => (o.status === 'fulfilled' ? [o.value] : []))
        expect(winners).toHaveLength(1)
        won.push(...winners)
        for (const outcome of outcomes)
          if (outcome.status === 'rejected') expect(outcome.reason).toEqual(conflict)
      }
      expect(await zig.read('app/race', 0, 100)).toStrictEqual(won)
    })
  })

  test('an append whose answer was lost counts once, and dead connections are replaced', async () => {
    await withServer(async ({ database, proxy, server, zig }) => {
      await zig.append('app/a', 0, ['1'])
      proxy.loseAnswer()
      await zig.append('app/a', 1, ['2'])
      expect(await zig.read('app/a', 0, 10)).toStrictEqual(['1', '2'])

      await database
        .pool()
        .query(
          'SELECT pg_terminate_backend(pid) FROM pg_stat_activity ' +
            'WHERE datname = current_database() AND pid <> pg_backend_pid()',
        )
      await zig.append('app/a', 2, ['3'])
      expect(await zig.read('app/a', 0, 10)).toStrictEqual(['1', '2', '3'])
      expect(server.stderr()).toContain('postgres: ')
    })
  })

  test('an append whose answer never comes fails within 20 s, and its retry lands it once', async () => {
    await withServer(async ({ proxy, server, zig }) => {
      await zig.append('app/a', 0, ['1'])
      proxy.keepAnswer()
      const start = Date.now()
      await zig.append('app/a', 1, ['2'])
      const elapsed = Date.now() - start

      // The device alone would give up after 30 s.
      expect(elapsed).toBeGreaterThanOrEqual(19_000)
      expect(elapsed).toBeLessThan(29_000)
      expect(server.stderr()).toContain('postgres: the server did not answer in time')
      expect(await zig.read('app/a', 0, 10)).toStrictEqual(['1', '2'])
    })
  })

  test('an append that waited for another lease is fenced under REPEATABLE READ', async () => {
    await Postgres.withDatabase(async ({ pool, url }) => {
      const holder = pool()
      const name = (await holder.query('SELECT current_database() AS name')).rows[0].name
      await holder.query(
        `ALTER DATABASE ${name} SET default_transaction_isolation = 'repeatable read'`,
      )
      // The server connects after the change.
      const server = await Postgres.serve({ database: url })
      const headers = { authorization: `Bearer ${Postgres.token}` }
      const zig = Store.remote({ headers, url: server.url })
      try {
        const later = Date.now() + 600_000
        await zig.append('inbox/s', 0, [lease('a', later)])
        const other = await holder.connect()
        await other.query('BEGIN')
        await other.query("SELECT pg_advisory_xact_lock(hashtext('inbox/ana/s'))")
        const appending = Promise.resolve(
          zig.appendFenced!('journal/s', 0, ['late'], { owner: 'a', scope: 'inbox/s' }),
        ).then(
          () => 'appended',
          (error: unknown) => (error as Error).name,
        )
        const waiting = async () => Number((await holder.query(Postgres.waiting)).rows[0].n)
        await expect.poll(waiting, { interval: 10, timeout: 5000 }).toBe(1)
        await other.query("INSERT INTO zeptos_rows VALUES ('inbox/ana/s', 1, $1)", [
          lease('b', later),
        ])
        await other.query('COMMIT')
        other.release()
        expect(await appending).toBe('Store.FenceError')
        expect(await zig.read('journal/s', 0, 10)).toStrictEqual([])
      } finally {
        await server.kill()
      }
    })
  })

  test('sixteen sessions run at once on the server and keep their logs', async () => {
    const model = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
    await withServer(async ({ ts, zig }) => {
      const ids = Array.from({ length: 16 }, (_, i) => `s${i}`)
      const send = async (id: string) => {
        await zig.append(`inbox/${id}`, 0, [
          JSON.stringify({ msg: { request_id: 'r1', text: 'ping', type: 'send' } }),
        ])
      }
      await Promise.all(ids.map(send))
      for (const id of ids)
        await expect
          .poll(async () => (await ts.read(`log/ana/${id}`, 0, 100)).at(-1), { timeout: 20_000 })
          .toContain('"type":"run.completed"')
      const index = await ts.read('sessions/ana', 0, 100)
      expect(index.map((row) => (JSON.parse(row) as { session: string }).session).sort()).toEqual(
        [...ids].sort(),
      )
    }, model.url)
    await model.close()
  }, 40_000)

  test('a connection over TLS runs only against the certificate it trusts', async () => {
    await withFile(async (file) => {
      const dir = Path.dirname(file)
      const { file: cert, pem } = await Certificate.create(dir)
      const model = await Replay.start({ fixture: 'anthropic/hello.json', mode: 'script' })
      await Postgres.withDatabase(async ({ url }) => {
        const proxy = await Postgres.proxy({ database: url, tls: pem })
        const run = async (query: string) => {
          const child = session('zig', {
            cwd: dir,
            file: `${proxy.url}?${query}`,
            url: model.url,
          })
          let output = ''
          child.stdout.on('data', (chunk: Buffer) => (output += chunk))
          child.stderr.on('data', (chunk: Buffer) => (output += chunk))
          const code = await exited(child, 20_000)
          return { code, output }
        }
        const trusted = await run(`sslmode=verify-full&sslrootcert=${encodeURIComponent(cert)}`)
        expect(trusted).toStrictEqual({ code: 0, output: 'completed Hello from zeptos.\n' })
        const stranger = await run('sslmode=require')
        expect(stranger.code).toBe(1)
        expect(stranger.output).toMatch(/^postgres: the connection ended: \w*Certificate/)
        // A mode that would accept any server is refused.
        expect((await run('sslmode=prefer')).output).toContain('error: InvalidUrl')
        await proxy.close()
      })
      await model.close()
    })
  }, 40_000)
})
